import assert from 'node:assert/strict';
import test from 'node:test';
import {makeTrack,pack,readProject,split,unpackSession} from '../ui/session.js';
import {flatten,freeze,processSlots,swapSource,original,resolveProcessor,sameProcessor} from '../ui/source-fx.js';
import {replaceClip} from '../ui/engine.js';
const step=(db,bypass=false)=>({id:'gain',name:'Gain',params:{db},bypass});
const dry=makeTrack('Vocal',[Float32Array.of(.1,.22,.3),Float32Array.of(-.3,-.21,.13)],42);
const wet=dry.channels.map(c=>c.map(x=>x*.5));
test('VST3 projects use a unique portable class ID when the installed path changes',()=>{
  const uid='0CDBB66985D548A9BFD8371909D24BB3';
  const id=String.raw`vst3:C:\Common Files\VST3\ADelay.vst3;${uid}`;
  const installed={family:'VST3',id:'vst3:/usr/lib/vst3/ADelay.vst3;'+uid.toLowerCase()};
  const other={...installed,id:'vst3:/home/user/.vst3/ADelay.vst3;'+uid};
  const exact={...installed,id};
  assert.equal(resolveProcessor(id,[installed]),installed);
  assert.equal(resolveProcessor(id,[installed,other]),null);
  assert.equal(resolveProcessor(id,[installed,exact]),exact);
  assert.equal(sameProcessor(id,other),true);
  assert.equal(resolveProcessor(id,[{...installed,id:installed.id.slice(0,-1)+'0'}]),null);
  assert.equal(resolveProcessor(id,[{...installed,family:'Nyquist'}]),null);
  assert.equal(resolveProcessor('nyquist:delay;'+uid,[installed]),null);
  assert.equal(resolveProcessor('vst3:a;1234',[{family:'VST3',id:'vst3:b;1234'}]),null);
});
test('reordering and bypass recompute from the original samples',async()=>{
  let calls=[];
  const data=await processSlots(dry.channels,[step(-6),step(-8,true),step(3)],async(ch,slot)=>{
    calls.push(slot.params.db);
    return ch.map(c=>c.map(x=>x*10**(slot.params.db/20)));
  });
  assert.deepEqual(calls,[-6,3]);
  assert.ok(Math.abs(data[0][0]-.1*10**(-3/20))<1e-6);
  const t=freeze(dry,[step(-6)],wet);
  assert.deepEqual(flatten(t,true),dry);
  assert.equal(original(swapSource(t)),dry.channels);
  assert.deepEqual(flatten(t),{...dry,channels:wet});
  assert.deepEqual(swapSource(swapSource(t)),t);
  assert.deepEqual(freeze(t,[],wet),dry);
  assert.throws(()=>replaceClip(t,0,wet),/Source FX/);
  assert.throws(()=>freeze(t,[step(-2)],wet.map(ch=>ch.slice(0,1))),/length/);
  assert.throws(()=>freeze(t,[step(Infinity)],wet));
});
test('ASDP keeps split points, processor settings, both versions and next track at the right offsets',async()=>{
  const t=freeze({...dry,clips:split(dry.clips[0],43)},[step(-6)],wet);
  for(const track of [t,swapSource(t)]){
    const session=[track,dry];
    const binary=pack(session);
    const a=unpackSession(binary),b=await readProject(new Blob([binary]));
    assert.deepEqual(a.tracks,session);
    assert.deepEqual(b,a);
    assert.deepEqual(original(a.tracks[0]),dry.channels);
    await assert.rejects(readProject(new Blob([binary.slice(0,-4)])));
  }
  assert.throws(()=>pack([{...t,alternate:[wet[1]]}]));
  const version=buf=>JSON.parse(new TextDecoder().decode(new Uint8Array(buf,8,new DataView(buf).getUint32(4,true)))).version;
  assert.equal(version(pack([t])),2);
  assert.equal(version(pack([dry])),1);
});
