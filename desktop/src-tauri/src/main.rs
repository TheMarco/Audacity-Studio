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

#[tauri::command]
fn mcp_enabled() -> bool {
    std::env::args_os().nth(1).is_some_and(|arg| arg == "--mcp")
}

#[tauri::command]
async fn next_request() -> Result<Option<String>, String> {
    if !mcp_enabled() {
        return Ok(None);
    }
    tauri::async_runtime::spawn_blocking(|| {
        let mut line = String::new();
        match std::io::stdin().read_line(&mut line) {
            Ok(0) => Ok(None),
            Ok(_) => Ok(Some(line)),
            Err(e) => Err(e.to_string()),
        }
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
fn send_reply(line: String) -> Result<(), String> {
    if !mcp_enabled() {
        return Err("Start Studio with --mcp to connect an assistant".into());
    }
    let mut out = std::io::stdout().lock();
    writeln!(out, "{line}")
        .and_then(|_| out.flush())
        .map_err(|e| e.to_string())
}

fn main() {
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .invoke_handler(tauri::generate_handler![
            save_document,
            mcp_enabled,
            next_request,
            send_reply
        ])
        .run(tauri::generate_context!())
        .expect("Audacity Studio failed to start");
}
