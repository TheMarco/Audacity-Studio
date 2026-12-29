import test from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack,pack,unpack,readProject,split,adjust,schedule,duration} from '../ui/session.js';
import {punchPlan,punchGuide,punchPosition,choose,attachTake,applyComp,extractTake,fits} from '../ui/takes.js';
import {replaceRange} from '../ui/engine.js';
import {copyPassage,liftClip} from '../ui/wave-edit.js';
import {takeAudio} from '../ui/take-state.js';
import {installPrint,currentPrint} from '../ui/freeze-state.js';
import {clickPlan,countFrames,clickSettings} from '../ui/metronome.js';

const fill=(size,value)=>new Float32Array(size).fill(value);
function setup(){
  const track=makeTrack('Voice',[fill(96000,.375),fill(96000,-.25)]);
  const p=punchPlan(track,0,{start:24000,end:48000},{passes:3,lead:.2,tail:.25});
  const input=fill(p.limit,-.5);
  for(let i=0;i<3;i++)input.fill((i+1)*.125,p.lead+i*p.frames,p.lead+(i+1)*p.frames);
  input.fill(-.75,input.length-p.tail);
  const take={channels:[input],at:p.start};
  return {track,p,take,t:attachTake(track,p,take)};
}

test('count timing ignores the time grid but follows musical grid changes',()=>{
  const settings=clickSettings();
  assert.equal(clickPlan(settings,null,true),null);
  settings.bars=1;
  assert.equal(countFrames(clickPlan(settings,{mode:'time'},true)),96000);
  assert.equal(clickPlan(settings,null,false),null);
  settings.mode='record';
  const grid={mode:'musical',bpm:137,beats:7,unit:8};
  assert.equal(countFrames(clickPlan(settings,grid,true)),Math.round(48000*30/137*7));
  assert.equal(clickPlan(settings,grid,false),null);
  settings.mode='both';
  assert.equal(clickPlan(settings,grid,false).bars,0);
});

test('the backing track loops, the punched clip drops out and the clock wraps',()=>{
  const {track,p}=setup();
  const backing=makeTrack('Band',[fill(96000,.25)]);
  const [a,b]=punchGuide([track,backing],0,p);
  assert.deepEqual(a.clips.map(c=>[c.at,c.start,c.frames]),[[14400,14400,9600],[96000,48000,12000]]);
  assert.deepEqual(b.clips.map(c=>[c.at,c.start,c.frames]),[[14400,14400,9600],[24000,24000,24000],
    [48000,24000,24000],[72000,24000,24000],[96000,48000,12000]]);
  assert.deepEqual(punchPosition(p,33600),{at:24000,label:'Take 2 of 3'});
  assert.deepEqual(punchPosition(p,81600),{at:48000,label:'Tail'});
  for(const bad of [{passes:0},{passes:17},{lead:-1},{tail:NaN},{first:32}]){
    assert.throws(()=>punchPlan(track,0,{start:100,end:500},bad));
  }
});

test('a failed or early stop cannot attach a partial take',()=>{
  const {track,p,take}=setup();
  for(const key of ['writeFailed','interrupted','unaligned','outputInterrupted'])
    assert.equal(attachTake(track,p,{...take,[key]:true}),null);
  assert.equal(attachTake(track,p,{...take,channels:[take.channels[0].slice(1)]}),null);
  assert.equal(attachTake(track,p,{...take,at:p.from+1}),null);
  const late=attachTake(track,p,{at:p.start+12,channels:[take.channels[0].slice(12)]});
  assert.equal(late.clips[0].takes[0].lead,p.lead-12);
  assert.equal(track.clips[0].takes,undefined);
});

test('phrase swipes preserve trims, all alternate audio, history and one audible clip',async()=>{
  const {track,t}=setup();
  assert.equal(t.channels,track.channels);
  const selected=choose([[0,1]],24000,3,24000,12000);
  const changed=choose(selected,24000,2,0,12000);
  assert.deepEqual(changed,[[0,2],[12000,3]]);
  assert.deepEqual(choose(changed,24000,0,7000,13000),[[0,2],[7000,0],[13000,3]]);
  const a=applyComp(t,0,0,selected,5),b=applyComp(a,0,0,changed,5);
  assert.equal(a.channels[1][25000],.125);
  assert.equal(b.channels[1][25000],.25);
  assert.equal(b.channels[1][47000],.375);
  assert.equal(a.channels[1][24000],-.25);
  assert.equal(a.channels[1][47999],-.25);
  assert(Math.abs(a.channels[0][36000]-.25)<.002);
  const prior=pack([a]);
  for(const [reopened] of [unpack(prior),(await readProject(new Blob([prior]))).tracks]){
    assert.equal(duration([reopened]),96000);
    assert.equal(schedule([reopened],0).length,1);
    assert.deepEqual(reopened.channels,a.channels);
    assert.deepEqual(reopened.clips[0].takes[0].cuts,selected);
    const original=applyComp(reopened,0,0,[[0,0]],0);
    assert.deepEqual(original.channels,track.channels);
    const f=reopened.clips[0].takes[0];
    for(const i of [1,2,3]){
      const copy=extractTake(reopened,reopened.clips[0],f,i);
      assert.equal(copy.mute,true);
      assert.equal(copy.channels[1][i===1?9600:0],i*.125);
      if(i===1)assert.equal(copy.channels[0][0],-.5);
      if(i===3)assert.equal(copy.channels[0].at(-1),-.75);
    }
    assert.throws(()=>applyComp(reopened,0,0,[[0,4]],0));
    assert(!fits(adjust(reopened.clips[0],'start',24001),f));
  }
});

