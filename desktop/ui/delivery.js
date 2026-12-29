import {RATE,duration,mixDuration} from './session.js';
import {openWavSource} from './wav.js';

export const rates=[8000,11025,16000,22050,24000,32000,44100,48000,88200,96000,176400,192000];
export const defaultPreset={format:'wav',scope:'session',rate:RATE,channels:2,depth:24,pattern:'{project} - {scope}'};
const key='studio.export.v1';
export function deliverySettings(){
  try {
    const raw=localStorage.getItem(key);
    if(raw===null)return {presets:new Map()};
    const data=JSON.parse(raw);
    if(Array.isArray(data?.presets)&&data.presets.every(entry=>
      Array.isArray(entry)&&entry.length===2&&typeof entry[0]==='string'&&
      typeof entry[1]?.format==='string')){
      const presets=new Map(data.presets);
      if(presets.size===data.presets.length)return {last:data.last,presets};
    }
  }catch{}
  // Let the export form open with defaults, but never save that fallback
  // over a collection that couldn't be loaded.
  return {presets:new Map(),problem:'Could not read saved export presets. No settings were changed.'};
}
export function storeSettings(settings){
  if(settings.problem)throw Error(settings.problem);
  localStorage.setItem(key,JSON.stringify({last:settings.last,presets:[...settings.presets]}));
}

export function fileStem(name){
  let text=String(name).replace(/[\\/:*?"<>|\u0000-\u001f]/g,'-').replace(/^[.\s]+|[.\s]+$/g,'');
  // Windows treats these as device names even with an extension (e.g. AUX.wav).
  if(/^(?:con|prn|aux|nul|(?:com|lpt)[1-9¹²³]) *(?:\.|$)/i.test(text))text='_'+text;
  const stem=Array.from(text).slice(0,140);
  while(new TextEncoder().encode(stem.join('')).length>200)stem.pop();
  return stem.join('').replace(/[.\s]+$/g,'')||'Mix';
}
export function suggested(preset,project,track,label){
  const tokens={project:project.replace(/\.(asdp|aup3|aup4)$/i,''),track,scope:label,rate:preset.rate};
  const ext=preset.scope==='stems'?'zip':preset.format;
  return fileStem(preset.pattern.replace(/\{(project|track|scope|rate)\}/g,(_,id)=>tokens[id]))+'.'+ext;
}
export function validatePreset(preset,codecs){
  const {scope,format,rate,channels,depth,pattern}=preset;
  if(!codecs.includes(format))throw Error('The requested '+format+' encoder is unavailable. Choose a supported format.');
  if(!['session','time','track','edited','stems'].includes(scope)
    ||!rates.includes(rate)||![1,2].includes(channels)||typeof pattern!=='string'||!pattern.trim()
    ||!['float',16,24].includes(depth))throw Error('Check the output settings and filename.');
  if(format!=='wav'&&(rate!==RATE||scope==='stems')||format==='flac'&&depth==='float'
    ||scope==='stems'&&channels!==2||format==='aup3'&&scope!=='session')
    throw Error('This format cannot use the requested settings. Choose another format.');
  return preset;
}

export async function sourceInfo(file){
  if(!/\.(wav|wave|bwf|rf64|bw64)$/i.test(file.name))return;
  try{
    const {sampleRate}=await openWavSource(file,32);
    return sampleRate;
  }catch{return undefined}
}
export function editedCopy(track,formats){
  const ext=track.clips[0]?.sourceName?.split('.').pop()?.toLowerCase();
  const requested=ext==='wave'?'wav':ext;
  const format=formats.includes(requested)&&requested!=='aup3'?requested:'wav';
  const rate=format==='wav'&&rates.includes(track.sourceRate)?track.sourceRate:RATE;
  const warnings=[];
  if(requested&&requested!==format)warnings.push('The '+requested.toUpperCase()+' encoder is unavailable. Review the WAV settings.');
  if(track.sourceRate&&track.sourceRate!==rate)warnings.push('Source rate unavailable. Review the output rate.');
  if(!track.sourceRate)warnings.push('Source rate unknown. Output starts at 48 kHz.');
  return {preset:{...defaultPreset,scope:'edited',format,rate,channels:track.channels.length,pattern:'{track} - Edited'},warning:warnings.join(' ')};
}

// Resolve scope at the time of the command. Presets never hold a selection,
// objects from a previous session or a destination to overwrite.
export function resolveDelivery(preset,{tracks,track,clip,range,title,buses=[]}){
  const scope=preset.scope;
  if(scope==='time'&&(!range||!clip||range.end<=range.start))throw Error('Select a time range to use this preset.');
  if(['track','edited'].includes(scope)&&!track?.clips.length)throw Error('Choose a track with audio.');
  const single=scope==='track'||scope==='edited';
  const sources=single?[{...track,mute:false,solo:false}]:tracks;
  const frame=scope==='time'?clip.at+range.start:scope==='edited'?Math.min(...track.clips.map(c=>c.at)):0;
  const until=scope==='time'?clip.at+range.end:single||scope==='stems'||preset.format==='aup3'?duration(sources,buses):mixDuration(tracks,buses);
  const label=({session:'Mix',time:'Selection',track:track?.name,edited:'Edited',stems:'Stems'})[scope];
  return {sources,frame,until,name:suggested(preset,title,track?.name??'Track',label)};
}

export function presetControls(get,apply,say){
  const el=id=>document.querySelector('#'+id);
  const list=el('delivery-presets'),name=el('delivery-name');
  function sync(){
    const {presets}=deliverySettings();
    list.replaceChildren(new Option('Output presets…',''));
    for(const key of [...presets.keys()].sort())list.add(new Option(key,key));
    list.value=presets.has(name.value)?name.value:'';
    el('delivery-remove').disabled=!list.value;
    el('delivery-save').textContent=list.value?'Update':'Save';
  }
  list.onchange=()=>{
    const preset=deliverySettings().presets.get(list.value);
    name.value=list.value;
    if(preset)try{apply(preset);say('')}catch(e){say(e.message)}
    sync();
  };
  name.oninput=sync;
  el('delivery-save').onclick=()=>{
    try{
      name.value=name.value.trim();
      if(!name.value)throw Error('Enter a name for these settings.');
      const data=deliverySettings();
      data.presets.set(name.value,get());storeSettings(data);sync();say('Saved '+name.value);
    }catch(e){say(e.message)}
  };
  el('delivery-remove').onclick=()=>{
    try{
      const data=deliverySettings();data.presets.delete(list.value);storeSettings(data);name.value='';sync();say('Preset removed.');
    }catch(e){say(e.message)}
  };
  return sync;
}
