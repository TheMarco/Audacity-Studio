import {audio} from './audio.js';
import {RATE} from './session.js';
import {icon} from './graphics.js';

// The same clock and cursor serve the dry and wet versions. Only keep a
// short audition buffer, even when the user applies an edit to a long take.
export function comparison(root,source,frames){
  const $=s=>root.querySelector(s);
  const canvas=$('canvas'),toggle=$('.listen'),original=$('.before'),result=$('.after');
  let dry=source.map(c=>c.subarray(0,frames)),wet=null,markers=[];
  let position=0,start=0,active=null,serial=0,request=0,processed=false;
  const duration=frames/RATE;
  icon(toggle,'play');
  function peaks(data){
    const count=Math.min(1000,frames),peaks=new Float32Array(count);
    for(const channel of data){
      for(let i=0;i<count;i++){
        let value=peaks[i];
        const end=Math.floor((i+1)*frames/count);
        for(let j=Math.floor(i*frames/count);j<end;j++)value=Math.max(value,Math.abs(channel[j]));
        peaks[i]=value;
      }
    }
    return peaks;
  }
  const before=peaks(dry);
  let after=[];
  function cursor(){
    return active?Math.min(duration,active.context.currentTime-start):position;
  }
  function draw(){
    const time=cursor();
    $('.elapsed').textContent=time.toFixed(1)+' s / '+duration.toFixed(1)+' s';
    const scale=window.devicePixelRatio||1;
    canvas.width=Math.round(canvas.clientWidth*scale);
    canvas.height=Math.round(canvas.clientHeight*scale);
    const ctx=canvas.getContext('2d'),w=canvas.width,h=canvas.height;
    const trace=processed?after:before;
    const max=Math.max(.1,...before,...after);
    ctx.fillStyle=processed?'#7bdcc6':'#5ea9a4';
    trace.forEach((level,i)=>{
      const dy=Math.max(.6,h*.43*level/max);
      ctx.fillRect(i*w/trace.length,h/2-dy,w/trace.length+.5,dy*2);
    });
    ctx.lineWidth=scale;ctx.strokeStyle='#f4bd53cd';ctx.beginPath();
    for(const [a,b] of markers){
      ctx.moveTo(a*w/frames,2);ctx.lineTo(b*w/frames,10*scale);ctx.lineTo(b*w/frames,h);
    }
    ctx.stroke();
    ctx.fillStyle='#ffffffec';ctx.fillRect(w*time/duration,0,1.5*scale,h);
    canvas.setAttribute('aria-valuenow',String(Math.round(100*time/duration)));
  }
  function frame(){
    draw();
    if(active)request=requestAnimationFrame(frame);
  }
  function pause(){
    serial++;
    cancelAnimationFrame(request);
    if(active){
      position=cursor();
      active.onended=null;active.stop();active.disconnect();active=null;
    }
    icon(toggle,'play');toggle.setAttribute('aria-label','Play preview');
    draw();
  }
  async function play(){
    const token=++serial;
    try{
      const ctx=await audio();
      if(serial!==token)return;
      const samples=processed?wet:dry;
      const buffer=ctx.createBuffer(samples.length,frames,RATE);
      samples.forEach((ch,i)=>buffer.copyToChannel(ch,i));
      const node=ctx.createBufferSource();
      node.buffer=buffer;node.connect(ctx.destination);
      if(position>=duration)position=0;
      active=node;
      node.onended=()=>{
        if(active!==node)return;
        node.disconnect();active=null;position=0;pause();
      };
      start=ctx.currentTime-position;node.start(0,position);
      icon(toggle,'pause');toggle.setAttribute('aria-label','Pause preview');frame();
    }catch(e){pause();$('.notice').textContent=e.message||String(e)}
  }
  function select(b,at){
    const resume=!!active;
    pause();
    if(at!==undefined)position=Math.min(duration,Math.max(0,at));
    processed=b&&!!wet;
    original.setAttribute('aria-pressed',String(!processed));
    result.setAttribute('aria-pressed',String(processed));
    draw();if(resume)play();
  }
  toggle.onclick=()=>active?pause():play();
  original.onclick=()=>select(false);
  result.onclick=()=>select(true);
  canvas.onclick=e=>select(processed,duration*e.offsetX/canvas.clientWidth);
  canvas.onkeydown=e=>{
    if(['ArrowRight','ArrowLeft'].includes(e.key)){
      e.preventDefault();select(processed,cursor()+(e.key==='ArrowLeft'?-.25:.25));
    }
  };
  const resize=new ResizeObserver(draw);
  resize.observe(canvas);draw();
  return {pause,
    replay(){pause();select(true,0);play()},
    set(render,index=0,autoplay=true){
      const resume=autoplay?document.hasFocus():!!active;
      pause();
      wet=render?.parts[index]??null;after=wet?peaks(wet):[];
      markers=render?.report.markers??[];result.disabled=!wet;
      select(!!wet);
      if(wet&&resume)play();
    },
    close(){pause();resize.disconnect()}
  };
}
