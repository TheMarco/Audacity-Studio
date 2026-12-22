import test from "node:test";
import assert from "node:assert/strict";
import {
  SPECTRUM,
  synthSine,
  detectTone,
  fftMagDb,
  peakOf,
  logFreqToUnit,
  unitToLogFreq,
  timeToFrame,
  frameToTime,
  normalizeSelection,
  normalizeGain,
  rectToSelection,
  selectionToRect,
  validateApplyResult,
  checksumSamples,
  createSpectrogramJob,
  computeSpectrogramSync,
  colormap,
} from "../ui/spectrum.js";

const RATE = 48000;

test("detects a generated 440 Hz tone", () => {
  const [tone] = synthSine({ freq: 440, rate: RATE, frames: RATE });
  const hit = detectTone(tone, RATE);
  assert.ok(Math.abs(hit.freq - 440) < 12, `expected ~440 Hz, got ${hit.freq}`);
  assert.ok(hit.db > -24, `expected a strong peak, got ${hit.db} dB`);
});

test("detects a low-level tone far below full scale", () => {
  const [quiet] = synthSine({ freq: 1000, rate: RATE, frames: RATE, amplitude: 0.01 });
  const hit = detectTone(quiet, RATE);
  assert.ok(Math.abs(hit.freq - 1000) < 20, `expected ~1000 Hz, got ${hit.freq}`);
});

test("detects a stereo tone via the mono mix", () => {
  const ch = synthSine({ freq: 330, rate: RATE, frames: RATE, channels: 2 });
  const hit = detectTone(ch, RATE);
  assert.ok(Math.abs(hit.freq - 330) < 12, `expected ~330 Hz, got ${hit.freq}`);
});

test("fft peak bin matches the generated tone", () => {
  const [tone] = synthSine({ freq: 2000, rate: RATE, frames: 4096 });
  const mags = fftMagDb(tone.slice(0, 2048));
  const peak = peakOf(mags, RATE);
  assert.ok(Math.abs(peak.freq - 2000) < 40, `expected ~2000 Hz, got ${peak.freq}`);
});

test("bounded spectrogram peaks near the generated tone", () => {
  const [tone] = synthSine({ freq: 880, rate: RATE, frames: RATE });
  const job = computeSpectrogramSync([tone], { rate: RATE, cols: 48, rows: 64 });
  assert.equal(job.cols, 48);
  assert.ok(job.data.length === 48 * 64);
  let best = -Infinity;
  let bestRow = 0;
  const mid = Math.floor(job.cols / 2);
  for (let r = 0; r < job.rows; r++) bestRow = job.data[mid * job.rows + r] > best ? (best = job.data[mid * job.rows + r], r) : bestRow;
  const f = unitToLogFreq(1 - (bestRow + 0.5) / job.rows, job.fMin, job.fMax);
  assert.ok(f > 440 && f < 1760, `peak row near 880 Hz, got ${f}`);
});

test("spectrogram job stays bounded on a long clip", () => {
  const frames = RATE * 600; // 10 minutes of addressable frames, sampled sparsely
  const sparse = new Float32Array(frames); // zeros: silent long clip
  sparse[frames - 1] = 0;
  const job = createSpectrogramJob([sparse], { rate: RATE });
  assert.ok(job.cols <= SPECTRUM.COLS, `cols bounded, got ${job.cols}`);
  assert.ok(job.fillNext(job.cols), "fills to completion");
  assert.ok(job.done);
});

test("drag rectangle converts to time/frequency and back", () => {
  const box = { w: 400, h: 200 };
  const view = { start: 0, end: RATE * 2, totalFrames: RATE * 2 };
  const rect = { x0: 40, y0: 30, x1: 200, y1: 150 };
  const sel = rectToSelection(rect, box, view, RATE);
  assert.ok(sel.end > sel.start);
  assert.ok(sel.high > sel.low);
  assert.ok(sel.start >= 0 && sel.end <= RATE * 2);
  const back = selectionToRect(sel, box, view, RATE);
  for (const k of ["x0", "x1", "y0", "y1"]) {
    const want = k.startsWith("x") ? rect[k] : rect[k];
    assert.ok(Math.abs(back[k] - want) < 2, `${k} round-trips: ${back[k]} vs ${want}`);
  }
});

