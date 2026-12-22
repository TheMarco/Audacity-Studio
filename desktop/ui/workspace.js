// Layouts are local preferences. None of these controls modify project audio.
const storageKey='studio-layouts-v1';
const builtins=[
  {name:'Multitrack',height:116,side:220,bottom:208},
  {name:'Mixing',height:128,side:248,bottom:246,panel:'mixer',inspector:true},
  {name:'Waveform',height:150,side:252,bottom:218,wave:true,inspector:true},
  {name:'Analysis',height:164,side:220,bottom:240,wave:true,panel:'analyzer'}
];
export function workspace({getView,setView,layout,report}){
  const $=s=>document.querySelector(s);
  const root=document.documentElement;
  const dimensions={height:[116,380],side:[186,460],bottom:[180,420]};
  let sizes={height:116,side:220,bottom:208},saved=[];
  try{
    const entries=JSON.parse(localStorage.getItem(storageKey));
    if(Array.isArray(entries))saved=entries.filter(e=>typeof e?.name==='string');
  }catch{}
  const dlg=$('#layouts'),input=dlg.querySelector('form input'),list=dlg.querySelector('section');
  const store=()=>{
    try{localStorage.setItem(storageKey,JSON.stringify(saved))}
    catch{report('Layout could not be stored on this computer.')}
  };
  function setSize(key,value){
    const [min,max]=dimensions[key];
    if(!Number.isFinite(value))return;
    sizes[key]=Math.max(min,Math.min(max,Math.round(value)));
    root.style.setProperty('--studio-'+key,sizes[key]+'px');
  }
  function display(){
    list.replaceChildren();
    for(const preset of [...builtins,...saved]){
      const row=document.createElement('div'),load=document.createElement('button');
      row.className='flex';
      load.textContent=preset.name;load.type='button';
      load.onclick=()=>{
        for(const key in dimensions)setSize(key,preset[key]);
        dlg.close();setView(preset);layout();
        report('Workspace · '+preset.name);
      };
      row.append(load);
      if(saved.includes(preset)){
        const remove=document.createElement('button');
        remove.textContent='Remove';remove.type='button';remove.title='Remove saved layout';
        remove.onclick=()=>{saved=saved.filter(e=>e!==preset);store();display()};
        row.append(remove);
      }
      list.append(row);
    }
  }
  $('#workspace').onclick=()=>{display();input.value='';input.setCustomValidity('');dlg.showModal()};
  input.oninput=()=>input.setCustomValidity('');
  dlg.querySelector('form').onsubmit=e=>{
    e.preventDefault();
    const name=input.value.trim();
    if(!name||[...builtins,...saved].some(p=>p.name.toLowerCase()===name.toLowerCase())){
      input.setCustomValidity('Choose a new layout name.');input.reportValidity();return;
    }
    saved.push({...sizes,...getView(),name});store();dlg.close();report('Saved layout · '+name);
  };
  dlg.querySelector('.close').onclick=()=>dlg.close();
  for(const [id,key,axis] of [['#sidebar-grip','side','clientX'],['#mixer-grip','bottom','clientY']]){
    const bar=$(id);
    let start;
    bar.onpointerdown=e=>{
      if(e.button)return;
      e.preventDefault();
      start={x:e[axis],size:bar.parentElement[key==='side'?'offsetWidth':'offsetHeight']};
      bar.setPointerCapture(e.pointerId);
    };
    bar.onpointermove=e=>{
      if(!start)return;
      setSize(key,start.size+start.x-e[axis]);
    };
    bar.onlostpointercapture=()=>start=null;
    bar.ondblclick=()=>setSize(key,builtins[0][key]);
  }
  $('#track-height').oninput=e=>{setSize('height',Number(e.target.value));layout()};
  dlg.addEventListener('close',()=>$('#track-height').value=sizes.height);
}
