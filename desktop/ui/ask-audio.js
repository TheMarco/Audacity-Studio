// Help runs in the editor. Only an opted-in highlight uses the Hub command.
import {createGuide} from './neuralHelp/guide.js';

const targets={
  import:'#add', waveform:'#wave', editor:'#rows .clip.selected', play:'#play',
  gain:'#rows .featured [data-ranges=gain]', silence:'#rows .featured [data-ranges=gain]',
  multi:'#multi', undo:'#undo', redo:'#redo', home:'#home', stop:'#stop', record:'#rec',
  export:'#export', save:'#save', split:'#split', remove:'#remove', zoom:'#plus', fit:'#fit',
  restore:'#restore', inspector:'#inspect', tools:'#hardware', loop:'#loop', help:'#ask-audio',
  level:'#rows .featured .channel input[type=range]', mix:'#rows .featured .channel .mute',
};

export function addAudioGuide(invoke){
  const help=createGuide({
    editor:'Audacity Studio',
    hub:request=>invoke('hub_help',{request}),
    manual:request=>invoke('guide_query',{request}),
    resolve(name){
      // Once the inspector opens, keep the Source FX action clear of the tip.
      if(name==='inspector'){
        const source=document.getElementById('track-source');
        if(source?.getClientRects().length)return source;
      }
      return document.querySelector(targets[name]) ??
        (name==='editor'?document.getElementById('view'):null);
    },
  });
  const ask=document.getElementById('ask-audio');
  ask.onclick=()=>help.open();
  ask.hidden=false;
  return help;
}
