// Average windowed spectra independently per channel. Spectral subtraction
// keeps phase, then weighted overlap-add and a short fade preserve boundaries.
import { fftInPlace, hann } from "./fft.js";

export const NOISE = {
  NFFT: 2048,
  MAX_ATTEN_DB: 30,
  MIN_PRINT_FRAMES: 64,
  MAX_EDGE_FADE: 1024,
};

export const clampStrength = (s) => {
  const v = Number(s);
  return Number.isFinite(v) ? Math.min(1, Math.max(0, v)) : 0;
};

function checkedFrames(channels) {
  if (!Array.isArray(channels) || channels.length < 1 || channels.length > 2) {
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
  return frames;
}

function checkNfft(nfft) {
  if (!Number.isInteger(nfft) || nfft < 16 || (nfft & (nfft - 1)) !== 0) {
    throw new RangeError("nfft must be a power of two >= 16");
  }
  return nfft;
}

// Clamp a frame range into the clip; null when empty or invalid.
export function normalizeNoiseRange(start, end, totalFrames) {
  if (!Number.isInteger(totalFrames) || totalFrames <= 0) return null;
  if (![start, end].every(Number.isFinite)) return null;
  const s = Math.min(Math.max(Math.round(start), 0), totalFrames);
  const e = Math.min(Math.max(Math.round(end), 0), totalFrames);
  return e > s ? { start: s, end: e } : null;
}

// Average Hann-windowed magnitude spectrum (linear, full-scale sine of
// amplitude 1 peaks near 0.5) over [start, end). Throws on empty/short ranges.
export function captureNoisePrint(channels, opts = {}) {
  const frames = checkedFrames(channels);
  const { rate, start, end } = opts;
  if (!Number.isInteger(rate) || rate <= 0 || rate > 384000) {
    throw new RangeError("rate must be a positive integer sample rate");
  }
  const nfft = checkNfft(opts.nfft ?? NOISE.NFFT);
  const hop = opts.hop === undefined ? nfft / 2 : opts.hop;
  if (!Number.isInteger(hop) || hop < 1 || hop > nfft) {
    throw new RangeError("hop must be an integer in [1, nfft]");
  }
  const range = normalizeNoiseRange(start, end, frames);
  if (!range) throw new RangeError("noise print needs a non-empty time range inside the clip");
  if (range.end - range.start < NOISE.MIN_PRINT_FRAMES) {
    throw new RangeError(`noise print needs at least ${NOISE.MIN_PRINT_FRAMES} frames`);
  }
  const window = hann(nfft);
  const re = new Float64Array(nfft);
  const im = new Float64Array(nfft);
  // Analyze only the highlighted noise. If the user picked a long
  // passage, uniformly sample it to bound synchronous capture time.
  const length = range.end - range.start;
  const windows = Math.min(128, 1 + Math.ceil(Math.max(0, length - nfft) / hop));
  const profiles = channels.map(ch => {
    const acc = new Float64Array(nfft / 2 + 1);
    for(let n=0;n<windows;n++){
      const origin = range.start + (windows===1 ? Math.floor((length-nfft)/2)
        : Math.round(n*(length-nfft)/(windows-1)));
      im.fill(0);
      for(let k=0;k<nfft;k++){
        const i=origin+k;
        re[k] = i>=range.start && i<range.end ? ch[i]*window[k] : 0;
      }
      fftInPlace(re, im);
      for(let b=0;b<acc.length;b++)acc[b]+=Math.hypot(re[b],im[b]);
    }
    return Float32Array.from(acc,x=>x*2/(nfft*windows));
  });
  return {nfft, hop, rate, ...range, frames:length, profile:profiles[0], profiles};
}

function prepDenoise(channels, opts) {
  const frames = checkedFrames(channels);
  const print = opts.print;
  if (!print || !(print.profile instanceof Float32Array)) {
    throw new TypeError("print must be a noise print from captureNoisePrint");
  }
  const nfft = checkNfft(print.nfft);
  if (print.profile.length !== nfft / 2 + 1) {
    throw new TypeError("noise print profile does not match its nfft");
  }
  const hop = Number.isInteger(print.hop) && print.hop >= 1 && print.hop <= nfft
    ? print.hop
    : nfft / 2;
  const range = normalizeNoiseRange(
    opts.start ?? 0,
    opts.end ?? frames,
    frames,
  );
  if (!range) throw new RangeError("denoise needs a non-empty time range inside the clip");
  const strength = clampStrength(opts.strength ?? 0.6);
  const attenRaw = Number(opts.maxAttenDb ?? NOISE.MAX_ATTEN_DB);
  const attenDb = Number.isFinite(attenRaw) ? Math.min(60, Math.max(0, attenRaw)) : NOISE.MAX_ATTEN_DB;
  return { frames, nfft, hop, range, strength, floorGain: Math.pow(10, (-attenDb * strength) / 20) };
}

function readWindow(src, origin, window, re, im) {
  im.fill(0);
  for (let k = 0; k < window.length; k++) {
    const idx = origin + k;
    re[k] = idx >= 0 && idx < src.length ? src[idx] * window[k] : 0;
  }
}

// Forward FFT, per-bin spectral subtraction, mirror, inverse FFT. On return
// re holds the time-domain frame; phase is preserved because gains are real.
function suppressFrame(re, im, profile, strength, floorGain) {
  const n = re.length;
  const half = n >> 1;
  const scale = 1 / half;
  const eps = 1e-10;
  fftInPlace(re, im);
  for (let b = 0; b <= half; b++) {
    const mag = Math.hypot(re[b], im[b]) * scale;
    let g = 1 - (strength * profile[b]) / (mag + eps);
    if (g < floorGain) g = floorGain;
    else if (g > 1) g = 1;
    re[b] *= g;
    im[b] *= g;
  }
  for (let b = 1; b < half; b++) {
    re[n - b] = re[b];
    im[n - b] = -im[b];
  }
  for (let b = 0; b < n; b++) im[b] = -im[b];
  fftInPlace(re, im);
  const s = 1 / n;
  for (let b = 0; b < n; b++) {
    re[b] *= s;
    im[b] = -im[b] * s;
  }
}

function overlapAdd(acc, wsum, frame, window, origin, start) {
  const len = acc.length;
  for (let k = 0; k < window.length; k++) {
    const i = origin + k - start;
    if (i < 0 || i >= len) continue;
    acc[i] += frame[k] * window[k];
    wsum[i] += window[k] * window[k];
  }
}

function resolveRegion(src, dst, acc, wsum, start) {
  const len = acc.length;
  const fade = Math.max(1, Math.min(NOISE.MAX_EDGE_FADE, Math.floor(len / 8)));
  for (let i = 0; i < len; i++) {
    const orig = src[start + i];
    let v = wsum[i] > 1e-4 ? acc[i] / wsum[i] : orig;
    if (!Number.isFinite(v)) v = orig;
    const edge = Math.min(i, len - 1 - i) / fade;
    const t = edge >= 1 ? 1 : edge * edge * (3 - 2 * edge);
    dst[start + i] = orig + (v - orig) * t;
  }
}

function originList(start, end, nfft, hop) {
  const origins = [];
  for (let origin = start - nfft + hop; origin < end; origin += hop) origins.push(origin);
  return origins;
}

// Full-clip fresh buffers with only [start, end) rewritten.
export function spectralDenoise(channels, opts = {}) {
  const { nfft, hop, range, strength, floorGain } = prepDenoise(channels, opts);
  if (strength <= 0) return channels.map((ch) => ch.slice());
  const window = hann(nfft);
  const origins = originList(range.start, range.end, nfft, hop);
  return channels.map((src,index) => {
    const profile = opts.print.profiles?.[index] ?? opts.print.profile;
    const dst = src.slice();
    const len = range.end - range.start;
    const acc = new Float32Array(len);
    const wsum = new Float32Array(len);
    const re = new Float64Array(nfft);
    const im = new Float64Array(nfft);
    for (const origin of origins) {
      readWindow(src, origin, window, re, im);
      suppressFrame(re, im, profile, strength, floorGain);
      overlapAdd(acc, wsum, re, window, origin, range.start);
    }
    resolveRegion(src, dst, acc, wsum, range.start);
    return dst;
  });
}

// Same result as spectralDenoise, but yields to the event loop every few
// windows and reports 0..1 progress so the dialog stays responsive.
export async function spectralDenoiseAsync(channels, opts = {}) {
  const { onProgress, yieldEvery = 8 } = opts;
  const { nfft, hop, range, strength, floorGain } = prepDenoise(channels, opts);
  if (strength <= 0) {
    if (typeof onProgress === "function") onProgress(1);
    return channels.map((ch) => ch.slice());
  }
  const window = hann(nfft);
  const origins = originList(range.start, range.end, nfft, hop);
  const total = Math.max(1, origins.length * channels.length);
  let done = 0;
  const out = [];
  for (const [index,src] of channels.entries()) {
    const profile = opts.print.profiles?.[index] ?? opts.print.profile;
    const dst = src.slice();
    const len = range.end - range.start;
    const acc = new Float32Array(len);
    const wsum = new Float32Array(len);
    const re = new Float64Array(nfft);
    const im = new Float64Array(nfft);
    for (let n = 0; n < origins.length; n++) {
      readWindow(src, origins[n], window, re, im);
      suppressFrame(re, im, profile, strength, floorGain);
      overlapAdd(acc, wsum, re, window, origins[n], range.start);
      done++;
      if (typeof onProgress === "function") onProgress(done / total);
      if (n % Math.max(1, yieldEvery) === 0) {
        await new Promise((r) => setTimeout(r, 0));
      }
    }
    resolveRegion(src, dst, acc, wsum, range.start);
    out.push(dst);
  }
  if (typeof onProgress === "function") onProgress(1);
  return out;
}
