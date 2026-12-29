import {fftMagDb} from './spectrum.js';
import {RATE,gainRange} from './session.js';
const buffer=new Float32Array(1024);
const stereo=[new Float32Array(1024),new Float32Array(1024)];
const db=v=>20*Math.log10(v);
const proportion=v=>Math.max(0,Math.min(1,1+db(v)/60));
const label=v=>v?db(v).toFixed(1):'−∞';

export function measure(samples){
  let peak=0,sum=0;
  for(const value of samples){
    peak=Math.max(peak,Math.abs(value));
    sum+=value*value;
  }
  return {peak,rms:Math.sqrt(sum/samples.length)};
}
export function correlation(left,right){
  let dot=0,l=0,r=0;
  for(let i=0;i<left.length;i++){
    dot+=left[i]*right[i];l+=left[i]*left[i];r+=right[i]*right[i];
  }
  return l&&r?Math.max(-1,Math.min(1,dot/Math.sqrt(l*r))):null;
}

export function createMixer({linkSlider,toggle,choose,color,dragTrack,bindSolo}){
  const panel=document.querySelector('#deck'), strips=document.querySelector('#strips');
  const scope=document.querySelector('#scope'), display=scope.querySelector('canvas');
  const ctx=display.getContext('2d');
  const meters=Array.from(document.querySelectorAll('#master .meter'));
  const caption=document.querySelector('#master output');
  const indicator=scope.querySelector('output');
  const mixer=document.querySelector('#mixer'), analyzer=document.querySelector('#analyzer');
  let channels=[],peak=0,last=0,frequency=false,current=null;
  const fft=document.querySelector('#fft');
  fft.onclick=()=>{
    frequency=!frequency;
    fft.setAttribute('aria-pressed',String(frequency));
    display.setAttribute('aria-label',frequency?'Left and right spectrum':'Left and right waveforms and stereo phase');
    last=0;draw(current);
  };
  function spectrum(){
    const x=f=>720*Math.log(f/40)/Math.log(600);
    ctx.font='11px monospace';
    for(const f of [50,100,200,500,1000,2000,5000,10000,20000]){
      ctx.fillStyle='#29313e';ctx.fillRect(x(f),0,1,116);
      ctx.fillStyle='#99a9b8';ctx.fillText(f<1000?String(f):f/1000+'k',x(f)-8,130);
    }
    for(const v of [0,30,60,90]){
      ctx.fillStyle='#27313b';ctx.fillRect(0,v*1.2+2,720,1);
      ctx.fillStyle='#b4bec9';ctx.fillText(v?'-'+v:'0',3,11+v*1.2);
    }
    stereo.forEach((samples,c)=>{
      const bins=fftMagDb(samples);
      ctx.strokeStyle=c?'#ffbe70':'#63e9db';
      ctx.beginPath();
      for(let i=1;i<bins.length;i++){
        const y=Math.min(116,Math.max(2,2-1.2*(bins[i]+6.02)));
        ctx.lineTo(x(i*RATE/samples.length),y);
      }
      ctx.stroke();
    });
  }
  function select(index){
    channels.forEach((strip,i)=>strip.classList.toggle('selected',i===index));
  }
  function labelStrip(strip,name){
    const heading=strip.querySelector('.strip-name');
    heading.textContent=heading.title=name;
    strip.querySelector('.strip-gain').setAttribute('aria-label',name+' gain');
    const pan=strip.querySelector('.strip-pan');
    pan.setAttribute('aria-label',name+' '+pan.title.toLowerCase());
    for(const key of ['mute','solo'])strip.querySelector('.'+key).setAttribute('aria-label',key+' '+name);
  }
  function sync(i,key,value){
    const el=channels[i];
    if(!el)return;
    if(key==='name'){
      labelStrip(el,value);
    }else{
      el.querySelector('.strip-'+key).value=value;
      el.querySelector('.read-'+key).textContent=key==='gain'?(value<=-119.5?'−∞':value.toFixed(1))+' dB':
        value===0?'C':(value<0?'L':'R')+Math.round(Math.abs(value)*100);
    }
  }
  function build(tracks,index){
    const left=strips.scrollLeft;
    panel.hidden=!tracks.length||![mixer,analyzer].some(b=>b.getAttribute('aria-pressed')==='true');
    mixer.disabled=analyzer.disabled=!tracks.length;
    if(panel.hidden||strips.hidden){channels=[];strips.replaceChildren();return}
    channels=tracks.map((t,i)=>{
      const strip=document.createElement('section');
      strip.className='strip';strip.style.setProperty('--tint',color(i));
      strip.innerHTML='<button class="strip-name"></button><div class="mix-pan"><input class="strip-pan" type="range" min="-1" max="1" step=".01"><span class="read-pan"></span></div><div class="mix-fader"><input class="strip-gain" type="range" min="-60" max="12" step=".1"><div class="meter"><div></div></div><div class="mix-switch"><button class="mute">M</button><button class="solo">S</button></div></div><output class="read-gain"></output>';
      strip.querySelector('.strip-pan').title=t.audacityMix?'Balance':'Pan';
      const fader=strip.querySelector('.strip-gain');
      [fader.min,fader.max]=gainRange(t);
      labelStrip(strip,t.name);
      strip.querySelector('.strip-name').onclick=()=>choose(i);
      dragTrack?.(strip.querySelector('.strip-name'),strip,i);
      for(const key of ['gain','pan']){
        const slider=strip.querySelector('.strip-'+key);
        linkSlider(slider,i,key);
      }
      for(const key of ['mute','solo']){
        const btn=strip.querySelector('.'+key);
        btn.setAttribute('aria-pressed',String(t[key]));
        if(key==='solo'&&bindSolo)bindSolo(btn,i);
        else btn.onclick=e=>toggle(i,key,e);
      }
      return strip;
    });
    strips.replaceChildren(...channels);
    strips.scrollLeft=left;
    tracks.forEach((t,i)=>{sync(i,'gain',t.gain);sync(i,'pan',t.pan)});
    select(index);
  }
  function draw(playback){
    current=playback;
    if(panel.hidden)return;
    if(playback&&performance.now()-last<30)return;
    last=performance.now();
    if(!strips.hidden)for(let i=0;i<channels.length;i++){
      let level=0;
      for(const tap of playback?.strips[i]?.tap()??[]){
        tap.getFloatTimeDomainData(buffer);
        level=Math.max(level,measure(buffer).peak);
      }
      channels[i].querySelector('.meter div').style.height=proportion(level)*100+'%';
    }
    const stats=stereo.map((samples,i)=>{
      if(playback)playback.meters[i].getFloatTimeDomainData(samples);
      else samples.fill(0);
      const result=measure(samples);
      meters[i].firstElementChild.style.height=proportion(result.peak)*100+'%';
      return result;
    });
    peak=Math.max(peak,stats[0].peak,stats[1].peak);
    caption.textContent=label(peak)+' dBFS';
    caption.classList.toggle('over',peak>1);
    if(scope.hidden)return;
    const [l,r]=stereo;
    const phase=correlation(l,r);
    indicator.textContent='RMS  '+stats.map(s=>label(s.rms)).join(' / ')+' dBFS    ·    Correlation  '+(phase===null?'—':phase.toFixed(2));
    ctx.clearRect(0,0,720,134);
    if(frequency)return spectrum();
    for(let i=0;i<2;i++){
      const y=33+68*i;
      ctx.fillStyle='#34434a';ctx.fillRect(0,y,540,1);
      ctx.beginPath();
      for(let j=0;j<l.length;j++)ctx.lineTo(j*540/l.length,y-30*Math.max(-1,Math.min(1,stereo[i][j])));
      ctx.strokeStyle=i?'#68abff':'#54dec9';ctx.stroke();
    }
    ctx.save();ctx.translate(628,67);ctx.fillStyle='#34434a';
    ctx.fillRect(-66,0,132,1);ctx.fillRect(0,-66,1,132);
    ctx.fillStyle='#76e2cb99';
    for(let i=0;i<l.length;i++)ctx.fillRect((r[i]-l[i])*32,-(r[i]+l[i])*32,1.5,1.5);
    ctx.restore();
  }
  const reset=()=>{peak=0;last=0;draw(null)};
  document.querySelector('#master button[title="Clear peak hold"]').onclick=reset;
  return {build,select,sync,draw,reset};
}
