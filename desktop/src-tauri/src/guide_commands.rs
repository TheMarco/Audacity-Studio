// SPDX-License-Identifier: GPL-3.0-or-later
// Pinned from Neural Hub. A standalone build needs only the local library.
use serde_json::Value;

const HOST: &[u8] = include_bytes!("../help/host.json");
const BOOK: &[u8] = include_bytes!("../help/book.json");

fn manual(request: Value) -> Result<Value, String> {
    let host: neural_help::Host =
        serde_json::from_slice(HOST).map_err(|_| "Invalid editor guide registry")?;
    if host.version != env!("CARGO_PKG_VERSION") || host.platform != "portable" {
        return Err("The guide does not match this editor.".into());
    }
    let answer = neural_help::manual(HOST, BOOK, request.to_string().as_bytes())?;
    serde_json::from_str(&answer).map_err(|_| "Could not decode the guide".into())
}

#[tauri::command]
pub async fn guide_query(request: Value) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || manual(request))
        .await
        .map_err(|_| "Could not read the guide")?
}

#[tauri::command]
pub async fn hub_help(window: tauri::WebviewWindow, request: Value) -> Result<Value, String> {
    crate::neural_hub::check(&window)?;
    #[cfg(neural_hub)]
    {
        crate::neural_hub::help(request).await
    }
    #[cfg(not(neural_hub))]
    {
        let _ = request;
        Err("This build uses the offline guide.".into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn portable_guide_matches_editor_and_all_topics_open() {
        let menu = manual(serde_json::json!({"catalog":true,"scope":"test"})).unwrap();
        let list = menu["related"].as_array().unwrap();
        assert!(!list.is_empty());
        for topic in list {
            let response = manual(serde_json::json!({
                "scope":"test","topic":topic["id"],"browse":true
            }))
            .unwrap();
            assert_eq!(&response["answer"]["source"], topic);
            assert_eq!(response["answer"]["bookmark"]["index"], 0);
        }
    }
}
