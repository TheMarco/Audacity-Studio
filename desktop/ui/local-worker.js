// One cancellable worker per session. Audio stays in bounded, interleaved
// packets. The editor only sees a complete result after every output passes.
const block=65536;
const sleep=ms=>new Promise(resolve=>setTimeout(resolve,ms));

export async function runLocal({settings,stems=false,inputs=[],outputs=[],signal,progress,invoke}){
  const check=()=>{if(signal.aborted)throw new DOMException('Processing cancelled','AbortError')};
  check();
  const {frames}=settings;
  const id=await invoke(stems?'stem_begin':'audio_begin',stems?settings:{settings});
  let backend='',report;
  // The input transfer, model and result transfers each report 0..1.
  // Keep a single meter for the entire edit, including a GPU-to-CPU retry.
  const inputEnd=.02,processingStart=.06,processingEnd=.94;
  let completed=0;
  function advance(stage,value){
    check();
    completed=Math.max(completed,value);
    progress(stage,completed);
  }
  try{
    for(const [index,channels] of inputs.entries()){
      const [left,right=left]=channels;
      if(!frames||left.length!==frames||right.length!==frames)throw Error('Incomplete audio selection.');
      for(let offset=0;offset<frames;offset+=block){
        check();
        const size=Math.min(block,frames-offset);
        const packet=new Uint8Array(4+size*8);
        new DataView(packet.buffer).setUint32(0,id,true);
        const samples=new Float32Array(packet.buffer,4);
        for(let i=0;i<size;i++){
          samples[i*2]=left[offset+i];samples[i*2+1]=right[offset+i];
        }
        await invoke('stem_write',packet);
        advance('Reading clip audio',inputEnd*(index+(offset+size)/frames)/inputs.length);
      }
    }
    check();
    await invoke('stem_start',{id});
    for(;;){
      check();
      const {done,progress:p,result}=await invoke('stem_poll',{id});
      backend=p.backend||backend;
      const stage=[p.stage,backend].filter(Boolean).join(' · ');
      const fraction=Number.isFinite(p.fraction)?Math.max(0,Math.min(1,p.fraction)):0;
      if(!inputs.length)progress(stage,fraction); // Model Manager has no audio transfers.
      else if(done)advance(stage,processingEnd);
      else if(p.stage.startsWith('Downloading ')){
        advance(stage+' · '+Math.floor(fraction*100)+'% of file',inputEnd+(processingStart-inputEnd)*fraction);
      }else if(!fraction&&!p.backend)advance(stage,inputEnd);
      else advance(stage,processingStart+(processingEnd-processingStart)*fraction);
      if(done){report=result;break}
      await sleep(140);
    }
    const parts=[];
    const layout=typeof outputs==='function'?outputs(report):outputs;
    for(const [part,{name,channels}] of layout.entries()){
      check();
      const audio=Array.from({length:channels},()=>new Float32Array(frames));
      for(let offset=0;offset<frames;offset+=block){
        check();
        const size=Math.min(block,frames-offset);
        const data=await invoke('stem_read',{id,part,offset,frames:size});
        if(data.byteLength!==size*8)throw Error('Incomplete audio for '+name);
        const stereo=new Float32Array(data);
        for(let i=0;i<size;i++){
          const l=stereo[2*i],r=stereo[2*i+1];
          if(!Number.isFinite(l)||!Number.isFinite(r))throw Error('Invalid audio for '+name);
          // Demucs always takes and returns stereo. A mono source needs
          // mono stems to keep the mixer's mono pan law and output level.
          audio[0][offset+i]=stems&&channels===1?(l+r)*.5:l;
          if(channels===2)audio[1][offset+i]=r;
        }
        const read=(part+(offset+size)/frames)/layout.length;
        advance('Reading '+name,processingEnd+(1-processingEnd)*read);
      }
      parts.push(audio);
    }
    check();
    return {parts,report,backend};
  }finally{
    await invoke('stem_end',{id});
  }
}
