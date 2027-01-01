// SPDX-License-Identifier: GPL-3.0-or-later
//! Only native code chooses an asset, verifies it and changes the installed app.
//! Downloading never requests a quit. Only the final RunEvent::Exit consumes a ready job.
use base64::{engine::general_purpose::STANDARD, Engine};
use ring::signature::{UnparsedPublicKey, ED25519};
use serde::Deserialize;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File},
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use tauri::{ipc::Channel, AppHandle, Manager, State};
use tempfile::TempDir;

const CURRENT: &str = env!("CARGO_PKG_VERSION");
const PUBLIC_KEY: &str = include_str!("../update-key.pub");
const RELEASES: &str = "https://github.com/TheMarco/Audacity-Studio/releases/download";
const FAILED: &str = "update-incomplete";
const LIMIT: u64 = 1024 * 1024 * 1024;

const API: &str = "https://api.github.com/repos/TheMarco/Audacity-Studio/releases?per_page=100";

fn version_number(raw: &str) -> Option<(u32, u32, u32)> {
    let mut parts = raw.trim().split('.');
    let major = parts.next()?.parse().ok()?;
    let minor = parts.next().unwrap_or("0").parse().ok()?;
    let patch = parts.next().unwrap_or("0").parse().ok()?;
    parts.next().is_none().then_some((major, minor, patch))
}

fn newer_stable(version: &str) -> bool {
    canonical(version).is_some_and(|v| Some(v) > version_number(CURRENT))
}

fn canonical(version: &str) -> Option<(u32, u32, u32)> {
    let (a, b, c) = version_number(version)?;
    (version == format!("{a}.{b}.{c}")).then_some((a, b, c))
}

// Windows and Linux share desktop-v tags. The native Mac updater uses /releases/latest.
fn latest_desktop(list: &[Value]) -> Option<(&str, &Value)> {
    list.iter()
        .filter_map(|r| {
            if r["draft"] != false {
                return None;
            }
            let raw = r["tag_name"].as_str()?.strip_prefix("desktop-v")?;
            Some((canonical(raw)?, raw, r))
        })
        .max_by_key(|entry| entry.0)
        .map(|(_, v, r)| (v, r))
}

#[derive(Deserialize, serde::Serialize)]
#[serde(default, rename_all = "camelCase")]
struct Preferences {
    auto_check: bool,
    auto_install: bool,
    skipped: String,
    last_check: u64,
}

impl Default for Preferences {
    fn default() -> Self {
        Self {
            auto_check: true,
            auto_install: true,
            skipped: String::new(),
            last_check: 0,
        }
    }
}

fn config(app: &AppHandle) -> Result<PathBuf, String> {
    app.path().app_config_dir().map_err(|e| e.to_string())
}

fn prefs(dir: &Path) -> Result<Preferences, String> {
    match fs::read(dir.join("updates.json")) {
        Ok(bytes) => {
            serde_json::from_slice(&bytes).map_err(|_| "Cannot read update preferences.".into())
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Preferences::default()),
        Err(e) => Err(e.to_string()),
    }
}

fn save(dir: &Path, prefs: &Preferences) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    let mut f = tempfile::NamedTempFile::new_in(dir).map_err(|e| e.to_string())?;
    serde_json::to_writer(&mut f, prefs).map_err(|e| e.to_string())?;
    f.persist(dir.join("updates.json"))
        .map_err(|e| e.error.to_string())?;
    Ok(())
}

#[tauri::command]
pub(super) fn get_update_preferences(app: AppHandle) -> Result<Value, String> {
    let mut settings = serde_json::to_value(prefs(&config(&app)?)?).map_err(|e| e.to_string())?;
    settings["current"] = CURRENT.into();
    settings["managedByHub"] = cfg!(neural_hub).into();
    settings["backgroundAllowed"] =
        (!cfg!(neural_hub) && !cfg!(debug_assertions) && !super::mcp_enabled()).into();
    Ok(settings)
}

