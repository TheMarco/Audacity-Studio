import test from 'node:test';
import assert from 'node:assert/strict';
import {RATE,makeTrack} from '../ui/session.js';
import {jobResult,floatWave,replaceRange,clipAudio} from '../ui/engine.js';
import {decodeWav} from '../ui/wav.js';
import {restoreTarget,zoomAround,audition} from '../ui/restore-tools.js';

// Mock only the Tauri byte boundary. The native round-trip check exercises
// the matching jobs in the actual C++ worker.
function worker(t,handle){
  const old=globalThis.__TAURI__;
  t.after(()=>{if(old===undefined)delete globalThis.__TAURI__;else globalThis.__TAURI__=old});
  globalThis.__TAURI__={core:{invoke:async(command,bytes)=>{
    assert.equal(command,'engine_job');
    const pos=4+new DataView(bytes.buffer).getUint32(0,true);
    const {state:req}=jobResult(bytes.slice(0,pos).buffer);
    let offset=pos;
    const files=req.sizes.map(n=>{
      const file=bytes.slice(offset,offset+n);offset+=n;return decodeWav(file.buffer).channels;
    });
    const {state={},audio}=handle(req,files);
    const head=new TextEncoder().encode(JSON.stringify(state));
    const wav=audio&&floatWave(audio);
    const out=new Uint8Array(4+head.length+(wav?4+wav.byteLength:0));
    const view=new DataView(out.buffer);
    view.setUint32(0,head.length,true);out.set(head,4);
    if(wav){view.setUint32(4+head.length,wav.byteLength,true);out.set(new Uint8Array(wav),8+head.length)}
    return out.buffer;
  }}};
}

function fixture(){
  const ch=Float32Array.from({length:12000},(_,i)=>i/16384);
  const track=makeTrack('Stereo',[ch,ch.map(x=>-x)]);
  const clip=track.clips[0];
  Object.assign(clip,{at:RATE,start:500,frames:11000});
  return {track,clip};
}

test('scan offsets and peak navigation preserve the exact range of a trimmed stereo clip',async t=>{
  const {track,clip}=fixture();
  const range={start:2000,end:8000};
  const target=restoreTarget(track,clip,range);
  worker(t,(req,[input])=>{
    assert.deepEqual(input,track.channels.map(ch=>ch.slice(2500,8500)));
    if(req.op==='clipping')return {state:{count:1,regions:[{t0:100/RATE,t1:112/RATE}]}};
    assert.equal(req.plugin,'nyquist:clipfix');
    assert.deepEqual(req.params,{THRESHOLD:95,GAIN:-9});
    return {audio:input.map(ch=>ch.fill(0))};
  });
  const report=await target.scan();
  assert.deepEqual(report.regions,[{start:2100,end:2112}]);
  assert.deepEqual(zoomAround(report.regions[0],clip.frames,1024),{start:1594,end:2618});
  const result=await target.render('clip',{threshold:95,headroom:9});
  const edited=replaceRange(track,0,range,result);
  assert.deepEqual(edited.clips,[clip]);
  for(const [i,channel] of clipAudio(edited,edited.clips[0]).entries()){
    assert.equal(channel.length,clip.frames);
    assert.deepEqual(channel.slice(0,2000),track.channels[i].slice(500,2500));
    assert.deepEqual(channel.slice(8000),track.channels[i].slice(8500,11500));
    assert.ok(channel.subarray(2000,8000).every(v=>v===0));
    // A subsequent slip must still be able to reveal the trimmed handles.
    assert.equal(edited.channels[i].length,track.channels[i].length);
    assert.deepEqual(edited.channels[i].subarray(0,500),track.channels[i].subarray(0,500));
    assert.deepEqual(edited.channels[i].subarray(11500),track.channels[i].subarray(11500));
  }
  assert.notEqual(track.channels[0][3000],0);
});

test('denoise passes the chosen print as a separate file after switching clips',async t=>{
  const {track,clip}=fixture();
  const target=restoreTarget(track,clip,{start:1000,end:6000});
  const noise=makeTrack('Room tone',[new Float32Array(3000).fill(.125)]);
  const print=restoreTarget(noise,noise.clips[0],{start:0,end:2048}).capture();
  noise.channels[0].fill(0);
  worker(t,(req,[input,profile])=>{
    assert.equal(req.op,'denoise');
    assert.deepEqual(req.params,{'Noise Gain':12,Sensitivity:4.5,'Frequency Smoothing Bands':3,'Noise Reduction Choice':0});
    assert.deepEqual(profile,[new Float32Array(2048).fill(.125)]);
    assert.deepEqual(input,target.channels);
    return {audio:input};
  });
  await assert.rejects(target.render('noise',{}),/print/);
  const result=await target.render('noise',{reduction:12,sensitivity:4.5,smoothing:3},print);
  assert.deepEqual(result,target.channels);
});

test('automatic removal enforces minimum length and rejects changed frame counts',async t=>{
  const {track,clip}=fixture();
  assert.throws(()=>restoreTarget(track,clip,{start:5,end:5}),/inside/);
  const choose=end=>restoreTarget(track,clip,{start:0,end});
  assert.throws(()=>choose(2047).capture(),/2,048/);
  await assert.rejects(choose(4096).render('clicks',{}),/4,096/);
  worker(t,(req,[input])=>{
    assert.equal(req.plugin,'builtin:Click removal');
    assert.deepEqual(req.params,{Threshold:200,Width:20});
    return {audio:input.map(ch=>ch.slice(1))};
  });
  await assert.rejects(choose(4097).render('clicks',{clickThreshold:200,width:20}),/incompatible audio/);
});

test('single sample comparison includes unchanged context on both sides',()=>{
  const source=Float32Array.of(.2,.3,1,.1);
  const range={start:2,end:3};
  const [heard]=audition([source],range,null,[Float32Array.of(.15)]);
  assert.deepEqual(heard,Float32Array.of(.2,.3,.15,.1));
  assert.equal(source[2],1);
  assert.deepEqual(zoomAround({start:997,end:1000},1000,50),{start:950,end:1000});
  assert.deepEqual(zoomAround({start:0,end:3},1000,50),{start:0,end:50});
});
