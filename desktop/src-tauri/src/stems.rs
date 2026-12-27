//! One private, cancellable stem, audio edit or model management job.
//! Audio crosses the webview in bounded blocks.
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
    sources: u64,
    written: u64,
    child: Option<Child>,
    download: Option<PathBuf>,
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
        if let Some(file) = self.download.take() {
            let _ = fs::remove_file(file);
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
    let mut options = json!({
        "available": worker(&app)?.is_file(),
        "tools": true,
        "windows": cfg!(windows),
        "cuda": cache.join("cuda-1.22.0.whl").is_file()
    });
    for item in catalog(&cache)? {
        if let Some(key @ ("standard" | "six" | "fine")) = item["id"].as_str() {
            options[key] = json!(item["bytes"] == item["installedBytes"]);
        }
    }
    Ok(options)
}

#[tauri::command]
pub fn audio_models(app: tauri::AppHandle) -> Result<Value, String> {
    Ok(json!(catalog(&cache(&app)?)?))
}

#[tauri::command]
pub fn audio_example(name: String) -> Result<&'static str, String> {
    match name.as_str() {
        "volume" => Ok(include_str!(
            "../../../website/assets/restore/comfyui-volume-test.json"
        )),
        "split" => Ok(include_str!(
            "../../../website/assets/restore/comfyui-split-channels.json"
        )),
        _ => Err("Choose a ComfyUI example.".into()),
    }
}

fn catalog(cache: &std::path::Path) -> Result<Vec<Value>, String> {
    let mut models: Vec<Value> =
        serde_json::from_str(include_str!("../../stems/models.json")).map_err(|e| e.to_string())?;
    for model in &mut models {
        let file = model["file"].as_str().ok_or("Missing model file")?;
        let bytes = fs::metadata(cache.join(file)).ok().map(|info| info.len());
        model["installedBytes"] = json!(bytes);
    }
    Ok(models)
}

