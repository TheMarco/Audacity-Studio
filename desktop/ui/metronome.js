import {RATE,UNITS} from './session.js';

const key='Studio.metronome';
const initial={mode:'off',level:-18,bars:0,bpm:120,beats:4,unit:4};
const valid=c=>c&&['off','record','both'].includes(c.mode)&&Number.isInteger(c.bars)&&c.bars>=0&&c.bars<=2&&
  Number.isInteger(c.level)&&c.level>=-48&&c.level<=-6&&Number.isInteger(c.beats)&&c.beats>=1&&c.beats<=16&&
  UNITS.includes(c.unit)&&Number.isFinite(c.bpm)&&c.bpm>=20&&c.bpm<=400;
export function clickSettings(){
  try{
    const saved=JSON.parse(localStorage.getItem(key));
    if(valid(saved))return saved;
  }catch{}
  return {...initial};
}
const timing=(prefs,grid)=>grid?.mode==='musical'?grid:prefs;
export function clickPlan(prefs,grid,record){
  const continuous=prefs.mode==='both'||(record&&prefs.mode==='record');
  const bars=record?prefs.bars:0;
  if(!continuous&&!bars)return null;
  if(!valid(prefs))throw Error('Check the metronome settings');
  const {bpm,beats,unit}=timing(prefs,grid);
  return {bpm,beats,unit,bars,continuous,level:prefs.level};
}
const beatFrames=p=>RATE*240/p.bpm/p.unit;
export const countFrames=p=>p?Math.round(beatFrames(p)*p.bars*p.beats):0;

// Use a short look-ahead for long sessions. The only connection is to
// the monitor gain, downstream of the rack and level meters.
export function scheduleClick(ctx,output,p,frame,until,start){
  const active=new Set(),period=beatFrames(p),count=countFrames(p);
  const pulses=[1000,1500].map((hz,k)=>{
    const buf=ctx.createBuffer(1,Math.ceil(ctx.sampleRate*.02),ctx.sampleRate);
    const data=buf.getChannelData(0),level=10**(p.level/20)*(k?1:.62);
    for(let i=0;i<data.length;i++){
      const t=i/ctx.sampleRate;
      data[i]=level*(1-t*50)**2*Math.sin(Math.PI*2*hz*t);
    }
    return buf;
  });
  let timer,lead=0,beat=Math.ceil((frame-.499999)/period);
  function schedule(){
    const elapsed=(ctx.currentTime-start)*RATE;
    const limit=elapsed+RATE*2;
    while(true){
      const counting=lead<p.bars*p.beats;
      if(!counting&&(!p.continuous||Math.round(beat*period)>=until))return;
      const offset=counting?Math.round(lead*period):count+Math.round(beat*period)-frame;
      if(offset>limit)break;
      const strong=(counting?lead++:beat++)%p.beats===0;
      if(offset<elapsed-1)continue;
      const source=ctx.createBufferSource();
      source.buffer=pulses[+strong];
      source.connect(output);active.add(source);
      source.onended=()=>{source.disconnect();active.delete(source)};
      source.start(start+offset/RATE);
    }
    timer=setTimeout(schedule,250);
  }
  schedule();
  return ()=>{clearTimeout(timer);for(const src of active){src.stop();src.disconnect()}active.clear()};
}

export async function editClick(prefs,grid,dialog){
  const el=id=>document.getElementById('click-'+id);
  const fixed=grid.mode==='musical';
  const read=()=>({mode:el('mode').value,bars:+el('bars').value,level:+el('level').value,
    bpm:fixed?prefs.bpm:+el('bpm').value,beats:fixed?prefs.beats:+el('beats').value,unit:fixed?prefs.unit:+el('unit').value});
  function show(){
    const c=read();
    el('level-db').textContent=c.level+' dB';
    el('apply').disabled=!valid(c);
    el('detail').textContent=!valid(c)?'Use 20 to 400 BPM and 1 to 16 beats per bar.':
      c.bars?'Recording starts after '+(countFrames(clickPlan(c,grid,true))/RATE).toFixed(2)+' seconds of clicks.':
      'Recording starts immediately.';
  }
  function fill(c){
    const values={...c,...timing(c,grid)};
    for(const k of Object.keys(initial)){
      el(k).value=String(values[k]);
      el(k).oninput=show;
      el(k).disabled=fixed&&['bpm','beats','unit'].includes(k);
    }
    show();
  }
  el('source').textContent=fixed?'Tempo and meter follow the musical grid. Change them in Grid.':
    'Using the time grid. This tempo and meter apply to the click only.';
  el('reset').onclick=()=>fill(initial);
  el('apply').onclick=()=>el('settings').close('save');
  fill(prefs);
  if(await dialog('#click-settings')!=='save')return prefs;
  const next=read();
  if(!valid(next))return prefs;
  try{localStorage.setItem(key,JSON.stringify(next))}catch{}
  return next;
}
