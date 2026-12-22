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

test('large sources use bounded packets, retain sliced offsets and omit alternate samples',async()=>{
  const {nativeWave}=await import('../ui/native-audio.js');
  globalThis.window=globalThis;
  const source=new Float32Array(1100002);
  source[0]=1;source[1]=.5;source[1100000]=.75;
  const t=makeTrack('Vocal',[source.subarray(1,1100001)]);
  t.alternate=[source];
  const parts=[];
  let ended=false;
  globalThis.__TAURI__={core:{invoke:async(name,args)=>{
    if(name==='audio_part'){
      assert.ok(args.length<=2**21+12);
      const view=new DataView(args.buffer);
      assert.equal(view.getUint32(8,true),1100000);
      parts.push([view.getUint32(4,true),view.getFloat32(12,true),view.getFloat32(args.length-4,true)]);
    }else if(name==='audio_mix_begin'){
      assert.equal(args.bits,32);
      assert.equal(args.plan.tracks[0].alternate,undefined);
    }else if(name==='audio_mix_read'){
      const out=new ArrayBuffer(4+44+8*4);
      new DataView(out).setFloat32(0,.5,true);
      return out;
    }else if(name==='audio_mix_end')ended=true;
    else assert.equal(name,'audio_release');
  }}};
  try{
    const wave=nativeWave([t],'float',{until:4});
    let n=0;
    for await(const part of wave.parts)n+=part.length;
    assert.equal(n,wave.size);assert.equal(wave.peak,.5);assert.ok(ended);
    assert.deepEqual(parts,[[0,.5,0],[524288,0,0],[1048576,0,.75]]);
  }finally{clearAudio();await nativePlay([],0,0,{},false,()=>true,assert.fail);delete globalThis.__TAURI__;delete globalThis.window}
});
