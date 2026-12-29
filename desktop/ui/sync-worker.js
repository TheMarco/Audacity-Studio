import {matchChannels} from './wave-sync.js';
self.onmessage=({data})=>{
  try{postMessage(matchChannels(data[0],data[1]))}
  catch(e){postMessage({error:e.message})}
};
