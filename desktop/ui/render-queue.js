import {duration,mixDuration,RATE} from './session.js';
import {deliverySettings,defaultPreset,validatePreset,suggested,fileStem} from './delivery.js';
import {saveParts} from './document.js';
import {render} from './audio.js';
import {nativeWave} from './native-audio.js';
import {job} from './engine.js';

export function queueSources({tracks,markers,clip,range,buses=[]}){
  const until=mixDuration(tracks,buses),aligned=duration(tracks,buses);
  const rows=until>0?[{label:'Master',kind:'Mix',frame:0,until}]:[];
  if(clip&&range)rows.push({label:'Selection',kind:'Mix',frame:clip.at+range.start,until:clip.at+range.end});
  for(const [index,t] of tracks.entries())if(t.clips.length)rows.push({kind:'Stem',label:t.name,index,frame:0,until:aligned});
  const hasChapters=markers.some(m=>m.kind===1&&Math.round(m.t0*RATE)<until);
  const sorted=markers.filter(m=>m.kind===1||(!m.kind&&(!hasChapters||m.t1>m.t0))).sort((a,b)=>a.t0-b.t0);
  let next=0;
  for(const [i,m] of sorted.entries()){
    const frame=Math.round(m.t0*RATE);
    if(frame>=until)break;
    while(next<sorted.length&&(Math.round(sorted[next].t0*RATE)<=frame||hasChapters&&sorted[next].kind!==1))next++;
    const boundary=next<sorted.length?Math.round(sorted[next].t0*RATE):until;
    const stop=m.t1>m.t0?Math.round(m.t1*RATE):Math.min(boundary,until);
    if(stop>frame)rows.push({kind:'Chapter',label:m.title||'Chapter '+(i+1),frame,until:stop});
  }
  return rows;
}

export function queuePlan(rows,presets,title,formats){
  const used=new Set(),lastSuffix=new Map();
  return rows.flatMap(source=>presets.map(recipe=>{
    if(recipe.format==='aup3')throw Error('Choose audio presets for the render queue.');
    const preset=validatePreset({...recipe,scope:'session'},formats);
    const original=suggested(preset,title,source.label,source.label);
    const key=original.toLowerCase();
    let name=original,n=lastSuffix.get(key)??1;
    while(used.has(name.toLowerCase()))name=original.slice(0,-preset.format.length-1)+' '+(++n)+'.'+preset.format;
    lastSuffix.set(key,n);
    used.add(name.toLowerCase());
    return {source,preset,name,state:'pending'};
  }));
}

export async function processQueue(items,save,{stopped=()=>false,progress=()=>{},retryOnly=false}={}){
  for(const item of items){
    if(stopped())return;
    if(item.state==='done'||retryOnly&&item.state!=='failed')continue;
    item.state='rendering';delete item.error;progress(item);
    try{
      await save(item);
      item.state='done';
    }catch(e){
      item.state='failed';item.error=e.message||String(e);
    }
    progress(item);
  }
}

export async function encodeCopy(channelsOrWave,preset){
  const {format,depth}=preset;
  if(format==='wav')return channelsOrWave;
  const options={op:'convert',format:format.toUpperCase()};
  if(format==='flac')options.bitDepth=depth;
  return (await job(options,[channelsOrWave])).files[0];
}
export async function renderItem({source,preset,name},{master,tracks,buses,native}){
  const {frame,until,index}=source;
  const stem=index!==undefined;
  const input=stem?[{...tracks[index],mute:false,solo:false}]:tracks;
  const options={frame,until,buses,master:stem?[]:master,rate:preset.rate,count:preset.channels,allowSilence:true};
  function check(peak){
    if(!Number.isFinite(peak))throw Error('The render contains invalid levels.');
    if(peak>1&&!(preset.format==='wav'&&preset.depth==='float'))
      throw Error('Clipping detected. Lower the level or use a float WAV preset.');
  }
  if(native&&preset.format==='wav'&&preset.channels===2){
    const wave=nativeWave(input,preset.depth,options);
    async function* checked(){
      // A failed peak check cancels the temporary file before commit.
      for await(const part of wave.parts){check(wave.peak);yield part}
    }
    if(!await saveParts('wav',checked(),wave.size,undefined,undefined,name,true))throw Error('Export cancelled.');
    return;
  }
  const {bytes,peak}=await render(input,preset.format==='wav'?preset.depth:'float',options);
  check(peak);
  const file=await encodeCopy(bytes,preset);
  if(!await saveParts(preset.format,[new Uint8Array(file)],file.byteLength,undefined,undefined,name,true))
    throw Error('Export cancelled.');
}

