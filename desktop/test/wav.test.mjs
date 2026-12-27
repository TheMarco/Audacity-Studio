import test from "node:test";
import assert from "node:assert/strict";
import { encodeWav, decodeWav, wavHeader } from "../ui/wav.js";
import { decode, openWav } from "../ui/audio.js";
import { resample } from "../ui/resample.js";
import { declaredDuration } from "../ui/input-length.js";

const approx = (a, b, eps = 1 / 32768 + 1e-7) => Math.abs(a - b) <= eps;

test("import rounds duration once and keeps both channels on the same frame", async () => {
  for (const [rate, frames] of [[22050, 33], [44100, 44361], [96000, 511], [192000, 1]]) {
    const left = new Float32Array(frames);
    left[frames - 1] = 1;
    const [l, r] = await decode(encodeWav([left, left.map(x => -x)], rate, "float"));
    assert.equal(l.length, Math.max(1, Math.round(frames * 48000 / rate)));
    assert.equal(r.length, l.length);
    assert.ok(l.at(-1) > .05);
    assert.ok(l.every((x, i) => x === -r[i]));
  }
});

test("offline conversion preserves treble and suppresses aliases at the new Nyquist limit", async () => {
  const signal = (hz, frame, rate) => Math.sin(2 * Math.PI * hz * frame / rate);
  const tone = hz => Float32Array.from({length: 9600}, (_, i) => signal(hz, i, 48000));
  for (const rate of [44100, 47999, 88200, 96000]) {
    const [treble, high] = await resample([tone(18500), tone(23000)], 48000, rate);
    assert.equal(treble.length, Math.round(rate / 5));
    // Exclude the filter's transition to silence at the clip boundaries.
    for (let i = 150; i < treble.length - 150; ++i) {
      assert.ok(approx(treble[i], signal(18500, i, rate), .00005));
      if (rate === 44100) assert.ok(Math.abs(high[i]) < .00005);
    }
  }
});

test("16-bit mono round trip", () => {
  const ch = [new Float32Array([0, 0.5, -0.5, 1, -1])];
  const decoded = decodeWav(encodeWav(ch, 44100, 16));
  assert.equal(decoded.sampleRate, 44100);
  assert.equal(decoded.channels.length, 1);
  for (let i = 0; i < ch[0].length; i++) assert.ok(approx(decoded.channels[0][i], ch[0][i]), `frame ${i}`);
});

test("24-bit default stereo round trip preserves order", () => {
  const left = new Float32Array([0.1, -0.2, 0.9]);
  const right = new Float32Array([-0.1, 0.2, -0.9]);
  const decoded = decodeWav(encodeWav([left, right], 48000));
  assert.equal(decoded.sampleRate, 48000);
  assert.equal(decoded.channels.length, 2);
  for (let i = 0; i < 3; i++) {
    assert.ok(approx(decoded.channels[0][i], left[i], 1e-6));
    assert.ok(approx(decoded.channels[1][i], right[i], 1e-6));
  }
});

test("odd-frame mono 24-bit padding decodes", () => {
  const ch = [new Float32Array([0.25, -0.25, 0.75])]; // 9 data bytes -> pad
  const buf = encodeWav(ch, 22050, 24);
  assert.equal(buf.byteLength % 2, 0);
  const decoded = decodeWav(buf);
  assert.equal(decoded.channels[0].length, 3);
  for (let i = 0; i < 3; i++) assert.ok(approx(decoded.channels[0][i], ch[0][i], 1e-6));
});

test("clipping and non-finite map safely", () => {
  const ch = [new Float32Array([2, -2, NaN, Infinity, -Infinity, 0])];
  const decoded = decodeWav(encodeWav(ch, 8000, 16));
  assert.ok(approx(decoded.channels[0][0], 1));
  assert.ok(approx(decoded.channels[0][1], -1));
  for (const i of [2, 3, 4, 5]) assert.equal(decoded.channels[0][i], 0);
});

test("encode validation rejects bad options", () => {
  assert.throws(() => encodeWav([], 44100, 16));
  assert.throws(() => encodeWav([new Float32Array(4), new Float32Array(4), new Float32Array(4)], 44100, 16));
  assert.throws(() => encodeWav([new Float32Array(0)], 44100, 16));
  assert.throws(() => encodeWav([new Float32Array(2), new Float32Array(3)], 44100, 16));
  assert.throws(() => encodeWav([new Float32Array(2)], 0, 16));
  assert.throws(() => encodeWav([new Float32Array(2)], 44100, 8));
  assert.throws(() => encodeWav([new Float32Array(2)], 44100, 32));
  assert.throws(() => encodeWav([new Float32Array(2)], -5, 16));
});

