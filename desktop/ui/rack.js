// One transfer function for the native mixer, Web Audio and offline export.
// The project stores editable settings, never filter history or coefficients.
const types={
  gain:['Trim',0,0,1],
  peak:['Parametric EQ',1000,3,1],
  highpass:['High-pass',80,0,Math.SQRT1_2],
  lowpass:['Low-pass',12000,0,Math.SQRT1_2],
  notch:['Notch',60,0,12]
};
export function slot(type) {
  const [,hz,db,q]=types[type];
  return {type,hz,db,q,bypass:false};
}
export function validRack(rack){
  const range=(v,min,max)=>Number.isFinite(v)&&v>=min&&v<=max;
  return rack===undefined || (Array.isArray(rack)&&rack.length<=16&&rack.every(s=>s&&
    typeof s.type==='string'&&Object.hasOwn(types,s.type)&&typeof s.bypass==='boolean'&&
    range(s.q,.1,30)&&range(s.db,-36,18)&&range(s.hz,s.type==='gain'?0:10,22000)));
}
export const CHAIN_STORE_KEY='studio.rackChains.v1';
export const MAX_CHAIN_NAME=60;
const cloneRack=rack=>JSON.parse(JSON.stringify(rack));
// Factory chains use only the current filter types with valid values.
export const FACTORY_PRESETS=[
  {name:'Voice clarity',blurb:'Cut mud and boxiness, lift presence and air',slots:[
    {type:'highpass',hz:90,db:0,q:.7,bypass:false},
    {type:'peak',hz:250,db:-3,q:1,bypass:false},
    {type:'peak',hz:3000,db:2.5,q:1,bypass:false},
    {type:'peak',hz:10000,db:1.5,q:.8,bypass:false}]},
  {name:'Rumble remover',blurb:'High-pass plus a narrow cut on mains hum',slots:[
    {type:'highpass',hz:50,db:0,q:.7,bypass:false},
    {type:'notch',hz:60,db:0,q:10,bypass:false}]},
  {name:'Gentle presence',blurb:'Small lifts that help a track sit forward',slots:[
    {type:'peak',hz:2500,db:2,q:.8,bypass:false},
    {type:'peak',hz:12000,db:1,q:.7,bypass:false}]},
  {name:'Warm body',blurb:'Low warmth with the top softly rounded',slots:[
    {type:'peak',hz:150,db:2.5,q:1,bypass:false},
    {type:'lowpass',hz:14000,db:0,q:.7,bypass:false}]},
  {name:'Harshness tamer',blurb:'Ease an aggressive upper midrange',slots:[
    {type:'peak',hz:3200,db:-2.5,q:2,bypass:false},
    {type:'lowpass',hz:16000,db:0,q:.7,bypass:false}]},
  {name:'Telephone voice',blurb:'Band-limited effect for phones and radios',slots:[
    {type:'highpass',hz:400,db:0,q:.7,bypass:false},
    {type:'lowpass',hz:3400,db:0,q:.7,bypass:false},
    {type:'peak',hz:1500,db:3,q:.8,bypass:false}]},
];
export function factoryPreset(name){
  const found=FACTORY_PRESETS.find(p=>p.name===name);
  return found?{name:found.name,blurb:found.blurb,slots:cloneRack(found.slots)}:undefined;
}
export function chainsDamaged(store){
  try{
    const raw=store?.getItem?.(CHAIN_STORE_KEY);
    if(!raw)return false;
    const data=JSON.parse(raw);
    return !data||typeof data!=='object'||Array.isArray(data);
  }catch{return true}
}
// Named user chains live in storage as {name: rack}. Malformed data is ignored, never thrown.
export function readChains(store){
  try{
    const raw=store?.getItem?.(CHAIN_STORE_KEY);
    if(!raw)return {};
    const data=JSON.parse(raw);
    if(!data||typeof data!=='object'||Array.isArray(data))return {};
    const out={};
    for(const [key,value] of Object.entries(data)){
      if(typeof key!=='string'||!key.trim()||key.length>MAX_CHAIN_NAME)continue;
      if(!Array.isArray(value)||!value.length||!validRack(value))continue;
      Object.defineProperty(out,key,{value:cloneRack(value),writable:true,configurable:true,enumerable:true});
    }
    return out;
  }catch{return {}}
}
export function saveChain(store,name,rack){
  const clean=String(name??'').trim();
  if(!clean)return {ok:false,error:'Type a name for this chain.'};
  if(clean.length>MAX_CHAIN_NAME)return {ok:false,error:'Keep the name under 60 characters.'};
  if(!Array.isArray(rack)||!rack.length)return {ok:false,error:'The rack is empty, so there is nothing to save.'};
  if(!validRack(rack))return {ok:false,error:'Check the values in your effects rack.'};
  try{
    const chains=readChains(store);
    const overwrite=Object.hasOwn(chains,clean);
    Object.defineProperty(chains,clean,{value:cloneRack(rack),enumerable:true});
    store.setItem(CHAIN_STORE_KEY,JSON.stringify(chains));
    return {ok:true,overwrite};
  }catch{return {ok:false,error:'Could not save. Storage is unavailable.'}}
}
export function removeChain(store,name){
  try{
    const chains=readChains(store);
    if(!Object.hasOwn(chains,name))return false;
    delete chains[name];
    store.setItem(CHAIN_STORE_KEY,JSON.stringify(chains));
    return true;
  }catch{return false}
}
export function coefficients(rack=[],sampleRate=48000){
  if(!validRack(rack))throw Error('Check the values in your effects rack.');
  return rack.filter(s=>!s.bypass).map(({type,hz,q,db})=>{
    if(type==='gain')return [10**(db/20),0,0,0,0];
    // The native mixer and offline rendering run at 48 kHz. A live Web
    // Audio context runs at the device rate, which can also be below 44.1 kHz.
    const cutoff=Math.min(hz,sampleRate/2-1);
    const w=2*Math.PI*cutoff/sampleRate,c=Math.cos(w),a=Math.sin(w)/(2*q),v=10**(db/40);
    const k=type==='peak'?a/v:a;
    const numerator=type==='highpass'?[(1+c)/2,-1-c,(1+c)/2]:
      type==='lowpass'?[(1-c)/2,1-c,(1-c)/2]:
      type==='notch'?[1,-2*c,1]:[1+a*v,-2*c,1-a*v];
    return [...numerator,-2*c,1-k].map(x=>x/(1+k));
  });
}
export function connectRack(ctx,source,rack,dest){
  for(const [b0,b1,b2,a1,a2] of coefficients(rack,ctx.sampleRate)){
    const node=ctx.createIIRFilter([b0,b1,b2],[1,a1,a2]);
    source.connect(node);source=node;
  }
  source.connect(dest);
}

