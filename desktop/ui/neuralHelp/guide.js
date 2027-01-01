// SPDX-License-Identifier: GPL-3.0-or-later
// Shared by the React and plain WebView editors. The host owns every target.
import {LocalHelp, mountLocalHelp} from './localHelp.js';

const style = `
:host{all:initial;color-scheme:light dark;--ink:#141a23;--panel:#fff;--line:#d7dce4;--muted:#485768;--accent:#164fc4;--soft:#edf4ff;--wash:#f2f5f9;font:14px/1.5 system-ui,sans-serif;color:var(--ink);text-align:left}
@media(prefers-color-scheme:dark){:host{--ink:#eff2f8;--panel:#20232a;--line:#424953;--muted:#b7c1d0;--accent:#94bbff;--soft:#2c3d59;--wash:#292d35}}
*,*::before,*::after{box-sizing:border-box}
dialog,aside{color:var(--ink);background:var(--panel);border:1px solid var(--line);box-shadow:0 12px 46px #0004;border-radius:14px;font:inherit;overflow-wrap:anywhere;user-select:text}
dialog{margin:auto;width:min(550px,calc(100vw - 28px));height:min(600px,calc(100vh - 32px));padding:0;overflow:hidden}
dialog[open]{display:flex;flex-direction:column}
dialog::backdrop{background:#080d1894}
header,footer,.row,form{display:flex;align-items:center;gap:10px}
header,footer{flex:none;flex-wrap:wrap;padding:14px 18px}
header{border-bottom:1px solid var(--line)}
footer{border-top:1px solid var(--line)}
.row{flex-wrap:wrap}
.grow,h2{flex:1;min-width:0}
h2,h3,h4,p{margin:0}
h2{font-size:16px}
h3{font-size:20px;line-height:1.3}
h4{font-size:14px}
small,.quiet{color:var(--muted);font-size:13px}
button,input{font:inherit;color:inherit;max-width:100%;padding:7px 11px;border:1px solid var(--line);background:var(--wash);border-radius:7px}
button{font-weight:550;cursor:pointer;line-height:1.4}
button:hover:not(:disabled){border-color:var(--accent)}
button:disabled{opacity:.55;cursor:default}
button.link{border:0;background:transparent;color:var(--accent);padding:4px 0}
button.primary{background:#1956cf;color:white;border-color:transparent}
button:focus-visible,input:focus-visible,summary:focus-visible{outline:2px solid var(--accent);outline-offset:3px}
input:not([type=checkbox]){flex:1;min-width:0;padding:9px 12px}
input[type=checkbox]{margin-right:9px}
label{display:block}
main{flex:1;min-height:0;overflow:auto;overscroll-behavior:contain;padding:20px 22px}
main>*+*,article>*+*,aside>*+*,section>*+*{margin-top:10px}
main:focus{outline:none}
article+article{margin-top:20px;padding-top:20px;border-top:1px solid var(--line)}
article{scroll-margin-block-start:18px}
.bubble{width:fit-content;margin-left:auto;background:var(--soft);padding:9px 14px;border-radius:12px;white-space:pre-wrap}
.step{padding:10px 12px;border-left:3px solid var(--line);border-radius:4px}
.active{background:var(--soft);border-left-color:var(--accent)}
.step p{margin-top:4px}
.list{display:grid;gap:7px}
.list button{text-align:left;padding:11px 13px}
.list button::after{float:right;content:'›';color:var(--muted)}
form,footer .row{width:100%}
footer small{margin-right:auto;font-size:12px}
summary{cursor:pointer;color:var(--accent)}
details .list{margin-top:8px}
.status:empty{display:none}
.status{padding:6px 18px;font-size:13px}
aside{position:fixed;width:min(332px,calc(100vw - 24px));padding:15px;font-size:13px;line-height:1.45;max-height:calc(100vh - 24px);overflow:auto;overscroll-behavior:contain}
aside :is(.row,small){font-size:12px}
aside .guide-title{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
aside button{padding:5px 8px;font-size:12px}
aside button.link{padding:3px 0}
progress{display:block;width:100%;height:5px;accent-color:#5689e5}
.ring{position:fixed;border:2px solid var(--accent);box-shadow:0 0 0 1px var(--panel);border-radius:6px;pointer-events:none}
.ring,aside{z-index:2147483646}
[hidden]{display:none!important}
`;

