import test from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {runInNewContext} from "node:vm";
import {setImmediate as tick} from "node:timers/promises";

const source = readFileSync(new URL("../ui/updates.js", import.meta.url), "utf8");

async function preview(prefs = {}, release = {}) {
  const calls = [], controls = {};
  const document = {
    getElementById(id) { return controls[id] ??= {showModal() { this.open = true; }}; },
    querySelector() { return null; }
  };
  const core = {
    Channel: class {},
    async invoke(name, data) {
      calls.push({name, data});
      if (name === "get_update_preferences") return {autoCheck: true, autoInstall: true, skipped: "",
        current: "0.1.1", backgroundAllowed: true, lastCheck: 0, ...prefs};
      if (name === "check_for_updates") return {available: true, latest: "0.2.0", installable: true, ...release};
      if (name === "prepare_update") data.progress.onmessage(42);
    }
  };
  runInNewContext(source, {window: {__TAURI__: {core}, setInterval() {}}, document});
  await tick();
  return {calls, el: name => controls[name ? "updates-" + name : "updates"]};
}

test("background preparation is quiet and can be cancelled after download", async () => {
  const {calls, el} = await preview();
  assert.equal(calls.at(-1).data.automatic, true);
  assert.ok(!el("dialog").open);
  assert.match(el("status").textContent, /ready/);
  el().onclick();
  assert.equal(calls.length, 3);
  el("auto-install").checked = false;
  await el("auto-install").onchange();
  assert.equal(calls.at(-1).name, "cancel_update");
  assert.ok(el("cancel").hidden);
});

test("check interval, opt-out, incompatible assets, skipped and failed downloads", async () => {
  for (const prefs of [{autoCheck:false}, {backgroundAllowed:false}, {lastCheck: Math.floor(Date.now()/1000)}]) {
    const {calls} = await preview(prefs);
    assert.equal(calls.length, 1);
  }
  for (const [prefs, release] of [[{autoInstall:false}], [{skipped:"0.2.0"}],
    [{}, {previousFailure:true}], [{}, {installable:false}]]) {
    const {calls,el} = await preview(prefs, release);
    assert.equal(calls.at(-1).name, "check_for_updates");
    if (prefs.skipped) {
      await el("download").onclick();
      assert.equal(calls.at(-2).data.skipped, "");
      assert.equal(calls.at(-1).data.automatic, false);
    }
  }
});

test("a Hub installation keeps updates with the suite", async () => {
  const {calls, el} = await preview({managedByHub: true});
  el().onclick();
  await tick();
  assert.equal(el("note").hidden, false);
  assert.match(el("note").textContent, /Neural Hub.*Apps.*Check for Updates/);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].name, "get_update_preferences");
});
