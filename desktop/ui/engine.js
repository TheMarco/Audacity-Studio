import {validRack} from './rack.js';
import {frozenHint} from './source-fx.js';
import {rebaseTakes} from './take-state.js';
import {spliceCurve} from './envelope.js';
import {RATE,clamp,makeTrack,audacityLevels,validGrid,validDuck} from './session.js';
import {attachCue} from './cues.js';
import {emptyRoute,validRouting} from './routing.js';
import {decodeWav,encodeWav,finiteSamples} from './wav.js';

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
  if(sampleRate!==RATE||channels.some(ch=>!ch.length||!finiteSamples(ch)))
    throw Error('The engine returned unusable audio');
  return channels;
}
export const floatWave=channels=>encodeWav(channels,RATE,'float');
export async function importNative(data,extension,preview=false){
  const {state,files}=await job({op:preview?'convert':'import',extension,float32:true},[data]);
  if(!files.length||(!preview&&files.length!==state.tracks?.length))
    throw Error('Missing audio tracks in engine response');
  return files.map(pcm);
}
// Translate a desktop pan to an editable Audacity balance. Only call this
// on the fresh offline render, never on the track's source samples. When
// reopening and re-exporting an Audacity track the conversion is already done.
export function projectPan(channels,pan,audacityMix){
  if(audacityMix)return pan;
  if(channels.length===1){
    // Keep mono. Render the louder side's level and balance down the other.
    const angle=(1-Math.abs(pan))*Math.PI/4,level=Math.cos(angle);
    const mono=channels[0];
    for(let i=0;i<mono.length;i++)mono[i]*=level;
    return Math.sign(pan)*(1-Math.sin(angle)/level);
  }
  if(!pan)return 0;
  // Web Audio also mixes part of the opposite channel into the louder side.
  const angle=Math.abs(pan)*Math.PI/2,fold=Math.sin(angle);
  const louder=channels[pan<0?0:1],other=channels[pan<0?1:0];
  for(let i=0;i<louder.length;i++)louder[i]+=fold*other[i];
  return Math.sign(pan)*(1-Math.cos(angle));
}

// The underlying track is rendered once, from timeline zero. Retain clip
// boundaries only where doing so cannot throw away audible tails or double
// an overlap. Otherwise return an empty layout for a single complete stem.
export function renderedLayout(channels,clips){
  const ordered=clips.map(({at,frames})=>({at,frames})).sort((a,b)=>a.at-b.at);
  const hasAudio=(a,b)=>a<b&&channels.some(ch=>ch.subarray(a,b).some(v=>Math.abs(v)>1e-7));
  let last=0;
  for(const {at,frames} of ordered){
    if(!Number.isSafeInteger(at)||!Number.isSafeInteger(frames)||frames<=0||
      at<last||at+frames>channels[0].length||hasAudio(last,at))return [];
    last=at+frames;
  }
  return hasAudio(last,channels[0].length)?[]:ordered;
}
export async function importProject(data,extension,chooseMaster){
  const load=masterMode=>job({op:'project',extension,float32:true,separate:true,masterMode},[data]);
  let {files,state}=await load('ask');
  if(state.masterEffects?.length){
    const mode=await chooseMaster(state.masterEffects);
    if(mode!=='mix'&&mode!=='tracks')return null;
    ({files,state}=await load(mode));
  }
  return readRenderedProject(state,files);
}

