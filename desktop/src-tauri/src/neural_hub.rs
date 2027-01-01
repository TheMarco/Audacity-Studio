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