test("inverted drags normalize to the same selection", () => {
  const box = { w: 400, h: 200 };
  const view = { start: 0, end: RATE, totalFrames: RATE };
  const a = rectToSelection({ x0: 10, y0: 20, x1: 300, y1: 180 }, box, view, RATE);
  const b = rectToSelection({ x0: 300, y0: 180, x1: 10, y1: 20 }, box, view, RATE);
  assert.deepEqual(b, a);
});

test("selection math clamps out-of-range input and rejects empties", () => {
  const frames = RATE;
  const clamped = normalizeSelection({ start: -100, end: 1e12, low: -50, high: 1e9 }, frames, RATE);
  assert.equal(clamped.start, 0);
  assert.equal(clamped.end, frames);
  assert.equal(clamped.low, 0);
  assert.equal(clamped.high, RATE / 2);
  assert.equal(normalizeSelection({ start: 5, end: 5, low: 10, high: 20 }, frames, RATE), null);
  assert.equal(normalizeSelection({ start: 0, end: 10, low: 20, high: 20 }, frames, RATE), null);
  assert.equal(normalizeSelection({ start: 10, end: 0, low: 10, high: 20 }, frames, RATE), null);
  assert.equal(normalizeSelection({ start: NaN, end: 10, low: 10, high: 20 }, frames, RATE), null);
});

test("gain contract: -96 delete passes, band clamps to [-24, +24]", () => {
  assert.equal(normalizeGain(-96), -96);
  assert.equal(normalizeGain(0), 0);
  assert.equal(normalizeGain(99), 24);
  assert.equal(normalizeGain(-99), -24);
  assert.equal(normalizeGain(NaN), null);
  const frames = RATE;
  assert.equal(normalizeSelection({ start: 0, end: 10, low: 10, high: 20, gain: -96 }, frames, RATE).gain, -96);
});

test("log-frequency axis round-trips and orders lows below highs", () => {
  for (const f of [30, 100, 440, 1000, 5000, 15000]) {
    const u = logFreqToUnit(f, SPECTRUM.FMIN, RATE / 2);
    assert.ok(u > 0 && u < 1, `unit in range for ${f}`);
    assert.ok(Math.abs(unitToLogFreq(u, SPECTRUM.FMIN, RATE / 2) - f) / f < 1e-9);
  }
  assert.ok(logFreqToUnit(100, 20, 24000) < logFreqToUnit(1000, 20, 24000));
});

test("time/frame helpers invert each other", () => {
  assert.equal(timeToFrame(1.5, RATE), RATE * 1.5);
  assert.equal(frameToTime(RATE, RATE), 1);
});

test("engine result guard accepts new buffers and rejects bad ones", () => {
  const [a, b] = synthSine({ freq: 440, rate: RATE, frames: 64, channels: 2 });
  const good = [new Float32Array(a), new Float32Array(b)];
  assert.equal(validateApplyResult(good, [a, b]), null);
  assert.match(validateApplyResult([a, b], [a, b]), /new|reuses/);
  assert.match(validateApplyResult([new Float32Array(8), new Float32Array(8)], [a, b]), /frames/);
  assert.match(validateApplyResult([new Float32Array(64)], [a, b]), /channel/);
  const nan = new Float32Array(good[0]);
  nan[0] = NaN;
  assert.match(validateApplyResult([nan, good[1]], [a, b]), /non-finite/);
});

test("checksum notices input mutation", () => {
  const [a] = synthSine({ freq: 440, rate: RATE, frames: 8192 });
  const frozen = checksumSamples([a]);
  assert.equal(checksumSamples([a]), frozen);
  a[4091] += 0.5;
  assert.notEqual(checksumSamples([a]), frozen);
});

test("colormap spans black to pale and stays in byte range", () => {
  assert.deepEqual(colormap(0), [0, 0, 0]);
  assert.deepEqual(colormap(1), [252, 255, 218]);
  const mid = colormap(0.5);
  assert.equal(mid.length, 3);
  for (const v of mid) assert.ok(v >= 0 && v <= 255);
});
