import {RATE,makeTrack,clamp} from './session.js';
import {currentPrint,playbackTrack} from './freeze-state.js';
import {crop} from './envelope.js';
import {replaceRange} from './engine.js';
import {takeAudio,clipOrigin,validChoices,archiveLength} from './take-state.js';

export function punchPlan(track,index,range,{passes=1,lead=2,tail=1,first=0,width=1}={}){
  const clip=track?.clips[index];
  if(!clip||!range||![range.start,range.end].every(Number.isSafeInteger)||
    range.start<0||range.start>=range.end||range.end>clip.frames)
    throw Error('Select part of a single clip first.');
  if(currentPrint(track)||track.sourceFX||clip.locked)throw Error('Unfreeze this track, commit Source FX and unlock the clip first.');
  if(!Number.isInteger(passes)||passes<1||passes>16||![lead,tail].every(v=>Number.isFinite(v)&&v>=0&&v<=30))
    throw Error('Choose 1 to 16 passes and 0 to 30 seconds of lead-in and tail.');
  if(!Number.isInteger(first)||first<0||![1,2].includes(width)||first+width>32||width>track.channels.length)
    throw Error('Choose a mono input or an adjacent stereo pair.');
  const from=clip.at+range.start,frames=range.end-range.start;
  lead=Math.min(from,Math.round(lead*RATE));tail=Math.round(tail*RATE);
  const start=from-lead,limit=lead+frames*passes+tail;
  if(start+limit>86400*RATE)throw Error('Keep the passes and handles within the 24-hour timeline.');
  return {index,start,from,frames,lead,tail,passes,limit,first,width};
}

export function punchPosition(plan,elapsed){
  const {lead,passes,frames,from,start}=plan;
  if(elapsed<lead)return {at:start+elapsed,label:'Lead-in'};
  const pass=Math.min(passes,Math.floor((elapsed-lead)/frames));
  return {at:from+elapsed-lead-Math.min(passes-1,pass)*frames,
    label:pass===passes?'Tail':'Take '+(pass+1)+' of '+passes};
}

// The backing track has real clip boundaries and is scheduled before
// capture. No timer restarts the stream or inserts gaps between passes.
export function punchGuide(tracks,lane,p){
  return tracks.map((track,i)=>{
    const t=playbackTrack(track),clips=[];
    const section=(start,end,shift,skip)=>{
      if(start>=end)return;
      t.clips.forEach((c,j)=>{
        if(skip&&i===lane&&j===p.index)return;
        const a=Math.max(c.at,start),b=Math.min(c.at+c.frames,end);
        if(b<=a)return;
        const {takes,...body}=c;
        clips.push({...body,at:a+shift,start:c.start+a-c.at,frames:b-a,
          ...crop(c.curve,(a-c.at)/c.frames,(b-c.at)/c.frames)});
      });
    };
    section(p.start,p.from,0,false);
    for(let k=0;k<p.passes;k++)section(p.from,p.from+p.frames,k*p.frames,true);
    section(p.from+p.frames,p.from+p.frames+p.tail,(p.passes-1)*p.frames,false);
    return {...t,clips};
  });
}

// A completed recording adds a choice without modifying the audible mix.
// Any uncertain alignment leaves the input available on a muted lane.
export function attachTake(track,p,take){
  const clip=track.clips[p.index],lead=p.from-take.at,frames=p.frames;
  if(!clip||lead<0||lead>p.lead||take.writeFailed||take.interrupted||take.outputInterrupted||take.unaligned||
    take.channels.length!==p.width||take.channels.some(ch=>ch.length<lead+p.passes*frames+p.tail))return null;
  const offset=clipOrigin(clip)+p.from-clip.at;
  const folder={offset,frames,passes:p.passes,lead,tail:p.tail,join:5,cuts:[[0,0]]};
  const start=clip.start+p.from-clip.at;
  folder[takeAudio]=track.channels.map((ch,i)=>{
    const data=new Float32Array(archiveLength(folder));
    data.set(take.channels[i%p.width].subarray(0,data.length-frames));
    data.set(ch.subarray(start,start+frames),data.length-frames);
    return data;
  });
  const clips=track.clips.slice();
  clips[p.index]={...clip,takes:[...clip.takes??[],folder]};
  return {...track,clips};
}

