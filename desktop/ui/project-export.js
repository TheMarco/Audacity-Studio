import {graph} from './audio.js';
import {voiceSelected} from './ducking.js';
import {floatWave,projectPan,renderedLayout} from './engine.js';
import {RATE,duration} from './session.js';
import {currentPrint} from './freeze-state.js';

// Desktop's equal-power pan law is baked into editable Audacity balance.
// With pan automation or a pre-fader send that conversion isn't constant.
const canRoute=t=>t.audacityMix||!(t.route?.pan.length||t.route?.sends.some(s=>s.pre));
function separateMutes(t){
  if(currentPrint(t)||t.low||t.high||t.room?.mix||t.rack?.some(s=>!s.bypass))return false;
  const sorted=[...t.clips].sort((a,b)=>a.at-b.at);
  return sorted.every((c,i)=>!i||c.at>=sorted[i-1].at+sorted[i-1].frames);
}
export function projectWarning(tracks,master){
  const warnings=[];
  if(master.some(s=>!s.bypass))warnings.push('Master effects stay in the Studio session.');
  if(tracks.some(t=>!canRoute(t)))warnings.push('Pan automation or pre-fader sends use a different pan law. Buses, sends and track automation stay in the Studio session.');
  if(tracks.some(t=>t.clips.some(c=>c.muted)&&!separateMutes(t)))
    warnings.push('Muted clips with overlapping audio or track effects will be rendered as silence.');
  if(tracks.some(t=>t.clips.some(c=>c.rack?.length)&&!separateMutes(t)))
    warnings.push('Clip effects with overlapping audio or track processing will be rendered into the audio.');
  if(tracks.some(t=>t.duck&&!separateMutes(t)))
    warnings.push('Ducking on tracks with overlapping clips or track processing will be rendered into the audio.');
  if(tracks.some(t=>t.clips.some(c=>c.takes)))warnings.push('Only the chosen takes will be included.');
  if(warnings.length)warnings.push('Keep the .asdp for editable originals. Export a WAV for the exact mix.');
  return warnings.join(' ');
}
export async function renderProject(tracks,markers,grid,buses){
  const sources=[],meta=[],anchors=new Map(),routing=tracks.every(canRoute);
  for(const track of tracks){
    // Keep mono channels mono and leave levels and compatible sends live.
    const {gain,pan,solo,mute,route,color,name,...source}=track;
    const cleanStrip=separateMutes(track),count=track.channels.length;
    const rawEnd=track.clips.reduce((end,c)=>Math.max(end,c.at+c.frames),0);
    const len=cleanStrip?rawEnd:duration([track]);
    const lane={name,gain,solo,mute,color,channels:count,route:routing?route:undefined};
    if(cleanStrip&&track.extraTail>0)lane.extraTail=track.extraTail;
    if(!len){
      meta.push({...lane,empty:true,pan});
      sources.push(new ArrayBuffer(0));
      continue;
    }
    const keepMutes=track.clips.some(c=>c.muted)&&cleanStrip;
    if(track.duck&&cleanStrip){
      // Reapply after import in project time. Printing the dip as well
      // would attenuate the same passage twice on every round trip.
      const sourceIndexes=tracks.flatMap((t,i)=>t!==track&&voiceSelected(track.duck,t)?[i]:[]);
      lane.duck={...track.duck,sourceIndexes};
      delete source.duck;
    }
    const keepInserts=cleanStrip&&track.clips.some(c=>c.rack?.length);
    if(keepMutes||keepInserts)source.clips=track.clips.map(c=>({...c,muted:false,rack:undefined}));
    const ctx=new OfflineAudioContext(count,len,RATE);
    graph(ctx,[{...source,gain:0,pan:0,solo:false,mute:false}],0,false,true);
    const rendered=await ctx.startRendering();
    const channels=track.channels.map((_,i)=>rendered.getChannelData(i));
    lane.pan=projectPan(channels,pan,track.audacityMix);
    const sorted=[...track.clips].sort((a,b)=>a.at-b.at);
    const layout=len===rawEnd?renderedLayout(channels,sorted):[];
    if(!layout.length&&(keepMutes||keepInserts))
      throw Error('Cannot preserve clip controls on '+name+'. Save a Studio session instead.');
    lane.clips=layout.map(({at,frames},i)=>{
      const {label,sourceName,locked,muted,color,group,loopCell,cueKey}=sorted[i];
      if(cueKey){
        if(!anchors.has(cueKey))anchors.set(cueKey,[]);
        anchors.get(cueKey).push({index:meta.length,at,end:at+frames});
      }
      const clipRack=keepInserts&&sorted[i].rack?.length?{slots:sorted[i].rack,bypass:!!sorted[i].bypass}:undefined;
      return {at,frames,label,sourceName,locked,muted:keepMutes&&muted,color,group,loopCell,clipRack};
    });
    meta.push(lane);
    sources.push(floatWave(channels));
  }
  // An ASDP source can be split across lanes. The visible interval at
  // the cue, not the old PCM offset, identifies the rendered AUP3 clip.
  const cues=markers.map(m=>{
    if(!m.anchor)return m;
    const start=Math.round(m.t0*RATE),end=Math.round(m.t1*RATE);
    const target=anchors.get(m.anchor.key)?.find(c=>start>=c.at&&start<c.end&&end<=c.end);
    const {anchor,...rest}=m;
    return target?{...rest,t0:start/RATE,t1:end/RATE,anchorTrack:target.index}:{...rest,pinned:true};
  });
  return {request:{op:'save',tracks:meta,markers:cues,grid,buses:routing?buses:undefined},sources};
}
