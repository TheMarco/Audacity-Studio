// Alternate PCM is project data, never part of the live playback schedule
// or an IPC JSON payload. Splitting a clip shares its immutable recordings.
export const takeAudio=Symbol('recorded passes');
export const clipOrigin=c=>c.start-(c.first??0);
export const archiveLength=f=>f.lead+f.frames*(f.passes+1)+f.tail;
const integer=n=>Number.isSafeInteger(n)&&n>=0;

export function validChoices(cuts,passes,length){
  return Array.isArray(cuts)&&cuts.length>0&&cuts.length<=1024&&cuts.every((p,i)=>
    Array.isArray(p)&&p.length===2&&integer(p[0])&&p[0]<length&&(!i?p[0]===0:p[0]>cuts[i-1][0])&&
    integer(p[1])&&p[1]<=passes);
}
export function validFolders(t){
  const sizes=t.takeSizes;
  const used=new Set();
  if(sizes!==undefined&&(!Array.isArray(sizes)||!sizes.length||!sizes.every(n=>integer(n)&&n>0&&n<=2*86400*48000)))return false;
  for(const c of t.clips){
    if(c.takes===undefined)continue;
    if(!sizes||!Array.isArray(c.takes)||!c.takes.length)return false;
    for(const f of c.takes){
      if(!f||!integer(f.source)||!integer(f.lead)||!integer(f.tail)||!integer(f.frames)||!f.frames||
        !Number.isSafeInteger(f.offset)||Math.abs(f.offset)>86400*48000||
        !integer(f.passes)||!f.passes||f.passes>16||!Number.isFinite(f.join)||f.join<0||f.join>50||
        sizes[f.source]!==archiveLength(f)||!validChoices(f.cuts,f.passes,f.frames))return false;
      used.add(f.source);
    }
  }
  return used.size===(sizes?.length??0);
}

export function storeFolders(meta,count){
  if(!meta.clips?.some(c=>c?.takes))return [];
  const ids=new Map(),pcm=[],sizes=[];
  meta.clips=meta.clips.map(c=>!c.takes?c:{...c,takes:c.takes.map(f=>{
    const {[takeAudio]:channels,...description}=f;
    if(!Array.isArray(channels)||channels.length!==count||channels.some(ch=>
      !(ch instanceof Float32Array)||ch.length!==archiveLength(f)))throw Error('Cannot save an incomplete take');
    if(!ids.has(channels)){
      ids.set(channels,sizes.length);
      sizes.push(channels[0].length);
      pcm.push(...channels);
    }
    return {...description,source:ids.get(channels)};
  })});
  meta.takeSizes=sizes;
  return pcm;
}

export function restoreFolders(clips,pcm,count){
  const pool=[];
  for(let i=0;i<pcm.length;i+=count)pool.push(pcm.slice(i,i+count));
  return clips.map(c=>!c.takes?c:{...c,takes:c.takes.map(({source,...f})=>({...f,[takeAudio]:pool[source]}))});
}

// Rebase only when a splice changes the asset's source coordinates. A
// trim or slip deliberately keeps the original position inside the asset.
export function rebaseTakes(before,after,delta=0,at=0,until=0){
  if(!before.takes)return;
  const origin=clipOrigin(before),shift=clipOrigin(after)-origin;
  after.takes=before.takes.map(f=>{
    const first=f.offset-origin,last=first+f.frames;
    const changed=delta&&first<until&&last>at;
    return {...f,offset:f.offset+shift+(first>=until?delta:0),...(changed?{detached:true}:{})};
  });
}
