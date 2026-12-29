import {RATE,split} from './session.js';
import {crossfade} from './clip-tools.js';
import {reviewBlock} from './repair-review.js';
import {time} from './graphics.js';

const radius=Math.round(.01*RATE);
export function seamBounds(original,target,intro,outro){
  if(![original,target,intro,outro].every(Number.isSafeInteger)||intro<0||outro<0||target<=0||target===original)
    throw Error('Enter a different target length and valid intro and ending times.');
  if(target>86400*RATE)throw Error('Choose a length under 24 hours.');
  const start=intro+Math.max(0,target-original)+radius+1;
  const end=Math.min(target,original)-outro-radius-1;
  if(start>end)throw Error('Choose a closer duration or protect less of the intro and ending.');
  return [start,end];
}

export function fitDuration(tracks,parts,target,join,intro,outro){
  const first=parts[0]?.clip;
  if(!first)throw Error('Choose a clip.');
  const [a,b]=seamBounds(first.frames,target,intro,outro);
  if(!Number.isSafeInteger(join)||join<a||join>b||first.at+target>86400*RATE)
    throw Error('Move the seam inside the unprotected part.');
  const groups=new Set(tracks.flatMap(t=>t.clips.map(c=>c.group)));
  let pair=1;
  while(groups.has(pair)||groups.has(pair+1))pair++;
  const plan=tracks.slice(),shift=first.frames-target;
  for(const {track,clip:c} of parts){
    if(c.at!==first.at||c.frames!==first.frames||!track.clips.includes(c)||c.locked||c.loopCell)
      throw Error('Choose aligned, unlocked clips. Convert loops to clips before fitting.');
    if(track.clips.some(v=>v!==c&&v.at<c.at+target&&v.at+v.frames>c.at))
      throw Error('Another clip on '+track.name+' occupies that time.');
    const head=split(c,c.at+join+radius)[0];
    const tail=split(c,c.at+join+shift-radius)[1];
    tail.at=c.at+join-radius;
    delete head.transition;delete tail.transition;
    if(parts.length>1){head.group=pair;tail.group=pair+1}
    else {delete head.group;delete tail.group}
    const fade=crossfade([head,tail],0,{frames:radius*2,out:0,in:0});
    const index=tracks.indexOf(track);
    if(index<0||plan[index]!==track)throw Error('Choose one clip per lane.');
    plan[index]={...track,clips:track.clips.flatMap(v=>v===c?fade:[v])};
  }
  return {tracks:plan,at:first.at+join};
}

// Listen to just the chosen bed. A muted original or a solo elsewhere in
// the project must not make the preview silent or leak into the result.
export function fitPreview(tracks,parts,work){
  return parts.map(({track,clip})=>{
    const edited=work[tracks.indexOf(track)],index=track.clips.indexOf(clip);
    return {...edited,mute:false,solo:false,clips:edited.clips.slice(index,index+2).map(c=>({...c,muted:false}))};
  });
}

