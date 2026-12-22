import test from "node:test";
import assert from "node:assert/strict";
import { encodeWav, decodeWav } from "../ui/wav.js";

const approx = (a, b, eps = 1 / 32768 + 1e-7) => Math.abs(a - b) <= eps;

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
