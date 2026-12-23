import {RATE,clamp} from './session.js';
import {floatWave,processing} from './engine.js';
import {validateApplyResult} from './spectrum.js';

// All selection and inspection bounds in this module are end-exclusive frames
// relative to the visible clip. Only the engine adapter reads source offsets.
export function restoreTarget(track,clip,range){
  const {start,end}=range;
  if(!Number.isInteger(start)||!Number.isInteger(end)||start<0||end<=start||end>clip.frames)
    throw Error('Select audio inside this clip.');
  const frames=end-start;
  const {effects,spectrum}=processing(track,{start:clip.start+start,frames},clip);
  const {channels}=effects;
  return {
    frames,channels,spectrum,repairError:effects.repairError,
    async scan(){
      const {count,regions}=await effects.clipping();
      return {count,regions:regions.map(({t0,t1})=>({
        start:start+Math.round(t0*RATE),end:start+Math.round(t1*RATE)
      }))};
    },
    capture(){
      if(frames<2048)throw Error('Select at least 2,048 samples of background noise.');
      // A fresh worker processes each edit. Keep a copy of just the print,
      // independent of clip edits or subsequent selections.
      return {wave:floatWave(channels),frames,name:track.name};
    },
    async render(tool,settings,print){
      let out;
      switch(tool){
        case 'clip':
          if(frames<9)throw Error('Include clean audio on both sides of the peak.');
          out=await effects.apply('nyquist:clipfix',{THRESHOLD:settings.threshold,GAIN:-settings.headroom});
          break;
        case 'noise':
          if(!print)throw Error('Capture a noise print first.');
          out=await effects.denoise({'Noise Gain':settings.reduction,Sensitivity:settings.sensitivity,
            'Frequency Smoothing Bands':settings.smoothing,'Noise Reduction Choice':0},print.wave);
          break;
        case 'clicks':
          if(frames<=4096)throw Error('Select more than 4,096 samples for automatic click removal.');
          out=await effects.apply('builtin:Click removal',{Threshold:settings.clickThreshold,Width:settings.width});
          break;
        case 'repair':
          out=await effects.apply('builtin:Repair');
          break;
        default:throw Error('Unknown restoration tool.');
      }
      const problem=validateApplyResult(out,channels);
      if(problem)throw Error('Restoration returned incompatible audio. '+problem);
      return out;
    }
  };
}

export function zoomAround(region,length,span){
  const size=Math.min(length,Math.max(1,Math.round(span)));
  const start=clamp(Math.floor((region.start+region.end-size)/2),0,length-size);
  return {start,end:start+size};
}

// Audition tiny repairs with their neighbours. The preview never changes the
// actual selection and copies at most ten seconds per channel.
export function audition(channels,range,peak,rendered){
  const length=channels[0].length;
  const anchor=peak??{start:range.start,end:Math.min(range.end,range.start+10*RATE)};
  const view=zoomAround(anchor,length,Math.max(RATE,Math.min(10*RATE,range.end-range.start)));
  return channels.map((ch,i)=>{
    const out=ch.slice(view.start,view.end);
    if(rendered){
      const a=Math.max(range.start,view.start),b=Math.min(range.end,view.end);
      if(a<b)out.set(rendered[i].subarray(a-range.start,b-range.start),a-view.start);
    }
    return out;
  });
}
