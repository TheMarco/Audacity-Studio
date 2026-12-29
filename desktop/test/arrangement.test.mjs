import test from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack,mixDuration,schedule,split,pack,unpack,RATE} from '../ui/session.js';
import {nearest,trim,positionClip,reorder,setSolos,moveBetween,stereoPair,stepFrames} from '../ui/arrangement.js';
import {defaultGrid} from '../ui/grid.js';
import {slip} from '../ui/clip-tools.js';
const track=(name='Take',at=0)=>makeTrack(name,[Float32Array.of(1,2,3,4,5,6)],at);

test('reordering and exclusive solo leave the original faders, mutes and undo buffers intact',()=>{
  const tracks=Array.from({length:12},(_,i)=>track(String(i)));
  tracks[2].mute=true;tracks[4].gain=-2;
  const solo=setSolos(tracks,new Set([4,11]));
  const ordered=reorder(solo,4,0);
  assert.equal(ordered[0].name,'4');
  assert.equal(ordered[0].gain,-2);
  assert.equal(unpack(pack(ordered))[0].solo,true);
  assert.equal(setSolos(ordered,new Set())[3].mute,true);
  assert.equal(tracks[4].solo,false);
  assert.equal(solo[4].solo,true);
});
test('clip labels, mute, inherited color, lock and exact time round trip without changing samples',()=>{
  const t=track();
  const c=positionClip({...t.clips[0],label:'Táké',color:4,muted:true},stepFrames('10ms'));
  t.clips=[{...c,locked:true}];
  const restored=unpack(pack([t]))[0];
  assert.deepEqual(restored,t);
  assert.equal(c.at,480);
  assert.equal(mixDuration([restored]),0);
  assert.deepEqual(schedule([restored],0),[]);
  assert.throws(()=>positionClip(restored.clips[0],0),/Unlock/);
  assert.equal(split(c,482)[1].label,'Táké');
  assert.throws(()=>pack([{...t,clips:[{...c,color:84}]}]));
});
test('either edge can land on a cue independently of grid and zoom',()=>{
  const choice={tracks:[],markers:[{title:'Cue',t0:1.113,t1:1.113}],grid:defaultGrid(),span:4800};
  for(const scale of [.01,.1]){
    const result=nearest(1.013*RATE+3,{...choice,scale});
    assert.equal(result.label,'Cue');assert.equal(result.frame,48624);
  }
  assert.equal(nearest(48000,{...choice,scale:.1}).label,'Grid');
});
test('migration between lanes preserves trim handles and avoids adjacent audio after save',()=>{
  const source=track('A'),dest=track('B');dest.channels[0].fill(-1);
  const c=source.clips[0];
  source.clips=[{...c,start:1,frames:3,curve:[[0,0],[1,1]]}];
  const moved=moveBetween([source,dest],0,0,1,10);
  assert.equal(moved.trackIndex,1);
  const [empty,lane]=unpack(pack(moved.tracks));
  assert.equal(empty.name,'A');
  assert.equal(empty.channels[0].length,0);
  assert.deepEqual(empty.clips,[]);
  const clip=lane.clips[1];
  const extended=trim(trim(clip,'start',-20,12),'end',20,12);
  assert.deepEqual([...lane.channels[0].slice(extended.start,extended.start+extended.frames)],[1,2,3,4,5,6]);
  assert.equal(slip(clip,500,12).start,6);
  assert.equal(trim(lane.clips[0],'end',20,12).frames,6);
  assert.equal(dest.channels[0].length,6);
  assert.throws(()=>moveBetween([source,{...dest,sourceFX:{}}],0,0,1,0),/Source FX/);
});
test('pairing chooses channel order and keeps originals muted at their original offsets',async()=>{
  const a=track('left',10),b=track('right',20);
  const pair=await stereoPair([a,b],1,0,true,async(t,start,n)=>{
    const out=new Float32Array(n);out.set(t.channels[0],t.clips[0].at-start);return out;
  });
  const stereo=pair.tracks[pair.trackIndex];
  assert.equal(stereo.channels[0][0],0);assert.equal(stereo.channels[0][10],1);
  assert.equal(stereo.channels[1][0],1);
  assert.equal(stereo.clips[0].at,10);
  assert.ok(pair.tracks.filter(t=>t!==stereo).every(t=>t.mute));
  assert.equal(a.mute,false);
});
