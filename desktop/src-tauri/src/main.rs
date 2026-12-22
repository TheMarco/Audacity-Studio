#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use std::io::Write;
use tauri::ipc::{InvokeBody, Request};
use tauri_plugin_dialog::DialogExt;

// Keep the native picker and the file operation together. The frontend only
// supplies the audio or project data, never a destination path.
#[tauri::command]
async fn save_document(app: tauri::AppHandle, request: Request<'_>) -> Result<bool, String> {
    let InvokeBody::Raw(bytes) = request.body() else {
        return Err("Expected audio or project bytes".into());
    };
    let (extension, label) = match bytes.get(..4) {
        Some(b"RIFF") => ("wav", "Wave audio"),
        Some(b"ASDP") => ("asdp", "Studio Preview project"),
        _ => return Err("Unknown file format".into()),
    };
    let file = app
        .dialog()
        .file()
        .add_filter(label, &[extension])
        .set_file_name(format!("Studio.{extension}"))
        .blocking_save_file();
    let Some(file) = file else { return Ok(false) };
    let path = file.into_path().map_err(|e| e.to_string())?;
    let parent = path.parent().ok_or("Choose a folder")?;
    let mut tmp = tempfile::NamedTempFile::new_in(parent).map_err(|e| e.to_string())?;
    tmp.write_all(bytes)
        .and_then(|_| tmp.as_file().sync_all())
        .map_err(|e| e.to_string())?;
    tmp.persist(path).map_err(|e| e.to_string())?;
    Ok(true)
}

fn main() {
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .invoke_handler(tauri::generate_handler![save_document])
        .run(tauri::generate_context!())
        .expect("Audacity Studio failed to start");
}
