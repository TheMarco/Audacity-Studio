import test from "node:test";
import assert from "node:assert/strict";
import { zipStream, stemName } from "../ui/stem-zip.js";

const enc = new TextEncoder();
const dec = new TextDecoder();

async function collect(iterable) {
  const parts = [];
  for await (const chunk of iterable) {
    assert.ok(chunk instanceof Uint8Array, "chunks must be Uint8Array");
    parts.push(chunk);
  }
  const total = parts.reduce((n, p) => n + p.length, 0);
  const out = new Uint8Array(total);
  let o = 0;
  for (const p of parts) {
    out.set(p, o);
    o += p.length;
  }
  return out;
}

function view(u8, offset, length) {
  return new DataView(u8.buffer, u8.byteOffset + offset, length);
}

// Minimal ZIP32 parser for STORE archives produced by zipStream.
function parseZip(u8) {
  const locals = [];
  let p = 0;
  for (;;) {
    assert.ok(p + 4 <= u8.length, `truncated signature at offset ${p}`);
    const sig = view(u8, p, 4).getUint32(0, true);
    if (sig !== 0x04034b50) break; // central directory or EOCD
    const v = view(u8, p, 30);
    assert.equal(sig, 0x04034b50, `local header signature at offset ${p}`);
    const flags = v.getUint16(6, true);
    const method = v.getUint16(8, true);
    const crc = v.getUint32(14, true);
    const comp = v.getUint32(18, true);
    const uncomp = v.getUint32(22, true);
    const nameLen = v.getUint16(26, true);
    const extraLen = v.getUint16(28, true);
    const name = dec.decode(u8.subarray(p + 30, p + 30 + nameLen));
    const dataStart = p + 30 + nameLen + extraLen;
    locals.push({ offset: p, flags, method, crc, comp, uncomp, name, data: u8.slice(dataStart, dataStart + comp) });
    p = dataStart + comp;
  }
  // p now points at the central directory (or the EOCD when empty).
  // Peek the EOCD from the tail: this archive never writes a comment, so it
  // is exactly the last 22 bytes.
  const eocd = view(u8, u8.length - 22, 22);
  assert.equal(eocd.getUint32(0, true), 0x06054b50, "EOCD signature");
  const count = eocd.getUint16(8, true);
  const centralSize = eocd.getUint32(12, true);
  const centralOffset = eocd.getUint32(16, true);
  assert.equal(p, centralOffset, "central directory starts after local data");
  assert.equal(centralOffset + centralSize + 22, u8.length, "central directory spans to EOCD");
  const centrals = [];
  let q = centralOffset;
  for (let i = 0; i < count; i++) {
    const v = view(u8, q, 46);
    assert.equal(v.getUint32(0, true), 0x02014b50, `central signature #${i}`);
    const flags = v.getUint16(8, true);
    const method = v.getUint16(10, true);
    const crc = v.getUint32(16, true);
    const comp = v.getUint32(20, true);
    const uncomp = v.getUint32(24, true);
    const nameLen = v.getUint16(28, true);
    const extraLen = v.getUint16(30, true);
    const commentLen = v.getUint16(32, true);
    const localOffset = v.getUint32(42, true);
    const name = dec.decode(u8.subarray(q + 46, q + 46 + nameLen));
    centrals.push({ flags, method, crc, comp, uncomp, name, localOffset });
    q += 46 + nameLen + extraLen + commentLen;
  }
  assert.equal(q, centralOffset + centralSize, "central directory ends where EOCD begins");
  return { locals, centrals, count, centralSize, centralOffset };
}

test("empty archive is a valid EOCD-only zip", async () => {
  const buf = await collect(zipStream([]));
  assert.equal(buf.length, 22);
  const { locals, centrals, count } = parseZip(buf);
  assert.equal(locals.length, 0);
  assert.equal(centrals.length, 0);
  assert.equal(count, 0);
});

test("single STORE file round-trips with known CRC-32", async () => {
  const bytes = enc.encode("123456789"); // CRC-32 vector -> 0xCBF43926
  const buf = await collect(zipStream([{ name: "a.txt", bytes }]));
  const { locals, centrals } = parseZip(buf);
  assert.equal(locals.length, 1);
  assert.equal(centrals.length, 1);
  const local = locals[0];
  assert.equal(local.method, 0);
  assert.ok(local.flags & 0x0800, "UTF-8 flag set");
  assert.equal(local.crc, 0xcbf43926);
  assert.equal(local.comp, bytes.length);
  assert.equal(local.uncomp, bytes.length);
  assert.deepEqual(local.data, bytes);
  // Central directory mirrors the local header and the true offset.
  assert.equal(centrals[0].localOffset, local.offset);
  assert.equal(centrals[0].crc, local.crc);
  assert.equal(centrals[0].comp, bytes.length);
  assert.equal(centrals[0].name, "a.txt");
  assert.ok(centrals[0].flags & 0x0800, "UTF-8 flag set in central directory");
});

