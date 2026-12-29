import {test} from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack,RATE} from '../ui/session.js';
import {editRanges} from '../ui/linked.js';
import {parseTranscript,transcriptHits,speechReading,speechPauses,mergedCuts} from '../ui/speech-review.js';

test('an interior pause must be quiet on every mic and retain a handle at each end',async()=>{
  const host=makeTrack('Host',[new Float32Array(5*RATE).fill(.3,0,RATE).fill(.5,4*RATE)]);
  const reply=new Float32Array(5*RATE).fill(.009,2.5*RATE,2.6*RATE);
  const guest=makeTrack('Guest',[reply,reply.map(v=>-v)]);
  const levels=await speechReading([host,guest]);
  const pauses=speechPauses(levels,-44,.6,.2);
  assert.equal(pauses.length,2);
  const ranges=mergedCuts(pauses);
  assert.deepEqual(ranges,[[52800,115200],[129600,187200]]);
  const tracks=[host,guest];
  const result=editRanges(tracks,[],tracks,ranges.slice(1),'ripple',true);
  assert.equal(result.tracks[1].clips[0].frames,129600);
  assert.equal(result.tracks[0].clips[1].at,129600);
  assert.equal(guest.clips.length,1);
  assert.equal(guest.channels[0][2.5*RATE],Math.fround(.009));
});
test('timed words support repeated phrases, remove exactly one repetition and retime later captions',()=>{
  const words=[{word:'take',start:.1,end:.4,speaker:'A'},{word:'two',start:.4,end:.6,speaker:'A'},
    {word:'take',start:1,end:1.4,speaker:'B'},{word:'two',start:1.4,end:1.5,speaker:'B'},
    {word:'next',start:2,end:2.3}];
  const markers=parseTranscript(JSON.stringify({words}));
  const hits=transcriptHits(markers,'TAKE two');
  assert.equal(hits.length,2);assert.equal(hits[1].title,'[B] take two');
  const tracks=[makeTrack('Mic',[new Float32Array(3*RATE)])];
  const result=editRanges(tracks,markers,tracks,mergedCuts([hits[1]]),'ripple',true);
  assert.deepEqual(result.markers.map(m=>m.t0),[.1,.4,1.5]);assert.equal(markers.length,5);
  assert.equal(parseTranscript('WEBVTT\r\n\r\n00:01.200 --> 00:02.500\r\n<v Alex>Hello\r\nthere\r\n')[0].title,'[Alex] Hello there');
  assert.equal(parseTranscript('1\n00:00:01,400 --> 00:00:01,900\nYes')[0].t0,1.4);
  assert.throws(()=>parseTranscript('plain text'),/start and end/);
});

test('a numeric speaker is searchable and a phrase never extends into a different speaker',()=>{
  const cues=parseTranscript(JSON.stringify([
    {speaker:0,text:'Once',start:0,end:.1},
    {speaker_id:0,text:'more',start:.1,end:.4},
    {text:'now',start:.4,end:.6}
  ]));
  assert.equal(transcriptHits(cues,'once   MORE')[0].title,'[0] Once more');
  assert.deepEqual(transcriptHits(cues,'more now'),[]);
});
