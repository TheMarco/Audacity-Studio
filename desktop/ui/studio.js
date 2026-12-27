import {sourceEditor} from './source-editor.js';
import {frozenHint} from './source-fx.js';
import {saveParts} from './document.js';
import {zipStream,stemName} from './stem-zip.js';
import {splitStems} from './stems.js';
import {audioTools} from './audio-tools.js';
import {audioTarget,applyEdit,describe} from './audio-edits.js';
import {manageModels} from './audio-models.js';
import {workspace} from './workspace.js';
import {rackEditor,slot,validRack} from './rack.js';
import {razor,slip,crossfade,stretch} from './clip-tools.js';
import {defaultGrid,gridLabel,gridTicks,snapFrame,editGrid} from './grid.js';
import {clearAudio,nativePlay,nativeWave,settings,preferences,readTake,originalTake,releaseTake} from './native-audio.js';
import {createMixer} from './mixer.js';
import {crop,fades,fadeTimes,gainPoint} from './envelope.js';
import {RATE, adjust, clamp, duration, mixDuration, makeTrack, importedTracks, projectStream, split, readProject, gainRange} from './session.js';
import {audio, captureInput, decode, graph, openWav, render} from './audio.js';
import {clock, icon, surface, time, waveform, waveformPeaks} from './graphics.js';
import {demo} from './demo.js';
import {serve} from './mcp.js';
import {job,processing,replaceClip,replaceRange,importNative,importProject,projectPan,renderedLayout,floatWave} from './engine.js';
import {editSpectrum} from './spectrum.js';
import {editRestoration} from './restoration.js';
import {editEffects} from './effects.js';
import {services} from './services.js';

const $=sel=>document.querySelector(sel);
const view=$('#view'), rows=$('#rows'), world=$('#world'), inspector=$('aside');
const message=$('#message');
function status(text){
  if(message.textContent===text)return;
  message.textContent=text;
  message.title=text;
}
const pressed=(button,value)=>button.setAttribute('aria-pressed',String(value));
const enabled=button=>button.getAttribute('aria-pressed')==='true';
const color=i=>['#5ce0cc','#ad99ff','#fbb25d','#65b7fc','#ff88aa','#91dc81'][i%6];
const current=()=>tracks[trackIndex];
const selected=()=>current()?.clips[clipIndex];
const end=()=>duration(tracks);
const left=()=>$('#trackcount').offsetWidth;
const width=()=>view.clientWidth-left();
let tracks=[],markers=[],trackIndex=0,clipIndex=0,title='Untitled session';
let position=0,scale=1/RATE,playback,recording,request=0,busy=false,drag;
let masterRack=[],projectGrid=defaultGrid(),options=settings(),starting=false;
const preferNative=()=>!!window.__TAURI__&&options.mode!=='web';
let nativeEngine=false,range=null,clipboard=null;
const restoration={print:null};
const single=()=>world.classList.contains('single');
function selection(value){
  range=value;
  const el=rows.querySelector('.clip.selected');
  rows.querySelector('.range-overlay')?.remove();
  if(el&&range){
    const overlay=document.createElement('div');
    overlay.className='range-overlay';
    overlay.style.left=100*range.start/selected().frames+'%';
    overlay.style.width=100*(range.end-range.start)/selected().frames+'%';
    el.append(overlay);
  }
  $('#remove').title=range?'Delete the selected audio':'Delete selected clip (Backspace)';
}
function showWave(singleTrack){
  if(!tracks.length||drag||recording)return;
  pause();selection(null);
  world.classList.toggle('single',singleTrack);
  pressed($('#wave'),singleTrack);pressed($('#multi'),!singleTrack);
  view.scrollTop=0;
  layout();
  if(!singleTrack)view.scrollTop=Math.max(0,rows.children[trackIndex].offsetTop-36);
  status(singleTrack?'Drag over audio to select · drag the title to move · W to return':'Multitrack');
}
$('#wave').onclick=()=>showWave(true);
$('#multi').onclick=()=>showWave(false);
$('#vertical').onchange=()=>paint();
const mixer=createMixer({linkSlider,color,
  choose(i){
    if(single()&&i!==trackIndex)pause();
    choose(i,i===trackIndex?clipIndex:0);
    if(!single())view.scrollTop=Math.max(0,rows.children[i].offsetTop-36);
    layout();
  },
  toggle(i,key){rows.children[i].querySelector('.'+key).click()}
});
for(const [id,part,other] of [['mixer','strips','analyzer'],['analyzer','scope','mixer']]){
  const b=$('#'+id);
  b.onclick=()=>{
    const show=!enabled(b);
    pressed(b,show);pressed($('#'+other),false);
    $('#strips').hidden=part!=='strips';
    $('#scope').hidden=part!=='scope';
    mixer.build(tracks,trackIndex);mixer.draw(playback);
  };
}
let revision=0,nextRevision=0,saved=0;
const past=[],future=[];
const dirty=()=>revision!==saved;
const snapshot=()=>({markers,projectGrid,masterRack,tracks:tracks.map(t=>({...t,clips:t.clips.slice()})),trackIndex,clipIndex,revision});
function remember(){
  past.push(snapshot());
  if(past.length>60) past.shift();
  future.length=0;
  revision=++nextRevision;
  buttons();
}
function history(from,to){
  if(!from.length)return;
  to.push(snapshot());
  ({tracks,markers,projectGrid,masterRack,trackIndex,clipIndex,revision}=from.pop());
  refresh();
  status(from===past?'Undid last edit':'Redid last edit');
}
function buttons(){
  const t=current(), c=selected();
  $('#grid-settings').textContent=gridLabel(projectGrid)+' ▾';
  $('#grid-settings').title=projectGrid.mode==='musical'?projectGrid.bpm+' BPM · '+projectGrid.beats+'/'+projectGrid.unit+' · Set grid':'Tempo, time signature and grid division';
  $('#workspace').disabled=!!recording||!tracks.length;
  $('#grid-settings').disabled=$('#hardware').disabled=!!recording;
  $('#session').textContent=(dirty()?'● ':'')+title;
  $('#undo').disabled=!past.length;
  $('#redo').disabled=!future.length;
  $('#save').disabled=!tracks.length&&!dirty();
  for(const id of ['export','play','home','inspect','fit','zoom','plus','minus'])
    $('#'+id).disabled=!tracks.length;
  $('#split').disabled=!c || position<=c.at || position>=c.at+c.frames;
  $('#remove').disabled=!c;
  for(const button of document.querySelectorAll('[data-edit]'))
    button.disabled=!!recording||(button.dataset.edit==='paste'?!clipboard:!c);
  $('#restore').disabled=$('#spectrum').disabled=$('#process').disabled=!c||!!recording;
  $('#split-stems').disabled=!c||!!recording;
  $('#audio-tools').disabled=$('#neural-quantize').disabled=!c||!!recording;
  $('#model-manager').disabled=!!recording;
  $('#services').disabled=!!recording;
  $('#marks').disabled=!!recording||!tracks.length;
  $('#marks').textContent=markers.length?'Markers · '+markers.length:'Markers';
  $('#stop').disabled=!recording&&!playback&&!starting&&!position;
  $('#amplitude').hidden=!tracks.length;
  $('#multi').disabled=$('#wave').disabled=!!recording;
  $('#welcome').hidden=!!tracks.length;
  $('#world').hidden=!tracks.length;
  const stopping=recording?.state==='stopping';
  $('#rec').disabled=stopping;
  $('#rec').classList.toggle('live',!!recording&&!recording.waiting&&!stopping);
  $('#rec').setAttribute('aria-label',stopping?'Opening take':recording?.waiting?'Cancel recording start':recording?'Finish recording':'Record');
  for(const id of ['play','home','new','add','undo','redo','save','export','split','remove','demo','browse']){
    const b=$('#'+id);
    if(recording)b.disabled=true;
    else if(['new','add','demo','browse'].includes(id)) b.disabled=false;
  }
  rows.inert=inspector.inert=!!recording;
  // A transport update can arrive while a project write is still in flight.
  // The mixer sits outside <main>, so it needs its own busy guard.
  $('#deck').inert=busy||!!recording;
}

