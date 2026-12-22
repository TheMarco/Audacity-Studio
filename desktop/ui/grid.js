import { RATE, validGrid, DIVISIONS, UNITS } from './session.js';

const FINE_ORDER = ['1/32', '1/16', '1/8', '1/4', '1/2', '1/1', 'bar'];
const MAX_TICKS = 400;
const MIN_PX = 8;

export function defaultGrid() {
  return { mode: 'time', seconds: 0.1 };
}

function num(v) {
  return typeof v === 'number' && Number.isFinite(v) ? v : null;
}

export function quarterFrames(bpm) {
  return (60 / bpm) * RATE;
}

export function barFrames(bpm, beats, unit) {
  return quarterFrames(bpm) * 4 * beats / unit;
}

export function spacingFrames(grid) {
  const g = validGrid(grid) ? grid : defaultGrid();
  if (g.mode === 'time') return Math.max(1, g.seconds * RATE);
  const q = quarterFrames(g.bpm);
  const bar = barFrames(g.bpm, g.beats, g.unit);
  let base;
  switch (g.division) {
    case 'bar': return Math.max(1, bar);
    case '1/1': base = 4 * q; break;
    case '1/2': base = 2 * q; break;
    case '1/4': base = q; break;
    case '1/8': base = q / 2; break;
    case '1/16': base = q / 4; break;
    case '1/32': base = q / 8; break;
    default: base = q / 2;
  }
  if (g.triplet) base = base * 2 / 3;
  return Math.max(1, base);
}

export function isMusical(grid) {
  return validGrid(grid) && grid.mode === 'musical';
}

export function snapFrame(frame, grid) {
  const f = Number.isFinite(frame) ? frame : 0;
  const spacing = spacingFrames(grid);
  return Math.max(0, Math.round(Math.round(f / spacing) * spacing));
}

export function gridLabel(grid) {
  const g = validGrid(grid) ? grid : defaultGrid();
  if (g.mode === 'time') {
    const ms = g.seconds * 1000;
    if (g.seconds >= 1) {
      const s = g.seconds;
      return `${Number.isInteger(s) ? s : Math.round(s * 100) / 100} s`;
    }
    return `${Math.round(ms * 100) / 100} ms`;
  }
  if (g.division === 'bar') return 'Bar';
  return g.division + (g.triplet ? 'T' : '');
}

function divisionSpacing(division, triplet, bpm, beats, unit) {
  return spacingFrames({ mode: 'musical', bpm, beats, unit, division, triplet: division === 'bar' ? false : triplet });
}

export function gridTicks(grid, startFrame, endFrame, pixelsPerFrame) {
  if (!isMusical(grid)) return [];
  let a = Math.floor(Number.isFinite(startFrame) ? startFrame : 0);
  let b = Math.ceil(Number.isFinite(endFrame) ? endFrame : 0);
  const ppf = num(pixelsPerFrame);
  if (ppf === null || ppf <= 0 || b <= a) return [];
  if (a < 0) a = 0;
  const { bpm, beats, unit } = grid;
  const bar = Math.max(1, barFrames(bpm, beats, unit));
  let idx = FINE_ORDER.indexOf(grid.division);
  if (idx < 0) idx = 2;
  let level = grid.division;
  let spacing = divisionSpacing(level, grid.triplet, bpm, beats, unit);
  while (idx < FINE_ORDER.length - 1 && spacing * ppf < MIN_PX) {
    idx += 1;
    level = FINE_ORDER[idx];
    spacing = divisionSpacing(level, false, bpm, beats, unit);
  }
  let step = spacing;
  if (step * ppf < MIN_PX) {
    step *= Math.ceil(MIN_PX / (step * ppf));
  }
  const count = Math.floor((b - a) / step) + 1;
  if (count > MAX_TICKS) {
    step *= Math.ceil(count / MAX_TICKS);
  }
  // Bar lines are independent of note divisions in odd meters.
  const stride = Math.max(1, Math.ceil(54 / (bar * ppf)), Math.ceil((b-a) / (bar*MAX_TICKS)));
  const period = bar * stride;
  const ticks = [];
  for(let j=Math.ceil(a/period); j*period<=b && ticks.length<MAX_TICKS; j++){
    ticks.push({frame:Math.round(j*period),major:true,label:String(j*stride+1)});
  }
  if(ticks.length>=MAX_TICKS)return ticks;
  const first = Math.ceil(a / step);
  for (let k = first; ; k += 1) {
    const frame = Math.round(k * step);
    if (frame > b) break;
    if (ticks.length >= MAX_TICKS) break;
    if(Math.abs(frame-Math.round(frame/period)*period)*ppf>MIN_PX/2)
      ticks.push({frame,major:false,label:''});
  }
  return ticks.sort((a,b)=>a.frame-b.frame);
}

function el(tag, attrs = {}, text = '') {
  const n = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (k === 'class') n.className = v;
    else n.setAttribute(k, v);
  }
  if (text) n.textContent = text;
  return n;
}

