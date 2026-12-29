import {validFolders,storeFolders,restoreFolders} from './take-state.js';
import {installPrint,currentPrint,printEnd} from './freeze-state.js';
import {validRouting,outputPaths,routedSeconds} from './routing.js';
import {validRoom} from './room.js';
import {validPicture} from './timecode.js';
import {validSourceFX} from './source-fx.js';
import {validRack} from './rack.js';
import {validCurve,crop} from './envelope.js';
import {finiteSamples} from './wav.js';
// Times are integral project frames. Undo snapshots share immutable PCM.
export const RATE = 48000;
export const clamp = (x, min, max) => Math.max(min, Math.min(x, max));
// Audacity can store more gain than a desktop fader, including digital
// silence on a split channel. Never clamp these settings on import.
export const audacityLevels = [-120,36];
export const gainRange = t => t.audacityMix ? audacityLevels : [-60,12];
export const db = value => value<=-119.5 ? 0 : Math.pow(10, value / 20);
// Keep source positions and mix duration distinct. A reverb can outlast
// the last audible clip, but a later muted clip must not extend that tail.
export const extraTail = t => t.extraTail ?? (t.room?.mix ? Math.ceil(t.room.decay*1.25) : 0);
export function outputEnd(t) {
  if(t.printed)return printEnd(t);
  const last=t.clips.reduce((n,c)=>c.muted?n:Math.max(n,c.at+c.frames),0);
  return last?last+Math.round(extraTail(t)*RATE):0;
}
export function duration(tracks,buses){
  let end=0;
  const paths=buses?outputPaths(buses):null;
  for(const t of tracks){
    const tail=t.printed?0:Math.round(extraTail(t)*RATE);
    end=Math.max(end,printEnd(t));
    if(paths&&t.route)end=Math.max(end,Math.round(RATE*routedSeconds(paths,t.route,outputEnd(t)/RATE)));
    for(const c of t.clips)end=Math.max(end,c.at+c.frames+(c.muted?0:tail));
  }
  return end;
}

// Full mixes end at the last audible clip. The timeline and aligned stems
// still need every track, including tracks muted for the current mix.
function audible(tracks) {
  const solo = tracks.some(t => t.solo);
  return t => !t.mute && (!solo || t.solo);
}
export function mixDuration(tracks,buses){
  const paths=buses?outputPaths(buses):null;
  return tracks.filter(audible(tracks)).reduce((end,t)=>{
    const until=outputEnd(t);
    return Math.max(end,paths?Math.round(RATE*routedSeconds(paths,t.route,until/RATE)):until);
  },0);
}

export function makeTrack(name, channels, at = 0) {
  return {name, channels, gain: 0, pan: 0, mute: false, solo: false,
    low: 0, high: 0, clips: channels[0].length ? [{at, start: 0, frames: channels[0].length}] : []};
}

// Clearing the last clip is not a track deletion. Keep the mixer strip,
// its automation and the live hardware assignment. No hidden audio, source
// processor or stale freeze belongs to an empty strip.
export function withClips(track,clips){
  if(clips.length)return {...track,clips};
  const {channels,sourceFX,alternate,printed,sourceRate,duck,...lane}=track;
  return {...lane,channels:channels.map(()=>new Float32Array()),clips:[]};
}

export function importedTracks(name,parts) {
  const kind=parts.every(ch=>ch.length===1)?'Ch':'Track';
  return parts.map((channels,i)=>{
    const suffix=parts.length>1?' · '+kind+' '+(i+1):'';
    return makeTrack(name.slice(0,512-suffix.length)+suffix,channels);
  });
}

export function split(clip, frame) {
  const left = frame - clip.at;
  if (left <= 0 || left >= clip.frames) return [clip];
  return [{...clip, frames: left, ...crop(clip.curve,0,left/clip.frames)},
    {...clip, at: frame, start: clip.start + left, frames: clip.frames - left, ...crop(clip.curve,left/clip.frames,1)}];
}

