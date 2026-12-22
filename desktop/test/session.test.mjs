import test from 'node:test';
import assert from 'node:assert/strict';
import {adjust, duration, makeTrack, pack, schedule, split, unpack, unpackSession} from '../ui/session.js';
import {fades,fadeTimes,valueAt,gainPoint} from '../ui/envelope.js';
import {measure,correlation} from '../ui/mixer.js';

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

test('clip fades keep their exact level through splits, trims, seek and project save',()=>{
  const t=track(),c=fades(t.clips[0],4,2);
  assert.deepEqual(fadeTimes(c),[4,2]);
  const [a,b]=split(c,5);
  assert.equal(valueAt(a.curve,1),.5);
  assert.equal(valueAt(b.curve,0),.5);
  assert.deepEqual(adjust(c,'start',2).curve,b.curve);
  t.clips=[a,b];
  assert.deepEqual(unpack(pack([t])),[t]);
  assert.ok(Math.abs(schedule([t],6)[0].curve[0][1]-.75)<1e-9);
  assert.throws(()=>fades(c,4,3));
  assert.deepEqual(fades(c,0,0),track().clips[0]);
  t.clips=[{...a,curve:[[0,1],[1,2]]}];
  assert.throws(()=>pack([t]));
});

test('point and region markers round trip and reject backwards ranges',()=>{
  const markers=[{title:'A',t0:0,t1:0},{title:'Verse 🎵',t0:.125,t1:3.75}];
  assert.deepEqual(unpackSession(pack([track()],markers)),{tracks:[track()],markers});
  assert.throws(()=>pack([track()],[{title:'Invalid',t0:3,t1:2}]));
});
test('RMS, peak and phase for silence, identical and opposite stereo channels',()=>{
  const left=Float32Array.of(.5,-.5,.5,-.5);
  assert.deepEqual(measure(left),{peak:.5,rms:.5});
  assert.equal(correlation(left,left),1);
  assert.equal(correlation(left,left.map(x=>-x)),-1);
  assert.equal(correlation(left,new Float32Array(4)),null);
});

test('envelope edits reuse nearby handles and keep the previous undo state immutable',()=>{
  const clip=track().clips[0],first=gainPoint(clip,3,.25);
  const next=gainPoint(first,4,.5,1);
  assert.deepEqual(first.curve,[[0,1],[.5,.25],[1,1]]);
  assert.deepEqual(next.curve,[[0,1],[.5,.5],[1,1]]);
  assert.deepEqual(gainPoint(next,3,null),clip);
  assert.throws(()=>gainPoint(clip,7,.1));
  assert.throws(()=>gainPoint(clip,2,-1));
});
