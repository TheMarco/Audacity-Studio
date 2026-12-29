import {RATE,mixDuration,schedule} from './session.js';
import {countFrames} from './metronome.js';
import {playbackTrack} from './freeze-state.js';
import {coefficients} from './rack.js';
import {wavHeader} from './wav.js';
// Serialize transport changes, including rapid seeks. Cache immutable channel
// arrays by identity, so a new play position only sends the new clip schedule.
const invoke=(name,args)=>window.__TAURI__.core.invoke(name,args);
let tail=Promise.resolve(),nextId=0;
const ids=new Map();
function serialize(task){
  const action=tail.then(task);
  tail=action.catch(()=>{});
  return action;
}
async function retain(channels){
  const keep=new Set(channels);
  for(const key of ids.keys())if(!keep.has(key))ids.delete(key);
  await invoke('audio_release',{keep:[...ids.values()]});
}
export function clearAudio(){
  if(globalThis.__TAURI__)serialize(()=>retain([]));
}
// Use a bounded packet even when a single channel spans many minutes.
const chunk=2**21;
async function* takeBlocks({channels,frames}){
  const stride=channels*4,step=Math.floor(chunk/stride);
  for(let start=0;start<frames;start+=step){
    const count=Math.min(step,frames-start);
    const buffer=await invoke('audio_take_read',{start,frames:count});
    if(!(buffer instanceof ArrayBuffer)||buffer.byteLength!==count*stride)
      throw Error('Incomplete input recording');
    yield new Uint8Array(buffer);
  }
}
export async function readTake(info,at,peaks,progress){
  const {channels:n,frames,delay,flags}=info;
  if(!Number.isInteger(n)||n<1||n>32||!Number.isSafeInteger(frames)||frames<=0)throw Error('Incomplete input recording');
  if(frames>86400*RATE)throw Error('The recording is longer than the 24-hour timeline.');
  const pcm=Array.from({length:n},()=>new Float32Array(frames));
  let loaded=0;
  for await(const block of takeBlocks(info)){
    const bytes=new DataView(block.buffer);
    for(let ch=0;ch<n;ch++){
      const out=pcm[ch];
      for(let i=loaded,p=ch*4;p<bytes.byteLength;i++,p+=4*n){
        const x=bytes.getFloat32(p,true);
        out[i]=Number.isFinite(x)?x:0;
      }
      peaks?.(out,loaded+bytes.byteLength/(4*n));
    }
    loaded+=bytes.byteLength/(4*n);
    progress?.(loaded,frames);
  }
  return {channels:pcm,at:at+delay,interrupted:!!(flags&1),writeFailed:!!(flags&2),
    unaligned:!!(flags&4),estimated:!!(flags&8),outputInterrupted:!!(flags&16)};
}
export function originalTake(info){
  const header=wavHeader(info.channels,info.frames,RATE,'float',true);
  async function* parts(){
    yield new Uint8Array(header.buffer);
    yield* takeBlocks(info);
  }
  return {parts:parts(),size:header.byteLength+info.frames*info.channels*4};
}
// Both commands are idempotent. Retry a lost reply without re-recording or
// adding a second track. Preserve the original error for a failed input.
async function finishTakeCommand(name){
  try{return await invoke(name)}
  catch(error){
    const retry=await invoke(name);
    if(name==='audio_stop'&&!retry)throw error;
    return retry;
  }
}
export const releaseTake=()=>finishTakeCommand('audio_take_release');

