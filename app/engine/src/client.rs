//! Client for the local assistant/MCP service (`POST /mcp`, JSON-RPC 2.0).
//!
//! The window exposes Rust-owned market/workspace services on a random loopback port.
//! This module is the one place that talks to them, so the CLI and future tools share
//! the same URL validation, HTTP framing and structured errors.

use serde_json::{json, Value};
use std::fmt;
use std::io::{Read, Write};
use std::net::{Shutdown, TcpStream};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

pub const ASSISTANT_URL_ENV: &str = "PATH_OF_SLOP_ASSISTANT_URL";

const MAX_HEADERS: usize = 64 * 1024;
const MAX_BODY: usize = 256 * 1024 * 1024;
const READ_TIMEOUT: Duration = Duration::from_secs(180);
const WRITE_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Clone, PartialEq)]
pub enum ClientError {
    Url(String),
    Config(String),
    Input(String),
    Io(String),
    Http { status: u16, body: String },
    Protocol(String),
    Json(String),
    Rpc { code: i64, message: String, data: Option<Value> },
    Tool { name: String, message: String },
}

impl fmt::Display for ClientError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ClientError::Url(message) => write!(f, "invalid assistant URL: {message}"),
            ClientError::Config(message) => f.write_str(message),
            ClientError::Input(message) => f.write_str(message),
            ClientError::Io(message) => write!(f, "assistant request failed: {message}"),
            ClientError::Http { status, body } => write!(f, "assistant server returned HTTP {status}: {}", body.trim()),
            ClientError::Protocol(message) => write!(f, "unexpected assistant response: {message}"),
            ClientError::Json(message) => write!(f, "assistant response isn't valid JSON: {message}"),
            ClientError::Rpc { code, message, data } => match data {
                Some(data) => write!(f, "assistant RPC error {code}: {message} ({data})"),
                None => write!(f, "assistant RPC error {code}: {message}"),
            },
            ClientError::Tool { name, message } => write!(f, "assistant tool '{name}' failed: {message}"),
        }
    }
}

impl std::error::Error for ClientError {}

/// The tool result as MCP returns it: content blocks, an error flag and, when the text
/// is JSON, the parsed value.
#[derive(Debug, Clone, PartialEq)]
pub struct ToolResult {
    pub is_error: bool,
    pub content: Value,
    pub text: String,
    pub value: Option<Value>,
    pub raw: Value,
}

#[derive(Debug, Clone, PartialEq)]
struct Endpoint {
    host: String,
    port: u16,
    path: String,
}

impl Endpoint {
    fn host_header(&self) -> String {
        if self.port == 80 {
            self.host.clone()
        } else {
            format!("{}:{}", self.host, self.port)
        }
    }

    fn url(&self) -> String {
        format!("http://{}{}", self.host_header(), self.path)
    }
}

fn parse_url(text: &str) -> Result<Endpoint, ClientError> {
    let text = text.trim();
    if text.is_empty() {
        return Err(ClientError::Url("empty URL".to_string()));
    }
    if text.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err(ClientError::Url(format!("'{text}' contains whitespace or control characters")));
    }
    let (scheme, rest) = text.split_once("://").ok_or_else(|| ClientError::Url(format!("'{text}' needs a scheme, e.g. http://127.0.0.1:<port>")))?;
    let scheme = scheme.to_ascii_lowercase();
    if scheme == "https" {
        return Err(ClientError::Url(format!("https isn't supported (the local assistant serves http://127.0.0.1:<port>), not '{text}'")));
    }
    if scheme != "http" {
        return Err(ClientError::Url(format!("scheme must be http, not '{scheme}'")));
    }
    if rest.contains('#') || rest.contains('?') {
        return Err(ClientError::Url("the assistant URL must not have a query or fragment".to_string()));
    }
    let end = rest.find('/').unwrap_or(rest.len());
    let authority = &rest[..end];
    let path = &rest[end..];
    if authority.is_empty() {
        return Err(ClientError::Url("missing host".to_string()));
    }
    if authority.contains('@') {
        return Err(ClientError::Url("user information isn't allowed in the assistant URL".to_string()));
    }
    if authority.starts_with('[') {
        return Err(ClientError::Url("IPv6 isn't supported; use localhost or 127.0.0.1".to_string()));
    }
    let (host, port_text) = match authority.rsplit_once(':') {
        Some((host, port)) => {
            if host.contains(':') {
                return Err(ClientError::Url("IPv6 isn't supported; use localhost or 127.0.0.1".to_string()));
            }
            (host, Some(port))
        }
        None => (authority, None),
    };
    let host = host.to_ascii_lowercase();
    if host != "localhost" && host != "127.0.0.1" {
        return Err(ClientError::Url(format!("host must be localhost or 127.0.0.1, not '{host}'")));
    }
    let port = match port_text {
        Some(port) => port.parse::<u16>().map_err(|_| ClientError::Url(format!("invalid port '{port}'")))?,
        None => 80,
    };
    if port == 0 {
        return Err(ClientError::Url("port must be 1-65535, not 0".to_string()));
    }
    let path = match path {
        "" | "/" => "/mcp".to_string(),
        "/mcp" => "/mcp".to_string(),
        other => return Err(ClientError::Url(format!("path must be / or /mcp, not '{other}'"))),
    };
    Ok(Endpoint { host, port, path })
}

