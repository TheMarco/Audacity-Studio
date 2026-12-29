import test from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack} from '../ui/session.js';
import {valueAt} from '../ui/envelope.js';
import {installChannels,laneNumber,newInput} from '../ui/capture.js';
import {trim} from '../ui/arrangement.js';
import {razor,slip,slipTo,crossfade,stretch} from '../ui/clip-tools.js';

test('razor all splits across tracks and retains a valid selection and source offsets',()=>{
  const a=makeTrack('a',[new Float32Array(90)]);
  a.clips.push({at:5,start:20,frames:40});
  const b=makeTrack('b',[new Float32Array(35)],10);
  const cut=razor([a,b],20,0,1,true);
  assert.equal(cut.count,3);assert.equal(cut.selected,3);
  assert.deepEqual(cut.tracks[0].clips[3],{at:20,start:35,frames:25});
  assert.equal(cut.tracks[1].clips[1].start,10);
  assert.equal(a.clips.length,2);
  assert.equal(razor([a,b],0,0,1,true).count,0);
});
test('slip clamps the source without moving the edit',()=>{
  const c={at:20,start:8,frames:20};
  assert.deepEqual(slip(c,10,32),{...c,start:0});
  assert.deepEqual(slip(c,-9,32),{...c,start:12});
});
test('crossfade power is flat through the overlap and timing is unchanged',()=>{
  const a={at:0,start:0,frames:300},b={at:200,start:10,frames:500};
  const [l,r]=crossfade([a,b],1);
  for(let i=0;i<=100;i++){
    const power=valueAt(l.curve,(200+i)/300)**2+valueAt(r.curve,i/500)**2;
    assert.ok(Math.abs(power-1)<.001);
  }
  assert.equal(a.curve,undefined);
  assert.throws(()=>crossfade([a,{...b,at:300}],0));
});
test('stretch uses the tempo processor, corrects rounding only, rejects invalid results',async()=>{
  const fx={channels:[new Float32Array(96000)],apply:async(id,p)=>{
    assert.equal(id,'builtin:Change Tempo');assert.equal(p.Percentage,25);
    return [new Float32Array(76775)];
  }};
  assert.equal((await stretch(fx,76800))[0].length,76800);
  await assert.rejects(stretch({...fx,apply:async()=>fx.channels},76800));
  await assert.rejects(stretch(fx,0));
});

test('reshaping a saved paired fade uses the unprocessed curve and preserves unrelated automation',()=>{
  const a={at:0,start:0,frames:48000,curve:[[0,.4],[.2,.8],[.5,1],[1,1]]};
  const b={at:36000,start:48000,frames:48000,curve:[[0,1],[.7,.2],[1,1]]};
  const first=crossfade([a,b],1,{frames:12000,out:1,in:0});
  const second=crossfade(JSON.parse(JSON.stringify(first)),0,{frames:6000,out:0,in:2});
  const third=crossfade(second,1,{frames:12000,out:1,in:0});
  assert.deepEqual(third,first);assert.equal(valueAt(third[0].curve,.2),.8);
  assert.equal(valueAt(third[1].curve,.7),.2);
  assert.equal(valueAt(second[0].curve,.875),.5);
  assert.equal(valueAt(second[1].curve,.125),valueAt(b.curve,.125)*.25);
  assert.throws(()=>crossfade([a,b],0,{frames:12001}),/overlap/);
});

test('the middle clip keeps both transitions when either end is edited again',()=>{
  const clips=[0,36000,72000].map(at=>({at,start:0,frames:48000}));
  clips[1].curve=[[0,.45],[.48,.7],[.63,.8],[1,.6]];
  const left={frames:9600,in:2,out:0},right={frames:3600,in:0,out:3};
  const original=crossfade(crossfade(clips,0,left),2,right);
  const first=crossfade(JSON.parse(JSON.stringify(original)),0,{frames:12000,in:1,out:1});
  const again=crossfade(first,0,left);
  const both=crossfade(again,2,right);
  for(let k=0;k<3;++k){
    for(let n=0;n<=1000;++n)
      assert.ok(Math.abs(valueAt(both[k].curve,n/1000)-valueAt(original[k].curve,n/1000))<1e-9,
        'gain changed on clip '+k+' at '+n/1000);
  }
});

test('recordings on the same lane cannot be revealed by trim, mouse slip or MCP slip',()=>{
  const initial=makeTrack('Voice',[new Float32Array(100).fill(.25)]);
  const patch=[newInput(0,1,laneNumber(initial))];
  const add=(t,at,level)=>installChannels([t],patch,[new Float32Array(80).fill(level)],at).tracks[0];
  const recorded=add(add(initial,120,.5),240,.75);
  const [a,b,c]=recorded.clips;
  assert.deepEqual(recorded.clips.map(x=>[x.first,x.last]),[[0,100],[100,180],[180,260]]);
  assert.equal(trim(a,'end',80,260).frames,100);
  assert.equal(trim(b,'start',-80,260).start,100);
  assert.equal(trim(b,'end',80,260).frames,80);
  assert.equal(slip(c,90,260).start,180);
  assert.throws(()=>slipTo(b,20,260),/source/);
  assert.throws(()=>slipTo(b,101,260),/source/);
  assert.throws(()=>slipTo(b,NaN,260),/source/);
  assert.equal(slipTo(trim(b,'end',-10,260),110,260).start,110);
  assert.equal(initial.clips[0].last,undefined);
});

test('a locked clip prevents a partial split across tracks',()=>{
  const a=makeTrack('a',[new Float32Array(10)]),b=makeTrack('b',[new Float32Array(10)]);
  b.clips[0].locked=true;
  assert.throws(()=>razor([a,b],5,0,0,true),/Unlock/);
  assert.equal(a.clips.length,1);
  assert.equal(razor([a,b],5,0,0,false).count,1);
});
