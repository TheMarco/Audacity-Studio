import test from 'node:test';
import assert from 'node:assert/strict';
import {jobRequest,jobResult,replaceClip,replaceRange,renderedLayout,projectPan,readRenderedProject,importNative,importProject,clipAudio,floatWave,processing} from '../ui/engine.js';
import {decodeWav} from '../ui/wav.js';
import {makeTrack,importedTracks,split,pack,unpack,unpackSession,RATE} from '../ui/session.js';
import {slip,slipTo} from '../ui/clip-tools.js';
import {trim} from '../ui/arrangement.js';
import {fades,valueAt} from '../ui/envelope.js';

test('Audacity project balance reproduces the desktop mix and survives a second exchange',()=>{
  for(const pan of [-1,-.63,0,.49,1]){
    for(const stereo of [false,true]){
      const l=.75,r=-.42;
      const angle=(stereo?Math.abs(pan):(pan+1)/2)*Math.PI/2;
      const c=Math.cos(angle),s=Math.sin(angle);
      const expected=stereo?(pan<=0?[l+r*s,r*c]:[l*c,r+l*s]):[l*c,l*s];
      const rendered=(stereo?[l,r]:[l]).map(x=>Float32Array.of(x));
      const balance=projectPan(rendered,pan,false);
      const track={...makeTrack('Interview',rendered),pan:balance,audacityMix:true};
      const [saved]=unpack(pack([track]));
      const actual=[saved.channels[0][0]*(1-Math.max(0,saved.pan)),
        saved.channels.at(-1)[0]*(1+Math.min(0,saved.pan))];
      for(const i of [0,1])assert.ok(Math.abs(actual[i]-expected[i])<1e-6);
      assert.equal(projectPan(saved.channels,saved.pan,saved.audacityMix),balance);
      assert.deepEqual(saved,track);
    }
  }
});

