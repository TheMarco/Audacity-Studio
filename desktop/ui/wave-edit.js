import {replaceClip,replaceRange,clipAudio} from './engine.js';
import {crop,spliceCurve} from './envelope.js';
import {clipOrigin,rebaseTakes} from './take-state.js';
import {frozenHint} from './source-fx.js';
import {finiteSamples} from './wav.js';
import {RATE,db,makeTrack,split,withClips} from './session.js';

// Copy the visible samples and the immutable recordings for this
// passage. Folder offsets are relative to the source, including trims.
export function copyPassage(t,index,range){
  const clip=t.clips[index],{start,end}=range??{start:0,end:clip.frames};
  const copy=makeTrack(t.name,t.channels.map(c=>c.slice(clip.start+start,clip.start+end)),clip.at+start);
  if(t.audacityMix)copy.audacityMix=true;
  const {label,sourceName,color,rack,bypass,muted}=clip;
  const next=copy.clips[0];
  Object.assign(next,{label,sourceName,color,rack,bypass,muted},crop(clip.curve,start/clip.frames,end/clip.frames));
  const folders=clip.takes?.flatMap(f=>{
    const offset=f.offset-clipOrigin(clip)-start;
    if((start||end<clip.frames)&&!f.detached&&(offset>=next.frames||offset+f.frames<=0))return [];
    return [{...f,offset,cuts:f.cuts.map(pair=>pair.slice())}];
  });
  if(folders?.length)next.takes=folders;
  return copy;
}

// Unlike a timeline lift this edits just the clip on the clipboard.
// Other clips, including overlaps on the same lane, keep their audio.
export function liftClip(track,index,range,inserted=0){
  const c=track.clips[index];
  if(c.locked)throw Error('Unlock this clip before cutting audio.');
  const {start,end}=range??{start:0,end:c.frames};
  const left=c.at+start,right=c.at+end;
  if(inserted&&c.at+inserted+c.frames-(end-start)>86400*RATE)throw Error('Insert exceeds the session length.');
  const clips=track.clips.flatMap((other,i)=>{
    if(i!==index){
      if(!inserted||other.at+other.frames<=left)return [other];
      if(other.at<right)throw Error('Paste crosses an overlapping clip. Paste on a new track.');
      const at=other.at+inserted-(end-start);
      if(other.locked&&at!==other.at)throw Error('A later clip is locked. Unlock it before shifting audio.');
      if(at+other.frames>86400*RATE)throw Error('Insert exceeds the session length.');
      return [{...other,at}];
    }
    const parts=[];
    if(start)parts.push(split(c,left)[0]);
    if(end<c.frames){
      const tail=end?split(c,right)[1]:c;
      parts.push(inserted?{...tail,at:left+inserted}:tail);
    }
    return parts;
  });
  return withClips(track,clips);
}

export function mergedRanges(spans){
  const result=[];
  for(const {start,end} of [...spans].sort((a,b)=>a.start-b.start)){
    if(!Number.isSafeInteger(start)||!Number.isSafeInteger(end)||start<0||start>=end)throw Error('Invalid audio selection.');
    const last=result.at(-1);
    if(last&&last.end>=start)last.end=Math.max(last.end,end);
    else result.push({start,end});
  }
  return result;
}
export function rangeGain(track,index,ranges,gain,channel=-1){
  const c=track.clips[index];
  if(!ranges.length||!Number.isFinite(gain)||gain<0||gain>64||channel>=track.channels.length)throw Error('Check gain and channel.');
  const ordered=mergedRanges(ranges);
  if(ordered.at(-1).end>c.frames)throw Error('Selection extends beyond the clip.');
  const pcm=clipAudio(track,c).map((samples,i)=>{
    if(channel!==-1&&channel!==i)return samples;
    const copy=samples.slice();
    for(const {start,end} of ordered)for(let j=start;j<end;j++)copy[j]*=gain;
    return copy;
  });
  return replaceClip(track,index,pcm);
}
export function previewRanges(track,index,ranges){
  const c=track.clips[index];
  let at=0;
  const clips=mergedRanges(ranges).map(({start,end})=>{
    const result={...c,at,start:c.start+start,frames:end-start,...crop(c.curve,start/c.frames,end/c.frames)};
    at+=end-start;return result;
  });
  return {...track,clips,mute:false,solo:false};
}

