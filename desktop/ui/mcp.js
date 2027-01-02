// The native host only connects stdin/stdout when the user launches with --mcp.
// Messages run one at a time in the same editor and undo history as manual edits.
import {RATE} from './session.js';

// Every command returns this snapshot as both text and structured content.
// Keep the original, alternate takes and frozen sample buffers out of both.
export function trackState({channels,alternate,printed,clips,...t},i){
  return {...t,track:i+1,channels:channels.length,frozen:!!printed,
    clips:clips.map((c,j)=>({clip:j+1,at:c.at/RATE,sourceOffset:c.start/RATE,length:c.frames/RATE,
      ...(c.curve?{gainEnvelope:c.curve}:{})}))};
}

const number=(minimum,maximum)=>({type:'number',minimum,maximum});
const track={type:'integer',minimum:1,description:'One-based track number from studio_state'};
const fields={
  gain:number(-60,12),pan:number(-1,1),low:number(-12,12),high:number(-12,12),
  mute:{type:'boolean'},solo:{type:'boolean'}
};
function tool(name,description,properties={},required=[]){
  return {name,description,inputSchema:{type:'object',properties,required,additionalProperties:false}};
}
const target={track,clip:{type:'integer',minimum:1}};
const tools=[
  tool('studio_mix_peak','Measure sample peak and clipping risk in the audible stereo mix after master effects. Does not write files.',{rate:{type:'integer',enum:[44100,48000,88200,96000]}}),
  tool('studio_state','Read the visible project, tracks, clips in seconds, levels, playhead and recording state (idle, waiting, recording or stopping).'),
  tool('studio_demo','Open the built-in four-track demo in an empty session.'),
  tool('studio_mix','Change one track. Gain and EQ use dB. Pan ranges from -1 left to 1 right.',{track,...fields},['track']),
  tool('studio_transport','Control the transport or seek to a position in seconds.',{
    action:{type:'string',enum:['play','pause','stop','seek']},seconds:number(0,86400)
  },['action']),
  tool('studio_split','Split a clip at an absolute time in seconds, retaining both halves.',{
    track,clip:{type:'integer',minimum:1},seconds:number(0,86400)
  },['track','clip','seconds']),
  tool('studio_delete','Delete one clip with undo. Deleting the last clip leaves an empty track.',target,['track','clip']),
  tool('studio_marker','Add a named point or region in seconds.',{title:{type:'string',maxLength:4096},start:number(0,86400),end:number(0,86400)},['start','title']),
  tool('studio_gain_point','Set one volume point in clip-relative seconds, with linear level from silent (0) to unity (1).',{...target,seconds:number(0,86400),level:number(0,1)},['track','clip','seconds','level']),
  tool('studio_fades','Set non-destructive linear fades in seconds. Zero for both removes the clip envelope.',{...target,fadeIn:number(0,86400),fadeOut:number(0,86400)},['track','clip','fadeIn','fadeOut']),
  tool('studio_move','Move a clip to an absolute position in seconds.',{...target,seconds:number(0,86400)},['track','clip','seconds']),
  tool('studio_trim','Trim seconds from one or both ends of a clip.',{...target,left:number(0,86400),right:number(0,86400)},['track','clip']),
  tool('studio_duplicate','Copy a clip to an absolute position in seconds.',{...target,seconds:number(0,86400)},['track','clip','seconds']),
  tool('studio_rename','Rename one track.',{track,name:{type:'string',minLength:1,maxLength:512}},['track','name']),
  tool('studio_split_all','Split all clips crossing an absolute time in seconds, in one undo step.',{seconds:number(0,86400)},['seconds']),
  tool('studio_crossfade','Apply an equal-power fade to the overlap with one adjacent clip on this track.',target,['track','clip']),
  tool('studio_slip','Set the source offset of a trimmed clip in seconds, keeping its location and length.',{...target,seconds:number(0,86400)},['track','clip','seconds']),
  tool('studio_grid','Set the musical ruler. Supply BPM, beats, beat unit and division.',{
    bpm:number(20,400),beats:{type:'integer',minimum:1,maximum:16},unit:{type:'integer',enum:[1,2,4,8,16,32]},
    division:{type:'string',enum:['bar','1/1','1/2','1/4','1/8','1/16','1/32']},triplet:{type:'boolean'}
  },['bpm','beats','unit','division']),
  tool('studio_rack','Add, edit, bypass or remove a realtime filter. Omit track for master. Slot numbers start at 1. Choose a type when adding.',{
    track,action:{type:'string',enum:['add','edit','remove']},slot:{type:'integer',minimum:1,maximum:16},
    type:{type:'string',enum:['peak','highpass','lowpass','notch','gain']},hz:number(10,22000),q:number(.1,30),db:number(-36,18),bypass:{type:'boolean'}
  },['action']),
  tool('studio_redo','Redo the last undone edit.'),
  tool('studio_undo','Undo the last edit in this window, including manual edits.')
];

