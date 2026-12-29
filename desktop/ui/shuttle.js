import {readPoint} from './routing.js';
import {crop,valueAt} from './envelope.js';
import {playbackTrack} from './freeze-state.js';
import {RATE} from './session.js';

export function shuttleStep(key,current=0){
  const sign=key==='j'?-1:key==='l'?1:0;
  return sign*(sign*current>0?Math.min(3,Math.abs(current)+1):1);
}

export function reflectPoints(points,limit){
  return [[0,valueAt(points,limit)],...points.filter(([t])=>t>0&&t<limit).reverse().map(([t,g])=>[limit-t,g]),[limit,valueAt(points,0)]];
}

// Reflect the cue schedule without copying source PCM. Both native and Web
// Audio readers walk the source backwards within each reflected cue.
export function reversed(tracks,anchor){
  return tracks.map(playbackTrack).map(t=>{
    const clips=t.clips.filter(c=>c.at<anchor).map(c=>{
      const frames=Math.min(c.frames,anchor-c.at);
      const next={...c,frames,at:anchor-c.at-frames};
      if(c.curve)next.curve=reflectPoints(crop(c.curve,0,frames/c.frames).curve,1);
      return next;
    });
    const strip={...t,clips};
    if(t.route){
      strip.route={...t.route};
      for(const k of ['pan','trim','space'])if(t.route[k].length){
        const points=t.route[k],limit=anchor/RATE;
        strip.route[k]=[[0,readPoint(points,limit)],...points.filter(([t])=>t>0&&t<limit).reverse()
          .map(([t,g])=>[limit-t,g]),[limit,readPoint(points,0)]];
      }
    }
    if(t.duck)strip.duck={...t.duck,points:reflectPoints(t.duck.points,anchor/RATE)};
    return strip;
  });
}

export function heardFrame(anchor,speed,elapsed,end){
  return Math.max(0,Math.min(end,anchor+Math.round(elapsed*speed)));
}

// Stage only a short window of reversed audio, even for long interviews.
export function reverseChunks(ctx,channels,cue,input,start,speed,sources){
  let cursor=0;
  function queue(){
    while(cursor<cue.frames&&start+(cursor+cue.delay)/RATE/speed<=ctx.currentTime+.55){
      const n=Math.min(RATE*2,cue.frames-cursor),end=cue.offset+cue.frames-cursor;
      const src=ctx.createBufferSource(),b=ctx.createBuffer(channels.length,n,RATE);
      channels.forEach((pcm,i)=>{
        b.copyToChannel(pcm.subarray(end-n,end),i);
        b.getChannelData(i).reverse();
      });
      src.buffer=b;
      src.playbackRate.value=speed;
      src.connect(input);sources.add(src);
      src.onended=()=>{src.disconnect();sources.delete(src)};
      src.start(start+(cursor+cue.delay)/RATE/speed);
      cursor+=n;
    }
    return cursor<cue.frames;
  }
  return queue;
}