async function suggest(t,c,settings){
  // Compare the more energetic channel so a silent left or anti-phase
  // recording still produces useful candidates.
  const [left,right]=t.channels,step=4;
  let power=0;
  if(right)for(let i=c.start;i<c.start+c.frames;i+=31)power+=left[i]**2-right[i]**2;
  const input=power<0?right:left;
  const mono=new Float32Array(Math.floor(c.frames/step));
  for(let i=0;i<mono.length;i++){
    const k=c.start+i*step;
    mono[i]=(input[k]+input[k+1]+input[k+2]+input[k+3])*.25;
  }
  return reviewBlock([mono],{...settings,action:'fit',duration:c.frames/RATE,rate:RATE/step});
}
export async function fitView(tracks,track,clip,grid,dialog,play,pause){
  const $=id=>document.getElementById('fit-'+id);
  const panel=$('dialog'),note=$('notice'),target=$('duration'),join=$('join'),slide=$('slide'),list=$('joins');
  const matches=tracks.flatMap(t=>{
    const c=t===track?clip:t.clips.find(c=>c.at===clip.at&&c.frames===clip.frames);
    return c?[{track:t,clip:c}]:[];
  });
  const lanes=$('lanes');
  lanes.replaceChildren(...matches.map(({track:t,clip:c},i)=>{
    const row=document.createElement('div'),label=document.createElement('span'),check=document.createElement('input');
    label.textContent=(tracks.indexOf(t)+1)+' · '+t.name;check.type='checkbox';check.value=i;check.ariaLabel='Fit '+label.textContent;
    check.disabled=t===track;check.checked=check.disabled||!!clip.group&&clip.group===c.group;
    row.append(label,check);return row;
  }));
  const chosen=()=>Array.from(lanes.querySelectorAll('input:checked'),el=>matches[el.value]);
  lanes.onchange=pause;
  const number=id=>$(id).valueAsNumber,frames=id=>Math.round(RATE*number(id));
  const read=()=>({target:number('duration'),intro:number('intro'),outro:number('outro'),bpm:number('bpm')});
  $('source').textContent=track.name+' · '+time(clip.frames);
  $('bpm').value=grid.bpm??120;
  target.value=(clip.frames*.75/RATE).toFixed(3);
  $('intro').value=$('outro').value=clip.frames>RATE*4?'.5':'.05';
  let result,sequence=0;
  function bounds(){
    const {bpm}=read();
    if(!(bpm>=20&&bpm<=400))throw Error('Set the bed tempo between 20 and 400 BPM.');
    return seamBounds(clip.frames,frames('duration'),frames('intro'),frames('outro'));
  }
  function plan(){return fitDuration(tracks,chosen(),frames('duration'),frames('join'),frames('intro'),frames('outro'))}
  function info(){
    const [a,b]=bounds(),p=frames('join'),delta=clip.frames-frames('duration');
    if(!(p>=a&&p<=b))throw Error('Place the join inside the protected boundaries.');
    const aligned=Math.abs(delta/RATE-Math.round(delta/RATE*number('bpm')/60)*60/number('bpm'))<.004;
    note.textContent=(delta>0?'Skip ':'Repeat ')+time(Math.abs(delta))+' · Join '+time(p)+' → '+time(p+delta)+
      (aligned?' · Listen before applying.':' · Fractional beat. Adjust the join by ear.');
    slide.value=p;
  }
  function move(t){
    pause();
    if(t!==undefined)join.value=(t/RATE).toFixed(7);
    try{info()}catch(e){note.textContent=e.message}
  }
  function reset(){
    pause();sequence++;list.replaceChildren();
    $('suggest').disabled=false;
    try{
      const [a,b]=bounds();slide.min=a;slide.max=b;slide.step=1;
      move(Math.round((a+b)/2));
    }catch(e){note.textContent=e.message}
  }
  for(const id of ['duration','intro','outro','bpm'])$(id).oninput=reset;
  join.oninput=()=>move();slide.oninput=()=>move(slide.valueAsNumber);
  $('suggest').onclick=async()=>{
    const id=++sequence;
    try{
      bounds();pause();$('suggest').disabled=true;note.textContent='Comparing possible joins…';
      const {joins,inTime}=await suggest(track,clip,read());
      if(id!==sequence||!panel.open)return;
      list.replaceChildren(...joins.map(({seam,score})=>{
        const row=document.createElement('div'),use=document.createElement('button'),skip=document.createElement('button');
        use.textContent=time(Math.round(seam*RATE))+' · '+Math.round(score*100)+'% match';
        use.onclick=()=>move(Math.round(seam*RATE));
        skip.textContent='Reject';skip.onclick=()=>{row.remove();if(frames('join')===Math.round(seam*RATE)){pause();join.value='';note.textContent='Choose another join or set one by hand.'}};
        row.append(use,skip);return row;
      }));
      if(inTime&&joins[0]?.score>=.72)move(Math.round(joins[0].seam*RATE));
      else note.textContent=inTime?'No strong match. Set the seam by ear.':'The cut spans a fractional beat. Listen or set the seam by ear.';
    }catch(e){if(id===sequence)note.textContent=e.message}
    finally{if(id===sequence)$('suggest').disabled=false}
  };
  $('listen').onclick=async()=>{
    try{
      const {tracks:work,at}=plan();
      await play({work:fitPreview(tracks,chosen(),work),all:true,from:Math.max(clip.at,at-1.5*RATE),
        until:Math.min(clip.at+frames('duration'),at+1.5*RATE)});
    }catch(e){note.textContent=e.message}
  };
  $('stop').onclick=pause;
  $('apply').onclick=()=>{
    try{result=plan();panel.close()}catch(e){note.textContent=e.message}
  };
  reset();
  try{await dialog('#fit-dialog');return result}
  finally{sequence++;pause()}
}
