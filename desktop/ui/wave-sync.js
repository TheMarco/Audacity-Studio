import {fftInPlace} from './fft.js';
import {RATE} from './session.js';

// Correlate 6 kHz windows, then refine the peak in the original samples.
// Zero padding keeps the end of one clip from wrapping into the other.
export function matchAudio(ref,moving){
  const hz=6000,step=RATE/hz,length=Math.min(ref.length,moving.length);
  if(length<RATE*.2||length>RATE*18)throw Error('Choose clips at least 0.2 seconds long.');
  const n=Math.floor(length/step),size=2**Math.ceil(Math.log2(n*2));
  function transform(src){
    const re=new Float64Array(size),im=new Float64Array(size),energy=new Float64Array(n+1);
    let mean=0;
    for(let i=0;i<length;i++)mean+=src[i];
    mean/=length;
    let previous=0,carry=0;
    for(let i=0;i<n;i++){
      // Spread each transient across adjacent bins. A slate that falls
      // on a bin boundary must still match one recorded half a bin later.
      let avg=carry;carry=0;
      for(let j=0;j<step;j++){
        const sample=(src[i*step+j]-mean)/step,weight=(j+.5)/step;
        avg+=sample*(1-weight);carry+=sample*weight;
      }
      if(i===n-1)avg+=carry;
      re[i]=avg-.95*previous;previous=avg;
      energy[i+1]=energy[i]+re[i]*re[i];
    }
    fftInPlace(re,im);return {re,im,energy,mean};
  }
  const a=transform(ref),b=transform(moving);
  for(let i=0;i<size;i++){
    const v=a.re[i]*b.re[i]+a.im[i]*b.im[i];
    // Conjugate the cross spectrum to invert with our forward FFT.
    a.im[i]=a.re[i]*b.im[i]-a.im[i]*b.re[i];a.re[i]=v;
  }
  fftInPlace(a.re,a.im);
  const maxLag=Math.min(hz*12,Math.floor(n*3/4));
  function strength(lag){
    const x=Math.max(0,lag),y=Math.max(0,-lag);
    const e1=a.energy[n-y]-a.energy[x],e2=b.energy[n-x]-b.energy[y];
    if(e1<a.energy[n]*.07||e2<b.energy[n]*.07||!(e1*e2>1e-14))return 0;
    // A small overlap that happens to contain a single identical
    // impact is weaker evidence than several shared events.
    const coverage=Math.sqrt(e1/a.energy[n]*e2/b.energy[n]);
    return a.re[lag<0?size+lag:lag]/size/Math.sqrt(e1*e2)*(.5+.5*coverage);
  }
  let best=0,runner=0,winner=0;
  for(let i=-maxLag;i<=maxLag;i++){
    const v=strength(i);if(Math.abs(v)>Math.abs(best)){best=v;winner=i}
  }
  for(let i=-maxLag;i<=maxLag;i++)if(Math.abs(i-winner)>hz/50)runner=Math.max(runner,Math.abs(strength(i)));
  const coarse=winner*step,stride=Math.max(1,Math.floor(length/36000));
  // Never skip a one-sample transient, even when limiting the work
  // required to refine a long take at its original sample rate.
  const peaks=new Uint32Array(Math.ceil(length/stride));
  for(let i=0,p=0;i<length;i+=stride,p++){
    let pick=i;
    for(let j=i+1;j<Math.min(i+stride,length);j++)
      if(Math.abs(moving[j]-b.mean)>Math.abs(moving[pick]-b.mean))pick=j;
    peaks[p]=pick;
  }
  let offset=coarse,refined=0;
  for(let delay=coarse-step-2;delay<=coarse+step+2;delay++){
    let ab=0,aa=0,bb=0;
    for(let i=0;i<peaks.length;i++){
      const j=peaks[i];
      if(j+delay<0)continue;
      if(j+delay>=length)break;
      const x=ref[j+delay]-a.mean,y=moving[j]-b.mean;aa+=x*x;bb+=y*y;ab+=x*y;
    }
    const v=aa*bb>1e-14?ab/Math.sqrt(aa*bb):0;
    if(Math.abs(v)>Math.abs(refined)){refined=v;offset=delay}
  }
  const confidence=Math.min(1,Math.max(Math.abs(refined),Math.abs(best)))*
    Math.max(0,Math.min(1,(Math.abs(best)-runner)/.18));
  let strongest=0,anchor=0;
  for(const j of peaks){
    const i=j+offset;
    if(i<0||i>=length)continue;
    const value=Math.abs((ref[i]-a.mean)*(moving[j]-b.mean));
    if(value>strongest){strongest=value;anchor=i}
  }
  return {offset,confidence,anchor,inverted:(Math.abs(refined)>=.32?refined:best)<0};
}
// A camera or field recorder may have scratch audio on just one side,
// with a louder, unrelated source on the other. Try every channel pair.
export function matchChannels(reference,moving){
  const matches=[];
  for(const a of reference)for(const b of moving)matches.push(matchAudio(a,b));
  matches.sort((a,b)=>b.confidence-a.confidence);
  const best=matches[0];
  if(matches.some(m=>m.confidence>=Math.max(.5,best.confidence-.08)&&Math.abs(best.offset-m.offset)>.002*RATE))
    throw Error('The channels suggest different offsets. Choose recordings with one shared event.');
  return best;
}

export function syncWindows(len){
  const span=Math.min(18*RATE,len<5*RATE?len:Math.floor(len/2));
  const middle=Math.min(18*RATE,len);
  return span===len?[[0,len]]:[[0,span],[len-span,span],[Math.floor((len-middle)/2),middle]];
}

