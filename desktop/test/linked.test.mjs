import test from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack,pack,unpack,RATE} from '../ui/session.js';
import {loopClip,duplicateClip,linkedSelection,arrange,editRanges,emptyGap,linkedTracks,markerImpact} from '../ui/linked.js';
const batch=()=>Array.from({length:6},(_,i)=>makeTrack('Mic '+i,[new Float32Array(240)],480+i));
const pick=t=>new Set(t.flatMap(x=>x.clips));

test('six stems duplicate at the same offset, retain the new group and trim together after reopen',()=>{
  const tracks=batch();
  const group=arrange(tracks,pick(tracks),tracks[0].clips[0],'group').tracks;
  const first=group[0].clips[0],set=linkedSelection(group,first,new Set());
  assert.equal(set.size,6);
  assert.equal(linkedSelection(group,first,new Set(),true).size,1);
  const result=arrange(group,set,first,'duplicate',3*RATE);
  const open=unpack(pack(result.tracks));
  const copy=open[0].clips[1],copies=linkedSelection(open,copy,new Set());
  assert.equal(copies.size,6);
  assert.equal(linkedTracks(open,open[0],new Set([copy]),'linked').length,6);
  const trimmed=arrange(open,copies,copy,'start',26);
  assert.equal(trimmed.tracks[5].clips[1].at,3*RATE+511);
  assert.equal(trimmed.tracks[0].clips[1].frames,214);
  assert.equal(open[0].clips[1].frames,240);
  assert.equal(arrange(open,copies,copy,'split',3*RATE+500).tracks[5].clips.length,3);
  assert.throws(()=>arrange(open,copies,copy,'start',240));
});
test('one locked cue cancels the entire ripple, markers move by precisely the removed interval',()=>{
  const tracks=batch();
  for(const t of tracks)t.clips.push({...t.clips[0],at:2*RATE});
  const marks=[{t0:1,t1:3,title:'Chapter'}];
  const spans=[[RATE/2,7*RATE/4]];
  tracks[5].clips[1].locked=true;
  assert.throws(()=>editRanges(tracks,marks,tracks,spans,'gap',true),/Mic 5/);
  const result=editRanges(tracks,marks,tracks.slice(0,5),spans,'gap',true);
  assert.equal(result.tracks[4].clips[1].at,3*RATE/4);
  assert.equal(result.tracks[5].clips[1].at,2*RATE);
  assert.deepEqual(result.markers,[{t0:.5,t1:1.75,title:'Chapter'}]);
  assert.equal(tracks[0].clips[1].at,2*RATE);
  assert.deepEqual(emptyGap(tracks[0],RATE),[720,2*RATE]);
  assert.throws(()=>editRanges(tracks,marks,tracks,[[500,800]],'gap',true));
});
test('multiple range removal and split keep each visible source slice and original gaps',()=>{
  const tracks=batch(),spans=[[500,530],[600,640]];
  const change=mode=>editRanges(tracks,[],tracks,spans,mode,false).tracks[0].clips;
  assert.deepEqual(change('ripple').map(c=>[c.at,c.start,c.frames]),[[480,0,20],[500,50,70],[570,160,80]]);
  assert.deepEqual(change('lift').map(c=>c.at),[480,530,640]);
  assert.deepEqual(change('split').map(c=>c.at),[480,500,530,600,640]);
});

test('a single duplicate belongs to neither the original loop nor its attached markers',()=>{
  const t=batch()[0];
  const original=Object.assign(t.clips[0],{group:2,loopCell:true,locked:true,cueKey:'voice',muted:true});
  t.clips.push(duplicateClip(original,960));
  const [saved]=unpack(pack([t]));
  assert.deepEqual(saved.clips[1],{start:0,at:960,frames:240,muted:true});
  assert.deepEqual(saved.clips[0],original);
});

test('loop rests on shared PCM across a fractional end, reopen, resize and conversion',()=>{
  const t=makeTrack('Phrase',[new Float32Array(2*RATE)],0);
  t.clips[0].curve=[[0,0],[1,1]];
  const loop=loopClip([t],0,t.clips[0],7.5*RATE).tracks;
  assert.equal(loop[0].channels,t.channels);
  assert.equal(loop[0].clips[3].curve[1][1],.75);
  const [saved]=unpack(pack(loop));
  const resized=loopClip([saved],0,saved.clips[3],7*RATE).tracks;
  assert.equal(resized[0].clips[2],saved.clips[2]);
  assert.equal(resized[0].clips[3].frames,RATE);
  const done=loopClip(resized,0,resized[0].clips[0],0,true).tracks[0];
  assert.ok(done.clips.every(c=>!c.group&&!c.loopCell));
  assert.throws(()=>loopClip([done],0,done.clips[0],3*RATE),/occupies/);
});

