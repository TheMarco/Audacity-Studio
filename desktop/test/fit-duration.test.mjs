import test from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack,pack,unpack,RATE} from '../ui/session.js';
import {fitDuration,seamBounds,fitPreview} from '../ui/fit-duration.js';

const sources=()=>[1,2,3,4].map(i=>makeTrack('Part '+i,[new Float32Array(RATE*6)],RATE));
const clips=list=>list.map(track=>({track,clip:track.clips[0]}));
test('fitting a bed skips or repeats the same section per stem and preserves the ending through save',()=>{
  const original=sources(),join=RATE*3;
  for(const target of [4.25*RATE,8*RATE]){
    const plan=fitDuration(original,clips(original),target,join,RATE/2,RATE/2);
    assert.equal(plan.at,RATE+join);
    for(const t of unpack(pack(plan.tracks))){
      const [head,tail]=t.clips;
      assert.equal(head.at,RATE);
      assert.equal(head.start,0);
      assert.equal(head.frames,join+480);
      assert.equal(tail.start+tail.frames,RATE*6);
      assert.equal(tail.at+tail.frames,RATE+target);
      assert.equal(head.group,plan.tracks[0].clips[0].group);
      assert.equal(tail.group,plan.tracks[0].clips[1].group);
      assert.notEqual(head.group,tail.group);
    }
  }
  assert(original.every(t=>t.clips.length===1&&t.clips[0].frames===6*RATE));
});
test('protected regions, locks, dissimilar starts and occupied extensions reject the complete request',()=>{
  const t=sources(),plan=()=>fitDuration(t,clips(t),8*RATE,3*RATE,RATE/2,RATE/2);
  assert.throws(()=>seamBounds(6*RATE,13*RATE,0,0));
  assert.throws(()=>fitDuration(t,clips(t),8*RATE,RATE*2,RATE/2,RATE/2));
  t[3].clips[0].at++;
  assert.throws(plan,/aligned/);
  t[3].clips[0].at--;t[3].clips[0].locked=true;
  assert.throws(plan,/unlocked/);
  delete t[3].clips[0].locked;
  t[3].clips.push({...t[3].clips[0],at:7*RATE});
  assert.throws(plan,/occupies/);
  assert.equal(t[0].clips.length,1);
});

test('muted stems audition as a group without changing the project mix or the clip inserts',()=>{
  const tracks=sources();
  tracks[3].solo=true;
  const parts=clips(tracks).slice(0,2);
  const rack=[{type:'gain',db:-12,hz:0,q:1,bypass:false}];
  for(const {track,clip} of parts){
    track.mute=true;
    clip.muted=true;clip.rack=rack;
    track.clips.unshift({at:0,start:0,frames:12000});
  }
  const plan=fitDuration(tracks,parts,4.25*RATE,3*RATE,RATE/2,RATE/2);
  const heard=fitPreview(tracks,parts,plan.tracks);
  assert.equal(heard.length,2);
  for(const lane of heard){
    assert(!lane.solo&&!lane.mute);
    assert.equal(lane.clips.length,2);
    assert(lane.clips.every(c=>!c.muted&&c.rack===rack&&c.at>=RATE));
  }
  for(const t of plan.tracks.slice(0,2))assert(t.mute&&t.clips.slice(1).every(c=>c.muted&&c.rack===rack));
  assert(plan.tracks[3].solo&&tracks[3].solo);
});
