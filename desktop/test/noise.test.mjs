import test from "node:test";
import assert from "node:assert/strict";
import {
  NOISE,
  normalizeNoiseRange,
  captureNoisePrint,
  spectralDenoise,
  spectralDenoiseAsync,
} from "../ui/noise.js";
import { synthSine, detectTone, fftMagDb, peakOf } from "../ui/spectrum.js";

const RATE = 16000;

function lcg(seed) {
  let t = seed >>> 0;
  return () => {
    t = (Math.imul(t, 1664525) + 1013904223) >>> 0;
    return (t / 4294967296) * 2 - 1;
  };
}

function whiteNoise(frames, amplitude, seed) {
  const next = lcg(seed);
  const out = new Float32Array(frames);
  for (let i = 0; i < frames; i++) out[i] = next() * amplitude;
  return out;
}

// First half: noise only. Second half: 440 Hz tone + noise.
function tonePlusNoise() {
  const frames = RATE * 2;
  const noise = whiteNoise(frames, 0.05, 1234);
  const [tone] = synthSine({ freq: 440, rate: RATE, frames, amplitude: 0.4 });
  const mix = new Float32Array(frames);
  for (let i = 0; i < frames; i++) mix[i] = (i < RATE / 2 ? 0 : tone[i]) + noise[i];
  return mix;
}

function rms(buf, start = 0, end = buf.length) {
  let acc = 0;
  for (let i = start; i < end; i++) acc += buf[i] * buf[i];
  return Math.sqrt(acc / (end - start));
}

function peakAbs(buf) {
  let m = 0;
  for (const v of buf) m = Math.max(m, Math.abs(v));
  return m;
}

test("range helper clamps and rejects empties", () => {
  assert.deepEqual(normalizeNoiseRange(-10, 1e9, 100), { start: 0, end: 100 });
  assert.equal(normalizeNoiseRange(5, 5, 100), null);
  assert.equal(normalizeNoiseRange(9, 2, 100), null);
  assert.equal(normalizeNoiseRange(NaN, 10, 100), null);
  assert.equal(normalizeNoiseRange(0, 10, 0), null);
});

test("capture validates its range and rate", () => {
  const [ch] = synthSine({ freq: 440, rate: RATE, frames: RATE });
  assert.throws(() => captureNoisePrint([ch], { start: 5, end: 5, rate: RATE }), /non-empty/);
  assert.throws(() => captureNoisePrint([ch], { start: 0, end: 8, rate: RATE }), /at least/);
  assert.throws(() => captureNoisePrint([ch], { start: 0, end: 1000, rate: -1 }), /rate/);
  const print = captureNoisePrint([ch], { start: 0, end: 4000, rate: RATE });
  assert.equal(print.profile.length, print.nfft / 2 + 1);
  assert.equal(print.frames, 4000);
});

test("denoise needs a print and a matching profile", () => {
  const [ch] = synthSine({ freq: 440, rate: RATE, frames: RATE });
  assert.throws(() => spectralDenoise([ch], { start: 0, end: 100, strength: 0.5 }), /print/);
  const print = captureNoisePrint([ch], { start: 0, end: 4000, rate: RATE });
  const bad = { ...print, profile: new Float32Array(8) };
  assert.throws(() => spectralDenoise([ch], { start: 0, end: 100, print: bad }), /match/);
  assert.throws(() => spectralDenoise([ch], { start: 7, end: 7, print }), /non-empty/);
});

test("tone-plus-noise: noise region attenuated, tone preserved", () => {
  const mix = tonePlusNoise();
  const print = captureNoisePrint([mix], { start: 0, end: RATE / 2, rate: RATE });
  const [out] = spectralDenoise([mix], { start: 0, end: mix.length, print, strength: 0.7 });
  assert.equal(out.length, mix.length);
  const before = rms(mix, 0, RATE / 2);
  const after = rms(out, 0, RATE / 2);
  assert.ok(after < before * 0.65, `noise RMS ${before} -> ${after}`);
  const toneBefore = detectTone(mix.slice(RATE), RATE);
  const toneAfter = detectTone(out.slice(RATE), RATE);
  assert.ok(Math.abs(toneAfter.freq - 440) < 15, `tone kept, got ${toneAfter.freq}`);
  assert.ok(Math.abs(toneAfter.freq - toneBefore.freq) < 5, "tone frequency unmoved");
  const pkB = peakOf(fftMagDb(mix.slice(RATE, RATE + 2048)), RATE);
  const pkA = peakOf(fftMagDb(out.slice(RATE, RATE + 2048)), RATE);
  assert.ok(pkB.db - pkA.db < 3, `tone bin kept (${pkB.db} -> ${pkA.db} dB)`);
  for (const v of out) assert.ok(Number.isFinite(v), "no non-finite samples");
});

