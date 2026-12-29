import {crossfade,transitionPair,transitionEdge,law} from './clip-tools.js';
import {RATE} from './session.js';
import {audio,graph} from './audio.js';

export async function transitionView(track,index,near,dialog,master,buses){
  const pair=transitionPair(track.clips,index,near),{a,b,start,until,frames}=pair;
  const el=key=>document.getElementById('transition-'+key);
  const out=el('out'),inc=el('in'),link=el('link'),width=el('width'),listen=el('play'),info=el('status');
  const shapes=['Linear','Equal power','Slow start','Fast start'];
  for(const picker of [out,inc])picker.replaceChildren(...shapes.map((n,i)=>new Option(n,i)));
  const tail=transitionEdge(a,false),head=transitionEdge(b,true);
  out.value=String(tail?.shape??1);inc.value=String(head?.shape??1);
  link.checked=out.value===inc.value;
  width.min=String(1000/RATE);width.max=String(1000*frames/RATE);
  width.value=String(1000*Math.min(tail?.frames??head?.frames??frames,frames)/RATE);
  let next,player,request=0,loop=false,timer;
  function stop(){
    request++;loop=false;clearTimeout(timer);player?.stop();player=null;listen.textContent='Loop preview';
  }
  async function audition(){
    const token=++request;
    try{
      const first=Math.max(0,start-.4*RATE),end=Math.min(b.at+b.frames,until+.4*RATE);
      if(end-first>RATE*120)throw Error('Shorten the overlap to under two minutes to audition it.');
      const ctx=await audio();
      if(token!==request)return;
      const offline=new OfflineAudioContext(2,end-first,RATE);
      graph(offline,[{...track,clips:next,mute:false,solo:false}],first,false,false,end,master,0,buses);
      const buffer=await offline.startRendering();
      if(token!==request)return;
      const source=ctx.createBufferSource();source.buffer=buffer;source.loop=true;source.connect(ctx.destination);
      player?.stop();player=source;source.start();
    }catch(e){if(token===request){stop();info.textContent=e.message}}
  }
  function changed(){
    inc.disabled=link.checked;
    if(link.checked)inc.value=out.value;
    try{
      const opts={frames:Math.round(width.valueAsNumber*RATE/1000),out:Number(out.value),in:Number(inc.value),near};
      next=crossfade(track.clips,index,opts);
      const f=opts.frames/frames;
      for(const [i,line] of el('dialog').querySelectorAll('polyline').entries()){
        const points=Array.from({length:161},(_,x)=>{
          const u=(x/160-(1-f)/2)/f;
          return [x*3,125-120*law(i?opts.in:opts.out,i?u:1-u)].join(',');
        });
        line.setAttribute('points',points.join(' '));
      }
      info.textContent='Overlap '+(1000*frames/RATE).toFixed(2)+' ms · '+opts.frames+' fade frames · Original clip timing and gain points stay in place.';
      listen.disabled=el('apply').disabled=false;
      if(loop){clearTimeout(timer);timer=setTimeout(audition,100)}
    }catch(e){next=null;stop();listen.disabled=el('apply').disabled=true;info.textContent=e.message}
  }
  listen.onclick=()=>{if(loop)stop();else{loop=true;listen.textContent='Stop preview';audition()}};
  for(const field of [out,inc,link,width])field.oninput=changed;
  changed();
  try{if(await dialog('#transition-dialog')==='apply')return next}
  finally{
    stop();
    for(const field of [out,inc,link,width])field.oninput=null;
    listen.onclick=null;
  }
}
