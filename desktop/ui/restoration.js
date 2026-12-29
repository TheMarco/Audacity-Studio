import {RATE,clamp} from './session.js';
import {time,waveform} from './graphics.js';
import {audio} from './audio.js';
import {clipAudio} from './engine.js';
import {editSpectrum} from './spectrum.js';
import {audition,restoreTarget,zoomAround} from './restore-tools.js';

const labels={clip:'Clip Fix',noise:'Noise Reduction',clicks:'Remove Clicks',repair:'Repair',spectral:'Spectral Repair'};
const help={
  threshold:'Start at 95% of the peak level. Lower values treat more of the signal as clipped.',
  headroom:'Lower the whole edit range before rebuilding the peaks. Listen across both ends of the edit.',
  reduction:'Start at 6 dB. Try less if the sound becomes watery.',
  sensitivity:'Lower this if words or musical notes start to disappear.',
  smoothing:'Spread the reduction across neighboring frequency bands to soften isolated tones.',
  clickThreshold:'Lower this to catch more clicks.',
  width:'Set the longest click to remove. Try a smaller width if drum hits lose their attack.'
};
const controls={
  clip:[['threshold','Clip threshold',95,1,100,'%'],['headroom','Headroom',9,0,30,' dB']],
  noise:[['reduction','Reduction',6,1,48,' dB'],['sensitivity','Sensitivity',6,0.1,24,'',0.1],
    ['smoothing','Smoothing',6,0,12,' bands']],
  clicks:[['clickThreshold','Threshold',200,1,900,''],['width','Maximum width',20,4,40,' samples']]
};

function createPanel(){
  const d=document.createElement('dialog');
  d.className='restore-panel';
  d.setAttribute('aria-labelledby','restore-title');
  d.innerHTML=`
    <div class="restore-heading">
      <h2 id="restore-title">Restore Audio</h2><span class="source-name"></span>
      <button class="review-cleanup raised">Review sounds…</button>
      <button class="local-cleanup raised" title="Clean speech without capturing a noise print" hidden>AI Audio Tools…</button>
      <button class="close" aria-label="Close" title="Close">×</button>
    </div>
    <div class="restore-range">
      <div class="range-head">
        <strong class="scope"></strong>
        <span class="sample-count"></span>
        <span class="spacer"></span>
        <button class="fit" title="Show the entire waveform without changing the edit range">Fit view</button><button class="zoom">Zoom in</button>
        <button class="all" title="Change the edit range to the entire clip">Entire clip</button>
      </div>
      <div class="restore-wave" title="Drag over the waveform to set the edit range">
        <canvas></canvas><div class="selected"></div><div class="peak"></div>
      </div>
      <div class="axis"><span></span><span></span></div>
      <div class="bounds">
        <label>Start (s) <input class="from" type="number" step="any" min="0"></label>
        <label>End (s) <input class="to" type="number" step="any" min="0"></label>
        <span>Drag to select audio or enter clip times.</span>
      </div>
    </div>
    <div class="restore-body">
      <div class="tools" role="group" aria-label="Restoration tools">
        <button data-tool="clip">Clipping</button>
        <button data-tool="noise">Noise Reduction</button>
        <button data-tool="clicks">Clicks &amp; Pops</button>
        <button data-tool="spectral">Spectral Repair</button>
      </div>
      <div class="options">
        <section data-pane="clip">
          <div class="scan-row">
            <button class="scan raised">Scan for Clipping</button>
            <span class="report" role="status"></span>
          </div>
          <div class="navigator" hidden>
            <button class="previous" aria-label="Previous clipped region">‹</button>
            <button class="inspect" title="Zoom to peak without changing the edit range"></button>
            <button class="next" aria-label="Next clipped region">›</button>
            <span class="limit"></span>
          </div>
          <div class="controls"></div>
          <p class="clip-hint"></p>
        </section>
        <section data-pane="noise" hidden>
          <div class="scan-row">
            <button class="capture raised">Capture Noise Print</button>
            <span class="print" role="status"></span>
          </div>
          <p class="noise-hint"></p>
          <div class="controls"></div>
        </section>
        <section data-pane="clicks" hidden>
          <div class="click-modes">
            <button data-mode="clicks">Repeated clicks</button>
            <button data-mode="repair">Single glitch</button>
          </div>
          <p class="click-hint"></p>
          <div class="controls"></div>
        </section>
        <section data-pane="spectral" hidden>
          <h3>Isolate a sound by frequency</h3>
          <p>Open the spectrogram and drag a box around the unwanted sound. Lower its gain or use Spectral Delete. Compare the original and processed audio before applying the edit.</p>
        </section>
      </div>
    </div>
    <div class="restore-footer">
      <div class="feedback" role="status" aria-live="polite"></div>
      <div class="actions">
        <button class="original raised" title="Listen to up to ten seconds before repair">Play Original</button>
        <button class="preview raised" title="Compare the same passage with the repair applied. The clip stays unchanged.">Preview</button>
        <button class="stop">Stop</button>
        <span class="spacer"></span>
        <button class="cancel">Cancel</button>
        <button class="apply primary"></button>
      </div>
    </div>`;
  return d;
}

