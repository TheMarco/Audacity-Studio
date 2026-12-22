// Standalone dependency-free ES module for WAV serialization.
// Supports integer PCM 16/24 and float32 encoding and PCM 8/16/24/32 + float32 LE decoding.

function readAscii(view, offset, length) {
  let s = "";
  for (let i = 0; i < length; i++) s += String.fromCharCode(view.getUint8(offset + i));
  return s;
}

function writeAscii(view, offset, s) {
  for (let i = 0; i < s.length; i++) view.setUint8(offset + i, s.charCodeAt(i) & 0xff);
}

function validateChannels(channels) {
  if (!Array.isArray(channels) || (channels.length !== 1 && channels.length !== 2)) {
    throw new RangeError("channels must be an array of 1 or 2 Float32Array");
  }
  for (const ch of channels) {
    if (!(ch instanceof Float32Array)) {
      throw new TypeError("each channel must be a Float32Array");
    }
  }
  const frames = channels[0].length;
  if (!Number.isInteger(frames) || frames <= 0) {
    throw new RangeError("channels must have nonzero frame length");
  }
  for (const ch of channels) {
    if (ch.length !== frames) {
      throw new RangeError("all channels must have the same frame length");
    }
  }
  return frames;
}

function sanitizeSample(v) {
  if (!Number.isFinite(v)) return 0;
  if (v > 1) return 1;
  if (v < -1) return -1;
  return v;
}

/**
 * Encode mono/stereo float samples as integer PCM or IEEE float WAV.
 * @param {Float32Array[]} channels - 1 or 2 channels, same nonzero length
 * @param {number} sampleRate - positive integer sample rate
 * @param {number|string} [bits=24] - 16, 24 or "float"
 * @returns {ArrayBuffer}
 */
export function encodeWav(channels, sampleRate, bits = 24) {
  const frames = validateChannels(channels);
  if (!Number.isInteger(sampleRate) || sampleRate <= 0 || sampleRate > 384000) {
    throw new RangeError("sampleRate must be a positive integer (1..384000)");
  }
  const floating = bits === "float";
  if (floating) bits = 32;
  if (!floating && bits !== 16 && bits !== 24) {
    throw new RangeError("bits must be 16 or 24");
  }
  const numChannels = channels.length;
  const bytesPerSample = bits / 8;
  const blockAlign = numChannels * bytesPerSample;
  const byteRate = sampleRate * blockAlign;
  const dataSize = frames * blockAlign;
  const pad = dataSize % 2 === 1 ? 1 : 0;
  const buffer = new ArrayBuffer(44 + dataSize + pad);
  const view = new DataView(buffer);
  writeAscii(view, 0, "RIFF");
  view.setUint32(4, 36 + dataSize + pad, true);
  writeAscii(view, 8, "WAVE");
  writeAscii(view, 12, "fmt ");
  view.setUint32(16, 16, true);
  view.setUint16(20, floating ? 3 : 1, true);
  view.setUint16(22, numChannels, true);
  view.setUint32(24, sampleRate, true);
  view.setUint32(28, byteRate, true);
  view.setUint16(32, blockAlign, true);
  view.setUint16(34, bits, true);
  writeAscii(view, 36, "data");
  view.setUint32(40, dataSize, true);

  let offset = 44;
  if (floating) {
    for (let i = 0; i < frames; i++) for (const channel of channels) {
      view.setFloat32(offset, Number.isFinite(channel[i]) ? channel[i] : 0, true);
      offset += 4;
    }
  } else if (bits === 16) {
    for (let i = 0; i < frames; i++) {
      for (let c = 0; c < numChannels; c++) {
        const s = sanitizeSample(channels[c][i]);
        let q = Math.round(s * 32768);
        if (q > 32767) q = 32767;
        if (q < -32768) q = -32768;
        view.setInt16(offset, q, true);
        offset += 2;
      }
    }
  } else {
    for (let i = 0; i < frames; i++) {
      for (let c = 0; c < numChannels; c++) {
        const s = sanitizeSample(channels[c][i]);
        let q = Math.round(s * 8388608);
        if (q > 8388607) q = 8388607;
        if (q < -8388608) q = -8388608;
        if (q < 0) q += 16777216;
        view.setUint8(offset, q & 0xff);
        view.setUint8(offset + 1, (q >>> 8) & 0xff);
        view.setUint8(offset + 2, (q >>> 16) & 0xff);
        offset += 3;
      }
    }
  }
  if (pad) view.setUint8(offset, 0);
  return buffer;
}

function toBytes(input) {
  if (input instanceof ArrayBuffer) return { bytes: new Uint8Array(input), view: new DataView(input) };
  if (ArrayBuffer.isView(input)) {
    const b = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
    return { bytes: b, view: new DataView(b.buffer, b.byteOffset, b.byteLength) };
  }
  throw new TypeError("decodeWav expects an ArrayBuffer");
}