export function adjust(clip, edge, delta) {
  if (edge === 'start') {
    const cut = clamp(delta, 0, clip.frames - 1);
    return {...clip,at:clip.at+cut, start:clip.start+cut, frames:clip.frames-cut,...crop(clip.curve,cut/clip.frames,1)};
  }
  if (edge === 'end') {
    const frames=clamp(clip.frames+delta,1,clip.frames);
    return {...clip,frames,...crop(clip.curve,0,frames/clip.frames)};
  }
  return {...clip, at:Math.max(0,clip.at+delta)};
}

export function schedule(tracks, frame) {
  const include = audible(tracks);
  const cues = [];
  tracks.forEach((t,index) => {
    if (!include(t)) return;
    for (const c of t.clips) {
      if(c.muted)continue;
      const trim = Math.max(frame-c.at,0);
      if (c.frames > trim) cues.push({index, delay:Math.max(0,c.at-frame),
        offset:c.start+trim, frames:c.frames-trim,...(c.rack?.length&&!c.bypass?{rack:c.rack}:{}),...crop(c.curve,trim/c.frames,1)});
    }
  });
  return cues;
}

const validVoiceKey=value=>typeof value==='string'&&value.length>0&&value.length<=64;
export function validDuck(duck){
  const bounded=(x,min,max)=>Number.isFinite(x)&&x>=min&&x<=max;
  return duck===undefined||!!duck&&Array.isArray(duck.points)&&duck.points.length>0&&duck.points.length<=100000&&
    duck.points.every((p,i)=>Array.isArray(p)&&p.length===2&&bounded(p[0],0,86400)&&bounded(p[1],0,1)&&(!i||p[0]>duck.points[i-1][0]))&&
    bounded(duck.threshold,-75,-18)&&bounded(duck.reduction,1,36)&&bounded(duck.attack,.01,1)&&
    bounded(duck.hold,0,1)&&bounded(duck.release,.02,2)&&Array.isArray(duck.voices)&&duck.voices.every(v=>typeof v==='string')&&
    (duck.voiceKeys===undefined||Array.isArray(duck.voiceKeys)&&duck.voiceKeys.every(validVoiceKey))&&
    Array.isArray(duck.dips)&&duck.dips.length<=100000&&duck.dips.every(d=>d&&bounded(d.start,0,86400)&&
      bounded(d.end,d.start,86400)&&typeof d.enabled==='boolean'&&bounded(d.shift,-.5,.5)&&bounded(d.adjustment,-12,12));
}
function validTrack(t) {
  const int = n => Number.isSafeInteger(n) && n >= 0;
  const inRange = (v,a,b) => Number.isFinite(v) && v >= a && v <= b;
  const edge=(e,length)=>e&&[0,1].includes(e.side)&&[0,1,2,3].includes(e.shape)&&int(e.overlap)&&
    int(e.frames)&&e.frames>0&&e.frames<=e.overlap&&e.overlap<=length;
  return t && (t.extraTail===undefined||inRange(t.extraTail,0,120))
    && (t.voiceKey===undefined||validVoiceKey(t.voiceKey)) && !Object.hasOwn(t,"alternate") && validDuck(t.duck) && validRoom(t.room) && validSourceFX(t.sourceFX) && validRack(t.rack) && typeof t.name === 'string' && t.name.length <= 512
    && (t.color===undefined||int(t.color)&&t.color<10)
    && [1,2].includes(t.count) && int(t.size) && !Object.hasOwn(t,'printed')
    && (t.print===undefined||t.print&&int(t.print.at)&&int(t.print.frames)&&t.print.frames>0&&t.size>0&&
        t.print.at+t.print.frames<=86400*RATE)
    && [t.mute,t.solo].every(v=>typeof v === 'boolean')
    && inRange(t.gain,...gainRange(t)) && inRange(t.pan,-1,1)
    && (t.audacityMix===undefined||typeof t.audacityMix==='boolean')
    && inRange(t.low,-12,12) && inRange(t.high,-12,12)
    && Array.isArray(t.clips) && (t.clips.length ? t.size > 0 : !t.size && !t.sourceFX) && t.clips.every(c =>
      c && (c.cueKey===undefined||typeof c.cueKey==='string'&&c.cueKey.length<=80) && validCurve(c.curve) && int(c.at) && int(c.start) && int(c.frames) && c.frames>0
      && (c.transition===undefined||c.transition&&validCurve(c.transition.base)&&validCurve(c.transition.printed)
        && int(c.transition.length)&&edge(c.transition,c.transition.length)
        && (c.transition.other===undefined||edge(c.transition.other,c.transition.length-c.transition.overlap)
          && c.transition.side!==c.transition.other.side))
      && validRack(c.rack) && (c.bypass===undefined||typeof c.bypass==='boolean')
      && (c.label===undefined||typeof c.label==='string'&&c.label.length<=512)
      && (c.sourceName===undefined||typeof c.sourceName==='string'&&c.sourceName.length<=1024)
      && (c.loopCell===undefined||c.loopCell===true&&c.group>0)
      && (c.group===undefined||int(c.group)&&c.group>0)
      && (c.color===undefined||int(c.color)&&c.color<10)
      && [c.locked,c.muted].every(v=>v===undefined||typeof v==='boolean')
      && (c.first===undefined||int(c.first)&&c.first<=c.start)
      && (c.last===undefined||int(c.last)&&c.last>=c.start+c.frames&&c.last<=t.size)
      && c.start+c.frames<=t.size && c.at+c.frames <= RATE*86400) && validFolders(t);
}

