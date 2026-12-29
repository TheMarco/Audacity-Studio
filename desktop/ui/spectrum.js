// Spectral repair modal for Studio. Dependency-free ES module.
// No DOM access happens at import time; everything visual lives in editSpectrum().
//
// Pure helpers (synthSine, detectTone, log mapping, selection math, colormap and
// the spectrogram job) are exported for unit tests and reuse. Row 0 of
// spectrogram data is the TOP row (highest frequency); the center frequency of
// row r is unitToLogFreq(1 - (r + 0.5) / rows, fMin, fMax).

import {configureBrush} from "./spectral-brush.js";
import { captureNoisePrint, spectralDenoiseAsync } from "./noise.js";

export const SPECTRUM = {
  NFFT: 2048,
  DETECT_NFFT: 4096,
  COLS: 420,
  ROWS: 144,
  FMIN: 20,
  FLOOR_DB: -96,
  CEIL_DB: 0,
};

export const clamp = (x, lo, hi) => Math.min(hi, Math.max(lo, x));
export const clampInt = (x, lo, hi) => Math.round(clamp(x, lo, hi));

import { fftInPlace, hann } from './fft.js';
export { fftInPlace, hann };

// Hann-windowed magnitude spectrum in dBFS (full-scale sine of amplitude 1
// peaks near -6 dB because the Hann window halves coherent gain).
export function fftMagDb(frame) {
  const n = frame.length;
  const window = hann(n);
  const re = new Float64Array(n);
  const im = new Float64Array(n);
  for (let i = 0; i < n; i++) re[i] = frame[i] * window[i];
  fftInPlace(re, im);
  const out = new Float32Array(n / 2 + 1);
  const scale = 1 / (n / 2);
  for (let k = 0; k <= n / 2; k++) {
    const mag = Math.hypot(re[k], im[k]) * scale;
    out[k] = 20 * Math.log10(mag + 1e-12);
  }
  return out;
}

// Deterministic test/scratch tone. Returns fresh planar Float32Array channels.
export function synthSine({ freq, rate, frames, amplitude = 0.5, phase = 0, channels = 1 }) {
  if (!(freq > 0 && freq < rate / 2)) throw new RangeError("freq must be within (0, nyquist)");
  if (!Number.isInteger(rate) || rate <= 0) throw new RangeError("rate must be positive");
  if (!Number.isInteger(frames) || frames <= 0) throw new RangeError("frames must be positive");
  if (!Number.isFinite(amplitude)) throw new RangeError("amplitude must be finite");
  const out = [];
  for (let c = 0; c < channels; c++) {
    const ch = new Float32Array(frames);
    for (let i = 0; i < frames; i++) ch[i] = amplitude * Math.sin((2 * Math.PI * freq * i) / rate + phase);
    out.push(ch);
  }
  return out;
}

// Strongest bin at/above 30 Hz with parabolic interpolation for sub-bin accuracy.
export function peakOf(magsDb, rate) {
  const n = (magsDb.length - 1) * 2;
  let best = -1;
  let bestDb = -Infinity;
  for (let k = 0; k < magsDb.length; k++) {
    if ((k * rate) / n < 30) continue;
    if (magsDb[k] > bestDb) {
      bestDb = magsDb[k];
      best = k;
    }
  }
  if (best < 0) throw new Error("empty spectrum");
  let offset = 0;
  if (best > 0 && best < magsDb.length - 1) {
    const m1 = Math.pow(10, magsDb[best - 1] / 20);
    const m2 = Math.pow(10, magsDb[best] / 20);
    const m3 = Math.pow(10, magsDb[best + 1] / 20);
    const denom = m1 - 2 * m2 + m3;
    if (Number.isFinite(denom) && denom !== 0) offset = clamp(0.5 * (m1 - m3) / denom, -0.5, 0.5);
  }
  return { bin: best, freq: ((best + offset) * rate) / n, db: bestDb };
}

// Centered-window tone estimate for a mono buffer (averages stereo when given).
export function detectTone(monoOrChannels, rate, nfft = SPECTRUM.DETECT_NFFT) {
  const mono = Array.isArray(monoOrChannels) ? monoOrChannels : [monoOrChannels];
  const frames = mono[0].length;
  const window = hann(nfft);
  const re = new Float64Array(nfft);
  const im = new Float64Array(nfft);
  const center = Math.floor(frames / 2);
  for (let k = 0; k < nfft; k++) {
    const idx = center - Math.floor(nfft / 2) + k;
    let v = 0;
    if (idx >= 0 && idx < frames) {
      let sum = 0;
      for (const ch of mono) sum += ch[idx];
      v = sum / mono.length;
    }
    re[k] = v * window[k];
  }
  fftInPlace(re, im);
  const mags = new Float32Array(nfft / 2 + 1);
  const scale = 1 / (nfft / 2);
  for (let k = 0; k <= nfft / 2; k++) mags[k] = 20 * Math.log10(Math.hypot(re[k], im[k]) * scale + 1e-12);
  return peakOf(mags, rate);
}

// Log-frequency axis helpers. Unit 0 is fMin (bottom), unit 1 is fMax (top).
export function logFreqToUnit(f, fMin, fMax) {
  return clamp(Math.log(clamp(f, fMin, fMax) / fMin) / Math.log(fMax / fMin), 0, 1);
}
export function unitToLogFreq(u, fMin, fMax) {
  return fMin * Math.pow(fMax / fMin, clamp(u, 0, 1));
}

export const timeToFrame = (sec, rate) => Math.round(sec * rate);
export const frameToTime = (frame, rate) => frame / rate;

