//! A new build, and the class, ascendancy and level of the open one: the requests of `src/Ext/Engine/BuildInfo.lua`.
//! Changes go to every engine through the journal, as the other edits do, so undo takes them back.

use crate::session::{Edited, Opened, Shared};
use base64::Engine as _;
use pob_engine::{Error, Result};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{Ipv4Addr, Ipv6Addr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tauri::State;

const OAUTH_AUTHORIZE: &str = "https://www.pathofexile.com/oauth/authorize";
const OAUTH_TOKEN: &str = "https://www.pathofexile.com/oauth/token";
const API_BASE: &str = "https://api.pathofexile.com";
const OAUTH_CLIENT_ID: &str = "pob";
/// The same scopes PoB asks for, so the saved login works in both programs.
const OAUTH_SCOPES: [&str; 4] = ["account:profile", "account:leagues", "account:characters", "account:trade"];
/// The localhost callback ports PoB uses; GGG's registered redirects expect one of them.
const LOGIN_PORTS: [u16; 3] = [49082, 49083, 49084];
const LOGIN_TIMEOUT: Duration = Duration::from_secs(180);

/// PoB's name for a build that has none yet.
const NEW_NAME: &str = "Unnamed build";

impl Shared {
    /// Loads the empty build PoB's New button makes into every engine. Engine 0 makes it; then every engine loads it,
    /// so that Reset goes back to it.
    pub fn new_build(&self) -> Result<Opened> {
        let answer = self.ask_engine(&json!({ "cmd": "build.new" }))?;
        let xml = answer["xml"].as_str().ok_or_else(|| Error::new("the engine answered without the new build's XML"))?;
        self.load(NEW_NAME.to_string(), None, xml.to_string())
    }

    /// The classes and ascendancies the build can have, and which class changes would reset its tree.
    pub fn classes(&self) -> Result<Value> {
        let mut answer = self.ask_engine(&json!({ "cmd": "build.classes" }))?;
        if let Some(fields) = answer.as_object_mut() {
            fields.remove("ok");
        }
        Ok(answer)
    }

    /// The whole passive tree again: after a change of class or ascendancy the tree's positions have changed.
    pub fn tree(&self) -> Result<Value> {
        let mut tree = self.ask_engine(&json!({ "cmd": "tree" }))?;
        if let Some(fields) = tree.as_object_mut() {
            fields.remove("ok");
        }
        Ok(tree)
    }
}

async fn blocking<T, F>(shared: &State<'_, Arc<Shared>>, work: F) -> std::result::Result<T, String>
where
    T: Send + 'static,
    F: FnOnce(&Shared) -> Result<T> + Send + 'static,
{
    let shared = shared.inner().clone();
    tauri::async_runtime::spawn_blocking(move || work(&shared))
        .await
        .map_err(|error| format!("the request stopped unexpectedly: {error}"))?
        .map_err(|error| error.to_string())
}

#[tauri::command]
pub async fn new_build(shared: State<'_, Arc<Shared>>) -> std::result::Result<Opened, String> {
    blocking(&shared, |shared| shared.new_build()).await
}

#[tauri::command]
pub async fn build_classes(shared: State<'_, Arc<Shared>>) -> std::result::Result<Value, String> {
    blocking(&shared, |shared| shared.classes()).await
}

#[tauri::command]
pub async fn build_tree(shared: State<'_, Arc<Shared>>) -> std::result::Result<Value, String> {
    blocking(&shared, |shared| shared.tree()).await
}

/// `tree`: "reset" or "connect", when the class isn't connected to the allocated tree.
#[tauri::command]
pub async fn set_class(shared: State<'_, Arc<Shared>>, name: String, tree: Option<String>) -> std::result::Result<Edited, String> {
    blocking(&shared, move |shared| shared.edit_sheet(&json!({ "cmd": "build.class", "name": name, "tree": tree }))).await
}

#[tauri::command]
pub async fn set_ascendancy(shared: State<'_, Arc<Shared>>, name: String) -> std::result::Result<Edited, String> {
    blocking(&shared, move |shared| shared.edit_sheet(&json!({ "cmd": "build.ascendancy", "name": name }))).await
}

/// A level from 1 to 100 (Manual), or `auto` true: PoB works the level out from the points spent.
#[tauri::command]
pub async fn set_level(shared: State<'_, Arc<Shared>>, level: Option<u32>, auto: Option<bool>) -> std::result::Result<Edited, String> {
    blocking(&shared, move |shared| shared.edit_sheet(&json!({ "cmd": "build.level", "level": level, "auto": auto }))).await
}
/// Reads the value of an attribute from PoB's Settings.xml, ignoring case of the attribute name.
fn attribute(xml: &str, name: &str) -> Option<String> {
    let lower = xml.to_ascii_lowercase();
    let needle = format!("{}=\"", name.to_ascii_lowercase());
    let at = lower.find(&needle)? + needle.len();
    let end = xml[at..].find('"')? + at;
    Some(xml[at..end].replace("&quot;", "\"").replace("&amp;", "&"))
}

fn replace_attribute(xml: &str, name: &str, value: &str) -> String {
    let lower = xml.to_ascii_lowercase();
    let needle = format!("{}=\"", name.to_ascii_lowercase());
    if let Some(start) = lower.find(&needle) {
        let at = start + needle.len();
        if let Some(length) = xml[at..].find('"') {
            let mut out = String::with_capacity(xml.len() + value.len());
            out.push_str(&xml[..at]);
            out.push_str(value);
            out.push_str(&xml[at + length..]);
            return out;
        }
    }
    xml.to_string()
}

/// Where PoB keeps its Settings.xml: the installed copy first, then the checkout's src/.
fn settings_file(shared: &Shared, documents: Option<&std::path::Path>) -> Option<PathBuf> {
    let installed = documents.map(|dir| dir.join("Path of Building (PoE2)").join("Settings.xml"));
    let checkout = shared.pob_root().map(|root| root.join("src").join("Settings.xml"));
    match (&installed, &checkout) {
        (Some(file), _) if file.is_file() => installed,
        (_, Some(file)) if file.is_file() => checkout,
        _ => installed.or(checkout),
    }
}

fn now_seconds() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn percent_encode(text: &str) -> String {
    let mut out = String::new();
    for byte in text.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            out.push(byte as char);
        } else {
            out.push_str(&format!("%{:02X}", byte));
        }
    }
    out
}