test('binary job preserves Unicode and unaligned binary payloads',()=>{
  const input=jobRequest({op:'save',title:'Mélodie 🎧'},[Uint8Array.of(6,5),Uint8Array.of(4)]);
  const len=new DataView(input.buffer).getUint32(0,true);
  assert.deepEqual(JSON.parse(new TextDecoder().decode(input.slice(4,4+len))),
    {op:'save',title:'Mélodie 🎧',sizes:[2,1]});
  assert.deepEqual([...input.slice(4+len)],[6,5,4]);
  const frame=Uint8Array.of(2,0,0,0,123,125,1,0,0,0,89,2,0,0,0,8,7);
  assert.deepEqual(jobResult(frame.buffer).files.map(b=>[...new Uint8Array(b)]),[[89],[8,7]]);
  assert.throws(()=>jobResult(frame.slice(0,-1).buffer));
});
test('32-bit intermediate files preserve headroom and low-level detail',()=>{
  const ch=[Float32Array.of(-1.1,1.345,0,1e-9),Float32Array.of(.3,0,-1.405,-1e-9)];
  assert.deepEqual(decodeWav(floatWave(ch)).channels,ch);
});
test('multichannel imports preserve individual sources, with one mix only for preview',async t=>{
  const previous=globalThis.__TAURI__;
  t.after(()=>{if(previous===undefined)delete globalThis.__TAURI__;else globalThis.__TAURI__=previous});
  const sources=Array.from({length:6},(_,i)=>[Float32Array.of(0,(i+1)/8)]);
  const mix=[Float32Array.of(.2,0),Float32Array.of(.3,0)];
  globalThis.__TAURI__={core:{invoke:async(cmd,bytes)=>{
    const end=4+new DataView(bytes.buffer).getUint32(0,true);
    const {op}=JSON.parse(new TextDecoder().decode(bytes.slice(4,end)));
    const files=(op==='import'?sources:[mix]).map(floatWave);
    const header=new TextEncoder().encode(JSON.stringify({tracks:sources.map(()=>({}))}));
    const packet=new Uint8Array(4+header.length+files.reduce((n,wav)=>n+4+wav.byteLength,0));
    const view=new DataView(packet.buffer);
    view.setUint32(0,header.length,true);packet.set(header,4);
    let pos=4+header.length;
    for(const wav of files){
      view.setUint32(pos,wav.byteLength,true);packet.set(new Uint8Array(wav),pos+4);pos+=4+wav.byteLength;
    }
    return packet.buffer;
  }}};
  const input=Uint8Array.of(1,2);
  const rows=unpack(pack(importedTracks('Room',await importNative(input,'flac'))));
  assert.deepEqual(rows.map(t=>t.channels),sources);
  assert.equal(new Set(rows.map(t=>t.name)).size,6);
  assert.deepEqual(await importNative(input,'flac',true),[mix]);
});
test('a project with master effects renders only the requested mix or cancels',async t=>{
  const previous=globalThis.__TAURI__,modes=[];
  t.after(()=>{if(previous===undefined)delete globalThis.__TAURI__;else globalThis.__TAURI__=previous});
  const source=Uint8Array.of(8,9),wav=floatWave([Float32Array.of(.2,.3)]);
  globalThis.__TAURI__={core:{invoke:async(cmd,bytes)=>{
    assert.equal(cmd,'engine_job');
    const end=4+new DataView(bytes.buffer).getUint32(0,true);
    assert.deepEqual(bytes.slice(end),source);
    const {masterMode:mode}=JSON.parse(new TextDecoder().decode(bytes.slice(4,end)));
    modes.push(mode);
    const track={name:'Mix',gainDb:0,pan:0,solo:false,mute:false};
    const tracks=mode==='ask'?[]:mode==='mix'?[track]:[track,{...track,gainDb:-120}];
    const header=new TextEncoder().encode(JSON.stringify({tracks,masterEffects:mode==='ask'?['Limiter']:[]}));
    const reply=new Uint8Array(4+header.length+tracks.length*(4+wav.byteLength));
    const view=new DataView(reply.buffer);
    view.setUint32(0,header.length,true);reply.set(header,4);
    let pos=4+header.length;
    for(const _ of tracks){
      view.setUint32(pos,wav.byteLength,true);reply.set(new Uint8Array(wav),pos+4);pos+=4+wav.byteLength;
    }
    return reply.buffer;
  }}};
  const load=choice=>importProject(source,'aup3',effects=>{assert.deepEqual(effects,['Limiter']);return choice});
  assert.equal(await load('cancel'),null);
  assert.equal((await load('mix')).tracks.length,1);
  const separate=(await load('tracks')).tracks;
  assert.equal(separate.length,2);
  assert.equal(separate[1].gain,-120);
  assert.deepEqual(modes,['ask','ask','mix','ask','tracks']);
});
test('Repair passes clean context from the same clip and returns only the selected samples',async t=>{
  const track=makeTrack('Takes',[Float32Array.from({length:900},(_,i)=>i/1024)]);
  const clip={start:100,frames:700};
  const choose=frames=>processing(track,{start:120,frames},clip).effects;
  const original=globalThis.__TAURI__;
  t.after(()=>{if(original===undefined)delete globalThis.__TAURI__;else globalThis.__TAURI__=original});
  let calls=0;
  globalThis.__TAURI__={core:{invoke:async(cmd,bytes)=>{
    calls++;
    assert.equal(cmd,'engine_job');
    const end=4+new DataView(bytes.buffer).getUint32(0,true);
    const req=JSON.parse(new TextDecoder().decode(bytes.slice(4,end)));
    assert.equal(req.plugin,'builtin:Repair');
    assert.equal(req.t0,20/RATE);
    assert.equal(req.t1,148/RATE);
    const [audio]=decodeWav(bytes.slice(end).buffer).channels;
    assert.deepEqual(audio,track.channels[0].slice(100,100+20+128+256));
    audio.fill(-1,20,148);
    const wav=floatWave([audio]),reply=new Uint8Array(10+wav.byteLength);
    reply.set([2,0,0,0,123,125]);
    new DataView(reply.buffer).setUint32(6,wav.byteLength,true);
    reply.set(new Uint8Array(wav),10);
    return reply.buffer;
  }}};
  await assert.rejects(choose(129).apply('builtin:Repair'),/128/);
  await assert.rejects(processing(track,{start:100,frames:64}).effects.apply('builtin:Repair'),/clean audio/);
  assert.deepEqual(await choose(128).apply('builtin:Repair'),[new Float32Array(128).fill(-1)]);
  assert.equal(calls,1);
});
test('changing a split clip leaves its neighbors and undo snapshot intact',()=>{
  const t=makeTrack('Input',[Float32Array.of(1,2,3,4,5,6)]);
  t.clips=split(t.clips[0],2);
  const after=replaceClip(t,0,[Float32Array.of(9)]);
  assert.deepEqual([...clipAudio(t,t.clips[0])[0]],[1,2]);
  assert.deepEqual([...clipAudio(after,after.clips[1])[0]],[3,4,5,6]);
  assert.equal(after.clips[1].at,2);
  assert.deepEqual(unpack(pack([after]))[0],after);
  assert.throws(()=>replaceClip(t,0,[Float32Array.of(NaN)]));
});

