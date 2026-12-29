import test from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack,pack,unpackSession,readProject} from '../ui/session.js';
import {videoRates,videoFrame,audioFrame,timecode,parseCode} from '../ui/timecode.js';

test('absolute frame steps and SMPTE addresses round trip over an eight-hour timeline',()=>{
  for(const rate of videoRates){
    for(let sample=0;sample<=8*3600*48000;sample+=177877){
      const n=videoFrame(sample,rate);
      assert.equal(videoFrame(audioFrame(n,rate),rate),n);
      assert.equal(parseCode(timecode(n,rate),rate),n);
    }
  }
  assert.equal(audioFrame(240000,'23.976'),48000*10010);
  assert.equal(timecode(1800,'29.97 DF'),'00:01:00;02');
  assert.equal(timecode(17982,'29.97 DF'),'00:10:00;00');
  assert.equal(timecode(3600,'59.94 DF'),'00:01:00;04');
  assert.throws(()=>parseCode('00:01:00;01','29.97 DF'));
});
test('ASDP retains picture timing and no movie audio in project or streaming load',async()=>{
  const guide={id:'95366e16-5d33-460c-ac2b-39c36e30d535',name:'Guide.mov',offset:86400,movieAt:24,rate:'23.976',snap:true};
  const tracks=[makeTrack('Dialogue',[new Float32Array(4800)])];
  const bytes=pack(tracks,[],undefined,[],guide);
  for(const session of [unpackSession(bytes),await readProject(new Blob([bytes]))]){
    assert.deepEqual(session.picture,guide);
    assert.equal(session.tracks.length,1);
  }
  assert.throws(()=>pack(tracks,[],undefined,[],{...guide,rate:'unknown'}));
});
