import assert from 'node:assert/strict';
import test from 'node:test';
import {saveParts} from '../ui/document.js';

test('stream commits only the bytes in a subarray and bounds each write',async()=>{
  const first=new Uint8Array(5*1024*1024+2).fill(7);
  first[0]=first.at(-1)+1;first[first.length-1]=9;
  const parts=[first.subarray(1,-1)],messages=[];
  const invoke=async(name,args)=>{
    messages.push(name);
    if(name==='document_begin')return true;
    if(name==='document_end')assert.equal(args.commit,true);
    if(name==='document_write'){
      assert.ok(args.buffer.byteLength<=2**21);
      assert.equal(args[0],7);assert.equal(args.at(-1),7);
    }
  };
  assert.equal(await saveParts('asdp',parts,first.length-2,undefined,invoke),true);
  assert.deepEqual(messages,['document_begin','document_write','document_write','document_write','document_end']);
});
test('cancel skips rendering, and disk or render errors abort an open export',async()=>{
  let started=false;
  async function* parts(){started=true;yield Uint8Array.of(1);throw Error('bad render')}
  assert.equal(await saveParts('zip',parts(),null,undefined,async()=>false),false);
  assert.equal(started,false);
  for(const fail of [true,false]){
    let ended;
    await assert.rejects(saveParts('zip',parts(),null,undefined,async(name,args)=>{
      if(name==='document_write'&&fail)throw Error('disk full');
      if(name==='document_end')ended=args.commit;
      return true;
    }),fail?/disk full/:/bad render/);
    assert.equal(ended,false);
  }
});
