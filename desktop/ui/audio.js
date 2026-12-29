import {webBuses,automationStage,scheduleLane} from './router-audio.js';
import {room} from './room.js';
import {playbackTrack} from './freeze-state.js';
import {reverseChunks} from './shuttle.js';
import {connectRack} from './rack.js';
import {automate,valueAt} from './envelope.js';
import {scheduleClick} from './metronome.js';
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
    return {output,control:output.pan,params:[{param:output.pan,map:x=>x}]};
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
  return {output,params:gains.map((param,i)=>({param,map:x=>level(x,i),split:true})),control:{setTargetAtTime(pan,time,seconds){
    gains.forEach((g,i)=>g.setTargetAtTime(level(pan,i),time,seconds));
  }}};
}

// The live and offline render paths deliberately share one graph.
export function graph(ctx,tracks,frame,monitor=false,bypassPan=false,until=Infinity,master=[],shuttle=0,buses=[],click=null) {
  tracks=tracks.map(playbackTrack);
  const speed=Math.abs(shuttle)||1;
  const bus=ctx.createGain();
  const sources=[],reverse=new Set(),pending=[],cleanup=[];
  let timer;
  const output=ctx.createGain();
  connectRack(ctx,bus,master,output);
  // Split after the master rack, before monitoring so the meter and
  // offline graphs always see the original stereo mix.
  const phones=monitor?ctx.createGain():null;
  if(phones){
    phones.channelCountMode='explicit';
    phones.channelCount=monitor.fold?1:2;
    phones.gain.value=monitor.dim ? .1 : 1;
    output.connect(phones);phones.connect(ctx.destination);
  }else output.connect(ctx.destination);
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
  const matrix=webBuses(ctx,bus,buses,monitor,cleanup);
  const strips=tracks.map((t)=>{
    const low=ctx.createBiquadFilter(),high=ctx.createBiquadFilter();
    low.type='lowshelf'; low.frequency.value=160; low.gain.value=t.low;
    high.type='highshelf'; high.frequency.value=4500; high.gain.value=t.high;
    const gain=ctx.createGain();
    low.connect(high);
    const route=t.route;
    const post=ctx.createGain();
    connectRack(ctx,high,t.rack,post);
    const fx=automationStage(ctx,room(ctx,post,t.room,cleanup),route,cleanup);
    fx.input.connect(gain);
    const pan=bypassPan?{output:gain}:connectPan(ctx,gain,t);
    if(route?.pan.length&&pan.params)fx.params.pan=pan.params;
    matrix.connect(fx.input,pan.output,route);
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
    let input=low,duck=null;
    if(t.duck){input=ctx.createGain();input.connect(low);duck=input.gain}
    return {input,duck,params:fx.params,low:low.gain,high:high.gain,gain:gain.gain,pan:pan.control,tap};
  });
  const cues=schedule(tracks,frame).filter(c=>frame+c.delay<until);
  const ramps=[],stops=[];
  for(const cue of cues){
    let input=strips[cue.index].input;
    if(cue.rack?.length){
      const source=ctx.createGain(),gate=ctx.createGain();
      connectRack(ctx,source,cue.rack,gate);gate.connect(input);input=source;
      // Don't let one filter ring into a neighboring split.
      stops.push([gate.gain,Math.min(until-frame,cue.delay+cue.frames)]);
    }
    if(cue.curve){
      const fade=ctx.createGain();
      // The first scheduled point can round up to the next sample.
      // Start at its level so the leading sample never plays at unity.
      fade.gain.value=cue.curve[0][1];
      fade.connect(input);input=fade;
      ramps.push([fade.gain,cue]);
    }
    if(shuttle<0){pending.push([cue,input]);continue}
    const src=ctx.createBufferSource();
    src.buffer=bufferFor(ctx,tracks[cue.index].channels);
    if(speed!==1)src.playbackRate.value=speed;
    src.connect(input);
    sources.push(src);
  }
  const start=ctx.currentTime+(monitor ? .021:0);
  if(phones&&click&&!shuttle)cleanup.push(scheduleClick(ctx,phones,click,frame,until,start));
  function lane(i,k,at=start,fade=0){
    const points=tracks[i].route?.[k];
    const params=strips[i].params[k];
    if(params)scheduleLane(params,points,k==='pan'?tracks[i].pan:0,at,frame/RATE+(at+fade-start)*speed,speed,fade);
  }
  strips.forEach((s,i)=>Object.keys(s.params).forEach(k=>lane(i,k)));
  for(const [i,strip] of strips.entries())if(strip.duck){
    const points=tracks[i].duck.points;
    strip.duck.setValueAtTime(valueAt(points,frame/RATE),start);
    for(const [time,gain] of points)if(time>frame/RATE)strip.duck.linearRampToValueAtTime(gain,start+(time-frame/RATE)/speed);
  }
  for(const [param,stop] of stops)param.setValueAtTime(0,start+stop/RATE/speed);
  for(const [param,cue] of ramps)automate(param,cue.curve,start+cue.delay/RATE/speed,cue.frames/RATE/speed);
  if(shuttle<0){
    let jobs=pending.map(([cue,input])=>reverseChunks(ctx,tracks[cue.index].channels,cue,input,start,speed,reverse));
    function fill(){
      jobs=jobs.filter(queue=>queue());
      if(jobs.length)timer=setTimeout(fill,120);
    }
    fill();
  }else cues.forEach(({delay,offset,frames},i)=>{
    // Schedule the exclusive end from the timeline frame. Adding a rounded
    // duration to a source offset can play the first sample past the trim.
    sources[i].start(start+delay/RATE/speed,offset/RATE);
    sources[i].stop(start+Math.min(delay+frames,until-frame)/RATE/speed);
  });
  return {meters,ctx,start,frame,strips,busMeters:matrix.meters,
    stop(){clearTimeout(timer);for(const fn of cleanup)fn();for(const src of [...sources,...reverse]){src.stop();src.disconnect()} bus.disconnect();output.disconnect();phones?.disconnect()},
    update(i,k,value){
      if(k==='fold'&&phones){phones.channelCount=value?1:2;return}
      if(k==='dim'&&phones){phones.gain.setTargetAtTime(value ? .1 : 1,ctx.currentTime,.01);return}
      if(i>=tracks.length){matrix.adjust(i-tracks.length,k,value);return}
      if(k.startsWith('write-')){
        const key=k.slice(6),params=strips[i].params[key]??[];
        const now=ctx.currentTime;
        for(const {param,map} of params){
          param.cancelScheduledValues(now);
          if(value!==-1000)param.setTargetAtTime(map(value),now,.006);
        }
        if(value===-1000)lane(i,key,now,.08);
        return;
      }
      if(k==='pan'&&strips[i].params.pan)return;
      strips[i][k].setTargetAtTime(k==='gain'?db(value):value,ctx.currentTime,.012)}
  };
}

export async function render(tracks,bits,{master=[],buses=[],rate=RATE,frame=0,until=mixDuration(tracks,buses),count=2,allowSilence=false}={}) {
  tracks=tracks.map(playbackTrack);
  const length=until-frame;
  if(length<=0 || (!allowSilence&&!schedule(tracks,frame).some(c=>c.delay<length))) throw Error('Choose an audible track to export');
  const ctx=new OfflineAudioContext(count,length,RATE);
  const monoSource=count===1&&tracks.length===1&&tracks[0].channels.length===1;
  graph(ctx,tracks,frame,false,monoSource,until,master,0,buses);
  const b=await ctx.startRendering();
  const channels=await resample(Array.from({length:count},(_,i)=>b.getChannelData(i)),RATE,rate);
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