// Gain contract: -96 is spectral delete; otherwise a band EQ in [-24, +24].
export function normalizeGain(g) {
  if (!Number.isFinite(g)) return null;
  if (g === -96) return -96;
  return clamp(g, -24, 24);
}

// Clamp a selection into the clip; returns null when there is nothing to select.
export function normalizeSelection(sel, totalFrames, rate) {
  if (!sel || !Number.isInteger(totalFrames) || totalFrames <= 0) return null;
  if (!Number.isFinite(rate) || rate <= 0) return null;
  const { start, end, low, high } = sel;
  if (![start, end, low, high].every(Number.isFinite)) return null;
  const nyquist = rate / 2;
  const s = clampInt(Math.round(start), 0, totalFrames);
  const e = clampInt(Math.round(end), 0, totalFrames);
  const l = clamp(low, 0, nyquist);
  const h = clamp(high, 0, nyquist);
  if (!(e > s) || !(h > l)) return null;
  const gain = sel.gain === undefined ? 0 : normalizeGain(sel.gain);
  if (gain === null) return null;
  return { start: s, end: e, low: l, high: h, gain };
}

// Drag rectangle (plot px, y=0 at top) to a time/frequency selection.
export function rectToSelection(rect, box, view, rate, fMin = SPECTRUM.FMIN, fMax = rate / 2) {
  const x0 = clamp(Math.min(rect.x0, rect.x1), 0, box.w);
  const x1 = clamp(Math.max(rect.x0, rect.x1), 0, box.w);
  const y0 = clamp(Math.min(rect.y0, rect.y1), 0, box.h);
  const y1 = clamp(Math.max(rect.y0, rect.y1), 0, box.h);
  const span = Math.max(1, view.end - view.start);
  const start = view.start + (x0 / box.w) * span;
  const end = view.start + (x1 / box.w) * span;
  const high = unitToLogFreq(1 - y0 / box.h, fMin, fMax);
  const low = unitToLogFreq(1 - y1 / box.h, fMin, fMax);
  return normalizeSelection({ start, end, low, high, gain: rect.gain ?? 0 }, view.totalFrames, rate);
}

// Inverse of rectToSelection for overlay drawing and round-trip tests.
export function selectionToRect(sel, box, view, rate, fMin = SPECTRUM.FMIN, fMax = rate / 2) {
  const span = Math.max(1, view.end - view.start);
  return {
    x0: ((sel.start - view.start) / span) * box.w,
    x1: ((sel.end - view.start) / span) * box.w,
    y0: (1 - logFreqToUnit(sel.high, fMin, fMax)) * box.h,
    y1: (1 - logFreqToUnit(sel.low, fMin, fMax)) * box.h,
  };
}

// Null when the engine result is safe to return; otherwise a human-readable reason.
export function validateApplyResult(result, channels) {
  if (!Array.isArray(result) || result.length !== channels.length) {
    return `expected ${channels.length} channel(s), got ${Array.isArray(result) ? result.length : typeof result}`;
  }
  for (let i = 0; i < channels.length; i++) {
    if (!(result[i] instanceof Float32Array)) return `channel ${i} is not a Float32Array`;
    if (result[i].length !== channels[i].length) {
      return `channel ${i} has ${result[i].length} frames, expected ${channels[i].length}`;
    }
    if (result[i] === channels[i]) return `channel ${i} reuses the input buffer (must be new)`;
  }
  for (let i = 0; i < result.length; i++) {
    const ch = result[i];
    for (let k = 0; k < ch.length; k += 4091) {
      if (!Number.isFinite(ch[k])) return `channel ${i} holds a non-finite sample`;
    }
    if (ch.length && !Number.isFinite(ch[ch.length - 1])) return `channel ${i} holds a non-finite sample`;
  }
  return null;
}

// Perceptual magma-like ramp: black -> indigo -> magenta -> orange -> pale yellow.
const STOPS = [
  [0, 0, 0], [28, 18, 67], [85, 15, 109], [148, 38, 106],
  [200, 73, 71], [237, 121, 47], [252, 187, 101], [252, 255, 218],
];
export function colormap(t) {
  const u = clamp(t, 0, 1) * (STOPS.length - 1);
  const i = Math.min(STOPS.length - 2, Math.floor(u));
  const f = u - i;
  const a = STOPS[i];
  const b = STOPS[i + 1];
  return [
    Math.round(a[0] + (b[0] - a[0]) * f),
    Math.round(a[1] + (b[1] - a[1]) * f),
    Math.round(a[2] + (b[2] - a[2]) * f),
  ];
}

export function checksumSamples(channels) {
  let h = 0;
  for (const ch of channels) {
    h = (h * 31 + ch.length) | 0;
    for (let i = 0; i < ch.length; i += 4091) h = (h * 31 + Math.round(ch[i] * 1e6)) | 0;
  }
  return h;
}