// ASDP v1: four-byte magic, little-endian JSON length, padded UTF-8, planar Float32.
function validMarkers(markers){
  return Array.isArray(markers)&&markers.every(m=>m&&typeof m.title==='string'&&
    (m.kind===undefined||Number.isInteger(m.kind)&&m.kind>=0&&m.kind<=4)&&
    (m.pinned===undefined||typeof m.pinned==='boolean')&&
    (m.anchor===undefined||m.anchor&&typeof m.anchor.key==='string'&&m.anchor.key.length<=80&&
      Number.isSafeInteger(m.anchor.source)&&m.anchor.source>=0&&Number.isSafeInteger(m.anchor.length)&&m.anchor.length>=0)&&
    m.title.length<=4096&&Number.isFinite(m.t0)&&Number.isFinite(m.t1)&&
    m.t0>=0&&m.t1>=m.t0&&m.t1<=86400);
}
export const DIVISIONS = ['bar', '1/1', '1/2', '1/4', '1/8', '1/16', '1/32'];
export const UNITS = [1, 2, 4, 8, 16, 32];
export function validGrid(g) {
  if (!g || typeof g !== 'object' || Array.isArray(g)) return false;
  if (g.mode === 'time') {
    const s = g.seconds;
    return Number.isFinite(s) && s >= 0.001 && s <= 60 && Object.keys(g).length <= 2;
  }
  if (g.mode === 'musical') {
    const bpm = g.bpm;
    const beats = g.beats;
    const unit = g.unit;
    if (!Number.isFinite(bpm) || bpm < 20 || bpm > 400) return false;
    if (!Number.isInteger(beats) || beats < 1 || beats > 16) return false;
    if (!UNITS.includes(unit)) return false;
    if (!DIVISIONS.includes(g.division)) return false;
    if (typeof g.triplet !== 'boolean') return false;
    return true;
  }
  return false;
}

// Version 2 is only needed with Source FX. Store active channels first,
// then the alternate (original or rendered) channels for that track.
const planes=t=>t.count*(t.sourceFX?2:1);
// Version 6 stores deduplicated take audio after the active and alternate
// planes and any track render. Earlier projects retain their original layout.
const audioSizes=t=>[...Array(planes(t)).fill(t.size),...(t.print?Array(t.count).fill(t.print.frames):[]),
  ...(t.takeSizes??[]).flatMap(n=>Array(t.count).fill(n))];
