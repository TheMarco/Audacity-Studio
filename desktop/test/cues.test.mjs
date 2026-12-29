import {test} from 'node:test';
import assert from 'node:assert/strict';
import {RATE,makeTrack,unpackSession,pack,split} from '../ui/session.js';
import {moveBetween,trim} from '../ui/arrangement.js';
import {attachCue,followCues,rulerCues} from '../ui/cues.js';
import {editRanges} from '../ui/linked.js';

test('extending a split sibling cannot steal an attached cue after reopen',()=>{
  const t=makeTrack('Voice',[new Float32Array(RATE)]);
  const {clip,marker}=attachCue({t0:.75,t1:.76,title:'Word',kind:2},t.clips[0]);
  t.clips=split(clip,RATE/2);
  const tracks=[t],selection=new Set([t.clips[1]]);
  const cues=followCues(tracks,[marker],{separate:true,selection});
  assert.ok(selection.has(tracks[0].clips[1]));
  const saved=unpackSession(pack(tracks,cues));
  const clips=saved.tracks[0].clips;
  clips[1]={...clips[1],at:2*RATE};
  const moved=followCues(saved.tracks,saved.markers);
  assert.equal(moved[0].t0,2.25);
  clips[0]=trim(clips[0],'end',.4*RATE,RATE);
  const extended=followCues(saved.tracks,moved);
  assert.equal(extended[0].t0,2.25);
  clips[1]={...clips[1],at:3*RATE};
  assert.equal(followCues(saved.tracks,extended)[0].t0,3.25);
  assert.equal(clip.cueKey,marker.anchor.key);
  assert.equal(marker.t0,.75);
});

test('anchored note follows the marked sample across split, move, reopen and ripple while chapter remains pinned',()=>{
  const a=makeTrack('Host',[new Float32Array(3*RATE)]);
  const b=makeTrack('Music',[new Float32Array(3*RATE)]);
  const {clip,marker}=attachCue({t0:1.75,t1:1.8,title:'Breath',kind:2},a.clips[0]);
  a.clips=[clip];
  const chapter={t0:60,t1:60,title:'Chapter',pinned:true};
  const split=editRanges([a,b],[marker,chapter],[a],[[RATE,RATE+1]],'split',false);
  const moved=moveBetween(split.tracks,0,2,1,4*RATE+1);
  const markers=followCues(moved.tracks,split.markers);
  assert.equal(markers[0].t0,4.75);
  assert.equal(markers[1].t0,60);
  const copy=unpackSession(pack(moved.tracks,markers));
  const edit=editRanges(copy.tracks,copy.markers,copy.tracks,[[4.125*RATE,4.375*RATE]],'ripple',true);
  assert.equal(edit.markers[0].t0,4.5);
  assert.equal(edit.markers[1].t0,60);
  const target=edit.tracks[1];
  target.clips[target.clips.length-1]=trim(target.clips.at(-1),'start',RATE,target.channels[0].length);
  const pinned=followCues(edit.tracks,edit.markers);
  assert.equal(pinned[0].pinned,true);
  assert(!pinned[0].anchor);
  assert.equal(pinned[0].t0,4.5);
  assert.equal(marker.t0,1.75);
});

test('waveform splice, stretch and paste adjust clip notes without moving pins or changing other tracks',async()=>{
  const {spliceCues}=await import('../ui/cues.js');
  const {replaceRange,replaceClip}=await import('../ui/engine.js');
  const {specialPaste}=await import('../ui/wave-edit.js');
  const a=makeTrack('Host',[new Float32Array(3*RATE)]);
  const breath=attachCue({t0:1.75,t1:1.8,title:'Breath',kind:2},a.clips[0]);
  a.clips[0]=breath.clip;
  const markers=[breath.marker,{t0:60,t1:60,title:'Chapter',pinned:true}];
  const copy=makeTrack('Insert',[new Float32Array(RATE/4)]);
  const at=RATE/4,range={start:at,end:at*2};
  const changed=(t,r,mode='splice')=>followCues([t],spliceCues(markers,a,t,0,r,mode));
  const erased=r=>replaceRange(a,0,r,[new Float32Array()]);
  const [cue,chapter]=changed(erased(range),range);
  assert.equal(cue.t0,1.5);
  assert.equal(cue.t1,1.55);
  assert.equal(chapter.t0,60);
  const across={start:1.5*RATE,end:2*RATE};
  assert.equal(changed(erased(across),across)[0].pinned,true);
  assert.equal(changed(specialPaste(a,0,at,copy,{mode:'insert'}),{start:at,end:at})[0].t0,2);
  assert.equal(changed(specialPaste(a,0,1.75*RATE,copy,{mode:'overwrite'}),{start:1.75*RATE,end:2*RATE})[0].pinned,true);
  assert.equal(changed(replaceClip(a,0,[new Float32Array(6*RATE)]),null,'effect')[0].t0,3.5);
  assert.equal(breath.marker.t0,1.75);
});

test('draw bounded ruler labels for a long transcript and keep individual cues at detail zoom',()=>{
  const speech=Array.from({length:48000},(_,i)=>({t0:i/5,t1:i/5+.16,kind:3,title:'Word '+i}));
  const chapter={t0:10,t1:10,kind:1,title:'Interview'};
  const groups=Array.from(rulerCues([...speech,chapter],.1/RATE,0,960));
  assert.ok(groups.length<=11);
  assert.equal(groups.reduce((n,g)=>n+g.count,0),48001);
  assert.equal(groups[0].marker,chapter);
  const detail=Array.from(rulerCues(speech,650/RATE,9600*650-960,960));
  assert.ok(detail.every(g=>g.count===1));
  assert.equal(detail.at(-1).marker.title,'Word 47999');
});
