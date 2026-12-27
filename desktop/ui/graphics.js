import {clockFace,narrowFace,samplesFace,captionFace} from './lcd-font.js';
import {RATE} from './session.js';

const paths = {
  home:'M5 5v14M19 5 8 12l11 7Z',stop:'M5 5h14v14H5Z',play:'M6 4l13 8-13 8Z',
  pause:'M5 5h4v14H5ZM15 5h4v14h-4Z',rec:'M12 3a9 9 0 1 0 .001 0',
  loop:'M3 11V9q0-3 3-3h14l-3-3m3 3-3 3M21 13v2q0 3-3 3H4l3 3m-3-3 3-3',
  save:'M4 3h13l4 4v14H3V3ZM7 3v6h9V3M7 21v-8h10v8',
  export:'M12 15V2m-5 5 5-5 5 5M5 10H3v11h18V10h-2',
  new:'M6 2h8l5 5v15H5V2ZM14 2v6h5M9 14h6m-3-3v6',
  add:'M2 7V5h8l2 2h10v13H2ZM9 14h6m-3-3v6',
  undo:'M8 4 2 10l6 6M3 10h11q7 0 7 9',redo:'M16 4l6 6-6 6m5-6H10q-7 0-7 9',
  split:'M8 10 21 3M8 14l13 7M9 7a3.5 3.5 0 1 0 0 .01M9 17a3.5 3.5 0 1 0 0 .01M13 4v2m0 5v2m0 5v2',
  delete:'M3 6h18M9 6V3h6v3M5 6l1 15h12l1-15M10 10v7m4-7v7',
  grid:'M3 8h18M3 16h18M8 3v18m8-18v18',minus:'M5 12h14',plus:'M5 12h14m-7-7v14',
  side:'M3 4h18v16H3ZM14 4v16'
};

export function icon(button,key) {
  const svg=document.createElementNS('http://www.w3.org/2000/svg','svg');
  const path=document.createElementNS(svg.namespaceURI,'path');
  svg.setAttribute('viewBox','0 0 24 24');
  svg.setAttribute('aria-hidden','true');
  path.setAttribute('d',paths[key]);
  path.setAttribute('stroke','currentColor');
  path.setAttribute('fill',['stop','play','pause','rec','home'].includes(key)?'currentColor':'none');
  path.setAttribute('stroke-width','1.85');
  path.setAttribute('stroke-linejoin','round');
  path.setAttribute('stroke-linecap','round');
  svg.append(path);
  button.querySelector('svg')?.remove();
  button.prepend(svg);
}

export function time(frames) {
  const ms=Math.floor(frames*1000/RATE);
  const two=n=>String(n).padStart(2,'0');
  return two(Math.floor(ms/60000))+':'+two(Math.floor(ms/1000)%60)+'.'+String(ms%1000).padStart(3,'0');
}

// Use whole physical pixels for each lit cell and the same pitch for both
// channels, the sample-rate label and the time counter.
function lcd(ctx,label,face,x,y,spacing,pitch) {
  const {width,height,bits,dot,order}=face;
  const cell=(a,b)=>ctx.fillRect(a*pitch,b*pitch,pitch,pitch);
  for(const ch of label){
    const rows=bits[order.indexOf(ch)];
    if(rows){
      for(let row=0;row<height;row++)for(let col=0;col<width;col++){
        if(rows[row] & (1<<(width-1-col)))cell(x+col,y+row);
      }
      x+=width+spacing;
    }else{
      const bottom=height-dot;
      const quarter=Math.floor(bottom/4);
      const offsets=ch==='.'?[bottom]:[quarter,bottom-quarter];
      for(const dy of offsets)ctx.fillRect(x*pitch,(y+dy)*pitch,dot*pitch,dot*pitch);
      x+=dot+spacing;
    }
  }
}
export function clock(canvas,position,levels,hasAudio=true) {
  const pitch=window.devicePixelRatio>=1.5?2:1;
  const w=canvas.clientWidth, h=canvas.clientHeight;
  if(canvas.width!==w*pitch||canvas.height!==h*pitch){
    canvas.width=w*pitch; canvas.height=h*pitch;
  }
  const ctx=canvas.getContext('2d');
  const label=time(position);
  canvas.setAttribute('aria-label',label);
  ctx.clearRect(0,0,canvas.width,canvas.height);
  const start=w-56;
  const n=label.length-2;
  const face=[clockFace,narrowFace,samplesFace,captionFace].find(f=>n*f.width+2*f.dot+(n+1)*2<start-8)??captionFace;
  const size=n*face.width+2*face.dot+(n+1)*2;
  ctx.fillStyle='#87f5de';
  lcd(ctx,label,face,Math.floor((start-size)/2),Math.floor((h-face.height)/2),2,pitch);
  ctx.fillStyle='#75939666';
  ctx.fillRect(start*pitch,5*pitch,1,(h-10)*pitch);
  if(hasAudio){
    ctx.fillStyle='#eed194';
    lcd(ctx,'48.0K',captionFace,start+9,4,2,pitch);
  }
  for(let channel=0;channel<2;channel++){
    const level=levels[channel];
    for(let i=0;i<23;i++){
      ctx.fillStyle=i/23<level?(i<17?'#61dfab':i<20?'#fbcb56':'#fa535b'):'#173030';
      ctx.fillRect((start+6+i*2)*pitch,(19+channel*8)*pitch,pitch,6*pitch);
    }
  }
  if(pitch>1){
    ctx.fillStyle='#05101855';
    for(let x=1;x<w*pitch;x+=pitch)ctx.fillRect(x,0,1,h*pitch);
    for(let y=1;y<h*pitch;y+=pitch)ctx.fillRect(0,y,w*pitch,1);
  }
}

