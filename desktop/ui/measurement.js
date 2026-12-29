import {RATE} from './session.js';
import {decodeWav} from './wav.js';
import {render} from './audio.js';
import {job} from './engine.js';
import {chooseFiles} from './recent.js';
import {node} from './render-queue.js';
import {fileStem} from './delivery.js';
import {saveParts} from './document.js';

export function channelStats(samples){
  if(!samples.length)throw Error('Select some audio.');
  let min=Infinity,max=-Infinity,minAt=0,maxAt=0,peak=-1,peakAt=0,clipped=0,sum=0,power=0;
  for(let i=0;i<samples.length;i++){
    const x=samples[i],v=Math.abs(x);
    if(!Number.isFinite(v))throw Error('Invalid audio sample.');
    if(x<min){min=x;minAt=i}
    if(x>max){max=x;maxAt=i}
    if(v>peak){peak=v;peakAt=i}
    if(v>=1)clipped++;
    sum+=x;power+=x*x;
  }
  return {min,max,peak,minAt,maxAt,peakAt,clipped,dc:sum/samples.length,rms:Math.sqrt(power/samples.length)};
}

export async function statisticsView({track,clip,range,master,buses,dialog}){
  if(!clip)throw Error('Choose a clip or waveform selection.');
  const first=range?.start??0,count=(range?.end??clip.frames)-first,frame=clip.at+first;
  const el=id=>document.getElementById('stats-'+id);
  const mode=el('mode'),result=el('results'),copy=el('copy');
  let jump,sequence=0;
  mode.value='raw';
  async function draw(){
    const run=++sequence;
    result.replaceChildren();copy.disabled=true;
    el('summary').textContent='Measuring…';
    try{
      const channels=mode.value==='raw'
        ?track.channels.map(ch=>ch.subarray(clip.start+first,clip.start+first+count))
        :decodeWav((await render([{...track,mute:false,solo:false}],'float',{frame,until:frame+count,master,buses,allowSilence:true})).bytes).channels;
      if(run!==sequence)return;
      const table=node('table'),head=node('tr');
      const fields=['Channel','Minimum','Maximum','Peak','RMS','DC','Clipped'];
      for(const key of fields)head.append(node('th',key));
      table.append(head);
      const lines=[track.name+'\t'+mode.selectedOptions[0].textContent+'\tStart frame\t'+frame+'\tFrames\t'+count+'\tHz\t'+RATE,
        'Channel\tMinimum\tAt\tMaximum\tAt\tPeak\tAt\tRMS\tDC\tClipped'];
      channels.forEach((samples,i)=>{
        const m=channelStats(samples),line=node('tr'),label=channels.length===1?'Mono':i?'Right':'Left';
        lines.push([label,m.min,m.minAt,m.max,m.maxAt,m.peak,m.peakAt,m.rms,m.dc,m.clipped].join('\t'));
        line.append(node('th',label));
        for(const key of ['min','max','peak']){
          const cell=node('td'),b=node('button',m[key].toFixed(6)),index=m[key+'At'];
          b.dataset.stat=key;b.append(node('small','at '+index));
          b.onclick=()=>{jump=frame+index;el('dialog').close()};
          cell.append(b);line.append(cell);
        }
        line.append(node('td',m.rms.toFixed(6)),node('td',m.dc.toFixed(6)),node('td',m.clipped));
        table.append(line);
      });
      result.replaceChildren(table);
      el('summary').textContent=track.name+' · '+count+' samples · '+RATE+' Hz · Start '+frame;
      copy.disabled=false;
      copy.onclick=async()=>{
        try{await navigator.clipboard.writeText(lines.join('\n'));el('summary').textContent='Report copied';}
        catch{const area=node('textarea');area.value=lines.join('\n');result.append(area);area.select();document.execCommand('copy')}
      };
    }catch(e){if(run===sequence)el('summary').textContent=e.message}
  }
  el('close').onclick=()=>el('dialog').close();
  mode.onchange=draw;draw();await dialog('#stats-dialog');sequence++;return jump;
}

export function matchCSV(items,target,ceiling){
  const quote=x=>'"'+String(x??'').replaceAll('"','""')+'"';
  const rows=items.map(({file,name,error,report:m})=>[file.webkitRelativePath||file.name,m?.written?name:'',m?.format,m?.rate,m?.channels,target,ceiling,
    m?.sourceLufs??m?.lufs,m?.lufs,m?.truePeak,error||m?.warning||(m?.written?'Verified':m?'Measured':'Pending')].map(quote).join(','));
  return ['Source,Copy,Format,Hz,Channels,Target LUFS,Limit dBTP,Source LUFS,Measured LUFS,Measured dBTP,Status',...rows].join('\r\n')+'\r\n';
}