fn io(err: std::io::Error) -> String {
    if err.kind() == std::io::ErrorKind::StorageFull {
        return "There isn’t enough temporary disk space. Free some space and try again.".into();
    }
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
        Self::create(mode, device, parts, frames, 1)
    }

    fn audio(mut request: Value) -> Result<Self, String> {
        if !request.is_object() {
            return Err("Invalid audio job".into());
        }
        let action = request["action"].as_str().unwrap_or("process");
        let (frames, sources, parts) = match action {
            "install" | "verify" | "remove" => (0, 0, 0),
            "process" => {
                let channels = request["channels"]
                    .as_array()
                    .ok_or("Missing audio inputs")?;
                let frames = request["frames"].as_u64().ok_or("Missing audio length")?;
                let timing = request["tool"] == "timing";
                let guide = timing && request["anchor"] == "reference";
                let parts = channels.len().saturating_sub(usize::from(guide));
                if !(1..=i32::MAX as u64).contains(&frames)
                    || !(1..=if timing { 16 } else { 1 }).contains(&parts)
                    || channels.iter().any(|c| !matches!(c.as_u64(), Some(1 | 2)))
                {
                    return Err("Invalid audio regions".into());
                }
                let parts = if request["tool"] == "workflow" {
                    let outputs = request
                        .get("outputCount")
                        .map_or(Some(1), Value::as_u64)
                        .filter(|n| (1..=12).contains(n))
                        .ok_or("Choose a workflow with 1–12 audio outputs.")?;
                    if frames > 28_800_000 || frames * outputs > 144_000_000 {
                        return Err("Choose a shorter range for this many ComfyUI tracks.".into());
                    }
                    outputs as usize
                } else {
                    parts
                };
                (frames, channels.len() as u64, parts)
            }
            _ => return Err("Unknown audio tool action".into()),
        };
        request["rate"] = json!(48000);
        request["planar"] = json!(false);
        let data = serde_json::to_vec(&request).map_err(|e| e.to_string())?;
        if data.len() > 4_000_000 {
            return Err("Choose an API workflow under 2 MB".into());
        }
        let job = Self::create("audio".into(), "cpu".into(), parts, frames, sources)?;
        fs::write(job.dir.path().join("lab.json"), data).map_err(io)?;
        Ok(job)
    }

    fn create(
        mode: String,
        device: String,
        parts: usize,
        frames: u64,
        sources: u64,
    ) -> Result<Self, String> {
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
            sources,
            written: 0,
            child: None,
            download: None,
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
            || self.written >= self.bytes * self.sources
            || self.written % self.bytes + bytes.len() as u64 > self.bytes
        {
            return Err("Invalid clip data".into());
        }
        let source = self.written / self.bytes;
        let file = if source == 0 {
            "mix.f32".into()
        } else {
            format!("mix-{source}.f32")
        };
        OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.dir.path().join(file))
            .and_then(|mut f| f.write_all(bytes))
            .map_err(io)?;
        self.written += bytes.len() as u64;
        Ok(())
    }

    fn start(&mut self, binary: PathBuf, cache: PathBuf) -> Result<(), String> {
        if self.child.is_some() || self.ready || self.written != self.bytes * self.sources {
            return Err("Incomplete or already submitted clip".into());
        }
        let mut cmd = Command::new(binary);
        if self.mode == "audio" {
            cmd.arg("--audio-tools");
        } else {
            cmd.arg(&self.mode)
                .arg(&self.device)
                .arg((self.bytes / 8).to_string());
        }
        // A killed worker cannot run its finally block. Give this job a
        // private cache-side staging file we can also remove on cancellation.
        let partial = format!(
            ".{}.partial",
            self.dir.path().file_name().unwrap().to_string_lossy()
        );
        self.download = Some(cache.join(&partial));
        cmd.current_dir(self.dir.path())
            .env("STUDIO_MODEL_PARTIAL", partial)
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
                .map_err(|e| format!("Cannot start the audio worker: {e}"))?,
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
            .ok_or("No active audio job")?
            .try_wait()
            .map_err(io)?;
        if let Some(status) = exited {
            self.child = None;
            if !status.success() {
                let detail = fs::read_to_string(dir.join("failure")).unwrap_or_default();
                if !detail.trim().is_empty() {
                    return Err(detail);
                }
                return Err(if self.mode == "audio" {
                    "Processing stopped unexpectedly. Check available memory and disk space.".into()
                } else {
                    "Separation stopped before all stems were ready. Your original clip is unchanged. Check available memory and temporary disk space, then try again.".into()
                });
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
            let result = if self.mode == "audio" {
                let data = fs::read(dir.join("result.json")).map_err(io)?;
                serde_json::from_slice::<Value>(&data).map_err(|e| e.to_string())?
            } else {
                Value::Null
            };
            self.ready = true;
            return Ok(json!({"done":true,"progress":self.progress,"result":result}));
        } else if self.changed.elapsed() > Duration::from_secs(600) {
            return Err("Processing stopped responding. Try a shorter clip.".into());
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
pub fn audio_begin(state: State<'_, Stems>, settings: Value) -> Result<u32, String> {
    let mut current = state.0.lock().map_err(|_| "Audio worker unavailable")?;
    if current.is_some() {
        return Err("Another audio job is running".into());
    }
    let job = Job::audio(settings)?;
    let id = job.id;
    *current = Some(job);
    Ok(id)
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
        let cache = tempfile::tempdir().unwrap();
        let partial = cache.path().join(".job.partial");
        let other = cache.path().join(".other.partial");
        fs::write(&partial, b"incomplete").unwrap();
        fs::write(&other, b"another job").unwrap();
        job.download = Some(partial.clone());
        job.write(&[0; 8]).unwrap();
        drop(job);
        assert!(!path.exists());
        assert!(!partial.exists());
        assert!(other.exists());
    }

    #[test]
    fn workflow_parts_are_outputs_of_a_single_source() {
        for (name, outputs) in [("volume", 1), ("split", 2)] {
            let doc: Value = serde_json::from_str(audio_example(name.into()).unwrap()).unwrap();
            assert_eq!(
                doc.as_object()
                    .unwrap()
                    .values()
                    .filter(|node| matches!(
                        node["class_type"].as_str(),
                        Some("SaveAudio" | "SaveAudioAdvanced")
                    ))
                    .count(),
                outputs
            );
        }
        let mut settings = json!({"tool":"workflow","channels":[2],"outputCount":6,"frames":2});
        let mut job = Job::audio(settings.clone()).unwrap();
        assert_eq!(job.parts, 6);
        job.write(&[0; 16]).unwrap();
        assert!(job.write(&[0; 16]).is_err());
        for count in [0, 13] {
            settings["outputCount"] = json!(count);
            assert!(Job::audio(settings.clone()).is_err());
        }
        settings["outputCount"] = json!(12);
        settings["frames"] = json!(12_000_001);
        assert!(Job::audio(settings).is_err());
    }

    #[test]
    fn linked_inputs_are_separate_and_guide_has_no_output() {
        let mut job = Job::audio(json!({"tool":"timing","anchor":"reference",
            "channels":[2,1,2],"frames":2}))
        .unwrap();
        assert_eq!(job.parts, 2);
        job.write(&[1; 8]).unwrap();
        assert!(job.write(&[2; 16]).is_err());
        job.write(&[2; 8]).unwrap();
        job.write(&[3; 16]).unwrap();
        job.write(&[4; 16]).unwrap();
        assert_eq!(fs::read(job.dir.path().join("mix-1.f32")).unwrap(), [3; 16]);
        assert_eq!(fs::read(job.dir.path().join("mix-2.f32")).unwrap(), [4; 16]);
        assert!(job.write(&[5; 8]).is_err());
        assert!(Job::audio(
            json!({"tool":"timing","channels":[1],"anchor":"reference","frames":8})
        )
        .is_err());
        let mut check = Job::audio(json!({"action":"verify","model":"speech"})).unwrap();
        assert!(check.write(&[0; 8]).is_err());
    }

    #[test]
    #[ignore = "needs the packaged audio worker"]
    fn packaged_audio_job() {
        let binary = std::env::var_os("STUDIO_TEST_AUDIO_WORKER")
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                PathBuf::from("studio-runtime/stems").join(if cfg!(windows) {
                    "studio-stems.exe"
                } else {
                    "studio-stems"
                })
            })
            .canonicalize()
            .unwrap();
        let mut job = Job::audio(json!({"tool":"repair","channels":[1],"frames":128})).unwrap();
        let mut input = [0.0_f32; 128];
        input[40..52].copy_from_slice(&[
            0.2, 0.5, 0.77, 0.91, 0.97, 0.97, 0.97, 0.97, 0.91, 0.77, 0.5, 0.2,
        ]);
        let bytes: Vec<u8> = input
            .iter()
            .flat_map(|x| x.to_le_bytes().repeat(2))
            .collect();
        job.write(&bytes).unwrap();
        job.start(binary, job.dir.path().join("models")).unwrap();
        let started = Instant::now();
        let report = loop {
            let status = job.poll().unwrap();
            if status["done"] == true {
                break status["result"].clone();
            }
            assert!(
                started.elapsed() < Duration::from_secs(45),
                "Audio helper stalled"
            );
            std::thread::sleep(Duration::from_millis(50));
        };
        assert_eq!(report["frames"], 128);
        assert_eq!(report["repaired"], 1);
        assert_eq!(report["changed"], true);
        assert!(job.read(0, 0, 128).is_ok());
        assert!(job.read(1, 0, 128).is_err());
    }
}
