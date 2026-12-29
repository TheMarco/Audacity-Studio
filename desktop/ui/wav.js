// Standalone dependency-free ES module for WAV serialization.
// Supports integer PCM 16/24 and float32 encoding and PCM 8/16/24/32 + float32 LE decoding.

// A multitrack session can have hundreds of millions of samples. Avoid
// a callback for each one when validating an entire channel.
export function finiteSamples(samples) {
  for (let i = 0; i < samples.length; ++i) {
    if (!Number.isFinite(samples[i])) return false;
  }
  return true;
}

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
  const { buffer, write } = wavWriter(channels, sampleRate, bits);
  write(0, channels[0].length);
  return buffer;
}

// A long mix can yield between writes without copying the PCM or assembling
// several separate WAV files. Both writers use the same quantization.
export function wavWriter(channels, sampleRate, bits = 24) {
  const frames = validateChannels(channels);
  const header = wavHeader(channels.length, frames, sampleRate, bits);
  const buffer = new ArrayBuffer(8 + header.getUint32(4, true));
  new Uint8Array(buffer).set(new Uint8Array(header.buffer));
  const view = new DataView(buffer);
  const depth = bits === "float" ? 32 : bits;
  // ArrayBuffer already zero-fills the optional pad byte.
  return { buffer, write: (start, end) => writeFrames(view, channels, depth, start, end) };
}

// A pending recording can be saved from the temporary file even when the
// editor cannot allocate enough memory to open it on the timeline.
export function wavHeader(numChannels, frames, sampleRate, bits, allowRF64 = false) {
  // Recovery can stream one interleaved float file for the complete take.
  const group=allowRF64 && bits==="float" && Number.isInteger(numChannels) && numChannels>=1 && numChannels<=32;
  if ((!group && ![1, 2].includes(numChannels)) || !Number.isSafeInteger(frames) || frames < 1) {
    throw new RangeError("Invalid WAV dimensions");
  }
  if (!Number.isInteger(sampleRate) || sampleRate <= 0 || sampleRate > 384000) {
    throw new RangeError("sampleRate must be a positive integer (1..384000)");
  }
  const floating = bits === "float";
  if (floating) bits = 32;
  if (!floating && bits !== 16 && bits !== 24) {
    throw new RangeError("bits must be 16 or 24");
  }
  const bytesPerSample = bits / 8;
  const blockAlign = numChannels * bytesPerSample;
  const byteRate = sampleRate * blockAlign;
  const dataSize = frames * blockAlign;
  const pad = dataSize % 2 === 1 ? 1 : 0;
  const large = 36 + dataSize + pad > 0xffffffff;
  if (large && !allowRF64) throw new RangeError("WAV exceeds 4 GB. Choose a shorter range or lower resolution.");
  const view = new DataView(new ArrayBuffer(large ? 80 : 44));
  writeAscii(view, 0, large ? "RF64" : "RIFF");
  view.setUint32(4, large ? 0xffffffff : 36 + dataSize + pad, true);
  writeAscii(view, 8, "WAVE");
  if (large) {
    // Long takes can still be recovered to disk without a single >4 GB buffer.
    writeAscii(view, 12, "ds64");
    view.setUint32(16, 28, true);
    view.setBigUint64(20, BigInt(72 + dataSize + pad), true);
    view.setBigUint64(28, BigInt(dataSize), true);
    view.setBigUint64(36, BigInt(frames), true);
    // No other oversized chunks, so the table length at 44 stays zero.
  }
  const fmt = large ? 48 : 12;
  writeAscii(view, fmt, "fmt ");
  view.setUint32(fmt + 4, 16, true);
  view.setUint16(fmt + 8, floating ? 3 : 1, true);
  view.setUint16(fmt + 10, numChannels, true);
  view.setUint32(fmt + 12, sampleRate, true);
  view.setUint32(fmt + 16, byteRate, true);
  view.setUint16(fmt + 20, blockAlign, true);
  view.setUint16(fmt + 22, bits, true);
  writeAscii(view, fmt + 24, "data");
  view.setUint32(fmt + 28, large ? 0xffffffff : dataSize, true);
  return view;
}

