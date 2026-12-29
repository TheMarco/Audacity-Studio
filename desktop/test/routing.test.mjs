import test from 'node:test';
import assert from 'node:assert/strict';
import {duration,mixDuration,RATE,makeTrack,pack,unpackSession,readProject} from '../ui/session.js';
import {commitPass,emptyRoute,emptyBus,readPoint,removeBus,writePoint,validRouting} from '../ui/routing.js';
import {templateTracks} from '../ui/session-library.js';
import {reversed} from '../ui/shuttle.js';

test('two voices, nested bus and room survive a streaming project round trip',async()=>{
  const tracks=['Voice A','Voice B'].map(title=>({
    ...makeTrack(title,[new Float32Array(48000)]),route:{...emptyRoute(),output:1,
      sends:[{bus:2,pre:false,gain:-12}],pan:[[0,-1],[.5,1]],space:[[0,.25]]}
  }));
  const buses=[{...emptyBus(1),output:3},emptyBus(2,true),emptyBus(3)];
  const saved=pack(tracks,[],undefined,[],undefined,buses);
  for(const s of [unpackSession(saved),await readProject(new Blob([saved]))]){
    assert.deepEqual(s.buses,buses);
    assert.deepEqual(s.tracks.map(t=>t.route),tracks.map(t=>t.route));
  }
  const lanes=templateTracks(tracks);
  assert.equal(lanes[0].route.output,1);
  assert.deepEqual(lanes[1].route.pan,[]);
  assert.equal(lanes[1].route.sends[0].gain,-12);
  const reverse=reversed(tracks,48000);
  assert.equal(readPoint(reverse[0].route.pan,.75),0);
  assert.equal(readPoint(reverse[0].route.pan,1),-1);
  buses[2].output=1;
  assert.throws(()=>pack(tracks,[],undefined,[],undefined,buses),/invalid edit/);
  buses[2].output=0;
  tracks[0].route.pan=[[0,0],[0,1]];
  assert.equal(validRouting(buses,tracks),false);
  tracks[0].route.pan=[];
  removeBus(buses,tracks.map(t=>t.route),2);
  assert.deepEqual(tracks[1].route.sends,[]);
  removeBus(buses,tracks.map(t=>t.route),1);
  assert.equal(tracks[0].route.output,0);
  assert(validRouting(buses,tracks));
});

test('write pass thins collinear points and preserves the old lane on both sides',()=>{
  const old=[[0,-1],[4,1]],pass=[];
  for(let i=0;i<=200;i++)writePoint(pass,1+i*.01,i*.01-1);
  assert.equal(pass.length,2);
  const points=commitPass(old,pass,3);
  for(const [t,v] of [[.5,-.75],[1,-1],[2,0],[3,1],[3.08,.54],[3.8,.9]])assert(Math.abs(readPoint(points,t)-v)<1e-6);
  assert.equal(readPoint(commitPass(old,pass,3.5),3.25),1);
  assert.deepEqual(old,[[0,-1],[4,1]]);
});

test('shared and nested room tails follow audible outputs, automation and solo admission',()=>{
  const t=makeTrack('Speech',[new Float32Array(RATE*2)]);
  const [a,b,c]=[1,2,3].map(id=>emptyBus(id,true));
  const buses=[a,b,c],tracks=[t];
  t.route={...emptyRoute(),output:1,sends:[{bus:2,gain:-6,pre:true}]};
  assert.equal(mixDuration(tracks,buses),213600);
  a.output=3;
  assert.equal(duration(tracks,buses),331200);
  assert.equal(mixDuration(tracks,buses),331200);
  b.solo=true;
  assert.equal(mixDuration(tracks,buses),213600);
  b.mute=true;
  assert.equal(mixDuration(tracks,buses),0);
  assert.equal(duration(tracks,buses),96000);
  b.solo=false;
  c.mute=true;
  assert.equal(mixDuration(tracks,buses),0);
  t.route.output=0;
  assert.equal(mixDuration(tracks,buses),96000);
  t.route.space=[[0,.5],[1,0]];
  assert.equal(mixDuration(tracks,buses),96000);
  t.route.space.push([3,.3]);
  assert.equal(mixDuration(tracks,buses),213600);
  assert.equal(mixDuration([{...t,clips:[]}],buses),0);
});
