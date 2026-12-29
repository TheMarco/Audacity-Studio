import {validRoom} from './room.js';

// A route belongs to the track. Times are absolute project seconds, shared
// with the native mixer, so cutting or moving a clip never scales the lane.
export const automation = {
  pan:{min:-1,max:1,title:'Pan'},
  trim:{min:-36,max:12,title:'Output trim'},
  space:{min:0,max:1,title:'Room mix'}
};
export const emptyRoute=()=>({output:0,sends:[],pan:[],trim:[],space:[]});
export const emptyBus=(id,wet=false)=>({
  id,name:(wet?'Room ':'Bus ')+id,gain:0,mute:false,solo:false,output:0,
  ...(wet?{room:{mix:1,decay:1.5}}:{})
});

export function leadsTo(buses,id,destination){
  for(let i=0;i<=buses.length;i++){
    if(id===destination)return true;
    if(id===0)return false;
    id=buses.find(b=>b.id===id)?.output;
  }
  return true;
}
const level=v=>Number.isFinite(v)&&v>=-60&&v<=12;
export function validRouting(buses=[],tracks=[]){
  if(!Array.isArray(buses)||buses.length>32)return false;
  const ids=new Set([0]);
  for(const b of buses){
    if(!b||!Number.isInteger(b.id)||b.id<1||b.id>32||ids.has(b.id)||
      typeof b.name!=='string'||!b.name.trim()||b.name.length>80||
      !level(b.gain)||typeof b.mute!=='boolean'||typeof b.solo!=='boolean'||!validRoom(b.room))return false;
    ids.add(b.id);
  }
  if(buses.some(b=>!ids.has(b.output)||leadsTo(buses,b.output,b.id)))return false;
  return tracks.every(({route:r})=>{
    if(r===undefined)return true;
    if(!r||!ids.has(r.output)||!Array.isArray(r.sends))return false;
    const used=new Set([0,r.output]);
    for(const s of r.sends){
      if(!s||!ids.has(s.bus)||used.has(s.bus)||typeof s.pre!=='boolean'||!level(s.gain))return false;
      used.add(s.bus);
    }
    for(const [key,{min,max}] of Object.entries(automation)){
      const points=r[key];
      if(!Array.isArray(points)||points.length>50000||points.some((p,i)=>!Array.isArray(p)||
        p.length!==2||!Number.isFinite(p[0])||p[0]<0||p[0]>86400||!Number.isFinite(p[1])||
        p[1]<min||p[1]>max||i>0&&p[0]<=points[i-1][0]))return false;
    }
    return true;
  });
}
export function removeBus(buses,routes,id){
  const index=buses.findIndex(b=>b.id===id);
  if(index<0)return;
  buses.splice(index,1);
  for(const b of buses)if(b.output===id)b.output=0;
  for(const r of routes){
    if(r.output===id)r.output=0;
    r.sends=r.sends.filter(s=>s.bus!==id);
  }
}
export function readPoint(points,time,fallback=0){
  if(!points?.length)return fallback;
  if(time<=points[0][0])return points[0][1];
  if(time>=points.at(-1)[0])return points.at(-1)[1];
  let lo=0,hi=points.length-1;
  while(hi-lo>1){
    const i=(lo+hi)>>1;
    if(points[i][0]<time)lo=i;else hi=i;
  }
  const a=points[lo],b=points[hi];
  return a[1]+(b[1]-a[1])*(time-a[0])/(b[0]-a[0]);
}
// Tail time follows the audible signal path, including sends. The serial
// room lengths are the impulse lengths used by both playback and export.
export function outputPaths(buses){
  const paths=new Map(),byId=new Map(buses.map(bus=>[bus.id,bus]));
  const solos=buses.some(b=>b.solo);
  paths.set(0,solos?-1:0);
  for(const bus of buses){
    let seconds=0,allowed=!solos,id=bus.id;
    for(let n=0;id&&n<buses.length;n++){
      const next=byId.get(id);
      if(!next||next.mute)break;
      if(next.solo)allowed=true;
      if(next.room?.mix)seconds+=next.room.decay*1.6+.05;
      id=next.output;
    }
    paths.set(bus.id,allowed&&!id?seconds:-1);
  }
  return paths;
}

export function routedSeconds(paths,route,end){
  if(end<=0)return 0;
  let tail=paths.get(route?.output??0)??-1;
  for(const send of route?.sends??[])tail=Math.max(tail,paths.get(send.bus)??-1);
  if(tail<0)return 0;
  const space=route?.space,last=end+2.45;
  if(space?.length&&(readPoint(space,end)>0||readPoint(space,last)>0||
      space.some(([t,v])=>t>end&&t<=last&&v>0)))tail+=2.45;
  return end+tail;
}

export function writePoint(pass,time,value){
  const a=pass.at(-2),b=pass.at(-1);
  if(b&&time<=b[0]){b[1]=value;return}
  if(a&&(Math.abs(b[1]-a[1]-(value-a[1])*(b[0]-a[0])/(time-a[0]))<.0005||
      pass.length>2&&time-b[0]<.008))pass.pop();
  pass.push([time,value]);
}
export function commitPass(points,pass,release,fallback=0){
  if(!pass.length)return points;
  const first=pass[0][0],last=pass.at(-1);
  const start=Math.max(0,first-.005),stop=Math.max(release,last[0]),end=Math.min(86400,stop+.08);
  const out=points.filter(([t])=>t<start);
  if(start<first)out.push([start,readPoint(points,start,fallback)]);
  for(const p of pass)out.push(p);
  if(stop>last[0])out.push([stop,last[1]]);
  if(end>stop)out.push([end,readPoint(points,end,fallback)]);
  return out.concat(points.filter(([t])=>t>end));
}
