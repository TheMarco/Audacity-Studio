#!/usr/bin/env node
// SPDX-License-Identifier: GPL-3.0-or-later
// Offline by default. --published also checks both public updater feeds and Pages.
import assert from "node:assert/strict";
import { createHash, createPublicKey, verify } from "node:crypto";
import { createReadStream, readFileSync, statSync } from "node:fs";
import { basename, join } from "node:path";
import { fileURLToPath } from "node:url";

const [run, mode, ...extra] = process.argv.slice(2);
assert(/^\d+$/.test(run) && [undefined, "--published"].includes(mode) && !extra.length,
  "Usage: node packaging/check_release.mjs DESKTOP_RUN_ID [--published]");
const root = fileURLToPath(new URL("../", import.meta.url));
const read = path => readFileSync(join(root, path), "utf8");
const json = path => JSON.parse(read(path));
const desktop = json("desktop/src-tauri/tauri.conf.json").version;
const mac = read("swiftui/scripts/build_app.sh")
  .match(/<key>CFBundleShortVersionString<\/key>\s*<string>([\d.]+)<\/string>/)?.[1];
assert(mac && desktop, "Missing release version");
const dist = "swiftui/dist/";
const macDir = dist + mac + "/";
const desktopDir = dist + "desktop-" + desktop + "/";
const macName = "Audacity-Studio-" + mac + "-macos-arm64";
// The existing 0.5.1 links and signed filenames are immutable.
const legacyRelease = desktop === "0.5.1";
const desktopName = (legacyRelease ? "Audacity-Studio-Preview_" : "Audacity-Studio_") + desktop + "_";
const dmg = macDir + macName + ".dmg";
const archive = macDir + macName + ".tar.gz";
const installers = ["Windows/x64-setup.exe", "Windows/x64_en-US.msi", "Linux/amd64.AppImage", "Linux/amd64.deb"]
  .map(name => desktopDir + name.replace("/", "/" + desktopName));
// Clients through 0.5.1 still request these exact, independently signed names.
const compatibility = new Map(legacyRelease ? [] : installers.filter(file => !file.endsWith(".deb"))
  .map(file => [file.replace("/Audacity-Studio_", "/Audacity-Studio-Preview_"), file]));

const repo = "https://github.com/TheMarco/Audacity-Studio/";
const downloads = repo + "releases/download/";
const macBase = downloads + "v" + mac + "/";
const desktopBase = downloads + "desktop-v" + desktop + "/";
const runURL = repo + "actions/runs/" + run;
const website = "website/index.html";
const manual = "website/manual/index.html";
const overview = "README.md";
const desktopGuide = "desktop/README.md";

function contains(path, ...expected) {
  const text = read(path);
  for (const value of expected) assert(text.includes(value), path + " is missing " + value);
}
contains("swiftui/app/Sources/AudacityStudio/Models/StudioModels.swift", '?? "' + mac + '"');
for (const path of ["desktop/package.json", "desktop/package-lock.json"]) {
  assert.equal(json(path).version, desktop, path);
}
assert.equal(json("desktop/package-lock.json").packages[""].version, desktop);
for (const path of ["desktop/src-tauri/Cargo.toml", "desktop/src-tauri/Cargo.lock"]) {
  contains(path, 'name = "audacity-studio-desktop"\nversion = "' + desktop + '"');
}
contains("desktop/ui/mcp.js", "name:'audacity-studio-desktop',version:'" + desktop + "'");
contains("swiftui/README.md", "Audacity Studio " + mac);
assert.equal(json("desktop/src-tauri/tauri.conf.json").productName, "Audacity Studio");
contains(desktopGuide, "Audacity Studio for Windows and Linux " + desktop);
contains(overview, "Mac · " + mac, "Windows x64 · " + desktop, "Linux x64 · " + desktop);
// Keep both current versions visible and link each to its own release.
contains(website, repo + 'releases/tag/v' + mac + '">Mac ' + mac + '</a>',
  repo + 'releases/tag/desktop-v' + desktop + '">Windows &amp; Linux ' + desktop + '</a>');