test("subrange denoise preserves length and leaves the rest bit-identical", () => {
  const mix = tonePlusNoise();
  const print = captureNoisePrint([mix], { start: 0, end: RATE / 2, rate: RATE });
  const [out] = spectralDenoise([mix], { start: 0, end: RATE / 2, print, strength: 0.7 });
  assert.equal(out.length, mix.length);
  assert.notEqual(out, mix);
  for (let i = RATE / 2; i < mix.length; i++) {
    assert.equal(out[i], mix[i], `frame ${i} outside the range changed`);
  }
  assert.ok(rms(out, 0, RATE / 2) < rms(mix, 0, RATE / 2), "range itself was denoised");
});

test("strength 0 is a bit-exact no-op and strength clamps", () => {
  const mix = tonePlusNoise();
  const print = captureNoisePrint([mix], { start: 0, end: RATE / 2, rate: RATE });
  const full = { start: 0, end: mix.length, print };
  const [zero] = spectralDenoise([mix], { ...full, strength: 0 });
  const [neg] = spectralDenoise([mix], { ...full, strength: -3 });
  for (let i = 0; i < mix.length; i++) {
    assert.equal(zero[i], mix[i]);
    assert.equal(neg[i], mix[i]);
  }
  const [a] = spectralDenoise([mix], { ...full, strength: 1 });
  const [b] = spectralDenoise([mix], { ...full, strength: 99 });
  assert.deepEqual(a, b);
});

test("denoise never grows peaks and handles stereo plus tiny clips", () => {
  const mix = tonePlusNoise();
  const print = captureNoisePrint([mix], { start: 0, end: RATE / 2, rate: RATE });
  const [out] = spectralDenoise([mix], { start: 0, end: mix.length, print, strength: 1 });
  assert.ok(peakAbs(out) <= peakAbs(mix) + 1e-6, "no new clipping");
  const left = mix.slice();
  const right = whiteNoise(mix.length, 0.05, 99);
  const stereo = spectralDenoise([left, right], {
    start: 0, end: mix.length, print, strength: 0.7,
  });
  assert.equal(stereo.length, 2);
  assert.ok(stereo[0].length === mix.length && stereo[1].length === mix.length);
  const tiny = whiteNoise(512, 0.05, 7);
  const tinyPrint = captureNoisePrint([tiny], { start: 0, end: 512, rate: RATE });
  const [tinyOut] = spectralDenoise([tiny], { start: 0, end: 512, print: tinyPrint, strength: 0.7 });
  assert.equal(tinyOut.length, 512);
  for (const v of tinyOut) assert.ok(Number.isFinite(v));
  assert.ok(tinyPrint.nfft === NOISE.NFFT, "short clips still use the standard window");
});

test("async matches sync and reports progress", async () => {
  const mix = tonePlusNoise();
  const print = captureNoisePrint([mix], { start: 0, end: RATE / 2, rate: RATE });
  const seen = [];
  const asyncOut = await spectralDenoiseAsync([mix], {
    start: 0, end: mix.length, print, strength: 0.7,
    onProgress: (f) => seen.push(f),
  });
  const [syncOut] = spectralDenoise([mix], { start: 0, end: mix.length, print, strength: 0.7 });
  assert.ok(seen.length > 2, "progress reported during the job");
  assert.ok(seen[seen.length - 1] === 1, "progress ends at 1");
  assert.ok(asyncOut[0].every((v, i) => v === syncOut[i]), "async matches sync");
});

test('noise print excludes samples beyond its selection and preserves opposite stereo phases',()=>{
  const a=Float32Array.from({length:8192},(_,i)=>i<4096?.25*Math.sin(i*2*Math.PI/64):.9);
  const b=a.map(x=>-x);
  const args={start:0,end:4096,rate:48000};
  const {profiles}=captureNoisePrint([a,b],args);
  assert.ok(profiles[0][32]>.1);
  assert.deepEqual(profiles[0],profiles[1]);
  assert.deepEqual(profiles[0],captureNoisePrint([a.slice(0,4096)],args).profile);
});
