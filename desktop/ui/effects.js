// Studio effects browser: dependency-free ES module dialog for process effects.
//
// Engine contracts (swiftui/engine/src):
// - engine_effects.cpp: catalog entries carry {id,name,vendor,family,category,
//   effectType,realtime,supportsSpectral,hasNativeUI}; studioEffectType maps
//   EffectTypeProcess -> 2. Only effectType 2 is shown, spectral entries are
//   hidden, VST3 and Nyquist families stay included.
// - serializeEffectParamsJson: spec is {name,description,params:[{key,label,
//   unit,type,value,default,min,max,step,options,numericText}]} with type in
//   {bool,int,double,string,enum}. Enum choices arrive as `options`
//   (also accepted as `choices`); Nyquist entries may omit `default`.
// - updateEffectParams: only supplied keys are applied, so unchanged values
//   are omitted; `__duration` is reserved for Generate effects. Processed
//   audio may change length, so output frames are never assumed.
// - engine_transport.cpp loudness JSON: {integratedLufs,loudnessRangeLu,
//   samplePeakMaxDbfs,truePeakMaxDbtp,hasSignal}.
//
// No DOM is touched at import time; the dialog is built inside editEffects().
import {resolveProcessor,sameProcessor} from './source-fx.js';

export const PROCESS_EFFECT_TYPE = 2;

export function isProcessEffect(entry) {
  if (!entry || typeof entry !== 'object') return false;
  return Number(entry.effectType) === PROCESS_EFFECT_TYPE && !entry.supportsSpectral;
}

export function filterProcessEffects(list) {
  if (!Array.isArray(list)) return [];
  return list.filter(isProcessEffect);
}

export function selectDefaultEffect(effects) {
  const list = Array.isArray(effects) ? effects : [];
  if (!list.length) return null;
  return list.find((e) => /normaliz/i.test(`${e?.name ?? ''} ${e?.id ?? ''}`)) ?? list[0];
}

function effectInfo({vendor,family,category}){
  // AU and VST3 categories already repeat the vendor in parentheses.
  const group=category===`${family} (${vendor})`?family:category;
  return [...new Set([vendor||family,group].filter(Boolean))].join(' · ');
}

export function effectCategories(effects) {
  const seen = new Set();
  for (const e of Array.isArray(effects) ? effects : []) {
    const c = typeof e?.category === 'string' && e.category ? e.category : 'Effects';
    seen.add(c);
  }
  return [...seen].sort((a, b) => a.localeCompare(b));
}

export function matchesQuery(entry, query) {
  const q = String(query ?? '').trim().toLowerCase();
  if (!q) return true;
  return [entry?.name, entry?.vendor, entry?.id, entry?.category, entry?.family]
    .some((v) => typeof v === 'string' && v.toLowerCase().includes(q));
}

// Enum choices arrive as `options` from C++; accept `choices`/`enumValues` too.
export function paramOptions(param) {
  if (!param || typeof param !== 'object') return [];
  for (const key of ['options', 'choices', 'enumValues']) {
    if (Array.isArray(param[key])) return param[key].map(String);
  }
  return [];
}

export function normalizeParam(param) {
  const p = param && typeof param === 'object' ? param : {};
  const key = String(p.key ?? '');
  let type = typeof p.type === 'string' ? p.type.toLowerCase() : '';
  if (type === 'float' || type === 'number') type = 'double';
  if (!type) {
    if (typeof p.value === 'boolean') type = 'bool';
    else if (typeof p.value === 'string') type = 'string';
    else if (Array.isArray(p.options ?? p.choices ?? p.enumValues)) type = 'enum';
    else type = 'double';
  }
  const options = type === 'enum' ? paramOptions(p) : [];
  const out = {
    key,
    label: p.label != null && p.label !== '' ? String(p.label) : key,
    unit: p.unit != null ? String(p.unit) : '',
    type,
    value: p.value,
    default: p.default !== undefined ? p.default : p.value,
    min: p.min,
    max: p.max,
    step: p.step,
    options,
    numericText: Boolean(p.numericText),
  };
  if (type === 'enum') {
    let v = typeof out.value === 'string' ? options.indexOf(out.value) : Math.round(Number(out.value));
    if (!Number.isFinite(v) || v < 0) v = 0;
    out.value = options.length ? Math.min(v, options.length - 1) : v;
    let d = typeof out.default === 'string' ? options.indexOf(out.default) : Math.round(Number(out.default));
    out.default = Number.isFinite(d) && d >= 0 ? d : out.value;
  }
  return out;
}