export function isolatedTrack(track,channel){
  if(channel<0)return track;
  if(!track.channels[channel])throw Error('Choose an available channel.');
  return {...track,channels:[track.channels[channel]],name:track.name+(channel?' · Right channel':' · Left channel')};
}
export function replaceChannel(track,index,range,changed,channel){
  if(channel<0)return replaceRange(track,index,range,changed);
  const c=track.clips[index];
  const first=range?.start??0,end=range?.end??c.frames;
  if(changed.length!==1||changed[0].length!==end-first||track.channels.length!==2)
    throw Error('Processing one channel must keep the exact length. Choose Both for duration changes.');
  const audio=clipAudio(track,c).map((ch,i)=>i===channel?changed[0]:ch.subarray(first,end));
  return replaceRange(track,index,range,audio);
}

// Advance through the envelope once for a whole passage, instead of
// rescanning up to 256 automation points at every sample.
function readEnvelope(clip){
  const points=clip.curve;
  if(!points)return ()=>1;
  let i=1;
  return frame=>{
    const x=frame/clip.frames;
    while(i<points.length-1&&points[i][0]<x)i++;
    const a=points[i-1],b=points[i];
    return a[1]+(b[1]-a[1])*(x-a[0])/(b[0]-a[0]);
  };
}

// A normal Waveform paste changes the timeline length by the *net*
// difference. Validate every move before allocating or publishing new PCM.
export function pasteSelection(track,index,range,channels,origin){
  const c=track.clips[index],delta=channels[0].length-(range.end-range.start);
  if(!delta)return replaceRange(track,index,range,channels,origin);
  const boundary=c.at+range.end;
  const later=track.clips.map((other,i)=>{
    if(i===index||other.at+other.frames<=c.at+range.start)return false;
    if(other.at<boundary)throw Error('Paste crosses an overlapping clip. Move the overlap or paste on a new track.');
    if(other.locked)throw Error('A later clip is locked. Unlock it before shifting audio.');
    if(other.at+other.frames+delta>86400*RATE)throw Error('Insert exceeds the session length.');
    return true;
  });
  const next=replaceRange(track,index,range,channels,origin);
  next.clips=next.clips.map((clip,i)=>later[i]?{...clip,at:clip.at+delta}:clip);
  return next;
}

// Apply one continuous overlay over several clips. Preserve their boundaries,
// their clip FX and all hidden audio outside the edit. Allocate each channel
// once, even when the passage contains many short cuts.
function overlayClips(track,parts,at,channels,origin,bed,mix){
  if(track.sourceFX)throw Error(frozenHint);
  const length=origin.frames,until=at+length,size=track.channels[0].length;
  const clips=track.clips.map(c=>({...c,first:c.first??0,last:c.last??size}));
  const shared=new Set();
  let farthest;
  for(const c of track.clips.slice().sort((a,b)=>a.start-b.start)){
    if(farthest&&c.start<farthest.start+farthest.frames){shared.add(farthest);shared.add(c)}
    if(!farthest||c.start+c.frames>farthest.start+farthest.frames)farthest=c;
  }
  let cursor=at,total=size;
  const edits=[];
  for(const [index,c] of parts){
    const start=Math.max(at,c.at),end=Math.min(until,c.at+c.frames);
    if(start<cursor)throw Error('This passage contains overlapping clips. Paste on a separate track or resolve the overlap first.');
    if(c.locked)throw Error('Unlock the clips in the paste range first.');
    if(c.muted)throw Error('Unmute the clips in the paste range first.');
    if(cursor<start)addGap(cursor,start);
    const next=clips[index],offset=start-c.at;
    if(shared.has(c)){
      next.first=next.start=total;
      next.last=total+=c.frames;
      rebaseTakes(c,next);
    }
    const curve=mix?{}:crop(origin.curve,(start-at)/length,(end-at)/length);
    next.curve=spliceCurve(c,offset,end-c.at,end-start,curve);
    edits.push({c,next,start,end,offset});
    cursor=end;
  }
  if(cursor<until)addGap(cursor,until);
  function addGap(start,end){
    const next={at:start,first:total,start:total,frames:end-start,last:total+end-start,
      ...(!mix?crop(origin.curve,(start-at)/length,(end-at)/length):{})};
    total+=next.frames;
    clips.push(next);
    edits.push({next,start,end,offset:0});
  }
  const result=track.channels.map((source,i)=>{
    const out=new Float32Array(total);
    out.set(source);
    for(const {c,next,start,end,offset} of edits){
      if(c&&shared.has(c))out.set(source.subarray(c.start,c.start+c.frames),next.start);
      const existing=c&&mix?readEnvelope(c):null;
      for(let j=0;j<end-start;j++){
        let x=channels[i][start-at+j];
        if(existing)x+=source[c.start+offset+j]*bed*existing(offset+j);
        out[next.start+offset+j]=x;
      }
    }
    if(!finiteSamples(out))throw Error('The mix exceeds the supported sample range.');
    return out;
  });
  return {...track,clips,channels:result};
}

