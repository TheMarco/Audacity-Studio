import test from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack} from '../ui/session.js';
import {valueAt} from '../ui/envelope.js';
import {razor,slip,crossfade,stretch} from '../ui/clip-tools.js';

test('razor all splits across tracks and retains a valid selection and source offsets',()=>{
  const a=makeTrack('a',[new Float32Array(90)]);
  a.clips.push({at:5,start:20,frames:40});
  const b=makeTrack('b',[new Float32Array(35)],10);
  const cut=razor([a,b],20,0,1,true);
  assert.equal(cut.count,3);assert.equal(cut.selected,3);
  assert.deepEqual(cut.tracks[0].clips[3],{at:20,start:35,frames:25});
  assert.equal(cut.tracks[1].clips[1].start,10);
  assert.equal(a.clips.length,2);
  assert.equal(razor([a,b],0,0,1,true).count,0);
});
test('slip clamps the source without moving the edit',()=>{
  const c={at:20,start:8,frames:20};
  assert.deepEqual(slip(c,10,32),{...c,start:0});
  assert.deepEqual(slip(c,-9,32),{...c,start:12});
});
test('crossfade power is flat through the overlap and timing is unchanged',()=>{
  const a={at:0,start:0,frames:300},b={at:200,start:10,frames:500};
  const [l,r]=crossfade([a,b],1);
  for(let i=0;i<=100;i++){
    const power=valueAt(l.curve,(200+i)/300)**2+valueAt(r.curve,i/500)**2;
    assert.ok(Math.abs(power-1)<.001);
  }
  assert.equal(a.curve,undefined);
  assert.throws(()=>crossfade([a,{...b,at:300}],0));
});
test('stretch uses the tempo processor, corrects rounding only, rejects invalid results',async()=>{
  const fx={channels:[new Float32Array(96000)],apply:async(id,p)=>{
    assert.equal(id,'builtin:Change Tempo');assert.equal(p.Percentage,25);
    return [new Float32Array(76775)];
  }};
  assert.equal((await stretch(fx,76800))[0].length,76800);
  await assert.rejects(stretch({...fx,apply:async()=>fx.channels},76800));
  await assert.rejects(stretch(fx,0));
});
