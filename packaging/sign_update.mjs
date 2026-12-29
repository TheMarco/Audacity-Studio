#!/usr/bin/env node
// SPDX-License-Identifier: GPL-3.0-or-later
// Sign the final, byte-for-byte GitHub release assets. Never put the private key in the repo.
import { createHash, createPrivateKey, createPublicKey, generateKeyPairSync, sign } from "node:crypto";
import { constants, copyFileSync, createReadStream, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = dirname(fileURLToPath(import.meta.url));
const publicFile = join(root, "../desktop/src-tauri/update-key.pub");
const privateFile = join(homedir(), ".config/audacity-studio/update-signing-key.pem");
const rawKey = key => Buffer.from(key.export({ format: "jwk" }).x, "base64url").toString("base64");
const args = process.argv.slice(2);
if (args.length === 1 && args[0] === "--init") {
  if (existsSync(publicFile) || existsSync(privateFile)) throw Error("Refusing to overwrite an existing update key.");
  mkdirSync(dirname(privateFile), { recursive: true, mode: 0o700 });
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  writeFileSync(privateFile, privateKey.export({ format: "pem", type: "pkcs8" }), { flag: "wx", mode: 0o600 });
  writeFileSync(publicFile, rawKey(publicKey) + "\n", { flag: "wx" });
  console.log("Created update key. Back up securely:", privateFile);
  process.exit(0);
}

if (!args.length) throw Error("Pass one or more final release files.");
const key = createPrivateKey(process.env.AUDACITY_STUDIO_UPDATE_KEY || readFileSync(privateFile));
if (key.asymmetricKeyType !== "ed25519" || rawKey(createPublicKey(key)) !== readFileSync(publicFile, "utf8").trim()) {
  throw Error("Signing key does not match the one embedded in Audacity Studio.");
}
const native = args[0] === "--native";
const version = native ? args.splice(0, 2)[1] : JSON.parse(readFileSync(join(root, "../desktop/src-tauri/tauri.conf.json"), "utf8")).version;
if (!/^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/.test(version) || !args.length) throw Error("Expected a release version and package.");
const tag = (native ? "v" : "desktop-v") + version;
if (process.env.RELEASE_TAG && process.env.RELEASE_TAG !== tag) throw Error("Release tag and app version differ.");
const files = native ? [`Audacity-Studio-${version}-macos-arm64.tar.gz`] : [
  `Audacity-Studio-Preview-${version}-macos-arm64.tar.gz`,
  `Audacity-Studio_${version}_amd64.AppImage`,
  `Audacity-Studio_${version}_x64-setup.exe`,
  `Audacity-Studio_${version}_x64_en-US.msi`,
  `Audacity-Studio-Preview_${version}_amd64.AppImage`,
  `Audacity-Studio-Preview_${version}_x64-setup.exe`,
  `Audacity-Studio-Preview_${version}_x64_en-US.msi`,
];
function writeManifest(path, size, sha256) {
  const name = basename(path);
  const message = Buffer.from(`Audacity Studio update v1\n${name}\n${size}\n${sha256}\n`);
  const signature = sign(null, message, key).toString("base64");
  writeFileSync(path + ".update.json", JSON.stringify({ size, sha256, signature }) + "\n");
  console.log("Signed", name);
}

for (const path of args) {
  const name = basename(path);
  if (!files.includes(name)) throw Error("Unexpected package name or version: " + name);
  const hash = createHash("sha256");
  let size = 0;
  for await (const chunk of createReadStream(path)) {
    size += chunk.length;
    hash.update(chunk);
  }
  if (!size || size > 1024 ** 3) throw Error("Invalid package size: " + name);
  const sha256 = hash.digest("hex");
  // Updaters through 0.5.1 look up and verify a fixed filename. Sign a
  // byte-identical copy under that name as well as the new public name.
  if (!native && name.startsWith("Audacity-Studio_")) {
    const legacy = join(dirname(path), name.replace("Audacity-Studio_", "Audacity-Studio-Preview_"));
    if (existsSync(legacy)) {
      const existing = createHash("sha256");
      for await (const chunk of createReadStream(legacy)) existing.update(chunk);
      if (existing.digest("hex") !== sha256) throw Error("Existing updater copy differs: " + legacy);
    } else {
      copyFileSync(path, legacy, constants.COPYFILE_EXCL);
    }
    if (!args.includes(legacy)) writeManifest(legacy, size, sha256);
  }
  writeManifest(path, size, sha256);
}