const nativeTools=[
  tool('studio_source_fx','Add a length-preserving processor on the entire source, compare with the original, restore it, or commit the audible version. Use enable to undo bypass. All actions support undo.',{
    track,action:{type:'string',enum:['add','bypass','enable','restore','commit']},id:{type:'string'},params:{type:'object'}
  },['track','action']),
  tool('studio_stretch','Set clip duration in seconds while preserving pitch. Leaves other clips in place.',{...target,seconds:number(.001,86400)},['track','clip','seconds']),
  tool('studio_effects','List available clip processors, including VST3 and Nyquist.'),
  tool('studio_parameters','Read controls for an effect by its exact ID.',{id:{type:'string'}},['id']),
  tool('studio_process','Apply one processor to the selected clip with undo.',{...target,id:{type:'string'},params:{type:'object'}},['track','clip','id']),
  tool('studio_loudness','Measure a clip before mixer settings using the Audacity engine.',target,['track','clip']),
  tool('studio_spectral','Edit a frequency band over a clip-relative time range. Omit gain for spectral delete, or provide Band EQ in dB.',
    {...target,start:number(0,86400),end:number(0,86400),low:number(0,24000),high:number(0,24000),gain:number(-24,24)},['track','clip','start','end','low','high'])
];
function validate(tool,args){
  const {properties,required}=tool.inputSchema;
  if(!args||typeof args!=='object'||Array.isArray(args))throw Error('Expected an argument object');
  for(const k of required)if(!Object.hasOwn(args,k))throw Error('Missing '+k);
  for(const [key,v] of Object.entries(args)){
    const spec=properties[key];
    if(!Object.hasOwn(properties,key)||
      (spec.type==='integer'?!Number.isSafeInteger(v):spec.type==='array'?!Array.isArray(v):typeof v!==spec.type)||
      (Array.isArray(v)&&(v.length<spec.minItems||v.length>spec.maxItems))||
      (typeof v==='number'&&(!Number.isFinite(v)||v<spec.minimum||v>spec.maximum))||
      (typeof v==='string'&&(!v.trim()||v.length>(spec.maxLength??4096)))||
      (spec.type==='object'&&(!v||Array.isArray(v)))||
      (spec.enum&&!spec.enum.includes(v)))throw Error('Invalid '+key);
  }
  if(tool.name==='studio_source_fx'&&args.action==='add'&&!args.id)throw Error('Missing effect ID');
  if(tool.name==='studio_mix'&&Object.keys(args).length===1)throw Error('Choose at least one mix control');
  if(tool.name==='studio_transport'&&args.action==='seek'&&args.seconds===undefined)throw Error('Missing seconds');
}

export async function respond(line,editor,native=false,hubTools=[]){
  const offered=[...tools,...(native?nativeTools:[]),...hubTools];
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
        capabilities:{tools:{}},serverInfo:{name:'audacity-studio-desktop',version:'0.6.0'}});
    }
    case 'ping':return ok({});
    case 'tools/list':return ok({tools:offered});
    case 'tools/call':{
      const spec=offered.find(t=>t.name===msg.params?.name);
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

export async function serve(invoke,editor,onConnection,native=false){
  if(!await invoke('mcp_enabled'))return;
  const hubTools=await invoke('hub_agent_catalog');
  onConnection(true);
  try{
    while(true){
      const line=await invoke('next_request');
      if(line===null)return;
      const result=await respond(line,editor,native,hubTools);
      if(result)await invoke('send_reply',{line:JSON.stringify(result)});
    }
  }finally{onConnection(false)}
}