export function surface(canvas,w,h) {
  const ratio=Math.min(window.devicePixelRatio||1,2);
  canvas.style.width=w+'px';
  canvas.width=Math.ceil(w*ratio);
  canvas.height=Math.ceil(h*ratio);
  const ctx=canvas.getContext('2d');
  ctx.scale(ratio,ratio);
  return ctx;
}

// The peak cache is tied to immutable PCM and shared across clip edits and undo.
const peaks=new WeakMap();
const block=128;
const overviewBlock=block*32;
// While opening a session, reduce each incoming window before the next
// asynchronous read. Never cache samples that haven't been loaded yet.
export function waveformPeaks(ch,loaded=ch.length) {
  let cache=peaks.get(ch);
  if(!cache){
    cache={data:new Float32Array(Math.ceil(ch.length/block)*2),next:0};
    peaks.set(ch,cache);
  }
  const limit=loaded>=ch.length?ch.length:loaded-loaded%block;
  for(let i=cache.next;i<limit;i+=block){
    const stop=Math.min(i+block,limit);
    let lo=Infinity,hi=-Infinity;
    for(let j=i;j<stop;j++){
      const sample=ch[j];
      if(sample<lo)lo=sample;
      if(sample>hi)hi=sample;
    }
    const at=i/block*2;
    cache.data[at]=lo;
    cache.data[at+1]=hi;
  }
  cache.next=Math.max(cache.next,limit);
  return cache.data;
}

// A three-hour track has over four million 128-frame bins per channel.
// Reduce complete groups once for wide views, using the finer bins and
// original samples at each pixel boundary. Only called after the last read.
function overviewPeaks(ch){
  const cache=peaks.get(ch);
  if(cache.overview)return cache.overview;
  const data=new Float32Array(Math.floor(ch.length/overviewBlock)*2);
  const group=2*overviewBlock/block;
  for(let i=0,j=0;i<data.length;i+=2){
    let lo=Infinity,hi=-Infinity;
    const end=j+group;
    for(;j<end;j+=2){
      lo=Math.min(lo,cache.data[j]);
      hi=Math.max(hi,cache.data[j+1]);
    }
    data[i]=lo;data[i+1]=hi;
  }
  return cache.overview=data;
}

// Keep channels on the same display scale. Measure only visible bins so that
// quiet passages grow as louder transients leave the view.
export function waveform(canvas,channels,clip,tint,scale,scroll,width,zoom=1,vertical='auto') {
  const left=Math.floor(clip.at*scale);
  const offset=Math.max(0,scroll-left);
  const w=Math.ceil(Math.min(clip.frames*scale-offset,width+scroll-left-offset));
  if(w<=0){canvas.width=0;return}
  canvas.style.left=offset+'px';
  const height=canvas.clientHeight;
  const ctx=surface(canvas,w,height);
  const half=height/(2*channels.length);
  const step=1/scale;
  let peak=0;
  const bins=channels.map(ch=>{
    const cache=step>=block*2 ? waveformPeaks(ch) : null;
    const overview=step>=overviewBlock*2 ? overviewPeaks(ch) : null;
    const bins=new Float32Array(w*2);
    for(let x=0;x<w;x++){
      let a=clip.start+Math.floor((x+offset)*step);
      const b=clip.start+Math.min(clip.frames,Math.ceil((x+offset+1)*step));
      let lo=Infinity,hi=-Infinity;
      if(cache){
        const next=Math.min(b,Math.ceil(a/block)*block);
        for(;a<next;a++){
          lo=Math.min(lo,ch[a]);hi=Math.max(hi,ch[a]);
        }
        while(a+block<=b){
          if(overview && a%overviewBlock===0 && a+overviewBlock<=b){
            const j=a/overviewBlock*2;
            lo=Math.min(lo,overview[j]);hi=Math.max(hi,overview[j+1]);
            a+=overviewBlock;
          }else{
            const j=a/block*2;
            lo=Math.min(lo,cache[j]);hi=Math.max(hi,cache[j+1]);
            a+=block;
          }
        }
      }
      for(;a<b;a++){
        lo=Math.min(lo,ch[a]);hi=Math.max(hi,ch[a]);
      }
      if(lo>hi)continue;
      bins[x*2]=lo;bins[x*2+1]=hi;
      peak=Math.max(peak,-lo,hi);
    }
    return bins;
  });
  const mult=vertical==='auto'?Math.max(1,Math.min(Math.sqrt(zoom),32,1/peak)):Number(vertical);
  const factor=half*.94*mult;
  ctx.fillStyle=tint;
  bins.forEach((values,index)=>{
    const center=half*(1+2*index);
    const y=v=>center-Math.max(-half+1,Math.min(half-1,v*factor));
    ctx.globalAlpha=.24;
    ctx.fillRect(0,center,w,1);
    if(index)ctx.fillRect(0,center-half,w,1);
    ctx.globalAlpha=1;
    let previous=y(values[0]);
    for(let x=0;x<w;x++){
      const top=y(values[2*x+1]),bottom=y(values[2*x]);
      ctx.fillRect(x,Math.min(previous,top),1,Math.max(1,Math.max(previous,bottom)-Math.min(previous,top)));
      previous=(top+bottom)/2;
    }
  });
}
