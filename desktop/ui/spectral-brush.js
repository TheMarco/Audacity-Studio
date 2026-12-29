import {reviewBlock} from './repair-review.js';

export function brushBounds(strokes,n,rate){
  let a=n,b=0;
  if(!strokes.some(s=>!s.erase))throw Error('Paint a sound first.');
  for(const {dt,points} of strokes){
    for(const [t] of points){a=Math.min(a,t-dt);b=Math.max(b,t+dt)}
  }
  if(b<=a)throw Error('Paint a sound first.');
  return [Math.max(0,Math.floor(a-rate*.3)),Math.min(n,Math.ceil(b+rate*.3))];
}

export async function applyBrush(channels,strokes,operation,rate,gain,feather,worker){
  const [a,b]=brushBounds(strokes,channels[0].length,rate);
  const trimmed=strokes.map(s=>({...s,dt:Math.min(s.dt,b-a),
    points:s.points.map(([t,y])=>[t-a,y])}));
  const request={action:'spectral',operation,gain,feather,strokes:trimmed};
  const pcm=await reviewBlock(channels.map(ch=>ch.subarray(a,b)),request,null,worker);
  if(operation!=='solo' && pcm.changed===0)throw Error('The painted area has no audible change.');
  return {start:a,end:b,channels:pcm.channels};
}

export function configureBrush({dialog,$,rate,channels,canvas,box,point,view,draw,busy,notify,preparePreview,stopPreview,apply}){
  const mode=$('.spx-paint'),controls=$('.spx-brush'),operation=$('.spx-operation');
  const radius=$('.spx-radius'),feather=$('.spx-feather'),gain=$('.spx-depth');
  const overlay=document.createElement('canvas');
  const strokes=[];
  let active=false,current=null,press=null,working=false;
  const valid=()=>strokes.some(s=>!s.erase);
  function sync(){
    const enabled=valid()&&!busy()&&!working;
    for(const id of ['.spx-solo','.spx-apply','.spx-prev-orig','.spx-prev-proc'])$(id).disabled=!enabled;
    $('.spx-unpaint').disabled=!strokes.length||working;
    mode.disabled=working;
    controls.inert=working;
    gain.disabled=operation.value!=='reduce';
    $('.spx-note').textContent=strokes.length+' strokes · '+radius.value+' px · '+feather.value+'% feather · '+
       (operation.value==='reduce'?gain.value+' dB':'Interpolate');
  }
  mode.onclick=()=>{
    if(working||busy())return;
    stopPreview();active=!active;
    dialog.classList.toggle('painting',active);
    mode.setAttribute('aria-pressed',String(active));
    mode.textContent=active?'Rectangle tool':'Spectral brush';
    current=null;
    notify(active?'Trace a sound. Alt-drag erases. Use Solo mask to hear it alone.':'Drag to select a rectangle.');
    draw();
  };
  $('.spx-unpaint').onclick=()=>{stopPreview();strokes.pop();draw()};
  $('.spx-erase').onclick=e=>{
    const b=e.currentTarget;
    b.setAttribute('aria-pressed',String(b.getAttribute('aria-pressed')!=='true'));
  };
  for(const control of [operation,feather,gain,radius])control.oninput=()=>{stopPreview();draw()};
  function add(e){
    const {x,y}=point(e),{w,h}=box(),v=view();
    const next=[v.start+Math.max(0,Math.min(1,x/w))*(v.end-v.start),1-Math.max(0,Math.min(1,y/h))];
    const last=current.points.at(-1);
    if(last&&Math.hypot((last[0]-next[0])/current.dt,(last[1]-next[1])/current.dy)<.08)return;
    current.points.push(next);draw();
  }
  function down(e){
    if(working||busy()||e.button!==0||current)return;
    stopPreview();e.preventDefault();canvas.setPointerCapture(e.pointerId);press=e.pointerId;
    const {w,h}=box(),v=view(),r=radius.valueAsNumber;
    current={dt:Math.max(1,r/w*(v.end-v.start)),dy:r/h,erase:e.altKey||$('.spx-erase').getAttribute('aria-pressed')==='true',points:[]};
    strokes.push(current);add(e);
  }
  function move(e){if(current&&press===e.pointerId)add(e)}
  function end(e){if(current&&press===e.pointerId){current=null;press=null;draw()}}
  canvas.addEventListener('pointercancel',end);
  canvas.addEventListener('lostpointercapture',end);

  function plot(ctx,w,h,ox,oy){
    const v=view(),d=v.end-v.start;
    overlay.width=w;overlay.height=h;
    const g=overlay.getContext('2d');
    for(const s of strokes){
      const rx=w*s.dt/d,ry=h*s.dy;
      g.save();g.scale(rx,ry);g.globalCompositeOperation=s.erase?'destination-out':'source-over';
      g.lineCap='round';g.lineJoin='round';g.strokeStyle='#54e6ff';
      g.beginPath();
      for(const [x,y] of s.points)g.lineTo(w*(x-v.start)/d/rx,h*(1-y)/ry);
      if(s.points.length===1)g.lineTo(w*(s.points[0][0]-v.start)/d/rx+.00001,h*(1-s.points[0][1])/ry);
      for(const k of [0,.22,.5,.85]){
        g.lineWidth=2*(1-k*feather.valueAsNumber*.01);
        g.globalAlpha=s.erase?.8:.29;g.stroke();
      }
      g.restore();
    }
    ctx.save();ctx.globalAlpha=.76;ctx.drawImage(overlay,ox,oy);ctx.restore();
  }
  async function process(which){
    if(working||!valid()||busy())return;
    const preview=which==='apply'?null:preparePreview();
    if(!preview)stopPreview();
    working=true;sync();
    try{
      notify('Preparing spectral mask…');
      const [a,b]=brushBounds(strokes,channels[0].length,rate);
      if(which==='original'){if(await preview.play(channels,a,b))notify('Playing original audio.');return}
      const result=await applyBrush(channels,strokes,which==='solo'?'solo':operation.value,rate,gain.valueAsNumber,feather.valueAsNumber/100);
      if(!dialog.open)return;
      if(which==='apply'){
        const complete=channels.map((ch,i)=>{const out=ch.slice();out.set(result.channels[i],a);return out});
        apply(complete);return;
      }
      if(await preview.play(result.channels,0,b-a))notify(which==='solo'?'Playing only the mask.':'Playing the proposed repair.');
    }catch(e){
      if(preview&&!preview.active())return;
      stopPreview();notify(e.message,true);
    }
    finally{working=false;sync()}
  }
  $('.spx-solo').onclick=()=>process('solo');
  return {get active(){return active},down,move,end,plot,process,sync};
}
