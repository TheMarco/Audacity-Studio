import {audio,graph} from './audio.js';
import {nativePlay} from './native-audio.js';
import {RATE} from './session.js';
import {automation,commitPass,emptyBus,emptyRoute,leadsTo,readPoint,removeBus,validRouting,writePoint} from './routing.js';

const el=id=>document.getElementById(id);
const set=(id,text)=>el(id).textContent=text;
const pressed=(btn,v)=>btn.setAttribute('aria-pressed',String(v));
const db=v=>v.toFixed(1)+' dB';
const percent=v=>Math.round(v*100)+'%';
function make(tag,text='',cls=''){
  const node=document.createElement(tag);
  node.textContent=text;node.className=cls;return node;
}
function button(name,action,label=name){
  const b=make('button',name);
  b.onclick=action;b.title=label;b.setAttribute('aria-label',label);
  return b;
}
function menu(label,list,value,change){
  const m=make('select');
  m.setAttribute('aria-label',label);
  for(const [name,id] of list)m.add(new Option(name,id));
  m.value=value;
  m.onchange=()=>change(Number(m.value));
  return m;
}
function slider(label,from,until,initial,fmt,update){
  const s=make('input'),out=make('output',fmt(initial));
  s.type='range';s.min=from;s.max=until;s.step=.01;s.value=initial;
  s.setAttribute('aria-label',label);
  s.oninput=()=>{out.textContent=fmt(+s.value);update(+s.value)};
  s.ondblclick=()=>{s.value=initial;s.oninput()};
  return [s,out];
}

