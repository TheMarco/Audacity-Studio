import {job,clipAudio,replaceClip} from './engine.js';
import {RATE} from './session.js';
import {audio} from './audio.js';
import {time} from './graphics.js';

const kinds={clip:'Clipped peak',click:'Click',mouth:'Mouth click',ess:'Sibilance',pop:'Plosive',breath:'Breath',match:'Similar noise'};
const shift=(e,n)=>({...e,first:e.first+n,end:e.end+n});
const speaker=(row,track)=>track.channels.length===1?'Mono':row.channel===0?'Left':'Right';
const title=(row,track)=>kinds[row.kind]+' · '+speaker(row,track);
const samples=(track,clip,a,b)=>track.channels.map(ch=>ch.subarray(clip.start+a,clip.start+b));

export async function reviewBlock(channels,settings,example,run=job){
  const n=channels[0].length;
  if(n>64000000)throw Error('Choose a smaller range to review.');
  const data=new Float32Array(channels.length*n+(example?.length??0));
  channels.forEach((ch,i)=>data.set(ch,i*n));
  if(example)data.set(example,channels.length*n);
  const {state,files}=await run({op:'review',rate:RATE,channels:channels.length,frames:n,
    exampleFrames:example?.length??0,...settings},[data.buffer]);
  if(state.error)throw Error(state.error);
  if(['scan','fit'].includes(settings.action))return state;
  if(files[0]?.byteLength!==n*channels.length*4)throw Error('The review returned incomplete audio.');
  return {...state,channels:channels.map((_,i)=>new Float32Array(files[0],4*i*n,n))};
}

export async function scanSounds(track,clip,example,sensitivity,progress,run){
  let query=null,truncated=false,done=0;
  if(example){
    const n=example.end-example.start;
    if(n<.02*RATE||n>3*RATE)throw Error('Select 20 ms to 3 seconds of the unwanted sound within one clip.');
    let peak=-1;
    for(const ch of samples(track,clip,example.start,example.end)){
      let abs=0;
      for(const v of ch)abs=Math.max(abs,Math.abs(v));
      if(abs>peak){query=ch;peak=abs}
    }
  }
  const list=[],total=track.clips.reduce((sum,c)=>sum+c.frames,0);
  for(const [index,c] of track.clips.entries()){
    const size=30*RATE,pad=Math.max(2*RATE,query?.length??0);
    for(let start=0;start<c.frames;start+=size){
      const first=Math.max(0,start-pad),end=Math.min(c.frames,start+size);
      const channels=samples(track,c,first,Math.min(c.frames,end+pad));
      const data=await reviewBlock(channels,{action:'scan',sensitivity},query,run);
      progress((done+=end-start)/total);
      truncated||=data.truncated;
      for(const item of data.events){
        const e=shift(item,first);
        if(e.first<start||e.first>=end)continue;
        if(example&&clip===c&&e.end>example.start&&e.first<example.end)continue;
        list.push({...e,index,at:c.at+e.first});
        if(list.length>=5000){truncated=true;break}
      }
      if(list.length>=5000)break;
    }
    if(list.length>=5000)break;
  }
  list.sort((a,b)=>(query&&b.confidence-a.confidence)||a.at-b.at);
  return {list,truncated};
}

function preserved(ignored,index,start,end){
  const result=[];
  for(const e of ignored){
    if(index!==e.index||e.first>=end||e.end<=start)continue;
    result.push({channel:e.channel,first:Math.max(0,e.first-start),end:Math.min(end,e.end)-start});
  }
  return result;
}

