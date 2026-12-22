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

const glyphs=[
  [14,17,17,17,17,17,14],[4,12,4,4,4,4,14],[14,17,1,2,4,8,31],
  [30,1,1,14,1,1,30],[2,6,10,18,31,2,2],[31,16,16,30,1,1,30],
  [6,8,16,30,17,17,14],[31,1,2,4,8,8,8],[14,17,17,14,17,17,14],
  [14,17,17,15,1,2,12],[0,0,4,0,4,0,0],[0,0,0,0,0,0,4]
];
export function clock(canvas,position,peak) {
  const ctx=canvas.getContext('2d');
  const label=time(position);
  canvas.setAttribute('aria-label',label);
  ctx.clearRect(0,0,488,86);
  let x=8;
  const step=label.length>9?6:7;
  for(const c of label) {
    const rows=glyphs['0123456789:.'.indexOf(c)];
    const narrow=c==='.'||c===':';
    if(narrow)x-=step*2;
    for(let row=0;row<7;row++) for(let col=0;col<5;col++){
      if(rows[row]&(16>>col)) {
        ctx.fillStyle='#87f5de';
        ctx.fillRect(x+col*step,19+row*7,step-1,6);
      }
    }
    x+=(narrow?4:6)*step;
  }
  ctx.fillStyle='#eed194';
  ctx.font='600 18px monospace';
  ctx.fillText('48 kHz',369,36);
  for(let i=0;i<18;i++){
    ctx.fillStyle=i/18<peak?(i<13?'#61dfab':i<16?'#fbcb56':'#fa535b'):'#173030';
    ctx.fillRect(368+i*6,49,5,14);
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
function envelope(ch) {
  if(peaks.has(ch)) return peaks.get(ch);
  const data=new Float32Array(Math.ceil(ch.length/block)*2);
  for(let i=0;i<ch.length;i++){
    const at=Math.floor(i/block)*2;
    data[at]=Math.min(data[at],ch[i]);
    data[at+1]=Math.max(data[at+1],ch[i]);
  }
  peaks.set(ch,data);
  return data;
}

export function waveform(canvas,channels,clip,tint,scale,scroll,width) {
  const left=Math.floor(clip.at*scale);
  const offset=Math.max(0,scroll-left);
  const w=Math.ceil(Math.min(clip.frames*scale-offset,width+scroll-left-offset));
  if(w<=0){canvas.width=0;return}
  canvas.style.left=offset+'px';
  const height=canvas.clientHeight;
  const ctx=surface(canvas,w,height);
  const half=height/(2*channels.length);
  ctx.fillStyle=tint;
  const step=1/scale;
  channels.forEach((ch,index)=>{
    const cache=step>=block*2 ? envelope(ch) : null;
    const center=half*(1+2*index);
    // Measure the visible region only. Preserve the boundaries of trimmed clips.
    for(let x=0;x<w;x++){
      let a=clip.start+Math.floor((x+offset)*step);
      const b=clip.start+Math.min(clip.frames,Math.ceil((x+offset+1)*step));
      let lo=0,hi=0;
      while(a<b) {
        if(cache && a%block===0 && a+block<=b){
          const j=a/block*2;
          lo=Math.min(lo,cache[j]);hi=Math.max(hi,cache[j+1]);
          a+=block;
        } else {
          lo=Math.min(lo,ch[a]);hi=Math.max(hi,ch[a++]);
        }
      }
      const factor=half*.94;
      ctx.fillRect(x,center-hi*factor,1,Math.max(.8,(hi-lo)*factor));
    }
  });
}