// AUP3 interchange carries the compatible, visible timeline. Each rendered
// track starts at zero, so its file offsets equal timeline frame positions.
export function readRenderedProject(state,files){
  if(!state.tracks?.length||files.length!==state.tracks.filter(t=>!t.empty).length)
    throw Error('Project has missing audio tracks.');
  let index=0;
  const warnings=new Set(),anchors=new Map();
  const buses=state.buses?JSON.parse(state.buses):[];
  const tracks=state.tracks.map(track=>{
    const channels=track.empty?Array.from({length:track.channels===2?2:1},()=>new Float32Array()):pcm(files[index++]);
    const t=makeTrack(track.name.slice(0,512),channels);
    const ordered=[...(track.clips||[])].sort((a,b)=>a.start-b.start);
    const clips=renderedLayout(channels,ordered.map(c=>{
      const at=Math.round(c.start*RATE);
      return {at,frames:Math.round(c.end*RATE)-at};
    }));
    if(track.empty)t.clips=[];
    if(clips.length)t.clips=clips.map(({at,frames},i)=>{
      const c=ordered[i],part={start:at,at,frames,first:at,last:at+frames};
      if(c.name)part.label=c.name.slice(0,512);
      if(c.sourceName)part.sourceName=c.sourceName.slice(0,1024);
      if(c.timeLocked)part.locked=true;
      if(c.muted&&track.editableMute)part.muted=true;
      if(c.clipRack&&track.editableClipRack){
        const rack=JSON.parse(c.clipRack);
        if(!Array.isArray(rack.slots)||!validRack(rack.slots)||typeof rack.bypass!=='boolean')
          throw Error('Check the clip effects on '+track.name+'.');
        part.rack=rack.slots;
        part.bypass=rack.bypass;
      }
      if(Number.isSafeInteger(c.groupId)&&c.groupId>0)part.group=c.groupId;
      if(c.loopCell&&part.group)part.loopCell=true;
      if(c.colorIndex!=null&&(c.inheritsTrackColor===false||c.colorIndex!==track.colorIndex))
        part.color=c.colorIndex;
      if(c.cueSource){
        if(!anchors.has(c.cueSource))anchors.set(c.cueSource,[]);
        anchors.get(c.cueSource).push(part);
      }
      return part;
    });
    if(ordered.some(c=>c.clipRack)){
      if(track.editableClipRack&&!clips.length)
        throw Error('The clip effects on '+track.name+' could not be isolated. Open a master mix instead.');
      if(!track.editableClipRack)warnings.add('Some clip effects are rendered into track audio.');
    }
    if(!clips.length&&track.editableMute&&ordered.some(c=>c.muted))
      throw Error('The muted clips on '+track.name+' could not be isolated. Export a mix from the original project.');
    if(ordered.some(c=>c.muted)&&!track.editableMute)warnings.add('Some muted clips are rendered as silence.');
    if(ordered.some(c=>c.takeFolders))warnings.add('Only the chosen takes are included.');
    if(track.extraTail>0)t.extraTail=track.extraTail;
    if(track.voiceKey)t.voiceKey=track.voiceKey;
    if(track.duck){
      if(!validDuck(track.duck))throw Error('The music ducking on '+track.name+' could not be restored. Open a mix instead.');
      t.duck=track.duck;
    }else if(track.duckSettings)warnings.add('Some music ducking is rendered into track audio.');
    if(track.route)t.route={...emptyRoute(),...JSON.parse(track.route)};
    if(track.colorIndex!=null)t.color=track.colorIndex;
    return {...t,gain:clamp(track.gainDb,...audacityLevels),pan:track.pan,audacityMix:true,mute:track.mute,solo:track.solo};
  });
  if(!validRouting(buses,tracks))throw Error('This project contains unsupported mix routing.');
  const markers=(state.markers||[]).map(({title,t0,t1,cueKind,cueMode,cueSource})=>{
    const marker={title:String(title).slice(0,4096),t0:clamp(t0,0,86400),t1:clamp(Math.max(t0,t1),0,86400)};
    if(cueKind>=1&&cueKind<=4)marker.kind=cueKind;
    if(cueMode===2){
      const start=Math.round(marker.t0*RATE),end=Math.round(marker.t1*RATE);
      const clip=anchors.get(cueSource)?.find(c=>start>=c.at&&start<c.at+c.frames&&end<=c.at+c.frames);
      if(clip){
        const linked=attachCue(marker,clip);
        clip.cueKey=linked.clip.cueKey;
        return linked.marker;
      }
      warnings.add('Some clip notes are pinned at their current time.');
    }
    if(cueMode>0)marker.pinned=true;
    return marker;
  });
  const grid={mode:'musical',bpm:state.tempo,beats:state.beats,unit:state.unit,division:'1/4',triplet:false};
  return {tracks,markers,buses,grid:validGrid(grid)?grid:undefined,warning:[...warnings].join(' ')};
}
export function clipAudio(track,c){
  return track.channels.map(ch=>ch.subarray(c.start,c.start+c.frames));
}
// Slip edits still need the source outside visible clips. Splice in source
// order, detaching just the edited clip if another clip uses its samples.
export function replaceClip(track,index,processed,region=null){
  if(track.sourceFX)throw Error(frozenHint);
  if(!track.clips[index]||processed.length!==track.channels.length||!processed[0]?.length||
    processed.some(ch=>ch.length!==processed[0].length||!finiteSamples(ch)))
    throw Error('The effect did not return compatible audio');
  const target=track.clips[index],frames=processed[0].length;
  if(target.locked&&frames!==target.frames)throw Error('Unlock this clip before changing its duration.');
  if(target.at+frames>86400*RATE)throw Error('The result exceeds the timeline length');
  const shared=track.clips.some((c,i)=>i!==index&&c.start<target.start+target.frames&&target.start<c.start+c.frames);
  const start=shared?track.channels[0].length:target.start;
  const end=shared?start:start+target.frames;
  const delta=frames-(end-start);
  const clips=track.clips.map((c,i)=>{
    const next=i===index?{...c,start,frames}:{...c,start:c.start>=end?c.start+delta:c.start};
    if(i===index&&shared){
      next.first=start;next.last=start+frames;
    }else if(shared){
      // The processed copy starts at the old end of the lane. Clips with
      // implicit bounds may still extend to that point, never past it.
      next.last??=start;
    }else{
      if(c.first!==undefined&&c.first>=end)next.first=c.first+delta;
      if(c.last!==undefined&&c.last>=end)next.last=c.last+delta;
    }
    if(c.takes){
      if(i===index)rebaseTakes(c,next,frames-target.frames,region?.start??0,region?.end??target.frames);
      else rebaseTakes(c,next);
    }
    return next;
  });
  const channels=track.channels.map((ch,k)=>{
    const next=new Float32Array(ch.length+delta);
    next.set(ch.subarray(0,start));
    next.set(processed[k],start);
    next.set(ch.subarray(end),start+frames);
    return next;
  });
  return {...track,clips,channels};
}
// Ranges are clip-relative, end-exclusive frames. Rejoin the untouched head
// and tail before committing a single undo step, even for length-changing FX.
export function replaceRange(track,index,range,changed,pasted){
  if(!range)return replaceClip(track,index,changed);
  const {start,end}=range;
  const clip=track.clips[index];
  if(!Number.isSafeInteger(start)||!Number.isSafeInteger(end)||
    !(0<=start && start<=end && end<=clip.frames) || changed.length!==track.channels.length)
    throw Error('Invalid clip selection');
  const curve=spliceCurve(clip,start,end,changed[0].length,pasted);
  const result=replaceClip(track,index,clipAudio(track,clip).map((source,i)=>{
    const out=new Float32Array(source.length-(end-start)+changed[i].length);
    out.set(source.subarray(0,start));
    out.set(changed[i],start);
    out.set(source.subarray(end),start+changed[i].length);
    return out;
  }),range);
  if(curve)result.clips[index].curve=curve;
  else delete result.clips[index].curve;
  return result;
}
export function processing(track,clip,parent=clip){
  const channels=clipAudio(track,clip);
  let wave;
  const source=()=>[wave??=floatWave(channels)];
  const effect=async args=>pcm((await job({op:'effect',...args,float32:true},source())).files[0]);
  // Repair interpolates from up to twice the selection length on each side.
  // Keep this window inside the clicked clip, even after a split or a trim.
  const before=Math.min(256,clip.start-parent.start);
  const after=Math.min(256,parent.start+parent.frames-clip.start-clip.frames);
  const repairError=clip.frames<1||clip.frames>128||before<0||after<0||before+after===0
    ?'Zoom in and select 1 to 128 damaged samples. Leave clean audio on at least one side.':'';
  async function repair(){
    if(repairError)throw Error(repairError);
    const frames=before+clip.frames+after;
    const input=floatWave(clipAudio(track,{start:clip.start-before,frames}));
    const {files}=await job({op:'effect',plugin:'builtin:Repair',float32:true,
      t0:before/RATE,t1:(before+clip.frames)/RATE},[input]);
    const output=pcm(files[0]);
    if(output.length!==channels.length||output.some(ch=>ch.length!==frames))
      throw Error('Repair returned an incompatible audio range.');
    return output.map(ch=>ch.slice(before,before+clip.frames));
  }
  const base={name:track.name,channels,rate:RATE};
  return {
    effects:{...base,repairError,
      clipping:async()=>(await job({op:'clipping'},source())).state,
      denoise:async(params,print)=>pcm((await job({op:'denoise',params,float32:true},[source()[0],print])).files[0]),
      catalog:async()=>(await job({op:'effects'})).state,
      parameters:async plugin=>(await job({op:'parameters',plugin})).state,
      loudness:async()=>(await job({op:'loudness'},source())).state,
      apply:(plugin,params)=>plugin==='builtin:Repair'?repair():effect({plugin,params})},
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