fn api_client() -> Result<reqwest::blocking::Client> {
    reqwest::blocking::Client::builder()
        .user_agent("Path of Slop")
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(30))
        .build()
        .map_err(|error| Error::new(format!("couldn't get ready to talk to Path of Exile: {error}")))
}

/// Refreshes the saved login once, writing the rotated tokens back so PoB and Path of Slop keep sharing them.
fn refresh_saved_token(client: &reqwest::blocking::Client, file: &Path, xml: &mut String, refresh_token: &str) -> Result<String> {
    let body = format!("client_id={OAUTH_CLIENT_ID}&grant_type=refresh_token&refresh_token={}", percent_encode(refresh_token));
    let response = client
        .post(OAUTH_TOKEN)
        .header("Content-Type", "application/x-www-form-urlencoded")
        .body(body)
        .send()
        .map_err(|error| Error::new(format!("couldn't refresh the Path of Exile login: {error}")))?;
    let status = response.status();
    let text = response.text().map_err(|error| Error::new(format!("couldn't read the refreshed login: {error}")))?;
    if !status.is_success() {
        return Err(Error::new(format!("Path of Exile refused the login refresh ({status}): use the Log in button in the top bar (or PoB's Import tab), or paste the character JSON")));
    }
    let parsed: Value = serde_json::from_str(&text).map_err(|_| Error::new("Path of Exile sent an unreadable login refresh"))?;
    let access = parsed["access_token"].as_str().ok_or_else(|| Error::new("Path of Exile didn't return an access token"))?.to_string();
    *xml = replace_attribute(xml, "lastToken", &access);
    if let Some(rotated) = parsed["refresh_token"].as_str() {
        *xml = replace_attribute(xml, "lastRefreshToken", rotated);
    }
    let expires = parsed["expires_in"].as_u64().unwrap_or(3600);
    *xml = replace_attribute(xml, "tokenExpiry", &(now_seconds() + expires).to_string());
    let _ = std::fs::write(file, xml);
    Ok(access)
}

