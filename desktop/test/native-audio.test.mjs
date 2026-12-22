import test from 'node:test';
import assert from 'node:assert/strict';
import {nativePlay,readTake,clearAudio} from '../ui/native-audio.js';
import {makeTrack} from '../ui/session.js';

test('overdub stays on the original timeline and preserves a late stereo input',()=>{
  const bytes=new ArrayBuffer(28);
  new Uint32Array(bytes,0,3).set([2,35,1]);
  new Float32Array(bytes,12).set([.125,-.25,.5,.75]);
  const take=readTake(bytes,96000);
  assert.equal(take.at,96035);
  assert.deepEqual(take.channels.map(c=>Array.from(c)),[[.125,.5],[-.25,.75]]);
  assert.equal(take.interrupted,true);
  assert.throws(()=>readTake(bytes.slice(0,20-4),0));
});

test('seeks reuse PCM, serialize stop before start, and discard canceled play',async()=>{
  const calls=[];
  globalThis.window=globalThis;
  globalThis.__TAURI__={core:{invoke:async(name,args)=>{
    calls.push(name);
    if(name==='audio_source')assert.deepEqual([...new Float32Array(args.buffer,4)],[.5,.25]);
    if(name==='audio_start')assert.equal(args.plan.tracks[0].channels[0],1);
  }}};
  const t=makeTrack('Test',[Float32Array.of(1,.5,.25).subarray(1)]);
  const start=cancel=>nativePlay([t],0,2,{},false,()=>cancel,assert.fail);
  try{
    const s=await start(false);
    s.stop();
    const next=await start(false);
    await next.stop();
    assert.equal(await start(true),null);
    assert.deepEqual(calls,['audio_release','audio_source','audio_start','audio_stop','audio_release','audio_start','audio_stop']);
  }finally{clearAudio();await start(true);delete globalThis.window;delete globalThis.__TAURI__}
});
