import test from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack} from '../ui/session.js';
import {defaultPreset,editedCopy,resolveDelivery,validatePreset} from '../ui/delivery.js';
import {queuePlan,queueSources,processQueue} from '../ui/render-queue.js';

test('render queue avoids device names and keeps numbered tracks distinct from generated suffixes',()=>{
  const rows=['Take','take 2','TAKE','Take','aux','Com1.live','LPT¹','Auxiliary','NUL'].map(label=>({label}));
  const items=queuePlan(rows,[{...defaultPreset,pattern:'{track}'}],'Show',['wav']);
  assert.deepEqual(items.map(i=>i.name),['Take.wav','take 2.wav','TAKE 3.wav','Take 4.wav',
    '_aux.wav','_Com1.live.wav','_LPT¹.wav','Auxiliary.wav','_NUL.wav']);
});

test('Delivery preset applies to current range, mono rate, focused source, no codec fallback',()=>{
  const t=makeTrack('Voice',[new Float32Array(48000)],100);t.sourceRate=44100;t.clips[0].sourceName='Voice.wav';
  const data={tracks:[t,makeTrack('Bed',[new Float32Array(96000)])],track:t,clip:t.clips[0],title:'Show'};
  const {preset}=editedCopy(t,['wav']);
  assert.equal(preset.channels,1);assert.equal(preset.rate,44100);
  const copy=resolveDelivery(preset,data);
  assert.equal(copy.frame,100);assert.equal(copy.until,48100);assert.equal(copy.sources.length,1);
  const slice={...defaultPreset,scope:'time'};
  assert.throws(()=>resolveDelivery(slice,data),/Select/);
  for(const start of [12,4321])assert.equal(resolveDelivery(slice,{...data,range:{start,end:start+4}}).frame,100+start);
  assert.throws(()=>validatePreset({...slice,format:'mp3'},['wav']),/unavailable/);
});
test('six stems, two chapters and mix retry independently with stable lengths and names',async()=>{
  const tracks=Array.from({length:6},(_,i)=>makeTrack('Take',[new Float32Array(i===0?48000:24000)]));
  const markers=[{title:'One',t0:0,t1:0},{title:'Two',t0:.4,t1:.4}];
  for(const m of markers)m.kind=1;
  markers.push({title:'Cut',kind:4,t0:.55,t1:.6},{title:'Aside',kind:2,t0:.24,t1:.24},
    {title:'Slate',t0:.1,t1:.1},{title:'[Guest] Test',kind:3,t0:.2,t1:.45});
  const rows=queueSources({tracks,markers});
  const items=queuePlan(rows,[defaultPreset],'Podcast',['wav']);
  assert.equal(items.length,9);assert.equal(new Set(items.map(i=>i.name)).size,9);
  assert.deepEqual(rows.filter(r=>r.kind==='Stem').map(r=>r.until),Array(6).fill(48000));
  assert.equal(rows.at(-2).until,19200);
  const writes=new Map();
  await processQueue(items,async item=>{
    if(item===items[4])throw Error('Volume full');
    writes.set(item.name,1);
  });
  assert.equal(writes.size,8);
  await processQueue(items,async item=>{
    assert.equal(item,items[4]);writes.set(item.name,1);
  },{retryOnly:true});
  assert.equal(writes.size,9);assert(items.every(i=>i.state==='done'));
});


import {channelStats,matchCSV} from '../ui/measurement.js';
test('extreme positions are relative to the chosen range, independent of surrounding samples',()=>{
  const source=Float32Array.from([.5,1,-.25,0,-1,.5,.25,.99,1]);
  const stats=channelStats(source.subarray(2,7));
  assert.equal(stats.clipped,1);assert.equal(stats.maxAt,3);assert.equal(stats.minAt,2);assert.equal(stats.peakAt,2);
  assert.equal(stats.dc,-.1);assert.equal(stats.rms,Math.sqrt(1.375/5));
  source[0]=0;source[8]=-1;assert.deepEqual(channelStats(source.subarray(2,7)),stats);
  const report=matchCSV([{file:{name:'Interview, "raw".wav'},report:{warning:'Under 400 ms',rate:44100,channels:1}}],-16,-1);
  assert.match(report,/"Interview, ""raw"".wav"/);assert.match(report,/Under 400 ms/);
});