const samples=new Float32Array(1024);
function transport(){
  const levels=playback?.meters.map(meter=>{
    let peak=0;
    meter.getFloatTimeDomainData(samples);
    for(const s of samples)peak=Math.max(peak,Math.abs(s));
    return Math.max(0,1+Math.log10(peak)/2.8);
  })??[0,0];
  clock($('#clock'),position,levels,tracks.length>0);
  mixer.draw(playback);
  $('#selection').textContent=range?time(selected().at+range.start)+' – '+time(selected().at+range.end):time(position);
  $('#line').style.left=(left()+position*scale)+'px';
  const c=selected();
  $('#split').disabled=!!recording || !c || position<=c.at || position>=c.at+c.frames;
}
function pause(){
  request++;
  starting=false;
  deviceLabel();
  playback?.stop()?.catch(e=>status(String(e)));
  playback=null;
  icon($('#play'),'play');
  $('#play').classList.remove('active');
  $('#play').setAttribute('aria-label','Play');
  buttons();transport();
}
function tick(token,until){
  if(token!==request)return;
  const p=playback;
  position=p.frame+(p.native?p.elapsed:Math.max(0,Math.round((p.ctx.currentTime-p.start)*RATE)));
  if(position>=until){
    position=range?selected().at+range.start:0;
    pause();
    if(enabled($('#loop'))) play();
    return;
  }
  const x=position*scale;
  if(x<view.scrollLeft || x>=view.scrollLeft+width()) view.scrollLeft=Math.max(0,x-20);
  transport();
  requestAnimationFrame(()=>tick(token,until));
}
async function play(){
  if(!tracks.length||recording)return;
  pause();
  const token=request;
  const from=range?selected().at+range.start:0;
  const until=range?selected().at+range.end:single()?duration([current()]):end();
  if(position<from||position>=until)position=from;
  try{
    starting=true;buttons();
    const focus=single()?tracks.map((t,i)=>({...t,mute:i!==trackIndex,solo:false})):tracks;
    let stream;
    if(preferNative()){
      try{
        stream=await nativePlay(focus,position,until,options,false,()=>token!==request,err=>{
          if(token===request){pause();status(String(err))}
        },masterRack);
      }catch(e){
        if(token!==request)return;
        if(options.mode==='native'||options.output||options.outputChannel||options.rate)throw e;
        status('Using system playback · '+String(e));
      }
    }
    if(token!==request){stream?.stop();return}
    if(!stream){
      const ctx=await audio();
      if(token!==request)return;
      stream=graph(ctx,focus,position,true,false,until,masterRack);
    }
    starting=false;playback=stream;deviceLabel(stream.rates);
    icon($('#play'),'pause');
    $('#play').setAttribute('aria-label','Pause');
    $('#play').classList.add('active');
    buttons();tick(token,until);
  }catch(err){if(token===request){pause();status(err.message||String(err))}}
}
function seek(frame){
  position=clamp(Math.round(frame),0,end());
  if(playback||starting)play();
  else {transport();buttons()}
}
function zoom(value,centerFrame){
  $('#zoom').value=value;
  const focus=position*scale-view.scrollLeft;
  const x=centerFrame===undefined?clamp(focus,0,width()):width()/2;
  const anchor=centerFrame??(view.scrollLeft+x)/scale;
  layout({anchor,x});
}
function layout({anchor,x}={}){
  if(!tracks.length||width()<4)return;
  world.style.setProperty('--editor-height',Math.max(116,view.clientHeight-36)+'px');
  const fit=(width()-3)/Math.max(end(),1);
  const max=Math.min(1,15000000/Math.max(end(),1));
  scale=fit*Math.pow(Math.max(1,max/fit),Number($('#zoom').value)/100);
  world.style.width=Math.ceil(left()+end()*scale+2)+'px';
  for(const el of rows.querySelectorAll('.clip')){
    const clip=tracks[el.dataset.track].clips[el.dataset.clip];
    el.style.left=clip.at*scale+'px';
    el.style.width=Math.max(2,clip.frames*scale)+'px';
  }
  if(anchor!==undefined)view.scrollLeft=Math.max(0,anchor*scale-x);
  transport();paint();
}
function paint(){
  if(!tracks.length||width()<4)return;
  const w=width(),scroll=view.scrollLeft;
  const ctx=surface($('#ruler'),w,36);
  const steps=[.0001,.0002,.0005,.001,.002,.005,.01,.02,.05,.1,.2,.5,1,2,5,10,15,30,60,120,300,600,1800,3600];
  const interval=steps.find(s=>s*RATE*scale>92)||7200;
  const grid=interval*RATE*scale;
  ctx.font='11px monospace';
  if(projectGrid.mode==='musical'){
    let last=-100;
    for(const tick of gridTicks(projectGrid,scroll/scale,(scroll+w)/scale,scale)){
      const x=Math.round(tick.frame*scale-scroll);
      ctx.fillStyle=tick.major?'#9bd7fc':'#50545c';
      ctx.fillRect(x,tick.major?21:30,1,16);
      if(tick.major&&x-last>54){ctx.fillText(tick.label,x+4,17);last=x}
    }
  }else for(let i=Math.floor(scroll/grid);i*grid-scroll<w;i++){
    const x=i*grid-scroll;
    ctx.fillStyle='#c9cbd2';ctx.fillText(time(Math.round(i*interval*RATE)),x+5,18);
    ctx.fillStyle='#50545c';
    for(let k=0;k<5;k++)ctx.fillRect(Math.round(x+grid*k/5),k?31:25,1,12);
  }
  for(const m of markers){
    const x=Math.round(m.t0*RATE*scale-scroll),right=Math.round(m.t1*RATE*scale-scroll);
    if(x>w||right<0)continue;
    ctx.fillStyle='#ffc265';
    ctx.fillRect(x,2,2,34);
    ctx.fillRect(x,22,Math.max(6,right-x),3);
    ctx.fillText(m.title,x+4,34,132);
  }
  for(const lane of rows.querySelectorAll('.lane'))lane.style.backgroundSize=grid+'px 100%';
  const zoom=scale*Math.max(end(),1)/(width()-3);
  const vertical=$('#vertical').value;
  for(const el of rows.querySelectorAll('.clip')){
    const t=tracks[el.dataset.track],clip=t.clips[el.dataset.clip];
    const row=el.parentElement.parentElement;
    if(!row.offsetHeight||row.offsetTop+row.offsetHeight<view.scrollTop||row.offsetTop>view.scrollTop+view.clientHeight)continue;
    waveform(el.querySelector('canvas'),t.channels,clip,color(el.dataset.track),scale,scroll,w,zoom,vertical);
  }
}

// Selection on pointerdown, keyboard saves and native close requests can
// all arrive before the browser commits the field's change event.
function finishTrackName(){
  if(document.activeElement.matches('#controls input[type=text]'))document.activeElement.blur();
}
function choose(i,j){
  finishTrackName();
  if(i!==trackIndex||j!==clipIndex)selection(null);
  trackIndex=i;clipIndex=j;
  Array.from(rows.children).forEach((row,n)=>row.classList.toggle('featured',n===i));
  rows.querySelectorAll('.channel').forEach((ch,n)=>ch.classList.toggle('focus',n===i));
  for(const el of rows.querySelectorAll('.clip'))
    el.classList.toggle('selected',Number(el.dataset.track)===i&&Number(el.dataset.clip)===j);
  mixer.select(i);buttons();inspect();
}
const dbText=v=>v<=-119.5?'−∞ dB':(v>0?'+':'')+v.toFixed(1)+' dB';
function linkSlider(input,i,key){
  let editing=false;
  input.oninput=()=>{
    if(!editing)remember();
    editing=true;
    const t=tracks[i];
    t[key]=Number(input.value);
    playback?.update(i,key,t[key]);
    if(key==='gain'||key==='pan')mixer.sync(i,key,t[key]);
    if(key==='gain'){
      const ch=rows.children[i].firstElementChild;
      ch.querySelector('input').value=t.gain;
      ch.querySelector('.gain').textContent=dbText(t.gain);
    }
    if(i===trackIndex&&!inspector.hidden){
      $('#fx-'+key).value=t[key];
      $('#value-'+key).textContent=key==='pan'?panText(t.pan):dbText(t[key]);
    }
  };
  input.onchange=input.onblur=()=>editing=false;
}
const panText=v=>v===0?'Center':(v<0?'L ':'R ')+Math.round(Math.abs(v)*100);
function inspect(){
  const t=current(),index=trackIndex;
  if(!t)inspector.hidden=true;
  pressed($('#inspect'),!inspector.hidden);
  if(inspector.hidden)return;
  const controls=$('#controls');
  controls.innerHTML='<input type="text" maxlength="512" aria-label="Track name">';
  const name=controls.firstElementChild;
  name.value=t.name;
  name.onchange=()=>{
    if(tracks[index]!==t)return;
    const value=name.value.trim()||t.name;
    if(value!==t.name){
      remember();t.name=value;mixer.sync(index,'name',value);
      const row=rows.children[index];
      row.querySelectorAll('.name,b').forEach(n=>n.textContent=value);
      row.querySelector('.channel input').setAttribute('aria-label',value+' volume');
      for(const key of ['mute','solo'])row.querySelector('.'+key).setAttribute('aria-label',key+' '+value);
    }
    name.value=value;
  };
  name.onkeydown=e=>{
    if(e.isComposing)return;
    if(e.key==='Enter')name.blur();
    if((e.ctrlKey||e.metaKey)&&!e.altKey&&!e.shiftKey&&e.key.toLowerCase()==='s'){
      e.preventDefault();e.stopPropagation();
      if(!e.repeat){name.blur();$('#save').click()}
    }
  };
  for(const [key,label,min,max,step] of [['gain','Volume',...gainRange(t),.1],['pan',t.audacityMix?'Balance':'Pan',-1,1,.01],['low','Low · 160 Hz',-12,12,.1],['high','High · 4.5 kHz',-12,12,.1]]){
    if(key==='low')controls.insertAdjacentHTML('beforeend','<h3>Shelf EQ</h3>');
    const row=document.createElement('div');
    row.innerHTML='<label for="fx-'+key+'">'+label+'<span id="value-'+key+'"></span></label><input type="range" id="fx-'+key+'">';
    controls.append(row);
    const s=row.querySelector('input');
    Object.assign(s,{min,max,step,value:t[key]});
    row.querySelector('span').textContent=key==='pan'?panText(t.pan):dbText(t[key]);
    linkSlider(s,trackIndex,key);
  }
  const reset=document.createElement('button');
  reset.className='raised';reset.style.marginTop='24px';reset.textContent='Reset mix controls';
  reset.onclick=()=>{remember();Object.assign(t,{gain:0,pan:0,low:0,high:0});refresh()};
  const rack=document.createElement('button');
  rack.id='track-rack';rack.textContent='Realtime FX · '+(t.rack?.length||0);
  rack.onclick=()=>showRack('track');
  name.after(rack);
  if(nativeEngine||t.sourceFX){
    const source=document.createElement('button');
    source.id='track-source';
    source.textContent='Source FX · '+(t.sourceFX?.bypass?'Bypassed':t.sourceFX?.slots.length??0);
    source.title='Manage rendered effects and installed VST3 processors while retaining the original sound';
    source.onclick=()=>run(async()=>{
      pause();
      const index=trackIndex;
      await sourceEditor(t,next=>{
        remember();tracks[index]=next;refresh();
      },()=>playback||starting?pause():play(),pause,nativeEngine);
    });
    rack.after(source);
  }
  controls.append(reset);
  const clip=selected();
  if(!clip)return;
  const values=fadeTimes(clip);
  controls.insertAdjacentHTML('beforeend','<h3>Clip fades</h3>');
  const inputs=['Fade in','Fade out'].map((name,i)=>{
    const label=document.createElement('label');
    label.textContent=name+' (s)';
    const input=document.createElement('input');
    Object.assign(input,{type:'number',min:0,max:clip.frames/RATE,step:'any',value:values[i]/RATE});
    label.append(input);controls.append(label);
    return input;
  });
  const set=document.createElement('button');
  set.className='raised';set.textContent='Apply fades';set.id='apply-fades';
  set.onclick=()=>{
    try{
      const edited=fades(clip,...inputs.map(el=>Math.round(el.valueAsNumber*RATE)));
      remember();t.clips[clipIndex]=edited;refresh();
    }catch(e){status(e.message)}
  };
  controls.append(set);
}