export async function mixDesk({tracks,buses,master,tab,trackIndex,dialog,frame,until,native,options}){
  const root=el('mix-desk'),canvas=el('auto-plot'),control=el('auto-control');
  const lanes=tracks.map(t=>structuredClone(t.route??emptyRoute()));
  const config=structuredClone(buses);
  const from=frame/RATE,to=Math.max(from+.001,until/RATE);
  let stream,request=0,raf,starting=false,head=from;
  let index=Math.max(0,trackIndex),key='pan',armed=false,pass=[],focus=-1;
  const route=()=>lanes[index],points=()=>route()[key];
  const fallback=()=>key==='pan'?tracks[index]?.pan??0:0;
  const mode=()=>el('auto-mode').value;
  const live=()=>!!stream||starting;
  const meters=[];
  const meterData=new Float32Array(512);
  const plan=()=>tracks.map((t,i)=>{
    const {route,...copy}=t;
    const r=lanes[i];
    if(r.output||r.sends.length||r.pan.length||r.trim.length||r.space.length)copy.route=r;
    return copy;
  });
  function tabView(v){
    tab=tracks.length?v:'buses';
    el('bus-page').hidden=tab!=='buses';
    el('auto-page').hidden=tab==='buses';
    pressed(el('bus-tab'),tab==='buses');pressed(el('auto-tab'),tab!=='buses');
    focus=-1;armed=false;
    updateView();
  }
  function build(){
    const list=el('bus-list'),rows=el('routes');
    list.replaceChildren();rows.replaceChildren();meters.length=0;
    const choices=skip=>config.filter(b=>!skip(b)).map(b=>[b.name,b.id]);
    const output=(target,skip)=>menu('Output',[['Main mix',0],...choices(skip)],target.output,id=>{target.output=id;build()});
    for(const [i,b] of config.entries()){
      const row=make('div','','route-row'),name=make('input'),meter=make('meter');
      meter.value=0;meter.max=1;meter.high=.94;meter.optimum=.65;
      meter.setAttribute('aria-label','Bus peak');meters.push(meter);
      name.type='text';name.value=b.name;name.maxLength=80;name.setAttribute('aria-label','Bus name');
      name.oninput=()=>{
        b.name=name.value;
        for(const opt of root.querySelectorAll('#bus-page select option')){
          if(opt.value===String(b.id)&&opt.parentElement.getAttribute('aria-label')!=='Send source')opt.textContent=b.name;
        }
        for(const s of root.querySelectorAll('[data-return="'+b.id+'"]'))s.textContent='↳ '+b.name;
        updateView();
      };
      const adjust=k=>stream?.update(tracks.length+i,k,Number(b[k]));
      function toggle(k){
        const btn=button(k==='mute'?'M':'S',()=>{b[k]=!b[k];pressed(btn,b[k]);adjust(k)},k==='mute'?'Mute bus':'Solo bus');
        btn.className='bus-'+k;btn.dataset.live='1';pressed(btn,b[k]);return btn;
      }
      const gain=slider('Bus gain',-60,12,b.gain,db,v=>{b.gain=v;adjust('gain')});
      gain[0].dataset.live='1';
      row.append(name,output(b,s=>leadsTo(config,s.id,b.id)),toggle('mute'),toggle('solo'),...gain,
        button('×',()=>{removeBus(config,lanes,b.id);build()},'Remove bus and sends, route direct outputs to Main'));
      const bottom=make('div','','send-row');
      if(b.room){
        bottom.append(make('span','Room'),
          ...slider('Room mix',0,1,b.room.mix,percent,v=>b.room.mix=v),
          ...slider('Room decay',.1,20,b.room.decay,x=>x.toFixed(2)+' s',v=>b.room.decay=v));
      }
      bottom.append(make('span','','spacer'),meter);row.append(bottom);list.append(row);
    }
    for(const [i,t] of tracks.entries()){
      const r=lanes[i],row=make('div','','route-row');
      const destinations=choices(b=>r.output===b.id||r.sends.some(s=>s.bus===b.id));
      const add=menu('Add send',[['Add send…',0],...destinations],0,id=>{
        if(!id)return;
        r.sends.push({bus:id,pre:false,gain:-12});build();
      });
      add.disabled=!destinations.length;add.dataset.empty=destinations.length?'0':'1';
      row.append(make('strong',t.name,'track-label'),output(r,b=>r.sends.some(s=>s.bus===b.id)),add,
        make('span','','spacer'),button('Automation',()=>{index=i;tabView('automation')}));
      for(const send of r.sends){
        const sub=make('div','','send-row');
        const label=make('span','↳ '+config.find(b=>b.id===send.bus).name,'track-label');
        label.dataset.return=send.bus;
        sub.append(label,menu('Send source',[['Pre-fader',1],['Post-fader',0]],Number(send.pre),v=>send.pre=!!v),
          ...slider('Send level',-60,12,send.gain,db,v=>send.gain=v),
          button('×',()=>{r.sends=r.sends.filter(s=>s!==send);build()},'Remove send'));
        row.append(sub);
      }
      rows.append(row);
    }
    updateView();
  }
  function add(wet){
    let id=1;
    while(config.some(b=>b.id===id))id++;
    config.push(emptyBus(id,wet));
    build();
    el('bus-list').lastChild.querySelector('input').select();
  }
  function updateView(){
    const active=live();
    for(const node of root.querySelectorAll('#bus-page :is(button,select,input)')){
      node.disabled=!!(active&&!node.dataset.live||node.dataset.empty==='1');
    }
    const valid=validRouting(config,plan());
    el('bus-play').disabled=starting||!active&&(!valid||until<=frame);
    el('bus-apply').disabled=starting||!valid;
    set('bus-play',starting?'Starting…':stream?'Stop':'Play mix');
    set('mix-time',from.toFixed(3)+' to '+to.toFixed(3)+' s');
    el('bus-tab').disabled=active;
    el('auto-tab').disabled=active||!tracks.length;
    el('add-bus').disabled=el('add-room').disabled=active||config.length>=32;
    if(!valid)set('bus-message','Check the bus names, sends and outputs.');
    else if(!active)set('bus-message','');
    if(tab==='buses')return;
    for(const id of ['auto-track','auto-param','auto-mode','auto-clear'])el(id).disabled=active;
    el('auto-track').value=index;
    el('auto-arm').disabled=active||mode()==='Read';pressed(el('auto-arm'),armed);
    set('auto-help',mode()==='Read'?'Click to add a point. Drag a point to change timing and level. Select a timeline range before opening Mixer to zoom in.':
      mode()==='Touch'?'Arm, play and move the slider. Release to return to the existing curve.':
        'Arm, play and move the slider. The last value holds until you stop.');
    control.min=automation[key].min;control.max=automation[key].max;
    draw();
  }
  function coord(t,v){
    const {min,max}=automation[key];
    return [16+1408*(t-from)/(to-from),16+396*(max-v)/(max-min)];
  }
  function draw(){
    if(tab!=='automation')return;
    const ctx=canvas.getContext('2d'),line=points();
    ctx.clearRect(0,0,1440,428);ctx.lineWidth=2;
    ctx.strokeStyle='#343943';ctx.beginPath();
    for(let i=0;i<5;i++){ctx.moveTo(16,16+99*i);ctx.lineTo(1424,16+99*i)}
    ctx.stroke();
    ctx.strokeStyle='#48c5ba';ctx.lineWidth=3;
    ctx.beginPath();ctx.moveTo(...coord(from,readPoint(line,from,fallback())));
    line.forEach(([t,v],i)=>{
      if(t<from||t>to)return;
      const [x,y]=coord(t,v);ctx.lineTo(x,y);
      ctx.fillStyle=i===focus?'#ffbf62':'#72dfce';ctx.fillRect(x-8,y-8,16,16);
    });
    ctx.lineTo(...coord(to,readPoint(line,to,fallback())));ctx.stroke();
    if(stream){
      ctx.strokeStyle='#ff6d6b';ctx.beginPath();
      const x=coord(head,0)[0];ctx.moveTo(x,0);ctx.lineTo(x,428);
      if(pass.length){
        ctx.moveTo(...coord(...pass[0]));
        for(const p of pass)ctx.lineTo(...coord(...p));
        ctx.lineTo(...coord(head,pass.at(-1)[1]));
      }
      ctx.stroke();
    }
    const cursor=stream?head:line[focus]?.[0]??from;
    const v=pass.at(-1)?.[1]??readPoint(line,cursor,fallback());
    set('auto-time',cursor.toFixed(3)+' s');
    set('auto-count',line.length+' points');
    set('auto-readout',key==='trim'?db(v):key==='space'?percent(v):
      Math.abs(v)<.005?'Center':Math.round(100*Math.abs(v))+(v<0?' L':' R'));
    control.disabled=live()?!stream||!armed:focus<0;
    if(!control.disabled||!pass.length)control.value=v;
    el('auto-delete').disabled=live()||focus<0;
  }
  function move(event,initial){
    if(live()||!initial&&!canvas.hasPointerCapture(event.pointerId))return;
    const box=canvas.getBoundingClientRect(),x=(event.clientX-box.left)*1440/box.width,y=(event.clientY-box.top)*428/box.height;
    const {min,max}=automation[key],line=points();
    let t=from+(to-from)*Math.max(0,Math.min(1,(x-16)/1408));
    const v=max-(max-min)*Math.max(0,Math.min(1,(y-16)/396));
    if(initial){
      canvas.setPointerCapture(event.pointerId);
      focus=line.findIndex(([time,value])=>{
        const [a,b]=coord(time,value);
        return time>=from&&time<=to&&(Math.hypot(x-a,y-b)<22||Math.abs(time-t)<.000001);
      });
      if(focus<0){
        focus=line.findIndex(p=>p[0]>t);if(focus<0)focus=line.length;
        line.splice(focus,0,[t,v]);
      }
    }else if(focus>=0){
      if(focus)t=Math.max(t,line[focus-1][0]+.000001);
      if(focus+1<line.length)t=Math.min(t,line[focus+1][0]-.000001);
      line[focus]=[t,v];
    }
    draw();
  }
  function release(){
    if(!pass.length)return;
    route()[key]=commitPass(points(),pass,head,fallback());
    stream?.update(index,'write-'+key,-1000);
    pass=[];focus=-1;
  }
  function stop(){
    ++request;starting=false;
    cancelAnimationFrame(raf);
    release();
    const s=stream;stream=null;
    if(s)s.stop()?.catch(err=>set('bus-message',String(err)));
    meters.forEach(m=>m.value=0);
    updateView();
  }
  function tick(){
    if(!stream)return;
    const elapsed=stream.native?stream.elapsed/RATE:Math.max(0,stream.ctx.currentTime-stream.start);
    head=Math.min(to,from+elapsed);
    if(head>=to){stop();return}
    for(const [i,m] of meters.entries()){
      let peak=m.value*.85;
      for(const tap of stream.busMeters[i]){
        tap.getFloatTimeDomainData(meterData);
        for(const x of meterData)peak=Math.max(peak,Math.abs(x));
      }
      m.value=peak;
    }
    draw();raf=requestAnimationFrame(tick);
  }
  async function play(){
    if(live()){stop();return}
    const token=++request;
    const fail=error=>{if(token===request){stop();set('bus-message',String(error))}};
    try{
      starting=true;head=from;updateView();
      const source=plan();
      if(armed&&tab==='automation'&&!points().length)
        source[index].route={...lanes[index],[key]:[[0,fallback()]]};
      const s=native?await nativePlay(source,frame,until,options,false,()=>token!==request,fail,master,config)
        :graph(await audio(),source,frame,options,false,until,master,0,config);
      if(token!==request){await s?.stop();return}
      stream=s;starting=false;updateView();tick();
    }catch(error){fail(error)}
  }
  el('auto-track').replaceChildren(...tracks.map((t,i)=>new Option(t.name,i)));
  el('auto-param').replaceChildren(...Object.entries(automation).map(([k,p])=>new Option(p.title,k)));
  el('auto-mode').value='Read';
  el('auto-mode').onchange=()=>{armed=false;updateView()};
  el('auto-arm').onclick=()=>{armed=!armed;updateView()};
  el('auto-track').onchange=e=>{index=+e.target.value;focus=-1;armed=false;updateView()};
  el('auto-param').onchange=e=>{key=e.target.value;focus=-1;armed=false;updateView()};
  canvas.onpointerdown=e=>move(e,true);
  canvas.onpointermove=e=>move(e,false);
  el('auto-delete').onclick=()=>{if(focus>=0)points().splice(focus,1);focus=-1;draw()};
  el('auto-clear').onclick=()=>{route()[key]=[];focus=-1;draw()};
  control.oninput=()=>{
    if(live()){
      if(!armed||!stream)return;
      writePoint(pass,head,+control.value);
      stream.update(index,'write-'+key,+control.value);
    }else if(focus>=0)points()[focus][1]=+control.value;
    draw();
  };
  control.onchange=control.onpointercancel=control.onblur=()=>{if(mode()==='Touch')release()};
  el('bus-tab').onclick=()=>tabView('buses');
  el('auto-tab').onclick=()=>tabView('automation');
  el('add-bus').onclick=()=>add(false);
  el('add-room').onclick=()=>add(true);
  el('bus-play').onclick=play;
  el('bus-cancel').onclick=()=>root.close();
  el('bus-apply').onclick=()=>{
    stop();
    if(validRouting(config,plan()))root.close('apply');
  };
  tabView(tab);build();
  try{
    if(await dialog('#mix-desk')!=='apply')return;
    const output=plan();
    if(JSON.stringify([config,lanes])===JSON.stringify([buses,tracks.map(t=>t.route??emptyRoute())]))return;
    return {tracks:output,buses:config};
  }finally{stop()}
}
