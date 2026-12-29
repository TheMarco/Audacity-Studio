import test from 'node:test';
import assert from 'node:assert/strict';
import {makeTrack, RATE, pack, unpack} from '../ui/session.js';
import {repairSounds,scanSounds} from '../ui/repair-review.js';

const event=(index,first,channel=0)=>({index,first,end:first+1,channel,kind:'click',confidence:1});
const quiet=()=>{};
const simulated=async(request,[bytes])=>{
  const samples=new Float32Array(bytes);
  for(const e of request.edits)samples[e.channel*request.frames+e.first]=0;
  return {files:[bytes],state:{changed:request.edits.length}};
};

test('repair groups never alter rejected or shared audio and reuse unedited channels',async()=>{
  const t=makeTrack('Host',[new Float32Array(2*RATE).fill(.2),new Float32Array(2*RATE).fill(.4)]);
  t.clips=[0,RATE].map(start=>({at:start,start,frames:RATE}));
  const rows=[event(0,1500),event(1,20000)];
  const progress=[];
  const repaired=await repairSounds(t,rows,1,x=>progress.push(x),simulated);
  assert.deepEqual(progress,[.5,1]);
  assert.equal(repaired.channels[1],t.channels[1]);
  assert.equal(repaired.channels[0][1500],0);
  assert.equal(repaired.channels[0][RATE+20000],0);
  assert.equal(t.channels[0][1500],Math.fround(.2));
  // A loop shares sample positions. Repair only the second repetition.
  t.clips[1].start=0;
  const edited=await repairSounds(t,rows.slice(1),1,quiet,simulated);
  const [loop]=unpack(pack([edited]));
  assert.equal(loop.channels[0][loop.clips[0].start+20000],Math.fround(.2));
  assert.equal(loop.channels[0][loop.clips[1].start+20000],0);
  assert.equal(loop.channels[1][loop.clips[1].start+20000],Math.fround(.4));
});

test('ignored sounds reach only overlapping repair buffers on the correct clip, failure keeps original',async()=>{
  const t=makeTrack('Scene',[new Float32Array(RATE).fill(.7)]);
  const rows=[event(0,12000),event(0,32000)];
  const ignored=[event(0,12015),event(1,12020)];
  let blocks=0;
  await assert.rejects(repairSounds(t,rows,1,quiet,(req,parts)=>{
    blocks++;
    if(blocks===1){
      assert.deepEqual(req.preserve,[{first:1215,end:1216,channel:0}]);
      return simulated(req,parts);
    }
    assert.deepEqual(req.preserve,[]);
    throw Error('Worker interrupted');
  },ignored),/interrupted/);
  assert.equal(blocks,2);
  assert.equal(t.channels[0][12000],Math.fround(.7));
});

test('padded review windows own each hit once at a 30 second boundary',async()=>{
  const t=makeTrack('Scene',[new Float32Array(32*RATE)]);
  let block=0;
  const {list}=await scanSounds(t,t.clips[0],null,.5,quiet,async req=>{
    const position=(block++===0?30:2)*RATE;
    assert.equal(req.action,'scan');
    return {state:{events:[event(0,position-1),event(0,position)]},files:[]};
  });
  assert.deepEqual(list.map(e=>e.at),[30*RATE-1,30*RATE]);
});
