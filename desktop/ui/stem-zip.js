// Portable ZIP32 (STORE, no compression) streaming writer plus safe stem naming.
//
// Pure portable ES: no dependencies, no UI, no filesystem access.
// The caller owns rendering and the transactional save; this module only
// produces archive bytes and file names.
//
// ZIP layout refresher (all multi-byte fields little-endian):
//   [local header + file data] * N, then central directory, then EOCD.

const MAX32 = 0xffffffff;
const MAX16 = 0xffff;
const SIG_LOCAL = 0x04034b50;
const SIG_CENTRAL = 0x02014b50;
const SIG_EOCD = 0x06054b50;
const FLAG_UTF8 = 0x0800;
const VERSION_MADE_BY = 0x0314; // Unix (3), spec 2.0 (20)
const EXTERNAL_ATTRS = 0x81a40000; // Unix regular file 0644
const DATA_CHUNK = 2**21;

// --- CRC-32 (IEEE 802.3) ----------------------------------------------------

const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32(bytes,previous=0) {
  let c = previous ^ 0xffffffff;
  for (let i = 0; i < bytes.length; i++) c = CRC_TABLE[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

// --- DOS date/time ----------------------------------------------------------

function dosDateTime(date) {
  const year = Math.min(2107, Math.max(1980, date.getFullYear()));
  return {
    time: ((date.getHours() << 11) | (date.getMinutes() << 5) | (date.getSeconds() >> 1)) & 0xffff,
    date: (((year - 1980) << 9) | ((date.getMonth() + 1) << 5) | date.getDate()) & 0xffff,
  };
}

// --- Entry name validation --------------------------------------------------
//
// ZIP32 names are UTF-8 here (general-purpose flag bit 11). Reject anything a
// common extractor or OS would misinterpret: absolute paths, drive letters,
// backslashes, directory traversal, directories themselves, Windows-reserved
// characters, control characters, and blank/trailing-dot names.

const CONTROL_RE = /[\x00-\x1f\x7f]/;
const RESERVED_RE = /[<>:"|?*]/;

function validateEntryName(name) {
  if (typeof name !== "string") throw new TypeError(`zip entry name must be a string, got ${typeof name}`);
  if (name.length === 0) throw new Error("zip entry name must not be empty");
  if (CONTROL_RE.test(name)) throw new Error(`invalid zip entry name ${JSON.stringify(name)}: control characters are not allowed`);
  if (name.includes("\\")) throw new Error(`invalid zip entry name ${JSON.stringify(name)}: backslashes are not allowed`);
  if (RESERVED_RE.test(name) || /^[A-Za-z]:/.test(name))
    throw new Error(`invalid zip entry name ${JSON.stringify(name)}: reserved characters are not allowed`);
  if (name.startsWith("/")) throw new Error(`invalid zip entry name ${JSON.stringify(name)}: absolute paths are not allowed`);
  if (name.endsWith("/")) throw new Error(`invalid zip entry name ${JSON.stringify(name)}: directories are not supported`);
  for (const part of name.split("/")) {
    if (part === "" || part === "." || part === "..")
      throw new Error(`invalid zip entry name ${JSON.stringify(name)}: empty or dot segments are not allowed`);
    if (/[. ]$/.test(part))
      throw new Error(`invalid zip entry name ${JSON.stringify(name)}: names must not end with a space or dot`);
  }
  const encodedLength = new TextEncoder().encode(name).length;
  if (encodedLength === 0) throw new Error("zip entry name must not be empty");
  if (encodedLength > MAX16) throw new Error("zip entry name exceeds 65535 UTF-8 bytes");
  return encodedLength;
}

// --- Streaming writer -------------------------------------------------------

function localHeader({ nameBytes, crc, size, time, date, streamed }) {
  const header = new Uint8Array(30 + nameBytes.length);
  const v = new DataView(header.buffer, header.byteOffset, header.byteLength);
  v.setUint32(0, SIG_LOCAL, true);
  v.setUint16(4, 20, true); // STORE with the UTF-8 filename flag
  v.setUint16(6, FLAG_UTF8 | (streamed ? 8 : 0), true);
  v.setUint16(8, 0, true); // method: STORE
  v.setUint16(10, time, true);
  v.setUint16(12, date, true);
  v.setUint32(14, crc, true);
  v.setUint32(18, size, true);
  v.setUint32(22, size, true);
  v.setUint16(26, nameBytes.length, true);
  v.setUint16(28, 0, true); // no extra field
  header.set(nameBytes, 30);
  return header;
}

function centralHeader({ nameBytes, crc, size, offset, time, date, streamed }) {
  const record = new Uint8Array(46 + nameBytes.length);
  const v = new DataView(record.buffer, record.byteOffset, record.byteLength);
  v.setUint32(0, SIG_CENTRAL, true);
  v.setUint16(4, VERSION_MADE_BY, true);
  v.setUint16(6, 20, true);
  v.setUint16(8, FLAG_UTF8 | (streamed ? 8 : 0), true);
  v.setUint16(10, 0, true); // method: STORE
  v.setUint16(12, time, true);
  v.setUint16(14, date, true);
  v.setUint32(16, crc, true);
  v.setUint32(20, size, true);
  v.setUint32(24, size, true);
  v.setUint16(28, nameBytes.length, true);
  v.setUint16(30, 0, true); // extra
  v.setUint16(32, 0, true); // comment
  v.setUint16(34, 0, true); // disk number
  v.setUint16(36, 0, true); // internal attributes
  v.setUint32(38, EXTERNAL_ATTRS, true);
  v.setUint32(42, offset, true);
  record.set(nameBytes, 46);
  return record;
}

// Emit the bytes of a valid ZIP32 STORE archive as Uint8Array chunks.
//
// entries: an async (or sync) iterable of { name: string, bytes: Uint8Array }.
// Only small per-entry metadata (name, crc, size, offset) is retained between
// entries; file data is streamed through and never accumulated.
// Throws cleanly on invalid/duplicate names and on anything that would
// overflow ZIP32 32-bit fields (single size, offsets, counts, directory size).
export async function* zipStream(entries) {
  // Accept any async iterable or sync iterable, nothing else (strings are
  // iterable but never a valid entry list).
  if (typeof entries === "string") throw new TypeError("zipStream entries must be an async or sync iterable");
  const asyncOk = !!entries && typeof entries[Symbol.asyncIterator] === "function";
  const syncOk = !!entries && typeof entries[Symbol.iterator] === "function";
  if (!asyncOk && !syncOk) throw new TypeError("zipStream entries must be an async or sync iterable");
  const { time, date } = dosDateTime(new Date());
  const encoder = new TextEncoder();
  const seen = new Set();
  const central = [];
  let offset = 0;

  for await (const entry of entries) {
    if (!entry || typeof entry !== "object") throw new TypeError("zip entry must be an object { name, bytes }");
    const { name, bytes } = entry;
    validateEntryName(name);
    if (seen.has(name)) throw new Error(`duplicate zip entry name: ${JSON.stringify(name)}`);
    const streamed = !!entry.parts;
    if (!streamed && !(bytes instanceof Uint8Array)) throw new TypeError(`zip entry ${JSON.stringify(name)} bytes must be a Uint8Array`);
    // Length is read before touching data so oversized guards never allocate.
    const size = streamed ? entry.size : bytes.length;
    if (!Number.isInteger(size) || size < 0 || size > MAX32)
      throw new RangeError(`zip entry ${JSON.stringify(name)} exceeds the ZIP32 4GB size limit`);
    if (central.length >= MAX16)
      throw new RangeError("archive exceeds the ZIP32 limit of 65535 entries");
    const nameBytes = encoder.encode(name);
    if (nameBytes.length === 0 || nameBytes.length > MAX16)
      throw new Error(`invalid zip entry name ${JSON.stringify(name)}: encoded length out of range`);
    const headerSize = 30 + nameBytes.length + (streamed ? 16 : 0);
    if (offset > MAX32 - headerSize - size)
      throw new RangeError("archive exceeds the ZIP32 4GB offset limit");
    let crc = streamed ? 0 : crc32(bytes);
    const localOffset = offset;
    yield localHeader({ nameBytes, crc, size:streamed?0:size, time, date, streamed });
    offset += headerSize;
    if(streamed){
      // A data descriptor follows a streamed file because its checksum isn't
      // available until the mixer has delivered the final block.
      let written=0;
      for await(const chunk of entry.parts){
        if(!(chunk instanceof Uint8Array)||written+chunk.length>size)throw Error('Invalid stem data');
        crc=crc32(chunk,crc);written+=chunk.length;
        yield chunk;
      }
      if(written!==size)throw Error('Incomplete stem');
      const descriptor=new Uint8Array(16),d=new DataView(descriptor.buffer);
      [0x08074b50,crc,size,size].forEach((n,i)=>d.setUint32(i*4,n,true));
      yield descriptor;
    }else{
      for (let i = 0; i < size; i += DATA_CHUNK) {
        yield bytes.subarray(i, Math.min(i + DATA_CHUNK, size));
      }
    }
    offset += size;
    seen.add(name);
    central.push({ nameBytes, crc, size, offset: localOffset, streamed });
  }

  let centralSize = 0;
  for (const meta of central) {
    const recordSize = 46 + meta.nameBytes.length;
    if (offset > MAX32 - recordSize)
      throw new RangeError("archive exceeds the ZIP32 4GB offset limit");
    yield centralHeader({ ...meta, time, date });
    offset += recordSize;
    centralSize += recordSize;
  }
  if (centralSize > MAX32) throw new RangeError("archive exceeds the ZIP32 4GB central directory limit");
  const centralOffset = offset - centralSize;
  if (centralOffset > MAX32) throw new RangeError("archive exceeds the ZIP32 4GB offset limit");

  if(offset>MAX32-22)throw new RangeError("archive exceeds 4 GB");
  const eocd = new Uint8Array(22);
  const v = new DataView(eocd.buffer);
  v.setUint32(0, SIG_EOCD, true);
  v.setUint16(4, 0, true); // disk number
  v.setUint16(6, 0, true); // central directory start disk
  v.setUint16(8, central.length, true);
  v.setUint16(10, central.length, true);
  v.setUint32(12, centralSize, true);
  v.setUint32(16, centralOffset, true);
  v.setUint16(20, 0, true); // no comment
  yield eocd;
}

// --- Safe numbered stem names -----------------------------------------------

const MAX_STEM_TOTAL = 100;

// stemName(0, "Lead/1", "wav") -> "01 - Lead-1.wav".
// Numbering starts at 01 and widens past 99; the result always begins with
// "<nn> " ("<nn> - " when a track title survives). Path separators, Windows-
// reserved characters and control characters are cleaned, unicode is
// preserved, and the whole "NN - title.ext" name is bounded in length.
export function stemName(index, trackName, extension) {
  if (!Number.isInteger(index) || index < 0)
    throw new RangeError(`stem index must be a non-negative integer, got ${index}`);
  const num = String(index + 1).padStart(2, "0");

  let ext = typeof extension === "string" ? extension.replace(/^\.+/, "") : "";
  ext = ext.replace(/[^A-Za-z0-9]+/g, "").toLowerCase().slice(0, 10);
  const suffix = ext ? `.${ext}` : "";

  let base = typeof trackName === "string" ? trackName : String(trackName ?? "");
  base = base.replace(/[\x00-\x1f\x7f]+/g, " ");
  base = base.replace(/[\\/]+/g, "-");
  base = base.replace(/[<>:"|?*]/g, "");
  base = base.replace(/\s+/g, " ").trim();
  base = base.replace(/[. ]+$/, "");
  base = base.replace(/^\.+/, "");
  if (!base) base = "Stem";

  const prefix = `${num} - `;
  let budget = MAX_STEM_TOTAL - prefix.length - suffix.length;
  if (budget < 1) budget = 1;
  // Respect both the display budget and the filesystem byte limit.
  // Slicing UTF-16 first could leave half an emoji in the archive name.
  const encoder = new TextEncoder();
  if (base.length > budget || encoder.encode(base).length > 220) {
    const parts = typeof Intl.Segmenter === "function"
      ? new Intl.Segmenter(undefined, {granularity: "grapheme"}).segment(base)
      : base;
    let bytes = 0, end = 0;
    for (const part of parts) {
      const text = part.segment ?? part;
      bytes += encoder.encode(text).length;
      if (end + text.length > budget || bytes > 220) break;
      end += text.length;
    }
    base = base.slice(0, end).trimEnd().replace(/[. ]+$/, "") || "Stem";
  }
  return `${prefix}${base}${suffix}`;
}
