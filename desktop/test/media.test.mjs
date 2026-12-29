import test from 'node:test';
import assert from 'node:assert/strict';
import {place} from '../ui/media.js';
import {pickedFile} from '../ui/recent.js';
import {makeTrack,pack,unpack,RATE} from '../ui/session.js';

const source=(name='Cue',channels=1)=>makeTrack(name,Array.from({length:channels},()=>Float32Array.of(.2,.4,.6,.8)));
test('place on a channel-matched lane, extend handles and round-trip the source',()=>{
  const t=source('Guide'),s=source();
  s.clips[0]={...s.clips[0],start:1,frames:2};
  const next=place([t],[s],0,RATE*12.5);
  const [lane]=unpack(pack(next.tracks));
  assert.deepEqual(lane.clips[1],{at:600000,start:5,frames:2,first:4,last:8,label:'Cue'});
  assert.equal(lane.channels[0][4],s.channels[0][0]);
  assert.throws(()=>place([t],[s],0,3));
  assert.throws(()=>place([t],[s,source('Stereo',2)],0,900,'sequence'));
  assert.equal(t.clips.length,1);
});
test('stack 6 sources in sync or append in order with one destination',()=>{
  const inputs=Array.from({length:6},(_,i)=>source('File '+i));
  const stack=place([],inputs,-1,489);
  assert.equal(stack.tracks.length,6);
  assert.ok(stack.tracks.every(t=>t.clips[0].at===489));
  const seq=place([],inputs,-1,12,'sequence');
  assert.deepEqual(seq.tracks[0].clips.map(c=>c.at),[12,16,20,24,28,32]);
});
test('native media reads remain bounded and reject stale or incomplete files',async()=>{
  const size=2**22+560;
  const file=pickedFile({id:17,size,name:'Cue.wav',modified:'16'},async(cmd,{count,offset,id})=>{
    assert.equal(cmd,'recent_read');assert.equal(id,17);assert.ok(count<=2**21);
    return new Uint8Array(count).fill(offset%19).buffer;
  });
  assert.equal((await file.arrayBuffer()).byteLength,size);
  assert.deepEqual(new Uint8Array(await file.slice(9,11).arrayBuffer()),Uint8Array.of(9,9));
  assert.throws(()=>pickedFile({size:null},()=>{}));
  await assert.rejects(pickedFile({size:50},()=>new ArrayBuffer(20)).arrayBuffer());
});