function showRack(target){
  if(!current()||recording||busy||drag)return;
  const track=current();
  rackEditor(target,track,masterRack,(which,rack)=>{
    remember();
    if(which==='master')masterRack=rack;
    else track.rack=rack;
    inspect();
    if(playback||starting)play();
  });
}
$('#rack-listen').onclick=()=>playback||starting?pause():play();
$('#rack-done').onclick=()=>$('#rack-dialog').close();
$('#master-rack').onclick=()=>showRack('master');
function paintFade(el,c){
  let line=el.querySelector('.fade-line');
  if(!c.curve&&!enabled($('#automation'))){line?.remove();return}
  if(!line){
    el.insertAdjacentHTML('beforeend','<svg class="fade-line" viewBox="0 0 1000 100" preserveAspectRatio="none"><polyline vector-effect="non-scaling-stroke"/></svg>');
    line=el.querySelector('.fade-line');
  }
  const curve=c.curve??[[0,1],[1,1]];
  line.firstElementChild.setAttribute('points',curve.map(([x,y])=>[1000*x,99-98*y].join(',')).join(' '));
}
function refresh(){
  selection(null);
  if(!tracks.length){resetView();pause()}
  position=Math.min(position,end());
  trackIndex=clamp(trackIndex,0,Math.max(0,tracks.length-1));
  clipIndex=clamp(clipIndex,0,Math.max(0,(current()?.clips.length||1)-1));
  if(playback||starting)play();
  rows.replaceChildren();
  const solo=tracks.some(t=>t.solo);
  tracks.forEach((t,i)=>{
    const row=document.createElement('div');
    row.className='row';row.style.setProperty('--tint',color(i));
    row.innerHTML='<div class="channel"><div class="name"></div><div class="flex"><button class="mute" title="Mute">M</button><button class="solo" title="Solo">S</button><span class="spacer"></span><button class="fx">FX</button></div><div class="flex"><input type="range" min="-60" max="12" step=".1"><span class="gain"></span></div></div><div class="lane"></div>';
    const channel=row.firstElementChild;
    channel.querySelector('.name').textContent=t.name;
    channel.onpointerdown=()=>{if(i!==trackIndex)choose(i,0)};
    for(const key of ['mute','solo']){
      const b=channel.querySelector('.'+key);
      pressed(b,t[key]);b.setAttribute('aria-label',key+' '+t.name);
      b.onclick=()=>{remember();t[key]=!t[key];refresh()};
    }
    channel.querySelector('.fx').onclick=()=>{inspector.hidden=false;choose(i,i===trackIndex?clipIndex:0)};
    const s=channel.querySelector('input');
    [s.min,s.max]=gainRange(t);
    s.setAttribute('aria-label',t.name+' volume');s.value=t.gain;
    channel.querySelector('.gain').textContent=dbText(t.gain);
    linkSlider(s,i,'gain');
    t.clips.forEach((c,j)=>{
      const el=document.createElement('div');
      el.className='clip';el.dataset.track=i;el.dataset.clip=j;
      el.classList.toggle('dim',t.mute||(solo&&!t.solo));
      el.innerHTML='<b></b><canvas></canvas><em class="start" title="Trim start"></em><em class="end" title="Trim end"></em>';
      el.querySelector('b').textContent=t.name;
      paintFade(el,c);
      el.title='Drag to move · Shift-drag to slip the source · R for razor';
      if(nativeEngine)el.querySelector('.end').title='Trim end · Shift-drag to stretch';
      // Do not replace hand-drawn automation with a simple fade.
      const times=fadeTimes(c);
      if(!c.curve||(times[0]+times[1]<=c.frames&&JSON.stringify(c.curve)===JSON.stringify(fades(c,...times).curve))){
        for(const [side,frames] of times.entries()){
          const handle=document.createElement('span');
          handle.className='fade-handle';
          handle.dataset.edge=side?'out':'in';
          handle.style[side?'right':'left']=frames/c.frames*100+'%';
          handle.title=side?'Drag for fade out':'Drag for fade in';
          el.append(handle);
        }
      }
      if(enabled($('#automation'))){
        const layer=document.createElement('div');
        layer.className='gain-points';
        for(const [at,gain] of c.curve??[[0,1],[1,1]]){
          const dot=document.createElement('span');
          dot.style.left=at*100+'%';dot.style.top=(99-gain*98)+'%';
          layer.append(dot);
        }
        el.append(layer);
      }
      row.lastElementChild.append(el);
    });
    rows.append(row);
  });
  mixer.build(tracks,trackIndex);
  choose(trackIndex,clipIndex);layout();transport();
}

const snap=(value,e)=>enabled($('#grid'))&&!e.altKey?snapFrame(value,projectGrid):Math.round(value);
const clipTools=$('#clip-tools');
world.oncontextmenu=e=>{
  const el=e.target.closest('.clip');
  if(!el||!nativeEngine||recording||busy||drag)return;
  e.preventDefault();
  choose(Number(el.dataset.track),Number(el.dataset.clip));
  clipTools.hidden=false;
  clipTools.style.left=Math.min(e.clientX,innerWidth-clipTools.offsetWidth-4)+'px';
  clipTools.style.top=Math.min(e.clientY,innerHeight-clipTools.offsetHeight-4)+'px';
  clipTools.querySelector('button').focus({preventScroll:true});
};
clipTools.onclick=e=>{
  const action=e.target.closest('button')?.dataset.action;
  if(!action)return;
  clipTools.hidden=true;
  $('#'+action).click();
};
world.onpointerdown=e=>{
  if(e.button!==0||drag||recording||busy||e.target.closest('.channel,.trackhead'))return;
  const el=e.target.closest('.clip');
  const x=e.clientX-view.getBoundingClientRect().left+view.scrollLeft-left();
  const previous=el?.classList.contains('selected')?range:null;
  selection(null);
  if(el){
    choose(Number(el.dataset.track),Number(el.dataset.clip));
    if(enabled($('#razor'))){
      pause();seek(snap(x/scale,e));cut(e.shiftKey);return;
    }
    if(enabled($('#automation'))&&e.clientY>=el.getBoundingClientRect().top+21){
      const rect=el.querySelector('.gain-points').getBoundingClientRect();
      const clip=selected(),frame=clamp(Math.round((e.clientX-rect.left)*clip.frames/rect.width),0,clip.frames);
      const gain=clamp(1-(e.clientY-rect.top)/rect.height,0,1);
      try{
        const changed=gainPoint(clip,frame,e.shiftKey?null:gain,6/scale);
        if(changed!==clip){pause();remember();current().clips[clipIndex]=changed;refresh()}
        status('Envelope · click to set level · Shift-click to remove · V to finish');
      }catch(error){status(error.message)}
      return;
    }
    let edge=e.target.dataset.edge??(e.target.matches('em')?e.target.className:single()&&e.target===el?'range':'move');
    if(edge==='move'&&e.shiftKey)edge='slip';
    if(edge==='end'&&e.shiftKey&&nativeEngine)edge='stretch';
    drag={el,edge,x:e.clientX,clip:selected(),active:false,origin:snap(x/scale,e),
      pointer:e.pointerId,previous,position};
    if(edge==='range')pause();
    world.setPointerCapture(e.pointerId);
  }
  seek(snap(x/scale,e));
};
world.onpointermove=e=>{
  if(!drag||drag.pointer!==e.pointerId)return;
  const {clip,edge,el,x}=drag;
  if(edge==='range'){
    const a=clamp(drag.origin-clip.at,0,clip.frames);
    const b=clamp(snap(drag.origin+(e.clientX-x)/scale,e)-clip.at,0,clip.frames);
    selection(a===b?null:{start:Math.min(a,b),end:Math.max(a,b)});
    position=clip.at+Math.min(a,b);transport();
    status(range?'Selected '+time(range.end-range.start)+' · Play, Effects, Restore, Spectrum or Delete':'Ready');
    return;
  }
  if(!drag.active){
    if(Math.abs(e.clientX-x)<3)return;
    drag.active=true;
    pause();el.classList.add('active');
  }
  if(edge==='in'||edge==='out'){
    const times=fadeTimes(clip),i=edge==='out'?1:0;
    const base=i?clip.at+clip.frames:clip.at;
    const next=base+(i?-1:1)*times[i]+(e.clientX-x)/scale;
    times[i]=clamp((snap(next,e)-base)*(i?-1:1),0,clip.frames-times[1-i]);
    const c=fades(clip,...times);
    current().clips[clipIndex]=c;paintFade(el,c);
    el.querySelector('[data-edge="'+edge+'"]').style[i?'right':'left']=100*times[i]/clip.frames+'%';
    status('Fade '+edge+' · '+time(times[i]));return;
  }
  if(edge==='slip'){
    const c=slip(clip,Math.round((e.clientX-x)/scale),current().channels[0].length);
    current().clips[clipIndex]=c;
    status('Source offset · '+time(c.start));paint();return;
  }
  const origin=clip.at+(['end','stretch'].includes(edge)?clip.frames:0);
  const delta=snap(origin+(e.clientX-x)/scale,e)-origin;
  if(edge==='stretch'){
    drag.target=clamp(clip.frames+delta,Math.ceil(clip.frames/31),Math.min(20*clip.frames,RATE*86400-clip.at));
    el.style.width=drag.target*scale+'px';status('Stretch to '+time(drag.target));return;
  }
  const c=adjust(clip,edge,edge==='move'?Math.min(delta,RATE*86400-clip.at-clip.frames):delta);
  current().clips[clipIndex]=c;
  el.style.left=c.at*scale+'px';el.style.width=c.frames*scale+'px';
  status((edge==='move'?'Start  '+time(c.at):'Length  '+time(c.frames)));
  paint();
};
function finishDrag(commit){
  const d=drag;drag=null;
  if(!d)return;
  if(world.hasPointerCapture(d.pointer))world.releasePointerCapture(d.pointer);
  if(!commit){
    if(d.active){current().clips[clipIndex]=d.clip;refresh()}
    selection(d.previous);seek(d.position);status('Drag cancelled');
    return;
  }
  if(!d.active)return;
  // A live preview must not clear Redo, especially when snapping or clamping
  // lands back at the original position. Record only the final edit.
  const edited=selected(),before=d.clip;
  current().clips[clipIndex]=before;
  if(edited.at!==before.at||edited.start!==before.start||edited.frames!==before.frames||
    JSON.stringify(edited.curve)!==JSON.stringify(before.curve)){
    remember();current().clips[clipIndex]=edited;
  }
  refresh();
  if(d.edge==='stretch'&&d.target&&d.target!==before.frames)run(()=>stretchClip(d.target));
}
world.onpointerup=e=>{if(drag?.pointer===e.pointerId)finishDrag(true)};
world.onlostpointercapture=world.onpointercancel=e=>{
  if(drag?.pointer===e.pointerId)finishDrag(false);
};
window.addEventListener('blur',()=>finishDrag(false));
function cut(all=false){
  if(!selected())return;
  const result=razor(tracks,position,trackIndex,clipIndex,all);
  if(!result.count)return status('Place the playhead inside a clip to split it.');
  remember();tracks=result.tracks;clipIndex=result.selected;refresh();
}
async function stretchClip(target){
  const t=current(),c=selected();
  if(!nativeEngine||!c)return;
  if(t.sourceFX)throw Error(frozenHint);
  pause();
  if(!target){
    const length=$('#stretch-length');
    Object.assign(length,{min:Math.ceil(c.frames/31)/RATE,max:Math.min(c.frames*20/RATE,86400-c.at/RATE),value:c.frames/RATE});
    if(await dialog('#stretch-dialog')!=='stretch')return;
    target=Math.round(length.valueAsNumber*RATE);
  }
  if(target===c.frames)return;
  status('Stretching audio…');
  const out=await stretch(processing(t,c).effects,target);
  const updated=replaceClip(t,clipIndex,out);
  remember();tracks[trackIndex]=updated;refresh();
  status('Stretched clip to '+time(target));
}
function remove(){
  if(!selected())return;
  if(range&&range.end-range.start<selected().frames){
    if(current().sourceFX)return status(frozenHint);
    const updated=replaceRange(current(),clipIndex,range,current().channels.map(()=>new Float32Array(0)));
    pause();remember();position=selected().at+range.start;
    tracks[trackIndex]=updated;refresh();return;
  }
  remember();current().clips.splice(clipIndex,1);
  if(!current().clips.length)tracks.splice(trackIndex,1);
  refresh();
}

