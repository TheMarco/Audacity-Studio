import {RATE,duration} from './session.js';
import {editRanges} from './linked.js';
import {valueAt} from './envelope.js';

export async function speechReading(tracks,progress=()=>{}){
  const length=duration(tracks);
  if(length<=0||length>RATE*86400)throw Error('Choose speech tracks with up to 24 hours of audio.');
  const levels=new Float32Array(Math.ceil(length/480)),voices=tracks.flatMap(t=>t.clips.filter(c=>!c.muted).map(c=>[t,c]));
  const total=voices.reduce((a,[,c])=>a+c.frames,0);
  let done=0,yielded=0;
  for(const [t,c] of voices){
    let off=0;
    while(off<c.frames){
      const index=Math.floor((c.at+off)/480),n=Math.min((index+1)*480-c.at-off,c.frames-off);
      const gain=valueAt(c.curve,(off+.5*n)/c.frames);
      for(const samples of t.channels){
        let peak=0,power=0;
        for(let j=c.start+off;j<c.start+off+n;j++){
          const v=samples[j];
          peak=Math.max(peak,Math.abs(v));power+=v*v;
        }
        levels[index]=Math.max(levels[index],gain*Math.max(Math.sqrt(power/n),peak*.25));
      }
      off+=n;done+=n;
      if(done-yielded>=480000){
        await new Promise(r=>setTimeout(r,0));
        progress(done/total);yielded=done;
      }
    }
  }
  progress(1);
  return levels;
}
export function activity(levels,db,bridge=0){
  const limit=10**(db/20),gap=Math.round(bridge*100),spans=[];
  let first=-1,last=-1;
  for(let i=0;i<levels.length;i++){
    if(levels[i]<limit)continue;
    if(first<0)first=i;
    else if(i-last>gap+1){spans.push([first/100,(last+1)/100]);first=i}
    last=i;
  }
  if(first>=0)spans.push([first/100,(last+1)/100]);
  return spans;
}
export function speechPauses(levels,db,minimum,keep){
  const spans=activity(levels,db,.04),out=[];
  for(let i=1;i<spans.length;i++){
    const a=spans[i-1][1],b=spans[i][0];
    if(b-a+1e-6<minimum||b-a-keep<.01)continue;
    out.push({t0:a+keep/2,t1:b-keep/2,title:(b-a).toFixed(2)+' s pause → '+keep.toFixed(2)+' s'});
  }
  return out;
}
export function parseTranscript(text){
  const out=[];
  function add(value,from,to,speaker){
    if(typeof value!=='string'||!value.trim()||!Number.isFinite(from)||!Number.isFinite(to)||from<0||to<=from||to>86400)return;
    const tag=typeof speaker==='string'||typeof speaker==='number'?String(speaker).trim():'';
    const title=(tag?'['+tag+'] ':'')+value.trim();
    if(title.length>4096)throw Error('A caption exceeds 4,096 characters.');
    out.push({t0:from,t1:to,title,kind:3});
  }
  const source=text.replace(/^\uFEFF/,'').trim();
  if(/^[\[{]/.test(source)){
    function read(root,speaker,depth){
      if(depth>8||!root||typeof root!=='object')return;
      if(Array.isArray(root)){for(const v of root)read(v,speaker,depth+1);return}
      speaker=root.speaker??root.speaker_id??speaker;
      const nested=root.words??root.segments;
      if(Array.isArray(nested)&&nested.length)read(nested,speaker,depth+1);
      else add(root.word??root.text,root.start,root.end,speaker);
    }
    read(JSON.parse(source),null,0);
  }else{
    function seconds(stamp){
      const parts=stamp.replace(',','.').split(':').map(Number);
      if(parts.length<2||parts.length>3||parts.slice(-2).some(x=>!(x>=0&&x<60)))return NaN;
      return parts.reduce((a,t)=>a*60+t,0);
    }
    const lines=source.split(/\r\n?|\n/);
    for(let i=0;i<lines.length;){
      const [a,arrow,b]=lines[i++].trim().split(/\s+/);
      if(arrow!=='-->'||!a||!b)continue;
      const words=[];
      while(i<lines.length&&lines[i].trim()&&!lines[i].includes('-->'))words.push(lines[i++]);
      add(words.join(' ').replace(/<v ([^>]+)>/g,'[$1] ').replace(/<[^>]+>/g,''),seconds(a),seconds(b));
    }
  }
  if(!out.length||out.length>100000)throw Error('Use SRT, WebVTT or JSON with start and end times for each phrase or word.');
  return out.sort((a,b)=>a.t0-b.t0);
}

export function transcriptHits(cues,query){
  const term=query.trim().replace(/\s+/g,' ').toLocaleLowerCase();
  if(!term)return cues;
  const hits=[],leading=term.includes(' ')?term.split(' ')[0]:null;
  const speaker=title=>title.match(/^\[[^\]]+\]/)?.[0]??'';
  for(let i=0;i<cues.length;i++){
    const item={...cues[i]};
    const local=item.title.toLocaleLowerCase();
    if(local.includes(term)){hits.push(item);continue}
    if(!leading||!local.includes(leading))continue;
    const prefix=speaker(item.title);
    for(let j=i+1;j<Math.min(i+40,cues.length)&&cues[j].t0-item.t1<.8;j++){
      if(speaker(cues[j].title)!==prefix)break;
      item.title+=' '+cues[j].title.slice(prefix.length).trim();
      item.t1=Math.max(item.t1,cues[j].t1);
      const index=item.title.toLocaleLowerCase().indexOf(term);
      if(index!==-1){if(index<cues[i].title.length)hits.push(item);break}
      if(item.title.length>term.length+cues[i].title.length)break;
    }
  }
  return hits;
}
export function mergedCuts(cues){
  const merged=[];
  for(const item of Array.from(cues).sort((a,b)=>a.t0-b.t0)){
    const a=Math.round(item.t0*RATE),b=Math.round(item.t1*RATE);
    if(b<=a)continue;
    if(merged.length&&a<=merged.at(-1)[1])merged.at(-1)[1]=Math.max(b,merged.at(-1)[1]);
    else merged.push([a,b]);
  }
  return merged;
}

export async function reviewSpeech({tracks,markers,dialog,play,pause,imported,jump}){
  const $=key=>document.querySelector('#speech-'+key);
  const panel=$('dialog'),out=$('notice'),rows=$('rows'),mics=new Set(tracks),lanes=new Set(tracks);
  const pending=new Map(),key=item=>item.t0+'-'+item.t1;
  let cues=[],levels,transcript=false,busy=false,reading=0,applied,shown=0,reviewing=false;
  const captions=()=>markers.filter(m=>m.kind===3&&m.t1>m.t0).sort((a,b)=>a.t0-b.t0);
  let speech=captions();
  function action(text,fn){
    const b=document.createElement('button');b.type='button';b.textContent=text;
    b.onclick=async()=>{try{await fn()}catch(e){out.textContent=e.message}};
    return b;
  }
  function summarize(){
    const cuts=mergedCuts(pending.values());
    const split=$('split').checked;
    const seconds=split?0:cuts.reduce((n,[a,b])=>n+b-a,0)/RATE;
    $('summary').textContent=cuts.length+(cuts.length===1?' edit · ':' edits · ')+lanes.size+(lanes.size===1?' track · ':' tracks · ')+seconds.toFixed(2)+' s saved';
    $('apply').disabled=!lanes.size||!cuts.length||busy;
    $('apply').textContent=split?'Split in place':'Remove & close gaps';
    $('scan').disabled=!mics.size||busy;
    $('file').disabled=busy;
    $('checks').hidden=!transcript;
    $('checks').disabled=busy||(!reviewing&&!pending.size);
    $('checks').textContent=reviewing?'Back to results':'Review checked ('+pending.size+')';
    $('include').hidden=reviewing;
    $('include').disabled=busy||!cues.length;
    $('clear').disabled=busy||!pending.size;
    $('query').hidden=!transcript||reviewing;
  }
  function trackList(){
    $('tracks').replaceChildren();
    for(const t of tracks){
      const row=document.createElement('div'),title=document.createElement('span');
      title.textContent=t.name;title.title=t.name;row.append(title);
      for(const [label,set] of [['Listen',mics],['Edit',lanes]]){
        const c=document.createElement('input');
        c.type='checkbox';c.checked=set.has(t);c.ariaLabel=label+' '+t.name;c.title=c.ariaLabel;
        if(set===mics)c.hidden=transcript;
        c.onchange=()=>{
          if(c.checked)set.add(t);else set.delete(t);
          if(set===mics){levels=null;reading++;busy=false;update()}
          else summarize();
        };
        row.append(c);
      }
      $('tracks').append(row);
    }
  }
  async function audition(item,cut){
    pause();
    const [[a,b]]=mergedCuts([item]);
    const handle=Math.round($('context').valueAsNumber*RATE);
    const work=cut?editRanges(tracks,markers,Array.from(lanes),[[a,b]],'ripple',true).tracks:tracks;
    await play({from:Math.max(0,a-handle),until:(cut?a:b)+handle,work,all:true});
    out.textContent=cut?'Previewing the join':'Playing the original';
  }
  function addPage(){
    $('more').hidden=true;
    const to=Math.min(shown+125,cues.length);
    for(;shown<to;shown++){
      const item=cues[shown];
      const row=document.createElement('div'),check=document.createElement('input');
      check.type='checkbox';check.checked=pending.has(key(item));check.ariaLabel='Include '+item.title;
      check.onchange=()=>{
        if(check.checked)pending.set(key(item),item);else pending.delete(key(item));
        if(reviewing){if(!pending.size)reviewing=false;update()}
        else summarize();
      };
      const select=action(item.title,()=>{pause();jump(item)});
      const time=document.createElement('small');
      time.textContent=item.t0.toFixed(3)+' to '+item.t1.toFixed(3)+' s';select.append(time);
      const after=action('After',()=>audition(item,true));after.disabled=$('split').checked;
      row.append(check,select,action('Before',()=>audition(item,false)),after);rows.append(row);
    }
    $('more').hidden=shown>=cues.length;
    $('count').textContent=shown<cues.length?shown+' of '+cues.length:cues.length+(cues.length===1?' interval':' intervals');
  }
  function display(){
    rows.replaceChildren();shown=0;addPage();summarize();
    $('include').textContent=cues.length?'Include all '+cues.length:'Include all';
    if(!cues.length)rows.textContent=transcript?'Import timed text or adjust the search.':levels?'No pauses at these settings.':'Select the microphones and scan.';
  }
  function update(){
    if(!transcript)pending.clear();
    const db=$('threshold').valueAsNumber,min=$('minimum').valueAsNumber;
    $('retain').max=(min-.04).toFixed(2);
    const keep=$('retain').valueAsNumber;
    $('dB').textContent=db+' dB';$('min').textContent=min.toFixed(2)+' s';$('room').textContent=keep.toFixed(2)+' s';
    cues=reviewing?Array.from(pending.values()).sort((a,b)=>a.t0-b.t0)
      :transcript?transcriptHits(speech,$('query').value)
      :levels?speechPauses(levels,db,min,keep):[];
    display();
  }
  $('more').onclick=addPage;
  $('mode').onchange=()=>{
    pause();transcript=$('mode').value==='text';reading++;busy=false;
    $('listen').hidden=transcript;$('inspect').hidden=transcript;$('import').hidden=!transcript;$('query').hidden=!transcript;
    reviewing=false;pending.clear();out.textContent='';trackList();update();
  };
  $('file').onchange=async e=>{
    const file=e.target.files[0];e.target.value='';
    if(!file||busy)return;
    const id=++reading;
    pause();busy=true;summarize();
    try{
      if(file.size>32*1024*1024)throw Error('Choose a file of 32 MB or less.');
      const content=await file.text();
      if(id!==reading||!panel.open||!transcript)return;
      const pairs=parseTranscript(content);
      markers=imported(pairs);speech=captions();
      pending.clear();reviewing=false;$('query').value='';update();
      out.textContent='Imported '+pairs.length+' timed cues · Undo to remove';
    }catch(e){if(id===reading)out.textContent=e.message}
    finally{if(id===reading){busy=false;summarize()}}
  };
  $('scan').onclick=async()=>{
    const id=++reading;
    pause();busy=true;levels=null;update();
    try{
      levels=await speechReading(Array.from(mics),fraction=>{
        if(id!==reading||!panel.open)throw Error('Cancelled');
        out.textContent='Scanning · '+Math.round(fraction*100)+'%';
      });
      if(id===reading)update();
    }catch(e){if(id===reading)out.textContent=e.message}
    finally{if(id===reading){busy=false;summarize()}}
  };
  for(const field of ['threshold','minimum','retain','query'])$(field).oninput=update;
  $('context').oninput=()=>$('handles').textContent=$('context').value+' s';
  $('include').onclick=()=>{for(const c of cues)pending.set(key(c),c);display()};
  $('checks').onclick=()=>{pause();reviewing=!reviewing;update()};
  $('clear').onclick=()=>{pending.clear();reviewing=false;update()};
  $('split').onchange=display;
  $('stop').onclick=pause;
  $('apply').onclick=()=>{
    pause();
    try{
      const ranges=mergedCuts(pending.values());
      applied={...editRanges(tracks,markers,Array.from(lanes),ranges,$('split').checked?'split':'ripple',true),at:ranges[0][0]};
      panel.close();
    }catch(e){out.textContent=e.message}
  };
  $('split').checked=false;$('mode').value='pauses';$('query').value='';$('mode').onchange();$('context').oninput();
  try{await dialog('#speech-dialog');return applied}
  finally{reading++;pause()}
}
