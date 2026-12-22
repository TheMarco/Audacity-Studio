import {RATE,clamp,makeTrack} from './session.js';
import {decodeWav,encodeWav} from './wav.js';

// Header (little-endian length + JSON), followed by raw media buffers. Tauri
// sends this as one binary message instead of millions of JSON sample values.
export function jobRequest(options,files=[]){
  const header=new TextEncoder().encode(JSON.stringify({...options,sizes:files.map(b=>b.byteLength)}));
  const bytes=new Uint8Array(4+header.length+files.reduce((sum,b)=>sum+b.byteLength,0));
  new DataView(bytes.buffer).setUint32(0,header.length,true);
  bytes.set(header,4);
  let offset=4+header.length;
  for(const file of files){
    bytes.set(new Uint8Array(file),offset);
    offset+=file.byteLength;
  }
  return bytes;
}
export function jobResult(data){
  const view=new DataView(data);
  let pos=4+view.getUint32(0,true);
  if(pos>data.byteLength)throw Error('Incomplete engine response');
  const state=JSON.parse(new TextDecoder().decode(new Uint8Array(data,4,pos-4)));
  const files=[];
  while(pos<data.byteLength){
    const size=view.getUint32(pos,true);
    pos+=4;
    if(size===0||pos+size>data.byteLength)throw Error('Incomplete audio from the engine');
    files.push(data.slice(pos,pos+size));pos+=size;
  }
  return {state,files};
}
export async function job(request,files){
  const invoke=globalThis.__TAURI__?.core?.invoke;
  if(!invoke)throw Error('Use the desktop app for this operation.');
  try{return jobResult(await invoke('engine_job',jobRequest(request,files)))}
  catch(e){throw e instanceof Error?e:new Error(String(e))}
}
function pcm(file){
  const {channels,sampleRate}=decodeWav(file);
  if(sampleRate!==RATE||channels.some(ch=>!ch.length||!ch.every(Number.isFinite)))
    throw Error('The engine returned unusable audio');
  return channels;
}
export const floatWave=channels=>encodeWav(channels,RATE,'float');
export async function importNative(data,extension){
  const {files}=await job({op:'convert',extension,float32:true},[data]);
  return pcm(files[0]);
}
export async function importProject(data,extension){
  const {files,state}=await job({op:'project',extension,float32:true,separate:true},[data]);
  if(!files.length||files.length!==state.tracks?.length)throw Error('Project has no readable tracks');
  return files.map((file,i)=>{
    const track=state.tracks[i];
    const t=makeTrack(track.name.slice(0,512),pcm(file));
    return {...t,gain:clamp(track.gainDb,-60,12),pan:track.pan,mute:track.mute,solo:track.solo};
  });
}
export function clipAudio(track,c){
  return track.channels.map(ch=>ch.subarray(c.start,c.start+c.frames));
}
// A split clip can share its original samples with any number of other clips.
// Process a private copy and rebuild the track's sample ranges on commit.
export function replaceClip(track,index,processed){
  if(!track.clips[index]||processed.length!==track.channels.length||!processed[0]?.length||
    processed.some(ch=>ch.length!==processed[0].length||!ch.every(Number.isFinite)))
    throw Error('The effect did not return compatible audio');
  const frames=processed[0].length;
  if(track.clips[index].at+frames>86400*RATE)throw Error('The result exceeds the timeline length');
  let size=0;
  const clips=track.clips.map((clip,i)=>{
    const c={...clip,start:size,frames:i===index?frames:clip.frames};size+=c.frames;return c;
  });
  const channels=track.channels.map((ch,k)=>{
    const next=new Float32Array(size);
    track.clips.forEach((c,i)=>next.set(i===index?processed[k]:ch.subarray(c.start,c.start+c.frames),clips[i].start));
    return next;
  });
  return {...track,clips,channels};
}
// Ranges are clip-relative, end-exclusive frames. Rejoin the untouched head
// and tail before committing a single undo step, even for length-changing FX.
export function replaceRange(track,index,range,changed){
  if(!range)return replaceClip(track,index,changed);
  const {start,end}=range;
  const clip=track.clips[index];
  if(!(0<=start && start<end && end<=clip.frames) || changed.length!==track.channels.length)
    throw Error('Invalid clip selection');
  return replaceClip(track,index,clipAudio(track,clip).map((source,i)=>{
    const out=new Float32Array(source.length-(end-start)+changed[i].length);
    out.set(source.subarray(0,start));
    out.set(changed[i],start);
    out.set(source.subarray(end),start+changed[i].length);
    return out;
  }));
}
export function processing(track,clip){
  const channels=clipAudio(track,clip);
  let wave;
  const source=()=>[wave??=floatWave(channels)];
  const effect=async args=>pcm((await job({op:'effect',...args,float32:true},source())).files[0]);
  const base={name:track.name,channels,rate:RATE};
  return {
    effects:{...base,
      catalog:async()=>(await job({op:'effects'})).state,
      parameters:async plugin=>(await job({op:'parameters',plugin})).state,
      loudness:async()=>(await job({op:'loudness'},source())).state,
      apply:(plugin,params)=>effect({plugin,params})},
    spectrum:{...base,apply:async({start,end,low,high,gain})=>{
      const audio=await effect({plugin:gain<=-96?'nyquist:spectral-delete':'nyquist:SpectralEditParametricEQ',
        params:gain<=-96?{}:{'CONTROL-GAIN':gain},t0:start/RATE,t1:end/RATE,low,high});
      if(audio[0].length!==clip.frames)throw Error('Spectral repair changed clip length');
      // Keep samples outside the selected time range bit-for-bit intact.
      return channels.map((ch,i)=>{
        const out=ch.slice();out.set(audio[i].subarray(start,end),start);return out;
      });
    }}
  };
}