// The editor stays untouched until Apply returns a single validated edit.
// Navigation changes only the view. Changing the range discards stale scans.
export function editRestoration(track,clip,initial,session,hasLocalTools=false){
  const d=createPanel(),$=selector=>d.querySelector(selector);
  const channels=clipAudio(track,clip);
  const full={start:0,end:clip.frames};
  let range=initial??full,view=full,tool='clip',mode='clicks',target=restoreTarget(track,clip,range);
  let report=null,index=0,drag=null,player=null,busy=false,done=false,rendered=null;
  const settings={};
  const plot=$('.restore-wave');
  const active=()=>tool==='clicks'?mode:tool;
  const currentPeak=()=>report?.regions[index];
  const feedback=message=>$('.feedback').textContent=message;
  const isFull=()=>range.start===0&&range.end===clip.frames;
  $('.source-name').textContent=track.name;
  $('.source-name').title=track.name;
  $('.from').max=$('.to').max=clip.frames/RATE;

  function stop(){
    if(player){player.stop();player.disconnect();player=null}
    $('.stop').disabled=true;
  }
  function invalidate(){
    stop();rendered=null;feedback('');
  }
  for(const [name,rows] of Object.entries(controls)){
    for(const [key,title,value,min,max,unit,step=1] of rows){
      const label=document.createElement('label'),input=document.createElement('input');
      const output=document.createElement('output');
      label.textContent=title;
      label.title=help[key];
      Object.assign(input,{type:'range',min,max,step,value});
      input.setAttribute('aria-label',title);
      input.setAttribute('aria-description',help[key]);
      const update=()=>{
        settings[key]=input.valueAsNumber;
        output.value=settings[key]+unit;
        input.setAttribute('aria-valuetext',output.value);
      };
      update();
      input.oninput=()=>{invalidate();update();sync()};
      label.append(input,output);
      $(`[data-pane="${name}"] .controls`).append(label);
    }
  }
  function overlay(el,region){
    const x=point=>clamp((point-view.start)/(view.end-view.start),0,1);
    el.hidden=!region||region.start>=view.end||region.end<=view.start;
    if(el.hidden)return;
    el.style.left=100*x(region.start)+'%';
    el.style.width=100*(x(region.end)-x(region.start))+'%';
  }
  function draw(){
    if(done||plot.clientWidth===0)return;
    const n=view.end-view.start;
    waveform($('canvas'),channels,{at:0,start:view.start,frames:n},'#62d6c7',
      plot.clientWidth/n,0,plot.clientWidth,clip.frames/n);
    $('.axis').firstElementChild.textContent=time(view.start);
    $('.axis').lastElementChild.textContent=time(view.end);
    overlay($('.selected'),isFull()?null:range);
    overlay($('.peak'),tool==='clip'?currentPeak():null);
  }
  function zoom(region,span){
    view=zoomAround(region,clip.frames,span);draw();
    $('.fit').disabled=view.end-view.start===clip.frames;
  }
  function sync(){
    const action=active(),n=target.frames;
    $('.scope').textContent=isFull()?'Entire clip':'Selection';
    $('.sample-count').textContent=n.toLocaleString()+' samples';
    $('.from').value=(range.start/RATE).toFixed(6);
    $('.to').value=(range.end/RATE).toFixed(6);
    $('.fit').disabled=view.end-view.start===clip.frames;
    $('.all').disabled=isFull();
    for(const button of d.querySelectorAll('[data-tool]'))
      button.setAttribute('aria-pressed',button.dataset.tool===tool);
    for(const section of d.querySelectorAll('[data-pane]'))section.hidden=section.dataset.pane!==tool;
    for(const button of d.querySelectorAll('[data-mode]'))
      button.setAttribute('aria-pressed',button.dataset.mode===mode);
    $('.scan').textContent=report?'Scan Again':'Scan for Clipping';
    $('.report').textContent=!report?'Find runs of three or more full-scale samples.':
      report.count===0?'No full-scale runs found. Lowered audio can still sound clipped.':
      report.count.toLocaleString()+' clipped region'+(report.count===1?'':'s');
    $('.navigator').hidden=!currentPeak();
    if(currentPeak()){
      $('.previous').disabled=index===0;
      $('.next').disabled=index+1===report.regions.length;
      $('.inspect').textContent=(index+1)+' / '+report.regions.length+'   ·   '+time(currentPeak().start);
      $('.limit').textContent=report.count>report.regions.length?'First '+report.regions.length+' shown. Narrow the range for more.':'';
    }
    $('.clip-hint').textContent=n<9?'Include clean audio on both sides of the peak.':
      'Clip Fix lowers the '+(isFull()?'entire clip':'selection')+' by '+settings.headroom+' dB to make room for rebuilt peaks.';
    const print=session.print;
    $('.capture').disabled=n<2048;
    $('.capture').textContent=print?'Replace Noise Print':'Capture Noise Print';
    $('.print').textContent=print?time(print.frames)+' · '+print.name:'';
    $('.noise-hint').textContent=n<2048&&!print?'Select at least 2,048 samples of steady background noise.':
      print?'Select the passage to clean or choose Entire clip. The print is available until you change sessions.':
      'Select a short stretch of just the background noise and capture it above.';
    $('[data-pane="clicks"] .controls').hidden=mode==='repair';
    $('.click-hint').textContent=mode==='repair'?target.repairError||'Rebuild the selected samples using the clean audio beside them.':
      'Select more than 4,096 samples. Lower the threshold to catch more clicks.';
    const disabled=action==='clip'&&n<9||action==='noise'&&!print||action==='clicks'&&n<=4096||action==='repair'&&!!target.repairError;
    $('.apply').textContent=action==='spectral'?'Open Spectrogram…':labels[action];
    $('.preview').hidden=action==='spectral';
    $('.preview').disabled=$('.apply').disabled=disabled;
    $('.stop').disabled=!player;
  }

  function choose(next){
    invalidate();
    range=next;target=restoreTarget(track,clip,range);
    report=null;index=0;
    sync();draw();
  }
  function readBounds(){
    const start=Math.round($('.from').valueAsNumber*RATE);
    const end=Math.round($('.to').valueAsNumber*RATE);
    if(!(start>=0&&end<=clip.frames&&start<end)){
      sync();feedback('Enter a start before the end, inside this clip.');return;
    }
    choose({start,end});
    if(start<view.start||end>view.end)zoom(range,(end-start)*1.2);
  }
  $('.from').onchange=$('.to').onchange=readBounds;
  const point=e=>{
    const rect=plot.getBoundingClientRect();
    return view.start+Math.round(clamp((e.clientX-rect.left)/rect.width,0,1)*(view.end-view.start));
  };
  plot.onpointerdown=e=>{
    if(e.button!==0||drag||busy)return;
    plot.setPointerCapture(e.pointerId);
    drag={id:e.pointerId,anchor:point(e)};
  };
  plot.onpointermove=e=>{
    if(drag?.id!==e.pointerId)return;
    const a=drag.anchor,b=point(e);
    if(a!==b)overlay($('.selected'),{start:Math.min(a,b),end:Math.max(a,b)});
  };
  plot.onpointerup=e=>{
    if(drag?.id!==e.pointerId)return;
    const a=drag.anchor,b=point(e);drag=null;
    if(a!==b)choose({start:Math.min(a,b),end:Math.max(a,b)});
    else draw();
  };
  plot.onlostpointercapture=()=>{drag=null;draw()};
  $('.all').onclick=()=>{choose(full);zoom(full,clip.frames)};
  $('.fit').onclick=()=>zoom(full,clip.frames);
  $('.zoom').onclick=()=>{
    const n=view.end-view.start;
    const anchor=tool==='clip'&&currentPeak()||((range.end-range.start)<n?range:view);
    zoom(anchor,Math.max(16,Math.min(n/2,(anchor.end-anchor.start)*1.25)));
  };
  function inspect(next){
    if(!report?.regions[next])return;
    stop();index=next;
    const peak=currentPeak();
    zoom(peak,Math.max(1024,4*(peak.end-peak.start)));
    sync();
  }
  $('.previous').onclick=()=>inspect(index-1);
  $('.next').onclick=()=>inspect(index+1);
  $('.inspect').onclick=()=>inspect(index);
  for(const b of d.querySelectorAll('[data-tool],[data-mode]'))b.onclick=()=>{
    invalidate();
    if(b.dataset.mode)mode=b.dataset.mode;
    else{
      tool=b.dataset.tool;
      if(tool==='clicks')mode=target.frames<=128?'repair':'clicks';
    }
    sync();draw();
  };
  $('.capture').onclick=()=>{
    invalidate();
    session.print=target.capture();
    sync();
  };

  async function run(message,fn){
    if(busy||done)return;
    busy=true;stop();feedback(message);
    const controls=d.querySelectorAll('.restore-range,.restore-body,.actions');
    for(const el of controls)el.inert=true;
    try{await fn();if(!done)feedback('')}
    catch(error){if(!done)feedback(error.message||String(error))}
    finally{
      busy=false;
      for(const el of controls)el.inert=false;
      if(!done)sync();
    }
  }
  $('.scan').onclick=()=>run('Scanning for clipped peaks…',async()=>{
    const result=await target.scan();
    if(done)return;
    report=result;index=0;
    if(currentPeak())inspect(0);
    else draw();
  });
  async function render(){
    if(!rendered)rendered=await target.render(active(),settings,session.print);
    return rendered;
  }
  async function play(processed){
    const ctx=await audio();
    if(done)return;
    const result=processed?await render():null;
    if(done)return;
    const samples=audition(channels,range,tool==='clip'?currentPeak():null,result);
    const buffer=ctx.createBuffer(samples.length,samples[0].length,RATE);
    samples.forEach((ch,i)=>buffer.copyToChannel(ch,i));
    const node=ctx.createBufferSource();
    node.buffer=buffer;node.connect(ctx.destination);
    node.onended=()=>{node.disconnect();if(player===node){player=null;$('.stop').disabled=true}};
    node.start();player=node;
  }
  $('.original').onclick=()=>run('Preparing original…',()=>play(false));
  $('.preview').onclick=()=>run('Rendering preview…',()=>play(true));
  $('.stop').onclick=stop;
  const observer=new ResizeObserver(draw);
  document.body.append(d);
  d.showModal();sync();draw();observer.observe(plot);
  return new Promise(resolve=>{
    function finish(result){
      if(done)return;
      done=true;
      observer.disconnect();stop();d.close();d.remove();resolve(result);
    }
    $('.close').onclick=$('.cancel').onclick=()=>finish(null);
    $('.review-cleanup').onclick=()=>finish({tool:'review',range});
    $('.local-cleanup').hidden=!hasLocalTools;
    $('.local-cleanup').onclick=()=>finish({tool:'speech',range});
    d.oncancel=e=>{e.preventDefault();finish(null)};
    $('.apply').onclick=()=>run('Processing audio…',async()=>{
      const result=tool==='spectral'?await editSpectrum(target.spectrum):await render();
      if(result)finish({range,channels:result,label:labels[active()]});
    });
  });
}
