import {RATE,clamp,adjust,duration,makeTrack,withClips} from './session.js';
import {crop,validCurve} from './envelope.js';
import {snapFrame,spacingFrames} from './grid.js';

export const palette=['#5ce0cc','#ad99ff','#fbb25d','#65b7fc','#ff88aa','#91dc81','#f8976b','#72d7e8','#afaebf','#f2db8f'];
export const tint=(i,c)=>palette[c?.color??(i%palette.length)];
export const defaultTargets={edges:true,cues:true,cursor:false,grid:true};
export const nudgeSteps={'sample':1,'ms':RATE/1000,'10ms':RATE/100,'grid':null};
export function stepFrames(key,grid){
  return key==='grid'?Math.round(spacingFrames(grid)):nudgeSteps[key]??1;
}
export function nearest(frame,{grid,scale,markers,tracks,position,targets=defaultTargets,ignore,span=0}){
  let best=7/Math.max(.000001,scale),choice=null;
  const raw=Math.max(0,Math.round(frame));
  function consider(at,label){
    const delta=at-raw;
    const offset=span&&Math.abs(delta-span)<Math.abs(delta)?span:0;
    const distance=Math.abs(delta-offset);
    if(distance<best&&at>=offset){
      best=distance;choice={frame:at-offset,anchor:at,label};
    }
  }
  if(targets.cursor)consider(position,'Playhead');
  if(targets.cues)for(const m of markers){
    consider(Math.round(m.t0*RATE),m.title||'Marker');
    if(m.t1>m.t0)consider(Math.round(m.t1*RATE),'Marker end');
  }
  if(targets.edges)for(const t of tracks)for(const c of t.clips){
    if(c===ignore||ignore?.has?.(c))continue;
    consider(c.at,'Clip start');consider(c.at+c.frames,'Clip end');
  }
  if(choice)return choice;
  const at=targets.grid?snapFrame(raw,grid):raw;
  return {frame:at,anchor:at,label:targets.grid?'Grid':''};
}
export function reorder(items,from,to){
  if(!items[from]||!items[to]||from===to)return items;
  const next=items.slice();
  next.splice(to,0,...next.splice(from,1));
  return next;
}
export function setSolos(tracks,indices){
  return tracks.map((t,i)=>t.solo===indices.has(i)?t:{...t,solo:indices.has(i)});
}
export function positionClip(c,at){
  if(!Number.isSafeInteger(at)||at<0||at+c.frames>RATE*86400)throw Error('Choose a position within the 24-hour timeline.');
  if(c.locked&&at!==c.at)throw Error('Unlock this clip before moving it.');
  return {...c,at};
}

// Each lane owns its PCM. A migrated clip keeps its full source and bounded
// trim handles so that extending it can never expose a different recording.
function bounds(c,size){return [c.first??0,c.last??size]}
export function trim(c,edge,delta,size){
  if(c.locked)return c;
  const [first,last]=bounds(c,size);
  if(edge==='start'&&delta<0){
    const extra=Math.min(-delta,c.at,c.start-first);
    const curve=crop(c.curve,-extra/c.frames,1);
    if(!validCurve(curve.curve))return c;
    return {...c,...curve,at:c.at-extra,start:c.start-extra,frames:c.frames+extra};
  }
  if(edge==='end'&&delta>0){
    const frames=Math.min(c.frames+delta,last-c.start,RATE*86400-c.at);
    const curve=crop(c.curve,0,frames/c.frames);
    if(!validCurve(curve.curve))return c;
    return {...c,...curve,frames};
  }
  return adjust(c,edge,delta);
}
export function moveBetween(tracks,from,index,to,at){
  const a=tracks[from],b=tracks[to],c=a.clips[index];
  if(!b||a===b||!c)throw Error('Choose another track.');
  if(a.channels.length!==b.channels.length)throw Error('Choose a destination with the same channel count.');
  if(b.sourceFX||a.sourceFX)throw Error('Render or remove Source FX before moving a clip between tracks.');
  const moving=positionClip(c,at);
  if(c.locked)throw Error('Unlock this clip before moving it.');
  const [first,last]=bounds(c,a.channels[0].length);
  const offset=b.channels[0].length;
  const next={...moving,first:offset,last:offset+last-first,start:offset+c.start-first};
  const channels=b.channels.map((ch,i)=>{
    const output=new Float32Array(next.last);
    output.set(ch);output.set(a.channels[i].subarray(first,last),offset);
    return output;
  });
  const target={...b,channels,clips:[...b.clips.map(c=>({...c,first:c.first??0,last:c.last??offset})),next]};
  const rest=a.clips.filter((_,i)=>i!==index);
  const result=tracks.map(t=>t===b?target:t===a?withClips(a,rest):t);
  return {tracks:result,trackIndex:result.indexOf(target),clipIndex:target.clips.length-1};
}

export async function stereoPair(tracks,left,right,keep,renderMono){
  const sources=[tracks[left],tracks[right]];
  if(left===right||!sources.every(t=>t?.channels.length===1))throw Error('Choose two different mono tracks.');
  if(sources.some(t=>!t.clips.length))throw Error('Choose two tracks with audio.');
  if(!keep&&sources.some(t=>t.clips.some(c=>c.locked)))
    throw Error('Keep the originals or unlock their clips before replacing these tracks.');
  const first=sources.reduce((start,t)=>t.clips.reduce((n,c)=>Math.min(n,c.at),start),Infinity);
  const frames=duration(sources)-first;
  const channels=[];
  for(const t of sources){
    const ch=await renderMono({...t,mute:false,solo:false,pan:0},first,frames);
    if(!(ch instanceof Float32Array)||ch.length!==frames)throw Error('Could not render a matching mono channel.');
    channels.push(ch);
  }
  const stereo=makeTrack(sources.map(t=>t.name).join(' + ').slice(0,512),channels,first);
  stereo.mute=sources.every(t=>t.mute);
  stereo.solo=sources.some(t=>t.solo);
  const out=tracks.flatMap((t,i)=>[
    ...(i===left?[stereo]:[]),
    ...(!sources.includes(t)?[t]:keep?[{...t,mute:true,solo:false}]:[])
  ]);
  return {tracks:out,trackIndex:out.indexOf(stereo),clipIndex:0};
}
