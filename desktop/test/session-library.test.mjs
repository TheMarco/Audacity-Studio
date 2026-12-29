import {test} from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack,readProject} from '../ui/session.js';
import {installPrint} from '../ui/freeze-state.js';
import {libraryData,matchGains,comparisonEnd} from '../ui/session-library.js';

test('a template omits PCM including alternate audio, preserves mixer settings and keeps only an opt-in intro',async()=>{
  const guest=makeTrack('Guest',[new Float32Array(96000).fill(.25)]);
  const intro=makeTrack('Intro',[new Float32Array(48000).fill(.5)]);
  Object.assign(guest,{pan:-.4,color:2,low:-5,alternate:[new Float32Array(96000).fill(.4)]});
  guest.sourceFX={bypass:false,slots:[{id:'gain',name:'Gain',bypass:false,params:{gain:-1}}]};
  const frozen=installPrint(guest,{at:0,channels:[new Float32Array(96000).fill(.125)]});
  const session={tracks:[frozen,intro],markers:[{title:'Opening',t0:1,t1:1},{title:'[Guest] Hello',t0:1,t1:1.25,kind:3}]};
  const blob=libraryData(session,true);
  assert(blob.size<1024);
  const copy=await readProject(blob);
  assert.equal(copy.markers[0].title,'Opening');
  assert.equal(copy.markers.length,1);
  const version=await readProject(libraryData(session,false));
  assert.equal(version.markers[1].title,'[Guest] Hello');
  assert.equal(version.tracks[0].printed.channels[0][5],.125);
  assert.equal(version.tracks[0].alternate[0][5],Math.fround(.4));
  assert.equal(copy.tracks[0].color,2);
  assert.equal(copy.tracks[0].pan,-.4);
  for(const t of copy.tracks){
    assert.equal(t.channels[0].length,0);
    assert.equal(t.clips.length,0);
    assert(!t.alternate&&!t.printed&&!t.sourceFX);
  }
  const included=await readProject(libraryData(session,true,1));
  assert.equal(included.tracks[0].channels[0].length,0);
  assert.equal(included.tracks[1].channels[0][123],.5);
  assert.equal(guest.channels[0].length,96000);
});
test('named versions are independent and comparison cannot increase peak level',async()=>{
  const source=makeTrack('Host',[new Float32Array(100).fill(.5)]);
  const blob=libraryData({tracks:[source]},false);
  source.channels[0][0]=.1;
  const restored=await readProject(blob);
  assert.equal(restored.tracks[0].channels[0][0],.5);
  const audio=v=>({getChannelData:()=>[v,v],numberOfChannels:1,length:2});
  assert.deepEqual(matchGains([audio(.25),audio(1)]),[1,.25]);
  assert.equal(matchGains([audio(0),audio(.25)]),null);
});

test('comparison loops only the common selected time and never an empty interval',()=>{
  const session=frames=>({tracks:[makeTrack('Take',[new Float32Array(frames)])]});
  const a=session(960000),b=session(720000);
  assert.equal(comparisonEnd(a,b,4800,9601),9601);
  assert.equal(comparisonEnd(a,b,4800),4800+12*48000);
  assert.equal(comparisonEnd(a,b,700000,740000),720000);
  assert.throws(()=>comparisonEnd(a,b,720000),/inside both/);
});