// Most clips refer to non-overlapping ranges of one long recording. Copy
// each affected source channel once. A loop cell can share its samples with
// another clip, so give just those edits private audio before writing.
export async function repairSounds(track,rows,strength,progress,run,ignored=[]){
  if(track.sourceFX)throw Error('Render or remove Source FX before repairing.');
  const selected=new Map(),shared=new Set();
  for(const row of rows){
    if(!selected.has(row.index))selected.set(row.index,[]);
    selected.get(row.index).push(row);
  }
  const sorted=track.clips.slice().sort((a,b)=>a.start-b.start);
  let through=0;
  for(const [i,c] of sorted.entries()){
    const end=c.start+c.frames;
    if(through>c.start||sorted[i+1]?.start<end)shared.add(c);
    through=Math.max(through,end);
  }
  const channels=track.channels.slice(),isolated=new Map();
  let done=0,changed=0;
  for(const [index,events] of selected){
    const clip=track.clips[index];
    const groups=[];
    for(const row of events.sort((a,b)=>a.first-b.first||a.end-b.end||a.kind.localeCompare(b.kind))){
      let last=groups.at(-1);
      if(!last||row.first>last.end+RATE/4){
        last={first:row.first,end:row.end,edits:[]};
        groups.push(last);
      }
      last.edits.push(row);
      last.end=Math.max(row.end,last.end);
    }
    for(const group of groups){
      const start=Math.max(0,group.first-RATE/40),end=Math.min(clip.frames,group.end+RATE/40);
      const edits=group.edits.map(row=>shift(row,-start));
      const preserve=preserved(ignored,index,start,end);
      const data=await reviewBlock(samples(track,clip,start,end),{action:'repair',strength,edits,preserve},null,run);
      progress((done+=edits.length)/rows.length);
      if(!data.changed)continue;
      changed+=data.changed;
      if(shared.has(clip)&&!isolated.has(index))isolated.set(index,clipAudio(track,clip).map(ch=>ch.slice()));
      for(const ch of new Set(edits.map(e=>e.channel))){
        const edited=data.channels[ch];
        if(!edited.every(Number.isFinite))throw Error('The repair returned invalid audio. Original kept.');
        if(shared.has(clip))isolated.get(index)[ch].set(edited,start);
        else{
          if(channels[ch]===track.channels[ch])channels[ch]=channels[ch].slice();
          channels[ch].set(edited,clip.start+start);
        }
      }
    }
  }
  if(!changed)throw Error('No samples changed. Check the selection, ignored sounds and strength.');
  let next={...track,channels};
  for(const [index,source] of isolated)next=replaceClip(next,index,source);
  return next;
}

