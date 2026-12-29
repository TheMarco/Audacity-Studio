import {leadsTo,readPoint} from './routing.js';
import {room} from './room.js';

const linear=db=>10**(db/20);

export function webBuses(ctx,output,config,monitor,cleanup){
  const main={input:output,entry:output};
  const nodes=new Map([[0,main]]);
  const meters=[];
  const buses=config.map(b=>({...b}));
  if(buses.length){
    // Admit solos at the track-to-bus edge. A selected child must still
    // travel through all of its parents without admitting its siblings.
    main.entry=ctx.createGain();
    main.entry.connect(output);
    for(const b of buses){
      const input=ctx.createGain(),entry=ctx.createGain(),gain=ctx.createGain();
      // Native pre-fader sends duplicate a mono stream to both sides.
      input.channelCount=2;input.channelCountMode='explicit';
      entry.connect(input);
      room(ctx,input,b.room,cleanup).connect(gain);
      nodes.set(b.id,{input,entry,gain});
      if(monitor){
        const splitter=ctx.createChannelSplitter(2);
        gain.connect(splitter);
        meters.push([0,1].map(i=>{
          const meter=ctx.createAnalyser();meter.fftSize=512;
          splitter.connect(meter,i);
          return meter;
        }));
      }
    }
    for(const b of buses)nodes.get(b.id).gain.connect(nodes.get(b.output).input);
  }
  function levels(live=false){
    const solos=buses.filter(b=>b.solo);
    if(!buses.length)return;
    function set(node,value){
      if(live)node.gain.setTargetAtTime(value,ctx.currentTime,.004);
      else node.gain.value=value;
    }
    set(main.entry,solos.length?0:1);
    for(const b of buses){
      const {gain,entry}=nodes.get(b.id);
      set(entry,!solos.length||solos.some(s=>leadsTo(buses,b.id,s.id))?1:0);
      set(gain,b.mute?0:linear(b.gain));
    }
  }
  levels();
  return {
    meters,
    adjust(i,key,value){
      const b=buses[i];
      if(!b||!['gain','mute','solo'].includes(key))return;
      b[key]=value;
      levels(true);
    },
    connect(before,after,route){
      after.connect(nodes.get(route?.output??0).entry);
      for(const send of route?.sends??[]){
        const g=ctx.createGain();g.gain.value=linear(send.gain);
        (send.pre?before:after).connect(g);
        g.connect(nodes.get(send.bus).entry);
      }
    }
  };
}

// Schedule ramps in timeline seconds. A balance control needs an extra
// breakpoint at center. A decibel ramp is exponential in linear amplitude.
export function scheduleLane(params,points,fallback,start,from,speed,fade=0){
  for(const {param,map,exponential,split} of params){
    const initial=map(readPoint(points,from,fallback));
    if(fade)param.setTargetAtTime(initial,start,.012);
    param.setValueAtTime(initial,start+fade);
    let t=from,prev=readPoint(points,from,fallback);
    for(const [time,value] of points??[]){
      if(time<=from)continue;
      const at=start+fade+(time-from)/speed;
      if(split&&value*prev<0){
        const zero=t+(time-t)*(-prev)/(value-prev);
        param.linearRampToValueAtTime(map(0),start+fade+(zero-from)/speed);
      }
      if(exponential)param.exponentialRampToValueAtTime(map(value),at);
      else param.linearRampToValueAtTime(map(value),at);
      t=time;prev=value;
    }
  }
}

export function automationStage(ctx,input,route,cleanup){
  const params={};
  if(route?.space.length){
    input=room(ctx,input,{mix:1,decay:1.5},cleanup,(wet,dry)=>{
      params.space=[{param:wet,map:x=>x},{param:dry,map:x=>1-x}];
    });
  }
  if(route?.trim.length){
    const trim=ctx.createGain();
    input.connect(trim);
    params.trim=[{param:trim.gain,map:linear,exponential:true}];
    input=trim;
  }
  return {params,input};
}
