import test from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack,projectStream,pack,unpack} from '../ui/session.js';
import {validCurve,valueAt} from '../ui/envelope.js';
import {rangeGain,mergedRanges,replaceChannel,specialPaste,pasteSelection,previewRanges} from '../ui/wave-edit.js';
import {attachCue,followCues,spliceCues} from '../ui/cues.js';
import {bindingConflict,commandKey,textFocus} from '../ui/commands.js';
const fill=(n,x)=>new Float32Array(n).fill(x);
test('overlapping and separate selections edit each sample once on the requested channel',()=>{
  const t=makeTrack('Dialogue',[fill(100,.4),fill(100,-.2)]);
  const ranges=[[2,9],[20,23],[21,31],[50,60],[68,98]].map(([start,end])=>({start,end}));
  const merged=mergedRanges(ranges);assert.equal(merged.length,4);
  const a=rangeGain(t,0,ranges,.5,0);
  assert.deepEqual(t.channels[1],a.channels[1]);
  for(let i=0;i<100;i++)assert.equal(a.channels[0][i],t.channels[0][i]*(ranges.some(r=>r.start<=i&&i<r.end)?.5:1));
  const edit=replaceChannel(t,0,ranges[0],[fill(7,.6)],1);
  assert.deepEqual(edit.channels[0],t.channels[0]);assert.notDeepEqual(edit.channels[1],t.channels[1]);
  assert.throws(()=>replaceChannel(t,0,ranges[0],[fill(6,.6)],1),/exact length/);
  const preview=previewRanges(t,0,ranges);assert.deepEqual(preview.clips.map(c=>c.at),[0,7,18,28]);
  assert.doesNotThrow(()=>projectStream([a]));
});
test('special paste cannot make muted audio audible or write silently into a muted clip',()=>{
  for(const mode of ['insert','mix','overwrite']){
    const bed=makeTrack('Bed',[fill(100,.25)]),word=makeTrack('Word',[fill(50,.5)]);
    word.clips[0].muted=true;
    assert.throws(()=>specialPaste(bed,0,20,word,{mode}),/muted/i);
    word.clips[0].muted=false;
    bed.clips[0].muted=true;
    assert.throws(()=>specialPaste(bed,0,20,word,{mode}),/unmute/i);
  }
});

test('special paste makes the time change, mix levels and conversion explicit',()=>{
  const original=makeTrack('Word',[fill(48000,.5)]),bed=makeTrack('Ambience',[fill(24000,.125)]);
  for(const [mode,wanted,length] of [['mix',.625,48000],['overwrite',.125,48000],['insert',.125,72000]]){
    const t=specialPaste(original,0,4800,bed,{mode});
    assert.equal(t.clips[0].frames,length);
    assert.equal(t.channels[0][4800],wanted);
    assert.equal(t.channels[0][4700],.5);
    assert.equal(t.channels[0][29000],.5);
  }
  const stereo=makeTrack('Stereo',[fill(5,.25),fill(5,-.25)]);
  assert.throws(()=>specialPaste(original,0,0,stereo,{mode:'mix'}),/conversion/);
  assert.equal(specialPaste(original,0,0,stereo,{mode:'mix',convert:true}).channels[0][0],.5);
});
test('Mix Paste applies each envelope once, including zeroes, joins and an extended end',()=>{
  const bed=makeTrack('Voice',[fill(100,.2)]),incoming=makeTrack('Room',[fill(50,.3)]);
  bed.clips[0].curve=[[0,.25],[.19,.1],[.24,0],[.7,.75],[1,1]];
  incoming.clips[0].curve=[[0,.4],[.5,1],[1,.25]];
  for(const at of [0,1,19,24,50,60,99,100]){
    const t=unpack(pack([specialPaste(bed,0,at,incoming,{mode:'mix',bedDB:-6,sourceDB:-3})]))[0];
    const c=t.clips[0];
    assert.ok(validCurve(c.curve));
    for(let i=0;i<c.frames;i++){
      const original=i<100?.2*valueAt(bed.clips[0].curve,i/100):0;
      const expected=i>=at&&i<at+50?
        original*10**(-6/20)+.3*10**(-3/20)*valueAt(incoming.clips[0].curve,(i-at)/50):original;
      assert.ok(Math.abs(t.channels[0][i]*valueAt(c.curve,i/c.frames)-expected)<1e-6,at+' sample '+i);
    }
  }
});
test('key capture rejects shortcuts owned by other commands and leaves text fields alone',()=>{
  assert.equal(commandKey({key:'x',ctrlKey:true,altKey:true}),'Mod+Alt+X');
  assert.equal(bindingConflict('split-cut','S'),'split');
  assert.equal(bindingConflict('split-cut','Q',{paste:'Q'}),'paste');
  assert.equal(textFocus({isContentEditable:true}),true);
});


