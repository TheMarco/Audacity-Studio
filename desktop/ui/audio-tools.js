import {RATE} from './session.js';
import {time} from './graphics.js';
import {comparison} from './audio-compare.js';
import {defaults,renderEdit,describe,workflowOutputCount} from './audio-edits.js';
import {installed,manageModels,sizeText} from './audio-models.js';

const tools={
  speech:['Speech Cleanup','Reduce background noise, room reflections and wind. No noise print needed.',
    'M2 11v2m4-6v10m4-14v18m4-13v8m3-4h5'],
  isolate:['Voice Isolation','Bring the main speaker forward over music, noise and other voices. Best on full-band recordings.',
    'M12 7a4 4 0 1 0-.01.01M2 21v-2a6 6 0 0 1 12 0v2m2-12q3 3 0 6m3-9q6 6 0 12'],
  clarity:['Speech Detail','Estimate missing high frequencies in phone recordings. Listen for changes to consonants and breath.',
    'M11 4l2 7 7 2-7 2-2 7-2-7-7-2 7-2ZM19 1v6m-3-3h6'],
  repair:['Rebuild Peaks','Rebuild short, flattened peaks while keeping the rest of the recording at its original level.',
    'M2 15h4l3-7m6 0 3 7h4M9 8l1-2m1-2h2m1 2 1 2M7 19h10'],
  timing:['Neural Quantize','Move played notes and drum hits toward the beat while preserving pitch and duration.',
    'M3 21 9 3h5l6 18ZM10 17l9-13M8 17h7'],
  workflow:['ComfyUI','Use one audio output to edit the clip, or return separate parts as new tracks.',
    'M3 3h6v6H3zm12 12h6v6h-6zM9 6h5a4 4 0 0 1 4 4v5M6 9v5q0 4 4 4h5']
};

function nav(tool){
  const [name,,path]=tools[tool];
  return `<button data-tool="${tool}"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="${path}"/></svg>${name}</button>`;
}

function markup(){
  return `<header><div><h2 id="lab-title">AI Audio Tools</h2><p class="filename"></p></div>
    <div class="destination"><b></b><span></span></div></header>
    <div class="lab-body">
      <div class="lab-nav">
        <h3>Restore</h3>${['speech','isolate','clarity','repair'].map(nav).join('')}
        <h3>Timing</h3>${nav('timing')}<h3>Workflows</h3>${nav('workflow')}
        <div class="spacer"></div><button class="models">Model Manager</button>
      </div>
      <section class="lab-pane">
        <h2></h2><p class="description"></p>
        <div class="comparison">
          <button class="listen raised" aria-label="Play preview"></button>
          <div class="pair"><button class="before" aria-pressed="true">Original</button>
            <button class="after" aria-pressed="false" disabled>Result</button></div>
          <span class="elapsed"></span>
        </div>
        <canvas tabindex="0" role="slider" aria-label="Preview position" aria-valuemin="0" aria-valuemax="100"></canvas>
        <div class="lab-form"><div class="parameters"></div><p class="model"></p>
          <p class="report" role="status"></p></div>
        <p class="notice problem" role="alert"></p>
      </section>
    </div>
    <footer><span class="scope"></span><progress hidden max="1"></progress>
      <button class="cancel">Cancel</button><button class="preview raised">Preview</button>
      <button class="apply primary">Apply</button></footer>`;
}

