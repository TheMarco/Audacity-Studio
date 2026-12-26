import {runLocal} from './local-worker.js';

export const sizeText=bytes=>bytes>=1e6?(bytes/1e6).toLocaleString(undefined,{maximumFractionDigits:1})+' MB':
  bytes>=1e3?Math.round(bytes/1e3)+' KB':bytes+' B';
export const installed=item=>item.installedBytes===item.bytes;

export async function manageModels(invoke){
  const dialog=document.createElement('dialog');
  dialog.className='audio-lab audio-models';
  dialog.setAttribute('aria-labelledby','audio-manager-title');
  dialog.innerHTML='<header><div><h2 id="audio-manager-title">Model Manager</h2>'+
    '<p>Download once to work offline. Studio checks each file against its catalog.</p></div>'+
    '<strong class="disk"></strong></header><div class="model-list"></div>'+
    '<footer><div class="message" role="status"></div><progress hidden max="1"></progress>'+
    '<button class="back" hidden>Cancel</button><button class="done primary">Done</button></footer>';
  const $=s=>dialog.querySelector(s);
  let catalog=await invoke('audio_models');
  const options=await invoke('stem_options');
  let active=null,confirm=null;
  const damaged=new Set();
  const message=$('.message'),list=$('.model-list'),meter=$('progress');
  function show(text,error=false){
    message.textContent=text;message.classList.toggle('problem',error);
  }
  function display(){
    $('.disk').textContent=sizeText(catalog.reduce((n,item)=>n+(item.installedBytes||0),0))+' installed';
    list.replaceChildren();
    for(const stems of [false,true]){
      const title=document.createElement('h3');
      title.textContent=stems?'Split Stems':'Speech & timing';
      const device=document.createElement('span');
      device.textContent=stems?(options.windows?'DirectML or CPU':options.cuda?'CUDA or CPU':'CPU · Optional CUDA'):'Local CPU';
      title.append(device);list.append(title);
      for(const item of catalog.filter(m=>m.file.endsWith('.safetensors')===stems)){
        const row=document.createElement('div');
        row.className='model-item';
        row.innerHTML='<div><strong></strong> <small></small><p></p></div><span></span><div class="actions"></div>';
        const field=s=>row.querySelector(s);
        field('strong').textContent=item.title;
        field('small').textContent=item.engine;
        field('small').title=item.source+'\nSHA-256 '+item.sha256;
        field('p').textContent=item.detail;
        field('span').textContent=sizeText(item.bytes);
        function action(label,op){
          const button=document.createElement('button');
          button.textContent=label;
          button.setAttribute('aria-label',label+' '+item.engine);
          button.onclick=()=>execute(item,op);
          field('.actions').append(button);
        }
        const repair=damaged.has(item.id)||(item.installedBytes!=null&&!installed(item));
        if(item.installedBytes==null)action('Download','install');
        else{
          if(!repair)row.classList.add('installed');
          action(repair?'Repair':'Verify',repair?'install':'verify');action('Remove','remove');
        }
        list.append(row);
      }
    }
  }
  function controls(){
    list.inert=!!active||!!confirm;
    $('.back').hidden=!confirm;
    $('.done').textContent=active?'Cancel':confirm?'Remove':'Done';
    $('.done').disabled=false;
    meter.hidden=!active;
    meter.removeAttribute('value');
  }
  async function execute(item,action){
    if(active)return;
    if(action==='remove'&&!confirm){
      confirm=item;controls();show('Remove '+item.engine+'? Your projects keep their audio.');
      $('.back').focus();return;
    }
    confirm=null;
    active=new AbortController();
    controls();show('Preparing '+item.engine+'…');
    try{
      await runLocal({settings:{action,model:item.id},invoke,signal:active.signal,
        progress(stage,f){show(stage);if(f>0)meter.value=f;else meter.removeAttribute('value')}});
      damaged.delete(item.id);
      show(item.engine+({install:' is ready to use offline.',verify:' matches this version of Studio.',remove:' was removed.'})[action]);
    }catch(error){
      if(active.signal.aborted)show('Cancelled.');
      else{
        if(action==='verify')damaged.add(item.id);
        show(error.message||String(error),true);
      }
    }finally{
      try{catalog=await invoke('audio_models')}catch{show('Could not refresh model storage.',true)}
      active=null;controls();display();$('.done').focus();
    }
  }
  function cancel(){
    if(active){active.abort();$('.done').disabled=true;show('Cancelling…');return}
    if(confirm){confirm=null;controls();show('Removal cancelled.');return}
    dialog.close();
  }
  $('.back').onclick=cancel;
  $('.done').onclick=()=>confirm?execute(confirm,'remove'):cancel();
  dialog.oncancel=e=>{e.preventDefault();cancel()};
  display();controls();show('Model versions are tied to Studio updates. Remove a model to free space.');
  document.body.append(dialog);dialog.showModal();
  return new Promise(resolve=>{dialog.onclose=()=>{dialog.remove();resolve(catalog)}});
}
