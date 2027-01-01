// updates.js — native-only updater UI for Audacity Studio.
//
// Independent module: no dependencies, no imports. Talks to the desktop
// shell exclusively through window.__TAURI__.core.invoke. In a plain
// browser (no __TAURI__) it does nothing and stays hidden.
function setupUpdates(core) {
  const button = document.getElementById("updates");
  const note = document.getElementById("updates-note");
  const dialog = document.getElementById("updates-dialog");
  if (!core || typeof core.invoke !== "function" || !button || !note || !dialog) return;

  const statusEl = document.getElementById("updates-status");
  const versionEl = document.getElementById("updates-version");
  const notesEl = document.getElementById("updates-notes");
  const progressEl = document.getElementById("updates-progress");
  const errorEl = document.getElementById("updates-error");
  const autoCheckEl = document.getElementById("updates-auto-check");
  const autoInstallEl = document.getElementById("updates-auto-install");
  const checkBtn = document.getElementById("updates-check");
  const downloadBtn = document.getElementById("updates-download");
  const skipBtn = document.getElementById("updates-skip");
  const cancelBtn = document.getElementById("updates-cancel");
  const releasesBtn = document.getElementById("updates-releases");
  const closeBtn = document.getElementById("updates-close");
  if (!statusEl || !autoCheckEl || !autoInstallEl || !checkBtn || !downloadBtn ||
      !skipBtn || !cancelBtn || !releasesBtn || !closeBtn) return;

  const DAY_SECONDS = 24 * 3600;
  const HOUR_MS = 3600 * 1000;

  let prefs = null;
  let check = null;
  let failure = "";
  let checking = false;
  let preparing = false;
  let autoJob = false;
  let saving = false;
  let readyVersion = "";
  let progressValue = 0;
  let prepSeq = 0;

  function human(err) {
    if (err == null) return "Something went wrong.";
    if (typeof err === "string") return err;
    if (typeof err.message === "string" && err.message) return err.message;
    return String(err);
  }

  function nowSeconds() {
    return Math.floor(Date.now() / 1000);
  }

  function setNote(text) {
    note.textContent = text;
    note.hidden = !text;
  }

  function skippedLatest() {
    return !!(check && check.latest && prefs && prefs.skipped === check.latest);
  }

  function shouldAutoDownload() {
    return !!(prefs && prefs.autoInstall && prefs.autoCheck &&
      prefs.backgroundAllowed && !saving && check && check.available && check.installable &&
      !check.previousFailure && !skippedLatest());
  }

  function render() {
    const busy = checking || preparing || saving || !prefs;
    autoCheckEl.checked = !!(prefs && prefs.autoCheck);
    autoInstallEl.checked = !!(prefs && prefs.autoInstall);
    autoInstallEl.disabled = !(prefs && prefs.autoCheck) || saving;
    autoCheckEl.disabled = saving || !prefs;

    if (checking) {
      statusEl.textContent = "Checking for updates…";
    } else if (preparing) {
      statusEl.textContent = "Downloading update… " + progressValue + "%";
    } else if (readyVersion) {
      statusEl.textContent = "Version " + readyVersion + " is ready. It installs on normal quit.";
    } else if (failure) {
      statusEl.textContent = failure;
    } else if (check) {
      if (check.available && check.previousFailure) {
        statusEl.textContent = "The previous installation didn't finish. Download again to retry.";
      } else if (check.available && check.latest) {
        statusEl.textContent = check.installable
          ? "Version " + check.latest + " is available."
          : "Version " + check.latest + " is available, but not as an automatic install. Use manual download.";
      } else if (!check.latest) {
        statusEl.textContent = "No Audacity Studio releases are available for this platform yet.";
      } else {
        statusEl.textContent = "You're up to date.";
      }
    } else {
      statusEl.textContent = "Check for updates when ready.";
    }

    let versionText = "";
    if (prefs && prefs.current) versionText = "Current " + prefs.current;
    if (check && check.latest) {
      versionText += (versionText ? " · " : "") + "Latest " + check.latest;
    }
    versionEl.textContent = versionText;
    notesEl.textContent = (check && check.notes) || "";

    if (progressEl) {
      progressEl.hidden = !preparing && !readyVersion;
      progressEl.value = readyVersion ? 100 : progressValue;
    }

    let canDownload = !busy && !readyVersion && !!(check && check.available && check.installable);
    downloadBtn.hidden = !canDownload;
    downloadBtn.disabled = !canDownload;
    downloadBtn.textContent = skippedLatest() ? "Download skipped version" : "Install on quit";
    checkBtn.disabled = busy || !!readyVersion;
    checkBtn.textContent = check ? "Check again" : "Check for updates";
    skipBtn.hidden = !(check && check.available && check.latest && !readyVersion && !busy && !skippedLatest());
    cancelBtn.hidden = !(preparing || readyVersion);

  }

  async function runCheck(manual) {
    if (!prefs || saving || checking || preparing || readyVersion) return;
    checking = true;
    failure = errorEl.textContent = "";
    render();
    try {
      check = await core.invoke("check_for_updates");
      prefs.lastCheck = nowSeconds();
      setNote(check.available && !skippedLatest() ? "Update available" : "");
    } catch (err) {
      failure = human(err);
      return;
    } finally {
      checking = false;
      render();
    }
    if (!manual && shouldAutoDownload()) await runPrepare(check.latest, true);
  }

  async function runPrepare(version, automatic) {
    if (preparing || readyVersion || checking || saving) return;
    preparing = true;
    autoJob = automatic;
    failure = errorEl.textContent = "";
    progressValue = 0;
    const seq = ++prepSeq;
    setNote("Downloading update…");
    render();
    try {
      const progress = new core.Channel();
      progress.onmessage = pct => {
        if (seq !== prepSeq || !preparing || !Number.isFinite(pct)) return;
        progressValue = Math.max(0, Math.min(100, Math.round(pct)));
        setNote("Downloading update… " + progressValue + "%");
        render();
      };
      await core.invoke("prepare_update", {version, automatic, progress});
      if (seq !== prepSeq) return;
      readyVersion = version;
      setNote("Update ready · installs on quit");
    } catch (err) {
      if (seq !== prepSeq) return;
      failure = human(err);
      setNote("Update didn't finish");
    } finally {
      if (seq === prepSeq) {
        preparing = false;
        render();
      }
    }
  }

  async function cancelJobs() {
    if (!preparing && !readyVersion) return;
    await core.invoke("cancel_update");
    ++prepSeq;
    preparing = autoJob = false;
    readyVersion = "";
    progressValue = 0;
    setNote(check?.available && !skippedLatest() ? "Update available" : "");
    render();
  }

  async function savePrefs(change) {
    if (saving || !prefs) return false;
    saving = true;
    errorEl.textContent = "";
    render();
    try {
      const {autoCheck, autoInstall, skipped} = {...prefs, ...change};
      await core.invoke("set_update_preferences", {autoCheck, autoInstall, skipped});
      Object.assign(prefs, change);
      if (autoJob && (!autoCheck || !autoInstall)) await cancelJobs();
      if (skippedLatest()) setNote("");
      return true;
    } catch (err) {
      errorEl.textContent = human(err);
      return false;
    } finally {
      saving = false;
      render();
    }
  }

  function backgroundCheck() {
    if (!prefs?.autoCheck || !prefs.backgroundAllowed) return;
    const elapsed = nowSeconds() - prefs.lastCheck;
    if (elapsed >= DAY_SECONDS || elapsed < 0) runCheck(false);
  }

  button.onclick = () => {
    if (document.querySelector("dialog[open]")) return;
    dialog.showModal();
    if (!failure) runCheck(true);
  };
  checkBtn.onclick = () => runCheck(true);
  downloadBtn.onclick = async () => {
    if (skippedLatest() && !await savePrefs({skipped: ""})) return;
    runPrepare(check.latest, false);
  };
  skipBtn.onclick = () => savePrefs({skipped: check.latest});
  cancelBtn.onclick = () => cancelJobs().catch(err => { errorEl.textContent = human(err); });
  releasesBtn.onclick = () => core.invoke("open_update_releases").catch(err => { errorEl.textContent = human(err); });
  closeBtn.onclick = () => dialog.close();
  autoCheckEl.onchange = () => savePrefs({autoCheck: autoCheckEl.checked});
  autoInstallEl.onchange = () => savePrefs({autoInstall: autoInstallEl.checked});

  core.invoke("get_update_preferences").then(result => {
    prefs = result;
    button.hidden = false;
    if (prefs.managedByHub) {
      button.textContent = "Suite updates";
      button.onclick = () => {
        note.textContent = "In Neural Hub, open Apps and choose Check for Updates.";
        note.hidden = false;
      };
      return;
    }
    render();
    backgroundCheck();
    window.setInterval(backgroundCheck, HOUR_MS);
  }).catch(err => {
    button.hidden = false;
    failure = human(err);
    render();
  });
}
setupUpdates(window.__TAURI__?.core);