// The private audio clipboard owns just the selected samples. Copying a
// short region should not keep an entire closed session in memory.
function copyAudio(){
  const t=current(),clip=selected();
  const {start,end}=range??{start:0,end:clip.frames};
  const copy=makeTrack(t.name,t.channels.map(c=>c.slice(clip.start+start,clip.start+end)),clip.at+start);
  if(t.audacityMix)copy.audacityMix=true;
  Object.assign(copy.clips[0],crop(clip.curve,start/clip.frames,end/clip.frames));
  return copy;
}
function edit(action){
  if(recording||busy||drag)return;
  const t=current(),clip=selected();
  if(!clip&&action!=='paste')return;
  const target=clip?clip.at+(range?.start??0):0;
  const count=range?range.end-range.start:clip?.frames;
  switch(action){
    case 'razor':{
      const active=!enabled($('#razor'));
      pressed($('#razor'),active);world.classList.toggle('razor',active);
      if(active){pressed($('#automation'),false);world.classList.remove('automation');refresh()}
      status(active?'Click to split · Shift-click for all tracks · Escape to finish':'Ready');
      break;
    }
    case 'all-cut':cut(true);break;
    case 'stretch':run(()=>stretchClip());break;
    case 'crossfade':{
      const clips=crossfade(t.clips,clipIndex);
      remember();t.clips=clips;refresh();status('Equal-power crossfade applied');break;
    }
    case 'automation':{
      pressed($('#razor'),false);world.classList.remove('razor');
      const b=$('#automation'),on=!enabled(b);
      pressed(b,on);world.classList.toggle('automation',on);
      refresh();status(on?'Envelope · click to set level · Shift-click to remove · V to finish':'Ready');
      break;
    }
    case 'all':
      showWave(true);selection({start:0,end:clip.frames});seek(clip.at);break;
    case 'zoom':{
      const fit=(width()-3)/Math.max(end(),1);
      const max=Math.min(1,15000000/Math.max(end(),1));
      zoom(max>fit?Math.floor(100*Math.log((width()-3)/count/fit)/Math.log(max/fit)):0,target+count/2);
      break;
    }
    case 'copy':
    case 'cut':
      if(action==='cut'&&t.sourceFX&&range&&count<clip.frames)throw Error(frozenHint);
      clipboard=copyAudio();
      if(action==='cut'){pause();remove();seek(target)}
      buttons();status((action==='cut'?'Cut ':'Copied ')+time(count));break;
    case 'duplicate':
      append([copyAudio()]);break;
    case 'paste':{
      if(!clipboard)return;
      pause();
      const origin=clipboard.clips[0];
      if(single()&&clip&&t.channels.length===clipboard.channels.length&&
          (range||(clip.at<=position&&position<=clip.at+clip.frames))){
        const offset=position-clip.at;
        const segment=range??{start:offset,end:offset};
        const inserted=origin.frames;
        const edited=replaceRange(t,clipIndex,segment,clipboard.channels,origin);
        remember();tracks[trackIndex]=edited;position=clip.at+segment.start+inserted;
        refresh();status('Pasted audio into '+t.name);
      }else{
        if(position+origin.frames>86400*RATE)throw Error('Paste exceeds the timeline length.');
        append([{...clipboard,clips:[{...origin,at:position}]}]);
        status('Pasted on a new track at '+time(position));
      }
      break;
    }
  }
}
function doEdit(action){
  $('#edit-menu').open=false;
  try{edit(action)}catch(e){status(e.message)}
}
for(const b of document.querySelectorAll('[data-edit]'))b.onclick=()=>doEdit(b.dataset.edit);
for(const event of ['pointerdown','focusin']){
  document.addEventListener(event,e=>{
    if(!e.target.closest('#edit-menu'))$('#edit-menu').open=false;
    if(!clipTools.contains(e.target))clipTools.hidden=true;
  });
}