async function prepare(tracks,frame,until,master,buses,cancelled=()=>false){
  if(cancelled())return null;
  await retain(tracks.flatMap(t=>t.channels));
  for(const track of tracks)for(const ch of track.channels){
    if(cancelled())return null;
    if(!ch.length||ids.has(ch))continue;
    const id=++nextId;
    const large=ch.byteLength>chunk;
    const header=large?12:4;
    for(let pos=0;pos<ch.byteLength;pos+=chunk){
      if(cancelled()){await retain(tracks.flatMap(t=>t.channels));return null}
      const n=Math.min(chunk,ch.byteLength-pos);
      const packet=new Uint8Array(n+header);
      const view=new DataView(packet.buffer);
      view.setUint32(0,id,true);
      if(large){view.setUint32(4,pos/4,true);view.setUint32(8,ch.length,true)}
      packet.set(new Uint8Array(ch.buffer,ch.byteOffset+pos,n),header);
      await invoke(large?'audio_part':'audio_source',packet);
    }
    ids.set(ch,id);
  }
  if(cancelled())return null;
  // Keep take folders, source handles, cue labels and editable automation
  // metadata out of the native mixer plan. PCM was sent in chunks above.
  const strips=tracks.map(t=>({
    gain:t.gain,pan:t.pan,low:t.low,high:t.high,mute:t.mute,solo:t.solo,
    audacityMix:t.audacityMix,route:t.route,room:t.room,duck:t.duck?{points:t.duck.points}:undefined,
    clips:t.clips.filter(c=>!c.muted).map(({start,at,frames,curve,rack,bypass})=>
      ({start,at,frames,curve,rack:rack&&!bypass?coefficients(rack):undefined})),
    rack:coefficients(t.rack),channels:t.channels.filter(ch=>ch.length).map(ch=>ids.get(ch))
  }));
  return {frame,until,buses,master:coefficients(master),tracks:strips};
}

export function nativeWave(tracks,bits,{rate=RATE,frame=0,master=[],buses=[],until=mixDuration(tracks,buses),allowSilence=false}={}){
  tracks=tracks.map(playbackTrack);
  if(until<=frame||(!allowSilence&&!schedule(tracks,frame).some(c=>c.delay<until-frame)))
    throw Error('Choose an audible track to export');
  const depth=bits==='float'?32:bits;
  const frames=Math.max(1,Math.round((until-frame)*rate/RATE));
  const size=44+frames*depth/4;
  if(size>0xffffffff)throw Error('WAV exceeds 4 GB. Choose a shorter range or lower resolution.');
  const result={peak:0,size,frames};
  async function* blocks(){
    await serialize(async()=>{
      const plan=await prepare(tracks,frame,until,master,buses);
      await invoke('audio_mix_begin',{plan,rate,bits:depth});
    });
    let remaining=size;
    try{
      while(remaining>0){
        const packet=await invoke('audio_mix_read');
        if(packet.byteLength<=4||packet.byteLength>remaining+4)throw Error('Incomplete mix');
        result.peak=new DataView(packet).getFloat32(0,true);
        const part=new Uint8Array(packet,4);
        remaining-=part.byteLength;
        yield part;
      }
    }finally{await invoke('audio_mix_end')}
  }
  result.parts=blocks();
  return result;
}

export function nativePlay(tracks,frame,until,options,record,cancelled,failed,master=[],buses=[]){
  tracks=tracks.map(playbackTrack);
  return serialize(async()=>{
    const plan=await prepare(tracks,frame,until,master,buses,cancelled);
    if(!plan)return null;
    Object.assign(plan,{options,record});
    const rates=await invoke('audio_start',{plan});
    if(cancelled()){await invoke('audio_stop');return null}
    const stereo=[new Float32Array(1024),new Float32Array(1024)];
    const peaks=new Float32Array(tracks.length+buses.length);
    const meters=stereo.map(ch=>({getFloatTimeDomainData:out=>out.set(ch)}));
    const strips=tracks.map((_,i)=>{
      const taps=[{getFloatTimeDomainData:out=>{out.fill(0);out[0]=peaks[i]}}];
      return {tap:()=>taps};
    });
    let timer,stopping;
    const count=record?countFrames(options.click):0;
    const stream={
      remaining:count,
      inputMeters:new Float32Array(record?options.captureSources?.length??0:0),
      native:true,rates,frame,elapsed:0,inputPeak:0,meters,strips,
      busMeters:buses.map((_,i)=>[{getFloatTimeDomainData:out=>{out.fill(0);out[0]=peaks[tracks.length+i]}}]),
      stop(){
        if(!stopping){
          clearTimeout(timer);
          stopping=serialize(()=>record?finishTakeCommand('audio_stop'):invoke('audio_stop'));
        }
        return stopping;
      },
      update(index,key,value){
        if(!stopping)invoke('audio_adjust',{index,key,value}).catch(e=>{if(!stopping)failed(e)});
      }
    };
    async function poll(){
      try{
        const buf=await invoke('audio_status');
        if(stopping)return;
        const values=new Float32Array(buf),view=new DataView(buf);
        const clock=Number(view.getBigUint64(0,true));
        stream.elapsed=Math.max(0,clock-count);
        stream.remaining=Math.max(0,count-clock);
        stream.inputPeak=values[2];
        for(let i=0;i<1024;i++){
          stereo[0][i]=values[4+2*i];
          stereo[1][i]=values[5+2*i];
        }
        peaks.set(values.subarray(2052,2052+peaks.length));
        stream.inputMeters.set(values.subarray(2052+peaks.length));
        const flags=view.getUint32(12,true);
        stream.outputInterrupted=!!(flags&2);
        stream.complete=!!(flags&4);
        if(stream.complete)return;
        if(flags&1)throw Error('Audio device interrupted');
        timer=setTimeout(poll,20);
      }catch(e){if(!stopping)failed(e)}
    }
    timer=setTimeout(poll,0);
    return stream;
  });
}