test('resizing the last repeat keeps its edits and never substitutes the first repeat for missing audio',()=>{
  const t=makeTrack('Beat',[new Float32Array(100)]);
  t.clips[0].curve=[[0,0],[1,1]];
  const loop=loopClip([t],0,t.clips[0],250).tracks;
  const last=loop[0].clips[2];
  Object.assign(last,{muted:true,label:'Tail',cueKey:'outro',curve:[[0,1],[1,.5]]});
  const [saved]=unpack(pack(loop));
  const resize=frames=>loopClip([saved],0,saved.clips[2],frames).tracks[0].clips[2];
  const shorter=resize(225);
  assert.equal(shorter.muted,true);
  assert.equal(shorter.cueKey,'outro');
  assert.equal(shorter.label,'Tail');
  assert.deepEqual(shorter.curve,[[0,1],[1,.75]]);
  assert.deepEqual(resize(300).curve,[[0,1],[.5,.5],[1,.5]]);
  Object.assign(saved.clips[2],{start:50,first:50,last:100});
  assert.equal(resize(230).start,50);
  assert.throws(()=>resize(260),/Convert/);
  delete saved.clips[2].first;
  delete saved.clips[2].last;
  Object.assign(saved.clips[2],{start:0,curve:[[0,0],[1,.5]]});
  assert.deepEqual(resize(275).curve,[[0,0],[1,.75]]);
});

test('lifting all audio keeps an empty reusable input lane with no archived samples',()=>{
  const [voice,guest]=batch();
  voice.gain=-5;voice.color=2;voice.pan=-.4;
  voice.route={output:0,sends:[],trim:[[0,1],[2,0]],space:[],pan:[]};
  const before=voice.channels[0];
  for(const mode of ['lift','ripple']){
    const changed=editRanges([voice,guest],[],[voice],[[0,RATE]],mode,true);
    assert.equal(changed.tracks[1],guest);
    const [empty,original]=unpack(pack(changed.tracks));
    assert.equal(empty.name,voice.name);
    assert.equal(empty.channels[0].length,0);
    assert.equal(empty.clips.length,0);
    assert.equal(empty.gain,-5);
    assert.deepEqual(empty.route,voice.route);
    assert.equal(original.name,guest.name);
    assert.equal(before.length,240);
  }
});

test('ripple preview omits pins, linked notes and unaffected cues from the editable count',()=>{
  const markers=[{t0:60,t1:60,pinned:true},{t0:1.6,t1:1.65,anchor:{}},
    {t0:1.2,t1:1.5,kind:3},{t0:1.9,t1:2.2,kind:3},{t0:1,t1:1},{t0:4,t1:4}];
  assert.deepEqual(markerImpact(markers,RATE,2*RATE),{move:2,drop:1});
});
test('bulk ripple preserves source frames through nonuniform cuts and retimes captions once',()=>{
  const span=48000;
  const cuts=Array.from({length:300},(_,i)=>[101+150*i,102+150*i+(i*73)%41]);
  const t=makeTrack('Mic',[Float32Array.from({length:span},(_,i)=>i)]);
  const markers=cuts.flatMap(([a,b])=>[
    {t0:a/RATE,t1:b/RATE,title:'Discard',kind:3},{t0:b/RATE,t1:(b+1)/RATE,title:'Keep',kind:3}]);
  const kept=new Uint8Array(span).fill(1);
  for(const [a,b] of cuts)kept.fill(0,a,b);
  const {tracks,markers:cues}=editRanges([t],markers,[t],cuts,'ripple',true);
  const expected=t.channels[0].filter((_,i)=>kept[i]);
  const result=new Float32Array(expected.length);
  for(const c of tracks[0].clips)result.set(t.channels[0].subarray(c.start,c.start+c.frames),c.at);
  assert.deepEqual(result,expected);
  assert.equal(cues.length,cuts.length);
  cues.forEach((cue,i)=>{
    assert.equal(cue.title,'Keep');
    assert.equal(result[Math.round(cue.t0*RATE)],cuts[i][1]);
  });
});
