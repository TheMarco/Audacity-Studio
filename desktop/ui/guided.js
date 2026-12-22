// Shortcuts use the active server's tool schemas. Pickers only perform a
// specific, user-requested lookup. Generation always uses the main Run button.
function body(result){
  if(result.isError)throw Error(result.content?.[0]?.text||'Lookup failed');
  if(result.structuredContent)return result.structuredContent;
  for(const item of result.content||[]){
    try{return JSON.parse(item.text)}catch{}
  }
  return result;
}
export function voices(result){
  const data=body(result);
  const rows=Array.isArray(data)?data:data.voices??data.items??[];
  if(!Array.isArray(rows))return [];
  return rows.flatMap(v=>{
    const id=v?.voice_id??v?.voiceId??v?.id;
    return typeof id==='string'&&id?[{id,label:v.name||v.display_name||id}]:[];
  });
}
export function recommended(result,type){
  const rows=body(result).node_types;
  return Array.isArray(rows)?rows.find(row=>row?.type===type)?.default_model_id:null;
}
export const creativeLabels={
  creative_generate_speech:'Create voiceover',creative_generate_in_flow:'Music and sound effects',
  creative_list_voices:'List voices',creative_transcribe_audio:'Transcribe audio',
  creative_get_flow_run_status:'Check progress','audio-create':'Create a song'
};

export function guide({id,tool,tools,form,fields,get,set,call,context={}}){
  const input=key=>fields.get(key)?.querySelector('input,textarea,select');
  const update=(key,value)=>{
    const el=input(key);
    if(!el?.isConnected)return;
    if(el.type==='checkbox')el.checked=value===true;
    else el.value=value??'';
    set(key,value);
  };
  const choices=(options,current,label)=>{
    const select=document.createElement('select');
    select.setAttribute('aria-label',label);
    for(const [k,v] of options)select.add(new Option(v,k));
    select.value=current;
    return select;
  };
  if(id==='suno'&&tool.name==='audio-create'&&fields.has('description')){
    const options=[['song','Describe a song']];
    if(fields.has('lyrics'))options.push(['lyrics','Use my lyrics']);
    if(fields.has('instrumental'))options.push(['instrumental','Instrumental']);
    if(options.length<2)return;
    const mode=choices(options,get('lyrics')?'lyrics':get('instrumental')?'instrumental':'song','Creation mode');
    const drafts=new Map();
    const sync=()=>{
      for(const key of ['description','lyrics','style','instrumental']){
        const field=fields.get(key);
        if(!field)continue;
        const show=key==='description'?mode.value!=='lyrics':key!=='instrumental'&&mode.value==='lyrics';
        if(!show&&get(key)!==undefined)drafts.set(key,get(key));
        field.hidden=!show;
        if(key==='instrumental')update(key,mode.value==='instrumental'?true:undefined);
        else update(key,show?get(key)??drafts.get(key):undefined);
      }
    };
    form.prepend(mode);
    mode.onchange=sync;sync();
  }
  if(id==='scenario'||id==='fal')modelBrowser({id,tools,fields,get,call,choices,update,context});
  if(id!=='elevenlabs')return;
  function lookup(key,toolName,label,consume){
    if(!input(key)||!tools.some(t=>t.name===toolName))return;
    const button=document.createElement('button'),status=document.createElement('span');
    button.type='button';button.textContent=label;button.className='pv-lookup';
    fields.get(key).after(button,status);
    button.onclick=async()=>{
      button.disabled=true;status.textContent='Loading…';
      try{
        const result=await call(id,toolName,{});
        if(!button.isConnected)return;
        status.replaceChildren();consume(result,status);
      }catch(e){status.textContent=e?.message||String(e)}
      finally{button.disabled=false}
    };
  }
  lookup('voice_id','creative_list_voices','Choose voice…',(result,status)=>{
    const list=voices(result);
    if(!list.length)throw Error('This workspace returned no voices.');
    const select=choices([['','Choose voice'],...list.map(v=>[v.id,v.label])],get('voice_id')||'','Workspace voice');
    select.onchange=()=>update('voice_id',select.value||undefined);
    status.append(select);
  });
  lookup('model_id','creative_get_flow_node_types','Use recommended model',(result)=>{
    const type=({creative_generate_speech:'tts',creative_transcribe_audio:'speech-to-text',
      creative_generate_in_flow:get('node_type')})[tool.name];
    if(!type)throw Error('Choose a node type first.');
    const model=recommended(result,type);
    if(typeof model!=='string'||!model)throw Error('No recommended model for this task.');
    update('model_id',model);
  });
}