/**
 * Decode PCM 8/16/24/32 or float32 LE WAV (mono/stereo).
 * @param {ArrayBuffer} arrayBuffer
 * @returns {{sampleRate:number, channels:Float32Array[]}}
 */
export function decodeWav(arrayBuffer) {
  const { bytes, view } = toBytes(arrayBuffer);
  const n = bytes.length;
  if (n < 44) throw new RangeError("buffer too short to be a WAV file");
  if (readAscii(view, 0, 4) !== "RIFF") throw new Error("not a RIFF file");
  const riffSize = view.getUint32(4, true);
  if (riffSize < 36 || riffSize + 8 > n + 1) throw new Error("corrupt RIFF size");
  if (readAscii(view, 8, 4) !== "WAVE") throw new Error("not a WAVE file");

  let fmt = null;
  let dataOffset = -1;
  let dataSize = 0;
  let pos = 12;
  while (pos + 8 <= n) {
    const id = readAscii(view, pos, 4);
    const size = view.getUint32(pos + 4, true);
    const start = pos + 8;
    if (start + size > n) throw new RangeError(`chunk "${id}" overruns buffer`);
    if (id === "fmt ") {
      if (size < 16) throw new Error("malformed fmt chunk");
      const audioFormat = view.getUint16(start, true);
      const numChannels = view.getUint16(start + 2, true);
      const sampleRate = view.getUint32(start + 4, true);
      const byteRate = view.getUint32(start + 8, true);
      const blockAlign = view.getUint16(start + 12, true);
      const bitsPerSample = view.getUint16(start + 14, true);
      fmt = { audioFormat, numChannels, sampleRate, byteRate, blockAlign, bitsPerSample };
    } else if (id === "data" && dataOffset === -1) {
      dataOffset = start;
      dataSize = size;
    }
    pos = start + size + (size % 2);
  }
  if (!fmt) throw new Error("missing fmt chunk");
  if (dataOffset === -1) throw new Error("missing data chunk");
  const { audioFormat, numChannels, sampleRate, byteRate, blockAlign, bitsPerSample } = fmt;
  if (numChannels !== 1 && numChannels !== 2) throw new Error("only mono/stereo supported");
  if (!Number.isInteger(sampleRate) || sampleRate <= 0 || sampleRate > 384000) {
    throw new Error("unsupported sample rate");
  }
  const isPcm = audioFormat === 1;
  const isFloat = audioFormat === 3;
  if (!isPcm && !isFloat) throw new Error("unsupported WAV format (only PCM 8/16/24/32 and float32)");
  if (isFloat && bitsPerSample !== 32) throw new Error("unsupported float bit depth (only 32)");
  if (isPcm && bitsPerSample !== 8 && bitsPerSample !== 16 && bitsPerSample !== 24 && bitsPerSample !== 32) {
    throw new Error("unsupported PCM bit depth");
  }
  const bytesPerSample = bitsPerSample / 8;
  if (blockAlign !== numChannels * bytesPerSample) throw new Error("malformed fmt: bad blockAlign");
  if (byteRate !== sampleRate * blockAlign) throw new Error("malformed fmt: bad byteRate");
  if (dataSize === 0) throw new Error("empty data chunk");
  if (dataSize % blockAlign !== 0) throw new Error("data size is not a whole number of frames");
  if (dataOffset + dataSize > n) throw new RangeError("data chunk overruns buffer");
  const frames = dataSize / blockAlign;
  if (!Number.isInteger(frames) || frames <= 0) throw new Error("no frames in data chunk");

  const channels = [];
  for (let c = 0; c < numChannels; c++) channels.push(new Float32Array(frames));

  let off = dataOffset;
  if (isFloat) {
    for (let i = 0; i < frames; i++) {
      for (let c = 0; c < numChannels; c++) {
        channels[c][i] = view.getFloat32(off, true);
        off += 4;
      }
    }
  } else if (bitsPerSample === 8) {
    for (let i = 0; i < frames; i++) {
      for (let c = 0; c < numChannels; c++) {
        channels[c][i] = (view.getUint8(off) - 128) / 128;
        off += 1;
      }
    }
  } else if (bitsPerSample === 16) {
    for (let i = 0; i < frames; i++) {
      for (let c = 0; c < numChannels; c++) {
        channels[c][i] = view.getInt16(off, true) / 32768;
        off += 2;
      }
    }
  } else if (bitsPerSample === 24) {
    for (let i = 0; i < frames; i++) {
      for (let c = 0; c < numChannels; c++) {
        const b0 = view.getUint8(off);
        const b1 = view.getUint8(off + 1);
        const b2 = view.getUint8(off + 2);
        let q = b0 | (b1 << 8) | (b2 << 16);
        if (q & 0x800000) q -= 0x1000000;
        channels[c][i] = q / 8388608;
        off += 3;
      }
    }
  } else {
    for (let i = 0; i < frames; i++) {
      for (let c = 0; c < numChannels; c++) {
        channels[c][i] = view.getInt32(off, true) / 2147483648;
        off += 4;
      }
    }
  }
  return { sampleRate, channels };
}
