import {RATE} from './session.js';
import {audio} from './audio.js';
import {options} from './arrangement-view.js';
import {time} from './graphics.js';
import {frozenHint} from './source-fx.js';

// File drops preserve complete sources, including the handles outside In/Out.
// Each destination receives one PCM allocation regardless of the batch size.
export function place(tracks,sources,lane,at,mode='stack'){
  if(!Number.isSafeInteger(at)||at<0||!sources.length)throw Error('Choose audio and a valid start time.');
  const first=tracks[lane];
  if(lane!==-1&&!first)throw Error('Choose a destination track.');
  const sequence=mode==='sequence',result=tracks.slice(),target=first??sources[0],joined=[],separate=[];
  if(target.sourceFX)throw Error(frozenHint);
  let next=at;
  for(const [i,t] of sources.entries()){
    const c=t.clips[0],a=sequence?next:at;
    if(!c||t.clips.length!==1||a+c.frames>RATE*86400)throw Error('The audio does not fit within the timeline.');
    const clip={...c,at:a};
    if(sequence||first&&i===0){
      if(t.channels.length!==target.channels.length)throw Error('Use matching channel counts or stack the files on new tracks.');
      if(first?.clips.some(p=>p.at<a+c.frames&&a<p.at+p.frames))throw Error('Audio already occupies that range. Choose a gap or a new track.');
      joined.push({t,clip});
    }else separate.push({...t,clips:[clip]});
    next=a+c.frames;
  }
  if(joined.length){
    let total=first?.channels[0].length??0;
    const clips=first?.clips.map(c=>({...c,first:c.first??0,last:c.last??total}))??[];
    for(const {t,clip} of joined){
      const base=total;
      total+=t.channels[0].length;
      clips.push({...clip,label:clip.label??t.name,start:base+clip.start,first:base,last:total});
    }
    const channels=target.channels.map((_,i)=>{
      const dst=new Float32Array(total);
      if(first)dst.set(first.channels[i]);
      let offset=first?.channels[i].length??0;
      for(const {t} of joined){dst.set(t.channels[i],offset);offset+=t.channels[i].length}
      return dst;
    });
    const t={...target,channels,clips};
    if(first)result[lane]=t;else result.push(t);
  }
  result.push(...separate);
  return {tracks:result,trackIndex:first?lane:tracks.length,clipIndex:first?.clips.length??0};
}

const $=s=>document.querySelector(s);
function drawSource(c,planes){
  const w=c.width,h=c.height,ctx=c.getContext('2d');
  ctx.clearRect(0,0,w,h);
  if(!planes)return;
  const size=planes[0].length;
  ctx.fillStyle='#66daca';
  for(let x=0;x<w;x++){
    let high=0;
    const a=Math.floor(x*size/w),b=Math.ceil((x+1)*size/w);
    for(let j=a;j<b;j+=Math.max(1,Math.floor((b-a)/128)))high=Math.max(high,Math.abs(planes[0][j]));
    const y=Math.max(1,Math.min(h/2,high*h/2));
    ctx.fillRect(x,h/2-y,1,2*y);
  }
}

