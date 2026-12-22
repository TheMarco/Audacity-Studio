import {coefficients} from './rack.js';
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
export function readTake(buffer,at){
  const bytes=new DataView(buffer);
  const n=bytes.getUint32(0,true), delay=bytes.getUint32(4,true);
  const length=(buffer.byteLength-12)/(n*4);
  if(![1,2].includes(n)||!Number.isInteger(length)||length<=0)throw Error('Incomplete input recording');
  const pcm=Array.from({length:n},()=>new Float32Array(length));
  for(let i=0,p=12;i<length;i++)for(const ch of pcm){
    const x=bytes.getFloat32(p,true); p+=4;
    ch[i]=Number.isFinite(x)?x:0;
  }
  return {channels:pcm,at:at+delay,interrupted:!!bytes.getUint32(8,true)};
}
export function nativePlay(tracks,frame,until,options,record,cancelled,failed,master=[]){
  return serialize(async()=>{
    if(cancelled())return null;
    await retain(tracks.flatMap(t=>t.channels));
    for(const track of tracks)for(const ch of track.channels){
      if(cancelled())return null;
      if(ids.has(ch))continue;
      const packet=new Uint8Array(ch.byteLength+4);
      const id=++nextId;
      new DataView(packet.buffer).setUint32(0,id,true);
      packet.set(new Uint8Array(ch.buffer,ch.byteOffset,ch.byteLength),4);
      await invoke('audio_source',packet);
      ids.set(ch,id);
    }
    if(cancelled())return null;
    const plan={frame,until,options,record,master:coefficients(master),tracks:tracks.map(t=>({...t,rack:coefficients(t.rack),channels:t.channels.map(ch=>ids.get(ch))}))};
    await invoke('audio_start',{plan});
    if(cancelled()){await invoke('audio_stop');return null}
    const stereo=[new Float32Array(1024),new Float32Array(1024)];
    const peaks=new Float32Array(tracks.length);
    const meters=stereo.map(ch=>({getFloatTimeDomainData:out=>out.set(ch)}));
    const strips=tracks.map((_,i)=>{
      const taps=[{getFloatTimeDomainData:out=>{out.fill(0);out[0]=peaks[i]}}];
      return {tap:()=>taps};
    });
    let timer,stopping;
    const stream={
      native:true,frame,elapsed:0,inputPeak:0,meters,strips,
      stop(){
        if(!stopping){
          clearTimeout(timer);
          stopping=serialize(()=>invoke('audio_stop'));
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
        stream.elapsed=Number(view.getBigUint64(0,true));
        stream.inputPeak=values[2];
        for(let i=0;i<1024;i++){
          stereo[0][i]=values[4+2*i];
          stereo[1][i]=values[5+2*i];
        }
        peaks.set(values.subarray(2052));
        if(view.getUint32(12,true))throw Error('Audio device interrupted');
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
  return {mode:'auto',input:'',output:'',buffer:0,stereo:false,overdub:true,correction:0,...saved,monitor:false};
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
    const list=devices[k+'s'];
    const names=Array.from(new Set(list));
    f[k].replaceChildren(new Option('System default',''),...names.map(s=>new Option(s,s)));
    if(options[k]&&!names.includes(options[k]))f[k].add(new Option(options[k]+' (unavailable)',options[k]));
  }
  for(const key of ['input','output','buffer','mode','correction'])f[key].value=options[key];
  for(const key of ['stereo','overdub','monitor'])f[key].checked=options[key];
  const sync=()=>{
    const compat=f.mode.value==='web';
    d.querySelector('fieldset').disabled=compat;
    note.textContent=compat?'System playback and microphone. Recording pauses playback.':
      devices.host+' · 48 kHz · Use headphones for overdubbing. Monitoring sends your input to the output.';
  };
  f.mode.onchange=sync;sync();
  return new Promise(resolve=>{
    d.onclose=()=>{
      if(d.returnValue!=='save')return resolve(options);
      const next={mode:f.mode.value,input:f.input.value,output:f.output.value,buffer:Number(f.buffer.value),
        correction:f.correction.valueAsNumber,stereo:f.stereo.checked,overdub:f.overdub.checked,monitor:f.monitor.checked};
      try{localStorage.setItem(prefKey,JSON.stringify({...next,monitor:false}))}catch{}
      resolve(next);
    };
    d.showModal();
  });
}