function dialog(id){
  const d=$(id);
  d.returnValue='';
  return new Promise(resolve=>{
    d.onclose=()=>resolve(d.returnValue);
    d.showModal();
  });
}
async function ask(question,reason,action){
  $('#question').textContent=question;$('#why').textContent=reason;$('#yes').textContent=action;
  return (await dialog('#confirm'))==='yes';
}
$('#discard').onclick=()=>$('#unsaved').close('discard');
$('#stay').onclick=()=>$('#unsaved').close('cancel');
$('#save-before').onclick=()=>$('#unsaved').close('save');
async function canLeaveSession(){
  if(!dirty())return true;
  // Only the native file dialog can tell us that a save was committed.
  if(!window.__TAURI__)return ask('Discard unsaved edits?','Save the session first to keep your edits.','Discard');
  $('#unsaved-detail strong').textContent=title;
  const choice=await dialog('#unsaved');
  if(choice==='save')return save();
  return choice==='discard';
}
function resetView(){
  pressed($('#razor'),false);world.classList.remove('razor','single','automation');pressed($('#automation'),false);
  pressed($('#wave'),false);pressed($('#multi'),true);selection(null);
}
function replace(newTracks,name,newMarkers=[],grid=defaultGrid(),master=[]){
  restoration.print=null;
  masterRack=master;
  projectGrid=grid;clearAudio();
  resetView();
  pause();mixer.reset();tracks=newTracks;markers=newMarkers;trackIndex=clipIndex=position=0;
  past.length=future.length=0;saved=revision=++nextRevision;
  title=name;view.scrollLeft=view.scrollTop=0;$('#zoom').value=0;
  refresh();status('Ready');
}
function append(newTracks){
  resetView();
  remember();
  trackIndex=tracks.length;clipIndex=0;
  tracks.push(...newTracks);
  $('#zoom').value=0;
  refresh();
  view.scrollTop=Math.max(0,rows.children[trackIndex].offsetTop-36);
  status('Added '+newTracks.length+(newTracks.length===1?' track':' tracks'));
}
async function run(task){
  if(busy||recording||drag)return;
  busy=true;
  for(const el of document.querySelectorAll('body > header,body > nav,body > main,#deck'))el.inert=true;
  try{await task()}
  catch(err){status(err.message||String(err))}
  finally{
    busy=false;
    for(const el of document.querySelectorAll('body > header,body > nav,body > main,#deck'))el.inert=false;
    $('#deck').inert=!!recording;
  }
}
async function openFiles(files){
  if(!files.length)return;
  // Older Linux save dialogs could write a session without its suffix.
  // Probe only the magic bytes, then use the normal validated project reader.
  const project=files.some(f=>/\.asdp$/i.test(f.name)) ||
    (files.length===1&&files[0].size>=8&&await files[0].slice(0,4).text()==='ASDP');
  if(project){
    if(files.length!==1)throw Error('Open one project at a time');
    // The user may choose to save back to the very project being opened.
    // Keep the current session intact until the post-save read succeeds.
    const priorSave=saved;
    if(!await canLeaveSession())return;
    let content;
    try{
      content=await readProject(files[0],(n,total)=>status('Opening project · '+Math.floor(n/total*100)+'%'),waveformPeaks);
    }catch(error){
      // WebKit invalidates an already selected File after an atomic save.
      if(saved!==priorSave)return status('Saved · Current session kept. Import again to reload.');
      throw error;
    }
    replace(content.tracks,files[0].name,content.markers,content.grid,content.master);
    return;
  }
  if(files.some(f=>/\.aup[34]$/i.test(f.name))){
    if(!nativeEngine)throw Error('Open Audacity projects in a build with the C++ engine.');
    if(files.length!==1)throw Error('Open one project at a time');
    if(dirty()){
      if(!await canLeaveSession())return;
    }else if(tracks.length&&!await ask('Import Audacity tracks?', 'This replaces the current session. Track effects are rendered. Markers and compatible clip boundaries carry over.','Import tracks'))return;
    const file=files[0];
    status('Rendering project tracks…');
    const imported=await importProject(await file.arrayBuffer(),file.name.slice(-4).toLowerCase(),effects=>{
      $('#master-effect-names').textContent=effects.join(' · ');
      return dialog('#master-import');
    });
    if(!imported)return status('Import cancelled');
    replace(imported.tracks,file.name,imported.markers);
    revision=++nextRevision;buttons();status('Imported '+tracks.length+(tracks.length===1?' track':' tracks')+' · Save as a new session');
    return;
  }
  const added=[];
  for(const file of files){
    status('Opening '+file.name+'…');
    try{
      const wav=file.size>=4*1024*1024&&/\.(wav|wave|bwf|rf64|bw64)$/i.test(file.name)
        ?await openWav(file,32,(n,total)=>status('Opening '+file.name+' · '+Math.floor(100*n/total)+'%'),waveformPeaks)
        :null;
      const parts=wav?channelParts(wav):await openAudio(await file.arrayBuffer(),file.name);
      added.push(...importedTracks(file.name.replace(/\.[^.]+$/,''),parts));
    }catch(err){throw Error('Could not open '+file.name+' · '+err.message)}
  }
  append(added);
}
function channelParts(channels){
  return channels.length<=2?[channels]:channels.map(ch=>[ch]);
}
async function openAudio(bytes,name,preview=false){
  const ext=name.split('.').pop().toLowerCase();
  const fromBrowser=async()=>{
    const channels=await decode(bytes,32);
    return preview?[channels]:channelParts(channels);
  };
  if(nativeEngine && /^(mp3|mp2|aiff?|flac|ogg|oga|opus|wv|aac|m4a|mp4|wma|caf)$/.test(ext)){
    try{return await importNative(bytes,ext,preview)}
    catch(nativeError){try{return await fromBrowser()}catch{throw nativeError}}
  }
  return fromBrowser();
}
async function localAudio(tool,selectedRange=range){
  $('#edit-menu').open=false;
  pause();
  const target=audioTarget(tracks,trackIndex,clipIndex,selectedRange);
  const state=revision;
  const result=await audioTools(target,projectGrid,tool,window.__TAURI__.core.invoke);
  if(!result)return;
  if(state!==revision||current()!==target.focus.track||selected()!==target.focus.clip)
    throw Error('The session changed. Reopen the tool and try again.');
  const changed=applyEdit(tracks,result);
  remember();tracks=changed;
  if(result.stemCount){
    trackIndex=target.focus.index+1;clipIndex=0;refresh();showWave(false);seek(target.at);
    status(result.stemCount+' tracks added · '+(result.muteSource?'Original muted':'New tracks muted')+' · Undo to restore');
    return;
  }
  refresh();
  if(selectedRange)selection(selectedRange);
  const summary=result.report.moved!=null||result.report.repaired!=null?describe(result.report):'Undo to restore';
  status(result.title+' applied · '+summary);
}
async function editAudio(mode){
  pause();
  const i=trackIndex,j=clipIndex,t=tracks[i],clip=t?.clips[j];
  if(!clip)return;
  if(t.sourceFX)throw Error(frozenHint);
  if(mode==='restore'){
    const result=await editRestoration(t,clip,range,restoration,!$('#audio-tools').hidden);
    if(!result)return;
    if(result.tool)return localAudio(result.tool,result.range);
    const edited=replaceRange(t,j,result.range,result.channels);
    remember();tracks[i]=edited;refresh();
    status(result.label+' applied · Undo to restore');
    return;
  }
  const part=range?{...clip,start:clip.start+range.start,frames:range.end-range.start}:clip;
  const {effects,spectrum}=processing(t,part,clip);
  const result=await (mode==='spectrum'?editSpectrum(spectrum):editEffects(effects));
  if(!result)return;
  const edited=replaceRange(t,j,range,result);
  remember();tracks[i]=edited;refresh();
  status(mode==='spectrum'?'Spectral edit applied · Undo to restore':'Effect applied · Undo to restore');
}
async function write(bytes,extension){
  if(window.__TAURI__)
    return window.__TAURI__.core.invoke('save_document',new Uint8Array(bytes));
  const a=document.createElement('a');
  a.href=URL.createObjectURL(new Blob([bytes],{type:extension==='wav'?'audio/wav':'application/octet-stream'}));
  a.download='Studio.'+extension;
  document.body.append(a);a.click();a.remove();
  setTimeout(()=>URL.revokeObjectURL(a.href),60000);
  return true;
}
async function save(){
  status('Saving project…');
  const writing=revision;
  const {parts,size}=projectStream(tracks,markers,projectGrid,masterRack);
  if(!await saveParts('asdp',parts,size,(n,total)=>status('Saving project · '+Math.floor(100*n/total)+'%'))){
    status('Save cancelled');
    return false;
  }
  saved=writing;buttons();
  if(dirty()){
    status('Project saved. Save again to keep newer edits.');
    return false;
  }
  status(window.__TAURI__?'Project saved':'Project download requested');
  return true;
}
const format=$('#format');
const exportNote=$('#export-note').textContent;
format.onchange=()=>{
  $('#sample-rate').hidden=$('#depth').hidden=format.value!=='wav';
  $('#flac-depth').hidden=format.value!=='flac';
  $('#extent').hidden=format.value==='aup3';
  const stems=$('#render-range').querySelector('[value=stems]');
  stems.disabled=format.value!=='wav';
  if(stems.disabled&&$('#render-range').value==='stems')$('#render-range').value='session';
  const choice=$('#render-range').value;
  const length=format.value==='aup3'||choice==='stems'?end():
    choice==='time'&&range?range.end-range.start:
    choice==='track'?duration([current()]):mixDuration(tracks);
  $('#summary').textContent=format.value==='aup3'?'Project · '+time(length):'Duration · '+time(length)+'   ·   Stereo';
  $('#export-note').textContent=$('#render-range').value==='stems'
    ?'One aligned stereo WAV per track, including muted tracks. Keeps track levels, pan and FX. Excludes the master rack. Choose float for full headroom.'
    :format.value==='aup3'?'Keeps markers and compatible cuts. Converts pan to Audacity balance to preserve the mix. Renders track effects and fades, combining overlaps or effect tails as needed. Keep the .asdp for the original edits.':({'track':'Renders the current track with master effects, regardless of mute or solo.',
      time:'Renders the audible mix within the selected time range.'}[$('#render-range').value]??exportNote);
};
$('#render-range').onchange=format.onchange;
async function exportStems(bits,rate){
  const until=end();
  const frames=Math.round(until*rate/RATE);
  if((frames*2*(bits==='float'?4:bits/8)+44)*tracks.length>0xffffffff)
    throw Error('This set exceeds 4 GB. Choose a lower sample rate or resolution.');
  let peak=0;
  async function* entries(){
    for(const [i,t] of tracks.entries()){
      status('Rendering stem '+(i+1)+' of '+tracks.length+' · '+t.name);
      const source=[{...t,mute:false,solo:false}];
      const out=preferNative()?nativeWave(source,bits,{rate,until}):await render(source,bits,{rate,until});
      const name=stemName(i,t.name,'wav');
      if(out.parts)yield {name,size:out.size,parts:out.parts};
      else yield {name,bytes:new Uint8Array(out.bytes)};
      peak=Math.max(peak,out.peak);
      if(out.peak>1&&bits!=='float')throw Error('Clipping on '+t.name+'. Choose 32-bit float or lower the track level. No ZIP was saved.');
    }
  }
  const saved=await saveParts('zip',zipStream(entries()));
  status(saved?tracks.length+' WAV stems · Peak '+dbText(20*Math.log10(peak))+'FS':'Export cancelled');
}
async function mixdown(){
  $('#render-range').querySelector('[value=time]').disabled=!range;
  $('#render-range').value=range?'time':'session';
  format.onchange();
  if(await dialog('#render')!=='export')return;
  pause();status('Rendering audio…');
  const ext=format.value;
  if(ext==='aup3'){
    if(masterRack.some(s=>!s.bypass)&&!await ask('Export without master effects?',
      'Track effects will be rendered. The shared master rack stays in your Studio session. Export a WAV for the full sound.','Export tracks'))return;
    const sources=[],meta=[];
    for(const track of tracks){
      // Keep mono tracks mono and leave the mixer settings editable.
      const {gain,pan,solo,mute,...source}=track;
      const len=duration([track]);
      const ctx=new OfflineAudioContext(track.channels.length,len,RATE);
      graph(ctx,[{...source,gain:0,pan:0,solo:false,mute:false}],0,false,true);
      const rendered=await ctx.startRendering();
      const channels=track.channels.map((_,i)=>rendered.getChannelData(i));
      const balance=projectPan(channels,pan,track.audacityMix);
      meta.push({name:track.name,gain,pan:balance,solo,mute,clips:renderedLayout(channels,track.clips)});
      sources.push(floatWave(channels));
    }
    const {files}=await job({op:'save',tracks:meta,markers},sources);
    return status(await write(files[0],ext)?'Exported Audacity project':'Export cancelled');
  }
  const bits=ext==='wav' && $('#bits').value!=='float'?Number($('#bits').value):'float';
  const choice=$('#render-range').value;
  const rate=ext==='wav'?Number($('#export-rate').value):RATE;
  if(choice==='stems')return exportStems(bits,rate);
  const limits=choice==='time'&&range?{frame:selected().at+range.start,until:selected().at+range.end}:{};
  const sources=choice==='track'?[{...current(),mute:false,solo:false}]:tracks;
  if(ext==='wav'&&preferNative()){
    const wave=nativeWave(sources,bits,{master:masterRack,rate,...limits});
    async function* checked(){
      yield* wave.parts;
      if(wave.peak>1&&bits!=='float'&&!await ask('The mix will clip',
        'Peak '+dbText(20*Math.log10(wave.peak))+'FS. Lower the mix or choose 32-bit float to preserve peaks.','Export anyway'))
        throw Error('Export cancelled');
    }
    const exported=await saveParts('wav',checked(),wave.size,(n,total)=>status('Rendering WAV · '+Math.floor(n/total*100)+'%'));
    return status(exported?'Exported WAV · Peak '+dbText(20*Math.log10(wave.peak))+'FS':'Export cancelled');
  }
  let {bytes,peak}=await render(sources,bits,{master:masterRack,rate,...limits});
  if(peak>1 && !(ext==='wav'&&bits==='float') && !await ask('The mix will clip','The peak is '+dbText(20*Math.log10(peak))+' above full scale. Lower the track levels to avoid distortion.','Export anyway'))
    return status('Export cancelled');
  if(ext!=='wav'){
    const request={op:'convert',format:ext.toUpperCase()};
    if(ext==='flac')request.bitDepth=Number($('#flac-bits').value);
    bytes=(await job(request,[bytes])).files[0];
  }
  if(!await write(bytes,ext))return status('Export cancelled');
  status((window.__TAURI__?'Exported '+ext.toUpperCase():'WAV download requested')+'  ·  Peak '+dbText(20*Math.log10(peak))+'FS');
}

