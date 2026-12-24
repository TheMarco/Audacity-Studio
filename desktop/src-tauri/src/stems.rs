//! One private, cancellable job. Audio crosses the webview in bounded blocks.
//! Results stay inaccessible until the child exits and every part is complete.
use serde_json::{json, Value};
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Seek, SeekFrom, Write},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicU32, Ordering},
        Mutex,
    },
    time::{Duration, Instant},
};
use tauri::{
    ipc::{InvokeBody, Request, Response},
    Manager, State,
};

const BLOCK: usize = 65536 * 8;
static SEQUENCE: AtomicU32 = AtomicU32::new(1);

#[derive(Default)]
pub struct Stems(Mutex<Option<Job>>);

struct Job {
    id: u32,
    dir: tempfile::TempDir,
    mode: String,
    device: String,
    parts: usize,
    bytes: u64,
    written: u64,
    child: Option<Child>,
    ready: bool,
    progress: Value,
    changed: Instant,
}

impl Drop for Job {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

impl Stems {
    fn with<T>(
        &self,
        id: u32,
        action: impl FnOnce(&mut Job) -> Result<T, String>,
    ) -> Result<T, String> {
        let mut state = self.0.lock().map_err(|_| "Stem worker unavailable")?;
        let job = state
            .as_mut()
            .filter(|j| j.id == id)
            .ok_or("Stem job expired")?;
        action(job)
    }

    pub fn stop(&self) {
        if let Ok(mut state) = self.0.lock() {
            state.take();
        }
    }
}

fn worker(app: &tauri::AppHandle) -> Result<PathBuf, String> {
    #[cfg(debug_assertions)]
    if let Some(p) = std::env::var_os("STUDIO_DEV_STEMS") {
        return Ok(PathBuf::from(p));
    }
    let root = app.path().resource_dir().map_err(|e| e.to_string())?;
    Ok(root.join("engine/stems").join(if cfg!(windows) {
        "studio-stems.exe"
    } else {
        "studio-stems"
    }))
}

fn cache(app: &tauri::AppHandle) -> Result<PathBuf, String> {
    Ok(app
        .path()
        .app_cache_dir()
        .map_err(|e| e.to_string())?
        .join("stems"))
}

#[tauri::command]
pub fn stem_options(app: tauri::AppHandle) -> Result<Value, String> {
    let cache = cache(&app)?;
    Ok(json!({
        "available": worker(&app)?.is_file(),
        "windows": cfg!(windows),
        "cuda": cache.join("cuda-1.22.0.whl").is_file(),
        "standard": cache.join("htdemucs.safetensors").is_file(),
        "fine": cache.join("htdemucs_ft.safetensors").is_file(),
        "six": cache.join("htdemucs_6s.safetensors").is_file()
    }))
}

fn io(err: std::io::Error) -> String {
    err.to_string()
}

impl Job {
    fn new(mode: String, device: String, frames: u64) -> Result<Self, String> {
        let parts = match mode.as_str() {
            "vocals" | "fineVocals" | "drums" => 2,
            "four" | "fineFour" => 4,
            "six" => 6,
            _ => return Err("Unknown stem layout".into()),
        };
        if !matches!(device.as_str(), "auto" | "cpu" | "cuda" | "directml")
            || (device == "directml" && !cfg!(windows))
            || !(1..=48000 * 86400u64).contains(&frames)
        {
            return Err("Invalid stem settings".into());
        }
        let dir = tempfile::Builder::new()
            .prefix("studio-stems-")
            .tempdir()
            .map_err(io)?;
        Ok(Self {
            id: SEQUENCE.fetch_add(1, Ordering::Relaxed),
            dir,
            mode,
            device,
            parts,
            bytes: frames * 8,
            written: 0,
            child: None,
            ready: false,
            progress: json!({"stage": "Starting", "fraction": 0}),
            changed: Instant::now(),
        })
    }

    fn write(&mut self, bytes: &[u8]) -> Result<(), String> {
        if self.child.is_some()
            || self.ready
            || bytes.is_empty()
            || bytes.len() > BLOCK
            || bytes.len() % 8 != 0
            || self.written + bytes.len() as u64 > self.bytes
        {
            return Err("Invalid clip data".into());
        }
        OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.dir.path().join("mix.f32"))
            .and_then(|mut f| f.write_all(bytes))
            .map_err(io)?;
        self.written += bytes.len() as u64;
        Ok(())
    }

