import {followCues} from './cues.js';
import {RATE,duration,projectParts,readProject} from './session.js';
import {graph,audio} from './audio.js';

// Explicitly copy only the reusable mixer settings. A blank lane contains
// neither sample buffers nor hidden trims, clip names or source alternates.
export function templateTracks(tracks,include=-1){
  return tracks.map((t,i)=>{
    if(i===include)return t;
    const {name,color,gain,low,high,mute,solo,pan,rack,room,audacityMix}=t;
    return {name,color,gain,low,high,mute,solo,pan,rack,room,audacityMix,
      ...(t.route?{route:{...t.route,pan:[],trim:[],space:[]}}:{}),
      channels:t.channels.map(()=>new Float32Array()),clips:[]};
  });
}
export function libraryData(state,template,include){
  const tracks=template?templateTracks(state.tracks,include):state.tracks;
  const markers=state.markers??[];
  const cues=followCues(tracks,template?markers.filter(m=>m.kind!==3):markers);
  const {parts}=projectParts(tracks,cues,state.projectGrid,state.masterRack,template?undefined:state.picture,state.buses);
  return new Blob(parts,{type:'application/octet-stream'});
}

// One transaction for both metadata and audio. Listing sessions reads no PCM.
function openStore(){
  return new Promise((resolve,reject)=>{
    const request=indexedDB.open('StudioSessionLibrary',1);
    request.onupgradeneeded=()=>{for(const key of ['items','audio'])request.result.createObjectStore(key)};
    request.onsuccess=()=>resolve(request.result);
    request.onerror=()=>reject(request.error);
  });
}
function transaction(db,mode,action){
  return new Promise((resolve,reject)=>{
    const t=db.transaction(['items','audio'],mode);
    t.onabort=()=>reject(t.error||Error('Storage unavailable'));
    t.onerror=()=>reject(t.error||Error('Could not write this version'));
    let result;
    t.oncomplete=()=>resolve(result?.result);
    try{result=action(t.objectStore('items'),t.objectStore('audio'))}
    catch(e){t.abort();reject(e)}
  });
}
export function matchGains(pair){
  const rms=pair.map(buffer=>{
    let sum=0;
    for(let i=0;i<buffer.numberOfChannels;i++){
      const c=buffer.getChannelData(i);
      for(const v of c)sum+=v*v;
    }
    return Math.sqrt(sum/(buffer.length*buffer.numberOfChannels));
  });
  const target=Math.min(...rms);
  return target>1e-6?rms.map(r=>target/r):null;
}
export function comparisonEnd(state,stored,start,selectionEnd){
  const end=Math.min(start+12*RATE,selectionEnd??Infinity,duration(state.tracks,state.buses),duration(stored.tracks,stored.buses));
  if(end<=start)throw Error('Move the playhead inside both versions.');
  return end;
}
async function compare(state,stored,start,selectionEnd,phones){
  const end=comparisonEnd(state,stored,start,selectionEnd);
  const context=await audio(),sources=[],outputs=[];
  const buffers=await Promise.all([state,stored].map(session=>{
    const ctx=new OfflineAudioContext(2,end-start,RATE);
    graph(ctx,session.tracks,start,false,false,end,session.masterRack??session.master??[],0,session.buses);
    return ctx.startRendering();
  }));
  const levels=matchGains(buffers);
  const monitor=context.createGain();
  monitor.channelCountMode='explicit';
  monitor.channelCount=phones.fold?1:2;
  monitor.gain.value=phones.dim ? .1 : 1;
  monitor.connect(context.destination);
  for(const buffer of buffers){
    const node=context.createBufferSource();
    node.loop=true;node.buffer=buffer;sources.push(node);
    const level=context.createGain();outputs.push(level);level.gain.value=0;
    node.connect(level);level.connect(monitor);
  }
  const when=context.currentTime+.03;
  for(const node of sources)node.start(when);
  return {matched:!!levels,end,play(i){outputs.forEach((out,n)=>{
    out.gain.setTargetAtTime(i===n?(levels?.[n]??1):0,context.currentTime,.003);
  })},stop(){for(const node of sources){node.stop();node.disconnect()}for(const out of outputs)out.disconnect();monitor.disconnect()}};
}

