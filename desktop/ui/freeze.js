import {RATE,extraTail} from './session.js';
import {installPrint,unfreeze,playbackTrack} from './freeze-state.js';
import {graph} from './audio.js';
import {finiteSamples} from './wav.js';

export function withTail(track,seconds){
  if(!Number.isFinite(seconds)||seconds<0||seconds>120)throw Error('Enter 0 to 120 seconds of extra tail.');
  if(track.printed)throw Error('Unfreeze the track first.');
  const end=track.clips.reduce((n,c)=>c.muted?n:Math.max(n,c.at+c.frames),0);
  if(end+Math.round(seconds*RATE)>86400*RATE)throw Error('The tail extends past the session limit.');
  return {...track,extraTail:seconds};
}

export async function freezeTrack(track,tail,render=print){
  if(!Number.isFinite(tail)||tail<0||tail>120)throw Error('Enter 0 to 120 seconds of extra tail.');
  const source=unfreeze(track);
  const clips=source.clips.filter(c=>!c.muted);
  if(!clips.length)throw Error('Choose a track with audible clips.');
  const at=clips.reduce((n,c)=>Math.min(n,c.at),Infinity);
  const end=clips.reduce((n,c)=>Math.max(n,c.at+c.frames),0);
  const until=end+Math.round(tail*RATE),frames=until-at;
  if(until>86400*RATE)throw Error('The tail extends past the session limit.');
  const channels=await render({...source,route:undefined,gain:0,pan:0,mute:false,solo:false},at,until);
  let hasDecay=false;
  for(const c of channels){
    if(c.length!==frames||!finiteSamples(c))throw Error('Incomplete render. The original track is unchanged.');
    if(tail>0&&c.subarray(end-at).some(x=>Math.abs(x)>.000001))hasDecay=true;
    if(tail>0&&c.subarray(Math.max(end-at,c.length-480)).some(x=>Math.abs(x)>.001))
      throw Error('The effect is still audible at the end. Increase the tail and try again.');
  }
  return installPrint(withTail(source,hasDecay||source.room?.mix?tail:0),{at,channels});
}
async function print(t,at,until){
  const count=t.channels.length,ctx=new OfflineAudioContext(count,until-at,RATE);
  graph(ctx,[t],at,false,count===1,until);
  const buffer=await ctx.startRendering();
  return Array.from({length:count},(_,i)=>buffer.getChannelData(i));
}

export async function freezeDialog(track,dialog){
  const $=id=>document.getElementById('freeze-'+id),panel=$('dialog');
  const tail=$('tail'),note=$('notice');
  tail.value=extraTail(track);
  $('name').textContent=track.name;note.textContent='';
  let result;
  const update=()=>{
    const seconds=tail.valueAsNumber;
    const t=playbackTrack(track),start=t.clips.reduce((n,c)=>Math.min(n,c.at),Infinity);
    const end=t.clips.reduce((n,c)=>Math.max(n,c.at+c.frames),0);
    const size=Math.max(0,(end-start+seconds*RATE)*t.channels.length*4);
    $('size').textContent=Number.isFinite(size)?'About '+(size/1048576).toFixed(1)+' MB of extra session audio.':'';
  };
  tail.oninput=update;update();
  let pass=0;
  $('only').onclick=()=>{
    try{result=withTail(track,tail.valueAsNumber);panel.close()}catch(e){note.textContent=e.message}
  };
  $('only').disabled=$('start').disabled=tail.disabled=false;
  $('start').onclick=async()=>{
    const id=++pass;
    try{
      $('only').disabled=$('start').disabled=tail.disabled=true;note.textContent='Rendering effects…';
      const t=await freezeTrack(track,tail.valueAsNumber);
      if(id===pass&&panel.open){result=t;panel.close()}
    }catch(e){if(id===pass)note.textContent=e.message}
    finally{if(id===pass)$('only').disabled=$('start').disabled=tail.disabled=false}
  };
  try{await dialog('#freeze-dialog');return result}
  finally{pass++}
}