function addTake({channels,at,writeFailed,unaligned,estimated,interrupted,outputInterrupted}){
  // A take is always on a fresh track. Keep its full audio if recording
  // or input latency carried it past the last frame the session can save.
  const start=Math.min(at,86400*RATE-channels[0].length);
  position=Math.min(position,start);
  append([makeTrack('Recording '+(tracks.length+1),channels,start)]);
  const warnings=[];
  if(writeFailed)warnings.push('Recording stopped · Couldn’t write to disk. Save the recovered take to a drive with free space.');
  else if(interrupted)warnings.push('Device interrupted · Check the partial take');
  if(outputInterrupted)warnings.push('Output interrupted during recording · Check the take before mixing.');
  if(start<at)warnings.push('Take moved earlier to '+time(start)+' to fit the 24-hour timeline. Check alignment.');
  else if(unaligned)warnings.push('Take kept at the recording cursor · Check alignment before mixing.');
  else if(estimated)warnings.push('Input latency estimated · Check alignment with the backing track.');
  if(warnings.length)status(warnings.join(' · '));
}
function confirmDiscardTake(){
  return ask('Discard this recording?','This take has not been added to the timeline. Discarding it cannot be undone.','Discard Take');
}
async function recoverNativeTake(info,start){
  let action='retry';
  while(true){
    try{
      if(action==='retry'){
        const take=await readTake(info,start,waveformPeaks,(n,total)=>
          status('Opening take · '+Math.floor(n/total*100)+'%'));
        position=start;
        addTake(take);
        break;
      }
      if(action==='save'){
        const {parts,size}=originalTake(info);
        if(await saveParts('wav',parts,size,(n,total)=>status('Saving take · '+Math.floor(n/total*100)+'%'))){
          status('Recording saved as a separate WAV');
          break;
        }
      }
      if(action==='discard'&&await confirmDiscardTake()){
        status('Recording discarded');
        break;
      }
    }catch(error){$('#pending-error').textContent=error.message||String(error)}
    status('Recording stopped · Take not added');
    action=await dialog('#pending-take');
  }
  await releaseTake();
}
async function nativeRecord(){
  pause();selection(null);
  const start=position;
  const stream=await nativePlay(options.overdub?tracks:[],start,end(),options,true,()=>false,()=>finish(),masterRack);
  deviceLabel(stream.rates);
  const rec=recording={state:'recording',waiting:true,native:true,
    get frame(){return start+stream.elapsed},
    get outputInterrupted(){return !!stream.outputInterrupted},
    async stop(){
      if(rec.state!=='recording')return;
      rec.state='stopping';
      rec.waiting=false;
      buttons();
      status('Opening take…');
      try{
        const info=await stream.stop();
        if(!info)throw Error('No input recorded. Check your audio device.');
        await recoverNativeTake(info,start);
      }catch(e){status(e.message||String(e))}
      finally{recording=null;deviceLabel();buttons();transport()}
    }
  };
  buttons();
  let peak=0;
  function elapsed(){
    if(rec.state!=='recording')return;
    if(rec.waiting){
      if(!stream.elapsed){
        status('Waiting for audio input… · Stop to cancel');
        requestAnimationFrame(elapsed);
        return;
      }
      rec.waiting=false;
      buttons();
    }
    peak=Math.max(peak*.95,stream.inputPeak);
    const frame=rec.frame,unit=Math.max(0,1+Math.log10(peak)/2.8);
    clock($('#clock'),frame,[unit,unit],true);
    $('#line').style.left=left()+Math.min(frame,end())*scale+'px';
    $('#selection').textContent=time(frame);
    if(tracks.length&&frame<end()&&frame*scale>view.scrollLeft+width())view.scrollLeft=frame*scale-20;
    status(rec.outputInterrupted?'Output interrupted · Still recording input · Stop to finish':
      'Recording · Input '+(peak>0?dbText(20*Math.log10(peak))+'FS':'−∞ dBFS')+' · Stop to finish');
    requestAnimationFrame(elapsed);
  }
  elapsed();
}
async function saveUnreadableTake(blob){
  const kind=blob.type.includes('mp4')?'m4a':blob.type.includes('ogg')?'ogg':
    blob.type.includes('wav')?'wav':'webm';
  async function* chunks(){
    for(let i=0;i<blob.size;i+=2**21)
      yield new Uint8Array(await blob.slice(i,i+2**21).arrayBuffer());
  }
  $('#take-error').textContent='';
  status('Recording stopped · Save the original take');
  while(true){
    const choice=await dialog('#unreadable-take');
    if(choice==='discard'&&await confirmDiscardTake())return status('Recording discarded');
    if(choice!=='save')continue;
    try{
      if(!await saveParts(kind,chunks(),blob.size))continue;
      // A browser download can still be cancelled after the link was clicked.
      if(!window.__TAURI__&&!await ask('Did the recording download?',
        'Check that you have the file before closing. Cancel to try saving again.','I Have the File'))continue;
      return status('Original recording saved');
    }catch(err){$('#take-error').textContent=err.message||String(err)}
  }
}
async function record(){
  if(preferNative()){
    try{return await nativeRecord()}
    catch(e){throw Error(String(e)+' · Check Audio Settings or choose Compatibility.')}
  }
  if(!navigator.mediaDevices?.getUserMedia||!window.MediaRecorder)
    throw Error('Microphone capture is unavailable here. You can still import audio.');
  pause();
  const stream=await navigator.mediaDevices.getUserMedia({audio:{autoGainControl:false,noiseSuppression:false,echoCancellation:false}});
  const start=position,origin=performance.now();
  const take=recording=captureInput(stream,(blob,interrupted)=>{
    recording=null;position=start;buttons();transport();
    if(!blob.size)return status('Recording stopped before any audio was captured. Check your input device.');
    run(async()=>{
      status('Opening take…');
      let channels;
      try{channels=await decode(await blob.arrayBuffer())}
      catch{return saveUnreadableTake(blob)}
      addTake({channels,at:start,interrupted});
    });
  });
  buttons();
  status('Recording at '+time(start)+' · Press Stop to finish');
  function elapsed(){
    if(recording!==take)return;
    take.frame=start+Math.round((performance.now()-origin)*RATE/1000);
    clock($('#clock'),take.frame,[0,0]);
    requestAnimationFrame(elapsed);
  }
  elapsed();
}
function finish(){
  if(recording?.state==='recording')recording.stop();
}
for(const b of document.querySelectorAll('[data-icon]'))icon(b,b.dataset.icon);
for(let i=0;i<35;i++){
  const bar=document.createElement('span'),x=(i-17)/17;
  bar.style.height=(6+Math.pow(1-x*x,2)*(25+42*Math.pow(Math.cos(i*.79),2)))+'px';
  bar.style.background='hsl('+(171+i*4.8)+' 90% 66%)';
  $('.emblem').append(bar);
}