export function initialValues(params) {
  const out = {};
  for (const p of Array.isArray(params) ? params : []) {
    if (p && typeof p.key === 'string' && p.key) out[p.key] = p.value;
  }
  return out;
}

const finiteOr = (v, fallback) => (typeof v === 'number' && Number.isFinite(v) ? v : fallback);

export function coerceParamValue(param, raw) {
  const p = normalizeParam(param);
  if (!p.key) throw new Error('Parameter is missing its key');
  switch (p.type) {
    case 'bool': {
      if (typeof raw === 'boolean') return raw;
      if (typeof raw === 'number') return raw !== 0;
      if (typeof raw === 'string') {
        const s = raw.trim().toLowerCase();
        if (['true', '1', 'on', 'yes'].includes(s)) return true;
        if (['false', '0', 'off', 'no', ''].includes(s)) return false;
        throw new Error(`Invalid boolean for "${p.key}"`);
      }
      return Boolean(raw);
    }
    case 'enum': {
      const n = Number(raw);
      if (!Number.isFinite(n)) throw new Error(`Invalid choice for "${p.key}"`);
      let i = Math.round(n);
      if (p.options.length) i = Math.max(0, Math.min(i, p.options.length - 1));
      else if (i < 0) throw new Error(`Invalid choice for "${p.key}"`);
      return i;
    }
    case 'int': {
      const n = Number(raw);
      if (!Number.isFinite(n)) throw new Error(`Invalid number for "${p.key}"`);
      let v = Math.round(n);
      const lo = finiteOr(p.min, -Infinity), hi = finiteOr(p.max, Infinity);
      return Math.max(lo, Math.min(v, hi));
    }
    case 'double': {
      const n = Number(raw);
      if (!Number.isFinite(n)) throw new Error(`Invalid number for "${p.key}"`);
      const lo = finiteOr(p.min, -Infinity), hi = finiteOr(p.max, Infinity);
      return Math.max(lo, Math.min(n, hi));
    }
    case 'string':
      return raw == null ? '' : String(raw);
    default:
      return raw;
  }
}

// Only changed keys are sent to apply(); keys absent from `initial` (such as
// a duration override) always pass through so duration changes are allowed.
export function buildChangedParams(initial, current) {
  const base = initial && typeof initial === 'object' ? initial : {};
  const now = current && typeof current === 'object' ? current : {};
  const out = {};
  for (const [key, value] of Object.entries(now)) {
    if (!Object.prototype.hasOwnProperty.call(base, key)) {
      out[key] = value;
      continue;
    }
    const a = base[key];
    const same = a === value ||
      (typeof a === 'number' && typeof value === 'number' && Number.isNaN(a) && Number.isNaN(value));
    if (!same) out[key] = value;
  }
  return out;
}

// Fresh planar copy: validates shape, never aliases the input, and keeps
// whatever length the effect returned (duration may change).
export function copyPlanar(channels) {
  if (!Array.isArray(channels) || !channels.length) throw new Error('Effect returned no audio channels');
  return channels.map((ch, i) => {
    if (ch instanceof Float32Array) return new Float32Array(ch);
    if (Array.isArray(ch) || ArrayBuffer.isView(ch)) return Float32Array.from(ch);
    throw new Error(`Effect returned a bad channel at index ${i}`);
  });
}