function writeFrames(view, channels, bits, start, end) {
  const numChannels = channels.length;
  let offset = 44 + start * numChannels * (bits / 8);
  if (bits === 32) {
    for (let i = start; i < end; i++) for (let c = 0; c < numChannels; c++) {
      const value = channels[c][i];
      view.setFloat32(offset, Number.isFinite(value) ? value : 0, true);
      offset += 4;
    }
  } else if (bits === 16) {
    for (let i = start; i < end; i++) {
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
    for (let i = start; i < end; i++) {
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
}

// Other codecs and nonstandard WAV headers may still play through Web Audio.
class UnsupportedWav extends Error {}

// Request just the headers, skipping over artwork and other metadata by
// offset. Both the in-memory decoder and the file reader use the same parser.
// The largest header we need is fmt + 40 bytes for WAVEFORMATEXTENSIBLE.
const headerBytes = 48;
function* waveLayout(n, maxChannels) {
  if (n < 44) throw new RangeError("buffer too short to be a WAV file");
  const header = yield 0;
  const tag = readAscii(header, 0, 4);
  const rf64 = tag === "RF64" || tag === "BW64";
  if (!rf64 && tag !== "RIFF") throw new UnsupportedWav("not a RIFF file");
  if (readAscii(header, 8, 4) !== "WAVE") throw new UnsupportedWav("not a WAVE file");
  const riffSize = header.getUint32(4, true);
  if (!rf64 && (riffSize < 36 || riffSize + 8 > n + 1)) throw new UnsupportedWav("corrupt RIFF size");
  if (rf64 && (readAscii(header, 12, 4) !== "ds64" || header.getUint32(16, true) < 28))
    throw new UnsupportedWav("missing ds64 chunk");

  let fmt = null;
  let dataOffset = -1;
  let dataSize = 0;
  let pos = 12;
  for (let i = 0; i < 4096 && pos + 8 <= n; i++) {
    const view = yield pos;
    const id = readAscii(view, 0, 4);
    let size = view.getUint32(4, true);
    if (rf64 && id === "data" && size === 0xffffffff) {
      const payload = header.getBigUint64(28, true);
      if (payload === 0xffffffffffffffffn) throw new UnsupportedWav("unknown RF64 length");
      size = Number(payload);
    } else if (size === 0xffffffff || size === 0x7fffffff) {
      throw new UnsupportedWav("unknown WAV chunk length");
    }
    const start = pos + 8;
    if (size > n - start) throw new RangeError(`Incomplete audio. WAV chunk "${id}" overruns buffer.`);
    if (id === "fmt ") {
      if (size < 16) throw new UnsupportedWav("malformed fmt chunk");
      let audioFormat = view.getUint16(8, true);
      const numChannels = view.getUint16(10, true);
      const sampleRate = view.getUint32(12, true);
      const byteRate = view.getUint32(16, true);
      const blockAlign = view.getUint16(20, true);
      const bitsPerSample = view.getUint16(22, true);
      if (audioFormat === 0xfffe) {
        // WAVEFORMATEXTENSIBLE is common for 24-bit and multichannel WAVs.
        // Only unpack standard PCM/float subtype GUIDs. Keep file channel
        // order and use the container width (valid bits are left-aligned).
        if (size < 40 || view.getUint16(24, true) < 22 ||
            view.getUint16(26, true) > bitsPerSample ||
            view.getUint32(36) !== 0x00001000 ||
            view.getUint32(40) !== 0x800000aa ||
            view.getUint32(44) !== 0x00389b71)
          throw new UnsupportedWav("unsupported extensible WAV format");
        audioFormat = view.getUint32(32, true);
      }
      fmt = { audioFormat, numChannels, sampleRate, byteRate, blockAlign, bitsPerSample };
    } else if (id === "data" && dataOffset === -1) {
      dataOffset = start;
      dataSize = size;
    }
    if (fmt && dataOffset !== -1) break;
    pos = start + size + (size % 2);
  }
  if (!fmt) throw new UnsupportedWav("missing fmt chunk");
  if (dataOffset === -1) throw new UnsupportedWav("missing data chunk");
  const { audioFormat, numChannels, sampleRate, byteRate, blockAlign, bitsPerSample } = fmt;
  if (!numChannels || numChannels > maxChannels) throw new UnsupportedWav("unsupported WAV channel count");
  if (!Number.isInteger(sampleRate) || sampleRate <= 0 || sampleRate > 384000) {
    throw new UnsupportedWav("unsupported sample rate");
  }
  const isPcm = audioFormat === 1;
  const isFloat = audioFormat === 3;
  if (!isPcm && !isFloat) throw new UnsupportedWav("unsupported WAV format (only PCM 8/16/24/32 and float32)");
  if (isFloat && bitsPerSample !== 32) throw new UnsupportedWav("unsupported float bit depth (only 32)");
  if (isPcm && bitsPerSample !== 8 && bitsPerSample !== 16 && bitsPerSample !== 24 && bitsPerSample !== 32) {
    throw new UnsupportedWav("unsupported PCM bit depth");
  }
  const bytesPerSample = bitsPerSample / 8;
  if (blockAlign !== numChannels * bytesPerSample) throw new UnsupportedWav("malformed fmt: bad blockAlign");
  if (byteRate !== sampleRate * blockAlign) throw new UnsupportedWav("malformed fmt: bad byteRate");
  if (dataSize === 0) throw new UnsupportedWav("empty data chunk");
  if (dataSize % blockAlign !== 0) throw new UnsupportedWav("data size is not a whole number of frames");
  const frames = dataSize / blockAlign;
  if (!Number.isInteger(frames) || frames <= 0) throw new UnsupportedWav("no frames in data chunk");

  return { sampleRate, numChannels, dataOffset, blockAlign, bitsPerSample, isFloat, frames };
}

/** Decode a PCM or float WAV from a buffer or a typed array view. */
export function decodeWav(input, maxChannels = 2) {
  if (!ArrayBuffer.isView(input) && !(input instanceof ArrayBuffer))
    throw new TypeError("decodeWav expects an ArrayBuffer");
  const bytes = ArrayBuffer.isView(input)
    ? new Uint8Array(input.buffer, input.byteOffset, input.byteLength) : new Uint8Array(input);
  const layout = waveLayout(bytes.length, maxChannels);
  let step = layout.next();
  while (!step.done) {
    const offset = step.value;
    step = layout.next(new DataView(bytes.buffer, bytes.byteOffset + offset, bytes.length - offset));
  }
  const info = step.value;
  const channels = allocateChannels(info);
  const data = new DataView(bytes.buffer, bytes.byteOffset + info.dataOffset);
  readFrames(data, info, channels, 0, info.frames);
  return { sampleRate: info.sampleRate, channels };
}

export function allocateChannels({ numChannels, frames }) {
  try {
    return Array.from({ length: numChannels }, () => new Float32Array(frames));
  } catch (error) {
    if (!(error instanceof RangeError)) throw error;
    throw new Error("Not enough memory for this WAV. Try opening a shorter excerpt.");
  }
}

// A saved RF64 recording can exceed the WebView's ArrayBuffer limit.
// Keep only the decoded channels and one small block of interleaved audio.
async function fileLayout(file, maxChannels) {
  const layout = waveLayout(file.size, maxChannels);
  let step = layout.next();
  while (!step.done) {
    const offset = step.value;
    const header = await file.slice(offset, offset + headerBytes).arrayBuffer();
    step = layout.next(new DataView(header));
  }
  return step.value;
}

export async function openWavSource(file, maxChannels = 2) {
  // Compressed WAV and other unsupported headers may still be playable via
  // the system decoder. Only fall back before allocating or reading samples.
  const info = await fileLayout(file, maxChannels).catch(error => {
    if (!(error instanceof UnsupportedWav) || file.size > 0x7fffffff) throw error;
    return null;
  });
  if (!info) return null;
  const { sampleRate, frames, numChannels, blockAlign, dataOffset } = info;
  async function read(first, count, channels, offset) {
    const start = dataOffset + first * blockAlign;
    const bytes = await file.slice(start, start + count * blockAlign).arrayBuffer();
    if (bytes.byteLength !== count * blockAlign) throw new Error("Incomplete audio in WAV file.");
    readFrames(new DataView(bytes), info, channels, offset, count);
    if (info.isFloat && channels.some(ch => !finiteSamples(ch.subarray(offset, offset + count))))
      throw new Error("Invalid audio samples");
  }
  return { sampleRate, frames, numChannels, blockAlign, read };
}

function readFrames(view, { isFloat, numChannels, bitsPerSample }, channels, first, count) {
  let off = 0;
  const end = first + count;
  if (isFloat) {
    for (let i = first; i < end; i++) {
      for (let c = 0; c < numChannels; c++) {
        channels[c][i] = view.getFloat32(off, true);
        off += 4;
      }
    }
  } else if (bitsPerSample === 8) {
    for (let i = first; i < end; i++) {
      for (let c = 0; c < numChannels; c++) {
        channels[c][i] = (view.getUint8(off) - 128) / 128;
        off += 1;
      }
    }
  } else if (bitsPerSample === 16) {
    for (let i = first; i < end; i++) {
      for (let c = 0; c < numChannels; c++) {
        channels[c][i] = view.getInt16(off, true) / 32768;
        off += 2;
      }
    }
  } else if (bitsPerSample === 24) {
    for (let i = first; i < end; i++) {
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
    for (let i = first; i < end; i++) {
      for (let c = 0; c < numChannels; c++) {
        channels[c][i] = view.getInt32(off, true) / 2147483648;
        off += 4;
      }
    }
  }
}
