// Shortcut overrides are keyed by stable action IDs, never localized labels.
const storage='studio.commandBindings.v1';
export const defaults={
  'split-cut':'Mod+Alt+X',cut:'Mod+X',copy:'Mod+C',paste:'Mod+V',duplicate:'Mod+D',all:'Mod+A',zoom:'Mod+E',
  'all-cut':'Shift+S',razor:'R',automation:'V',properties:'Enter',play:'Space',home:'Home',marks:'M',grid:'G',
  split:'S',spectrum:'B',process:'E',restore:'H',remove:'Backspace',plus:'=',minus:'-',fit:'Mod+0',
  wave:'Mod+1',multi:'Mod+2',mixer:'Mod+3',analyzer:'Mod+4',undo:'Mod+Z',redo:'Mod+Shift+Z',save:'Mod+S',add:'Mod+O'
};
const aliases={'split-cut':'cut without closing the gap lift leave a hole',preview:'listen audition cut without changing audio',
  'edited-copy':'save audio export focused waveform file',statistics:'peak dc rms inspect analysis',pair:'combine mono channels stereo',
  'render-queue':'export chapters stems',restore:'clipped peaks de-clip restoration',ripple:'delete remove close gap',
  'match-files':'batch loudness LUFS',properties:'rename color mute lock position nudge'};
const other={'Mod+Shift+P':'Find commands',W:'Toggle waveform',Delete:'Delete', 'Mod+Y':'Redo','Mod+Q':'Quit','Mod+W':'Close window',
  'Mod+R':'Reload', 'Mod+P':'Print', 'Mod+F':'Find', 'Mod+N':'New window'};