let copiedRack;
export function rackEditor(target,track,master,onChange,clip){
  const d=document.querySelector('#rack-dialog'),tabs=d.querySelectorAll('[data-rack]');
  const add=d.querySelector('select'),list=d.querySelector('.rack-slots');
  let racks={track:track.rack??[],master,clip:clip?.rack??[]},active=target;
  let bypass=!!clip?.bypass;
  const controls=d.querySelector('#rack-clip-controls'),toggle=d.querySelector('#rack-clip-bypass');
  if(toggle)toggle.onclick=()=>{bypass=!bypass;onChange('clip',racks.clip,bypass);draw()};
  for(const tab of tabs)if(tab.dataset.rack==='clip')tab.disabled=!clip;
  const room=d.querySelector('#rack-room');
  if(room){
    const mix=d.querySelector('#room-mix'),decay=d.querySelector('#room-decay');
    mix.value=Math.round((track.room?.mix??0)*100);
    decay.value=track.room?.decay??1.5;
    mix.onchange=decay.onchange=()=>{
      if(mix.value&&decay.value&&mix.checkValidity()&&decay.checkValidity())
        onChange('room',{mix:mix.valueAsNumber/100,decay:decay.valueAsNumber});
    };
  }
  const change=rack=>{if(active==='clip'&&!rack.length)bypass=false;armed=null;racks[active]=rack;onChange(active,rack,active==='clip'?bypass:undefined);draw()};
  add.replaceChildren(new Option('Add effect…',''),...Object.entries(types).map(([key,[label]])=>new Option(label,key)));
  add.onchange=()=>{if(add.value)change([...racks[active],slot(add.value)])};
  for(const tab of tabs)tab.onclick=()=>{active=tab.dataset.rack;armed=null;say('');renderSaved();draw()};
  // Presets use buttons and a text input only, so the add-effect select stays
  // the dialog's first select. Every apply/clear goes through change(), which
  // is the single onChange call the host uses for undo. Destructive clicks
  // need a second click for confirmation.
  const store=(()=>{try{return window.localStorage??null}catch{return null}})();
  let presetBox=d.querySelector('.rack-presets');
  if(presetBox)presetBox.replaceChildren();
  else{presetBox=document.createElement('section');presetBox.className='rack-presets';list.before(presetBox)}
  const err=document.createElement('p');
  err.className='rack-error';err.setAttribute('role','alert');err.hidden=true;
  const say=m=>{err.textContent=m||'';err.hidden=!m};
  let armed=null,painters=[];
  const sync=()=>{for(const paint of painters)paint()};
  const head=document.createElement('div');head.className='rack-preset-head';
  const headLabel=document.createElement('span');headLabel.textContent='Presets';
  head.append(headLabel);presetBox.append(head);
  const factoryBtns=FACTORY_PRESETS.map(p=>{
    const btn=document.createElement('button');
    btn.type='button';btn.className='rack-preset';btn.textContent=p.name;
    btn.setAttribute('aria-label','Apply preset '+p.name);
    btn.onclick=()=>{
      say('');const key='preset:'+p.name;
      if(racks[active].length&&armed!==key){armed=key;sync();return}
      armed=null;change(cloneRack(p.slots));renderSaved();
    };
    head.append(btn);return {btn,p};
  });
  painters.push(()=>{
    const n=racks[active].length;
    for(const {btn,p} of factoryBtns){
      const key='preset:'+p.name,waiting=armed===key;
      btn.textContent=waiting&&n?`Replace ${n}? Click again`:p.name;
      btn.title=waiting&&n?`Click again to replace ${n} effect${n===1?'':'s'}`:p.blurb;
    }
  });
  const userRow=document.createElement('div');userRow.className='rack-user-row';
  const transfer=document.createElement('div');
  transfer.className='flex';
  function rackAction(name,action){
    const button=document.createElement('button');
    button.textContent=name;button.type='button';button.onclick=action;transfer.append(button);
    return button;
  }
  function appendRack(slots){
    const next=[...racks[active],...cloneRack(slots)];
    if(!validRack(next)){say('This chain would exceed 16 inserts.');return}
    say('');change(next);
  }
  const copy=rackAction('Copy rack',()=>{copiedRack=cloneRack(racks[active]);armed=null;say('Rack copied');sync()});
  const paste=rackAction('Paste rack',()=>{
    if(racks[active].length&&armed!=='paste'){armed='paste';sync();return}
    say('');change(cloneRack(copiedRack));
  });
  const append=rackAction('Append copied',()=>appendRack(copiedRack));
  painters.push(()=>{
    copy.disabled=!racks[active].length;
    paste.disabled=append.disabled=!copiedRack;
    paste.textContent=armed==='paste'?'Replace rack? Click again':'Paste rack';
  });
  presetBox.append(transfer);
  const nameLabel=document.createElement('label');
  nameLabel.append('Chain name ');
  const nameInput=document.createElement('input');
  Object.assign(nameInput,{type:'text',placeholder:'e.g. Vocal stack',maxLength:MAX_CHAIN_NAME});
  nameInput.setAttribute('aria-label','Chain name');
  nameLabel.append(nameInput);userRow.append(nameLabel);
  const saveBtn=document.createElement('button');
  saveBtn.type='button';saveBtn.textContent='Save chain';
  saveBtn.setAttribute('aria-label','Save the current rack as a named chain');
  const clearBtn=document.createElement('button');
  clearBtn.type='button';clearBtn.textContent='Clear rack';
  clearBtn.setAttribute('aria-label','Clear all effects from the current rack');
  userRow.append(saveBtn,clearBtn);presetBox.append(userRow);
  const savedList=document.createElement('ul');
  savedList.className='rack-saved';savedList.setAttribute('aria-label','Saved chains');
  presetBox.append(savedList,err);
  saveBtn.onclick=()=>{
    say('');const name=nameInput.value.trim(),key='save:'+name;
    if(!name){say('Type a name for this chain.');nameInput.focus();return}
    if(Object.hasOwn(readChains(store),name)&&armed!==key){armed=key;sync();return}
    const result=saveChain(store,name,racks[active]);
    if(!result.ok){say(result.error);return}
    armed=null;nameInput.value='';renderSaved();sync();
  };
  nameInput.oninput=()=>{if(armed?.startsWith('save:')){armed=null;sync()}};
  nameInput.onkeydown=e=>{if(e.key==='Enter'){e.preventDefault();saveBtn.click()}};
  clearBtn.onclick=()=>{
    say('');const n=racks[active].length;
    if(!n)return;
    if(armed!=='clear'){armed='clear';sync();return}
    armed=null;change([]);renderSaved();
  };
  painters.push(()=>{
    const n=racks[active].length;
    clearBtn.disabled=!n;
    clearBtn.textContent=armed==='clear'?`Clear ${n}? Click again`:'Clear rack';
    saveBtn.textContent=armed?.startsWith('save:')?'Click again to overwrite':'Save chain';
  });
  function renderSaved(){
    painters=painters.filter(paint=>!paint.saved);
    savedList.replaceChildren();
    const chains=readChains(store);
    const names=Object.keys(chains).sort((a,b)=>a.localeCompare(b));
    if(!store||!names.length){
      const li=document.createElement('li');li.className='rack-note';
      li.textContent=!store?'Saved chains need local storage, which is unavailable here.'
        :chainsDamaged(store)?'Saved data was damaged and is ignored. Saving again replaces it.'
        :'No saved chains yet.';
      savedList.append(li);return;
    }
    for(const name of names){
      const li=document.createElement('li');
      const apply=document.createElement('button');
      apply.type='button';apply.setAttribute('aria-label','Apply chain '+name);
      const del=document.createElement('button');
      del.type='button';del.className='rack-del';
      del.setAttribute('aria-label','Delete chain '+name);
      const rack=chains[name],n=rack.length;
      const paint=()=>{
        const waiting=armed==='apply:'+name;
        apply.textContent=waiting?`Replace ${n}? Click again`:`${name} (${n})`;
        apply.title=waiting?`Click again to replace this rack with ${name}`:`Apply ${name} here`;
        const bye=armed==='del:'+name;
        del.textContent=bye?'Sure?':'×';del.title=bye?`Click again to delete ${name}`:`Delete ${name}`;
      };
      paint.saved=true;painters.push(paint);
      apply.onclick=()=>{
        say('');const key='apply:'+name;
        if(racks[active].length&&armed!==key){armed=key;sync();return}
        armed=null;change(cloneRack(rack));renderSaved();
      };
      del.onclick=()=>{
        say('');const key='del:'+name;
        if(armed!==key){armed=key;sync();return}
        armed=null;
        if(!removeChain(store,name))say('Could not delete. Storage is unavailable.');
        renderSaved();sync();
      };
      const plus=document.createElement('button');
      plus.type='button';plus.title='Append '+name;plus.textContent='Append';
      plus.onclick=()=>appendRack(rack);
      li.append(apply,plus,del);savedList.append(li);
    }
    sync();
  }
  renderSaved();
  function draw(){
    const rack=racks[active];
    if(room)room.hidden=active!=='track';
    if(controls){
      controls.hidden=active!=='clip';
      toggle.disabled=!rack.length;toggle.textContent=bypass?'Enable clip FX':'Bypass clip FX';
      toggle.setAttribute('aria-pressed',String(bypass));
    }
    add.value='';add.disabled=rack.length>=16;
    d.querySelector('output').textContent=(active==='clip'?(clip?.label||'Selected clip'):active==='track'?track.name:'Master bus')+' · '+rack.length+' / 16';
    for(const tab of tabs)tab.setAttribute('aria-pressed',String(tab.dataset.rack===active));
    list.replaceChildren();
    if(!rack.length)list.textContent='Add a filter, EQ or trim. Effects run from top to bottom.';
    rack.forEach((s,i)=>{
      const row=document.createElement('section');
      const patch=values=>change(racks[active].map((a,j)=>j===i?{...a,...values}:a));
      function action(text,label,click){
        const b=document.createElement('button');b.type='button';b.title=label;b.textContent=text;
        b.setAttribute('aria-label',label+' · Slot '+(i+1));b.onclick=click;
        row.append(b);return b;
      }
      const toggle=action(s.bypass?'Off':'On','Toggle effect',()=>patch({bypass:!s.bypass}));
      toggle.setAttribute('aria-pressed',String(!s.bypass));
      const title=document.createElement('strong');title.textContent=types[s.type][0];row.append(title);
      const move=delta=>{
        const copy=racks[active].slice();
        const [moving]=copy.splice(i,1);copy.splice(i+delta,0,moving);change(copy);
      };
      action('↑','Move up',()=>move(-1)).disabled=!i;
      action('↓','Move down',()=>move(1)).disabled=i===rack.length-1;
      action('×','Remove',()=>change(racks[active].filter((e,j)=>j!==i)));
      const fields=document.createElement('div');row.append(fields);
      const field=(key,label,min,max)=>{
        const el=document.createElement('label'),input=document.createElement('input');
        Object.assign(input,{type:'number',min,max,step:'any',required:true,value:Number(s[key].toFixed(4))});
        input.onchange=()=>{
          if(input.checkValidity()){
            const updated={...s,[key]:input.valueAsNumber};
            racks[active]=racks[active].map((e,j)=>j===i?{...e,[key]:updated[key]}:e);
            onChange(active,racks[active],active==='clip'?bypass:undefined);
          }else input.value=racks[active][i][key];
        };
        input.onkeydown=e=>{if(e.key==='Enter'){e.preventDefault();input.blur()}};
        el.append(label,input);fields.append(el);
      };
      if(s.type!=='gain'){field('hz','Hz',10,22000);field('q','Q',.1,30)}
      if(['peak','gain'].includes(s.type))field('db','dB',-36,18);
      list.append(row);
    });
    sync();
  }
  draw();d.showModal();
}
