import {crop} from './envelope.js';
import {followCues} from './cues.js';
import {RATE,split,withClips} from './session.js';
import {positionClip,trim} from './arrangement.js';

export const endOf=c=>c.at+c.frames;
const overlaps=(c,a,b)=>endOf(c)>a&&c.at<b;
const allClips=tracks=>tracks.flatMap(t=>t.clips);
export function linkedSelection(tracks,focus,extra,ignoreGroups=false){
  const all=allClips(tracks);
  const result=new Set(all.filter(c=>c===focus||extra.has(c)));
  if(!ignoreGroups){
    const groups=new Set([...result].map(c=>c.group).filter(Boolean));
    for(const c of all)if(groups.has(c.group))result.add(c);
  }
  return result;
}
export function linkedTracks(tracks,focus,selection,scope){
  if(scope==='track')return [focus];
  if(scope==='all')return tracks;
  const lanes=tracks.filter(t=>t===focus||t.clips.some(c=>selection.has(c)));
  const groups=new Set(allClips(lanes).map(c=>c.group).filter(Boolean));
  return tracks.filter(t=>lanes.includes(t)||t.clips.some(c=>groups.has(c.group)));
}

function freshGroup(tracks){
  const used=new Set(allClips(tracks).map(c=>c.group));
  let n=1;while(used.has(n))n++;return n;
}
function unlocked(t,c){
  if(c.locked)throw Error('Unlock “'+(c.label||t.name)+'” on '+t.name+' before changing its timing.');
}

// A single copy is independent even when the source is part of a loop.
// Sharing its cue key would let it steal attached notes after a source edit.
export function duplicateClip({locked,cueKey,group,loopCell,...clip},at){
  return positionClip(clip,at);
}

// Build and validate an entire edit before handing a new session to history.
export function arrange(tracks,selection,focus,action,amount=0){
  if(!selection.size||!selection.has(focus)||!Number.isSafeInteger(amount))throw Error('Select clips to edit.');
  const group=freshGroup(tracks),picked=new Set();
  let anchor,changed=false;
  const result=tracks.map(t=>{
    if(!t.clips.some(c=>selection.has(c)))return t;
    const clips=[];
    for(const c of t.clips){
      if(!selection.has(c)){clips.push(c);continue}
      let next={...c};
      if(['group','ungroup'].includes(action))delete next.loopCell;
      if(action==='group')next.group=group;
      else if(action==='ungroup')delete next.group;
      else if(action==='duplicate'){
        next=duplicateClip(c,c.at+amount);
        if(selection.size>1)next.group=group;
        clips.push(c);
      }else{
        unlocked(t,c);
        if(action==='split'){
          const parts=split(c,amount);
          if(parts.length===1){clips.push(c);if(c===focus)anchor=c;continue}
          next=parts[1];
          if(selection.size>1)next.group=group;
          clips.push(parts[0]);
        }else if(action==='move')next=positionClip(c,c.at+amount);
        else if(['start','end'].includes(action)){
          next=trim(c,action,amount,t.channels[0].length);
          const delta=action==='start'?next.at-c.at:endOf(next)-endOf(c);
          if(delta!==amount)throw Error('The trim exceeds a clip handle on '+t.name+'.');
        }else throw Error('Unknown linked edit.');
      }
      changed=true;
      if(c===focus)anchor=next;
      clips.push(next);picked.add(next);
    }
    return {...t,clips};
  });
  if(!changed||!anchor)throw Error('Place the playhead inside a selected clip.');
  const trackIndex=result.findIndex(t=>t.clips.includes(anchor));
  return {tracks:result,trackIndex,clipIndex:result[trackIndex].clips.indexOf(anchor),picked};
}

export function emptyGap(track,frame){
  let a=0,b=Infinity;
  for(const c of track.clips){
    if(c.at>frame)b=Math.min(b,c.at);
    else if(endOf(c)<=frame)a=Math.max(a,endOf(c));
    else throw Error('Place the playhead in a gap before a clip.');
  }
  if(!Number.isFinite(b))throw Error('Place the playhead in a gap before a clip.');
  return [a,b];
}

// Jump directly to the first relevant cut. An interview may have many
// thousands of separate captions, pauses and visible clip boundaries.
function indexCuts(ranges){
  const removed=new Float64Array(ranges.length+1);
  ranges.forEach(([a,b],i)=>{removed[i+1]=removed[i]+b-a});
  function after(frame){
    let a=0,b=ranges.length;
    while(a<b){
      const mid=(a+b)>>>1;
      if(ranges[mid][1]<=frame)a=mid+1;
      else b=mid;
    }
    return a;
  }
  function map(frame){
    const i=after(frame);
    return (i<ranges.length?Math.min(frame,ranges[i][0]):frame)-removed[i];
  }
  function includes(start,end){
    const i=after(start);
    return i<ranges.length&&start>=ranges[i][0]&&end<=ranges[i][1];
  }
  return {after,map,includes};
}