// Bounded spectrogram job. Columns are computed incrementally via fillNext so
// the modal can paint progress on long clips. Reads inputs read-only; the mono
// mix is sampled per window, never copied wholesale, so memory stays flat.
export function createSpectrogramJob(channels, opts = {}) {
  const frames = channels[0].length;
  const rate = opts.rate;
  if (!Number.isFinite(rate) || rate <= 0) throw new RangeError("rate must be positive");
  const viewStart = clampInt(Math.round(opts.viewStart ?? 0), 0, frames);
  const viewEnd = clampInt(Math.round(opts.viewEnd ?? frames), 0, frames);
  if (!(viewEnd > viewStart)) throw new RangeError("empty spectrogram view");
  const nfft = opts.nfft ?? SPECTRUM.NFFT;
  if (nfft < 16 || (nfft & (nfft - 1)) !== 0) throw new RangeError("nfft must be a power of two");
  const viewLen = viewEnd - viewStart;
  const cols = clampInt(Math.round(opts.cols ?? Math.ceil((viewLen / nfft) * 2)), 24, SPECTRUM.COLS);
  const rows = clampInt(Math.round(opts.rows ?? SPECTRUM.ROWS), 24, 256);
  const fMin = opts.fMin ?? SPECTRUM.FMIN;
  const fMax = opts.fMax ?? rate / 2;
  const floorDb = opts.floorDb ?? SPECTRUM.FLOOR_DB;
  const window = hann(nfft);
  const re = new Float64Array(nfft);
  const im = new Float64Array(nfft);
  // Per-row FFT bin ranges, computed once.
  const ranges = new Uint16Array(rows * 2);
  for (let r = 0; r < rows; r++) {
    const fTop = unitToLogFreq(1 - r / rows, fMin, fMax);
    const fBottom = unitToLogFreq(1 - (r + 1) / rows, fMin, fMax);
    let b0 = Math.max(1, Math.floor((fBottom * nfft) / rate));
    let b1 = Math.max(b0, Math.ceil((fTop * nfft) / rate) - 1);
    b1 = Math.min(nfft / 2, b1);
    b0 = Math.min(b0, b1);
    ranges[r * 2] = b0;
    ranges[r * 2 + 1] = b1;
  }
  const data = new Float32Array(cols * rows);
  let next = 0;
  const count = channels.length;
  function fillColumn(c) {
    const center = viewStart + ((c + 0.5) / cols) * viewLen;
    const origin = Math.round(center - nfft / 2);
    re.fill(0);
    im.fill(0);
    for (let k = 0; k < nfft; k++) {
      const idx = origin + k;
      let v = 0;
      if (idx >= 0 && idx < frames) {
        let sum = 0;
        for (let ch = 0; ch < count; ch++) sum += channels[ch][idx];
        v = sum / count;
      }
      re[k] = v * window[k];
    }
    fftInPlace(re, im);
    const scale = 1 / (nfft / 2);
    for (let r = 0; r < rows; r++) {
      const b0 = ranges[r * 2];
      const b1 = ranges[r * 2 + 1];
      let peak = 0;
      for (let b = b0; b <= b1; b++) {
        const m = Math.hypot(re[b], im[b]) * scale;
        if (m > peak) peak = m;
      }
      data[c * rows + r] = 20 * Math.log10(peak + 1e-12);
    }
  }
  return {
    cols, rows, data, fMin, fMax, viewStart, viewEnd, floorDb,
    get filled() { return next; },
    get done() { return next >= cols; },
    fillNext(budget = 48) {
      const stop = Math.min(cols, next + Math.max(1, budget));
      while (next < stop) fillColumn(next++);
      return next >= cols;
    },
  };
}

export function computeSpectrogramSync(channels, opts = {}) {
  const job = createSpectrogramJob(channels, opts);
  job.fillNext(job.cols);
  return job;
}

// ---------------------------------------------------------------------------
// Modal UI. All DOM access happens inside editSpectrum(); importing this module
// is side-effect free and safe in Node or workers.
// ---------------------------------------------------------------------------

const PLOT = { l: 56, r: 10, t: 10, b: 24 };
const TIME_STEPS = [0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1, 2, 5, 10, 30, 60, 300];
const FREQ_TICKS = [30, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000];

function ensureCss(doc) {
  if (doc.querySelector("link[data-spx]")) return;
  const link = doc.createElement("link");
  link.rel = "stylesheet";
  link.dataset.spx = "1";
  try {
    link.href = new URL("./spectrum.css", import.meta.url).toString();
  } catch {
    link.href = "spectrum.css";
  }
  doc.head.appendChild(link);
}

function formatClock(sec) {
  const ms = Math.max(0, Math.round(sec * 1000));
  const m = Math.floor(ms / 60000);
  const s = Math.floor((ms % 60000) / 1000);
  return `${String(m).padStart(2, "0")}:${String(s).padStart(2, "0")}.${String(ms % 1000).padStart(3, "0")}`;
}

function formatFreq(hz) {
  return hz >= 1000 ? `${(hz / 1000).toFixed(hz >= 10000 ? 0 : 1)} kHz` : `${Math.round(hz)} Hz`;
}

function validateInputs({ name, channels, rate, apply }) {
  if (!Array.isArray(channels) || (channels.length !== 1 && channels.length !== 2)) {
    throw new TypeError("channels must be 1 or 2 Float32Array (mono or stereo)");
  }
  const frames = channels[0]?.length;
  if (!(channels[0] instanceof Float32Array) || !Number.isInteger(frames) || frames <= 0) {
    throw new RangeError("channels must hold a nonzero frame length");
  }
  for (const ch of channels) {
    if (!(ch instanceof Float32Array) || ch.length !== frames) {
      throw new TypeError("channels must be planar Float32Array of equal length");
    }
  }
  if (!Number.isInteger(rate) || rate <= 0 || rate > 384000) {
    throw new RangeError("rate must be a positive integer sample rate");
  }
  if (typeof apply !== "function") throw new TypeError("apply must be a function");
  return { name: typeof name === "string" && name ? name : "Clip", frames, nyquist: rate / 2 };
}