function buildWav({ fmt = 1, channels = 1, rate = 44100, bits = 16, samples = [0], extraChunks = [] }) {
  const bytesPerSample = bits / 8;
  const block = channels * bytesPerSample;
  const dataSize = samples.length * bytesPerSample;
  let extra = 0;
  for (const c of extraChunks) extra += 8 + c.length + (c.length % 2);
  const buf = new ArrayBuffer(12 + extra + 24 + 8 + dataSize + (dataSize % 2));
  const v = new DataView(buf);
  const ascii = (o, s) => { for (let i = 0; i < s.length; i++) v.setUint8(o + i, s.charCodeAt(i)); };
  ascii(0, "RIFF");
  v.setUint32(4, buf.byteLength - 8, true);
  ascii(8, "WAVE");
  let p = 12;
  for (const c of extraChunks) {
    ascii(p, c.id);
    v.setUint32(p + 4, c.length, true);
    for (let i = 0; i < c.length; i++) v.setUint8(p + 8 + i, c.bytes?.[i] ?? 0);
    p += 8 + c.length + (c.length % 2);
  }
  ascii(p, "fmt ");
  v.setUint32(p + 4, 16, true);
  v.setUint16(p + 8, fmt, true);
  v.setUint16(p + 10, channels, true);
  v.setUint32(p + 12, rate, true);
  v.setUint32(p + 16, rate * block, true);
  v.setUint16(p + 20, block, true);
  v.setUint16(p + 22, bits, true);
  p += 24;
  ascii(p, "data");
  v.setUint32(p + 4, dataSize, true);
  p += 8;
  samples.forEach((s, i) => {
    if (fmt === 3) v.setFloat32(p + i * 4, s, true);
    else if (bits === 8) v.setUint8(p + i, Math.round(s * 128 + 128));
    else if (bits === 16) v.setInt16(p + i * 2, s, true);
    else if (bits === 24) {
      let q = s < 0 ? s + 16777216 : s;
      v.setUint8(p + i * 3, q & 0xff);
      v.setUint8(p + i * 3 + 1, (q >>> 8) & 0xff);
      v.setUint8(p + i * 3 + 2, (q >>> 16) & 0xff);
    } else v.setInt32(p + i * 4, s, true);
  });
  return buf;
}

test("extensible WAV uses the PCM or float subtype and preserves channel order", () => {
  for (const fmt of [1, 3]) {
    const samples = [1, -1, 2, -2, 3, -3].map(s => fmt === 3 ? s / 4 : s * 2097152);
    const basic = new Uint8Array(buildWav({ fmt, bits:fmt === 3 ? 32 : 24, channels:6, samples }));
    const extended = new Uint8Array(basic.length + 24);
    extended.set(basic.subarray(0, 36));
    extended.set(basic.subarray(36), 60);
    const view = new DataView(extended.buffer);
    view.setUint32(4, extended.length - 8, true);
    view.setUint32(16, 40, true);
    view.setUint16(20, 0xfffe, true);
    extended.set([22, 0, basic[34], 0, 63, 0, 0, 0, fmt, 0, 0, 0, 0, 0, 16, 0, 128, 0, 0, 170, 0, 56, 155, 113], 36);
    assert.throws(() => decodeWav(extended), /channel count/);
    const {channels} = decodeWav(extended, 32);
    assert.deepEqual(channels.map(c => c[0]), [.25, -.25, .5, -.5, .75, -.75]);
    extended[59] = 0;
    assert.throws(() => decodeWav(extended, 32), /extensible/);
  }
});

test("decode supports 8-bit, 32-bit PCM and float32; skips unknown chunks", () => {
  const d8 = decodeWav(buildWav({ bits: 8, samples: [0, 0.5, -1] }));
  assert.equal(d8.channels[0].length, 3);
  assert.ok(approx(d8.channels[0][0], 0, 0.02));
  assert.ok(approx(d8.channels[0][1], 0.5, 0.02));
  assert.equal(d8.channels[0][2], -1);
  const d32 = decodeWav(buildWav({ bits: 32, samples: [2147483647, -2147483648] }));
  assert.ok(approx(d32.channels[0][0], 1, 1e-6));
  assert.equal(d32.channels[0][1], -1);
  const df = decodeWav(buildWav({ fmt: 3, bits: 32, samples: [0.5, -0.25] }));
  assert.ok(approx(df.channels[0][0], 0.5, 1e-7));
  const dx = decodeWav(buildWav({ bits: 16, samples: [1000], extraChunks: [{ id: "JUNK", length: 4, bytes: [1, 2, 3, 4] }] }));
  assert.equal(dx.channels[0][0], 1000 / 32768);
});

