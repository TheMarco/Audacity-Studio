import {makeTrack,RATE} from './session.js';

// Hardware assignments belong to an open document, never to a file. A
// Symbol survives non-destructive track spreads without leaking into JSON.
const key=Symbol('recording lane');
let next=1;
export function laneNumber(t){
  if(!t[key])t[key]=next++;
  return t[key];
}
export function reconcile(patch,tracks){
  const seen=new Set();
  for(const t of tracks){
    if(seen.has(laneNumber(t)))t[key]=next++;
    seen.add(t[key]);
  }
  return patch.filter(x=>!x.lane||seen.has(x.lane));
}
export const newInput=(first,width=1,lane=0)=>({first,width,lane});
export function inputs(patch){
  return patch.flatMap(p=>p.width===2?[p.first,p.first+1]:[p.first]);
}
export function validPatch(patch,tracks,capacity=32){
  if(!Array.isArray(patch)||patch.length>32)return false;
  const destinations=new Set(),channels=new Set();
  for(const p of patch){
    if(!p||![1,2].includes(p.width)||!Number.isInteger(p.first)||p.first<0||
       p.first+p.width>Math.min(32,capacity))return false;
    if(p.lane){
      const t=tracks.find(t=>laneNumber(t)===p.lane);
      if(!t||t.channels.length!==p.width||destinations.has(p.lane))return false;
      destinations.add(p.lane);
    }
    for(let n=p.first;n<p.first+p.width;++n){
      if(channels.has(n))return false;
      channels.add(n);
    }
  }
  return true;
}
export function freeInput(patch,width,capacity=32){
  const used=new Set(inputs(patch));
  for(let i=0;i+width<=capacity;i++){
    if(!used.has(i)&&(width===1||!used.has(i+1)))return i;
  }
  return -1;
}
export function arm(patch,t){
  const lane=laneNumber(t),width=t.channels.length;
  if(patch.some(p=>p.lane===lane))return patch.filter(p=>p.lane!==lane);
  const first=freeInput(patch,width);
  if(first<0)throw Error('No free input. Open Recording inputs to change assignments.');
  return [...patch,newInput(first,width,lane)];
}

// Allocate every destination first. The caller publishes the batch and
// releases the retryable native take only after all lanes have succeeded.
export function installChannels(tracks,patch,channels,at){
  const frames=channels[0]?.length;
  if(!frames||!patch.length||!validPatch(patch,tracks)||inputs(patch).length!==channels.length||
    !channels.every(c=>c instanceof Float32Array&&c.length===frames)||at<0||at+frames>86400*RATE)
    throw Error('The captured channels do not match the armed inputs. Save the original recording.');
  const next=tracks.slice(),targets=[];
  let offset=0;
  for(const {first,width,lane} of patch){
    const data=channels.slice(offset,offset+width);
    offset+=width;
    const i=lane?tracks.findIndex(t=>laneNumber(t)===lane):-1;
    const t=tracks[i];
    if(t&&!t.sourceFX&&!t.printed&&t.clips.every(c=>c.at+c.frames<=at)){
      const start=t.channels[0].length;
      const joined=t.channels.map((c,j)=>{
        if(!c.length)return data[j];
        const merged=new Float32Array(c.length+frames);
        merged.set(c);merged.set(data[j],c.length);return merged;
      });
      // Seal both sides of each source before appending another recording.
      // Existing trims without explicit bounds refer to the old lane PCM.
      const prior=t.clips.map(c=>({...c,first:c.first??0,last:c.last??start}));
      next[i]={...t,channels:joined,clips:[...prior,{at,start,frames,first:start,last:start+frames}]};
      targets.push(i);
    }else{
      const title=(t?t.name.slice(0,450)+' · ':'')+'Input '+(first+1)+(width===2?' + '+(first+2):'');
      targets.push(next.length);
      next.push(makeTrack(title,data,at));
    }
  }
  return {tracks:next,targets};
}

