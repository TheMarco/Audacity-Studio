import {RATE, adjust, clamp, duration, makeTrack, pack, split, unpack} from './session.js';
import {audio, decode, graph, render} from './audio.js';
import {clock, icon, surface, time, waveform} from './graphics.js';
import {demo} from './demo.js';
import {serve} from './mcp.js';

const $=sel=>document.querySelector(sel);
const view=$('#view'), rows=$('#rows'), world=$('#world'), inspector=$('aside');
const status=s=>$('#message').textContent=s;
const pressed=(button,value)=>button.setAttribute('aria-pressed',String(value));
const enabled=button=>button.getAttribute('aria-pressed')==='true';
const color=i=>['#5ce0cc','#ad99ff','#fbb25d','#65b7fc','#ff88aa','#91dc81'][i%6];
const current=()=>tracks[trackIndex];
const selected=()=>current()?.clips[clipIndex];
const end=()=>duration(tracks);
const left=()=>$('#trackcount').offsetWidth;
const width=()=>view.clientWidth-left();
let tracks=[],trackIndex=0,clipIndex=0,title='Untitled session';
let position=0,scale=1/RATE,playback,recording,request=0,busy=false,drag;
let revision=0,nextRevision=0,saved=0;
const past=[],future=[];
const dirty=()=>revision!==saved;
const snapshot=()=>({tracks:tracks.map(t=>({...t,clips:t.clips.slice()})),trackIndex,clipIndex,revision});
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
  ({tracks,trackIndex,clipIndex,revision}=from.pop());
  refresh();
}
function buttons(){
  const t=current(), c=selected();
  $('#session').textContent=(dirty()?'● ':'')+title;
  $('#undo').disabled=!past.length;
  $('#redo').disabled=!future.length;
  $('#save').disabled=!tracks.length&&!dirty();
  for(const id of ['export','play','home','inspect','fit','zoom','plus','minus'])
    $('#'+id).disabled=!tracks.length;
  $('#split').disabled=!c || position<=c.at || position>=c.at+c.frames;
  $('#remove').disabled=!c;
  $('#stop').disabled=!recording&&!playback&&!position;
  $('#trackcount').textContent='TRACKS'+(tracks.length?'   ·   '+tracks.length:'');
  $('#welcome').hidden=!!tracks.length;
  $('#world').hidden=!tracks.length;
  $('#rec').classList.toggle('live',!!recording);
  $('#rec').setAttribute('aria-label',recording?'Finish recording':'Record');
  for(const id of ['play','home','new','add','undo','redo','save','export','split','remove','demo','browse']){
    const b=$('#'+id);
    if(recording)b.disabled=true;
    else if(['new','add','demo','browse'].includes(id)) b.disabled=false;
  }
  rows.inert=inspector.inert=!!recording;
}

