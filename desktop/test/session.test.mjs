import test from 'node:test';
import assert from 'node:assert/strict';
import {adjust, duration, makeTrack, pack, schedule, split, unpack} from '../ui/session.js';

const track=()=>makeTrack('Écho 🎹',[Float32Array.of(0,.25,-.5,.125,1,0)],3);

test('splitting after a trim keeps absolute times and original samples',()=>{
  const t=track();
  const c=adjust(t.clips[0],'start',1);
  t.clips=split(c,6);
  assert.deepEqual(t.clips,[{at:4,start:1,frames:2},{at:6,start:3,frames:3}]);
  assert.deepEqual(schedule([t],5),[{index:0,offset:2,delay:0,frames:1},{index:0,offset:3,delay:1,frames:3}]);
  assert.equal(duration([t]),9);
  assert.deepEqual(split(c,4),[c]);
  assert.deepEqual(split(c,9),[c]);
  assert.equal(adjust(c,'end',-99).frames,1);
  assert.equal(adjust(c,'move',-99).at,0);
});

test('solo respects mute and a seek beyond the last sample returns silence',()=>{
  const a=track(),b=track();
  b.solo=true;
  assert.deepEqual(schedule([a,b],0),[{index:1,delay:3,offset:0,frames:6}]);
  assert.deepEqual(schedule([a,b],9),[]);
  b.mute=true;
  assert.deepEqual(schedule([a,b],0),[]);
});

test('a project round trip preserves source PCM, clip references and mixer settings',()=>{
  const a=track(),b=track();
  a.clips=split(a.clips[0],6);
  a.pan=-.43;b.low=5;b.gain=-5.5;b.high=-2;b.mute=true;
  b.channels.push(b.channels[0].slice().reverse());
  const buf=pack([a,b]);
  assert.deepEqual(unpack(buf),[a,b]);
  assert.throws(()=>unpack(buf.slice(0,-4)));
  new DataView(buf).setFloat32(buf.byteLength-4,NaN,true);
  assert.throws(()=>unpack(buf));
  a.clips[0].frames=500;
  assert.throws(()=>pack([a]));
});
