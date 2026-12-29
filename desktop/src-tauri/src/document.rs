// Single in-flight Save/Export. Keep the destination untouched until the last
// chunk is acknowledged, even for a failed render halfway through a stem set.
use sha2::{Digest, Sha256};
use std::{
    io::Write,
    path::{Path, PathBuf},
    sync::Mutex,
};
use tauri::ipc::{InvokeBody, Request};
use tauri_plugin_dialog::DialogExt;

#[derive(Default)]
pub struct Documents(Mutex<Option<Pending>>, Mutex<Option<PathBuf>>);

#[tauri::command]
pub async fn delivery_folder(
    app: tauri::AppHandle,
    docs: tauri::State<'_, Documents>,
    close: bool,
) -> Result<Option<String>, String> {
    let folder = if close {
        None
    } else {
        let Some(folder) = app.dialog().file().blocking_pick_folder() else {
            return Ok(None);
        };
        Some(folder.into_path().map_err(err)?)
    };
    let label = folder.as_ref().map(|d| d.display().to_string());
    *docs.1.lock().map_err(err)? = folder;
    Ok(label)
}

fn queue_file(folder: &Path, name: &str, ext: &str, size: Option<u64>) -> Result<Pending, String> {
    if name.contains(['/', '\\', ':'])
        || !name.ends_with(&format!(".{ext}"))
        || name.len() > 220
        || name.trim().is_empty()
    {
        return Err("Check the output filename.".into());
    }
    let mut pending = Pending::new(folder.join(name), size)?;
    pending.verify = Some(Sha256::new());
    if pending.original.is_some() {
        return Err("File already exists. Change the name or choose another folder.".into());
    }
    Ok(pending)
}
struct Pending {
    file: tempfile::NamedTempFile,
    path: PathBuf,
    original: Option<Version>,
    expected: Option<u64>,
    written: u64,
    verify: Option<Sha256>,
}
fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}

// The chooser authorized replacing this version of the destination. A long
// project save or mix can outlast a competing save or a cloud sync.
#[derive(PartialEq)]
struct Version {
    size: u64,
    modified: std::time::SystemTime,
    #[cfg(unix)]
    identity: (u64, u64, i64, i64),
    #[cfg(windows)]
    created: u64,
}
fn destination(path: &Path) -> Result<Option<Version>, String> {
    if path
        .extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("aup3") || ext.eq_ignore_ascii_case("aup4"))
    {
        // The database and its live journal must never belong to different
        // sessions. Match reserveProject in the native editor.
        let file = path.file_name().unwrap().to_string_lossy();
        let base = if file.len() > 230 {
            format!("{:x}", Sha256::digest(file.as_bytes()))
        } else {
            file.into_owned()
        };
        let lock = path.with_file_name(format!(".{base}.studio-lock"));
        let busy = "This Audacity project may be open or need recovery. Save under a new name.";
        if lock.try_exists().map_err(err)? {
            return Err(busy.into());
        }
        for suffix in ["-wal", "-shm", "-journal"] {
            let mut sidecar = path.as_os_str().to_owned();
            sidecar.push(suffix);
            if Path::new(&sidecar).try_exists().map_err(err)? {
                return Err(busy.into());
            }
        }
    }
    let meta = match path.symlink_metadata() {
        Ok(meta) if meta.is_file() => meta,
        Ok(_) => return Err("Choose a regular file or a new name.".into()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(err(e)),
    };
    #[cfg(unix)]
    use std::os::unix::fs::MetadataExt;
    #[cfg(windows)]
    use std::os::windows::fs::MetadataExt;
    Ok(Some(Version {
        size: meta.len(),
        modified: meta.modified().map_err(err)?,
        #[cfg(unix)]
        identity: (meta.dev(), meta.ino(), meta.ctime(), meta.ctime_nsec()),
        #[cfg(windows)]
        created: meta.creation_time(),
    }))
}

