// The native picker owns absolute paths and validates the size and
// modification time on each read. A large session never needs a second
// contiguous allocation just to get from desktop IPC to the file reader.
export function pickedFile(info,invoke){
  const {name,id,size,modified}=info;
  if(!Number.isSafeInteger(size)||size<0)throw Error('File missing. Choose Locate to reconnect it.');
  function slice(start=0,end=size){
    const limit=n=>Math.min(size,n<0?Math.max(0,n+size):n);
    const a=limit(start),b=Math.max(a,limit(end));
    async function arrayBuffer(){
      const bytes=new Uint8Array(b-a);
      for(let offset=a;offset<b;){
        const count=Math.min(2**21,b-offset);
        const data=await invoke('recent_read',{id,modified,size,offset,count});
        if(data.byteLength!==count)throw Error('Incomplete read. Choose the source again.');
        bytes.set(new Uint8Array(data),offset-a);offset+=count;
      }
      return bytes.buffer;
    }
    return {size:b-a,arrayBuffer,text:async()=>new TextDecoder().decode(await arrayBuffer())};
  }
  return {name,id,size,modified,slice,arrayBuffer:()=>slice().arrayBuffer()};
}
const browserFiles=new Map(),storage='studio.browser.recents';
const read=()=>{try{return JSON.parse(localStorage.getItem(storage))??[]}catch{return []}};
const write=items=>{try{localStorage.setItem(storage,JSON.stringify(items))}catch{}};
export function rememberFiles(files){
  for(const file of files){
    if(!file||file.id!==undefined)continue;
    const id=[file.webkitRelativePath||file.name,file.lastModified,file.size].join('|');
    browserFiles.set(id,file);
    const rest=read(),item=rest.find(i=>i.id===id)??{
      id,name:file.name,folder:file.webkitRelativePath||'From file picker',project:/\.(asdp|aup3|aup4)$/i.test(file.name)
    };
    write([item,...rest.filter(i=>i.id!==id)].filter((v,i)=>i<40||v.pinned));
  }
}

const $=s=>document.querySelector(s);
export async function chooseFiles(invoke,preview=false){
  if(invoke)return (await invoke('recent_files',{action:'choose'})).map(item=>pickedFile(item,invoke));
  return new Promise(resolve=>{
    const input=document.createElement('input');
    input.type='file';input.multiple=true;input.accept=preview?'audio/*,video/*':$('#files').accept;
    input.onchange=()=>resolve(Array.from(input.files));
    input.oncancel=()=>resolve([]);
    input.click();
  });
}

export async function showRecent(invoke,dialog){
  const q=$('#recent-search'),scope=$('#recent-kind'),list=$('#recent-list'),notice=$('#recent-notice');
  let items=invoke?await invoke('recent_files',{action:'list'}):read(),chosen=null;
  q.value='';notice.textContent='';
  if(!items.some(f=>f.project))scope.value='audio';else scope.value='projects';
  async function act(action,item={}){
    const inTab=action==='tab';
    if(inTab)action='open';
    try{
      notice.textContent='';
      const id=item.id;
      if(invoke){
        const result=await invoke('recent_files',{action,id});
        if(action==='open')chosen=pickedFile(result[0],invoke);
        else if(action==='locate'){
          if(result.length)notice.textContent='Location updated. Open the file when ready.';
          items=await invoke('recent_files',{action:'list'});
        }else if(action!=='reveal')items=result;
      }else{
        if(action==='open')chosen=browserFiles.get(id);
        if(action==='pin')item.pinned=!item.pinned;
        if(action==='remove')items=items.filter(f=>f!==item);
        if(action==='clear')items=items.filter(f=>f.pinned);
        if(action==='locate'||action==='open'&&!chosen){
          const [file]=await chooseFiles(null);
          if(!file)return;
          if(item.project!==/\.(asdp|aup3|aup4)$/i.test(file.name))throw Error('Choose the same kind of document.');
          browserFiles.set(id,file);item.name=file.name;
          item.folder=file.webkitRelativePath||'From file picker';
          notice.textContent='Reconnected. Open the file when ready.';
        }
        write(items);
      }
      if(chosen){chosen={file:chosen,inTab};$('#recent-dialog').close('open')}
      else draw();
    }catch(e){notice.textContent=e.message||String(e)}
  }
  function draw(){
    list.replaceChildren();
    const match=q.value.toLowerCase();
    const visible=items.filter(f=>f.project===(scope.value==='projects')&&(f.name+' '+f.folder).toLowerCase().includes(match));
    visible.sort((a,b)=>Number(!!b.pinned)-Number(!!a.pinned));
    for(const f of visible){
      const row=document.createElement('div');
      row.className='flex';
      function button(label,action){
        const b=document.createElement('button');b.type='button';b.textContent=label;
        b.onclick=()=>act(action,f);row.append(b);return b;
      }
      button(f.pinned?'★':'☆','pin').title=f.pinned?'Unpin':'Pin';
      const name=button(f.name,'open'),path=document.createElement('small');
      path.textContent=f.folder;name.append(path);name.title=f.folder;name.className='open-recent';
      button('New tab','tab').title='Open '+f.name+' in a new tab';
      if(invoke)button('Reveal','reveal');
      button('Locate…','locate');button('×','remove').title='Remove from Recent';
      list.append(row);
    }
    if(!visible.length)list.textContent='No matching files.';
  }
  $('#recent-clear').onclick=()=>act('clear');
  q.oninput=scope.onchange=draw;draw();
  await dialog('#recent-dialog');
  return chosen;
}