export async function projectLibrary(state,start,input,dialog,ask,selectionEnd,phones={}){
  const $=id=>document.querySelector('#'+id);
  const db=await openStore(),panel=$('library'),out=$('library-notice');
  const intro=$('library-intro'),title=$('library-name'),query=$('library-query');
  let template=true,selected=null,player,busy=false,frames=[];
  function stop(){
    if(player){player.stop();out.textContent=''}player=null;$('compare').hidden=true;
  }
  function choose(i){
    player?.play(i);
    $('compare-a').disabled=!i;$('compare-b').disabled=!!i;
  }
  function job(fn){
    return async e=>{
      if(busy)return;
      busy=true;panel.querySelector('form').inert=true;
      try{await fn(e)}
      catch(error){out.textContent=error.message||String(error)}
      finally{panel.querySelector('form').inert=false;busy=false}
    };
  }
  panel.oncancel=e=>{if(busy)e.preventDefault()};
  panel.querySelector('form').onsubmit=e=>{if(!e.submitter)e.preventDefault()};
  $('compare-a').onclick=()=>choose(0);
  $('compare-b').onclick=()=>choose(1);
  $('compare-stop').onclick=stop;
  intro.replaceChildren(new Option('None','-1'));
  state.tracks.forEach((t,i)=>{if(t.clips.length)intro.add(new Option('All audio on '+t.name,i))});
  async function load(item){
    const data=await transaction(db,'readonly',(_,sounds)=>sounds.get(item.id));
    return readProject(data);
  }
  function list(){
    const root=$('library-items');root.replaceChildren();
    for(const item of frames.filter(e=>e.template===template&&e.name.toLocaleLowerCase().includes(query.value.toLocaleLowerCase()))){
      const row=document.createElement('section'),label=document.createElement('div'),name=document.createElement('strong'),info=document.createElement('small');
      name.textContent=item.name;
      info.textContent=item.tracks+' tracks · '+item.info+' · '+new Date(item.time).toLocaleString()
        +(item.input&&input!==item.input?' · Check input · '+item.input:'');
      label.append(name,info);row.append(label);
      function button(text,fn){
        const b=document.createElement('button');b.type='button';b.textContent=text;b.onclick=job(fn);row.append(b);
      }
      if(!template)button('Compare',async()=>{
        stop();out.textContent='Preparing a comparison…';
        const stored=await load(item);
        player=await compare(state,stored,start,selectionEnd,phones);
        $('compare').hidden=false;choose(0);
        out.textContent='Current vs '+item.name+' · '+state.tracks.length+' vs '+item.tracks+' tracks · '
          +(start/RATE).toFixed(3)+' to '+(player.end/RATE).toFixed(3)+' s · '+(player.matched?'RMS matched':'One side silent');
      });
      button(template?'Use template':'Open copy',async()=>{
        selected={...await load(item),name:item.name};
        panel.close();
      });
      button('Delete',async()=>{
        stop();
        if(!await ask('Delete “'+item.name+'”?','This removes the stored copy on this device.','Delete'))return;
        await transaction(db,'readwrite',(items,sounds)=>{items.delete(item.id);sounds.delete(item.id)});
        await reload();
      });
      root.append(row);
    }
    if(!root.childElementCount)root.textContent=query.value?'No matches.':'No saved '+(template?'templates':'versions')+' on this device.';
  }
  async function reload(){
    frames=(await transaction(db,'readonly',items=>items.getAll())).sort((a,b)=>b.time-a.time);
    list();
  }
  function mode(value){
    stop();template=value;
    title.value=query.value=out.textContent='';intro.value='-1';
    $('templates').setAttribute('aria-pressed',String(template));
    $('versions').setAttribute('aria-pressed',String(!template));
    $('library-audio').hidden=!template;
    $('library-description').textContent=template?'Keep tracks, mixer, markers and effects. Omit transcripts and video. Choose a track only if you want all its audio.'
      :'Open an independent copy or compare the same selection in both versions, up to 12 seconds.';
    title.placeholder=template?'Template name':'Version name';
    $('library-save').textContent=template?'Save template':'Save version';list();
  }
  $('templates').onclick=()=>mode(true);$('versions').onclick=()=>mode(false);query.oninput=()=>{stop();list()};
  $('library-save').onclick=job(async()=>{
    stop();
    const name=title.value.trim();
    if(!name)throw Error('Enter a name to save.');
    const include=Number(intro.value);
    const item={id:crypto.randomUUID(),name,template,tracks:state.tracks.length,input,time:Date.now(),
      info:template?(include<0?'No audio':'Includes '+state.tracks[include].name):(duration(state.tracks,state.buses)/RATE).toFixed(2)+' s'};
    const data=libraryData(state,template,include);
    await transaction(db,'readwrite',(items,audio)=>{items.add(item,item.id);audio.add(data,item.id)});
    title.value=query.value='';intro.value='-1';out.textContent='Saved “'+name+'” on this device.';await reload();
  });
  try{await reload();mode(true);await dialog('#library');return selected}
  finally{stop();db.close()}
}
