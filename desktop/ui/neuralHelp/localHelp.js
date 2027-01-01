// SPDX-License-Identifier: GPL-3.0-or-later
// Pinned from Neural Hub. Only the caller knows about the editor's document.
// Serialize begin/cancel across a fast close and reopen, even across instances.
let queue = Promise.resolve();
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const sameStatus = (a,b) => ['installed','available','ready','enabled','revision']
  .every(key => a?.[key] === b?.[key]);

export class LocalHelp {
  constructor(call) {
    this.call = call;
    this.generation = 0;
    this.turn = 0;
    this.listeners = new Set();
    this.data = {changing:false, choosing:false, issue:'', status:null};
  }
  snapshot = () => this.data;
  subscribe = listener => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };
  update(next) {
    this.data = {...this.data, ...next};
    for (const fn of this.listeners) fn();
  }
  get enabled() {
    return this.data.status?.ready === true && this.data.status.enabled === true;
  }
  get title() {
    if (this.enabled) return 'Local AI · On';
    if (this.data.status?.enabled) return 'Local AI · Unavailable';
    return this.data.status?.ready ? 'Local AI · Off' : 'Local AI…';
  }
  watch() {
    const refresh = () => void this.refresh();
    window.addEventListener('focus', refresh);
    refresh();
    return () => {
      window.removeEventListener('focus', refresh);
      this.generation++;
      this.cancel();
    };
  }
  async status(request) {
    try {
      const status = await this.call(request);
      if (status && ['ready','installed','enabled','available'].every(k => typeof status[k] === 'boolean')) return status;
    } catch { /* Offline builds keep the manual. */ }
    return null;
  }
  async refresh() {
    if (this.data.changing) return;
    const stamp = ++this.generation;
    const status = await this.status({action:'status'});
    if (stamp !== this.generation || sameStatus(status, this.data.status)) return;
    this.cancel();
    this.update({status,issue:''});
  }
  async setEnabled(enabled) {
    if (this.data.changing || !(enabled ? this.data.status?.ready : this.data.status?.enabled)) return;
    this.cancel();
    this.generation++;
    this.update({changing:true,issue:''});
    const status = await this.status({action:'access',enabled});
    const issue = status?.enabled === enabled ? '' : 'Couldn’t confirm this change. Check Local AI in Neural Hub.';
    this.update({changing:false,status,issue});
  }
  async manage() {
    if (this.data.changing) return;
    this.generation++;
    this.update({changing:true,issue:''});
    let opened = false;
    try { opened = (await this.call({action:'manage'}))?.opened === true; } catch { /* Keep help open. */ }
    this.update({changing:false, issue:opened ? '' : 'Open Neural Hub and choose Local AI. You can keep using the manual.'});
    await this.refresh();
  }
  cancel() {
    this.turn++;
    if (this.data.choosing) this.update({choosing:false});
  }
  choose(selection, apply) {
    this.cancel();
    if (!this.enabled || this.data.changing || selection.candidates.length < 2) return;
    const turn = this.turn;
    this.update({choosing:true});
    queue = queue.then(async () => {
      if (turn !== this.turn) return;
      let ticket;
      try {
        ticket = (await this.call({action:'begin', selection}))?.ticket;
        const deadline = performance.now() + 98000;
        while (ticket && turn === this.turn && performance.now() < deadline) {
          const reply = await this.call({action:'poll',ticket});
          if (turn !== this.turn) break;
          if (reply?.state === 'ready') {
            ticket = undefined;
            if (this.enabled && Number.isInteger(reply.choice) &&
                reply.choice >= 0 && reply.choice < selection.candidates.length) apply(reply.choice);
            break;
          }
          if (reply?.state !== 'pending') break;
          await sleep(125);
        }
      } finally {
        if (ticket) {
          try { await this.call({action:'cancel',ticket}); } catch { /* Connection ended. */ }
        }
        if (turn === this.turn) {
          this.update({choosing:false});
          void this.refresh();
        }
      }
    }).catch(() => { /* Keep the original manual answer visible. */ });
  }
}

// Plain DOM, so React and vanilla editors use the same consent explanation.
export function mountLocalHelp(root, model, editor) {
  let pendingFocus;
  function draw() {
    const {status, changing, issue} = model.snapshot();
    const active = root.getRootNode().activeElement;
    if (root.contains(active)) pendingFocus = active.dataset.local;
    else if (active && active !== document.body && active !== root.closest('dialog')) pendingFocus = undefined;
    root.replaceChildren();
    function item(tag, text) {
      const node = document.createElement(tag);
      node.textContent = text;
      root.append(node);
      return node;
    }
    function button(id, text, action) {
      const el = item('button', text);
      el.dataset.local = id;
      el.type = 'button';
      el.disabled = changing;
      el.className = 'btn';
      el.onclick = action;
    }
    item('h3', 'Find the right step with local AI');
    item('p', 'Your manual and guides work offline. In longer answers LFM3 can highlight a relevant step. It can pick the wrong step. You stay in control of every edit.');
    item('p', 'Only the question you type and matching guide text go to Neural Hub on this computer. Leave private details out of your question. No project files or chat history are sent.');
    if (status) {
      if (status.ready || status.enabled) {
        const label = item('label', 'Use local AI in ' + editor);
        const toggle = document.createElement('input');
        toggle.type = 'checkbox';
        toggle.dataset.local = 'access';
        toggle.checked = status.enabled;
        toggle.disabled = changing;
        toggle.onchange = () => void model.setEnabled(toggle.checked);
        label.prepend(toggle);
        item('p', 'This setting applies only to ' + editor + '. Each editor asks separately.');
      }
      if (!status.available) item('p', 'A compatible Neural Hub runtime is needed. Your manual still works.');
      else if (!status.installed) item('p', 'Hub can copy a verified Studio download or download LFM3-1.7B once for all four editors. Allow about 1.1 GB for the shared copy. Review the model license in Hub before setup, then return here to turn it on.');
      else if (!status.ready) item('p','The shared model is unavailable right now. Check its status in Neural Hub.');
      item('p', 'Inference uses memory and power. Turning it off here keeps the shared files for the other editors. Removing them in Hub affects every editor.');
      button('manage', status.installed ? 'Manage in Neural Hub…' : 'Set up in Neural Hub…', () => void model.manage());
    } else {
      item('p','Local AI is optional. Open a compatible Neural Hub on this computer, then check again. The manual works while Hub is offline.');
    }
    if (issue) item('p',issue).setAttribute('role','alert');
    button('refresh', 'Check again', () => void model.refresh());
    if (pendingFocus && !changing) {
      const items = Array.from(root.querySelectorAll('[data-local]'));
      const next = items.find(el => el.dataset.local === pendingFocus) ?? items.at(-1);
      pendingFocus = undefined;
      next?.focus({preventScroll:true});
    }
  }
  draw();
  const stop = model.subscribe(draw);
  void model.refresh();
  return stop;
}