/// URL from `explicit`, else `PATH_OF_SLOP_ASSISTANT_URL`.
pub fn resolve_url(explicit: Option<&str>) -> Result<String, ClientError> {
    resolve_url_with(explicit, std::env::var(ASSISTANT_URL_ENV).ok())
}

fn resolve_url_with(explicit: Option<&str>, env: Option<String>) -> Result<String, ClientError> {
    if let Some(url) = explicit {
        if url.trim().is_empty() {
            return Err(ClientError::Config("--url is empty".to_string()));
        }
        return Ok(url.trim().to_string());
    }
    if let Some(url) = env.filter(|url| !url.trim().is_empty()) {
        return Ok(url.trim().to_string());
    }
    Err(ClientError::Config(format!(
        "no assistant URL: pass --url or set {ASSISTANT_URL_ENV} (the running app's get_capabilities/info shows it)"
    )))
}

pub struct Client {
    endpoint: Endpoint,
    next_id: AtomicU64,
}

impl Client {
    pub fn new(url: &str) -> Result<Client, ClientError> {
        Ok(Client { endpoint: parse_url(url)?, next_id: AtomicU64::new(0) })
    }

    pub fn from_env() -> Result<Client, ClientError> {
        Client::new(&resolve_url(None)?)
    }

    pub fn url(&self) -> String {
        self.endpoint.url()
    }

