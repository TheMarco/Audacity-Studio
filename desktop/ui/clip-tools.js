import {clamp,split,RATE} from './session.js';
import {valueAt,validCurve} from './envelope.js';

export function razor(tracks,frame,trackIndex,clipIndex,all){
  let count=0,selected=clipIndex;
  const result=tracks.map((t,i)=>{
    if(!all&&i!==trackIndex)return t;
    const clips=[];
    for(const [j,c] of t.clips.entries()){
      const parts=all||j===clipIndex?split(c,frame):[c];
      if(parts.length===2)count++;
      clips.push(...parts);
      if(i===trackIndex&&j===clipIndex)selected=clips.length-1;
    }
    return clips.length===t.clips.length?t:{...t,clips};
  });
  return {tracks:result,count,selected};
}

export function slip(clip,delta,sourceFrames){
  return {...clip,start:clamp(clip.start-delta,0,sourceFrames-clip.frames)};
}

// Multiply the existing envelope rather than dropping gain points. Use the
// union of both curves' breakpoints and approximate the quarter sine.
function fadePower(clip,frames,incoming){
  const f=frames/clip.frames;
  const xs=new Set(clip.curve?.map(p=>p[0])??[0,1]);
  for(let i=0;i<=32;i++)xs.add(incoming?f*i/32:1-f*i/32);
  const curve=[...xs].sort((a,b)=>a-b).map(x=>{
    const t=Math.min(1,(incoming?x:1-x)/f);
    return [x,valueAt(clip.curve,x)*Math.sin(t*Math.PI/2)];
  });
  if(!validCurve(curve))throw Error('Simplify the volume envelope before adding a crossfade.');
  return {...clip,curve};
}
export function crossfade(clips,index){
  const selected=clips[index];
  const end=c=>c.at+c.frames;
  const neighbors=clips.filter(c=>c!==selected && c.at<end(selected) && selected.at<end(c));
  if(neighbors.length!==1)throw Error('Overlap the ends of two clips on one track, then choose Crossfade.');
  const [a,b]=[selected,neighbors[0]].sort((a,b)=>a.at-b.at);
  if(a.at===b.at||end(b)<=end(a))throw Error('Move one clip so only its leading edge overlaps the other.');
  const frames=end(a)-b.at;
  return clips.map(c=>c===a?fadePower(a,frames,false):c===b?fadePower(b,frames,true):c);
}

export async function stretch(effects,frames){
  const original=effects.channels[0].length;
  const percentage=100*(original/frames-1);
  if(!Number.isSafeInteger(frames)||frames<1||frames>RATE*86400||percentage < -95||percentage>3000)
    throw Error('Choose a length from 1/31 to 20 times the source duration.');
  const pcm=await effects.apply('builtin:Change Tempo',{Percentage:percentage,SBSMS:false});
  // SoundTouch can differ by a few milliseconds. Keep adjacent edits on
  // the exact grid, but refuse an unexpected or unsupported engine result.
  if(!pcm.length||pcm.length!==effects.channels.length||pcm.some(ch=>!ch.length||
      Math.abs(ch.length-frames)>Math.min(frames*.05,RATE*.05)))
    throw Error('The engine could not stretch this clip accurately. Try a longer selection.');
  return pcm.map(ch=>{
    if(frames===ch.length)return ch;
    const out=new Float32Array(frames);
    out.set(ch.subarray(0,frames));
    return out;
  });
}
