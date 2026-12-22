import test from 'node:test';
import assert from 'node:assert/strict';
import {jobRequest,jobResult,replaceClip,replaceRange,renderedLayout,clipAudio,floatWave} from '../ui/engine.js';
import {decodeWav} from '../ui/wav.js';
import {makeTrack,split,pack,unpack} from '../ui/session.js';

test('binary job preserves Unicode and unaligned binary payloads',()=>{
  const input=jobRequest({op:'save',title:'Mélodie 🎧'},[Uint8Array.of(6,5),Uint8Array.of(4)]);
  const len=new DataView(input.buffer).getUint32(0,true);
  assert.deepEqual(JSON.parse(new TextDecoder().decode(input.slice(4,4+len))),
    {op:'save',title:'Mélodie 🎧',sizes:[2,1]});
  assert.deepEqual([...input.slice(4+len)],[6,5,4]);
  const frame=Uint8Array.of(2,0,0,0,123,125,1,0,0,0,89,2,0,0,0,8,7);
  assert.deepEqual(jobResult(frame.buffer).files.map(b=>[...new Uint8Array(b)]),[[89],[8,7]]);
  assert.throws(()=>jobResult(frame.slice(0,-1).buffer));
});
test('32-bit intermediate files preserve headroom and low-level detail',()=>{
  const ch=[Float32Array.of(-1.1,1.345,0,1e-9),Float32Array.of(.3,0,-1.405,-1e-9)];
  assert.deepEqual(decodeWav(floatWave(ch)).channels,ch);
});
test('changing a split clip leaves its neighbors and undo snapshot intact',()=>{
  const t=makeTrack('Input',[Float32Array.of(1,2,3,4,5,6)]);
  t.clips=split(t.clips[0],2);
  const after=replaceClip(t,0,[Float32Array.of(9)]);
  assert.deepEqual([...clipAudio(t,t.clips[0])[0]],[1,2]);
  assert.deepEqual([...clipAudio(after,after.clips[1])[0]],[3,4,5,6]);
  assert.equal(after.clips[1].at,2);
  assert.deepEqual(unpack(pack([after]))[0],after);
  assert.throws(()=>replaceClip(t,0,[Float32Array.of(NaN)]));
});

test('waveform edits respect a trimmed clip offset, untouched stereo samples and other clips',()=>{
  const track=makeTrack('Stereo',[Float32Array.of(1,2,3,4,5,6),Float32Array.of(7,8,9,10,11,12)]);
  track.clips=split(track.clips[0],2);
  const range={start:1,end:3};
  const changed=replaceRange(track,1,range,[Float32Array.of(0),Float32Array.of(-1)]);
  assert.deepEqual(changed.channels,[Float32Array.of(1,2,3,0,6),Float32Array.of(7,8,9,-1,12)]);
  assert.equal(changed.clips[1].frames,3);
  const cut=replaceRange(track,1,range,[new Float32Array(),new Float32Array()]);
  assert.deepEqual(cut.channels[0],Float32Array.of(1,2,3,6));
  assert.equal(track.channels[0].length,6);
  assert.throws(()=>replaceRange(track,1,{start:1,end:5},track.channels));
});

test('project cuts preserve frame order while overlaps and ringing tails fall back to a stem',()=>{
  const pcm=[Float32Array.of(0,1,1,0,1,1)];
  const parts=[{at:1,frames:2},{at:4,frames:2}];
  assert.deepEqual(renderedLayout(pcm,[...parts].reverse()),parts);
  assert.deepEqual(renderedLayout(pcm,[{at:1,frames:4},parts[1]]),[]);
  pcm[0][3]=.00001;
  assert.deepEqual(renderedLayout(pcm,parts),[]);
});