export async function reviewSounds(track,clip,range,dialog){
  const $=s=>document.getElementById('rep-'+s);
  const panel=$('dialog'),note=$('notice'),table=$('list'),filter=$('filter');
  let rows=[],focus=null,player,token=0,result,busy=false,shown=0;
  const owner=Symbol();panel.reviewOwner=owner;
  const picked=new Set(),ignored=new Set(),visible=()=>rows.filter(e=>!filter.value||filter.value===e.kind);
  function stop(){token++;player?.stop();player=null}
  function update(){
    $('count').textContent=visible().length+' shown · '+picked.size+' selected in all categories';
    $('mark').disabled=busy||!picked.size;
    $('apply').disabled=busy||!picked.size||!$('strength').valueAsNumber;
    $('similar').disabled=busy||!range;
    for(const id of ['strength','sensitivity','filter','scan','select','clear'])$(id).disabled=busy;
    for(const id of ['prev','next','original','repaired','removed'])$(id).disabled=busy||!focus;
    table.inert=busy;
  }
  function choose(r){
    stop();focus=r;
    for(const el of table.children)el.classList.toggle('active',el.row===r);
    update();
  }
  function page(){
    const v=visible(),end=Math.min(shown+100,v.length);
    for(;shown<end;shown++){
      const e=v[shown],row=document.createElement('div'),check=document.createElement('input');
      const button=document.createElement('button'),small=document.createElement('small'),ignore=document.createElement('button');
      row.row=e;
      row.classList.toggle('active',focus===e);
      row.classList.toggle('ignored',ignored.has(e));
      check.type='checkbox';check.checked=picked.has(e);check.disabled=ignored.has(e);
      check.ariaLabel='Select '+title(e,track);
      check.onchange=()=>{if(check.checked)picked.add(e);else picked.delete(e);choose(e)};
      button.textContent=title(e,track);
      small.textContent=time(e.at)+' · '+((e.end-e.first)*1000/RATE).toFixed(2)+' ms · '+Math.round(100*e.confidence)+'% confidence';
      button.append(small);button.onclick=()=>choose(e);
      ignore.textContent=ignored.has(e)?'Restore':'Ignore';
      ignore.onclick=()=>{
        if(ignored.has(e))ignored.delete(e);else{picked.delete(e);ignored.add(e)}
        ignore.textContent=ignored.has(e)?'Restore':'Ignore';
        check.checked=false;check.disabled=ignored.has(e);
        row.classList.toggle('ignored',ignored.has(e));choose(e);
      };
      row.append(check,button,ignore);table.append(row);
    }
    $('more').hidden=shown>=v.length;
  }
  function display(){
    table.replaceChildren();shown=0;focus=visible()[0]??null;page();table.scrollTop=0;update();
  }
  function step(by){
    const list=visible(),idx=(list.indexOf(focus)+by+list.length)%list.length;
    while(shown<=idx)page();
    choose(list[idx]);table.children[idx]?.scrollIntoView({block:'nearest'});
  }
  async function listen(mode){
    stop();
    const id=token,row=focus,c=track.clips[row.index];
    const start=Math.max(0,row.first-RATE/2),end=Math.min(c.frames,row.end+RATE/2);
    const input=samples(track,c,start,end);
    try{
      const ctx=await audio();
      let channels=input;
      if(mode!=='original'){
        const preserve=preserved(ignored,row.index,start,end);
        const data=await reviewBlock(input,{action:'repair',edits:[shift(row,-start)],preserve,strength:$('strength').valueAsNumber});
        channels=data.channels;
        if(mode==='removed')channels.forEach((ch,i)=>{for(let j=0;j<ch.length;j++)ch[j]=input[i][j]-ch[j]});
      }
      if(id!==token||!panel.open)return;
      const b=ctx.createBuffer(channels.length,end-start,RATE);
      channels.forEach((ch,i)=>b.copyToChannel(ch,i));
      player=ctx.createBufferSource();player.buffer=b;player.connect(ctx.destination);player.start();
      note.textContent=mode==='removed'?'Only the removed sound · Unchanged samples are silent.':'Playing '+mode+' sound.';
    }catch(e){if(token===id)note.textContent=e.message}
  }
  function run(label,work){
    if(busy)return;
    stop();busy=true;update();
    const progress=f=>{
      if(!panel.open||panel.reviewOwner!==owner)throw Error('Review cancelled.');
      note.textContent=label+' · '+Math.round(100*f)+'%';
    };
    progress(0);
    work(progress).catch(e=>{if(panel.reviewOwner===owner)note.textContent=e.message}).finally(()=>{busy=false;if(panel.reviewOwner===owner)update()});
  }
  const scan=example=>run('Scanning',async progress=>{
    const read=await scanSounds(track,clip,example,$('sensitivity').valueAsNumber,progress);
    rows=read.list;ignored.clear();picked.clear();filter.value='';display();
    note.textContent=rows.length?rows.length+' candidates'+(read.truncated?' · List limited':'')+' · Check the sounds to mark or repair.':'No candidates found. Try a different sensitivity or selection.';
  });
  filter.replaceChildren(new Option('All sounds',''),...Object.entries(kinds).map(([k,v])=>new Option(v,k)));
  filter.onchange=()=>{stop();display()};
  for(const key of ['strength','sensitivity']){
    const el=$(key);
    el.oninput=()=>{stop();$(key+'-value').textContent=Math.round(el.valueAsNumber*100)+'%';update()};
    el.oninput();
  }
  $('title').textContent=track.name;
  $('scan').onclick=()=>scan(null);$('similar').onclick=()=>scan(range);
  $('prev').onclick=()=>step(-1);$('next').onclick=()=>step(1);
  $('select').onclick=()=>{for(const e of visible())if(!ignored.has(e))picked.add(e);display()};
  $('clear').onclick=()=>{picked.clear();display()};
  $('more').onclick=page;
  for(const mode of ['original','repaired','removed'])$(mode).onclick=()=>listen(mode);
  $('stop').onclick=stop;
  $('mark').onclick=()=>{
    result={markers:[...picked].map(e=>({t0:e.at/RATE,t1:(e.at+e.end-e.first)/RATE,title:title(e,track),kind:4}))};
    panel.close();
  };
  $('apply').onclick=()=>run('Repairing',async progress=>{
    const trackResult=await repairSounds(track,[...picked],$('strength').valueAsNumber,progress,job,ignored);
    result={track:trackResult};panel.close();
  });
  note.textContent='Scan a track or select a short noise in the waveform and find similar sounds.';
  display();
  try{await dialog('#rep-dialog');return result}
  finally{stop();if(panel.reviewOwner===owner)delete panel.reviewOwner}
}