export function specialPaste(track,index,offset,source,{mode,sourceDB=0,bedDB=0,convert=false}){
  const clip=track.clips[index],origin=source.clips[0],length=origin.frames,count=track.channels.length;
  if(!Number.isSafeInteger(offset)||offset<0||offset>clip.frames)throw Error('Place the cursor in the destination clip.');
  if(!['insert','overwrite','mix'].includes(mode)||![sourceDB,bedDB].every(n=>Number.isFinite(n)&&n>=-60&&n<=12))
    throw Error('Choose the paste behavior and levels.');
  if(origin.muted)throw Error('The copied audio is muted. Use Paste to keep it muted or unmute the clip and copy again.');
  if(clip.muted)throw Error('Unmute the destination clip before using Paste Special.');
  if(count!==source.channels.length&&!convert)throw Error('Enable channel conversion before pasting.');
  const at=clip.at+offset,mix=mode==='mix';
  if(at+length>86400*RATE)throw Error('Paste exceeds the session length.');
  const parts=mode==='insert'?[]:track.clips.map((c,i)=>[i,c])
    .filter(([,c])=>at<c.at+c.frames&&c.at<at+length).sort((a,b)=>a[1].at-b[1].at);
  const across=parts.some(([i])=>i!==index);
  const removed=mode==='insert'?0:Math.min(length,clip.frames-offset);
  const audio=clipAudio(source,origin);
  const src=sourceDB===-60?0:db(sourceDB),bed=bedDB===-60?0:db(bedDB);
  const channels=clipAudio(track,clip).map((ch,i)=>{
    const mixed=new Float32Array(length),incoming=readEnvelope(origin),existing=readEnvelope(clip);
    for(let f=0;f<length;f++){
      let x=audio.length===2&&count===1?(audio[0][f]+audio[1][f])*.5:audio[i%audio.length][f];
      x*=src;
      if(mix){
        x*=incoming(f);
        if(!across&&f<removed)x+=ch[offset+f]*bed*existing(offset+f);
      }
      mixed[f]=x;
    }
    return mixed;
  });
  const range={start:offset,end:offset+removed};
  if(mode==='insert')return pasteSelection(track,index,range,channels,origin);
  if(across)return overlayClips(track,parts,at,channels,origin,bed,mix);
  // Mix bakes each source's own gain into just the overlap. A unity
  // segment prevents the destination envelope attenuating the sum again.
  return replaceRange(track,index,range,channels,mix?{}:origin);
}

export async function pasteView({track,index,offset,source,dialog}){
  const el=id=>document.getElementById('paste-'+id),origin=source.clips[0],clip=track.clips[index];
  const different=source.channels.length!==track.channels.length;
  const show=()=>{
    const mode=el('mode').value;
    const total=track.clips.reduce((end,c)=>Math.max(end,c.at+c.frames),0);
    const result=mode==='insert'?total+origin.frames:Math.max(total,clip.at+offset+origin.frames);
    el('bed').parentElement.hidden=mode!=='mix';
    el('convert').parentElement.hidden=!different;
    el('details').textContent=track.name+' · '+track.channels.length+' ch · '+RATE+' Hz · Clipboard '+(origin.frames/RATE).toFixed(3)+' s · Track end '+(total/RATE).toFixed(3)+' → '+(result/RATE).toFixed(3)+' s';
    el('apply').disabled=different&&!el('convert').checked;
  };
  el('convert').checked=false;
  el('mode').onchange=el('convert').onchange=show;show();
  if(await dialog('#paste-dialog')!=='apply')return;
  const mode=el('mode').value;
  const next=specialPaste(track,index,offset,source,{mode,sourceDB:el('source').valueAsNumber,bedDB:el('bed').valueAsNumber,convert:el('convert').checked});
  const end=mode==='insert'?offset:Math.min(clip.frames,offset+origin.frames);
  const range={start:offset,end};
  if(mode==='overwrite')range.overwriteEnd=clip.at+offset+origin.frames;
  return {next,range,mode:mode==='mix'?'mix':'splice'};
}