export async function matchView(dialog){
  const el=id=>document.getElementById('match-'+id),invoke=globalThis.__TAURI__.core.invoke;
  let items=[],busy=false,stop=false,lastMatch=false;
  const notice=text=>el('notice').textContent=text;
  const target=()=>el('target').valueAsNumber,ceiling=()=>el('ceiling').valueAsNumber;
  function draw(){
    for(const key of ['clear','add','folder','close','scan','csv','write','retry'])el(key).disabled=busy||(!items.length&&['scan','csv','write'].includes(key));
    el('stop').hidden=!busy;el('retry').hidden=!items.some(r=>r.error);
    el('target').disabled=el('ceiling').disabled=busy||items.some(i=>i.report?.written);
    el('files-list').replaceChildren(...items.map(({file,error,report:m,name})=>{
      const row=node('div',undefined,'match-file');
      const title=node('span',file.webkitRelativePath||file.name);
      if(m)title.append(node('small',m.format+' · '+m.rate+' Hz · '+m.channels+' ch'));
      const readout=m?(m.signal?m.lufs.toFixed(1)+' LUFS · '+m.truePeak.toFixed(2)+' dBTP':'Below gate'):'';
      const label=error||m?.warning||(m?.written?'Verified':m?'Measured':'Pending');
      row.append(title,node('span',readout),node('span',label,error||m?.warning?'warning':''));
      if(m?.written)row.title=name;
      return row;
    }));
  }
  function add(files){
    const taken=new Set(items.map(i=>i.name.toLowerCase()));
    for(const file of files){
      if(!/\.(wav|wave|aif|aiff|flac|mp3|ogg|opus|w64|caf|au)$/i.test(file.name))continue;
      const stem=fileStem(file.name.replace(/\.[^.]+$/,''))+' - Matched';
      let n=1,name=stem+'.wav';
      while(taken.has(name.toLowerCase()))name=stem+' '+(++n)+'.wav';
      taken.add(name.toLowerCase());items.push({file,name});
    }
    notice(items.length+(items.length===1?' file. ':' files. ')+'Choose a new output folder to avoid collisions.');draw();
  }
  async function run(match,retry=false){
    if(busy)return;
    if(!Number.isFinite(target())||!Number.isFinite(ceiling())||!el('target').checkValidity()||!el('ceiling').checkValidity())
      return notice('Choose a target between −60 and −5 LUFS and a peak limit from −30 to 0 dBTP.');
    busy=true;stop=false;draw();
    try{
      if(match&&!await invoke('delivery_folder',{close:false}))return;
      lastMatch=match;
      for(const [index,item] of items.entries()){
        if(stop)break;
        if(item.report?.written||retry&&!item.error)continue;
        delete item.error;delete item.report;
        notice((index+1)+' of '+items.length+' · '+item.file.name);
        try{
          const extension=item.file.name.split('.').pop().toLowerCase().replace(/^wave$/,'wav');
          const {state,files}=await job({op:match?'match':'measure',target:target(),ceiling:ceiling(),extension},[await item.file.arrayBuffer()]);
          if(state.written){
            if(!files[0]?.byteLength)throw Error('No audio was returned.');
            if(!await saveParts('wav',[new Uint8Array(files[0])],files[0].byteLength,undefined,invoke,item.name,true))
              throw Error('Output was not saved. Retry this file.');
          }
          item.report=state;
        }catch(e){item.error=e.message||String(e)}
        draw();
      }
      notice(items.filter(i=>i.report?.written).length+' saved · '+items.filter(i=>i.error).length+' failed · '+items.filter(i=>i.report?.warning).length+' warnings');
    }catch(e){notice(e.message||String(e))}
    finally{if(match)await invoke('delivery_folder',{close:true}).catch(()=>{});busy=false;draw()}
  }
  el('add').onclick=async()=>{try{add(await chooseFiles(invoke,true))}catch(e){notice(e.message||String(e))}};
  el('folder').onclick=()=>el('picked').click();
  el('picked').onchange=()=>{add([...el('picked').files]);el('picked').value=''};
  el('write').onclick=()=>run(true);
  el('scan').onclick=()=>run(false);
  el('retry').onclick=()=>run(lastMatch,true);
  el('stop').onclick=()=>{stop=true};
  el('clear').onclick=()=>{items=[];notice('');draw()};
  el('csv').onclick=async()=>{
    const data=new TextEncoder().encode(matchCSV(items,target(),ceiling()));
    try{await saveParts('csv',[data],data.length,undefined,invoke,'Loudness.csv')}catch(e){notice(e.message||String(e))}
  };
  el('close').onclick=()=>el('dialog').close();
  el('dialog').oncancel=e=>{if(busy)e.preventDefault()};
  notice('Choose WAV, AIFF, FLAC or another file supported by the audio decoder.');draw();
  await dialog('#match-dialog');
  items=[];
}