export const takeStart=(f,source)=>f.lead+(source?(source-1)*f.frames:f.passes*f.frames+f.tail);
export const takeOffset=(c,f)=>f.offset-clipOrigin(c);
export function fits(c,f){
  const start=takeOffset(c,f);
  return !f.detached&&!c.locked&&start>=0&&start+f.frames<=c.frames;
}
export function choose(cuts,length,source,from,until){
  const a=clamp(Math.min(from,until),0,length),b=clamp(Math.max(from,until),0,length);
  if(a>=b)return cuts;
  const list=cuts.filter(([at])=>at<a||at>b);
  list.push([a,source]);
  if(b<length)list.push([b,cuts.findLast(([at])=>at<=b)?.[1]??0]);
  list.sort((a,b)=>a[0]-b[0]);
  return list.filter(([,source],i)=>!i||source!==list[i-1][1]);
}
export function compAudio(f,cuts,join){
  const {frames,passes}=f;
  if(!validChoices(cuts,passes,frames)||!Number.isFinite(join)||join<0||join>50)
    throw Error('Check the take choices and use 0 to 50 ms joins.');
  const fade=Math.round(join*RATE/1000),at=i=>cuts[i]?.[0]??frames;
  const length=i=>at(i+1)-at(i);
  return f[takeAudio].map(ch=>{
    const out=new Float32Array(frames);
    const blend=(a,b,left,right)=>{
      const u=takeStart(f,left),v=takeStart(f,right);
      for(let i=a;i<b;i++){
        const x=(i-a)/Math.max(1,b-a-1),w=x*x*(3-2*x);
        out[i]=ch[u+i]*(1-w)+ch[v+i]*w;
      }
    };
    for(const [i,[a,source]] of cuts.entries()){
      const pos=takeStart(f,source)+a;
      out.set(ch.subarray(pos,pos+length(i)),a);
      if(i){
        const half=Math.floor(Math.min(fade,length(i-1),length(i))/2);
        blend(a-half,a+half,cuts[i-1][1],source);
      }else if(source)blend(0,Math.min(fade,Math.floor(length(0)/2)),0,source);
      if(i===cuts.length-1&&source)blend(frames-Math.min(fade,Math.floor(length(i)/2)),frames,source,0);
    }
    return out;
  });
}
export function applyComp(t,index,folder,cuts,join){
  const c=t.clips[index],f=c.takes[folder];
  if(!fits(c,f)||t.sourceFX||currentPrint(t))throw Error('Restore the punch range, unfreeze the track and unlock the clip first.');
  const start=takeOffset(c,f);
  const result=replaceRange(t,index,{start,end:start+f.frames},compAudio(f,cuts,join));
  const hidden=result.clips[index].takes;
  result.clips[index].takes=hidden.map((entry,i)=>i===folder?{...entry,cuts,join}:entry);
  return result;
}
export function extractTake(t,c,f,source){
  if(!Number.isInteger(source)||source<0||source>f.passes)throw Error('Choose a recorded take.');
  const at=Math.max(0,c.at+takeOffset(c,f));
  const before=source===1?Math.min(f.lead,at):0,after=source===f.passes?f.tail:0;
  const start=takeStart(f,source);
  const length=Math.min(f.frames+after,86400*RATE-at);
  if(length<f.frames)throw Error('Move the clip earlier to make room for this take.');
  const channels=f[takeAudio].map(ch=>ch.slice(start-before,start+length));
  const label=source?'Take '+source:'Original';
  return {...makeTrack(t.name.slice(0,490)+' · '+label,channels,at-before),mute:true};
}