const prefKey='studio-audio-options';
export function settings(){
  let saved;
  try{saved=JSON.parse(localStorage.getItem(prefKey))}catch{}
  return {mode:'auto',rate:0,inputChannel:0,outputChannel:0,input:'',output:'',buffer:0,stereo:false,overdub:true,correction:0,...saved,monitor:false};
}
export async function preferences(options){
  const d=document.querySelector('#audio-settings'),form=d.querySelector('form');
  const f=form.elements;
  d.returnValue='';
  const note=d.querySelector('output');
  const devices=await invoke('audio_devices').catch(e=>{
    note.textContent=String(e);
    return {inputs:[],outputs:[],host:'Native audio unavailable'};
  });
  for(const k of ['input','output']){
    const list=devices[k+'s'].map(d=>d.name??d);
    const names=Array.from(new Set(list));
    f[k].replaceChildren(new Option('System default',''),...names.map(s=>new Option(s,s)));
    if(options[k]&&!names.includes(options[k]))f[k].add(new Option(options[k]+' (unavailable)',options[k]));
  }
  for(const rate of [32000,44100,48000,88200,96000,176400,192000])f.rate.add(new Option(rate/1000+' kHz',rate));
  for(const key of ['input','output','buffer','mode','correction','rate'])f[key].value=options[key];
  for(const key of ['stereo','overdub','monitor'])f[key].checked=options[key];
  let initial=true;
  const sync=()=>{
    const warnings=[];
    for(const key of ['output','input']){
      const selector=f[key+'Channel'];
      const start=initial?options[key+'Channel']:Number(selector.value);
      const selected=f[key].value||devices[key];
      const spec=devices[key+'s'].find(d=>d.name===selected)?.channels;
      const count=spec&&Object.keys(spec).length
        ?(Number(f.rate.value)?spec[f.rate.value]??0:Math.max(...Object.values(spec))):2;
      const pair=key==='output'||f.stereo.checked;
      const choices=Math.max(0,count-(pair?1:0));
      selector.replaceChildren();
      for(let i=0;i<choices;i++)selector.add(new Option(pair?(i+1)+' + '+(i+2):'Input '+(i+1),i));
      if(!choices){
        selector.add(new Option('Unavailable',0));
        warnings.push('Check '+key+' channels or choose Auto.');
      }else if(start<choices)selector.value=start;
    }
    initial=false;
    const compat=f.mode.value==='web';
    d.querySelector('fieldset').disabled=compat;
    note.textContent=compat?'System playback and microphone. Recording pauses playback.':
      devices.host+' · '+(warnings.join(' ')||'48 kHz project · Device rates convert automatically. Use headphones for monitoring.');
  };
  for(const key of ['mode','rate','input','output','stereo'])f[key].onchange=sync;
  sync();
  return new Promise(resolve=>{
    d.onclose=()=>{
      if(d.returnValue!=='save')return resolve(options);
      const next={rate:Number(f.rate.value),inputChannel:Number(f.inputChannel.value),outputChannel:Number(f.outputChannel.value),
        mode:f.mode.value,input:f.input.value,output:f.output.value,buffer:Number(f.buffer.value),
        correction:f.correction.valueAsNumber,stereo:f.stereo.checked,overdub:f.overdub.checked,monitor:f.monitor.checked};
      try{localStorage.setItem(prefKey,JSON.stringify({...next,monitor:false}))}catch{}
      resolve(next);
    };
    d.showModal();
  });
}