#[tauri::command]
pub(super) fn set_update_preferences(
    app: AppHandle,
    auto_check: bool,
    auto_install: bool,
    skipped: String,
) -> Result<(), String> {
    if !skipped.is_empty() && canonical(&skipped).is_none() {
        return Err("Invalid version.".into());
    }
    let dir = config(&app)?;
    let updater = app.state::<Updater>();
    let _guard = updater.1.lock().map_err(|_| "Settings unavailable.")?;
    save(
        &dir,
        &Preferences {
            auto_check,
            auto_install,
            skipped,
            ..prefs(&dir)?
        },
    )
}

#[tauri::command]
pub(super) async fn check_for_updates(app: AppHandle) -> Result<Value, String> {
    if cfg!(neural_hub) {
        return Err("In Neural Hub, open Apps and choose Check for Updates.".into());
    }
    tauri::async_runtime::spawn_blocking(move || {
        let response = ureq::AgentBuilder::new()
            .https_only(true)
            .timeout(Duration::from_secs(20))
            .build()
            .get(API)
            .set("User-Agent", &format!("Audacity-Studio-Desktop/{CURRENT}"))
            .call()
            .map_err(|_| "Couldn't reach GitHub Releases. Try again later.")?;
        let releases: Vec<Value> =
            serde_json::from_reader(response.into_reader().take(8 * 1024 * 1024))
                .map_err(|_| "Invalid response from GitHub Releases.")?;
        let release = latest_desktop(&releases);
        let latest = release.map(|(v, _)| v);
        let installable = release.is_some_and(|(v, r)| {
            r["assets"]
                .as_array()
                .is_some_and(|assets| offer(&app, v, assets).is_some())
        });
        let dir = config(&app)?;
        let updater = app.state::<Updater>();
        let _guard = updater.1.lock().map_err(|_| "Settings unavailable.")?;
        let mut settings = prefs(&dir)?;
        settings.last_check = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        save(&dir, &settings)?;
        Ok(serde_json::json!({
            "latest": latest,
            "available": latest.is_some_and(newer_stable),
            "installable": installable,
            "previousFailure": latest.is_some_and(|v| previous_failure(&app, v)),
            "notes": release.and_then(|(_, r)| r["body"].as_str())
                .unwrap_or("").chars().take(3000).collect::<String>()
        }))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
pub(super) fn open_update_releases() -> Result<(), String> {
    open::that("https://github.com/TheMarco/Audacity-Studio/releases").map_err(|e| e.to_string())
}

struct Target {
    name: String,
    installed: PathBuf,
}

fn target(app: &AppHandle, version: &str) -> Option<Target> {
    if cfg!(neural_hub) || cfg!(debug_assertions) || super::mcp_enabled() || !newer_stable(version) {
        return None;
    }
    #[cfg(not(target_os = "linux"))]
    let _ = app;
    let exe = std::env::current_exe().ok()?.canonicalize().ok()?;
    #[cfg(target_os = "macos")]
    {
        let installed = exe.ancestors().nth(3)?.to_owned();
        if !cfg!(target_arch = "aarch64")
            || installed.extension()? != "app"
            || exe != installed.join("Contents/MacOS/audacity-studio-desktop")
            || installed.starts_with("/Volumes")
            || installed
                .components()
                .any(|c| c.as_os_str() == "AppTranslocation")
        {
            return None;
        }
        Some(Target {
            name: format!("Audacity-Studio-Preview-{version}-macos-arm64.tar.gz"),
            installed,
        })
    }
    #[cfg(target_os = "linux")]
    {
        use tauri::utils::{config::BundleType, platform::bundle_type};
        if !cfg!(target_arch = "x86_64") || !matches!(bundle_type(), Some(BundleType::AppImage)) {
            return None;
        }
        let env = app.env();
        let installed = PathBuf::from(env.appimage?).canonicalize().ok()?;
        if !installed.is_file() || !exe.starts_with(PathBuf::from(env.appdir?).canonicalize().ok()?)
        {
            return None;
        }
        Some(Target {
            name: format!("Audacity-Studio_{version}_amd64.AppImage"),
            installed,
        })
    }
    #[cfg(target_os = "windows")]
    {
        use tauri::utils::{config::BundleType, platform::bundle_type};
        if !cfg!(target_arch = "x86_64") {
            return None;
        }
        let suffix = match bundle_type()? {
            BundleType::Nsis => "-setup.exe",
            BundleType::Msi => "_en-US.msi",
            _ => return None,
        };
        Some(Target {
            name: format!("Audacity-Studio_{version}_x64{suffix}"),
            installed: exe,
        })
    }
}

pub(super) fn offer(app: &AppHandle, tag: &str, assets: &[Value]) -> Option<String> {
    let target = target(app, tag)?;
    let has = |name: &str| assets.iter().any(|a| a["name"].as_str() == Some(name));
    (has(&target.name) && has(&format!("{}.update.json", target.name))).then_some(target.name)
}

pub(super) fn previous_failure(app: &AppHandle, version: &str) -> bool {
    config(app)
        .and_then(|dir| fs::read_to_string(dir.join(FAILED)).map_err(|e| e.to_string()))
        .is_ok_and(|v| v == version)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Manifest {
    size: u64,
    sha256: String,
    signature: String,
}

impl Manifest {
    fn verify(&self, name: &str, public_key: &str) -> Result<(), String> {
        if !(1..=LIMIT).contains(&self.size)
            || self.sha256.len() != 64
            || !self.sha256.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return Err("Invalid update size or digest.".into());
        }
        // Name is constructed locally and binds product, version, CPU and installer type.
        let message = format!(
            "Audacity Studio update v1\n{name}\n{}\n{}\n",
            self.size, self.sha256
        );
        let key = STANDARD
            .decode(public_key.trim())
            .map_err(|_| "Invalid update public key.")?;
        let signature = STANDARD
            .decode(&self.signature)
            .map_err(|_| "Invalid update signature.")?;
        UnparsedPublicKey::new(&ED25519, key)
            .verify(message.as_bytes(), &signature)
            .map_err(|_| "Update signature verification failed.".into())
    }

    fn download(
        &self,
        input: impl Read,
        mut output: impl Write,
        cancelled: &AtomicBool,
        mut progress: impl FnMut(u8),
    ) -> Result<(), String> {
        let mut input = input.take(self.size + 1);
        let mut hash = Sha256::new();
        let mut buf = [0u8; 65536];
        let mut total = 0;
        let mut last = 0;
        loop {
            if cancelled.load(Ordering::Acquire) {
                return Err("Download cancelled.".into());
            }
            let n = input
                .read(&mut buf)
                .map_err(|e| format!("Update download interrupted: {e}"))?;
            if n == 0 {
                break;
            }
            total += n as u64;
            if total > self.size {
                return Err("Update exceeded its signed size.".into());
            }
            hash.update(&buf[..n]);
            output
                .write_all(&buf[..n])
                .map_err(|e| format!("Cannot save update: {e}"))?;
            let percent = (100 * total / self.size) as u8;
            if percent != last {
                progress(percent);
                last = percent;
            }
        }
        if total != self.size || format!("{:x}", hash.finalize()) != self.sha256 {
            return Err(
                "The download does not match the signed update. Nothing was installed.".into(),
            );
        }
        Ok(())
    }
}

struct Prepared {
    version: String,
    automatic: bool,
    target: Target,
    directory: TempDir,
    #[cfg(not(target_os = "macos"))]
    manifest: Manifest,
    #[cfg(unix)]
    identity: (u64, u64),
}

#[cfg(unix)]
fn identity(path: &Path) -> Result<(u64, u64), String> {
    use std::os::unix::fs::MetadataExt;
    let meta = fs::symlink_metadata(path).map_err(|e| e.to_string())?;
    Ok((meta.dev(), meta.ino()))
}

fn prepare(
    target: Target,
    version: String,
    automatic: bool,
    job: &Download,
    progress: Channel<u8>,
) -> Result<Prepared, String> {
    let agent = ureq::AgentBuilder::new()
        .https_only(true)
        .timeout_connect(Duration::from_secs(10))
        .timeout_read(Duration::from_secs(45))
        .timeout(Duration::from_secs(900))
        .build();
    let get = |name: &str| {
        agent
            .get(&format!("{RELEASES}/desktop-v{version}/{name}"))
            .set("User-Agent", &format!("Audacity-Studio-Desktop/{CURRENT}"))
            .call()
            .map(|r| r.into_reader())
            .map_err(|e| format!("Cannot download update: {e}"))
    };
    let manifest: Manifest =
        serde_json::from_reader(get(&format!("{}.update.json", target.name))?.take(4096))
            .map_err(|_| "Invalid update manifest.")?;
    manifest.verify(&target.name, PUBLIC_KEY)?;
    if job.cancelled.load(Ordering::Acquire) {
        return Err("Download cancelled.".into());
    }

    // Keep staging private and on the destination filesystem for an atomic replacement.
    let mut scratch = job.scratch.lock().map_err(|_| "Cannot stage update.")?;
    if job.cancelled.load(Ordering::Acquire) {
        return Err("Download cancelled.".into());
    }
    let mut builder = tempfile::Builder::new();
    builder.prefix(".studio-desktop-update-");
    #[cfg(unix)]
    let directory = {
        use std::os::unix::fs::PermissionsExt;
        builder.permissions(fs::Permissions::from_mode(0o700));
        builder.tempdir_in(
            target
                .installed
                .parent()
                .ok_or("Missing install directory.")?,
        )
    };
    #[cfg(windows)]
    let directory = builder.tempdir();
    let directory = directory.map_err(|e| format!("Cannot write to the install location: {e}"))?;
    let location = directory.path().to_owned();
    *scratch = Some(directory);
    drop(scratch);
    #[cfg(unix)]
    let identity = identity(&target.installed)?;
    let path = location.join(&target.name);
    let file = File::create_new(&path).map_err(|e| e.to_string())?;
    manifest.download(get(&target.name)?, &file, &job.cancelled, |n| {
        let _ = progress.send(n);
    })?;
    file.sync_all().map_err(|e| e.to_string())?;
    drop(file);
    #[cfg(target_os = "macos")]
    {
        unpack_mac(&path, &location, &version)?;
        fs::remove_file(&path).map_err(|e| e.to_string())?;
    }
    let directory = job
        .scratch
        .lock()
        .map_err(|_| "Cannot finish staging.")?
        .take()
        .ok_or("Download cancelled.")?;
    Ok(Prepared {
        version,
        automatic,
        target,
        directory,
        #[cfg(not(target_os = "macos"))]
        manifest,
        #[cfg(unix)]
        identity,
    })
}

fn allowed(prefs: &Preferences, version: &str, automatic: bool) -> bool {
    prefs.skipped != version && (!automatic || (prefs.auto_check && prefs.auto_install))
}

#[derive(Default)]
struct Download {
    cancelled: AtomicBool,
    // Exit can remove a partial package even when the network thread is blocked.
    scratch: Mutex<Option<TempDir>>,
}

#[derive(Default)]
struct Queue {
    downloading: Option<Arc<Download>>,
    ready: Option<Prepared>,
}

impl Queue {
    fn cancel(&mut self) {
        if let Some(job) = self.downloading.take() {
            job.cancelled.store(true, Ordering::Release);
            job.scratch.lock().unwrap_or_else(|e| e.into_inner()).take();
        }
        self.ready = None;
    }

    fn start(&mut self) -> Result<Arc<Download>, String> {
        if self.downloading.is_some() || self.ready.is_some() {
            return Err("An update is already pending.".into());
        }
        let job = Arc::new(Download::default());
        self.downloading = Some(job.clone());
        Ok(job)
    }

    fn finish(&mut self, job: &Download, result: Result<Prepared, String>) -> Result<(), String> {
        if job.cancelled.load(Ordering::Acquire) {
            return Err("Download cancelled.".into());
        }
        self.downloading = None;
        self.ready = Some(result?);
        Ok(())
    }
}

#[derive(Default)]
pub(super) struct Updater(Mutex<Queue>, Mutex<()>);

#[tauri::command]
pub(super) fn cancel_update(updater: State<'_, Updater>) {
    updater.0.lock().unwrap_or_else(|e| e.into_inner()).cancel();
}

#[tauri::command]
pub(super) async fn prepare_update(
    app: AppHandle,
    updater: State<'_, Updater>,
    version: String,
    automatic: bool,
    progress: Channel<u8>,
) -> Result<(), String> {
    let target = target(&app, &version).ok_or("This installation requires a manual update.")?;
    if !allowed(&prefs(&config(&app)?)?, &version, automatic)
        || (automatic && previous_failure(&app, &version))
    {
        return Err(
            "Automatic installation paused. Check your update preferences or retry manually."
                .into(),
        );
    }
    let job = updater
        .0
        .lock()
        .map_err(|_| "Update queue unavailable.")?
        .start()?;
    let token = job.clone();
    let result = tauri::async_runtime::spawn_blocking(move || {
        prepare(target, version, automatic, &token, progress)
    })
    .await
    .unwrap_or_else(|_| Err("Update task interrupted.".into()));
    updater
        .0
        .lock()
        .map_err(|_| "Update queue unavailable.")?
        .finish(&job, result)
}

pub(super) fn install_on_exit(app: &AppHandle) {
    let updater = app.state::<Updater>();
    let Ok(mut queue) = updater.0.lock() else {
        return;
    };
    let ready = queue.ready.take();
    queue.cancel();
    drop(queue);
    let Some(ready) = ready else { return };
    let Ok(config) = config(app) else { return };
    let Ok(settings) = prefs(&config) else { return };
    if !allowed(&settings, &ready.version, ready.automatic)
        || !target(app, &ready.version).is_some_and(|t| t.installed == ready.target.installed)
    {
        return;
    }
    // An unchanged version at the next launch means installation failed or was declined.
    let marker = config.join(FAILED);
    let _ = fs::write(&marker, &ready.version);
    if let Err(error) = ready.install() {
        eprintln!("Audacity Studio update failed: {error}");
    }
}

#[cfg(target_os = "macos")]
fn check_mac_bundle(bundle: &Path, version: &str) -> Result<(), String> {
    use std::process::Command;
    let plist = bundle.join("Contents/Info.plist");
    let field = |key: &str| -> Result<String, String> {
        let output = Command::new("/usr/bin/plutil")
            .args(["-extract", key, "raw"])
            .arg(&plist)
            .output()
            .map_err(|e| e.to_string())?;
        if !output.status.success() {
            return Err(format!("Missing app metadata: {key}"));
        }
        Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
    };
    if !fs::symlink_metadata(bundle).is_ok_and(|m| m.is_dir())
        || field("CFBundleShortVersionString")? != version
        || field("CFBundleExecutable")? != "audacity-studio-desktop"
        || !bundle
            .join("Contents/MacOS/audacity-studio-desktop")
            .is_file()
    {
        return Err("The downloaded app does not match the release.".into());
    }
    let os = Command::new("/usr/bin/sw_vers")
        .arg("-productVersion")
        .output()
        .map_err(|e| e.to_string())?;
    let minimum = field("LSMinimumSystemVersion")?;
    let os_version = version_number(&String::from_utf8_lossy(&os.stdout));
    let required = version_number(&minimum);
    if !os.status.success() || required.is_none() || os_version < required {
        return Err(format!("This update requires macOS {minimum} or later."));
    }
    let signature = Command::new("/usr/bin/codesign")
        .args(["--verify", "--deep", "--strict",
            r#"-R=anchor apple generic and identifier "org.audacityteam.studio.portable" and certificate leaf[subject.OU] = "3ML6V62AF5""#])
        .arg(bundle).status().map_err(|e| e.to_string())?;
    if !signature.success() {
        return Err("Apple code signature check failed.".into());
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn unpack_mac(path: &Path, directory: &Path, version: &str) -> Result<(), String> {
    use std::process::Command;
    let status = Command::new("/usr/bin/tar")
        .arg("-xzf")
        .arg(path)
        .arg("-C")
        .arg(directory)
        .status()
        .map_err(|e| e.to_string())?;
    if !status.success() {
        return Err("Cannot unpack the downloaded application.".into());
    }
    let bundle = directory.join("Audacity Studio Preview.app");
    check_mac_bundle(&bundle, version)?;
    let assessment = Command::new("/usr/sbin/spctl")
        .args(["--assess", "--type", "execute"])
        .arg(bundle)
        .status()
        .map_err(|e| e.to_string())?;
    if !assessment.success() {
        return Err("macOS declined the downloaded application.".into());
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn swap_bundles(staged: &Path, installed: &Path) -> Result<(), String> {
    use std::{ffi::CString, os::unix::ffi::OsStrExt};
    let a = CString::new(staged.as_os_str().as_bytes()).map_err(|e| e.to_string())?;
    let b = CString::new(installed.as_os_str().as_bytes()).map_err(|e| e.to_string())?;
    // SAFETY: both paths are live, NUL-terminated C strings. Exchange in a single
    // operation so a failed swap leaves the existing app at its original path.
    if unsafe { libc::renamex_np(a.as_ptr(), b.as_ptr(), libc::RENAME_SWAP) } != 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    Ok(())
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn replace_appimage(path: &Path, installed: &Path, manifest: &Manifest) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    if !fs::symlink_metadata(path).is_ok_and(|m| m.is_file()) {
        return Err("The staged AppImage changed.".into());
    }
    let file = File::open(path).map_err(|e| e.to_string())?;
    manifest.download(&file, std::io::sink(), &AtomicBool::new(false), |_| {})?;
    let mode = fs::metadata(installed)
        .map_err(|e| e.to_string())?
        .permissions()
        .mode();
    file.set_permissions(fs::Permissions::from_mode((mode & 0o777) | 0o100))
        .map_err(|e| e.to_string())?;
    fs::rename(path, installed).map_err(|e| e.to_string())
}

impl Prepared {
    fn install(self) -> Result<(), String> {
        #[cfg(unix)]
        if identity(&self.target.installed)? != self.identity {
            return Err("The installed app changed while this update was pending.".into());
        }
        #[cfg(target_os = "macos")]
        {
            let staged = self.directory.path().join("Audacity Studio Preview.app");
            check_mac_bundle(&staged, &self.version)?;
            swap_bundles(&staged, &self.target.installed)
        }
        #[cfg(target_os = "linux")]
        {
            let path = self.directory.path().join(&self.target.name);
            replace_appimage(&path, &self.target.installed, &self.manifest)
        }
        #[cfg(target_os = "windows")]
        {
            // Let Windows release the running executable and worker DLLs first.
            // Only fixed code runs in PowerShell. Paths and hashes are data, never script text.
            let root = std::env::var_os("SystemRoot").ok_or("Missing Windows directory.")?;
            let powershell =
                PathBuf::from(root).join(r"System32\WindowsPowerShell\v1.0\powershell.exe");
            {
                use std::os::windows::process::CommandExt;
                std::process::Command::new(powershell)
                    .creation_flags(0x0800_0000)
                    .args([
                        "-NoProfile",
                        "-NonInteractive",
                        "-Command",
                        include_str!("install_update.ps1"),
                    ])
                    .env("STUDIO_PARENT", std::process::id().to_string())
                    .env(
                        "STUDIO_APP_NAME",
                        self.target
                            .installed
                            .file_stem()
                            .ok_or("Missing executable name.")?,
                    )
                    .env(
                        "STUDIO_INSTALLER",
                        self.directory.path().join(&self.target.name),
                    )
                    .env("STUDIO_HASH", self.manifest.sha256)
                    .spawn()
                    .map_err(|e| format!("Cannot start installer: {e}"))?;
            }
            // The waiting process owns cleanup from this point.
            let _ = self.directory.keep();
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::{Ed25519KeyPair, KeyPair};

    #[test]
    fn update_channel_only_considers_published_desktop_tags() {
        let list = serde_json::json!([
            {"tag_name":"v4.0.5","draft":false},
            {"tag_name":"desktop-v0.2.0","draft":false},
            {"tag_name":"desktop-v0.10.0","draft":false,"prerelease":true},
            {"tag_name":"desktop-v0.12.0","draft":true},
            {"tag_name":"desktop-v0.13.0-rc1","draft":false}
        ]);
        let releases = list.as_array().unwrap();
        assert!(latest_desktop(&releases[..1]).is_none());
        assert_eq!(latest_desktop(releases).unwrap().0, "0.10.0");
    }

    #[test]
    fn update_signature_binds_name_size_and_payload() {
        let key = Ed25519KeyPair::from_seed_unchecked(&[7; 32]).unwrap();
        let public = STANDARD.encode(key.public_key().as_ref());
        let bytes = b"sample";
        let digest = format!("{:x}", Sha256::digest(bytes));
        let name = "Audacity-Studio_9.1.0_amd64.AppImage";
        let signature =
            key.sign(format!("Audacity Studio update v1\n{name}\n6\n{digest}\n").as_bytes());
        let mut manifest = Manifest {
            size: 6,
            sha256: digest,
            signature: STANDARD.encode(signature),
        };
        manifest.verify(name, &public).unwrap();
        assert!(manifest.verify(name, PUBLIC_KEY).is_err());
        assert!(manifest
            .verify("Audacity-Studio_10.0.0_amd64.AppImage", &public)
            .is_err());
        assert!(manifest
            .verify("Audacity-Studio_9.1.0_x64-setup.exe", &public)
            .is_err());

        let copy = |data: &[u8], cancelled| {
            let mut out = Vec::new();
            manifest.download(data, &mut out, &AtomicBool::new(cancelled), |_| {})?;
            Ok::<_, String>(out)
        };
        assert_eq!(copy(bytes, false).unwrap(), bytes);
        assert!(copy(b"tamper", false).is_err());
        assert!(copy(b"short", false).is_err());
        assert!(copy(b"sample!", false).is_err());
        assert!(copy(bytes, true).is_err());
        manifest.size += 1;
        assert!(manifest.verify(name, &public).is_err());
    }

    #[test]
    fn update_respects_opt_out_skips_and_stable_versions() {
        let mut prefs: Preferences = serde_json::from_str("{}").unwrap();
        let version = "999.0.1";
        assert!(newer_stable(version));
        for bad in [
            CURRENT,
            "0.0.1",
            "999.1",
            "999.0.1-beta",
            "999.0.1/evil",
            "999.0.1.1",
        ] {
            assert!(!newer_stable(bad));
        }
        assert!(allowed(&prefs, version, true));
        prefs.auto_check = false;
        assert!(!allowed(&prefs, version, true));
        prefs.auto_check = true;
        prefs.auto_install = false;
        assert!(!allowed(&prefs, version, true));
        assert!(allowed(&prefs, version, false));
        prefs.skipped = version.into();
        prefs.auto_install = true;
        assert!(!allowed(&prefs, version, true));
        assert!(!allowed(&prefs, version, false));
        assert!(allowed(&prefs, "999.0.2", true));
    }

    #[test]
    fn update_cancellation_cannot_overwrite_a_newer_job() {
        let mut queue = Queue::default();
        let old = queue.start().unwrap();
        let temp = tempfile::tempdir().unwrap();
        let partial = temp.path().join("incomplete");
        fs::write(&partial, "partial").unwrap();
        *old.scratch.lock().unwrap() = Some(temp);
        assert!(queue.start().is_err());
        queue.cancel();
        assert!(!partial.exists());
        let new = queue.start().unwrap();
        assert!(queue.finish(&old, Err("late".into())).is_err());
        assert!(queue.start().is_err());
        assert!(queue.finish(&new, Err("offline".into())).is_err());
        assert!(queue.start().is_ok());
    }

    #[cfg(unix)]
    #[test]
    fn update_appimage_rechecks_bytes_and_preserves_private_permissions() {
        use std::os::unix::fs::PermissionsExt;
        let temp = tempfile::tempdir().unwrap();
        let installed = temp.path().join("my-copy.AppImage");
        let staged = temp.path().join("new.AppImage");
        let manifest = Manifest {
            sha256: format!("{:x}", Sha256::digest(b"new")),
            size: 3,
            signature: String::new(),
        };
        fs::write(&installed, "old").unwrap();
        fs::set_permissions(&installed, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(&staged, "bad").unwrap();
        assert!(replace_appimage(&staged, &installed, &manifest).is_err());
        assert_eq!(fs::read_to_string(&installed).unwrap(), "old");
        fs::write(&staged, "new").unwrap();
        replace_appimage(&staged, &installed, &manifest).unwrap();
        assert_eq!(fs::read_to_string(&installed).unwrap(), "new");
        assert_eq!(
            fs::metadata(installed).unwrap().permissions().mode() & 0o777,
            0o700
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn update_swap_is_atomic_and_failure_keeps_old_app() {
        let directory = tempfile::tempdir().unwrap();
        let original = directory.path().join("current.app");
        let replacement = directory.path().join("staged.app");
        fs::create_dir(&original).unwrap();
        fs::write(original.join("version"), "old").unwrap();
        assert!(swap_bundles(&replacement, &original).is_err());
        assert_eq!(fs::read_to_string(original.join("version")).unwrap(), "old");
        fs::create_dir(&replacement).unwrap();
        fs::write(replacement.join("version"), "new").unwrap();
        swap_bundles(&replacement, &original).unwrap();
        assert_eq!(fs::read_to_string(original.join("version")).unwrap(), "new");
        assert_eq!(
            fs::read_to_string(replacement.join("version")).unwrap(),
            "old"
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    #[ignore = "requires a notarized Audacity Studio archive, manifest and public key"]
    fn update_signed_mac_rehearsal() {
        // The destination is always disposable, even when testing a real release.
        let dir = PathBuf::from(std::env::var_os("STUDIO_TEST_RELEASE").unwrap());
        let version = std::env::var("STUDIO_TEST_VERSION").unwrap();
        let name = format!("Audacity-Studio-Preview-{version}-macos-arm64.tar.gz");
        let manifest: Manifest =
            serde_json::from_slice(&fs::read(dir.join(format!("{name}.update.json"))).unwrap())
                .unwrap();
        manifest
            .verify(
                &name,
                &fs::read_to_string(dir.join("update-key.pub")).unwrap(),
            )
            .unwrap();
        let parent = tempfile::tempdir().unwrap();
        let installed = parent.path().join("Audacity Studio Preview.app");
        fs::create_dir(&installed).unwrap();
        let directory = tempfile::tempdir_in(parent.path()).unwrap();
        let archive = directory.path().join(&name);
        manifest
            .download(
                File::open(dir.join(&name)).unwrap(),
                File::create(&archive).unwrap(),
                &AtomicBool::new(false),
                |_| {},
            )
            .unwrap();
        unpack_mac(&archive, directory.path(), &version).unwrap();
        Prepared {
            version: version.clone(),
            automatic: true,
            directory,
            identity: identity(&installed).unwrap(),
            target: Target {
                installed: installed.clone(),
                name,
            },
        }
        .install()
        .unwrap();
        check_mac_bundle(&installed, &version).unwrap();
    }
}
