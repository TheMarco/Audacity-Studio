import test from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack,pack,readProject,unpack,duration,mixDuration} from '../ui/session.js';
import {currentPrint,playbackTrack,unfreeze,invalidatePrints} from '../ui/freeze-state.js';
import {freezeTrack,withTail} from '../ui/freeze.js';

test('stereo freeze caches pre-fader, survives both session readers and invalidates on upstream edits',async()=>{
  const source=makeTrack('Bed',[Float32Array.of(.4,.1),Float32Array.of(.1,.6)],4000);
  source.gain=-6;source.pan=.6;source.low=4;source.room={mix:.25,decay:.7};
  const frozen=await freezeTrack(source,.125,async(t,a,b)=>{
    assert.equal(t.gain,0);assert.equal(t.pan,0);assert.equal(a,4000);assert.equal(b,10002);
    const wet=t.channels.map(()=>new Float32Array(b-a));wet[1][1120]=.125;return wet;
  });
  assert.equal(duration([frozen]),10002);assert.equal(mixDuration([frozen]),10002);
  const bytes=pack([frozen,makeTrack('B',[Float32Array.of(.75)])]);
  for(const [t,b] of [unpack(bytes),(await readProject(new Blob([bytes]))).tracks]){
    t.gain=-12;t.pan=.2;
    assert.equal(b.channels[0][0],.75);
    const wet=playbackTrack(t);
    assert.equal(wet.channels[1][1120],.125);assert.equal(wet.low,0);assert(!wet.room);
    assert.equal(wet.pan,.2);assert.equal(wet.gain,-12);
    const dry=unfreeze(t);
    assert.equal(duration([dry]),10002);
    assert.equal(mixDuration([dry]),10002);
    assert.equal(duration([wet]),10002);
    assert.equal(mixDuration([wet]),10002);
    assert.deepEqual(dry.channels,source.channels);assert.equal(dry.low,4);
    const edits=[{...t,clips:[{...t.clips[0],at:1210}]}];invalidatePrints(edits);
    assert(!edits[0].printed);
    assert(!currentPrint({...t,low:0}));assert(!currentPrint({...t,channels:[t.channels[0].slice(),t.channels[1]]}));
    assert(currentPrint(t));
  }
});
test('failed or truncated renders leave the source intact',async()=>{
  const t=makeTrack('Voice',[new Float32Array(500)]);
  await assert.rejects(freezeTrack(t,1,async()=>{throw Error('out of space')}),/out of space/);
  await assert.rejects(freezeTrack(t,1,async()=>[new Float32Array(48500).fill(.5)]),/audible/);
  await assert.rejects(freezeTrack(t,0,async()=>[new Float32Array(400)]),/incomplete/i);
  assert.equal(t.channels[0].length,500);assert(!t.printed);
});

test('live tails apply only to the last audible clip and never change source duration',async()=>{
  const t=makeTrack('Room',[new Float32Array(48000)]);
  t.room={mix:.5,decay:1.8};
  assert.equal(mixDuration([t]),4*48000);
  const changed=withTail(t,1.5);
  assert.equal(changed.clips[0].frames,48000);
  assert.equal(mixDuration(unpack(pack([changed]))),120000);
  assert.equal(duration([withTail(changed,0)]),48000);
  assert.throws(()=>withTail(t,-1));
  const silent=await freezeTrack({...t,room:undefined},2,async(t,a,b)=>[new Float32Array(b-a)]);
  assert.equal(mixDuration([unfreeze(silent)]),48000);
  assert.equal(mixDuration([silent]),144000);
  changed.clips.push({...t.clips[0],at:4*48000,muted:true});
  assert.equal(duration([changed]),5*48000);
  assert.equal(mixDuration([changed]),120000);
  assert.equal(mixDuration([{...changed,mute:true}]),0);
  assert.equal(mixDuration([{...changed,clips:changed.clips.map(c=>({...c,muted:true}))}]),0);
});