contains(manual, "Mac " + mac, "Windows &amp; Linux " + desktop, desktopBase + "SHA256SUMS.txt");
for (const platform of ["mac", "desktop"]) {
  contains(website, "manual/?platform=" + platform + "#update-" + platform);
  contains(manual, 'id="update-' + platform + '"');
}
// The tour picks its images at runtime, so an ordinary link check won't see them.
const topics = [...read(website).matchAll(/<article\b[^>]*\bdata-topic="[^"]+"[^>]*>/g)];
const pages = new Set(["index.html", "manual/index.html", "film/index.html", "styles.css", "app.js", "manual.js"]);
assert(topics.length, "Missing audio tour");
for (const [topic] of topics) {
  for (const platform of ["mac", "desktop"]) {
    const image = topic.match(new RegExp('data-' + platform + '="([^"]+)"'))?.[1];
    assert(image, "Missing " + platform + " screenshot in " + topic);
    const path = "assets/screens/audio-" + platform + "-" + image + ".webp";
    assert(statSync(join(root, "website", path)).size > 0, "Empty screenshot " + path);
    contains(manual, path);
    pages.add(path);
  }
}
// Every workflow in the editor tour should open its illustrated manual chapter.
// Publish both editions of each panel even when the tour only features one.
const guide = read(manual);
const panels = [...new Set([...guide.matchAll(/src="\.\.\/assets\/screens\/edit-(?:mac|desktop)-([\w-]+)\.webp"/g)]
  .map(match => match[1]))];
assert(panels.length, "Missing editor illustrations");
for (const name of panels) {
  for (const edition of ["mac", "desktop"]) {
    const path = "assets/screens/edit-" + edition + "-" + name + ".webp";
    assert(guide.includes('src="../' + path + '"'), "Missing manual illustration " + path);
    assert(statSync(join(root, "website", path)).size > 0, "Empty screenshot " + path);
    pages.add(path);
  }
}
const workflows = [...read(website).matchAll(/<button\b[^>]*data-image="(edit-[\w-]+)"[^>]*>/g)];
assert(workflows.length, "Missing editor tour");
for (const [button, image] of workflows) {
  const link = button.match(/data-guide="manual\/\?platform=(mac|desktop)#([\w-]+)"/);
  assert(link && image.startsWith("edit-" + link[1] + "-"), "Wrong guide edition for " + image);
  const chapter = guide.split('<section id="' + link[2] + '"')[1]?.split("</section>")[0];
  assert(chapter?.includes("assets/screens/" + image + ".webp"), "Missing " + image + " in #" + link[2]);
}
pages.add("assets/screens/desktop-preview.webp");
for (const page of [overview, website]) {
  contains(page, macBase + basename(dmg), macBase + basename(dmg) + ".sha256", repo + "releases/tag/v" + mac);
}
for (const page of [overview, website, desktopGuide]) {
  contains(page, ...installers.map(file => desktopBase + basename(file)), desktopBase + "SHA256SUMS.txt",
    repo + "releases/tag/desktop-v" + desktop, runURL);
}
for (const page of [overview, website, manual, desktopGuide, "swiftui/README.md"]) {
  for (const match of read(page).matchAll(/\/releases\/download\/((?:desktop-)?v[\d.]+)\//g)) {
    assert(["v" + mac, "desktop-v" + desktop].includes(match[1]), page + " links an old installer " + match[1]);
  }
}
console.log("Verified version labels, tour images, installer, release and build links for", mac, desktop);

const key = createPublicKey({
  format: "jwk", key: { kty: "OKP", crv: "Ed25519",
    x: Buffer.from(read("desktop/src-tauri/update-key.pub").trim(), "base64").toString("base64url") }
});
const sumsFile = desktopDir + "SHA256SUMS.txt";
const sums = read(sumsFile).trim().split(/\r?\n/);
assert.equal(sums.length, installers.length + compatibility.size, "Expected one checksum per desktop package");
const hashes = new Map();
const metadata = [sumsFile, dmg + ".sha256"];
for (const file of [dmg, archive, ...installers, ...compatibility.keys()]) {
  const hash = createHash("sha256");
  let size = 0;
  for await (const chunk of createReadStream(join(root, file))) {
    hash.update(chunk);
    size += chunk.length;
  }
  const sha256 = hash.digest("hex");
  if (compatibility.has(file)) {
    assert.equal(sha256, hashes.get(compatibility.get(file)), "Updater copy differs from installer " + file);
  }
  hashes.set(file, sha256);
  const line = sha256 + "  " + basename(file);
  assert(size > 0, "Empty file " + file);
  if (file === dmg) {
    assert.equal(read(file + ".sha256").trim(), line);
    contains(website, (size / 1e6).toFixed(1) + " MB");
  } else if (file !== archive) {
    assert(sums.includes(line), "Missing or incorrect checksum for " + file);
  }
  if (file !== dmg && !file.endsWith(".deb")) {
    metadata.push(file + ".update.json");
    const manifest = json(file + ".update.json");
    assert.equal(manifest.size, size, file);
    assert.equal(manifest.sha256, sha256, file);
    const payload = ["Audacity Studio update v1", basename(file), size, sha256, ""].join("\n");
    assert(verify(null, Buffer.from(payload), key, Buffer.from(manifest.signature, "base64")),
      "Invalid update signature for " + file);
  }
  console.log("Verified", basename(file), size, "bytes");
}

async function get(url) {
  const response = await fetch(url, { signal: AbortSignal.timeout(30000) });
  assert(response.ok, url + " returned " + response.status);
  return response;
}

if (mode === "--published") {
  const api = "https://api.github.com/repos/TheMarco/Audacity-Studio/releases";
  const stable = await (await get(api + "/latest")).json();
  const list = await (await get(api + "?per_page=100")).json();
  const latest = list.filter(r => !r.draft && /^desktop-v\d+\.\d+\.\d+$/.test(r.tag_name))
    .sort((a, b) => b.tag_name.localeCompare(a.tag_name, "en", { numeric: true }))[0];
  assert.equal(stable.tag_name, "v" + mac, "Unexpected latest Mac release");
  assert.equal(latest?.tag_name, "desktop-v" + desktop, "Unexpected Windows and Linux version");
  assert(!stable.draft && !stable.prerelease && !latest.prerelease, "Wrong release channels");
  for (const file of metadata) {
    hashes.set(file, createHash("sha256").update(readFileSync(join(root, file))).digest("hex"));
  }
  for (const [file, digest] of hashes) {
    const release = file.startsWith(macDir) ? stable : latest;
    const asset = release.assets.find(a => a.name === basename(file));
    assert.equal(asset?.state, "uploaded", file);
    assert.equal(asset.browser_download_url, downloads + release.tag_name + "/" + basename(file));
    assert.equal(asset.digest, "sha256:" + digest, file);
  }
  console.log("Verified both public update feeds and", hashes.size, "published release files");
  for (const path of pages) {
    const url = "https://themarco.github.io/Audacity-Studio/" + path.replace(/index\.html$/, "");
    const response = await get(url + "?build=" + run);
    const content = Buffer.from(await response.arrayBuffer());
    assert(content.equals(readFileSync(join(root, "website", path))), "Published file differs: " + path);
  }
  console.log("Verified", pages.size, "live pages, scripts, styles and screenshots");
}
