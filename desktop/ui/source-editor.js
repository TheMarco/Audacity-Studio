import {processing} from './engine.js';
import {editEffects,filterProcessEffects} from './effects.js';
import {checkLength,flatten,freeze,original,processSlots,resolveProcessor,swapSource} from './source-fx.js';

export async function sourceEditor(track,commit,listen,stop,available){
  const d=document.createElement('dialog');
  d.id='source-dialog';d.setAttribute('aria-label','Source effects');
  d.innerHTML=`
    <div class="flex"><h2>Source FX</h2><span class="spacer"></span><button id="source-listen">Play / Pause</button>
     <button id="compare">Hear original</button></div>
    <p class="note"></p>
    <div id="source-list"></div>
    <button id="source-add" class="raised">+ Add processor…</button>
    <output role="status"></output>
    <div class="flex"><button id="restore">Restore original</button><button id="commit">Keep current sound</button>
      <span class="spacer"></span><button class="primary" id="source-done">Done</button></div>`;
  const $=q=>d.querySelector(q);
  document.body.append(d);
  const list=$('#source-list'),report=$('output');
  const chain=()=>track.sourceFX?.slots??[];
  const fx=channels=>processing({name:track.name,channels},{start:0,frames:channels[0].length}).effects;
  // Share one discovery pass across all processors in this edit.
  let discovery;
  // A whole-source processor has no selection or clean samples outside it.
  const catalog=()=>discovery??=fx(track.channels).catalog().then(list=>
    filterProcessEffects(list).filter(entry=>entry.id!=='builtin:Repair'));
  async function process(channels,slot){
    report.textContent='Rendering '+slot.name+'…';
    let id=slot.id;
    if(id.startsWith('vst3:')){
      const entry=resolveProcessor(id,await catalog());
      if(!entry)throw Error('Could not match '+slot.name+'. Edit that processor to choose a replacement or bypass it.');
      id=entry.id;
    }
    return fx(channels).apply(id,slot.params);
  }
  function change(next){
    track=next;
    commit(track);
    draw();
  }
  let pending=false;
  async function job(work){
    if(pending)return;
    stop();pending=true;discovery=undefined;report.textContent='Preparing audio…';
    for(const b of d.querySelectorAll('button'))b.disabled=true;
    try{
      const result=await work();
      if(result)change(result);
      report.textContent='';
    }catch(e){report.textContent=e.message||String(e)}
    finally{pending=false;draw()}
  }
  function revise(slots){
    return job(async()=>freeze(track,slots,await processSlots(original(track),slots,process)));
  }
  function configure(i){
    return job(async()=>{
      const slots=chain().slice();
      const dry=original(track);
      const source=await processSlots(dry,slots.slice(0,i),process);
      const edit=await editEffects({...fx(source),catalog,sourceMode:true,sourceSlot:slots[i]});
      if(!edit)return;
      slots[i]=edit.slot;
      const rendered=await processSlots(checkLength(dry,edit.channels),slots.slice(i+1),process);
      return freeze(track,slots,rendered);
    });
  }
  function draw(){
    const slots=chain();
    $('p').textContent=track.name+' · Process the whole source before clip edits and mixing. Your session saves both the original and the rendered audio.';
    list.replaceChildren();
    for(const b of d.querySelectorAll('button'))b.disabled=false;
    for(const [i,slot] of slots.entries()){
      const row=document.createElement('div');row.className='flex';
      const action=(title,label,click,disabled=false)=>{
        const b=document.createElement('button');b.type='button';b.textContent=title;
        b.title=label;b.setAttribute('aria-label',label+' · '+slot.name);
        b.onclick=click;b.disabled=disabled;row.append(b);return b;
      };
      const toggle=action(slot.bypass?'Off':'On','Bypass',()=>{
        const changed=slots.slice();
        changed[i]={...slot,bypass:!slot.bypass};
        revise(changed);
      },!available);
      toggle.setAttribute('aria-pressed',String(!slot.bypass));
      const name=document.createElement('strong');name.textContent=slot.name;row.append(name);
      action('Edit…','Edit settings',()=>configure(i),!available);
      const move=delta=>{
        const changed=slots.slice();
        changed.splice(i,1);changed.splice(i+delta,0,slot);revise(changed);
      };
      action('↑','Move up',()=>move(-1),!available||i===0);
      action('↓','Move down',()=>move(1),!available||i===slots.length-1);
      action('×','Remove',()=>revise(slots.filter((_,j)=>i!==j)),!available&&slots.length>1);
      list.append(row);
    }
    if(!slots.length)list.textContent='Choose a processor from the Audacity effects and installed VST3 plug-ins. Use Effects for changes to duration.';
    $('#compare').textContent=track.sourceFX?.bypass?'Hear processed':'Hear original';
    $('#compare').disabled=$('#restore').disabled=$('#commit').disabled=!slots.length;
    $('#source-add').disabled=!available||slots.length>=16;
    if(!available)report.textContent='The Audacity worker is required to edit processors. You can still compare and keep either version.';
  }
  $('#source-listen').onclick=listen;
  $('#compare').onclick=()=>change(swapSource(track));
  $('#source-add').onclick=()=>configure(chain().length);
  $('#restore').onclick=()=>{stop();change(flatten(track,true));d.close()};
  $('#commit').onclick=()=>{stop();change(flatten(track));d.close()};
  $('#source-done').onclick=()=>d.close();
  d.oncancel=e=>{if(pending)e.preventDefault()};
  draw();
  try{await new Promise(resolve=>{d.onclose=resolve;d.showModal()})}
  finally{d.remove()}
}
