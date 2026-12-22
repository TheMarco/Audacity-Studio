import {RATE,makeTrack} from './session.js';

// Original 8-bar demo. No downloads or bundled sample library required.
export function demo() {
  const tracks=['Glass keys','Sub bass','Kick & snare','High hats'].map(name=>
    makeTrack(name,[new Float32Array(RATE*16)]));
  const [keys,bass,kit,hats]=tracks.map(t=>t.channels[0]);
  const tau=2*Math.PI;
  const note=n=>440*2**((n-69)/12);
  const chords=[[50,53,57,60],[46,50,53,57],[41,48,52,57],[48,52,55,62]];
  let seed=17;
  for(let i=0;i<keys.length;i++) {
    const t=i/RATE;
    const chord=chords[Math.floor(t/2)%4];
    const p=t%.5, q=t%.25;
    const end=Math.min(1,(16-t)*3);
    const envelope=Math.min(1,150*p,80*(.5-p))*end;
    const freq=note(chord[Math.floor(t*2)%4]+12);
    keys[i]=.34*Math.sin(tau*freq*p+.9*Math.exp(-15*p)*Math.sin(tau*freq*2*p))*Math.exp(-6*p)*envelope;
    bass[i]=.36*Math.sin(tau*note(chord[0]-12)*p)*Math.exp(-2*p)*envelope;
    seed=(Math.imul(seed,1664525)+1013904223)>>>0;
    const noise=seed/2147483648-1;
    kit[i]=(.55*Math.sin(tau*(47*p+1.35*(1-Math.exp(-70*p))))*Math.exp(-14*p)
      +(t%1>.5?.27*noise*Math.exp(-19*p):0))*end;
    hats[i]=noise*(p>.25?.18:.044)*Math.exp(-44*q)*end;
  }
  return tracks;
}