    fn request(&self, method: &str, params: Option<&Value>) -> Result<Value, ClientError> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed) + 1;
        let mut request = json!({ "jsonrpc": "2.0", "id": id, "method": method });
        if let Some(params) = params {
            request["params"] = params.clone();
        }
        let body = serde_json::to_vec(&request).map_err(|error| ClientError::Json(error.to_string()))?;

        let mut stream = TcpStream::connect((self.endpoint.host.as_str(), self.endpoint.port))
            .map_err(|error| ClientError::Io(format!("can't connect to {}: {error}", self.endpoint.url())))?;
        stream
            .set_read_timeout(Some(READ_TIMEOUT))
            .and_then(|_| stream.set_write_timeout(Some(WRITE_TIMEOUT)))
            .map_err(|error| ClientError::Io(format!("can't configure the connection to {}: {error}", self.endpoint.url())))?;

        let head = format!(
            "POST {} HTTP/1.1\r\nHost: {}\r\nContent-Type: application/json\r\nAccept: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            self.endpoint.path,
            self.endpoint.host_header(),
            body.len()
        );
        stream.write_all(head.as_bytes()).and_then(|_| stream.write_all(&body)).map_err(|error| ClientError::Io(format!("can't send to {}: {error}", self.endpoint.url())))?;
        let _ = stream.shutdown(Shutdown::Write);

        let (status, response_body) = read_response(&mut stream)?;
        if status != 200 {
            return Err(ClientError::Http { status, body: String::from_utf8_lossy(&response_body).into_owned() });
        }
        let value: Value = serde_json::from_slice(&response_body).map_err(|error| ClientError::Json(error.to_string()))?;
        let response = value.as_object().ok_or_else(|| ClientError::Protocol("JSON-RPC response isn't an object".to_string()))?;
        if let Some(error) = response.get("error") {
            let code = error.get("code").and_then(Value::as_i64).unwrap_or(-32603);
            let message = error.get("message").and_then(Value::as_str).unwrap_or("unknown error").to_string();
            return Err(ClientError::Rpc { code, message, data: error.get("data").cloned() });
        }
        match response.get("id") {
            Some(Value::Number(number)) if number.as_u64() == Some(id) => {}
            other => return Err(ClientError::Protocol(format!("response id {other:?} doesn't match request {id}"))),
        }
        response.get("result").cloned().ok_or_else(|| ClientError::Protocol("JSON-RPC response has no result".to_string()))
    }

    pub fn initialize(&self) -> Result<Value, ClientError> {
        self.request(
            "initialize",
            Some(&json!({
                "protocolVersion": "2025-03-26",
                "capabilities": {},
                "clientInfo": { "name": "pob-engine", "version": env!("CARGO_PKG_VERSION") },
            })),
        )
    }

    pub fn list_tools(&self) -> Result<Vec<Value>, ClientError> {
        let result = self.request("tools/list", Some(&json!({})))?;
        result
            .get("tools")
            .and_then(Value::as_array)
            .cloned()
            .ok_or_else(|| ClientError::Protocol("tools/list result has no tools array".to_string()))
    }

    pub fn call_tool(&self, name: &str, arguments: &Value) -> Result<ToolResult, ClientError> {
        if !arguments.is_object() {
            return Err(ClientError::Input(format!("tool '{name}' arguments must be a JSON object")));
        }
        let raw = self.request("tools/call", Some(&json!({ "name": name, "arguments": arguments })))?;
        let is_error = raw.get("isError").and_then(Value::as_bool).unwrap_or(false);
        let content = raw.get("content").cloned().unwrap_or(Value::Null);
        let text = content
            .as_array()
            .map(|items| {
                items
                    .iter()
                    .filter_map(|item| item.get("text").and_then(Value::as_str))
                    .collect::<Vec<_>>()
                    .join("\n")
            })
            .unwrap_or_default();
        let value = if text.is_empty() { None } else { serde_json::from_str(&text).ok() };
        Ok(ToolResult { is_error, content, text, value, raw })
    }

    pub fn call_tool_json(&self, name: &str, arguments: &Value) -> Result<Value, ClientError> {
        let result = self.call_tool(name, arguments)?;
        if result.is_error {
            return Err(ClientError::Tool { name: name.to_string(), message: result.text });
        }
        match result.value {
            Some(value) => Ok(value),
            None if result.text.is_empty() => Ok(Value::Null),
            None => Ok(Value::String(result.text)),
        }
    }
}

fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|window| window == needle)
}

