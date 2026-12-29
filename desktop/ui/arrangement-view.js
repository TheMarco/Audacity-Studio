import {RATE} from './session.js';
import {palette,positionClip,stepFrames} from './arrangement.js';

export const $=s=>document.querySelector(s);
const names=['Teal','Amethyst','Gold','Sky','Rose','Sage','Coral','Ice','Silver','Lemon'];

export function options(select,choices,value){
  select.replaceChildren(...choices.map(([id,name])=>new Option(name,id)));
  select.value=String(value);
}
export function trackSwatches(track,swatch,choose){
  const colors=document.createElement('div');
  colors.className='track-colors';
  palette.forEach((c,i)=>{
    const b=document.createElement('button');
    b.style.backgroundColor=c;
    b.setAttribute('aria-pressed',String(swatch===c));
    b.title='Track color · '+names[i];
    b.setAttribute('aria-label',track.name+' · '+names[i]);
    b.onclick=()=>choose(i);
    colors.append(b);
  });
  return colors;
}

let dragIndex=-1;
export async function clipDetails({clip,track,tracks,grid,unit,dialog}){
  const name=$('#clip-title'),col=$('#clip-color'),start=$('#clip-position'),step=$('#clip-step');
  const muted=$('#clip-muted'),locked=$('#clip-locked'),to=$('#clip-lane');
  const pos=()=>Math.round(start.valueAsNumber*RATE);
  const setStart=n=>start.value=String(n/RATE);
  const id=tracks.indexOf(track);
  const current=()=>Number(to.value)===id;
  const safe=()=>{
    const moving=locked.checked&&(pos()!==clip.at||!current());
    $('#clip-why').textContent=moving?'Unlock the clip to change its position or track.':'';
    $('#clip-apply').disabled=moving;
    start.disabled=to.disabled=locked.checked;
    for(const button of document.querySelectorAll('[data-shift]'))button.disabled=locked.checked;
  };
  name.value=clip.label??'';
  name.placeholder=track.name;
  options(col,[['','Track color'],...names.map((s,i)=>[i,s])],clip.color??'');
  col.onchange=()=>col.style.borderLeft='5px solid '+(col.value===''?'transparent':palette[col.value]);col.onchange();
  setStart(clip.at);step.value=unit;
  muted.checked=!!clip.muted;locked.checked=!!clip.locked;
  options(to,tracks.map((t,i)=>[i,(i+1)+' · '+t.name]),id);
  Array.from(to.options).forEach((el,i)=>el.disabled=tracks[i].channels.length!==track.channels.length||i!==id&&!!(tracks[i].sourceFX||track.sourceFX));
  for(const btn of document.querySelectorAll('[data-shift]')){
    btn.onclick=()=>setStart(Math.max(0,Math.min(RATE*86400-clip.frames,(pos()||0)+Number(btn.dataset.shift)*stepFrames(step.value,grid))));
  }
  start.max=(RATE*86400-clip.frames)/RATE;
  locked.onchange=()=>{
    if(locked.checked){setStart(clip.at);to.value=String(id)}
    safe();
  };
  safe();
  const result=dialog('#clip-dialog');name.focus();name.select();
  if(await result!=='apply')return;
  const resultClip=positionClip({...clip,locked:locked.checked},pos());
  if(name.value.trim())resultClip.label=name.value.trim();else delete resultClip.label;
  if(col.value==='')delete resultClip.color;else resultClip.color=Number(col.value);
  if(muted.checked)resultClip.muted=true;else delete resultClip.muted;
  if(!locked.checked)delete resultClip.locked;
  return {clip:resultClip,unit:step.value,destination:Number(to.value)};
}

export async function pairSettings(tracks,index,dialog){
  const choices=tracks.map((t,i)=>[i,(i+1)+' · '+t.name]).filter(([i])=>tracks[i].channels.length===1&&tracks[i].clips.length);
  if(choices.length<2)throw Error('Choose two mono tracks to make a stereo pair.');
  const left=$('#pair-left'),right=$('#pair-right'),keep=$('#pair-keep');
  const first=choices.find(([i])=>i===index)?.[0]??choices[0][0];
  options(left,choices,first);options(right,choices,choices.find(([i])=>i!==first)[0]);
  keep.checked=true;
  const validate=()=>$('#pair-apply').disabled=left.value===right.value;
  left.onchange=right.onchange=validate;validate();
  $('#pair-swap').onclick=()=>{[left.value,right.value]=[right.value,left.value]};
  if(await dialog('#pair-dialog')!=='apply')return;
  return [Number(left.value),Number(right.value),keep.checked];
}

export function draggableTrack(handle,row,i,move){
  handle.draggable=true;
  const key='application/x-studio-row';
  handle.ondragstart=e=>{
    dragIndex=i;e.dataTransfer.effectAllowed='move';e.dataTransfer.setData(key,String(i));
  };
  row.ondragover=e=>{
    if(!e.dataTransfer.types.includes(key))return;
    e.preventDefault();e.stopPropagation();e.dataTransfer.dropEffect='move';
    row.classList.toggle('drop-row',dragIndex!==i);
    row.classList.toggle('after',dragIndex<i);
  };
  handle.ondragend=()=>{dragIndex=-1;document.querySelectorAll('.drop-row').forEach(r=>r.classList.remove('drop-row','after'))};
  row.ondragleave=e=>{if(!row.contains(e.relatedTarget))row.classList.remove('drop-row')};
  row.ondrop=e=>{
    if(!e.dataTransfer.types.includes(key))return;
    e.preventDefault();e.stopPropagation();row.classList.remove('drop-row');
    const index=Number(e.dataTransfer.getData(key));
    if(Number.isInteger(index))move(index,i);
  };
}