export async function previewFiles({files,tracks,lane,at,dialog,read,preview}){
  if(!files.length)return;
  const root=$('#insert-dialog'),file=$('#source-file'),play=$('#media-play'),repeat=$('#media-loop'),mode=$('#place-mode');
  const scrub=$('#media-seek'),where=$('#place-track'),start=$('#place-time'),apply=$('#place-apply');
  const hint=$('#media-notice'),here=$('#media-location'),inPoint=$('#media-in'),outPoint=$('#media-out');
  const wave=$('#source-wave');
  options(file,files.map((f,i)=>[i,(i+1)+' · '+f.name]),0);
  options(where,[[-1,'New track(s)'],...tracks.map((t,i)=>[i,(i+1)+' · '+t.name])],lane);
  mode.value=preview||files.length===1?'one':'stack';mode.parentElement.hidden=files.length===1;
  start.value=String(at/RATE);
  let token=0,loaded,player,raf=0;
  function pause(){
    if(player){player.onended=null;player.stop();player.disconnect();player=null}
    cancelAnimationFrame(raf);play.textContent='Play';
  }
  function show(){
    here.textContent=time(+scrub.value);
    const a=+inPoint.value,b=+outPoint.value;
    apply.disabled=!loaded||mode.value==='one'&&!(a>=0&&b>a&&b<=+scrub.max/RATE+1e-8);
    if(!loaded)return;
    const mark=$('#source-mark');
    mark.style.left=(a*RATE/Number(scrub.max)*100)+'%';
    mark.style.width=Math.max(0,(b-a)*RATE/Number(scrub.max)*100)+'%';
    mark.hidden=mode.value!=='one';
    hint.textContent=apply.disabled?'Choose valid In and Out points.':mode.value==='one'?
      'Only the selected file range will be inserted.':mode.value==='stack'?
      'All files start together. The first uses the chosen track.':'All files follow one another on the same track.';
  }
  async function load(){
    pause();
    const rev=++token;loaded=null;
    hint.textContent='Reading audio…';drawSource(wave);
    apply.disabled=play.disabled=scrub.disabled=true;
    try{
      const sources=await read(files[+file.value]);
      if(token!==rev)return;
      loaded=sources;
      const frames=sources[0].clips[0].frames;
      scrub.max=frames;scrub.value=0;inPoint.value=0;outPoint.value=frames/RATE;
      drawSource(wave,sources[0].channels);
      play.disabled=scrub.disabled=false;show();
    }catch(e){if(token===rev)hint.textContent=e.message||String(e)}
  }
  file.onchange=load;mode.onchange=show;repeat.checked=false;
  for(const p of [inPoint,outPoint])p.oninput=()=>{pause();mode.value='one';show()};
  $('#mark-in').onclick=()=>{inPoint.value=+scrub.value/RATE;inPoint.oninput()};
  $('#mark-out').onclick=()=>{outPoint.value=+scrub.value/RATE;outPoint.oninput()};
  scrub.oninput=()=>{pause();show()};
  wave.onclick=e=>{
    if(!loaded)return;
    const rect=wave.getBoundingClientRect();
    scrub.value=Math.round((e.clientX-rect.left)/rect.width*(+scrub.max));scrub.oninput();
  };
  play.onclick=async()=>{
    if(player){pause();return}
    if(!loaded)return;
    const rev=token;
    try{
      const ctx=await audio();
      if(token!==rev||!root.open||player)return;
      const a=Math.round(+inPoint.value*RATE),b=Math.round(+outPoint.value*RATE);
      if(!Number.isFinite(a)||!Number.isFinite(b)||a<0||b<=a||b>+scrub.max)return;
      const startFrame=+scrub.value>=a&&+scrub.value<b?+scrub.value:a;
      const planes=loaded[0].channels;
      const buf=ctx.createBuffer(planes.length,b-a,RATE);
      planes.forEach((ch,i)=>buf.copyToChannel(ch.subarray(a,b),i));
      const p=player=ctx.createBufferSource();
      p.buffer=buf;p.loop=repeat.checked;p.connect(ctx.destination);
      const origin=ctx.currentTime;
      p.onended=()=>{if(player===p){pause();scrub.value=a;show()}};
      p.start(origin,(startFrame-a)/RATE);play.textContent='Pause';
      function tick(){
        if(p!==player)return;
        const now=startFrame-a+Math.round((ctx.currentTime-origin)*RATE);
        scrub.value=a+(p.loop?now%(b-a):Math.min(now,b-a));show();
        raf=requestAnimationFrame(tick);
      }
      tick();
    }catch(e){pause();hint.textContent=e.message||String(e)}
  };
  repeat.onchange=()=>{if(player)player.loop=repeat.checked};
  const opened=dialog('#insert-dialog');load();
  const answer=await opened;
  token++;pause();
  if(answer!=='apply'||!loaded)return;
  let sources=[];
  if(mode.value==='one'){
    const a=Math.round(+inPoint.value*RATE),b=Math.round(+outPoint.value*RATE);
    if(!(a>=0&&b>a&&b<=loaded[0].clips[0].frames))throw Error('Invalid source range.');
    sources=loaded.map(t=>({...t,clips:[{...t.clips[0],start:a,frames:b-a}]}));
  }else{
    for(const [i,f] of files.entries())sources.push(...(i===+file.value?loaded:await read(f)));
  }
  return place(tracks,sources,Number(where.value),Math.round(start.valueAsNumber*RATE),mode.value);
}