// Polished dark spectral-repair modal. Resolves with NEW planar Float32Array[]
// on Apply, or null on cancel/escape. Never mutates `channels`.
export async function editSpectrum(args) {
  const { name, channels, rate, apply } = args ?? {};
  const meta = validateInputs({ name, channels, rate, apply });
  const doc = globalThis.document;
  if (!doc || !doc.createElement || !doc.body) {
    throw new Error("editSpectrum requires a browser DOM");
  }
  const frames = meta.frames;
  const before = checksumSamples(channels);
  ensureCss(doc);

  return new Promise((resolve) => {
    let sel = null; // {start,end,low,high,gain} or null
    let view = { start: 0, end: frames, totalFrames: frames };
    let busy = false;
    let settled = false;
    let job = null;
    let paintToken = 0;
    let actx = null;
    let srcNode = null;
    let previewId = 0;
    let zoomed = false;
    let noisePrint = null;
    let noiseStrength = 0.6;

    const dialog = doc.createElement("dialog");
    dialog.className = "spx";
    dialog.setAttribute("aria-labelledby", "spx-title");
    dialog.innerHTML = `
      <div class="spx-wrap">
        <header class="spx-head">
          <div class="spx-id">
            <h2 id="spx-title">Spectral repair</h2>
            <p class="spx-sub"></p>
          </div>
          <button type="button" class="spx-paint" aria-pressed="false">Spectral brush</button>
          <button type="button" class="spx-x" aria-label="Close without applying">&times;</button>
        </header>
        <p class="spx-hint">Drag a rectangle on the spectrogram to pick time and frequency, then fine-tune below. Time runs left to right; frequency is log scale, low at the bottom.</p>
        <div class="spx-brush">
          <select class="spx-operation" aria-label="Brush operation"><option value="reduce">Attenuate</option><option value="interpolate">Interpolate</option></select>
          <label>Size <input class="spx-radius" type="range" min="2" max="40" value="9"></label>
          <label>Feather <input class="spx-feather" type="range" min="0" max="100" value="50"></label>
          <label>Gain <input class="spx-depth" type="range" min="-96" max="-1" value="-24"></label>
          <button class="spx-erase" aria-pressed="false">Eraser</button><button class="spx-unpaint">Undo stroke</button>
        </div>
        <div class="spx-stage">
          <canvas class="spx-view" tabindex="0" role="img"></canvas>
        </div>
        <div class="spx-bar">
          <progress class="spx-progress" max="100" value="0" hidden></progress>
          <span class="spx-status" aria-live="polite">Preparing…</span>
        </div>
        <p class="spx-error" role="alert" hidden></p>
        <fieldset class="spx-fields">
          <legend>Selection</legend>
          <label>Start (s)<input class="spx-start" type="number" min="0" step="0.001" inputmode="decimal"></label>
          <label>End (s)<input class="spx-end" type="number" min="0" step="0.001" inputmode="decimal"></label>
          <label>Low (Hz)<input class="spx-low" type="number" min="0" step="1" inputmode="decimal"></label>
          <label>High (Hz)<input class="spx-high" type="number" min="0" step="1" inputmode="decimal"></label>
          <label>Gain (dB)<input class="spx-gain" type="number" min="-96" max="24" step="0.5" value="-12" inputmode="decimal"></label>
        </fieldset>
        <div class="spx-gainrow">
          <input class="spx-slider" type="range" min="-24" max="24" step="0.5" value="-12" aria-label="Band gain in decibels">
          <button type="button" class="spx-delete" aria-pressed="false" title="Remove this frequency range">Spectral Delete</button>
        </div>
        <fieldset class="spx-noise">
          <legend>Noise reduction</legend>
          <label class="spx-ns">Strength <input class="spx-nstr" type="range" min="0" max="100" step="1" value="60"><span class="spx-nval">60%</span></label>
          <div class="spx-nrow">
            <button type="button" class="spx-ncap">Capture noise print</button>
            <button type="button" class="spx-nprev">Preview denoise</button>
            <button type="button" class="spx-nden">Denoise time range</button>
            <button type="button" class="spx-nall">Denoise whole clip</button>
          </div>
          <p class="spx-nnote" aria-live="polite">Select a time range with only background noise. Capture uses all frequencies.</p>
        </fieldset>
        <div class="spx-tools">
          <button type="button" class="spx-reset">Reset</button>
          <button type="button" class="spx-zoom">Zoom selection</button>
          <button type="button" class="spx-solo">Solo mask</button>
          <button type="button" class="spx-prev-orig">Preview original</button>
          <button type="button" class="spx-prev-proc">Preview processed</button>
          <button type="button" class="spx-stop" disabled>Stop</button>
        </div>
        <footer class="spx-foot">
          <span class="spx-note">No selection</span>
          <span class="spx-spacer"></span>
          <button type="button" class="spx-cancel">Cancel</button>
          <button type="button" class="spx-apply primary" disabled>Apply</button>
        </footer>
      </div>`;
    const $ = (s) => dialog.querySelector(s);
    const canvas = $(".spx-view");
    const off = doc.createElement("canvas");
    const statusEl = $(".spx-status");
    const errorEl = $(".spx-error");
    const progressEl = $(".spx-progress");
    const noteEl = $(".spx-note");
    const applyBtn = $(".spx-apply");
    const fields = { start: $(".spx-start"), end: $(".spx-end"), low: $(".spx-low"), high: $(".spx-high"), gain: $(".spx-gain") };
    const slider = $(".spx-slider");
    const deleteBtn = $(".spx-delete");
    const zoomBtn = $(".spx-zoom");
    const ncapBtn = $(".spx-ncap");
    const nprevBtn = $(".spx-nprev");
    const ndenBtn = $(".spx-nden");
    const nallBtn = $(".spx-nall");
    const nstrInput = $(".spx-nstr");
    const nstrVal = $(".spx-nval");
    const nnoteEl = $(".spx-nnote");

    $(".spx-sub").textContent = `${meta.name} · ${channels.length === 2 ? "stereo" : "mono"} · ${formatClock(frames / rate)} · ${rate} Hz`;
    Object.assign(fields.start, { max: frames / rate });
    Object.assign(fields.end, { max: frames / rate });
    Object.assign(fields.low, { max: meta.nyquist });
    Object.assign(fields.high, { max: meta.nyquist });

    const status = (msg) => { statusEl.textContent = msg; };
    const fail = (msg) => {
      errorEl.hidden = !msg;
      errorEl.textContent = msg ?? "";
    };

    const brush=configureBrush({dialog,$,rate,channels,canvas,box:plotBox,point:toPlot,view:()=>view,
      draw(){syncFields();blit()},busy:()=>busy||settled,
      notify(text,error=false){fail(error?text:null);status(error?"Check the brush mask.":text)},
      preparePreview,stopPreview,
      apply(out){
        const issue=validateApplyResult(out,channels);
        if(issue||checksumSamples(channels)!==before)throw Error(issue||"The clip changed. Open the editor again.");
        finish(out);
      }
    });
    function syncFields() {
      if(brush.active){brush.sync();return}
      if (sel) {
        fields.start.value = (sel.start / rate).toFixed(3);
        fields.end.value = (sel.end / rate).toFixed(3);
        fields.low.value = Math.round(sel.low * 10) / 10;
        fields.high.value = Math.round(sel.high * 10) / 10;
        fields.gain.value = sel.gain;
        slider.value = sel.gain === -96 ? -24 : sel.gain;
        slider.disabled = sel.gain === -96;
        deleteBtn.setAttribute("aria-pressed", String(sel.gain === -96));
        noteEl.textContent =
          `${((sel.end - sel.start) / rate).toFixed(3)} s · ${formatFreq(sel.low)} – ${formatFreq(sel.high)} · ${sel.gain > 0 ? "+" : ""}${sel.gain} dB`;
      } else {
        for (const k of ["start", "end", "low", "high"]) fields[k].value = "";
        noteEl.textContent = "No selection";
      }
      applyBtn.disabled = !sel || busy;
      $(".spx-prev-orig").disabled = !sel || busy;
      $(".spx-prev-proc").disabled = !sel || busy;
      zoomBtn.disabled = !sel || busy;
      zoomBtn.textContent = zoomed ? "Zoom out" : "Zoom selection";
      canvas.setAttribute("aria-label", sel
        ? `Spectrogram. Selected ${noteEl.textContent}.`
        : "Spectrogram. Drag to select time and frequency.");
      syncNoise();
    }

    function syncNoise() {
      ncapBtn.disabled = !sel || busy;
      const ready = !!noisePrint && !busy;
      nprevBtn.disabled = !ready;
      ndenBtn.disabled = !ready || !sel;
      nallBtn.disabled = !ready;
      nstrInput.disabled = busy;
      nstrVal.textContent = `${Math.round(noiseStrength * 100)}%`;
      if (doc.activeElement !== nstrInput) nstrInput.value = String(Math.round(noiseStrength * 100));
      nnoteEl.textContent = noisePrint
        ? `Noise print ${((noisePrint.end - noisePrint.start) / rate).toFixed(3)} s · strength ${Math.round(noiseStrength * 100)}%`
        : "Select a time range with only background noise. Capture uses all frequencies.";
    }

    function plotBox() {
      const rect = canvas.getBoundingClientRect();
      return { w: Math.max(1, rect.width - PLOT.l - PLOT.r), h: Math.max(1, rect.height - PLOT.t - PLOT.b) };
    }

    function toPlot(e) {
      const rect = canvas.getBoundingClientRect();
      return { x: e.clientX - rect.left - PLOT.l, y: e.clientY - rect.top - PLOT.t };
    }

    async function renderSpectrogram() {
      const token = ++paintToken;
      fail(null);
      job = createSpectrogramJob(channels, {
        rate, viewStart: view.start, viewEnd: view.end, fMin: SPECTRUM.FMIN, fMax: meta.nyquist,
      });
      progressEl.hidden = false;
      progressEl.removeAttribute("value");
      status(`Rendering spectrogram… 0/${job.cols} columns`);
      while (!job.done) {
        job.fillNext(24);
        if (token !== paintToken) return;
        progressEl.value = (job.filled / job.cols) * 100;
        progressEl.setAttribute("value", String(progressEl.value));
        status(`Rendering spectrogram… ${job.filled}/${job.cols} columns`);
        await new Promise((r) => setTimeout(r, 0));
      }
      if (token !== paintToken) return;
      off.width = job.cols;
      off.height = job.rows;
      const octx = off.getContext("2d");
      const img = octx.createImageData(job.cols, job.rows);
      const span = SPECTRUM.CEIL_DB - job.floorDb;
      for (let c = 0; c < job.cols; c++) {
        for (let r = 0; r < job.rows; r++) {
          const t = (job.data[c * job.rows + r] - job.floorDb) / span;
          const [rr, gg, bb] = colormap(t);
          const o = (r * job.cols + c) * 4;
          img.data[o] = rr; img.data[o + 1] = gg; img.data[o + 2] = bb; img.data[o + 3] = 255;
        }
      }
      octx.putImageData(img, 0, 0);
      progressEl.hidden = true;
      progressEl.removeAttribute("value");
      status(zoomed ? `Zoomed ${formatClock(view.start / rate)} – ${formatClock(view.end / rate)}. Drag to refine.` : "Ready. Drag a rectangle to select.");
      blit();
    }

    function blit() {
      const rect = canvas.getBoundingClientRect();
      const ratio = Math.min(globalThis.devicePixelRatio || 1, 2);
      const W = Math.max(1, Math.round(rect.width));
      const H = Math.max(1, Math.round(rect.height || 300));
      canvas.width = Math.round(W * ratio);
      canvas.height = Math.round(H * ratio);
      const ctx = canvas.getContext("2d");
      ctx.scale(ratio, ratio);
      ctx.fillStyle = "#0c0e12";
      ctx.fillRect(0, 0, W, H);
      const pw = W - PLOT.l - PLOT.r;
      const ph = H - PLOT.t - PLOT.b;
      if (job?.done) ctx.drawImage(off, 0, 0, job.cols, job.rows, PLOT.l, PLOT.t, pw, ph);
      // Grid + axes.
      ctx.font = "10px ui-monospace, monospace";
      ctx.fillStyle = "#8f949e";
      ctx.strokeStyle = "#ffffff14";
      ctx.lineWidth = 1;
      const viewSec = (view.end - view.start) / rate;
      const step = TIME_STEPS.find((s) => (s / viewSec) * pw > 72) ?? 300;
      const firstTick = Math.ceil(view.start / rate / step) * step;
      ctx.textAlign = "center";
      for (let t = firstTick; ; t += step) {
        const f = t * rate;
        if (f > view.end) break;
        const x = PLOT.l + ((f - view.start) / Math.max(1, view.end - view.start)) * pw;
        ctx.fillText(t < 60 ? `${t.toFixed(t < 1 ? 2 : 1)}s` : formatClock(t), x, H - 7);
        ctx.beginPath(); ctx.moveTo(x, PLOT.t); ctx.lineTo(x, PLOT.t + ph); ctx.stroke();
      }
      ctx.textAlign = "right";
      for (const f of FREQ_TICKS) {
        if (f < SPECTRUM.FMIN || f > meta.nyquist) continue;
        const y = PLOT.t + (1 - logFreqToUnit(f, job?.fMin ?? SPECTRUM.FMIN, job?.fMax ?? meta.nyquist)) * ph;
        ctx.fillText(formatFreq(f), PLOT.l - 6, y + 3);
        ctx.beginPath(); ctx.moveTo(PLOT.l, y); ctx.lineTo(PLOT.l + pw, y); ctx.stroke();
      }
      if(brush.active){brush.plot(ctx,pw,ph,PLOT.l,PLOT.t);return}
      // Selection overlay.
      if (sel && job) {
        const box = { w: pw, h: ph };
        const v = { start: view.start, end: view.end, totalFrames: frames };
        const r = selectionToRect(sel, box, v, rate, job.fMin, job.fMax);
        const x0 = PLOT.l + Math.min(r.x0, r.x1);
        const x1 = PLOT.l + Math.max(r.x0, r.x1);
        const y0 = PLOT.t + Math.min(r.y0, r.y1);
        const y1 = PLOT.t + Math.max(r.y0, r.y1);
        ctx.fillStyle = "#0000008c";
        ctx.fillRect(PLOT.l, PLOT.t, pw, y0 - PLOT.t);
        ctx.fillRect(PLOT.l, y1, pw, PLOT.t + ph - y1);
        ctx.fillRect(PLOT.l, y0, x0 - PLOT.l, y1 - y0);
        ctx.fillRect(x1, y0, PLOT.l + pw - x1, y1 - y0);
        ctx.strokeStyle = "#4fabff";
        ctx.lineWidth = 1.5;
        ctx.strokeRect(x0, y0, x1 - x0, y1 - y0);
      } else if (job?.done) {
        ctx.fillStyle = "#c9cdd6";
        ctx.textAlign = "center";
        ctx.fillText("Drag to select time and frequency", PLOT.l + pw / 2, PLOT.t + 22);
      }
    }

    // --- Selection interactions -------------------------------------------
    let drag = null;
    canvas.addEventListener("pointerdown", (e) => {
      if(brush.active)return brush.down(e);
      if (busy || e.button !== 0) return;
      stopPreview();
      canvas.focus();
      canvas.setPointerCapture?.(e.pointerId);
      const p = toPlot(e);
      drag = { x0: p.x, y0: p.y, x1: p.x, y1: p.y, moved: false };
    });
    canvas.addEventListener("pointermove", (e) => {
      if(brush.active)return brush.move(e);
      if (!drag || busy) return;
      const p = toPlot(e);
      drag.x1 = p.x;
      drag.y1 = p.y;
      if (Math.abs(drag.x1 - drag.x0) + Math.abs(drag.y1 - drag.y0) > 4) drag.moved = true;
      if (!drag.moved) return;
      const box = plotBox();
      const next = rectToSelection(drag, box, view, rate, SPECTRUM.FMIN, meta.nyquist);
      if (next) {
        const fieldGain = normalizeGain(Number(fields.gain.value));
        next.gain = sel?.gain ?? fieldGain ?? 0;
        sel = next;
        fail(null);
        syncFields();
        blit();
      }
    });
    canvas.addEventListener("pointerup", (e) => {
      if(brush.active)return brush.end(e);
      if (!drag) return;
      if (!drag.moved) {
        sel = null;
        fail(null);
        status("Selection cleared. Drag a rectangle to select.");
        syncFields();
        blit();
      } else {
        status(`Selected ${noteEl.textContent}.`);
      }
      drag = null;
    });
    canvas.addEventListener("keydown", (e) => {
      if(brush.active)return;
      if (busy) return;
      const tStep = Math.max(1, Math.round(((view.end - view.start) / 200)));
      const fStep = (f) => f * 1.06 + 2;
      let handled = true;
      if (e.key === "Delete" || e.key === "Backspace") {
        sel = null;
        status("Selection cleared.");
      } else if (!sel) {
        handled = false;
      } else if (e.key === "ArrowLeft" || e.key === "ArrowRight") {
        const d = (e.key === "ArrowLeft" ? -1 : 1) * tStep * (e.shiftKey ? 10 : 1);
        const len = sel.end - sel.start;
        const s = clamp(sel.start + d, 0, frames - len);
        sel = { ...sel, start: Math.round(s), end: Math.round(s + len) };
      } else if (e.key === "ArrowUp" || e.key === "ArrowDown") {
        const up = e.key === "ArrowUp";
        const next = normalizeSelection({
          ...sel,
          low: up ? fStep(sel.low) : Math.max(0, sel.low / 1.06 - 2),
          high: up ? fStep(sel.high) : Math.max(1, sel.high / 1.06 - 2),
        }, frames, rate);
        if (next) sel = next;
      } else {
        handled = false;
      }
      if (handled) {
        e.preventDefault();
        fail(null);
        syncFields();
        blit();
      }
    });

    function readFields() {
      const gainRaw = Number(fields.gain.value);
      const next = normalizeSelection({
        start: timeToFrame(Number(fields.start.value), rate),
        end: timeToFrame(Number(fields.end.value), rate),
        low: Number(fields.low.value),
        high: Number(fields.high.value),
        gain: fields.gain.value === "" ? 0 : gainRaw,
      }, frames, rate);
      if (!next && (fields.start.value !== "" || fields.end.value !== "" || fields.low.value !== "" || fields.high.value !== "")) {
        fail("Selection needs a time range and a frequency range inside the clip.");
      } else {
        fail(null);
      }
      sel = next;
      syncFields();
      blit();
    }
    for (const k of ["start", "end", "low", "high", "gain"]) {
      fields[k].addEventListener("change", readFields);
    }
    slider.addEventListener("input", () => {
      const g = normalizeGain(Number(slider.value)) ?? 0;
      fields.gain.value = g;
      if (sel) {
        sel = { ...sel, gain: g };
        fail(null);
        syncFields();
        blit();
      }
    });
    deleteBtn.addEventListener("click", () => {
      const g = (sel?.gain ?? Number(fields.gain.value)) === -96 ? 0 : -96;
      fields.gain.value = g;
      if (sel) {
        sel = { ...sel, gain: g };
        syncFields();
        blit();
      } else {
        syncFields();
      }
      status(g === -96 ? "Spectral Delete will remove the selected band." : "Band gain restored to 0 dB.");
    });

    $(".spx-reset").addEventListener("click", () => {
      if (busy) return;
      sel = null;
      view = { start: 0, end: frames, totalFrames: frames };
      zoomed = false;
      fields.gain.value = 0;
      slider.value = 0;
      fail(null);
      syncFields();
      renderSpectrogram();
    });
    zoomBtn.addEventListener("click", () => {
      if (busy || !sel) return;
      if (zoomed) {
        view = { start: 0, end: frames, totalFrames: frames };
        zoomed = false;
      } else {
        const pad = Math.max(1, Math.round((sel.end - sel.start) * 0.05));
        view = {
          start: clamp(sel.start - pad, 0, frames - 1),
          end: clamp(sel.end + pad, 1, frames),
          totalFrames: frames,
        };
        zoomed = true;
      }
      fail(null);
      syncFields();
      renderSpectrogram();
    });

    // --- Noise-print denoise -----------------------------------------------
    nstrInput.addEventListener("input", () => {
      let v = Number(nstrInput.value) / 100;
      noiseStrength = Number.isFinite(v) ? clamp(v, 0, 1) : 0.6;
      syncNoise();
    });
    ncapBtn.addEventListener("click", () => {
      if (busy || !sel) return;
      try {
        fail(null);
        noisePrint = captureNoisePrint(channels, { start: sel.start, end: sel.end, rate });
        status(`Noise print captured from ${((sel.end - sel.start) / rate).toFixed(3)} s of audio.`);
      } catch (err) {
        fail(err?.message ?? String(err));
        status("Noise print capture failed.");
      }
      syncFields();
    });
    async function runDenoise(from, to, mode) {
      if (busy || !noisePrint) return;
      const preview = mode === "play" ? preparePreview() : null;
      if (!preview) stopPreview();
      busy = true;
      syncFields();
      fail(null);
      status(mode === "play" ? "Rendering denoise preview…" : "Denoising…");
      progressEl.hidden = false;
      progressEl.value = 0;
      progressEl.setAttribute("value", "0");
      try {
        const out = await spectralDenoiseAsync(channels, {
          start: from,
          end: to,
          print: noisePrint,
          strength: noiseStrength,
          onProgress: (f) => {
            if (settled || (preview && !preview.active())) return;
            progressEl.value = f * 100;
            status(`Denoising… ${Math.round(f * 100)}%`);
          },
        });
        const problem = validateApplyResult(out, channels);
        if (problem) throw new Error(`Denoise returned an unusable result (${problem}). Nothing was changed.`);
        if (checksumSamples(channels) !== before) {
          throw new Error("The original clip was modified while denoising. Nothing was returned — try again.");
        }
        if (mode === "play") {
          if (await preview.play(out, from, to)) status("Playing denoised audio. Press Stop to end early.");
        } else {
          finish(out);
        }
      } catch (err) {
        if (preview && !preview.active()) return;
        stopPreview();
        fail(err?.message ?? String(err));
        status("Denoise failed — fix the error and try again.");
      } finally {
        if (!settled) {
          busy = false;
          progressEl.hidden = true;
          progressEl.removeAttribute("value");
          syncFields();
        }
      }
    }
    nprevBtn.addEventListener("click", () => {
      if (busy || !noisePrint) return;
      runDenoise(sel ? sel.start : 0, sel ? sel.end : frames, "play");
    });
    ndenBtn.addEventListener("click", () => {
      if (busy || !noisePrint) return;
      if (!sel) {
        fail("Drag a rectangle first, or use Denoise whole clip.");
        return;
      }
      runDenoise(sel.start, sel.end, "apply");
    });
    nallBtn.addEventListener("click", () => {
      if (busy || !noisePrint) return;
      runDenoise(0, frames, "apply");
    });

    // --- Preview (original vs processed) ------------------------------------
    // A render or audio context can finish opening after Stop, Cancel, or
    // another audition. Only the most recent request may start playback.
    function preparePreview() {
      stopPreview();
      const id = previewId;
      const active = () => !settled && id === previewId;
      $(".spx-stop").disabled = false;
      return {
        active,
        async play(data, from, to) {
          if (!active()) return false;
          const context = await ensureAudio();
          if (!active()) return false;
          playSlice(context, data, from, to);
          return true;
        }
      };
    }
    function stopPreview() {
      ++previewId;
      try { srcNode?.stop(); } catch { /* already stopped */ }
      try { srcNode?.disconnect(); } catch { /* already gone */ }
      srcNode = null;
      $(".spx-stop").disabled = true;
    }
    async function ensureAudio() {
      const AC = globalThis.AudioContext ?? globalThis.webkitAudioContext;
      if (!AC) throw new Error("Audio preview is not available in this browser.");
      actx ??= new AC();
      if (actx.state === "suspended") await actx.resume();
      return actx;
    }
    function playSlice(ac, data, from, to) {
      const len = Math.max(1, to - from);
      const buf = ac.createBuffer(data.length, len, rate);
      data.forEach((ch, i) => buf.getChannelData(i).set(ch.subarray(from, to)));
      const src = ac.createBufferSource();
      src.buffer = buf;
      src.connect(ac.destination);
      src.onended = () => { if (srcNode === src) stopPreview(); };
      srcNode = src;
      $(".spx-stop").disabled = false;
      src.start();
    }
    $(".spx-prev-orig").addEventListener("click", async () => {
      if(brush.active)return brush.process("original");
      if (busy || !sel) return;
      const preview = preparePreview();
      try {
        fail(null);
        status("Playing original selection…");
        if (await preview.play(channels, sel.start, sel.end)) status("Playing original selection. Press Stop to end early.");
      } catch (err) {
        if (!preview.active()) return;
        stopPreview();
        fail(err?.message ?? String(err));
        status("Preview failed.");
      }
    });
    $(".spx-prev-proc").addEventListener("click", async () => {
      if(brush.active)return brush.process("preview");
      if (busy || !sel) return;
      const preview = preparePreview();
      const selection = sel;
      busy = true;
      syncFields();
      try {
        fail(null);
        status("Rendering processed preview…");
        progressEl.hidden = false;
        progressEl.removeAttribute("value");
        const out = await apply({ start: sel.start, end: sel.end, low: sel.low, high: sel.high, gain: sel.gain });
        const problem = validateApplyResult(out, channels);
        if (problem) throw new Error(`Engine returned an unusable preview: ${problem}`);
        if (checksumSamples(channels) !== before) throw new Error("The clip changed while rendering. Preview discarded.");
        if (await preview.play(out, selection.start, selection.end)) status("Playing processed selection. Press Stop to end early.");
      } catch (err) {
        if (!preview.active()) return;
        stopPreview();
        fail(err?.message ?? String(err));
        status("Preview failed.");
      } finally {
        busy = false;
        progressEl.hidden = true;
        progressEl.removeAttribute("value");
        syncFields();
      }
    });
    $(".spx-stop").addEventListener("click", () => {
      stopPreview();
      status("Preview stopped.");
    });

    // --- Apply / cancel / cleanup -------------------------------------------
    function cleanup() {
      globalThis.removeEventListener?.("resize", onResize);
      clearTimeout(resizeTimer);
      paintToken++;
      stopPreview();
      if (actx) {
        actx.close?.().catch(() => {});
        actx = null;
      }
      dialog.remove();
    }
    function finish(value) {
      if (settled) return;
      settled = true;
      cleanup();
      resolve(value);
    }
    applyBtn.addEventListener("click", async () => {
      if(brush.active)return brush.process("apply");
      if (busy) return;
      if (!sel) {
        fail("Drag a rectangle on the spectrogram first — there is no selection to apply.");
        return;
      }
      stopPreview();
      busy = true;
      syncFields();
      fail(null);
      status("Applying…");
      progressEl.hidden = false;
      progressEl.removeAttribute("value");
      try {
        const out = await apply({ start: sel.start, end: sel.end, low: sel.low, high: sel.high, gain: sel.gain });
        const problem = validateApplyResult(out, channels);
        if (problem) throw new Error(`Engine returned an unusable result (${problem}). Nothing was changed.`);
        if (checksumSamples(channels) !== before) {
          throw new Error("The original clip was modified while applying. Nothing was returned — try again.");
        }
        finish(out);
      } catch (err) {
        fail(err?.message ?? String(err));
        status("Apply failed — fix the error and try again.");
      } finally {
        if (!settled) {
          busy = false;
          progressEl.hidden = true;
          progressEl.removeAttribute("value");
          syncFields();
        }
      }
    });
    const cancel = () => finish(null);
    $(".spx-cancel").addEventListener("click", cancel);
    $(".spx-x").addEventListener("click", cancel);
    dialog.addEventListener("cancel", (e) => {
      e.preventDefault();
      cancel();
    });
    let resizeTimer = 0;
    function onResize() {
      clearTimeout(resizeTimer);
      resizeTimer = setTimeout(() => blit(), 120);
    }
    globalThis.addEventListener?.("resize", onResize);

    doc.body.appendChild(dialog);
    dialog.showModal();
    syncFields();
    canvas.setAttribute("aria-label", "Spectrogram. Drag to select time and frequency.");
    renderSpectrogram();
    canvas.focus({ preventScroll: true });
  });
}
