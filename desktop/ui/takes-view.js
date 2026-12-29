import {RATE,clamp} from './session.js';
import {time} from './graphics.js';
import {takeAudio} from './take-state.js';
import {punchPlan,takeStart,takeOffset,fits,choose,applyComp,extractTake} from './takes.js';

const el=id=>document.getElementById(id);
const name=source=>source?'Take '+source:'Original';

export async function punchSetup(t,index,range,options,dialog){
  const d=el('punch-dialog'),clip=t.clips[index];
  el('punch-target').textContent=range?time(clip.at+range.start)+' to '+time(clip.at+range.end):'Select a range in Waveform view.';
  el('punch-first').value=String((options.inputChannel??0)+1);
  const stereo=el('punch-pair');
  stereo.disabled=t.channels.length!==2;
  stereo.checked=!stereo.disabled&&!!options.stereo;
  el('punch-open').hidden=!clip.takes?.length;
  el('punch-open').onclick=()=>d.close('open');
  let plan;
  function show(){
    const summary=el('punch-summary');
    plan=null;
    try{
      if(!window.__TAURI__||options.mode==='web')throw Error('Choose native audio in Audio Settings for sample-accurate punch recording.');
      plan=punchPlan(t,index,range,{passes:+el('punch-passes').value,lead:el('punch-lead').valueAsNumber,
        tail:el('punch-tail').valueAsNumber,first:+el('punch-first').value-1,width:stereo.checked?2:1});
      summary.textContent='Starts at '+time(plan.start)+' · Capture '+time(plan.limit);
      el('punch-start').textContent=plan.passes>1?'Record '+plan.passes+' takes':'Record punch';
    }catch(e){summary.textContent=e.message}
    summary.classList.toggle('invalid',!plan);
    el('punch-start').disabled=!plan;
  }
  d.oninput=show;
  el('punch-start').onclick=()=>{if(plan)d.close('record')};
  show();
  const result=await dialog('#punch-dialog');
  return result==='open'?'open':result==='record'?plan:null;
}

function envelope(f,source){
  const bins=new Float32Array(1340);
  const start=takeStart(f,source);
  for(let i=0;i<bins.length;i++){
    const a=start+Math.floor(i*f.frames/bins.length);
    const b=start+Math.ceil((i+1)*f.frames/bins.length);
    let peak=0;
    for(const ch of f[takeAudio]){
      for(let n=a;n<b;n++)peak=Math.max(peak,Math.abs(ch[n]));
    }
    bins[i]=peak;
  }
  return bins;
}

