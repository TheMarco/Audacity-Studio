// Cache immutable pre-fader audio. Keep the editable clip list, samples and
// processors in the session and invalidate only changes upstream of the cache.
const inputs=new WeakMap();
const fingerprint=t=>JSON.stringify([t.low,t.high,t.rack,t.duck?.points,t.room,t.toneLane,t.sourceFX?.bypass,
  t.clips.map(c=>[c.at,c.start,c.frames,c.muted,c.curve,c.rack,c.bypass])]);
export function installPrint(t,printed){
  const n=printed.channels[0]?.length;
  if(!Number.isSafeInteger(printed.at)||printed.at<0||!n||printed.at+n>86400*48000||
    printed.channels.length!==t.channels.length||printed.channels.some(c=>!(c instanceof Float32Array)||c.length!==n))
    throw Error('The track render is incomplete. Original audio kept.');
  inputs.set(printed,{channels:t.channels.slice(),stamp:fingerprint(t)});
  return {...t,printed};
}
export function unfreeze(t){
  const {printed,...editable}=t;return editable;
}
export function currentPrint(t){
  if(!t.printed)return null;
  const state=inputs.get(t.printed);
  if(!state||t.channels.length!==state.channels.length||state.channels.some((c,i)=>c!==t.channels[i])||
      fingerprint(t)!==state.stamp)return null;
  return t.printed;
}
export function playbackTrack(t){
  const wet=currentPrint(t);
  if(!wet)return t.printed?unfreeze(t):t;
  const {printed,alternate,sourceFX,duck,room,toneLane,extraTail,...strip}=t;
  return {...strip,low:0,high:0,rack:[],channels:wet.channels,clips:[{at:wet.at,start:0,frames:wet.channels[0].length}]};
}
export function invalidatePrints(tracks){
  for(let i=0;i<tracks.length;i++){
    if(tracks[i].printed&&!currentPrint(tracks[i]))tracks[i]=unfreeze(tracks[i]);
  }
}
export function printEnd(t){
  const wet=t.printed;
  return wet?wet.at+wet.channels[0].length:0;
}
