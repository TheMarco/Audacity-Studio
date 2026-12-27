import {finiteSamples} from './wav.js';

// A rendered chain runs on the source before timeline cuts, automation and
// mix controls. Both versions stay playable, even with a missing processor.
// The engine's VST3 identifier contains a machine-specific module path and
// a portable class ID. A single module can provide several different effects.
function classID(id){
  return id?.startsWith('vst3:') ? /;([0-9a-f]{32})$/i.exec(id)?.[1].toUpperCase() : undefined;
}
export function sameProcessor(id,entry){
  if(entry.id===id)return true;
  const uid=classID(id);
  return !!uid&&entry.family==='VST3'&&classID(entry.id)===uid;
}
export function resolveProcessor(id,catalog){
  const exact=catalog.find(e=>e.id===id);
  if(exact)return exact;
  const matches=catalog.filter(e=>sameProcessor(id,e));
  return matches.length===1?matches[0]:null;
}

export function validSourceFX(fx){
  return fx===undefined||!!fx&&typeof fx.bypass==='boolean'&&Array.isArray(fx.slots)&&
    fx.slots.length>0&&fx.slots.length<=16&&fx.slots.every(slot=>
      !!slot&&typeof slot.id==='string'&&slot.id.length>0&&typeof slot.name==='string'&&
      typeof slot.bypass==='boolean'&&!!slot.params&&typeof slot.params==='object'&&
      !Array.isArray(slot.params)&&Object.values(slot.params).every(v=>
        ['boolean','string'].includes(typeof v)||Number.isFinite(v)));
}
export const original=t=>t.sourceFX&&!t.sourceFX.bypass?t.alternate:t.channels;
export function swapSource(t){
  return {...t,channels:t.alternate,alternate:t.channels,sourceFX:{...t.sourceFX,bypass:!t.sourceFX.bypass}};
}
export function flatten(t,restore=false){
  const {alternate,sourceFX,...clean}=t;
  return {...clean,channels:restore?original(t):t.channels};
}
export function checkLength(source,result){
  if(!Array.isArray(result)||result.length!==source.length||
     result.some(ch=>ch.length!==source[0].length||!finiteSamples(ch)))
    throw Error('Source FX must preserve length and channels. Use Effects for edits that change duration.');
  return result;
}
export async function processSlots(source,slots,process){
  let samples=source;
  for(const slot of slots){
    if(!slot.bypass)samples=checkLength(source,await process(samples,slot));
  }
  return samples;
}
export function freeze(t,slots,rendered){
  if(!slots.length)return flatten(t,true);
  const sourceFX={slots,bypass:false};
  if(!validSourceFX(sourceFX))throw Error('Check your source effects.');
  const dry=original(t);
  return {...t,sourceFX,alternate:dry,channels:checkLength(dry,rendered)};
}
export const frozenHint='Choose Source FX in the track inspector and keep the current sound or restore the original before editing samples.';
