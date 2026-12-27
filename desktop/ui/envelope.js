// Piecewise linear clip gain, normalized to clip duration. Splitting and
// trimming recalculate both boundary values so there is no jump at the cut.
export function validCurve(points) {
  return points===undefined||(
    Array.isArray(points)&&points.length>=2&&points.length<=256&&
    points.every((point,i)=>Array.isArray(point)&&point.length===2&&
      point.every(n=>Number.isFinite(n)&&n>=0&&n<=1)&&(!i||point[0]>points[i-1][0]))&&
    points[0][0]===0&&points.at(-1)[0]===1);
}
export function valueAt(points,x) {
  if(!points)return 1;
  if(x<=0)return points[0][1];
  for(let i=1;i<points.length;i++){
    const [end,b]=points[i];
    if(end<x)continue;
    if(end===x)return b;
    const [start,a]=points[i-1];
    return a+(b-a)*(x-start)/(end-start);
  }
  return points.at(-1)[1];
}
export function crop(points,from,to) {
  if(!points)return {};
  const curve=[[0,valueAt(points,from)]];
  for(const [x,gain] of points){
    if(x<=from||x>=to)continue;
    // A trim followed by a split can round an interior handle onto an
    // endpoint. Keep the exact boundary value and strictly increasing times.
    const at=(x-from)/(to-from);
    if(at>curve.at(-1)[0]&&at<1)curve.push([at,gain]);
  }
  curve.push([1,valueAt(points,to)]);
  return {curve};
}

// Anchor the untouched audio to its original gain. Only the processed region
// stretches with a length-changing effect. A paste brings its own envelope.
export function spliceCurve(clip,start,end,inserted,pasted){
  if(!pasted && inserted===end-start)return clip.curve;
  if(!clip.curve && !pasted?.curve)return undefined;
  const total=clip.frames-(end-start)+inserted;
  const sections=[];
  const slice=(from,to)=>crop(clip.curve,from/clip.frames,to/clip.frames).curve;
  if(start)sections.push([start,slice(0,start)]);
  if(inserted)sections.push([inserted,pasted?pasted.curve:slice(start,end)]);
  if(end<clip.frames)sections.push([clip.frames-end,slice(end,clip.frames)]);

  const result=[];
  function add(frame,gain){
    const x=frame/total;
    const a=result.at(-2),b=result.at(-1);
    if(b && x===b[0]){b[1]=gain;return}
    // Coalesce straight sections so repeated edits don't accumulate handles.
    if(a && Math.abs(a[1]+(gain-a[1])*(b[0]-a[0])/(x-a[0])-b[1])<1e-12)result.pop();
    result.push([x,gain]);
  }
  let offset=0;
  for(const [i,[frames,points]] of sections.entries()){
    const next=sections[i+1];
    // At a discontinuity, keep the last sample before the cut at its old
    // level. The new section starts exactly on the following frame.
    const jump=next && valueAt(points,1)!==valueAt(next[1],0);
    const last=jump?frames-1:frames;
    for(const [x,gain] of points??[[0,1]]){
      if(x*frames<last)add(offset+x*frames,gain);
    }
    if(!next||jump)add(offset+last,valueAt(points,last/frames));
    offset+=frames;
  }
  if(result.every(([,gain])=>gain===1))return undefined;
  if(!validCurve(result))throw Error('Simplify the volume envelope before editing this range.');
  return result;
}
export function fades(clip,rise,fall) {
  if(![rise,fall].every(n=>Number.isInteger(n)&&n>=0)||rise+fall>clip.frames)
    throw Error('The fades must fit within the clip.');
  const {curve,...result}=clip;
  if(!rise&&!fall)return result;
  const points=[[0,rise?0:1]];
  if(rise&&rise<clip.frames)points.push([rise/clip.frames,1]);
  if(fall&&rise+fall<clip.frames)points.push([(clip.frames-fall)/clip.frames,1]);
  points.push([1,fall?0:1]);
  return {...result,curve:points};
}
export function fadeTimes(clip) {
  const points=clip.curve;
  if(!points)return [0,0];
  return [points[0][1]===0?Math.round(points[1][0]*clip.frames):0,
    points.at(-1)[1]===0?Math.round((1-points.at(-2)[0])*clip.frames):0];
}
export function automate(param,points,start,duration) {
  param.setValueAtTime(points[0][1],start);
  for(let i=1;i<points.length;i++){
    const [x,gain]=points[i];
    param.linearRampToValueAtTime(gain,start+x*duration);
  }
}

// Replace a nearby point on a pointer edit, or address a frame exactly via MCP.
export function gainPoint(clip,frame,gain,radius=0){
  if(!Number.isSafeInteger(frame)||frame<0||frame>clip.frames||
     (gain!==null&&(!Number.isFinite(gain)||gain<0||gain>1)))
    throw Error('Choose a point inside the clip with a level between zero and one.');
  const points=[...(clip.curve??[[0,1],[1,1]])];
  const x=frame/clip.frames;
  let nearest=-1,dist=Infinity;
  points.forEach(([pos],i)=>{
    const delta=Math.abs(pos-x)*clip.frames;
    if(delta<dist&&delta<=radius+.0001){dist=delta;nearest=i}
  });
  if(gain===null){
    if(nearest<0)return clip;
    if(nearest===0||nearest===points.length-1)points[nearest]=[points[nearest][0],1];
    else points.splice(nearest,1);
  }else if(nearest!==-1)points[nearest]=[points[nearest][0],gain];
  else points.push([x,gain]);
  points.sort(([a],[b])=>a-b);
  if(!validCurve(points))throw Error('Too many gain points in one clip.');
  if(points.every(([,v])=>v===1))return fades(clip,0,0);
  return {...clip,curve:points};
}