test('split clips share one recording and round-trip beside a frozen render',async()=>{
  const {t}=setup();
  const wet=installPrint({...t,clips:split(t.clips[0],12000)},{at:9,channels:[fill(512,.25),fill(512,.75)]});
  const bytes=pack([wet]);
  const header=JSON.parse(new TextDecoder().decode(new Uint8Array(bytes,8,new DataView(bytes).getUint32(4,true))));
  assert.equal(header.version,6);
  assert.equal(header.tracks[0].takeSizes.length,1);
  const [restored]=(await readProject(new Blob([bytes]))).tracks;
  assert.deepEqual(currentPrint(restored).channels,wet.printed.channels);
  const [a,b]=restored.clips;
  assert.strictEqual(a.takes[0][takeAudio],b.takes[0][takeAudio]);
  assert(!fits(a,a.takes[0]));
  assert(fits(b,b.takes[0]));
  assert.throws(()=>unpack(bytes.slice(0,-4)));
  assert.throws(()=>pack([{...t,clips:[{...a,takes:[{...a.takes[0],cuts:[[24000,2]]}]}]}]));
});

test('edits before a punch move all passes and a cut inside keeps them for extraction only',()=>{
  const {t}=setup(),silence=n=>[fill(n,0),fill(n,0)];
  const trimmed=replaceRange(t,0,{start:12000,end:18000},silence(0));
  const changed=applyComp(trimmed,0,0,[[0,2]],0);
  for(const [i,want] of [[17999,.375],[18000,.25],[41999,.25],[42000,.375]])
    assert.equal(changed.channels[0][i],want);
  const restored=replaceRange(changed,0,{start:12000,end:12000},silence(6000));
  const one=applyComp(restored,0,0,[[0,1]],0);
  for(const [i,want] of [[23999,.375],[24000,.125],[47999,.125],[48000,.375]])
    assert.equal(one.channels[0][i],want);
  const [cut]=unpack(pack([replaceRange(one,0,{start:30000,end:36000},silence(0))]));
  const c=cut.clips[0],f=c.takes[0];
  assert(f.detached);
  assert.throws(()=>applyComp(cut,0,0,[[0,3]],5));
  assert.equal(extractTake(cut,c,f,3).channels[0][1],.375);
});

test('copy, cut and duplicate preserve mute and take audio after project reload',()=>{
  const {t}=setup();
  t.clips[0].muted=true;
  const full=copyPassage(t,0);
  const trimmed=copyPassage(t,0,{start:12000,end:72000});
  const partial=copyPassage(t,0,{start:30000,end:46000});
  assert.equal(liftClip(t,0).clips.length,0);
  const copies=unpack(pack([full,trimmed,partial]));
  assert.deepEqual(schedule(copies,0),[]);
  for(const [i,copied] of copies.entries()){
    const clip=copied.clips[0],folder=clip.takes[0];
    assert.equal(clip.muted,true);
    assert.equal(folder.offset,[24000,12000,-6000][i]);
    assert.equal(fits(clip,folder),i!==2);
    assert.deepEqual(folder[takeAudio],t.clips[0].takes[0][takeAudio]);
    assert.deepEqual(extractTake(copied,clip,folder,3).channels[0],extractTake(t,t.clips[0],t.clips[0].takes[0],3).channels[0]);
  }
  assert.equal(t.clips[0].takes[0].offset,24000);
});

test('split cut removes only the copied passage with a locked overlap on the same lane',()=>{
  const {t}=setup(),neighbor={at:9000,start:18000,frames:62000,locked:true,label:'Keep me'};
  t.clips.unshift(neighbor);
  const cut=liftClip(t,1,{start:18000,end:48000});
  assert.strictEqual(cut.clips[0],neighbor);
  assert.deepEqual(cut.clips.slice(1).map(c=>[c.at,c.frames]),[[0,18000],[48000,48000]]);
  assert.deepEqual(unpack(pack([cut]))[0].clips[0],neighbor);
  assert.throws(()=>liftClip(t,0),/Unlock/);
  assert.equal(t.clips.length,2);
});
