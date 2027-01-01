import {catalog as toolCatalog,groupFor,readItem} from './library.js';
import {openProviders} from './providers.js';
import {clearSplits} from './suno.js';
import {audio} from './audio.js';
import {importedTracks,RATE} from './session.js';

const catalog=[
  ['suno','Suno','Create a song, audition takes and import stems'],
  ['elevenlabs','ElevenLabs','Generate voice, sound effects and music'],
  ['scenario','Scenario','Explore audio models and workflows'],
  ['fal','fal.ai','Generate or separate audio']
];
const sessions=new Map();
const invoke=(method,data)=>window.__TAURI__.core.invoke(method,data);
async function request(id,method,args={}){
  try{return await invoke('provider_request',{id,method,args})}
  catch(e){throw Error(String(e))}
}
async function chooser(){
  const d=document.createElement('dialog');d.id='service-chooser';
  d.innerHTML=`<form method="dialog"><div class="flex"><h2>AI Studio</h2><span class="spacer"></span><button aria-label="Close">✕</button></div>
  <p class="note">Sign in through your browser. Connections last until you disconnect or quit. Generation and downloads can cost credits.</p>
  <div class="flex"><button type="button" id="create-hub">Create in Neural Hub…</button>
  <button type="button" id="manage-hub">Manage Hub Connections…</button></div>
  <div id="service-list"></div>
  <details><summary>Custom MCP server</summary><input type="url" placeholder="https://example.com/mcp" aria-label="Server address"><div class="flex"><button type="button">Connect</button><button type="button">Public server</button></div></details>
  <output role="status"></output></form>`;
  document.body.append(d);
  const output=d.querySelector('output');
  let pending=false,selected;
  d.querySelector('#create-hub').onclick=()=>{if(!pending){selected='hub';d.close()}};
  d.querySelector('#manage-hub').onclick=async()=>{
    if(pending)return;
    pending=true;
    try{await invoke('hub_connections');d.close()}
    catch(e){output.textContent=String(e)}
    finally{pending=false}
  };
  async function connect(id,name,method='connect'){
    if(pending)return;
    pending=true;output.textContent=method==='connect'?'Complete sign-in in your browser…':'Loading tools…';
    try{
      if(!sessions.has(id)){
        const reply=await request(id,method);
        sessions.set(id,{id,name,tools:toolCatalog(reply),warnings:reply.warnings,recent:[],context:{}});
      }
      selected=id;
      if(d.open)d.close();
    }catch(e){output.textContent=e.message}
    finally{pending=false}
  }
  function paint(){
    const list=d.querySelector('#service-list');list.replaceChildren();
    const other=[...sessions.values()].filter(s=>!catalog.some(([id])=>id===s.id)).map(s=>[s.id,s.name,'Custom server']);
    for(const [id,name,desc] of [...catalog,...other]){
      const row=document.createElement('div');row.className='service';
      const entry=document.createElement('button');entry.type='button';
      const title=document.createElement('strong'),sub=document.createElement('small'),cta=document.createElement('span');
      title.textContent=name;sub.textContent=desc;
      cta.textContent=sessions.has(id)?'Open tools':'Sign in';
      entry.append(title,sub,cta);row.append(entry);
      entry.onclick=()=>connect(id,name);
      if(sessions.has(id)){
        const end=document.createElement('button');end.type='button';end.textContent='Disconnect';
        end.onclick=async()=>{if(pending)return;await request(id,'disconnect');sessions.delete(id);if(id==='suno')clearSplits();paint()};
        row.append(end);
      }
      list.append(row);
    }
  }
  paint();
  d.querySelectorAll('details button').forEach((btn,i)=>btn.onclick=()=>{
    const raw=d.querySelector('input').value.trim();
    try{
      const url=new URL(raw);
      if(url.protocol!=='https:')throw Error();
      connect(url.href,url.hostname,i?'public':'connect');
    }catch{output.textContent='Enter a full HTTPS address.'}
  });
  d.showModal();
  await new Promise(resolve=>d.addEventListener('close',resolve,{once:true}));
  d.remove();return selected;
}

