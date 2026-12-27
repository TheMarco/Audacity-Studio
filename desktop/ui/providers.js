import {groupFor} from './library.js';
import {guide,creativeLabels} from './guided.js';
import {songActions} from './suno.js';
// providers.js — dependency-free remote MCP provider browser for Audacity Studio.
//
// ES module with no side effects on import (no global DOM access). All DOM
// work happens inside openProviders(). Pure helpers (rankTools, validateArgs,
// extractAudio) are exported for unit tests and reused by the dialog.
//
// Host contracts (no credentials or network in this file):
//   servers: [{ id, name }]
//   list(id) -> [{ name, title?, description?, inputSchema? }]
//   call(id, toolName, args) -> { content?: [...], structuredContent?: any }
//   preview(url|null, ended) -> plays one clip and reports natural completion. Null stops.
//   importAudio([{ name, url }, ...]) -> imports aligned stems via host.

const AUDIO_EXT = /\.(mp3|wav|ogg|oga|m4a|flac|aac|opus|aif|aiff|wma)(\?|#|$)/i;
const URL_RE = /https:\/\/[^\s"'<>]+\/?[^\s"'<>]*/g;
const ID_KEYS = ["songId", "song_id", "taskId", "task_id", "audioId", "audio_id", "generationId", "id"];
const URL_KEYS = new Set(["url", "audio_url", "audioUrl", "audioURL", "download_url", "downloadUrl", "stream_url", "streamUrl", "file_url", "fileUrl", "href", "src"]);
const NAME_KEYS = new Set(["title", "name", "label", "filename", "file_name", "song", "text"]);

function textOf(tool) {
  return `${tool?.name || ""} ${tool?.title || ""} ${tool?.description || ""}`.toLowerCase();
}

function isAccountTool(tool) {
  const t = (tool.name+" "+(tool.title||"")).toLowerCase();
  return /(account|billing|balance|credit|quota|subscription|plan|api[-_ ]?key|profile|user[-_ ]?info|token)/.test(t);
}

function isSuno(tool) {
  return textOf(tool).includes("suno");
}

function isSpeech(tool) {
  const t = textOf(tool);
  return t.includes("elevenlabs") || t.includes("eleven_labs") || t.includes("eleven labs") ||
    (/(speech|tts|text[-_ ]?to[-_ ]?speech|speak|voice|narrat)/.test(t) && /(generat|creat|synth|convert|produce)/.test(t));
}

function isSongCreate(tool) {
  const t = textOf(tool);
  const songish = t.includes("suno") || t.includes("song") || t.includes("music") || t.includes("compose");
  const createish = /(creat|generat|compos|produce|make|extend)/.test(t);
  return songish && createish;
}

export function rankTools(tools) {
  const list = Array.isArray(tools) ? [...tools] : [];
  const score = (tool) => {
    if(groupFor(tool))return 120;
    if (tool.name === "audio-create" || tool.name === "creative_generate_speech") return -100;
    if (tool.name === "creative_generate_in_flow") return -90;
    if (["model_run","run_model","workflow_run"].includes(tool.name))return -80;
    if (/^account[-_]/.test(tool.name)) return 200;
    if (isSongCreate(tool) && isSuno(tool)) return 0;
    if (isSongCreate(tool)) return 10;
    if (isSpeech(tool)) return 20;
    if (isSuno(tool)) return 30;
    if (/(music|song|stem|vocal|sing|master|mix)/.test(textOf(tool))) return 40;
    if (isAccountTool(tool)) return 200;
    return 100;
  };
  return list.sort((a, b) => {
    const d = score(a) - score(b);
    if (d) return d;
    return String(a?.title || a?.name || "").localeCompare(String(b?.title || b?.name || ""));
  });
}

export function categoryFor(tool) {
  if(groupFor(tool))return groupFor(tool);
  if (tool.name==="audio-create") return "Song creation";
  if (isAccountTool(tool)) return "Account & billing";
  if ((isSuno(tool) && isSongCreate(tool)) || (isSongCreate(tool) && !isSpeech(tool))) return "Song creation";
  if (isSpeech(tool)) return "Speech & voice";
  if (/(music|song|stem|vocal|sing|master|mix|audio|sound)/.test(textOf(tool))) return "Music & audio";
  return "Other tools";
}

export function groupTools(tools) {
  const order = ["Song creation", "Speech & voice", "Music & audio", "Prompts", "Resources", "Resource templates", "Other tools", "Account & billing"];
  const groups = new Map(order.map((t) => [t, []]));
  for (const tool of rankTools(tools)) {
    const c = categoryFor(tool);
    if (!groups.has(c)) groups.set(c, []);
    groups.get(c).push(tool);
  }
  return order.filter((k) => groups.get(k)?.length).map((title) => ({ title, tools: groups.get(title) }));
}

function schemaOf(tool) {
  const s = tool?.inputSchema;
  if (s && typeof s === "object" && !Array.isArray(s)) return s;
  return { type: "object", properties: {}, required: [] };
}

function checkType(spec, value) {
  const type = spec?.type;
  if (!type || type === "any") return true;
  if (type === "integer") return Number.isSafeInteger(value);
  if (type === "number") return typeof value === "number";
  if (type === "string") return typeof value === "string";
  if (type === "boolean") return typeof value === "boolean";
  if (type === "array") return Array.isArray(value);
  if (type === "object") return !!value && typeof value === "object" && !Array.isArray(value);
  if (type === "null") return value === null;
  return true;
}

// Validate args against a JSON-schema-ish inputSchema. Throws Error("Invalid <key>...").
// Returns a shallow-normalized copy. Never coerces across types.
export function validateArgs(tool, args) {
  const schema = schemaOf(tool);
  const props = schema.properties && typeof schema.properties === "object" ? schema.properties : {};
  const required = Array.isArray(schema.required) ? schema.required : [];
  if (!args || typeof args !== "object" || Array.isArray(args)) throw new Error("Expected an argument object");
  for (const key of required) {
    if (!Object.hasOwn(args, key) || args[key] === undefined) throw new Error(`Missing ${key}`);
  }
  for (const [key, value] of Object.entries(args)) {
    const spec = props[key];
    if (!spec || typeof spec !== "object") {
      if (schema.additionalProperties === false) throw new Error(`Invalid ${key}`);
      continue;
    }
    if (value === undefined || value === null) {
      if (required.includes(key)) throw new Error(`Missing ${key}`);
      continue;
    }
    if (!checkType(spec, value)) throw new Error(`Invalid ${key}: expected ${spec.type}`);
    if (typeof value === "number") {
      if (!Number.isFinite(value)) throw new Error(`Invalid ${key}`);
      if (spec.minimum !== undefined && value < spec.minimum) throw new Error(`Invalid ${key}: below minimum`);
      if (spec.maximum !== undefined && value > spec.maximum) throw new Error(`Invalid ${key}: above maximum`);
      if (spec.exclusiveMinimum !== undefined && value <= spec.exclusiveMinimum) throw new Error(`Invalid ${key}: below minimum`);
      if (spec.exclusiveMaximum !== undefined && value >= spec.exclusiveMaximum) throw new Error(`Invalid ${key}: above maximum`);
    }
    if (typeof value === "string") {
      if (spec.minLength !== undefined && value.length < spec.minLength) throw new Error(`Invalid ${key}: too short`);
      if (spec.maxLength !== undefined && value.length > spec.maxLength) throw new Error(`Invalid ${key}: too long`);
      if (spec.pattern !== undefined) {
        let re;
        try { re = new RegExp(spec.pattern); } catch { throw new Error(`Invalid ${key}`); }
        if (!re.test(value)) throw new Error(`Invalid ${key}: bad format`);
      }
    }
    if (Array.isArray(value)) {
      if (spec.minItems !== undefined && value.length < spec.minItems) throw new Error(`Invalid ${key}: too few items`);
      if (spec.maxItems !== undefined && value.length > spec.maxItems) throw new Error(`Invalid ${key}: too many items`);
    }
    if (Array.isArray(spec.enum) && spec.enum.length && !spec.enum.includes(value)) throw new Error(`Invalid ${key}`);
    if (Array.isArray(spec.const) || spec.const !== undefined) {
      // `const` is a single fixed value in JSON Schema; tolerate its absence.
      if (spec.const !== undefined && value !== spec.const) throw new Error(`Invalid ${key}`);
    }
  }
  return { ...args };
}

function isHttps(url) {
  return typeof url === "string" && url.startsWith("https://") && url.length < 4096;
}

function audioLike(url) {
  return isHttps(url) && (AUDIO_EXT.test(url) || /audio|stream|\/stems?\//i.test(url));
}

function baseName(url) {
  try {
    const tail = new URL(url).pathname.split("/").filter(Boolean).pop() || "";
    return decodeURIComponent(tail).split("?")[0].split("#")[0] || url;
  } catch { return url; }
}

function nameFrom(obj, fallback) {
  if (obj && typeof obj === "object") {
    for (const key of ["title", "name", "label", "filename", "file_name"]) {
      const v = obj[key];
      if (typeof v === "string" && v.trim()) return v.trim().slice(0, 120);
    }
  }
  return fallback;
}

// Collect {name,url} audio links from an MCP tools/call result, including
// nested Suno-style stems. Pure: no DOM, no network.
export function extractAudio(result, serverId) {
  const out = [];
  const seen = new Set();
  const push = (url, name, viaKey) => {
    if (!isHttps(url) || seen.has(url)) return;
    if (viaKey || audioLike(url)) {
      seen.add(url);
      out.push({ name: (typeof name === "string" && name.trim() ? name.trim().slice(0, 120) : baseName(url)), url });
    }
  };
  const fromText = (text, name) => {
    if (typeof text !== "string") return;
    for (const m of text.match(URL_RE) || []) {
      const url = m.replace(/[),.;!\]]+$/, "");
      push(url, name || baseName(url), false);
    }
  };
  const walk = (node, hintName) => {
    if (typeof node === "string") { fromText(node, hintName); return; }
    if (!node || typeof node !== "object") return;
    if (Array.isArray(node)) { node.forEach((v, i) => walk(v, hintName || `Audio ${i + 1}`)); return; }
    const label = nameFrom(node, hintName);
    for (const [key, value] of Object.entries(node)) {
      if (typeof value === "string" && URL_KEYS.has(key)) {
        push(value.trim(), label || baseName(value), /audio|download|stream/i.test(key) || /^audio\//.test(node.mimeType || ""));
      } else if (typeof value === "string" && key.toLowerCase().includes("url") && isHttps(value.trim())) {
        push(value.trim(), label || baseName(value), AUDIO_EXT.test(value) || /audio/i.test(key));
      }
    }
    // Stems arrays get stable per-stem names when siblings carry no label.
    if (Array.isArray(node.stems)) {
      node.stems.forEach((stem, i) => {
        if (typeof stem === "string") push(stem.trim(), `Stem ${i + 1}`, true);
        else walk(stem, nameFrom(stem, `Stem ${i + 1}`));
      });
    }
    for (const value of Object.values(node)) {
      if (value && typeof value === "object") walk(value, label);
      else if (typeof value === "string" && value.includes("https://")) fromText(value, label);
    }
  };
  if (!result || typeof result !== "object") return out;
  for (const item of result.content || []) {
    if (!item || typeof item !== "object") continue;
    // A tool can return audio directly, embed it as a resource, or link an
    // extensionless file. Prefer supplied bytes over fetching a second copy.
    const resource = item.resource ?? item;
    const mime = String(resource.mimeType ?? resource.mime_type ?? "").split(";")[0].trim().toLowerCase();
    const audio = /^audio\/[a-z0-9.+-]+$/.test(mime);
    const data = resource.blob ?? resource.data;
    const name = nameFrom(resource, nameFrom(item));
    if (audio && typeof data === "string" && data) {
      const url = "data:"+mime+";base64,"+data;
      // ElevenLabs returns aliases for a take. Elsewhere, independent
      // (especially silent) stems can legitimately have identical samples.
      if (serverId === "elevenlabs") {
        if (seen.has(url)) continue;
        seen.add(url);
      }
      out.push({name: name || "Audio " + (out.length+1), url});
      continue;
    }
    if (typeof resource.uri === "string" && (audio || !mime))
      push(resource.uri.trim(), name, audio);
    if (typeof item.text === "string") {
      try { walk(JSON.parse(item.text),undefined); } catch { fromText(item.text,undefined); }
    }
    if (typeof item.url === "string") push(item.url.trim(), nameFrom(item, undefined), /audio/i.test(item.mimeType || item.mime_type || "") || item.type === "audio");
    if (item.resource && typeof item.resource === "object") walk(item.resource, nameFrom(item.resource, undefined));
    walk(item.data ?? item.structuredContent ?? null, undefined);
  }
  walk(result.structuredContent ?? null, undefined);
  // Fallback: some servers put the payload at top level (e.g. {audio_url}).
  const rest = { ...result };
  delete rest.content;
  delete rest.structuredContent;
  walk(rest, undefined);
  return out;
}

// Collect short human-readable texts from a result for manual handoff.
// Pure: no DOM, no network. Never interprets HTML; callers must use textContent.
export function extractTexts(result, limit = 10) {
  const out = [];
  const seen = new Set();
  const push = (s) => {
    if (typeof s !== "string") return;
    const t = s.trim();
    if (t.length < 2 || t.length > 2000 || seen.has(t)) return;
    if (t.startsWith("data:") || /^https?:\/\/\S+$/i.test(t)) return;
    seen.add(t);
    if (out.length < limit) out.push(t);
  };
  const walk = (node) => {
    if (typeof node === "string") {
      // Keep prose, not bare links; embedded links stay reachable via extractAudio.
      if (node.includes("https://") && node.trim().length > 300) push(node);
      else if (!node.includes("https://")) push(node);
      else {
        for (const part of node.split(/\n+/)) {
          const p = part.replace(URL_RE, "").trim();
          if (p) push(p);
        }
      }
      return;
    }
    if (!node || typeof node !== "object") return;
    if (Array.isArray(node)) { node.forEach(walk); return; }
    for (const value of Object.values(node)) {
      if (typeof value === "string") walk(value);
      else if (value && typeof value === "object") walk(value);
    }
  };
  if (!result || typeof result !== "object") return out;
  for (const item of result.content || []) {
    if (!item || typeof item !== "object" || typeof item.text !== "string") continue;
    try { walk(JSON.parse(item.text)); } catch { walk(item.text); }
  }
  walk(result.structuredContent ?? null);
  const rest = { ...result };
  delete rest.content;
  delete rest.structuredContent;
  walk(rest);
  return out;
}

const HANDOFF_TEXT_HINT = /prompt|lyric|text|description|script|story|input|message|content|query|caption|title/i;
const HANDOFF_URL_HINT = /url|href|src|link|uri|^audio$|^files?$/i;

function isFreeString(spec) {
  if (!spec || typeof spec !== "object") return true;
  if (spec.enum !== undefined || spec.const !== undefined) return false;
  if (!spec.type) return true;
  return spec.type === "string";
}

// Compatible free-text / URL fields of one tool schema. Pure.
export function handoffFields(tool) {
  const props = schemaOf(tool).properties || {};
  const textFields = [];
  const urlFields = [];
  for (const [key, spec] of Object.entries(props)) {
    if (spec && typeof spec === "object" && (spec.type === "array" || spec.type === "object") && !(spec.items && spec.items.type === "string")) continue;
    const isArrayOfStrings = spec && typeof spec === "object" && spec.type === "array" && spec.items && (spec.items.type === "string" || !spec.items.type);
    if (/(^|_)(id|key|token|status|type|version|model|format)s?$/i.test(key)) continue;
    if (isArrayOfStrings) {
      if (HANDOFF_URL_HINT.test(key) || /audio.*url/i.test(spec?.description || "")) urlFields.push(key);
      continue;
    }
    if (!isFreeString(spec)) continue;
    if (HANDOFF_URL_HINT.test(key) || /audio.*url/i.test(spec?.description || "")) urlFields.push(key);
    else if (HANDOFF_TEXT_HINT.test(key) || /transcript|sentence|paragraph|words|narration/i.test(key)) textFields.push(key);
  }
  return { textFields, urlFields };
}

// Suggest a local-only prefill for one target tool. Pure; never calls.
export function inferHandoffArgs(tool, { texts = [], audios = [] } = {}) {
  const { textFields, urlFields } = handoffFields(tool);
  const args = {};
  const text = (Array.isArray(texts) ? texts : []).find((t) => typeof t === "string" && t.trim());
  const audio = (Array.isArray(audios) ? audios : []).map((a) => (typeof a === "string" ? a : a?.url)).find(isHttps);
  if (text && textFields.length) {
    const key = textFields.find((k) => HANDOFF_TEXT_HINT.test(k)) || textFields[0];
    args[key] = text.slice(0, 2000);
  }
  if (audio && urlFields.length) {
    const key = urlFields.find((k) => /audio|download|stream|file/i.test(k)) || urlFields[0];
    args[key] = schemaOf(tool).properties[key].type==="array" ? [audio] : audio;
  }
  return args;
}

// Compatible tools on other servers for a manual handoff. Pure; never calls.
export function suggestHandoffTargets(serversTools, currentServerId, result) {
  const texts = extractTexts(result);
  const audios = extractAudio(result).filter((a) => isHttps(a.url));
  if (!texts.length && !audios.length) return [];
  const out = [];
  for (const entry of Array.isArray(serversTools) ? serversTools : []) {
    if (!entry || entry.id === currentServerId) continue;
    for (const tool of Array.isArray(entry.tools) ? entry.tools : []) {
      const { textFields, urlFields } = handoffFields(tool);
      if ((textFields.length && texts.length) || (urlFields.length && audios.length)) {
        out.push({ serverId: entry.id, tool, textFields, urlFields });
      }
    }

  }
  return out;
}

// Find stable ids (song/task/audio ids) plus follow-up tools that accept them.
export function suggestNext(tools, result) {
  const ids = new Map();
  const collect = (node) => {
    if (!node || typeof node !== "object") return;
    if (Array.isArray(node)) { node.forEach(collect); return; }
    for (const [key, value] of Object.entries(node)) {
      if (typeof value === "string" && value.trim() && ID_KEYS.includes(key)) {
        if (/^[A-Za-z0-9\-_]{4,128}$/.test(value.trim()) && !ids.has(key)) ids.set(key, value.trim());
      } else if (value && typeof value === "object") collect(value);
    }
  };
  collect(result?.structuredContent ?? null);
  collect(result?.content ?? null);
  if (!ids.size) return null;
  const followups = (Array.isArray(tools) ? tools : []).filter((t) => {
    const props = schemaOf(t).properties || {};
    const keys = Object.keys(props);
    const wantsId = keys.some((k) => ID_KEYS.includes(k) || /song|task|audio|generation|music/i.test(k));
    return wantsId && /(extend|remix|separat|stem|vocal|download|fetch|get|status|lyric|cover|remaster)/i.test(textOf(t));
  }).slice(0, 3);
  if (!followups.length) return null;
  const [idKey, idValue] = [...ids.entries()][0];
  return { idKey, idValue, tools: followups };
}

function el(tag, cls, text) {
  const n = document.createElement(tag);
  if (cls) n.className = cls;
  if (text !== undefined) n.textContent = text;
  return n;
}

function humanValue(value, depth = 0) {
  if (value === null || value === undefined) return "—";
  if (typeof value === "string") return value;
  if (typeof value !== "object" || depth > 2) return String(value);
  if (Array.isArray(value)) {
    if (!value.length) return "—";
    if (value.every((v) => typeof v !== "object")) return value.map(String).join(", ");
  }
  return JSON.stringify(value);
}

function describeSchema(spec) {
  if (!spec || typeof spec !== "object") return "";
  const bits = [];
  if (Array.isArray(spec.enum)) bits.push(spec.enum.map(String).join(" | "));
  else if (spec.type) bits.push(spec.type);
  if (typeof spec.minimum === "number" || typeof spec.maximum === "number") {
    bits.push(`${spec.minimum ?? "…"}–${spec.maximum ?? "…"}`);
  }
  if (spec.description) bits.push(spec.description);
  return bits.join(" · ");
}

// Build one guided control for a schema property. Writes parsed values into get/set.
// label is the display name ("prompt *"); key is the real schema property.
function fieldControl(label, key, spec, get, set) {
  const wrap = el("label", "pv-field");
  const head = el("span", "pv-field-head");
  head.append(el("b", "", label));
  const hint = el("i", "", describeSchema(spec));
  const inputArea = el("span", "pv-input");
  let input;
  const current = () => get(key);
  const commit = (value, bad) => {
    input?.classList.toggle("pv-bad", !!bad);
    input?.setAttribute("aria-invalid", bad ? "true" : "false");
    set(key, value);
  };
  if (spec?.enum && Array.isArray(spec.enum)) {
    input = document.createElement("select");
    const empty = document.createElement("option");
    empty.value = "";
    empty.textContent = spec?.default !== undefined ? `Default (${String(spec.default)})` : "Choose…";
    input.append(empty);
    for (const opt of spec.enum) {
      const o = document.createElement("option");
      o.value = typeof opt === "string" ? opt : JSON.stringify(opt);
      o.textContent = String(opt);
      o.dataset.json = JSON.stringify(opt);
      input.append(o);
    }
    const v = current();
    const idx = spec.enum.findIndex((o) => o === v);
    input.selectedIndex = idx >= 0 ? idx + 1 : 0;
    input.onchange = () => {
      if (!input.value) { commit(undefined); return; }
      try { commit(JSON.parse(input.options[input.selectedIndex].dataset.json)); }
      catch { commit(input.value); }
    };
  } else if (spec?.type === "boolean") {
    input = document.createElement("input");
    input.type = "checkbox";
    input.checked = current() === true;
    input.onchange = () => commit(input.checked);
  } else if (spec?.type === "integer" || spec?.type === "number") {
    input = document.createElement("input");
    input.type = "number";
    if (typeof spec.minimum === "number") input.min = String(spec.minimum);
    if (typeof spec.maximum === "number") input.max = String(spec.maximum);
    if (spec.type === "integer") input.step = "1";
    if (current() !== undefined) input.value = String(current());
    else if (spec.default !== undefined) input.placeholder = `Default ${spec.default}`;
    input.oninput = () => {
      if (input.value === "") { commit(undefined); return; }
      const n = Number(input.value);
      commit(spec.type === "integer" ? Math.trunc(n) : n, !Number.isFinite(n));
    };
  } else if (spec?.type === "array" || spec?.type === "object") {
    input = document.createElement("textarea");
    input.rows = 2;
    input.placeholder = spec.type === "array" ? 'JSON array, or comma-separated values' : '{"key":"value"}';
    if (current() !== undefined) input.value = JSON.stringify(current());
    input.oninput = () => {
      const raw = input.value.trim();
      if (!raw) { commit(undefined); return; }
      try { commit(JSON.parse(raw)); return; } catch { /* fall through */ }
      if (spec.type === "array") commit(raw.split(",").map((s) => s.trim()).filter(Boolean));
      else commit(raw, true);
    };
  } else {
    const long = /prompt|lyric|text|description|story|script/i.test(key) || (spec?.maxLength ?? 0) > 120;
    input = document.createElement(long ? "textarea" : "input");
    if (long) input.rows = 3;
    else input.type = "text";
    if (current() !== undefined) input.value = String(current());
    else if (spec?.default !== undefined) input.placeholder = String(spec.default);
    if (spec?.maxLength) input.maxLength = spec.maxLength;
    input.oninput = () => commit(input.value === "" ? undefined : input.value);
  }
  inputArea.append(input);
  wrap.append(head, hint.textContent ? hint : document.createComment(""), inputArea);
  if (spec?.description) wrap.title = spec.description;
  return wrap;
}

// Main entry: polished dark modal. Resolves when closed. No network here;
// all I/O flows through the injected host callbacks.
export async function openProviders({ servers = [], list, call, preview, importAudio, approve } = {}) {
  if (typeof document === "undefined" || typeof document.createElement !== "function") {
    throw new Error("openProviders needs a DOM document");
  }
  if (typeof list !== "function" || typeof call !== "function") {
    throw new Error("openProviders needs list() and call() callbacks");
  }
  const canPreview = typeof preview === "function";
  const canImport = typeof importAudio === "function";

  const dialog = document.createElement("dialog");
  dialog.className = "pv-dialog";
  const head = el("div", "pv-head");
  const titleWrap = el("div", "pv-title");
  titleWrap.append(el("h2", "", "AI Studio"), el("p", "pv-sub", "Generate music and voice through connected MCP services. Running a tool may spend credits."));
  const closeBtn = el("button", "pv-x", "✕");
  closeBtn.type = "button";
  closeBtn.setAttribute("aria-label", "Close");
  head.append(titleWrap, closeBtn);

  const toolbar = el("div", "pv-toolbar");
  const serverTabs = el("div", "pv-tabs");
  serverTabs.setAttribute("role", "tablist");
  const search = document.createElement("input");
  search.type = "search";
  search.className = "pv-search";
  search.placeholder = "Search tools… (e.g. Suno song, ElevenLabs speech)";
  search.setAttribute("aria-label", "Search tools");
  const recent = el("select","pv-recent");
  recent.setAttribute("aria-label","Recent results");
  toolbar.append(serverTabs, search, recent);

  const body = el("div", "pv-body");
  const aside = el("div", "pv-tools");
  const detail = el("div", "pv-detail");
  body.append(aside, detail);
  const status = el("div", "pv-status");
  status.setAttribute("role", "status");
  status.setAttribute("aria-live", "polite");
  dialog.append(head, toolbar, body, status);
  document.body.append(dialog);

  const state = {
    serverId: servers[0]?.id ?? null,
    toolsByServer: new Map(),
    loading: false,
    toolName: null,
    args: {},
    running: false,
    lastResult: null,
    lastAudio: [],
    query: "",
    advancedOpen: false,
  };

  const say = (msg, kind) => {
    status.textContent = msg || "";
    status.classList.toggle("pv-error", kind === "error");
    status.classList.toggle("pv-busy", kind === "busy");
  };

  // One player for all result types, including Suno song cards. A late
  // download or ended event belongs only to the request that started it.
  let activePreview;
  const stopPreview = () => {
    if (!activePreview) return;
    activePreview.finish();
    try { preview(null)?.catch?.(() => {}); } catch { /* host preview stop is best-effort */ }
  };
  const togglePreview = async (url, update) => {
    const same = activePreview?.url === url;
    stopPreview();
    if (same) return;
    const entry = {url, finish() {
      if (activePreview !== entry) return;
      activePreview = null;
      update("idle");
    }};
    activePreview = entry;
    update("loading");
    try {
      await preview(url, entry.finish);
      if (activePreview === entry) update("playing");
    } catch (error) {
      if (activePreview !== entry) return;
      entry.finish();
      throw error;
    }
  };
  const importFiles = files => {
    stopPreview();
    return importAudio(files);
  };

  function history(){
    return servers.find(s=>s.id===state.serverId)?.recent;
  }
  function showRecent(){
    const list=history()||[];
    recent.replaceChildren(new Option("Recent results ("+list.length+")",""));
    recent.hidden=!list.length;
    list.forEach(({label},i)=>recent.add(new Option(label,String(i))));
  }
  recent.onchange=async()=>{
    const entry=history()?.[Number(recent.value)];
    if(!entry||!recent.value||state.running)return;
    recent.value="";
    state.query=search.value="";
    state.toolName=entry.name;
    state.lastResult=entry.result;
    state.lastAudio=extractAudio(entry.result,state.serverId);
    state.args={};
    await renderTools();
    renderDetail();
    detail.querySelector(".pv-out")?.scrollIntoView({block:"nearest"});
  };
  function renderTabs() {
    showRecent();
    serverTabs.textContent = "";
    if (!servers.length) {
      serverTabs.append(el("span", "pv-empty", "No servers configured by the host."));
      return;
    }
    for (const s of servers) {
      const b = el("button", "pv-tab" + (s.id === state.serverId ? " pv-active" : ""), s.name || s.id);
      b.type = "button";
      b.setAttribute("role", "tab");
      b.setAttribute("aria-selected", s.id === state.serverId ? "true" : "false");
      b.onclick = () => {
        if (state.running || state.serverId === s.id) return;
        state.serverId = s.id;
        state.query = search.value = "";
        state.lastResult = null; state.lastAudio = [];
        state.toolName = null;
        state.args = {};
        stopPreview();
        renderTabs();
        renderTools().then(renderDetail);
      };
      serverTabs.append(b);
    }
  }

  async function ensureTools(serverId) {
    if (state.toolsByServer.has(serverId)) return state.toolsByServer.get(serverId);
    state.loading = true;
    say("Loading tools…", "busy");
    try {
      const tools = await list(serverId);
      const arr = rankTools(tools);
      state.toolsByServer.set(serverId, arr);
      say("");
      return arr;
    } catch (err) {
      say(`Could not load tools: ${err?.message || err}`, "error");
      return [];
    } finally {
      state.loading = false;
    }
  }

  function matches(tool, q) {
    if (!q) return true;
    const hay = textOf(tool);
    return q.toLowerCase().split(/\s+/).every((w) => hay.includes(w));
  }

  async function renderTools() {
    aside.textContent = "";
    if (!state.serverId) { aside.append(el("p", "pv-empty", "No server selected.")); return; }
    const tools = await ensureTools(state.serverId);
    const warnings=servers.find(s=>s.id===state.serverId)?.warnings;
    if(warnings?.length){
      const note=el('details','pv-adv');
      note.append(el('summary','','Some library items are unavailable'),el('p','pv-desc',warnings.join(' · ')));
      aside.append(note);
    }
    const found = tools.filter((t) => matches(t, state.query));
    if (!found.length) {
      aside.append(el("p", "pv-empty", state.loading ? "Loading…" : state.query ? `No tools match “${state.query}”.` : "This server exposed no tools."));
      return;
    }
    if (!state.toolName) {
      state.toolName = found[0].name;
      state.args = {};
      state.lastResult = null;
      state.lastAudio = [];
    }
    for (const { title, tools: group } of groupTools(found)) {
      const visible = group.filter((t) => matches(t, state.query));
      if (!visible.length) continue;
      aside.append(el("h3", "pv-group", title));
      for (const tool of visible) {
        const b = el("button", "pv-tool" + (tool.name === state.toolName ? " pv-active" : ""), creativeLabels[tool.name] || tool.title || tool.name);
        b.type = "button";
        b.title = tool.description || tool.name;
        b.onclick = () => {
          if (state.running) return;
          state.toolName = tool.name;
          state.args = {};
          state.lastResult = null;
          state.lastAudio = [];
          stopPreview();
          renderTools().then(renderDetail);
        };
        aside.append(b);
      }
    }
  }

  function currentTools() {
    return state.toolsByServer.get(state.serverId) || [];
  }

  function renderDetail() {
    stopPreview();
    detail.textContent = "";
    const tool = currentTools().find((t) => t.name === state.toolName);
    if (!tool) { detail.append(el("p", "pv-empty", "Pick a tool on the left.")); return; }
    detail.append(el("h3", "pv-toolname", creativeLabels[tool.name] || tool.title || tool.name));
    if (tool.description) {
      const details = el("details","pv-adv");
      details.append(el("summary","","Tool details"),el("p","pv-desc",tool.description));
      detail.append(details);
    }
    if(!groupFor(tool))detail.append(el("p", "pv-cost", "Running this tool may use credits on your account."));

    const schema = schemaOf(tool);
    const props = schema.properties || {};
    const required = new Set(schema.required || []);
    const get = (k) => state.args[k];
    const set = (k, v) => {
      if (v === undefined) delete state.args[k];
      else state.args[k] = v;
      const adv = detail.querySelector(".pv-json");
      if (adv && document.activeElement !== adv) adv.value = JSON.stringify(state.args, null, 2);
    };
    const form = el("div", "pv-form");
    const fields = new Map();
    const generatedKey=state.serverId==="suno" && props.idempotency_key;
    const keys = Object.keys(props).filter(k=>!generatedKey || k!=="idempotency_key")
      .sort((a,b)=>Number(required.has(b))-Number(required.has(a)));
    if (!keys.length&&!groupFor(tool)) form.append(el("p", "pv-empty", "This tool takes no arguments."));
    for (const key of keys) {
      const spec = props[key] || {};
      const title = spec.title || key.replace(/[_-]/g," ").replace(/^./,c=>c.toUpperCase());
      const labeled = fieldControl(required.has(key) ? `${title} *` : title, key, spec, get, set);
      fields.set(key,labeled);
      form.append(labeled);
    }
    detail.append(form);

    const adv = el("details", "pv-adv");
    const sum = el("summary", "", "Advanced JSON");
    const json = document.createElement("textarea");
    json.className = "pv-json";
    json.rows = 5;
    json.spellcheck = false;
    json.value = JSON.stringify(state.args, null, 2);
    json.setAttribute("aria-label", "Arguments as JSON");
    adv.append(sum, json);
    detail.append(adv);
    guide({id:state.serverId,tool,tools:currentTools(),form,fields,get,set,call,context:servers.find(s=>s.id===state.serverId)?.context});

    const row = el("div", "pv-actions");
    const runLabel = groupFor(tool)==="Prompts"?"Preview prompt":groupFor(tool)?"Open resource":tool.name==="audio-create" ? "Create song" : creativeLabels[tool.name] || "Run";
    const run = el("button", "pv-run", runLabel);
    run.type = "button";
    const err = el("p", "pv-err");
    const prog = el("p", "pv-prog");
    row.append(run);
    detail.append(row, prog, err);

    const out = el("div", "pv-out");
    detail.append(out);
    renderResult(out, tool);

    let retry;
    run.onclick = async () => {
      if (state.running) return;
      err.textContent = "";
      let args = { ...state.args };
      const raw = json.value.trim();
      if (raw) {
        try {
          const parsed = JSON.parse(raw);
          if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) throw new Error("bad shape");
          args = parsed;
        } catch {
          err.textContent = "Advanced JSON is not a valid object; fix it or clear it to use the guided fields.";
          return;
        }
      }
      const userArgs = { ...args };
      if (generatedKey && !args.idempotency_key) {
        // Reuse the key on a network retry, never on the next generation.
        const input = JSON.stringify(userArgs);
        if (retry?.input !== input) retry = {input, key: crypto.randomUUID()};
        args.idempotency_key = retry.key;
      }
      try {
        validateArgs(tool, args);
      } catch (e) {
        err.textContent = e?.message || "Invalid arguments.";
        return;
      }
      state.running = true;
      recent.disabled = search.disabled = true;
      run.disabled = true;
      run.textContent = "Running…";
      prog.textContent = `Running ${creativeLabels[tool.name] || tool.title || tool.name}…`;
      say(`Running ${creativeLabels[tool.name] || tool.title || tool.name}…`, "busy");
      stopPreview();
      try {
        const result = await call(state.serverId, tool.name, args);
        const list=history();
        if(list&&!result.isError){
          const label=(creativeLabels[tool.name]||tool.title||tool.name)+' · '+new Date().toLocaleTimeString();
          list.unshift({name:tool.name,result,label});
          list.splice(10);
          showRecent();
        }
        state.lastResult = result;
        state.lastAudio = extractAudio(result,state.serverId);
        if (!result.isError) retry = null;
        state.args = userArgs;
        say(state.lastAudio.length ? `Done — ${state.lastAudio.length} audio file${state.lastAudio.length === 1 ? "" : "s"} found.` : "Done.");
        renderResult(out, tool);
        if(dialog.open)out.scrollIntoView({block:"nearest"});
      } catch (e) {
        err.textContent = e?.message || String(e);
        say("The run failed; nothing was imported.", "error");
      } finally {
        state.running = false;
        recent.disabled = search.disabled = false;
        run.disabled = false;
        run.textContent = runLabel;
        prog.textContent = "";
      }
    };
  }

  function renderResult(out, tool) {
    out.textContent = "";
    const result = state.lastResult;
    if (!result) return;
    out.append(el("h4", "pv-outh", "Result"));
    const texts = (result.content || []).filter((c) => c && typeof c.text === "string").map((c) => c.text).filter(Boolean);
    const shown = texts.slice(0, 3).join("\n\n").slice(0, 2000);
    if (shown) out.append(el("p", "pv-text", groupFor(tool)?texts.join("\n\n"):shown));
    if (result.isError) out.append(el("p", "pv-err", "The service reported an error (see text above)."));

    if (state.lastAudio.length && (canPreview || canImport)) {
      out.append(el("h4", "pv-outh", `Audio (${state.lastAudio.length})`));
      const tracks = el("div", "pv-tracks");
      state.lastAudio.forEach(({ name, url }, i) => {
        const t = el("div", "pv-track");
        t.append(el("span", "pv-tname", name || `Audio ${i + 1}`));
        const btns = el("span", "pv-tbtns");
        if (canPreview) {
          const p = el("button", "", "Preview");
          p.type = "button";
          p.onclick = async () => {
            try {
              await togglePreview(url, phase => {
                t.dataset.playing = phase === "idle" ? "" : "1";
                p.textContent = phase === "idle" ? "Preview" : "Stop";
              });
            } catch (e) { say(`Preview failed: ${e?.message || e}`, "error"); }
          };
          btns.append(p);
        }
        if (canImport) {
          const im = el("button", "", "Import");
          im.type = "button";
          im.onclick = async () => {
            im.disabled = true;
            try {
              await importFiles([{ name: name || `Audio ${i + 1}`, url }]);
              say(`Imported “${name || url}”.`);
            } catch (e) { say(`Import failed: ${e?.message || e}`, "error"); }
            finally { im.disabled = false; }
          };
          btns.append(im);
        }
        t.append(btns);
        tracks.append(t);
      });
      out.append(tracks);
      if (canImport && state.lastAudio.length > 1) {
        const all = el("button", "pv-all", `Import all ${state.lastAudio.length} stems`);
        all.type = "button";
        all.onclick = async () => {
          all.disabled = true;
          try {
            const files=state.lastAudio.map(({ name, url }, i) => ({ name: name || `Audio ${i + 1}`, url }));
            await importFiles(files);
            say(`Imported ${files.length} stems.`);
          } catch (e) { say(`Import failed: ${e?.message || e}`, "error"); }
          finally { all.disabled = false; }
        };
        out.append(all);
      }
    }

    if (state.serverId==="suno" && !result.isError && /^(audio-(create|covers-create|extensions-create|edit|full-song|mashups-create|retrieve|wait)|library.*|songs.*)$/.test(tool.name)) {
      songActions(out,{result,tools:currentTools(),togglePreview:canPreview?togglePreview:null,importAudio:canImport?importFiles:null,approve,
        call:(name,args)=>call("suno",name,args)});
    }
    const next = suggestNext(currentTools(), result);
    if (next) {
      const box = el("div", "pv-next");
      box.append(el("span", "", `Next: found ${next.idKey} “${next.idValue}”. Continue in `));
      for (const f of next.tools) {
        const b = el("button", "", f.title || f.name);
        b.type = "button";
        b.onclick = () => {
          if(state.running)return;
          state.query=search.value="";
          state.toolName = f.name;
          const props = schemaOf(f).properties || {};
          const target = Object.keys(props).find((k) => k === next.idKey) ||
            ID_KEYS.find((k) => Object.hasOwn(props, k)) ||
            Object.keys(props).find((k) => /song|task|audio|generation|music/i.test(k));
          state.args = target ? { [target]: next.idValue } : {};
          state.lastResult = null;
          state.lastAudio = [];
          stopPreview();
          renderTools().then(renderDetail);
        };
        box.append(b);
      }
      out.append(box);
    }

    renderHandoff(out, tool, result);
    if (result.structuredContent !== undefined) {
      const det = el("details", "pv-adv");
      det.append(el("summary", "", "Raw details"));
      det.append(el("pre", "pv-pre", JSON.stringify(result.structuredContent, null, 2).slice(0, 8000)));
      out.append(det);
    }
  }

  // Manual "Use in…" handoff: move text/audio URLs from this result into a
  // compatible tool on another connected server. Local-only until the user
  // presses Run on the target tool form. Pure helpers above pick targets;
  // this panel only collects an explicit choice, review/edit, and Back.
  function renderHandoff(out, tool, result) {
    const texts = extractTexts(result);
    const audios = state.lastAudio.filter((a) => isHttps(a.url));
    const others = servers.filter((s) => s.id !== state.serverId);
    if ((!texts.length && !audios.length) || !others.length || result.isError) return;
    const box = el("div", "pv-handoff");
    const start = el("button", "", `Use in… (${audios.length ? audios.length + " audio" : ""}${audios.length && texts.length ? ", " : ""}${texts.length ? "text" : ""})`);
    start.type = "button";
    start.title = "Send text or audio from this result to a tool on another connected service";
    const note = el("span", "pv-handoff-note", "Review the input before sending it.");
    box.append(start, note);
    out.append(box);
    start.onclick = async () => {
      if (state.running) return;
      box.textContent = "";
      box.append(el("span", "pv-prog", "Checking other services…"));
      const entries = [];
      for (const s of others) {
        const tools = await ensureTools(s.id);
        entries.push({ id: s.id, name: s.name || s.id, tools });
      }
      const targets = suggestHandoffTargets(entries, state.serverId, result);
      box.textContent = "";
      if (!targets.length) {
        box.append(el("span", "pv-empty", "No compatible text or audio field on the other connected services."));
        const back = el("button", "", "Back");
        back.type = "button";
        back.onclick = () => renderResult(out, tool);
        box.append(back);
        return;
      }
      const serverSel = document.createElement("select");
      serverSel.setAttribute("aria-label", "Target service");
      const toolSel = document.createElement("select");
      toolSel.setAttribute("aria-label", "Target tool");
      const serversWithTargets = [...new Set(targets.map((t) => t.serverId))];
      for (const sid of serversWithTargets) {
        const entry = entries.find((e) => e.id === sid);
        serverSel.add(new Option(entry?.name || sid, sid));
      }
      const textArea = document.createElement("textarea");
      textArea.rows = 3;
      textArea.className = "pv-json";
      textArea.setAttribute("aria-label", "Text to send");
      const urlInput = document.createElement("input");
      urlInput.type = "url";
      urlInput.className = "pv-json";
      urlInput.setAttribute("aria-label", "Audio URL to send");
      const err = el("p", "pv-err");
      const syncTools = () => {
        const mine = targets.filter((t) => t.serverId === serverSel.value);
        toolSel.replaceChildren();
        for (const t of mine) toolSel.add(new Option(t.tool.title || t.tool.name, t.tool.name));
        syncPreview();
      };
      const syncPreview = () => {
        err.textContent = "";
        const target = targets.find((t) => t.serverId === serverSel.value && t.tool.name === toolSel.value);
        if (!target) return;
        const draft = inferHandoffArgs(target.tool, { texts, audios });
        const textKey = Object.keys(draft).find((k) => target.textFields.includes(k));
        const urlKey = Object.keys(draft).find((k) => target.urlFields.includes(k));
        textArea.hidden = !textKey;
        urlInput.hidden = !urlKey;
        textArea.value = textKey ? String(draft[textKey]) : "";
        urlInput.value = urlKey ? String(draft[urlKey]) : "";
        textArea.dataset.key = textKey || "";
        urlInput.dataset.key = urlKey || "";
        hint.textContent =
          `Review the input for ${target.tool.title || target.tool.name}. Choose Run on the next screen to send it.`;
      };
      serverSel.onchange = syncTools;
      toolSel.onchange = syncPreview;
      const row = el("div", "pv-actions");
      const back = el("button", "", "Back");
      back.type = "button";
      back.onclick = () => renderResult(out, tool);
      const go = el("button", "pv-run", "Review in target tool");
      go.type = "button";
      go.title = "Review the input before running the tool";
      go.onclick = async () => {
        const target = targets.find((t) => t.serverId === serverSel.value && t.tool.name === toolSel.value);
        if (!target) return;
        const next = {};
        if (textArea.dataset.key && !textArea.hidden) {
          if (!textArea.value.trim()) { err.textContent = "Enter the text to send, or go Back."; return; }
          next[textArea.dataset.key] = textArea.value.trim().slice(0, 2000);
        }
        if (urlInput.dataset.key && !urlInput.hidden) {
          if (!isHttps(urlInput.value.trim())) { err.textContent = "Audio URL must be an https:// link from the result above."; return; }
          const key=urlInput.dataset.key;
          next[key]=schemaOf(target.tool).properties[key].type==="array"?[urlInput.value.trim()]:urlInput.value.trim();
        }
        if (!Object.keys(next).length) { err.textContent = "Nothing compatible to send."; return; }
        // Local-only prefill: the target form revalidates on Run, so missing
        // required fields can be fixed on the next screen. Nothing is called here.
        stopPreview();
        state.serverId = target.serverId;
        state.toolName = target.tool.name;
        state.args = next;
        state.lastResult = null;
        state.lastAudio = [];
        state.query = search.value = "";
        renderTabs();
        await renderTools();
        renderDetail();
      };
      box.append(serverSel, toolSel, textArea, urlInput, err, row);
      row.append(back, go);
      const hint = el("span", "pv-handoff-note", "");
      box.prepend(hint);
      syncTools();
    };
  }

  search.oninput = () => {
    state.query = search.value.trim();
    renderTools();
  };

  const onKey = (e) => {
    if (e.key === "Escape") { e.stopPropagation(); close(); }
  };

  function close() {
    stopPreview();
    dialog.removeEventListener("keydown", onKey);
    closeBtn.onclick = null;
    if (dialog.open) dialog.close();
  }

  closeBtn.onclick = () => close();
  dialog.addEventListener("cancel", (e) => { e.preventDefault(); close(); });
  dialog.addEventListener("keydown", onKey);

  renderTabs();
  dialog.showModal();
  await renderTools();
  renderDetail();
  search.focus?.();
  await new Promise((resolve) => {
    if (!dialog.open) return resolve();
    dialog.addEventListener("close", resolve, { once: true });
  });
  dialog.remove();
}