const audioBytes=t=>4*audioSizes(t).reduce((sum,n)=>sum+n,0);
function hydrate(meta,channels,count){
  const {print,takeSizes,...rest}=meta;
  const track={...rest,channels:channels.slice(0,count)};
  const base=count*(track.sourceFX?2:1);
  if(track.sourceFX)track.alternate=channels.slice(count,base);
  if(takeSizes)track.clips=restoreFolders(track.clips,channels.slice(base+(print?count:0)),count);
  if(!print)return track;
  return installPrint(track,{at:print.at,channels:channels.slice(base,base+count)});
}
function docParts(tracks,markers=[],grid,master=[],picture,buses=[]) {
  for(const t of tracks){
    const n=t.channels[0]?.length;
    if((t.sourceFX&&t.alternate?.length!==t.channels.length)||
      (!t.sourceFX&&t.alternate!==undefined)||[...t.channels,...(t.alternate??[])].some(c=>!(c instanceof Float32Array)||c.length!==n))
      throw Error('Cannot save incomplete track audio');
  }
  const folders=[];
  const info = tracks.map(t => {
    const {channels,alternate,printed,...meta}=t;
    folders.push(storeFolders(meta,channels.length));
    const wet=currentPrint(t);
    if(wet)meta.print={at:wet.at,frames:wet.channels[0].length};
    return {...meta,count:channels.length,size:channels[0].length};
  });
  if (!validRouting(buses,info)||!validRack(master)||!info.every(validTrack)||!validMarkers(markers)||(grid!==undefined&&!validGrid(grid))) throw Error('Cannot save an invalid edit');
  const doc = {version:info.some(t=>t.takeSizes)?6:buses.length||info.some(t=>t.route)?5:info.some(t=>t.print)?4:info.some(t=>!t.clips.length)?3:info.some(t=>t.sourceFX)?2:1, rate:RATE, tracks:info, markers};
  if(grid!==undefined)doc.grid=grid;
  if(master.length)doc.master=master;
  if(!validPicture(picture))throw Error('Invalid picture timing');
  if(picture)doc.picture=picture;
  if(buses.length)doc.buses=buses;
  const json = new TextEncoder().encode(JSON.stringify(doc));
  const start = 8+4*Math.ceil(json.length/4);
  return {info, json, start, folders};
}

function assertDoc(data) {
  const bad = () => { throw Error('Invalid or incomplete Audacity Studio project'); };
  if (![1,2,3,4,5,6].includes(data?.version) || data.rate!==RATE || !Array.isArray(data.tracks) ||
      !data.tracks.every(validTrack)||(data.version<6&&data.tracks.some(t=>t.takeSizes))||(data.version<4&&data.tracks.some(t=>t.print))||(data.version<3&&data.tracks.some(t=>!t.clips.length))||(data.version===1&&data.tracks.some(t=>t.sourceFX))) bad();
  const markers=data.markers??[];
  if(!validMarkers(markers))bad();
  if(!validRouting(data.buses,data.tracks)||(data.version<5&&(data.buses||data.tracks.some(t=>t.route))))bad();
  if(!validPicture(data.picture)||!validRack(data.master)||(data.grid!==undefined&&!validGrid(data.grid)))bad();
  return markers;
}

const PCM_CHUNK = 4*1024*1024;

// Validate the same bounded windows we write. A late failure cancels the
// native temporary file before it can replace the last working project.
export function projectStream(tracks,markers=[],grid,master=[],picture,buses=[]) {
  const {info, json, start, folders} = docParts(tracks,markers,grid,master,picture,buses);
  const header = new Uint8Array(start);
  header.set([65,83,68,80]);
  new DataView(header.buffer).setUint32(4,json.length,true);
  header.set(json,8);
  const channels = tracks.flatMap((t,i)=>[...t.channels,...(t.alternate??[]),...(info[i].print?t.printed.channels:[]),...folders[i]]);
  function* parts(){
    yield header;
    const step = PCM_CHUNK / Float32Array.BYTES_PER_ELEMENT;
    for (const ch of channels) for (let i = 0; i < ch.length; i += step) {
      const block = ch.subarray(i,i+step);
      if (!finiteSamples(block)) throw Error('Cannot save invalid audio samples');
      yield new Uint8Array(block.buffer, block.byteOffset, block.byteLength);
    }
  }
  const size = info.reduce((n,t) => n+audioBytes(t),start);
  return {size, parts:parts()};
}

export function projectParts(...args) {
  const {size,parts} = projectStream(...args);
  return {size,parts:Array.from(parts)};
}

export function pack(tracks,markers=[],grid,master=[],picture,buses=[]) {
  const {size, parts} = projectParts(tracks,markers,grid,master,picture,buses);
  const out = new Uint8Array(size);
  let pos = 0;
  for (const part of parts) {
    out.set(part, pos);
    pos += part.byteLength;
  }
  return out.buffer;
}

