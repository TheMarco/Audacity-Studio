import test from 'node:test';
import assert from 'node:assert/strict';
import {nativePlay,nativeWave,readTake,originalTake,releaseTake,clearAudio} from '../ui/native-audio.js';
import {decodeWav} from '../ui/wav.js';
import {captureInput} from '../ui/audio.js';
import {duration,makeTrack} from '../ui/session.js';

test('compatibility recording keeps the final chunk after an input error',async()=>{
  let recorder,stopped=false,received;
  const stream={getTracks:()=>[{stop(){stopped=true}}]};
  globalThis.MediaRecorder=class {
    start(){recorder=this}
  };
  try{
    captureInput(stream,(blob,interrupted)=>{received={blob,interrupted}});
    recorder.ondataavailable({data:new Blob(['first'],{type:'audio/webm'})});
    recorder.onerror();
    assert.equal(stopped,true);
    assert.equal(received,undefined);
    recorder.ondataavailable({data:new Blob(['last'])});
    recorder.onstop();
    assert.equal(received.interrupted,true);
    assert.equal(received.blob.type,'audio/webm');
    assert.equal(await received.blob.text(),'firstlast');
  }finally{delete globalThis.MediaRecorder}
});

test('full mixes stop at audible clips while selections and stems keep their requested length',()=>{
  const lead=makeTrack('Lead',[new Float32Array(48000)],48000);
  const guide=makeTrack('Guide',[new Float32Array(48000)],19*48000);
  const tracks=[lead,guide];
  const mix=opts=>nativeWave(tracks,'float',opts).frames;
  assert.equal(mix(),960000);
  guide.mute=true;
  assert.equal(mix(),96000);
  assert.equal(mix({frame:48000,until:240000}),192000);
  assert.equal(mix({until:duration(tracks)}),960000);
  guide.mute=false;
  lead.solo=true;
  assert.equal(mix({rate:44100}),88200);
  lead.mute=true;
  assert.throws(()=>mix(),/audible/);
});

test('a failed take transfer can restart or save the original without losing its last frame',async()=>{
  const info={channels:2,delay:35,flags:1,frames:262145};
  const pcm=new Float32Array(info.frames*2);
  pcm.set([.125,-.25,.5,.75]);
  pcm.set([-.75,1.125],pcm.length-2);
  let fail=true,released=false;
  globalThis.window={__TAURI__:{core:{invoke:async(name,args)=>{
    if(name==='audio_take_release'){released=true;return}
    assert.equal(name,'audio_take_read');
    assert.ok(args.frames*8<=2**21&&!released);
    if(args.start&&fail){fail=false;return new ArrayBuffer(4)}
    return pcm.slice(2*args.start,2*(args.start+args.frames)).buffer;
  }}}};
  try{
    await assert.rejects(readTake(info,96000),/Incomplete/);
    const take=await readTake(info,96000);
    assert.equal(take.at,96035);
    assert.deepEqual(take.channels.map(c=>[c[0],c[1],c.at(-1)]),[[.125,.5,-.75],[-.25,.75,1.125]]);
    assert.equal(take.interrupted,true);
    assert.equal(take.writeFailed,false);
    assert.equal((await readTake({...info,flags:3},96000)).writeFailed,true);
    assert.equal((await readTake({...info,flags:4},96000)).unaligned,true);
    assert.equal((await readTake({...info,flags:8},96000)).estimated,true);
    assert.equal((await readTake({...info,flags:16},96000)).outputInterrupted,true);
    const {size,parts}=originalTake(info), bytes=new Uint8Array(size);
    let written=0;
    for await(const block of parts){bytes.set(block,written);written+=block.length}
    assert.equal(written,size);
    assert.deepEqual(decodeWav(bytes.buffer).channels,take.channels);
    await releaseTake();
    assert.equal(released,true);
  }finally{delete globalThis.window}
});

test('long recording recovery uses a streaming RF64 header without wrapping the file length',async()=>{
  for(const channels of [1,2]){
    const frames=2**30/channels+31981;
    const {parts,size}=originalTake({channels,frames});
    const {value}=await parts.next(), h=new DataView(value.buffer);
    assert.equal(new TextDecoder().decode(value.subarray(0,4)),'RF64');
    assert.equal(h.getUint32(4,true),0xffffffff);
    assert.equal(h.getBigUint64(20,true),BigInt(size-8));
    assert.equal(h.getBigUint64(28,true),BigInt(frames*channels*4));
    assert.equal(h.getBigUint64(36,true),BigInt(frames));
    assert.equal(h.getUint32(76,true),0xffffffff);
    await parts.return();
  }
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