function newScope() {
  return Array.from(crypto.getRandomValues(new Uint8Array(16)), b=>b.toString(16).padStart(2,'0')).join('');
}

function node(tag, text='', css='') {
  const el = document.createElement(tag);
  el.textContent = text;
  el.className = css;
  return el;
}
function button(label, action, css='', disabled=false) {
  const el = node('button',label,css);
  el.type = 'button';
  el.disabled = disabled;
  el.addEventListener('click', action);
  return el;
}
function row(...elements) {
  const el = node('div','','row');
  el.append(...elements);
  return el;
}

// Use the browser’s actual intersection with nested scrollers, transforms,
// containing blocks and the viewport. The control itself stays interactive.
function align(card, ring, raw, move, alternate) {
  const pad = 12;
  const {width:w,height:h} = card.getBoundingClientRect();
  const W=window.innerWidth, H=window.innerHeight;
  const l=Math.max(0,raw?.left??0), r=Math.min(W,raw?.right??0);
  const t=Math.max(0,raw?.top??0), b=Math.min(H,raw?.bottom??0);
  const visible = l < r && t < b;
  const x=(l+r)/2, y=(t+b)/2;
  let left=W-w-pad, top=H-h-pad, overlap=false;
  if (visible) {
    Object.assign(ring.style, {left:(l-4)+'px',top:(t-4)+'px',width:(r-l+8)+'px',height:(b-t+8)+'px'});
    left=x-w/2; top=y-h/2;
    if (W-r >= w+pad*2) left=r+pad;
    else if (l >= w+pad*2) left=l-w-pad;
    else if (H-b >= h+pad*2) top=b+pad;
    else if (t >= h+pad*2) top=t-h-pad;
    else {
      overlap=true;
      left=(x<W/2)!==alternate?W-w-pad:pad;
      top=(y<H/2)!==alternate?H-h-pad:pad;
    }
  }
  move.hidden=!(overlap && (W>w+pad*2 || H>h+pad*2));
  ring.hidden = !visible;
  card.style.left=Math.max(pad,Math.min(left,W-w-pad))+'px';
  card.style.top=Math.max(pad,Math.min(top,H-h-pad))+'px';
  return visible;
}

/**
 * Install one guide per editor window. documentKey is compared locally and
 * never leaves the renderer. All displayed text is inert, even user input.
 */
