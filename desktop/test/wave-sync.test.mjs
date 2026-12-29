import test from 'node:test';
import assert from 'node:assert/strict';
import {matchAudio,matchChannels,excerpts,syncWindows,assess,alignedTracks} from '../ui/wave-sync.js';
import {dips,duckPoints,voiceSelected,withDucking} from '../ui/ducking.js';
import {makeTrack,pack,unpack} from '../ui/session.js';

test('common waveform recovers one rigid offset with inverted polarity and does not guess through drift',()=>{
  let seed=777;
  const sample=()=>((seed=(Math.imul(seed,1664525)+1013904223)>>>0)/4294967296-.5);
  const ref=Float32Array.from({length:48000*4},sample),lag=15696;
  const mic=Float32Array.from(ref,(_,i)=>-.5*(ref[i-lag]||0)+.02*sample());
  const first=matchAudio(ref,mic);
  assert.equal(first.offset,-lag);
  assert.equal(first.inverted,true);
  assert.ok(first.confidence>.95);
  assert.equal(matchAudio(mic,ref).offset,lag);
  const unrelated=matchAudio(ref,Float32Array.from(ref,sample));
  assert.throws(()=>assess([unrelated]),/reliable/);
  assert.ok(assess([first,unrelated]).partial);
  assert.throws(()=>assess([first,{...first,offset:first.offset+97}]),/drift/);
});
test('sparse slates retain their precise sample position and preview anchor',()=>{
  const ref=new Float32Array(12*48000),mic=ref.slice(),lag=15699;
  ref[13637]=mic[13637+lag]=.81;
  const slate=matchAudio(ref,mic);
  assert.equal(slate.offset,-lag);assert.equal(slate.anchor,13637);assert.ok(slate.confidence>.95);
  ref.fill(.125);assert.ok(matchAudio(ref,ref).confidence<.1);
  assert.deepEqual(syncWindows(90*48000).map(([t])=>t/48000),[0,72,36]);
});
test('use the shared channel even when scratch audio is louder and reject conflicting delays',()=>{
  let seed=47;
  const left=Float32Array.from({length:48000},()=>((seed=(Math.imul(seed,1664525)+1013904223)>>>0)/4294967296-.5));
  const right=new Float32Array(48000),mic=right.slice();
  right[12003]=.08;mic[13443]=.1;
  const ref=excerpts({channels:[left,right]},{start:0},0,48000);
  const shared=matchChannels(ref,[mic]);
  assert.equal(shared.offset,-1440);assert.equal(shared.anchor,12003);
  assert.throws(()=>matchChannels([right,mic],[right]),/different offsets/);
});
test('alignment moves only the target and preserves all source samples',()=>{
  const c={at:15696,frames:10000,start:84},later={...c,at:40000};
  const lane={clips:[c,later],channels:[new Float32Array(24000)]};
  const moved=alignedTracks([lane],0,c,0)[0];
  assert.equal(moved.clips[0].at,0);
  assert.equal(c.at,15696);
  assert.equal(moved.channels,lane.channels);
  assert.equal(moved.clips[1],later);
  assert.throws(()=>alignedTracks([lane],0,c,35000),/occupies/);
  assert.throws(()=>alignedTracks([lane],0,c,-1),/before zero/);
});
test('individual timing, depth and skips on a regenerated duck envelope',()=>{
  const levels=new Float32Array(400);levels.fill(1,100,130);levels.fill(.15,140,150);levels.fill(.7,200,250);
  const plan={dips:dips(levels,-32),reduction:6,hold:.125,attack:.25,release:.125};
  assert.equal(plan.dips.length,2);
  Object.assign(plan.dips[0],{shift:-.25,adjustment:6});plan.dips[1].enabled=false;
  assert.deepEqual(duckPoints(plan),[[.5,1],[.75,10**(-12/20)],[1.375,10**(-12/20)],[1.5,1]]);
});

test('ducking follows the right mic after a rename, reorder, replacement and reload',()=>{
  const [music,first,second]=['Music','Mic','Mic'].map(name=>makeTrack(name,[new Float32Array(48000)]));
  const plan={threshold:-42,attack:.15,hold:.18,release:.4,reduction:12,
    dips:[{start:.2,end:.45,shift:0,adjustment:0,enabled:true}]};
  const edited=withDucking([music,first,second],0,plan,[second]);
  assert(!second.voiceKey&&!first.voiceKey&&!music.duck);
  const [voice,bed,other]=unpack(pack([{...edited[2],name:'Guest'},edited[0],edited[1]]));
  assert(voiceSelected(bed.duck,voice));
  assert(!voiceSelected(bed.duck,other));
  assert(voiceSelected({voices:['Mic']},other));
  const [same,next,secondMic]=withDucking([voice,bed,other],1,bed.duck,[other]);
  assert(!voiceSelected(next.duck,same));
  assert(voiceSelected(next.duck,secondMic));
  assert(!voiceSelected(next.duck,makeTrack('Mic',[new Float32Array(1)])));
});