test('processing a loop detaches only the edited copy, including partial source overlaps',()=>{
  const t=makeTrack('Loop',[Float32Array.of(1,2,3,4,5,6)]);
  t.clips=Array.from({length:96},(_,i)=>({start:i===17?0:2,frames:4,at:i*6}));
  const next=replaceClip(t,17,[Float32Array.of(7,8,9,10)]);
  assert.equal(next.channels[0].length,10);
  const [loaded]=unpack(pack([next]));
  const again=replaceRange(loaded,17,{start:1,end:3},[Float32Array.of(-1)]);
  assert.equal(again.channels[0].length,9);
  for(const [i,c] of again.clips.entries()){
    assert.equal(c.at,i*6);
    assert.deepEqual([...clipAudio(again,c)[0]],i===17?[7,-1,10]:[3,4,5,6]);
  }
  assert.deepEqual([...clipAudio(t,t.clips[17])[0]],[1,2,3,4]);
});

test('processing a duplicate cannot expose the new audio in the original trim and slip handles',()=>{
  const t=makeTrack('Original',[Float32Array.of(1,2,3,4,5,6)]);
  t.clips.push({...t.clips[0],at:12});
  const edited=replaceClip(t,1,[Float32Array.of(7,8,9)]);
  const [saved]=unpack(pack([edited]));
  const [original,copy]=saved.clips;
  const size=saved.channels[0].length;
  assert.deepEqual([...clipAudio(saved,trim(original,'end',3,size))[0]],[1,2,3,4,5,6]);
  assert.equal(slip(original,-3,size).start,0);
  assert.throws(()=>slipTo(original,1,size),/source recording/);
  assert.deepEqual([...clipAudio(saved,copy)[0]],[7,8,9]);
  assert.equal(t.clips[0].last,undefined);
});

test('length changes preserve slip handles and source order even after moving clips',()=>{
  const t=makeTrack('Take',[Float32Array.from({length:20},(_,i)=>i)]);
  t.clips=[{start:12,frames:4,at:0},{start:2,frames:3,at:8}];
  const [edited]=unpack(pack([replaceClip(t,1,[Float32Array.of(20,21)])]));
  const c=edited.clips[0];
  assert.equal(c.start,11);
  assert.equal(c.at,0);
  for(const shift of [-4,0,4]){
    const moved=slip(c,shift,edited.channels[0].length);
    assert.deepEqual([...clipAudio(edited,moved)[0]],[12,13,14,15].map(n=>n-shift));
  }
});

test('waveform edits respect a trimmed clip offset, untouched stereo samples and other clips',()=>{
  const track=makeTrack('Stereo',[Float32Array.of(1,2,3,4,5,6),Float32Array.of(7,8,9,10,11,12)]);
  track.clips=split(track.clips[0],2);
  const range={start:1,end:3};
  const changed=replaceRange(track,1,range,[Float32Array.of(0),Float32Array.of(-1)]);
  assert.deepEqual(changed.channels,[Float32Array.of(1,2,3,0,6),Float32Array.of(7,8,9,-1,12)]);
  assert.equal(changed.clips[1].frames,3);
  const cut=replaceRange(track,1,range,[new Float32Array(),new Float32Array()]);
  assert.deepEqual(cut.channels[0],Float32Array.of(1,2,3,6));
  assert.equal(track.channels[0].length,6);
  assert.throws(()=>replaceRange(track,1,{start:1,end:5},track.channels));
});