/// GETs an API path with the saved login, refreshing an expired token first. Read-only.
fn authorized_get(file: &Path, path: &str, not_found: &str) -> Result<Value> {
    let mut xml = std::fs::read_to_string(file).map_err(|error| Error::new(format!("can't read {}: {error}", file.display())))?;
    let mut token = attribute(&xml, "lastToken");
    let mut refresh = attribute(&xml, "lastRefreshToken");
    let expiry: u64 = attribute(&xml, "tokenExpiry").and_then(|text| text.parse().ok()).unwrap_or(0);
    if token.is_none() {
        return Err(Error::new(
            "Path of Exile hasn't authorized this account yet. Use the Log in button in the top bar (or PoB's Import tab), or paste the character JSON into the Character tab instead.",
        ));
    }
    let client = api_client()?;
    if expiry == 0 || expiry <= now_seconds() + 60 {
        let Some(refresh_token) = refresh.take() else {
            return Err(Error::new("the Path of Exile login has expired and there is no refresh token: use the Log in button in the top bar (or PoB's Import tab), or paste the character JSON"));
        };
        let access = refresh_saved_token(&client, file, &mut xml, &refresh_token)?;
        token = Some(access);
        refresh = attribute(&xml, "lastRefreshToken").or(refresh);
    }
    let url = format!("{API_BASE}{path}");
    let mut response = client
        .get(&url)
        .header("Authorization", format!("Bearer {}", token.unwrap_or_default()))
        .send()
        .map_err(|error| Error::new(format!("couldn't reach Path of Exile: {error}")))?;
    if response.status().as_u16() == 401 {
        // One retry after a forced refresh
        let mut saved = std::fs::read_to_string(file).unwrap_or(xml);
        let refresh_token = attribute(&saved, "lastRefreshToken").or(refresh).ok_or_else(|| Error::new("Path of Exile says the login expired: use the Log in button in the top bar (or PoB's Import tab), or paste the character JSON"))?;
        let access = refresh_saved_token(&client, file, &mut saved, &refresh_token)?;
        response = client
            .get(&url)
            .header("Authorization", format!("Bearer {access}"))
            .send()
            .map_err(|error| Error::new(format!("couldn't reach Path of Exile: {error}")))?;
    }
    let status = response.status();
    let text = response.text().map_err(|error| Error::new(format!("couldn't read the answer from Path of Exile: {error}")))?;
    if !status.is_success() {
        return Err(Error::new(match status.as_u16() {
            401 | 403 => "Path of Exile refused the login: use the Log in button in the top bar (or PoB's Import tab), or paste the character JSON".to_string(),
            404 => not_found.to_string(),
            429 => "Path of Exile is rate limiting requests: try again in a minute".to_string(),
            _ => format!("Path of Exile answered with error {status}"),
        }));
    }
    serde_json::from_str(&text).map_err(|_| Error::new("Path of Exile sent an unreadable answer"))
}

/// Downloads a character from the Path of Exile 2 API with the OAuth tokens PoB saved in Settings.xml.
fn download_character(file: &Path, name: &str, realm: &str) -> Result<Value> {
    let realm_path = if realm == "pc" { String::new() } else { format!("/{}", percent_encode(realm)) };
    let path = format!("/character{realm_path}/{}", percent_encode(name));
    authorized_get(file, &path, &format!("Path of Exile has no character named {name} in that league"))
}

fn download_characters(file: &Path, realm: &str) -> Result<Value> {
    let realm_path = if realm == "pc" { String::new() } else { format!("/{}", percent_encode(realm)) };
    authorized_get(file, &format!("/character{realm_path}"), "Path of Exile couldn't find this account's characters in that realm")
}

fn random_token(bytes: usize) -> Result<String> {
    let mut buffer = vec![0u8; bytes];
    getrandom::fill(&mut buffer).map_err(|error| Error::new(format!("couldn't get random bytes for the login: {error}")))?;
    Ok(base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(buffer))
}

fn pkce_challenge(verifier: &str) -> String {
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()))
}

fn hex_digit(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn percent_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' && index + 2 < bytes.len() {
            if let (Some(high), Some(low)) = (hex_digit(bytes[index + 1]), hex_digit(bytes[index + 2])) {
                out.push(high * 16 + low);
                index += 3;
                continue;
            }
        }
        out.push(if bytes[index] == b'+' { b' ' } else { bytes[index] });
        index += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn query_params(target: &str) -> HashMap<String, String> {
    let mut params = HashMap::new();
    let query = target.split_once('?').map(|(_, query)| query).unwrap_or("");
    for pair in query.split('&').filter(|pair| !pair.is_empty()) {
        let (key, value) = pair.split_once('=').unwrap_or((pair, ""));
        params.insert(percent_decode(key), percent_decode(value));
    }
    params
}

