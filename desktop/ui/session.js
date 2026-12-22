import {validRack} from './rack.js';
import {validCurve,crop} from './envelope.js';
// Times are integral project frames. Undo snapshots share immutable PCM.
export const RATE = 48000;
export const clamp = (x, min, max) => Math.max(min, Math.min(x, max));
export const db = value => Math.pow(10, value / 20);
export const duration = tracks => tracks.reduce((end, t) =>
  t.clips.reduce((n,c) => Math.max(n,c.at+c.frames),end), 0);

export function makeTrack(name, channels, at = 0) {
  return {name, channels, gain: 0, pan: 0, mute: false, solo: false,
    low: 0, high: 0, clips: [{at, start: 0, frames: channels[0].length}]};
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
  const solo = tracks.some(t => t.solo);
  const cues = [];
  tracks.forEach((t,index) => {
    if (t.mute || (solo && !t.solo)) return;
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
  return t && validRack(t.rack) && typeof t.name === 'string' && t.name.length <= 512
    && [1,2].includes(t.count) && int(t.size) && t.size > 0
    && [t.mute,t.solo].every(v=>typeof v === 'boolean')
    && inRange(t.gain,-60,12) && inRange(t.pan,-1,1)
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

export function pack(tracks,markers=[],grid,master=[]) {
  const info = tracks.map(({channels,...meta}) => ({
    ...meta, count:channels.length, size:channels[0].length
  }));
  if (!validRack(master)||!info.every(validTrack)||!validMarkers(markers)||(grid!==undefined&&!validGrid(grid))) throw Error('Cannot save an invalid edit');
  const doc = {version:1, rate:RATE, tracks:info, markers};
  if(grid!==undefined)doc.grid=grid;
  if(master.length)doc.master=master;
  const json = new TextEncoder().encode(JSON.stringify(doc));
  const start = 8+4*Math.ceil(json.length/4);
  const bytes = info.reduce((n,t) => n+4*t.size*t.count,start);
  const out = new Uint8Array(bytes);
  out.set([65,83,68,80]);
  new DataView(out.buffer).setUint32(4,json.length,true);
  out.set(json,8);
  let pos = start;
  for (const {channels} of tracks) for (const ch of channels) {
    new Float32Array(out.buffer,pos,ch.length).set(ch);
    pos+=ch.byteLength;
  }
  return out.buffer;
}

export function unpack(buf) { return unpackSession(buf).tracks }
export function unpackSession(buf) {
  const bad = () => { throw Error('Invalid or incomplete Studio Preview project'); };
  if (buf.byteLength < 8) bad();
  const view = new DataView(buf);
  if (view.getUint32(0) !== 0x41534450) bad();
  const len = view.getUint32(4,true);
  let pos=8+4*Math.ceil(len/4);
  if (pos>buf.byteLength) bad();
  const data = JSON.parse(new TextDecoder().decode(new Uint8Array(buf,8,len)));
  if (data?.version!==1 || data.rate!==RATE || !Array.isArray(data.tracks) ||
      !data.tracks.every(validTrack)) bad();
  const result = data.tracks.map(({count,size,...meta}) => {
    if (pos+size*4*count>buf.byteLength) bad();
    const channels = Array.from({length:count},() => {
      const ch=new Float32Array(buf,pos,size);
      pos+=size*4;
      if (!ch.every(Number.isFinite)) bad();
      return ch;
    });
    return {...meta,channels};
  });
  if (pos!==buf.byteLength) bad();
  const markers=data.markers??[];
  if(!validMarkers(markers))bad();
  if(!validRack(data.master)||(data.grid!==undefined&&!validGrid(data.grid)))bad();
  return {tracks:result,markers,...(data.grid?{grid:data.grid}:{}),...(data.master?{master:data.master}:{})};
}
