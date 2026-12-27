import test from 'node:test';
import assert from 'node:assert/strict';
import {adjust, duration, makeTrack, pack, projectParts, readProject, schedule, split, unpack, unpackSession} from '../ui/session.js';
import {fades,fadeTimes,valueAt,gainPoint} from '../ui/envelope.js';
import {measure,correlation} from '../ui/mixer.js';
import {waveform,waveformPeaks} from '../ui/graphics.js';

const track=()=>makeTrack('Écho 🎹',[Float32Array.of(0,.25,-.5,.125,1,0)],3);

test('progressive waveforms wait for complete blocks and keep the last partial peak',()=>{
  const samples=new Float32Array(267);
  samples.fill(.25,0,130);
  const peaks=waveformPeaks(samples,130);
  samples.fill(.5,130,256);
  samples.fill(-.5,256);
  samples[266]=-.75;
  assert.equal(waveformPeaks(samples),peaks);
  assert.deepEqual([...peaks],[.25,.25,.25,.5,-.75,-.5]);
  assert.deepEqual(peaks,waveformPeaks(samples.slice()));
});

test('wide waveform views keep the exact extrema inside each trimmed pixel',()=>{
  const ch=new Float32Array(16393);
  ch[0]=1;ch[16392]=-1; // Both handles fall outside the visible clip.
  ch[1]=.5;ch[4096]=-.75;
  ch[8193]=-.25;ch[16384]=.625;
  ch[16385]=-.875;ch[16391]=.125;
  const draw=(samples,start,frames,step)=>{
    const rects=[];
    const context={scale(){},fillRect(...rect){rects.push(rect)}};
    const canvas={clientHeight:100,style:{},getContext:()=>context};
    waveform(canvas,[samples],{at:0,start,frames},'blue',1/step,0,3);
    return rects;
  };
  globalThis.window={devicePixelRatio:1};
  try{
    const pairs=Float32Array.of(.5,-.75,-.25,.625,-.875,.125);
    assert.deepEqual(draw(ch,1,16391,8192),draw(pairs,0,6,2));
  }finally{delete globalThis.window}
});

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

test('imported balance tracks retain silence and high gain without replacing the source',()=>{
  for(const gain of [-120,24,36]){
    const t={...track(),gain};
    assert.throws(()=>pack([t]),/invalid edit/);
    t.audacityMix=true;
    assert.deepEqual(unpack(pack([t]))[0],t);
  }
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

test('trimming at a fade handle and splitting does not make a session unsavable',()=>{
  const t=makeTrack('Voice',[new Float32Array(48000)]);
  const faded=fades(t.clips[0],33600,0);
  const trimmed=adjust(adjust(faded,'start',480),'end',-14400);
  t.clips=split(trimmed,5760);
  assert.deepEqual(unpack(pack([t])),[t]);
  assert.equal(t.clips[1].curve.at(-1)[1],1);
  assert.ok(Math.abs(t.clips[1].curve[0][1]-5760/33600)<1e-12);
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

test('projectParts concatenates byte-identically with zero-copy offset views',()=>{
  const t=track();
  t.channels.push(t.channels[0].slice().reverse());
  const buf=pack([t]);
  const {size,parts}=projectParts([t]);
  assert.equal(size,buf.byteLength);
  assert.equal(parts.length,3);
  assert.ok(parts[0] instanceof Uint8Array);
  assert.equal(parts[1].buffer,t.channels[0].buffer);
  assert.equal(parts[1].byteOffset,t.channels[0].byteOffset);
  assert.equal(parts[2].buffer,t.channels[1].buffer);
  const flat=new Uint8Array(size);
  let pos=0;
  for(const p of parts){flat.set(p,pos);pos+=p.byteLength;}
  assert.deepEqual(flat.buffer,buf);
  // Sliced PCM: non-zero byteOffset view keeps offset without copying.
  const backing=new Float32Array([9,9,...t.channels[0],9,9]);
  const sliced=backing.subarray(2,2+t.channels[0].length);
  const s={...t,channels:[sliced],clips:[{at:3,start:0,frames:sliced.length}]};
  const sp=projectParts([s]);
  assert.equal(sp.parts[1].buffer,backing.buffer);
  assert.equal(sp.parts[1].byteOffset,sliced.byteOffset);
  assert.deepEqual(sp.parts[1],new Uint8Array(sliced.buffer,sliced.byteOffset,sliced.byteLength));
  const sflat=new Uint8Array(sp.size);
  pos=0;
  for(const p of sp.parts){sflat.set(p,pos);pos+=p.byteLength;}
  assert.deepEqual(sflat.buffer,pack([s]));
  assert.throws(()=>projectParts([{...t,clips:[{...t.clips[0],frames:500}]}]));
});

test('readProject loads pack output with bounded slices and reports progress',async()=>{
  const a=track(),b=track();
  b.channels.push(b.channels[0].slice().reverse());
  const markers=[{title:'A',t0:0,t1:0}];
  const grid={mode:'time',seconds:1.5};
  const buf=pack([a,b],markers,grid);
  const blob=new Blob([buf]);
  const seen=[];
  const got=await readProject(blob,(done,total)=>seen.push([done,total]));
  assert.deepEqual(got,unpackSession(buf));
  assert.ok(seen.length>0);
  assert.ok(seen.every(([,total])=>total===blob.size));
  assert.deepEqual(seen.at(-1),[blob.size,blob.size]);
  assert.ok(seen.every(([d],i)=>i===0||d>=seen[i-1][0]));
  // Compatibility: Blob built from zero-copy parts reads identically.
  const {parts}=projectParts([a,b],markers,grid);
  const fromParts=await readProject(new Blob(parts));
  assert.deepEqual(fromParts,unpackSession(buf));
  // Bounded PCM reads: record slice windows on a larger payload.
  const big=new Float32Array(1_100_000).fill(0.125);
  const bt={...track(),channels:[big],clips:[{at:0,start:0,frames:big.length}]};
  const bigBlob=new Blob([pack([bt])]);
  const widths=[];
  const wrapped={size:bigBlob.size,slice:(s,e)=>{widths.push(e-s);return bigBlob.slice(s,e);}};
  await readProject(wrapped,()=>{});
  assert.ok(widths.length>3);
  assert.ok(widths.slice(2).every(w=>w<=4*1024*1024&&w>0));
});

test('readProject rejects malformed, nonfinite, truncated and trailing data',async()=>{
  const blob=new Blob([pack([track()])]);
  const bytes=new Uint8Array(await blob.arrayBuffer());
  const badMagic=new Blob([new Uint8Array([1,2,3,4,0,0,0,0]).buffer,bytes.slice(8)]);
  await assert.rejects(readProject(badMagic));
  await assert.rejects(readProject(new Blob([bytes.slice(0,4)])));
  await assert.rejects(readProject({}));
  const truncated=new Blob([bytes.slice(0,bytes.length-4)]);
  await assert.rejects(readProject(truncated));
  const trailing=new Blob([bytes,Uint8Array.of(0)]);
  await assert.rejects(readProject(trailing));
  const nanBytes=bytes.slice();
  new DataView(nanBytes.buffer).setFloat32(nanBytes.length-4,NaN,true);
  await assert.rejects(readProject(new Blob([nanBytes])));
  const infBytes=bytes.slice();
  new DataView(infBytes.buffer).setFloat32(infBytes.length-4,Infinity,true);
  await assert.rejects(readProject(new Blob([infBytes])));
  const over=new DataView(bytes.buffer.slice(0));
  over.setUint32(4,0xffffffff,true);
  await assert.rejects(readProject(new Blob([over.buffer])));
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