export function createGuide({editor, manual, hub, reveal=()=>{}, resolve}) {
  const host = node('div');
  host.dataset.neuralGuide = '';
  const shadow = host.attachShadow({mode:'open'});
  const dialog = node('dialog'), header = node('header'), main = node('main');
  const info = node('div','','status'), footer = node('footer');
  info.setAttribute('role','status');
  const card = node('aside'), ring = node('div','','ring');
  card.setAttribute('aria-label','Step by step');
  card.setAttribute('aria-live','polite');
  card.hidden = ring.hidden = true;
  dialog.setAttribute('aria-label','Ask '+editor);
  dialog.append(header, main, info, footer);
  shadow.append(node('style',style),dialog,ring,card);
  document.body.append(host);
  const model = new LocalHelp(hub);
  let key, scope=newScope(), flags=[], alternate=false;
  let history=[], lessons=[], draft='', lesson, navigating;
  let mode='closed', busy=false, message='', epoch=0, catalogLoad=0;
  let settings, watching, timer, observer, locateNow, input, localButton, invite, log;
  const find = resolve ?? (id => Array.from(document.querySelectorAll('[data-guide]'))
    .find(el => el.dataset.guide===id && el.getClientRects().length &&
      el.checkVisibility?.({visibilityProperty:true, opacityProperty:true}) !== false));
  const query = args => manual({scope, flags:[...flags], ...args});

  function progress() {
    if (!dialog.open) return;
    if (localButton) localButton.textContent = model.title;
    if (invite) invite.hidden = !(model.data.status?.available && !model.data.status.enabled);
    info.replaceChildren();
    if (message) info.append(node('span',message));
    else if (busy) info.append(node('span','Looking in the manual…'));
    else if (model.data.choosing) info.append(row(node('span','Finding a relevant step on this computer…','grow'),
      button('Stop',()=>model.cancel(),'link')));
  }
  const unsubscribe = model.subscribe(progress);
  for (const event of ['keydown','keyup','keypress']) {
    shadow.addEventListener(event, e => e.stopPropagation());
  }
  dialog.addEventListener('cancel',e=>{e.preventDefault();finish()});

  function reset(keepCard=false) {
    ++epoch;
    model.cancel();
    message='';
    busy=false;
    clearInterval(timer);
    observer?.disconnect();
    observer=undefined;
    if (locateNow) {
      window.removeEventListener('resize',locateNow);
      window.removeEventListener('scroll',locateNow,true);
      locateNow=undefined;
    }
    timer=undefined;
    if (!keepCard) card.hidden=ring.hidden=true;
    settings?.();
    settings=undefined;
  }
  function clear() {
    reset();
    draft='';
    lesson=navigating=undefined;
    history=[];
    scope=newScope();
    ++catalogLoad;
    card.replaceChildren();
  }
  function finish() {
    mode='closed';
    clear();
    watching?.();
    watching=undefined;
    dialog.close();
    header.replaceChildren();
    info.replaceChildren();
    main.replaceChildren();
    footer.replaceChildren();
    input=localButton=log=invite=undefined;
  }
  function dispose() {
    finish();
    unsubscribe();
    host.remove();
  }
  function open() {
    if (!host.isConnected || dialog.open) return;
    reset();
    navigating=undefined;
    mode='chat';
    dialog.showModal();
    watching ??= model.watch();
    draw();
    if (!lessons.length) void catalog();
  }
  async function catalog() {
    const ticket=++catalogLoad;
    try {
      const reply=await query({catalog:true});
      if (catalogLoad!==ticket || !dialog.open) return;
      if (!Array.isArray(reply?.related)) throw Error();
      lessons=reply.related;
      if (!busy && mode==='chat' && !history.length) welcome();
      if (mode==='guides') filter(input.value);
    } catch {
      if (catalogLoad===ticket && dialog.open) {
        message='Couldn’t load this guide list. Check that the editor and manual match.';
        progress();
      }
    }
  }
  function list(links) {
    const section=node('div','','list');
    for (const link of links) section.append(button(link.title,()=>void ask(link.title,link.id,true)));
    return section;
  }
  function welcome() {
    const leads=node('div','','list');
    leads.append(node('small','Offline guide'),node('h3','What would you like to do?'),
      node('p','Ask a question to search the manual, or choose a walkthrough. Show me points to each control.','quiet'));
    invite=button('Explore optional on-device highlights with LFM3…',()=>switchTo('settings'),'link');
    main.replaceChildren(leads,list(lessons.slice(0,5)),invite);
    progress();
  }
  function filter(value) {
    const links=lessons.filter(link=>link.title.toLowerCase().includes(value.toLowerCase().trim()));
    log.replaceChildren(links.length?list(links):node('p','Try a shorter word or ask in your own words in chat.'));
  }
  function switchTo(next) {
    if (busy) return;
    reset();
    mode=next;
    draw();
  }
  function article(turn,active) {
    const el=node('article');
    el.append(node('p',turn.text,'bubble'));
    const {answer:a,reference,related}=turn.reply;
    if (reference) {
      el.append(node('small',turn.local?'Editor manual · LFM3 highlight':'Editor manual','source'),
        node('h3',reference.source.title));
      reference.passages.forEach((text,i)=>{
        el.append(node('section',text,'step reading'+(reference.focus===i?' active':'')));
      });
      if (active && related.length) {
        const more=node('details');
        more.append(node('summary','Related manual sections'),list(related));
        el.append(more);
      }
      return el;
    }
    if (!a) {
      el.append(node('h4','I couldn’t find that in this editor’s manual. Try the tool name or describe what you want to change.'));
      if (active) {
        const place=lesson;
        if (place) el.append(button('Resume guide',()=>void follow(place.source.id,place.bookmark.index),'primary'));
        el.append(button('Browse walkthroughs',()=>switchTo('guides'),'link'));
      }
      return el;
    }
    el.append(node('small',turn.local?'Editor guide · LFM3 highlight':'Editor guide','source'),node('h3',a.source.title));
    if (a.definition) el.append(node('strong',a.definition));
    if (a.advice) {
      const step=a.steps[a.bookmark.index];
      el.append(node('h4','Step '+(a.bookmark.index+1)+' · '+step.label),
        node('strong',a.advice.heading),node('p',a.advice.message));
    } else el.append(node('p',a.summary));
    if (active) {
      const place=lesson??a;
      const step=place.steps[place.bookmark.index];
      if (lesson || (!step.ready && !a.advice)) {
        const current=node('section','','step active');
        current.append(node('h4','Step '+(place.bookmark.index+1)+' · '+step.label),node('p',step.instruction));
        el.append(current);
      }
      el.append(button(lesson?'Resume guide':'Show me',()=>void follow(place.source.id,place.bookmark.index),'primary'));
    }
    if (active) {
      el.append(row(...['Where is it?','Why this step?','That didn’t work','What’s next?'].map(prompt=>
        button(prompt,()=>void ask(prompt,undefined,true),'link'))));
    }
    const numbered=a.advice?node('details'):el;
    if (a.advice) {
      numbered.append(node('summary','Full guide'),node('p',a.summary));
      el.append(numbered);
    }
    a.steps.forEach((step,i)=>{
      const item=step.preview??step;
      const section=node('section','','step reading'+(a.focus===i?' active':''));
      section.append(node('h4',(i+1)+' · '+item.label),node('p',item.instruction),node('p',item.detail,'quiet'));
      if (active) section.append(button('Show step '+(i+1),()=>void follow(a.source.id,i),'link'));
      numbered.append(section);
    });
    if (active) {
      if (related.length) {
        const more=node('details');
        more.append(node('summary','Related guides'),list(related));
        el.append(more);
      }
    }
    return el;
  }
  function draw() {
    settings?.();
    settings=undefined;
    localButton=invite=input=log=undefined;
    header.replaceChildren(node('h2','Ask '+editor));
    main.replaceChildren();
    footer.replaceChildren();
    if (mode==='chat') {
      localButton=button(model.title,()=>switchTo('settings'),'link');
      header.append(button('Guides',()=>switchTo('guides'),'link'),localButton);
    }
    const close=button('×',finish,'link');
    close.setAttribute('aria-label','Close help');
    header.append(close);
    if (mode!=='chat') footer.append(button('Back to chat',()=>switchTo('chat')));
    if (mode==='settings') {
      settings=mountLocalHelp(main,model,editor);
      main.querySelector('button,input')?.focus({preventScroll:true});
    } else if (mode==='guides') {
      input=node('input'); input.type='search'; input.placeholder='Find a guide';
      input.setAttribute('aria-label',input.placeholder);
      input.addEventListener('input',()=>filter(input.value));
      log=node('section');
      main.append(row(input),log);
      filter('');
      input.focus();
    } else {
      if (history.length) {
        log=node('div');
        log.setAttribute('role','log');
        history.forEach((turn,i)=>log.append(article(turn,i===history.length-1)));
        main.append(log);
      } else welcome();
      const form=node('form');
      input=node('input');
      input.setAttribute('aria-label','Ask a question');
      input.placeholder=history.length?'Ask a follow-up…':'How do I…';
      input.autocomplete='off';
      input.maxLength=1500;
      input.value=draft;
      const submit=button('Ask',()=>{},'primary');
      submit.type='submit';
      submit.disabled=!draft.trim();
      input.addEventListener('input',()=>{
        draft=input.value;
        submit.disabled=!draft.trim();
      });
      form.addEventListener('submit',e=>{e.preventDefault();void ask(input.value)});
      form.append(input,submit);
      const meta=row(node('small','On this computer · Closing help clears the conversation.'));
      if (history.length) meta.append(button('Clear chat',()=>{clear();draw();if(!lessons.length)void catalog()},'link'));
      footer.append(form,meta);
      input.focus({preventScroll:true});
    }
    main.scrollTop=0;
    log?.lastElementChild?.scrollIntoView({block:'start'});
    progress();
  }

  async function ask(value, topic, keepDraft=false) {
    const text=value.trim();
    if (!dialog.open || !text || busy) return;
    if (new TextEncoder().encode(text).length>2048 || text.includes('\0')) {
      message='Try a shorter question.'; progress(); return;
    }
    const priorReply=[...history].reverse().find(t=>t.reply.answer||t.reply.reference)?.reply;
    const mark=lesson?.bookmark??priorReply?.answer?.bookmark??priorReply?.reference?.bookmark;
    reset();
    const stamp=epoch;
    const prior=flags;
    const eligible=model.enabled;
    busy=true;
    progress();
    try {
      const reply = await query(topic ? {topic,browse:true} : {text,...(mark?{bookmark:mark}:{})});
      if (epoch!==stamp || !dialog.open) return;
      const result=reply?.answer??reply?.reference;
      const ref=reply?.reference;
      if (!Array.isArray(reply?.related) || result && result.bookmark.scope!==scope ||
          ref && (reply.answer || !ref.passages?.[ref.focus] || ref.bookmark.index<ref.focus ||
            !ref.source.id.startsWith('manual.') || ref.source.id!==ref.bookmark.topic)) throw Error();
      const selection=result?.selection;
      if (result) {
        delete result.selection;
        lesson=undefined;
      }
      navigating=undefined;
      const item={text,reply};
      history=[...history.slice(-7),item];
      if (!keepDraft && text===draft.trim()) draft='';
      mode='chat';
      busy=false;
      draw();
      if (eligible && flags===prior && selection?.question===text &&
          selection.candidates.length===(reply.answer?.steps.length??ref?.passages.length)) {
        model.choose(selection, index=>{
          if (epoch!==stamp || history.at(-1)!==item || !dialog.open) return;
          if (!Number.isInteger(index) || index<0 || index>=selection.candidates.length) return;
          if (ref) ref.bookmark.index+=index-ref.focus;
          result.focus=index;
          item.local=true;
          const el=log?.lastElementChild;
          if (el) {
            el.querySelector('.source').textContent=ref?'Editor manual · LFM3 highlight':'Editor guide · LFM3 highlight';
            el.querySelectorAll('.reading').forEach((s,i)=>s.classList.toggle('active',i===index));
          }
        });
      }
    } catch {
      if (epoch!==stamp) return;
      busy=false;
      message='This guide couldn’t load. Check that the editor and manual match.';
      progress();
    }
  }
  async function follow(topic,index,refresh=false) {
    if (busy && !refresh || !host.isConnected || mode==='closed') return;
    reset(mode==='guide');
    navigating={topic,index};
    busy=true;
    progress();
    const stamp=epoch;
    try {
      const reply=await query({topic,index});
      if (epoch!==stamp) return;
      const next=reply?.answer;
      if (!next?.steps?.[index] || next.bookmark.scope!==scope || next.source.id!==topic) throw Error();
      const same=mode==='guide' && lesson?.source.id===topic && lesson.bookmark.index===index &&
        lesson.steps[index].target===next.steps[index].target;
      lesson=next;
      mode='guide';
      busy=false;
      dialog.close();
      const step=next.steps[index];
      if (!same) { alternate=false; reveal(step.target); }
      if (epoch!==stamp) return;
      coach(next,step,index);
    } catch {
      if (epoch!==stamp) return;
      busy=false;
      navigating=undefined;
      if (!dialog.open) open();
      message='Couldn’t find this step in the current guide.';
      progress();
    }
  }
  function coach(answer,step,index) {
    const focus=card.contains(shadow.activeElement)?shadow.activeElement.textContent:null;
    const total=answer.steps.length;
    const title=node('small',answer.source.title,'grow guide-title');
    title.title=answer.source.title;
    const move=button('Move tip',()=>{alternate=!alternate; paint()},'link');
    move.title='Move this tip to the opposite corner';
    move.hidden=true;
    const meter=node('progress');meter.max=total;meter.value=index+1;
    meter.setAttribute('aria-label','Guide progress');
    const detail=node('p',step.ready?step.detail:'Then · '+step.detail,'quiet');
    detail.hidden=step.ready;
    const more=button('Why?',()=>{
      recovery.hidden=true;
      stuck.textContent='Stuck?';
      detail.hidden=!detail.hidden;
      more.textContent=detail.hidden?'Why?':'Less';
      paint();
    },'link');
    const recovery=node('p',step.recovery??'','quiet');
    recovery.hidden=true;
    const stuck=button('Stuck?',()=>{
      recovery.hidden=!recovery.hidden;
      stuck.textContent=recovery.hidden?'Stuck?':'Hide tip';
      if (!recovery.hidden && step.ready) {
        detail.hidden=true;
        more.textContent='Why?';
      }
      paint();
    },'link');
    const prompts=row(button('Ask about this',open,'link'));
    if (step.ready) prompts.append(more);
    if (step.recovery) prompts.append(stuck);
    const controls=row(node('span','','grow'),
      button('Previous',()=>void follow(answer.source.id,index-1),'',index===0));
    if (index+1<total) controls.append(button('Next',()=>void follow(answer.source.id,index+1),'primary',!step.ready));
    else controls.append(button('Finish',finish,'primary'));
    const missing=node('p','The control is out of view. Follow the directions above or return to the answer.','quiet');
    missing.hidden=true;
    card.replaceChildren(row(title,node('small',(index+1)+' of '+total),move,button('Done',finish,'link')),
      meter,node('h4',step.label),node('p',step.instruction),detail,recovery,missing,prompts,controls);
    card.hidden=false;
    card.scrollTop=0;
    function restoreFocus(label) {
      const buttons=Array.from(card.querySelectorAll('button:enabled:not([hidden])'));
      const next=buttons.find(b=>b.textContent===label)??buttons.at(-1);
      next?.focus({preventScroll:true});
    }
    let last, box, bounds;
    function paint() {
      const moving=shadow.activeElement===move;
      const seen=align(card,ring,box,move,alternate);
      if (missing.hidden!==seen) {
        missing.hidden=seen;
        align(card,ring,box,move,alternate);
      }
      // A resize or clipping change can remove the action after the first measurement.
      if (moving && move.hidden) restoreFocus('Move tip');
    }
    function locate(event) {
      if (mode!=='guide' || busy || epoch!==stamp) return;
      const element=find(step.target);
      const changed=last!==element;
      if (!changed && event?.type==='scroll' && event.target instanceof Element &&
          !event.target.contains(element)) return;
      if (changed && element) element.scrollIntoView({block:'nearest',inline:'nearest'});
      last=element;
      const rect=element?.getBoundingClientRect();
      const key=rect && [rect.left,rect.top,rect.width,rect.height].join();
      if (!changed && bounds===key && !event) {
        if (box || !observer) paint();
        return;
      }
      bounds=key;
      observer?.disconnect();
      observer=undefined;
      if (!element) {
        box=undefined;
        paint();
        return;
      }
      // Position immediately. Wait for an actual intersection before
      // announcing an unavailable control or drawing a ring over other UI.
      if (changed) {
        box=undefined;
        missing.hidden=true;
        align(card,ring,rect,move,alternate);
        ring.hidden=true;
      }
      const measure=new IntersectionObserver(entries=>{
        if (observer!==measure || epoch!==stamp) return;
        const entry=entries.at(-1);
        box=entry?.isIntersecting ? entry.intersectionRect : undefined;
        paint();
      }, {threshold:[0,0.01,0.25,0.5,0.75,1]});
      observer=measure;
      measure.observe(element);
    }
    const stamp=epoch;
    ring.hidden=true;
    locate();
    // A hidden Move tip cannot accept focus. First locate the control and
    // determine which buttons are available in this step.
    if (focus) restoreFocus(focus);
    locateNow=locate;
    window.addEventListener('resize',locate);
    window.addEventListener('scroll',locate,true);
    timer=setInterval(locate,120);
  }

  function update(documentKey, currentFlags=[]) {
    const next=Array.from(new Set(currentFlags)).sort();
    if (key!==documentKey) {
      key=documentKey;
      flags=next;
      const wasOpen=dialog.open;
      finish();
      if (wasOpen) open();
    } else if (JSON.stringify(flags)!==JSON.stringify(next)) {
      flags=next;
      model.cancel();
      if (navigating) void follow(navigating.topic,navigating.index,true);
    }
  }
  // Only the editor can confirm success. A click or lost selection alone
  // cannot tell the guide whether an operation was applied or cancelled.
  function completed(target) {
    if (mode!=='guide' || busy || !lesson) return;
    const {source, bookmark, steps}=lesson;
    const step=steps[bookmark.index];
    if (step.ready && step.target===target && bookmark.index+1<steps.length) {
      void follow(source.id,bookmark.index+1);
    }
  }
  return {open, finish, dispose, update, completed};
}