export function commandKey(e){
  if(e.isComposing||e.getModifierState?.('AltGraph')||(e.ctrlKey&&e.metaKey))return '';
  let key=e.key;
  if(/^Key[A-Z]$/.test(e.code)&&e.altKey)key=e.code.slice(3);
  else if(key===' ')key='Space';
  else if(key.length===1)key=key.toUpperCase();
  else if(!/^(?:Enter|Home|End|Backspace|Delete|F[1-9]|F1[012])$/.test(key))return '';
  return [e.metaKey||e.ctrlKey?'Mod':'',e.altKey?'Alt':'',e.shiftKey?'Shift':'',key].filter(Boolean).join('+');
}
export function bindingConflict(id,key,bindings={}){
  if(Object.hasOwn(other,key))return other[key];
  for(const action of new Set([...Object.keys(defaults),...Object.keys(bindings)])){
    if(action!==id&&(defaults[action]===key||bindings[action]===key))return action;
  }
}
export function textFocus(target){
  return target?.isContentEditable||!!target?.closest?.('textarea,select,[role=textbox],input:not([type=range]):not([type=button]):not([type=checkbox])');
}
const display=key=>key?.replace('Mod+',/Mac/.test(navigator.platform)?'⌘ ':'Ctrl+').replaceAll('+',' + ')||'Set shortcut';
export function commandPanel(){
  let bindings={};
  try{const raw=JSON.parse(localStorage.getItem(storage));if(raw&&typeof raw==='object')bindings=raw}catch{}
  const d=document.querySelector('#command-palette'),q=d.querySelector('input'),list=d.querySelector('section'),hint=d.querySelector('p');
  let editing=null,filtered=[],cursor=0;
  const rows=()=>[...document.querySelectorAll('header button[id],nav button,#deck button[id],footer button[id]')].flatMap(button=>{
    const id=button.dataset.edit||button.id;
    if(!id||id==='commands'||button.hidden||button.closest('[hidden]'))return [];
    const clone=button.cloneNode(true);clone.querySelectorAll('kbd,svg').forEach(el=>el.remove());
    const name=clone.textContent.trim()||button.getAttribute('aria-label')||button.title||id;
    return [{id,name,button,keywords:[name,aliases[id],button.title,id].join(' ').toLowerCase(),key:bindings[id]||defaults[id]}];
  });
  function save(){
    try{localStorage.setItem(storage,JSON.stringify(bindings));hint.textContent='Shortcuts saved on this computer.'}
    catch{hint.textContent='Shortcut changes will last for this session.'}
    for(const r of rows()){
      const kbd=r.button.querySelector('kbd');if(kbd&&r.key)kbd.textContent=display(r.key);
    }
    draw();
  }
  function execute(row){
    if(!row||row.button.disabled)return;
    d.close();row.button.click();
  }
  function draw(){
    const words=q.value.toLowerCase().trim().split(/\s+/);
    filtered=rows().filter(r=>words.every(w=>r.keywords.includes(w)));
    cursor=Math.min(Math.max(0,cursor),Math.max(0,filtered.length-1));
    const entries=filtered.map((row,i)=>{
      const line=document.createElement('div'),go=document.createElement('button'),bind=document.createElement('button');
      line.className='command-line'+(i===cursor?' focused':'');
      go.textContent=row.name;go.disabled=row.button.disabled;
      if(go.disabled)go.textContent+=' · '+({preview:'Select a time range',paste:'Copy audio first',split:'Move inside a clip',undo:'No edit to undo',redo:'No edit to redo'}[row.id]||'Choose audio first');
      go.onclick=()=>execute(row);
      bind.className='command-key';bind.textContent=editing===row.id?'Press keys…':display(row.key);
      bind.onclick=()=>{
        editing=row.id;cursor=i;hint.textContent='Press a shortcut. Escape cancels. Backspace resets this action.';q.focus();draw();
      };
      line.append(go,bind);return line;
    });
    list.replaceChildren(...entries);if(!entries.length)list.textContent='No matching commands.';
    if(entries.length)entries[cursor].scrollIntoView({block:'nearest'});
  }
  q.oninput=()=>{cursor=0;draw()};
  d.onkeydown=e=>{
    e.stopPropagation();
    if(e.isComposing||e.getModifierState?.('AltGraph'))return;
    if(editing){
      e.preventDefault();
      if(['Control','Alt','Shift','Meta'].includes(e.key))return;
      if(e.key==='Escape'){editing=null;hint.textContent='Shortcut unchanged.';draw();return}
      if(e.key==='Backspace'){delete bindings[editing];editing=null;save();return}
      const key=commandKey(e);
      if(!key){hint.textContent='Use a letter, number or function key.';return}
      if(/^[JKL]$/.test(key)&&document.querySelector('#shuttle-keys')?.getAttribute('aria-pressed')==='true'){
        hint.textContent='Restore standard J / K / L keys before assigning a shuttle key.';return;
      }
      const conflict=bindingConflict(editing,key,bindings);
      if(conflict){
        hint.textContent='Already assigned to '+(rows().find(r=>r.id===conflict)?.name||conflict)+'. Choose another shortcut.';
        return;
      }
      bindings[editing]=key;editing=null;save();return;
    }
    if(e.target!==q)return;
    if(e.key==='Enter'){e.preventDefault();execute(filtered[cursor])}
    if(e.key==='ArrowUp'||e.key==='ArrowDown'){e.preventDefault();cursor+=e.key==='ArrowUp'?-1:1;draw()}
  };
  d.querySelector('[data-reset]').onclick=()=>{bindings={};editing=null;save()};
  d.querySelector('[data-close]').onclick=()=>d.close();
  const open=()=>{
    document.querySelectorAll('nav details').forEach(item=>item.open=false);
    editing=null;q.value='';cursor=0;hint.textContent='Enter runs the selected command. Click a shortcut to change it.';
    d.showModal();draw();q.focus();
  };
  document.querySelector('#commands').onclick=open;
  for(const row of rows())if(bindings[row.id]&&row.button.querySelector('kbd'))row.button.querySelector('kbd').textContent=display(row.key);
  return e=>{
    if(textFocus(e.target))return false;
    const key=commandKey(e);if(!key)return false;
    if(key==='Mod+Shift+P'){e.preventDefault();if(!e.repeat)open();return true}
    const id=Object.keys(bindings).find(id=>bindings[id]===key);
    if(id){
      e.preventDefault();if(!e.repeat)rows().find(r=>r.id===id)?.button.click();
      return true;
    }
    if(Object.keys(bindings).some(id=>defaults[id]===key)){e.preventDefault();return true}
    if(key===defaults['split-cut']){e.preventDefault();if(!e.repeat)document.querySelector('[data-edit=split-cut]').click();return true}
    return false;
  };
}