test('local cuts preserve fade times and paste keeps both sides of a gain discontinuity',()=>{
  const track=makeTrack('Take',[new Float32Array(100).fill(.5)]);
  track.clips[0]=fades(track.clips[0],10,10);
  const cut=replaceRange(track,0,{start:25,end:75},[new Float32Array(0)]);
  assert.deepEqual(cut.clips[0].curve,[[0,0],[.2,1],[.8,1],[1,0]]);
  const pasted=replaceRange(cut,0,{start:5,end:8},[new Float32Array(5)],{curve:[[0,1],[1,0]]});
  const [loaded]=unpack(pack([pasted]));
  const {curve,frames}=loaded.clips[0];
  for(let i=0;i<frames;i++){
    const expected=i<5?i/10:i<10?1-(i-5)/5:valueAt(cut.clips[0].curve,(i-2)/50);
    assert.ok(Math.abs(valueAt(curve,i/frames)-expected)<1e-10);
  }
  assert.deepEqual(track.clips[0].curve,[[0,0],[.1,1],[.9,1],[1,0]]);
});

test('project cuts preserve frame order while overlaps and ringing tails fall back to a stem',()=>{
  const pcm=[Float32Array.of(0,1,1,0,1,1)];
  const parts=[{at:1,frames:2},{at:4,frames:2}];
  assert.deepEqual(renderedLayout(pcm,[...parts].reverse()),parts);
  assert.deepEqual(renderedLayout(pcm,[{at:1,frames:4},parts[1]]),[]);
  pcm[0][3]=.00001;
  assert.deepEqual(renderedLayout(pcm,parts),[]);
});

test('AUP3 handoff keeps blank lanes in order, linked edits, hidden audio, routing and cues in a session',()=>{
  const bus={id:1,name:'Dialogue',output:0,mute:true,solo:false,gain:-3};
  const common={gainDb:-1,pan:0,solo:false,mute:false,colorIndex:1};
  const opening={name:'Opener',sourceName:'Scene 5',start:0,end:3/RATE,groupId:7,colorIndex:3,timeLocked:true};
  const second={name:'Retake',start:4/RATE,end:6/RATE,muted:true,cueSource:'key',colorIndex:1,inheritsTrackColor:false};
  const state={tempo:96,beats:3,unit:4,buses:JSON.stringify([bus]),
    markers:[{title:'Scene',t0:0,t1:1,cueKind:1,cueMode:1},
      {title:'Breath',t0:4/RATE,t1:5/RATE,cueKind:2,cueMode:2,cueSource:'key'}],
    tracks:[{...common,name:'Host',route:'{"output":1,"sends":[]}',clips:[opening,second],editableMute:true},
      {...common,name:'Score',empty:true,channels:2},
      {...common,name:'Guest',clips:[opening]}]};
  const files=[floatWave([Float32Array.of(.1,.2,.3,0,.4,.5)]),floatWave([Float32Array.of(.2,.4,.6)])];
  const {tracks,grid,markers,buses}=readRenderedProject(state,files);
  const result=unpackSession(pack(tracks,markers,grid,[],undefined,buses));
  const [host,score,guest]=result.tracks;
  assert.deepEqual(result.tracks.map(t=>t.name),['Host','Score','Guest']);
  assert.equal(host.clips[0].locked,true);
  assert.equal(host.clips[0].color,3);
  assert.equal(host.clips[0].sourceName,'Scene 5');
  assert.equal(host.clips[0].group,7);
  assert.equal(guest.clips[0].group,7);
  assert.equal(host.clips[1].muted,true);
  assert.equal(host.clips[1].first,4);
  assert.equal(host.channels[0][5],.5);
  assert.equal(score.channels.length,2);
  assert.deepEqual(score.clips,[]);
  assert.equal(score.channels[0].length,0);
  assert.equal(result.grid.bpm,96);
  assert.equal(result.grid.beats,3);
  assert.deepEqual(result.buses,[bus]);
  assert.deepEqual(host.route,{output:1,sends:[],pan:[],trim:[],space:[]});
  assert.deepEqual(result.markers[0],{title:'Scene',t0:0,t1:1,kind:1,pinned:true});
  assert.equal(host.clips[1].color,1);
  assert.equal(result.markers[1].anchor.key,host.clips[1].cueKey);
  assert.equal(result.markers[1].anchor.source,0);
  assert.throws(()=>readRenderedProject(state,files.slice(0,1)),/missing audio/);
  const spill=floatWave([Float32Array.of(.1,.2,.3,.01,.4,.5)]);
  assert.throws(()=>readRenderedProject(state,[spill,files[1]]),/muted clips/);
});
