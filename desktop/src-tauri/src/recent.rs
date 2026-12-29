//! Recent files selected in the native picker. Only stable local identifiers
//! cross back from the webview. Audio is read in bounded chunks.
use serde::{Deserialize, Serialize};
use std::{
    fs::File,
    io::{Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    sync::Mutex,
    time::UNIX_EPOCH,
};
use tauri::{ipc::Response, Manager};
use tauri_plugin_dialog::DialogExt;

#[derive(Default)]
pub struct Library(Mutex<Option<Vec<Entry>>>);
#[derive(Clone, Serialize, Deserialize)]
struct Entry {
    id: u64,
    path: PathBuf,
    pinned: bool,
}
#[derive(Serialize)]
pub struct Info {
    id: u64,
    folder: String,
    name: String,
    project: bool,
    pinned: bool,
    size: Option<u64>,
    modified: String,
}
fn err(e: impl ToString) -> String {
    e.to_string()
}

fn stamp(metadata: &std::fs::Metadata) -> String {
    metadata
        .modified()
        .ok()
        .and_then(|m| m.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos().to_string())
        .unwrap_or_default()
}
fn project(path: &Path) -> bool {
    let ext = path
        .extension()
        .unwrap_or_default()
        .to_string_lossy()
        .to_lowercase();
    matches!(ext.as_str(), "asdp" | "aup3" | "aup4")
}
impl Entry {
    fn info(&self) -> Info {
        let meta = self.path.metadata().ok().filter(|m| m.is_file());
        Info {
            id: self.id,
            folder: self
                .path
                .parent()
                .unwrap_or(Path::new(""))
                .display()
                .to_string(),
            name: self
                .path
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .to_string(),
            project: project(&self.path),
            pinned: self.pinned,
            modified: meta.as_ref().map(stamp).unwrap_or_default(),
            size: meta.map(|m| m.len()),
        }
    }
    fn packet(
        &self,
        modified: &str,
        size: u64,
        offset: u64,
        count: usize,
    ) -> Result<Vec<u8>, String> {
        let mut file = File::open(&self.path).map_err(err)?;
        let meta = file.metadata().map_err(err)?;
        if size != meta.len() || modified != stamp(&meta) || !meta.is_file() {
            return Err("The selected file changed. Choose it again.".into());
        }
        if count > 2 * 1024 * 1024 || offset > size || count as u64 > size - offset {
            return Err("Invalid file range.".into());
        }
        file.seek(SeekFrom::Start(offset)).map_err(err)?;
        let mut bytes = vec![0; count];
        file.read_exact(&mut bytes).map_err(err)?;
        Ok(bytes)
    }
}
fn remember(entries: &mut Vec<Entry>, path: PathBuf, replace: Option<u64>) -> Result<u64, String> {
    let existing = entries.iter().find(|e| e.path == path);
    let previous = replace.and_then(|id| entries.iter().find(|e| e.id == id));
    if replace.is_some() && previous.is_none() {
        return Err("Choose a recent file.".into());
    }
    if previous.is_some_and(|e| project(&e.path) != project(&path)) {
        return Err("Choose the same kind of document.".into());
    }
    let pinned = previous.is_some_and(|e| e.pinned) || existing.is_some_and(|e| e.pinned);
    let id = previous.or(existing).map(|e| e.id).unwrap_or_else(|| {
        let mut id = 1;
        while entries.iter().any(|e| e.id == id) {
            id += 1;
        }
        id
    });
    entries.retain(|e| e.path != path && e.id != id);
    entries.insert(0, Entry { id, path, pinned });
    Ok(id)
}
impl Library {
    fn change<T>(
        &self,
        app: &tauri::AppHandle,
        save: bool,
        action: impl FnOnce(&mut Vec<Entry>) -> Result<T, String>,
    ) -> Result<T, String> {
        let dir = app.path().app_data_dir().map_err(err)?;
        self.change_in(&dir, save, action)
    }

    fn change_in<T>(
        &self,
        dir: &Path,
        save: bool,
        action: impl FnOnce(&mut Vec<Entry>) -> Result<T, String>,
    ) -> Result<T, String> {
        let file = dir.join("recent-files.json");
        let mut state = self.0.lock().map_err(err)?;
        // Chunked media reads use the cache. Mutations always verify the
        // on-disk copy, including changes made after the app started.
        if !save {
            if let Some(current) = state.as_mut() {
                return action(current);
            }
        }
        let failed = |e: String| {
            format!("Could not read recent-files.json. Your recent files and pins were left unchanged. {e}")
        };
        let mut next: Vec<Entry> = match File::open(&file) {
            Ok(input) => serde_json::from_reader(input).map_err(|e| failed(err(e)))?,
            Err(e)
                if e.kind() == std::io::ErrorKind::NotFound && file.symlink_metadata().is_err() =>
            {
                Vec::new()
            }
            Err(e) => return Err(failed(err(e))),
        };
        if !save {
            return action(state.insert(next));
        }
        let result = action(&mut next)?;
        // Keep a complete multi-file selection available through its import.
        let mut unpinned = 0;
        next.retain(|e| {
            if e.pinned {
                return true;
            }
            unpinned += 1;
            unpinned <= 256
        });
        std::fs::create_dir_all(&dir).map_err(err)?;
        let mut temp = tempfile::NamedTempFile::new_in(dir).map_err(err)?;
        temp.write_all(&serde_json::to_vec(&next).map_err(err)?)
            .map_err(err)?;
        temp.persist(file).map_err(err)?;
        *state = Some(next);
        Ok(result)
    }
    pub fn saved(&self, app: &tauri::AppHandle, path: PathBuf) {
        if project(&path) {
            let _ = self.change(app, true, |entries| remember(entries, path, None));
        }
    }
}

#[tauri::command]
pub async fn recent_files(
    app: tauri::AppHandle,
    library: tauri::State<'_, Library>,
    action: String,
    id: Option<u64>,
) -> Result<Vec<Info>, String> {
    let load = action == "choose" || action == "locate";
    let mut picked = vec![];
    if load {
        let picker = app.dialog().file();
        let paths = if action == "locate" {
            picker.blocking_pick_file().map(|f| vec![f])
        } else {
            picker.blocking_pick_files()
        };
        let Some(paths) = paths else {
            return Ok(vec![]);
        };
        if paths.len() > 256 {
            return Err("Choose up to 256 sources.".into());
        }
        for file in paths {
            picked.push(file.into_path().map_err(err)?)
        }
    }
    let result = library.change(&app, action != "list" && action != "reveal", |entries| {
        if load {
            let mut added = vec![];
            for path in picked {
                remember(entries, path, if action == "locate" { id } else { None })?;
                added.push(entries[0].clone());
            }
            return Ok(added);
        }
        match action.as_str() {
            "clear" => entries.retain(|e| e.pinned),
            "list" => {}
            other => {
                let i = entries
                    .iter()
                    .position(|e| Some(e.id) == id)
                    .ok_or("No recent file selected")?;
                match other {
                    "pin" => entries[i].pinned = !entries[i].pinned,
                    "remove" => {
                        entries.remove(i);
                    }
                    "reveal" => {
                        open::that(entries[i].path.parent().ok_or("Folder is unavailable.")?)
                            .map_err(err)?;
                        return Ok(vec![]);
                    }
                    "open" => {
                        let item = entries.remove(i);
                        entries.insert(0, item.clone());
                        return Ok(vec![item]);
                    }
                    _ => return Err("Unknown recent file action".into()),
                }
            }
        }
        Ok(entries.clone())
    })?;
    Ok(result.iter().map(Entry::info).collect())
}

#[tauri::command]
pub async fn recent_read(
    app: tauri::AppHandle,
    library: tauri::State<'_, Library>,
    id: u64,
    modified: String,
    size: u64,
    offset: u64,
    count: usize,
) -> Result<Response, String> {
    let entry = library.change(&app, false, |entries| {
        entries
            .iter()
            .find(|e| e.id == id)
            .cloned()
            .ok_or("Choose this source again.".into())
    })?;
    Ok(Response::new(entry.packet(&modified, size, offset, count)?))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn unreadable_recents_survive_save_and_retry() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("recent-files.json");
        let library = Library::default();
        library
            .change_in(dir.path(), true, |entries| {
                remember(entries, dir.path().join("Episode.asdp"), None)?;
                entries[0].pinned = true;
                Ok(())
            })
            .unwrap();
        let saved = std::fs::read(&file).unwrap();
        std::fs::write(&file, b"[truncated").unwrap();
        for active in [&library, &Library::default()] {
            assert!(active
                .change_in(dir.path(), true, |items| remember(
                    items,
                    dir.path().join("Dub.wav"),
                    None
                ))
                .is_err());
            assert_eq!(std::fs::read(&file).unwrap(), b"[truncated");
        }
        std::fs::write(&file, saved).unwrap();
        library
            .change_in(dir.path(), true, |entries| {
                remember(entries, dir.path().join("Dub.wav"), None)
            })
            .unwrap();
        let reopened: Vec<Entry> = serde_json::from_slice(&std::fs::read(file).unwrap()).unwrap();
        assert_eq!(reopened.len(), 2);
        assert!(reopened[1].pinned);
        assert!(reopened[1].path.ends_with("Episode.asdp"));
    }

    #[test]
    fn duplicate_names_pin_and_locate_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let mut entries = Vec::new();
        let id = remember(&mut entries, dir.path().join("first/Session.asdp"), None).unwrap();
        entries[0].pinned = true;
        remember(&mut entries, dir.path().join("second/Session.asdp"), None).unwrap();
        let mut saved: Vec<Entry> =
            serde_json::from_slice(&serde_json::to_vec(&entries).unwrap()).unwrap();
        assert_eq!(saved.len(), 2);
        assert!(remember(&mut saved, dir.path().join("f.wav"), Some(id)).is_err());
        let file = dir.path().join("Session.asdp");
        std::fs::write(&file, b"abcdefgh").unwrap();
        assert_eq!(remember(&mut saved, file.clone(), Some(id)).unwrap(), id);
        assert!(saved[0].pinned);
        let info = saved[0].info();
        assert_eq!(saved[0].packet(&info.modified, 8, 3, 4).unwrap(), b"defg");
        std::fs::write(&file, b"abc").unwrap();
        assert!(saved[0].packet(&info.modified, 8, 0, 1).is_err());
    }
}
