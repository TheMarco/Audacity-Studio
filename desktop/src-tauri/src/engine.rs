//! Binary requests avoid converting every audio sample into a JSON number.
//! A job owns its process and private directory. Only the host chooses paths.
use serde_json::Value;
use std::{
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};
use tauri::{
    ipc::{InvokeBody, Request, Response},
    Manager,
};

fn worker(app: &tauri::AppHandle) -> Result<PathBuf, String> {
    #[cfg(debug_assertions)]
    if let Some(p) = std::env::var_os("STUDIO_DEV_ENGINE") {
        return Ok(PathBuf::from(p));
    }
    let dir = app.path().resource_dir().map_err(|e| e.to_string())?;
    Ok(dir.join("engine").join(if cfg!(windows) {
        "studio-engine.exe"
    } else {
        "studio-engine"
    }))
}

#[tauri::command]
pub fn engine_available(app: tauri::AppHandle) -> bool {
    worker(&app).is_ok_and(|p| p.is_file())
}

fn io(e: std::io::Error) -> String {
    e.to_string()
}

fn execute(binary: &Path, bytes: &[u8]) -> Result<Vec<u8>, String> {
    let len = u32::from_le_bytes(
        bytes
            .get(..4)
            .ok_or("Missing job header")?
            .try_into()
            .unwrap(),
    ) as usize;
    let mut info: Value = serde_json::from_slice(bytes.get(4..4 + len).ok_or("Incomplete job")?)
        .map_err(|_| "Invalid job")?;
    let sizes = info
        .as_object_mut()
        .and_then(|v| v.remove("sizes"))
        .ok_or("Missing file sizes")?;
    let parts = sizes.as_array().ok_or("Invalid file sizes")?;
    let op = info["op"].as_str().ok_or("Missing operation")?;
    let ext = info["extension"].as_str().unwrap_or("wav");
    if !matches!(
        ext,
        "wav"
            | "flac"
            | "aiff"
            | "aif"
            | "mp3"
            | "mp2"
            | "opus"
            | "ogg"
            | "oga"
            | "wv"
            | "m4a"
            | "mp4"
            | "aac"
            | "wma"
            | "caf"
            | "au"
            | "w64"
            | "aup3"
            | "aup4"
    ) {
        return Err("Unsupported source format".into());
    }
    let multi = op == "save" && info["tracks"].is_array();
    let expected = if multi {
        info["tracks"].as_array().unwrap().len()
    } else if op == "denoise" {
        2
    } else if matches!(op, "effects" | "parameters" | "formats") {
        0
    } else {
        1
    };
    if parts.len() != expected || (multi && expected == 0) {
        return Err("Wrong number of audio files".into());
    }
    let temp = tempfile::Builder::new()
        .prefix("studio-job-")
        .tempdir()
        .map_err(io)?;
    let dir = temp.path();
    let mut source = &bytes[4 + len..];
    for (idx, size) in parts.iter().enumerate() {
        if multi && info["tracks"][idx]["empty"] == true && size.as_u64() == Some(0) {
            continue;
        }
        let n = size
            .as_u64()
            .filter(|&n| n > 0 && n <= source.len() as u64)
            .ok_or("Incomplete audio")? as usize;
        let leaf = if op == "review" {
            "input.f32".to_owned()
        } else if multi {
            format!("track-{idx}.wav")
        } else if op == "denoise" && idx == 1 {
            "noise.wav".to_owned()
        } else {
            format!("input.{ext}")
        };
        fs::write(dir.join(leaf), &source[..n]).map_err(io)?;
        source = &source[n..];
    }
    if !source.is_empty() {
        return Err("Unexpected trailing audio".into());
    }
    fs::write(dir.join("request.json"), info.to_string()).map_err(io)?;
    let mut cmd = Command::new(binary);
    cmd.current_dir(dir)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x08000000);
    }
    // Do not let the enclosing AppImage's unrelated libraries shadow AU3's.
    #[cfg(target_os = "linux")]
    cmd.env_remove("LD_LIBRARY_PATH");
    let mut child = cmd
        .spawn()
        .map_err(|e| format!("Cannot start the audio engine: {e}"))?;
    let deadline = Instant::now() + Duration::from_secs(600);
    loop {
        match child.try_wait().map_err(io)? {
            Some(status) if !status.success() => {
                return Err(
                    fs::read_to_string(dir.join("error.txt")).unwrap_or_else(|_| {
                        format!("Audio engine stopped ({status}). The original audio is unchanged.")
                    }),
                )
            }
            Some(_) => break,
            None if Instant::now() >= deadline => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("The audio engine took too long to respond".into());
            }
            None => std::thread::sleep(Duration::from_millis(25)),
        }
    }
    let report = fs::read(dir.join("response.json")).map_err(io)?;
    let mut output = Vec::new();
    output.extend_from_slice(&(report.len() as u32).to_le_bytes());
    output.extend_from_slice(&report);
    let mut add = |name: String| -> Result<(), String> {
        let mut file = fs::File::open(dir.join(name)).map_err(io)?;
        let size = file.metadata().map_err(io)?.len();
        if size == 0 || size + output.len() as u64 > 1024 * 1024 * 1024 {
            return Err("This render exceeds the desktop memory limit".into());
        }
        output.write_all(&(size as u32).to_le_bytes()).map_err(io)?;
        file.read_to_end(&mut output).map_err(io)?;
        Ok(())
    };
    match op {
        "project" | "import" => {
            let result: Value =
                serde_json::from_slice(&report).map_err(|_| "Invalid project data")?;
            let tracks = result["tracks"].as_array().ok_or("Missing tracks")?;
            for (i, track) in tracks.iter().enumerate() {
                if track["empty"] != true {
                    add(format!("track-{i}.wav"))?;
                }
            }
        }
        "convert" | "effect" | "denoise" => {
            let format = info["format"]
                .as_str()
                .unwrap_or("WAV")
                .to_ascii_lowercase();
            if !matches!(
                format.as_str(),
                "wav" | "flac" | "mp3" | "ogg" | "opus" | "mp2" | "aiff" | "wavpack"
            ) {
                return Err("Unsupported format".into());
            }
            add(format!("output.{format}"))?;
        }
        "match" => {
            let result: Value =
                serde_json::from_slice(&report).map_err(|_| "Invalid measurement")?;
            if result["written"].as_bool() == Some(true) {
                add("output.wav".into())?;
            }
        }
        "review" if !matches!(info["action"].as_str(), Some("scan" | "fit")) => add("output.f32".into())?,
        "save" => add("output.aup3".into())?,
        _ => (),
    }
    Ok(output)
}

#[tauri::command]
pub async fn engine_job(app: tauri::AppHandle, request: Request<'_>) -> Result<Response, String> {
    let InvokeBody::Raw(bytes) = request.body() else {
        return Err("Expected an audio job".into());
    };
    let binary = worker(&app)?;
    let bytes = bytes.clone();
    tauri::async_runtime::spawn_blocking(move || execute(&binary, &bytes).map(Response::new))
        .await
        .map_err(|e| e.to_string())?
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn incomplete_input_never_runs_worker() {
        let mut data = vec![0; 4];
        let json = br#"{"op":"effect","sizes":[1024]}"#;
        data[..4].copy_from_slice(&(json.len() as u32).to_le_bytes());
        data.extend_from_slice(json);
        assert_eq!(
            execute(Path::new("missing"), &data).unwrap_err(),
            "Incomplete audio"
        );
    }
}
