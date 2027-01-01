// Local release SDK supplied by the build. Never load libraries from projects or PATH.
#[cfg(neural_hub)]
include!(env!("HUB_BRIDGE"));

#[cfg(not(neural_hub))]
pub async fn compose(_: &'static str, _: bool) -> Result<serde_json::Value, String> {
    Err("Install a Neural Hub enabled build of this editor to continue.".into())
}

pub fn check(window: &tauri::WebviewWindow) -> Result<(), String> {
    let url = window.url().map_err(|_| "Untrusted window")?;
    if window.label() == "main" && matches!((url.scheme(), url.host_str()),
        ("tauri", Some("localhost")) | ("http" | "https", Some("tauri.localhost"))) {
        Ok(())
    } else {
        Err("Neural Hub requires the bundled editor window.".into())
    }
}

/// Only an editor window bundled with this application may open Connections.
#[tauri::command]
pub async fn hub_connections(window: tauri::WebviewWindow) -> Result<(), String> {
    check(&window)?;
    #[cfg(neural_hub)]
    {
        unsafe extern "C" {
            fn hub_open_connections() -> bool;
        }
        if tauri::async_runtime::spawn_blocking(|| unsafe { hub_open_connections() })
            .await
            .unwrap_or(false)
        {
            return Ok(());
        }
    }
    Err("Install Neural Hub and the matching suite edition of this editor to manage connections.".into())
}

/// A read-only connectivity diagnostic. It asks the enrolled broker for help
/// availability without starting the editor, activating AI, or opening a file.
pub fn check_connection_argument() {
    let mut arguments = std::env::args_os().skip(1);
    if arguments.next().as_deref() != Some(std::ffi::OsStr::new("--check-neural-hub"))
        || arguments.next().is_some()
    {
        return;
    }
    #[cfg(neural_hub)]
    {
        let response = tauri::async_runtime::block_on(help(serde_json::json!({"action":"status"})));
        if response.is_ok_and(|s| s["enabled"].is_boolean() && s["ready"].is_boolean()) {
            std::process::exit(0);
        }
    }
    eprintln!("Neural Hub is unavailable or this editor is not enrolled.");
    std::process::exit(1);
}
