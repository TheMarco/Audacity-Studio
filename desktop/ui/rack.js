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
export function coefficients(rack=[]){
  if(!validRack(rack))throw Error('Check the values in your effects rack.');
  return rack.filter(s=>!s.bypass).map(({type,hz,q,db})=>{
    if(type==='gain')return [10**(db/20),0,0,0,0];
    const w=2*Math.PI*hz/48000,c=Math.cos(w),a=Math.sin(w)/(2*q),v=10**(db/40);
    const k=type==='peak'?a/v:a;
    const numerator=type==='highpass'?[(1+c)/2,-1-c,(1+c)/2]:
      type==='lowpass'?[(1-c)/2,1-c,(1-c)/2]:
      type==='notch'?[1,-2*c,1]:[1+a*v,-2*c,1-a*v];
    return [...numerator,-2*c,1-k].map(x=>x/(1+k));
  });
}
export function connectRack(ctx,source,rack,dest){
  for(const [b0,b1,b2,a1,a2] of coefficients(rack)){
    const node=ctx.createIIRFilter([b0,b1,b2],[1,a1,a2]);
    source.connect(node);source=node;
  }
  source.connect(dest);
}

export function rackEditor(target,track,master,onChange){
  const d=document.querySelector('#rack-dialog'),tabs=d.querySelectorAll('[data-rack]');
  const add=d.querySelector('select'),list=d.querySelector('.rack-slots');
  let racks={track:track.rack??[],master},active=target;
  const change=rack=>{racks[active]=rack;onChange(active,rack);draw()};
  add.replaceChildren(new Option('Add effect…',''),...Object.entries(types).map(([key,[label]])=>new Option(label,key)));
  add.onchange=()=>{if(add.value)change([...racks[active],slot(add.value)])};
  for(const tab of tabs)tab.onclick=()=>{active=tab.dataset.rack;draw()};
  function draw(){
    const rack=racks[active];
    add.value='';add.disabled=rack.length>=16;
    d.querySelector('output').textContent=(active==='track'?track.name:'Master bus')+' · '+rack.length+' / 16';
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
            onChange(active,racks[active]);
          }else input.value=racks[active][i][key];
        };
        input.onkeydown=e=>{if(e.key==='Enter'){e.preventDefault();input.blur()}};
        el.append(label,input);fields.append(el);
      };
      if(s.type!=='gain'){field('hz','Hz',10,22000);field('q','Q',.1,30)}
      if(['peak','gain'].includes(s.type))field('db','dB',-36,18);
      list.append(row);
    });
  }
  draw();d.showModal();
}