$('#play').onclick=()=>playback||starting?pause():play();
$('#stop').onclick=()=>{if(recording)return finish();pause();seek(range?selected().at+range.start:0);if(!range)view.scrollLeft=0};
$('#home').onclick=()=>{selection(null);seek(0);view.scrollLeft=0};
$('#rec').onclick=()=>recording?finish():run(record);
function deviceLabel(rates){
  const [out,input]=rates??[options.rate];
  const rate=input&&input!==out?input/1000+' → '+out/1000:out/1000;
  $('#hardware').textContent='Audio · '+(options.mode==='web'?'System':out?rate+' kHz':'Auto');
}
deviceLabel();
$('#hardware').hidden=!window.__TAURI__;
$('#hardware').onclick=()=>run(async()=>{
  pause();options=await preferences(options);deviceLabel();
  if(options.mode==='web')clearAudio();
  status(options.mode==='web'?'Compatibility playback and recording':'Native audio · '+(options.output||'System output'));
});
$('#grid-settings').onclick=()=>run(async()=>{
  const g=await editGrid(projectGrid);
  if(!g)return;
  if(JSON.stringify(g)!==JSON.stringify(projectGrid)){remember();projectGrid=g}
  pressed($('#grid'),true);buttons();paint();
  status((g.mode==='musical'?g.bpm+' BPM · '+g.beats+'/'+g.unit+' · ':'')+'Snap to '+gridLabel(g)+' · Alt to bypass');
});
for(const id of ['loop','grid']){
  const b=$('#'+id);b.onclick=()=>pressed(b,!enabled(b));
}
$('#new').onclick=()=>run(async()=>{if(await canLeaveSession())replace([],'Untitled session')});
$('#demo').onclick=()=>run(async()=>{if(await canLeaveSession())replace(demo(),'Midnight · Demo')});
$('#browse').onclick=$('#add').onclick=()=>$('#files').click();
$('#files').onchange=e=>{const files=Array.from(e.target.files);e.target.value='';run(()=>openFiles(files))};
document.ondragover=e=>{e.preventDefault();view.classList.add('drag')};
document.ondragleave=e=>{if(!e.relatedTarget)view.classList.remove('drag')};
document.ondrop=e=>{
  e.preventDefault();view.classList.remove('drag');
  const files=Array.from(e.dataTransfer.files);
  run(()=>openFiles(files));
};
function mark(title,t0,t1,index=-1){
  if(!tracks.length||!title.trim()||!Number.isFinite(t0)||!Number.isFinite(t1)||t1<t0||t0<0||t1>86400)
    throw Error('Choose a name and valid marker times.');
  pause();remember();
  markers=[...markers.filter((_,i)=>i!==index),{title:title.trim(),t0,t1}].sort((a,b)=>a.t0-b.t0);
  buttons();paint();
}
$('#marks').onclick=()=>run(async()=>{
  pause();
  const start=$('#marker-start'),stop=$('#marker-end'),name=$('#marker-title'),list=$('#marker-list');
  let index=-1;
  function edit(i){
    index=i;const m=markers[i];
    const clip=selected();
    name.value=m?.title??'Marker '+(markers.length+1);
    start.value=m?.t0??(range?clip.at+range.start:position)/RATE;
    stop.value=m?.t1??(range?clip.at+range.end:position)/RATE;
    $('#marker-save').textContent=m?'Save marker':'Add marker';
  }
  list.replaceChildren();
  markers.forEach((m,i)=>{
    const row=document.createElement('div');
    for(const [label,action] of [[time(Math.round(m.t0*RATE))+' · '+m.title,()=>{
      selection(null);seek(m.t0*RATE);view.scrollLeft=Math.max(0,position*scale-width()/3);
      $('#marker-dialog').close('go');
    }],['Edit',()=>edit(i)],['Delete',()=>{
      remember();markers=markers.filter((_,j)=>j!==i);
      buttons();paint();$('#marker-dialog').close('remove');
    }]]){
      const button=document.createElement('button');button.type='button';button.textContent=label;
      button.onclick=action;row.append(button);
    }
    list.append(row);
  });
  edit(-1);
  if(await dialog('#marker-dialog')==='save')mark(name.value,start.valueAsNumber,stop.valueAsNumber,index);
});
$('#save').onclick=()=>run(save);
$('#export').onclick=()=>run(mixdown);
$('#spectrum').onclick=()=>run(()=>editAudio('spectrum'));
$('#restore').onclick=()=>run(()=>editAudio('restore'));
$('#audio-tools').onclick=()=>run(()=>localAudio('speech'));
$('#neural-quantize').onclick=()=>run(()=>localAudio('timing'));
$('#model-manager').onclick=()=>run(async()=>{
  $('#edit-menu').open=false;pause();
  await manageModels(window.__TAURI__.core.invoke);
});
$('#split-stems').onclick=()=>run(async()=>{
  $('#edit-menu').open=false;
  const source=current(),clip=selected(),index=trackIndex;
  if(!clip)return;
  pause();
  const result=await splitStems(source,clip);
  if(!result){status('Split cancelled');return}
  if(current()!==source||selected()!==clip||index!==trackIndex)throw Error('The source changed. Split the clip again.');
  remember();
  tracks.splice(index,1,result.source,...result.stems);
  trackIndex=index+1;clipIndex=0;
  refresh();showWave(false);
  status(result.stems.length+' stems added · '+result.backend+' · Undo to restore');
});
$('#process').onclick=()=>run(()=>editAudio('effects'));
$('#services').onclick=()=>run(async()=>{
  pause();
  await services({openAudio,append,approve:ask});
});
$('#inspect').onclick=()=>{inspector.hidden=!inspector.hidden;inspect()};
$('#undo').onclick=()=>history(past,future);
$('#redo').onclick=()=>history(future,past);
$('#split').onclick=()=>cut();$('#remove').onclick=remove;
$('#zoom').oninput=e=>zoom(e.target.value);
$('#plus').onclick=()=>zoom(Number($('#zoom').value)+8);
$('#minus').onclick=()=>zoom(Number($('#zoom').value)-8);
$('#fit').onclick=()=>zoom(0);
let queued=false;
view.onscroll=()=>{
  if(!queued)requestAnimationFrame(()=>{queued=false;paint()});
  queued=true;
};
workspace({
  layout,report:status,
  getView:()=>({wave:single(),inspector:!inspector.hidden,
    panel:enabled($('#mixer'))?'mixer':enabled($('#analyzer'))?'analyzer':null,
    vertical:$('#vertical').value,fft:enabled($('#fft'))}),
  setView:p=>{
    showWave(!!p.wave);
    if(inspector.hidden===!!p.inspector)$('#inspect').click();
    for(const id of ['mixer','analyzer'])if(enabled($('#'+id))!==(p.panel===id))$('#'+id).click();
    if(enabled($('#fft'))!==!!p.fft)$('#fft').click();
    $('#vertical').value=p.vertical??'auto';
  }
});
new ResizeObserver(layout).observe(view);
document.onkeydown=e=>{
  if(drag&&e.key==='Escape'){e.preventDefault();finishDrag(false);return}
  if(!clipTools.hidden){
    if(e.key==='Escape')clipTools.hidden=true;
    return;
  }
  if(drag||busy||$('dialog[open]')||e.target.matches('input[type=text],input[type=number],select,textarea'))return;
  const key=e.key.toLowerCase();
  if(!recording&&tracks.length&&e.altKey&&!e.ctrlKey&&!e.metaKey&&key.startsWith('arrow')){
    e.preventDefault();
    const changeTrack=key==='arrowup'||key==='arrowdown';
    const dir=key==='arrowup'||key==='arrowleft'?-1:1;
    const i=changeTrack?clamp(trackIndex+dir,0,tracks.length-1):trackIndex;
    const clips=tracks[i].clips;
    const ordered=clips.slice().sort((a,b)=>a.at-b.at);
    const c=changeTrack?ordered.find(c=>c.at<=position&&position<c.at+c.frames)??ordered[0]:
      ordered[clamp(ordered.indexOf(selected())+dir,0,ordered.length-1)];
    pause();choose(i,clips.indexOf(c));layout();
    if(!changeTrack){seek(c.at);view.scrollLeft=Math.max(0,c.at*scale-width()/5)}
    if(!single())view.scrollTop=Math.max(0,rows.children[i].offsetTop-36);
    return;
  }
  if(key==='escape'&&$('#edit-menu').open){$('#edit-menu').open=false;return}
  if((e.metaKey||e.ctrlKey)&&!e.altKey&&!e.shiftKey){
    const operation={x:'cut',c:'copy',v:'paste',d:'duplicate',a:'all',e:'zoom'}[key];
    if(operation){
      e.preventDefault();if(!e.repeat)doEdit(operation);return;
    }
  }
  if(!e.metaKey&&!e.ctrlKey&&!e.altKey){
    if((key==='r'||(key==='escape'&&enabled($('#razor'))))&&!e.repeat){doEdit('razor');return}
    if(key==='s'&&e.shiftKey&&!e.repeat){e.preventDefault();doEdit('all-cut');return}
    if((key==='v'||(key==='escape'&&enabled($('#automation'))))&&!e.repeat){doEdit('automation');return}
    if(key==='w'&&!e.repeat){showWave(!single());return}
    if(key==='escape'&&range){pause();selection(null);transport();return}
  }
  const action=e.metaKey||e.ctrlKey ? {'0':'fit','1':'wave','2':'multi','3':'mixer','4':'analyzer',z:e.shiftKey?'redo':'undo',y:'redo',s:'save',o:'add'}[key]
    : {' ':recording?'stop':'play',home:'home',m:'marks',g:'grid',s:'split',b:'spectrum',e:'process',h:'restore',backspace:'remove',delete:'remove','+':'plus','=':'plus','-':'minus'}[key];
  if(action){
    e.preventDefault();
    if(!e.repeat||action==='plus'||action==='minus')$('#'+action).click();
  }
};
if(window.__TAURI__){
  $('#services').hidden=false;
  nativeEngine=await window.__TAURI__.core.invoke('engine_available').catch(()=>false);
  if(nativeEngine){
    for(const button of document.querySelectorAll('.engine'))button.hidden=false;
    const stems=await window.__TAURI__.core.invoke('stem_options').catch(()=>null);
    if(stems?.available){
      $('#split-stems').hidden=false;
      $('[data-action="split-stems"]').hidden=false;
      if(stems.tools){
        for(const id of ['audio-tools','neural-quantize','model-manager']){
          $('#'+id).hidden=false;
          const shortcut=$('[data-action="'+id+'"]');
          if(shortcut)shortcut.hidden=false;
        }
      }
    }
    $('#edition').textContent='Audacity engine';
    $('#welcome .note').textContent='Open .asdp sessions, import Audacity projects or drop a set of stems.';
    for(const [ext,label] of [['flac','FLAC'],['mp3','MP3'],['ogg','Ogg Vorbis'],['aup3','Audacity project (.aup3)']])
      format.add(new Option(label,ext));
  }
  const win=window.__TAURI__.window.getCurrentWindow();
  win.onCloseRequested(async e=>{
    finishTrackName();
    if(!dirty()&&!busy&&!recording&&!drag)return;
    e.preventDefault();
    if($('#updates-dialog').open)$('#updates-dialog').close();
    if(busy||$('dialog[open]'))return;
    if(recording){status('Stop recording before closing the session');return}
    await run(async()=>{if(await canLeaveSession())await win.destroy()});
  });
}else{
  window.onbeforeunload=e=>{
    finishTrackName();
    // The recorder is already stopped while its last blob decodes or waits
    // for recovery. There may be no dirty timeline yet.
    if(dirty()||recording||busy){e.preventDefault();e.returnValue=true}
  };
}
refresh();