export function unpack(buf) { return unpackSession(buf).tracks }
export function unpackSession(buf) {
  const bad = () => { throw Error('Invalid or incomplete Audacity Studio project'); };
  if (!buf || typeof buf.byteLength !== 'number' || buf.byteLength < 8) bad();
  let view;
  try { view = new DataView(buf); } catch { bad(); }
  if (view.getUint32(0) !== 0x41534450) bad();
  const len = view.getUint32(4,true);
  let pos=8+4*Math.ceil(len/4);
  if (pos>buf.byteLength) bad();
  let data;
  try {
    data = JSON.parse(new TextDecoder().decode(new Uint8Array(buf,8,len)));
  } catch { bad(); }
  const markers = assertDoc(data);
  const result = data.tracks.map(({count,size,...meta}) => {
    const t={count,size,...meta};
    if(pos+audioBytes(t)>buf.byteLength)bad();
    const channels = audioSizes(t).map(frames=>{
      const ch=new Float32Array(buf,pos,frames);
      pos+=frames*4;
      if (!finiteSamples(ch)) bad();
      return ch;
    });
    return hydrate(meta,channels,count);
  });
  if (pos!==buf.byteLength) bad();
  return {tracks:result,markers,...(data.grid?{grid:data.grid}:{}),...(data.master?{master:data.master}:{}),...(data.picture?{picture:data.picture}:{}),...(data.buses?{buses:data.buses}:{})};
}

export async function readProject(file,onProgress,onSamples) {
  const bad = () => { throw Error('Invalid or incomplete Audacity Studio project'); };
  const total = file?.size;
  if (!file || typeof file.slice !== 'function' || !Number.isSafeInteger(total) || total < 8) bad();
  const notify = (done) => {
    if (typeof onProgress === 'function') onProgress(done, total);
  };
  let head;
  try {
    head = await file.slice(0,8).arrayBuffer();
  } catch { bad(); }
  if (!head || head.byteLength < 8) bad();
  const view = new DataView(head);
  if (view.getUint32(0) !== 0x41534450) bad();
  const len = view.getUint32(4,true);
  const start = 8+4*Math.ceil(len/4);
  if (!Number.isSafeInteger(start) || start > total) bad();
  let header;
  try {
    header = await file.slice(0,start).arrayBuffer();
  } catch { bad(); }
  if (!header || header.byteLength !== start) bad();
  let data;
  try {
    data = JSON.parse(new TextDecoder().decode(new Uint8Array(header,8,len)));
  } catch { bad(); }
  const markers = assertDoc(data);
  let expected = start;
  for (const t of data.tracks) {
    const bytes = audioBytes(t);
    if (!Number.isSafeInteger(bytes)) bad();
    expected += bytes;
    if (!Number.isSafeInteger(expected) || expected > total) bad();
  }
  if (expected !== total) bad();
  notify(start);
  const result = [];
  let pos = start;
  for (const {count,size,...meta} of data.tracks) {
    const channels = [];
    const sizes=audioSizes({count,size,...meta});
    for (let c = 0; c < sizes.length; c++) {
      const frames=sizes[c];
      const ch = new Float32Array(frames);
      let off = 0;
      while (off < frames) {
        const want = Math.min(frames - off, Math.floor(PCM_CHUNK/4));
        const bytes = want*4;
        let part;
        try {
          part = await file.slice(pos,pos+bytes).arrayBuffer();
        } catch { bad(); }
        if (!part || part.byteLength !== bytes) bad();
        const vals = new Float32Array(part);
        if (vals.length !== want || !finiteSamples(vals)) bad();
        ch.set(vals, off);
        off += want;
        if (c<count) onSamples?.(ch,off);
        pos += bytes;
        notify(pos);
      }
      channels.push(ch);
    }
    result.push(hydrate(meta,channels,count));
  }
  if (pos !== total) bad();
  return {tracks:result,markers,...(data.grid?{grid:data.grid}:{}),...(data.master?{master:data.master}:{}),...(data.picture?{picture:data.picture}:{}),...(data.buses?{buses:data.buses}:{})};
}
