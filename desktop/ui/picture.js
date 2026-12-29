import {videoRates,fps,timecode,parseCode,videoFrame,audioFrame,validPicture} from './timecode.js';

// Session files contain an opaque key and the movie timing only. A user may
// choose to cache a local copy here, or relink the file after reopening.
function fileStore(key,file){
  return new Promise((resolve,reject)=>{
    const req=indexedDB.open('StudioPictures',1);
    req.onupgradeneeded=()=>req.result.createObjectStore('media');
    req.onerror=()=>reject(req.error);
    req.onsuccess=()=>{
      const db=req.result,tx=db.transaction('media',file?'readwrite':'readonly'),s=tx.objectStore('media');
      const item=file?s.put(file,key):s.get(key);
      tx.oncomplete=()=>{db.close();resolve(item.result)};
      tx.onabort=()=>{db.close();reject(tx.error)};
    };
  });
}
export function pictureView({read,update,cursor,go,onResize,guard}){
  const $=id=>document.getElementById('picture-'+id),panel=$('panel'),movie=$('movie'),button=$('toggle');
  const local=new Map(),lengths=new Map();
  let source=null,last=null,current=null,sequence=0,clock=0,motion=0;
  for(const rate of videoRates)$('fps').add(new Option(rate,rate));
  const message=text=>{$('notice').textContent=text};
  const mute=()=>{movie.defaultMuted=true;movie.muted=true;movie.volume=0};
  mute();
  movie.onvolumechange=()=>{if(!movie.muted||movie.volume!==0)mute()};
  // The reference may be the first thing in an empty project. Preserve
  // its extent across document switches, independently of the audio mix.
  function extent(){
    if(!current||panel.hidden||!lengths.has(current.id))return 0;
    const stop=lengths.get(current.id)+current.movieAt/fps(current.rate);
    return Math.round(Math.max(0,Math.min(86400,stop))*48000);
  }
  movie.onloadedmetadata=()=>{
    if(!current||!source||movie.currentSrc!==source||!Number.isFinite(movie.duration))return;
    lengths.set(current.id,movie.duration);
    last=null;sync(clock,motion);onResize();
  };
  movie.onerror=()=>{if(source)message('Cannot play this movie. Relink a format supported by this computer.')};
  function release(){
    movie.pause();movie.removeAttribute('src');movie.load();
    if(source)URL.revokeObjectURL(source);
    source=null;last=null;
  }
  function sync(sample,rate){
    clock=sample;motion=rate;
    if(!current||panel.hidden)return;
    const vframe=videoFrame(sample,current.rate);
    const tc=timecode(vframe+current.offset,current.rate);
    if($('code').textContent!==tc)$('code').textContent=tc;
    if(!source||!Number.isFinite(movie.duration)||movie.duration<=0)return;
    const speed=fps(current.rate),at=sample/48000-current.movieAt/speed;
    if(rate>0&&rate<=2&&at>=0&&at<movie.duration){
      if(last!==null||!movie.seeking&&Math.abs(movie.currentTime-at)>1.5/speed)movie.currentTime=at;
      last=null;
      if(movie.playbackRate!==rate)movie.playbackRate=rate;
      if(movie.paused)movie.play().catch(e=>{if(e.name!=='AbortError')message('Use Play to resume the movie.')});
    }else{
      movie.pause();
      const target=Math.max(0,Math.min(movie.duration-.5/speed,(vframe-current.movieAt)/speed));
      if(last!==target){
        last=target;
        // Aim just inside the requested frame, away from codec timestamp rounding.
        movie.currentTime=Math.min(movie.duration,target+.001/speed);
      }
    }
  }
  async function refresh(force=false){
    const next=read();
    if(!force&&next===current)return;
    const id=++sequence,changed=current?.id!==next?.id;
    if(changed)release();
    current=next;last=null;
    if(panel.hidden)return;
    $('name').textContent=next?.name??'Reference picture';
    $('controls').hidden=!next;
    $('link').textContent=next?'Relink…':'Link movie…';
    message('Picture only · Movie audio stays out of playback and exports.');
    if(!next)return;
    $('fps').value=next.rate;$('offset').value=timecode(next.offset,next.rate);
    $('at').value=next.movieAt;$('snap').checked=next.snap;
    sync(cursor(),motion);
    if(!source){
      const file=local.get(next.id)??await fileStore(next.id).catch(()=>null);
      if(id!==sequence||panel.hidden)return;
      if(!file)return message('Locate this movie on your computer to restore the picture.');
      source=URL.createObjectURL(file);movie.src=source;
    }
  }
  button.onclick=()=>{
    panel.hidden=!panel.hidden;button.setAttribute('aria-pressed',String(!panel.hidden));
    if(panel.hidden){release();sequence++}
    else refresh(true);
    onResize();
  };
  $('close').onclick=()=>button.click();
  $('link').onclick=()=>$('file').click();
  $('file').onchange=()=>{
    const file=$('file').files[0];$('file').value='';
    if(!file||guard())return;
    const id=crypto.randomUUID();
    const guide={rate:$('fps').value||'23.976',offset:0,movieAt:0,snap:true,...read(),id,name:file.name};
    if(!validPicture(guide))return message('Choose a movie with a shorter file name.');
    local.set(id,file);update(guide);
    if($('cache').checked)fileStore(id,file).catch(()=>{
      if(current?.id===id)message('Couldn’t cache this movie. Relink it when you reopen the session.');
    });
    else message('Linked for this visit. Relink the movie here when reopening the session.');
  };
  $('remove').onclick=()=>{if(!guard())update(undefined)};
  $('snap').onchange=()=>{if(guard())$('snap').checked=current?.snap??false;else update({...read(),snap:$('snap').checked})};
  $('set').onclick=()=>{
    try{
      if(guard())return;
      const rate=$('fps').value,movieAt=$('at').valueAsNumber,offset=parseCode($('offset').value.trim(),rate);
      const value={...read(),rate,movieAt,offset};
      if(!validPicture(value))throw Error('Use a whole start frame within the timeline.');
      update(value);
    }catch(e){message(e.message)}
  };
  function step(delta){
    if(guard()||!current)return;
    const rate=current.rate,n=videoFrame(cursor(),rate);
    go(audioFrame(Math.max(0,n+delta),rate));
  }
  $('back').onclick=()=>step(-1);$('forward').onclick=()=>step(1);
  $('go').onkeydown=e=>{
    if(e.key!=='Enter'||guard()||!current)return;
    try{
      const frame=parseCode(e.target.value.trim(),current.rate)-current.offset;
      if(frame<0)throw Error('This code is before timeline zero.');
      go(audioFrame(frame,current.rate));e.target.value='';
    }catch(e){message(e.message)}
  };
  return {sync,refresh,step,extent};
}
