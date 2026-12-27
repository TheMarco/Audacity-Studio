import test from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack, RATE} from '../ui/session.js';
import {audioTarget, defaults, renderEdit, applyEdit, describe, workflowOutputCount} from '../ui/audio-edits.js';
import {readFileSync} from 'node:fs';

const channel=(n,start=0)=>Float32Array.from({length:n},(_,i)=>(i+start)/128);
test('peak repair identifies floating-point overshoot without suggesting a gain change was applied',()=>{
  const repair={repaired:2,learned:1};
  assert.match(describe({...repair,peakDBFS:1.25}),/Peak \+1\.25 dBFS · Lower gain before export/);
  for(const peakDBFS of [undefined,0,-.5])assert.doesNotMatch(describe({...repair,peakDBFS}),/gain|dB/);
});

function fixture(){
  const lead=makeTrack('Lead',[channel(30)],1000);
  lead.clips=[{at:1000,start:2,frames:25},{at:2000,start:2,frames:25}];
  const linked=makeTrack('Room',[channel(60,2),channel(60,5)],990);
  const guide=makeTrack('Guide',[channel(30)],1000);
  const frozen=makeTrack('Print',[channel(30)],1000);
  frozen.sourceFX={bypass:false,slots:[]};
  const short=makeTrack('Short',[channel(10)],1000);
  return [lead,linked,guide,frozen,short];
}

function host(onPoll=()=>{}){
  const signal=new AbortController();
  const packets=[],calls=[];
  let job;
  return {
    packets,calls,signal:signal.signal,progress(){},
    async invoke(name,args){
      calls.push(name);
      if(name==='audio_begin'){job=args.settings;return 41}
      if(name==='stem_write'){
        assert.equal(new DataView(args.buffer).getUint32(0,true),41);
        packets.push(new Float32Array(args.buffer.slice(4)));return;
      }
      assert.equal(args.id,41);
      if(name==='stem_poll'){
        onPoll(signal,job);
        return {done:true,progress:{stage:'Ready',fraction:1},
          result:{frames:job.frames,rate:RATE,changed:true,moved:2,maxShift:10,attacks:3,bpm:null}};
      }
      if(name==='stem_read')return packets[args.part].map(v=>-v).buffer;
      assert.ok(['stem_start','stem_end'].includes(name));
    }
  };
}

test('ComfyUI outputs share a trimmed selection start, keep channel layouts and leave the source alone',async()=>{
  const workflow=readFileSync(new URL('../../website/assets/restore/comfyui-split-channels.json',import.meta.url),'utf8');
  const outputCount=workflowOutputCount(workflow);
  assert.equal(outputCount,2);
  assert.throws(()=>workflowOutputCount(workflow.replace('"flac"','"mp3"')),/FLAC/);
  const tracks=fixture(),focus=tracks[0];
  focus.clips[0].curve=[[0,0],[1,1]];
  const target=audioTarget(tracks,0,0,{start:5,end:15});
  const io=hostWithTwoParts();
  const render=await renderEdit(target,{...defaults('workflow'),workflow,outputCount},new Set(),null,true,io);
  assert.equal(io.packets.length,1);
  const next=applyEdit(tracks,render);
  assert.equal(next.length,tracks.length+2);
  assert.equal(next[0],focus);
  assert.equal(next[3],tracks[1]);
  assert.deepEqual(next.slice(1,3).map(t=>[t.name,t.channels.length,t.clips[0].at,t.mute]),
    [['Left',1,1005,true],['Right',2,1005,true]]);
  assert.deepEqual(next[1].clips[0].curve,[[0,.2],[1,.6]]);
  assert.equal(next[1].channels[0][0],-next[2].channels[1][0]);
  assert.throws(()=>applyEdit(tracks,{...render,muteSource:true}),/partial/);
  assert.throws(()=>applyEdit(tracks,{...render,parts:render.parts.slice(0,1)}),/Incomplete/);
  assert.equal(tracks[0].mute,false);
  const all=await renderEdit(audioTarget(tracks,0,0,null),{...defaults('workflow'),workflow,outputCount},
    new Set(),null,false,hostWithTwoParts());
  const full=applyEdit(tracks,{...all,muteSource:true});
  assert.ok(full[0].mute&&!full[1].mute&&!full[2].mute&&!tracks[0].mute);

  function hostWithTwoParts(){
    const other=host();
    const base=other.invoke;
    other.invoke=async(name,args)=>{
      if(name==='stem_read')return other.packets[0].map(v=>args.part?-v:v).buffer;
      const state=await base(name,args);
      if(name==='stem_poll')Object.assign(state.result,{stemNames:['Left','Right'],stemChannels:[1,2]});
      return state;
    };
    return other;
  }
});