export async function audioTools(target,grid,initial,invoke){
  let catalog=await invoke('audio_models');
  const dialog=document.createElement('dialog');
  dialog.className='audio-lab';
  dialog.setAttribute('aria-labelledby','lab-title');
  dialog.innerHTML=markup();
  const $=s=>dialog.querySelector(s),all=s=>Array.from(dialog.querySelectorAll(s));
  const pane=$('.parameters'),message=$('.notice'),apply=$('.apply'),preview=$('.preview');
  const cancel=$('.cancel'),meter=$('progress'),scope=$('.scope');
  const {focus,others,at,frames,previewFrames}=target;
  let settings,controller=null,render=null,output=null,reference=null,trusted=false;
  const linked=new Set();
  $('.filename').textContent=focus.track.name;
  $('.destination b').textContent=target.selection?'Selection':'Clip';
  $('.destination span').textContent=time(at)+' – '+time(at+frames);
  document.body.append(dialog);
  dialog.showModal();
  const sound=comparison(dialog,focus.channels,previewFrames);

  function update(){
    const {tool,amount,bpm,autoTempo,anchor,quality,port,wind,room}=settings;
    const item=tool==='speech'&&!amount?null:catalog.find(m=>m.id===(tool==='speech'&&quality==='studio'?'speechHQ':tool));
    const needs=item&&!installed(item);
    $('.model').textContent=item?item.engine+' · '+(needs?sizeText(item.bytes)+' download · Runs locally':'Ready offline'):'';
    $('.report').textContent=render?describe(render.report):'';
    $('.report').classList.toggle('problem',render?.report.peakDBFS>0);
    const valid=tool==='workflow'?settings.workflow&&trusted&&Number.isInteger(port)&&port>0&&port<=65535&&amount>0:
      tool==='timing'?amount>0&&(autoTempo||(bpm>=20&&bpm<=400))&&(anchor!=='reference'||reference!=null):
      amount>0||(tool==='speech'&&(wind>0||room>0));
    preview.disabled=!valid;
    const cached=render?.report.frames===frames;
    apply.disabled=!valid||(cached&&!render.report.changed);
    const count=1+[...linked].filter(i=>anchor!=='reference'||i!==reference).length;
    apply.textContent=settings.outputCount>1?'Add '+settings.outputCount+' Tracks':
      needs&&!cached?'Download & Apply':count>1?'Apply to '+count+' Tracks':
      target.selection?'Apply to Selection':'Apply to Clip';
    preview.textContent=render?'Replay':needs?'Download & Preview':'Preview';
    scope.textContent=frames>previewFrames?'Preview the first 12 s':'Preview the full range';
  }

  function invalidate(){
    if(render){render=null;sound.set(null)}
    if($('.part-list'))$('.part-list').hidden=true;
    message.textContent='';update();
  }
  function slider(key,label,min=0,max=100,suffix='%',scale=100){
    const row=document.createElement('label');
    row.innerHTML=`<span>${label}</span><input aria-label="${label}" type="range" min="${min}" max="${max}" step="1">
      <output></output>`;
    const input=row.querySelector('input'),out=row.querySelector('output');
    input.value=Math.round(settings[key]*scale);out.value=input.value+suffix;
    input.oninput=()=>{out.value=input.value+suffix;settings[key]=input.valueAsNumber/scale;invalidate()};
    pane.append(row);
    return row;
  }

  function timing(){
    pane.innerHTML=`<label>Align to<select class="align">
      <option value="project">Project grid</option><option value="first">First attack</option>
      ${others.length?'<option value="reference">Another track</option>':''}
    </select></label>
    <div class="guide" hidden><label>Reference<select></select></label>
      <p>Use the other track’s timing. Its audio stays unchanged.</p></div>
    <div class="tempo">
      <label>BPM<input class="bpm" type="number" min="20" max="400" step="0.01"></label>
      <label><input class="detect" type="checkbox"> Detect</label>
      <label>Grid<select class="division">
        <option value="4">1/4</option><option value="8">1/8</option><option value="12">1/8 triplet</option>
        <option value="16">1/16</option><option value="24">1/16 triplet</option><option value="32">1/32</option>
      </select></label></div>`;
    const bpm=$('.bpm'),detect=$('.detect'),grid=$('.division'),ref=$('.guide select');
    const align=$('.align');
    bpm.value=settings.bpm;grid.value=String(settings.division);
    for(const peer of others)ref.add(new Option(peer.track.name,peer.index));
    reference=others[0]?.index??null;
    slider('amount','Strength');
    const swing=slider('swing','Swing',50,75,'%',1);
    slider('window','Catch within',5,200,' ms',1).title='Leave attacks farther from the nearest beat or reference hit alone.';
    const more=document.createElement('details');
    more.innerHTML='<summary>Detection &amp; linked tracks</summary>';
    pane.append(more);
    more.append(slider('sensitivity','Sensitivity'));
    const help=document.createElement('p');
    help.textContent='Use the same moves on aligned tracks. Only editable clips covering this entire range appear here.';
    more.append(help);
    const peers=[];
    for(const peer of others){
      const label=document.createElement('label'),input=document.createElement('input');
      label.className='linked';input.type='checkbox';
      input.onchange=()=>{if(input.checked)linked.add(peer.index);else linked.delete(peer.index);invalidate()};
      label.append(input,document.createTextNode(peer.track.name));
      more.append(label);peers.push([label,peer.index]);
    }
    function sync(){
      settings.anchor=align.value;
      const guide=align.value==='reference';
      reference=ref.options.length?Number(ref.value):null;
      $('.guide').hidden=!guide;$('.tempo').hidden=guide;
      settings.bpm=guide?120:bpm.valueAsNumber;
      settings.autoTempo=!guide&&detect.checked;
      if(!Number.isFinite(settings.bpm)||settings.autoTempo&&(settings.bpm<20||settings.bpm>400))
        settings.bpm=detect.checked?120:0;
      bpm.disabled=detect.checked;
      settings.division=Number(grid.value);
      swing.hidden=guide||[12,24].includes(settings.division);
      settings.swing=swing.hidden?50:Number(swing.querySelector('input').value);
      for(const [label,i] of peers)label.hidden=guide&&reference===i;
      invalidate();
    }
    bpm.oninput=detect.onchange=grid.onchange=ref.onchange=align.onchange=sync;
    sync();
  }

  function workflow(){
    pane.innerHTML=`<div class="pick-workflow">
      <label class="workflow-source">Workflow<select>
        <option value="file">API JSON file</option>
        <option value="volume">Example · Volume −6 dB</option>
        <option value="split" ${focus.channels.length<2?'disabled':''}>Example · Split left and right</option>
      </select></label>
      <label>Port<input class="port" type="number" min="1" max="65535" value="8188"></label></div>
      <input type="file" accept=".json" aria-label="ComfyUI API JSON">
      <p class="instructions">Use one Load Audio and 1–12 Save Audio nodes set to FLAC.</p>
      <label class="part-list" hidden>Listen to<select></select></label>
      <label class="linked mute-source" hidden><input type="checkbox">Mute original track, including all its clips</label>`;
    const wet=slider('amount','Wet mix');
    const consent=document.createElement('div');
    consent.innerHTML=`<p>Studio sends a WAV to 127.0.0.1. The workflow may use external services. Files and queued jobs can remain in ComfyUI after cancellation.</p>
      <label class="linked"><input type="checkbox" disabled>I trust this workflow and its installed nodes</label>`;
    pane.append(consent);
    const file=$('input[type=file]'),port=$('.port'),check=consent.querySelector('input');
    const mute=$('.mute-source'),note=$('.instructions'),part=$('.part-list select');
    const instructions=note.textContent;
    part.onchange=()=>{if(render)sound.set(render,part.selectedIndex,false)};
    mute.querySelector('input').onchange=e=>{
      note.textContent=e.target.checked?'New tracks play in place of the original.':'New tracks start muted. Your current mix stays unchanged.';
    };
    const choice=$('.workflow-source select');
    let load=0;
    choice.onchange=file.onchange=async()=>{
      const next=file.files[0],current=settings,serial=++load,example=choice.value!=='file';
      file.hidden=example;
      note.textContent=instructions;mute.hidden=true;mute.querySelector('input').checked=false;
      delete settings.outputCount;wet.hidden=false;
      check.checked=trusted=false;check.disabled=true;delete settings.workflow;invalidate();
      if(!example&&!next)return;
      if(!example&&next.size>2000000){message.textContent='Choose an API workflow under 2 MB.';return}
      try{
        const text=example?await invoke('audio_example',{name:choice.value}):await next.text();
        if(settings!==current||serial!==load)return;
        settings.outputCount=workflowOutputCount(text);
        if(settings.outputCount>1){
          wet.hidden=true;settings.amount=1;mute.hidden=target.selection;
          note.textContent=target.selection?'New tracks start muted at the selection. The original stays unchanged.':
            'New tracks start muted. Your current mix stays unchanged.';
        }else{
          settings.amount=wet.querySelector('input').valueAsNumber/100;
          if(example)note.textContent='Check the connection by lowering the level with ComfyUI’s built-in volume node.';
        }
        settings.workflow=text;check.disabled=false;invalidate();
      }catch(e){
        if(settings===current&&serial===load)
          message.textContent=e instanceof SyntaxError?'Choose a valid ComfyUI API JSON file.':e.message||String(e);
      }
    };
    port.oninput=()=>{settings.port=port.valueAsNumber;invalidate()};
    check.onchange=()=>{trusted=check.checked;update()};
  }

  function choose(tool){
    settings=defaults(tool,grid);
    linked.clear();trusted=false;
    const [title,description]=tools[tool];
    for(const b of all('[data-tool]'))b.setAttribute('aria-pressed',String(b.dataset.tool===tool));
    $('.lab-pane h2').textContent=title;$('.description').textContent=description;
    pane.replaceChildren();
    if(tool==='speech'){
      pane.innerHTML='<label>Filter<select><option value="fast">Fast</option><option value="studio">Studio</option></select></label>';
      pane.querySelector('select').onchange=e=>{settings.quality=e.target.value;invalidate()};
      slider('amount','Noise reduction');
      slider('room','Reduce room');
      slider('wind','Wind & rumble');
    }else if(tool==='timing')timing();
    else if(tool==='workflow')workflow();
    else{
      if(tool==='repair')slider('threshold','Clip threshold',10);
      slider('amount',({repair:'Reconstruction',isolate:'Isolation',clarity:'Added detail'})[tool]);
      const note=document.createElement('p');
      note.textContent=({isolate:'Slower than Speech Cleanup. Preview a short passage first.',
        repair:'Looks for short flat peaks above the threshold. Uses the surrounding slopes if there aren’t enough intact examples.',
        clarity:'The sample rate stays at 48 kHz. New detail is an estimate.'})[tool];
      pane.append(note);
    }
    $('.lab-form').scrollTop=0;invalidate();
  }

  function working(running){
    $('.lab-body').inert=running;
    meter.hidden=!running;
    meter.removeAttribute('value');
    apply.hidden=preview.hidden=running;
    cancel.disabled=false;cancel.textContent=running?'Cancel Processing':'Cancel';
    if(running)cancel.focus();
  }
  async function run(previewOnly){
    if(controller)return;
    sound.pause();message.textContent='';
    if(previewOnly&&render){sound.replay();return}
    controller=new AbortController();
    const signal=controller.signal;
    function progress(stage,value){
      if(signal.aborted)return;
      scope.textContent=stage;
      if(value>0)meter.value=value;else meter.removeAttribute('value');
    }
    working(true);progress('Preparing audio…',0);
    try{
      const request=settings.autoTempo&&render?.report.bpm?{...settings,bpm:render.report.bpm,autoTempo:false}:settings;
      const result=!previewOnly&&render?.report.frames===frames?render:
        await renderEdit(target,request,linked,reference,previewOnly,{invoke,progress,signal});
      if(signal.aborted)return;
      if(previewOnly){
        catalog=await invoke('audio_models');
        if(signal.aborted)return;
        render=result;sound.set(render);
        if(result.stemCount){
          const menu=$('.part-list select');
          menu.replaceChildren(...result.report.stemNames.map((name,i)=>new Option(name,String(i))));
          $('.part-list').hidden=false;
          $('.lab-form').scrollTop=0;
        }
      }else if(result.report.changed){
        output={...result,title:tools[settings.tool][0],
          muteSource:!!result.stemCount&&!target.selection&&$('.mute-source input').checked};dialog.close();
      }else message.textContent='No audio changed. Adjust the settings or selection.';
    }catch(error){
      if(!signal.aborted)message.textContent=error.message||String(error);
    }finally{
      if(signal.aborted)message.textContent='Cancelled. No audio was changed.';
      controller=null;working(false);update();
      if(dialog.open)preview.focus();
    }
  }
  for(const b of all('[data-tool]'))b.onclick=()=>choose(b.dataset.tool);
  $('.models').onclick=async()=>{
    sound.pause();
    try{catalog=await manageModels(invoke);update()}
    catch(e){message.textContent=e.message||String(e)}
  };
  preview.onclick=()=>run(true);apply.onclick=()=>run(false);
  cancel.onclick=()=>{
    if(!controller){dialog.close();return}
    controller.abort();cancel.disabled=true;scope.textContent='Cancelling…';
  };
  dialog.oncancel=e=>{e.preventDefault();cancel.click()};
  choose(initial);
  return new Promise(resolve=>{
    dialog.onclose=()=>{controller?.abort();sound.close();dialog.remove();resolve(output)};
  });
}
