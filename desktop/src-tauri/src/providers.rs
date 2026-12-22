//! Remote MCP client. Connections are independent of Studio's local --mcp
//! server. Sign-in stays in the system browser and lasts for this app session.
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ring::rand::{SecureRandom, SystemRandom};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    io::{BufRead, BufReader, Read, Write},
    net::TcpListener,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tauri::{ipc::Response, State, Url};
use ureq::{Agent, AgentBuilder, Response as Http};

const V: &str = "2025-06-18";
const CLIENT: &str =
    "https://cdn.jsdelivr.net/gh/TheMarco/Audacity-Studio@main/swiftui/oauth/client.json";
type Result<T> = std::result::Result<T, String>;
fn endpoint(id: &str) -> Result<Url> {
    let uri = match id {
        "suno" => "https://api.suno.com/mcp",
        "elevenlabs" => "https://api.elevenlabs.io/v1/mcp",
        "scenario" => "https://mcp.scenario.com/mcp",
        "fal" => "https://mcp.fal.ai/mcp-relay",
        url => url,
    };
    https(uri)
}
fn https(s: &str) -> Result<Url> {
    Url::parse(s)
        .ok()
        .filter(|u| {
            u.scheme() == "https"
                && u.has_host()
                && u.username().is_empty()
                && u.password().is_none()
                && u.fragment().is_none()
        })
        .ok_or("Choose a valid HTTPS service address".into())
}
fn client() -> Agent {
    AgentBuilder::new()
        .https_only(true)
        .redirects(0)
        .timeout_connect(Duration::from_secs(15))
        .timeout(Duration::from_secs(120))
        .build()
}
fn http(e: ureq::Error) -> String {
    match e {
        ureq::Error::Status(401 | 403, _) => "Sign in to the provider to continue.".into(),
        ureq::Error::Status(402, _) => {
            "The provider requires more credits. No purchase was made.".into()
        }
        ureq::Error::Status(code, _) => format!("The provider returned HTTP {code}."),
        _ => "Could not reach the provider. Check your connection.".into(),
    }
}
fn read_json(response: Http) -> Result<Value> {
    serde_json::from_reader(response.into_reader().take(32 * 1024 * 1024))
        .map_err(|_| "Could not read the provider response".into())
}
fn metadata(agent: &Agent, url: &str) -> Option<Value> {
    let uri = https(url).ok()?;
    read_json(
        agent
            .get(uri.as_str())
            .timeout(Duration::from_secs(10))
            .call()
            .ok()?,
    )
    .ok()
}
fn random() -> Result<String> {
    let mut bytes = [0; 32];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| "Could not start sign-in")?;
    Ok(URL_SAFE_NO_PAD.encode(bytes))
}
fn callback(listener: TcpListener, state: &str) -> Result<String> {
    listener
        .set_nonblocking(true)
        .map_err(|_| "Cannot listen for sign-in")?;
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(150) {
        let Ok((mut stream, _)) = listener.accept() else {
            std::thread::sleep(Duration::from_millis(100));
            continue;
        };
        let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
        let _ = stream.set_nonblocking(false);
        let mut line = String::new();
        if BufReader::new((&mut stream).take(16384))
            .read_line(&mut line)
            .is_err()
        {
            continue;
        }
        let Some(path) = line
            .strip_prefix("GET ")
            .and_then(|l| l.split_whitespace().next())
            .filter(|p| p.starts_with("/callback?"))
        else {
            continue;
        };
        let Ok(url) = Url::parse(&format!("http://127.0.0.1{path}")) else {
            continue;
        };
        let pairs = url.query_pairs().collect::<HashMap<_, _>>();
        if pairs.get("state").map(|s| s.as_ref()) != Some(state) {
            continue;
        }
        let _=stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nReturn to Audacity Studio to finish sign-in.");
        return pairs
            .get("code")
            .filter(|s| !s.is_empty())
            .map(|s| s.to_string())
            .ok_or("Sign-in was cancelled.".into());
    }
    Err("Sign-in timed out. Please try again.".into())
}
fn login(agent: &Agent, id: &str, uri: &Url) -> Result<String> {
    let origin = uri.origin().ascii_serialization();
    let prm = [uri.path(), ""]
        .into_iter()
        .filter_map(|suffix| {
            metadata(
                agent,
                &format!("{origin}/.well-known/oauth-protected-resource{suffix}"),
            )
        })
        .find(|m| m["authorization_servers"].is_array())
        .unwrap_or_default();
    let issuer = https(prm["authorization_servers"][0].as_str().unwrap_or(&origin))?;
    let base = issuer.origin().ascii_serialization();
    let path = issuer.path().trim_end_matches('/');
    let conf = [
        format!("{base}/.well-known/oauth-authorization-server{path}"),
        format!("{base}{path}/.well-known/openid-configuration"),
        format!("{base}/.well-known/oauth-authorization-server"),
    ]
    .into_iter()
    .filter_map(|s| metadata(agent, &s))
    .find(|m| m["authorization_endpoint"].is_string() && m["token_endpoint"].is_string())
    .ok_or("This server does not advertise browser sign-in.")?;
    let mut auth = https(conf["authorization_endpoint"].as_str().unwrap_or_default())?;
    let token = https(conf["token_endpoint"].as_str().unwrap_or_default())?;
    let reg = conf["registration_endpoint"]
        .as_str()
        .filter(|s| !s.is_empty());
    if reg.is_none() && conf["client_id_metadata_document_supported"] != true {
        return Err("This provider requires a pre-registered client.".into());
    }
    let listener = TcpListener::bind(("127.0.0.1", if reg.is_none() { 49627 } else { 0 }))
        .map_err(|_| "Close other Studio sign-in windows and try again.")?;
    let redirect = format!(
        "http://127.0.0.1:{}/callback",
        listener
            .local_addr()
            .map_err(|_| "Cannot start sign-in")?
            .port()
    );
    let registration = if let Some(reg) = reg {
        let req = json!({"client_name":"Audacity Studio Desktop","redirect_uris":[redirect],
            "response_types":["code"],"grant_types":["authorization_code","refresh_token"],"token_endpoint_auth_method":"none"});
        read_json(
            agent
                .post(https(reg)?.as_str())
                .set("Content-Type", "application/json")
                .send_string(&req.to_string())
                .map_err(http)?,
        )?
    } else {
        json!({"client_id":CLIENT})
    };
    let client_id = registration["client_id"]
        .as_str()
        .ok_or("The provider did not register Studio.")?;
    let state = random()?;
    let verifier = random()?;
    let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
    let resource = prm["resource"]
        .as_str()
        .filter(|r| r.trim_end_matches('/') == uri.as_str().trim_end_matches('/'));
    let creative = [
        "text_to_speech",
        "speech_history_read",
        "flows",
        "voice_generation",
        "image_video_generation",
        "user_read",
        "pronunciation_dictionaries_read",
    ];
    let scopes = prm["scopes_supported"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .filter(|s| id != "elevenlabs" || creative.contains(s))
        .collect::<Vec<_>>()
        .join(" ");
    auth.query_pairs_mut().extend_pairs([
        ("client_id", client_id),
        ("redirect_uri", &redirect),
        ("response_type", "code"),
        ("code_challenge_method", "S256"),
        ("code_challenge", &challenge),
        ("state", &state),
    ]);
    if let Some(resource) = resource {
        auth.query_pairs_mut().append_pair("resource", resource);
    }
    if !scopes.is_empty() {
        auth.query_pairs_mut().append_pair("scope", &scopes);
    }
    open::that(auth.as_str()).map_err(|_| "Could not open the sign-in page.")?;
    let code = callback(listener, &state)?;
    let mut fields = vec![
        ("grant_type", "authorization_code"),
        ("code", code.as_str()),
        ("client_id", client_id),
        ("redirect_uri", &redirect),
        ("code_verifier", &verifier),
    ];
    if let Some(resource) = resource {
        fields.push(("resource", resource))
    }
    if let Some(secret) = registration["client_secret"].as_str() {
        fields.push(("client_secret", secret))
    }
    let grant = read_json(
        agent
            .post(token.as_str())
            .set("Accept", "application/json")
            .send_form(&fields)
            .map_err(http)?,
    )?;
    grant["access_token"]
        .as_str()
        .filter(|t| !t.is_empty())
        .map(str::to_owned)
        .ok_or("Sign-in did not complete.".into())
}

fn event_result(body: impl Read, id: u64) -> Result<Value> {
    let mut data = String::new();
    for line in BufReader::new(body.take(32 * 1024 * 1024)).lines() {
        let line = line.map_err(|_| "Provider stream was interrupted")?;
        if line.is_empty() {
            if let Ok(v) = serde_json::from_str::<Value>(&data) {
                if v["id"] == id {
                    return Ok(v);
                }
            }
            data.clear();
        } else if let Some(s) = line.strip_prefix("data:") {
            data.push_str(s.trim_start());
            data.push('\n')
        }
    }
    serde_json::from_str(&data).map_err(|_| "Provider closed the stream without a result.".into())
}

struct Connection {
    url: Url,
    agent: Agent,
    token: Option<String>,
    session: Option<String>,
    version: String,
    seq: u64,
}
impl Connection {
    fn request(&mut self, method: &str, params: Value) -> Result<Value> {
        self.seq += 1;
        let notification = method.starts_with("notifications/");
        let mut msg = json!({"jsonrpc":"2.0","method":method,"params":params});
        if !notification {
            msg["id"] = json!(self.seq);
        }
        let mut req = self
            .agent
            .post(self.url.as_str())
            .set("Content-Type", "application/json")
            .set("Accept", "application/json, text/event-stream");
        if let Some(token) = &self.token {
            req = req.set("Authorization", &format!("Bearer {token}"))
        }
        if let Some(s) = &self.session {
            req = req.set("Mcp-Session-Id", s)
        }
        if method != "initialize" {
            req = req.set("MCP-Protocol-Version", &self.version)
        }
        let response = req.send_string(&msg.to_string()).map_err(http)?;
        if let Some(s) = response.header("Mcp-Session-Id") {
            self.session = Some(s.to_string());
        }
        if notification {
            return Ok(Value::Null);
        }
        let reply = if response.content_type() == "text/event-stream" {
            event_result(response.into_reader(), self.seq)?
        } else {
            read_json(response)?
        };
        if reply["id"] != self.seq {
            return Err("Unexpected MCP response.".into());
        }
        if let Some(err) = reply["error"]["message"].as_str() {
            return Err(err.to_string());
        }
        reply
            .get("result")
            .cloned()
            .ok_or("Provider sent no result.".into())
    }
    fn tools(&mut self) -> Result<Value> {
        let init=self.request("initialize",json!({"protocolVersion":V,"capabilities":{},"clientInfo":{"name":"audacity-studio-desktop","version":env!("CARGO_PKG_VERSION")}}))?;
        self.version = init["protocolVersion"].as_str().unwrap_or(V).to_owned();
        self.request("notifications/initialized", json!({}))?;
        let caps = &init["capabilities"];
        let mut catalog = json!({});
        let mut warnings = Vec::new();
        for (cap, method, key) in [
            ("tools", "tools/list", "tools"),
            ("prompts", "prompts/list", "prompts"),
            ("resources", "resources/list", "resources"),
            ("resources", "resources/templates/list", "resourceTemplates"),
        ] {
            if !caps[cap].is_object()
                && !(cap == "tools"
                    && !caps["prompts"].is_object()
                    && !caps["resources"].is_object())
            {
                continue;
            }
            match self.list(method, key) {
                Ok(items) => catalog[key] = Value::Array(items),
                Err(e) if cap == "tools" => return Err(e),
                Err(e) => warnings.push(format!("{key}: {e}")),
            }
        }
        catalog["warnings"] = json!(warnings);
        Ok(catalog)
    }
    fn list(&mut self, method: &str, key: &str) -> Result<Vec<Value>> {
        let mut items = vec![];
        let mut args = json!({});
        for _ in 0..100 {
            let mut page = self.request(method, args)?;
            items.append(page[key].as_array_mut().ok_or("Missing provider list")?);
            if let Some(cursor) = page["nextCursor"].as_str().filter(|s| !s.is_empty()) {
                args = json!({"cursor":cursor})
            } else {
                return Ok(items);
            }
        }
        Err("Provider returned too many pages.".into())
    }
}
#[derive(Default)]
pub struct Providers(Arc<Mutex<HashMap<String, Arc<Mutex<Connection>>>>>);

#[tauri::command]
pub async fn provider_request(
    state: State<'_, Providers>,
    id: String,
    method: String,
    args: Value,
) -> Result<Value> {
    let pool = state.0.clone();
    tauri::async_runtime::spawn_blocking(move || {
        if method == "disconnect" {
            pool.lock().map_err(|_| "Service unavailable")?.remove(&id);
            return Ok(Value::Null);
        }
        if method == "connect" || method == "public" {
            let url = endpoint(&id)?;
            let agent = client();
            let token = if method == "connect" {
                Some(login(&agent, &id, &url)?)
            } else {
                None
            };
            let mut conn = Connection {
                url,
                agent,
                token,
                session: None,
                version: V.into(),
                seq: 0,
            };
            let tools = conn.tools()?;
            pool.lock()
                .map_err(|_| "Service unavailable")?
                .insert(id, Arc::new(Mutex::new(conn)));
            return Ok(tools);
        }
        if !matches!(
            method.as_str(),
            "tools/call" | "prompts/get" | "resources/read"
        ) {
            return Err("Unknown service action".into());
        }
        let conn = pool
            .lock()
            .map_err(|_| "Service unavailable")?
            .get(&id)
            .cloned()
            .ok_or("Connect a service first.")?;
        let mut connection = conn.lock().map_err(|_| "Service unavailable")?;
        connection.request(&method, args)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
pub async fn provider_audio(url: String) -> Result<Response> {
    tauri::async_runtime::spawn_blocking(move || {
        let uri = https(&url)?;
        let agent = AgentBuilder::new()
            .https_only(true)
            .redirects(5)
            .timeout(Duration::from_secs(120))
            .build();
        let mut bytes = Vec::new();
        const LIMIT: u64 = 200 * 1024 * 1024;
        agent
            .get(uri.as_str())
            .call()
            .map_err(http)?
            .into_reader()
            .take(LIMIT + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| "Audio download interrupted")?;
        if bytes.is_empty() || bytes.len() as u64 > LIMIT {
            return Err("Audio is empty or over 200 MB.".into());
        }
        Ok(Response::new(bytes))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stream_skips_progress_and_matches_reply() {
        let bytes=b": keepalive\r\n\r\ndata: {\"method\":\"notifications/progress\"}\n\ndata: {\"id\":1}\n\ndata: {\"id\":4,\ndata: \"result\":42}\r\n\r\n";
        assert_eq!(event_result(&bytes[..], 4).unwrap()["result"], 42);
    }
    #[test]
    fn catalog_matches_desktop_services() {
        assert_eq!(
            endpoint("suno").unwrap().as_str(),
            "https://api.suno.com/mcp"
        );
        assert_eq!(endpoint("elevenlabs").unwrap().path(), "/v1/mcp");
        assert!(endpoint("https://example.org/mcp").is_ok());
        assert!(endpoint("misspelt").is_err());
    }
}
