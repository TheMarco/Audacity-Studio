import {addAudioGuide} from './ask-audio.js';
import {attachTake,punchGuide,punchPosition} from './takes.js';
import {chooseTakes,punchSetup} from './takes-view.js';
import {arm,inputPatch,laneNumber,validPatch,reconcile,inputs,installChannels,captureMeters} from './capture.js';
import {mixDesk} from './mix-desk.js';
import {shuttleStep,reversed,heardFrame} from './shuttle.js';
import {freezeDialog} from './freeze.js';
import {invalidatePrints,unfreeze} from './freeze-state.js';
import {pictureView} from './picture.js';
import {videoFrame,audioFrame} from './timecode.js';
import {fitView} from './fit-duration.js';
import {reviewSounds} from './repair-review.js';
import {syncView} from './wave-sync.js';
import {duckingView} from './ducking.js';
import {reviewSpeech} from './speech-review.js';
import {cueKinds,cueLabel,attachCue,followCues,spliceCues,rulerCues} from './cues.js';
import {projectLibrary} from './session-library.js';
import {transitionView} from './transition.js';
import {mergedRanges,rangeGain,previewRanges,isolatedTrack,replaceChannel,pasteView,pasteSelection,copyPassage,liftClip} from './wave-edit.js';
import {commandPanel,textFocus} from './commands.js';
import {statisticsView,matchView} from './measurement.js';
import {queueView} from './render-queue.js';
import {rates,sourceInfo,validatePreset,resolveDelivery,presetControls,deliverySettings,storeSettings,editedCopy} from './delivery.js';
import {chooseFiles,showRecent,rememberFiles} from './recent.js';
import {previewFiles,place} from './media.js';
import {loopClip,loopCells,duplicateClip,arrange,linkedSelection,endOf} from './linked.js';
import {planRipple} from './linked-view.js';
import {tint,defaultTargets,nearest,reorder,setSolos,moveBetween,trim,stereoPair} from './arrangement.js';
import {clipDetails,pairSettings,draggableTrack,trackSwatches} from './arrangement-view.js';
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
import {razor,slip,slipTo,crossfade,stretch} from './clip-tools.js';
import {clickSettings,clickPlan,countFrames,editClick,scheduleClick} from './metronome.js';
import {defaultGrid,gridLabel,gridTicks,snapFrame,editGrid} from './grid.js';
import {clearAudio,nativePlay,nativeWave,settings,preferences,readTake,originalTake,releaseTake} from './native-audio.js';
import {createMixer} from './mixer.js';
import {fades,fadeTimes,gainPoint} from './envelope.js';
import {RATE, adjust, clamp, duration, mixDuration, makeTrack, withClips, importedTracks, projectStream, readProject, gainRange} from './session.js';
import {audio, captureInput, decode, graph, openWav, render} from './audio.js';
import {clock, icon, surface, time, waveform, waveformPeaks} from './graphics.js';
import {demo} from './demo.js';
import {serve,trackState} from './mcp.js';
import {job,processing,replaceClip,replaceRange,importNative,importProject} from './engine.js';
import {renderProject,projectWarning} from './project-export.js';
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
const color=i=>tint(i,tracks[i]);
const current=()=>tracks[trackIndex];
const selected=()=>current()?.clips[clipIndex];
const end=()=>duration(tracks,buses);
const left=()=>$('#trackcount').offsetWidth;
const width=()=>view.clientWidth-left();
let tracks=[],markers=[],trackIndex=0,clipIndex=0,title='Untitled session';
let position=0,scale=1/RATE,playback,recording,request=0,busy=false,drag;
let clickPrefs=clickSettings();
let patch=[],picture,buses=[],masterRack=[],projectGrid=defaultGrid(),options=settings(),starting=false;
const movie=pictureView({
  read:()=>picture,cursor:()=>position,guard:()=>busy||!!recording,
  onResize:()=>{layout();buttons();transport()},
  update:value=>{pause();remember();picture=value;movie.refresh();layout();buttons();transport()},
  go:frame=>{
    pause();selection(null);seek(frame);
    if(frame>monitorEnd())status('Beyond the end of this session.');
    else if(tracks.length&&(position*scale<view.scrollLeft||position*scale>view.scrollLeft+width()))
      view.scrollLeft=Math.max(0,position*scale-width()/2);
  }
});
// Picture extends monitoring and navigation only. Never pad an export,
// analysis or stem with silence to match the guide.
const monitorEnd=()=>Math.max(end(),movie.extent());
const preferNative=()=>!!window.__TAURI__&&options.mode!=='web';
let nativeEngine=false,range=null,clipboard=null;
const phones={fold:false,dim:false};
function updateMonitor(key,value){
  phones[key]=value;
  pressed($('#'+key),value);
  $('#monitor-reset').hidden=!phones.fold&&!phones.dim;
  $('#monitor-reset').textContent=[phones.fold?'MONO':'',phones.dim?'DIM':''].filter(Boolean).join(' · ')+' ×';
  playback?.update(0,key,Number(value));
  recording?.output?.update(0,key,Number(value));
}
for(const key of ['dim','fold'])$('#'+key).onclick=()=>updateMonitor(key,!phones[key]);
$('#monitor-reset').onclick=()=>{for(const key of ['dim','fold'])updateMonitor(key,false)};
let listening=null;
function bindSolo(b,i){
  let suppressClick=false;
  b.title='Solo · Alt-click to isolate · Hold to listen temporarily';
  b.onpointerdown=e=>{
    if(e.button!==0||recording||busy||drag||listening!==null)return;
    suppressClick=false;
    const id=e.pointerId,track=tracks[i];
    const timer=setTimeout(()=>{
      if(recording||busy||drag||tracks[i]!==track||!b.isConnected)return;
      suppressClick=true;listening=i;b.classList.add('listening');
      if(playback||starting)play();
    },300);
    const finish=event=>{
      if(event.pointerId!==undefined&&event.pointerId!==id)return;
      clearTimeout(timer);
      for(const type of ['blur','pointerup','pointercancel'])window.removeEventListener(type,finish,true);
      if(!suppressClick)return;
      b.classList.remove('listening');listening=null;
      if(playback||starting)play();
    };
    for(const type of ['blur','pointerup','pointercancel'])window.addEventListener(type,finish,true);
  };
  b.onclick=e=>{if(!suppressClick||!e.detail)toggleChannel(i,'solo',e);suppressClick=false};
}
let snapTargets={...defaultTargets},nudgeUnit='ms';
for(const b of document.querySelectorAll('[data-close]'))b.onclick=()=>b.closest('dialog').close('cancel');
let extra=new Set(),ignoreGroups=false;
const picked=()=>linkedSelection(tracks,selected(),extra,ignoreGroups);
function commitLinked(result){
  if(!result)return;
  pause();
  extra=result.picked??new Set();
  commitArrangement(result);
}
function commitRanges(plan){
  if(!plan)return;
  pause();remember();
  extra.clear();
  ({tracks,markers}=plan);position=plan.at;
  refresh();status('Edited timeline · Undo to restore');
}
async function ripple(){
  pause();
  commitRanges(await planRipple({tracks,track:current(),focus:selected(),position,range,selection:picked(),markers,dialog}));
}
async function linkedDialog(){
  const clips=picked(),c=selected(),list=$('#linked-list');
  list.replaceChildren();
  for(const t of tracks)for(const p of t.clips)if(clips.has(p)){
    const row=document.createElement('div');
    row.textContent=t.name+' · '+(p.label??time(p.at))+(p.locked?' · Locked':'');
    list.append(row);
  }
  $('#linked-dialog [value=group]').disabled=clips.size<2;
  $('#linked-dialog [value=ungroup]').disabled=![...clips].some(c=>c.group);
  $('#linked-dialog [value=suspend]').textContent=ignoreGroups?'Resume groups':'Ignore groups';
  const command=await dialog('#linked-dialog');
  if(!command||command==='cancel')return;
  if(command==='column'){
    extra=new Set(tracks.flatMap(t=>t.clips).filter(p=>p!==c&&p.at<endOf(c)&&endOf(p)>c.at));
  }else if(command==='only'){
    extra.clear();ignoreGroups=!!c.group;
  }else if(command==='suspend'){
    ignoreGroups=!ignoreGroups;extra.clear();
  }else{
    const values=[...clips],start=Math.min(...values.map(c=>c.at));
    const offset=command==='duplicate'?Math.max(...values.map(endOf))-start:command==='cursor'?position-start:command==='split'?position:0;
    const result=arrange(tracks,clips,c,command==='cursor'?'duplicate':command,offset);
    if(command==='group'){ignoreGroups=false;result.picked.clear()}
    if(command==='ungroup')result.picked.clear();
    commitLinked(result);
    status('Edited '+clips.size+' clips · Undo to restore');
    return;
  }
  choose(trackIndex,clipIndex);
  status(picked().size+' clips selected'+(ignoreGroups?' · Groups temporarily ignored':''));
}
function clickPart(el,e){
  const i=Number(el.dataset.track),j=Number(el.dataset.clip),next=tracks[i].clips[j],old=selected(),all=picked();
  if(e&&(e.metaKey||e.ctrlKey)&&!e.altKey&&old){
    if(all.has(next)&&next!==old&&extra.delete(next)){choose(trackIndex,clipIndex);return false}
    extra=all;extra.delete(next);
    choose(i,j);return false;
  }
  if(all.has(next)&&next!==old&&extra.size){extra.add(old);extra.delete(next)}
  else if(!all.has(next))extra.clear();
  choose(i,j);
  return true;
}
function linkedPreview(d,delta){
  d.result=null;
  if(!delta){layout();return}
  try{
    d.result=arrange(tracks,d.members,d.clip,d.edge,delta);
    for(const el of rows.querySelectorAll('.clip.selected,.clip.linked')){
      const c=d.result.tracks[el.dataset.track].clips[el.dataset.clip];
      el.style.left=c.at*scale+'px';el.style.width=c.frames*scale+'px';
    }
    status('Editing '+d.members.size+' clips · '+(delta/RATE).toFixed(5)+' s');
  }catch(error){layout();status(error.message)}
}

function orderTrack(from,to){
  if(recording||busy||drag)return;
  const next=reorder(tracks,from,to);
  if(next===tracks)return;
  const focus=current();
  remember();trackIndex=next.indexOf(focus);
  const colored=new Map(tracks.map((t,i)=>[t,t.color===undefined?{...t,color:i%10}:t]));
  tracks=next.map(t=>colored.get(t));
  refresh();status('Moved track to row '+(to+1));
}
function applySolo(indices){
  if(recording||busy||drag)return;
  const next=setSolos(tracks,indices);
  if(next.every((t,i)=>t===tracks[i]))return;
  remember();tracks=next;refresh();
}
$('#solo-reset').onclick=()=>applySolo(new Set());
function toggleChannel(i,key,e){
  if(recording||busy||drag)return;
  if(key==='solo'&&e.altKey){
    const exclusive=tracks[i].solo&&tracks.filter(t=>t.solo).length===1;
    applySolo(new Set(exclusive?[]:[i]));return;
  }
  remember();tracks[i][key]=!tracks[i][key];refresh();
}
function commitArrangement(result){
  remember();
  ({tracks,trackIndex,clipIndex}=result);
  refresh();
}
$('#loop-clip').onclick=()=>run(async()=>{
  pause();
  const c=selected(),cells=loopCells(current(),c),m=cells[0],input=$('#loop-count');
  input.value=c.loopCell?(endOf(cells.at(-1))-m.at)/m.frames:2;
  const frames=()=>Math.round(input.valueAsNumber*m.frames);
  input.oninput=()=>$('#loop-duration').textContent=input.checkValidity()?'Total length · '+time(frames()):'Enter 1 to 4,096 repetitions';
  input.oninput();
  $('#loop-convert').hidden=!c.loopCell;
  $('#loop-apply').textContent=c.loopCell?'Resize loop':'Loop clip';
  const action=await dialog('#loop-dialog');
  if(action==='convert'||action==='apply')commitLinked(loopClip(tracks,trackIndex,c,frames(),action==='convert'));
});
async function editClip(){
  pause();
  const t=current(),c=selected();
  const change=await clipDetails({clip:c,track:t,tracks,grid:projectGrid,unit:nudgeUnit,dialog});
  if(!change)return;
  nudgeUnit=change.unit;
  if(change.destination!==trackIndex){
    const next=tracks.slice();
    next[trackIndex]={...t,clips:t.clips.map(v=>v===c?change.clip:v)};
    commitArrangement(moveBetween(next,trackIndex,clipIndex,change.destination,change.clip.at));
  }else if(JSON.stringify(c)!==JSON.stringify(change.clip)){
    remember();t.clips[clipIndex]=change.clip;refresh();
  }
}
async function pairTracks(){
  pause();
  const pair=await pairSettings(tracks,trackIndex,dialog);
  if(!pair)return;
  const result=await stereoPair(tracks,...pair,async(t,frame,frames)=>{
    const ctx=new OfflineAudioContext(1,frames,RATE);
    graph(ctx,[{...t,route:undefined}],frame,false,true,frame+frames);
    return (await ctx.startRendering()).getChannelData(0);
  });
  commitArrangement(result);status('Created stereo pair');
}
async function chooseTargets(){
  for(const key of Object.keys(snapTargets))$('#snap-'+key).checked=snapTargets[key];
  if(await dialog('#snap-dialog')!=='apply')return;
  for(const key of Object.keys(snapTargets))snapTargets[key]=$('#snap-'+key).checked;
  pressed($('#grid'),Object.values(snapTargets).some(Boolean));
}

