// Single in-flight Save/Export. Keep the destination untouched until the last
// chunk is acknowledged, even for a failed render halfway through a stem set.
use std::{io::Write, path::PathBuf, sync::Mutex};
use tauri::ipc::{InvokeBody, Request};
use tauri_plugin_dialog::DialogExt;

#[derive(Default)]
pub struct Documents(Mutex<Option<Pending>>);
struct Pending {
    file: tempfile::NamedTempFile,
    path: PathBuf,
    expected: Option<u64>,
    written: u64,
}
fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}
impl Pending {
    fn new(path: PathBuf, expected: Option<u64>) -> Result<Self, String> {
        let parent = path.parent().ok_or("Choose a folder")?;
        let file = tempfile::NamedTempFile::new_in(parent).map_err(err)?;
        Ok(Self {
            file,
            path,
            expected,
            written: 0,
        })
    }
    fn append(&mut self, bytes: &[u8]) -> Result<(), String> {
        let n = self.written + bytes.len() as u64;
        if self.expected.is_some_and(|size| n > size) {
            return Err("Too many bytes in save".into());
        }
        self.file.write_all(bytes).map_err(err)?;
        self.written = n;
        Ok(())
    }
    fn finish(self) -> Result<(), String> {
        if self.written == 0 || self.expected.is_some_and(|size| size != self.written) {
            return Err("Incomplete save. The original file is unchanged.".into());
        }
        self.file.as_file().sync_all().map_err(err)?;
        self.file.persist(self.path).map_err(err)?;
        Ok(())
    }
}
#[tauri::command]
pub async fn document_begin(
    app: tauri::AppHandle,
    docs: tauri::State<'_, Documents>,
    kind: String,
    size: Option<u64>,
) -> Result<bool, String> {
    let (label, name, ext) = match kind.as_str() {
        "asdp" => ("Studio Preview project", "Studio.asdp", "asdp"),
        "zip" => ("Zipped WAV stems", "Stems.zip", "zip"),
        "wav" => ("Wave audio", "Studio.wav", "wav"),
        _ => return Err("Unknown file format".into()),
    };
    let Some(file) = app
        .dialog()
        .file()
        .add_filter(label, &[ext])
        .set_file_name(name)
        .blocking_save_file()
    else {
        return Ok(false);
    };
    let mut slot = docs.0.lock().map_err(err)?;
    if slot.is_some() {
        return Err("Another export is in progress".into());
    }
    *slot = Some(Pending::new(file.into_path().map_err(err)?, size)?);
    Ok(true)
}
#[tauri::command]
pub async fn document_write(
    docs: tauri::State<'_, Documents>,
    request: Request<'_>,
) -> Result<(), String> {
    let InvokeBody::Raw(bytes) = request.body() else {
        return Err("Expected document data".into());
    };
    docs.0
        .lock()
        .map_err(err)?
        .as_mut()
        .ok_or("No active save")?
        .append(bytes)
}
#[tauri::command]
pub async fn document_end(docs: tauri::State<'_, Documents>, commit: bool) -> Result<(), String> {
    let slot = docs.0.lock().map_err(err)?.take();
    if commit {
        let pending = slot.ok_or("No active save")?;
        tauri::async_runtime::spawn_blocking(move || pending.finish())
            .await
            .map_err(err)??;
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn interrupted_short_and_complete_saves() {
        let tmp = tempfile::tempdir().unwrap();
        let dest = tmp.path().join("Voices.asdp");
        std::fs::write(&dest, b"saved").unwrap();
        for abort in [true, false] {
            let mut p = Pending::new(dest.clone(), Some(9)).unwrap();
            p.append(b"ASDP").unwrap();
            assert!(p.append(b"too long").is_err());
            if abort {
                drop(p)
            } else {
                assert!(p.finish().is_err())
            }
            assert_eq!(std::fs::read(&dest).unwrap(), b"saved");
        }
        let mut p = Pending::new(dest.clone(), Some(9)).unwrap();
        p.append(b"ASDP").unwrap();
        p.append(b"audio").unwrap();
        p.finish().unwrap();
        assert_eq!(std::fs::read(dest).unwrap(), b"ASDPaudio");
        assert_eq!(tmp.path().read_dir().unwrap().count(), 1);
    }
}