export function editGrid(grid) {
  if (typeof document === 'undefined' || typeof document.createElement !== 'function') {
    return Promise.resolve(null);
  }
  const current = validGrid(grid) ? grid : defaultGrid();
  const musical = current.mode === 'musical' ? current : { mode: 'musical', bpm: 120, beats: 4, unit: 4, division: '1/8', triplet: false };
  const timed = current.mode === 'time' ? current : defaultGrid();
  return new Promise(resolve => {
    const dialog = el('dialog', { class: 'studio-grid-dialog' });
    const form = el('form', { class: 'studio-grid-form', method: 'dialog' });
    form.innerHTML = '';
    const title = el('h2', { class: 'studio-grid-title' }, 'Grid');
    form.append(title);
    const modeRow = el('label', { class: 'studio-grid-row' }, 'Mode ');
    const mode = el('select', { class: 'studio-grid-input', name: 'mode' });
    for (const [v, t] of [['time', 'Time'], ['musical', 'Musical']]) {
      const o = el('option', { value: v }, t);
      if (current.mode === v) o.selected = true;
      mode.append(o);
    }
    modeRow.append(mode);
    form.append(modeRow);
    const timeRow = el('label', { class: 'studio-grid-row studio-grid-time' }, 'Step ');
    const seconds = el('select', { class: 'studio-grid-input', name: 'seconds' });
    for (const s of [0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1]) {
      const o = el('option', { value: String(s) }, s >= 1 ? `${s} s` : `${Math.round(s * 1000)} ms`);
      if (Math.abs((timed.seconds ?? 0.1) - s) < 1e-9) o.selected = true;
      seconds.append(o);
    }
    timeRow.append(seconds);
    form.append(timeRow);
    const musWrap = el('div', { class: 'studio-grid-musical' });
    const bpmRow = el('label', { class: 'studio-grid-row' }, 'Tempo (BPM) ');
    const bpm = el('input', { class: 'studio-grid-input', name: 'bpm', type: 'number', min: '20', max: '400', step: 'any' });
    bpm.value = String(musical.bpm ?? 120);
    bpmRow.append(bpm);
    musWrap.append(bpmRow);
    const sigRow = el('label', { class: 'studio-grid-row' }, 'Time signature ');
    const beats = el('input', { class: 'studio-grid-input studio-grid-small', name: 'beats', type: 'number', min: '1', max: '16', step: '1' });
    beats.value = String(musical.beats ?? 4);
    const unit = el('select', { class: 'studio-grid-input studio-grid-small', name: 'unit' });
    for (const u of UNITS) {
      const o = el('option', { value: String(u) }, String(u));
      if ((musical.unit ?? 4) === u) o.selected = true;
      unit.append(o);
    }
    sigRow.append(beats, document.createTextNode(' / '), unit);
    musWrap.append(sigRow);
    const divRow = el('label', { class: 'studio-grid-row' }, 'Division ');
    const division = el('select', { class: 'studio-grid-input', name: 'division' });
    for (const d of DIVISIONS) {
      const o = el('option', { value: d }, d === 'bar' ? 'Bar' : d);
      if ((musical.division ?? '1/8') === d) o.selected = true;
      division.append(o);
    }
    divRow.append(division);
    musWrap.append(divRow);
    const tripRow = el('label', { class: 'studio-grid-row studio-grid-check' });
    const triplet = el('input', { name: 'triplet', type: 'checkbox' });
    if (musical.triplet) triplet.checked = true;
    tripRow.append(triplet, document.createTextNode(' Triplet'));
    musWrap.append(tripRow);
    form.append(musWrap);
    const err = el('p', { class: 'studio-grid-error', role: 'alert' });
    form.append(err);
    const actions = el('div', { class: 'studio-grid-actions' });
    const cancel = el('button', { value: 'cancel', formnovalidate: '' }, 'Cancel');
    const save = el('button', { value: 'save', class: 'studio-grid-primary' }, 'Done');
    actions.append(cancel, save);
    form.append(actions);
    dialog.append(form);
    document.body.append(dialog);
    const sync = () => {
      const m = mode.value === 'musical';
      timeRow.hidden = m;
      bpm.disabled=beats.disabled=!m;
      musWrap.hidden = !m;
      err.textContent = '';
    };
    mode.onchange = sync;
    sync();
    const done = value => {
      dialog.close();
      dialog.remove();
      resolve(value);
    };
    cancel.onclick = e => { e.preventDefault(); done(null); };
    dialog.oncancel = () => done(null);
    dialog.onclose = () => { if (dialog.isConnected) { dialog.remove(); resolve(null); } };
    cancel.type='button';
    form.onsubmit = e => {
      e.preventDefault();
      if (mode.value === 'time') {
        const s = Number(seconds.value);
        if (!Number.isFinite(s) || s < 0.001 || s > 60) { err.textContent = 'Pick a step between 1 ms and 60 s.'; return; }
        done({ mode: 'time', seconds: s });
        return;
      }
      const b = Number(bpm.value);
      const n = Number(beats.value);
      const u = Number(unit.value);
      const d = String(division.value);
      if (!Number.isFinite(b) || b < 20 || b > 400) { err.textContent = 'Tempo must be 20–400 BPM.'; return; }
      if (!Number.isInteger(n) || n < 1 || n > 16) { err.textContent = 'Beats must be 1–16.'; return; }
      if (!UNITS.includes(u)) { err.textContent = 'Unit must be 1, 2, 4, 8, 16 or 32.'; return; }
      if (!DIVISIONS.includes(d)) { err.textContent = 'Pick a division.'; return; }
      done({ mode: 'musical', bpm: b, beats: n, unit: u, division: d, triplet: triplet.checked });
    };
    try { dialog.showModal(); } catch { done(null); }
  });
}