const loudNum = (v, unit) => (typeof v === 'number' && Number.isFinite(v) ? `${v.toFixed(1)} ${unit}` : '—');

export function formatLoudness(m) {
  const r = m && typeof m === 'object' ? m : {};
  return [
    `Integrated: ${loudNum(r.integratedLufs, 'LUFS')}`,
    `Loudness range: ${loudNum(r.loudnessRangeLu, 'LU')}`,
    `Sample peak: ${loudNum(r.samplePeakMaxDbfs, 'dBFS')}`,
    `True peak: ${loudNum(r.truePeakMaxDbtp, 'dBTP')}`,
    `Signal: ${r.hasSignal ? 'yes' : 'no signal'}`,
  ].join('\n');
}

const skeleton = `
<header class="fx-head"><div><strong>Effects</strong><span class="fx-clip"></span></div><button type="button" class="fx-x" aria-label="Close">✕</button></header>
<div class="fx-toolbar">
  <input class="fx-search" type="search" placeholder="Search effects…" aria-label="Search effects">
  <select class="fx-category" aria-label="Filter by category"></select>
  <button type="button" class="fx-analyze">Analyze loudness</button>
</div>
<div class="fx-body">
  <ul class="fx-list" role="listbox" aria-label="Effects" tabindex="0"></ul>
  <section class="fx-detail">
    <h3 class="fx-name"></h3>
    <p class="fx-meta"></p>
    <p class="fx-desc"></p>
    <dl class="fx-loud" hidden></dl>
    <fieldset class="fx-params" hidden><legend>Parameters</legend><div class="fx-rows"></div></fieldset>
    <p class="fx-error" role="alert" hidden></p>
    <div class="fx-status"><progress class="fx-progress" hidden></progress><span class="fx-status-text" role="status"></span></div>
  </section>
</div>
<footer class="fx-foot">
  <div class="fx-foot-group">
    <button type="button" class="fx-play-orig">▶ Original</button>
    <button type="button" class="fx-preview" disabled>Preview</button>
    <button type="button" class="fx-play-proc" disabled>▶ Processed</button>
  </div>
  <div class="fx-foot-group">
    <button type="button" class="fx-reset" disabled>Reset</button>
    <button type="button" class="fx-cancel">Cancel</button>
    <button type="button" class="fx-apply fx-primary" disabled>Apply</button>
  </div>
</footer>`;

function el(tag, cls, text) {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  if (text != null) node.textContent = text;
  return node;
}

function numericEditor(param, current, onChange) {
  const wrap = el('span', 'fx-num');
  const lo = finiteOr(param.min, -Infinity), hi = finiteOr(param.max, Infinity);
  const ranged = Number.isFinite(lo) && Number.isFinite(hi) && hi > lo && !param.numericText;
  let slider = null;
  if (ranged) {
    slider = el('input');
    slider.type = 'range';
    slider.min = String(lo);
    slider.max = String(hi);
    slider.step = param.type==='int' ? '1' : finiteOr(param.step, 0)>0 ? String(param.step) : 'any';
    slider.value = String(current);
    slider.setAttribute('aria-label', `${param.label} slider`);
    wrap.append(slider);
  }
  const box = el('input', 'fx-box');
  box.type = 'number';
  if (Number.isFinite(lo)) box.min = String(lo);
  if (Number.isFinite(hi)) box.max = String(hi);
  box.step = param.type==='int' ? '1' : 'any';
  box.value = String(current);
  box.setAttribute('aria-label', param.label);
  wrap.append(box);
  let last = current;
  const commit = (raw, fromSlider) => {
    if (raw === '' || !Number.isFinite(Number(raw))) {
      box.value = String(last);
      return;
    }
    const value = coerceParamValue(param, raw);
    last = value;
    if (slider && !fromSlider) slider.value = String(value);
    box.value = String(value);
    onChange(value);
  };
  if (slider) slider.oninput = () => commit(slider.value, true);
  box.onchange = () => commit(box.value);
  box.onkeydown = (e) => { if (e.key === 'Enter') { e.preventDefault(); commit(box.value); } };
  return { node: wrap, commit, sync: (v) => { last=v; box.value = String(v); if (slider) slider.value = String(v); } };
}

