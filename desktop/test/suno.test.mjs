import test from 'node:test';
import assert from 'node:assert/strict';
import {songs,takes,prepareTake,splitSong,clearSplits} from '../ui/suno.js';
import {rankTools,extractAudio} from '../ui/providers.js';
const active=()=>true;
test('artwork and song pages are distinct from audio and keep their clip IDs',()=>{
  const result={structuredContent:{clips:[{id:'song-1',title:'Demo',url:'https://suno.com/song/song-1'}]}};
  assert.equal(songs(result)[0].id,'song-1');
  assert.deepEqual(extractAudio(result),[]);
  assert.equal(songs({content:[{text:'{"clip_ids":["take-A","take-B"]}'}]}).length,2);
  assert.equal(songs({structuredContent:{},content:[{text:'{"clips":[],"clip_ids":["take-A"]}'}]})[0].id,'take-A');
  assert.equal(rankTools([{name:'account-upgrade',description:'Buy Suno credits to create a song'},{name:'audio-create'}])[0].name,'audio-create');
  assert.equal(extractAudio({content:[{type:'audio',mimeType:'audio/mpeg',data:'YQ=='}]})[0].url,'data:audio/mpeg;base64,YQ==');
});
test('a split resumes with the same group, keeping takes separate',async()=>{
  clearSplits();let created=0,polled=0;
  const call=async(name,args)=>{
    if(name==='audio-stems-create'){created++;assert.ok(args.idempotency_key);return {id:'group'}}
    assert.equal(args.group_id,'group');
    if(!polled++)return {status:'pending'};
    return {status:'partial',stems:[{take:1,audio_id:'a',stem:'Bass'},{take:2,audio_id:'b'},
      {audio_id:'bad',status:'failed'},{audio_id:'a'}]};
  };
  const run=()=>splitSong({id:'song',mode:'two',call,active,progress:()=>{},wait:async()=>{}});
  assert.deepEqual((await run()).get('1'),[{id:'a',name:'Bass'}]);
  assert.equal((await run()).get('2').length,1);assert.equal(created,1);
  assert.equal(takes({stems:[]}).size,0);
});
test('download approval is explicit and only applies to one unlock',async()=>{
  const stems=[{id:'a'},{id:'b'}],requests=[];
  const call=async (name,args)=>{requests.push(args);return args.confirm?{url:'https://example.org/audio'}:{requires_credit:true}};
  assert.equal(await prepareTake(stems,call,async()=>false,active),undefined);
  assert.deepEqual(requests,[{id:'a',format:'mp3'}]);
  await assert.rejects(prepareTake(stems,call,async()=>true,active),/another credit/);
  assert.equal(requests.filter(r=>r.confirm).length,1);
});

test('WAV preparation waits for the file without repeating a credit confirmation',async()=>{
  const requests=[],steps=[{requires_credit:true},{status:'processing'},{url:'https://example.org/v.wav'}];
  const files=await prepareTake([{id:'v',name:'Vocals'}],async(_,args)=>{
    requests.push(args);return steps.shift();
  },async()=>true,active,'wav',async()=>{});
  assert.deepEqual(requests.map(a=>[a.format,!!a.confirm]),[['wav',false],['wav',true],['wav',false]]);
  assert.deepEqual(files,[{name:'Vocals',url:'https://example.org/v.wav'}]);
});