const samples=new Float32Array(1024);
function transport(){
  let peak=0;
  if(playback){
    playback.meter.getFloatTimeDomainData(samples);
    for(const s of samples) peak=Math.max(peak,Math.abs(s));
  }
  clock($('#clock'),position,Math.max(0,1+Math.log10(peak)/2.8));
  $('#selection').textContent=time(position);
  $('#line').style.left=(left()+position*scale)+'px';
  const c=selected();
  $('#split').disabled=!!recording || !c || position<=c.at || position>=c.at+c.frames;
}
function pause(){
  request++;
  playback?.stop();
  playback=null;
  icon($('#play'),'play');
  $('#play').classList.remove('active');
  $('#play').setAttribute('aria-label','Play');
  buttons();transport();
}
function tick(token){
  if(token!==request)return;
  const p=playback;
  position=p.frame+Math.max(0,Math.round((p.ctx.currentTime-p.start)*RATE));
  if(position>=end()){
    position=0;
    pause();
    if(enabled($('#loop'))) play();
    return;
  }
  const x=position*scale;
  if(x<view.scrollLeft || x>=view.scrollLeft+width()) view.scrollLeft=Math.max(0,x-20);
  transport();
  requestAnimationFrame(()=>tick(token));
}
async function play(){
  if(!tracks.length||recording)return;
  pause();
  const token=request;
  if(position>=end())position=0;
  try{
    const ctx=await audio();
    if(token!==request)return;
    playback=graph(ctx,tracks,position,true);
    icon($('#play'),'pause');
    $('#play').setAttribute('aria-label','Pause');
    $('#play').classList.add('active');
    buttons();tick(token);
  }catch(err){pause();status(err.message)}
}
function seek(frame){
  position=clamp(Math.round(frame),0,end());
  if(playback)play();
  else {transport();buttons()}
}
function zoom(value){
  $('#zoom').value=value;
  const focus=position*scale-view.scrollLeft;
  const x=clamp(focus,0,width());
  const anchor=(view.scrollLeft+x)/scale;
  layout();
  view.scrollLeft=Math.max(0,anchor*scale-x);
  paint();
}
function layout(){
  if(!tracks.length)return;
  const fit=(width()-3)/Math.max(end(),1);
  const max=Math.min(fit*4096,1);
  scale=fit*Math.pow(Math.max(1,max/fit),Number($('#zoom').value)/100);
  world.style.width=Math.ceil(left()+end()*scale+2)+'px';
  for(const el of rows.querySelectorAll('.clip')){
    const clip=tracks[el.dataset.track].clips[el.dataset.clip];
    el.style.left=clip.at*scale+'px';
    el.style.width=Math.max(2,clip.frames*scale)+'px';
  }
  transport();paint();
}
function paint(){
  if(!tracks.length)return;
  const w=width(),scroll=view.scrollLeft;
  const ctx=surface($('#ruler'),w,36);
  const steps=[.0001,.0002,.0005,.001,.002,.005,.01,.02,.05,.1,.2,.5,1,2,5,10,15,30,60,120,300,600,1800,3600];
  const interval=steps.find(s=>s*RATE*scale>92)||7200;
  const grid=interval*RATE*scale;
  ctx.font='11px monospace';
  for(let i=Math.floor(scroll/grid);i*grid-scroll<w;i++){
    const x=i*grid-scroll;
    ctx.fillStyle='#c9cbd2';ctx.fillText(time(Math.round(i*interval*RATE)),x+5,18);
    ctx.fillStyle='#50545c';
    for(let k=0;k<5;k++)ctx.fillRect(Math.round(x+grid*k/5),k?31:25,1,12);
  }
  for(const lane of rows.querySelectorAll('.lane'))lane.style.backgroundSize=grid+'px 100%';
  for(const el of rows.querySelectorAll('.clip')){
    const t=tracks[el.dataset.track],clip=t.clips[el.dataset.clip];
    const row=el.parentElement.parentElement;
    if(row.offsetTop+row.offsetHeight<view.scrollTop||row.offsetTop>view.scrollTop+view.clientHeight)continue;
    waveform(el.querySelector('canvas'),t.channels,clip,color(el.dataset.track),scale,scroll,w);
  }
}

