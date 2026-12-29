// Native file writes stay bounded and sequential. In a regular web browser
// a Blob supplies the corresponding download without one giant array buffer.
export async function saveParts(kind,parts,size=null,progress=()=>{},invoke=globalThis.__TAURI__?.core.invoke,suggestedName,queued=false) {
  const pieces=[];
  if(invoke&&!await invoke('document_begin',{kind,size,...(queued?{queued}:{}),...(suggestedName?{suggestedName}:{})}))return false;
  try {
    let count=0,lastYield=performance.now();
    for await(const part of parts){
      if(!(part instanceof Uint8Array))throw Error('Expected document bytes');
      if(invoke){
        for(let i=0;i<part.length;i+=2**21){
          const packet=part.slice(i,i+2**21);
          await invoke('document_write',packet);
          count+=packet.length;
          progress(count,size);
        }
      }else{
        pieces.push(new Blob([part]));count+=part.length;
        progress(count,size);
        // Browser downloads have no native write to yield to the editor.
        if(performance.now()-lastYield>=16){
          await new Promise(resolve=>setTimeout(resolve,0));
          lastYield=performance.now();
        }
      }
    }
    if(!count||size!==null&&count!==size)throw Error('Incomplete file');
    if(invoke)await invoke('document_end',{commit:true});
    else {
      const a=document.createElement('a');
      a.href=URL.createObjectURL(new Blob(pieces,{type:kind==='zip'?'application/zip':'application/octet-stream'}));
      a.download=suggestedName||(kind==='zip'?'Stems.zip':'Studio.'+kind);
      document.body.append(a);a.click();a.remove();
      setTimeout(()=>URL.revokeObjectURL(a.href),60000);
    }
    return true;
  }catch(e){
    if(invoke)await invoke('document_end',{commit:false}).catch(()=>{});
    throw e;
  }
}