export async function services({openAudio,append,approve,currentTarget}){
  const id=await chooser();
  if(!id)return;
  if(id==='hub'){
    const bytes=await invoke('hub_audio');
    const parts=await openAudio(bytes,'Neural Hub.wav');
    const tracks=importedTracks('Neural Hub',parts);
    if(!tracks.length||!currentTarget())throw Error('The project changed. The take was kept separately.');
    const clip=new Blob([bytes],{type:'audio/wav'}), url=URL.createObjectURL(clip);
    const dialog=document.createElement('dialog'), player=document.createElement('audio');
    player.src=url; player.controls=true;
    dialog.append(player);
    for(const label of ['Add as new track','Discard']){
      const button=document.createElement('button');button.textContent=label;
      button.onclick=()=>dialog.close(label);dialog.append(button);
    }
    document.body.append(dialog);
    try{
      dialog.showModal();
      await new Promise(resolve=>dialog.addEventListener('close',resolve,{once:true}));
      if(dialog.returnValue==='Add as new track'&&currentTarget())append(tracks);
    }finally{player.pause();dialog.remove();URL.revokeObjectURL(url)}
    return;
  }
  let source,epoch=0,closed=false;
  const get=async (url,preview=false)=>{
    if(url.startsWith('data:audio/')){
      const mime=url.slice(11,url.indexOf(';')),data=url.slice(url.indexOf(',')+1);
      const ext=({mpeg:'mp3','x-aiff':'aiff','x-flac':'flac',mp4:'m4a'})[mime]||mime;
      // Avoid materializing a temporary JS array of numbers for long takes.
      if(Uint8Array.fromBase64)return openAudio(Uint8Array.fromBase64(data).buffer,'take.'+ext,preview);
      const raw=atob(data),bytes=new Uint8Array(raw.length);
      for(let i=0;i<raw.length;i++)bytes[i]=raw.charCodeAt(i);
      return openAudio(bytes.buffer,'take.'+ext,preview);
    }
    const bytes=await invoke('provider_audio',{url});
    const path=new URL(url).pathname;
    const name=path.endsWith('/stream')?'stream.mp3':path.slice(-80);
    return openAudio(bytes,name,preview);
  };
  const stop=()=>{epoch++;source?.stop();source?.disconnect();source=null};
  try{
    await openProviders({
      // All connected sessions so results can hand off to another service.
      // Disconnect deletes the session (tools + recent results) below.
      servers:[sessions.get(id),...[...sessions.values()].filter(s=>s.id!==id)],
      list:async id=>sessions.get(id).tools,approve,
      call:(id,name,args)=>{
        const entry=sessions.get(id).tools.find(t=>t.name===name);
        return entry&&groupFor(entry)?readItem(entry,args,(method,params)=>request(id,method,params)):
          request(id,'tools/call',{name,arguments:args});
      },
      async preview(url,ended){
        stop();if(!url)return;
        const token=epoch,ctx=await audio();
        if(token!==epoch||closed)return;
        const [channels]=await get(url,true);
        if(token!==epoch||closed)return;
        const buffer=ctx.createBuffer(channels.length,channels[0].length,RATE);
        channels.forEach((c,i)=>buffer.copyToChannel(c,i));
        source=ctx.createBufferSource();source.buffer=buffer;source.connect(ctx.destination);
        source.onended=()=>{
          if(token!==epoch)return;
          source.disconnect();source=null;
          ended?.();
        };
        source.start();
      },
      async importAudio(files){
        stop();
        const tracks=[];
        for(const file of files){
          if(closed)return;
          tracks.push(...importedTracks(file.name,await get(file.url)));
        }
        if(!closed&&tracks.length)append(tracks);
      }
    });
  }finally{closed=true;stop()}
}
