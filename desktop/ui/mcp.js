// The native host only connects stdin/stdout when the user launches with --mcp.
// Messages run one at a time in the same editor and undo history as manual edits.
const number=(minimum,maximum)=>({type:'number',minimum,maximum});
const track={type:'integer',minimum:1,description:'One-based track number from studio_state'};
const fields={
  gain:number(-60,12),pan:number(-1,1),low:number(-12,12),high:number(-12,12),
  mute:{type:'boolean'},solo:{type:'boolean'}
};
function tool(name,description,properties={},required=[]){
  return {name,description,inputSchema:{type:'object',properties,required,additionalProperties:false}};
}
const tools=[
  tool('studio_state','Read the visible project, track list, clips in seconds, levels and playhead.'),
  tool('studio_demo','Open the built-in four-track demo in an empty session.'),
  tool('studio_mix','Change one track. Gain and EQ use dB. Pan ranges from -1 left to 1 right.',{track,...fields},['track']),
  tool('studio_transport','Control the transport or seek to a position in seconds.',{
    action:{type:'string',enum:['play','pause','stop','seek']},seconds:number(0,86400)
  },['action']),
  tool('studio_split','Split a clip at an absolute time in seconds, retaining both halves.',{
    track,clip:{type:'integer',minimum:1},seconds:number(0,86400)
  },['track','clip','seconds']),
  tool('studio_undo','Undo the last edit in this window, including manual edits.')
];

function validate(tool,args){
  const {properties,required}=tool.inputSchema;
  if(!args||typeof args!=='object'||Array.isArray(args))throw Error('Expected an argument object');
  for(const k of required)if(!Object.hasOwn(args,k))throw Error('Missing '+k);
  for(const [key,v] of Object.entries(args)){
    const spec=properties[key];
    if(!Object.hasOwn(properties,key)||
      (spec.type==='integer'?!Number.isSafeInteger(v):typeof v!==spec.type)||
      (typeof v==='number'&&(!Number.isFinite(v)||v<spec.minimum||v>spec.maximum))||
      (spec.enum&&!spec.enum.includes(v)))throw Error('Invalid '+key);
  }
  if(tool.name==='studio_mix'&&Object.keys(args).length===1)throw Error('Choose at least one mix control');
  if(tool.name==='studio_transport'&&args.action==='seek'&&args.seconds===undefined)throw Error('Missing seconds');
}

export async function respond(line,editor){
  let msg;
  const error=(code,message)=>({jsonrpc:'2.0',id:msg?.id??null,error:{code,message}});
  try{msg=JSON.parse(line)}catch{return error(-32700,'Parse error')}
  if(msg?.jsonrpc!=='2.0'||typeof msg.method!=='string')return error(-32600,'Invalid Request');
  if(!Object.hasOwn(msg,'id'))return;
  const ok=result=>({jsonrpc:'2.0',id:msg.id,result});
  switch(msg.method){
    case 'initialize':{
      const protocol=msg.params?.protocolVersion;
      return ok({protocolVersion:['2025-03-26','2025-06-18','2025-11-25'].includes(protocol)?protocol:'2025-06-18',
        capabilities:{tools:{}},serverInfo:{name:'audacity-studio-preview',version:'0.1.0'}});
    }
    case 'ping':return ok({});
    case 'tools/list':return ok({tools});
    case 'tools/call':{
      const spec=tools.find(t=>t.name===msg.params?.name);
      if(!spec)return error(-32602,'Unknown Studio tool');
      const args=msg.params.arguments??{};
      try{
        validate(spec,args);
        const state=await editor(spec.name,args);
        return ok({content:[{type:'text',text:JSON.stringify(state)}],structuredContent:state});
      }catch(err){return ok({isError:true,content:[{type:'text',text:err.message}]})}
    }
    default:return error(-32601,'Method not found');
  }
}

export async function serve(invoke,editor,onConnection){
  if(!await invoke('mcp_enabled'))return;
  onConnection(true);
  try{
    while(true){
      const line=await invoke('next_request');
      if(line===null)return;
      const result=await respond(line,editor);
      if(result)await invoke('send_reply',{line:JSON.stringify(result)});
    }
  }finally{onConnection(false)}
}