const el=id=>document.getElementById(id);
function picker(label,items,value,change){
  const s=document.createElement('select');
  s.setAttribute('aria-label',label);
  for(const [name,id] of items)s.add(new Option(name,id));
  if(!items.some(([,id])=>id===value))s.add(new Option('Unavailable',value));
  s.value=value;s.onchange=()=>change(+s.value);return s;
}
export async function inputPatch(patch,tracks,options,dialog){
  let draft=patch.map(x=>({...x}));
  const native=!!window.__TAURI__&&options.mode!=='web';
  let capacity=0,info;
  if(native){
    const d=await window.__TAURI__.core.invoke('audio_devices');
    const device=d.inputs.find(i=>i.name===(options.input||d.input));
    if(device){
      const counts=device.channels??{};
      capacity=Math.min(32,options.rate?(counts[options.rate]??0):Math.max(0,...Object.values(counts)));
    }
    info=(device?.name||options.input||'System input')+' · '+capacity+' available channels';
  }else info='Choose native audio in Audio Settings to assign individual recording channels.';
  el('patch-device').textContent=info;
  function draw(){
    const box=el('patch-list');
    box.replaceChildren();
    const next=freeInput(draft,1,capacity);
    const ready=validPatch(draft,tracks,capacity);
    el('patch-apply').disabled=!ready;
    el('patch-add').disabled=next===-1;
    el('patch-two').disabled=capacity<2;
    el('patch-four').disabled=capacity<4;
    el('patch-hint').textContent=!draft.length?'Standard recording uses the channel settings in Audio Settings.':
      ready?'All lanes use the same input clock. A busy lane or a rendered source creates a new track.':
      'Choose available inputs and destinations. Each one can be used only once.';
    for(const p of draft){
      const row=document.createElement('div');
      row.className='flex';
      const channel=picker('Input channel',Array.from({length:Math.max(0,capacity-p.width+1)},(_,i)=>
        ['Input '+(i+1)+(p.width===2?' + '+(i+2):''),i]),p.first,v=>{p.first=v;draw()});
      const width=picker('Input width',[['Mono',1],['Stereo',2]],p.width,v=>{p.width=v;draw()});
      width.disabled=!!p.lane;
      const target=picker('Record to',[['New track',0],...tracks.map(t=>[t.name,laneNumber(t)])],p.lane,v=>{
        p.lane=v;
        if(v)p.width=tracks.find(t=>laneNumber(t)===v).channels.length;
        draw();
      });
      const remove=document.createElement('button');remove.textContent='×';remove.title='Remove assignment';
      remove.onclick=()=>{draft=draft.filter(x=>x!==p);draw()};
      row.append(channel,width,'→',target,remove);box.append(row);
    }
  }
  el('patch-add').onclick=()=>{draft.push(newInput(freeInput(draft,1,capacity)));draw()};
  for(const [id,n] of [['patch-reset',0],['patch-two',2],['patch-four',4]]){
    el(id).onclick=()=>{draft=Array.from({length:n},(_,i)=>newInput(i));draw()};
  }
  el('patch-apply').onclick=()=>el('input-patch').close('save');
  draw();
  return await dialog('#input-patch')==='save'?draft:null;
}

export function captureMeters(container,patch,tracks){
  container.replaceChildren();
  const meters=patch.map(p=>{
    const group=document.createElement('label');
    const title=tracks.find(t=>laneNumber(t)===p.lane)?.name;
    group.append((title?title+' · ':'')+'In '+(p.first+1)+(p.width===2?' + '+(p.first+2):''));
    const display=document.createElement('meter');display.max=1;display.high=.93;display.optimum=.5;
    group.append(display);container.append(group);
    return display;
  });
  container.hidden=!patch.length;
  return levels=>{
    let at=0;
    patch.forEach((p,i)=>{
      let m=meters[i].value*.92;
      for(let j=0;j<p.width;++j)m=Math.max(m,levels[at++]??0);
      meters[i].value=m;
    });
  };
}
