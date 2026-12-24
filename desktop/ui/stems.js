import {makeTrack} from './session.js';
import {clipAudio} from './engine.js';
import {time} from './graphics.js';

const four=['Vocals','Drums','Bass','Other'];
const pair=['Vocals','Instrumental'];
const names={
  vocals:pair, fineVocals:pair, drums:['Drums','Without drums'],
  four, fineFour:four, six:['Vocals','Drums','Bass','Guitar','Piano','Other']
};
const block=65536;
const sleep=ms=>new Promise(resolve=>setTimeout(resolve,ms));

// Don't mutate session state until every channel of every stem has arrived.
// The input is the clicked clip, including its trims, before the mixer.
export async function separateClip(track,clip,{mode,device,mute},signal,progress,invoke){
  const [left,right=left]=clipAudio(track,clip);
  const frames=clip.frames;
  if(!names[mode]||!frames||left.length!==frames||right.length!==frames)
    throw Error('Choose a complete audio clip.');
  const check=()=>{if(signal.aborted)throw new DOMException('Split cancelled','AbortError')};
  check();
  const id=await invoke('stem_begin',{mode,device,frames});
  let backend='';
  try{
    for(let offset=0;offset<frames;offset+=block){
      check();
      const size=Math.min(block,frames-offset);
      const packet=new Uint8Array(4+size*8);
      new DataView(packet.buffer).setUint32(0,id,true);
      const stereo=new Float32Array(packet.buffer,4);
      for(let i=0;i<size;i++){
        stereo[2*i]=left[offset+i];stereo[2*i+1]=right[offset+i];
      }
      await invoke('stem_write',packet);
      progress('Preparing clip',(offset+size)/frames);
    }
    check();
    await invoke('stem_start',{id});
    for(;;){
      check();
      const {done,progress:p}=await invoke('stem_poll',{id});
      backend=p.backend||backend;
      progress([p.stage,backend].filter(Boolean).join(' · '),p.fraction);
      if(done)break;
      await sleep(160);
    }
    const stems=[];
    for(const [part,name] of names[mode].entries()){
      check();
      const channels=[new Float32Array(frames),new Float32Array(frames)];
      for(let offset=0;offset<frames;offset+=block){
        check();
        const size=Math.min(block,frames-offset);
        const data=await invoke('stem_read',{id,part,offset,frames:size});
        if(data.byteLength!==size*8)throw Error('Incomplete audio for '+name);
        const stereo=new Float32Array(data);
        for(let i=0;i<size;i++){
          const l=stereo[2*i],r=stereo[2*i+1];
          if(!Number.isFinite(l)||!Number.isFinite(r))throw Error('Invalid audio for '+name);
          channels[0][offset+i]=l;channels[1][offset+i]=r;
        }
        progress('Adding '+name,(part+(offset+size)/frames)/names[mode].length);
      }
      const stem=makeTrack(name,channels,clip.at);
      if(clip.curve)stem.clips[0].curve=clip.curve;
      Object.assign(stem,{gain:track.gain,pan:track.pan,mute:!mute,solo:mute&&track.solo});
      stems.push(stem);
    }
    check();
    return {source:mute?{...track,mute:true,solo:false}:track,stems,backend};
  }finally{
    await invoke('stem_end',{id});
  }
}

export async function splitStems(track,clip){
  const invoke=window.__TAURI__.core.invoke;
  const options=await invoke('stem_options');
  if(!options.available)throw Error('This build does not include local stem separation.');
  const dialog=document.querySelector('#stems-dialog');
  const field=id=>dialog.querySelector('#stem-'+id);
  const layout=field('layout'), model=field('model'), device=field('device');
  const mute=field('mute'), start=field('start'), cancel=field('cancel');
  const meter=field('progress'), error=field('error');
  field('name').textContent=track.name;
  field('length').textContent=time(clip.frames);
  device.querySelector('[value=directml]').disabled=!options.windows;
  device.querySelector('[value=directml]').hidden=!options.windows;
  device.querySelector('[value=auto]').textContent=options.windows?'Automatic · DirectML or CPU':
    options.cuda?'Automatic · CUDA or CPU':'Automatic · CPU';
  mute.checked=track.clips.length===1&&!track.mute;
  let controller=null,result=null;
  function settings(){
    const choice=layout.value;
    const fine=model.value==='fine'&&['vocals','four'].includes(choice);
    const mode=fine?(choice==='vocals'?'fineVocals':'fineFour'):choice;
    return {device:device.value,mode,mute:mute.checked};
  }
  function update(){
    const {mode}=settings();
    field('model-row').hidden=['six','drums'].includes(mode);
    field('parts').textContent=names[mode].join('  ·  ');
    field('mix').textContent=mute.checked
      ?(track.clips.length>1?'All '+track.clips.length+' clips on this track will be muted. ':'')+'The stems will play in place of this clip.'
      :'New tracks start muted so your mix stays unchanged.';
    const key=mode==='six'?'six':mode.startsWith('fine')?'fine':'standard';
    const downloads=[];
    if(!options[key])downloads.push('Demucs · '+({standard:84,fine:336,six:55}[key])+' MB');
    if(device.value==='cuda'&&!options.cuda)downloads.push('CUDA runtime · '+(options.windows?215:283)+' MB');
    field('download').textContent=downloads.length?'One-time download — '+downloads.join(' + '):'Ready to work offline';
    field('detail').textContent=[
      mode==='fineFour'?'Four model passes take longer.':'',
      device.value==='cuda'?'Requires NVIDIA CUDA 12 and cuDNN 9.':'',
      device.value==='cpu'||(!options.windows&&!options.cuda&&device.value==='auto')?'Processing uses up to four CPU threads.':'Studio uses the CPU if the GPU is unavailable.'
    ].filter(Boolean).join(' ');
    start.textContent=downloads.length?'Download & Split':'Split Stems';
  }
  function progress(stage,fraction){
    field('status').textContent=stage;
    if(fraction>0)meter.value=fraction;
    else meter.removeAttribute('value');
    field('percent').textContent=fraction>0?Math.round(fraction*100)+'%':'';
  }
  function running(active){
    field('controls').disabled=active;
    field('activity').hidden=!active;
    start.hidden=active;
    cancel.disabled=false;
    cancel.textContent=active?'Cancel Split':'Cancel';
  }
  dialog.onchange=update;
  cancel.onclick=()=>{
    if(!controller){dialog.close();return}
    controller.abort();cancel.disabled=true;progress('Cancelling…',0);
  };
  dialog.oncancel=e=>{e.preventDefault();cancel.click()};
  start.onclick=async()=>{
    if(controller)return;
    controller=new AbortController();
    error.hidden=true;
    running(true);progress('Preparing clip',0);
    try{
      const built=await separateClip(track,clip,settings(),controller.signal,progress,invoke);
      if(!controller.signal.aborted)result=built;
      dialog.close();
    }catch(e){
      if(controller.signal.aborted)dialog.close();
      else{
        error.textContent=e.message||String(e);error.hidden=false;
        Object.assign(options,await invoke('stem_options').catch(()=>({})));
        update();
      }
    }finally{controller=null;running(false)}
  };
  error.hidden=true;
  update();running(false);
  return new Promise(resolve=>{
    dialog.onclose=()=>{
      cancel.onclick=start.onclick=dialog.onchange=dialog.oncancel=dialog.onclose=null;
      resolve(result);
    };
    dialog.showModal();
  });
}