export function markerImpact(markers,a,b){
  let move=0,drop=0;
  for(const m of markers){
    if(m.pinned||m.anchor||m.t1*RATE<=a)continue;
    if(m.kind===3&&Math.round(m.t0*RATE)>=a&&Math.round(m.t1*RATE)<=b)drop++;
    else move++;
  }
  return {move,drop};
}

export function editRanges(tracks,markers,affected,ranges,mode,moveMarkers){
  const ripple=mode==='ripple'||mode==='gap';
  if(!ranges.length||!affected.length||!['ripple','gap','split','lift'].includes(mode))throw Error('Choose tracks and a range.');
  let last=0;
  for(const [a,b] of ranges){
    if(!Number.isSafeInteger(a)||!Number.isSafeInteger(b)||b<=a||a<last||b>86400*RATE)throw Error('Use ordered, separate ranges within the timeline.');
    last=b;
  }
  const cuts=indexCuts(ranges),lanes=new Set(affected);
  const result=tracks.map(t=>{
    if(!lanes.has(t))return t;
    const clips=[];
    for(const c of t.clips){
      if(ripple&&endOf(c)>ranges[0][0])unlocked(t,c);
      let tail=c;
      for(let j=cuts.after(c.at);tail&&j<ranges.length;j++){
        const [a,b]=ranges[j];
        if(endOf(tail)<=a)break;
        if(!overlaps(tail,a,b))continue;
        unlocked(t,c);
        if(mode==='gap')throw Error('Audio on '+t.name+' overlaps this gap. Choose another scope.');
        if(tail.at<a){
          const parts=split(tail,a);
          clips.push(parts[0]);tail=parts[1];
        }
        const pieces=split(tail,b);
        if(mode==='split')clips.push(pieces[0]);
        tail=pieces[1];
      }
      if(tail)clips.push(tail);
    }
    if(!clips.length&&!t.clips.length)return t;
    return withClips(t,ripple?clips.map(c=>({...c,at:cuts.map(c.at)})):clips);
  });
  const map=t=>t*RATE<=ranges[0][0]?t:cuts.map(t*RATE)/RATE;
  const moved=ripple&&moveMarkers?markers.filter(m=>m.pinned||m.anchor||m.kind!==3||
    !cuts.includes(Math.round(m.t0*RATE),Math.round(m.t1*RATE))).map(m=>m.pinned||m.anchor?m:({...m,t0:map(m.t0),t1:map(m.t1)})):markers;
  return {tracks:result,markers:followCues(result,moved)};
}

// The cells reference the original PCM. Only a fractional last cell needs
// a cropped envelope, so extending it recovers the original gain shape.
export function loopCells(track,clip){
  return clip.loopCell?track.clips.filter(c=>c.loopCell&&c.group===clip.group).sort((a,b)=>a.at-b.at):[clip];
}
export function loopClip(tracks,index,clip,frames,convert=false){
  const t=tracks[index];
  if(!t?.clips.includes(clip))throw Error('Select a clip to loop.');
  if(clip.group&&!clip.loopCell)throw Error('Ungroup this clip before looping it.');
  const cells=loopCells(t,clip),master=cells[0],period=master.frames;
  const members=new Set(cells);
  const others=t.clips.filter(c=>!members.has(c));
  let copies;
  if(convert){
    copies=cells.map(({group,loopCell,...c})=>c);
  }else{
    if(!Number.isSafeInteger(frames)||frames<period||frames>period*4096||master.at+frames>86400*RATE)
      throw Error('Choose a length of one to 4,096 repeats inside the timeline.');
    if(others.some(c=>overlaps(c,master.at,master.at+frames)))throw Error('Another clip occupies that time.');
    cells.forEach((c,i)=>{
      unlocked(t,c);
      if(c.at!==master.at+period*i||c.frames>period||(i!==cells.length-1&&c.frames!==period))
        throw Error('The repeat seams have changed. Convert this loop to clips first.');
    });
    const group=clip.group??freshGroup(tracks);
    copies=Array.from({length:Math.ceil(frames/period)},(_,i)=>{
      const n=Math.min(frames-i*period,period),at=master.at+i*period;
      const existing=cells[i];
      if(existing?.loopCell){
        if(existing.frames===n)return existing;
        // An individual repeat may have been edited, recorded over or
        // linked to a cue. Resize that cell in place, retaining its source.
        const resized=trim(existing,'end',n-existing.frames,t.channels[0].length);
        if(resized.frames!==n)throw Error('This repeat cannot extend that far. Convert the loop to clips first.');
        const original=crop(master.curve,0,existing.frames/period);
        if(JSON.stringify(existing.curve)===JSON.stringify(original.curve))
          return {...resized,...crop(master.curve,0,n/period)};
        return resized;
      }
      const next={...master,...crop(master.curve,0,n/period),at,frames:n,group,loopCell:true};
      if(i>0)delete next.cueKey;
      return next;
    });
  }
  const clips=others.concat(copies).sort((a,b)=>a.at-b.at);
  return {tracks:tracks.map(l=>l===t?{...l,clips}:l),trackIndex:index,clipIndex:clips.indexOf(copies[0])};
}
