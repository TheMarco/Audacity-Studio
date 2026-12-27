import {connectRack} from './rack.js';
import {automate} from './envelope.js';
import {RATE, db, schedule, mixDuration} from './session.js';
import {decodeWav, openWavSource, allocateChannels, wavWriter, finiteSamples} from './wav.js';
import {resample,sampleConverter,yieldToEditor} from './resample.js';
import {declaredDuration,incomplete} from './input-length.js';

const cache=new WeakMap();
let realtime;
export async function audio() {
  realtime ??= new AudioContext();
  if (realtime.state !== 'running') await realtime.resume();
  return realtime;
}

// A recorder error can be followed by a final dataavailable event. Keep
// collecting until stop, even if the input device went away mid-take.
export function captureInput(stream,done){
  const release=()=>stream.getTracks().forEach(t=>t.stop());
  try{
    const recorder=new MediaRecorder(stream),parts=[];
    let requested=false,failed=false;
    recorder.ondataavailable=e=>{if(e.data.size)parts.push(e.data)};
    recorder.onerror=()=>{failed=true;release()};
    recorder.onstop=()=>{
      release();
      done(new Blob(parts,{type:parts[0]?.type||recorder.mimeType}),failed||!requested);
    };
    recorder.start(1000);
    return {
      get state(){return recorder.state},
      stop(){requested=true;recorder.stop()}
    };
  }catch(err){release();throw err}
}

export async function openWav(file,maxChannels,progress,peaks){
  const source=await openWavSource(file,maxChannels);
  if(!source)return null;
  const {frames,sampleRate,numChannels,blockAlign}=source;
  const converter=sampleConverter(frames,sampleRate,RATE);
  const length=converter?.length??frames;
  if(length>86400*RATE)throw Error('Choose a recording up to 24 hours long.');
  const channels=allocateChannels({numChannels,frames:length});
  // Keep conversion progress responsive and retain only a small window of
  // the unconverted file. The project-rate samples are the final timeline.
  const block=converter?Math.floor(262144/numChannels*Math.min(1,RATE/sampleRate))
    :Math.floor(4*1024*1024/blockAlign);
  let input;
  for(let first=0;first<length;first+=block){
    const limit=Math.min(length,first+block);
    if(converter){
      const {start,count}=converter.windowFor(first,limit);
      if(!input||input[0].length<count)input=allocateChannels({numChannels,frames:count});
      await source.read(start,count,input,0);
      await converter.write(input,channels,first,limit,start);
    }else{
      await source.read(first,limit-first,channels,first);
    }
    for(const ch of channels){
      if(converter&&!finiteSamples(ch.subarray(first,limit)))throw Error('Invalid audio samples');
      peaks?.(ch,limit);
    }
    progress?.(limit,length);
  }
  return channels;
}

export async function decode(buffer,maxChannels=2) {
  let wav,ch;
  try {
    wav=decodeWav(buffer,maxChannels);
  } catch { /* Fall through to the platform's installed codecs. */ }
  if (wav && wav.sampleRate>=3000) {
    ch=await resample(wav.channels,wav.sampleRate,RATE);
  } else {
    const expected=declaredDuration(buffer);
    const decoded=await new OfflineAudioContext(2,1,RATE).decodeAudioData(buffer);
    if(decoded.length<Math.floor(expected*RATE))incomplete();
    if (decoded.numberOfChannels>maxChannels) throw Error('Choose audio with up to '+maxChannels+' channels');
    ch=Array.from({length:decoded.numberOfChannels},(_,i)=>decoded.getChannelData(i));
  }
  if (ch.some(c=>!c.length || !finiteSamples(c))) throw Error('Invalid audio samples');
  return ch;
}

function bufferFor(ctx,channels) {
  if (!cache.has(channels)) {
    const b=ctx.createBuffer(channels.length,channels[0].length,RATE);
    channels.forEach((c,i)=>b.copyToChannel(c,i));
    cache.set(channels,b);
  }
  return cache.get(channels);
}

function connectPan(ctx,input,track){
  if(!track.audacityMix){
    const output=ctx.createStereoPanner();
    input.connect(output);
    output.pan.value=track.pan;
    return {output,control:output.pan};
  }
  // Match WaveTrack::GetChannelVolume and the native mixer. Unlike a
  // StereoPanner, Audacity never folds the quiet side into the loud one.
  const output=ctx.createChannelMerger(2);
  const mono=track.channels.length===1;
  const source=mono?input:input.connect(ctx.createChannelSplitter(2));
  const level=(pan,i)=>1-Math.max(0,i?-pan:pan);
  const gains=[0,1].map(i=>{
    const channel=ctx.createGain();
    source.connect(channel,mono?0:i);
    channel.connect(output,0,i);
    channel.gain.value=level(track.pan,i);
    return channel.gain;
  });
  return {output,control:{setTargetAtTime(pan,time,seconds){
    gains.forEach((g,i)=>g.setTargetAtTime(level(pan,i),time,seconds));
  }}};
}