export function node(tag,content,cls){
  const element=document.createElement(tag);
  if(content!==undefined)element.textContent=content;
  if(cls)element.className=cls;
  return element;
}

export async function queueView(context){
  const {dialog,formats,title}=context,invoke=globalThis.__TAURI__?.core.invoke;
  const el=id=>document.getElementById('queue-'+id);
  const rows=queueSources(context);
  const outputs=[['Studio WAV 24',defaultPreset],...[...deliverySettings().presets].filter(([,p])=>p.format!=='aup3')];
  function options(id,labels){
    const fields=labels.map((label,i)=>{
      const wrap=node('label'),box=node('input');box.type='checkbox';box.checked=i===0;
      wrap.append(box,node('span',label));return wrap;
    });
    el(id).replaceChildren(...fields);
    return i=>fields[i].firstChild.checked;
  }
  const selectedRow=options('inputs',rows.map(r=>r.kind+' · '+r.label+' · '+((r.until-r.frame)/RATE).toFixed(3)+' s'));
  const selectedPreset=options('outputs',outputs.map(([key,p])=>key+' · '+p.format.toUpperCase()+' · '+p.rate+' Hz · '+p.channels+' ch'));
  let items=[],running=false,stopped=false,folder='';
  function draw(){
    const review=items.length>0;
    el('choose').hidden=el('review').hidden=review;
    el('files').hidden=el('back').hidden=el('run').hidden=!review;
    el('back').disabled=el('close').disabled=running;
    el('stop').hidden=!running;
    el('run').disabled=running||items.every(e=>e.state==='done');
    el('retry').hidden=running||!items.some(i=>i.state==='failed');
    el('files').replaceChildren(...items.map(item=>{
      const row=node('div',undefined,'queue-item');
      const field=node('input');field.value=item.name.slice(0,item.name.lastIndexOf('.'));
      field.setAttribute('aria-label','Output file for '+item.source.label);
      field.disabled=running||item.state==='done';
      field.onchange=()=>{field.value=fileStem(field.value);item.name=field.value+'.'+item.preset.format};
      row.append(node('span',item.source.label),field,node('span','.'+item.preset.format),node('span',item.error||item.state));
      return row;
    }));
  }
  el('notice').textContent=invoke?'Choose a destination after review. Existing files are never replaced.':'One download per file. Allow multiple downloads for a batch.';
  el('all').onclick=()=>el('inputs').querySelectorAll('input').forEach(o=>o.checked=true);
  el('review').onclick=()=>{
    try{
      items=queuePlan(rows.filter((_,i)=>selectedRow(i)),outputs.filter((_,i)=>selectedPreset(i)).map(o=>o[1]),title,formats);
      if(!items.length)throw Error('Choose sources and at least one output preset.');
      draw();
    }catch(e){el('notice').textContent=e.message}
  };
  el('back').onclick=()=>{items=[];draw()};
  el('stop').onclick=()=>{stopped=true};
  const run=async retryOnly=>{
    if(running)return;
    try{
      if(new Set(items.map(i=>i.name.toLowerCase())).size!==items.length)throw Error('Choose unique filenames.');
      running=true;stopped=false;draw();
      if(invoke){
        folder=await invoke('delivery_folder',{close:false});
        if(!folder)return;
      }
      await processQueue(items,item=>renderItem(item,context),{retryOnly,stopped:()=>stopped,progress:item=>{
        el('notice').textContent=(folder?folder+' · ':'')+item.name+' · '+item.state;draw();
      }});
      el('notice').textContent=items.filter(i=>i.state==='done').length+' of '+items.length+(invoke?' saved':' downloads requested');
    }catch(e){el('notice').textContent=e.message||String(e)}
    finally{running=false;draw()}
  };
  el('run').onclick=()=>run(false);
  el('retry').onclick=()=>run(true);
  el('dialog').oncancel=e=>{if(running)e.preventDefault()};
  el('close').onclick=()=>el('dialog').close();
  draw();
  try{await dialog('#queue-dialog')}
  finally{if(invoke&&folder)await invoke('delivery_folder',{close:true})}
}