function state(){
  const recordingState=!recording?'idle':recording.waiting?'waiting':recording.state==='recording'?'recording':'stopping';
  const active=recording||playback;
  return {title,markers,rate:RATE,seconds:end()/RATE,position:(recording?.frame??position)/RATE,playing:!!playback,
    recording:recordingState==='recording',recordingState,outputInterrupted:!!recording?.outputInterrupted,
    audio:active?.native?'native':active?'web':'idle',grid:projectGrid,masterRack,
    tracks:tracks.map(({channels,alternate,clips,...t},i)=>({...t,track:i+1,channels:channels.length,
      clips:clips.map((c,j)=>({clip:j+1,at:c.at/RATE,sourceOffset:c.start/RATE,length:c.frames/RATE,...(c.curve?{gainEnvelope:c.curve}:{})}))}))};
}

async function operate(name,args){
  if(name==='studio_state')return state();
  if(busy||drag||recording||$('dialog[open]')||document.activeElement.matches('input'))
    throw Error('Finish the current edit or recording first');
  const index=args.track-1;
  const track=tracks[index];
  if(args.track&&!track)throw Error('Track does not exist');
  switch(name){
    case 'studio_mix_peak':{
      if(!tracks.length)throw Error('Open audio first');
      busy=true;
      const panes=document.querySelectorAll('body > header,body > nav,body > main,#deck');
      for(const el of panes)el.inert=true;
      try{
        const wave=nativeWave(tracks,'float',{master:masterRack,rate:args.rate??RATE});
        let bytes=0;
        for await(const part of wave.parts)bytes+=part.byteLength;
        return {samplePeak:wave.peak,peakDbfs:wave.peak>0?20*Math.log10(wave.peak):null,
          clips:wave.peak>1,frames:wave.frames,rate:args.rate??RATE,bytes};
      }finally{busy=false;for(const el of panes)el.inert=false}
    }
    case 'studio_demo':
      if(tracks.length||dirty())throw Error('Open a new session first');
      replace(demo(),'Midnight · Demo');
      break;
    case 'studio_mix':{
      const {track:_,...params}=args;
      remember();
      Object.assign(track,params);
      trackIndex=index;clipIndex=0;
      refresh();
      break;
    }
    case 'studio_transport':
      if(!tracks.length)throw Error('Open audio first');
      if(args.action==='play'){
        if(!playback)await play();
        if(!playback)throw Error('Press Play once in Studio to enable audio');
      }else if(args.action==='pause')pause();
      else if(args.action==='stop')$('#stop').click();
      else {selection(null);seek(args.seconds*RATE)}
      break;
    case 'studio_grid':
      remember();projectGrid={mode:'musical',triplet:false,...args};buttons();paint();break;
    case 'studio_split_all':{
      const frame=Math.round(args.seconds*RATE);
      const result=razor(tracks,frame,trackIndex,clipIndex,true);
      if(!result.count)throw Error('Choose a time inside a clip.');
      pause();remember();position=frame;tracks=result.tracks;clipIndex=result.selected;refresh();break;
    }
    case 'studio_slip':
    case 'studio_crossfade':{
      const j=args.clip-1,c=track.clips[j];
      if(!c)throw Error('Clip does not exist');
      const start=Math.round((args.seconds??0)*RATE);
      if(start+c.frames>track.channels[0].length)throw Error('Source audio is too short.');
      const clips=name==='studio_slip'?track.clips.map((e,k)=>k===j?{...c,start}:e):crossfade(track.clips,j);
      remember();track.clips=clips;trackIndex=index;clipIndex=j;refresh();break;
    }
    case 'studio_rack':{
      if(!tracks.length)throw Error('Open audio first');
      const {track:_,action,slot:which,...params}=args;
      const rack=track?[...(track.rack??[])]:[...masterRack];
      if(action==='add'){
        if(!params.type||which!==undefined)throw Error('Choose an effect type. New effects are added at the end.');
        rack.push({...slot(params.type),...params});
      }else{
        if(!rack[which-1])throw Error('Choose an existing slot.');
        if(action==='remove')rack.splice(which-1,1);
        else rack[which-1]={...(params.type?slot(params.type):rack[which-1]),...params};
      }
      if(!validRack(rack))throw Error('Choose valid filter settings and at most 16 effects.');
      remember();
      if(track)track.rack=rack;else masterRack=rack;
      refresh();break;
    }
    case 'studio_split':{
      const c=track.clips[args.clip-1],frame=Math.round(args.seconds*RATE);
      if(!c||split(c,frame).length!==2)throw Error('Choose a time inside the clip');
      pause();choose(index,args.clip-1);seek(frame);cut();
      break;
    }
    case 'studio_rename':
      remember();track.name=args.name.trim();refresh();break;
    case 'studio_delete':{
      const j=args.clip-1,c=track.clips[j];
      if(!c)throw Error('Clip does not exist');
      pause();selection(null);choose(index,j);remove();break;
    }
    case 'studio_marker':
      mark(args.title,args.start,args.end??args.start);break;
    case 'studio_gain_point':{
      const j=args.clip-1,c=track.clips[j];
      if(!c)throw Error('Clip does not exist');
      const edited=gainPoint(c,Math.round(args.seconds*RATE),args.level);
      remember();trackIndex=index;clipIndex=j;track.clips[j]=edited;refresh();break;
    }
    case 'studio_fades':{
      const j=args.clip-1,c=track.clips[j];
      if(!c)throw Error('Clip does not exist');
      const edited=fades(c,Math.round(args.fadeIn*RATE),Math.round(args.fadeOut*RATE));
      remember();trackIndex=index;clipIndex=j;track.clips[j]=edited;refresh();break;
    }
    case 'studio_trim':
    case 'studio_duplicate':
    case 'studio_move':{
      const j=args.clip-1,c=track.clips[j];
      if(!c)throw Error('Clip does not exist');
      const l=Math.round((args.left??0)*RATE),r=Math.round((args.right??0)*RATE);
      const next=name==='studio_trim'
        ?adjust(adjust(c,'start',l),'end',-r)
        :{...c,at:Math.round(args.seconds*RATE)};
      if(next.frames<1 || next.at+next.frames>RATE*86400 || (name==='studio_trim'&&(!l&&!r||l+r>=c.frames)))
        throw Error('Choose a valid clip range');
      remember();trackIndex=index;clipIndex=j;
      if(name==='studio_duplicate')clipIndex=track.clips.push(next)-1;
      else track.clips[j]=next;
      refresh();break;
    }
    case 'studio_source_fx':
    case 'studio_effects':
    case 'studio_parameters':
    case 'studio_process':
    case 'studio_loudness':
    case 'studio_stretch':
    case 'studio_spectral':{
      if(!nativeEngine)throw Error('This build does not have the Audacity engine');
      const j=args.clip-1,c=track?.clips[j];
      if(args.clip&&!c)throw Error('Clip does not exist');
      busy=true;
      const controls=document.querySelectorAll('body > header,body > nav,body > main,#deck');
      for(const el of controls)el.inert=true;
      try{
        if(name==='studio_effects')return {effects:(await job({op:'effects'})).state.filter(e=>e.effectType===2)};
        if(name==='studio_parameters')return (await job({op:'parameters',plugin:args.id})).state;
        if(name==='studio_source_fx'){
          const {flatten,freeze,swapSource}=await import('./source-fx.js');
          const t=track;
          let next;
          if(args.action==='add'){
            if(!args.id)throw Error('Choose an effect ID');
            const slots=t.sourceFX?.slots??[];
            if(slots.length>=16)throw Error('Source FX is full');
            const source=t.sourceFX?.bypass?t.alternate:t.channels;
            const {effects}=processing({...t,channels:source},{start:0,frames:source[0].length});
            const entry=(await effects.catalog()).find(e=>e.id===args.id&&e.effectType===2&&!e.supportsSpectral);
            if(!entry)throw Error('Choose a processor from studio_effects');
            const step={name:entry.name,id:entry.id,bypass:false,params:args.params??{}};
            const wet=await effects.apply(step.id,step.params);
            next=freeze(t,[...slots,step],wet);
          }else{
            if(!t.sourceFX)throw Error('This track has no source effects');
            if(args.action==='restore')next=flatten(t,true);
            else if(args.action==='commit')next=flatten(t);
            else next=t.sourceFX.bypass===(args.action==='bypass')?t:swapSource(t);
          }
          if(next!==t){remember();tracks[index]=next;trackIndex=index;clipIndex=0;refresh()}
          break;
        }
        const {effects,spectrum}=processing(track,c);
        if(name==='studio_loudness')return await effects.loudness();
        if(track.sourceFX)throw Error(frozenHint);
        pause();
        let changed;
        if(name==='studio_stretch')changed=await stretch(effects,Math.round(args.seconds*RATE));
        else if(name==='studio_spectral'){
          const start=Math.round(args.start*RATE),end=Math.round(args.end*RATE);
          if(!(start<end && end<=c.frames && args.high>args.low))throw Error('Choose a band inside this clip');
          changed=await spectrum.apply({...args,start,end,gain:args.gain??-96});
        }else{
          if(!(await effects.catalog()).some(e=>e.id===args.id&&e.effectType===2&&!e.supportsSpectral))
            throw Error('Choose a clip processor from studio_effects');
          changed=await effects.apply(args.id,args.params??{});
        }
        const edited=replaceClip(track,j,changed);
        remember();trackIndex=index;clipIndex=j;tracks[index]=edited;refresh();
      }finally{busy=false;for(const el of controls)el.inert=false}
      break;
    }
    case 'studio_redo':
      if(!future.length)throw Error('Nothing to redo');
      history(future,past);
      break;
    case 'studio_undo':
      if(!past.length)throw Error('Nothing to undo');
      history(past,future);
      break;
  }
  status('MCP · '+name.slice(7).replaceAll('_',' '));
  return state();
}

if(window.__TAURI__){
  serve(window.__TAURI__.core.invoke,operate,connected=>{
    $('#connection').hidden=!connected;
    if(!connected)status('Assistant disconnected');
  },nativeEngine).catch(err=>status('MCP · '+String(err)));
}