export async function chooseTakes({tracks,lane,index,dialog,play,pause}){
  const t=tracks[lane],c=t.clips[index],folders=c.takes;
  if(!folders?.length)return;
  const d=el('takes-dialog'),list=el('takes-rows'),menu=el('takes-group'),copy=el('takes-copy');
  const message=el('takes-note'),join=el('takes-join'),back=el('takes-back'),preview=el('takes-preview');
  const start=f=>c.at+takeOffset(c,f);
  let f,cuts,prior=[],pass=0,drag,result,playing=false;
  let peak=.02;
  const rows=[];
  const precise=el('takes-precise'),fields=el('takes-fields'),sourceMenu=el('takes-source');
  const fromFrame=el('takes-from'),untilFrame=el('takes-until'),use=el('takes-use');
  function updatePhrase(){
    const a=fromFrame.valueAsNumber,b=untilFrame.valueAsNumber;
    use.disabled=precise.disabled||!Number.isSafeInteger(a)||!Number.isSafeInteger(b)||a<0||a>=b||b>f.frames;
  }
  function setPhrase(source,a,b){
    sourceMenu.value=String(source);fromFrame.value=Math.min(a,b);untilFrame.value=Math.max(a,b);
    updatePhrase();
  }
  precise.onclick=()=>{
    fields.hidden=!fields.hidden;precise.setAttribute('aria-expanded',String(!fields.hidden));
    if(!fields.hidden)sourceMenu.focus();
  };
  fields.oninput=updatePhrase;
  use.onclick=()=>{if(!use.disabled)commit(+sourceMenu.value,+fromFrame.value,+untilFrame.value)};
  function ended(){playing=false;preview.textContent='Preview joins'}
  function stop(){
    if(playing)pause();
    ended();
  }
  function draw(){
    const current=drag?choose(cuts,f.frames,drag.source,drag.a,drag.b):cuts;
    for(const {source,canvas,data} of rows){
      const ctx=canvas.getContext('2d'),scale=canvas.width/f.frames;
      ctx.fillStyle='#101216';ctx.fillRect(0,0,canvas.width,canvas.height);
      const selected=[],ranges=[];
      for(let i=0;i<current.length;i++){
        const [a,k]=current[i],b=current[i+1]?.[0]??f.frames;
        if(source!==k)continue;
        selected.push([Math.floor(a*scale),Math.ceil(b*scale)]);
        ranges.push('Frames '+a+' to '+b);
      }
      canvas.setAttribute('aria-label',name(source)+' waveform · '+(ranges.join(', ')||'No phrases selected'));
      ctx.fillStyle='#164a45';
      for(const [a,b] of selected)ctx.fillRect(a,0,b-a,canvas.height);
      let pick=0;
      for(let i=0;i<data.length;i++){
        while(pick<selected.length&&i>=selected[pick][1])pick++;
        ctx.fillStyle=pick<selected.length&&i>=selected[pick][0]?'#66e3d2':'#515d66';
        const h=Math.max(1,Math.round(data[i]/peak*46));
        ctx.fillRect(i,54-h,1,2*h);
      }
      ctx.strokeStyle='#66e3d2';ctx.lineWidth=3;
      for(const [a,b] of selected)ctx.strokeRect(a+1.5,1.5,Math.max(1,b-a-3),canvas.height-3);
    }
    back.disabled=!prior.length;
    el('takes-ms').textContent=join.value+' ms';
  }
  function commit(source,a,b){
    if(a!==b)setPhrase(source,a,b);
    const next=choose(cuts,f.frames,source,a,b);
    if(next.length>1024){message.textContent='Use up to 1024 phrases per recording.';draw();return}
    if(JSON.stringify(next)!==JSON.stringify(cuts)){
      if(prior.length>=128)prior.shift();
      prior.push(cuts);cuts=next;
      message.textContent='';stop();
    }
    draw();
  }
  function populate(){
    stop();
    pass=+menu.value;f=folders[pass];
    cuts=f.cuts;prior=[];drag=null;join.value=f.join;
    const ready=fits(c,f)&&!t.printed&&!t.sourceFX;
    message.textContent=ready?'':f.detached?
      'An edit changed the punch range. Copy a take to a muted track, or undo the edit first.':
      'Restore the punch range, unlock the clip and unfreeze its track to apply. You can still copy a take.';
    el('takes-apply').disabled=preview.disabled=!ready;
    el('takes-times').firstElementChild.textContent=time(Math.max(0,start(f)));
    el('takes-times').lastElementChild.textContent=time(Math.max(0,start(f)+f.frames));
    copy.replaceChildren(new Option('Copy to muted track…',''));
    list.replaceChildren();rows.length=0;peak=.02;
    precise.disabled=!ready;sourceMenu.replaceChildren();
    fields.hidden=true;precise.setAttribute('aria-expanded','false');
    fromFrame.max=f.frames-1;untilFrame.max=f.frames;el('takes-length').textContent='of '+f.frames;
    for(let source=0;source<=f.passes;source++){
      const row=document.createElement('div'),button=document.createElement('button'),canvas=document.createElement('canvas');
      row.className='take-lane';
      button.textContent=name(source);button.disabled=!ready;button.onclick=()=>commit(source,0,f.frames);
      copy.add(new Option(name(source),String(source)));
      sourceMenu.add(new Option(name(source),String(source)));
      canvas.width=1340;canvas.height=108;
      canvas.setAttribute('aria-label',name(source)+' waveform');
      function frame(e){
        const r=canvas.getBoundingClientRect();
        return clamp(Math.round((e.clientX-r.left)/r.width*f.frames),0,f.frames);
      }
      canvas.onpointerdown=e=>{
        if(!ready||e.button!==0||drag)return;
        canvas.setPointerCapture(e.pointerId);
        drag={source,a:frame(e),b:frame(e)};
      };
      canvas.onpointermove=e=>{
        if(drag?.source===source){drag.b=frame(e);draw()}
      };
      canvas.onpointerup=e=>{
        if(drag?.source!==source)return;
        const a=drag.a;drag=null;
        commit(source,a,frame(e));
      };
      canvas.onlostpointercapture=()=>{if(drag){drag=null;draw()}};
      row.append(button,canvas);list.append(row);
      const data=envelope(f,source);
      peak=Math.max(peak,...data);
      rows.push({source,canvas,data});
    }
    setPhrase(1,0,f.frames);
    draw();
  }
  menu.replaceChildren();
  folders.forEach((folder,i)=>menu.add(new Option((i+1)+' · '+time(Math.max(0,start(folder)))+' · '+
    folder.passes+(folder.passes===1?' take':' takes'),String(i))));
  menu.value=String(folders.length-1);
  menu.onchange=populate;
  join.oninput=()=>{stop();draw()};
  back.onclick=()=>{if(prior.length){stop();cuts=prior.pop();draw()}};
  copy.onchange=()=>{
    if(copy.value==='')return;
    try{result={copy:extractTake(t,c,f,+copy.value)};d.close('copy')}
    catch(e){message.textContent=e.message;copy.value=''}
  };
  const build=()=>applyComp(t,index,pass,cuts,+join.value);
  preview.onclick=async()=>{
    if(playing)return stop();
    try{
      const work=tracks.slice();
      work[lane]=build();
      work[lane].mute=false;
      if(work.some(s=>s.solo))work[lane].solo=true;
      work[lane].clips[index].muted=false;
      const from=Math.max(0,start(f)-Math.round(.6*RATE)),until=Math.min(c.at+c.frames,start(f)+f.frames+Math.round(.6*RATE));
      playing=true;
      preview.textContent='Stop';
      await play({work,from,until,all:true,done:ended});
    }catch(e){stop();message.textContent=e.message}
  };
  el('takes-apply').onclick=()=>{
    try{result={updated:build()};d.close('apply')}
    catch(e){message.textContent=e.message}
  };
  populate();
  try{await dialog('#takes-dialog');return result}
  finally{
    stop();
    list.replaceChildren();
    precise.onclick=fields.oninput=use.onclick=null;
    menu.onchange=join.oninput=back.onclick=copy.onchange=preview.onclick=el('takes-apply').onclick=null;
  }
}