fn answer_browser(stream: &mut TcpStream, status: &str, title: &str, message: &str) {
    let title = xml_escape(title);
    let message = xml_escape(message);
    let body = format!(
        "<!doctype html><html><head><meta charset=\"utf-8\"><title>{title}</title></head>\
         <body style=\"font-family:sans-serif;background:#121212;color:#eee;display:grid;place-items:center;height:100vh;margin:0\">\
         <main style=\"max-width:420px;padding:24px;background:#1e1e1e;border:1px solid #333;border-radius:10px;text-align:center\">\
         <h1 style=\"font-size:22px\">{title}</h1><p>{message}</p></main></body></html>"
    );
    let head = format!(
        "HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    let _ = stream.write_all(head.as_bytes());
    let _ = stream.write_all(body.as_bytes());
    let _ = stream.flush();
}

fn first_request_line(stream: &mut TcpStream) -> String {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
    let mut data = Vec::new();
    let mut chunk = [0u8; 1024];
    loop {
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(read) => {
                data.extend_from_slice(&chunk[..read]);
                if data.windows(4).any(|window| window == b"\r\n\r\n") || data.len() >= 8192 {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    String::from_utf8_lossy(&data).lines().next().unwrap_or("").to_string()
}

fn bind_callback() -> Result<(Vec<TcpListener>, u16)> {
    let mut last_error = None;
    for port in LOGIN_PORTS {
        let mut listeners = Vec::new();
        match TcpListener::bind((Ipv4Addr::LOCALHOST, port)) {
            Ok(listener) => listeners.push(listener),
            Err(error) => {
                last_error = Some(error);
                continue;
            }
        }
        // `localhost` may resolve to ::1 first (Windows), so serve both loopback families on the same port.
        match TcpListener::bind((Ipv6Addr::LOCALHOST, port)) {
            Ok(listener) => listeners.push(listener),
            Err(error) if error.kind() != std::io::ErrorKind::AddrInUse => {}
            Err(error) => {
                last_error = Some(error);
                continue;
            }
        }
        let mut ready = true;
        for listener in &listeners {
            if let Err(error) = listener.set_nonblocking(true) {
                last_error = Some(error);
                ready = false;
                break;
            }
        }
        if ready {
            return Ok((listeners, port));
        }
    }
    Err(Error::new(format!(
        "couldn't listen on a localhost port for the login callback (is PoB already logging in?): {}",
        last_error.map_or_else(|| "no port".to_string(), |error| error.to_string())
    )))
}

/// Waits for the browser's redirect: the code and the open stream to answer once the token exchange has finished.
fn wait_for_code(listeners: &[TcpListener], expected_state: &str, deadline: Instant) -> Result<(String, TcpStream)> {
    loop {
        if Instant::now() >= deadline {
            return Err(Error::new("the login timed out before the browser finished; try again"));
        }
        for listener in listeners {
            match listener.accept() {
                Ok((mut stream, _)) => {
                    let line = first_request_line(&mut stream);
                    let mut parts = line.split_whitespace();
                    let method = parts.next().unwrap_or("");
                    let target = parts.next().unwrap_or("");
                    if method != "GET" {
                        answer_browser(&mut stream, "405 Method Not Allowed", "Path of Slop login", "Waiting for the Path of Exile login redirect.");
                        continue;
                    }
                    let params = query_params(target);
                    if let Some(error) = params.get("error") {
                        let detail = params.get("error_description").map(String::as_str).unwrap_or(error.as_str());
                        answer_browser(&mut stream, "200 OK", "Authentication failed", detail);
                        return Err(Error::new(format!("Path of Exile refused the login: {detail}")));
                    }
                    let Some(code) = params.get("code") else {
                        answer_browser(&mut stream, "404 Not Found", "Path of Slop login", "Waiting for the Path of Exile login redirect.");
                        continue;
                    };
                    if params.get("state").map(String::as_str) != Some(expected_state) {
                        answer_browser(&mut stream, "400 Bad Request", "Authentication failed", "The login answer did not match this request.");
                        return Err(Error::new("OAuth state mismatch: nothing was saved"));
                    }
                    return Ok((code.clone(), stream));
                }
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {}
                Err(error) => return Err(Error::new(format!("the local login server stopped: {error}"))),
            }
        }
        std::thread::sleep(Duration::from_millis(25));
    }
}

fn xml_escape(value: &str) -> String {
    value.replace('&', "&amp;").replace('"', "&quot;").replace('<', "&lt;").replace('>', "&gt;")
}

fn find_tag_end(xml: &str, start: usize) -> Option<usize> {
    let bytes = xml.as_bytes();
    let mut quote = None;
    for (offset, byte) in bytes[start..].iter().enumerate() {
        match quote {
            Some(open) if *byte == open => quote = None,
            Some(_) => {}
            None if *byte == b'"' || *byte == b'\'' => quote = Some(*byte),
            None if *byte == b'>' => return Some(start + offset),
            None => {}
        }
    }
    None
}

/// The byte range of an attribute inside one tag: where its name starts, where its value starts, and where the
/// closing quote ends.
fn attribute_span(tag: &str, name: &str) -> Option<(usize, usize, usize)> {
    let lower = tag.to_ascii_lowercase();
    let bytes = lower.as_bytes();
    let mut from = 1;
    while let Some(found) = lower[from..].find(&name.to_ascii_lowercase()) {
        let at = from + found;
        let before = bytes.get(at.wrapping_sub(1)).copied().unwrap_or(b' ');
        if before.is_ascii_whitespace() {
            let mut index = at + name.len();
            while index < bytes.len() && bytes[index].is_ascii_whitespace() {
                index += 1;
            }
            if bytes.get(index) == Some(&b'=') {
                index += 1;
                while index < bytes.len() && bytes[index].is_ascii_whitespace() {
                    index += 1;
                }
                if let Some(quote @ (b'"' | b'\'')) = bytes.get(index).copied() {
                    let value_start = index + 1;
                    if let Some(length) = tag[value_start..].find(quote as char) {
                        let end = value_start + length + 1;
                        return Some((at, value_start, end));
                    }
                }
            }
        }
        from = at + 1;
        if from >= lower.len() {
            break;
        }
    }
    None
}

fn find_accounts_tag(xml: &str) -> Option<usize> {
    let lower = xml.to_ascii_lowercase();
    let mut from = 0;
    while let Some(found) = lower[from..].find("<accounts") {
        let at = from + found;
        let next = lower.as_bytes().get(at + "<accounts".len()).copied();
        if matches!(next, Some(b' ' | b'\t' | b'\n' | b'\r' | b'>' | b'/')) {
            return Some(at);
        }
        from = at + 1;
    }
    None
}

fn update_account_attributes(xml: &str, attributes: &[(&str, &str)]) -> Result<String> {
    let lower = xml.to_ascii_lowercase();
    if !lower.contains("<pathofbuilding2") {
        return Err(Error::new("Settings.xml isn't PoB's settings: its PathOfBuilding2 root is missing"));
    }
    let mut out = xml.to_string();
    if find_accounts_tag(&out).is_none() {
        let line = attributes.iter().map(|(name, value)| format!("{name}=\"{}\"", xml_escape(value))).collect::<Vec<_>>().join(" ");
        let root_end = lower.rfind("</pathofbuilding2>").ok_or_else(|| Error::new("Settings.xml has no PathOfBuilding2 ending"))?;
        out.insert_str(root_end, &format!("<Accounts {line} />"));
        return Ok(out);
    }
    for (name, value) in attributes {
        let start = find_accounts_tag(&out).ok_or_else(|| Error::new("Settings.xml has no Accounts element"))?;
        let end = find_tag_end(&out, start).ok_or_else(|| Error::new("Settings.xml has an unfinished Accounts element"))?;
        let escaped = xml_escape(value);
        let found = attribute_span(&out[start..=end], name).map(|(_, value_start, attr_end)| (value_start, attr_end - 1));
        if let Some((value_start, value_end)) = found {
            out.replace_range(start + value_start..start + value_end, &escaped);
        } else {
            let tag = &out[start..=end];
            let insert_at = if tag.ends_with("/>") { end - 1 } else { end };
            let space = if matches!(out.as_bytes().get(insert_at.wrapping_sub(1)), Some(b' ' | b'\t' | b'\n' | b'\r')) { "" } else { " " };
            out.insert_str(insert_at, &format!("{space}{name}=\"{escaped}\""));
        }
    }
    Ok(out)
}

fn remove_account_attributes(xml: &str, names: &[&str]) -> Result<String> {
    let mut out = xml.to_string();
    for name in names {
        let Some(start) = find_accounts_tag(&out) else { return Ok(out); };
        let end = find_tag_end(&out, start).ok_or_else(|| Error::new("Settings.xml has an unfinished Accounts element"))?;
        let Some((attr_start, _, attr_end)) = attribute_span(&out[start..=end], name) else { continue; };
        let mut from = start + attr_start;
        while from > start && matches!(out.as_bytes()[from - 1], b' ' | b'\t' | b'\n' | b'\r') {
            from -= 1;
        }
        out.replace_range(from..start + attr_end, "");
    }
    Ok(out)
}

/// Puts the OAuth tokens into PoB's Settings.xml, keeping every other setting and attribute.
fn set_account_tokens(xml: &str, access: &str, refresh: &str, expiry: u64, name: Option<&str>) -> Result<String> {
    let expiry = expiry.to_string();
    let mut attributes = vec![("lastToken", access), ("lastRefreshToken", refresh), ("tokenExpiry", expiry.as_str())];
    if let Some(name) = name.filter(|name| !name.is_empty()) {
        attributes.push(("lastAccountName", name));
    }
    update_account_attributes(xml, &attributes)
}

fn save_tokens(file: &Path, access: &str, refresh: &str, expiry: u64, name: Option<&str>) -> Result<()> {
    let xml = match std::fs::read_to_string(file) {
        Ok(xml) => xml,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => "<PathOfBuilding2><Accounts /></PathOfBuilding2>".to_string(),
        Err(error) => return Err(Error::new(format!("can't read {}: {error}", file.display()))),
    };
    let xml = set_account_tokens(&xml, access, refresh, expiry, name)?;
    if let Some(folder) = file.parent() {
        std::fs::create_dir_all(folder).map_err(|error| Error::new(format!("can't make {}: {error}", folder.display())))?;
    }
    std::fs::write(file, xml).map_err(|error| Error::new(format!("can't write {}: {error}", file.display())))
}

fn status_from_xml(xml: &str) -> Value {
    let logged_in = attribute(xml, "lastToken").is_some_and(|value| !value.is_empty())
        && attribute(xml, "lastRefreshToken").is_some_and(|value| !value.is_empty());
    let name = if logged_in { attribute(xml, "lastAccountName").filter(|value| !value.is_empty()) } else { None };
    json!({ "loggedIn": logged_in, "name": name })
}

/// Whether a login is saved in PoB's Settings.xml, and the account name from the last login. A login saved before
/// the name was kept asks GGG's profile endpoint once and saves the name.
pub(crate) fn auth_status(shared: &Shared) -> Value {
    let documents = shared.documents_dir();
    let Some(file) = settings_file(shared, documents.as_deref()) else {
        return json!({ "loggedIn": false, "name": null });
    };
    let Ok(xml) = std::fs::read_to_string(&file) else {
        return json!({ "loggedIn": false, "name": null });
    };
    let mut status = status_from_xml(&xml);
    if status["loggedIn"].as_bool() == Some(true) && status["name"].is_null() {
        if let Ok(profile) = authorized_get(&file, "/profile", "Path of Exile has no profile") {
            if let Some(name) = profile["name"].as_str().filter(|name| !name.is_empty()) {
                if let Ok(current) = std::fs::read_to_string(&file) {
                    if let Ok(updated) = update_account_attributes(&current, &[("lastAccountName", name)]) {
                        let _ = std::fs::write(&file, updated);
                    }
                }
                status["name"] = json!(name);
            }
        }
    }
    status
}

/// Removes the saved OAuth tokens from PoB's Settings.xml so both programs are logged out.
pub(crate) fn logout(shared: &Shared) -> Result<Value> {
    let documents = shared.documents_dir();
    let Some(file) = settings_file(shared, documents.as_deref()) else {
        return Ok(json!({ "loggedIn": false, "name": null }));
    };
    if file.is_file() {
        let xml = std::fs::read_to_string(&file).map_err(|error| Error::new(format!("can't read {}: {error}", file.display())))?;
        let xml = remove_account_attributes(&xml, &["lastToken", "lastRefreshToken", "tokenExpiry"])?;
        std::fs::write(&file, xml).map_err(|error| Error::new(format!("can't write {}: {error}", file.display())))?;
    }
    Ok(json!({ "loggedIn": false, "name": null }))
}

fn fetch_profile_name(client: &reqwest::blocking::Client, access: &str) -> Option<String> {
    let response = client
        .get(format!("{API_BASE}/profile"))
        .header("Authorization", format!("Bearer {access}"))
        .send()
        .ok()?;
    if !response.status().is_success() {
        return None;
    }
    let parsed: Value = response.json().ok()?;
    parsed["name"].as_str().filter(|name| !name.is_empty()).map(str::to_string)
}

fn exchange_code(client: &reqwest::blocking::Client, code: &str, redirect_uri: &str, verifier: &str) -> Result<(String, String, u64)> {
    let scope = OAUTH_SCOPES.join(" ");
    let body = format!(
        "client_id={}&grant_type=authorization_code&code={}&redirect_uri={}&scope={}&code_verifier={}",
        OAUTH_CLIENT_ID,
        percent_encode(code),
        percent_encode(redirect_uri),
        percent_encode(&scope),
        percent_encode(verifier),
    );
    let response = client
        .post(OAUTH_TOKEN)
        .header("Content-Type", "application/x-www-form-urlencoded")
        .body(body)
        .send()
        .map_err(|error| Error::new(format!("couldn't reach Path of Exile to finish the login: {error}")))?;
    let status = response.status();
    let text = response.text().map_err(|error| Error::new(format!("couldn't read Path of Exile's login answer: {error}")))?;
    if !status.is_success() {
        return Err(Error::new(format!("Path of Exile refused the login ({status})")));
    }
    let parsed: Value = serde_json::from_str(&text).map_err(|_| Error::new("Path of Exile sent an unreadable login answer"))?;
    let access = parsed["access_token"].as_str().ok_or_else(|| Error::new("Path of Exile didn't return an access token"))?.to_string();
    let refresh = parsed["refresh_token"].as_str().ok_or_else(|| Error::new("Path of Exile didn't return a refresh token"))?.to_string();
    Ok((access, refresh, parsed["expires_in"].as_u64().unwrap_or(3600)))
}

fn settings_path(shared: &Shared) -> Result<PathBuf> {
    let documents = shared.documents_dir();
    settings_file(shared, documents.as_deref()).ok_or_else(|| Error::new("can't find where PoB keeps its Settings.xml"))
}

pub(crate) fn list_characters(shared: &Shared, realm: &str) -> Result<Value> {
    let file = settings_path(shared)?;
    let response = download_characters(&file, realm)?;
    let mut rows = Vec::new();
    for entry in response.get("characters").and_then(Value::as_array).into_iter().flatten() {
        let Some(name) = entry.get("name").and_then(Value::as_str) else { continue; };
        rows.push(json!({
            "name": name,
            "realm": entry.get("realm").and_then(Value::as_str).unwrap_or(realm),
            "league": entry.get("league").cloned().unwrap_or(Value::Null),
            "class": entry.get("class").cloned().unwrap_or(Value::Null),
            "level": entry.get("level").cloned().unwrap_or(Value::Null),
        }));
    }
    rows.sort_by(|a, b| {
        let level = |entry: &Value| entry["level"].as_i64().unwrap_or(0);
        let name = |entry: &Value| entry["name"].as_str().unwrap_or("").to_lowercase();
        level(b).cmp(&level(a)).then_with(|| name(a).cmp(&name(b)))
    });
    Ok(json!({ "characters": rows }))
}

/// Logs in through GGG's OAuth page in the browser and saves the read-only tokens in PoB's Settings.xml.
pub(crate) fn login(shared: &Shared) -> Result<Value> {
    let file = settings_path(shared)?;
    let (listeners, port) = bind_callback()?;
    let verifier = random_token(48)?;
    let challenge = pkce_challenge(&verifier);
    let state = random_token(16)?;
    let redirect_uri = format!("http://localhost:{port}");
    let scope = OAUTH_SCOPES.join(" ");
    let url = format!(
        "{OAUTH_AUTHORIZE}?client_id={OAUTH_CLIENT_ID}&response_type=code&scope={}&state={}&code_challenge={}&code_challenge_method=S256&redirect_uri={}",
        percent_encode(&scope),
        percent_encode(&state),
        percent_encode(&challenge),
        percent_encode(&redirect_uri),
    );
    crate::updater::open_in_browser(&url).map_err(|error| Error::new(format!("couldn't open the browser for the login: {error}")))?;
    let (code, mut browser) = wait_for_code(&listeners, &state, Instant::now() + LOGIN_TIMEOUT)?;
    let result: Result<Value> = (|| {
        let client = api_client()?;
        let (access, refresh, expires) = exchange_code(&client, &code, &redirect_uri, &verifier)?;
        let name = fetch_profile_name(&client, &access);
        let expiry = now_seconds() + expires;
        save_tokens(&file, &access, &refresh, expiry, name.as_deref())?;
        Ok(json!({ "loggedIn": true, "name": name, "expiresIn": expires, "tokenExpiry": expiry }))
    })();
    match &result {
        Ok(_) => answer_browser(&mut browser, "200 OK", "Authentication complete", "You can return to Path of Slop."),
        Err(error) => answer_browser(&mut browser, "200 OK", "Authentication failed", &error.to_string()),
    }
    result
}

#[tauri::command]
pub async fn character_login(shared: State<'_, Arc<Shared>>) -> std::result::Result<Value, String> {
    let shared = shared.inner().clone();
    tauri::async_runtime::spawn_blocking(move || login(&shared))
        .await
        .map_err(|error| format!("the request stopped unexpectedly: {error}"))?
        .map_err(|error| error.to_string())
}

async fn blocking_state<T, F>(shared: &State<'_, Arc<Shared>>, work: F) -> std::result::Result<T, String>
where
    T: Send + 'static,
    F: FnOnce(&Shared) -> Result<T> + Send + 'static,
{
    let shared = shared.inner().clone();
    tauri::async_runtime::spawn_blocking(move || work(&shared))
        .await
        .map_err(|error| format!("the request stopped unexpectedly: {error}"))?
        .map_err(|error| error.to_string())
}

/// Downloads a character with the login saved in PoB's Settings.xml, without changing the open build.
pub(crate) fn fetch(shared: &Shared, name: &str, realm: &str) -> Result<Value> {
    let name = name.trim();
    if name.is_empty() {
        return Err(Error::new("a character name is needed"));
    }
    let file = settings_path(shared)?;
    download_character(&file, name, realm)
}

#[tauri::command]
pub async fn character_list(shared: State<'_, Arc<Shared>>, realm: Option<String>) -> std::result::Result<Value, String> {
    let shared = shared.inner().clone();
    tauri::async_runtime::spawn_blocking(move || list_characters(&shared, realm.as_deref().unwrap_or("poe2")))
        .await
        .map_err(|error| format!("the request stopped unexpectedly: {error}"))?
        .map_err(|error| error.to_string())
}

#[tauri::command]
pub async fn character_auth_status(shared: State<'_, Arc<Shared>>) -> std::result::Result<Value, String> {
    let shared = shared.inner().clone();
    tauri::async_runtime::spawn_blocking(move || auth_status(&shared))
        .await
        .map_err(|error| format!("the request stopped unexpectedly: {error}"))
}

#[tauri::command]
pub async fn character_logout(shared: State<'_, Arc<Shared>>) -> std::result::Result<Value, String> {
    let shared = shared.inner().clone();
    tauri::async_runtime::spawn_blocking(move || logout(&shared))
        .await
        .map_err(|error| format!("the request stopped unexpectedly: {error}"))?
        .map_err(|error| error.to_string())
}

/// Fetches a character from the Path of Exile 2 API.
#[tauri::command]
pub async fn character_fetch(shared: State<'_, Arc<Shared>>, name: String, realm: Option<String>) -> std::result::Result<Value, String> {
    let shared = shared.inner().clone();
    tauri::async_runtime::spawn_blocking(move || fetch(&shared, &name, realm.as_deref().unwrap_or("poe2")))
        .await
        .map_err(|error| format!("the request stopped unexpectedly: {error}"))?
        .map_err(|error| error.to_string())
}

/// Imports a character JSON into the open build, keeping planned differences from the previous refresh.
#[tauri::command]
pub async fn character_apply(shared: State<'_, Arc<Shared>>, character: Value, preserve: Option<bool>, realm: Option<String>, league: Option<String>) -> std::result::Result<Value, String> {
    blocking_state(&shared, move |shared| {
        let meta = json!({ "realm": realm, "league": league });
        shared.edit_value(&json!({ "cmd": "character.apply", "character": character, "preserve": preserve, "meta": meta }))
    })
    .await
}

#[tauri::command]
pub async fn character_info(shared: State<'_, Arc<Shared>>) -> std::result::Result<Value, String> {
    blocking_state(&shared, |shared| shared.build_request(&json!({ "cmd": "character.info" }))).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pkce_challenge_matches_rfc_7636() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
        assert_eq!(pkce_challenge(verifier), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM");
        assert_eq!(random_token(32).map(|token| token.len()), Ok(43));
    }

    #[test]
    fn login_callback_checks_the_state_and_decodes_the_code() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        listener.set_nonblocking(true).unwrap();
        let client = std::thread::spawn(move || {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            stream.write_all(b"GET /?code=abc%2F123&state=expected HTTP/1.1\r\nHost: localhost\r\n\r\n").unwrap();
        });
        let (code, mut browser) = wait_for_code(&[listener], "expected", Instant::now() + Duration::from_secs(5)).unwrap();
        assert_eq!(code, "abc/123");
        answer_browser(&mut browser, "200 OK", "Done", "OK");
        client.join().unwrap();
    }

    #[test]
    fn login_error_page_escapes_the_error_detail() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        listener.set_nonblocking(true).unwrap();
        let client = std::thread::spawn(move || {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            stream.write_all(b"GET /?error=access_denied&error_description=%3Cscript%3Ealert(1)%3C%2Fscript%3E&state=x HTTP/1.1\r\nHost: localhost\r\n\r\n").unwrap();
            let mut response = String::new();
            stream.read_to_string(&mut response).unwrap();
            response
        });
        let error = wait_for_code(&[listener], "expected", Instant::now() + Duration::from_secs(5)).unwrap_err();
        assert!(error.to_string().contains("<script>alert(1)</script>"));
        let response = client.join().unwrap();
        assert!(response.contains("&lt;script&gt;alert(1)&lt;/script&gt;"));
        assert!(!response.contains("<script>"));
    }

    #[test]
    fn logout_removes_the_login_and_status_reports_the_saved_name() {
        let xml = r#"<PathOfBuilding2><Accounts lastAccountName="Tester" lastToken="access" lastRefreshToken="refresh" tokenExpiry="1234"><Account accountName="Tester" sessionID="1" /></Accounts></PathOfBuilding2>"#;
        assert_eq!(status_from_xml(xml), json!({ "loggedIn": true, "name": "Tester" }));
        let cleared = remove_account_attributes(xml, &["lastToken", "lastRefreshToken", "tokenExpiry"]).unwrap();
        assert_eq!(status_from_xml(&cleared), json!({ "loggedIn": false, "name": null }));
        assert!(cleared.contains(r#"<Accounts lastAccountName="Tester"><Account accountName="Tester" sessionID="1" /></Accounts>"#));
    }

    #[test]
    fn login_tokens_go_into_pob_settings_and_keep_the_rest() {
        let existing = r#"<PathOfBuilding2><Accounts lastAccountName="Tester"><Account accountName="Tester" sessionID="1" /></Accounts><SharedItems><Item>Rarity: NORMAL
Test</Item></SharedItems><Misc buildPath="/tmp/builds" /></PathOfBuilding2>"#;
        let updated = set_account_tokens(existing, "access", "refresh", 1234, Some("Tester")).unwrap();
        assert!(updated.contains(r#"lastAccountName="Tester" lastToken="access" lastRefreshToken="refresh" tokenExpiry="1234""#));
        assert!(updated.contains(r#"<Account accountName="Tester" sessionID="1" />"#));
        assert!(updated.contains(r#"<Misc buildPath="/tmp/builds" />"#));

        let again = set_account_tokens(&updated, "new-access", "new-refresh", 5678, None).unwrap();
        assert!(again.contains(r#"lastToken="new-access""#));
        assert!(again.contains(r#"lastRefreshToken="new-refresh""#));
        assert!(again.contains(r#"tokenExpiry="5678""#));
        assert!(!again.contains("lastToken=\"access\""));

        let fresh = set_account_tokens("<PathOfBuilding2><Accounts /></PathOfBuilding2>", "a&b", "r\"q", 9, Some("A&B")).unwrap();
        assert!(fresh.contains("lastToken=\"a&amp;b\""));
        assert!(fresh.contains("lastAccountName=\"A&amp;B\""));
        assert!(fresh.contains("tokenExpiry=\"9\""));
    }
}
