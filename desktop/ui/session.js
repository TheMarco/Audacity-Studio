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
export const duration = tracks => tracks.reduce((end, t) =>
  t.clips.reduce((n,c) => Math.max(n,c.at+c.frames),end), 0);

// Full mixes end at the last audible clip. The timeline and aligned stems
// still need every track, including tracks muted for the current mix.
function audible(tracks) {
  const solo = tracks.some(t => t.solo);
  return t => !t.mute && (!solo || t.solo);
}
export const mixDuration = tracks => duration(tracks.filter(audible(tracks)));

export function makeTrack(name, channels, at = 0) {
  return {name, channels, gain: 0, pan: 0, mute: false, solo: false,
    low: 0, high: 0, clips: [{at, start: 0, frames: channels[0].length}]};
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
    {at: frame, start: clip.start + left, frames: clip.frames - left, ...crop(clip.curve,left/clip.frames,1)}];
}

export function adjust(clip, edge, delta) {
  if (edge === 'start') {
    const cut = clamp(delta, 0, clip.frames - 1);
    return {at:clip.at+cut, start:clip.start+cut, frames:clip.frames-cut,...crop(clip.curve,cut/clip.frames,1)};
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
      const trim = Math.max(frame-c.at,0);
      if (c.frames > trim) cues.push({index, delay:Math.max(0,c.at-frame),
        offset:c.start+trim, frames:c.frames-trim,...crop(c.curve,trim/c.frames,1)});
    }
  });
  return cues;
}

function validTrack(t) {
  const int = n => Number.isSafeInteger(n) && n >= 0;
  const inRange = (v,a,b) => Number.isFinite(v) && v >= a && v <= b;
  return t && !Object.hasOwn(t,"alternate") && validSourceFX(t.sourceFX) && validRack(t.rack) && typeof t.name === 'string' && t.name.length <= 512
    && [1,2].includes(t.count) && int(t.size) && t.size > 0
    && [t.mute,t.solo].every(v=>typeof v === 'boolean')
    && inRange(t.gain,...gainRange(t)) && inRange(t.pan,-1,1)
    && (t.audacityMix===undefined||typeof t.audacityMix==='boolean')
    && inRange(t.low,-12,12) && inRange(t.high,-12,12)
    && Array.isArray(t.clips) && t.clips.length && t.clips.every(c =>
      c && validCurve(c.curve) && int(c.at) && int(c.start) && int(c.frames) && c.frames>0
      && c.start+c.frames<=t.size && c.at+c.frames <= RATE*86400);
}

// ASDP v1: four-byte magic, little-endian JSON length, padded UTF-8, planar Float32.
function validMarkers(markers){
  return Array.isArray(markers)&&markers.every(m=>m&&typeof m.title==='string'&&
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
function hydrate(meta,channels,count){
  if(!meta.sourceFX)return {...meta,channels};
  return {...meta,channels:channels.slice(0,count),alternate:channels.slice(count)};
}
function docParts(tracks,markers=[],grid,master=[]) {
  for(const t of tracks){
    const n=t.channels[0]?.length;
    if((t.sourceFX&&t.alternate?.length!==t.channels.length)||
      (!t.sourceFX&&t.alternate!==undefined)||[...t.channels,...(t.alternate??[])].some(c=>!(c instanceof Float32Array)||c.length!==n))
      throw Error('Cannot save incomplete track audio');
  }
  const info = tracks.map(({channels,alternate,...meta}) => ({
    ...meta, count:channels.length, size:channels[0].length
  }));
  if (!validRack(master)||!info.every(validTrack)||!validMarkers(markers)||(grid!==undefined&&!validGrid(grid))) throw Error('Cannot save an invalid edit');
  const doc = {version:info.some(t=>t.sourceFX)?2:1, rate:RATE, tracks:info, markers};
  if(grid!==undefined)doc.grid=grid;
  if(master.length)doc.master=master;
  const json = new TextEncoder().encode(JSON.stringify(doc));
  const start = 8+4*Math.ceil(json.length/4);
  return {info, json, start};
}

function assertDoc(data) {
  const bad = () => { throw Error('Invalid or incomplete Studio Preview project'); };
  if (![1,2].includes(data?.version) || data.rate!==RATE || !Array.isArray(data.tracks) ||
      !data.tracks.every(validTrack)||(data.version===1&&data.tracks.some(t=>t.sourceFX))) bad();
  const markers=data.markers??[];
  if(!validMarkers(markers))bad();
  if(!validRack(data.master)||(data.grid!==undefined&&!validGrid(data.grid)))bad();
  return markers;
}

const PCM_CHUNK = 4*1024*1024;

// Validate the same bounded windows we write. A late failure cancels the
// native temporary file before it can replace the last working project.
export function projectStream(tracks,markers=[],grid,master=[]) {
  const {info, json, start} = docParts(tracks,markers,grid,master);
  const header = new Uint8Array(start);
  header.set([65,83,68,80]);
  new DataView(header.buffer).setUint32(4,json.length,true);
  header.set(json,8);
  const channels = tracks.flatMap(t=>[...t.channels,...(t.alternate??[])]);
  function* parts(){
    yield header;
    const step = PCM_CHUNK / Float32Array.BYTES_PER_ELEMENT;
    for (const ch of channels) for (let i = 0; i < ch.length; i += step) {
      const block = ch.subarray(i,i+step);
      if (!finiteSamples(block)) throw Error('Cannot save invalid audio samples');
      yield new Uint8Array(block.buffer, block.byteOffset, block.byteLength);
    }
  }
  const size = info.reduce((n,t) => n+4*t.size*planes(t),start);
  return {size, parts:parts()};
}

export function projectParts(...args) {
  const {size,parts} = projectStream(...args);
  return {size,parts:Array.from(parts)};
}

export function pack(tracks,markers=[],grid,master=[]) {
  const {size, parts} = projectParts(tracks,markers,grid,master);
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
  const bad = () => { throw Error('Invalid or incomplete Studio Preview project'); };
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
    const n=planes({count,sourceFX:meta.sourceFX});
    if (pos+size*4*n>buf.byteLength) bad();
    const channels = Array.from({length:n},() => {
      const ch=new Float32Array(buf,pos,size);
      pos+=size*4;
      if (!finiteSamples(ch)) bad();
      return ch;
    });
    return hydrate(meta,channels,count);
  });
  if (pos!==buf.byteLength) bad();
  return {tracks:result,markers,...(data.grid?{grid:data.grid}:{}),...(data.master?{master:data.master}:{})};
}

export async function readProject(file,onProgress,onSamples) {
  const bad = () => { throw Error('Invalid or incomplete Studio Preview project'); };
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
    const bytes = t.size*4*planes(t);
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
    const n=planes({count,sourceFX:meta.sourceFX});
    for (let c = 0; c < n; c++) {
      const ch = new Float32Array(size);
      let off = 0;
      while (off < size) {
        const want = Math.min(size - off, Math.floor(PCM_CHUNK/4));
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
  return {tracks:result,markers,...(data.grid?{grid:data.grid}:{}),...(data.master?{master:data.master}:{})};
}
