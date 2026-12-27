// The Suno MCP returns song IDs before downloads or stems exist. Keep one
// idempotency key and group per split, including across provider dialog closes.
const groups=new Map();
export function clearSplits(){groups.clear()}
export function payload(result){
  let body=result.structuredContent;
  if(!body||!Object.keys(body).length)for(const {text} of result.content||[]){
    if(!text)continue;
    try{body=JSON.parse(text);break}catch{}
  }
  body??=result;
  if(result.isError||body.error)throw Error(body.message||body.error||result.content?.[0]?.text||'Suno could not complete that request');
  return body;
}
export function songs(result){
  const data=payload(result);
  const versions=data.clips??data.items??data.songs;
  const items=versions?.length?versions:Array.isArray(data.clip_ids)?data.clip_ids.map(id=>({id})):[data];
  return Array.isArray(items)?items.map(c=>({...c,id:c.id??c.clip_id}))
    .filter(c=>typeof c.id==='string'&&/^[a-zA-Z0-9_-]{1,255}$/.test(c.id)):[];
}
export function takes(data){
  const seen=new Set(), grouped=new Map();
  for(const stem of data.stems||[]){
    const id=stem.audio_id;
    if(!id||seen.has(id)||!['complete','completed','ready','success'].includes(stem.status||'complete'))continue;
    seen.add(id);
    const key=String(stem.take??1);
    const list=grouped.get(key)??[];
    list.push({id,name:stem.stem_type||stem.stem||stem.type||stem.part||stem.name||stem.label||stem.instrument||'Part '+(list.length+1)});
    grouped.set(key,list);
  }
  return grouped;
}
const delay=ms=>new Promise(resolve=>setTimeout(resolve,ms));
export async function splitSong({id,mode,call,progress,active,wait=delay}){
  const key=id+'/'+mode;
  const job=groups.get(key)??{request:crypto.randomUUID()};
  groups.set(key,job);
  if(!job.group){
    const result=payload(await call('audio-stems-create',{id,mode,idempotency_key:job.request}));
    job.group=result.group_id||result.id;
    if(!job.group)throw Error('No separation ID returned. Retry to check this request.');
  }
  for(let i=0;i<60;i++){
    if(i)await wait(3000);
    if(!active())return;
    progress('Separating parts in Suno…');
    const r=payload(await call('audio-stems-retrieve',{id,group_id:job.group}));
    if(['queued','processing','pending'].includes(r.status))continue;
    const ready=takes(r);
    if(['complete','partial'].includes(r.status)&&ready.size)return ready;
    throw Error('Suno returned no usable stems. Check the song in your library.');
  }
  throw Error('Still processing. Choose the same split again to resume.');
}
export async function prepareTake(stems,call,approve,active,format='mp3',wait=ms=>new Promise(resolve=>setTimeout(resolve,ms))){
  let confirmed=false;
  const files=[];
  for(const stem of stems){
    if(!active())return;
    const args={id:stem.id,format};
    let d,consent=false;
    for(let attempt=0;attempt<6;attempt++){
      if(!active())return;
      d=payload(await call('audio-download',consent?{...args,confirm:true}:args));
      consent=false;
      if(d.requires_credit||d.status==='requires_credit'){
        if(confirmed||files.length)throw Error('Suno needs another credit confirmation. No further credits were approved.');
        if(!active()||!await approve(d))return;
        consent=confirmed=true;
      }else if(d.status==='processing'){
        await wait(1000);
      }else break;
    }
    if(!d.url?.startsWith('https://'))throw Error('Suno has not prepared '+stem.name+' yet. Try again later.');
    files.push({url:d.url,name:stem.name});
  }
  return files;
}
function button(parent,label,action){
  const btn=document.createElement('button');btn.type='button';btn.textContent=label;
  btn.onclick=action;parent.append(btn);return btn;
}
export function songActions(out,{result,tools,call,togglePreview,importAudio,approve}){
  const names=new Set(tools.map(t=>t.name));
  for(const [index,item] of songs(result).entries()){
    const box=document.createElement('div');box.className='song';
    const heading=document.createElement('strong');
    heading.textContent=(index+1)+' · '+(item.title||'Song');
    const message=document.createElement('p'), actions=document.createElement('div'), options=document.createElement('div');
    box.append(heading,actions,options,message);out.append(box);
    const active=()=>box.isConnected;
    const progress=text=>message.textContent=text;
    const run=(fn,listen=false)=>async()=>{
      if(box.inert)return;
      box.inert=true;progress('Contacting Suno…');
      try{
        if(item.failure||['failed','error'].includes(item.status))return progress(item.failure||'This take could not be generated.');
        if(!(listen&&item.status==='streaming')&&!['complete','completed','ready'].includes(item.status)&&names.has('audio-wait')){
          const updated=payload(await call('audio-wait',{id:item.id,until:'complete'}));
          if(updated.status!=='complete')return progress('Still finishing. Try again shortly.');
          item.status='complete';
        }
        if(active())await fn();
      }catch(e){progress(e.message||String(e))}
      finally{box.inert=false}
    };
    if(togglePreview){
      const listen=button(actions,'Listen',run(()=>{
        const url='https://api.suno.com/v0/audio/'+item.id+'/stream';
        progress('');
        // Release the action lock as soon as the player has the request.
        // Stop must also work while a long stream is still downloading.
        void togglePreview(url,phase=>{
          listen.textContent=phase==='idle'?'Listen':'Stop';
          if(phase==='loading'){
            progress('Loading audio…');
          }else if(['Playing','Loading audio…'].includes(message.textContent)){
            progress(phase==='playing'?'Playing':'');
          }
        }).catch(e=>progress(e.message||String(e)));
      },true));
    }
    if(!importAudio)continue;
    const format=document.createElement('select');
    format.setAttribute('aria-label','Download format');
    format.add(new Option('MP3','mp3'));format.add(new Option('WAV','wav'));
    if(names.has('audio-download'))actions.append(format);
    const add=parts=>run(async()=>{
      const files=await prepareTake(parts,call,d=>approve('Unlock download?',d.message||'Suno requires credits to unlock this download. Confirm once for this song.','Use credits'),active,format.value);
      if(!files||!active())return progress('Cancelled');
      await importAudio(files);
      progress('Imported '+files.length+' track'+(files.length===1?'':'s')+' at 00:00.');
    });
    if(names.has('audio-download'))button(actions,'Import song',add([{id:item.id,name:item.title||'Suno'}]));
    if(!['audio-stems-create','audio-stems-retrieve','audio-download'].every(n=>names.has(n)))continue;
    for(const [mode,label] of [['two','Vocals + music'],['twelve','12 stems']]){
      button(actions,label,run(async()=>{
        if(!groups.has(item.id+'/'+mode)&&!await approve('Separate '+label.toLowerCase()+'?', 'Suno may charge your account for stem separation. Download credits are confirmed separately.','Separate'))return progress('Cancelled');
        const groupsReady=await splitSong({id:item.id,mode,call,progress,active});
        if(!groupsReady||!active())return;
        options.replaceChildren();
        for(const [take,parts] of groupsReady){
          const b=button(options,'Import take '+take+' · '+parts.length+' tracks',add(parts));
          b.className='primary';b.title=parts.map(p=>p.name).join(', ');
        }
        progress('Choose a take to add its parts as aligned tracks.');
      }));
    }
  }
}
