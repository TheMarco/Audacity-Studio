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
        progress('Reading clip audio',(index+(offset+size)/frames)/inputs.length);
      }
    }
    check();
    await invoke('stem_start',{id});
    for(;;){
      check();
      const {done,progress:p,result}=await invoke('stem_poll',{id});
      backend=p.backend||backend;
      progress([p.stage,backend].filter(Boolean).join(' · '),p.fraction);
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
          audio[0][offset+i]=l;
          if(channels===2)audio[1][offset+i]=r;
        }
        progress('Reading '+name,(part+(offset+size)/frames)/layout.length);
      }
      parts.push(audio);
    }
    check();
    return {parts,report,backend};
  }finally{
    await invoke('stem_end',{id});
  }
}
