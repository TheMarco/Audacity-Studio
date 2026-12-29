import {RATE} from './session.js';

// Pixel buckets bound the amount of canvas text work on a zoomed-out
// interview. Keep chapter/marker names visible among dense word timings.
export function rulerCues(markers,scale,scroll,width){
  const groups=new Map(),pps=RATE*scale;
  for(const m of markers){
    const start=m.t0*pps,end=m.t1*pps;
    if(start>scroll+width||end<scroll)continue;
    // Bucket in project coordinates before clipping to the viewport.
    // A partially visible cue still belongs to its original column.
    const bin=Math.floor(Math.max(scroll-88,start)/88);
    let g=groups.get(bin);
    if(!g){
      g={marker:m,count:0,x:Math.max(-88,start-scroll),right:end-scroll};
      groups.set(bin,g);
    }
    g.count++;
    if(g.marker.kind===3&&m.kind!==3)g.marker=m;
    g.x=Math.min(g.x,Math.max(-88,start-scroll));
    g.right=Math.max(g.right,end-scroll);
  }
  return groups.values();
}

export const cueKinds=['Marker','Chapter','Note','Speech','Repair'];
const sourceStart=c=>c.start-(c.first??0);
export function attachCue(marker,clip){
  const frame=Math.round(marker.t0*RATE);
  if(!clip||frame<clip.at||frame>=clip.at+clip.frames||Math.round(marker.t1*RATE)>clip.at+clip.frames)
    throw Error('Choose a clip containing the entire marker.');
  const cueKey=clip.cueKey||crypto.randomUUID();
  return {clip:{...clip,cueKey},marker:{...marker,pinned:false,
    anchor:{key:cueKey,source:sourceStart(clip)+frame-clip.at,length:Math.round((marker.t1-marker.t0)*RATE)}}};
}
export function followCues(tracks,markers){
  if(!markers.some(m=>m.anchor))return markers;
  const sources=new Map();
  for(const t of tracks)for(const c of t.clips)if(c.cueKey){
    if(!sources.has(c.cueKey))sources.set(c.cueKey,[]);
    sources.get(c.cueKey).push(c);
  }
  let changed=false;
  const result=markers.map(m=>{
    if(!m.anchor)return m;
    const {key,source,length}=m.anchor;
    for(const c of sources.get(key)??[]){
      const offset=source-sourceStart(c);
      if(offset<0||offset>=c.frames)continue;
      const t0=(c.at+offset)/RATE,t1=(c.at+Math.min(c.frames,offset+length))/RATE;
      if(m.t0===t0&&m.t1===t1)return m;
      changed=true;
      return {...m,t0,t1};
    }
    changed=true;
    const {anchor,...rest}=m;
    return {...rest,pinned:true};
  });
  return changed?result.sort((a,b)=>a.t0-b.t0):markers;
}
export function cueLabel(marker){
  return (marker.anchor?'↗ ':marker.pinned?'⌖ ':'')+cueKinds[marker.kind??0]+' · '+marker.title;
}


// A waveform splice rewrites source coordinates. A timeline move instead
// keeps the source coordinates and is handled by followCues. Splits may
// leave several clips referring to the same source on different lanes.
export function spliceCues(markers,before,after,index,range,mode='effect'){
  if(!markers.some(m=>m.anchor))return markers;
  const parts=new Map();
  before.clips.forEach((c,i)=>{
    if(!c.cueKey)return;
    if(!parts.has(c.cueKey))parts.set(c.cueKey,[]);
    parts.get(c.cueKey).push(i);
  });
  return markers.map(m=>{
    if(!m.anchor)return m;
    const {anchor,...rest}=m;
    const i=parts.get(anchor.key)?.find(i=>{
      const c=before.clips[i],local=anchor.source-sourceStart(c);
      return local>=0&&local<c.frames&&Math.round(m.t0*RATE)===c.at+local;
    });
    if(i===undefined)return m;
    const c=before.clips[i],next=after.clips[i];
    let a=anchor.source-sourceStart(c),b=a+anchor.length;
    if(range?.overwriteEnd && i!==index && c.at+a>=before.clips[index].at+range.start && c.at+a<range.overwriteEnd)
      return {...rest,pinned:true};
    if(i===index){
      const {start,end}=range??{start:0,end:c.frames};
      const delta=next.frames-c.frames,size=end-start+delta;
      if(mode==='splice'&&a>=start&&a<end)return {...rest,pinned:true};
      const shift=(n,right)=>{
        if(n<start||right&&n===start)return n;
        if(n>=end)return n+delta;
        if(mode==='splice')return start;
        if(mode==='mix'||!delta)return n;
        return start+Math.round((n-start)*size/(end-start));
      };
      a=shift(a,false);
      b=shift(b,true);
    }
    if(a<0||a>=next.frames)return {...rest,pinned:true};
    const source=sourceStart(next)+a,length=Math.max(0,b-a);
    return source===anchor.source&&length===anchor.length?m:{...rest,anchor:{...anchor,source,length}};
  });
}