test('clip-relative selection uses project time for linked clips and never rewrites the reference',async()=>{
  const tracks=fixture(),original=structuredClone(tracks);
  const target=audioTarget(tracks,0,0,{start:3,end:18});
  assert.equal(target.at,1003);
  assert.deepEqual(target.others.map(o=>o.index),[1,2]);
  assert.equal(target.others[0].range.start,13);
  const io=host((_,settings)=>{
    assert.equal(settings.start,1003/RATE);
    assert.deepEqual(settings.channels,[1,2,1]);
    assert.ok(settings.fadeIn&&settings.fadeOut);
  });
  const settings={...defaults('timing'),anchor:'reference'};
  const render=await renderEdit(target,settings,new Set([1,2]),2,false,io);
  assert.equal(io.packets.length,3);
  assert.equal(io.packets[0][0],5/128);
  assert.equal(io.packets[1][1],18/128);
  assert.equal(render.parts.length,2);
  assert.match(describe(render.report),/Reference track/);
  const next=applyEdit(tracks,render);
  assert.deepEqual(tracks,original);
  assert.equal(next[2],tracks[2]);
  const offset=next[0].clips[0].start;
  assert.equal(next[0].channels[0][offset+3],-5/128);
  assert.equal(next[0].channels[0][offset+2],4/128);
  assert.equal(next[0].channels[0][offset+18],20/128);
  assert.equal(next[0].channels[0][next[0].clips[1].start+3],5/128);
  assert.equal(next[1].channels[1][13],-18/128);
  assert.equal(io.calls.at(-1),'stem_end');
});

test('no commit on stale guidance, incomplete channels, no change or a failed second edit',async()=>{
  const tracks=fixture(),original=structuredClone(tracks);
  const target=audioTarget(tracks,0,0,null);
  const io=host((_,settings)=>assert.ok(settings.fadeIn&&settings.fadeOut));
  const render=await renderEdit(target,{...defaults('timing'),anchor:'reference'},new Set([1]),2,true,io);
  const stale=tracks.slice();
  stale[2]={...stale[2]};
  assert.throws(()=>applyEdit(stale,render),/changed/);
  assert.throws(()=>applyEdit(tracks,{...render,report:{...render.report,changed:false}}),/No audio changed/);
  const parts=[render.parts[0],[render.parts[1][0]]];
  assert.throws(()=>applyEdit(tracks,{...render,parts}),/Incomplete/);
  render.parts[1][0][0]=NaN;
  assert.throws(()=>applyEdit(tracks,render),/compatible/);
  assert.deepEqual(tracks,original);
});

test('abort cleans up the worker, and a short preview cannot replace a longer clip',async()=>{
  const tracks=[makeTrack('Long',[channel(13*RATE)])];
  const target=audioTarget(tracks,0,0,null);
  assert.equal(target.previewFrames,12*RATE);
  const io=host(control=>control.abort());
  await assert.rejects(renderEdit(target,defaults('speech'),new Set(),null,true,io),{name:'AbortError'});
  assert.equal(io.calls.at(-1),'stem_end');
  assert.ok(!io.calls.includes('stem_read'));
  assert.throws(()=>applyEdit(tracks,{sources:[target.focus],report:{frames:12*RATE,changed:true}}),/changed/);
});

test('reject out-of-clip, frozen and missing references before touching the worker',async()=>{
  const tracks=fixture();
  assert.throws(()=>audioTarget(tracks,0,0,{start:0,end:26}));
  assert.throws(()=>audioTarget(tracks,3,0,null));
  const io=host();
  await assert.rejects(renderEdit(audioTarget(tracks,0,0,null),
    {...defaults('timing'),anchor:'reference'},new Set(),3,false,io),/covering/);
  assert.equal(io.calls.length,0);
  assert.equal(defaults('timing',{bpm:105,division:'1/8',triplet:true}).division,12);
});