    fn start(&mut self, binary: PathBuf, cache: PathBuf) -> Result<(), String> {
        if self.child.is_some() || self.ready || self.written != self.bytes {
            return Err("Incomplete or already submitted clip".into());
        }
        let mut cmd = Command::new(binary);
        cmd.current_dir(self.dir.path())
            .arg(&self.mode)
            .arg(&self.device)
            .arg((self.bytes / 8).to_string())
            .env("STUDIO_STEM_CACHE", cache)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x08000000);
        }
        self.child = Some(
            cmd.spawn()
                .map_err(|e| format!("Cannot start Split Stems: {e}"))?,
        );
        self.changed = Instant::now();
        Ok(())
    }

    fn poll(&mut self) -> Result<Value, String> {
        let dir = self.dir.path();
        if let Some(progress) = fs::read(dir.join("progress.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        {
            if progress != self.progress {
                self.changed = Instant::now();
                self.progress = progress;
            }
        }
        let exited = self
            .child
            .as_mut()
            .ok_or("No active split")?
            .try_wait()
            .map_err(io)?;
        if let Some(status) = exited {
            self.child = None;
            if !status.success() {
                return Err(fs::read_to_string(dir.join("failure")).unwrap_or_else(|_| {
                    "The stem worker stopped unexpectedly. Try CPU or a shorter clip.".into()
                }));
            }
            for i in 0..self.parts {
                if fs::metadata(dir.join(format!("part-{i}.f32")))
                    .map_err(io)?
                    .len()
                    != self.bytes
                {
                    return Err("Incomplete stem audio".into());
                }
            }
            self.ready = true;
        } else if self.changed.elapsed() > Duration::from_secs(600) {
            return Err("The split stopped responding. Try CPU or a shorter clip.".into());
        }
        Ok(json!({"done": self.ready, "progress": self.progress}))
    }

    fn read(&self, part: usize, offset: u64, frames: usize) -> Result<Response, String> {
        if !self.ready
            || part >= self.parts
            || !(1..=BLOCK / 8).contains(&frames)
            || offset > self.bytes / 8
            || offset + frames as u64 > self.bytes / 8
        {
            return Err("Invalid stem range".into());
        }
        let mut f = File::open(self.dir.path().join(format!("part-{part}.f32"))).map_err(io)?;
        f.seek(SeekFrom::Start(offset * 8)).map_err(io)?;
        let mut data = vec![0; frames * 8];
        f.read_exact(&mut data).map_err(io)?;
        Ok(Response::new(data))
    }
}

#[tauri::command]
pub fn stem_begin(
    state: State<'_, Stems>,
    mode: String,
    device: String,
    frames: u64,
) -> Result<u32, String> {
    let mut current = state.0.lock().map_err(|_| "Stem worker unavailable")?;
    if current.is_some() {
        return Err("A stem split is already running".into());
    }
    let job = Job::new(mode, device, frames)?;
    let id = job.id;
    *current = Some(job);
    Ok(id)
}

#[tauri::command]
pub fn stem_write(state: State<'_, Stems>, request: Request<'_>) -> Result<(), String> {
    let InvokeBody::Raw(data) = request.body() else {
        return Err("Expected audio".into());
    };
    let (header, bytes) = data.split_at_checked(4).ok_or("Missing job number")?;
    state.with(u32::from_le_bytes(header.try_into().unwrap()), |job| {
        job.write(bytes)
    })
}

#[tauri::command]
pub fn stem_start(app: tauri::AppHandle, state: State<'_, Stems>, id: u32) -> Result<(), String> {
    state.with(id, |job| job.start(worker(&app)?, cache(&app)?))
}

#[tauri::command]
pub fn stem_poll(state: State<'_, Stems>, id: u32) -> Result<Value, String> {
    state.with(id, Job::poll)
}

#[tauri::command]
pub fn stem_read(
    state: State<'_, Stems>,
    id: u32,
    part: usize,
    offset: u64,
    frames: usize,
) -> Result<Response, String> {
    state.with(id, |job| job.read(part, offset, frames))
}

#[tauri::command]
pub fn stem_end(state: State<'_, Stems>, id: u32) -> Result<(), String> {
    let mut current = state.0.lock().map_err(|_| "Stem worker unavailable")?;
    if current.as_ref().is_some_and(|job| job.id == id) {
        current.take();
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn partial_audio_cannot_be_imported() {
        let mut job = Job::new("vocals".into(), "cpu".into(), 2).unwrap();
        job.write(&[0; 8]).unwrap();
        assert!(job.write(&[0; 16]).is_err());
        assert!(job.write(&[1; 7]).is_err());
        assert!(job.read(0, 0, 1).is_err());
        job.write(&[0; 8]).unwrap();
        assert_eq!(job.written, 16);
        assert!(job.write(&[0; 8]).is_err());
        job.ready = true;
        fs::write(job.dir.path().join("part-0.f32"), [0; 16]).unwrap();
        assert!(job.read(0, 0, 2).is_ok());
        assert!(job.read(0, 1, 2).is_err());
        assert!(job.read(0, u64::MAX, 1).is_err());
        assert!(job.read(2, 0, 1).is_err());
    }

    #[test]
    fn cleanup_removes_partial_files() {
        let mut job = Job::new("six".into(), "auto".into(), 128).unwrap();
        let path = job.dir.path().to_owned();
        job.write(&[0; 8]).unwrap();
        drop(job);
        assert!(!path.exists());
    }
}
