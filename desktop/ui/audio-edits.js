import {RATE,makeTrack} from './session.js';
import {crop} from './envelope.js';
import {clipAudio,replaceRange} from './engine.js';
import {frozenHint} from './source-fx.js';
import {runLocal} from './local-worker.js';
import {finiteSamples} from './wav.js';

export function audioTarget(tracks,index,clipIndex,selection){
  const track=tracks[index],clip=track?.clips[clipIndex];
  if(!clip)throw Error('Select an audio clip first.');
  if(track.sourceFX)throw Error(frozenHint);
  const {start,end}=selection??{start:0,end:clip.frames};
  if(!Number.isInteger(start)||!Number.isInteger(end)||start<0||start>=end||end>clip.frames)
    throw Error('Choose audio inside a single clip.');
  const at=clip.at+start,frames=end-start;
  function region(i,j){
    const track=tracks[i],clip=track.clips[j];
    const first=at-clip.at;
    return {track,clip,index:i,clipIndex:j,range:{start:first,end:first+frames},
      channels:clipAudio(track,{start:clip.start+first,frames})};
  }
  const others=[];
  tracks.forEach((t,i)=>{
    if(i===index||t.sourceFX)return;
    const covering=t.clips.flatMap((c,j)=>c.at<=at&&c.at+c.frames>=at+frames?[j]:[]);
    if(covering.length===1)others.push(region(i,covering[0]));
  });
  return {focus:region(index,clipIndex),others,at,frames,previewFrames:Math.min(frames,12*RATE),
    selection:start>0||end<clip.frames};
}

export function defaults(tool,grid={}){
  const division=Number(grid.division?.split('/')[1]);
  const base=[4,8,16,32].includes(division)?division:8;
  return {tool,quality:'fast',amount:({timing:.75,speech:.85,clarity:.85})[tool]??1,
    room:0,wind:0,threshold:.95,bpm:grid.bpm??120,anchor:'project',autoTempo:false,
    division:grid.triplet&&[8,16].includes(base)?base*1.5:base,
    window:70,swing:50,sensitivity:.5,port:8188};
}

export function workflowOutputCount(text){
  const doc=JSON.parse(text),nodes=Object.values(doc?.prompt??doc??{});
  const sinks=nodes.filter(n=>['SaveAudio','SaveAudioAdvanced'].includes(n?.class_type));
  if(nodes.filter(n=>n?.class_type==='LoadAudio').length!==1||!sinks.length||sinks.length>12)
    throw Error('Choose an API workflow with one Load Audio and 1–12 Save Audio nodes.');
  if(sinks.some(n=>n.class_type==='SaveAudioAdvanced'&&n.inputs?.format!=='flac'))
    throw Error('Set each Save Audio (Advanced) node to FLAC.');
  return sinks.length;
}

function stemLayout(report,count){
  const names=report?.stemNames,widths=report?.stemChannels;
  if(!Array.isArray(names)||names.length!==count||!Array.isArray(widths)||widths.length!==count||
      names.some(n=>typeof n!=='string'||!n.trim())||widths.some(n=>n!==1&&n!==2))
    throw Error('Incomplete workflow outputs. No tracks were added.');
  return names.map((name,i)=>({name,channels:widths[i]}));
}

export async function renderEdit(target,settings,linked,reference,preview,io){
  const {focus,others,at}=target,frames=preview?target.previewFrames:target.frames;
  const timing=settings.tool==='timing',guide=timing&&settings.anchor==='reference';
  const regions=[focus];
  if(timing)regions.push(...others.filter(r=>linked.has(r.index)&&(!guide||r.index!==reference)));
  if(regions.length>16)throw Error('Link up to 16 tracks at once.');
  const sources=regions.slice();
  if(guide){
    const ref=others.find(r=>r.index===reference);
    if(!ref)throw Error('Choose another track covering this time range.');
    sources.push(ref);
  }
  const inputs=sources.map(r=>r.channels.map(ch=>ch.subarray(0,frames)));
  const stemCount=settings.tool==='workflow'&&settings.outputCount>1?settings.outputCount:0;
  const outputs=stemCount?report=>stemLayout(report,stemCount):regions.map(r=>({name:r.track.name,channels:r.channels.length}));
  const {parts,report}=await runLocal({...io,inputs,outputs,
    settings:{...settings,frames,channels:inputs.map(ch=>ch.length),start:at/RATE,
      fadeIn:regions.some(r=>r.range.start>0),fadeOut:regions.some(r=>r.range.start+frames<r.clip.frames)}});
  if(report?.frames!==frames||report.rate!==RATE||parts.length!==(stemCount||regions.length))
    throw Error('The result has the wrong length or sample rate.');
  return {parts,report,regions,sources,stemCount};
}

// Build every replacement before asking the editor to create an Undo entry.
// A failed second edit must not leave a half-aligned session.
export function applyEdit(tracks,result){
  if(!result.report.changed)throw Error('No audio changed. Adjust the settings or selection.');
  for(const r of result.sources){
    if(tracks[r.index]!==r.track||r.track.clips[r.clipIndex]!==r.clip||
        r.range.end-r.range.start!==result.report.frames)
      throw Error('The selected audio changed. Reopen the tool to try again.');
  }
  const next=tracks.slice();
  if(result.stemCount){
    const {track,clip,index,range}=result.regions[0];
    const mute=!!result.muteSource;
    if(mute&&(range.start!==0||range.end!==clip.frames))
      throw Error('A partial selection cannot mute the original track.');
    const stems=stemLayout(result.report,result.stemCount).map(({name,channels},i)=>{
      const part=result.parts[i];
      if(part?.length!==channels||!part.every(c=>c.length===result.report.frames&&finiteSamples(c)))
        throw Error('Incomplete audio for '+name+'. No tracks were added.');
      const stem=makeTrack(name,part,clip.at+range.start);
      if(track.audacityMix)stem.audacityMix=true;
      Object.assign(stem.clips[0],crop(clip.curve,range.start/clip.frames,range.end/clip.frames));
      return {...stem,gain:track.gain,pan:track.pan,mute:!mute,solo:mute&&track.solo};
    });
    next.splice(index,1,mute?{...track,mute:true,solo:false}:track,...stems);
    return next;
  }
  result.regions.forEach((region,i)=>{
    const part=result.parts[i];
    if(part?.length!==region.channels.length||!part.every(c=>c.length===result.report.frames))throw Error('Incomplete audio.');
    next[region.index]=replaceRange(region.track,region.clipIndex,region.range,part);
  });
  return next;
}

export function describe(report){
  if(report.stemNames)return report.stemNames.length+' tracks ready · Listen to each part before adding them';
  if(report.moved!=null)
    return report.moved+' of '+report.attacks+' attacks moved · '+report.maxShift+' ms max · '+
      (report.bpm==null?'Reference track':report.bpm.toFixed(1)+' BPM');
  if(report.repaired!=null){
    const count=report.repaired+' channel peaks · '+report.learned+' learned';
    if(report.peakDBFS>0)return count+' · Peak +'+report.peakDBFS.toFixed(2)+' dBFS · Lower gain before export';
    return count;
  }
  return report.changed?'Preview ready · Compare original and result':'No change detected';
}
