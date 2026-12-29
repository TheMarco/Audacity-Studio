import {clamp,split,RATE} from './session.js';
import {valueAt,validCurve} from './envelope.js';

export function razor(tracks,frame,trackIndex,clipIndex,all){
  let count=0,selected=clipIndex;
  const result=tracks.map((t,i)=>{
    if(!all&&i!==trackIndex)return t;
    const clips=[];
    for(const [j,c] of t.clips.entries()){
      const parts=all||j===clipIndex?split(c,frame):[c];
      if(parts.length===2){
        if(c.locked)throw Error('Unlock the clip on '+t.name+' before splitting.');
        count++;
      }
      clips.push(...parts);
      if(i===trackIndex&&j===clipIndex)selected=clips.length-1;
    }
    return clips.length===t.clips.length?t:{...t,clips};
  });
  return {tracks:result,count,selected};
}

export function slip(clip,delta,sourceFrames){
  return {...clip,start:clamp(clip.start-delta,clip.first??0,(clip.last??sourceFrames)-clip.frames)};
}

export function slipTo(clip,start,sourceFrames){
  if(clip.locked)throw Error('The clip is locked in time.');
  if(!Number.isSafeInteger(start)||start<(clip.first??0)||start+clip.frames>(clip.last??sourceFrames))
    throw Error('Keep the offset within this clip’s source recording.');
  return {...clip,start};
}

export function transitionPair(clips,index,near){
  const selected=clips[index];
  const end=c=>c.at+c.frames;
  const neighbors=clips.filter(c=>c!==selected && c.at<end(selected) && selected.at<end(c));
  if(!neighbors.length)throw Error('Overlap the ends of two clips on one track, then choose Crossfade.');
  if(neighbors.length>1&&near===undefined)throw Error('Double-click inside the overlap you want to change.');
  const other=neighbors.length===1?neighbors[0]:neighbors.find(c=>c.at<=near&&near<end(c));
  if(!other)throw Error('Double-click in an overlap to choose the transition.');
  const [a,b]=[selected,other].sort((a,b)=>a.at-b.at);
  if(a.at===b.at||end(b)<=end(a))throw Error('Move one clip so only its leading edge overlaps the other.');
  const start=b.at,until=end(a);
  if(clips.some(c=>c!==a&&c!==b&&c.at<until&&end(c)>start))throw Error('Choose an overlap with only two clips.');
  return {a,b,start,until,frames:until-start};
}

export function law(key,t){
  const x=clamp(t,0,1);
  switch(key){
    case 0:return x;
    case 1:return Math.sin(x*Math.PI/2);
    case 2:return x*x;
    case 3:return 1-(1-x)**2;
    default:throw Error('Choose a supported transition shape.');
  }
}

// Store both sides against one unprocessed envelope. A middle clip can
// participate in two different transitions. Neither fade is input to the other.
export function transitionEdge(clip,incoming){
  const t=clip.transition;
  if(!t||!clip.curve||t.length!==clip.frames)return;
  return t.side===Number(incoming)?t:t.other;
}

function originalCurve(clip,saved){
  if(!saved)return clip.curve;
  if(JSON.stringify(clip.curve)===JSON.stringify(saved.printed))return saved.base;
  // Keep hand-drawn points outside previous overlaps, including the exact
  // level at each boundary when a new handle changed the intervening slope.
  const head=transitionEdge(clip,true),tail=transitionEdge(clip,false);
  const a=head?head.overlap/clip.frames:-1,b=tail?1-tail.overlap/clip.frames:2;
  const points=(saved.base??[[0,1],[1,1]]).filter(([x])=>x<a||x>b);
  for(const x of new Set([a,b]))if(x>=0&&x<=1)points.push([x,valueAt(clip.curve,x)]);
  points.push(...clip.curve.filter(([x])=>a<x&&x<b));
  points.sort((a,b)=>a[0]-b[0]);
  if(!validCurve(points))throw Error('Simplify the volume envelope before reshaping this crossfade.');
  return points;
}

function faded(clip,overlap,frames,incoming,shape){
  const opposite=transitionEdge(clip,!incoming);
  const base=originalCurve(clip,opposite||transitionEdge(clip,incoming)?clip.transition:null);
  const edge={shape,side:Number(incoming),overlap,frames};
  const other=opposite&&{shape:opposite.shape,side:opposite.side,overlap:opposite.overlap,frames:opposite.frames};
  if(other&&overlap+other.overlap>clip.frames)throw Error('Shorten the overlap to leave room for the opposite transition.');
  const xs=new Set(base?.map(p=>p[0])??[0,1]);
  const gains=[];
  for(const fade of other?[edge,other]:[edge]){
    const lo=(fade.overlap-fade.frames)/2;
    for(let i=0;i<=32;i++){
      const x=(lo+fade.frames*i/32)/clip.frames;
      xs.add(fade.side?x:1-x);
    }
    gains.push(x=>law(fade.shape,((fade.side?x:1-x)*clip.frames-lo)/fade.frames));
  }
  const curve=[...xs].sort((a,b)=>a-b).map(x=>[x,gains.reduce((v,gain)=>v*gain(x),valueAt(base,x))]);
  if(!validCurve(curve))throw Error('Simplify the volume envelope before adding a crossfade.');
  const transition={base,printed:curve,length:clip.frames,...edge};
  if(other)transition.other=other;
  return {...clip,curve,transition};
}

export function crossfade(clips,index,options={}){
  const {a,b,frames:overlap}=transitionPair(clips,index,options.near);
  const frames=options.frames??overlap;
  if(!Number.isSafeInteger(frames)||frames<=0||frames>overlap)throw Error('Choose a duration within the overlap.');
  return clips.map(c=>c===a?faded(a,overlap,frames,false,options.out??1):c===b?faded(b,overlap,frames,true,options.in??1):c);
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