pub fn save_bytes(path: PathBuf, extension: &str, bytes: &[u8]) -> Result<(), String> {
    let mut pending = Pending::picked(path, extension, Some(bytes.len() as u64))?;
    pending.append(bytes)?;
    pending.finish()
}
impl Pending {
    fn picked(mut path: PathBuf, extension: &str, expected: Option<u64>) -> Result<Self, String> {
        // GTK accepts a name with no extension even with a type filter.
        // Preserve dots in names like "Podcast v1.2" and never replace a
        // file the user didn't select in the native overwrite dialog.
        let matched = path.extension().is_some_and(|ext| {
            ext.eq_ignore_ascii_case(extension)
                || (extension == "aiff" && ext.eq_ignore_ascii_case("aif"))
                || (extension == "wav" && ext.eq_ignore_ascii_case("wave"))
        });
        if !matched && !path.add_extension(extension) {
            return Err("Choose a file name.".into());
        }
        let pending = Self::new(path, expected)?;
        if !matched && pending.original.is_some() {
            return Err(format!("A file with the .{extension} extension already exists. Select it explicitly to replace it or choose a new name."));
        }
        Ok(pending)
    }
    fn new(path: PathBuf, expected: Option<u64>) -> Result<Self, String> {
        let original = destination(&path)?;
        let parent = path.parent().ok_or("Choose a folder")?;
        let file = tempfile::NamedTempFile::new_in(parent).map_err(err)?;
        Ok(Self {
            file,
            path,
            original,
            expected,
            written: 0,
            verify: None,
        })
    }
    fn append(&mut self, bytes: &[u8]) -> Result<(), String> {
        let n = self.written + bytes.len() as u64;
        if self.expected.is_some_and(|size| n > size) {
            return Err("Too many bytes in save".into());
        }
        self.file.write_all(bytes).map_err(err)?;
        if let Some(hash) = &mut self.verify {
            hash.update(bytes);
        }
        self.written = n;
        Ok(())
    }
    fn finish(self) -> Result<(), String> {
        if self.written == 0 || self.expected.is_some_and(|size| size != self.written) {
            return Err("Incomplete save. The original file is unchanged.".into());
        }
        self.file.as_file().sync_all().map_err(err)?;
        if let Some(expected) = self.verify {
            let mut actual = Sha256::new();
            std::io::copy(&mut self.file.reopen().map_err(err)?, &mut actual).map_err(err)?;
            if actual.finalize() != expected.finalize() {
                return Err("The saved copy did not match the rendered audio.".into());
            }
        }
        if destination(&self.path)? != self.original {
            return Err(
                "The destination changed during saving. Choose a new name and try again.".into(),
            );
        }
        if self.original.is_some() {
            self.file.persist(self.path).map_err(err)?;
        } else {
            self.file.persist_noclobber(self.path).map_err(err)?;
        }
        Ok(())
    }
}
#[tauri::command]
pub async fn document_begin(
    app: tauri::AppHandle,
    docs: tauri::State<'_, Documents>,
    kind: String,
    size: Option<u64>,
    suggested_name: Option<String>,
    queued: Option<bool>,
) -> Result<bool, String> {
    let (label, name, ext) = match kind.as_str() {
        "asdp" => ("Audacity Studio project", "Studio.asdp", "asdp"),
        "zip" => ("Zipped WAV stems", "Stems.zip", "zip"),
        "wav" => ("Wave audio", "Studio.wav", "wav"),
        "csv" => ("CSV report", "Report.csv", "csv"),
        "mp3" => ("MP3 audio", "Studio.mp3", "mp3"),
        "flac" => ("FLAC audio", "Studio.flac", "flac"),
        "webm" => ("WebM recording", "Recording.webm", "webm"),
        "m4a" => ("MPEG-4 recording", "Recording.m4a", "m4a"),
        "ogg" => ("Ogg recording", "Recording.ogg", "ogg"),
        _ => return Err("Unknown file format".into()),
    };
    if queued == Some(true) {
        let mut slot = docs.0.lock().map_err(err)?;
        if slot.is_some() {
            return Err("Another export is in progress".into());
        }
        let dir = docs.1.lock().map_err(err)?;
        let folder = dir.as_ref().ok_or("Choose a destination for the queue.")?;
        *slot = Some(queue_file(
            folder,
            suggested_name.as_deref().unwrap_or(name),
            ext,
            size,
        )?);
        return Ok(true);
    }
    let Some(file) = app
        .dialog()
        .file()
        .add_filter(label, &[ext])
        .set_file_name(
            suggested_name
                .as_deref()
                .filter(|n| {
                    !n.contains(['/', '\\', ':'])
                        && n.ends_with(&format!(".{ext}"))
                        && n.len() <= 220
                })
                .unwrap_or(name),
        )
        .blocking_save_file()
    else {
        return Ok(false);
    };
    let mut slot = docs.0.lock().map_err(err)?;
    if slot.is_some() {
        return Err("Another export is in progress".into());
    }
    *slot = Some(Pending::picked(file.into_path().map_err(err)?, ext, size)?);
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
pub async fn document_end(
    app: tauri::AppHandle,
    library: tauri::State<'_, crate::recent::Library>,
    docs: tauri::State<'_, Documents>,
    commit: bool,
) -> Result<(), String> {
    let slot = docs.0.lock().map_err(err)?.take();
    if commit {
        let pending = slot.ok_or("No active save")?;
        let path = pending.path.clone();
        tauri::async_runtime::spawn_blocking(move || pending.finish())
            .await
            .map_err(err)??;
        library.saved(&app, path);
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn queue_leaves_existing_outputs_intact() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path();
        let mut first = queue_file(path, "Mix.wav", "wav", Some(3)).unwrap();
        first.append(b"one").unwrap();
        first.finish().unwrap();
        assert!(queue_file(path, "Mix.wav", "wav", None).is_err());
        assert!(queue_file(path, "bad/path.wav", "wav", None).is_err());
        assert_eq!(std::fs::read(path.join("Mix.wav")).unwrap(), b"one");
    }
    #[test]
    fn picker_preserves_names_and_does_not_grant_replacement_by_adding_an_extension() {
        let tmp = tempfile::tempdir().unwrap();
        let bare = tmp.path().join("Interview 7");
        let project = bare.with_extension("asdp");
        std::fs::write(&bare, b"old").unwrap();
        save_bytes(bare.clone(), "asdp", b"first").unwrap();
        assert_eq!(std::fs::read(&bare).unwrap(), b"old");
        assert!(save_bytes(bare, "asdp", b"second").is_err());
        assert_eq!(std::fs::read(&project).unwrap(), b"first");
        save_bytes(project.clone(), "asdp", b"selected").unwrap();
        assert_eq!(std::fs::read(project).unwrap(), b"selected");
        for (name, ext, expected) in [
            ("Mix v1.2", "wav", "Mix v1.2.wav"),
            ("Voice.AIF", "aiff", "Voice.AIF"),
            ("Drums.WAV", "wav", "Drums.WAV"),
            ("Concert.flac", "aup3", "Concert.flac.aup3"),
        ] {
            let p = Pending::picked(tmp.path().join(name), ext, None).unwrap();
            assert_eq!(p.path, tmp.path().join(expected));
        }
    }
    #[test]
    fn concurrent_changes_survive_long_renders() {
        for change in ["create", "replace", "edit", "remove"] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join("Mix 01.wav");
            if change != "create" {
                std::fs::write(&path, b"original").unwrap();
            }
            let mut render = Pending::new(path.clone(), None).unwrap();
            render.append(b"render").unwrap();
            match change {
                "remove" => std::fs::remove_file(&path).unwrap(),
                "replace" => {
                    let mut other = tempfile::NamedTempFile::new_in(dir.path()).unwrap();
                    other.write_all(b"new take").unwrap();
                    other.persist(&path).unwrap();
                }
                _ => std::fs::write(&path, b"new master").unwrap(),
            }
            let before = std::fs::read(&path).ok();
            assert!(render.finish().is_err(), "{change}");
            assert_eq!(std::fs::read(&path).ok(), before);
            assert_eq!(
                dir.path().read_dir().unwrap().count(),
                usize::from(before.is_some())
            );
            let mut retry = Pending::new(path.clone(), None).unwrap();
            retry.append(b"retry").unwrap();
            retry.finish().unwrap();
            assert_eq!(std::fs::read(path).unwrap(), b"retry");
        }
    }
    #[test]
    fn do_not_export_over_a_live_audacity_database() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("Interview.AUP3");
        std::fs::write(&path, b"session").unwrap();
        for sidecar in [
            "Interview.AUP3-wal",
            "Interview.AUP3-shm",
            ".Interview.AUP3.studio-lock",
        ] {
            let mut export = Pending::new(path.clone(), None).unwrap();
            export.append(b"new session").unwrap();
            let active = dir.path().join(sidecar);
            std::fs::write(&active, b"active").unwrap();
            assert!(export.finish().is_err(), "{sidecar}");
            assert_eq!(std::fs::read(&path).unwrap(), b"session");
            assert!(Pending::new(path.clone(), None).is_err());
            std::fs::remove_file(active).unwrap();
        }
    }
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