test("CRC-32 of 'hello' matches the published value", async () => {
  const bytes = enc.encode("hello"); // CRC-32 -> 0x3610A686
  const buf = await collect(zipStream((async function* () { yield { name: "h.bin", bytes }; })()));
  const { locals } = parseZip(buf);
  assert.equal(locals[0].crc, 0x3610a686);
  assert.deepEqual(locals[0].data, bytes);
});

test("multi-file unicode archive: offsets, sizes and data", async () => {
  const files = [
    { name: "01 - Bässe 日本語.wav", bytes: new Uint8Array([1, 2, 3, 4, 5]) },
    { name: "02 - Lead-1.wav", bytes: new Uint8Array(70000).map((_, i) => i & 0xff) },
    { name: "empty.bin", bytes: new Uint8Array(0) },
  ];
  const buf = await collect(zipStream(files));
  const { locals, centrals, centralOffset } = parseZip(buf);
  assert.equal(locals.length, 3);
  assert.equal(centrals.length, 3);
  // Offsets chain exactly: each local header starts where the previous ends.
  let expect = 0;
  for (let i = 0; i < locals.length; i++) {
    assert.equal(locals[i].offset, expect);
    assert.equal(centrals[i].localOffset, expect);
    assert.equal(locals[i].name, files[i].name);
    assert.equal(centrals[i].name, files[i].name);
    assert.deepEqual(locals[i].data, files[i].bytes);
    expect += 30 + enc.encode(files[i].name).length + files[i].bytes.length;
  }
  assert.equal(centralOffset, expect);
  // Unicode name survives UTF-8 round trip.
  assert.equal(locals[0].name, "01 - Bässe 日本語.wav");
});

test("duplicate names are rejected", async () => {
  const bytes = new Uint8Array([9]);
  await assert.rejects(
    collect(zipStream([{ name: "a.wav", bytes }, { name: "a.wav", bytes }])),
    /duplicate/i,
  );
});

test("invalid names are rejected", async () => {
  const bad = [
    "",
    "/abs.wav",
    "C:/win.wav",
    "back\\slash.wav",
    "../escape.wav",
    "a/../../b.wav",
    "dir/",
    "a/./b.wav",
    "nul\x00.wav",
    "ctrl\x1f.wav",
    "star*.wav",
    "quest?.wav",
    "pipe|.wav",
    "trail. ",
    "trail.",
    ".",
    "..",
    "a//b.wav",
  ];
  for (const name of bad) {
    await assert.rejects(
      collect(zipStream([{ name, bytes: new Uint8Array([1]) }])),
      /invalid|empty|absolute|director|traversal|reserved|control/i,
      `name should be rejected: ${JSON.stringify(name)}`,
    );
  }
});

test("non-Uint8Array bytes and non-iterables are rejected", async () => {
  await assert.rejects(collect(zipStream([{ name: "a.wav", bytes: [1, 2] }])), /Uint8Array/);
  await assert.rejects(collect(zipStream([{ name: "a.wav" }])), /Uint8Array/);
  await assert.rejects(collect(zipStream([{ name: 42, bytes: new Uint8Array(1) }])), /string/);
  await assert.rejects(collect(zipStream(null)), /iterable/);
  await assert.rejects(collect(zipStream("nope")), /iterable/);
});

test("entry over 4GB is rejected without allocating", async () => {
  // Proxy reports a huge length while holding no data; the size guard must
  // fire before any data is touched.
  const huge = new Proxy(new Uint8Array(1), {
    get(t, p, r) {
      if (p === "length") return 0x100000000;
      const v = Reflect.get(t, p, r);
      return typeof v === "function" ? v.bind(t) : v;
    },
  });
  assert.ok(huge instanceof Uint8Array);
  await assert.rejects(collect(zipStream([{ name: "big.wav", bytes: huge }])), /4GB|exceed/i);
});

test("more than 65535 entries are rejected", async () => {
  function* many() {
    for (let i = 0; i <= 65535; i++) yield { name: `f${i}.bin`, bytes: new Uint8Array(0) };
  }
  await assert.rejects(collect(zipStream(many())), /65535/);
});

