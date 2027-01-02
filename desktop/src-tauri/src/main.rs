#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod audio;
mod document;
mod engine;
mod providers;
mod recent;
mod stems;
mod updates;
use std::io::Write;
use tauri::ipc::{InvokeBody, Request};
use tauri::Manager;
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
        Some(b"fLaC") => ("flac", "FLAC audio"),
        Some(b"OggS") => ("ogg", "Ogg audio"),
        Some(b"FORM") => ("aiff", "AIFF audio"),
        Some(b"SQLi") if bytes.starts_with(b"SQLite format 3\0") => ("aup3", "Audacity project"),
        _ if bytes.starts_with(b"ID3")
            || bytes.starts_with(&[255, 251])
            || bytes.starts_with(&[255, 250]) =>
        {
            ("mp3", "MP3 audio")
        }
        Some(b"ASDP") => ("asdp", "Audacity Studio project"),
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
    document::save_bytes(path, extension, bytes)?;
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
    neural_hub::check_connection_argument();
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(audio::Audio::default())
        .manage(document::Documents::default())
        .manage(recent::Library::default())
        .manage(stems::Stems::default())
        .manage(updates::Updater::default())
        .manage(providers::Providers::default())
        .invoke_handler(tauri::generate_handler![
            guide_commands::guide_query,
            guide_commands::hub_help,
            audio::audio_devices,
            audio::audio_source,
            audio::audio_part,
            audio::audio_mix_begin,
            audio::audio_mix_read,
            audio::audio_mix_end,
            audio::audio_release,
            audio::audio_start,
            audio::audio_status,
            audio::audio_adjust,
            audio::audio_stop,
            audio::audio_take_read,
            audio::audio_take_release,
            updates::get_update_preferences,
            updates::set_update_preferences,
            updates::check_for_updates,
            updates::prepare_update,
            updates::cancel_update,
            updates::open_update_releases,
            neural_hub::hub_connections,
            hub_audio,
            hub_agent_catalog,
            hub_agent_request,
            providers::provider_request,
            providers::provider_audio,
            engine::engine_available,
            engine::engine_job,
            stems::stem_options,
            stems::audio_models,
            stems::audio_example,
            stems::audio_begin,
            stems::stem_begin,
            stems::stem_write,
            stems::stem_start,
            stems::stem_poll,
            stems::stem_read,
            stems::stem_end,
            recent::recent_files,
            recent::recent_read,
            document::delivery_folder,
            document::document_begin,
            document::document_write,
            document::document_end,
            save_document,
            mcp_enabled,
            next_request,
            send_reply
        ])
        .build(tauri::generate_context!())
        .expect("Audacity Studio failed to start")
        .run(|app, event| {
            match event {
                // Route application-level Quit through the same save/recording
                // guard as the title bar. A cancelled close never reaches Exit.
                tauri::RunEvent::ExitRequested { api, .. } => {
                    if let Some(window) = app.get_webview_window("main") {
                        api.prevent_exit();
                        let _ = window.close();
                    }
                }
                tauri::RunEvent::Exit => {
                    app.state::<stems::Stems>().stop();
                    updates::install_on_exit(app);
                }
                _ => {}
            }
        });
}

mod guide_commands;
mod neural_hub;

#[tauri::command]
async fn hub_audio(window: tauri::WebviewWindow) -> Result<tauri::ipc::Response, String> {
    neural_hub::check(&window)?;
    let d = neural_hub::compose("audio.wav.v1", false).await?;
    tauri::async_runtime::spawn_blocking(move || checked_take(&d))
        .await.map_err(|_| "Could not review the take".to_string())?
}

fn checked_take(d: &serde_json::Value) -> Result<tauri::ipc::Response, String> {
    let path = d["path"].as_str().ok_or("Missing audio")?.to_owned();
    use std::io::Read;
    let mut data = Vec::new();
    std::fs::File::open(path)
        .and_then(|f| f.take(200 * 1024 * 1024 + 1).read_to_end(&mut data))
        .map_err(|_| "Cannot load the received take".to_string())?;
    if data.len() <= 44
        || data.len() > 200 * 1024 * 1024
        || &data[..4] != b"RIFF"
        || &data[8..16] != b"WAVEfmt "
        || data[16..22] != [16, 0, 0, 0, 1, 0]
        || !matches!(data[22..24], [1, 0] | [2, 0])
        || data[34..36] != [16, 0]
        || !(8000..=192000).contains(&u32::from_le_bytes(data[24..28].try_into().unwrap()))
        || data[32..34] != [2 * data[22], 0]
        || (data.len() - 44) % (2 * data[22] as usize) != 0
        || &data[36..40] != b"data"
        || data.len() != 44 + u32::from_le_bytes(data[40..44].try_into().unwrap()) as usize
    {
        return Err("Incomplete or unsupported Hub take".to_string());
    }
    Ok(tauri::ipc::Response::new(data))
}

#[tauri::command]
fn hub_agent_catalog(window: tauri::WebviewWindow) -> Result<Vec<serde_json::Value>, String> {
    neural_hub::check(&window)?;
    if !mcp_enabled() {
        return Ok(Vec::new());
    }
    #[cfg(neural_hub)]
    return Ok(neural_hub::agent_tools());
    #[cfg(not(neural_hub))]
    Ok(Vec::new())
}

#[tauri::command]
async fn hub_agent_request(
    window: tauri::WebviewWindow,
    context: String,
    name: String,
    arguments: serde_json::Value,
) -> Result<tauri::ipc::Response, String> {
    neural_hub::check(&window)?;
    if !mcp_enabled() {
        return Err("The editor was opened without --mcp.".into());
    }
    #[cfg(not(neural_hub))]
    {
        let _ = (context, name, arguments);
        Err("Use the suite installation to connect to Hub.".into())
    }
    #[cfg(neural_hub)]
    tauri::async_runtime::spawn_blocking(move || {
        use neural_hub::AgentReply;
        let job = arguments.get("jobId").cloned();
        match neural_hub::agent_call(&context, &name, arguments)? {
            AgentReply::Data(data) => Ok(tauri::ipc::Response::new(data.to_string())),
            AgentReply::Media(item) => {
                if item["output"]["kind"] != "audio.wav.v1" || item.get("id") != job.as_ref() {
                    return Err("Unexpected Hub take.".into());
                }
                checked_take(&item)
            }
        }
    })
    .await
    .map_err(|_| "Hub request interrupted".to_string())?
}
