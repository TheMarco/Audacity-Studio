import {automate} from './envelope.js';
import {RATE, db, schedule, duration} from './session.js';
import {decodeWav, encodeWav} from './wav.js';

const cache=new WeakMap();
let realtime;
export async function audio() {
  realtime ??= new AudioContext();
  if (realtime.state !== 'running') await realtime.resume();
  return realtime;
}

export async function decode(buffer) {
  let ch;
  try {
    const wav=decodeWav(buffer);
    if (wav.sampleRate===RATE) ch=wav.channels;
  } catch { /* Fall through to the platform's installed codecs. */ }
  if (!ch) {
    const decoded=await new OfflineAudioContext(2,1,RATE).decodeAudioData(buffer);
    if (decoded.numberOfChannels>2) throw Error('Choose mono or stereo audio');
    ch=Array.from({length:decoded.numberOfChannels},(_,i)=>decoded.getChannelData(i));
  }
  if (ch.some(c=>!c.length || !c.every(Number.isFinite))) throw Error('Invalid audio samples');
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

// The live and offline render paths deliberately share one graph.
export function graph(ctx,tracks,frame,monitor=false,bypassPan=false,until=Infinity) {
  const bus=ctx.createGain();
  const sources=[];
  bus.connect(ctx.destination);
  const meters=[];
  if(monitor){
    const splitter=ctx.createChannelSplitter(2);
    bus.connect(splitter);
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
    const gain=ctx.createGain(),pan=ctx.createStereoPanner();
    low.connect(high).connect(gain);
    if(bypassPan)gain.connect(bus);else gain.connect(pan).connect(bus);
    gain.gain.value=db(t.gain);
    pan.pan.value=t.pan;
    // Do not sum stereo channels for metering. Opposite phases would
    // cancel, making an audible channel look silent. Attach on demand.
    let taps;
    function tap(){
      if(!taps){
        const splitter=ctx.createChannelSplitter(2);
        pan.connect(splitter);
        taps=[0,1].map(i=>{
          const analyzer=ctx.createAnalyser();analyzer.fftSize=1024;
          splitter.connect(analyzer,i);return analyzer;
        });
      }
      return taps;
    }
    return {input:low,low:low.gain,high:high.gain,gain:gain.gain,pan:pan.pan,tap};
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
    stop(){for(const src of sources){src.stop();src.disconnect()} bus.disconnect()},
    update(i,k,value){strips[i][k].setTargetAtTime(k==='gain'?db(value):value,ctx.currentTime,.012)}
  };
}

export async function render(tracks,bits) {
  const length=duration(tracks);
  if(!length || !schedule(tracks,0).length) throw Error('Choose an audible track to export');
  const ctx=new OfflineAudioContext(2,length,RATE);
  graph(ctx,tracks,0);
  const b=await ctx.startRendering();
  const channels=[b.getChannelData(0),b.getChannelData(1)];
  let peak=0;
  for(const c of channels) for(let i=0;i<c.length;i++) peak=Math.max(peak,Math.abs(c[i]));
  return {bytes:encodeWav(channels,RATE,bits),peak};
}