// Keep the canonical identifier for the service while displaying its name.
export function catalogRows(result,key){
  const data=body(result);
  const rows=Array.isArray(data)?data:data?.[key]??data?.items??data?.results??data?.data;
  if(!Array.isArray(rows))return [];
  const seen=new Set();
  return rows.flatMap(row=>{
    const id=row?.endpoint_id??row?.endpointId??row?.model_id??row?.modelId??row?.id??row?.slug;
    if(typeof id!=='string'||!id||seen.has(id))return [];
    seen.add(id);
    return [[id,String(row.display_name??row.title??row.name??row.metadata?.display_name??id)]];
  });
}
function modelBrowser({id,tools,fields,get,call,choices,update,context}){
  const find=(...names)=>tools.find(t=>names.includes(t.name));
  const keys=['team_id','project_id'];
  const model=['model_id','modelId','model','endpoint_id','endpointId'].find(k=>fields.has(k));
  const invalidate=()=>{
    if(model)update(model,undefined);
    update('workflow_id',undefined);
  };
  const pick=(key,tool,label,collection,extra={},changed=()=>{})=>{
    const field=fields.get(key);
    if(!field||!tool)return;
    const button=document.createElement('button'),panel=document.createElement('div');
    button.type='button';button.className='pv-lookup';button.textContent=label;
    field.after(button,panel);
    const props=tool.inputSchema?.properties??{};
    const queryKey=['query','search','q'].find(k=>props[k]);
    let search;
    if(queryKey){
      search=document.createElement('input');search.type='search';search.placeholder='Filter by name or task';
      search.setAttribute('aria-label',label+' search');search.className='pv-search';
      button.before(search);
    }
    const getArgs=()=>{
      const args={...extra};
      for(const k of keys)if(get(k)&&props[k])args[k]=get(k);
      if(queryKey&&search.value.trim())args[queryKey]=search.value.trim();
      return args;
    };
    button.onclick=async()=>{
      const args=getArgs();
      const missing=tool.inputSchema?.required?.find(k=>args[k]===undefined);
      if(missing){panel.textContent='Choose '+missing.replaceAll('_',' ')+' first.';return}
      panel.textContent='Loading…';button.disabled=true;
      try{
        const rows=catalogRows(await call(id,tool.name,args),collection);
        if(!button.isConnected)return;
        if(JSON.stringify(args)!==JSON.stringify(getArgs())){panel.replaceChildren();return}
        if(!rows.length)throw Error('No available '+collection+' for this request.');
        const select=choices([['','Choose from '+collection],...rows],get(key)||'',label+' results');
        select.onchange=()=>{
          if(keys.some(k=>k!==key&&Object.hasOwn(props,k)&&args[k]!==get(k))){
            panel.textContent='The project changed. Load the list again.';return;
          }
          update(key,select.value||undefined);changed(select.value);
        };
        panel.replaceChildren(select);
      }catch(e){panel.textContent=e?.message||String(e)}
      finally{button.disabled=false}
    };
  };
  if(id==='scenario'){
    for(const k of keys){
      const input=fields.get(k)?.querySelector('input,textarea,select');
      if(!input)continue;
      if(get(k)===undefined&&context[k])update(k,context[k]);
      input.addEventListener('input',()=>{
        context[k]=input.value;
        if(k==='team_id'){delete context.project_id;update('project_id',undefined)}
        invalidate();
      });
    }
    pick('team_id',find('teams_list'),'Choose team','teams',{},v=>{
      context.team_id=v;delete context.project_id;update('project_id',undefined);invalidate();
    });
    pick('project_id',find('projects_list'),'Choose project','projects',{},v=>{context.project_id=v;invalidate()});
    pick('workflow_id',find('workflows_list','workflow_list'),'Find a workflow','workflows');
  }
  const list=find('models_list','model_list','list_models','search_models','models_search','search_fal_models');
  if(list?.inputSchema?.properties?.public){
    pick(model,list,'Public models','models',{public:true});
    pick(model,list,'Project models','models',{public:false});
  }else pick(model,list,'Find a model','models');
}
