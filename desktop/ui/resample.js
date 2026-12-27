// A message task leaves room for input and transport timers even when an
// export is running in a background window with throttled setTimeout.
export function yieldToEditor(){
  return new Promise(resolve=>{
    const {port1,port2}=new MessageChannel();
    port1.onmessage=()=>{port1.close();port2.close();resolve()};
    port2.postMessage(null);
  });
}

// Offline conversion for PCM input and Web Audio mixdowns. Playback-rate
// interpolation can alias on export, and decodeAudioData truncates durations
// to a whole number of output frames. Keep both edges on the project grid.
export async function resample(channels,from,to){
  const converter=sampleConverter(channels[0].length,from,to);
  if(!converter)return channels;
  const result=channels.map(()=>new Float32Array(converter.length));
  await converter.write(channels,result,0,converter.length,0);
  return result;
}

// Use absolute output indices even when reading a WAV in blocks. Rounding
// each block independently shifts the phase and can lose the last frame.
export function sampleConverter(frames,from,to){
  if(![from,to].every(hz=>Number.isInteger(hz)&&hz>=3000&&hz<=384000))
    throw Error('Invalid sample rate');
  if(from===to)return null;
  const length=Math.max(1,Math.round(frames*to/from));

  // Blackman-windowed sinc, as in the native mixer. Widen the kernel for
  // high-rate imports so the transition band scales with the output rate.
  const scale=Math.min(1,to/from);
  const half=Math.ceil(64/scale), cutoff=.94*scale;
  let a=from,b=to;
  while(b)[a,b]=[b,a%b];
  const step=from/a, period=to/a;
  // Standard rates use exact integer phases. For unusual rates interpolate
  // adjacent kernels to bound memory even if the rates are coprime.
  const phases=Math.min(512,period);
  const kernels=Array.from({length:phases+1},(_,p)=>{
    const taps=new Float32Array(2*half);
    let sum=0;
    for(let i=0;i<taps.length;i++){
      const x=Math.PI*(i-half+1-p/phases);
      const window=.42+.5*Math.cos(x/half)+.08*Math.cos(2*x/half);
      taps[i]=window*(x===0?cutoff:Math.sin(x*cutoff)/x);
      sum+=taps[i];
    }
    for(let i=0;i<taps.length;i++)taps[i]/=sum;
    return taps;
  });

  // A window includes the filter's left and right context. Only the true
  // recording edges get zero padding.
  function windowFor(first,limit){
    const start=Math.max(0,Math.floor(first*step/period)-half+1);
    const end=Math.min(frames,Math.floor((limit-1)*step/period)+half+1);
    return {start,count:end-start};
  }
  async function write(channels,result,first,limit,offset){
    let lastYield=performance.now();
    for(let c=0;c<channels.length;c++){
      const src=channels[c],dest=result[c];
      for(let i=first;i<limit;i++){
        const index=Math.floor(i*step/period);
        const phase=(i*step-index*period)*phases/period;
        const p=Math.floor(phase), frac=phase-p;
        const taps=kernels[p];
        // Center the filter on the exact input time. Outside the source is
        // silence, with no filter delay or extra tail added to the clip.
        const base=index-half+1-offset;
        const begin=Math.max(0,-base), end=Math.min(taps.length,frames-offset-base);
        let value=0;
        for(let k=begin;k<end;k++)value+=src[base+k]*taps[k];
        if(frac){
          const next=kernels[p+1];
          let other=0;
          for(let k=begin;k<end;k++)other+=src[base+k]*next[k];
          value+=frac*(other-value);
        }
        dest[i]=value;
        if((i&4095)===4095&&performance.now()-lastYield>=12){
          await yieldToEditor();
          lastYield=performance.now();
        }
      }
    }
  }
  return {length,windowFor,write};
}