test("partial audio never falls through to a permissive system decoder", async () => {
  const wav = buildWav({ samples: new Array(200).fill(1) });
  await assert.rejects(decode(wav.slice(0, -10)), /Incomplete audio/);
  // Unknown streaming length and absent trailing padding are not truncation.
  const unknown = encodeWav([new Float32Array(3)], 48000, 24);
  assert.equal(declaredDuration(unknown.slice(0, -1)), 0);
  new DataView(unknown).setUint32(40, 0xffffffff, true);
  assert.equal(declaredDuration(unknown), 0);

  const movie = new Uint8Array(40);
  const view = new DataView(movie.buffer);
  view.setUint32(0, 16);
  movie.set(Buffer.from("ftyp"), 4);
  view.setUint32(16, 1);
  movie.set(Buffer.from("mdat"), 20);
  view.setBigUint64(24, 24n);
  assert.equal(declaredDuration(movie.buffer), 0);
  await assert.rejects(decode(movie.buffer.slice(0, -1)), /Incomplete audio/);
});

test("recovered RF64 audio keeps float headroom and checks all 64 bits of the payload length", async () => {
  const header = wavHeader(2, 2 ** 29, 48000, "float", true);
  const payload = Float32Array.of(1.125, -.25, .375, -.75);
  header.setBigUint64(20, 72n + BigInt(payload.byteLength), true);
  header.setBigUint64(28, BigInt(payload.byteLength), true);
  header.setBigUint64(36, 2n, true);
  const file = new Blob([header, payload]);
  const expected = [Float32Array.of(1.125, .375), Float32Array.of(-.25, -.75)];
  assert.deepEqual(await decode(await file.arrayBuffer()), expected);
  assert.deepEqual(await openWav(file, 2), expected);
  await assert.rejects(decode(await file.slice(0, -8).arrayBuffer()), /Incomplete audio/);
  await assert.rejects(openWav(file.slice(0, -1), 2), /Incomplete audio/);
  header.setBigUint64(28, 2n ** 32n + BigInt(payload.byteLength), true);
  await assert.rejects(decode(await new Blob([header, payload]).arrayBuffer()), /Incomplete audio/);
  header.setBigUint64(28, 0xffffffffffffffffn, true);
  assert.equal(declaredDuration(await new Blob([header, payload]).arrayBuffer()), 0);
});

test("long multibyte WAV input reads whole frames in bounded blocks and fails on a short read", async () => {
  const n = Math.floor(4 * 1024 * 1024 / 6);
  const left = new Float32Array(n + 2);
  left[0] = .125;
  left.set([.5, -.75, .25], n - 1);
  const right = left.map(v => -v);
  const blob = new Blob([encodeWav([left, right], 48000, 24)]);
  let short = false;
  const file = {size: blob.size, slice(start, end) {
    assert.ok(end - start <= 4 * 1024 * 1024);
    return blob.slice(start, short && end === blob.size ? end - 1 : end);
  }};
  const updates = [], peaks = [];
  const result = await openWav(file, 2, i => updates.push(i), (ch, i) => peaks.push(ch[i - 1]));
  assert.equal(result.length, 2);
  for (const [i, samples] of [left, right].entries()) {
    assert.equal(result[i].length, samples.length);
    assert.ok(result[i].every((v, j) => v === samples[j]));
  }
  assert.deepEqual(updates, [n, n + 2]);
  assert.deepEqual(peaks, [.5, -.5, .25, -.25]);
  short = true;
  await assert.rejects(openWav(file, 2), /Incomplete audio/);
});

test("file conversion preserves filter history and reports progress in project frames", async () => {
  const input = Float32Array.from({length: 271073}, (_, i) => Math.sin(i * .173) * .8);
  input[input.length - 1] = 1.125;
  for (const rate of [44100, 96000]) {
    const bytes = encodeWav([input, input.map(x => -x)], rate, "float");
    const expected = await decode(bytes);
    let updates = 0, last = 0;
    const signals = new Map();
    const rendered = await openWav(new Blob([bytes]), 2, (n, total) => {
      assert.equal(total, expected[0].length);
      assert.ok(n > last && n <= total);
      assert.equal(signals.size, 2);
      for (const end of signals.values()) assert.equal(end, n);
      last = n;
      ++updates;
    }, (channel, end) => signals.set(channel, end));
    assert.ok(updates > 1);
    assert.equal(last, expected[0].length);
    for (const [i, channel] of rendered.entries()) {
      assert.equal(channel.length, last);
      assert.ok(channel.every((v, j) => v === expected[i][j]));
    }
  }
});

test("decode rejects malformed or unsupported", () => {
  assert.throws(() => decodeWav(new ArrayBuffer(10)));
  const bad = buildWav({ bits: 16, samples: [0] });
  new DataView(bad).setUint8(0, 0x58);
  assert.throws(() => decodeWav(bad));
  assert.throws(() => decodeWav(buildWav({ fmt: 7, bits: 16, samples: [0] }))); // unsupported format
  assert.throws(() => decodeWav(buildWav({ channels: 1, bits: 16, samples: [0] }).slice(0, 30))); // truncated
  const noData = buildWav({ bits: 16, samples: [0] }).slice(0, 36);
  assert.throws(() => decodeWav(noData));
  assert.throws(() => decodeWav("nope"));
});