// Opens the effects browser for one clip. `channels` is treated as immutable.
// Resolves with NEW planar Float32Array[] on Apply, null on close.
export async function editEffects({ name, channels, rate, catalog, parameters, apply, loudness, repairError, sourceSlot, sourceMode=false }) {
  if (typeof document === 'undefined') throw new Error('editEffects needs a browser DOM');
  if (typeof catalog !== 'function' || typeof parameters !== 'function' || typeof apply !== 'function') {
    throw new Error('editEffects needs catalog, parameters and apply callbacks');
  }
  const source = copyPlanar(channels);
  const sampleRate = Number.isFinite(rate) && rate > 0 ? rate : 48000;

  return new Promise((resolve) => {
    const dialog = el('dialog', 'fx-dialog');
    dialog.innerHTML = skeleton;
    const $ = (sel) => dialog.querySelector(sel);
    $('.fx-clip').textContent = name ? ` — ${name}` : '';
    document.body.append(dialog);
    dialog.showModal();

    const listEl = $('.fx-list'), rowsEl = $('.fx-rows'), errorEl = $('.fx-error');
    const statusEl = $('.fx-status-text'), progressEl = $('.fx-progress');
    const nameEl = $('.fx-name'), metaEl = $('.fx-meta'), descEl = $('.fx-desc'), loudEl = $('.fx-loud');
    const searchEl = $('.fx-search'), categoryEl = $('.fx-category');
    const playOrigBtn = $('.fx-play-orig'), previewBtn = $('.fx-preview'), playProcBtn = $('.fx-play-proc');
    const resetBtn = $('.fx-reset'), cancelBtn = $('.fx-cancel'), applyBtn = $('.fx-apply');
    const analyzeBtn = $('.fx-analyze');

    if(sourceMode)applyBtn.textContent=sourceSlot?'Update processor':'Add processor';
    let all = [], selected = null, params = [], initial = {}, current = {};
    let alternatives = [];
    let cache = null, busy = false, measuring = false, settled = false, request = 0;
    let audioCtx = null, activeSource = null;
    const editors = new Map();

    const showError = (err) => {
      errorEl.textContent = err instanceof Error ? err.message : String(err ?? 'Something went wrong');
      errorEl.hidden = false;
    };
    const clearError = () => { errorEl.hidden = true; errorEl.textContent = ''; };
    const setStatus = (text, pending) => {
      statusEl.textContent = text;
      progressEl.hidden = !pending;
    };
    const stopAudio = () => {
      if (activeSource) { try { activeSource.stop(); } catch { /* already stopped */ } activeSource = null; }
    };
    const finish = (value) => {
      if (settled) return;
      settled = true;
      request++;
      stopAudio();
      if (audioCtx) { audioCtx.close().catch(() => {}); audioCtx = null; }
      try { dialog.close(); } catch { /* already closed */ }
      dialog.remove();
      resolve(value);
    };

    const ctxOf = async () => {
      const Ctor = globalThis.AudioContext ?? globalThis.webkitAudioContext;
      if (!Ctor) throw new Error('Audio preview is not available in this browser');
      audioCtx ??= new Ctor();
      if (audioCtx.state === 'suspended') await audioCtx.resume();
      return audioCtx;
    };
    const playPlanar = async (data, what) => {
      stopAudio();
      try {
        const ctx = await ctxOf();
        const frames = Math.max(...data.map((ch) => ch.length));
        if (!Number.isFinite(frames) || frames <= 0) throw new Error(`Nothing to play for ${what}`);
        const buffer = ctx.createBuffer(data.length, frames, sampleRate);
        data.forEach((ch, i) => {
          if (i < buffer.numberOfChannels) buffer.getChannelData(i).set(ch.subarray(0, Math.min(ch.length, frames)));
        });
        const src = ctx.createBufferSource();
        src.buffer = buffer;
        src.connect(ctx.destination);
        src.onended = () => { if (activeSource === src) activeSource = null; };
        src.start();
        activeSource = src;
      } catch (err) { showError(err); }
    };

    const visible = () => all.filter((e) =>
      (categoryEl.value === '' || (e.category || 'Effects') === categoryEl.value) && matchesQuery(e, searchEl.value));

    const renderParams = () => {
      editors.clear();
      rowsEl.replaceChildren();
      if (!params.length) {
        rowsEl.append(el('p', 'fx-empty', 'This effect has no adjustable parameters.'));
        return;
      }
      for (const p of params) {
        const row = el('label', 'fx-row');
        const head = el('span', 'fx-label', p.label.replace(/([a-z])([A-Z])/g,'$1 $2'));
        const hintBits = [p.unit, (p.type === 'int' || p.type === 'double') &&
          Number.isFinite(finiteOr(p.min, NaN)) && Number.isFinite(finiteOr(p.max, NaN)) ? `${Number(Number(p.min).toPrecision(5))}…${Number(Number(p.max).toPrecision(5))}` : '']
          .filter(Boolean).join(' · ');
        if (hintBits) head.append(el('small', 'fx-hint', hintBits));
        row.append(head);
        const holder = el('span', 'fx-control');
        const onChange = (value) => { current[p.key] = value; cache=null; playProcBtn.disabled=true; };
        if (p.type === 'bool') {
          const box = el('input');
          box.type = 'checkbox';
          box.checked = current[p.key] === true;
          box.onchange = () => onChange(box.checked);
          holder.append(box);
          editors.set(p.key, { sync: (v) => { box.checked = v === true; } });
        } else if (p.type === 'enum') {
          const select = el('select');
          p.options.forEach((opt, i) => select.append(el('option', '', opt)));
          select.selectedIndex = Math.max(0, current[p.key] | 0);
          select.onchange = () => onChange(select.selectedIndex);
          holder.append(select);
          editors.set(p.key, { sync: (v) => { select.selectedIndex = Math.max(0, v | 0); } });
        } else if (p.type === 'int' || p.type === 'double') {
          const editor = numericEditor(p, current[p.key], onChange);
          holder.append(editor.node);
          editors.set(p.key, editor);
        } else {
          const box = el('input', 'fx-text');
          box.type = 'text';
          box.value = current[p.key] ?? '';
          box.onchange = () => {
            try { clearError(); onChange(coerceParamValue(p, box.value)); }
            catch (err) { box.value = String(current[p.key] ?? ''); showError(err); }
          };
          holder.append(box);
          editors.set(p.key, { sync: (v) => { box.value = String(v ?? ''); } });
        }
        row.append(holder);
        rowsEl.append(row);
      }
    };

    const loadParams = async (entry, seen) => {
      setStatus(`Loading ${entry.name}…`, true);
      applyBtn.disabled = previewBtn.disabled = resetBtn.disabled = playProcBtn.disabled = true;
      cache=null; stopAudio();
      nameEl.textContent=entry.name;
      metaEl.textContent=effectInfo(entry);
      descEl.textContent='';
      $('.fx-params').hidden=true;
      params = [];
      renderParams();
      try {
        const spec = await parameters(entry.id);
        if (seen !== request) return;
        const raw = Array.isArray(spec) ? spec : spec?.params ?? [];
        params = raw.map(normalizeParam).filter((p) => p.key);
        initial = initialValues(params);
        current = { ...initial };
        if(sourceSlot&&sameProcessor(sourceSlot.id,entry)){
          for(const p of params)if(Object.hasOwn(sourceSlot.params,p.key))
            current[p.key]=coerceParamValue(p,sourceSlot.params[p.key]);
        }
        cache = null;
        playProcBtn.disabled = true;
        nameEl.textContent = spec && typeof spec === 'object' && spec.name ? String(spec.name) : entry.name;
        descEl.textContent = spec && typeof spec === 'object' && spec.description ? String(spec.description) : '';
        renderParams();
        $('.fx-params').hidden=false;
        if(entry.id==='builtin:Repair'){
          const count=source[0].length;
          rowsEl.replaceChildren(el('p','fx-empty',repairError||'Repair will rebuild the selection from the surrounding audio.'));
          setStatus(`${count.toLocaleString()} ${count===1?'sample':'samples'} selected · 128 maximum`,false);
          applyBtn.disabled=previewBtn.disabled=Boolean(repairError);
          return;
        }
        applyBtn.disabled = previewBtn.disabled = resetBtn.disabled = false;
        setStatus(`${params.length} parameter${params.length === 1 ? '' : 's'} ready.`, false);
      } catch (err) {
        if (seen !== request) return;
        nameEl.textContent = entry.name;
        descEl.textContent = '';
        setStatus('', false);
        showError(err);
      }
    };

    const renderList = () => {
      const shown = visible();
      listEl.replaceChildren();
      if (!shown.length) {
        listEl.append(el('li', 'fx-empty', 'No process effects match.'));
        return;
      }
      for (const entry of shown) {
        const item = el('li', 'fx-item', entry.name);
        item.setAttribute('role', 'option');
        item.tabIndex = 0;
        const sub = effectInfo(entry);
        if (sub) item.append(el('small', 'fx-sub', sub));
        if (alternatives.includes(entry)) {
          item.append(el('small','fx-sub',entry.id.slice(5,entry.id.lastIndexOf(';'))));
        }
        item.setAttribute('aria-selected', String(selected?.id === entry.id));
        if (selected && selected.id === entry.id) item.classList.add('fx-active');
        const pick = () => {
          if (busy || (selected && selected.id === entry.id)) return;
          selected = entry;
          const old=listEl.querySelector('.fx-active');
          old?.classList.remove('fx-active');
          old?.setAttribute('aria-selected','false');
          item.classList.add('fx-active');
          item.setAttribute('aria-selected','true');
          clearError();
          loadParams(entry, ++request);
        };
        item.onclick = pick;
        item.onkeydown = (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); pick(); } };
        listEl.append(item);
      }
    };

    const refreshCategories = () => {
      const keep = categoryEl.value;
      categoryEl.replaceChildren();
      categoryEl.append(el('option', '', 'All categories'));
      categoryEl.firstChild.value = '';
      for (const c of effectCategories(all)) {
        const opt = el('option', '', c);
        opt.value = c;
        categoryEl.append(opt);
      }
      categoryEl.value = [...categoryEl.options].some((o) => o.value === keep) ? keep : '';
    };

    const processCurrent = async (closeAfter) => {
      if (busy || !selected || applyBtn.disabled) return;
      busy = true; rowsEl.inert=true;
      const seen = ++request;
      clearError();
      setStatus(closeAfter ? 'Applying effect…' : 'Rendering preview…', true);
      for (const b of [previewBtn, applyBtn, playOrigBtn, playProcBtn, resetBtn, analyzeBtn]) b.disabled = true;
      try {
        const fingerprint = JSON.stringify(current);
        if (!cache || cache.id !== selected.id || cache.fingerprint !== fingerprint) {
          const changed = buildChangedParams(initial, current);
          const out = await apply(selected.id, changed);
          if (seen !== request) return;
          cache = { id: selected.id, fingerprint, data: copyPlanar(out) };
          playProcBtn.disabled = false;
        }
        const frames = cache.data[0]?.length ?? 0;
        setStatus(`Ready: ${cache.data.length} channel${cache.data.length === 1 ? '' : 's'}, ${frames} frames.`, false);
        if (closeAfter) finish(sourceMode?{
          slot:{id:selected.id,name:selected.name,bypass:false,params:buildChangedParams(initial,current)},
          channels:cache.data
        }:cache.data);
      } catch (err) {
        if (seen !== request) return;
        setStatus('', false);
        showError(err);
      } finally {
        if (seen === request) {
          busy = false;rowsEl.inert=false;
          for (const b of [previewBtn, playOrigBtn, resetBtn, analyzeBtn]) b.disabled = false;
          playProcBtn.disabled = !cache;
          applyBtn.disabled = !params;
          setStatus(statusEl.textContent, false);
        }
      }
    };

    searchEl.oninput = renderList;
    categoryEl.onchange = renderList;
    playOrigBtn.onclick = () => playPlanar(source, 'the original clip');
    playProcBtn.onclick = () => { if (cache) playPlanar(cache.data, 'the processed clip'); };
    previewBtn.onclick = () => processCurrent(false);
    applyBtn.onclick = () => processCurrent(true);
    resetBtn.onclick = () => {
      if (busy) return;
      current = Object.fromEntries(params.map((p) => [p.key, p.default]));
      for (const [key, editor] of editors) editor.sync(current[key]);
      cache = null;
      playProcBtn.disabled = true;
      clearError();
      setStatus('Parameters reset to defaults.', false);
    };
    cancelBtn.onclick = () => finish(null);
    $('.fx-x').onclick = () => finish(null);
    dialog.oncancel = (e) => { e.preventDefault(); finish(null); };
    analyzeBtn.onclick = async () => {
      if (measuring || typeof loudness !== 'function') return;
      measuring = true;
      analyzeBtn.disabled = true;
      clearError();
      try {
        const m = await loudness();
        loudEl.replaceChildren();
        const rows = [
          ['Integrated', loudNum(m?.integratedLufs, 'LUFS')],
          ['Loudness range', loudNum(m?.loudnessRangeLu, 'LU')],
          ['Sample peak', loudNum(m?.samplePeakMaxDbfs, 'dBFS')],
          ['True peak', loudNum(m?.truePeakMaxDbtp, 'dBTP')],
          ['Signal', m?.hasSignal ? 'yes' : 'no signal'],
        ];
        for (const [term, text] of rows) {
          loudEl.append(el('dt', '', term));
          loudEl.append(el('dd', '', text));
        }
        loudEl.hidden = false;
      } catch (err) { showError(err); }
      finally { measuring = false; analyzeBtn.disabled = false; }
    };
    if (typeof loudness !== 'function') analyzeBtn.hidden = true;

    (async () => {
      const seen = request;
      setStatus('Loading effects…', true);
      try {
        const raw = await catalog();
        if (seen !== request) return;
        all = filterProcessEffects(Array.isArray(raw) ? raw : raw?.effects ?? []);
        refreshCategories();
        selected = sourceSlot ? resolveProcessor(sourceSlot.id,all) : selectDefaultEffect(visible())??selectDefaultEffect(all);
        if(sourceSlot&&!selected){
          alternatives=all.filter(entry=>sameProcessor(sourceSlot.id,entry));
          if(alternatives.length)all=[...alternatives,...all.filter(entry=>!alternatives.includes(entry))];
        }
        renderList();
        setStatus(all.length ? '' : 'No process effects found.', false);
        if (selected) {
          listEl.querySelector('.fx-active')?.scrollIntoView({block:'nearest'});
          await loadParams(selected, seen);
        } else if (sourceSlot) {
          nameEl.textContent = sourceSlot.name;
          descEl.textContent = alternatives.length ? 'Multiple installations match this plug-in. Choose one to use your saved settings.' :
            'This processor is unavailable. Choose a replacement or cancel to keep the rendered sound.';
          applyBtn.textContent='Replace processor';
        } else {
          nameEl.textContent = 'No effects';
          showError('The catalog returned no process (non-spectral) effects.');
        }
      } catch (err) {
        if (seen !== request) return;
        setStatus('', false);
        nameEl.textContent = 'No effects';
        showError(err);
      }
    })();
  });
}
