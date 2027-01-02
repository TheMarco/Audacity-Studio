import test from 'node:test';
import assert from 'node:assert/strict';
import {respond,trackState} from '../ui/mcp.js';
import {makeTrack,RATE} from '../ui/session.js';
import {installPrint} from '../ui/freeze-state.js';

test('MCP replies describe frozen tracks without serializing audio buffers',async()=>{
  const pcm=new Float32Array(RATE).fill(.375);
  const t=makeTrack('Voice',[pcm],RATE);
  const frozen=installPrint({...t,alternate:[pcm]},{at:RATE,channels:[pcm]});
  const request={jsonrpc:'2.0',id:1,method:'tools/call',params:{name:'studio_state'}};
  const {result}=await respond(JSON.stringify(request),()=>({tracks:[t,frozen].map(trackState)}));
  assert.ok(JSON.stringify(result).length<2048);
  assert.deepEqual(JSON.parse(result.content[0].text),result.structuredContent);
  const [a,b]=result.structuredContent.tracks;
  assert.equal(a.frozen,false);
  assert.equal(b.frozen,true);
  assert.equal(b.track,2);
  assert.equal(b.channels,1);
  assert.deepEqual(b.clips,[{clip:1,at:1,sourceOffset:0,length:1}]);
});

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

test('suite receives the Hub catalog from the native host and accepts bounded plan arrays',async()=>{
  const catalog=[{name:'hub_prepare_plan',inputSchema:{properties:{
    requestId:{type:'string'},items:{type:'array',minItems:2,maxItems:8}
  },required:['requestId','items']}}];
  const call=(args,specs)=>respond(JSON.stringify({jsonrpc:'2.0',id:1,method:'tools/call',
    params:{name:'hub_prepare_plan',arguments:args}}),async()=>({planId:'test'}),true,specs);
  const good={requestId:'test',items:[{},{}]};
  assert.equal((await call(good,[])).error.code,-32602);
  assert.equal((await call(good,catalog)).result.structuredContent.planId,'test');
  for(const items of [{},[],[{}],Array(9).fill({})])
    assert.equal((await call({...good,items},catalog)).result.isError,true);
  assert.equal((await call({...good,context:'foreign'},catalog)).result.isError,true);
});