const restoration={print:null};
const single=()=>world.classList.contains('single');
let helpGuide, helpDocument={};
function reportContext(){
  if(!helpGuide)return;
  const flags=[];
  if(tracks.some(t=>t.clips.length))flags.push('audio');
  if(selected())flags.push('source');
  if(nativeEngine)flags.push('engine');
  if(nativeEngine&&!$('#split-stems').hidden)flags.push('stems');
  if(selected()&&!current().sourceFX)flags.push('samples');
  if(single()){
    flags.push('wave');
    const clip=selected();
    if(clip&&range&&spans().length===1&&range.end>range.start){
      flags.push('range');
      if(!clip.locked&&range.end-range.start<clip.frames)flags.push('editRange');
    }
  }else flags.push('multi');
  helpGuide.update(helpDocument,flags);
}
let heldRanges=[],editChannel=null;
const spans=()=>range?mergedRanges([...heldRanges,range]):[];
const channelFocus=()=>single()&&current()?.channels.length===2?(editChannel?.index??-1):-1;
function selection(value,extra=[]){
  range=value;heldRanges=extra;
  const el=rows.querySelector('.clip.selected');
  for(const old of rows.querySelectorAll('.range-overlay'))old.remove();
  if(el&&range){
    for(const part of [...extra,range]){
      const overlay=document.createElement('div');
      overlay.className='range-overlay'+(part!==range?' held':'');
      overlay.style.left=100*part.start/selected().frames+'%';
      overlay.style.width=100*(part.end-part.start)/selected().frames+'%';
      el.append(overlay);
    }
  }
  syncRanges();
  $('#remove').title=range?'Delete the selected audio':'Delete selected clip (Backspace)';
}
function syncRanges(){
  reportContext();
  const panel=rows.querySelector('.featured .wave-actions');
  if(!panel)return;
  const list=spans();
  panel.querySelector('small').textContent=list.length?list.length+' selected · '+time(list.reduce((a,b)=>a+b.end-b.start,0)):'Ctrl / ⌘ drag to collect ranges';
  for(const button of panel.querySelectorAll('button[data-channel]'))
    pressed(button,Number(button.dataset.channel)===channelFocus());
  for(const button of panel.querySelectorAll('[data-ranges]'))button.disabled=!list.length;
  panel.querySelector('[data-ranges=next]').disabled=list.length<2;
  panel.querySelector('[data-ranges=clear]').disabled=list.length<2;
}
function nextRange(back=false){
  const list=spans();if(list.length<2)return;
  const i=list.findIndex(r=>r.start===range.start);
  const next=list[(i+list.length+(back?-1:1))%list.length];
  selection(next,list.filter(r=>r!==next));
  const frame=selected().at+next.start;seek(frame);zoom($('#zoom').value,frame);
}
async function editRangesDialog(){
  const list=spans(),channel=channelFocus();
  if(!list.length)return;
  pause();
  $('#range-details').textContent=list.length+' disjoint range(s) · '+(channel<0?'All channels':channel?'Right only':'Left only')+' · One undo step';
  const action=await dialog('#range-dialog');
  if(!['silence','apply'].includes(action))return;
  const next=rangeGain(current(),clipIndex,list,action==='silence'?0:10**($('#range-db').valueAsNumber/20),channel);
  remember();tracks[trackIndex]=next;
  helpGuide?.completed(action==='silence'?'silence':'gain');
  refresh();status('Edited '+list.length+' range(s)');
}
function addWaveControls(channel,track){
  const wrap=document.createElement('div');wrap.className='wave-actions';
  if(track.channels.length===2){
    const controls=document.createElement('div');controls.className='flex';
    for(const [i,label] of ['Both','Left','Right'].entries()){
      const key=document.createElement('button');key.dataset.channel=i-1;key.textContent=label;
      key.title='Channel for waveform effects, spectral edits, gain and repair';
      key.onclick=()=>{editChannel=i?{lane:laneNumber(track),index:i-1}:null;syncRanges()};controls.append(key);
    }
    wrap.append(controls);
  }
  wrap.insertAdjacentHTML('beforeend','<small></small><button data-ranges="play">Play ranges</button><button data-ranges="next">Next · Tab</button><button data-ranges="gain">Gain / Silence…</button><button data-ranges="clear">Keep active</button>');
  wrap.querySelector('[data-ranges=play]').onclick=()=>{
    const work=tracks.slice(),preview=previewRanges(track,clipIndex,spans());
    work[trackIndex]=preview;play({work,from:0,until:duration([preview])});
  };
  wrap.querySelector('[data-ranges=next]').onclick=()=>nextRange();
  wrap.querySelector('[data-ranges=clear]').onclick=()=>selection(range);
  wrap.querySelector('[data-ranges=gain]').onclick=()=>run(editRangesDialog);
  channel.append(wrap);
}
function showWave(singleTrack){
  if(!tracks.length||drag||recording)return;
  pause();selection(null);
  world.classList.toggle('single',singleTrack);
  syncRanges();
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
  toggle:toggleChannel,bindSolo,
  dragTrack:(handle,row,i)=>draggableTrack(handle,row,i,orderTrack)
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
const tabs=[{id:1}];
let activeTab=tabs[0],nextTab=1;
const unsavedTabs=()=>dirty()||tabs.some(t=>t!==activeTab&&t.state.revision!==t.state.saved);
function renderTabs(){
  const bar=$('#documents-bar');
  bar.hidden=tabs.length===1;
  if(bar.hidden){bar.replaceChildren();return}
  const rows=tabs.map(tab=>{
    const active=tab===activeTab;
    const name=active?title:tab.state.title;
    const changed=active?dirty():tab.state.saved!==tab.state.revision;
    return {tab,name,active,changed};
  });
  const tag=JSON.stringify(rows.map(({tab,name,active,changed})=>[tab.id,name,active,changed]));
  if(bar.dataset.tag===tag&&bar.childElementCount)return;
  bar.dataset.tag=tag;
  bar.replaceChildren();
  for(const {tab,name,active,changed} of rows){
    const button=document.createElement('button');
    button.className='doc-tab';button.title=name;button.textContent=(changed?'● ':'')+name;
    button.setAttribute('aria-pressed',String(active));
    button.onclick=()=>run(()=>switchTab(tab));
    bar.append(button);
    if(active){
      const close=document.createElement('button');
      close.id='close-tab';close.ariaLabel='Close '+name;close.textContent='×';close.title='Close this tab';
      close.onclick=()=>run(async()=>{
        finishTrackName();
        if(!await canLeaveSession())return;
        const i=tabs.indexOf(tab);
        switchTab(tabs[i>0?i-1:1],true);
      });
      bar.append(close);
    }
  }
  bar.querySelector('[aria-pressed=true]')?.scrollIntoView({block:'nearest',inline:'nearest'});
}
function stashTab(){
  finishTrackName();pause();
  activeTab.state={tracks,patch,markers,projectGrid,masterRack,picture,buses,trackIndex,clipIndex,title,revision,saved,position,range,
    editChannel,heldRanges,extra,ignoreGroups,past:past.slice(),future:future.slice(),single:single(),
    x:view.scrollLeft,y:view.scrollTop,zoom:$('#zoom').value,vertical:$('#vertical').value,
    automation:enabled($('#automation')),loop:enabled($('#loop')),print:restoration.print};
  extra=new Set();
}
function switchTab(tab,discard=false){
  if(!tabs.includes(tab)||tab===activeTab)return;
  if(discard){pause();tabs.splice(tabs.indexOf(activeTab),1)}
  else stashTab();
  activeTab=tab;
  helpDocument={};
  const s=tab.state;
  delete tab.state;
  mixer.reset();clearAudio();resetView();
  ({tracks,patch,markers,projectGrid,masterRack,picture,buses,trackIndex,clipIndex,title,revision,saved,position,extra,ignoreGroups,editChannel}=s);
  past.splice(0,past.length,...s.past);future.splice(0,future.length,...s.future);
  restoration.print=s.print;
  $('#zoom').value=s.zoom;$('#vertical').value=s.vertical;
  pressed($('#automation'),s.automation);world.classList.toggle('automation',s.automation);
  pressed($('#loop'),s.loop);
  refresh();showWave(s.single);
  view.scrollLeft=s.x;view.scrollTop=s.y;
  selection(s.range,s.heldRanges);
  transport();paint();status(title);
}
function startTab(content,wave=false,modified=true){
  if(tracks.length||picture||dirty()||past.length||future.length||markers.length||masterRack.length||buses.length){
    stashTab();
    activeTab={id:++nextTab};tabs.push(activeTab);
  }
  editChannel=null;
  pressed($('#loop'),false);
  replace(content.tracks,content.name,content.markers,content.grid,content.master,content.picture,content.buses);
  if(modified){revision=++nextRevision;buttons()}
  if(wave)showWave(true);
}
async function readAudacityProject(file){
  if(!nativeEngine)throw Error('Open Audacity projects in a build with the C++ engine.');
  status('Rendering project tracks…');
  return importProject(await file.arrayBuffer(),file.name.slice(-4).toLowerCase(),effects=>{
    $('#master-effect-names').textContent=effects.join(' · ');
    return dialog('#master-import');
  });
}
async function openTabs(files){
  for(const file of files){
    if(/\.aup[34]$/i.test(file.name)){
      const imported=await readAudacityProject(file);
      if(!imported)return status('Import cancelled');
      startTab({...imported,name:file.name});
      if(imported.warning)status(imported.warning);
    }else if(/\.asdp$/i.test(file.name)||file.size>=8&&await file.slice(0,4).text()==='ASDP'){
      const data=await readProject(file,undefined,waveformPeaks);
      startTab({...data,name:file.name},false,false);
    }else{
      const tracks=await readAudio(file);
      startTab({tracks,name:file.name},true);
    }
    rememberFiles([file]);
  }
}
async function confirmTabs(){
  if(!await canLeaveSession())return false;
  const first=activeTab;
  for(const tab of tabs){
    if(tab===first||tab.state.saved===tab.state.revision)continue;
    switchTab(tab);
    if(!await canLeaveSession())return false;
  }
  return true;
}
$('#open-tabs').onclick=()=>{
  $('#media-menu').open=false;
  if(nativePick)run(async()=>openTabs(await chooseFiles(nativePick)));
  else $('#tab-files').click();
};
$('#tab-files').onchange=e=>{const files=Array.from(e.target.files);e.target.value='';run(()=>openTabs(files))};
$('#paste-new').onclick=()=>run(()=>{
  $('#edit-menu').open=false;
  if(!clipboard)return status('Copy a selection first.');
  const t={...clipboard,clips:clipboard.clips.map(c=>({...c,at:0}))};
  startTab({tracks:[t],name:'Pasted · '+t.name},true);
});
$('#documents').onclick=()=>run(async()=>{
  $('#media-menu').open=false;finishTrackName();pause();
  const span=range&&selected()?range:null;
  const content=await projectLibrary(snapshot(),span?selected().at+span.start:position,options.input,dialog,ask,
    span?selected().at+span.end:undefined,phones);
  if(content)startTab(content);
});


const snapshot=()=>({markers,projectGrid,masterRack,picture,buses,tracks:tracks.map(t=>({...t,clips:t.clips.slice()})),trackIndex,clipIndex,revision});
function remember(){
  past.push(snapshot());
  if(past.length>60) past.shift();
  future.length=0;
  revision=++nextRevision;
  buttons();
}
function commitSamples(lane,next,index,span,mode){
  const cues=spliceCues(markers,tracks[lane],next,index,span,mode);
  remember();tracks[lane]=next;markers=cues;
}
function history(from,to){
  if(!from.length)return;
  to.push(snapshot());
  ({tracks,markers,projectGrid,masterRack,picture,buses,trackIndex,clipIndex,revision}=from.pop());
  refresh();
  status(from===past?'Undid last edit':'Redid last edit');
}
function buttons(){
  reportContext();
  const t=current(), c=selected();
  const solos=tracks.filter(t=>t.solo).length;
  $('#solo-reset').hidden=!solos;$('#solo-reset').textContent='Solo '+solos+' ×';
  $('#grid-settings').textContent=gridLabel(projectGrid)+' ▾';
  $('#grid-settings').title=projectGrid.mode==='musical'?projectGrid.bpm+' BPM · '+projectGrid.beats+'/'+projectGrid.unit+' · Set grid':'Tempo, time signature and grid division';
  $('#workspace').disabled=!!recording||!tracks.length;
  $('#grid-settings').disabled=$('#hardware').disabled=!!recording;
  $('#session').textContent=(dirty()?'● ':'')+title;
  renderTabs();
  $('#paste-new').disabled=!clipboard||!!recording;
  $('#undo').disabled=!past.length;
  $('#redo').disabled=!future.length;
  $('#save').disabled=!tracks.length&&!dirty();
  for(const id of ['export','statistics','render-queue','export-again','edited-copy','play','home','inspect','fit','zoom','plus','minus'])
    $('#'+id).disabled=!tracks.length;
  $('#play').disabled=!monitorEnd();
  $('#home').disabled=!tracks.length&&!picture;
  $('#punch-record').disabled=!c||!!recording;
  $('#choose-takes').disabled=!c?.takes?.length||!!recording;
  $('#clip-rack').disabled=$('#fit-bed').disabled=!c||!!recording;
  $('#repair-sounds').disabled=!c||!!recording;
  $('#loop-clip').disabled=!c||!!recording;
  $('#sync-waveforms').disabled=!c||tracks.length<2||!!recording;
  $('#duck-edit').disabled=tracks.length<2||!!recording;
  $('#speech-edit').disabled=!tracks.length||!!recording;
  $('#split').disabled=!c || position<=c.at || position>=c.at+c.frames;
  $('#remove').disabled=!c;
  $('#paste-special').disabled=!c||!clipboard||!!recording;
  syncRanges();
  $('#new-mono').disabled=$('#new-stereo').disabled=!!recording;
  $('#delete-track').disabled=!t||!!recording;
  for(const button of document.querySelectorAll('[data-edit]')){
    const action=button.dataset.edit;
    button.disabled=!!recording||(action==='preview'?!range:action==='paste'?!clipboard:
      action==='up'?!t||trackIndex===0:action==='down'?!t||trackIndex===tracks.length-1:
      action==='targets'?false:action==='pair'?!t:!c);
  }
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
  $('#metronome').disabled=$('#record-setup').disabled=!!recording;
  $('#metronome').setAttribute('aria-pressed',String(clickPrefs.mode!=='off'||!!clickPrefs.bars));
  $('#metronome').title='Metronome · '+({off:'Off',record:'Recording',both:'Playback and recording'})[clickPrefs.mode]+
    (clickPrefs.bars?' · Count '+clickPrefs.bars+' bar'+(clickPrefs.bars===2?'s':''):'');
  $('#record-setup').textContent=patch.length?patch.length+' ⌄':'⌄';
  $('#record-setup').title=patch.length?patch.length+' recording lanes armed':'Recording inputs';
  $('#rec').classList.toggle('live',!!recording&&!recording.waiting&&!stopping);
  $('#rec').setAttribute('aria-label',stopping?'Opening take':recording?.waiting?'Cancel recording start':recording?'Finish recording':'Record');
  for(const id of ['play','home','new','add','undo','redo','save','export','split','remove','demo','browse']){
    const b=$('#'+id);
    if(recording)b.disabled=true;
    else if(['new','add','demo','browse'].includes(id)) b.disabled=false;
  }
  rows.inert=inspector.inert=!!recording;
  $('#documents-bar').inert=busy||!!recording;
  // A transport update can arrive while a project write is still in flight.
  // The mixer sits outside <main>, so it needs its own busy guard.
  $('#deck').inert=$('#picture-panel').inert=busy||!!recording;
}

const samples=new Float32Array(1024);
function transport(){
  const levels=playback?.meters.map(meter=>{
    let peak=0;
    meter.getFloatTimeDomainData(samples);
    for(const s of samples)peak=Math.max(peak,Math.abs(s));
    return Math.max(0,1+Math.log10(peak)/2.8);
  })??[0,0];
  movie.sync(position,playback?(shuttle||1):0);
  clock($('#clock'),position,levels,tracks.length>0||!!picture);
  mixer.draw(playback);
  $('#selection').textContent=range?time(selected().at+range.start)+' – '+time(selected().at+range.end):time(position);
  $('#line').style.left=(left()+position*scale)+'px';
  const c=selected();
  $('#split').disabled=!!recording || !c || position<=c.at || position>=c.at+c.frames;
}
let previewReturn=null,previewDone=null,shuttle=0,shuttleStart=0,shuttleLimit=0;
const shuttleButton=$('#shuttle-keys');
function setShuttleKeys(value){
  if(!value&&shuttle)pause();
  pressed(shuttleButton,value);
  shuttleButton.textContent=value?'Restore standard J / K / L keys':'Enable J / K / L shuttle';
}
try{setShuttleKeys(localStorage.getItem('studio.shuttle')==='on')}catch{}
shuttleButton.onclick=()=>{
  const value=!enabled(shuttleButton);
  setShuttleKeys(value);
  try{localStorage.setItem('studio.shuttle',value?'on':'off')}catch{}
  status(value?'J reverse · K stop · L forward · Repeat for 2× and 3×':'Standard keys restored');
};
function elapsedFrames(p){
  return p.native?p.elapsed:Math.max(0,Math.round((p.ctx.currentTime-p.start)*RATE));
}
function shuttleKey(key){
  const step=shuttleStep(key,shuttle);
  pause();
  if(step)play(null,step);
  else status('Stopped · '+time(position));
}
function pause(){
  if(shuttle&&playback)position=heardFrame(shuttleStart,shuttle,elapsedFrames(playback),shuttleLimit);
  shuttle=0;
  if(previewReturn!==null){
    position=previewReturn;previewReturn=null;
    const done=previewDone;previewDone=null;done?.();
  }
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
  const elapsed=elapsedFrames(p);
  position=shuttle?heardFrame(shuttleStart,shuttle,elapsed,shuttleLimit):p.frame+elapsed;
  if(shuttle&&(shuttle<0?position<=0:position>=until)){pause();status('Stopped');return}
  if(!shuttle&&position>=until){
    if(previewReturn!==null){pause();return}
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
function auditionCut(){
  if(!range||!selected()||range.end-range.start>=selected().frames)
    throw Error('Select part of the clip to hear the cut.');
  if(current().sourceFX)throw Error(frozenHint);
  const work=tracks.slice(),join=selected().at+range.start;
  work[trackIndex]=replaceRange(current(),clipIndex,range,current().channels.map(()=>new Float32Array(0)));
  const from=Math.max(0,join-RATE*1.5);
  const until=Math.min(single()?duration([work[trackIndex]]):duration(work),join+RATE*1.5);
  if(until<=from)throw Error('Leave some audio on either side of the cut.');
  status('Previewing the cut · Escape to return');
  return play({work,from,until});
}
async function play(preview=null,rate=0){
  if(recording||(!tracks.length&&!movie.extent()))return;
  pause();
  const token=request;
  shuttle=rate;
  shuttleLimit=monitorEnd();
  if(rate<0&&(position===0||position>shuttleLimit))position=shuttleLimit;
  if(rate>0&&position>=shuttleLimit)position=0;
  shuttleStart=position;
  const work=rate<0?reversed(tracks,position):preview?.work??tracks;
  const from=rate?0:preview?preview.from:range?selected().at+range.start:0;
  const until=rate?(rate<0?position:shuttleLimit):preview?preview.until:range?selected().at+range.end:
    single()&&current()?Math.max(duration([current()],buses),movie.extent()):shuttleLimit;
  if(until<=0){shuttle=0;return}
  if(preview){previewReturn=position;previewDone=preview.done}
  if(!rate&&(preview||position<from||position>=until))position=from;
  const frame=rate<0?0:position;
  try{
    starting=true;buttons();
    const isolated=preview?.all?null:listening??(single()?trackIndex:null);
    const focus=isolated===null?work:work.map((t,i)=>({...t,mute:i!==isolated,solo:false}));
    const click=preview||rate?null:clickPlan(clickPrefs,projectGrid,false);
    let stream;
    if(preferNative()){
      try{
        stream=await nativePlay(focus,frame,until,{...options,...phones,shuttle:rate,click},false,()=>token!==request,err=>{
          if(token===request){pause();status(String(err))}
        },masterRack,buses);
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
      stream=graph(ctx,focus,frame,phones,false,until,masterRack,rate,buses,click);
    }
    starting=false;playback=stream;deviceLabel(stream.rates);
    if(rate)status((rate<0?"◀ Reverse ":"▶ Forward ")+Math.abs(rate)+"× · K to stop");
    icon($('#play'),'pause');
    $('#play').setAttribute('aria-label','Pause');
    $('#play').classList.add('active');
    buttons();tick(token,until);
  }catch(err){if(token===request){pause();status(err.message||String(err))}}
}
function seek(frame){
  if(previewReturn!==null||shuttle)pause();
  position=clamp(Math.round(frame),0,monitorEnd());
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
  const fit=(width()-3)/(monitorEnd()||RATE*10);
  const max=Math.min(1,15000000/Math.max(monitorEnd(),1));
  scale=fit*Math.pow(Math.max(1,max/fit),Number($('#zoom').value)/100);
  world.style.width=Math.ceil(left()+(monitorEnd()||RATE*10)*scale+2)+'px';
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
  for(const group of rulerCues(markers,scale,scroll,w)){
    const {marker:m,count}=group,x=Math.round(group.x),right=Math.round(group.right);
    ctx.fillStyle=m.kind===3?'#8ed7cd':'#ffc265';
    ctx.fillRect(x,2,2,34);
    ctx.fillRect(x,22,Math.max(6,right-x),3);
    const label=count===1?m.title:m.kind===3?count+' cues':m.title+' +'+(count-1);
    ctx.fillText(label,x+4,34,count===1?132:78);
  }
  for(const lane of rows.querySelectorAll('.lane'))lane.style.backgroundSize=grid+'px 100%';
  const zoom=scale*Math.max(monitorEnd(),1)/(width()-3);
  const vertical=$('#vertical').value;
  for(const el of rows.querySelectorAll('.clip')){
    const t=tracks[el.dataset.track],clip=t.clips[el.dataset.clip];
    const row=el.parentElement.parentElement;
    if(!row.offsetHeight||row.offsetTop+row.offsetHeight<view.scrollTop||row.offsetTop>view.scrollTop+view.clientHeight)continue;
    waveform(el.querySelector('canvas'),t.channels,clip,clip.color===undefined?color(+el.dataset.track):tint(+el.dataset.track,clip),scale,scroll,w,zoom,vertical);
  }
}

// Selection on pointerdown, keyboard saves and native close requests can
// all arrive before the browser commits the field's change event.
function finishTrackName(){
  if(document.activeElement.matches('#controls input[type=text]'))document.activeElement.blur();
}
function choose(i,j){
  finishTrackName();
  // History and assistant edits set trackIndex before refreshing. Track
  // numbers can also change when rows are reordered or removed.
  if(editChannel&&(!tracks[i]||laneNumber(tracks[i])!==editChannel.lane))editChannel=null;
  if(i!==trackIndex||j!==clipIndex)selection(null);
  trackIndex=i;clipIndex=j;
  Array.from(rows.children).forEach((row,n)=>row.classList.toggle('featured',n===i));
  rows.querySelectorAll('.channel').forEach((ch,n)=>ch.classList.toggle('focus',n===i));
  const members=picked();
  extra=new Set([...extra].filter(c=>members.has(c)&&c!==selected()));
  $('#linked-edit').textContent='Linked editing · '+members.size+(ignoreGroups?' (off)':'')+'…';
  for(const el of rows.querySelectorAll('.clip')){
    const focus=Number(el.dataset.track)===i&&Number(el.dataset.clip)===j;
    const part=tracks[el.dataset.track].clips[el.dataset.clip];
    el.classList.toggle('selected',focus);
    el.classList.toggle('linked',!focus&&members.has(part));
    el.classList.toggle('grouped',!!part.group&&!ignoreGroups);
  }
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
    if(t.printed&&(key==='low'||key==='high')){
      delete t.printed;
      $('#track-freeze').textContent='Freeze track…';
      if(playback||starting)play();
    }else playback?.update(i,key,t[key]);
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
      row.querySelector('.name').textContent=value;
      row.querySelectorAll('.clip b').forEach((n,i)=>n.textContent=t.clips[i].label||value);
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
  const freeze=document.createElement('button');
  freeze.id='track-freeze';freeze.disabled=!t.clips.length;
  freeze.textContent=t.printed?'Unfreeze track':'Freeze track…';
  freeze.onclick=()=>run(async()=>{
    pause();
    const rev=revision;
    const rendered=t.printed?unfreeze(t):await freezeDialog(t,dialog);
    if(!rendered)return;
    if(t!==current()||rev!==revision)throw Error('The track changed. Try freezing it again.');
    remember();tracks[index]=rendered;refresh();
    status(t.printed?'Unfroze '+t.name:rendered.printed?'Froze '+t.name+' · Fader and pan stay live':
      rendered.extraTail?'Effect tail · '+rendered.extraTail+' s':'Cleared effect tail');
  });
  const rack=document.createElement('button');
  rack.id='track-rack';rack.textContent='Realtime FX · '+(t.rack?.length||0);
  rack.onclick=()=>showRack('track');
  name.after(trackSwatches(t,color(index),i=>{
    if(t.color===i)return;
    remember();t.color=i;refresh();
  }),rack,freeze);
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
  if(clip.sourceName){
    const sourceName=document.createElement('div');
    sourceName.textContent='Source · '+clip.sourceName;
    sourceName.title=clip.sourceName;sourceName.className='clip-source-name';
    controls.append(sourceName);
  }
  const settings=document.createElement('button');
  settings.textContent='Clip settings…';settings.className='raised';settings.id='clip-settings';
  settings.onclick=()=>run(editClip);controls.append(settings);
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

const caption=(t,c)=>(c.takes?.length?'Takes · ':'')+(c.rack?.length?(c.bypass?'FX off · ':'FX · '):'')+(c.label||t.name);
$('#clip-rack').onclick=()=>{if(selected())showRack('clip')};
function showRack(target){
  if(!current()||recording||busy||drag)return;
  const track=current();
  rackEditor(target,track,masterRack,(which,rack,bypass)=>{
    remember();
    if(which==='master')masterRack=rack;
    else if(which==='room')track.room=rack;
    else if(which==='clip'){
      const c={...selected(),rack,bypass};
      if(!rack.length){delete c.rack;delete c.bypass}
      track.clips[clipIndex]=c;
      const flag=rows.querySelector('.clip[data-track="'+trackIndex+'"][data-clip="'+clipIndex+'"] b');
      if(flag)flag.textContent=caption(track,c);
    }else track.rack=rack;
    if(track.printed&&which!=='master'){delete track.printed;layout()}
    inspect();
    if(playback||starting)play();
  },selected());
}
$('#rack-listen').onclick=()=>playback||starting?pause():play();
$('#rack-done').onclick=()=>$('#rack-dialog').close();
$('#master-rack').onclick=()=>showRack('master');
function openDesk(tab){
  return run(async()=>{
    pause();
    const frame=range?selected().at+range.start:0;
    const until=range?selected().at+range.end:end();
    const result=await mixDesk({tracks,buses,master:masterRack,tab,trackIndex,dialog,frame,until,
      native:preferNative(),options:{...options,...phones}});
    if(!result)return;
    remember();
    buses=result.buses;
    tracks=result.tracks;
    refresh();
    status('Updated routing and automation');
  });
}
$('#bus-editor').onclick=$('#send-editor').onclick=()=>openDesk('buses');
$('#automation-editor').onclick=()=>openDesk('automation');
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
  invalidatePrints(tracks);
  patch=reconcile(patch,tracks);
  movie.refresh();
  markers=followCues(tracks,markers,{separate:true,selection:extra});
  selection(null);
  if(!tracks.length){resetView();pause()}
  position=Math.min(position,monitorEnd());
  trackIndex=clamp(trackIndex,0,Math.max(0,tracks.length-1));
  clipIndex=clamp(clipIndex,0,Math.max(0,(current()?.clips.length||1)-1));
  if(playback||starting)play();
  rows.replaceChildren();
  const solo=tracks.some(t=>t.solo);
  tracks.forEach((t,i)=>{
    const row=document.createElement('div');
    row.className=t.printed?'row frozen':'row';row.style.setProperty('--tint',color(i));
    row.innerHTML='<div class="channel"><div class="name"></div><div class="flex"><button class="mute" title="Mute">M</button><button class="solo" title="Solo">S</button><span class="spacer"></span><button class="fx">FX</button></div><div class="flex"><input type="range" min="-60" max="12" step=".1"><span class="gain"></span></div></div><div class="lane"></div>';
    const channel=row.firstElementChild;
    channel.querySelector('.name').textContent=t.name;
    channel.querySelector('.name').title='Drag to reorder tracks';
    draggableTrack(channel.querySelector('.name'),row,i,orderTrack);
    channel.onpointerdown=()=>{if(i!==trackIndex)choose(i,0)};
    for(const key of ['mute','solo']){
      const b=channel.querySelector('.'+key);
      pressed(b,t[key]);b.setAttribute('aria-label',key+' '+t.name);
      if(key==='solo')bindSolo(b,i);
      else b.onclick=e=>toggleChannel(i,key,e);
    }
    if(preferNative()){
      const rec=document.createElement('button');
      rec.className='arm-input';rec.textContent='R';rec.setAttribute('aria-label','Arm '+t.name);
      const lane=patch.find(p=>p.lane===laneNumber(t));
      pressed(rec,!!lane);
      rec.title=lane?'Armed · Input '+(lane.first+1)+' · Right-click to assign':'Arm for recording · Right-click to assign inputs';
      rec.onclick=()=>{
        if(recording||busy)return;
        try{patch=arm(patch,t);refresh()}catch(e){status(e.message)}
      };
      rec.oncontextmenu=e=>{e.preventDefault();openInputPatch()};
      channel.querySelector('.solo').after(rec);
    }
    channel.querySelector('.fx').onclick=()=>{inspector.hidden=false;choose(i,i===trackIndex?clipIndex:0)};
    const s=channel.querySelector('input');
    [s.min,s.max]=gainRange(t);
    s.setAttribute('aria-label',t.name+' volume');s.value=t.gain;
    channel.querySelector('.gain').textContent=dbText(t.gain);
    linkSlider(s,i,'gain');
    addWaveControls(channel,t);
    if(!t.clips.length){
      const hint=document.createElement('span');
      hint.className='empty-lane';
      hint.textContent=(t.channels.length===1?'Mono':'Stereo')+' · Drop audio here';
      row.lastElementChild.append(hint);
    }
    t.clips.forEach((c,j)=>{
      const el=document.createElement('div');
      el.className='clip';el.dataset.track=i;el.dataset.clip=j;
      el.classList.toggle('loop-cell',!!c.loopCell);
      el.classList.toggle('dim',!!c.muted||t.mute||(solo&&!t.solo));
      el.classList.toggle('muted',!!c.muted);el.classList.toggle('locked',!!c.locked);
      if(c.color!==undefined)el.style.setProperty('--tint',tint(i,c));
      el.innerHTML='<b></b><canvas></canvas><em class="start" title="Trim start"></em><em class="end" title="Trim end"></em>';
      el.querySelector('b').textContent=caption(t,c);
      el.querySelector('b').ondblclick=()=>{choose(i,j);run(editClip)};
      el.ondblclick=e=>{
        if(e.target.closest('b')||single())return;
        const frame=c.at+(e.clientX-el.getBoundingClientRect().left)/scale;
        if(!t.clips.some(o=>c!==o&&o.at<=frame&&o.at+o.frames>frame))return;
        choose(i,j);run(()=>transition(frame));
      };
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

const snap=(value,e,ignore,span=0)=>{
  if(picture?.snap&&!e.altKey){
    $('#snap-guide')?.remove();
    return audioFrame(videoFrame(value,picture.rate),picture.rate);
  }
  if(!enabled($('#grid'))||e.altKey){$('#snap-guide')?.remove();return Math.round(value)}
  const result=nearest(value,{grid:projectGrid,scale,tracks,markers,targets:snapTargets,ignore,span,position});
  if(ignore&&result.label){
    let line=$('#snap-guide');
    if(!line){line=document.createElement('div');line.id='snap-guide';line.append(document.createElement('span'));world.append(line)}
    line.style.left=(left()+result.anchor*scale)+'px';line.firstChild.textContent=result.label;
  }else $('#snap-guide')?.remove();
  return result.frame;
};
const clipTools=$('#clip-tools');
world.oncontextmenu=e=>{
  const el=e.target.closest('.clip');
  if(!el||recording||busy||drag)return;
  if(!nativeEngine)for(const b of clipTools.querySelectorAll('[data-action]:not([data-action="clip-properties"],[data-action="ripple-edit"],[data-action="linked-edit"],[data-action="loop-clip"],[data-action="punch-record"],[data-action="choose-takes"],[data-action="clip-rack"])'))b.hidden=true;
  e.preventDefault();
  clickPart(el);
  clipTools.querySelector('[data-action="choose-takes"]').hidden=!selected()?.takes?.length;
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
  const held=previous?heldRanges:[],collect=previous&&single()&&(e.metaKey||e.ctrlKey)?spans():[];
  selection(null);
  if(el){
    if(!clickPart(el,single()?null:e))return;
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
    if(edge==='end'&&selected().loopCell){
      const cells=loopCells(current(),selected());
      if(cells.at(-1)!==selected())return status('Drag the last edge to resize the loop.');
      if(selected().locked)return status('Unlock this clip before resizing the loop.');
      edge='repeat';
    }
    if(edge==='end'&&e.shiftKey&&nativeEngine)edge='stretch';
    if(selected().locked&&['move','stretch','slip','start','end'].includes(edge)){
      status('Locked in time · unlock in Clip settings');return;
    }
    drag={el,edge,x:e.clientX,y:e.clientY,clip:selected(),active:false,origin:snap(x/scale,e),
      pointer:e.pointerId,previous,position,held,collect,members:!single()&&['move','start','end'].includes(edge)?picked():new Set()};
    if(edge==='range')pause();
    // Capturing on the timeline retargets both clicks away from the clip,
    // preventing its double-click handler from opening the overlap editor.
    drag.capture=e.target.matches('b')?e.target:el;
    drag.capture.setPointerCapture(e.pointerId);
  }else if(e.target.closest('.lane')){
    const row=e.target.closest('.row'),i=Array.prototype.indexOf.call(rows.children,row);
    if(i>=0){extra.clear();choose(i,0)}
  }
  seek(snap(x/scale,e));
};
world.onpointermove=e=>{
  if(!drag||drag.pointer!==e.pointerId)return;
  const {clip,edge,el,x}=drag;
  if(edge==='range'){
    const a=clamp(drag.origin-clip.at,0,clip.frames);
    const b=clamp(snap(drag.origin+(e.clientX-x)/scale,e)-clip.at,0,clip.frames);
    selection(a===b?null:{start:Math.min(a,b),end:Math.max(a,b)},drag.collect);
    position=clip.at+Math.min(a,b);transport();
    status(range?'Selected '+time(range.end-range.start)+' · Play, Effects, Restore, Spectrum or Delete':'Ready');
    return;
  }
  if(!drag.active){
    if(Math.abs(e.clientX-x)<3&&(edge!=='move'||Math.abs(e.clientY-drag.y)<3))return;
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
  const origin=clip.at+(['end','stretch','repeat'].includes(edge)?clip.frames:0);
  const multi=drag.members.size>1;
  const delta=snap(origin+(e.clientX-x)/scale,e,multi?drag.members:selected(),edge==='move'?clip.frames:0)-origin;
  if(edge==='repeat'){
    const first=loopCells(current(),clip)[0];
    drag.target=Math.max(first.frames,endOf(clip)+delta-first.at);
    el.style.width=Math.max(2,(drag.target+first.at-clip.at)*scale)+'px';
    status('Loop length · '+time(drag.target));return;
  }
  if(multi)return linkedPreview(drag,delta);
  if(edge==='move'&&!single()){
    const lane=document.elementFromPoint(e.clientX,e.clientY)?.closest('.row');
    const to=lane?Array.prototype.indexOf.call(rows.children,lane):-1;
    if(drag.destination!==to){
      rows.querySelector('.lane.target')?.classList.remove('target');
      drag.destination=to;
      if(to>=0&&to!==trackIndex)lane.querySelector('.lane').classList.add('target');
    }
  }
  if(edge==='stretch'){
    drag.target=clamp(clip.frames+delta,Math.ceil(clip.frames/31),Math.min(20*clip.frames,RATE*86400-clip.at));
    el.style.width=drag.target*scale+'px';status('Stretch to '+time(drag.target));return;
  }
  const c=trim(clip,edge,edge==='move'?Math.min(delta,RATE*86400-clip.at-clip.frames):delta,current().channels[0].length);
  current().clips[clipIndex]=c;
  el.style.left=c.at*scale+'px';el.style.width=c.frames*scale+'px';
  status((edge==='move'?'Start  '+time(c.at):'Length  '+time(c.frames)));
  paint();
};
function finishDrag(commit){
  const d=drag;drag=null;
  $('#snap-guide')?.remove();
  rows.querySelector('.lane.target')?.classList.remove('target');
  if(!d)return;
  if(d.capture.hasPointerCapture(d.pointer))d.capture.releasePointerCapture(d.pointer);
  if(!commit){
    if(d.active){current().clips[clipIndex]=d.clip;refresh()}
    selection(d.previous,d.held);seek(d.position);status('Drag cancelled');
    return;
  }
  if(d.edge==='range'&&d.collect.length){
    const list=range?spans():d.collect;
    const active=list.find(r=>range&&r.start<=range.start&&range.end<=r.end)??list.at(-1);
    selection(active,list.filter(r=>r!==active));
  }
  if(!d.active)return;
  // A live preview must not clear Redo, especially when snapping or clamping
  // lands back at the original position. Record only the final edit.
  if(d.edge==='repeat'){
    try{commitLinked(loopClip(tracks,trackIndex,d.clip,d.target))}
    catch(e){refresh();status(e.message)}
    return;
  }
  if(d.members.size>1){
    if(d.result)commitLinked(d.result);else layout();
    return;
  }
  const edited=selected(),before=d.clip;
  current().clips[clipIndex]=before;
  if(d.destination>=0&&d.destination!==trackIndex){
    try{
      commitArrangement(moveBetween(tracks,trackIndex,clipIndex,d.destination,edited.at));
      status('Moved clip to '+current().name);
    }catch(error){refresh();status(error.message)}
    return;
  }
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
  if(!all&&!single()&&picked().size>1){
    try{commitLinked(arrange(tracks,picked(),selected(),'split',position))}catch(error){status(error.message)}
    return;
  }
  let result;
  try{result=razor(tracks,position,trackIndex,clipIndex,all)}
  catch(error){return status(error.message)}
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
  commitSamples(trackIndex,updated,clipIndex);refresh();
  status('Stretched clip to '+time(target));
}
function remove(){
  if(!selected())return;
  if(selected().locked)return status('Unlock this clip before deleting audio.');
  if(range&&range.end-range.start<selected().frames){
    if(current().sourceFX)return status(frozenHint);
    const updated=replaceRange(current(),clipIndex,range,current().channels.map(()=>new Float32Array(0)));
    pause();position=selected().at+range.start;
    commitSamples(trackIndex,updated,clipIndex,range,'splice');
    helpGuide?.completed('remove');
    refresh();return;
  }
  pause();remember();
  tracks[trackIndex]=withClips(current(),current().clips.filter((_,i)=>i!==clipIndex));
  if(!current().clips.length&&single())resetView();
  refresh();
}
for(const [id,count] of [['new-mono',1],['new-stereo',2]]){
  $('#'+id).onclick=()=>{
    $('#edit-menu').open=false;
    if(busy||recording||drag)return;
    pause();
    const name=(count===1?'Mono ':'Stereo ')+(tracks.length+1);
    append([makeTrack(name,Array.from({length:count},()=>new Float32Array()))]);
    status('Added '+name+' · Drop audio here or assign a recording input');
  };
}
$('#delete-track').onclick=()=>run(async()=>{
  $('#edit-menu').open=false;
  const t=current();
  if(!t)return;
  if(t.clips.some(c=>c.locked))throw Error('Unlock the clips on '+t.name+' before removing this track.');
  pause();
  if(!await ask('Remove “'+t.name+'”?','Removes the track, its clips, effects and routing. You can undo this edit.','Remove track'))return;
  remember();resetView();extra.clear();
  tracks.splice(trackIndex,1);clipIndex=0;
  refresh();status('Removed '+t.name);
});

function copyAudio(){
  return copyPassage(current(),clipIndex,range);
}
async function transition(near){
  pause();
  const t=current();
  const next=await transitionView(t,clipIndex,near,dialog,masterRack,buses);
  if(next){remember();t.clips=next;refresh();status('Crossfade applied')}
}
function edit(action){
  if(recording||busy||drag)return;
  const t=current(),clip=selected();
  if(!clip&&!['paste','up','down','targets','pair'].includes(action))return;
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
    case 'preview':auditionCut();break;
    case 'linked':run(linkedDialog);break;
    case 'ripple':run(ripple);break;
    case 'properties':run(editClip);break;
    case 'pair':run(pairTracks);break;
    case 'targets':run(chooseTargets);break;
    case 'up':case 'down':orderTrack(trackIndex,trackIndex+(action==='up'?-1:1));break;
    case 'all-cut':cut(true);break;
    case 'stretch':run(()=>stretchClip());break;
    case 'crossfade':run(()=>transition());break;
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
      const fit=(width()-3)/(monitorEnd()||RATE*10);
      const max=Math.min(1,15000000/Math.max(monitorEnd(),1));
      zoom(max>fit?Math.floor(100*Math.log((width()-3)/count/fit)/Math.log(max/fit)):0,target+count/2);
      break;
    }
    case 'split-cut':{
      const pending=copyAudio();
      const next=liftClip(t,clipIndex,range);
      pause();remember();clipboard=pending;tracks[trackIndex]=next;
      position=target;refresh();status('Split Cut · Kept the gap');break;
    }
    case 'copy':
    case 'cut':
      if(action==='cut'&&clip.locked)throw Error('Unlock this clip before cutting audio.');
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
        if(origin.muted||origin.takes||origin.rack?.length||clip.muted){
          // A sample splice cannot represent two mute states or a separate
          // effects rack. Keep copied takes and their settings addressable.
          if(t.sourceFX)throw Error(frozenHint);
          const lane=liftClip(t,clipIndex,segment,inserted);
          const work=tracks.slice();work[trackIndex]=lane;
          const placed=place(work,[clipboard],trackIndex,clip.at+segment.start);
          position=clip.at+segment.start+inserted;
          commitArrangement(placed);status('Pasted clip into '+t.name);break;
        }
        const edited=pasteSelection(t,clipIndex,segment,clipboard.channels,origin);
        commitSamples(trackIndex,edited,clipIndex,segment,'splice');position=clip.at+segment.start+inserted;
        refresh();status('Pasted audio into '+t.name);
      }else if(t&&!t.sourceFX&&t.channels.length===clipboard.channels.length&&
          !t.clips.some(c=>position<c.at+c.frames&&position+origin.frames>c.at)){
        commitArrangement(place(tracks,[clipboard],trackIndex,position));
        status('Pasted on '+t.name+' at '+time(position));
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
    if(!e.target.closest('#media-menu'))$('#media-menu').open=false;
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
function replace(newTracks,name,newMarkers=[],grid=defaultGrid(),master=[],guide,submixes=[]){
  delete activeTab.hubContext;
  helpDocument={};
  buses=submixes;
  patch=[];
  picture=guide;
  extra.clear();ignoreGroups=false;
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
  for(const el of document.querySelectorAll('body > header,body > nav,body > main,#deck,#picture-panel,#documents-bar'))el.inert=true;
  try{await task()}
  catch(err){status(err.message||String(err))}
  finally{
    busy=false;
    for(const el of document.querySelectorAll('body > header,body > nav,body > main,#deck,#picture-panel,#documents-bar'))el.inert=false;
    $('#deck').inert=$('#picture-panel').inert=$('#documents-bar').inert=!!recording;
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
    replace(content.tracks,files[0].name,content.markers,content.grid,content.master,content.picture,content.buses);
    rememberFiles(files);
    return;
  }
  if(files.some(f=>/\.aup[34]$/i.test(f.name))){
    if(!nativeEngine)throw Error('Open Audacity projects in a build with the C++ engine.');
    if(files.length!==1)throw Error('Open one project at a time');
    if(dirty()){
      if(!await canLeaveSession())return;
    }else if(tracks.length&&!await ask('Import Audacity tracks?', 'This replaces the current session. Track effects are rendered. Markers and compatible clip boundaries carry over.','Import tracks'))return;
    const file=files[0];
    const imported=await readAudacityProject(file);
    if(!imported)return status('Import cancelled');
    replace(imported.tracks,file.name,imported.markers,imported.grid,[],undefined,imported.buses);
    rememberFiles(files);
    revision=++nextRevision;buttons();status(imported.warning||'Imported '+tracks.length+(tracks.length===1?' track':' tracks')+' · Save as a new session');
    return;
  }
  const added=[];
  for(const file of files)added.push(...await readAudio(file));
  rememberFiles(files);
  append(added);
}
async function readAudio(file){
  status('Opening '+file.name+'…');
  try{
    const wav=file.size>=4*1024*1024&&/\.(wav|wave|bwf|rf64|bw64)$/i.test(file.name)
      ?await openWav(file,32,(n,total)=>status('Opening '+file.name+' · '+Math.floor(100*n/total)+'%'),waveformPeaks)
      :null;
    const parts=wav?channelParts(wav):await openAudio(await file.arrayBuffer(),file.name);
    const imported=importedTracks(file.name.replace(/\.[^.]+$/,''),parts);
    const sourceRate=await sourceInfo(file);
    for(const t of imported){t.clips[0].sourceName=file.name;if(sourceRate)t.sourceRate=sourceRate}
    return imported;
  }catch(err){throw Error('Could not open '+file.name+' · '+err.message)}
}
async function previewMedia(files,lane=-1,at=position,preview=true){
  if(!files.length)return;
  if(files.some(f=>/\.(asdp|aup3|aup4)$/i.test(f.name)))return openFiles(files);
  const result=await previewFiles({files,tracks,lane,at,dialog,read:readAudio,preview});
  if(!result)return status('Insertion cancelled');
  pause();rememberFiles(files);
  if(!tracks.length)resetView();
  commitArrangement(result);
  status('Inserted audio at '+time(selected().at));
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
  const channel=channelFocus(),source=isolatedTrack(t,channel);
  if(spans().length>1)throw Error('Use Gain / Silence for multiple ranges or keep the active range first.');
  if(mode==='restore'){
    const result=await editRestoration(source,clip,range,restoration,channel<0&&!$('#audio-tools').hidden);
    if(!result)return;
    if(result.tool==='review')return reviewTrack(result.range);
    if(result.tool)return localAudio(result.tool,result.range);
    const edited=replaceChannel(t,j,result.range,result.channels,channel);
    commitSamples(i,edited,j,result.range);refresh();
    status(result.label+' applied · Undo to restore');
    return;
  }
  const part=range?{...clip,start:clip.start+range.start,frames:range.end-range.start}:clip;
  const {effects,spectrum}=processing(source,part,clip);
  const result=await (mode==='spectrum'?editSpectrum(spectrum):editEffects(effects));
  if(!result)return;
  const edited=replaceChannel(t,j,range,result,channel);
  commitSamples(i,edited,j,range);refresh();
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
  const {parts,size}=projectStream(tracks,markers,projectGrid,masterRack,picture,buses);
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
$('#export-rate').replaceChildren(...rates.map(n=>new Option(n/1000+' kHz',n,false,n===RATE)));
const availableFormats=()=>[...format.options].map(o=>o.value);
const exportWarning=message=>$('#delivery-alert').textContent=message;
function readDelivery(){
  const codec=format.value,scope=codec==='aup3'?'session':$('#render-range').value;
  return validatePreset({format:codec,scope,
    channels:scope==='stems'||codec==='aup3'?2:Number($('#export-channels').value),
    rate:codec==='wav'?Number($('#export-rate').value):RATE,
    depth:codec==='wav'?($('#bits').value==='float'?'float':Number($('#bits').value)):codec==='flac'?Number($('#flac-bits').value):24,
    pattern:$('#export-pattern').value},availableFormats());
}
function resolveOutput(preset){
  return resolveDelivery(preset,{tracks,title,track:current(),clip:selected(),range,buses});
}
function applyDelivery(preset){
  validatePreset(preset,availableFormats());
  format.value=preset.format;
  $('#render-range').value=preset.scope;
  $('#export-rate').value=String(preset.rate);
  $('#export-channels').value=String(preset.channels);
  $('#export-pattern').value=preset.pattern;
  if(preset.format==='flac')$('#flac-bits').value=String(preset.depth);
  if(preset.format==='wav')$('#bits').value=String(preset.depth);
  format.onchange();
}
function reportDelivery(preset,message){
  try{storeSettings({...deliverySettings(),last:preset})}catch{message+=' · Could not save export settings.'}
  status(message);
}
const syncPresets=presetControls(readDelivery,applyDelivery,exportWarning);

format.onchange=()=>{
  $('#sample-rate').hidden=$('#depth').hidden=format.value!=='wav';
  $('#flac-depth').hidden=format.value!=='flac';
  $('#extent').hidden=format.value==='aup3';
  const stems=$('#render-range').querySelector('[value=stems]');
  stems.disabled=format.value!=='wav';
  if(stems.disabled&&$('#render-range').value==='stems')$('#render-range').value='session';
  const choice=$('#render-range').value;
  $('#channel-choice').hidden=choice==='stems'||format.value==='aup3';
  $('#pattern-label').hidden=format.value==='aup3';
  $('#delivery-title').textContent=choice==='edited'?'Save edited audio as':'Export audio';
  try{
    const preset=readDelivery(),{name,frame,until}=resolveOutput(preset);
    $('#summary').textContent=format.value==='aup3'?'Project · '+time(until):time(frame)+' to '+time(until)+'   ·   '+(preset.channels===1?'Mono':'Stereo')+'   ·   '+preset.rate+' Hz';
    $('#delivery-path').textContent=format.value==='aup3'?'':name+'   ·   {project} {track} {scope} {rate}';
    $('#render [value=export]').disabled=false;
  }catch(e){
    $('#delivery-path').textContent='';
    $('#summary').textContent=e.message;
    $('#render [value=export]').disabled=true;
  }
  $('#export-note').textContent=$('#render-range').value==='stems'
    ?'One aligned stereo WAV per track, including muted tracks. Includes each track’s levels, pan, effects, buses and sends. Excludes the master rack. Choose float for full headroom.'
    :format.value==='aup3'?'Keeps markers and compatible cuts. Converts pan to Audacity balance to preserve the mix. Renders track effects and fades, combining overlaps or effect tails as needed. Keep the .asdp for the original edits.':({'track':'Renders the current track with master effects, regardless of mute or solo.',
      edited:'Only the focused track, from its first to last clip. Includes track and master FX, ignores track mute and solo. Mono sources saved in mono bypass panning.',
      time:'Renders the audible mix within the selected time range.'}[$('#render-range').value]??exportNote);
};
$('#render-range').onchange=format.onchange;
for(const id of ['export-rate','export-channels','export-pattern','bits','flac-bits'])$('#'+id).oninput=format.onchange;
async function exportStems(bits,rate,preset,name){
  const until=end();
  const frames=Math.round(until*rate/RATE);
  if((frames*2*(bits==='float'?4:bits/8)+44)*tracks.length>0xffffffff)
    throw Error('This set exceeds 4 GB. Choose a lower sample rate or resolution.');
  let peak=0;
  async function* entries(){
    for(const [i,t] of tracks.entries()){
      status('Rendering stem '+(i+1)+' of '+tracks.length+' · '+t.name);
      const source=[{...t,mute:false,solo:false}];
      const out=preferNative()?nativeWave(source,bits,{rate,until,buses,allowSilence:true}):await render(source,bits,{rate,until,buses,allowSilence:true});
      const name=stemName(i,t.name,'wav');
      if(out.parts)yield {name,size:out.size,parts:out.parts};
      else yield {name,bytes:new Uint8Array(out.bytes)};
      peak=Math.max(peak,out.peak);
      if(out.peak>1&&bits!=='float')throw Error('Clipping on '+t.name+'. Choose 32-bit float or lower the track level. No ZIP was saved.');
    }
  }
  const saved=await saveParts('zip',zipStream(entries()),null,undefined,undefined,name);
  if(!saved)return status('Export cancelled');
  reportDelivery(preset,tracks.length+' WAV stems · Peak '+dbText(20*Math.log10(peak))+'FS');
}
async function mixdown(intent='mix'){
  $('#media-menu').open=false;
  $('#render-range').querySelector('[value=time]').disabled=!range;
  exportWarning('');syncPresets();
  if(intent==='copy'){
    const {preset,warning}=editedCopy(current(),availableFormats());
    applyDelivery(preset);exportWarning(warning);
  }else if(intent==='again'){
    const {last,problem}=deliverySettings();
    if(problem)throw Error(problem);
    if(!last)throw Error('Export audio once to remember your settings.');
    applyDelivery(last);
  }else{
    $('#render-range').value=range?'time':'session';
    format.onchange();
  }
  if(await dialog('#render')!=='export')return;
  pause();status('Rendering audio…');
  const ext=format.value;
  if(ext==='aup3'){
    const warning=projectWarning(tracks,masterRack);
    if(warning&&!await ask('Export editable tracks?',warning,'Export tracks'))return;
    const {request,sources}=await renderProject(tracks,markers,projectGrid,buses);
    const {files}=await job(request,sources);
    return status(await write(files[0],ext)?'Exported Audacity project':'Export cancelled');
  }
  const preset=readDelivery(),{rate,channels:count}=preset;
  const bits=ext==='wav'?preset.depth:'float';
  const {sources,frame,until,name}=resolveOutput(preset);
  if(preset.scope==='stems')return exportStems(bits,rate,preset,name);
  const limits={frame,until,allowSilence:preset.scope!=='session'};
  if(ext==='wav'&&count===2&&preferNative()){
    const wave=nativeWave(sources,bits,{master:masterRack,buses,rate,...limits});
    async function* checked(){
      yield* wave.parts;
      if(wave.peak>1&&bits!=='float'&&!await ask('The mix will clip',
        'Peak '+dbText(20*Math.log10(wave.peak))+'FS. Lower the mix or choose 32-bit float to preserve peaks.','Export anyway'))
        throw Error('Export cancelled');
    }
    const exported=await saveParts('wav',checked(),wave.size,(n,total)=>status('Rendering WAV · '+Math.floor(n/total*100)+'%'),undefined,name);
    if(!exported)return status('Export cancelled');
    return reportDelivery(preset,'Exported WAV · Peak '+dbText(20*Math.log10(wave.peak))+'FS');
  }
  let {bytes,peak}=await render(sources,bits,{master:masterRack,buses,rate,count,...limits});
  if(peak>1 && !(ext==='wav'&&bits==='float') && !await ask('The mix will clip','The peak is '+dbText(20*Math.log10(peak))+' above full scale. Lower the track levels to avoid distortion.','Export anyway'))
    return status('Export cancelled');
  if(ext!=='wav'){
    const request={op:'convert',format:ext.toUpperCase()};
    if(ext==='flac')request.bitDepth=Number($('#flac-bits').value);
    bytes=(await job(request,[bytes])).files[0];
  }
  if(!await saveParts(ext,[new Uint8Array(bytes)],bytes.byteLength,undefined,undefined,name))return status('Export cancelled');
  reportDelivery(preset,(window.__TAURI__?'Exported '+ext.toUpperCase():'WAV download requested')+'  ·  Peak '+dbText(20*Math.log10(peak))+'FS');
}

function addTake({channels,at,writeFailed,unaligned,estimated,interrupted,outputInterrupted},assignments=[]){
  // A take is always on a fresh track. Keep its full audio if recording
  // or input latency carried it past the last frame the session can save.
  const start=Math.min(at,86400*RATE-channels[0].length);
  position=Math.min(position,start);
  if(assignments.length){
    const batch=installChannels(tracks,assignments,channels,start);
    resetView();remember();tracks=batch.tracks;
    trackIndex=batch.targets[0];clipIndex=tracks[trackIndex].clips.length-1;
    refresh();
    status('Recorded '+batch.targets.length+' lanes together');
  }else append([makeTrack('Recording '+(tracks.length+1),channels,start)]);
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
async function editTakes(){
  pause();
  const result=await chooseTakes({tracks,lane:trackIndex,index:clipIndex,dialog,play,pause});
  if(!result)return;
  remember();
  if(result.copy){
    tracks.push(result.copy);
    resetView();
    trackIndex=tracks.length-1;clipIndex=0;
    status('Copied take to a muted track');
  }else{
    tracks[trackIndex]=result.updated;
    status('Takes applied · Undo to restore');
  }
  refresh();
}
$('#choose-takes').onclick=()=>run(editTakes);
$('#punch-record').onclick=()=>run(async()=>{
  pause();
  const plan=await punchSetup(current(),clipIndex,range,options,dialog);
  if(plan==='open')return editTakes();
  if(plan)await nativeRecord(plan);
});

function finishPunch(plan,take){
  const updated=attachTake(current(),plan,take);
  if(!updated){
    const lane=makeTrack('Incomplete punch · Recovered audio',take.channels,
      Math.min(take.at,RATE*86400-take.channels[0].length));
    lane.mute=true;
    remember();tracks.push(lane);resetView();
    refresh();
    status((take.writeFailed?'Write failed':take.outputInterrupted?'Output interrupted':'Incomplete punch')+
      ' · Original intact · Recovered audio on a muted track');
    return false;
  }
  remember();tracks[trackIndex]=updated;
  position=plan.from+plan.frames;
  refresh();
  status('Takes saved in this session · Original still active');
  return true;
}
async function recoverNativeTake(info,start,assignments=[],punch=null){
  let openTakes=false;
  let action='retry';
  while(true){
    try{
      if(action==='retry'){
        const take=await readTake(info,start,waveformPeaks,(n,total)=>
          status('Opening take · '+Math.floor(n/total*100)+'%'));
        position=start;
        if(punch)openTakes=finishPunch(punch,take);
        else addTake(take,assignments);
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
  return openTakes;
}
async function nativeRecord(punch=null){
  pause();
  if(!punch)selection(null);
  const start=punch?punch.start:position;
  const assignments=punch?[{first:punch.first,width:punch.width}]:patch.map(x=>({...x}));
  if(!validPatch(assignments,tracks))throw Error('Check Recording inputs before starting');
  const captureSources=inputs(assignments);
  const click=clickPlan(clickPrefs,projectGrid,true);
  const backing=punch?punchGuide(tracks,trackIndex,punch):options.overdub?tracks:[];
  const until=punch?start+punch.limit:end();
  const stream=await nativePlay(backing,start,until,{...options,...phones,captureSources,click,
    ...(punch?{captureLimit:punch.limit,punch:{from:punch.from,frames:punch.frames,passes:punch.passes}}:{})},true,()=>false,()=>finish(),masterRack,buses);
  const updateMeters=captureMeters($('#input-meters'),assignments,tracks);
  deviceLabel(stream.rates);
  const rec=recording={state:'recording',waiting:true,native:true,output:stream,
    get frame(){return punch?punchPosition(punch,stream.elapsed).at:start+stream.elapsed},
    get outputInterrupted(){return !!stream.outputInterrupted},
    async stop(){
      if(rec.state!=='recording')return;
      rec.state='stopping';
      rec.waiting=false;
      buttons();
      status('Opening take…');
      let openTakes=false;
      try{
        const info=await stream.stop();
        if(!info&&stream.remaining)return status('Count-in cancelled');
        if(!info)throw Error('No input recorded. Check your audio device.');
        openTakes=await recoverNativeTake(info,start,assignments,punch);
      }catch(e){status(e.message||String(e))}
      finally{$('#input-meters').hidden=true;recording=null;deviceLabel();buttons();transport()}
      if(openTakes)await run(editTakes);
    }
  };
  buttons();
  let peak=0;
  function elapsed(){
    if(rec.state!=='recording')return;
    if(stream.complete){finish();return}
    if(stream.remaining){
      status('Count-in · '+Math.ceil(stream.remaining/RATE)+' s · Stop to cancel');
      requestAnimationFrame(elapsed);
      return;
    }
    if(rec.waiting){
      if(!stream.elapsed){
        status('Waiting for audio input… · Stop to cancel');
        requestAnimationFrame(elapsed);
        return;
      }
      rec.waiting=false;
      buttons();
    }
    updateMeters(stream.inputMeters);
    peak=Math.max(peak*.95,stream.inputPeak);
    const frame=rec.frame,unit=Math.max(0,1+Math.log10(peak)/2.8);
    clock($('#clock'),frame,[unit,unit],true);
    $('#line').style.left=left()+Math.min(frame,end())*scale+'px';
    $('#selection').textContent=time(frame);
    if(tracks.length&&frame<end()&&frame*scale>view.scrollLeft+width())view.scrollLeft=frame*scale-20;
    status(rec.outputInterrupted?'Output interrupted · Still recording input · Stop to finish':
      (punch?punchPosition(punch,stream.elapsed).label:'Recording')+' · Input '+(peak>0?dbText(20*Math.log10(peak))+'FS':'−∞ dBFS')+' · Stop to finish');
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
function openInputPatch(){
  return run(async()=>{
    pause();
    const next=await inputPatch(patch,tracks,options,dialog);
    if(!next)return;
    patch=next;refresh();
    status(patch.length?patch.length+' lanes armed · '+inputs(patch).length+' inputs':'Standard recording');
  });
}
$('#metronome').onclick=()=>run(async()=>{
  pause();
  clickPrefs=await editClick(clickPrefs,projectGrid,dialog);
  buttons();
});
$('#record-setup').onclick=openInputPatch;
$('#rec').oncontextmenu=e=>{e.preventDefault();openInputPatch()};
async function record(){
  if(patch.length&&!preferNative())throw Error('Use native audio or reset Recording inputs to standard.');
  if(preferNative()){
    try{return await nativeRecord()}
    catch(e){throw Error(String(e)+' · Check Audio Settings or choose Compatibility.')}
  }
  if(!navigator.mediaDevices?.getUserMedia||!window.MediaRecorder)
    throw Error('Microphone capture is unavailable here. You can still import audio.');
  pause();
  const click=clickPlan(clickPrefs,projectGrid,true);
  const ctx=click?await audio():null;
  const stream=await navigator.mediaDevices.getUserMedia({audio:{autoGainControl:false,noiseSuppression:false,echoCancellation:false}});
  const start=position;
  let stopClick;
  const begin=()=>{
    const origin=performance.now();
    const take=recording=captureInput(stream,(blob,interrupted)=>{
      stopClick?.();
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
  };
  if(!ctx)return begin();
  const output=ctx.createGain(),from=ctx.currentTime+.025;
  output.gain.value=phones.dim ? .1 : 1;
  output.connect(ctx.destination);
  const cancel=scheduleClick(ctx,output,click,start,Infinity,from);
  stopClick=()=>{cancel();output.disconnect()};
  const count=countFrames(click);
  const waiting=recording={state:'recording',frame:start,waiting:true,stop(){
    stopClick();
    stream.getTracks().forEach(t=>t.stop());
    recording=null;buttons();transport();status('Count-in cancelled');
  }};
  buttons();
  function waitForCount(){
    if(recording!==waiting)return;
    const seconds=from+count/RATE-ctx.currentTime;
    if(seconds>0&&count){
      status('Count-in · '+Math.ceil(seconds)+' s · Stop to cancel');
      setTimeout(waitForCount,Math.min(100,Math.max(1,seconds*1000)));
    }else{
      try{begin()}catch(err){waiting.stop();status(err.message||String(err))}
    }
  }
  waitForCount();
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
$('#stop').onclick=()=>{if(recording)return finish();if(previewReturn!==null)return pause();pause();seek(range?selected().at+range.start:0);if(!range)view.scrollLeft=0};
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
  refresh();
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
const nativePick=window.__TAURI__?.core.invoke;
$('#browse').onclick=$('#add').onclick=()=>nativePick?run(async()=>openFiles(await chooseFiles(nativePick))):$('#files').click();
$('#files').onchange=e=>{const files=Array.from(e.target.files);e.target.value='';run(()=>openFiles(files))};
$('#preview-files').onchange=e=>{const files=Array.from(e.target.files);e.target.value='';run(()=>previewMedia(files))};
$('#preview-media').onclick=()=>{
  $('#media-menu').open=false;
  if(nativePick)run(async()=>previewMedia(await chooseFiles(nativePick,true)));
  else $('#preview-files').click();
};
$('#recent').onclick=$('#browse-recent').onclick=()=>{
  $('#media-menu').open=false;
  run(async()=>{
    const choice=await showRecent(nativePick,dialog);
    if(choice)await (choice.inTab?openTabs:openFiles)([choice.file]);
  });
};
function landingFile(e){
  const target=e.target.closest('.row'),lane=target?Array.from(rows.children).indexOf(target):-1;
  const x=e.clientX-view.getBoundingClientRect().left+view.scrollLeft-left();
  const at=tracks.length&&e.target.closest('#world')?Math.max(0,snap(x/scale,e)):0;
  return {target,lane,at};
}
function clearDrop(){
  view.classList.remove('drag');$('#drop-ghost')?.remove();
}
document.ondragover=e=>{
  if(!e.dataTransfer.types.includes('Files'))return;
  e.preventDefault();view.classList.add('drag');
  if(!tracks.length)return;
  const {target,lane,at}=landingFile(e);
  const ghost=$('#drop-ghost')??document.createElement('div');ghost.id='drop-ghost';
  ghost.textContent=(tracks[lane]?.name??'New track')+' · '+time(at);
  ghost.style.left=(left()+at*scale)+'px';
  ghost.style.top=(target?target.getBoundingClientRect().top-world.getBoundingClientRect().top+4:Math.max(35,e.clientY-world.getBoundingClientRect().top))+'px';
  if(!ghost.isConnected)world.append(ghost);
};
document.ondragleave=e=>{if(!e.relatedTarget)clearDrop()};
document.ondragend=clearDrop;
document.ondrop=e=>{
  e.preventDefault();clearDrop();
  const files=Array.from(e.dataTransfer.files);
  const {lane,at}=landingFile(e);
  if(files.length)run(()=>previewMedia(files,lane,at,false));
};
function mark(title,t0,t1,index=-1,kind=0,mode=0){
  if(!tracks.length||!title.trim()||!Number.isFinite(t0)||!Number.isFinite(t1)||t1<t0||t0<0||t1>86400)
    throw Error('Choose a name and valid marker times.');
  const previous=markers[index];
  const marker={title:title.trim(),t0,t1,...(kind?{kind}:{}),...(mode===1?{pinned:true}:{})};
  const preserve=mode===2&&previous?.anchor&&previous.t0===t0&&previous.t1===t1;
  const attachment=mode===2&&!preserve?attachCue(marker,selected()):null;
  if(preserve)marker.anchor=previous.anchor;
  pause();remember();
  if(attachment)current().clips[clipIndex]=attachment.clip;
  markers=[...markers.filter((_,i)=>i!==index),attachment?.marker??marker].sort((a,b)=>a.t0-b.t0);
  if(attachment)refresh();else {buttons();paint()}
}
$('#marks').onclick=()=>run(async()=>{
  pause();
  const start=$('#marker-start'),stop=$('#marker-end'),name=$('#marker-title'),list=$('#marker-list');
  const query=$('#cue-search'),filter=$('#cue-filter'),kind=$('#cue-kind'),mode=$('#cue-mode');
  query.value='';
  filter.replaceChildren(new Option('All types',-1),...cueKinds.map((name,i)=>new Option(name,i)));
  kind.replaceChildren(...cueKinds.map((name,i)=>new Option(name,i)));
  let index=-1;
  function edit(i){
    index=i;const m=markers[i];kind.value=m?.kind??0;mode.value=m?.anchor?2:m?.pinned?1:0;
    const clip=selected();
    name.value=m?.title??'Marker '+(markers.length+1);
    start.value=m?.t0??(range?clip.at+range.start:position)/RATE;
    stop.value=m?.t1??(range?clip.at+range.end:position)/RATE;
    $('#marker-save').textContent=m?'Save marker':'Add marker';
  }
  const pageSize=120;
  let matches=[],first=0;
  function page(at){
    first=Math.max(0,at);
    const end=Math.min(first+pageSize,matches.length);
    $('#cue-pages').hidden=matches.length<=pageSize;
    $('#cue-previous').disabled=!first;
    $('#cue-next').disabled=end>=matches.length;
    $('#cue-page').textContent=(first+1)+' to '+end+' of '+matches.length;
    list.replaceChildren();
    for(const i of matches.slice(first,end))appendRow(markers[i],i);
    list.scrollTop=0;
  }
  function display(){
    matches=[];
    const type=Number(filter.value),q=query.value.trim().toLocaleLowerCase();
    markers.forEach((m,i)=>{
      if(type!==-1&&type!==(m.kind??0))return;
      if(!q||m.title.toLocaleLowerCase().includes(q))matches.push(i);
    });
    page(0);
  }
  function appendRow(m,i){
    const row=document.createElement('div');
    for(const [label,action] of [[time(Math.round(m.t0*RATE))+' · '+cueLabel(m),()=>{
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
  }
  $('#cue-previous').onclick=()=>page(first-pageSize);
  $('#cue-next').onclick=()=>page(first+pageSize);
  query.oninput=filter.onchange=display;
  query.onkeydown=e=>{if(e.key==='Enter'){e.preventDefault();list.querySelector('button')?.click()}};
  display();edit(-1);
  if(await dialog('#marker-dialog')==='save')mark(name.value,start.valueAsNumber,stop.valueAsNumber,index,Number(kind.value),Number(mode.value));
});
$('#save').onclick=()=>run(save);
$('#export').onclick=()=>run(mixdown);
$('#sync-waveforms').onclick=()=>run(async()=>{
  $('#edit-menu').open=false;pause();
  const plan=await syncView(tracks,selected(),dialog,pause,play,ignoreGroups);
  if(plan){commitArrangement(plan);seek(selected().at);status('Aligned clip · Original audio unchanged')}
});
$('#duck-edit').onclick=()=>run(async()=>{
  $('#edit-menu').open=false;pause();
  const next=await duckingView(tracks,trackIndex,dialog,play,pause);
  if(!next)return;
  remember();tracks=next;refresh();status('Updated music ducking');
});
$('#speech-edit').onclick=()=>run(async()=>{
  $('#edit-menu').open=false;pause();
  const result=await reviewSpeech({tracks,markers,dialog,play,pause,
    imported(items){
      pause();remember();markers=[...markers,...items].sort((a,b)=>a.t0-b.t0);
      buttons();paint();return markers;
    },
    jump(item){
      selection(null);seek(item.t0*RATE);
      const part=selected(),a=Math.round(item.t0*RATE),b=Math.round(item.t1*RATE);
      if(part&&a>=part.at&&b<=part.at+part.frames)selection({start:a-part.at,end:b-part.at});
      view.scrollLeft=Math.max(0,position*scale-width()/3);
    }});
  commitRanges(result);
});
$('#paste-special').onclick=()=>run(async()=>{
  $('#edit-menu').open=false;pause();
  const offset=range?.start??position-selected().at;
  if(offset<0||offset>selected().frames)throw Error('Place the cursor in a clip before pasting.');
  const edit=await pasteView({track:current(),index:clipIndex,offset,source:clipboard,dialog});
  if(!edit)return;
  const {next}=edit;
  commitSamples(trackIndex,next,clipIndex,edit.range,edit.mode);
  position=selected().at+offset+clipboard.clips[0].frames;refresh();
  status('Pasted into '+next.name);
});
$('#statistics').onclick=()=>run(async()=>{
  $('#edit-menu').open=false;pause();
  const sample=await statisticsView({track:current(),clip:selected(),range,master:masterRack,buses,dialog});
  if(sample!=null){seek(sample);zoom(Math.max(55,Number($('#zoom').value)),sample)}
});
$('#match-files').onclick=()=>run(async()=>{
  $('#media-menu').open=false;pause();
  await matchView(dialog);
});
$('#render-queue').onclick=()=>run(async()=>{
  $('#media-menu').open=false;pause();
  await queueView({tracks,markers,title,native:preferNative(),clip:selected(),range,master:masterRack,buses,formats:availableFormats(),dialog,status});
});
$('#edited-copy').onclick=()=>run(()=>mixdown('copy'));
$('#export-again').onclick=()=>run(()=>mixdown('again'));
$('#spectrum').onclick=()=>run(()=>editAudio('spectrum'));
$('#fit-bed').onclick=()=>run(async()=>{
  pause();
  const plan=await fitView(tracks,current(),selected(),projectGrid,dialog,play,pause);
  if(!plan)return;
  const seam={t0:plan.at/RATE,t1:plan.at/RATE,title:'Seam'};
  commitRanges({...plan,markers:markers.concat(seam).sort((a,b)=>a.t0-b.t0)});
  status('Fit to duration · Seam marked · Undo restores all stems');
});
async function reviewTrack(part){
  pause();
  const track=current(),rev=revision;
  if(!track||track.sourceFX)throw Error(frozenHint);
  const result=await reviewSounds(track,selected(),part,dialog);
  if(!result)return;
  if(track!==current()||rev!==revision)throw Error('The track changed. Run another scan.');
  if(result.markers){
    remember();markers=markers.concat(result.markers).sort((a,b)=>a.t0-b.t0);
  }else commitSamples(trackIndex,result.track,-1);
  refresh();status(result.markers?'Added '+result.markers.length+' markers · Audio unchanged':'Repaired selected sounds · Undo to restore');
}
$('#repair-sounds').onclick=()=>run(()=>reviewTrack(range));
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
  const captured=tracks;
  await services({openAudio,append,approve:ask,currentTarget:()=>tracks===captured&&!recording});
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
const commandEvent=commandPanel();
document.onkeydown=e=>{
  if(e.defaultPrevented||e.isComposing||e.getModifierState?.('AltGraph'))return;
  if(previewReturn!==null&&e.key==='Escape'){e.preventDefault();pause();return}
  if(drag&&e.key==='Escape'){e.preventDefault();finishDrag(false);return}
  if(!clipTools.hidden){
    if(e.key==='Escape')clipTools.hidden=true;
    return;
  }
  if(drag||busy||$('dialog[open]')||textFocus(e.target))return;
  if(!recording&&(tracks.length||movie.extent())&&enabled(shuttleButton)&&!e.altKey&&!e.shiftKey&&!e.metaKey&&!e.ctrlKey&&!e.isComposing&&/^[jkl]$/i.test(e.key)){
    e.preventDefault();if(!e.repeat)shuttleKey(e.key.toLowerCase());return;
  }
  if(!recording&&commandEvent(e))return;
  if(!recording&&single()&&e.key==='Tab'&&heldRanges.length){e.preventDefault();nextRange(e.shiftKey);return}
  const key=e.key.toLowerCase();
  if(!recording&&tracks.length&&e.altKey&&!e.ctrlKey&&!e.metaKey&&!e.shiftKey&&key.startsWith('arrow')){
    e.preventDefault();
    const changeTrack=key==='arrowup'||key==='arrowdown';
    const dir=key==='arrowup'||key==='arrowleft'?-1:1;
    const i=changeTrack?clamp(trackIndex+dir,0,tracks.length-1):trackIndex;
    const clips=tracks[i].clips;
    if(!changeTrack&&!clips.length){status('No clips on this track');return}
    const ordered=clips.slice().sort((a,b)=>a.at-b.at);
    const c=changeTrack?ordered.find(c=>c.at<=position&&position<c.at+c.frames)??ordered[0]:
      ordered[clamp(ordered.indexOf(selected())+dir,0,ordered.length-1)];
    pause();choose(i,clips.indexOf(c));layout();
    if(!changeTrack){seek(c.at);view.scrollLeft=Math.max(0,c.at*scale-width()/5)}
    if(!single())view.scrollTop=Math.max(0,rows.children[i].offsetTop-36);
    return;
  }
  // Custom bindings get first refusal. Never fall through from a
  // modified keystroke to a destructive unmodified shortcut.
  if(e.altKey||e.ctrlKey&&e.metaKey)return;
  if(e.shiftKey){
    if(e.ctrlKey||e.metaKey){if(key!=='z')return}
    else if(key!=='s'&&key!=='+')return;
  }
  if(key==='escape'&&$('#edit-menu').open){$('#edit-menu').open=false;return}
  if((e.metaKey||e.ctrlKey)&&!e.altKey&&!e.shiftKey){
    const operation={x:'cut',c:'copy',v:'paste',d:'duplicate',a:'all',e:'zoom'}[key];
    if(operation){
      e.preventDefault();if(!e.repeat)doEdit(operation);return;
    }
  }
  if(!e.metaKey&&!e.ctrlKey&&!e.altKey){
    if(key==='enter'&&selected()&&!recording&&!e.target.closest('button,summary,a')){e.preventDefault();doEdit('properties');return}
    if((key==='r'||(key==='escape'&&enabled($('#razor'))))&&!e.repeat){doEdit('razor');return}
    if(key==='s'&&e.shiftKey){e.preventDefault();if(!e.repeat)doEdit('all-cut');return}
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
  helpGuide=addAudioGuide(window.__TAURI__.core.invoke);
  reportContext();
  const win=window.__TAURI__.window.getCurrentWindow();
  win.onCloseRequested(async e=>{
    finishTrackName();
    if(!unsavedTabs()&&!busy&&!recording&&!drag)return;
    e.preventDefault();
    if($('#updates-dialog').open)$('#updates-dialog').close();
    if(busy||$('dialog[open]'))return;
    if(recording){status('Stop recording before closing the session');return}
    await run(async()=>{if(await confirmTabs())await win.destroy()});
  });
}else{
  window.onbeforeunload=e=>{
    finishTrackName();
    // The recorder is already stopped while its last blob decodes or waits
    // for recovery. There may be no dirty timeline yet.
    if(unsavedTabs()||recording||busy){e.preventDefault();e.returnValue=true}
  };
}
refresh();

function state(){
  const recordingState=!recording?'idle':recording.waiting?'waiting':recording.state==='recording'?'recording':'stopping';
  const active=recording||playback;
  return {title,markers,rate:RATE,seconds:end()/RATE,position:(recording?.frame??position)/RATE,playing:!!playback,
    recording:recordingState==='recording',recordingState,outputInterrupted:!!recording?.outputInterrupted,
    audio:active?.native?'native':active?'web':'idle',grid:projectGrid,masterRack,buses,
    tracks:tracks.map(trackState)};
}

// Use a fresh opaque identity for each document, including a reused empty tab.
// The local MCP caller cannot choose another tab or receive its file path.
async function hubRequest(name,args){
  const tab=activeTab;
  const context=tab.hubContext??=('audio:'+crypto.getRandomValues(new Uint32Array(4)).join('-'));
  const unchanged=()=>activeTab===tab&&tab.hubContext===context;
  const importing=name==='hub_import_result';
  const version=revision;
  try{
    const result=await window.__TAURI__.core.invoke('hub_agent_request',{context,name,arguments:args});
    if(!unchanged())throw Error('The audio document changed. Return to the original tab.');
    if(!importing)return result;
    const parts=await openAudio(result,'Neural Hub.wav');
    const added=importedTracks('Neural Hub',parts);
    if(!added.length||!unchanged()||version!==revision||busy||recording||drag||$('dialog[open]'))
      throw Error('The edit changed. No tracks were added.');
    pause();
    append(added);
    return {status:'imported',id:args.jobId,addedTracks:added.length};
  }catch(error){throw Error(error?.message||String(error))}
}

async function operate(name,args){
  if(name==='studio_state')return state();
  if(busy||drag||recording||$('dialog[open]')||document.activeElement.matches('input'))
    throw Error('Finish the current edit or recording first');
  if(name.startsWith('hub_'))return hubRequest(name,args);
  const index=args.track-1;
  const track=tracks[index];
  if(args.track&&!track)throw Error('Track does not exist');
  switch(name){
    case 'studio_mix_peak':{
      if(!tracks.length)throw Error('Open audio first');
      busy=true;
      const panes=document.querySelectorAll('body > header,body > nav,body > main,#deck,#picture-panel,#documents-bar');
      for(const el of panes)el.inert=true;
      try{
        const wave=nativeWave(tracks,'float',{master:masterRack,buses,rate:args.rate??RATE});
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
    case 'studio_split':
    case 'studio_split_all':{
      // The assistant names its target explicitly. A manual multi-selection
      // must neither expand the cut nor swallow errors from a locked clip.
      const all=name==='studio_split_all';
      const frame=Math.round(args.seconds*RATE);
      const result=razor(tracks,frame,all?trackIndex:index,all?clipIndex:args.clip-1,all);
      if(!result.count)throw Error('Choose a time inside a clip.');
      pause();remember();
      if(!all){
        extra.clear();
        trackIndex=index;
      }
      position=frame;tracks=result.tracks;clipIndex=result.selected;refresh();break;
    }
    case 'studio_slip':
    case 'studio_crossfade':{
      const j=args.clip-1,c=track.clips[j];
      if(!c)throw Error('Clip does not exist');
      const start=Math.round((args.seconds??0)*RATE);
      const clips=name==='studio_slip'
        ?track.clips.map((e,k)=>k===j?slipTo(c,start,track.channels[0].length):e)
        :crossfade(track.clips,j);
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
    case 'studio_rename':
      remember();track.name=args.name.trim();refresh();break;
    case 'studio_delete':{
      const j=args.clip-1,c=track.clips[j];
      if(!c)throw Error('Clip does not exist');
      if(c.locked)throw Error('The clip is locked in time.');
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
      if(c.locked&&name!=='studio_duplicate')throw Error('The clip is locked in time.');
      const l=Math.round((args.left??0)*RATE),r=Math.round((args.right??0)*RATE);
      const next=name==='studio_duplicate'?duplicateClip(c,Math.round(args.seconds*RATE)):name==='studio_trim'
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
      const controls=document.querySelectorAll('body > header,body > nav,body > main,#deck,#picture-panel,#documents-bar');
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
        commitSamples(index,edited,j);trackIndex=index;clipIndex=j;refresh();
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