test('regular Waveform Paste shifts following clips by the net change, and checks time locks',()=>{
  const t=makeTrack('Read',[fill(220,.2)]);
  t.clips=[{at:140,start:100,frames:120},{at:20,start:0,frames:100}];
  const cue=attachCue({title:'breath',t0:150/48000,t1:150/48000},t.clips[0]);
  t.clips[0]=cue.clip;
  for(const length of [3,30,70]){
    const region={start:40,end:70},input=makeTrack('Word',[fill(length,.5)]);
    const a=pasteSelection(t,1,region,input.channels,input.clips[0]);
    const [result]=unpack(pack([a]));
    const [right,left]=result.clips;
    assert.equal(right.at-(left.at+left.frames),20);
    assert.equal(right.start,100+length-30);
    assert.equal(left.frames,100+length-30);
    const m=followCues([result],spliceCues([cue.marker],t,a,1,region,'splice'))[0];
    assert.equal(Math.round(m.t0*48000),150+length-30);
    assert.ok(m.anchor);
  }
  t.clips[0].locked=true;
  assert.throws(()=>pasteSelection(t,1,{start:10,end:10},[fill(30,.1)],{}),/locked/);
  assert.equal(t.clips[0].at,140);
});
test('continuous Mix and Overwrite cover gaps, independent envelopes and shared source samples',()=>{
  const t=makeTrack('Read',[fill(130,.25)]),word=makeTrack('Room',[fill(100,.75)]);
  word.clips[0].curve=[[0,.1],[.4,1],[1,0]];
  // Deliberately out of timeline order. Third clip repeats shared samples.
  t.clips=[{at:80,start:50,frames:80,curve:[[0,.9],[1,.1]]},
    {at:10,start:0,frames:50,curve:[[0,.3],[1,.6]]},{at:200,start:50,frames:60}];
  const cue=attachCue({title:'Breath',t0:92/48000,t1:93/48000},t.clips[0]);
  t.clips[0]=cue.clip;
  for(const mode of ['mix','overwrite']){
    const edited=specialPaste(t,1,35,word,{mode,bedDB:-6,sourceDB:-3});
    const restored=unpack(pack([edited]))[0];
    const range={start:35,end:50,...(mode==='overwrite'?{overwriteEnd:145}:{})};
    const m=followCues([restored],spliceCues([cue.marker],t,edited,1,range,mode==='mix'?'mix':'splice'))[0];
    assert.equal(!!m.anchor,mode==='mix');
    assert.equal(m.t0,cue.marker.t0);
    for(let frame=0;frame<275;frame++){
      const read=track=>track.clips.reduce((x,c)=>{
        const i=frame-c.at;
        return i<0||i>=c.frames?x:x+track.channels[0][c.start+i]*valueAt(c.curve,i/c.frames);
      },0);
      const original=read(t),incoming=.75*10**(-3/20)*valueAt(word.clips[0].curve,(frame-45)/100);
      const expected=frame<45||frame>=145?original:incoming+(mode==='mix'?original*10**(-6/20):0);
      assert.ok(Math.abs(read(restored)-expected)<1e-6,mode+' at '+frame+' was '+read(restored)+' expected '+expected);
    }
  }
  t.clips[0].locked=true;
  assert.throws(()=>specialPaste(t,1,35,word,{mode:'mix'}),/Unlock/);
  assert.deepEqual(t.channels[0],fill(130,.25));
});