function choose(i,j){
  trackIndex=i;clipIndex=j;
  rows.querySelectorAll('.channel').forEach((ch,n)=>ch.classList.toggle('focus',n===i));
  for(const el of rows.querySelectorAll('.clip'))
    el.classList.toggle('selected',Number(el.dataset.track)===i&&Number(el.dataset.clip)===j);
  buttons();inspect();
}
const dbText=v=>(v>0?'+':'')+v.toFixed(1)+' dB';
function linkSlider(input,i,key){
  let editing=false;
  input.oninput=()=>{
    if(!editing)remember();
    editing=true;
    const t=tracks[i];
    t[key]=Number(input.value);
    playback?.update(i,key,t[key]);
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
  const t=current();
  if(!t)inspector.hidden=true;
  pressed($('#inspect'),!inspector.hidden);
  if(inspector.hidden)return;
  const controls=$('#controls');
  controls.innerHTML='<input type="text" maxlength="512" aria-label="Track name">';
  const name=controls.firstElementChild;
  name.value=t.name;
  name.onchange=()=>{
    const value=name.value.trim()||t.name;
    if(value!==t.name){
      remember();t.name=value;
      rows.children[trackIndex].querySelectorAll('.name,b').forEach(n=>n.textContent=value);
    }
    name.value=value;
  };
  name.onkeydown=e=>{if(e.key==='Enter')name.blur()};
  for(const [key,label,min,max,step] of [['gain','Volume',-60,12,.1],['pan','Pan',-1,1,.01],['low','Low · 160 Hz',-12,12,.1],['high','High · 4.5 kHz',-12,12,.1]]){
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
  controls.append(reset);
}

function refresh(){
  if(!tracks.length)pause();
  position=Math.min(position,end());
  if(playback)play();
  trackIndex=clamp(trackIndex,0,Math.max(0,tracks.length-1));
  clipIndex=clamp(clipIndex,0,Math.max(0,(current()?.clips.length||1)-1));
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
    channel.querySelector('.fx').onclick=()=>{inspector.hidden=false;choose(i,0)};
    const s=channel.querySelector('input');
    s.setAttribute('aria-label',t.name+' volume');s.value=t.gain;
    channel.querySelector('.gain').textContent=dbText(t.gain);
    linkSlider(s,i,'gain');
    t.clips.forEach((c,j)=>{
      const el=document.createElement('div');
      el.className='clip';el.dataset.track=i;el.dataset.clip=j;
      el.classList.toggle('dim',t.mute||(solo&&!t.solo));
      el.innerHTML='<b></b><canvas></canvas><em class="start" title="Trim start"></em><em class="end" title="Trim end"></em>';
      el.querySelector('b').textContent=t.name;
      row.lastElementChild.append(el);
    });
    rows.append(row);
  });
  choose(trackIndex,clipIndex);layout();transport();
}