fn read_response(stream: &mut TcpStream) -> Result<(u16, Vec<u8>), ClientError> {
    let mut data = Vec::new();
    let mut chunk = [0u8; 8192];
    let header_end = loop {
        if let Some(position) = find_bytes(&data, b"\r\n\r\n") {
            break position;
        }
        if data.len() > MAX_HEADERS {
            return Err(ClientError::Protocol("response headers are too large".to_string()));
        }
        let read = stream.read(&mut chunk).map_err(|error| ClientError::Io(format!("can't read the response: {error}")))?;
        if read == 0 {
            return Err(ClientError::Protocol("connection closed before response headers".to_string()));
        }
        data.extend_from_slice(&chunk[..read]);
    };
    let head = std::str::from_utf8(&data[..header_end]).map_err(|_| ClientError::Protocol("response headers aren't text".to_string()))?;
    let mut lines = head.split("\r\n");
    let status_line = lines.next().ok_or_else(|| ClientError::Protocol("missing HTTP status line".to_string()))?;
    let mut parts = status_line.split_whitespace();
    let version = parts.next().unwrap_or("");
    if !version.starts_with("HTTP/") {
        return Err(ClientError::Protocol(format!("bad HTTP status line '{status_line}'")));
    }
    let status = parts
        .next()
        .and_then(|status| status.parse::<u16>().ok())
        .ok_or_else(|| ClientError::Protocol(format!("bad HTTP status line '{status_line}'")))?;
    let mut content_length: Option<usize> = None;
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            let name = name.trim();
            if name.eq_ignore_ascii_case("content-length") {
                if content_length.is_some() {
                    return Err(ClientError::Protocol("multiple Content-Length headers".to_string()));
                }
                let length = value
                    .trim()
                    .parse::<usize>()
                    .map_err(|_| ClientError::Protocol(format!("invalid Content-Length '{}'", value.trim())))?;
                if length > MAX_BODY {
                    return Err(ClientError::Protocol(format!("response body is too large ({length} bytes)")));
                }
                content_length = Some(length);
            }
            if name.eq_ignore_ascii_case("transfer-encoding") && value.to_ascii_lowercase().contains("chunked") {
                return Err(ClientError::Protocol("chunked responses aren't supported".to_string()));
            }
        }
    }
    let body_start = header_end + 4;
    let body = match content_length {
        Some(length) => {
            while data.len() < body_start + length {
                let read = stream.read(&mut chunk).map_err(|error| ClientError::Io(format!("can't read the response body: {error}")))?;
                if read == 0 {
                    return Err(ClientError::Protocol(format!(
                        "connection closed before the full response body ({} of {length} bytes)",
                        data.len().saturating_sub(body_start)
                    )));
                }
                data.extend_from_slice(&chunk[..read]);
            }
            data[body_start..body_start + length].to_vec()
        }
        None => {
            loop {
                let read = stream.read(&mut chunk).map_err(|error| ClientError::Io(format!("can't read the response body: {error}")))?;
                if read == 0 {
                    break;
                }
                if data.len() + read - body_start > MAX_BODY {
                    return Err(ClientError::Protocol("response body is too large".to_string()));
                }
                data.extend_from_slice(&chunk[..read]);
            }
            data[body_start..].to_vec()
        }
    };
    Ok((status, body))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn urls_validate_loopback_and_endpoint() {
        let endpoint = parse_url("http://127.0.0.1:4321").expect("loopback URL");
        assert_eq!(endpoint, Endpoint { host: "127.0.0.1".to_string(), port: 4321, path: "/mcp".to_string() });
        assert_eq!(endpoint.host_header(), "127.0.0.1:4321");
        assert_eq!(parse_url(" http://LOCALHOST:4321/ ").expect("root path").path, "/mcp");
        assert_eq!(parse_url("http://localhost:4321/mcp").expect("MCP path").path, "/mcp");
        assert_eq!(parse_url("http://127.0.0.1").expect("default port").port, 80);

        for bad in [
            "",
            "not a url",
            "ftp://127.0.0.1:4321",
            "https://127.0.0.1:4321",
            "http://example.com:4321",
            "http://127.0.0.1.evil:4321",
            "http://user@127.0.0.1:4321",
            "http://127.0.0.1:notaport",
            "http://127.0.0.1:0",
            "http://127.0.0.1:70000",
            "http://[::1]:4321",
            "http://127.0.0.1:4321/other",
            "http://127.0.0.1:4321/mcp?x=1",
            "http://127.0.0.1:4321#frag",
            "http://127.0.0.1:4321 mcp",
        ] {
            assert!(parse_url(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn url_selection_prefers_explicit_then_env() {
        assert_eq!(resolve_url_with(Some(" http://127.0.0.1:1 "), Some("http://127.0.0.1:2".to_string())).unwrap(), "http://127.0.0.1:1");
        assert_eq!(resolve_url_with(None, Some(" http://127.0.0.1:2 ".to_string())).unwrap(), "http://127.0.0.1:2");
        assert!(resolve_url_with(None, Some("  ".to_string())).is_err());
        assert!(resolve_url_with(None, None).is_err());
        assert!(resolve_url_with(Some("  "), Some("http://127.0.0.1:2".to_string())).is_err());
    }
}
