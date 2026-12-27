import test from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack,pack,unpack,schedule} from '../ui/session.js';
import {separateClip} from '../ui/stems.js';

function bridge(onRead=()=>{}){
  const input=[],calls=[];
  return {input,calls,async invoke(name,args){
    calls.push(name);
    if(name==='stem_begin')return 53;
    if(name==='stem_write'){
      assert.equal(new DataView(args.buffer).getUint32(0,true),53);
      input.push(new Float32Array(args.buffer.slice(4)));return;
    }
    assert.equal(args.id,53);
    if(name==='stem_poll')return {done:true,progress:{stage:'Separating',backend:'CPU',fraction:1}};
    if(name==='stem_read'){
      const block=input[args.offset/65536].slice();
      onRead(block,args);
      return block.buffer;
    }
    assert.ok(['stem_end','stem_start'].includes(name));
  }};
}
const split=(track,mode,mute,host,control=new AbortController())=>separateClip(
  track,track.clips[0],{mode,mute,device:'auto'},control.signal,()=>{},host.invoke);

test('trimmed mono clip uses stereo model input and reopens as mono at the same project frame',async()=>{
  const source=makeTrack('Intro',[Float32Array.from({length:65560},(_,i)=>i/65560)]);
  Object.assign(source,{gain:-5,pan:.4,solo:true});
  source.clips=[{start:6,at:3456,frames:65539}];
  const original=structuredClone(source);
  const host=bridge();
  const result=await split(source,'six',true,host);
  assert.deepEqual(source,original);
  assert.equal(result.backend,'CPU');
  assert.deepEqual(host.input.map(b=>b.length),[131072,6]);
  assert.equal(host.input[0][0],source.channels[0][6]);
  assert.equal(host.input[0][1],source.channels[0][6]);
  assert.equal(host.input[1][5],source.channels[0][6+65539-1]);
  assert.deepEqual(result.stems.map(t=>t.name),['Vocals','Drums','Bass','Guitar','Piano','Other']);
  const restored=unpack(pack([result.source,...result.stems]));
  assert.ok(restored[0].mute&&!restored[0].solo);
  assert.equal(schedule(restored,0).length,6);
  for(const stem of restored.slice(1)){
    assert.deepEqual(stem.clips,[{at:3456,start:0,frames:65539}]);
    assert.equal(stem.gain,-5);assert.equal(stem.pan,.4);
    assert.equal(stem.channels.length,1);
    assert.deepEqual(stem.channels[0],source.channels[0].slice(6,6+65539));
  }
  assert.equal(host.calls.at(-1),'stem_end');
});

test('mono stems average both model channels, including in a panned or soloed mix',async()=>{
  const source=makeTrack('Voice',[Float32Array.of(.75,-.5)]);
  Object.assign(source,{solo:true,gain:-6,pan:-1});
  const host=bridge((block,{part})=>block.set(part?[.25,-.25,-.75,-.25]:[.5,1,.25,-.25]));
  const {stems}=await split(source,'vocals',true,host);
  assert.deepEqual(stems.map(s=>s.channels),[[Float32Array.of(.75,0)],[Float32Array.of(0,-.5)]]);
  assert.ok(stems.every(s=>s.pan===-1&&s.gain===-6&&s.solo&&!s.mute));
});

test('keeping a multi-clip original leaves its mix intact and new stems muted',async()=>{
  const source=makeTrack('Cuts',[Float32Array.of(1,2,3,4),Float32Array.of(.1,.2,.3,.4)]);
  source.clips=[{at:40,start:1,frames:2},{at:50,start:3,frames:1}];
  const host=bridge();
  const {source:original,stems}=await split(source,'fineVocals',false,host);
  assert.equal(original,source);
  assert.deepEqual(stems.map(t=>t.name),['Vocals','Instrumental']);
  assert.deepEqual(host.input[0],Float32Array.of(2,.2,3,.3));
  assert.deepEqual(stems[0].channels,[Float32Array.of(2,3),Float32Array.of(.2,.3)]);
  assert.deepEqual(schedule([source,...stems],0),schedule([source],0));
});

test('one split shows continuous progress through download, CPU fallback and track import',async()=>{
  const track=makeTrack('Take',[new Float32Array(65537).fill(.25)]);
  const host=bridge();
  const stages=[
    {stage:'Downloading Demucs',fraction:1},
    {stage:'Separating',backend:'DirectML',fraction:.7},
    {stage:'Separating',backend:'CPU',fraction:0},
    {stage:'Separating',backend:'CPU',fraction:1}
  ];
  const events=[];
  const invoke=async(name,args)=>name==='stem_poll'&&stages.length?
    {done:false,progress:stages.shift()}:host.invoke(name,args);
  await separateClip(track,track.clips[0],{mode:'six',device:'auto'},new AbortController().signal,
    (stage,value)=>events.push({stage,value}),invoke);
  assert.ok(events.some(e=>e.stage.includes('DirectML')));
  assert.ok(events.some(e=>e.stage.includes('CPU')));
  assert.ok(events.every(({value},i)=>value>=(events[i-1]?.value??0)));
  assert.ok(events.slice(0,-1).every(e=>e.value<1));
  assert.equal(events.at(-1).value,1);
  assert.equal(host.calls.filter(c=>c==='stem_read').length,12);
});

test('cancel during import and invalid audio discard the entire result and close the job',async()=>{
  const source=makeTrack('Original',[Float32Array.of(.2,.5)]);
  for(const cancel of [true,false]){
    const controller=new AbortController();
    const host=bridge((data,{part})=>{
      if(part===1){if(cancel)controller.abort();else data[0]=NaN}
    });
    await assert.rejects(split(source,'fineFour',true,host,controller),cancel?/cancelled/:/Invalid audio/);
    assert.equal(host.calls.at(-1),'stem_end');
    assert.equal(source.mute,false);
    assert.equal(host.calls.filter(name=>name==='stem_read').length,2);
  }
});
