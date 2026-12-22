import test from 'node:test';
import assert from 'node:assert/strict';
import {respond} from '../ui/mcp.js';

test('MCP advertises tools, ignores notifications and responds to the negotiated protocol',async()=>{
  const call=(method,params={})=>respond(JSON.stringify({jsonrpc:'2.0',id:0,method,params}));
  const init=await call('initialize',{protocolVersion:'2025-03-26'});
  assert.equal(init.id,0);
  assert.equal(init.result.protocolVersion,'2025-03-26');
  assert.equal(await respond('{"jsonrpc":"2.0","method":"notifications/initialized"}'),undefined);
  const names=(await call('tools/list')).result.tools.map(t=>t.name);
  assert.ok(names.includes('studio_redo')&&!names.includes('studio_spectral'));
  const native=await respond(JSON.stringify({jsonrpc:'2.0',id:1,method:'tools/list'}),null,true);
  assert.ok(native.result.tools.some(t=>t.name==='studio_spectral'));
  assert.equal((await respond('bad input')).error.code,-32700);
});

test('mix and edit requests validate before reaching the shared editor',async()=>{
  let edits=0;
  const call=(name,args)=>respond(JSON.stringify({jsonrpc:'2.0',id:1,method:'tools/call',
    params:{name,arguments:args}}),async(tool,params)=>{edits++;return {tool,...params}});
  for(const args of [{track:1},{track:0,gain:6},{track:1,mute:'no'},{track:1,pan:4},{track:1,clips:[]}]){
    assert.ok((await call('studio_mix',args)).result.isError);
  }
  assert.ok((await call('studio_transport',{action:'seek'})).result.isError);
  assert.ok((await call('studio_split',{track:1,clip:-1,seconds:1})).result.isError);
  assert.equal(edits,0);
  const reply=await call('studio_mix',{track:2,solo:true,gain:-3});
  assert.deepEqual(reply.result.structuredContent,{tool:'studio_mix',track:2,solo:true,gain:-3});
  assert.equal(edits,1);
});