// The live and offline render paths deliberately share one graph.
export function graph(ctx,tracks,frame,monitor=false,bypassPan=false,until=Infinity,master=[]) {
  const bus=ctx.createGain();
  const sources=[];
  const output=ctx.createGain();
  connectRack(ctx,bus,master,output);
  output.connect(ctx.destination);
  const meters=[];
  if(monitor){
    const splitter=ctx.createChannelSplitter(2);
    output.connect(splitter);
    for(let i=0;i<2;i++){
      const meter=ctx.createAnalyser();
      meter.fftSize=1024;
      splitter.connect(meter,i);
      meters.push(meter);
    }
  }
  const strips=tracks.map((t)=>{
    const low=ctx.createBiquadFilter(),high=ctx.createBiquadFilter();
    low.type='lowshelf'; low.frequency.value=160; low.gain.value=t.low;
    high.type='highshelf'; high.frequency.value=4500; high.gain.value=t.high;
    const gain=ctx.createGain();
    low.connect(high);connectRack(ctx,high,t.rack,gain);
    const pan=bypassPan?{output:gain}:connectPan(ctx,gain,t);
    pan.output.connect(bus);
    gain.gain.value=db(t.gain);
    // Do not sum stereo channels for metering. Opposite phases would
    // cancel, making an audible channel look silent. Attach on demand.
    let taps;
    function tap(){
      if(!taps){
        const splitter=ctx.createChannelSplitter(2);
        pan.output.connect(splitter);
        taps=[0,1].map(i=>{
          const analyzer=ctx.createAnalyser();analyzer.fftSize=1024;
          splitter.connect(analyzer,i);return analyzer;
        });
      }
      return taps;
    }
    return {input:low,low:low.gain,high:high.gain,gain:gain.gain,pan:pan.control,tap};
  });
  const cues=schedule(tracks,frame).filter(c=>frame+c.delay<until);
  const ramps=[];
  for(const cue of cues){
    const src=ctx.createBufferSource();
    src.buffer=bufferFor(ctx,tracks[cue.index].channels);
    const input=strips[cue.index].input;
    if(cue.curve){
      const fade=ctx.createGain();
      src.connect(fade).connect(input);
      ramps.push([fade.gain,cue]);
    }else src.connect(input);
    sources.push(src);
  }
  const start=ctx.currentTime+(monitor ? .021:0);
  for(const [param,cue] of ramps)automate(param,cue.curve,start+cue.delay/RATE,cue.frames/RATE);
  cues.forEach(({delay,offset,frames},i)=>sources[i].start(start+delay/RATE,offset/RATE,Math.min(frames,until-frame-delay)/RATE));
  return {meters,ctx,start,frame,strips,
    stop(){for(const src of sources){src.stop();src.disconnect()} bus.disconnect();output.disconnect()},
    update(i,k,value){strips[i][k].setTargetAtTime(k==='gain'?db(value):value,ctx.currentTime,.012)}
  };
}

export async function render(tracks,bits,{master=[],rate=RATE,frame=0,until=mixDuration(tracks)}={}) {
  const length=until-frame;
  if(length<=0 || !schedule(tracks,frame).some(c=>c.delay<length)) throw Error('Choose an audible track to export');
  const ctx=new OfflineAudioContext(2,length,RATE);
  graph(ctx,tracks,frame,false,false,until,master);
  const b=await ctx.startRendering();
  const channels=await resample([b.getChannelData(0),b.getChannelData(1)],RATE,rate);
  const {buffer,write}=wavWriter(channels,rate,bits);
  let peak=0,lastYield=performance.now();
  for(let start=0;start<channels[0].length;start+=65536){
    const end=Math.min(start+65536,channels[0].length);
    for(const c of channels)for(let i=start;i<end;i++)peak=Math.max(peak,Math.abs(c[i]));
    write(start,end);
    if(performance.now()-lastYield>=12){
      await yieldToEditor();
      lastYield=performance.now();
    }
  }
  return {bytes:buffer,peak};
}