const snap=value=>enabled($('#grid'))?Math.round(value/(RATE/10))*(RATE/10):Math.round(value);
world.onpointerdown=e=>{
  if(e.button!==0||recording||busy||e.target.closest('.channel,.trackhead'))return;
  const el=e.target.closest('.clip');
  const x=e.clientX-view.getBoundingClientRect().left+view.scrollLeft-left();
  if(el){
    choose(Number(el.dataset.track),Number(el.dataset.clip));
    const edge=e.target.matches('em')?e.target.className:'move';
    drag={el,edge,x:e.clientX,clip:selected(),active:false};
    world.setPointerCapture(e.pointerId);
  }
  seek(snap(x/scale));
};
world.onpointermove=e=>{
  if(!drag)return;
  const {clip,edge,el,x}=drag;
  if(!drag.active){
    if(Math.abs(e.clientX-x)<3)return;
    drag.active=true;
    pause();remember();el.classList.add('active');
  }
  const origin=clip.at+(edge==='end'?clip.frames:0);
  const delta=snap(origin+(e.clientX-x)/scale)-origin;
  const c=adjust(clip,edge,Math.min(delta,RATE*86400-clip.at-clip.frames));
  current().clips[clipIndex]=c;
  el.style.left=c.at*scale+'px';el.style.width=c.frames*scale+'px';
  status((edge==='move'?'Start  '+time(c.at):'Length  '+time(c.frames)));
  paint();
};
world.onlostpointercapture=()=>{const changed=drag?.active;drag=null;if(changed)refresh()};
function cut(){
  if(!selected())return;
  const parts=split(selected(),position);
  if(parts.length!==2)return;
  remember();current().clips.splice(clipIndex++,1,...parts);refresh();
}
function remove(){
  if(!selected())return;
  remember();current().clips.splice(clipIndex,1);
  if(!current().clips.length)tracks.splice(trackIndex,1);
  refresh();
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
const discard=()=>!dirty()||ask('Discard unsaved edits?','Save the session first to keep your edits.','Discard');
function replace(newTracks,name){
  pause();tracks=newTracks;trackIndex=clipIndex=position=0;
  past.length=future.length=0;saved=revision=++nextRevision;
  title=name;view.scrollLeft=view.scrollTop=0;$('#zoom').value=0;
  refresh();status('Ready');
}
function append(newTracks){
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
  for(const el of document.querySelectorAll('header,nav,main'))el.inert=true;
  try{await task()}
  catch(err){status(err.message||String(err))}
  finally{
    busy=false;
    for(const el of document.querySelectorAll('header,nav,main'))el.inert=false;
  }
}
async function openFiles(files){
  if(!files.length)return;
  if(files.some(f=>/\.asdp$/i.test(f.name))){
    if(files.length!==1)throw Error('Open one project at a time');
    const content=unpack(await files[0].arrayBuffer());
    if(await discard())replace(content,files[0].name);
    return;
  }
  const added=[];
  for(const file of files){
    status('Opening '+file.name+'…');
    try{
      const channels=await decode(await file.arrayBuffer());
      added.push(makeTrack(file.name.replace(/\.[^.]+$/,'').slice(0,512),channels));
    }catch(err){throw Error('Could not open '+file.name+' · '+err.message)}
  }
  append(added);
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
  if(!await write(pack(tracks),'asdp'))return status('Save cancelled');
  saved=revision;buttons();status(window.__TAURI__?'Project saved':'Project download requested');
}
async function mixdown(){
  $('#summary').textContent=time(end())+'   ·   48 kHz   ·   Stereo';
  if(await dialog('#render')!=='export')return;
  pause();status('Rendering audio…');
  const {bytes,peak}=await render(tracks,Number($('#bits').value));
  if(peak>1 && !await ask('The mix will clip','The peak is '+dbText(20*Math.log10(peak))+' above full scale. Lower the track levels to avoid distortion.','Export anyway'))
    return status('Export cancelled');
  if(!await write(bytes,'wav'))return status('Export cancelled');
  status((window.__TAURI__?'Exported WAV':'WAV download requested')+'  ·  Peak '+dbText(20*Math.log10(peak))+'FS');
}

async function record(){
  if(!navigator.mediaDevices?.getUserMedia||!window.MediaRecorder)
    throw Error('Microphone capture is unavailable here. You can still import audio.');
  pause();
  const stream=await navigator.mediaDevices.getUserMedia({audio:{autoGainControl:false,noiseSuppression:false,echoCancellation:false}});
  const release=()=>stream.getTracks().forEach(t=>t.stop());
  try{
    const recorder=new MediaRecorder(stream);
    const parts=[],start=position,origin=performance.now();
    let failed=false;
    recorder.ondataavailable=e=>{if(e.data.size)parts.push(e.data)};
    recorder.onerror=()=>{failed=true;release();status('Recording failed. Check the microphone and permissions.')};
    recorder.onstop=()=>{
      release();recording=null;position=start;buttons();transport();
      if(failed)return;
      run(async()=>{
        status('Opening take…');
        const channels=await decode(await new Blob(parts,{type:recorder.mimeType}).arrayBuffer());
        append([makeTrack('Recording '+(tracks.length+1),channels,start)]);
      });
    };
    recorder.start();recording=recorder;buttons();
    status('Recording at '+time(start)+' · Press Stop to finish');
    function elapsed(){
      if(recording!==recorder)return;
      clock($('#clock'),start+Math.round((performance.now()-origin)*RATE/1000),0);
      requestAnimationFrame(elapsed);
    }
    elapsed();
  }catch(err){release();throw err}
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

$('#play').onclick=()=>playback?pause():play();
$('#stop').onclick=()=>{if(recording)return finish();pause();seek(0);view.scrollLeft=0};
$('#home').onclick=()=>{seek(0);view.scrollLeft=0};
$('#rec').onclick=()=>recording?finish():run(record);
for(const id of ['loop','grid']){
  const b=$('#'+id);b.onclick=()=>pressed(b,!enabled(b));
}
$('#new').onclick=()=>run(async()=>{if(await discard())replace([],'Untitled session')});
$('#demo').onclick=()=>run(async()=>{if(await discard())replace(demo(),'Midnight · Demo')});
$('#browse').onclick=$('#add').onclick=()=>$('#files').click();
$('#files').onchange=e=>{const files=Array.from(e.target.files);e.target.value='';run(()=>openFiles(files))};
document.ondragover=e=>{e.preventDefault();view.classList.add('drag')};
document.ondragleave=e=>{if(!e.relatedTarget)view.classList.remove('drag')};
document.ondrop=e=>{
  e.preventDefault();view.classList.remove('drag');
  const files=Array.from(e.dataTransfer.files);
  run(()=>openFiles(files));
};
$('#save').onclick=()=>run(save);
$('#export').onclick=()=>run(mixdown);
$('#inspect').onclick=()=>{inspector.hidden=!inspector.hidden;inspect()};
$('#undo').onclick=()=>history(past,future);
$('#redo').onclick=()=>history(future,past);
$('#split').onclick=cut;$('#remove').onclick=remove;
$('#zoom').oninput=e=>zoom(e.target.value);
$('#plus').onclick=()=>zoom(Number($('#zoom').value)+8);
$('#minus').onclick=()=>zoom(Number($('#zoom').value)-8);
$('#fit').onclick=()=>zoom(0);
let queued=false;
view.onscroll=()=>{
  if(!queued)requestAnimationFrame(()=>{queued=false;paint()});
  queued=true;
};
new ResizeObserver(layout).observe(view);
document.onkeydown=e=>{
  if(drag||busy||$('dialog[open]')||e.target.matches('input[type=text],select,textarea'))return;
  const key=e.key.toLowerCase();
  const action=e.metaKey||e.ctrlKey ? {z:e.shiftKey?'redo':'undo',y:'redo',s:'save',o:'add'}[key]
    : {' ':recording?'stop':'play',home:'home',s:'split',backspace:'remove',delete:'remove','+':'plus','=':'plus','-':'minus'}[key];
  if(action){
    e.preventDefault();
    if(!e.repeat||action==='plus'||action==='minus')$('#'+action).click();
  }
};
if(window.__TAURI__){
  const win=window.__TAURI__.window.getCurrentWindow();
  win.onCloseRequested(async e=>{
    if(!dirty()&&!busy&&!recording)return;
    e.preventDefault();
    if($('#updates-dialog').open)$('#updates-dialog').close();
    if(busy||$('dialog[open]'))return;
    if(recording){status('Stop recording before closing the session');return}
    if(await discard())await win.destroy();
  });
}else{
  window.onbeforeunload=e=>{
    if(dirty()||recording){e.preventDefault();e.returnValue=true}
  };
}
refresh();

function state(){
  return {title,rate:RATE,seconds:end()/RATE,position:position/RATE,playing:!!playback,
    tracks:tracks.map(({channels,clips,...t},i)=>({...t,track:i+1,channels:channels.length,
      clips:clips.map((c,j)=>({clip:j+1,at:c.at/RATE,length:c.frames/RATE}))}))};
}

async function operate(name,args){
  if(name==='studio_state')return state();
  if(busy||drag||recording||$('dialog[open]')||document.activeElement.matches('input'))
    throw Error('Finish the current edit or recording first');
  const index=args.track-1;
  const track=tracks[index];
  if(args.track&&!track)throw Error('Track does not exist');
  switch(name){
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
      else seek(args.seconds*RATE);
      break;
    case 'studio_split':{
      const c=track.clips[args.clip-1],frame=Math.round(args.seconds*RATE);
      if(!c||split(c,frame).length!==2)throw Error('Choose a time inside the clip');
      pause();choose(index,args.clip-1);seek(frame);cut();
      break;
    }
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
  }).catch(err=>status('MCP · '+String(err)));
}
