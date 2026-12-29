import {activity,speechReading} from './speech-review.js';
import {RATE} from './session.js';

const defaults={threshold:-42,reduction:12,attack:.15,hold:.18,release:.4};
export function dips(levels,threshold){
  return activity(levels,threshold,.15).map(([start,end])=>({start,end,enabled:true,shift:0,adjustment:0}));
}
export function duckPoints(plan){
  const points=[];
  function add(time,y){
    const t=Math.max(0,Math.min(86400,time));
    if(points.length&&points.at(-1)[0]>=t)points.at(-1)[1]=y;
    else points.push([t,y]);
  }
  let until=-1;
  for(const d of plan.dips.filter(d=>d.enabled).sort((a,b)=>(a.start+a.shift)-(b.start+b.shift))){
    const start=Math.max(0,d.start+d.shift),end=Math.max(start+.01,d.end+d.shift+plan.hold);
    const gain=10**(-Math.max(0,Math.min(48,plan.reduction+d.adjustment))/20);
    if(until<0||start-plan.attack>until+plan.release){
      if(until>=0)add(until+plan.release,1);
      add(start-plan.attack,1);
    }
    add(start,gain);until=Math.max(until,end);add(until,gain);
  }
  if(until>=0)add(until+plan.release,1);
  if(points.length>100000)throw Error('Too many dips. Choose a longer hold.');
  return points;
}

// Names are only a fallback for sessions saved before source keys.
export const voiceSelected=(plan,t)=>!plan||(plan.voiceKeys?
  plan.voiceKeys.includes(t.voiceKey):plan.voices.includes(t.name));

export function withDucking(tracks,index,plan,voices){
  const duck={...plan,points:duckPoints(plan)};
  if(!duck.points.length)throw Error('Include at least one dip or remove ducking.');
  // Create keys on Apply, never on preview. A historical snapshot continues
  // to refer to the original immutable strips until this edit is committed.
  const keys=new Map((voices??[]).map(t=>[t,t.voiceKey??crypto.randomUUID()]));
  if(keys.size){
    duck.voiceKeys=[...keys.values()];
    duck.voices=voices.map(t=>t.name);
  }
  return tracks.map((t,i)=>i===index?{...t,duck}:keys.has(t)&&!t.voiceKey?{...t,voiceKey:keys.get(t)}:t);
}