export function assess(readings){
  const valid=readings.filter(m=>m.confidence>=.32);
  if(!valid.length)throw Error('No reliable match. Check that both clips contain the same event.');
  const offsets=valid.map(m=>m.offset);
  const delta=(Math.max(...offsets)-Math.min(...offsets))/RATE;
  if(delta>.002)throw Error('Possible clock drift · The passages disagree by '+(delta*1000).toFixed(2)+' ms. No audio moved.');
  return {...valid.sort((a,b)=>b.confidence-a.confidence)[0],partial:valid.length<readings.length};
}
export function excerpts(track,clip,start,length){
  return track.channels.map(c=>c.slice(clip.start+start,clip.start+start+length));
}
export function alignedTracks(tracks,index,clip,at,ignoreGroups=false){
  if(clip.locked||clip.group&&!ignoreGroups)throw Error('Unlock the clip or temporarily ignore its group before syncing.');
  if(at<0)throw Error('The aligned clip would start before zero. Move both later or reverse the reference.');
  if(at+clip.frames>RATE*86400)throw Error('The clip would run past the timeline.');
  const lane=tracks[index];
  if(lane.clips.some(c=>c!==clip&&c.at<at+clip.frames&&c.at+c.frames>at))throw Error('Another clip occupies that position.');
  const moved={...clip,at};
  return tracks.map(t=>t===lane?{...t,clips:t.clips.map(c=>c===clip?moved:c)}:t);
}

export async function syncView(tracks,focus,dialog,pause,play,ignoreGroups=false){
  const $=name=>document.querySelector('#sync-'+name);
  const clips=tracks.flatMap((t,i)=>t.clips.map(c=>({t,c,i})));
  const moving=$('moving'),ref=$('reference'),out=$('notice');
  for(const menu of [moving,ref]){
    menu.replaceChildren(...clips.map(({t,c},i)=>new Option(t.name+' · '+(c.label||c.sourceName||'Clip')+' · '+(c.at/RATE).toFixed(3)+' s',i)));
  }
  moving.value=String(Math.max(0,clips.findIndex(p=>p.c===focus)));
  ref.value=String(clips.findIndex(p=>p.t!==clips[moving.value].t));
  let plan=null,worker=null;
  function reset(){
    pause();worker?.terminate();worker=null;plan=null;
    $('preview').disabled=$('apply').disabled=true;
    const valid=clips[ref.value]&&clips[moving.value]&&clips[ref.value].t!==clips[moving.value].t;
    out.textContent=valid?'Find a match before moving the clip.':'Choose clips on different tracks.';
    $('find').disabled=!valid;
  }
  ref.onchange=moving.onchange=reset;
  reset();
  $('find').onclick=()=>{
    reset();
    const a=clips[ref.value],b=clips[moving.value];
    try{
      const len=Math.min(a.c.frames,b.c.frames);
      const windows=syncWindows(len),readings=[];
      const active=new Worker(new URL('./sync-worker.js',import.meta.url),{type:'module'});
      worker=active;
      function send(){
        const [from,n]=windows[readings.length];
        const pair=[excerpts(a.t,a.c,from,n),excerpts(b.t,b.c,from,n)];
        active.postMessage(pair,pair.flat().map(v=>v.buffer));
      }
      $('find').disabled=true;out.textContent='Checking common audio…';
      worker.onmessage=({data:reading})=>{
        if(worker!==active)return;
        if(!reading.error){
          reading.anchor+=windows[readings.length][0];
          readings.push(reading);
          if(readings.length<windows.length&&(readings.length<2||!readings.some(m=>m.confidence>=.32))){
            send();return;
          }
        }
        $('find').disabled=false;active.terminate();worker=null;
        if(reading.error){out.textContent=reading.error;return}
        try{
          const data=assess(readings),at=a.c.at+data.offset;
          const updated=alignedTracks(tracks,b.i,b.c,at,ignoreGroups);
          const overlap=Math.max(a.c.at,at);
          const from=Math.max(overlap,a.c.at+data.anchor-RATE*2);
          plan={tracks:updated,trackIndex:b.i,clipIndex:b.t.clips.indexOf(b.c),from,
            until:Math.min(from+10*RATE,a.c.at+a.c.frames,at+b.c.frames)};
          out.textContent=((at-b.c.at)*1000/RATE).toFixed(3)+' ms · '+Math.round(100*data.confidence)+'% confidence'
            +(data.inverted?' · Opposite polarity':'')+(data.partial?' · Only one passage matched':'')
            +(b.c.at===at?' · Already aligned':'');
          $('preview').disabled=false;$('apply').disabled=b.c.at===at;
        }catch(e){out.textContent=e.message}
      };
      worker.onerror=()=>{if(worker===active){reset();out.textContent='Unable to read the sync analysis.'}};
      send();
    }catch(e){reset();out.textContent=e.message}
  };
  $('preview').onclick=()=>{
    const a=clips[ref.value],b=clips[moving.value];
    const pair=plan.tracks.map((t,i)=>{
      if(i!==a.i&&i!==b.i)return {...t,mute:true,solo:false};
      const target=i===b.i?plan.clipIndex:a.t.clips.indexOf(a.c);
      return {...t,mute:false,solo:false,clips:[{...t.clips[target],muted:false}]};
    });
    play({work:pair,all:true,from:plan.from,until:plan.until});
  };
  $('stop').onclick=pause;
  try{return await dialog('#sync-dialog')==='apply'?plan:null}
  finally{worker?.terminate();pause()}
}
