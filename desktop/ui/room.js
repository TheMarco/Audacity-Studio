// Match the native mixer's parallel damped delays. A Web Audio feedback
// cycle inserts a render quantum on every return in some hosts. Build the
// mono impulse once per context and decay instead, so all taps stay aligned.
const lengths=[1117,1277,1429,1601,1747,1867,2003,2137];
export const validRoom=r=>r===undefined||!!r&&Number.isFinite(r.mix)&&r.mix>=0&&r.mix<=1&&
  Number.isFinite(r.decay)&&r.decay>=.1&&r.decay<=20;

const cache=new WeakMap();
export function roomImpulse(rate,decay){
  const out=new Float32Array(Math.ceil(rate*(decay*1.6+.05)));
  for(const frames of lengths){
    const n=Math.round(frames*rate/48000),ring=new Float32Array(n);
    const feedback=10**(-3*frames/(48000*decay));
    ring[0]=1;
    let damp=0;
    for(let i=n,j=0;i<out.length;i++){
      const value=ring[j];
      out[i]+=value*.25;
      damp=.65*value+.35*damp;
      ring[j]=damp*feedback;
      if(++j===n)j=0;
    }
  }
  return out;
}
export function room(ctx,source,settings,cleanup,automate) {
  if(!settings?.mix)return source;
  const {mix,decay}=settings,output=ctx.createGain(),dry=ctx.createGain(),wet=ctx.createGain();
  dry.gain.value=1-mix;wet.gain.value=mix;
  automate?.(wet.gain,dry.gain);
  source.connect(dry);dry.connect(output);wet.connect(output);
  let saved=cache.get(ctx);
  if(!saved){saved=new Map();cache.set(ctx,saved)}
  if(!saved.has(decay)){
    const samples=roomImpulse(ctx.sampleRate,decay);
    const buffer=ctx.createBuffer(1,samples.length,ctx.sampleRate);
    buffer.copyToChannel(samples,0);
    if(saved.size>=4)saved.delete(saved.keys().next().value);
    saved.set(decay,buffer);
  }
  const convolver=ctx.createConvolver();
  convolver.normalize=false;convolver.buffer=saved.get(decay);
  source.connect(convolver);convolver.connect(wet);
  cleanup?.push(()=>convolver.disconnect());
  return output;
}