export async function duckingView(tracks,index,dialog,play,pause){
  const $=name=>document.getElementById('duck-'+name);
  const bed=$('bed'),mics=$('mics'),list=$('dips'),out=$('notice'),panel=$('dialog');
  let plan,stale=false,scanning=false,result,epoch=0,scanned=null;
  const sources=()=>Array.from(mics.querySelectorAll('input:checked'),c=>tracks[Number(c.value)]);
  function update(){
    $('apply').disabled=stale||scanning||!plan.dips.some(d=>d.enabled);
    $('scan').disabled=scanning||!sources().length;
    $('remove').disabled=scanning||!tracks[bed.value].duck;
    $('count').textContent=plan.dips.length+' dips';
    if(stale)out.textContent='Refresh dips after changing speech settings.';
  }
  function slider(parent,data,key,label,min,max,step,ms=false){
    const line=document.createElement('label'),range=document.createElement('input'),value=document.createElement('output');
    line.textContent=label;
    Object.assign(range,{type:'range',min,max,step,value:data[key]});
    range.dataset.key=key;
    const text=()=>value.textContent=(ms?Math.round(data[key]*1000)+' ms':data[key]+' dB');
    range.oninput=()=>{data[key]=range.valueAsNumber;text();if(key==='threshold')stale=true;update()};
    text();line.append(value,range);parent.append(line);
  }
  const build=commit=>withDucking(tracks,Number(bed.value),plan,commit?scanned:null);
  let shown=0;
  function page(){
    let to=Math.min(shown+100,plan.dips.length);
    for(;shown<to;shown++){
      const d=plan.dips[shown],row=document.createElement('div');
      const check=document.createElement('input'),listen=document.createElement('button'),label=document.createElement('span');
      check.type='checkbox';check.checked=d.enabled;check.ariaLabel='Include dip';
      check.onchange=()=>{d.enabled=check.checked;update()};
      label.textContent=d.start.toFixed(2)+' to '+d.end.toFixed(2)+' s';
      row.append(check,label);
      slider(row,d,'shift','Timing',-.5,.5,.01,true);slider(row,d,'adjustment','Extra dip',-12,12,.5);
      listen.textContent='Listen';
      listen.onclick=async()=>{
        try{
          if(stale||scanning)return;
          const from=Math.round(RATE*Math.max(0,d.start+d.shift-plan.attack-.7));
          const until=Math.min(from+15*RATE,Math.round(RATE*(d.end+d.shift+plan.hold+plan.release+1)));
          await play({from,until,work:build(),all:true});
        }catch(e){out.textContent=e.message}
      };
      row.append(listen);list.append(row);
    }
    $('more').hidden=shown>=plan.dips.length;
  }
  function display(){
    list.replaceChildren();shown=0;page();update();
    if(!plan.dips.length)list.textContent='Choose the music bed and speech tracks, then find dips.';
  }
  function invalidate(){
    epoch++;scanning=false;stale=true;pause();update();
  }
  function load(){
    epoch++;pause();scanning=false;stale=false;scanned=null;
    const saved=tracks[bed.value]?.duck;
    plan=saved?structuredClone(saved):{...defaults,voices:[],dips:[]};
    mics.replaceChildren();
    tracks.forEach((t,i)=>{
      if(i===Number(bed.value))return;
      const line=document.createElement('div'),label=document.createElement('span'),c=document.createElement('input');
      label.textContent=(i+1)+' · '+t.name;label.title=t.name;
      c.type='checkbox';c.ariaLabel='Speech · '+label.textContent;c.value=i;c.checked=voiceSelected(saved,t);
      c.onchange=invalidate;
      line.append(c,label);mics.append(line);
    });
    const controls=$('controls');
    controls.replaceChildren();
    slider(controls,plan,'threshold','Threshold',-75,-18,1);
    slider(controls,plan,'reduction','Reduction',1,36,.5);
    slider(controls,plan,'attack','Attack',.01,1,.01,true);
    slider(controls,plan,'hold','Hold',0,1,.01,true);
    slider(controls,plan,'release','Release',.02,2,.01,true);
    out.textContent=saved?'Refresh after a speech edit. Manual clip fades stay in place.':'';
    if(saved?.voiceKeys&&saved.voiceKeys.length!==sources().length)
      out.textContent='A saved speech track is missing. Choose its replacement before refreshing.';
    display();
  }
  bed.replaceChildren(...tracks.map((t,i)=>new Option((i+1)+' · '+t.name,i)));
  bed.value=String(tracks[index]?index:tracks.length-1);bed.onchange=load;
  $('scan').onclick=async()=>{
    const id=++epoch,voices=sources();
    pause();scanning=true;update();
    try{
      const levels=await speechReading(voices,fraction=>{
        if(id!==epoch||!panel.open)throw Error('Scan cancelled');
        out.textContent='Scanning · '+Math.round(fraction*100)+'%';
      });
      if(id!==epoch)return;
      plan.dips=dips(levels,plan.threshold);scanned=voices;
      stale=false;out.textContent=plan.dips.length?'Review or skip individual dips before applying.':'No speech above this threshold.';
      display();
    }catch(e){if(id===epoch)out.textContent=e.message}
    finally{if(id===epoch){scanning=false;update()}}
  };
  $('apply').onclick=()=>{
    try{result=build(true);panel.close()}catch(e){out.textContent=e.message}
  };
  $('remove').onclick=()=>{
    result=tracks.map((t,i)=>{if(i!==Number(bed.value))return t;const {duck,...rest}=t;return rest});
    panel.close();
  };
  $('more').onclick=page;
  $('stop').onclick=pause;
  load();
  try{await dialog('#duck-dialog');return result}
  finally{pause();epoch++}
}