test("sync iterables are accepted", async () => {
  const buf = await collect(zipStream([{ name: "s.wav", bytes: new Uint8Array([7]) }][Symbol.iterator]()));
  const { locals } = parseZip(buf);
  assert.equal(locals.length, 1);
  assert.deepEqual(locals[0].data, new Uint8Array([7]));
});

test("DOS time fields hold a plausible date", async () => {
  const buf = await collect(zipStream([{ name: "t.wav", bytes: new Uint8Array([1]) }]));
  const v = view(buf, 0, 30);
  const time = v.getUint16(10, true);
  const date = v.getUint16(12, true);
  const year = ((date >> 9) & 0x7f) + 1980;
  const month = (date >> 5) & 0x0f;
  const day = date & 0x1f;
  assert.ok(year >= 1980 && year <= 2107, `year ${year}`);
  assert.ok(month >= 1 && month <= 12, `month ${month}`);
  assert.ok(day >= 1 && day <= 31, `day ${day}`);
  assert.ok((time >> 11) <= 23, `hour in ${time}`);
  assert.ok(((time >> 5) & 63) <= 59, `minute in ${time}`);
  assert.ok((time & 31) <= 29, `two-second interval in ${time}`);
});

// --- stemName ---------------------------------------------------------------

test("stemName numbers and cleans separators", () => {
  assert.equal(stemName(0, "Lead/1", "wav"), "01 - Lead-1.wav");
  assert.equal(stemName(9, "Vox", "wav"), "10 - Vox.wav");
  assert.equal(stemName(99, "Outro", ".WAV"), "100 - Outro.wav");
});

test("stemName strips controls, reserved chars and path parts", () => {
  const name = stemName(2, 'a\\b:C*D?E"F<G>H|I\x01J', "wav");
  assert.ok(name.startsWith("03 - "), name);
  assert.ok(!/[\\/<>:"|?*\x01]/.test(name), name);
  assert.ok(!name.includes(".."), name);
  // Empty/blank titles fall back to a Stem name.
  assert.equal(stemName(0, "   ", "wav"), "01 - Stem.wav");
  assert.equal(stemName(0, "...", "wav"), "01 - Stem.wav");
});

test("stemName preserves unicode and bounds total length", () => {
  const name = stemName(0, "Bässe 日本語 🎛️ " + "x".repeat(500), "wav");
  assert.ok(name.startsWith("01 - "), name);
  assert.ok(name.includes("Bässe 日本語"), name);
  assert.ok(name.length <= 100, `length ${name.length}`);
  assert.ok(name.endsWith(".wav"), name);
  // No trailing spaces or dots before the extension.
  assert.ok(!/ [.]\.wav$/.test(name) || /[^. ]\.wav$/.test(name), name);
});

test("stemName keeps complete characters at both filename limits", () => {
  const prefix = "x".repeat(90);
  assert.equal(stemName(0, prefix + "🎛️ Studio", "wav"), "01 - " + prefix + ".wav");
  const name = stemName(0, "歌".repeat(72) + "🎧🎧", "flac");
  assert.equal(name, "01 - " + "歌".repeat(72) + "🎧.flac");
  assert.equal(new TextDecoder().decode(new TextEncoder().encode(name)), name);
});

test("stemName validates index and cleans extensions", () => {
  assert.throws(() => stemName(-1, "A", "wav"), /index/);
  assert.throws(() => stemName(1.5, "A", "wav"), /index/);
  assert.equal(stemName(0, "Kick", ""), "01 - Kick");
  assert.equal(stemName(0, "Kick", ".mp3"), "01 - Kick.mp3");
});

test('streamed WAV entry closes with CRC and length, followed by a correctly offset central directory',async()=>{
  const parts=[enc.encode('1234'),enc.encode('56789')];
  const bytes=await collect(zipStream([{name:'Guitar.wav',parts,size:9}]));
  const d=view(bytes,0,bytes.length);
  const end=30+10+9;
  assert.equal(d.getUint16(6,true),0x808);
  assert.equal(d.getUint32(end,true),0x08074b50);
  assert.equal(d.getUint32(end+4,true),0xcbf43926);
  assert.equal(d.getUint32(end+8,true),9);
  assert.equal(d.getUint32(end+16,true),0x02014b50);
  assert.equal(d.getUint32(end+16+16,true),0xcbf43926);
  assert.equal(d.getUint32(bytes.length-6,true),end+16);
  await assert.rejects(collect(zipStream([{name:'x.wav',size:10,parts}])),/Incomplete stem/);
  await assert.rejects(collect(zipStream([{name:'x.wav',size:8,parts}])),/Invalid stem/);
});
