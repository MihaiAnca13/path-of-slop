//! Trade search, listing fetch, market prices and owned resources.
//!
//! All money/price code here is an adapter: live requests use `reqwest::blocking` only when no injected
//! `response`/`responses`/`cache` transport was supplied, and every conversion uses an explicit observed rate.

use crate::MarketHost;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, VecDeque};
use std::io::Write;
use std::ops::Deref;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const DEFAULT_TRADE_API: &str = "https://www.pathofexile.com/api/trade2";
const TRADE_SITE: &str = "https://www.pathofexile.com/trade2/search";
const POE_NINJA_SITE: &str = "https://poe.ninja";
/// Official hosts outbound trade/market requests may call. Everything else is refused.
const ALLOWED_OUTBOUND_SUFFIXES: [&str; 2] = ["pathofexile.com", "poe.ninja"];
/// Set to 1 for local test servers only; allows loopback http/https URLs.
const ALLOW_LOCAL_MARKET_URLS_ENV: &str = "PATH_OF_SLOP_ALLOW_LOCAL_MARKET_URLS";

fn allow_local_market_urls() -> bool {
    std::env::var(ALLOW_LOCAL_MARKET_URLS_ENV).map(|value| value == "1").unwrap_or(false)
}

fn is_loopback_host(host: &str) -> bool {
    let host = host.trim_start_matches('[').trim_end_matches(']');
    host.eq_ignore_ascii_case("localhost")
        || host
            .parse::<std::net::IpAddr>()
            .map(|address| address.is_loopback())
            .unwrap_or(false)
}

fn is_pathofexile_host(host: &str) -> bool {
    let lower = host.to_ascii_lowercase();
    lower == "pathofexile.com" || lower.ends_with(".pathofexile.com")
}

fn is_sensitive_key(key: &str) -> bool {
    let lower = key.to_ascii_lowercase();
    ["token", "key", "secret", "password", "passwd", "auth", "cookie", "session", "credential", "signature"]
        .iter()
        .any(|part| lower.contains(part))
}

/// Removes userinfo and redacts credential-looking query values before a URL appears in diagnostics.
fn redact_url(url: &str) -> String {
    let Ok(mut parsed) = reqwest::Url::parse(url) else {
        return url.to_string();
    };
    if !parsed.username().is_empty() {
        let _ = parsed.set_username("");
    }
    if parsed.password().is_some() {
        let _ = parsed.set_password(None);
    }
    if parsed.query().is_some() {
        let pairs: Vec<(String, String)> = parsed
            .query_pairs()
            .map(|(key, value)| {
                if is_sensitive_key(&key) {
                    (key.into_owned(), "REDACTED".to_string())
                } else {
                    (key.into_owned(), value.into_owned())
                }
            })
            .collect();
        parsed.query_pairs_mut().clear().extend_pairs(pairs.iter().map(|(key, value)| (key.as_str(), value.as_str())));
    }
    parsed.to_string()
}

fn redact_secrets_in(text: &str, secrets: &[String]) -> String {
    let mut out = text.to_string();
    for secret in secrets {
        if secret.len() >= 3 && out.contains(secret) {
            out = out.replace(secret, "[redacted]");
        }
    }
    out
}

/// Structured market failure. Public entry points serialize this into their `Err(String)` so callers and saved
/// diagnostics get status, retry timing, rate-limit state and redacted endpoints rather than an opaque sentence.
#[derive(Clone, Debug)]
struct MarketError {
    kind: String,
    message: String,
    status: Option<u16>,
    retry_after: Option<u64>,
    retry_at: Option<u64>,
    rate_limit: Option<Value>,
    retryable: bool,
    code: Option<Value>,
    provider: Option<String>,
    league: Option<String>,
    url: Option<String>,
    auth: Option<Value>,
    details: Map<String, Value>,
}

impl MarketError {
    fn new(kind: &str, message: impl Into<String>) -> Self {
        Self {
            kind: kind.to_string(),
            message: message.into(),
            status: None,
            retry_after: None,
            retry_at: None,
            rate_limit: None,
            retryable: false,
            code: None,
            provider: None,
            league: None,
            url: None,
            auth: None,
            details: Map::new(),
        }
    }

    fn invalid(message: impl Into<String>) -> Self {
        Self::new("invalid_request", message)
    }

    fn offline(message: impl Into<String>) -> Self {
        Self::new("offline", message)
    }

    fn auth(message: impl Into<String>) -> Self {
        Self::new("authentication_required", message)
    }

    fn with_status(mut self, status: u16) -> Self {
        self.status = Some(status);
        self
    }

    fn with_retry(mut self, retry_after: Option<u64>, retry_at: Option<u64>) -> Self {
        self.retry_after = retry_after;
        self.retry_at = retry_at;
        self
    }

    fn with_retryable(mut self, retryable: bool) -> Self {
        self.retryable = retryable;
        self
    }

    fn with_rate_limit(mut self, rate_limit: Option<Value>) -> Self {
        self.rate_limit = rate_limit;
        self
    }

    fn with_url(mut self, url: &str) -> Self {
        if !url.is_empty() {
            self.url = Some(redact_url(url));
        }
        self
    }

    fn with_provider(mut self, provider: &str) -> Self {
        self.provider = Some(provider.to_string());
        self
    }

    fn with_league(mut self, league: Option<&str>) -> Self {
        self.league = league.map(str::to_string);
        self
    }

    fn with_auth(mut self, auth: Option<Value>) -> Self {
        self.auth = auth;
        self
    }

    fn with_detail(mut self, key: &str, value: Value) -> Self {
        self.details.insert(key.to_string(), value);
        self
    }

    fn to_detail(&self) -> Value {
        let mut object = Map::new();
        object.insert("kind".to_string(), json!(self.kind));
        object.insert("message".to_string(), json!(self.message));
        object.insert("retryable".to_string(), json!(self.retryable));
        if let Some(status) = self.status {
            object.insert("status".to_string(), json!(status));
        }
        if let Some(retry_after) = self.retry_after {
            object.insert("retryAfter".to_string(), json!(retry_after));
            object.insert("retryAfterSeconds".to_string(), json!(retry_after));
        }
        if let Some(retry_at) = self.retry_at {
            object.insert("retryAt".to_string(), json!(retry_at));
        }
        if let Some(rate_limit) = &self.rate_limit {
            object.insert("rateLimit".to_string(), rate_limit.clone());
        }
        if self.kind == "rate_limited" || self.status == Some(429) {
            object.insert("rateLimited".to_string(), json!(true));
        }
        if let Some(code) = &self.code {
            object.insert("code".to_string(), code.clone());
        }
        if let Some(provider) = &self.provider {
            object.insert("provider".to_string(), json!(provider));
        }
        if let Some(league) = &self.league {
            object.insert("league".to_string(), json!(league));
        }
        if let Some(url) = &self.url {
            object.insert("url".to_string(), json!(url));
        }
        if let Some(auth) = &self.auth {
            object.insert("auth".to_string(), auth.clone());
        }
        for (key, value) in &self.details {
            object.insert(key.clone(), value.clone());
        }
        Value::Object(object)
    }

    fn to_value(&self) -> Value {
        let detail = self.to_detail();
        let mut object = Map::new();
        object.insert("ok".to_string(), json!(false));
        object.insert("error".to_string(), json!(self.message));
        if let Value::Object(fields) = detail {
            for (key, value) in fields {
                object.insert(key, value);
            }
        }
        Value::Object(object)
    }

    fn into_public_string(self) -> String {
        serde_json::to_string(&self.to_value()).unwrap_or(self.message)
    }
}

impl std::fmt::Display for MarketError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for MarketError {}

impl Deref for MarketError {
    type Target = str;
    fn deref(&self) -> &Self::Target {
        &self.message
    }
}

/// Only https on official hosts is allowed for outbound requests. Loopback http/https is allowed only with the
/// explicit test environment variable; injected responses/pasted/cache data never create a live transport.
fn check_outbound_url(url: &str, allow_local: bool) -> Result<(), String> {
    let shown = redact_url(url);
    let parsed = reqwest::Url::parse(url).map_err(|error| format!("invalid market URL '{shown}': {error}"))?;
    let scheme = parsed.scheme();
    let host = parsed.host_str().ok_or_else(|| format!("market URL '{shown}' has no host"))?;
    let lower = host.to_ascii_lowercase();
    let official = ALLOWED_OUTBOUND_SUFFIXES
        .iter()
        .any(|suffix| lower == *suffix || lower.ends_with(&format!(".{suffix}")));
    if scheme == "https" && official {
        return Ok(());
    }
    if allow_local && is_loopback_host(&lower) && (scheme == "https" || scheme == "http") {
        return Ok(());
    }
    Err(format!(
        "refusing outbound market request to '{shown}': only https URLs on official hosts ({}) are allowed; loopback http/https is allowed only when {ALLOW_LOCAL_MARKET_URLS_ENV}=1 or responses are injected",
        ALLOWED_OUTBOUND_SUFFIXES.iter().map(|suffix| format!("*.{suffix}")).collect::<Vec<_>>().join(", ")
    ))
}

fn now_secs() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn parse_month(text: &str) -> Option<u32> {
    match text.to_ascii_lowercase().as_str() {
        "jan" => Some(1),
        "feb" => Some(2),
        "mar" => Some(3),
        "apr" => Some(4),
        "may" => Some(5),
        "jun" => Some(6),
        "jul" => Some(7),
        "aug" => Some(8),
        "sep" => Some(9),
        "oct" => Some(10),
        "nov" => Some(11),
        "dec" => Some(12),
        _ => None,
    }
}

fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let year = year - i64::from(month <= 2);
    let era = if year >= 0 { year } else { year - 399 } / 400;
    let year_of_era = year - era * 400;
    let month_index = i64::from(month) + if month > 2 { -3 } else { 9 };
    let day_of_year = (153 * month_index + 2) / 5 + i64::from(day) - 1;
    let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    era * 146097 + day_of_era - 719468
}

/// Parses an HTTP Date header (RFC 7231 IMF-fixdate) to Unix seconds.
fn parse_http_date(text: &str) -> Option<u64> {
    let mut parts = text.trim().split_whitespace();
    let _weekday = parts.next()?;
    let day = parts.next()?.parse::<u32>().ok()?;
    let month = parse_month(parts.next()?)?;
    let year = parts.next()?.parse::<i64>().ok()?;
    let mut clock = parts.next()?.split(':');
    let hour = clock.next()?.parse::<u64>().ok()?;
    let minute = clock.next()?.parse::<u64>().ok()?;
    let second = clock.next()?.parse::<u64>().ok()?;
    let days = days_from_civil(year, month, day);
    if days < 0 || hour > 23 || minute > 59 || second > 60 {
        return None;
    }
    Some((days as u64) * 86400 + hour * 3600 + minute * 60 + second)
}

/// Parses `YYYY-MM-DDTHH:MM:SS` timestamps (UTC) used by JSON providers.
fn parse_iso8601_utc(text: &str) -> Option<u64> {
    let trimmed = text.trim();
    let (date, time) = trimmed.split_once('T').or_else(|| trimmed.split_once(' '))?;
    let mut date_parts = date.split('-');
    let year = date_parts.next()?.parse::<i64>().ok()?;
    let month = date_parts.next()?.parse::<u32>().ok()?;
    let day = date_parts.next()?.parse::<u32>().ok()?;
    let time = time.trim_end_matches('Z').split('.').next()?;
    let mut clock = time.split(':');
    let hour = clock.next()?.parse::<u64>().ok()?;
    let minute = clock.next()?.parse::<u64>().ok()?;
    let second = clock.next()?.parse::<u64>().ok()?;
    let days = days_from_civil(year, month, day);
    if days < 0 || hour > 23 || minute > 59 || second > 60 {
        return None;
    }
    Some((days as u64) * 86400 + hour * 3600 + minute * 60 + second)
}

fn parse_observation_time(value: &Value) -> (Option<u64>, Option<String>) {
    match value {
        Value::Number(number) => (number.as_u64().or_else(|| number.as_f64().filter(|v| *v >= 0.0).map(|v| v as u64)), None),
        Value::String(text) => {
            let trimmed = text.trim();
            if let Ok(seconds) = trimmed.parse::<u64>() {
                (Some(seconds), None)
            } else if let Some(seconds) = parse_iso8601_utc(trimmed) {
                (Some(seconds), Some(trimmed.to_string()))
            } else if !trimmed.is_empty() {
                (None, Some(trimmed.to_string()))
            } else {
                (None, None)
            }
        }
        _ => (None, None),
    }
}

#[derive(Clone, Debug)]
struct HttpResponse {
    status: u16,
    headers: HashMap<String, String>,
    body: String,
}

trait HttpTransport {
    fn request(&mut self, method: &str, url: &str, body: Option<&str>) -> Result<HttpResponse, MarketError>;

    fn redact(&self, text: &str) -> String {
        text.to_string()
    }

    fn auth_summary(&self) -> Option<Value> {
        None
    }
}

/// Caller-supplied or saved account credentials. Secrets are kept only in this struct for request headers and
/// redaction; diagnostics receive `summary`, which never contains a token or header value.
#[derive(Clone, Debug)]
struct AuthConfig {
    explicit_headers: Vec<(String, String)>,
    saved_poe_token: Option<String>,
    saved_poe_refresh: Option<String>,
    saved_poe_file: Option<PathBuf>,
    saved_poe_expiry: u64,
    saved_poe_needs_refresh: bool,
    require_saved_poe: bool,
    use_saved_poe: bool,
    secrets: Vec<String>,
    summary: Value,
}

impl AuthConfig {
    #[cfg(test)]
    fn none() -> Self {
        Self {
            explicit_headers: Vec::new(),
            saved_poe_token: None,
            saved_poe_refresh: None,
            saved_poe_file: None,
            saved_poe_expiry: 0,
            saved_poe_needs_refresh: false,
            require_saved_poe: false,
            use_saved_poe: false,
            secrets: Vec::new(),
            summary: json!({
                "mode": "none",
                "source": [],
                "authenticated": false,
                "headerNames": [],
                "redacted": true,
                "savedLoginConfigured": false,
                "savedLoginExpired": false,
                "savedLoginRefreshAvailable": false,
                "savedLoginRefreshed": false,
            }),
        }
    }

    fn redact(&self, text: &str) -> String {
        redact_secrets_in(text, &self.secrets)
    }

    fn headers_for_url(&self, url: &str) -> Result<Vec<(String, String)>, MarketError> {
        let parsed = reqwest::Url::parse(url)
            .map_err(|error| MarketError::invalid(format!("invalid market URL '{}': {error}", redact_url(url))))?;
        let host = parsed.host_str().unwrap_or("").to_ascii_lowercase();
        let poe_host = is_pathofexile_host(&host);
        let mut headers = self.explicit_headers.clone();
        let has_authorization = headers.iter().any(|(name, _)| name.eq_ignore_ascii_case("authorization"));
        if self.require_saved_poe && !poe_host {
            return Err(MarketError::auth("saved Path of Exile account credentials can only be sent to official pathofexile.com hosts").with_url(url));
        }
        if self.use_saved_poe && poe_host && !has_authorization {
            match &self.saved_poe_token {
                Some(token) => headers.push(("Authorization".to_string(), format!("Bearer {token}"))),
                None if self.require_saved_poe => {
                    return Err(MarketError::auth(
                        "Path of Exile hasn't authorized this account yet; use the Log in button or supply pasted/cached prices",
                    )
                    .with_url(url));
                }
                None => {}
            }
        }
        Ok(headers)
    }
}

fn validate_header(name: &str, value: &str) -> Result<(), MarketError> {
    if name.is_empty() || !name.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-') {
        return Err(MarketError::invalid("invalid credential header name"));
    }
    let lower = name.to_ascii_lowercase();
    if matches!(
        lower.as_str(),
        "host" | "content-length" | "connection" | "transfer-encoding" | "upgrade" | "te" | "trailer" | "proxy-connection"
    ) {
        return Err(MarketError::invalid(format!("header '{lower}' is managed by the transport and cannot be supplied")));
    }
    if value.contains('\r') || value.contains('\n') || value.len() > 8192 {
        return Err(MarketError::invalid(format!("invalid value for header '{lower}'")));
    }
    Ok(())
}

fn add_auth_header(
    headers: &mut Vec<(String, String)>,
    secrets: &mut Vec<String>,
    names: &mut Vec<String>,
    name: &str,
    value: &str,
) -> Result<(), MarketError> {
    validate_header(name, value)?;
    headers.retain(|(existing, _)| !existing.eq_ignore_ascii_case(name));
    headers.push((name.to_string(), value.to_string()));
    if value.len() >= 3 {
        secrets.push(value.to_string());
        if let Some(token) = value.strip_prefix("Bearer ").or_else(|| value.strip_prefix("bearer ")) {
            if token.len() >= 3 {
                secrets.push(token.to_string());
            }
        }
    }
    let lower = name.to_ascii_lowercase();
    if !names.iter().any(|existing| existing == &lower) {
        names.push(lower);
    }
    Ok(())
}

fn xml_attribute(xml: &str, name: &str) -> Option<String> {
    let lower = xml.to_ascii_lowercase();
    let needle = format!("{}=\"", name.to_ascii_lowercase());
    let at = lower.find(&needle)? + needle.len();
    let end = xml[at..].find('"')? + at;
    Some(xml[at..end].replace("&quot;", "\"").replace("&amp;", "&"))
}

struct SavedPoeLogin {
    token: String,
    refresh_token: Option<String>,
    expiry: u64,
    expired: bool,
}

fn parse_saved_poe_login(xml: &str, now: u64) -> Option<SavedPoeLogin> {
    let token = xml_attribute(xml, "lastToken")?;
    if token.is_empty() {
        return None;
    }
    let refresh_token = xml_attribute(xml, "lastRefreshToken").filter(|value| !value.is_empty());
    let expiry = xml_attribute(xml, "tokenExpiry").and_then(|text| text.parse::<u64>().ok()).unwrap_or(0);
    let expired = expiry != 0 && expiry <= now.saturating_add(60);
    Some(SavedPoeLogin { token, refresh_token, expiry, expired })
}

fn percent_encode_form(text: &str) -> String {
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

fn replace_xml_attribute(xml: &str, name: &str, value: &str) -> String {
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

fn update_saved_login_xml(xml: &str, access: &str, refresh: Option<&str>, expiry: u64) -> String {
    let mut updated = replace_xml_attribute(xml, "lastToken", access);
    if let Some(refresh) = refresh {
        updated = replace_xml_attribute(&updated, "lastRefreshToken", refresh);
    }
    replace_xml_attribute(&updated, "tokenExpiry", &expiry.to_string())
}

static SETTINGS_TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

fn replace_file_with(
    path: &Path,
    contents: &str,
    rename: &mut dyn FnMut(&Path, &Path) -> std::io::Result<()>,
) -> Result<(), String> {
    let parent = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .ok_or_else(|| format!("can't save {}: the file has no parent folder", path.display()))?;
    let name = path.file_name().and_then(|name| name.to_str()).unwrap_or("Settings.xml");
    let counter = SETTINGS_TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let temporary = parent.join(format!(".{name}.{}.{}.tmp", std::process::id(), counter));
    let write_result = (|| -> std::io::Result<()> {
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).open(&temporary)?;
        file.write_all(contents.as_bytes())?;
        file.sync_all()?;
        if let Ok(metadata) = std::fs::metadata(path) {
            std::fs::set_permissions(&temporary, metadata.permissions())?;
        }
        Ok(())
    })();
    if let Err(error) = write_result {
        let _ = std::fs::remove_file(&temporary);
        return Err(format!("can't write saved Path of Exile settings {}: {error}", path.display()));
    }
    let result = match rename(&temporary, path) {
        Ok(()) => Ok(()),
        Err(first_error) => {
            if !path.exists() {
                Err(format!("can't save Path of Exile settings {}: {first_error}", path.display()))
            } else {
                let backup = parent.join(format!(".{name}.{}.{}.bak", std::process::id(), counter));
                match rename(path, &backup) {
                    Err(error) => Err(format!(
                        "can't save Path of Exile settings {}: {first_error}; can't move the existing file aside: {error}",
                        path.display()
                    )),
                    Ok(()) => match rename(&temporary, path) {
                        Ok(()) => {
                            let _ = std::fs::remove_file(&backup);
                            Ok(())
                        }
                        Err(second_error) => match rename(&backup, path) {
                            Ok(()) => Err(format!(
                                "can't save Path of Exile settings {}: {second_error}; the existing file was kept",
                                path.display()
                            )),
                            Err(restore_error) => Err(format!(
                                "can't save Path of Exile settings {}: {second_error}; restoring the existing file failed: {restore_error}",
                                path.display()
                            )),
                        },
                    },
                }
            }
        }
    };
    if result.is_err() {
        let _ = std::fs::remove_file(&temporary);
    }
    result
}

fn replace_file_safely(path: &Path, contents: &str) -> Result<(), String> {
    replace_file_with(path, contents, &mut |from, to| std::fs::rename(from, to))
}

fn persist_saved_login(file: &Path, access: &str, refresh: Option<&str>, expiry: u64) -> Result<(), String> {
    let xml = std::fs::read_to_string(file)
        .map_err(|error| format!("can't read Path of Exile settings {}: {error}", file.display()))?;
    let updated = update_saved_login_xml(&xml, access, refresh, expiry);
    replace_file_safely(file, &updated)
}

fn poe_settings_file(shared: &dyn MarketHost) -> Option<PathBuf> {
    let documents = shared.documents_dir();
    let installed = documents.map(|dir| dir.join("Path of Building (PoE2)").join("Settings.xml"));
    let checkout = shared.pob_root().map(|root| root.join("src").join("Settings.xml"));
    match (&installed, &checkout) {
        (Some(file), _) if file.is_file() => installed,
        (_, Some(file)) if file.is_file() => checkout,
        _ => installed.or(checkout),
    }
}

fn build_auth(shared: Option<&dyn MarketHost>, args: &Value) -> Result<AuthConfig, MarketError> {
    let mut explicit_headers: Vec<(String, String)> = Vec::new();
    let mut secrets: Vec<String> = Vec::new();
    let mut header_names: Vec<String> = Vec::new();
    let mut sources: Vec<String> = Vec::new();
    let mut mode = "none".to_string();
    let mut use_saved_poe = args
        .get("useSavedLogin")
        .and_then(Value::as_bool)
        .or_else(|| args.pointer("/live/useSavedLogin").and_then(Value::as_bool))
        .unwrap_or(true);
    let mut require_saved_poe = false;

    for pointer in ["/headers", "/http/headers", "/live/headers"] {
        if let Some(map) = args.pointer(pointer).and_then(Value::as_object) {
            for (name, value) in map {
                let Some(text) = value.as_str() else {
                    return Err(MarketError::invalid(format!("credential header '{name}' must be a string")));
                };
                add_auth_header(&mut explicit_headers, &mut secrets, &mut header_names, name, text)?;
                if !sources.iter().any(|source| source == "headers") {
                    sources.push("headers".to_string());
                }
                if mode == "none" {
                    mode = "headers".to_string();
                }
            }
        }
    }

    for (key, header) in [("token", "Authorization"), ("accessToken", "Authorization"), ("apiKey", "X-API-Key")] {
        if let Some(value) = args.get(key).and_then(Value::as_str).filter(|text| !text.is_empty()) {
            let header_value = if header == "Authorization" { format!("Bearer {value}") } else { value.to_string() };
            add_auth_header(&mut explicit_headers, &mut secrets, &mut header_names, header, &header_value)?;
            mode = if header == "Authorization" { "bearer" } else { "header" }.to_string();
            if !sources.iter().any(|source| source == "caller") {
                sources.push("caller".to_string());
            }
        }
    }

    let auth_value = args
        .get("auth")
        .or_else(|| args.get("credentials"))
        .or_else(|| args.pointer("/live/auth"))
        .or_else(|| args.pointer("/http/auth"));
    if let Some(value) = auth_value {
        match value {
            Value::String(text) => {
                let lower = text.trim().to_ascii_lowercase();
                if matches!(lower.as_str(), "poe" | "account" | "saved" | "oauth" | "accounttoken" | "savedaccount") {
                    require_saved_poe = true;
                    use_saved_poe = true;
                    mode = "account".to_string();
                    if !sources.iter().any(|source| source == "savedAccount") {
                        sources.push("savedAccount".to_string());
                    }
                } else if matches!(lower.as_str(), "none" | "off" | "anonymous") {
                    use_saved_poe = false;
                    mode = "none".to_string();
                } else {
                    return Err(MarketError::invalid(
                        "unsupported credential/auth value; use 'account', 'none', or an object such as { type: 'bearer', token } or { type: 'header', name, value }",
                    ));
                }
            }
            Value::Object(object) => {
                let kind = object
                    .get("type")
                    .or_else(|| object.get("kind"))
                    .or_else(|| object.get("scheme"))
                    .or_else(|| object.get("mode"))
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_ascii_lowercase();
                let source_name = object.get("source").and_then(Value::as_str).unwrap_or("").to_ascii_lowercase();
                if matches!(kind.as_str(), "poe" | "account" | "saved" | "oauth" | "accounttoken" | "savedaccount")
                    || (kind.is_empty() && matches!(source_name.as_str(), "account" | "poe" | "saved"))
                {
                    require_saved_poe = true;
                    use_saved_poe = true;
                    mode = "account".to_string();
                    if !sources.iter().any(|source| source == "savedAccount") {
                        sources.push("savedAccount".to_string());
                    }
                } else if matches!(kind.as_str(), "none" | "off" | "anonymous") {
                    use_saved_poe = false;
                    mode = "none".to_string();
                } else if matches!(kind.as_str(), "bearer" | "token" | "oauth2") || (kind.is_empty() && object.get("token").is_some()) {
                    let token = object
                        .get("token")
                        .or_else(|| object.get("accessToken"))
                        .or_else(|| object.get("value"))
                        .and_then(Value::as_str)
                        .filter(|text| !text.is_empty())
                        .ok_or_else(|| MarketError::invalid("bearer auth needs a non-empty token"))?;
                    add_auth_header(
                        &mut explicit_headers,
                        &mut secrets,
                        &mut header_names,
                        "Authorization",
                        &format!("Bearer {token}"),
                    )?;
                    mode = "bearer".to_string();
                    if !sources.iter().any(|source| source == "caller") {
                        sources.push("caller".to_string());
                    }
                } else if matches!(kind.as_str(), "header" | "apikey" | "api_key" | "key")
                    || (kind.is_empty() && object.get("name").is_some() && object.get("value").is_some())
                {
                    let name = object
                        .get("name")
                        .or_else(|| object.get("header"))
                        .and_then(Value::as_str)
                        .unwrap_or("X-API-Key");
                    let value = object
                        .get("value")
                        .or_else(|| object.get("token"))
                        .or_else(|| object.get("key"))
                        .and_then(Value::as_str)
                        .filter(|text| !text.is_empty())
                        .ok_or_else(|| MarketError::invalid(format!("header auth for '{name}' needs a non-empty value")))?;
                    add_auth_header(&mut explicit_headers, &mut secrets, &mut header_names, name, value)?;
                    mode = "header".to_string();
                    if !sources.iter().any(|source| source == "caller") {
                        sources.push("caller".to_string());
                    }
                } else {
                    return Err(MarketError::invalid(
                        "unsupported credential/auth type; use account, bearer, header or none",
                    ));
                }
            }
            _ => return Err(MarketError::invalid("credential/auth must be a string or object")),
        }
    }

    let mut saved_poe_token: Option<String> = None;
    let mut saved_poe_refresh: Option<String> = None;
    let mut saved_poe_file: Option<PathBuf> = None;
    let mut saved_poe_expiry = 0u64;
    let mut saved_poe_needs_refresh = false;
    let mut saved_configured = false;
    let mut saved_expired = false;
    let now = now_secs();
    if use_saved_poe {
        if let Some(shared) = shared {
            if let Some(file) = poe_settings_file(shared) {
                if let Ok(xml) = std::fs::read_to_string(&file) {
                    if let Some(login) = parse_saved_poe_login(&xml, now) {
                        saved_configured = true;
                        if login.expired {
                            saved_expired = true;
                            if let Some(refresh) = login.refresh_token.clone() {
                                if login.token.len() >= 3 {
                                    secrets.push(login.token.clone());
                                }
                                if refresh.len() >= 3 {
                                    secrets.push(refresh.clone());
                                }
                                saved_poe_token = Some(login.token);
                                saved_poe_refresh = Some(refresh);
                                saved_poe_file = Some(file.clone());
                                saved_poe_expiry = login.expiry;
                                saved_poe_needs_refresh = true;
                            } else if require_saved_poe {
                                return Err(MarketError::auth(
                                    "the saved Path of Exile login has expired and has no refresh token; use the Log in button or supply pasted/cached prices",
                                ));
                            }
                        } else {
                            if login.token.len() >= 3 {
                                secrets.push(login.token.clone());
                            }
                            if let Some(refresh) = login.refresh_token.clone() {
                                if refresh.len() >= 3 {
                                    secrets.push(refresh.clone());
                                }
                                saved_poe_refresh = Some(refresh);
                            }
                            saved_poe_file = Some(file.clone());
                            saved_poe_expiry = login.expiry;
                            saved_poe_token = Some(login.token);
                        }
                    }
                }
            }
        }
    }
    if require_saved_poe && saved_poe_token.is_none() {
        return Err(MarketError::auth(
            "no saved Path of Exile login was found; use the Log in button or supply pasted/cached prices",
        ));
    }
    if saved_poe_token.is_some() {
        if !header_names.iter().any(|name| name == "authorization") {
            header_names.push("authorization".to_string());
        }
        if mode == "none" {
            mode = "account".to_string();
        }
        if !sources.iter().any(|source| source == "savedAccount") {
            sources.push("savedAccount".to_string());
        }
    }
    header_names.sort();
    header_names.dedup();
    let authenticated = !header_names.is_empty()
        && header_names.iter().any(|name| {
            matches!(name.as_str(), "authorization" | "cookie" | "x-api-key" | "x-auth-token" | "proxy-authorization")
        });
    let summary = json!({
        "mode": mode,
        "source": sources,
        "authenticated": authenticated,
        "headerNames": header_names,
        "redacted": true,
        "savedLoginConfigured": saved_configured,
        "savedLoginExpired": saved_expired,
        "savedLoginRefreshAvailable": saved_poe_refresh.is_some(),
        "savedLoginRefreshed": false,
    });
    Ok(AuthConfig {
        explicit_headers,
        saved_poe_token,
        saved_poe_refresh,
        saved_poe_file,
        saved_poe_expiry,
        saved_poe_needs_refresh,
        require_saved_poe,
        use_saved_poe,
        secrets,
        summary,
    })
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct CoordBucket {
    rule: String,
    window: u64,
    limit: Option<u64>,
    used: u64,
    remaining: Option<u64>,
    reset_at: u64,
    penalty_timeout: u64,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default)]
struct HostRateState {
    policy: Option<String>,
    buckets: Vec<CoordBucket>,
    retry_at: Option<u64>,
    pending: u64,
    last_rate: Option<Value>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct PendingReservation {
    id: u64,
    acquired_at: u64,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
struct RateCoordinator {
    hosts: HashMap<String, HostRateState>,
    pending: HashMap<String, Vec<PendingReservation>>,
    #[serde(skip)]
    local_pending: HashMap<String, Vec<PendingReservation>>,
    #[serde(skip)]
    dirty: bool,
}

#[derive(Clone, Debug)]
struct RateReservation {
    key: String,
    id: u64,
}

static RATE_COORDINATOR: OnceLock<Mutex<RateCoordinator>> = OnceLock::new();

const RATE_STATE_LOCK_TIMEOUT: Duration = Duration::from_secs(2);
const RATE_STATE_LOCK_POLL: Duration = Duration::from_millis(5);
/// In-flight request reservations older than this are treated as abandoned (for example after a crash).
const RATE_RESERVATION_TTL_SECS: u64 = 300;

struct RateStateLock {
    file: std::fs::File,
}

impl Drop for RateStateLock {
    fn drop(&mut self) {
        let _ = self.file.unlock();
    }
}

fn rate_state_path() -> Option<PathBuf> {
    if let Ok(value) = std::env::var("PATH_OF_SLOP_MARKET_RATE_STATE") {
        let trimmed = value.trim();
        if !trimmed.is_empty() {
            return Some(PathBuf::from(trimmed));
        }
    }
    #[cfg(test)]
    {
        None
    }
    #[cfg(not(test))]
    {
        Some(crate::assistant_state::default_path().with_file_name("market-rate-limits.json"))
    }
}

fn rate_lock_path(path: &Path) -> PathBuf {
    let name = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "market-rate-limits.json".to_string());
    let lock_name = format!(".{name}.lock");
    match path.parent().filter(|parent| !parent.as_os_str().is_empty()) {
        Some(parent) => parent.join(lock_name),
        None => PathBuf::from(lock_name),
    }
}

/// OS advisory locks are released by the kernel when a process exits, so a crashed holder never leaves a
/// stale lock behind. The sidecar lock file itself is kept in place to avoid unlinking a lock another
/// process is waiting on.
fn lock_rate_state(path: &Path) -> Option<RateStateLock> {
    if let Some(parent) = path.parent().filter(|parent| !parent.as_os_str().is_empty()) {
        let _ = std::fs::create_dir_all(parent);
    }
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .open(rate_lock_path(path))
        .ok()?;
    let deadline = Instant::now() + RATE_STATE_LOCK_TIMEOUT;
    loop {
        match file.try_lock() {
            Ok(()) => return Some(RateStateLock { file }),
            Err(std::fs::TryLockError::WouldBlock) => {
                if Instant::now() >= deadline {
                    return None;
                }
                std::thread::sleep(RATE_STATE_LOCK_POLL);
            }
            Err(std::fs::TryLockError::Error(_)) => return None,
        }
    }
}

fn load_rate_state_from(path: &std::path::Path) -> Option<RateCoordinator> {
    let text = std::fs::read_to_string(path).ok()?;
    serde_json::from_str::<RateCoordinator>(&text).ok()
}

fn save_rate_state_to(path: &std::path::Path, coordinator: &RateCoordinator) -> bool {
    let Ok(text) = serde_json::to_string(coordinator) else {
        return false;
    };
    if let Some(parent) = path.parent().filter(|parent| !parent.as_os_str().is_empty()) {
        let _ = std::fs::create_dir_all(parent);
    }
    let parent = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let name = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "market-rate-limits.json".to_string());
    let temp = parent.join(format!(
        ".{name}.{}.{}.tmp",
        std::process::id(),
        SETTINGS_TEMP_COUNTER.fetch_add(1, Ordering::Relaxed)
    ));
    let write_result = (|| -> std::io::Result<()> {
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).open(&temp)?;
        file.write_all(text.as_bytes())?;
        file.sync_all()?;
        Ok(())
    })();
    if write_result.is_err() {
        let _ = std::fs::remove_file(&temp);
        return false;
    }
    if std::fs::rename(&temp, path).is_err() {
        let _ = std::fs::remove_file(&temp);
        return false;
    }
    true
}

fn next_reservation_id() -> u64 {
    static NEXT_RESERVATION_ID: AtomicU64 = AtomicU64::new(0);
    let counter = NEXT_RESERVATION_ID.fetch_add(1, Ordering::Relaxed);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_nanos() as u64)
        .unwrap_or(0);
    nanos.rotate_left(17) ^ ((std::process::id() as u64) << 32) ^ counter
}

fn rate_coordinator() -> &'static Mutex<RateCoordinator> {
    RATE_COORDINATOR.get_or_init(|| {
        let loaded = rate_state_path().and_then(|path| load_rate_state_from(&path)).unwrap_or_default();
        Mutex::new(loaded)
    })
}

fn rate_limit_host_key(url: &str) -> String {
    let Ok(parsed) = reqwest::Url::parse(url) else {
        return url.to_string();
    };
    let Some(host) = parsed.host_str() else {
        return url.to_string();
    };
    let port = parsed.port_or_known_default().unwrap_or(0);
    format!("{}://{}:{port}", parsed.scheme(), host.to_ascii_lowercase())
}

impl RateCoordinator {
    fn prune_pending(&mut self, now: u64) {
        fn retain_fresh(map: &mut HashMap<String, Vec<PendingReservation>>, now: u64) {
            for entries in map.values_mut() {
                entries.retain(|entry| now.saturating_sub(entry.acquired_at) <= RATE_RESERVATION_TTL_SECS);
            }
            map.retain(|_, entries| !entries.is_empty());
        }
        retain_fresh(&mut self.pending, now);
        retain_fresh(&mut self.local_pending, now);
    }

    fn union_local_pending(&mut self) {
        for (key, entries) in &self.local_pending {
            let target = self.pending.entry(key.clone()).or_default();
            for entry in entries {
                if !target.iter().any(|existing| existing.id == entry.id) {
                    target.push(entry.clone());
                }
            }
        }
    }

    fn sync_pending_counts(&mut self) {
        let counts: HashMap<String, u64> = self
            .pending
            .iter()
            .map(|(key, entries)| (key.clone(), entries.len() as u64))
            .collect();
        for (key, host) in &mut self.hosts {
            host.pending = counts.get(key).copied().unwrap_or(0);
        }
    }

    fn remove_reservation(&mut self, reservation: &RateReservation) {
        fn remove_from(map: &mut HashMap<String, Vec<PendingReservation>>, key: &str, id: u64) {
            if let Some(entries) = map.get_mut(key) {
                entries.retain(|entry| entry.id != id);
            }
            if map.get(key).map(|entries| entries.is_empty()).unwrap_or(false) {
                map.remove(key);
            }
        }
        remove_from(&mut self.pending, &reservation.key, reservation.id);
        remove_from(&mut self.local_pending, &reservation.key, reservation.id);
    }

    fn merge_hosts_from(&mut self, disk: &RateCoordinator) {
        for (key, incoming) in &disk.hosts {
            match self.hosts.get_mut(key) {
                None => {
                    self.hosts.insert(key.clone(), incoming.clone());
                }
                Some(current) => {
                    if current.policy.is_none() {
                        current.policy = incoming.policy.clone();
                    }
                    let current_retry = current.retry_at.unwrap_or(0);
                    let incoming_retry = incoming.retry_at.unwrap_or(0);
                    if incoming_retry > current_retry
                        || (incoming_retry == current_retry && current.last_rate.is_none())
                    {
                        if incoming.last_rate.is_some() {
                            current.last_rate = incoming.last_rate.clone();
                        }
                    }
                    if incoming_retry > current_retry {
                        current.retry_at = incoming.retry_at;
                    }
                    for bucket in &incoming.buckets {
                        if let Some(existing) = current
                            .buckets
                            .iter_mut()
                            .find(|entry| entry.rule.eq_ignore_ascii_case(&bucket.rule) && entry.window == bucket.window)
                        {
                            let limit = existing.limit.or(bucket.limit);
                            let penalty = existing.penalty_timeout.max(bucket.penalty_timeout);
                            if bucket.reset_at > existing.reset_at {
                                *existing = bucket.clone();
                                existing.limit = limit;
                                existing.penalty_timeout = penalty;
                            } else if bucket.reset_at == existing.reset_at {
                                existing.limit = limit;
                                existing.used = existing.used.max(bucket.used);
                                existing.remaining = match (existing.remaining, bucket.remaining) {
                                    (Some(a), Some(b)) => Some(a.min(b)),
                                    (Some(a), None) => Some(a),
                                    (None, Some(b)) => Some(b),
                                    (None, None) => None,
                                };
                                existing.penalty_timeout = penalty;
                            } else {
                                existing.limit = limit;
                                existing.penalty_timeout = penalty;
                            }
                        } else {
                            current.buckets.push(bucket.clone());
                        }
                    }
                }
            }
        }
    }

    fn sync_from_disk(&mut self, path: &Path, now: u64) {
        if let Some(mut disk) = load_rate_state_from(path) {
            disk.prune_pending(now);
            if self.dirty {
                self.merge_hosts_from(&disk);
            } else {
                self.hosts = disk.hosts;
            }
            self.pending = disk.pending;
            self.prune_pending(now);
            self.union_local_pending();
        } else {
            self.prune_pending(now);
            self.union_local_pending();
        }
    }

    fn with_shared_state<T>(
        &mut self,
        path: Option<&Path>,
        now: u64,
        op: impl FnOnce(&mut Self, u64) -> T,
    ) -> T {
        let Some(path) = path else {
            self.prune_pending(now);
            self.union_local_pending();
            let result = op(self, now);
            self.prune_pending(now);
            self.union_local_pending();
            self.sync_pending_counts();
            return result;
        };
        let _lock = lock_rate_state(path);
        self.sync_from_disk(path, now);
        let result = op(self, now);
        self.prune_pending(now);
        self.union_local_pending();
        self.sync_pending_counts();
        self.dirty = !save_rate_state_to(path, self);
        result
    }

    fn snapshot(host: &HostRateState, now: u64) -> Value {
        let mut rules: Map<String, Value> = Map::new();
        let mut any_exhausted = false;
        let mut rule_order: Vec<String> = Vec::new();
        let mut grouped: HashMap<String, Vec<CoordBucket>> = HashMap::new();
        for bucket in &host.buckets {
            if !grouped.contains_key(&bucket.rule) {
                rule_order.push(bucket.rule.clone());
            }
            grouped.entry(bucket.rule.clone()).or_default().push(bucket.clone());
        }
        for rule in rule_order {
            let mut list = Vec::new();
            let mut exhausted = false;
            for bucket in grouped.remove(&rule).unwrap_or_default() {
                let remaining = if bucket.reset_at > 0 && now >= bucket.reset_at {
                    bucket.limit
                } else {
                    bucket.remaining
                };
                let rule_bucket_exhausted = remaining == Some(0);
                if rule_bucket_exhausted {
                    exhausted = true;
                    any_exhausted = true;
                }
                let reset_in = if bucket.reset_at > now { bucket.reset_at - now } else { 0 };
                list.push(json!({
                    "window": bucket.window,
                    "limit": bucket.limit,
                    "used": if reset_in == 0 && bucket.reset_at == 0 { bucket.used } else { bucket.used },
                    "remaining": remaining,
                    "penaltyTimeout": bucket.penalty_timeout,
                    "resetIn": reset_in,
                }));
            }
            rules.insert(rule, json!({ "buckets": list, "exhausted": exhausted }));
        }
        let retry_wait = host.retry_at.and_then(|retry_at| retry_at.checked_sub(now)).filter(|wait| *wait > 0);
        json!({
            "policy": host.policy,
            "rules": Value::Object(rules),
            "retryAfter": retry_wait,
            "retryAt": host.retry_at.filter(|retry_at| *retry_at > now),
            "exhausted": any_exhausted || retry_wait.is_some(),
            "shared": true,
        })
    }

    fn prune(host: &mut HostRateState, now: u64) {
        for bucket in &mut host.buckets {
            if bucket.reset_at > 0 && now >= bucket.reset_at {
                bucket.used = 0;
                bucket.remaining = bucket.limit;
                bucket.reset_at = 0;
            }
        }
        let exhausted = host.buckets.iter().any(|bucket| {
            bucket.remaining == Some(0) && (bucket.reset_at == 0 || bucket.reset_at > now)
        });
        if let Some(retry_at) = host.retry_at {
            if retry_at <= now && !exhausted {
                host.retry_at = None;
            }
        }
    }

    fn acquire(&mut self, key: &str) -> Result<RateReservation, MarketError> {
        let path = rate_state_path();
        self.acquire_at(key, path.as_deref())
    }

    fn acquire_at(&mut self, key: &str, path: Option<&Path>) -> Result<RateReservation, MarketError> {
        self.with_shared_state(path, now_secs(), |coordinator, now| coordinator.acquire_local(key, now))
    }

    fn acquire_local(&mut self, key: &str, now: u64) -> Result<RateReservation, MarketError> {
        let pending = self.pending.get(key).map(|entries| entries.len() as u64).unwrap_or(0);
        let host = self.hosts.entry(key.to_string()).or_default();
        Self::prune(host, now);
        if let Some(retry_at) = host.retry_at.filter(|retry_at| *retry_at > now) {
            let wait = retry_at.saturating_sub(now).max(1);
            let mut error = MarketError::new("rate_limited", format!("market rate limit is exhausted; retry after {wait}s"))
                .with_status(429)
                .with_retry(Some(wait), Some(retry_at))
                .with_rate_limit(Some(host.last_rate.clone().unwrap_or_else(|| Self::snapshot(host, now))));
            error.retryable = true;
            error.details.insert("blockedBeforeSend".to_string(), json!(true));
            error.details.insert("scope".to_string(), json!(key));
            return Err(error);
        }
        for bucket in &host.buckets {
            let (Some(limit), Some(remaining)) = (bucket.limit, bucket.remaining) else {
                continue;
            };
            let effective_remaining = if bucket.reset_at > 0 && now >= bucket.reset_at { limit } else { remaining };
            if effective_remaining.saturating_sub(pending) == 0 {
                let reset_at = if bucket.reset_at > now {
                    bucket.reset_at
                } else {
                    now.saturating_add(bucket.window.max(1))
                };
                let wait = reset_at.saturating_sub(now).max(1);
                let mut error = MarketError::new(
                    "rate_limited",
                    format!(
                        "market rate limit ({} requests per {}s) is exhausted; retry after {wait}s",
                        limit, bucket.window
                    ),
                )
                .with_status(429)
                .with_retry(Some(wait), Some(reset_at))
                .with_rate_limit(Some(host.last_rate.clone().unwrap_or_else(|| Self::snapshot(host, now))));
                error.retryable = true;
                error.details.insert("blockedBeforeSend".to_string(), json!(true));
                error.details.insert("scope".to_string(), json!(key));
                error.details.insert("rule".to_string(), json!(bucket.rule));
                error.details.insert("window".to_string(), json!(bucket.window));
                return Err(error);
            }
        }
        let reservation = RateReservation {
            key: key.to_string(),
            id: next_reservation_id(),
        };
        let entry = PendingReservation {
            id: reservation.id,
            acquired_at: now,
        };
        self.pending.entry(key.to_string()).or_default().push(entry.clone());
        self.local_pending.entry(key.to_string()).or_default().push(entry);
        Ok(reservation)
    }

    fn release(&mut self, reservation: RateReservation) {
        let path = rate_state_path();
        self.release_at(reservation, path.as_deref());
    }

    fn release_at(&mut self, reservation: RateReservation, path: Option<&Path>) {
        self.with_shared_state(path, now_secs(), |coordinator, _now| {
            coordinator.remove_reservation(&reservation);
        });
    }

    fn record(&mut self, key: &str, reservation: RateReservation, headers: &HashMap<String, String>, status: u16, now: u64) {
        let path = rate_state_path();
        self.record_at(key, reservation, headers, status, now, path.as_deref());
    }

    fn record_at(
        &mut self,
        key: &str,
        reservation: RateReservation,
        headers: &HashMap<String, String>,
        status: u16,
        now: u64,
        path: Option<&Path>,
    ) {
        self.with_shared_state(path, now, |coordinator, _now| {
            coordinator.record_local(key, reservation, headers, status, now);
        });
    }

    fn record_local(&mut self, key: &str, reservation: RateReservation, headers: &HashMap<String, String>, status: u16, now: u64) {
        self.remove_reservation(&reservation);
        let parsed = parse_rate_limits(headers);
        let host = self.hosts.entry(key.to_string()).or_default();
        Self::prune(host, now);
        if let Some(parsed) = &parsed {
            if let Some(policy) = parsed.get("policy").and_then(Value::as_str) {
                host.policy = Some(policy.to_string());
            }
            if let Some(rules) = parsed.get("rules").and_then(Value::as_object) {
                for (rule, info) in rules {
                    let Some(buckets) = info.get("buckets").and_then(Value::as_array) else {
                        continue;
                    };
                    for bucket in buckets {
                        let window = bucket.get("window").and_then(Value::as_u64).unwrap_or(0);
                        if window == 0 {
                            continue;
                        }
                        let limit = bucket.get("limit").and_then(Value::as_u64);
                        let used = bucket.get("used").and_then(Value::as_u64).unwrap_or(0);
                        let remaining = bucket.get("remaining").and_then(Value::as_u64);
                        let reset_in = bucket.get("resetIn").and_then(Value::as_u64).unwrap_or(0);
                        let penalty = bucket.get("penaltyTimeout").and_then(Value::as_u64).unwrap_or(0);
                        let reset_at = if remaining == Some(0) || reset_in > 0 {
                            now.saturating_add(if reset_in > 0 { reset_in } else { window.max(1) })
                        } else {
                            0
                        };
                        if let Some(existing) = host
                            .buckets
                            .iter_mut()
                            .find(|entry| entry.rule.eq_ignore_ascii_case(rule) && entry.window == window)
                        {
                            existing.limit = limit.or(existing.limit);
                            existing.used = used;
                            existing.remaining = remaining.or(existing.remaining);
                            existing.reset_at = reset_at;
                            existing.penalty_timeout = penalty;
                        } else {
                            host.buckets.push(CoordBucket {
                                rule: rule.clone(),
                                window,
                                limit,
                                used,
                                remaining,
                                reset_at,
                                penalty_timeout: penalty,
                            });
                        }
                    }
                }
            }
            let retry_after = parsed.get("retryAfter").and_then(Value::as_u64);
            let mut retry_at = retry_after.map(|seconds| now.saturating_add(seconds));
            let mut exhausted_reset = 0u64;
            for bucket in &host.buckets {
                if bucket.remaining == Some(0) && bucket.reset_at > exhausted_reset {
                    exhausted_reset = bucket.reset_at;
                }
            }
            if exhausted_reset > 0 {
                retry_at = Some(retry_at.unwrap_or(0).max(exhausted_reset));
            }
            if status == 429 && retry_at.is_none() {
                retry_at = Some(now.saturating_add(1));
            }
            host.retry_at = retry_at;
            host.last_rate = Some(parsed.clone());
        } else {
            for bucket in &mut host.buckets {
                if let Some(remaining) = bucket.remaining {
                    if remaining > 0 {
                        bucket.remaining = Some(remaining - 1);
                        if remaining - 1 == 0 && bucket.reset_at == 0 {
                            bucket.reset_at = now.saturating_add(bucket.window.max(1));
                        }
                    }
                }
            }
            if status == 429 {
                host.retry_at = Some(now.saturating_add(1));
                host.last_rate = Some(json!({
                    "policy": Value::Null,
                    "rules": {},
                    "retryAfter": 1,
                    "retryAt": now.saturating_add(1),
                    "exhausted": true,
                    "shared": true,
                }));
            }
        }
    }
}

#[cfg(test)]
fn reset_rate_limit_state() {
    let mut coordinator = rate_coordinator().lock().unwrap_or_else(|error| error.into_inner());
    coordinator.hosts.clear();
    coordinator.pending.clear();
    coordinator.local_pending.clear();
    coordinator.dirty = false;
    if let Some(path) = rate_state_path() {
        let _ = std::fs::remove_file(path);
    }
}

struct LiveHttp {
    client: reqwest::blocking::Client,
    auth: AuthConfig,
}

impl LiveHttp {
    fn new(auth: AuthConfig) -> Result<Self, MarketError> {
        let client = reqwest::blocking::Client::builder()
            .user_agent("Path of Slop")
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(30))
            .build()
            .map_err(|error| MarketError::new("transport_error", format!("couldn't prepare the trade request: {error}")))?;
        Ok(Self { client, auth })
    }

    fn refresh_saved_login(&mut self) -> Result<(), MarketError> {
        let Some(refresh) = self.auth.saved_poe_refresh.clone() else {
            return Err(MarketError::auth(
                "the saved Path of Exile login has expired and has no refresh token; use the Log in button or supply pasted/cached prices",
            ));
        };
        let body = format!(
            "client_id=pob&grant_type=refresh_token&refresh_token={}",
            percent_encode_form(&refresh)
        );
        let response = self
            .client
            .post("https://www.pathofexile.com/oauth/token")
            .header("Content-Type", "application/x-www-form-urlencoded")
            .body(body)
            .send()
            .map_err(|error| {
                MarketError::auth(format!("couldn't refresh the saved Path of Exile login: {}", self.auth.redact(&error.to_string())))
                    .with_retryable(true)
            })?;
        let status = response.status();
        let text = response.text().map_err(|error| {
            MarketError::auth(format!("couldn't read the refreshed Path of Exile login: {}", self.auth.redact(&error.to_string())))
        })?;
        if !status.is_success() {
            let detail = serde_json::from_str::<Value>(&text)
                .ok()
                .and_then(|value| {
                    value
                        .pointer("/error_description")
                        .or_else(|| value.get("error"))
                        .and_then(Value::as_str)
                        .map(str::to_string)
                })
                .map(|detail| self.auth.redact(&detail))
                .unwrap_or_else(|| format!("HTTP {}", status.as_u16()));
            let mut error = MarketError::auth(format!(
                "Path of Exile refused the saved login refresh ({detail}); use the Log in button or supply pasted/cached prices"
            ))
            .with_status(status.as_u16());
            error.retryable = status.as_u16() == 429 || status.is_server_error();
            return Err(error);
        }
        let parsed: Value = serde_json::from_str(&text).map_err(|_| {
            MarketError::auth("Path of Exile sent an unreadable saved login refresh").with_status(status.as_u16())
        })?;
        let access = parsed["access_token"]
            .as_str()
            .filter(|token| !token.is_empty())
            .ok_or_else(|| MarketError::auth("Path of Exile's saved login refresh had no access token"))?
            .to_string();
        let rotated = parsed["refresh_token"].as_str().filter(|token| !token.is_empty()).map(str::to_string);
        let expires = parsed["expires_in"].as_u64().unwrap_or(3600);
        let expiry = now_secs().saturating_add(expires);
        if let Some(file) = self.auth.saved_poe_file.clone() {
            persist_saved_login(&file, &access, rotated.as_deref(), expiry).map_err(|error| {
                MarketError::auth(format!(
                    "couldn't save the refreshed Path of Exile login; use the Log in button or supply pasted/cached prices: {}",
                    self.auth.redact(&error)
                ))
            })?;
        }
        if access.len() >= 3 {
            self.auth.secrets.push(access.clone());
        }
        if let Some(rotated) = &rotated {
            if rotated.len() >= 3 {
                self.auth.secrets.push(rotated.clone());
            }
        }
        self.auth.saved_poe_token = Some(access.clone());
        if let Some(rotated) = rotated.clone() {
            self.auth.saved_poe_refresh = Some(rotated);
        }
        self.auth.saved_poe_expiry = expiry;
        self.auth.saved_poe_needs_refresh = false;
        if let Some(summary) = self.auth.summary.as_object_mut() {
            summary.insert("savedLoginExpired".to_string(), json!(false));
            summary.insert("savedLoginRefreshAvailable".to_string(), json!(self.auth.saved_poe_refresh.is_some()));
            summary.insert("savedLoginRefreshed".to_string(), json!(true));
            summary.insert("savedLoginExpiresAt".to_string(), json!(expiry));
        }
        Ok(())
    }

    fn send_once(
        &self,
        method: &str,
        url: &str,
        body: Option<&str>,
        headers: &[(String, String)],
    ) -> Result<reqwest::blocking::Response, reqwest::Error> {
        let builder = if method.eq_ignore_ascii_case("POST") {
            self.client.post(url).header("Content-Type", "application/json")
        } else {
            self.client.get(url)
        };
        let mut builder = match body {
            Some(body) => builder.body(body.to_string()),
            None => builder,
        };
        for (name, value) in headers {
            builder = builder.header(name, value);
        }
        builder.send()
    }
}

impl HttpTransport for LiveHttp {
    fn request(&mut self, method: &str, url: &str, body: Option<&str>) -> Result<HttpResponse, MarketError> {
        check_outbound_url(url, allow_local_market_urls()).map_err(|error| {
            MarketError::invalid(self.auth.redact(&error))
                .with_url(url)
                .with_auth(Some(self.auth.summary.clone()))
        })?;
        let host_key = rate_limit_host_key(url);
        let poe_host = reqwest::Url::parse(url)
            .ok()
            .and_then(|parsed| parsed.host_str().map(|host| is_pathofexile_host(host)))
            .unwrap_or(false);
        if poe_host && self.auth.use_saved_poe && self.auth.saved_poe_needs_refresh {
            self.refresh_saved_login().map_err(|error| {
                error
                    .with_url(url)
                    .with_auth(Some(self.auth.summary.clone()))
                    .with_provider("pathofexile")
            })?;
        }
        let mut request_headers = self.auth.headers_for_url(url).map_err(|error| {
            let auth = Some(self.auth.summary.clone());
            error.with_auth(auth).with_url(url)
        })?;
        let reservation = rate_coordinator()
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .acquire(&host_key)
            .map_err(|error| {
                error
                    .with_url(url)
                    .with_auth(Some(self.auth.summary.clone()))
                    .with_provider(if url.contains("poe.ninja") { "poe.ninja" } else { "pathofexile" })
            })?;
        let mut response = match self.send_once(method, url, body, &request_headers) {
            Ok(response) => response,
            Err(error) => {
                rate_coordinator()
                    .lock()
                    .unwrap_or_else(|poison| poison.into_inner())
                    .release(reservation);
                let raw = error.to_string();
                let sanitized = self.auth.redact(&raw.replace(url, &redact_url(url)));
                return Err(MarketError::new("network_error", format!("couldn't reach the trade source: {sanitized}"))
                    .with_retryable(true)
                    .with_url(url)
                    .with_auth(Some(self.auth.summary.clone())));
            }
        };
        if poe_host
            && matches!(response.status().as_u16(), 401 | 403)
            && self.auth.use_saved_poe
            && self.auth.saved_poe_refresh.is_some()
        {
            if let Err(error) = self.refresh_saved_login() {
                rate_coordinator()
                    .lock()
                    .unwrap_or_else(|poison| poison.into_inner())
                    .release(reservation);
                return Err(error
                    .with_url(url)
                    .with_auth(Some(self.auth.summary.clone()))
                    .with_provider("pathofexile"));
            }
            request_headers = match self.auth.headers_for_url(url) {
                Ok(headers) => headers,
                Err(error) => {
                    rate_coordinator()
                        .lock()
                        .unwrap_or_else(|poison| poison.into_inner())
                        .release(reservation);
                    return Err(error
                        .with_url(url)
                        .with_auth(Some(self.auth.summary.clone())));
                }
            };
            response = match self.send_once(method, url, body, &request_headers) {
                Ok(response) => response,
                Err(error) => {
                    rate_coordinator()
                        .lock()
                        .unwrap_or_else(|poison| poison.into_inner())
                        .release(reservation);
                    let raw = error.to_string();
                    let sanitized = self.auth.redact(&raw.replace(url, &redact_url(url)));
                    return Err(MarketError::new("network_error", format!("couldn't reach the trade source: {sanitized}"))
                        .with_retryable(true)
                        .with_url(url)
                        .with_auth(Some(self.auth.summary.clone())));
                }
            };
        }
        let status = response.status().as_u16();
        let mut headers = HashMap::new();
        for (name, value) in response.headers() {
            if let Ok(text) = value.to_str() {
                headers.insert(name.as_str().to_ascii_lowercase(), text.to_string());
            }
        }
        match response.text() {
            Ok(body) => {
                rate_coordinator()
                    .lock()
                    .unwrap_or_else(|poison| poison.into_inner())
                    .record(&host_key, reservation, &headers, status, now_secs());
                Ok(HttpResponse { status, headers, body })
            }
            Err(error) => {
                rate_coordinator()
                    .lock()
                    .unwrap_or_else(|poison| poison.into_inner())
                    .record(&host_key, reservation, &headers, status, now_secs());
                let raw = error.to_string();
                let sanitized = self.auth.redact(&raw.replace(url, &redact_url(url)));
                Err(MarketError::new("network_error", format!("couldn't read the trade source's answer: {sanitized}"))
                    .with_status(status)
                    .with_retryable(true)
                    .with_url(url)
                    .with_auth(Some(self.auth.summary.clone())))
            }
        }
    }

    fn redact(&self, text: &str) -> String {
        self.auth.redact(text)
    }

    fn auth_summary(&self) -> Option<Value> {
        Some(self.auth.summary.clone())
    }
}

struct ScriptedHttp {
    responses: VecDeque<HttpResponse>,
    requests: Vec<(String, String, Option<String>)>,
}

impl ScriptedHttp {
    fn new(responses: Vec<HttpResponse>) -> Self {
        Self {
            responses: responses.into(),
            requests: Vec::new(),
        }
    }
}

impl HttpTransport for ScriptedHttp {
    fn request(&mut self, method: &str, url: &str, body: Option<&str>) -> Result<HttpResponse, MarketError> {
        self.requests
            .push((method.to_string(), url.to_string(), body.map(str::to_string)));
        self.responses
            .pop_front()
            .ok_or_else(|| MarketError::offline("offline trade transport ran out of injected responses"))
    }
}

fn parse_injected_response(value: &Value) -> HttpResponse {
    if let Some(object) = value.as_object() {
        if object.contains_key("status") || object.contains_key("headers") || object.contains_key("body") {
            let status = object.get("status").and_then(Value::as_u64).unwrap_or(200) as u16;
            let mut headers = HashMap::new();
            if let Some(header_value) = object.get("headers") {
                if let Some(map) = header_value.as_object() {
                    for (key, value) in map {
                        let text = value.as_str().map(str::to_string).unwrap_or_else(|| value.to_string());
                        headers.insert(key.to_ascii_lowercase(), text.trim_matches('"').to_string());
                    }
                } else if let Some(list) = header_value.as_array() {
                    for item in list {
                        if let Some(pair) = item.as_array() {
                            if pair.len() >= 2 {
                                if let (Some(key), Some(value)) = (pair[0].as_str(), pair[1].as_str()) {
                                    headers.insert(key.to_ascii_lowercase(), value.to_string());
                                }
                            }
                        }
                    }
                }
            }
            let body = match object.get("body") {
                Some(Value::String(text)) => text.clone(),
                Some(other) => serde_json::to_string(other).unwrap_or_else(|_| "null".to_string()),
                None => String::new(),
            };
            return HttpResponse { status, headers, body };
        }
    }
    HttpResponse {
        status: 200,
        headers: HashMap::new(),
        body: serde_json::to_string(value).unwrap_or_else(|_| "null".to_string()),
    }
}

fn is_trade_fetch_entry(value: &Value) -> bool {
    value.is_object()
        && (value.get("listing").is_some() || value.get("item").is_some())
        && !value.as_object().map(|object| object.contains_key("status") || object.contains_key("headers") || object.contains_key("body")).unwrap_or(false)
}

fn pasted_responses(pasted: &Value) -> Result<Vec<HttpResponse>, MarketError> {
    let parsed: Value = match pasted {
        Value::String(text) => serde_json::from_str(text.trim())
            .map_err(|error| MarketError::offline(format!("pasted trade response isn't valid JSON; offline only: {error}")))?,
        other => other.clone(),
    };
    let mut responses = Vec::new();
    match parsed {
        Value::Array(list) => {
            if list.is_empty() {
                return Err(MarketError::offline("pasted trade response is empty"));
            }
            if list.iter().all(is_trade_fetch_entry) {
                responses.push(parse_injected_response(&json!({
                    "status": 200,
                    "body": { "result": list },
                })));
            } else {
                for entry in &list {
                    responses.push(parse_injected_response(entry));
                }
            }
        }
        Value::Object(map) => {
            if let Some(list) = map.get("responses").and_then(Value::as_array) {
                for entry in list {
                    responses.push(parse_injected_response(entry));
                }
            } else if map.contains_key("search") || map.contains_key("fetch") {
                if let Some(entry) = map.get("search") {
                    responses.push(parse_injected_response(entry));
                }
                if let Some(entry) = map.get("fetch") {
                    if let Some(list) = entry.as_array() {
                        for item in list {
                            responses.push(parse_injected_response(item));
                        }
                    } else {
                        responses.push(parse_injected_response(entry));
                    }
                }
            } else {
                responses.push(parse_injected_response(&Value::Object(map)));
            }
        }
        _ => return Err(MarketError::offline("pasted trade response must be a JSON object or array")),
    }
    if responses.is_empty() {
        return Err(MarketError::offline("pasted trade response contains no responses"));
    }
    Ok(responses)
}

fn scripted_responses_from_args(args: &Value) -> Result<Option<Vec<HttpResponse>>, MarketError> {
    if let Some(pasted) = args.get("pasted") {
        return pasted_responses(pasted).map(Some);
    }
    if let Some(list) = args
        .get("responses")
        .and_then(Value::as_array)
        .or_else(|| args.pointer("/http/responses").and_then(Value::as_array))
    {
        return Ok(Some(list.iter().map(parse_injected_response).collect()));
    }
    if let Some(single) = args.get("response").or_else(|| args.pointer("/http/response")) {
        return Ok(Some(vec![parse_injected_response(single)]));
    }
    if let Some(cache) = args.get("cache").and_then(Value::as_object) {
        if let Some(list) = cache.get("responses").and_then(Value::as_array) {
            return Ok(Some(list.iter().map(parse_injected_response).collect()));
        }
        let mut responses = Vec::new();
        if let Some(entry) = cache.get("search") {
            responses.push(parse_injected_response(entry));
        }
        if let Some(entry) = cache.get("fetch") {
            if let Some(list) = entry.as_array() {
                for item in list {
                    responses.push(parse_injected_response(item));
                }
            } else {
                responses.push(parse_injected_response(entry));
            }
        }
        if !responses.is_empty() {
            return Ok(Some(responses));
        }
    }
    Ok(None)
}

fn transport_for_args(shared: Option<&dyn MarketHost>, args: &Value) -> Result<Box<dyn HttpTransport>, MarketError> {
    if let Some(responses) = scripted_responses_from_args(args)? {
        return Ok(Box::new(ScriptedHttp::new(responses)));
    }
    let auth = build_auth(shared, args)?;
    Ok(Box::new(LiveHttp::new(auth)?))
}

#[cfg(test)]
fn transport_from_args(args: &Value) -> Result<Box<dyn HttpTransport>, MarketError> {
    transport_for_args(None, args)
}

fn attach_auth_summary(out: &mut Value, transport: &dyn HttpTransport) {
    if let Some(auth) = transport.auth_summary() {
        out["auth"] = auth;
    }
}

fn encode_path(text: &str) -> String {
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

#[derive(Clone, Debug)]
struct Bucket {
    request: u64,
    window: u64,
    timeout: u64,
}

fn parse_buckets(header: &str) -> Vec<Bucket> {
    let mut buckets = Vec::new();
    for part in header.split(',').map(str::trim).filter(|part| !part.is_empty()) {
        let pieces: Vec<&str> = part.split(':').map(str::trim).collect();
        if pieces.len() < 3 {
            continue;
        }
        if let (Ok(request), Ok(window), Ok(timeout)) = (
            pieces[0].parse::<u64>(),
            pieces[1].parse::<u64>(),
            pieces[2].parse::<u64>(),
        ) {
            buckets.push(Bucket { request, window, timeout });
        }
    }
    buckets
}

/// Parses Path of Exile's `x-rate-limit-*` and `retry-after` headers into structured limits and state.
fn parse_rate_limits(headers: &HashMap<String, String>) -> Option<Value> {
    let has_any = headers.keys().any(|key| key.starts_with("x-rate-limit-") || key == "retry-after");
    if !has_any {
        return None;
    }
    let policy = headers.get("x-rate-limit-policy").cloned();
    let mut rule_names: Vec<String> = headers
        .get("x-rate-limit-rules")
        .map(|text| text.split(',').map(|rule| rule.trim().to_ascii_lowercase()).filter(|rule| !rule.is_empty()).collect())
        .unwrap_or_default();
    if rule_names.is_empty() {
        for key in headers.keys() {
            if let Some(rest) = key.strip_prefix("x-rate-limit-") {
                if rest == "policy" || rest == "rules" || rest.starts_with("rules-") {
                    continue;
                }
                if let Some(rule) = rest.strip_suffix("-state") {
                    if !rule_names.iter().any(|entry| entry == rule) {
                        rule_names.push(rule.to_string());
                    }
                } else if !rest.contains('-') && !rule_names.iter().any(|entry| entry == rest) {
                    rule_names.push(rest.to_string());
                }
            }
        }
    }
    let mut any_exhausted = false;
    let mut rules = Map::new();
    for rule in rule_names {
        let limits = parse_buckets(&headers.get(&format!("x-rate-limit-{rule}")).cloned().unwrap_or_default());
        let states = parse_buckets(&headers.get(&format!("x-rate-limit-{rule}-state")).cloned().unwrap_or_default());
        let mut buckets = Vec::new();
        let mut exhausted = false;
        for limit in &limits {
            let state = states.iter().find(|entry| entry.window == limit.window);
            let used = state.map(|entry| entry.request).unwrap_or(0);
            let remaining = limit.request.saturating_sub(used);
            if remaining == 0 {
                exhausted = true;
            }
            buckets.push(json!({
                "window": limit.window,
                "limit": limit.request,
                "used": used,
                "remaining": remaining,
                "penaltyTimeout": limit.timeout,
                "resetIn": state.map(|entry| entry.timeout).unwrap_or(0),
            }));
        }
        for state in &states {
            if !limits.iter().any(|limit| limit.window == state.window) {
                buckets.push(json!({
                    "window": state.window,
                    "limit": null,
                    "used": state.request,
                    "remaining": null,
                    "penaltyTimeout": state.timeout,
                    "resetIn": state.timeout,
                }));
            }
        }
        if exhausted {
            any_exhausted = true;
        }
        rules.insert(
            rule,
            json!({
                "limits": limits.iter().map(|entry| json!({ "requests": entry.request, "window": entry.window, "timeout": entry.timeout })).collect::<Vec<_>>(),
                "state": states.iter().map(|entry| json!({ "requests": entry.request, "window": entry.window, "timeout": entry.timeout })).collect::<Vec<_>>(),
                "buckets": buckets,
                "exhausted": exhausted,
            }),
        );
    }
    let retry_after = headers.get("retry-after").and_then(|text| text.trim().parse::<u64>().ok());
    let mut out = json!({
        "policy": policy,
        "rules": Value::Object(rules),
        "retryAfter": retry_after,
        "exhausted": any_exhausted || retry_after.is_some(),
    });
    if let Some(wait) = rate_limit_wait_seconds(&Some(out.clone())) {
        out["retryAt"] = json!(now_secs().saturating_add(wait));
    }
    Some(out)
}

fn rate_limit_exhausted(rate: &Option<Value>) -> bool {
    rate.as_ref()
        .map(|limit| {
            limit.get("exhausted").and_then(Value::as_bool).unwrap_or(false)
                || limit.get("retryAfter").map(|value| !value.is_null()).unwrap_or(false)
        })
        .unwrap_or(false)
}

fn rate_limit_wait_seconds(rate: &Option<Value>) -> Option<u64> {
    let value = rate.as_ref()?;
    if let Some(seconds) = value.get("retryAfter").and_then(Value::as_u64) {
        return Some(seconds.max(1));
    }
    let mut best = 0u64;
    if let Some(rules) = value.get("rules").and_then(Value::as_object) {
        for rule in rules.values() {
            let Some(buckets) = rule.get("buckets").and_then(Value::as_array) else {
                continue;
            };
            for bucket in buckets {
                if bucket.get("remaining").and_then(Value::as_u64) != Some(0) {
                    continue;
                }
                let reset = bucket.get("resetIn").and_then(Value::as_u64).unwrap_or(0);
                let window = bucket.get("window").and_then(Value::as_u64).unwrap_or(0);
                let wait = if reset > 0 { reset } else { window.max(1) };
                best = best.max(wait);
            }
        }
    }
    if best > 0 {
        Some(best)
    } else {
        None
    }
}

fn rate_limit_retry_info(rate: &Option<Value>, now: u64) -> (Option<u64>, Option<u64>) {
    let wait = rate_limit_wait_seconds(rate);
    let retry_at = rate
        .as_ref()
        .and_then(|value| value.get("retryAt").and_then(Value::as_u64))
        .or_else(|| wait.map(|seconds| now.saturating_add(seconds)));
    (wait, retry_at)
}

fn rate_limit_hint(rate: &Option<Value>) -> String {
    let Some(value) = rate else {
        return String::new();
    };
    let mut hint = String::new();
    if let Some(seconds) = value.get("retryAfter").and_then(Value::as_u64) {
        hint.push_str(&format!("; retry after {seconds}s"));
    }
    hint.push_str(&format!("; rateLimit={value}"));
    hint
}

fn response_error_detail(response: &HttpResponse, parsed: Option<&Value>) -> String {
    if let Some(value) = parsed {
        if let Some(detail) = value
            .pointer("/error/message")
            .and_then(Value::as_str)
            .or_else(|| value.get("error").and_then(Value::as_str))
            .or_else(|| value.get("message").and_then(Value::as_str))
        {
            return detail.to_string();
        }
    }
    let body = response.body.trim();
    if body.is_empty() {
        "no error detail".to_string()
    } else {
        body.chars().take(200).collect()
    }
}

fn provider_error_code(parsed: Option<&Value>) -> Option<Value> {
    let value = parsed?;
    value
        .pointer("/error/code")
        .cloned()
        .or_else(|| value.get("code").cloned())
        .filter(|code| !code.is_null())
}

fn http_market_error(
    label: &str,
    response: &HttpResponse,
    parsed: Option<&Value>,
    rate: &Option<Value>,
    transport: &dyn HttpTransport,
    url: &str,
    provider: &str,
) -> MarketError {
    let detail = transport.redact(&response_error_detail(response, parsed));
    let hint = rate_limit_hint(rate);
    let shown_url = redact_url(url);
    let message = if label == "live" {
        format!("live market source failed (HTTP {}){hint} for {shown_url}: {detail}", response.status)
    } else {
        format!("{label} failed (HTTP {}){hint}: {detail}", response.status)
    };
    let status = response.status;
    let rate_signal = status == 429 || rate_limit_exhausted(rate);
    let auth_error = matches!(status, 401 | 403);
    let kind = if auth_error {
        "authentication_failed"
    } else if rate_signal {
        "rate_limited"
    } else {
        "http_error"
    };
    let (wait, retry_at) = rate_limit_retry_info(rate, now_secs());
    let mut error = MarketError::new(kind, message)
        .with_status(status)
        .with_retry(wait.or_else(|| if status == 429 { Some(1) } else { None }), retry_at)
        .with_rate_limit(rate.clone())
        .with_retryable(rate_signal || status >= 500 || matches!(status, 408 | 425))
        .with_url(url)
        .with_provider(provider)
        .with_auth(transport.auth_summary());
    if let Some(code) = provider_error_code(parsed) {
        error.code = Some(code);
    }
    error
}

fn payload_market_error(
    label: &str,
    response: &HttpResponse,
    parsed: &Value,
    rate: &Option<Value>,
    transport: &dyn HttpTransport,
    url: &str,
    provider: &str,
) -> MarketError {
    let detail = transport.redact(
        parsed
            .get("error")
            .and_then(|error| error.get("message").and_then(Value::as_str).or_else(|| error.as_str()))
            .unwrap_or("unknown error"),
    );
    let hint = rate_limit_hint(rate);
    let message = format!("{label} failed{hint}: {detail}");
    let rate_signal = rate_limit_exhausted(rate);
    let (wait, retry_at) = rate_limit_retry_info(rate, now_secs());
    let mut error = MarketError::new(if rate_signal { "rate_limited" } else { "provider_error" }, message)
        .with_status(response.status)
        .with_retry(wait, retry_at)
        .with_rate_limit(rate.clone())
        .with_retryable(rate_signal)
        .with_url(url)
        .with_provider(provider)
        .with_auth(transport.auth_summary());
    if let Some(code) = provider_error_code(Some(parsed)) {
        error.code = Some(code);
    }
    error
}

fn paginate_ids(ids: &[Value], args: &Value) -> (Vec<Value>, Value) {
    let available = ids.len();
    let page = args.get("page").and_then(Value::as_u64).unwrap_or(1).max(1) as usize;
    let page_size = args
        .get("pageSize")
        .and_then(Value::as_u64)
        .filter(|size| *size > 0)
        .or_else(|| args.get("limit").and_then(Value::as_u64).filter(|size| *size > 0))
        .unwrap_or(10) as usize;
    let total_pages = if available == 0 { 0 } else { available.div_ceil(page_size) };
    let start = (page - 1).saturating_mul(page_size);
    let end = (start + page_size).min(available);
    let slice = if start < available { ids[start..end].to_vec() } else { Vec::new() };
    let has_more = page < total_pages;
    let pagination = json!({
        "page": page,
        "pageSize": page_size,
        "available": available,
        "totalPages": total_pages,
        "hasMore": has_more,
        "nextPage": if has_more { Some(page + 1) } else { None },
        "nextIndex": end,
        "truncated": has_more,
    });
    (slice, pagination)
}

fn extract_search_parts(args: &Value) -> Result<(Value, Value), MarketError> {
    let query = args.get("query").cloned().unwrap_or(Value::Null);
    if !query.is_object() {
        return Err(MarketError::invalid("search_trade needs 'query' (the query object from trade.build)"));
    }
    if let Some(inner) = query.get("query").filter(|value| value.is_object()) {
        let sort = args
            .get("sort")
            .cloned()
            .or_else(|| query.get("sort").cloned())
            .unwrap_or_else(|| json!({ "price": "asc" }));
        return Ok((inner.clone(), sort));
    }
    let sort = args.get("sort").cloned().unwrap_or_else(|| json!({ "price": "asc" }));
    Ok((query, sort))
}

fn trade_api_base(args: &Value) -> String {
    args.get("baseUrl")
        .or_else(|| args.get("base_url"))
        .and_then(Value::as_str)
        .unwrap_or(DEFAULT_TRADE_API)
        .trim_end_matches('/')
        .to_string()
}

fn search_trade_unpaginated(args: &Value, transport: &mut dyn HttpTransport) -> Result<Value, MarketError> {
    let base = trade_api_base(args);
    let league = args.get("league").and_then(Value::as_str).unwrap_or("Standard");
    let realm = args.get("realm").and_then(Value::as_str).unwrap_or("poe2");
    let (inner, sort) = extract_search_parts(args)?;
    let url = format!("{}/search/{}/{}", base, encode_path(realm), encode_path(league));
    let body = json!({ "query": inner, "sort": sort }).to_string();
    let response = transport
        .request("POST", &url, Some(&body))
        .map_err(|error| error.with_url(&url).with_provider("pathofexile").with_league(Some(league)))?;
    let rate_limit = parse_rate_limits(&response.headers);
    let parsed: Option<Value> = serde_json::from_str(&response.body).ok();
    if !(200..300).contains(&response.status) {
        return Err(http_market_error("trade search", &response, parsed.as_ref(), &rate_limit, transport, &url, "pathofexile"));
    }
    let value = parsed.ok_or_else(|| {
        MarketError::new(
            "invalid_response",
            format!("trade search answered with unreadable JSON (HTTP {})", response.status),
        )
        .with_status(response.status)
        .with_url(&url)
        .with_provider("pathofexile")
        .with_auth(transport.auth_summary())
    })?;
    if value.get("error").is_some() {
        return Err(payload_market_error("trade search", &response, &value, &rate_limit, transport, &url, "pathofexile"));
    }
    let query_id = value
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| {
            MarketError::new("invalid_response", "trade search answered without an id")
                .with_status(response.status)
                .with_url(&url)
                .with_provider("pathofexile")
                .with_auth(transport.auth_summary())
        })?;
    let result_ids = value.get("result").and_then(Value::as_array).cloned().unwrap_or_default();
    let total = value.get("total").and_then(Value::as_u64).unwrap_or(result_ids.len() as u64);
    let search_url = format!(
        "{}/{}/{}/{}",
        TRADE_SITE.trim_end_matches('/'),
        encode_path(realm),
        encode_path(league),
        query_id
    );
    let mut out = json!({
        "ok": true,
        "status": response.status,
        "httpStatus": response.status,
        "league": league,
        "realm": realm,
        "queryId": query_id,
        "id": query_id,
        "total": total,
        "result": result_ids,
        "resultIds": result_ids,
        "searchUrl": search_url,
        "retryAfter": Value::Null,
        "retryAt": Value::Null,
        "rateLimited": false,
    });
    if let Some(rate) = rate_limit {
        if let Some(wait) = rate.get("retryAfter").and_then(Value::as_u64) {
            out["retryAfter"] = json!(wait);
        }
        if let Some(at) = rate.get("retryAt").cloned() {
            out["retryAt"] = at;
        }
        out["rateLimited"] = json!(rate_limit_exhausted(&Some(rate.clone())));
        out["rateLimit"] = rate;
    }
    attach_auth_summary(&mut out, transport);
    Ok(out)
}

fn search_trade_with(args: &Value, transport: &mut dyn HttpTransport) -> Result<Value, MarketError> {
    let mut answer = search_trade_unpaginated(args, transport)?;
    let ids = answer.get("result").and_then(Value::as_array).cloned().unwrap_or_default();
    let (sliced, pagination) = paginate_ids(&ids, args);
    answer["result"] = json!(sliced);
    answer["resultIds"] = json!(sliced);
    answer["pagination"] = pagination;
    Ok(answer)
}

pub fn search_trade(shared: &dyn MarketHost, args: &Value) -> Result<Value, String> {
    search_trade_inner(shared, args).map_err(MarketError::into_public_string)
}

fn search_trade_inner(shared: &dyn MarketHost, args: &Value) -> Result<Value, MarketError> {
    let mut transport = transport_for_args(Some(shared), args)?;
    search_trade_with(args, transport.as_mut())
}

fn extract_ids(args: &Value) -> Vec<String> {
    let value = args
        .get("resultIds")
        .or_else(|| args.get("results"))
        .or_else(|| args.get("ids"))
        .or_else(|| args.get("result"))
        .or_else(|| args.pointer("/search/result"));
    match value {
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(|item| {
                item.as_str()
                    .map(str::to_string)
                    .or_else(|| item.as_u64().map(|number| number.to_string()))
            })
            .collect(),
        Some(Value::String(text)) => text
            .split(',')
            .map(|part| part.trim().to_string())
            .filter(|part| !part.is_empty())
            .collect(),
        _ => Vec::new(),
    }
}

fn escape_markup(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    let mut out = String::new();
    let mut index = 0;
    while index < chars.len() {
        if chars[index] == '<' {
            if let Some(gt) = (index..chars.len()).find(|&i| chars[i] == '>') {
                if gt + 1 < chars.len() && chars[gt + 1] == '{' {
                    if let Some(close) = (gt + 2..chars.len()).find(|&i| chars[i] == '}') {
                        for ch in &chars[gt + 2..close] {
                            out.push(*ch);
                        }
                        index = close + 1;
                        continue;
                    }
                }
            }
        } else if chars[index] == '[' {
            if let Some(close) = (index + 1..chars.len()).find(|&i| chars[i] == ']') {
                let inner: String = chars[index + 1..close].iter().collect();
                if let Some((_, display)) = inner.rsplit_once('|') {
                    out.push_str(display);
                } else {
                    out.push_str(&inner);
                }
                index = close + 1;
                continue;
            }
        }
        out.push(chars[index]);
        index += 1;
    }
    out
}

fn mod_text(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Object(object) => object
            .get("description")
            .or_else(|| object.get("text"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string(),
        _ => String::new(),
    }
}

fn mod_flags(value: &Value) -> Vec<String> {
    let mut flags = Vec::new();
    if let Some(map) = value.get("flags").and_then(Value::as_object) {
        for (name, active) in map {
            if active.as_bool().unwrap_or(true) {
                flags.push(name.clone());
            }
        }
    }
    flags.sort();
    flags
}

fn scalar_text(value: &Value) -> Option<String> {
    match value {
        Value::String(text) => Some(text.clone()),
        Value::Number(number) => Some(number.to_string()),
        Value::Bool(flag) => Some(flag.to_string()),
        _ => None,
    }
}

fn property_value(property: &Value) -> Option<String> {
    let values = property.get("values")?.as_array()?;
    let first = values.first()?;
    if let Some(cells) = first.as_array() {
        return cells.first().and_then(scalar_text);
    }
    scalar_text(first)
}

fn first_number_text(text: &str) -> Option<String> {
    let mut digits = String::new();
    for ch in text.chars() {
        if ch.is_ascii_digit() {
            digits.push(ch);
        } else if !digits.is_empty() {
            break;
        }
    }
    if digits.is_empty() {
        None
    } else {
        Some(digits)
    }
}

struct ConvertedTradeItem {
    text: Option<String>,
    error: Option<String>,
    name: String,
    base: String,
    rarity: String,
    item_level: Option<i64>,
    properties: Vec<Value>,
    requirements: Vec<Value>,
    affixes: Map<String, Value>,
    sockets: Vec<Value>,
    flags: Value,
    warnings: Vec<String>,
    missing: Vec<String>,
}

fn collect_mod_lines(
    list: Option<&Value>,
    group: &str,
    prefix: &str,
    extra_flag: bool,
    affixes: &mut Map<String, Value>,
) -> Vec<String> {
    let mut lines = Vec::new();
    for item_mod in list.and_then(Value::as_array).into_iter().flatten() {
        let description = mod_text(item_mod);
        let flags = mod_flags(item_mod);
        for line in description.lines().map(str::trim).filter(|line| !line.is_empty()) {
            let clean = escape_markup(line);
            let mut flag_prefix = String::new();
            if extra_flag {
                for flag in &flags {
                    if matches!(flag.as_str(), "fractured" | "crafted" | "desecrated" | "mutated") {
                        flag_prefix.push_str(&format!("{{{flag}}}"));
                    }
                }
            }
            lines.push(format!("{prefix}{flag_prefix}{clean}"));
            if let Some(Value::Array(list)) = affixes.get_mut(group) {
                list.push(Value::String(clean));
            }
        }
    }
    lines
}

fn convert_trade_item(item: &Value) -> ConvertedTradeItem {
    let mut warnings = Vec::new();
    let mut missing = Vec::new();
    let rarity = match item.get("rarity").and_then(Value::as_str).filter(|text| !text.is_empty()) {
        Some(text) => text.to_ascii_uppercase(),
        None => {
            let from_frame = match item.get("frameType").and_then(Value::as_u64) {
                Some(0) => Some("NORMAL"),
                Some(1) => Some("MAGIC"),
                Some(2) => Some("RARE"),
                Some(3) => Some("UNIQUE"),
                Some(4) => Some("GEM"),
                Some(5) => Some("CURRENCY"),
                Some(6) => Some("DIVINATION_CARD"),
                _ => None,
            };
            missing.push("rarity".to_string());
            if let Some(rarity) = from_frame {
                warnings.push(format!(
                    "item had no rarity; used frameType {}",
                    item.get("frameType").and_then(Value::as_u64).unwrap_or(0)
                ));
                rarity.to_string()
            } else {
                warnings.push("item had no rarity or frameType; assumed NORMAL".to_string());
                "NORMAL".to_string()
            }
        }
    };
    let name = escape_markup(item.get("name").and_then(Value::as_str).unwrap_or(""));
    let mut type_line = escape_markup(item.get("typeLine").and_then(Value::as_str).unwrap_or(""));
    let base_type = escape_markup(item.get("baseType").and_then(Value::as_str).unwrap_or(""));
    if type_line.is_empty() {
        if !base_type.is_empty() {
            type_line = base_type.clone();
            missing.push("typeLine".to_string());
        } else {
            missing.push("typeLine".to_string());
            warnings.push("item has no typeLine or baseType; cannot make item text".to_string());
            let mut affixes = Map::new();
            for key in ["enchant", "rune", "implicit", "explicit", "fractured", "crafted", "desecrated"] {
                affixes.insert(key.to_string(), json!([]));
            }
            return ConvertedTradeItem {
                text: None,
                error: Some("listing item has no typeLine or baseType".to_string()),
                name: if name.is_empty() { "item".to_string() } else { name },
                base: base_type,
                rarity,
                item_level: item.get("ilvl").and_then(Value::as_i64),
                properties: Vec::new(),
                requirements: Vec::new(),
                affixes,
                sockets: Vec::new(),
                flags: json!({}),
                warnings,
                missing,
            };
        }
    }
    let mut properties = Vec::new();
    for property in item.get("properties").and_then(Value::as_array).into_iter().flatten() {
        if !property.is_object() {
            continue;
        }
        let mut normalized = property.clone();
        if let Some(value) = property_value(property) {
            normalized["value"] = json!(value);
        }
        properties.push(normalized);
    }
    let mut raw_lines = vec![format!("Rarity: {rarity}")];
    if matches!(rarity.as_str(), "RARE" | "UNIQUE" | "RELIC") {
        if !name.is_empty() {
            raw_lines.push(name.clone());
            if !type_line.is_empty() && type_line != name {
                raw_lines.push(type_line.clone());
            }
        } else {
            raw_lines.push(type_line.clone());
            missing.push("name".to_string());
        }
    } else {
        raw_lines.push(type_line.clone());
    }
    let quality_value = properties
        .iter()
        .find(|property| property.get("name").and_then(Value::as_str) == Some("Quality"))
        .and_then(|property| property.get("value"))
        .and_then(Value::as_str)
        .and_then(first_number_text);
    if let Some(quality) = quality_value {
        raw_lines.push(format!("Quality: {quality}"));
    }
    for property in &properties {
        let property_name = property.get("name").and_then(Value::as_str).unwrap_or("");
        let value = property.get("value").and_then(Value::as_str).unwrap_or("");
        if value.is_empty() {
            continue;
        }
        let is_catalyst = property_name.starts_with("Quality (") && property_name.ends_with(" Modifiers)");
        let recognized = matches!(
            property_name,
            "Armour" | "Evasion Rating" | "Energy Shield" | "Runic Ward" | "Ward" | "Spirit" | "Charm Slots" | "Radius" | "Limited to"
        );
        if is_catalyst || recognized {
            raw_lines.push(format!("{property_name}: {value}"));
        }
    }
    let item_level = item.get("ilvl").and_then(Value::as_i64);
    if let Some(level) = item_level {
        raw_lines.push(format!("Item Level: {level}"));
    } else if item.get("ilvl").is_none() {
        missing.push("ilvl".to_string());
    }
    let mut sockets = Vec::new();
    if let Some(list) = item.get("sockets").and_then(Value::as_array) {
        if !list.is_empty() {
            let mut socket_parts = Vec::new();
            for socket in list {
                let kind = socket.get("type").and_then(Value::as_str).unwrap_or("");
                socket_parts.push(if kind == "jewel" { "J" } else { "S" });
                sockets.push(socket.clone());
            }
            raw_lines.push(format!("Sockets: {}", socket_parts.join(" ")));
        }
    }
    let mut requirements = Vec::new();
    for requirement in item.get("requirements").and_then(Value::as_array).into_iter().flatten() {
        if !requirement.is_object() {
            continue;
        }
        let req_name = escape_markup(requirement.get("name").and_then(Value::as_str).unwrap_or(""));
        let value = property_value(requirement);
        let mut normalized = requirement.clone();
        if let Some(value) = &value {
            normalized["value"] = json!(value);
        }
        requirements.push(normalized);
        if let Some(value) = value {
            if req_name == "Level" {
                raw_lines.push(format!("LevelReq: {value}"));
            } else if req_name == "Class" {
                raw_lines.push(format!("Requires Class: {value}"));
            }
        }
    }
    let mut affixes = Map::new();
    for key in ["enchant", "rune", "implicit", "explicit", "fractured", "crafted", "desecrated"] {
        affixes.insert(key.to_string(), json!([]));
    }
    let enchant_lines = collect_mod_lines(item.get("enchantMods"), "enchant", "{enchant}", false, &mut affixes);
    let rune_lines = collect_mod_lines(item.get("runeMods"), "rune", "{rune}", false, &mut affixes);
    let implicit_lines = collect_mod_lines(item.get("implicitMods"), "implicit", "", true, &mut affixes);
    let mut explicit_lines = collect_mod_lines(item.get("explicitMods"), "explicit", "", true, &mut affixes);
    explicit_lines.extend(collect_mod_lines(item.get("fracturedMods"), "fractured", "", true, &mut affixes));
    explicit_lines.extend(collect_mod_lines(item.get("craftedMods"), "crafted", "", true, &mut affixes));
    explicit_lines.extend(collect_mod_lines(item.get("desecratedMods"), "desecrated", "", true, &mut affixes));
    let mods_summary = item.get("explicitMods").is_none()
        && item.get("implicitMods").is_none()
        && item.get("mods").and_then(Value::as_object).is_some();
    if mods_summary {
        warnings.push("item had no explicitMods/implicitMods lists; only mod ids were present and were not converted".to_string());
        missing.push("explicitMods".to_string());
    }
    let implicit_count = enchant_lines.len() + rune_lines.len() + implicit_lines.len();
    raw_lines.push(format!("Implicits: {implicit_count}"));
    for line in enchant_lines.into_iter().chain(rune_lines).chain(implicit_lines).chain(explicit_lines) {
        raw_lines.push(line);
    }
    if item.get("mirrored").and_then(Value::as_bool).unwrap_or(false) {
        raw_lines.push("Mirrored".to_string());
    }
    if item.get("doubleCorrupted").and_then(Value::as_bool).unwrap_or(false) {
        raw_lines.push("Twice Corrupted".to_string());
    } else if item.get("corrupted").and_then(Value::as_bool).unwrap_or(false) {
        raw_lines.push("Corrupted".to_string());
    }
    if item.get("sanctified").and_then(Value::as_bool).unwrap_or(false) {
        raw_lines.push("Sanctified".to_string());
    }
    let flags = json!({
        "corrupted": item.get("corrupted").and_then(Value::as_bool).unwrap_or(false),
        "mirrored": item.get("mirrored").and_then(Value::as_bool).unwrap_or(false),
        "doubleCorrupted": item.get("doubleCorrupted").and_then(Value::as_bool).unwrap_or(false),
        "sanctified": item.get("sanctified").and_then(Value::as_bool).unwrap_or(false),
        "fractured": item.get("fractured").and_then(Value::as_bool).unwrap_or(false),
        "desecrated": item.get("desecrated").and_then(Value::as_bool).unwrap_or(false),
        "mutated": item.get("mutated").and_then(Value::as_bool).unwrap_or(false),
        "identified": item.get("identified").and_then(Value::as_bool).unwrap_or(true),
    });
    ConvertedTradeItem {
        text: Some(raw_lines.join("\n")),
        error: None,
        name: if name.is_empty() { type_line.clone() } else { name },
        base: if base_type.is_empty() { type_line } else { base_type },
        rarity,
        item_level,
        properties,
        requirements,
        affixes,
        sockets,
        flags,
        warnings,
        missing,
    }
}

fn number_value(value: f64) -> Value {
    if value.fract() == 0.0 && value.abs() < 9.0e15 {
        json!(value as i64)
    } else {
        json!(value)
    }
}

fn trade_listing_link(league: &str, query_id: Option<&str>, item_id: Option<&str>) -> Value {
    match (query_id, item_id) {
        (Some(query_id), Some(item_id)) => Value::String(format!(
            "{}/poe2/{}/{}/{}",
            TRADE_SITE.trim_end_matches('/'),
            encode_path(league),
            encode_path(query_id),
            encode_path(item_id)
        )),
        _ => Value::Null,
    }
}

fn map_listing_entry(entry: &Value, index: usize, league: &str, query_id: Option<&str>) -> Value {
    let item = entry.get("item").filter(|value| value.is_object()).unwrap_or(entry);
    let listing = entry.get("listing").filter(|value| value.is_object()).cloned().unwrap_or_else(|| json!({}));
    let conversion = convert_trade_item(item);
    let mut warnings = conversion.warnings.clone();
    let mut missing = conversion.missing.clone();
    let row_id = entry
        .get("id")
        .and_then(Value::as_str)
        .or_else(|| item.get("id").and_then(Value::as_str))
        .map(str::to_string);
    let price_value = listing.get("price").filter(|value| value.is_object());
    let amount = price_value.and_then(|price| price.get("amount")).and_then(Value::as_f64);
    let currency = price_value
        .and_then(|price| price.get("currency"))
        .and_then(Value::as_str)
        .filter(|text| !text.is_empty())
        .map(str::to_string);
    let price_type = price_value.and_then(|price| price.get("type")).and_then(Value::as_str).map(str::to_string);
    let price_known = amount.is_some() && currency.is_some();
    let price = if price_known {
        json!({
            "amount": number_value(amount.unwrap_or(0.0)),
            "currency": currency.clone().unwrap_or_default(),
            "type": price_type,
            "known": true,
        })
    } else {
        Value::Null
    };
    if price_value.is_none() {
        warnings.push("listing has no price".to_string());
        missing.push("price".to_string());
    } else if !price_known {
        warnings.push("listing price is missing its amount or currency".to_string());
        missing.push("price".to_string());
    }
    let account = listing.get("account").filter(|value| value.is_object());
    let account_name = account.and_then(|acc| acc.get("name")).and_then(Value::as_str).map(str::to_string);
    let account_online = account.and_then(|acc| acc.get("online")).cloned().unwrap_or(Value::Null);
    let indexed = listing.get("indexed").cloned().unwrap_or(Value::Null);
    if indexed.is_null() {
        warnings.push("listing has no indexed time; availability age unknown".to_string());
    }
    let stash = listing.get("stash").filter(|value| value.is_object());
    let availability = json!({
        "account": account_name,
        "indexed": indexed,
        "stash": stash.and_then(|s| s.get("name")).cloned().unwrap_or(Value::Null),
        "stashX": stash.and_then(|s| s.get("x")).cloned().unwrap_or(Value::Null),
        "stashY": stash.and_then(|s| s.get("y")).cloned().unwrap_or(Value::Null),
        "whisper": listing.get("whisper").cloned().unwrap_or(Value::Null),
        "online": account_online,
    });
    if entry.get("item").filter(|value| value.is_object()).is_none() {
        warnings.push("listing has no item object".to_string());
        missing.push("item".to_string());
    }
    let link = trade_listing_link(league, query_id, row_id.as_deref());
    let item_fields = if conversion.error.is_none() && conversion.text.is_some() {
        json!({
            "name": conversion.name,
            "base": conversion.base,
            "rarity": conversion.rarity,
            "itemLevel": conversion.item_level,
            "corrupted": conversion.flags.get("corrupted").cloned().unwrap_or(json!(false)),
            "sockets": conversion.sockets.len(),
        })
    } else {
        Value::Null
    };
    let mut row = json!({
        "index": index,
        "id": row_id,
        "itemId": row_id,
        "queryId": query_id,
        "name": conversion.name,
        "base": conversion.base,
        "rarity": conversion.rarity,
        "itemLevel": conversion.item_level,
        "text": conversion.text,
        "raw": conversion.text,
        "parsed": conversion.error.is_none() && conversion.text.is_some(),
        "item": item_fields,
        "price": price,
        "priceKnown": price_known,
        "unpriced": !price_known,
        "amount": if price_known { number_value(amount.unwrap_or(0.0)) } else { Value::Null },
        "currency": currency.clone(),
        "currencyName": currency,
        "priceType": price_type,
        "availability": availability,
        "account": account_name,
        "indexed": indexed,
        "listingLink": link,
        "properties": conversion.properties,
        "requirements": conversion.requirements,
        "affixes": Value::Object(conversion.affixes),
        "sockets": conversion.sockets,
        "flags": conversion.flags,
        "warnings": warnings,
        "missing": missing,
    });
    if let Some(error) = conversion.error {
        row["error"] = json!(error);
    }
    row
}

fn annotate_listing_orderbook(rows: &mut [Value]) -> Value {
    let mut groups: HashMap<(String, String), Vec<usize>> = HashMap::new();
    let mut total_priced = 0u64;
    let mut total_unpriced = 0u64;
    for (index, row) in rows.iter().enumerate() {
        if row.get("priceKnown").and_then(Value::as_bool) == Some(true) {
            let currency = row.get("currency").and_then(Value::as_str).unwrap_or("");
            let amount = row.get("amount").and_then(Value::as_f64);
            if let (Some(currency), Some(amount)) = (Some(currency).filter(|text| !text.is_empty()), amount.filter(|value| value.is_finite())) {
                let key = (currency.to_ascii_lowercase(), format!("{amount:.6}"));
                groups.entry(key).or_default().push(index);
                total_priced += 1;
                continue;
            }
        }
        total_unpriced += 1;
    }
    let mut levels = Vec::new();
    for (_, indices) in groups {
        let depth = indices.len() as u64;
        let first = &rows[indices[0]];
        let currency = first.get("currency").cloned().unwrap_or(Value::Null);
        let amount = first.get("amount").cloned().unwrap_or(Value::Null);
        for index in indices {
            rows[index]["depth"] = json!(depth);
            rows[index]["orderbookDepth"] = json!(depth);
        }
        levels.push(json!({
            "currency": currency,
            "amount": amount,
            "depth": depth,
            "depthDefinition": "fetched listings at this price and currency",
        }));
    }
    levels.sort_by(|a, b| {
        let currency_a = a.get("currency").and_then(Value::as_str).unwrap_or("");
        let currency_b = b.get("currency").and_then(Value::as_str).unwrap_or("");
        currency_a
            .cmp(currency_b)
            .then_with(|| {
                a.get("amount")
                    .and_then(Value::as_f64)
                    .unwrap_or(0.0)
                    .partial_cmp(&b.get("amount").and_then(Value::as_f64).unwrap_or(0.0))
                    .unwrap_or(std::cmp::Ordering::Equal)
            })
    });
    json!({
        "source": "fetched listings",
        "depthDefinition": "count of fetched listings at the same price and currency",
        "totalPriced": total_priced,
        "totalUnpriced": total_unpriced,
        "levelCount": levels.len(),
        "levels": levels,
        "limit": "Depth covers the listings fetched by this request; it is not the provider's full order book.",
    })
}

fn convert_entries(
    shared: Option<&dyn MarketHost>,
    entries: &[Value],
    league: &str,
    query_id: &str,
    warnings: &mut Vec<String>,
) -> (Vec<Value>, bool) {
    if let Some(shared) = shared {
        let request = json!({
            "cmd": "trade.listings",
            "listings": entries,
            "league": league,
            "queryId": query_id,
        });
        if let Ok(answer) = shared.ask_engine(&request) {
            if let Some(rows) = answer.get("rows").and_then(Value::as_array) {
                for warning in answer.get("warnings").and_then(Value::as_array).into_iter().flatten() {
                    if let Some(text) = warning.as_str() {
                        warnings.push(text.to_string());
                    }
                }
                return (rows.clone(), true);
            }
        }
    }
    let rows = entries
        .iter()
        .enumerate()
        .map(|(index, entry)| map_listing_entry(entry, index + 1, league, Some(query_id)))
        .collect();
    (rows, false)
}

fn preflight_rate_error(
    rate: &Option<Value>,
    message: &str,
    transport: &dyn HttpTransport,
    url: &str,
    provider: &str,
    http_status: Option<u16>,
) -> Option<MarketError> {
    if !rate_limit_exhausted(rate) {
        return None;
    }
    let now = now_secs();
    let (wait, retry_at) = rate_limit_retry_info(rate, now);
    let wait = wait.or(Some(1));
    let retry_at = retry_at.or_else(|| Some(now.saturating_add(1)));
    let mut error = MarketError::new("rate_limited", message.to_string())
        .with_status(http_status.unwrap_or(429))
        .with_retry(wait, retry_at)
        .with_rate_limit(rate.clone())
        .with_retryable(true)
        .with_url(url)
        .with_provider(provider)
        .with_auth(transport.auth_summary());
    error.details.insert("blockedBeforeSend".to_string(), json!(true));
    Some(error)
}

fn attach_fetch_resume(mut error: MarketError, resume: Value, rows: usize) -> MarketError {
    error.details.insert("resume".to_string(), resume);
    error.details.insert("fetched".to_string(), json!(rows));
    error.details.insert("partial".to_string(), json!(rows > 0));
    error
}

fn fetch_listings_with(
    shared: Option<&dyn MarketHost>,
    args: &Value,
    transport: &mut dyn HttpTransport,
) -> Result<Value, MarketError> {
    let base = trade_api_base(args);
    let league = args.get("league").and_then(Value::as_str).unwrap_or("Standard").to_string();
    let mut query_id = args
        .get("queryId")
        .or_else(|| args.get("searchId"))
        .or_else(|| args.get("id"))
        .and_then(Value::as_str)
        .map(str::to_string);
    let mut result_ids = extract_ids(args);
    let mut searched = false;
    let mut search_total = None;
    let mut search_rate_limit = None;
    let mut search_url = None;
    let mut search_status = None;
    if query_id.is_none() || result_ids.is_empty() {
        if args.get("query").map(Value::is_object).unwrap_or(false) {
            // Search without this request's pagination/limit so page 2 of fetch isn't sliced twice.
            let search = search_trade_unpaginated(args, transport)?;
            query_id = search.get("queryId").and_then(Value::as_str).map(str::to_string);
            search_total = search.get("total").cloned();
            search_rate_limit = search.get("rateLimit").cloned();
            search_status = search.get("status").and_then(Value::as_u64).map(|status| status as u16);
            search_url = Some(format!("{}/search/{}/{}", base, encode_path(args.get("realm").and_then(Value::as_str).unwrap_or("poe2")), encode_path(&league)));
            result_ids = search
                .get("resultIds")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|value| value.as_str().map(str::to_string))
                .collect();
            searched = true;
        } else if query_id.is_none() {
            return Err(MarketError::invalid("fetch_listings needs 'queryId' and 'resultIds' (or 'results'), or 'query'"));
        } else if result_ids.is_empty() {
            return Err(MarketError::invalid(
                "fetch_listings needs result ids (resultIds/results, from search_trade) or 'query' to search first",
            ));
        }
    }
    let query_id = query_id.ok_or_else(|| MarketError::invalid("fetch_listings has no query id"))?;
    let page = args.get("page").and_then(Value::as_u64).unwrap_or(1).max(1) as usize;
    let requested_size = args
        .get("pageSize")
        .or_else(|| args.get("limit"))
        .or_else(|| args.get("maxListings"))
        .and_then(Value::as_u64)
        .unwrap_or(10) as usize;
    let page_size = requested_size.clamp(1, 100);
    let total_ids = result_ids.len();
    let start = args
        .get("startIndex")
        .and_then(u64_from_value)
        .map(|index| index as usize)
        .unwrap_or_else(|| (page - 1).saturating_mul(page_size));
    let end = (start + page_size).min(total_ids);
    let page_ids: Vec<String> = if start < total_ids {
        result_ids[start..end].to_vec()
    } else {
        Vec::new()
    };
    let total_pages = if total_ids == 0 { 0 } else { total_ids.div_ceil(page_size) };
    let effective_page = if args.get("startIndex").is_some() && page_size > 0 {
        start / page_size + 1
    } else {
        page
    };
    let fetch_base_url = format!("{}/fetch/", base);
    let resume_for = |resume_index: usize, page_complete: bool, retry_after: Option<u64>, retry_at: Option<u64>| -> Value {
        let resume_index = resume_index.min(total_ids);
        let remaining_ids = result_ids[resume_index..].to_vec();
        json!({
            "queryId": query_id,
            "league": league,
            "startIndex": resume_index,
            "nextIndex": resume_index,
            "page": effective_page,
            "nextPage": if !page_complete { effective_page } else if effective_page < total_pages { effective_page + 1 } else { 0 },
            "pageSize": page_size,
            "remaining": total_ids.saturating_sub(resume_index),
            "remainingIds": remaining_ids,
            "nextRequest": {
                "queryId": query_id,
                "league": league,
                "resultIds": result_ids[resume_index..].to_vec(),
                "page": 1,
                "pageSize": page_size,
                "startIndex": 0,
            },
            "retryAfter": retry_after,
            "retryAt": retry_at,
        })
    };

    if searched {
        if let Some(error) = preflight_rate_error(
            &search_rate_limit,
            "trade rate limit reached after search; fetch listings later",
            transport,
            search_url.as_deref().unwrap_or(&fetch_base_url),
            "pathofexile",
            search_status,
        ) {
            let resume = resume_for(start, false, error.retry_after, error.retry_at);
            return Err(attach_fetch_resume(error, resume, 0));
        }
    }

    let chunks: Vec<&[String]> = page_ids.chunks(10).collect();
    let chunk_count = chunks.len();
    let mut rows = Vec::new();
    let mut warnings = Vec::new();
    let mut rate_limits = Vec::new();
    let mut rate_limited = false;
    let mut engine_converted = false;
    let mut processed_ids = 0usize;
    let mut partial_error: Option<MarketError> = None;
    let mut last_status: Option<u16> = search_status;
    for (chunk_index, chunk) in chunks.iter().enumerate() {
        let fetch_url = format!("{}/fetch/{}?query={}", base, chunk.join(","), encode_path(&query_id));
        let response = match transport.request("GET", &fetch_url, None).map_err(|error| {
            error.with_url(&fetch_url).with_provider("pathofexile").with_league(Some(&league))
        }) {
            Ok(response) => response,
            Err(error) => {
                let retry_after = error.retry_after;
                let retry_at = error.retry_at;
                let resume = resume_for(start + processed_ids, false, retry_after, retry_at);
                if rows.is_empty() {
                    return Err(attach_fetch_resume(error, resume, 0));
                }
                warnings.push(format!("stopped fetching listings: {}", transport.redact(&error.message)));
                partial_error = Some(attach_fetch_resume(error, resume, rows.len()));
                break;
            }
        };
        last_status = Some(response.status);
        let rate = parse_rate_limits(&response.headers);
        if let Some(limit) = &rate {
            rate_limits.push(limit.clone());
        }
        let parsed: Option<Value> = serde_json::from_str(&response.body).ok();
        if !(200..300).contains(&response.status) {
            let detail = transport.redact(&response_error_detail(&response, parsed.as_ref()));
            let hint = rate_limit_hint(&rate);
            let rate_signal = response.status == 429 || rate_limit_exhausted(&rate);
            let error = http_market_error("trade fetch", &response, parsed.as_ref(), &rate, transport, &fetch_url, "pathofexile");
            let resume = resume_for(start + processed_ids, false, error.retry_after, error.retry_at);
            if rows.is_empty() {
                return Err(attach_fetch_resume(error, resume, 0));
            }
            warnings.push(format!("stopped fetching listings after HTTP {}: {}{hint}", response.status, detail));
            if rate_signal {
                rate_limited = true;
            }
            partial_error = Some(attach_fetch_resume(error, resume, rows.len()));
            break;
        }
        let value = match parsed {
            Some(value) => value,
            None => {
                let error = MarketError::new(
                    "invalid_response",
                    format!("trade fetch answered with unreadable JSON (HTTP {})", response.status),
                )
                .with_status(response.status)
                .with_retryable(true)
                .with_url(&fetch_url)
                .with_provider("pathofexile")
                .with_auth(transport.auth_summary());
                let resume = resume_for(start + processed_ids, false, None, None);
                if rows.is_empty() {
                    return Err(attach_fetch_resume(error, resume, 0));
                }
                warnings.push("stopped fetching listings: unreadable response".to_string());
                partial_error = Some(attach_fetch_resume(error, resume, rows.len()));
                break;
            }
        };
        if let Some(error_value) = value.get("error") {
            let detail = transport.redact(
                error_value
                    .get("message")
                    .and_then(Value::as_str)
                    .or_else(|| error_value.as_str())
                    .unwrap_or("unknown error"),
            );
            let hint = rate_limit_hint(&rate);
            let error = payload_market_error("trade fetch", &response, &value, &rate, transport, &fetch_url, "pathofexile");
            let resume = resume_for(start + processed_ids, false, error.retry_after, error.retry_at);
            if rows.is_empty() {
                return Err(attach_fetch_resume(error, resume, 0));
            }
            warnings.push(format!("stopped fetching listings: {detail}{hint}"));
            if rate_limit_exhausted(&rate) {
                rate_limited = true;
            }
            partial_error = Some(attach_fetch_resume(error, resume, rows.len()));
            break;
        }
        let entries = value.get("result").and_then(Value::as_array).cloned().unwrap_or_default();
        let (converted_rows, used_engine) = convert_entries(shared, &entries, &league, &query_id, &mut warnings);
        rows.extend(converted_rows);
        processed_ids += chunk.len();
        engine_converted = engine_converted || used_engine;
        if rate_limit_exhausted(&rate) {
            rate_limited = true;
            warnings.push("trade rate limit reached; stopped fetching further listing blocks".to_string());
            if chunk_index + 1 < chunk_count || effective_page < total_pages {
                let (wait, retry_at) = rate_limit_retry_info(&rate, now_secs());
                let error = MarketError::new(
                    "rate_limited",
                    "trade rate limit reached; stopped fetching further listing blocks",
                )
                .with_status(response.status)
                .with_retry(wait, retry_at)
                .with_rate_limit(rate.clone())
                .with_retryable(true)
                .with_url(&fetch_url)
                .with_provider("pathofexile")
                .with_auth(transport.auth_summary());
                let resume = resume_for(start + processed_ids, false, error.retry_after, error.retry_at);
                partial_error = Some(attach_fetch_resume(error, resume, rows.len()));
            }
            break;
        }
    }
    let page_complete = processed_ids >= page_ids.len();
    let has_more = effective_page < total_pages;
    let truncated = has_more || rate_limited || !page_complete;
    let resume_index = (start + processed_ids).min(total_ids);
    let resume_page_complete = page_complete;
    let resume = if truncated {
        resume_for(
            resume_index,
            resume_page_complete,
            partial_error.as_ref().and_then(|error| error.retry_after),
            partial_error.as_ref().and_then(|error| error.retry_at),
        )
    } else {
        Value::Null
    };
    let retry_after = partial_error.as_ref().and_then(|error| error.retry_after);
    let retry_at = partial_error.as_ref().and_then(|error| error.retry_at);
    let retryable = partial_error.as_ref().map(|error| error.retryable).unwrap_or(false);
    let orderbook = annotate_listing_orderbook(&mut rows);
    let mut out = json!({
        "ok": true,
        "status": last_status,
        "httpStatus": last_status,
        "league": league,
        "queryId": query_id,
        "fetched": rows.len(),
        "rows": rows,
        "orderbook": orderbook,
        "pagination": {
            "page": effective_page,
            "pageSize": page_size,
            "totalIds": total_ids,
            "totalPages": total_pages,
            "hasMore": has_more,
            "nextPage": if has_more { Some(effective_page + 1) } else { None },
            "nextIndex": resume_index,
            "fetchedIds": processed_ids,
            "complete": page_complete,
            "partial": !page_complete,
            "truncated": truncated,
            "resume": resume,
        },
        "searched": searched,
        "engineConverted": engine_converted,
        "rateLimited": rate_limited,
        "partial": !page_complete,
        "truncated": truncated,
        "retryAfter": retry_after,
        "retryAt": retry_at,
        "retryable": retryable,
        "warnings": warnings,
    });
    if let Some(error) = partial_error {
        out["error"] = error.to_detail();
    }
    if let Some(total) = search_total {
        out["total"] = total;
    }
    if let Some(rate) = search_rate_limit {
        if rate_limits.is_empty() {
            rate_limits.push(rate);
        }
    }
    if let Some(rate) = rate_limits.last() {
        out["rateLimit"] = rate.clone();
    }
    if !rate_limits.is_empty() {
        out["rateLimits"] = json!(rate_limits);
    }
    attach_auth_summary(&mut out, transport);
    Ok(out)
}

pub fn fetch_listings(shared: &dyn MarketHost, args: &Value) -> Result<Value, String> {
    fetch_listings_inner(shared, args).map_err(MarketError::into_public_string)
}

fn fetch_listings_inner(shared: &dyn MarketHost, args: &Value) -> Result<Value, MarketError> {
    let mut transport = transport_for_args(Some(shared), args)?;
    fetch_listings_with(Some(shared), args, transport.as_mut())
}

// ---- market prices ----

fn number_from_value(value: &Value) -> Option<f64> {
    match value {
        Value::Number(number) => number.as_f64(),
        Value::String(text) => text.trim().replace(',', "").parse::<f64>().ok(),
        _ => None,
    }
}

fn u64_from_value(value: &Value) -> Option<u64> {
    match value {
        Value::Number(number) => number.as_u64().or_else(|| number.as_f64().filter(|v| *v >= 0.0).map(|v| v as u64)),
        Value::String(text) => text.trim().parse::<u64>().ok(),
        _ => None,
    }
}

fn parse_time_value(value: &Value) -> (Option<u64>, Option<String>) {
    parse_observation_time(value)
}

fn freshness_status(stale: Option<&Value>, observed_at: Option<u64>, max_age: Option<u64>) -> &'static str {
    if observed_at.is_none() {
        "unknown"
    } else if max_age.is_none() {
        "unchecked"
    } else {
        match stale {
            Some(Value::Bool(true)) => "stale",
            Some(Value::Bool(false)) => "fresh",
            _ => "unknown",
        }
    }
}

#[derive(Clone, Debug)]
struct ObservedRate {
    from: String,
    to: String,
    rate: f64,
    observed_at: Option<u64>,
    observed_text: Option<String>,
    observed_at_source: Option<String>,
    source: Option<String>,
    depth: Option<u64>,
}

fn parse_rate_source(
    value: &Value,
    base_hint: Option<&str>,
    default_source: Option<&str>,
    warnings: &mut Vec<String>,
    out: &mut Vec<ObservedRate>,
) {
    match value {
        Value::Array(entries) => {
            for entry in entries {
                if !entry.is_object() {
                    continue;
                }
                let mut from = entry.get("from").or_else(|| entry.get("fromCurrency")).and_then(Value::as_str).map(str::to_string);
                let mut to = entry.get("to").or_else(|| entry.get("toCurrency")).and_then(Value::as_str).map(str::to_string);
                if let Some(pair) = entry.get("pair").and_then(Value::as_str) {
                    if let Some((a, b)) = pair.split_once(':').or_else(|| pair.split_once('/')) {
                        from = from.or_else(|| Some(a.trim().to_string()));
                        to = to.or_else(|| Some(b.trim().to_string()));
                    }
                }
                let rate = entry.get("rate").and_then(number_from_value).or_else(|| entry.get("amount").and_then(number_from_value));
                let (observed_at, observed_text) = entry
                    .get("observedAt")
                    .or_else(|| entry.get("timestamp"))
                    .or_else(|| entry.get("updatedAt"))
                    .map(|v| parse_time_value(v))
                    .unwrap_or((None, None));
                match (from, to, rate) {
                    (Some(from), Some(to), Some(rate)) if rate > 0.0 && from != to => {
                        out.push(ObservedRate {
                            from,
                            to,
                            rate,
                            observed_at,
                            observed_text,
                            observed_at_source: entry.get("observedAtSource").and_then(Value::as_str).map(str::to_string).or_else(|| observed_at.map(|_| "payload".to_string())),
                            source: entry.get("source").and_then(Value::as_str).map(str::to_string).or_else(|| default_source.map(str::to_string)),
                            depth: entry.get("depth").and_then(u64_from_value),
                        });
                    }
                    _ => warnings.push("ignored a currency rate without from, to and a positive rate".to_string()),
                }
            }
        }
        Value::Object(object) => {
            if let Some(rates) = object.get("rates").or_else(|| object.get("conversions")) {
                let base = object
                    .get("base")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .or_else(|| base_hint.map(str::to_string));
                let source = object
                    .get("source")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .or_else(|| default_source.map(str::to_string));
                parse_rate_source(
                    rates,
                    base.as_deref(),
                    source.as_deref(),
                    warnings,
                    out,
                );
                return;
            }
            if object.contains_key("rate") && (object.contains_key("from") || object.contains_key("to")) {
                parse_rate_source(&Value::Array(vec![value.clone()]), None, default_source, warnings, out);
                return;
            }
            for (key, entry) in object {
                if matches!(key.as_str(), "source" | "timestamp" | "observedAt" | "base" | "league" | "depth") {
                    continue;
                }
                let from = entry.get("from").and_then(Value::as_str).map(str::to_string).unwrap_or_else(|| key.clone());
                let to = entry
                    .get("to")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .or_else(|| base_hint.map(str::to_string));
                let rate = if entry.is_object() {
                    entry.get("rate").and_then(number_from_value)
                } else {
                    number_from_value(entry)
                };
                let (observed_at, observed_text) = entry
                    .as_object()
                    .and_then(|map| {
                        map.get("observedAt")
                            .or_else(|| map.get("timestamp"))
                            .or_else(|| map.get("updatedAt"))
                            .map(parse_time_value)
                    })
                    .unwrap_or((None, None));
                match (to, rate) {
                    (Some(to), Some(rate)) if rate > 0.0 && from != to => {
                        out.push(ObservedRate {
                            from,
                            to,
                            rate,
                            observed_at,
                            observed_text,
                            observed_at_source: entry.get("observedAtSource").and_then(Value::as_str).map(str::to_string).or_else(|| observed_at.map(|_| "payload".to_string())),
                            source: entry
                                .get("source")
                                .and_then(Value::as_str)
                                .map(str::to_string)
                                .or_else(|| default_source.map(str::to_string)),
                            depth: entry.get("depth").and_then(u64_from_value),
                        });
                    }
                    _ => warnings.push(format!("ignored rate '{key}': it needs an explicit target currency and positive rate")),
                }
            }
        }
        _ => {}
    }
}

fn collect_rates(args: &Value, meta: &Value, warnings: &mut Vec<String>) -> Vec<ObservedRate> {
    let mut rates = Vec::new();
    let sources = [
        args.get("currencyRates"),
        args.get("conversions"),
        args.get("rates"),
        meta.get("currencyRates"),
        meta.get("conversions"),
        meta.get("rates"),
    ];
    for source in sources.into_iter().flatten() {
        let base = args
            .get("baseCurrency")
            .and_then(Value::as_str)
            .or_else(|| meta.get("base").and_then(Value::as_str));
        parse_rate_source(
            source,
            base,
            args.get("source").and_then(Value::as_str).or(Some("pasted")),
            warnings,
            &mut rates,
        );
    }
    let mut unique: Vec<ObservedRate> = Vec::new();
    for rate in rates {
        let duplicate = unique.iter().any(|seen| {
            seen.from.eq_ignore_ascii_case(&rate.from)
                && seen.to.eq_ignore_ascii_case(&rate.to)
                && (seen.rate - rate.rate).abs() < 1e-12
                && seen.observed_at == rate.observed_at
                && seen.source == rate.source
                && seen.depth == rate.depth
        });
        if !duplicate {
            unique.push(rate);
        }
    }
    unique
}

fn parse_pasted_lines(text: &str, warnings: &mut Vec<String>) -> Value {
    let trimmed = text.trim();
    if trimmed.starts_with('{') || trimmed.starts_with('[') {
        if let Ok(parsed) = serde_json::from_str::<Value>(trimmed) {
            return parsed;
        }
    }
    let mut map = Map::new();
    for line in trimmed.lines().map(str::trim).filter(|line| !line.is_empty()) {
        let (name, rest) = line
            .split_once(':')
            .or_else(|| line.split_once('='))
            .unwrap_or(("", ""));
        let name = name.trim();
        if name.is_empty() {
            warnings.push(format!("couldn't parse pasted price line: {line}"));
            continue;
        }
        let parts: Vec<&str> = rest.split_whitespace().collect();
        if parts.len() >= 2 {
            if let Ok(amount) = parts[0].replace(',', "").parse::<f64>() {
                map.insert(name.to_string(), json!({ "amount": amount, "currency": parts[1] }));
                continue;
            }
            if let Ok(amount) = parts[1].replace(',', "").parse::<f64>() {
                map.insert(name.to_string(), json!({ "amount": amount, "currency": parts[0] }));
                continue;
            }
        }
        if parts.len() == 1 && parts[0].eq_ignore_ascii_case("unpriced") {
            map.insert(name.to_string(), json!({ "unpriced": true }));
        } else {
            warnings.push(format!("couldn't parse pasted price line: {line}"));
            map.insert(name.to_string(), json!({ "unpriced": true }));
        }
    }
    Value::Object(map)
}

fn unwrap_market_container(value: Value, default_source: &str, args: &Value) -> (Value, Value, String) {
    if let Some(object) = value.as_object() {
        for key in ["prices", "rows", "items", "records"] {
            if let Some(inner) = object.get(key) {
                if inner.is_array() || inner.is_object() {
                    let mut meta = value.clone();
                    if let Some(meta_object) = meta.as_object_mut() {
                        meta_object.remove(key);
                    }
                    let source = object
                        .get("source")
                        .and_then(Value::as_str)
                        .map(str::to_string)
                        .or_else(|| args.get("source").and_then(Value::as_str).map(str::to_string))
                        .unwrap_or_else(|| default_source.to_string());
                    return (inner.clone(), meta, source);
                }
            }
        }
    }
    let source = args
        .get("source")
        .and_then(Value::as_str)
        .map(str::to_string)
        .unwrap_or_else(|| default_source.to_string());
    (value, args.clone(), source)
}

fn extract_market_input(args: &Value, warnings: &mut Vec<String>) -> Option<(Value, Value, String, bool)> {
    if let Some(pasted) = args.get("pasted") {
        let value = match pasted {
            Value::String(text) => parse_pasted_lines(text, warnings),
            other => other.clone(),
        };
        let (data, meta, source) = unwrap_market_container(value, "pasted", args);
        return Some((data, meta, source, false));
    }
    for key in ["data", "prices", "records"] {
        if let Some(value) = args.get(key) {
            let value = match value {
                Value::String(text) => parse_pasted_lines(text, warnings),
                other => other.clone(),
            };
            let (data, meta, source) = unwrap_market_container(value, "pasted", args);
            return Some((data, meta, source, false));
        }
    }
    if let Some(cache) = args.get("cache") {
        if let Some(cache_object) = cache.as_object() {
            if cache_object.contains_key("responses") || cache_object.contains_key("search") || cache_object.contains_key("fetch") {
                return None;
            }
        }
        let value = match cache {
            Value::String(text) => parse_pasted_lines(text, warnings),
            other => other.clone(),
        };
        let (data, meta, source) = unwrap_market_container(value, "cache", args);
        return Some((data, meta, source, true));
    }
    None
}

fn parse_trade_price(value: &Value) -> (Option<f64>, Option<String>) {
    match value {
        Value::Number(number) => (number.as_f64(), None),
        Value::String(text) => {
            let mut amount = None;
            let mut currency = None;
            for token in text.split_whitespace() {
                if let Ok(number) = token.trim_matches(|c: char| !c.is_ascii_digit() && c != '.' && c != '-').parse::<f64>() {
                    if amount.is_none() {
                        amount = Some(number);
                        continue;
                    }
                }
                if currency.is_none() {
                    currency = Some(token.to_string());
                }
            }
            (amount, currency)
        }
        Value::Object(object) => {
            let amount = object
                .get("amount")
                .or_else(|| object.get("value"))
                .and_then(number_from_value);
            let currency = object
                .get("currency")
                .and_then(Value::as_str)
                .filter(|text| !text.is_empty())
                .map(str::to_string);
            (amount, currency)
        }
        _ => (None, None),
    }
}

fn copy_optional_fields(row: &mut Value, value: &Value, meta: &Value) {
    let Some(target) = row.as_object_mut() else {
        return;
    };
    let source = value.as_object();
    for key in [
        "id",
        "detailsId",
        "volumePrimaryValue",
        "maxVolumeCurrency",
        "maxVolumeRate",
        "sparkline",
        "unavailableReason",
        "provider",
        "game",
        "primaryValue",
        "currencyName",
        "count",
        "baseType",
        "variant",
        "links",
        "icon",
        "pay",
        "receive",
        "lowConfidence",
        "chaosValue",
        "exaltedValue",
        "divineValue",
    ] {
        if let Some(field) = source.and_then(|map| map.get(key)).or_else(|| meta.get(key)) {
            if !field.is_null() {
                target.insert(key.to_string(), field.clone());
            }
        }
    }
}

fn parse_price_row(
    name: &str,
    value: &Value,
    meta: &Value,
    args: &Value,
    default_source: &str,
    retrieved_at: u64,
    warnings: &mut Vec<String>,
) -> Option<Value> {
    let requested_league = args.get("league").and_then(Value::as_str);
    let meta_league = meta.get("league").and_then(Value::as_str);
    let row_league = value
        .get("league")
        .and_then(Value::as_str)
        .or(meta_league);
    if let (Some(requested), Some(league)) = (requested_league, row_league) {
        if !requested.eq_ignore_ascii_case(league) {
            warnings.push(format!("skipped price for {name}: league {league} is not {requested}"));
            return None;
        }
    }
    if requested_league.is_some() && row_league.is_none() {
        warnings.push(format!("price for {name} has no league; kept for requested league"));
    }
    let object = value.as_object();
    let explicit_unpriced = object
        .map(|map| map.get("unpriced").and_then(Value::as_bool).unwrap_or(false) || map.get("priceKnown").and_then(Value::as_bool) == Some(false))
        .unwrap_or(false);
    let meta_price_source = meta.get("price");
    let (mut amount, mut currency, mut price_type) = if let Some(object) = object {
        let (price_amount, price_currency) = if let Some(price) = object.get("price") {
            let (a, mut c) = parse_trade_price(price);
            if let Some(currency) = object.get("currency").and_then(Value::as_str) {
                c = c.or_else(|| Some(currency.to_string()));
            }
            (a, c)
        } else {
            let a = object
                .get("amount")
                .or_else(|| object.get("value"))
                .or_else(|| object.get("priceAmount"))
                .and_then(number_from_value);
            let c = object
                .get("currency")
                .or_else(|| object.get("priceCurrency"))
                .and_then(Value::as_str)
                .or_else(|| meta.get("currency").and_then(Value::as_str))
                .map(str::to_string);
            (a, c)
        };
        let price_type = object
            .get("priceType")
            .or_else(|| object.get("type"))
            .and_then(Value::as_str)
            .map(str::to_string);
        (price_amount, price_currency, price_type)
    } else {
        let (a, c) = parse_trade_price(value);
        let meta_currency = meta.get("currency").and_then(Value::as_str).map(str::to_string);
        (a, c.or(meta_currency), None)
    };
    if amount.is_none() {
        if let Some(price) = meta_price_source {
            let (a, c) = parse_trade_price(price);
            amount = a;
            currency = currency.or(c);
        }
    }
    if amount.is_some() && currency.is_none() {
        currency = meta.get("currency").and_then(Value::as_str).map(str::to_string);
    }
    if object.and_then(|map| map.get("price")).and_then(Value::as_object).is_some() {
        let price_object = object.and_then(|map| map.get("price")).and_then(Value::as_object).unwrap();
        if price_type.is_none() {
            price_type = price_object.get("type").and_then(Value::as_str).map(str::to_string);
        }
    }
    let price_known = !explicit_unpriced && amount.is_some() && currency.as_deref().map(|c| !c.is_empty()).unwrap_or(false);
    let row_observed = object.and_then(|map| {
        map.get("observedAt")
            .or_else(|| map.get("timestamp"))
            .or_else(|| map.get("updatedAt"))
            .or_else(|| map.get("updated_at"))
            .or_else(|| map.get("time"))
            .or_else(|| map.get("price").and_then(|price| price.get("observedAt")))
    });
    let meta_observed = meta.get("observedAt").or_else(|| meta.get("timestamp")).or_else(|| meta.get("updatedAt"));
    let observed_source = row_observed.or(meta_observed);
    let (observed_at, observed_text) = observed_source.map(parse_time_value).unwrap_or((None, None));
    if observed_at.is_none() && observed_text.is_some() {
        warnings.push(format!("price for {name} has a non-numeric timestamp; age is unknown"));
    }
    let observed_at_source = object
        .and_then(|map| map.get("observedAtSource"))
        .and_then(Value::as_str)
        .map(str::to_string)
        .or_else(|| meta.get("observedAtSource").and_then(Value::as_str).map(str::to_string))
        .unwrap_or_else(|| if row_observed.is_some() { "payload".to_string() } else if meta_observed.is_some() { "payload".to_string() } else { "unknown".to_string() });
    let source = object
        .and_then(|map| map.get("source"))
        .and_then(Value::as_str)
        .map(str::to_string)
        .or_else(|| meta.get("source").and_then(Value::as_str).map(str::to_string))
        .unwrap_or_else(|| default_source.to_string());
    let depth = object
        .and_then(|map| map.get("depth").and_then(u64_from_value))
        .or_else(|| meta.get("depth").and_then(u64_from_value))
        .or_else(|| args.get("depth").and_then(u64_from_value));
    let evidence = object
        .and_then(|map| map.get("evidence").or_else(|| map.get("kind")))
        .and_then(Value::as_str)
        .map(str::to_string)
        .or_else(|| price_type.clone());
    let category = object
        .and_then(|map| map.get("category"))
        .and_then(Value::as_str)
        .map(str::to_string);
    let age = observed_at.and_then(|time| retrieved_at.checked_sub(time));
    let max_age = args.get("maxAge").or_else(|| args.get("maxAgeSeconds")).and_then(u64_from_value);
    let stale = max_age.map(|limit| match age {
        Some(age) => Value::Bool(age > limit),
        None => Value::Null,
    });
    if stale == Some(Value::Bool(true)) {
        warnings.push(format!("price for {name} is older than maxAge"));
    }
    let freshness = freshness_status(stale.as_ref(), observed_at, max_age);
    let provenance = json!({
        "source": source,
        "league": row_league,
        "observedAt": observed_at,
        "observedAtText": observed_text,
        "observedAtSource": observed_at_source,
        "ageSeconds": age,
        "maxAgeSeconds": max_age,
        "stale": stale,
        "freshness": freshness,
        "depth": depth,
        "evidence": evidence,
        "priceType": price_type,
    });
    let mut row = if price_known {
        json!({
            "name": name,
            "category": category,
            "price": {
                "amount": number_value(amount.unwrap_or(0.0)),
                "currency": currency.clone().unwrap_or_default(),
                "type": price_type,
            },
            "priceKnown": true,
            "unpriced": false,
            "amount": number_value(amount.unwrap_or(0.0)),
            "currency": currency,
            "priceType": price_type,
            "observedAt": observed_at,
            "observedAtText": observed_text,
            "observedAtSource": observed_at_source,
            "ageSeconds": age,
            "maxAgeSeconds": max_age,
            "stale": stale,
            "freshness": freshness,
            "source": source,
            "depth": depth,
            "league": row_league,
            "evidence": evidence,
            "provenance": provenance,
            "converted": Value::Null,
        })
    } else {
        json!({
            "name": name,
            "category": category,
            "price": Value::Null,
            "priceKnown": false,
            "unpriced": true,
            "amount": Value::Null,
            "currency": currency,
            "priceType": price_type,
            "observedAt": observed_at,
            "observedAtText": observed_text,
            "observedAtSource": observed_at_source,
            "ageSeconds": age,
            "maxAgeSeconds": max_age,
            "stale": stale,
            "freshness": freshness,
            "source": source,
            "depth": depth,
            "league": row_league,
            "evidence": evidence,
            "provenance": provenance,
            "converted": Value::Null,
        })
    };
    copy_optional_fields(&mut row, value, meta);
    Some(row)
}

fn find_rate(rates: &[ObservedRate], from: &str, to: &str) -> Option<(ObservedRate, bool)> {
    let mut best: Option<&ObservedRate> = None;
    for rate in rates {
        if rate.from.eq_ignore_ascii_case(from) && rate.to.eq_ignore_ascii_case(to) {
            if best.map_or(true, |current| rate.observed_at.unwrap_or(0) > current.observed_at.unwrap_or(0)) {
                best = Some(rate);
            }
        }
    }
    if let Some(rate) = best {
        return Some((rate.clone(), false));
    }
    for rate in rates {
        if rate.from.eq_ignore_ascii_case(to) && rate.to.eq_ignore_ascii_case(from) {
            if best.map_or(true, |current| rate.observed_at.unwrap_or(0) > current.observed_at.unwrap_or(0)) {
                best = Some(rate);
            }
        }
    }
    best.map(|rate| (rate.clone(), true))
}

fn string_list(value: Option<&Value>) -> Vec<String> {
    match value {
        Some(Value::String(text)) => {
            let trimmed = text.trim();
            if trimmed.is_empty() {
                Vec::new()
            } else {
                vec![trimmed.to_string()]
            }
        }
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(|item| item.as_str().map(str::trim).filter(|text| !text.is_empty()).map(str::to_string))
            .collect(),
        _ => Vec::new(),
    }
}

fn is_poe_ninja_source(text: &str) -> bool {
    let lower = text.trim().to_ascii_lowercase();
    matches!(lower.as_str(), "poe.ninja" | "poeninja" | "poe-ninja" | "ninja")
        || lower.starts_with("poe.ninja:")
        || lower.starts_with("poe.ninja/")
}

fn requested_price_provider(args: &Value, live_args: Option<&Value>) -> Option<&'static str> {
    let candidates = [
        args.get("priceSource"),
        args.get("provider"),
        live_args.and_then(|value| value.get("source")),
        live_args.and_then(|value| value.get("provider")),
        args.get("source"),
    ];
    for candidate in candidates.into_iter().flatten() {
        if let Some(text) = candidate.as_str() {
            if is_poe_ninja_source(text) {
                return Some("poe.ninja");
            }
        }
    }
    None
}

fn live_string(args: &Value, live_args: Option<&Value>, keys: &[&str]) -> Option<String> {
    for key in keys {
        if let Some(text) = args.get(*key).and_then(Value::as_str).map(str::trim).filter(|text| !text.is_empty()) {
            return Some(text.to_string());
        }
    }
    if let Some(live) = live_args {
        for key in keys {
            if let Some(text) = live.get(*key).and_then(Value::as_str).map(str::trim).filter(|text| !text.is_empty()) {
                return Some(text.to_string());
            }
        }
    }
    None
}

fn live_bool(args: &Value, live_args: Option<&Value>, keys: &[&str]) -> Option<bool> {
    for key in keys {
        if let Some(flag) = args.get(*key).and_then(Value::as_bool) {
            return Some(flag);
        }
    }
    if let Some(live) = live_args {
        for key in keys {
            if let Some(flag) = live.get(*key).and_then(Value::as_bool) {
                return Some(flag);
            }
        }
    }
    None
}

fn normalize_poe_ninja_type(raw: &str) -> Result<String, MarketError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(MarketError::invalid("poe.ninja price source needs a non-empty type/category").with_provider("poe.ninja"));
    }
    let lower = trimmed.to_ascii_lowercase().replace([' ', '_', '-'], "");
    let canonical = match lower.as_str() {
        "currency" | "currencies" => "Currency",
        "fragment" | "fragments" => "Fragments",
        "abyss" | "abyssalbones" => "Abyss",
        "uncutgem" | "uncutgems" => "UncutGems",
        "lineagesupportgem" | "lineagesupportgems" | "lineagegems" => "LineageSupportGems",
        "essence" | "essences" => "Essences",
        "soulcore" | "soulcores" => "SoulCores",
        "idol" | "idols" => "Idols",
        "rune" | "runes" => "Runes",
        "ritual" | "omens" => "Ritual",
        "expedition" => "Expedition",
        "delirium" | "liquidemotions" => "Delirium",
        "breach" | "catalysts" => "Breach",
        "verisium" => "Verisium",
        _ => {
            if !trimmed.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-')) {
                return Err(MarketError::invalid(
                    "poe.ninja type/category must be a simple category name such as Currency, Runes or Essences",
                )
                .with_provider("poe.ninja"));
            }
            return Ok(trimmed.to_string());
        }
    };
    Ok(canonical.to_string())
}

struct PoeNinjaItemMeta {
    name: Option<String>,
    category: Option<String>,
    details_id: Option<String>,
}

fn collect_poe_ninja_items(value: &Value) -> HashMap<String, PoeNinjaItemMeta> {
    let mut items: HashMap<String, PoeNinjaItemMeta> = HashMap::new();
    for list in [value.get("items"), value.pointer("/core/items"), value.get("currencyDetails")] {
        let Some(entries) = list.and_then(Value::as_array) else {
            continue;
        };
        for entry in entries {
            let Some(object) = entry.as_object() else {
                continue;
            };
            let id = object
                .get("id")
                .or_else(|| object.get("tradeId"))
                .and_then(|value| match value {
                    Value::String(text) if !text.is_empty() => Some(text.clone()),
                    Value::Number(number) => Some(number.to_string()),
                    _ => None,
                });
            let Some(id) = id else {
                continue;
            };
            let meta = PoeNinjaItemMeta {
                name: object
                    .get("name")
                    .or_else(|| object.get("currencyTypeName"))
                    .and_then(Value::as_str)
                    .map(str::to_string),
                category: object.get("category").and_then(Value::as_str).map(str::to_string),
                details_id: object.get("detailsId").and_then(Value::as_str).map(str::to_string),
            };
            if let Some(name) = meta.name.clone() {
                items.entry(name.clone()).or_insert(PoeNinjaItemMeta {
                    name: Some(name),
                    category: meta.category.clone(),
                    details_id: meta.details_id.clone(),
                });
            }
            items.entry(id).or_insert(meta);
        }
    }
    items
}

/// Legacy poe.ninja overview endpoints (`currencyoverview`/`itemoverview`) are still
/// accepted through `endpoint`/`apiPath`, `source: "poe.ninja:currencyoverview"` or
/// `legacy: true`. Returns the canonical legacy endpoint name and optional explicit path.
fn poe_ninja_legacy_endpoint(args: &Value, live_args: Option<&Value>) -> Option<(String, Option<String>)> {
    let mut explicit = live_string(
        args,
        live_args,
        &["endpoint", "apiPath", "endpointPath", "poeNinjaEndpoint", "overview"],
    );
    if explicit.is_none() {
        for key in ["source", "priceSource", "provider"] {
            let text = args
                .get(key)
                .and_then(Value::as_str)
                .or_else(|| live_args.and_then(|live| live.get(key)).and_then(Value::as_str));
            if let Some(text) = text {
                let lower = text.trim().to_ascii_lowercase();
                if let Some(suffix) = lower.strip_prefix("poe.ninja:").or_else(|| lower.strip_prefix("poe.ninja/")) {
                    if !suffix.is_empty() {
                        explicit = Some(suffix.to_string());
                        break;
                    }
                }
            }
        }
    }
    if explicit.is_none() && live_bool(args, live_args, &["legacy", "legacyOverview"]).unwrap_or(false) {
        return Some(("currencyoverview".to_string(), None));
    }
    let raw = explicit?;
    let trimmed = raw.trim();
    if trimmed.starts_with('/') {
        let lower = trimmed.to_ascii_lowercase();
        let name = if lower.contains("itemoverview") || lower.contains("item_overview") {
            "itemoverview"
        } else if lower.contains("currencyoverview") || lower.contains("currency_overview") {
            "currencyoverview"
        } else {
            "currencyoverview"
        };
        return Some((name.to_string(), Some(trimmed.to_string())));
    }
    let lower = trimmed.to_ascii_lowercase().replace([' ', '_', '-'], "");
    match lower.as_str() {
        "currencyoverview" | "currency" | "legacycurrency" => Some(("currencyoverview".to_string(), None)),
        "itemoverview" | "items" | "legacyitems" => Some(("itemoverview".to_string(), None)),
        _ => None,
    }
}

/// League-aware poe.ninja economy adapter for the documented exchange overview response shape
/// (`GET /{poe1|poe2}/api/economy/exchange/current/overview?league=...&type=...`). It returns rows in the same
/// shape as pasted/cached prices so calculation code stays independent from the provider format.
fn fetch_poe_ninja_prices(
    args: &Value,
    live_args: Option<&Value>,
    transport: &mut dyn HttpTransport,
    retrieved_at: u64,
    warnings: &mut Vec<String>,
) -> Result<(Value, Value, String, Option<Value>), MarketError> {
    let game = live_string(args, live_args, &["game", "realm"])
        .unwrap_or_else(|| "poe2".to_string())
        .to_ascii_lowercase();
    if !matches!(game.as_str(), "poe1" | "poe2") {
        return Err(MarketError::invalid(format!("unsupported poe.ninja game '{game}' (expected poe1 or poe2)")).with_provider("poe.ninja"));
    }
    let requested_league = live_string(args, live_args, &["league"]).ok_or_else(|| {
        MarketError::invalid("poe.ninja price source needs 'league' (for example Standard or a current challenge league)")
            .with_provider("poe.ninja")
    })?;
    let legacy = poe_ninja_legacy_endpoint(args, live_args);
    let category_default = if legacy.as_ref().map(|(name, _)| name == "itemoverview").unwrap_or(false) {
        "UniqueWeapons"
    } else {
        "Currency"
    };
    let category_raw = live_string(args, live_args, &["type", "category", "overviewType"])
        .unwrap_or_else(|| category_default.to_string());
    let category = normalize_poe_ninja_type(&category_raw)?;
    let base_raw = live_string(args, live_args, &["apiBase", "poeNinjaBase", "baseUrl", "base_url"])
        .unwrap_or_else(|| POE_NINJA_SITE.to_string());
    let trimmed_base = base_raw.trim_end_matches('/');
    let game_base = if trimmed_base.ends_with("/poe1") || trimmed_base.ends_with("/poe2") {
        trimmed_base.to_string()
    } else {
        format!("{trimmed_base}/{game}")
    };
    let verify_league = live_bool(args, live_args, &["verifyLeague", "checkLeague"]).unwrap_or(true);
    let mut league = requested_league;
    let mut verified = false;
    if verify_league {
        let leagues_url = format!("{game_base}/api/economy/leagues");
        let response = transport
            .request("GET", &leagues_url, None)
            .map_err(|error| error.with_url(&leagues_url).with_provider("poe.ninja").with_league(Some(&league)))?;
        let rate = parse_rate_limits(&response.headers);
        let parsed: Option<Value> = serde_json::from_str(&response.body).ok();
        if !(200..300).contains(&response.status) {
            return Err(http_market_error(
                "poe.ninja league list",
                &response,
                parsed.as_ref(),
                &rate,
                transport,
                &leagues_url,
                "poe.ninja",
            )
            .with_league(Some(&league)));
        }
        let value = parsed.ok_or_else(|| {
            MarketError::new(
                "invalid_response",
                format!("poe.ninja league list sent unreadable JSON (HTTP {})", response.status),
            )
            .with_status(response.status)
            .with_url(&leagues_url)
            .with_provider("poe.ninja")
            .with_league(Some(&league))
            .with_auth(transport.auth_summary())
        })?;
        if let Some(error) = preflight_rate_error(
            &rate,
            "poe.ninja rate limit reached after checking leagues; fetch prices later",
            transport,
            &leagues_url,
            "poe.ninja",
            Some(response.status),
        ) {
            return Err(error.with_league(Some(&league)));
        }
        let entries = value.as_array().cloned().unwrap_or_default();
        let mut available = Vec::new();
        let mut resolved = None;
        for entry in &entries {
            let id = entry.get("id").and_then(Value::as_str).unwrap_or("");
            let name = entry.get("name").and_then(Value::as_str).unwrap_or(id);
            if !id.is_empty() || !name.is_empty() {
                available.push(json!({ "id": id, "name": name }));
            }
            if id.eq_ignore_ascii_case(&league) || name.eq_ignore_ascii_case(&league) {
                resolved = Some(if !id.is_empty() { id.to_string() } else { name.to_string() });
            }
        }
        let Some(resolved_league) = resolved else {
            let mut error = MarketError::new(
                "unknown_league",
                format!("poe.ninja doesn't list league '{league}' for {game}"),
            )
            .with_status(404)
            .with_url(&leagues_url)
            .with_provider("poe.ninja")
            .with_league(Some(&league))
            .with_auth(transport.auth_summary())
            .with_detail("availableLeagues", Value::Array(available));
            error.retryable = false;
            return Err(error);
        };
        league = resolved_league;
        verified = true;
    }
    let (url, schema, evidence, price_type) = match &legacy {
        Some((name, Some(path))) => (
            format!(
                "{game_base}{}?league={}&type={}",
                if path.starts_with('/') { path.clone() } else { format!("/{path}") },
                encode_path(&league),
                encode_path(&category)
            ),
            format!("poe.ninja.{name}.v1"),
            format!("poe.ninja.{name}"),
            name.clone(),
        ),
        Some((name, None)) => (
            format!(
                "{game_base}/api/economy/current/{name}?league={}&type={}",
                encode_path(&league),
                encode_path(&category)
            ),
            format!("poe.ninja.{name}.v1"),
            format!("poe.ninja.{name}"),
            name.clone(),
        ),
        None => (
            format!(
                "{game_base}/api/economy/exchange/current/overview?league={}&type={}",
                encode_path(&league),
                encode_path(&category)
            ),
            "poe.ninja.exchange.v1".to_string(),
            "poe.ninja.exchange".to_string(),
            "exchange".to_string(),
        ),
    };
    let response = transport
        .request("GET", &url, None)
        .map_err(|error| error.with_url(&url).with_provider("poe.ninja").with_league(Some(&league)))?;
    let rate = parse_rate_limits(&response.headers);
    let parsed: Option<Value> = serde_json::from_str(&response.body).ok();
    if !(200..300).contains(&response.status) {
        return Err(http_market_error(
            "poe.ninja price source",
            &response,
            parsed.as_ref(),
            &rate,
            transport,
            &url,
            "poe.ninja",
        )
        .with_league(Some(&league)));
    }
    let value = parsed.ok_or_else(|| {
        MarketError::new(
            "invalid_response",
            format!("poe.ninja price source sent unreadable JSON (HTTP {})", response.status),
        )
        .with_status(response.status)
        .with_url(&url)
        .with_provider("poe.ninja")
        .with_league(Some(&league))
        .with_auth(transport.auth_summary())
    })?;
    if value.get("error").is_some() {
        return Err(payload_market_error(
            "poe.ninja price source",
            &response,
            &value,
            &rate,
            transport,
            &url,
            "poe.ninja",
        )
        .with_league(Some(&league)));
    }
    if rate_limit_exhausted(&rate) {
        warnings.push("poe.ninja price source reported its rate limit is exhausted".to_string());
    }
    let payload_observed = value
        .get("observedAt")
        .or_else(|| value.get("timestamp"))
        .or_else(|| value.get("updatedAt"))
        .or_else(|| value.get("lastUpdated"))
        .or_else(|| value.pointer("/core/observedAt"))
        .or_else(|| value.pointer("/core/updatedAt"))
        .or_else(|| value.pointer("/core/timestamp"));
    let (payload_at, payload_text) = payload_observed.map(parse_time_value).unwrap_or((None, None));
    if payload_observed.is_some() && payload_at.is_none() && payload_text.is_some() {
        warnings.push("poe.ninja timestamp wasn't numeric or ISO; used the HTTP Date header or retrieval time".to_string());
    }
    let date_header = response.headers.get("date").cloned();
    let http_date = date_header.as_deref().and_then(parse_http_date);
    let (observed_at, observed_at_source, observed_at_text) = if let Some(at) = payload_at {
        (Some(at), "payload".to_string(), payload_text)
    } else if let Some(at) = http_date {
        (Some(at), "httpDate".to_string(), date_header.clone())
    } else {
        (Some(retrieved_at), "retrievedAt".to_string(), None)
    };
    let primary = value
        .pointer("/core/primary")
        .and_then(Value::as_str)
        .map(str::to_string)
        .unwrap_or_else(|| if value.get("core").is_some() { "exalted".to_string() } else { "chaos".to_string() });
    let item_meta = collect_poe_ninja_items(&value);
    let lines = value.get("lines").and_then(Value::as_array).cloned().unwrap_or_default();
    if lines.is_empty() {
        warnings.push(format!(
            "poe.ninja returned no price lines for league {league} and type {category}"
        ));
    }
    let mut rates: Vec<Value> = Vec::new();
    if let Some(core_rates) = value.pointer("/core/rates").and_then(Value::as_object) {
        for (code, rate_value) in core_rates {
            let Some(rate) = number_from_value(rate_value).filter(|rate| rate.is_finite() && *rate > 0.0) else {
                continue;
            };
            if code.eq_ignore_ascii_case(&primary) {
                continue;
            }
            rates.push(json!({
                "from": primary,
                "to": code,
                "rate": number_value(rate),
                "observedAt": observed_at,
                "observedAtText": observed_at_text,
                "observedAtSource": observed_at_source,
                "source": "poe.ninja",
                "depth": Value::Null,
            }));
        }
    }
    let mut rows = Vec::new();
    let mut unpriced_count = 0usize;
    for (index, line) in lines.iter().enumerate() {
        let Some(object) = line.as_object() else {
            warnings.push(format!("ignored poe.ninja line {} that wasn't an object", index + 1));
            continue;
        };
        let id = object
            .get("id")
            .or_else(|| object.get("detailsId"))
            .or_else(|| object.get("currencyTypeName"))
            .or_else(|| object.get("name"))
            .and_then(Value::as_str)
            .map(str::to_string);
        let Some(id) = id else {
            warnings.push(format!("ignored poe.ninja line {} without an id", index + 1));
            continue;
        };
        let meta_info = item_meta.get(&id);
        let name = object
            .get("name")
            .or_else(|| object.get("currencyTypeName"))
            .and_then(Value::as_str)
            .map(str::to_string)
            .or_else(|| meta_info.and_then(|meta| meta.name.clone()))
            .unwrap_or_else(|| id.clone());
        let details_id = object
            .get("detailsId")
            .and_then(Value::as_str)
            .map(str::to_string)
            .or_else(|| meta_info.and_then(|meta| meta.details_id.clone()));
        let line_category = object
            .get("category")
            .and_then(Value::as_str)
            .map(str::to_string)
            .or_else(|| meta_info.and_then(|meta| meta.category.clone()))
            .unwrap_or_else(|| category.clone());
        let (row_currency, primary_value) = if let Some(value) = object.get("primaryValue").and_then(number_from_value) {
            (primary.clone(), Some(value))
        } else if let Some(value) = object
            .get("chaosEquivalent")
            .or_else(|| object.get("chaosValue"))
            .and_then(number_from_value)
        {
            ("chaos".to_string(), Some(value))
        } else if let Some(value) = object.get("divineValue").and_then(number_from_value) {
            ("divine".to_string(), Some(value))
        } else if let Some(value) = object.get("exaltedValue").and_then(number_from_value) {
            ("exalted".to_string(), Some(value))
        } else {
            (primary.clone(), None)
        };
        let (line_at, line_text) = object
            .get("observedAt")
            .or_else(|| object.get("timestamp"))
            .or_else(|| object.get("updatedAt"))
            .map(parse_time_value)
            .unwrap_or((None, None));
        let mut row = json!({
            "name": name,
            "id": id,
            "detailsId": details_id,
            "category": line_category,
            "currency": row_currency,
            "currencyName": row_currency,
            "league": league,
            "source": "poe.ninja",
            "evidence": evidence,
            "priceType": price_type,
            "provider": "poe.ninja",
            "game": game,
        });
        for key in [
            "volumePrimaryValue", "maxVolumeCurrency", "maxVolumeRate", "sparkline",
            "count", "baseType", "variant", "links", "icon", "pay", "receive",
            "lowConfidence", "chaosValue", "exaltedValue", "divineValue",
        ] {
            if let Some(field) = object.get(key) {
                row[key] = field.clone();
            }
        }
        if let Some(at) = line_at {
            row["observedAt"] = json!(at);
            row["observedAtSource"] = json!("payload");
            if let Some(text) = &line_text {
                row["observedAtText"] = json!(text);
            }
        }
        match primary_value {
            Some(amount) if amount.is_finite() && amount > 0.0 => {
                row["amount"] = json!(number_value(amount));
                row["primaryValue"] = json!(number_value(amount));
                row["priceKnown"] = json!(true);
                if !id.eq_ignore_ascii_case(&row_currency) {
                    rates.push(json!({
                        "from": id,
                        "to": row_currency,
                        "rate": number_value(amount),
                        "observedAt": line_at.or(observed_at),
                        "observedAtText": line_text.or_else(|| observed_at_text.clone()),
                        "observedAtSource": if line_at.is_some() { "payload" } else { observed_at_source.as_str() },
                        "source": "poe.ninja",
                        "depth": Value::Null,
                    }));
                }
            }
            _ => {
                unpriced_count += 1;
                row["unpriced"] = json!(true);
                row["priceKnown"] = json!(false);
                row["unavailableReason"] = json!(if primary_value.is_some() {
                    "non-positive or invalid primaryValue"
                } else {
                    "missing primaryValue"
                });
            }
        }
        rows.push(row);
    }
    if unpriced_count > 0 {
        warnings.push(format!(
            "{unpriced_count} poe.ninja price(s) were unavailable and were kept unpriced"
        ));
    }
    let meta = json!({
        "source": "poe.ninja",
        "provider": "poe.ninja",
        "schema": schema,
        "game": game,
        "league": league,
        "category": category,
        "observedAt": observed_at,
        "observedAtText": observed_at_text,
        "observedAtSource": observed_at_source,
        "timestamp": observed_at,
        "currency": primary,
        "currencyRates": rates,
        "leagueVerified": verified,
        "httpStatus": response.status,
        "endpoint": redact_url(&url),
    });
    Ok((Value::Array(rows), meta, "poe.ninja".to_string(), rate))
}

fn market_prices_with(args: &Value, transport: &mut dyn HttpTransport) -> Result<Value, MarketError> {
    let retrieved_at = now_secs();
    let mut warnings = Vec::new();
    let item_filter = string_list(args.get("items"));
    let currency_filter = string_list(args.get("currency"));
    let mut live_rate_limit: Option<Value> = None;
    let mut live_status: Option<u16> = None;
    let mut input = extract_market_input(args, &mut warnings);
    if input.is_none() {
        let live_args = args.get("live").filter(|value| value.is_object());
        let live_truthy = args
            .get("live")
            .map(|value| value.as_bool().unwrap_or(value.is_object()))
            .unwrap_or(false);
        let provider = requested_price_provider(args, live_args);
        if provider == Some("poe.ninja") {
            let (data, meta, source, rate) = fetch_poe_ninja_prices(args, live_args, transport, retrieved_at, &mut warnings)?;
            live_rate_limit = rate;
            live_status = meta.get("httpStatus").and_then(Value::as_u64).map(|status| status as u16);
            input = Some((data, meta, source, false));
        } else if live_truthy {
            let url = args
                .get("sourceUrl")
                .or_else(|| args.get("url"))
                .or_else(|| args.get("baseUrl"))
                .or_else(|| live_args.and_then(|value| value.get("url")))
                .and_then(Value::as_str);
            let Some(url) = url else {
                return Err(MarketError::invalid(
                    "live market fetch needs 'sourceUrl' (or 'baseUrl'; or use source='poe.ninja' with league for the built-in adapter); supply pasted/cached data instead",
                ));
            };
            let url = if let Some(league) = args.get("league").and_then(Value::as_str) {
                url.replace("{league}", &encode_path(league))
            } else {
                url.to_string()
            };
            let response = transport
                .request("GET", &url, None)
                .map_err(|error| error.with_url(&url).with_league(args.get("league").and_then(Value::as_str)))?;
            live_status = Some(response.status);
            live_rate_limit = parse_rate_limits(&response.headers);
            let parsed: Option<Value> = serde_json::from_str(&response.body).ok();
            if !(200..300).contains(&response.status) {
                return Err(http_market_error(
                    "live",
                    &response,
                    parsed.as_ref(),
                    &live_rate_limit,
                    transport,
                    &url,
                    "live",
                ));
            }
            let value = parsed.ok_or_else(|| {
                MarketError::new(
                    "invalid_response",
                    format!("live market source sent unreadable JSON from {} (HTTP {})", redact_url(&url), response.status),
                )
                .with_status(response.status)
                .with_url(&url)
                .with_provider("live")
                .with_auth(transport.auth_summary())
            })?;
            if value.get("error").is_some() {
                return Err(payload_market_error("live market source", &response, &value, &live_rate_limit, transport, &url, "live"));
            }
            if rate_limit_exhausted(&live_rate_limit) {
                warnings.push("live market source reported its rate limit is exhausted".to_string());
            }
            let (data, mut meta, source) = unwrap_market_container(value, "live", args);
            let has_observation = meta
                .get("observedAt")
                .or_else(|| meta.get("timestamp"))
                .or_else(|| meta.get("updatedAt"))
                .is_some();
            let date_header = response.headers.get("date").cloned();
            let http_date = date_header.as_deref().and_then(parse_http_date);
            if let Some(object) = meta.as_object_mut() {
                if !object.contains_key("source") {
                    object.insert("source".to_string(), json!(source));
                }
                if !object.contains_key("provider") {
                    object.insert("provider".to_string(), json!("live"));
                }
                if !has_observation {
                    if let Some(date) = http_date {
                        object.insert("observedAt".to_string(), json!(date));
                        object.insert("observedAtText".to_string(), json!(date_header));
                        object.insert("observedAtSource".to_string(), json!("httpDate"));
                    } else {
                        object.insert("observedAt".to_string(), json!(retrieved_at));
                        object.insert("observedAtSource".to_string(), json!("retrievedAt"));
                    }
                } else if !object.contains_key("observedAtSource") {
                    object.insert("observedAtSource".to_string(), json!("payload"));
                }
            }
            input = Some((data, meta, source, false));
        }
    }
    let (data, meta, source, cache_input) = match input {
        Some(resolved) => resolved,
        None => {
            let has_rates = args.get("rates").is_some() || args.get("currencyRates").is_some() || args.get("conversions").is_some();
            if has_rates {
                (json!([]), args.clone(), "pasted".to_string(), false)
            } else {
                return Err(MarketError::invalid(
                    "get_market_prices needs pasted/cached market data (pasted, data, prices or cache), or live=true with sourceUrl",
                ));
            }
        }
    };
    let (records, shared_meta) = if data.is_object() && !data.as_object().map(|map| map.contains_key("name")).unwrap_or(false) {
        let mut combined_meta = meta.clone();
        if let (Some(target), Some(source_obj)) = (combined_meta.as_object_mut(), data.as_object()) {
            for (key, value) in source_obj {
                if matches!(
                    key.as_str(),
                    "timestamp" | "observedAt" | "updatedAt" | "observedAtText" | "observedAtSource" | "source" | "provider"
                        | "league" | "game" | "category" | "schema" | "depth" | "currency" | "evidence" | "rates"
                        | "conversions" | "currencyRates" | "leagueVerified" | "httpStatus" | "endpoint"
                ) {
                    target.insert(key.clone(), value.clone());
                }
            }
        }
        (data.clone(), combined_meta)
    } else if let Some(object) = data.as_object() {
        if object.contains_key("name") {
            (Value::Array(vec![data.clone()]), meta.clone())
        } else {
            let mut rows = Vec::new();
            for (name, entry) in object {
                if matches!(
                    name.as_str(),
                    "rates" | "conversions" | "currencyRates" | "base" | "source" | "provider" | "timestamp" | "observedAt"
                        | "updatedAt" | "observedAtText" | "observedAtSource" | "league" | "game" | "category" | "schema"
                        | "depth" | "currency" | "evidence" | "leagueVerified" | "httpStatus" | "endpoint"
                ) {
                    continue;
                }
                let mut row = entry.clone();
                if let Some(row_object) = row.as_object_mut() {
                    row_object.entry("name".to_string()).or_insert_with(|| json!(name));
                } else {
                    row = json!({ "name": name, "amount": row });
                }
                rows.push(row);
            }
            (Value::Array(rows), meta.clone())
        }
    } else {
        (data.clone(), meta.clone())
    };
    let rates = collect_rates(args, &shared_meta, &mut warnings);
    let mut prices = Vec::new();
    let mut unpriced = Vec::new();
    let mut missing_depth = false;
    let mut missing_league_warned = false;
    match &records {
        Value::Array(entries) => {
            for entry in entries {
                let (name, value) = if let Some(object) = entry.as_object() {
                    let name = object
                        .get("name")
                        .or_else(|| object.get("item"))
                        .or_else(|| object.get("key"))
                        .or_else(|| object.get("label"))
                        .and_then(Value::as_str)
                        .map(str::to_string);
                    match name {
                        Some(name) => (name, entry.clone()),
                        None => {
                            warnings.push("ignored a market price row without a name".to_string());
                            continue;
                        }
                    }
                } else if let Some(name) = entry.as_str() {
                    (name.to_string(), json!({ "unpriced": true }))
                } else {
                    continue;
                };
                if let Some(row) = parse_price_row(&name, &value, &shared_meta, args, &source, retrieved_at, &mut warnings) {
                    if row.get("depth").map(Value::is_null).unwrap_or(true) {
                        missing_depth = true;
                    }
                    if args.get("league").is_some() && row.get("league").map(Value::is_null).unwrap_or(true) {
                        missing_league_warned = true;
                    }
                    prices.push(row);
                }
            }
        }
        Value::Object(object) => {
            for (name, entry) in object {
                if matches!(
                    name.as_str(),
                    "rates" | "conversions" | "currencyRates" | "base" | "source" | "provider" | "timestamp" | "observedAt"
                        | "updatedAt" | "observedAtText" | "observedAtSource" | "league" | "game" | "category" | "schema"
                        | "depth" | "currency" | "evidence" | "leagueVerified" | "httpStatus" | "endpoint"
                ) {
                    continue;
                }
                let mut row_value = entry.clone();
                if let Some(row_object) = row_value.as_object_mut() {
                    row_object.entry("name".to_string()).or_insert_with(|| json!(name));
                } else {
                    row_value = json!({ "name": name, "amount": row_value });
                }
                if let Some(row) = parse_price_row(name, &row_value, &shared_meta, args, &source, retrieved_at, &mut warnings) {
                    if row.get("depth").map(Value::is_null).unwrap_or(true) {
                        missing_depth = true;
                    }
                    if args.get("league").is_some() && row.get("league").map(Value::is_null).unwrap_or(true) {
                        missing_league_warned = true;
                    }
                    prices.push(row);
                }
            }
        }
        _ => {
            if !records.is_null() {
                warnings.push("market price input wasn't a list or map of prices".to_string());
            }
        }
    }
    let mut missing_items = Vec::new();
    if !item_filter.is_empty() {
        let mut found = vec![false; item_filter.len()];
        prices.retain(|row| {
            let name = row.get("name").and_then(Value::as_str).unwrap_or("");
            let id = row.get("id").and_then(Value::as_str).unwrap_or("");
            let details = row.get("detailsId").and_then(Value::as_str).unwrap_or("");
            let mut matched = false;
            for (index, wanted) in item_filter.iter().enumerate() {
                if name.eq_ignore_ascii_case(wanted) || id.eq_ignore_ascii_case(wanted) || details.eq_ignore_ascii_case(wanted) {
                    found[index] = true;
                    matched = true;
                }
            }
            matched
        });
        for (index, wanted) in item_filter.iter().enumerate() {
            if !found[index] {
                warnings.push(format!("no price supplied for requested item '{wanted}'"));
                missing_items.push(json!(wanted));
            }
        }
    }
    if !currency_filter.is_empty() {
        prices.retain(|row| {
            row.get("currency")
                .and_then(Value::as_str)
                .map(|currency| currency_filter.iter().any(|wanted| wanted.eq_ignore_ascii_case(currency)))
                .unwrap_or(false)
        });
    }
    unpriced.clear();
    for row in &prices {
        if row.get("unpriced").and_then(Value::as_bool) == Some(true) {
            if let Some(name) = row.get("name").and_then(Value::as_str) {
                unpriced.push(json!(name));
            }
        }
    }
    if missing_depth {
        warnings.push("depth was not supplied for some prices".to_string());
    }
    if missing_league_warned {
        warnings.push("some prices had no league; kept because they were supplied for this request".to_string());
    }
    let max_age = args.get("maxAge").or_else(|| args.get("maxAgeSeconds")).and_then(u64_from_value);
    let convert_to = args
        .get("convertTo")
        .or_else(|| args.get("targetCurrency"))
        .or_else(|| args.get("to"))
        .and_then(Value::as_str)
        .map(str::to_string);
    if let Some(target) = &convert_to {
        let mut warned_pairs: Vec<(String, String)> = Vec::new();
        for row in prices.iter_mut() {
            let known = row.get("priceKnown").and_then(Value::as_bool).unwrap_or(false);
            if !known {
                continue;
            }
            let currency = row.get("currency").and_then(Value::as_str).unwrap_or("").to_string();
            if currency.eq_ignore_ascii_case(target) {
                if let Some(amount) = row.get("amount").and_then(number_from_value) {
                    row["converted"] = json!({
                        "currency": target,
                        "amount": number_value(amount),
                        "rate": 1,
                        "inverted": false,
                        "sameCurrency": true,
                        "provenance": { "source": "sameCurrency", "rate": 1 },
                    });
                }
                continue;
            }
            let Some((rate, inverted)) = find_rate(&rates, &currency, target) else {
                row["conversionUnavailable"] = json!(true);
                let pair = (currency.to_ascii_lowercase(), target.to_ascii_lowercase());
                if !warned_pairs.contains(&pair) {
                    warnings.push(format!(
                        "no observed rate from {} to {}; price left in {}",
                        currency, target, currency
                    ));
                    warned_pairs.push(pair);
                }
                continue;
            };
            let effective_rate = if inverted { 1.0 / rate.rate } else { rate.rate };
            let rate_age = rate.observed_at.and_then(|time| retrieved_at.checked_sub(time));
            let rate_stale = max_age.map(|limit| match rate_age {
                Some(age) => Value::Bool(age > limit),
                None => Value::Null,
            });
            if let Some(amount) = row.get("amount").and_then(number_from_value) {
                row["converted"] = json!({
                    "currency": target,
                    "amount": number_value(amount * effective_rate),
                    "rate": number_value(effective_rate),
                    "inverted": inverted,
                    "from": currency,
                    "to": target,
                    "observedRate": {
                        "from": rate.from,
                        "to": rate.to,
                        "rate": number_value(rate.rate),
                        "observedAt": rate.observed_at,
                        "observedAtText": rate.observed_text,
                        "observedAtSource": rate.observed_at_source,
                        "ageSeconds": rate_age,
                        "stale": rate_stale,
                        "source": rate.source,
                        "depth": rate.depth,
                    },
                    "provenance": {
                        "source": rate.source,
                        "observedAt": rate.observed_at,
                        "observedAtText": rate.observed_text,
                        "observedAtSource": rate.observed_at_source,
                        "depth": rate.depth,
                        "inverted": inverted,
                        "from": rate.from,
                        "to": rate.to,
                        "rate": number_value(rate.rate),
                        "effectiveRate": number_value(effective_rate),
                    },
                });
            }
        }
    }
    let currency_rates: Vec<Value> = rates
        .iter()
        .filter(|rate| {
            currency_filter.is_empty()
                || currency_filter.iter().any(|wanted| wanted.eq_ignore_ascii_case(&rate.from) || wanted.eq_ignore_ascii_case(&rate.to))
                || convert_to
                    .as_deref()
                    .map(|target| target.eq_ignore_ascii_case(&rate.from) || target.eq_ignore_ascii_case(&rate.to))
                    .unwrap_or(false)
        })
        .map(|rate| {
            let age = rate.observed_at.and_then(|time| retrieved_at.checked_sub(time));
            let stale = max_age.map(|limit| match age {
                Some(age) => Value::Bool(age > limit),
                None => Value::Null,
            });
            json!({
                "from": rate.from,
                "to": rate.to,
                "rate": number_value(rate.rate),
                "observedAt": rate.observed_at,
                "observedAtText": rate.observed_text,
                "observedAtSource": rate.observed_at_source,
                "ageSeconds": age,
                "maxAgeSeconds": max_age,
                "stale": stale,
                "freshness": freshness_status(stale.as_ref(), rate.observed_at, max_age),
                "source": rate.source,
                "depth": rate.depth,
            })
        })
        .collect();
    let mut limits = vec!["Prices are the supplied listed/asking prices unless the input marks evidence as a completed sale.".to_string()];
    if source.starts_with("poe.ninja") {
        limits.push("poe.ninja exchange prices are provider estimates in the provider's primary currency; unavailable rows stay unpriced.".to_string());
        if shared_meta.get("leagueVerified").and_then(Value::as_bool) != Some(true) {
            limits.push("The requested league was sent to poe.ninja without checking its active league list (verifyLeague: false).".to_string());
        }
    }
    if !unpriced.is_empty() {
        limits.push("Unpriced rows remain unknown and were not estimated.".to_string());
    }
    if convert_to.as_ref().map(|target| {
        prices.iter().any(|row| {
            row.get("priceKnown").and_then(Value::as_bool) == Some(true)
                && row.get("currency").and_then(Value::as_str).map(|c| !c.eq_ignore_ascii_case(target)).unwrap_or(true)
                && row.get("converted").map(Value::is_null).unwrap_or(true)
        })
    }).unwrap_or(false) {
        limits.push("Some prices had no explicit observed conversion rate and were left in their original currency.".to_string());
    }
    let meta_observed = shared_meta
        .get("observedAt")
        .or_else(|| shared_meta.get("timestamp"))
        .or_else(|| shared_meta.get("updatedAt"));
    let (meta_observed_at, meta_observed_text) = meta_observed.map(parse_time_value).unwrap_or((None, None));
    let meta_observed_source = shared_meta
        .get("observedAtSource")
        .and_then(Value::as_str)
        .map(str::to_string)
        .unwrap_or_else(|| if meta_observed_at.is_some() { "payload".to_string() } else { "unknown".to_string() });
    let meta_age = meta_observed_at.and_then(|time| retrieved_at.checked_sub(time));
    let meta_stale = max_age.map(|limit| match meta_age {
        Some(age) => Value::Bool(age > limit),
        None => Value::Null,
    });
    let meta_freshness = freshness_status(meta_stale.as_ref(), meta_observed_at, max_age);
    let league_out = shared_meta
        .get("league")
        .filter(|value| !value.is_null())
        .cloned()
        .or_else(|| args.get("league").cloned())
        .unwrap_or(Value::Null);
    let provider_out = shared_meta
        .get("provider")
        .filter(|value| !value.is_null())
        .cloned()
        .or_else(|| if source == "live" { Some(json!("live")) } else { None })
        .unwrap_or(Value::Null);
    let mut out = json!({
        "ok": true,
        "league": league_out,
        "source": source,
        "provider": provider_out,
        "game": shared_meta.get("game").cloned().unwrap_or(Value::Null),
        "category": shared_meta.get("category").cloned().unwrap_or(Value::Null),
        "schema": shared_meta.get("schema").cloned().unwrap_or(Value::Null),
        "leagueVerified": shared_meta.get("leagueVerified").cloned().unwrap_or(Value::Null),
        "endpoint": shared_meta.get("endpoint").cloned().unwrap_or(Value::Null),
        "depth": args.get("depth"),
        "convertTo": convert_to,
        "retrievedAt": retrieved_at,
        "observedAt": meta_observed_at,
        "observedAtText": meta_observed_text,
        "observedAtSource": meta_observed_source,
        "ageSeconds": meta_age,
        "maxAgeSeconds": max_age,
        "stale": meta_stale,
        "freshness": meta_freshness,
        "prices": prices,
        "unpriced": unpriced,
        "currencyRates": currency_rates,
        "filters": { "items": item_filter, "currency": currency_filter },
        "missing": missing_items,
        "warnings": warnings,
        "limits": limits,
        "cacheUsed": cache_input,
    });
    if let Some(status) = live_status.or_else(|| shared_meta.get("httpStatus").and_then(Value::as_u64).map(|value| value as u16)) {
        out["status"] = json!(status);
        out["httpStatus"] = json!(status);
    }
    if let Some(rate) = live_rate_limit {
        out["rateLimited"] = json!(rate_limit_exhausted(&Some(rate.clone())));
        if let Some(wait) = rate.get("retryAfter").and_then(Value::as_u64) {
            out["retryAfter"] = json!(wait);
        }
        if let Some(at) = rate.get("retryAt").cloned() {
            out["retryAt"] = at;
        }
        out["rateLimit"] = rate;
    }
    if source == "pasted" && meta.get("observedAt").is_none() && meta.get("timestamp").is_none() {
        out["notice"] = json!("source data supplied without an observation timestamp for the whole set");
    }
    attach_auth_summary(&mut out, transport);
    Ok(out)
}

pub fn get_market_prices(shared: &dyn MarketHost, args: &Value) -> Result<Value, String> {
    get_market_prices_inner(shared, args).map_err(MarketError::into_public_string)
}

fn get_market_prices_inner(shared: &dyn MarketHost, args: &Value) -> Result<Value, MarketError> {
    let has_injected_data = args.get("pasted").is_some()
        || args.get("data").is_some()
        || args.get("prices").is_some()
        || args.get("records").is_some();
    let cache_is_data = args
        .get("cache")
        .and_then(Value::as_object)
        .map(|cache| !cache.contains_key("responses") && !cache.contains_key("search") && !cache.contains_key("fetch"))
        .unwrap_or(false);
    let mut transport: Box<dyn HttpTransport> = if has_injected_data || cache_is_data {
        Box::new(ScriptedHttp::new(Vec::new()))
    } else {
        transport_for_args(Some(shared), args)?
    };
    market_prices_with(args, transport.as_mut())
}

// ---- owned resources ----

fn parse_raw_item_name(raw: &str) -> (String, Option<String>) {
    let lines: Vec<&str> = raw.lines().map(str::trim).filter(|line| !line.is_empty()).collect();
    let rarity = lines.first().and_then(|line| line.strip_prefix("Rarity:")).map(|text| text.trim().to_ascii_uppercase());
    let mut name = lines.first().copied().unwrap_or("item").to_string();
    if rarity.as_deref().map(|r| matches!(r, "RARE" | "UNIQUE" | "RELIC")).unwrap_or(false) && lines.len() >= 3 {
        name = format!("{}, {}", lines[1], lines[2]);
    } else if lines.len() >= 2 && rarity.is_some() {
        name = lines[1].to_string();
    }
    let base = if lines.len() >= 3 && rarity.is_some() { Some(lines[2].to_string()) } else { None };
    (name, base)
}

fn push_fallback_currency(currency: &mut Vec<Value>, name: &str, amount: Option<f64>, known: Option<bool>, source: &str) {
    if name.trim().is_empty() {
        return;
    }
    let (known, amount) = if known == Some(false) || amount.is_none() {
        (false, None)
    } else {
        (true, amount)
    };
    let amount = amount.map(number_value).unwrap_or(Value::Null);
    currency.push(json!({ "name": name, "amount": amount, "known": known, "source": source }));
}

fn add_fallback_currency_value(currency: &mut Vec<Value>, value: &Value, source: &str) {
    if let Some(entries) = value.as_array() {
        for entry in entries {
            if entry.is_null() {
                continue;
            }
            let name = entry
                .get("name")
                .or_else(|| entry.get("code"))
                .or_else(|| entry.get("id"))
                .and_then(Value::as_str)
                .unwrap_or("");
            let amount = entry
                .get("amount")
                .or_else(|| entry.get("count"))
                .or_else(|| entry.get("quantity"))
                .or_else(|| entry.get("value"))
                .and_then(number_from_value);
            push_fallback_currency(currency, name, amount, entry.get("known").and_then(Value::as_bool), source);
        }
    } else if let Some(map) = value.as_object() {
        for (name, entry) in map {
            if entry.is_null() || entry.get("jsonNull").and_then(Value::as_bool) == Some(true) {
                push_fallback_currency(currency, name, None, Some(false), source);
                continue;
            }
            let (amount, known) = if let Some(object) = entry.as_object() {
                (
                    object
                        .get("amount")
                        .or_else(|| object.get("count"))
                        .or_else(|| object.get("quantity"))
                        .and_then(number_from_value),
                    object.get("known").and_then(Value::as_bool),
                )
            } else {
                (number_from_value(entry), None)
            };
            push_fallback_currency(currency, name, amount, known, source);
        }
    }
}

fn add_fallback_item(
    items: &mut Vec<Value>,
    spare_items: &mut Vec<Value>,
    currency: &mut Vec<Value>,
    entry: &Value,
    source: &str,
    location: &str,
) {
    let raw = entry
        .as_str()
        .map(str::to_string)
        .or_else(|| entry.get("raw").and_then(Value::as_str).map(str::to_string))
        .or_else(|| entry.get("text").and_then(Value::as_str).map(str::to_string));
    let is_currency = entry.get("kind").and_then(Value::as_str) == Some("currency")
        || entry.get("category").and_then(Value::as_str) == Some("currency")
        || entry.get("currency").and_then(Value::as_bool) == Some(true)
        || entry.get("frameType").and_then(Value::as_u64) == Some(5);
    let name = entry
        .get("name")
        .and_then(Value::as_str)
        .map(str::to_string)
        .or_else(|| raw.as_deref().map(|text| parse_raw_item_name(text).0))
        .or_else(|| entry.get("typeLine").and_then(Value::as_str).map(str::to_string))
        .unwrap_or_else(|| "item".to_string());
    if is_currency {
        let amount = entry
            .get("stackSize")
            .or_else(|| entry.get("count"))
            .or_else(|| entry.get("amount"))
            .and_then(number_from_value);
        push_fallback_currency(currency, &name, amount, entry.get("known").and_then(Value::as_bool), source);
        return;
    }
    let base = entry
        .get("base")
        .or_else(|| entry.get("baseType"))
        .and_then(Value::as_str)
        .map(str::to_string)
        .or_else(|| raw.as_deref().and_then(|text| parse_raw_item_name(text).1));
    let rarity = entry
        .get("rarity")
        .and_then(Value::as_str)
        .map(|text| text.to_ascii_uppercase())
        .or_else(|| raw.as_deref().and_then(rarity_from_raw));
    let row = json!({
        "name": name,
        "base": base,
        "rarity": rarity,
        "source": source,
        "location": location,
        "equipped": false,
        "spare": true,
        "parsed": raw.is_some(),
        "raw": raw,
    });
    items.push(row.clone());
    spare_items.push(row);
}

fn add_fallback_container_tab(
    items: &mut Vec<Value>,
    spare_items: &mut Vec<Value>,
    currency: &mut Vec<Value>,
    sources: &mut Vec<Value>,
    kind: &str,
    name: Option<&str>,
    tab: &Value,
) {
    let tab_name = name.unwrap_or(kind).to_string();
    let entries = tab.get("items").and_then(Value::as_array).or_else(|| tab.as_array());
    if let Some(entries) = entries {
        for entry in entries {
            add_fallback_item(items, spare_items, currency, entry, kind, &tab_name);
        }
    }
    let mut currency_count = 0usize;
    if let Some(tab_currency) = tab.get("currency") {
        let before = currency.len();
        add_fallback_currency_value(currency, tab_currency, kind);
        currency_count = currency.len() - before;
    }
    sources.push(json!({
        "kind": kind,
        "name": tab_name,
        "count": entries.map(|list| list.len()).unwrap_or(0) + currency_count,
        "provided": true,
        "connected": false,
        "note": "supplied snapshot; no connected API",
    }));
}

fn add_fallback_container(
    items: &mut Vec<Value>,
    spare_items: &mut Vec<Value>,
    currency: &mut Vec<Value>,
    sources: &mut Vec<Value>,
    container: &Value,
    kind: &str,
) {
    if let Some(tabs) = container.get("tabs").and_then(Value::as_array) {
        for tab in tabs {
            let name = tab.get("name").or_else(|| tab.get("title")).and_then(Value::as_str);
            add_fallback_container_tab(items, spare_items, currency, sources, kind, name, tab);
        }
    } else if let Some(tabs) = container.as_array() {
        if tabs.iter().any(|entry| entry.get("items").map(Value::is_array).unwrap_or(false)) {
            for tab in tabs {
                let name = tab.get("name").or_else(|| tab.get("title")).and_then(Value::as_str);
                add_fallback_container_tab(items, spare_items, currency, sources, kind, name, tab);
            }
        } else {
            add_fallback_container_tab(items, spare_items, currency, sources, kind, Some(kind), container);
        }
    } else if container.is_object() {
        add_fallback_container_tab(
            items,
            spare_items,
            currency,
            sources,
            kind,
            container.get("name").and_then(Value::as_str),
            container,
        );
    }
}

fn owned_from_supplied_args(args: &Value) -> Value {
    let mut items = Vec::new();
    let mut spare_items = Vec::new();
    let mut currency = Vec::new();
    let mut sources = Vec::new();
    let mut limits = vec!["Connected stash, inventory and currency APIs are unavailable; only supplied snapshots and explicit imports were inspected.".to_string()];
    let mut warnings = Vec::new();
    if let Some(list) = args.get("items").and_then(Value::as_array) {
        for entry in list {
            add_fallback_item(&mut items, &mut spare_items, &mut currency, entry, "import", "supplied items");
        }
        sources.push(json!({ "kind": "import", "name": "supplied items", "count": list.len(), "provided": true, "connected": false }));
    }
    for (kind, value) in [("stash", args.get("stash")), ("inventory", args.get("inventory"))] {
        if let Some(container) = value {
            add_fallback_container(&mut items, &mut spare_items, &mut currency, &mut sources, container, kind);
        }
    }
    if let Some(currency_value) = args.get("currency") {
        let before = currency.len();
        add_fallback_currency_value(&mut currency, currency_value, "currency");
        sources.push(json!({ "kind": "currency", "name": "supplied currency", "count": currency.len() - before, "provided": true, "connected": false }));
    }
    if let Some(shared_items) = args.get("sharedItems").and_then(Value::as_array) {
        for entry in shared_items {
            add_fallback_item(&mut items, &mut spare_items, &mut currency, entry, "shared", "Shared items");
        }
        sources.push(json!({ "kind": "shared", "name": "supplied shared items", "count": shared_items.len(), "provided": true, "connected": false }));
    }
    if args.get("sharedFile").is_none() && args.get("sharedItems").is_none() {
        limits.push("No shared items file or sharedItems list was supplied; shared items were not read.".to_string());
    }
    limits.push("Owned items were not valued; market prices and resale estimates are separate.".to_string());
    limits.push("Rust supplied-data fallback inspected items, stash/inventory snapshots (including tab currency) and currency; it did not read the open build or parse item bases.".to_string());
    let unknown_currency: Vec<Value> = currency
        .iter()
        .filter(|row| row.get("known").and_then(Value::as_bool) != Some(true))
        .cloned()
        .collect();
    if !unknown_currency.is_empty() {
        limits.push("Currency counts marked known = false have unknown amounts and were left unpriced/unsummed.".to_string());
    }
    if args.get("sharedFile").is_some() {
        warnings.push("shared items file could only be read by the Lua engine; supplied data was used instead".to_string());
    }
    json!({
        "ok": true,
        "items": items,
        "spareItems": spare_items,
        "currency": currency,
        "unknownCurrency": unknown_currency,
        "sources": sources,
        "limits": limits,
        "warnings": warnings,
    })
}

fn rarity_from_raw(raw: &str) -> Option<String> {
    raw.lines()
        .find_map(|line| line.trim().strip_prefix("Rarity:"))
        .map(|text| text.trim().to_ascii_uppercase())
}

fn settings_file(documents: Option<&std::path::Path>, pob_root: Option<&std::path::Path>) -> Option<PathBuf> {
    let installed = documents.map(|dir| dir.join("Path of Building (PoE2)").join("Settings.xml"));
    let checkout = pob_root.map(|root| root.join("src").join("Settings.xml"));
    match (&installed, &checkout) {
        (Some(file), _) if file.is_file() => installed,
        (_, Some(file)) if file.is_file() => checkout,
        _ => installed.or(checkout),
    }
}

pub fn get_owned_resources(shared: &dyn MarketHost, args: &Value) -> Result<Value, String> {
    let mut request = match args.as_object() {
        Some(object) => object.clone(),
        None => Map::new(),
    };
    request.insert("cmd".to_string(), json!("resources.owned"));
    if !request.contains_key("sharedFile") {
        let documents = shared.documents_dir();
        if let Some(file) = settings_file(documents.as_deref(), shared.pob_root().as_deref()) {
            request.insert("sharedFile".to_string(), json!(file.to_string_lossy()));
        }
    }
    match shared.build_request(&Value::Object(request)) {
        Ok(mut answer) => {
            if let Some(object) = answer.as_object_mut() {
                object.insert("ok".to_string(), json!(true));
            }
            Ok(answer)
        }
        Err(error) => {
            let has_supplied = args.get("items").is_some()
                || args.get("stash").is_some()
                || args.get("inventory").is_some()
                || args.get("currency").is_some()
                || args.get("sharedItems").is_some()
                || args.get("sharedFile").is_some();
            if has_supplied {
                let mut answer = owned_from_supplied_args(args);
                answer["engineFallback"] = json!({ "error": error.to_string() });
                Ok(answer)
            } else {
                Err(error.to_string())
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn headers(pairs: &[(&str, &str)]) -> HashMap<String, String> {
        pairs
            .iter()
            .map(|(key, value)| (key.to_ascii_lowercase(), value.to_string()))
            .collect()
    }

    fn temp_rate_state_path(label: &str) -> PathBuf {
        static NEXT_TEMP: AtomicU64 = AtomicU64::new(0);
        std::env::temp_dir().join(format!(
            "path-of-slop-{label}-{}-{}.json",
            std::process::id(),
            NEXT_TEMP.fetch_add(1, Ordering::Relaxed)
        ))
    }

    fn cleanup_rate_state(path: &Path) {
        let _ = std::fs::remove_file(path);
        let _ = std::fs::remove_file(rate_lock_path(path));
    }

    #[test]
    fn rate_limit_headers_are_structured() {
        let parsed = parse_rate_limits(&headers(&[
            ("x-rate-limit-policy", "trade-search-request-limit"),
            ("x-rate-limit-rules", "Ip,Account"),
            ("x-rate-limit-ip", "8:10:60,15:60:120"),
            ("x-rate-limit-ip-state", "2:10:60,3:60:120"),
            ("x-rate-limit-account", "5:60:120"),
            ("x-rate-limit-account-state", "1:60:120"),
        ]))
        .expect("rate limit info");
        assert_eq!(parsed["policy"], "trade-search-request-limit");
        let ip = &parsed["rules"]["ip"];
        assert_eq!(ip["exhausted"], false);
        let buckets = ip["buckets"].as_array().unwrap();
        assert_eq!(buckets[0]["limit"], 8);
        assert_eq!(buckets[0]["used"], 2);
        assert_eq!(buckets[0]["remaining"], 6);
        assert_eq!(buckets[1]["window"], 60);
        assert_eq!(parsed["rules"]["account"]["buckets"][0]["remaining"], 4);

        let exhausted = parse_rate_limits(&headers(&[
            ("x-rate-limit-rules", "Ip"),
            ("x-rate-limit-ip", "2:10:60"),
            ("x-rate-limit-ip-state", "2:10:60"),
            ("retry-after", "30"),
        ]))
        .expect("rate limit info");
        assert_eq!(exhausted["exhausted"], true);
        assert_eq!(exhausted["retryAfter"], 30);
        assert_eq!(exhausted["rules"]["ip"]["exhausted"], true);
        assert_eq!(exhausted["rules"]["ip"]["buckets"][0]["remaining"], 0);
        assert!(parse_rate_limits(&headers(&[("content-type", "application/json")])).is_none());
    }

    #[test]
    fn search_builds_request_body_and_paginates_results() {
        let response = json!({
            "status": 200,
            "headers": {
                "x-rate-limit-rules": "Ip",
                "x-rate-limit-ip": "10:10:60",
                "x-rate-limit-ip-state": "1:10:60"
            },
            "body": {
                "id": "abc123",
                "total": 15,
                "result": (1..=15).map(|i| json!(format!("id{i}"))).collect::<Vec<_>>()
            }
        });
        let mut transport = ScriptedHttp::new(vec![parse_injected_response(&response)]);
        let args = json!({
            "league": "Standard",
            "page": 2,
            "pageSize": 10,
            "query": { "status": { "option": "online" }, "stats": [{ "type": "and", "filters": [] }] }
        });
        let (inner, sort) = extract_search_parts(&json!({
            "query": { "query": { "status": { "option": "online" } }, "sort": { "price": "desc" } }
        }))
        .unwrap();
        assert_eq!(inner["status"]["option"], "online");
        assert_eq!(sort["price"], "desc");
        assert_eq!(
            trade_api_base(&json!({ "baseUrl": "http://127.0.0.1:4567/api/trade2/" })),
            "http://127.0.0.1:4567/api/trade2"
        );
        let answer = search_trade_with(&args, &mut transport).unwrap();
        assert_eq!(answer["queryId"], "abc123");
        assert_eq!(answer["total"], 15);
        assert_eq!(answer["result"].as_array().unwrap().len(), 5);
        assert_eq!(answer["result"][0], "id11");
        assert_eq!(answer["pagination"]["page"], 2);
        assert_eq!(answer["pagination"]["hasMore"], false);
        assert_eq!(answer["rateLimit"]["rules"]["ip"]["buckets"][0]["remaining"], 9);
        assert!(answer["searchUrl"].as_str().unwrap().contains("/Standard/abc123"));

        let rate_limited = json!({
            "status": 429,
            "headers": { "retry-after": "42", "x-rate-limit-rules": "Ip", "x-rate-limit-ip": "10:10:60", "x-rate-limit-ip-state": "10:10:60" },
            "body": { "error": { "code": 2, "message": "rate limited" } }
        });
        let mut transport = ScriptedHttp::new(vec![parse_injected_response(&rate_limited)]);
        let error = search_trade_with(&args, &mut transport).unwrap_err();
        assert!(error.contains("retry after 42s"), "{error}");
        assert!(error.contains("rate limited"), "{error}");
    }

    #[test]
    fn fetch_listings_maps_prices_items_and_pagination() {
        let fetch_response = json!({
            "status": 200,
            "headers": {
                "x-rate-limit-rules": "Ip",
                "x-rate-limit-ip": "10:10:60",
                "x-rate-limit-ip-state": "1:10:60"
            },
            "body": {
                "result": [
                    {
                        "id": "item1",
                        "listing": {
                            "indexed": "2026-12-22T10:00:00Z",
                            "account": { "name": "seller" },
                            "price": { "amount": 5, "currency": "exalted", "type": "~price" },
                            "whisper": "hi"
                        },
                        "item": {
                            "rarity": "Rare",
                            "name": "Doom Loop",
                            "typeLine": "Gold Ring",
                            "baseType": "Gold Ring",
                            "ilvl": 80,
                            "properties": [{ "name": "Quality", "values": [["+20%", 0]] }],
                            "implicitMods": [{ "description": "+10 to all Attributes" }],
                            "explicitMods": [
                                { "description": "+100 to maximum Life" },
                                { "description": "+30% to Fire Resistance" }
                            ],
                            "corrupted": false
                        }
                    },
                    {
                        "id": "item2",
                        "listing": { "account": { "name": "other" } },
                        "item": {
                            "rarity": "Rare",
                            "name": "Plain Loop",
                            "typeLine": "Gold Ring",
                            "baseType": "Gold Ring",
                            "ilvl": 75,
                            "explicitMods": [{ "description": "+50 to maximum Life" }]
                        }
                    }
                ]
            }
        });
        let mut transport = ScriptedHttp::new(vec![parse_injected_response(&fetch_response)]);
        let args = json!({
            "league": "Standard",
            "queryId": "qid123",
            "resultIds": ["item1", "item2", "item3"],
            "page": 1,
            "pageSize": 2
        });
        let answer = fetch_listings_with(None, &args, &mut transport).unwrap();
        assert_eq!(answer["queryId"], "qid123");
        assert_eq!(answer["fetched"], 2);
        assert_eq!(answer["pagination"]["hasMore"], true);
        assert_eq!(answer["pagination"]["nextPage"], 2);
        assert_eq!(answer["engineConverted"], false);
        let rows = answer["rows"].as_array().unwrap();
        assert_eq!(rows.len(), 2);
        let first = &rows[0];
        assert_eq!(first["priceKnown"], true);
        assert_eq!(first["price"]["amount"], 5);
        assert_eq!(first["price"]["currency"], "exalted");
        assert_eq!(first["currency"], "exalted");
        assert_eq!(first["availability"]["account"], "seller");
        assert_eq!(first["availability"]["indexed"], "2026-12-22T10:00:00Z");
        assert!(first["listingLink"].as_str().unwrap().ends_with("/Standard/qid123/item1"));
        let text = first["text"].as_str().unwrap();
        assert!(text.contains("Rarity: RARE"));
        assert!(text.contains("Doom Loop"));
        assert!(text.contains("+100 to maximum Life"));
        assert!(text.contains("Quality: 20"));
        assert!(text.contains("Implicits: 1"));
        assert_eq!(first["affixes"]["explicit"][0], "+100 to maximum Life");
        let second = &rows[1];
        assert_eq!(second["unpriced"], true);
        assert_eq!(second["priceKnown"], false);
        assert!(second["price"].is_null());
        assert_eq!(answer["rateLimit"]["rules"]["ip"]["buckets"][0]["remaining"], 9);

        // Missing typeLine/rarity is reported rather than invented.
        let broken = map_listing_entry(&json!({ "id": "broken", "listing": { "price": { "amount": 1, "currency": "exalted" } }, "item": { "name": "Broken" } }), 1, "Standard", Some("q"));
        assert!(broken["text"].is_null());
        assert!(broken["error"].as_str().unwrap().contains("no typeLine"));
        assert!(broken["missing"].as_array().unwrap().contains(&json!("typeLine")));
        assert!(broken["missing"].as_array().unwrap().contains(&json!("rarity")));
    }

    #[test]
    fn fetch_listings_searches_first_when_given_a_query() {
        let search_response = json!({
            "status": 200,
            "body": { "id": "q9", "total": 1, "result": ["abc"] }
        });
        let fetch_response = json!({
            "status": 200,
            "body": { "result": [{ "id": "abc", "listing": { "price": { "amount": 1, "currency": "divine" } }, "item": { "rarity": "Unique", "name": "Test", "typeLine": "Gold Ring", "baseType": "Gold Ring", "explicitMods": ["+1 to Strength"] } }] }
        });
        let mut transport = ScriptedHttp::new(vec![
            parse_injected_response(&search_response),
            parse_injected_response(&fetch_response),
        ]);
        let args = json!({
            "league": "Standard",
            "query": { "status": { "option": "online" }, "stats": [{ "type": "and", "filters": [] }] }
        });
        let answer = fetch_listings_with(None, &args, &mut transport).unwrap();
        assert_eq!(answer["searched"], true);
        assert_eq!(answer["queryId"], "q9");
        assert_eq!(answer["rows"].as_array().unwrap().len(), 1);
        assert!(answer["rows"][0]["text"].as_str().unwrap().contains("+1 to Strength"));
    }

    #[test]
    fn market_prices_use_observed_rates_and_keep_unknowns_unpriced() {
        let now = now_secs();
        let args = json!({
            "league": "Standard",
            "convertTo": "exalted",
            "maxAge": 60,
            "pasted": {
                "prices": [
                    { "name": "Divine Orb", "amount": 2, "currency": "divine", "observedAt": now.saturating_sub(30), "depth": 5, "source": "test" },
                    { "name": "Mystery Item", "unpriced": true, "observedAt": now.saturating_sub(10) },
                    { "name": "Old Badge", "amount": 1, "currency": "divine", "observedAt": now.saturating_sub(100) }
                ],
                "rates": { "base": "exalted", "rates": { "divine": 200, "chaos": 1 }, "timestamp": now.saturating_sub(5), "source": "test" }
            }
        });
        let mut transport = ScriptedHttp::new(Vec::new());
        let answer = market_prices_with(&args, &mut transport).unwrap();
        let rows = answer["prices"].as_array().unwrap();
        assert_eq!(rows.len(), 3);
        let divine = &rows[0];
        assert_eq!(divine["priceKnown"], true);
        assert_eq!(divine["price"]["amount"], 2);
        assert_eq!(divine["price"]["currency"], "divine");
        assert_eq!(divine["converted"]["currency"], "exalted");
        assert_eq!(divine["converted"]["amount"], 400);
        assert_eq!(divine["converted"]["rate"], 200);
        assert_eq!(divine["converted"]["inverted"], false);
        assert_eq!(divine["stale"], false);
        assert_eq!(divine["depth"], 5);
        let mystery = &rows[1];
        assert_eq!(mystery["priceKnown"], false);
        assert_eq!(mystery["unpriced"], true);
        assert!(mystery["price"].is_null());
        assert!(answer["unpriced"].as_array().unwrap().contains(&json!("Mystery Item")));
        let old = &rows[2];
        assert_eq!(old["stale"], true);
        let rates = answer["currencyRates"].as_array().unwrap();
        assert_eq!(rates.len(), 2);
        assert!(rates.iter().any(|rate| rate["from"] == "divine" && rate["to"] == "exalted" && rate["rate"] == 200));
        assert!(answer["retrievedAt"].as_u64().is_some());

        // No observed rate for chaos -> convertTo=chaos leaves the divine price in divine and warns; unpriced stays unpriced.
        let unconverted = market_prices_with(
            &json!({
                "convertTo": "mirror",
                "pasted": [
                    { "name": "Divine Orb", "price": { "amount": 2, "currency": "divine" }, "timestamp": 100 },
                    { "name": "Unknown Thing" }
                ],
                "rates": [{ "from": "divine", "to": "exalted", "rate": 200 }]
            }),
            &mut transport,
        )
        .unwrap();
        let rows = unconverted["prices"].as_array().unwrap();
        assert!(rows[0]["converted"].is_null());
        assert_eq!(rows[0]["currency"], "divine");
        assert_eq!(rows[0]["amount"], 2);
        assert_eq!(rows[0]["ageSeconds"], now.saturating_sub(100));
        assert_eq!(rows[0]["conversionUnavailable"], true);
        assert_eq!(rows[1]["unpriced"], true);
        assert!(unconverted["warnings"].as_array().unwrap().iter().any(|w| w.as_str().unwrap().contains("no observed rate")));

        // Inverse of an explicitly observed rate is marked as inverted.
        let inverted = market_prices_with(
            &json!({
                "convertTo": "divine",
                "pasted": [{ "name": "Exalted Orb", "amount": 200, "currency": "exalted" }],
                "rates": { "base": "exalted", "rates": { "divine": 200 } }
            }),
            &mut transport,
        )
        .unwrap();
        assert_eq!(inverted["prices"][0]["converted"]["amount"], 1);
        assert_eq!(inverted["prices"][0]["converted"]["inverted"], true);

        // Pasting text lines and using cache works without live network.
        let pasted_text = market_prices_with(
            &json!({ "pasted": "Divine Orb: 3 exalted\nMystery: unpriced" }),
            &mut transport,
        )
        .unwrap();
        assert_eq!(pasted_text["prices"][0]["price"]["amount"], 3);
        assert_eq!(pasted_text["prices"][0]["currency"], "exalted");
        assert_eq!(pasted_text["prices"][1]["unpriced"], true);

        let cached = market_prices_with(
            &json!({ "cache": { "prices": [{ "name": "Mageblood", "amount": 10, "currency": "divine" }], "timestamp": 1000 } }),
            &mut transport,
        )
        .unwrap();
        assert_eq!(cached["cacheUsed"], true);
        assert_eq!(cached["source"], "cache");
        assert_eq!(cached["prices"][0]["observedAt"], 1000);

        // Live fetch needs a source URL; clear failure.
        let error = market_prices_with(&json!({ "live": true }), &mut transport).unwrap_err();
        assert!(error.contains("sourceUrl"), "{error}");
    }

    #[test]
    fn market_prices_live_fetch_uses_injected_response() {
        let response = json!({
            "status": 200,
            "body": {
                "prices": [
                    { "name": "Exalted Orb", "amount": 1, "currency": "exalted", "depth": 20 }
                ]
            }
        });
        let mut transport = ScriptedHttp::new(vec![parse_injected_response(&response)]);
        let answer = market_prices_with(
            &json!({ "live": true, "sourceUrl": "https://poe.ninja/api/prices/{league}", "league": "Standard" }),
            &mut transport,
        )
        .unwrap();
        assert_eq!(answer["source"], "live");
        assert_eq!(answer["prices"][0]["name"], "Exalted Orb");
        assert!(answer["prices"][0]["observedAt"].is_u64());

        let failed = json!({ "status": 503, "body": "unavailable" });
        let mut transport = ScriptedHttp::new(vec![parse_injected_response(&failed)]);
        let error = market_prices_with(
            &json!({ "live": true, "sourceUrl": "https://poe.ninja/api/prices/Standard", "league": "Standard" }),
            &mut transport,
        )
        .unwrap_err();
        assert!(error.contains("HTTP 503"), "{error}");
        assert!(error.contains("unavailable"), "{error}");

        // Live rate-limit headers are parsed and 429 failures retain retry-after metadata even for plain text bodies.
        let limited = json!({
            "status": 429,
            "headers": {
                "retry-after": "15",
                "x-rate-limit-rules": "Ip",
                "x-rate-limit-ip": "10:10:60",
                "x-rate-limit-ip-state": "10:10:60"
            },
            "body": "slow down"
        });
        let mut transport = ScriptedHttp::new(vec![parse_injected_response(&limited)]);
        let error = market_prices_with(
            &json!({ "live": true, "baseUrl": "https://poe.ninja/api/prices/{league}", "league": "Standard" }),
            &mut transport,
        )
        .unwrap_err();
        assert!(error.contains("HTTP 429"), "{error}");
        assert!(error.contains("retry after 15s"), "{error}");
        assert!(error.contains("rateLimit"), "{error}");
        assert!(error.contains("slow down"), "{error}");
        assert!(transport.requests[0].1.contains("/Standard"), "{:?}", transport.requests);

        // A 200 with exhausted rate-limit state is surfaced in the answer with a warning.
        let exhausted = json!({
            "status": 200,
            "headers": {
                "x-rate-limit-rules": "Ip",
                "x-rate-limit-ip": "5:10:60",
                "x-rate-limit-ip-state": "5:10:60"
            },
            "body": { "prices": [{ "name": "Exalted Orb", "amount": 1, "currency": "exalted" }] }
        });
        let mut transport = ScriptedHttp::new(vec![parse_injected_response(&exhausted)]);
        let answer = market_prices_with(
            &json!({ "live": true, "baseUrl": "https://poe.ninja/api/prices/{league}", "league": "Standard" }),
            &mut transport,
        )
        .unwrap();
        assert_eq!(answer["rateLimit"]["exhausted"], true);
        assert!(answer["warnings"].as_array().unwrap().iter().any(|w| w.as_str().unwrap().contains("exhausted")));
    }

    #[test]
    fn owned_fallback_reports_supplied_items_currency_and_unknowns() {
        let answer = owned_from_supplied_args(&json!({
            "stash": {
                "name": "Main",
                "items": [
                    { "raw": "Rarity: RARE\nStash Band\nGold Ring\nImplicits: 0\n+40 to maximum Life" },
                    { "name": "Exalted Orb", "frameType": 5, "stackSize": 4 }
                ]
            },
            "items": ["Rarity: RARE\nImported Band\nGold Ring\nImplicits: 0\n+20 to maximum Life"],
            "inventory": {
                "name": "Bag",
                "items": [
                    { "raw": "Rarity: RARE\nBag Band\nGold Ring\nImplicits: 0\n+10 to maximum Life" }
                ],
                "currency": { "chaos": 3, "mirror": null }
            },
            "currency": { "exalted": 12, "divine": null }
        }));
        let items = answer["items"].as_array().unwrap();
        assert_eq!(items.len(), 3);
        assert_eq!(answer["spareItems"].as_array().unwrap().len(), 3);
        assert!(items.iter().any(|row| row["source"] == "stash" && row["name"].as_str().unwrap().contains("Stash Band")));
        assert!(items.iter().any(|row| row["source"] == "import" && row["name"].as_str().unwrap().contains("Imported Band")));
        assert!(items.iter().any(|row| row["source"] == "inventory" && row["name"].as_str().unwrap().contains("Bag Band")));
        let currency = answer["currency"].as_array().unwrap();
        assert_eq!(currency.len(), 5);
        let stash_exalted = currency.iter().find(|row| row["name"] == "Exalted Orb").unwrap();
        assert_eq!(stash_exalted["amount"], 4);
        let explicit_exalted = currency.iter().find(|row| row["name"] == "exalted").unwrap();
        assert_eq!(explicit_exalted["amount"], 12);
        let bag_chaos = currency.iter().find(|row| row["name"] == "chaos").unwrap();
        assert_eq!(bag_chaos["amount"], 3);
        assert_eq!(bag_chaos["source"], "inventory");
        let divine = currency.iter().find(|row| row["name"] == "divine").unwrap();
        assert_eq!(divine["known"], false);
        assert!(divine["amount"].is_null());
        let mirror = currency.iter().find(|row| row["name"] == "mirror").unwrap();
        assert_eq!(mirror["known"], false);
        assert!(mirror["amount"].is_null());
        assert_eq!(answer["unknownCurrency"].as_array().unwrap().len(), 2);
        assert!(answer["limits"].as_array().unwrap().iter().any(|v| v.as_str().unwrap().contains("Connected stash")));
        assert!(answer["limits"].as_array().unwrap().iter().any(|v| v.as_str().unwrap().contains("fallback")));
        let source_kinds: Vec<&str> = answer["sources"].as_array().unwrap().iter().filter_map(|row| row["kind"].as_str()).collect();
        assert!(source_kinds.contains(&"stash"));
        assert!(source_kinds.contains(&"inventory"));
        assert!(source_kinds.contains(&"import"));
        assert!(source_kinds.contains(&"currency"));
    }
    #[test]
    fn outbound_urls_are_restricted_to_official_https_hosts() {
        for allowed in [
            "https://www.pathofexile.com/api/trade2/search/poe2/Standard",
            "https://pathofexile.com/api/trade2/fetch/a?query=q",
            "https://poe.ninja/api/data/prices",
            "https://api.poe.ninja/v1/prices",
        ] {
            assert!(check_outbound_url(allowed, false).is_ok(), "{allowed}");
        }
        for blocked in [
            "http://www.pathofexile.com/api/trade2/search/poe2/Standard",
            "https://evil.example.com/api/trade2",
            "https://pathofexile.com.evil.example/api",
            "http://127.0.0.1:8080/prices",
            "https://localhost/prices",
            "file:///etc/passwd",
            "ftp://www.pathofexile.com/x",
        ] {
            assert!(check_outbound_url(blocked, false).is_err(), "{blocked}");
        }
        assert!(check_outbound_url("http://127.0.0.1:8080/prices", true).is_ok());
        assert!(check_outbound_url("http://localhost:9000/x", true).is_ok());
        assert!(check_outbound_url("https://evil.example.com/x", true).is_err());
    }

    #[test]
    fn pasted_responses_are_offline_and_never_create_live_http() {
        // pasted search result object works even with a loopback http baseUrl (which LiveHttp would refuse).
        let search_args = json!({
            "league": "Standard",
            "baseUrl": "http://127.0.0.1:9/api/trade2",
            "query": { "status": { "option": "online" }, "stats": [{ "type": "and", "filters": [] }] },
            "pasted": { "id": "pasted1", "total": 2, "result": ["a", "b"] }
        });
        assert!(scripted_responses_from_args(&search_args).unwrap().is_some());
        let mut transport = transport_from_args(&search_args).unwrap();
        let answer = search_trade_with(&search_args, transport.as_mut()).unwrap();
        assert_eq!(answer["queryId"], "pasted1");
        assert_eq!(answer["result"], json!(["a", "b"]));
        assert_eq!(answer["pagination"]["pageSize"], 10);

        // pasted array of fetch entries is wrapped as a fetch result.
        let fetch_args = json!({
            "league": "Standard",
            "queryId": "q1",
            "results": ["a", "b"],
            "pasted": [
                { "id": "a", "listing": { "price": { "amount": 1, "currency": "exalted" } }, "item": { "rarity": "Rare", "name": "A", "typeLine": "Gold Ring", "baseType": "Gold Ring", "explicitMods": [] } },
                { "id": "b", "listing": { "price": { "amount": 2, "currency": "exalted" } }, "item": { "rarity": "Rare", "name": "B", "typeLine": "Gold Ring", "baseType": "Gold Ring", "explicitMods": [] } }
            ]
        });
        let mut transport = transport_from_args(&fetch_args).unwrap();
        let answer = fetch_listings_with(None, &fetch_args, transport.as_mut()).unwrap();
        assert_eq!(answer["fetched"], 2);
        assert_eq!(answer["rows"][0]["id"], "a");

        // pasted array of search + fetch responses supports search-first fetch_listings.
        let search_then_fetch = json!({
            "league": "Standard",
            "query": { "status": { "option": "online" }, "stats": [{ "type": "and", "filters": [] }] },
            "pasted": [
                { "status": 200, "body": { "id": "q2", "total": 1, "result": ["c"] } },
                { "status": 200, "body": { "result": [{ "id": "c", "listing": { "price": { "amount": 3, "currency": "divine" } }, "item": { "rarity": "Rare", "name": "C", "typeLine": "Gold Ring", "baseType": "Gold Ring", "explicitMods": [] } }] } }
            ]
        });
        let mut transport = transport_from_args(&search_then_fetch).unwrap();
        let answer = fetch_listings_with(None, &search_then_fetch, transport.as_mut()).unwrap();
        assert_eq!(answer["queryId"], "q2");
        assert_eq!(answer["rows"][0]["id"], "c");
        assert_eq!(answer["pagination"]["totalIds"], 1);

        // Invalid pasted JSON is an explicit offline error, never a live request.
        let error = transport_from_args(&json!({ "pasted": "not json" })).err().expect("explicit offline error");
        assert!(error.contains("pasted"), "{error}");
        assert!(error.contains("JSON"), "{error}");
    }

    #[test]
    fn pagination_defaults_and_fetch_search_first_use_full_result_list() {
        let ids: Vec<Value> = (1..=15).map(|i| json!(format!("id{i}"))).collect();
        let search_response = json!({ "status": 200, "body": { "id": "abc", "total": 15, "result": ids } });
        let mut transport = ScriptedHttp::new(vec![parse_injected_response(&search_response)]);
        let args = json!({
            "league": "Standard",
            "page": 2,
            "query": { "status": { "option": "online" }, "stats": [{ "type": "and", "filters": [] }] }
        });
        let answer = search_trade_with(&args, &mut transport).unwrap();
        assert_eq!(answer["pagination"]["page"], 2);
        assert_eq!(answer["pagination"]["pageSize"], 10);
        assert_eq!(answer["result"].as_array().unwrap().len(), 5);
        assert_eq!(answer["result"][0], "id11");

        // fetch_listings with query + page/pageSize searches for ALL ids, then fetches page 2's ids once.
        let search_response = json!({ "status": 200, "body": { "id": "q5", "total": 5, "result": ["id1", "id2", "id3", "id4", "id5"] } });
        let fetch_response = json!({ "status": 200, "body": { "result": [
            { "id": "id3", "listing": { "price": { "amount": 1, "currency": "exalted" } }, "item": { "rarity": "Rare", "name": "Three", "typeLine": "Gold Ring", "baseType": "Gold Ring", "explicitMods": [] } },
            { "id": "id4", "listing": { "price": { "amount": 2, "currency": "exalted" } }, "item": { "rarity": "Rare", "name": "Four", "typeLine": "Gold Ring", "baseType": "Gold Ring", "explicitMods": [] } }
        ] } });
        let mut transport = ScriptedHttp::new(vec![
            parse_injected_response(&search_response),
            parse_injected_response(&fetch_response),
        ]);
        let args = json!({
            "league": "Standard",
            "query": { "status": { "option": "online" }, "stats": [{ "type": "and", "filters": [] }] },
            "page": 2,
            "pageSize": 2
        });
        let answer = fetch_listings_with(None, &args, &mut transport).unwrap();
        assert_eq!(answer["queryId"], "q5");
        assert_eq!(answer["pagination"]["totalIds"], 5);
        assert_eq!(answer["pagination"]["page"], 2);
        assert_eq!(answer["pagination"]["hasMore"], true);
        assert_eq!(answer["rows"].as_array().unwrap().len(), 2);
        assert_eq!(transport.requests.len(), 2);
        assert!(transport.requests[1].1.contains("/fetch/id3,id4?query=q5"), "{:?}", transport.requests);
        assert_eq!(extract_ids(&json!({ "results": ["x", "y"] })), vec!["x".to_string(), "y".to_string()]);
    }

    #[test]
    fn non_json_429_retains_retry_after_and_500_is_not_rate_limited() {
        let limited = json!({
            "status": 429,
            "headers": {
                "retry-after": "77",
                "x-rate-limit-rules": "Ip",
                "x-rate-limit-ip": "5:10:60",
                "x-rate-limit-ip-state": "5:10:60"
            },
            "body": "Too Many Requests"
        });
        let mut transport = ScriptedHttp::new(vec![parse_injected_response(&limited)]);
        let args = json!({
            "league": "Standard",
            "query": { "status": { "option": "online" }, "stats": [{ "type": "and", "filters": [] }] }
        });
        let error = search_trade_with(&args, &mut transport).unwrap_err();
        assert!(error.contains("HTTP 429"), "{error}");
        assert!(error.contains("Too Many Requests"), "{error}");
        assert!(error.contains("retry after 77s"), "{error}");
        assert!(error.contains("rateLimit="), "{error}");

        let mut transport = ScriptedHttp::new(vec![parse_injected_response(&limited)]);
        let fetch_args = json!({ "league": "Standard", "queryId": "q", "resultIds": ["a"] });
        let error = fetch_listings_with(None, &fetch_args, &mut transport).unwrap_err();
        assert!(error.contains("HTTP 429"), "{error}");
        assert!(error.contains("retry after 77s"), "{error}");
        assert!(error.contains("rateLimit="), "{error}");

        // Partial fetch followed by a 500 keeps partial rows and does not claim rateLimited.
        let first = json!({ "status": 200, "body": { "result": [
            { "id": "id1", "listing": { "price": { "amount": 1, "currency": "exalted" } }, "item": { "rarity": "Rare", "name": "One", "typeLine": "Gold Ring", "baseType": "Gold Ring", "explicitMods": [] } }
        ] } });
        let second = json!({ "status": 500, "body": "server error" });
        let mut transport = ScriptedHttp::new(vec![
            parse_injected_response(&first),
            parse_injected_response(&second),
        ]);
        let ids: Vec<Value> = (1..=12).map(|i| json!(format!("id{i}"))).collect();
        let args = json!({ "league": "Standard", "queryId": "q", "resultIds": ids, "page": 1, "pageSize": 12 });
        let answer = fetch_listings_with(None, &args, &mut transport).unwrap();
        assert_eq!(answer["fetched"], 1);
        assert_eq!(answer["rateLimited"], false);
        assert!(answer["warnings"].as_array().unwrap().iter().any(|w| w.as_str().unwrap().contains("HTTP 500")));
    }

    #[test]
    fn market_prices_filter_items_and_currency() {
        let mut transport = ScriptedHttp::new(Vec::new());
        let pasted = json!([
            { "name": "Divine Orb", "amount": 2, "currency": "divine" },
            { "name": "Exalted Orb", "amount": 5, "currency": "exalted" },
            { "name": "Mystery Item", "unpriced": true }
        ]);
        let answer = market_prices_with(&json!({ "pasted": pasted, "items": ["divine orb"] }), &mut transport).unwrap();
        let rows = answer["prices"].as_array().unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["name"], "Divine Orb");
        assert_eq!(answer["filters"]["items"], json!(["divine orb"]));

        let missing = market_prices_with(&json!({ "pasted": pasted, "items": ["Absent"] }), &mut transport).unwrap();
        assert_eq!(missing["prices"].as_array().unwrap().len(), 0);
        assert_eq!(missing["missing"], json!(["Absent"]));
        assert!(missing["warnings"].as_array().unwrap().iter().any(|w| w.as_str().unwrap().contains("Absent")));

        let by_currency = market_prices_with(
            &json!({
                "pasted": pasted,
                "currency": ["exalted"],
                "convertTo": "divine",
                "rates": [{ "from": "exalted", "to": "divine", "rate": 0.005 }]
            }),
            &mut transport,
        )
        .unwrap();
        let rows = by_currency["prices"].as_array().unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["name"], "Exalted Orb");
        assert_eq!(rows[0]["currency"], "exalted");
        assert_eq!(rows[0]["converted"]["currency"], "divine");
        assert_eq!(rows[0]["converted"]["amount"], 0.025);
        assert_eq!(by_currency["currencyRates"].as_array().unwrap().len(), 1);
    }

    fn to_http_response(response: TestResponse) -> HttpResponse {
        HttpResponse {
            status: response.status,
            headers: response
                .headers
                .into_iter()
                .map(|(key, value)| (key.to_ascii_lowercase(), value))
                .collect(),
            body: response.body,
        }
    }

    static LOCAL_HTTP_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[derive(Clone)]
    struct TestResponse {
        status: u16,
        headers: Vec<(String, String)>,
        body: String,
        delay_ms: u64,
    }

    fn test_response(status: u16, headers: &[(&str, &str)], body: impl Into<String>, delay_ms: u64) -> TestResponse {
        TestResponse {
            status,
            headers: headers.iter().map(|(key, value)| (key.to_string(), value.to_string())).collect(),
            body: body.into(),
            delay_ms,
        }
    }

    fn json_test_response(status: u16, headers: &[(&str, &str)], body: Value, delay_ms: u64) -> TestResponse {
        test_response(status, headers, serde_json::to_string(&body).unwrap(), delay_ms)
    }

    #[derive(Clone, Debug)]
    struct CapturedRequest {
        method: String,
        target: String,
        headers: HashMap<String, String>,
        body: String,
    }

    struct LocalServer {
        base_url: String,
        address: String,
        requests: std::sync::Arc<std::sync::Mutex<Vec<CapturedRequest>>>,
        stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
        join: Option<std::thread::JoinHandle<()>>,
    }

    impl LocalServer {
        fn start(responses: Vec<TestResponse>) -> Self {
            use std::sync::atomic::{AtomicBool, Ordering};
            use std::sync::{Arc, Mutex as StdMutex};
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let address = listener.local_addr().unwrap();
            listener.set_nonblocking(true).unwrap();
            let base_url = format!("http://{address}");
            let requests = Arc::new(StdMutex::new(Vec::new()));
            let stop = Arc::new(AtomicBool::new(false));
            let queue = Arc::new(StdMutex::new(VecDeque::from(responses)));
            let thread_requests = requests.clone();
            let thread_stop = stop.clone();
            let join = std::thread::spawn(move || {
                while !thread_stop.load(Ordering::SeqCst) {
                    match listener.accept() {
                        Ok((stream, _)) => {
                            let requests = thread_requests.clone();
                            let queue = queue.clone();
                            std::thread::spawn(move || handle_local_connection(stream, requests, queue));
                        }
                        Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                            std::thread::sleep(Duration::from_millis(5));
                        }
                        Err(_) => break,
                    }
                }
            });
            Self {
                base_url,
                address: address.to_string(),
                requests,
                stop,
                join: Some(join),
            }
        }

        fn request_count(&self) -> usize {
            self.requests.lock().unwrap_or_else(|error| error.into_inner()).len()
        }

        fn captured(&self) -> Vec<CapturedRequest> {
            self.requests.lock().unwrap_or_else(|error| error.into_inner()).clone()
        }
    }

    impl Drop for LocalServer {
        fn drop(&mut self) {
            self.stop.store(true, std::sync::atomic::Ordering::SeqCst);
            let _ = std::net::TcpStream::connect(&self.address);
            if let Some(join) = self.join.take() {
                let _ = join.join();
            }
        }
    }

    fn handle_local_connection(
        mut stream: std::net::TcpStream,
        requests: std::sync::Arc<std::sync::Mutex<Vec<CapturedRequest>>>,
        queue: std::sync::Arc<std::sync::Mutex<VecDeque<TestResponse>>>,
    ) {
        use std::io::{Read, Write};
        let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
        let mut data = Vec::new();
        let mut buffer = [0u8; 4096];
        let header_end = loop {
            if let Some(position) = data.windows(4).position(|window| window == b"\r\n\r\n") {
                break position + 4;
            }
            match stream.read(&mut buffer) {
                Ok(0) | Err(_) => break 0,
                Ok(read) => data.extend_from_slice(&buffer[..read]),
            }
            if data.len() > 65536 {
                break 0;
            }
        };
        if header_end == 0 {
            return;
        }
        let header_text = String::from_utf8_lossy(&data[..header_end]).to_string();
        let mut lines = header_text.split("\r\n");
        let request_line = lines.next().unwrap_or("");
        let mut parts = request_line.split_whitespace();
        let method = parts.next().unwrap_or("").to_string();
        let target = parts.next().unwrap_or("").to_string();
        let mut headers = HashMap::new();
        for line in lines {
            if let Some((key, value)) = line.split_once(':') {
                headers.insert(key.trim().to_ascii_lowercase(), value.trim().to_string());
            }
        }
        let content_length = headers
            .get("content-length")
            .and_then(|value| value.parse::<usize>().ok())
            .unwrap_or(0);
        while data.len() < header_end + content_length {
            match stream.read(&mut buffer) {
                Ok(0) | Err(_) => break,
                Ok(read) => data.extend_from_slice(&buffer[..read]),
            }
        }
        let body = String::from_utf8_lossy(&data[header_end..(header_end + content_length).min(data.len())]).to_string();
        requests
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .push(CapturedRequest {
                method,
                target,
                headers,
                body,
            });
        let response = queue
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .pop_front()
            .unwrap_or_else(|| test_response(500, &[], "unexpected request", 0));
        if response.delay_ms > 0 {
            std::thread::sleep(Duration::from_millis(response.delay_ms));
        }
        let reason = match response.status {
            200 => "OK",
            401 => "Unauthorized",
            404 => "Not Found",
            429 => "Too Many Requests",
            503 => "Service Unavailable",
            _ => "Error",
        };
        let mut head = format!(
            "HTTP/1.1 {} {}\r\nConnection: close\r\nContent-Length: {}\r\n",
            response.status,
            reason,
            response.body.len()
        );
        let mut has_content_type = false;
        for (key, value) in &response.headers {
            if key.eq_ignore_ascii_case("content-length") || key.eq_ignore_ascii_case("connection") {
                continue;
            }
            if key.eq_ignore_ascii_case("content-type") {
                has_content_type = true;
            }
            head.push_str(&format!("{key}: {value}\r\n"));
        }
        if !has_content_type {
            head.push_str("Content-Type: application/json\r\n");
        }
        head.push_str("\r\n");
        let _ = stream.write_all(head.as_bytes());
        let _ = stream.write_all(response.body.as_bytes());
        let _ = stream.flush();
    }

    fn http_date_from_epoch(epoch: u64) -> String {
        let days = (epoch / 86400) as i64;
        let seconds = epoch % 86400;
        let z = days + 719468;
        let era = if z >= 0 { z } else { z - 146096 } / 146097;
        let doe = z - era * 146097;
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
        let year = yoe + era * 400;
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        let mp = (5 * doy + 2) / 153;
        let day = doy - (153 * mp + 2) / 5 + 1;
        let month = mp + if mp < 10 { 3 } else { -9 };
        let year = year + if month <= 2 { 1 } else { 0 };
        let weekdays = ["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"];
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
        format!(
            "{}, {:02} {} {} {:02}:{:02}:{:02} GMT",
            weekdays[days.rem_euclid(7) as usize],
            day,
            months[(month - 1) as usize],
            year,
            seconds / 3600,
            (seconds % 3600) / 60,
            seconds % 60
        )
    }

    fn poe_ninja_fixture(observed_at: Option<u64>) -> Value {
        let mut root = json!({
            "core": {
                "items": [
                    { "id": "exalted", "name": "Exalted Orb", "category": "Currency", "detailsId": "exalted-orb" },
                    { "id": "divine", "name": "Divine Orb", "category": "Currency", "detailsId": "divine-orb" },
                    { "id": "chaos", "name": "Chaos Orb", "category": "Currency", "detailsId": "chaos-orb" }
                ],
                "rates": { "divine": 0.05229, "chaos": 0.3667 },
                "primary": "exalted",
                "secondary": "divine"
            },
            "lines": [
                { "id": "exalted", "primaryValue": 1, "volumePrimaryValue": 51.0, "maxVolumeCurrency": "divine", "maxVolumeRate": 19.12, "sparkline": { "totalChange": 5.07, "data": [0, 1] } },
                { "id": "divine", "primaryValue": 19.12, "volumePrimaryValue": 51.0, "maxVolumeCurrency": "exalted", "maxVolumeRate": 0.05229, "sparkline": { "totalChange": -11.46, "data": [0, -1] } },
                { "id": "chaos", "primaryValue": 2.73, "volumePrimaryValue": 50.0, "maxVolumeCurrency": "exalted", "maxVolumeRate": 0.3667, "sparkline": { "totalChange": 118.2, "data": [0, 1] } },
                { "id": "alch", "primaryValue": 3.19, "volumePrimaryValue": 6.38, "maxVolumeCurrency": "divine", "maxVolumeRate": 6, "sparkline": { "totalChange": 66.67, "data": [0, 1] } },
                { "id": "whetstone", "primaryValue": 0.5455, "volumePrimaryValue": 1.82, "maxVolumeCurrency": "chaos", "maxVolumeRate": 5, "sparkline": { "totalChange": 0, "data": [0, 0] } },
                { "id": "mystery", "primaryValue": null, "volumePrimaryValue": 0, "sparkline": { "totalChange": 0, "data": [] } },
                { "id": "novalue", "sparkline": { "totalChange": 0, "data": [] } }
            ],
            "items": [
                { "id": "alch", "name": "Orb of Alchemy", "category": "Currency", "detailsId": "orb-of-alchemy" },
                { "id": "whetstone", "name": "Blacksmith's Whetstone", "category": "Currency", "detailsId": "blacksmiths-whetstone" },
                { "id": "mystery", "name": "Mystery Orb", "category": "Currency", "detailsId": "mystery-orb" },
                { "id": "novalue", "name": "Missing Price Orb", "category": "Currency", "detailsId": "missing-price-orb" }
            ]
        });
        if let Some(at) = observed_at {
            root["timestamp"] = json!(at);
        }
        root
    }

    fn listing_entry(id: &str, name: &str, price: Option<f64>) -> Value {
        let mut entry = json!({
            "id": id,
            "listing": {
                "indexed": "2026-12-22T10:00:00Z",
                "account": { "name": "seller" }
            },
            "item": {
                "rarity": "Rare",
                "name": name,
                "typeLine": "Gold Ring",
                "baseType": "Gold Ring",
                "ilvl": 80,
                "explicitMods": [{ "description": "+100 to maximum Life" }]
            }
        });
        if let Some(amount) = price {
            entry["listing"]["price"] = json!({ "amount": amount, "currency": "exalted", "type": "~price" });
        }
        entry
    }

    #[test]
    fn poe_ninja_adapter_parses_real_exchange_overview_shape_and_unavailable_prices() {
        let now = now_secs();
        let observed = now.saturating_sub(30);
        let date = http_date_from_epoch(observed);
        let response = json_test_response(200, &[("date", &date)], poe_ninja_fixture(None), 0);
        let mut transport = ScriptedHttp::new(vec![to_http_response(response)]);
        let args = json!({
            "source": "poe.ninja",
            "live": true,
            "league": "Standard",
            "convertTo": "divine",
            "maxAge": 60,
            "verifyLeague": false
        });
        let answer = market_prices_with(&args, &mut transport).unwrap();
        assert_eq!(answer["source"], "poe.ninja");
        assert_eq!(answer["provider"], "poe.ninja");
        assert_eq!(answer["schema"], "poe.ninja.exchange.v1");
        assert_eq!(answer["league"], "Standard");
        assert_eq!(answer["game"], "poe2");
        assert_eq!(answer["category"], "Currency");
        assert_eq!(answer["status"], 200);
        assert_eq!(answer["observedAtSource"], "httpDate");
        assert_eq!(answer["observedAt"], observed);
        assert_eq!(answer["freshness"], "fresh");
        assert_eq!(answer["stale"], false);
        assert_eq!(answer["leagueVerified"], false);
        assert_eq!(transport.requests.len(), 1);
        assert!(transport.requests[0].1.contains("/poe2/api/economy/exchange/current/overview?league=Standard&type=Currency"));
        let rows = answer["prices"].as_array().unwrap();
        let divine = rows.iter().find(|row| row["name"] == "Divine Orb").unwrap();
        assert_eq!(divine["id"], "divine");
        assert_eq!(divine["currency"], "exalted");
        assert_eq!(divine["amount"], 19.12);
        assert_eq!(divine["source"], "poe.ninja");
        assert_eq!(divine["observedAt"], observed);
        assert_eq!(divine["observedAtSource"], "httpDate");
        assert_eq!(divine["freshness"], "fresh");
        assert_eq!(divine["provenance"]["source"], "poe.ninja");
        assert_eq!(divine["volumePrimaryValue"], 51.0);
        assert_eq!(divine["converted"]["currency"], "divine");
        assert!((divine["converted"]["amount"].as_f64().unwrap() - 19.12 * 0.05229).abs() < 1e-6);
        assert_eq!(divine["converted"]["observedRate"]["source"], "poe.ninja");
        assert_eq!(divine["converted"]["observedRate"]["observedAt"], observed);
        assert_eq!(divine["converted"]["provenance"]["rate"], 0.05229);
        let mystery = rows.iter().find(|row| row["name"] == "Mystery Orb").unwrap();
        assert_eq!(mystery["priceKnown"], false);
        assert_eq!(mystery["unpriced"], true);
        assert!(mystery["price"].is_null());
        assert_eq!(mystery["currency"], "exalted");
        assert_eq!(mystery["unavailableReason"], "missing primaryValue");
        assert_eq!(mystery["source"], "poe.ninja");
        let missing = rows.iter().find(|row| row["name"] == "Missing Price Orb").unwrap();
        assert_eq!(missing["unpriced"], true);
        assert_eq!(missing["unavailableReason"], "missing primaryValue");
        assert!(answer["unpriced"].as_array().unwrap().contains(&json!("Mystery Orb")));
        assert!(answer["limits"].as_array().unwrap().iter().any(|limit| limit.as_str().unwrap().contains("verifyLeague: false")));
        let rates = answer["currencyRates"].as_array().unwrap();
        assert!(rates.iter().any(|rate| {
            rate["from"] == "exalted"
                && rate["to"] == "divine"
                && (rate["rate"].as_f64().unwrap() - 0.05229).abs() < 1e-9
                && rate["source"] == "poe.ninja"
                && rate["observedAt"] == observed
        }));
        assert!(rates.iter().any(|rate| rate["from"] == "divine" && rate["to"] == "exalted" && rate["rate"] == 19.12));

        // Payload observation time wins over the HTTP Date header and is preserved as source=payload.
        let payload_observed = now.saturating_sub(15);
        let response = json_test_response(200, &[("date", &date)], poe_ninja_fixture(Some(payload_observed)), 0);
        let mut transport = ScriptedHttp::new(vec![to_http_response(response)]);
        let answer = market_prices_with(&json!({ "source": "poe.ninja", "league": "Standard", "maxAge": 60, "verifyLeague": false }), &mut transport).unwrap();
        assert_eq!(answer["observedAt"], payload_observed);
        assert_eq!(answer["observedAtSource"], "payload");
        assert_eq!(answer["prices"][1]["observedAt"], payload_observed);

        // Unavailable conversion keeps the original currency/amount instead of using an invented rate.
        let response = json_test_response(200, &[("date", &date)], poe_ninja_fixture(None), 0);
        let mut transport = ScriptedHttp::new(vec![to_http_response(response)]);
        let answer = market_prices_with(
            &json!({ "source": "poe.ninja", "league": "Standard", "convertTo": "mirror", "maxAge": 60, "verifyLeague": false }),
            &mut transport,
        )
        .unwrap();
        let divine = answer["prices"].as_array().unwrap().iter().find(|row| row["name"] == "Divine Orb").unwrap();
        assert!(divine["converted"].is_null());
        assert_eq!(divine["conversionUnavailable"], true);
        assert_eq!(divine["currency"], "exalted");
        assert_eq!(divine["amount"], 19.12);
    }

    #[test]
    fn poe_ninja_adapter_verifies_active_league_and_surfaces_unknown_league() {
        let league_list = json!([
            { "id": "Standard", "name": "Standard" },
            { "id": "Hardcore", "name": "Hardcore" }
        ]);
        let fixture = poe_ninja_fixture(None);
        let mut transport = ScriptedHttp::new(vec![
            to_http_response(json_test_response(200, &[], league_list.clone(), 0)),
            to_http_response(json_test_response(200, &[], fixture.clone(), 0)),
        ]);
        let answer = market_prices_with(
            &json!({ "source": "poe.ninja", "league": "standard" }),
            &mut transport,
        )
        .unwrap();
        assert_eq!(answer["league"], "Standard");
        assert_eq!(answer["leagueVerified"], true);
        assert_eq!(transport.requests.len(), 2);
        assert!(transport.requests[0].1.ends_with("/poe2/api/economy/leagues"));
        assert!(transport.requests[1].1.contains("/overview?league=Standard&type=Currency"));

        let mut transport = ScriptedHttp::new(vec![to_http_response(json_test_response(200, &[], league_list, 0))]);
        let error = market_prices_with(
            &json!({ "source": "poe.ninja", "league": "Missing League", "verifyLeague": true }),
            &mut transport,
        )
        .unwrap_err();
        let detail = error.to_value();
        assert_eq!(detail["ok"], false);
        assert_eq!(detail["kind"], "unknown_league");
        assert_eq!(detail["status"], 404);
        assert_eq!(detail["league"], "Missing League");
        assert_eq!(detail["provider"], "poe.ninja");
        assert!(detail["availableLeagues"].as_array().unwrap().iter().any(|entry| entry["id"] == "Standard"));

        let mut transport = ScriptedHttp::new(Vec::new());
        let error = market_prices_with(&json!({ "source": "poe.ninja" }), &mut transport).unwrap_err();
        assert!(error.contains("league"), "{error}");
    }

    #[test]
    fn local_http_provider_sends_auth_headers_and_redacts_credentials_everywhere() {
        use std::sync::{Arc, Mutex as StdMutex};
        let _guard = LOCAL_HTTP_LOCK.lock().unwrap_or_else(|error| error.into_inner());
        std::env::set_var(ALLOW_LOCAL_MARKET_URLS_ENV, "1");
        reset_rate_limit_state();
        let now = now_secs();
        let date = http_date_from_epoch(now.saturating_sub(5));
        let server = LocalServer::start(vec![json_test_response(200, &[("date", &date)], poe_ninja_fixture(None), 0)]);
        let secret = "s3cr3t-token-value";
        let custom_secret = "custom-secret-123";
        let args = json!({
            "source": "poe.ninja",
            "live": true,
            "league": "Standard",
            "verifyLeague": false,
            "baseUrl": server.base_url,
            "auth": { "type": "bearer", "token": secret },
            "headers": { "X-Custom-Auth": custom_secret }
        });
        let mut transport = transport_from_args(&args).unwrap();
        let answer = market_prices_with(&args, transport.as_mut()).unwrap();
        let captured = server.captured();
        assert_eq!(captured.len(), 1);
        assert_eq!(captured[0].method, "GET");
        assert!(captured[0].target.starts_with("/poe2/api/economy/exchange/current/overview?league=Standard&type=Currency"));
        assert_eq!(captured[0].headers.get("authorization").map(String::as_str), Some("Bearer s3cr3t-token-value"));
        assert_eq!(captured[0].headers.get("x-custom-auth").map(String::as_str), Some(custom_secret));
        assert!(captured[0].body.is_empty());
        assert_eq!(answer["source"], "poe.ninja");
        assert_eq!(answer["auth"]["authenticated"], true);
        assert_eq!(answer["auth"]["redacted"], true);
        assert_eq!(answer["auth"]["mode"], "bearer");
        assert_eq!(answer["auth"]["headerNames"], json!(["authorization", "x-custom-auth"]));
        let serialized = serde_json::to_string(&answer).unwrap();
        assert!(!serialized.contains(secret));
        assert!(!serialized.contains(custom_secret));

        // A failed provider answer that echoes the credential is still redacted, and the error is structured JSON.
        let body = format!("{{\"error\":{{\"code\":7,\"message\":\"bad login {secret}\"}}}}");
        let server2 = LocalServer::start(vec![test_response(401, &[], body, 0)]);
        let args = json!({
            "source": "poe.ninja",
            "live": true,
            "league": "Standard",
            "verifyLeague": false,
            "baseUrl": server2.base_url,
            "auth": { "type": "bearer", "token": secret }
        });
        let mut transport = transport_from_args(&args).unwrap();
        let error = market_prices_with(&args, transport.as_mut()).unwrap_err();
        assert!(!error.to_string().contains(secret), "{}", error);
        let public = error.into_public_string();
        assert!(!public.contains(secret), "{public}");
        let parsed: Value = serde_json::from_str(&public).unwrap();
        assert_eq!(parsed["ok"], false);
        assert_eq!(parsed["status"], 401);
        assert_eq!(parsed["kind"], "authentication_failed");
        assert_eq!(parsed["retryable"], false);
        assert_eq!(parsed["auth"]["authenticated"], true);
        assert_eq!(parsed["code"], 7);
        assert_eq!(parsed["url"], format!("{}/poe2/api/economy/exchange/current/overview?league=Standard&type=Currency", server2.base_url));

        // Authentication headers are refused for non-official hosts before any request is sent.
        let mut blocked = transport_from_args(&json!({ "auth": { "type": "bearer", "token": secret } })).unwrap();
        let error = blocked.request("GET", "https://evil.example.com/prices?token=url-secret", None).unwrap_err();
        assert!(error.contains("refusing outbound market request"), "{error}");
        assert!(!error.to_string().contains(secret));
        assert!(!error.to_string().contains("url-secret"));
        let _ = Arc::new(StdMutex::new(()));
    }

    #[test]
    fn saved_account_tokens_are_scoped_to_official_poe_hosts_and_parse_settings() {
        let now = now_secs();
        let good = format!(
            r#"<PathOfBuilding2><Accounts lastAccountName="Tester" lastToken="tok123" lastRefreshToken="ref" tokenExpiry="{}" /></PathOfBuilding2>"#,
            now + 3600
        );
        let login = parse_saved_poe_login(&good, now).unwrap();
        assert_eq!(login.token, "tok123");
        assert_eq!(login.refresh_token.as_deref(), Some("ref"));
        assert!(!login.expired);
        let expired = format!(
            r#"<PathOfBuilding2><Accounts lastToken="oldtok" lastRefreshToken="ref" tokenExpiry="{}" /></PathOfBuilding2>"#,
            now.saturating_sub(100)
        );
        assert!(parse_saved_poe_login(&expired, now).unwrap().expired);
        let config = AuthConfig {
            explicit_headers: Vec::new(),
            saved_poe_token: Some("saved-token-123".to_string()),
            saved_poe_refresh: None,
            saved_poe_file: None,
            saved_poe_expiry: 0,
            saved_poe_needs_refresh: false,
            require_saved_poe: false,
            use_saved_poe: true,
            secrets: vec!["saved-token-123".to_string()],
            summary: AuthConfig::none().summary,
        };
        let poe_headers = config.headers_for_url("https://www.pathofexile.com/api/trade2/search/poe2/Standard").unwrap();
        assert!(poe_headers.iter().any(|(name, value)| name == "Authorization" && value == "Bearer saved-token-123"));
        let ninja_headers = config.headers_for_url("https://poe.ninja/poe2/api/economy/exchange/current/overview?league=Standard&type=Currency").unwrap();
        assert!(ninja_headers.is_empty());
        let explicit = AuthConfig {
            explicit_headers: vec![("X-API-Key".to_string(), "key-secret-xyz".to_string())],
            saved_poe_token: None,
            saved_poe_refresh: None,
            saved_poe_file: None,
            saved_poe_expiry: 0,
            saved_poe_needs_refresh: false,
            require_saved_poe: false,
            use_saved_poe: false,
            secrets: vec!["key-secret-xyz".to_string()],
            summary: AuthConfig::none().summary,
        };
        let headers = explicit.headers_for_url("https://poe.ninja/api/x").unwrap();
        assert_eq!(headers, vec![("X-API-Key".to_string(), "key-secret-xyz".to_string())]);
        assert!(explicit.redact("failed with key-secret-xyz").contains("[redacted]"));
        assert!(!redact_url("https://user:pass@poe.ninja/api?token=abc&league=Standard").contains("abc"));
        assert!(!redact_url("https://user:pass@poe.ninja/api?token=abc&league=Standard").contains("pass"));
        assert!(redact_url("https://user:pass@poe.ninja/api?token=abc&league=Standard").contains("REDACTED"));
    }

    #[test]
    fn local_http_fetch_surfaces_partial_results_and_resumable_pagination() {
        let _guard = LOCAL_HTTP_LOCK.lock().unwrap_or_else(|error| error.into_inner());
        std::env::set_var(ALLOW_LOCAL_MARKET_URLS_ENV, "1");
        reset_rate_limit_state();
        let ids: Vec<Value> = (1..=12).map(|index| json!(format!("id{index}"))).collect();
        let server = LocalServer::start(vec![
            json_test_response(
                200,
                &[
                    ("x-rate-limit-rules", "Ip"),
                    ("x-rate-limit-ip", "10:10:60"),
                    ("x-rate-limit-ip-state", "1:10:10"),
                ],
                json!({ "id": "q1", "total": 12, "result": ids }),
                0,
            ),
            json_test_response(
                200,
                &[
                    ("x-rate-limit-rules", "Ip"),
                    ("x-rate-limit-ip", "2:10:60"),
                    ("x-rate-limit-ip-state", "2:10:10"),
                ],
                json!({ "result": [listing_entry("id1", "First Ring", Some(1.0))] }),
                0,
            ),
            json_test_response(
                200,
                &[],
                json!({ "result": [listing_entry("id11", "Eleventh Ring", Some(2.0)), listing_entry("id12", "Twelfth Ring", Some(3.0))] }),
                0,
            ),
        ]);
        let args = json!({
            "league": "Standard",
            "baseUrl": server.base_url,
            "query": { "status": { "option": "online" }, "stats": [{ "type": "and", "filters": [] }] },
            "page": 1,
            "pageSize": 12
        });
        let mut transport = transport_for_args(None, &args).unwrap();
        let answer = fetch_listings_with(None, &args, transport.as_mut()).unwrap();
        assert_eq!(server.request_count(), 2);
        assert_eq!(answer["searched"], true);
        assert_eq!(answer["fetched"], 1);
        assert_eq!(answer["partial"], true);
        assert_eq!(answer["rateLimited"], true);
        assert_eq!(answer["truncated"], true);
        assert_eq!(answer["retryable"], true);
        assert!(answer["retryAfter"].as_u64().unwrap() >= 1);
        assert!(answer["retryAt"].as_u64().unwrap() > now_secs().saturating_sub(1));
        assert_eq!(answer["error"]["kind"], "rate_limited");
        assert_eq!(answer["error"]["rateLimit"]["rules"]["ip"]["exhausted"], true);
        let pagination = &answer["pagination"];
        assert_eq!(pagination["complete"], false);
        assert_eq!(pagination["partial"], true);
        assert_eq!(pagination["nextIndex"], 10);
        assert_eq!(pagination["resume"]["nextIndex"], 10);
        assert_eq!(pagination["resume"]["remaining"], 2);
        assert_eq!(pagination["resume"]["remainingIds"], json!(["id11", "id12"]));
        assert_eq!(pagination["resume"]["nextRequest"]["queryId"], "q1");
        assert_eq!(pagination["resume"]["nextRequest"]["resultIds"], json!(["id11", "id12"]));
        assert!(answer["warnings"].as_array().unwrap().iter().any(|warning| warning.as_str().unwrap().contains("rate limit")));

        // Resuming with the returned nextRequest works after the retry time has passed (simulated by clearing state).
        reset_rate_limit_state();
        let mut resume_args = answer["pagination"]["resume"]["nextRequest"].clone();
        resume_args["baseUrl"] = json!(server.base_url);
        let mut transport = transport_for_args(None, &resume_args).unwrap();
        let resumed = fetch_listings_with(None, &resume_args, transport.as_mut()).unwrap();
        assert_eq!(server.request_count(), 3);
        assert_eq!(resumed["fetched"], 2);
        assert_eq!(resumed["rows"][0]["name"], "Eleventh Ring");
        assert_eq!(resumed["rows"][1]["name"], "Twelfth Ring");
        assert_eq!(resumed["pagination"]["complete"], true);
        assert_eq!(resumed["partial"], false);
        assert!(resumed["pagination"]["resume"].is_null());
    }

    #[test]
    fn local_http_rate_limit_state_is_shared_across_separate_and_concurrent_calls() {
        let _guard = LOCAL_HTTP_LOCK.lock().unwrap_or_else(|error| error.into_inner());
        std::env::set_var(ALLOW_LOCAL_MARKET_URLS_ENV, "1");
        reset_rate_limit_state();
        let server = LocalServer::start(vec![json_test_response(
            200,
            &[
                ("x-rate-limit-rules", "Ip"),
                ("x-rate-limit-ip", "1:10:60"),
                ("x-rate-limit-ip-state", "1:10:30"),
                ("retry-after", "30"),
            ],
            json!({ "id": "qx", "total": 1, "result": ["a"] }),
            0,
        )]);
        let search_args = json!({
            "league": "Standard",
            "baseUrl": server.base_url,
            "query": { "status": { "option": "online" }, "stats": [{ "type": "and", "filters": [] }] }
        });
        let mut search_transport = transport_for_args(None, &search_args).unwrap();
        let search = search_trade_with(&search_args, search_transport.as_mut()).unwrap();
        assert_eq!(search["queryId"], "qx");
        assert_eq!(search["rateLimited"], true);
        assert_eq!(search["retryAfter"], 30);
        assert_eq!(search["rateLimit"]["rules"]["ip"]["exhausted"], true);
        assert_eq!(server.request_count(), 1);

        // A separate call uses a new client but still observes the search call's shared rate-limit state.
        let fetch_args = json!({
            "league": "Standard",
            "baseUrl": server.base_url,
            "queryId": "qx",
            "resultIds": ["a"]
        });
        let mut fetch_transport = transport_for_args(None, &fetch_args).unwrap();
        let error = fetch_listings_with(None, &fetch_args, fetch_transport.as_mut()).unwrap_err();
        assert_eq!(server.request_count(), 1);
        let detail = error.to_value();
        assert_eq!(detail["kind"], "rate_limited");
        assert_eq!(detail["status"], 429);
        assert_eq!(detail["blockedBeforeSend"], true);
        assert_eq!(detail["retryable"], true);
        assert!(detail["retryAfter"].as_u64().unwrap() >= 1);
        assert!(detail["retryAt"].as_u64().unwrap() > now_secs().saturating_sub(1));
        assert_eq!(detail["resume"]["queryId"], "qx");
        assert_eq!(detail["resume"]["remainingIds"], json!(["a"]));
        let public = error.into_public_string();
        assert!(public.contains("\"status\":429"), "{public}");
        assert!(public.contains("\"rateLimited\":true"), "{public}");

        // Concurrent fetch calls with independent clients share the remaining one-slot budget.
        reset_rate_limit_state();
        let server = LocalServer::start(vec![
            json_test_response(
                200,
                &[
                    ("x-rate-limit-rules", "Ip"),
                    ("x-rate-limit-ip", "2:10:60"),
                    ("x-rate-limit-ip-state", "1:10:10"),
                ],
                json!({ "id": "qc", "total": 1, "result": ["c"] }),
                0,
            ),
            json_test_response(
                200,
                &[
                    ("x-rate-limit-rules", "Ip"),
                    ("x-rate-limit-ip", "2:10:60"),
                    ("x-rate-limit-ip-state", "2:10:10"),
                ],
                json!({ "result": [listing_entry("c", "Concurrent Ring", Some(5.0))] }),
                350,
            ),
        ]);
        let search_args = json!({
            "league": "Standard",
            "baseUrl": server.base_url,
            "query": { "status": { "option": "online" }, "stats": [{ "type": "and", "filters": [] }] }
        });
        let mut transport = transport_for_args(None, &search_args).unwrap();
        let search = search_trade_with(&search_args, transport.as_mut()).unwrap();
        assert_eq!(search["queryId"], "qc");
        let fetch_args = json!({
            "league": "Standard",
            "baseUrl": server.base_url,
            "queryId": "qc",
            "resultIds": ["c"],
            "page": 1,
            "pageSize": 1
        });
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(2));
        let mut handles = Vec::new();
        for _ in 0..2 {
            let args = fetch_args.clone();
            let barrier = barrier.clone();
            handles.push(std::thread::spawn(move || {
                barrier.wait();
                let mut transport = transport_for_args(None, &args).unwrap();
                fetch_listings_with(None, &args, transport.as_mut())
            }));
        }
        let results: Vec<Result<Value, MarketError>> = handles.into_iter().map(|handle| handle.join().unwrap()).collect();
        let ok_results: Vec<&Value> = results.iter().filter_map(|result| result.as_ref().ok()).collect();
        let errors: Vec<&MarketError> = results.iter().filter_map(|result| result.as_ref().err()).collect();
        assert_eq!(ok_results.len(), 1, "{:?}", results.iter().map(|result| match result { Ok(value) => format!("ok {}", value["fetched"]), Err(error) => format!("err {error}") }).collect::<Vec<_>>());
        assert_eq!(errors.len(), 1);
        assert_eq!(server.request_count(), 2, "search plus exactly one in-flight fetch; the concurrent call was blocked before sending");
        assert_eq!(ok_results[0]["fetched"], 1);
        assert_eq!(ok_results[0]["rows"][0]["name"], "Concurrent Ring");
        let detail = errors[0].to_value();
        assert_eq!(detail["kind"], "rate_limited");
        assert_eq!(detail["status"], 429);
        assert_eq!(detail["blockedBeforeSend"], true);
        assert!(detail["retryAfter"].as_u64().unwrap() >= 1);
    }

    #[test]
    fn offline_pasted_and_cached_prices_stay_usable_with_credentials_supplied() {
        let secret = "offline-secret-token";
        let args = json!({
            "pasted": {
                "prices": [
                    { "name": "Divine Orb", "amount": 1, "currency": "divine", "observedAt": 123, "source": "snapshot-a" },
                    { "name": "Mystery Item", "unpriced": true }
                ],
                "rates": [
                    { "from": "divine", "to": "exalted", "rate": 200, "observedAt": 120, "source": "snapshot-a" }
                ]
            },
            "convertTo": "exalted",
            "auth": { "type": "bearer", "token": secret },
            "live": true,
            "sourceUrl": "https://poe.ninja/should-not-be-called"
        });
        let mut transport = scripted_responses_from_args(&args).unwrap().map(ScriptedHttp::new).unwrap();
        let answer = market_prices_with(&args, &mut transport).unwrap();
        assert_eq!(answer["source"], "pasted");
        assert_eq!(answer["cacheUsed"], false);
        assert_eq!(answer["prices"][0]["observedAt"], 123);
        assert_eq!(answer["prices"][0]["source"], "snapshot-a");
        assert_eq!(answer["prices"][0]["converted"]["amount"], 200);
        assert_eq!(answer["prices"][0]["converted"]["observedRate"]["observedAt"], 120);
        assert_eq!(answer["prices"][0]["converted"]["observedRate"]["source"], "snapshot-a");
        assert_eq!(answer["prices"][1]["unpriced"], true);
        assert_eq!(answer["prices"][1]["priceKnown"], false);
        assert_eq!(answer["unpriced"], json!(["Mystery Item"]));
        assert_eq!(transport.requests.len(), 0);
        let serialized = serde_json::to_string(&answer).unwrap();
        assert!(!serialized.contains(secret));

        let cached_args = json!({
            "cache": {
                "prices": [{ "name": "Exalted Orb", "amount": 2, "currency": "exalted", "source": "disk-cache" }],
                "timestamp": 1000
            },
            "auth": { "type": "bearer", "token": secret }
        });
        let mut transport = ScriptedHttp::new(Vec::new());
        let cached = market_prices_with(&cached_args, &mut transport).unwrap();
        assert_eq!(cached["cacheUsed"], true);
        assert_eq!(cached["source"], "cache");
        assert_eq!(cached["prices"][0]["observedAt"], 1000);
        assert_eq!(cached["prices"][0]["source"], "disk-cache");
        assert!(!serde_json::to_string(&cached).unwrap().contains(secret));
        assert_eq!(transport.requests.len(), 0);
    }


    #[test]
    fn poe_ninja_legacy_overview_adapters_parse_currency_and_item_overviews() {
        let currency_fixture = json!({
            "currencyDetails": [
                { "id": "divine", "name": "Divine Orb", "tradeId": "divine" }
            ],
            "lines": [
                { "currencyTypeName": "Divine Orb", "detailsId": "divine-orb", "chaosEquivalent": 150,
                  "pay": { "value": 0.0067 }, "receive": { "value": 0.0064 } },
                { "currencyTypeName": "Mystery Orb", "detailsId": "mystery-orb" }
            ]
        });
        let mut transport = ScriptedHttp::new(vec![to_http_response(json_test_response(200, &[], currency_fixture, 0))]);
        let answer = market_prices_with(
            &json!({ "source": "poe.ninja:currencyoverview", "league": "Standard", "verifyLeague": false }),
            &mut transport,
        )
        .unwrap();
        assert_eq!(answer["schema"], "poe.ninja.currencyoverview.v1");
        assert!(transport.requests[0].1.contains("/api/economy/current/currencyoverview?league=Standard&type=Currency"));
        let rows = answer["prices"].as_array().unwrap();
        let divine = rows.iter().find(|row| row["name"] == "Divine Orb").unwrap();
        assert_eq!(divine["evidence"], "poe.ninja.currencyoverview");
        assert_eq!(divine["priceType"], "currencyoverview");
        assert_eq!(divine["currency"], "chaos");
        assert_eq!(divine["amount"], 150);
        assert_eq!(divine["pay"]["value"], 0.0067);
        let mystery = rows.iter().find(|row| row["name"] == "Mystery Orb").unwrap();
        assert_eq!(mystery["unpriced"], true);

        let item_fixture = json!({
            "lines": [
                { "name": "Mageblood", "baseType": "Heavy Belt", "chaosValue": 50000, "divineValue": 250,
                  "count": 5, "detailsId": "mageblood", "variant": "Standard" }
            ]
        });
        let mut transport = ScriptedHttp::new(vec![to_http_response(json_test_response(200, &[], item_fixture, 0))]);
        let answer = market_prices_with(
            &json!({ "source": "poe.ninja", "endpoint": "itemoverview", "league": "Standard", "type": "UniqueWeapons", "verifyLeague": false }),
            &mut transport,
        )
        .unwrap();
        assert_eq!(answer["schema"], "poe.ninja.itemoverview.v1");
        assert!(transport.requests[0].1.contains("/api/economy/current/itemoverview?league=Standard&type=UniqueWeapons"));
        let row = &answer["prices"][0];
        assert_eq!(row["name"], "Mageblood");
        assert_eq!(row["baseType"], "Heavy Belt");
        assert_eq!(row["count"], 5);
        assert_eq!(row["amount"], 50000);
        assert_eq!(row["currency"], "chaos");
        assert_eq!(row["evidence"], "poe.ninja.itemoverview");
    }

    #[test]
    fn fetch_listings_orderbook_reports_observed_depth_at_each_price() {
        let mut a = listing_entry("a", "A", Some(2.0));
        let mut b = listing_entry("b", "B", Some(2.0));
        let mut c = listing_entry("c", "C", Some(2.0));
        let mut d = listing_entry("d", "D", Some(5.0));
        a["listing"]["price"] = json!({ "amount": 2, "currency": "exalted", "type": "~price" });
        b["listing"]["price"] = json!({ "amount": 2, "currency": "exalted", "type": "~price" });
        c["listing"]["price"] = json!({ "amount": 2, "currency": "exalted", "type": "~price" });
        d["listing"]["price"] = json!({ "amount": 5, "currency": "exalted", "type": "~price" });
        let response = json!({ "result": [a, b, c, d] });
        let mut transport = ScriptedHttp::new(vec![to_http_response(json_test_response(200, &[], response, 0))]);
        let args = json!({ "league": "Standard", "queryId": "q", "resultIds": ["a", "b", "c", "d"] });
        let answer = fetch_listings_with(None, &args, &mut transport).unwrap();
        assert_eq!(answer["fetched"], 4);
        assert_eq!(answer["orderbook"]["totalPriced"], 4);
        assert_eq!(answer["orderbook"]["totalUnpriced"], 0);
        assert_eq!(answer["orderbook"]["levelCount"], 2);
        let levels = answer["orderbook"]["levels"].as_array().unwrap();
        assert_eq!(levels[0]["amount"], 2);
        assert_eq!(levels[0]["depth"], 3);
        assert_eq!(levels[1]["amount"], 5);
        assert_eq!(levels[1]["depth"], 1);
        let rows = answer["rows"].as_array().unwrap();
        assert_eq!(rows[0]["depth"], 3);
        assert_eq!(rows[3]["depth"], 1);
    }

    #[test]
    fn rate_limit_state_and_oauth_token_rotation_round_trip_on_disk() {
        let path = std::env::temp_dir().join(format!("path-of-slop-rate-state-{}.json", std::process::id()));
        let mut coordinator = RateCoordinator::default();
        coordinator.hosts.insert(
            "https://www.pathofexile.com:443".to_string(),
            HostRateState {
                policy: Some("trade-search".to_string()),
                buckets: vec![CoordBucket {
                    rule: "ip".to_string(),
                    window: 60,
                    limit: Some(8),
                    used: 2,
                    remaining: Some(6),
                    reset_at: 12345,
                    penalty_timeout: 60,
                }],
                retry_at: Some(99999),
                pending: 0,
                last_rate: Some(json!({ "policy": "trade-search" })),
            },
        );
        save_rate_state_to(&path, &coordinator);
        let loaded = load_rate_state_from(&path).expect("persisted rate state loads");
        let host = loaded.hosts.get("https://www.pathofexile.com:443").unwrap();
        assert_eq!(host.policy.as_deref(), Some("trade-search"));
        assert_eq!(host.retry_at, Some(99999));
        assert_eq!(host.buckets[0].remaining, Some(6));
        let _ = std::fs::remove_file(&path);

        let xml = r#"<PathOfBuilding2><Accounts lastToken="old" lastRefreshToken="old-refresh" tokenExpiry="100" /></PathOfBuilding2>"#;
        let rotated = update_saved_login_xml(xml, "new-access", Some("new-refresh"), 9999);
        assert!(rotated.contains("lastToken=\"new-access\""));
        assert!(rotated.contains("lastRefreshToken=\"new-refresh\""));
        assert!(rotated.contains("tokenExpiry=\"9999\""));
        let parsed = parse_saved_poe_login(&rotated, 9000).unwrap();
        assert_eq!(parsed.token, "new-access");
        assert_eq!(parsed.refresh_token.as_deref(), Some("new-refresh"));
        assert!(!parsed.expired);
    }

    #[test]
    fn shared_rate_state_coordinates_live_reservations_and_retry_state() {
        let path = temp_rate_state_path("shared-rate-state");
        let now = now_secs();
        let host_key = "https://www.pathofexile.com:443";
        let mut seed = RateCoordinator::default();
        seed.hosts.insert(
            host_key.to_string(),
            HostRateState {
                policy: Some("trade-search".to_string()),
                buckets: vec![CoordBucket {
                    rule: "ip".to_string(),
                    window: 60,
                    limit: Some(2),
                    used: 0,
                    remaining: Some(2),
                    reset_at: now.saturating_add(60),
                    penalty_timeout: 60,
                }],
                retry_at: None,
                pending: 0,
                last_rate: Some(json!({ "policy": "trade-search" })),
            },
        );
        assert!(save_rate_state_to(&path, &seed));

        let mut first = RateCoordinator::default();
        let mut second = RateCoordinator::default();
        let one = first
            .acquire_at(host_key, Some(&path))
            .expect("first coordinator reserves a slot");
        let two = second
            .acquire_at(host_key, Some(&path))
            .expect("second coordinator sees the first reservation and takes the remaining slot");
        let blocked = first
            .acquire_at(host_key, Some(&path))
            .expect_err("third in-flight request is blocked across coordinators");
        let detail = blocked.to_value();
        assert_eq!(detail["kind"], "rate_limited");
        assert_eq!(detail["status"], 429);
        assert_eq!(detail["blockedBeforeSend"], true);
        assert_eq!(
            load_rate_state_from(&path).unwrap().pending.get(host_key).map(Vec::len),
            Some(2)
        );

        first.release_at(one, Some(&path));
        let three = first
            .acquire_at(host_key, Some(&path))
            .expect("releasing one reservation frees the slot in the shared file");
        first.release_at(three, Some(&path));

        let response_headers = headers(&[
            ("x-rate-limit-policy", "trade-search-request-limit"),
            ("x-rate-limit-rules", "Ip"),
            ("x-rate-limit-ip", "2:60:60"),
            ("x-rate-limit-ip-state", "2:60:60"),
            ("retry-after", "30"),
        ]);
        let recorded_now = now_secs();
        second.record_at(host_key, two, &response_headers, 429, recorded_now, Some(&path));

        let disk = load_rate_state_from(&path).expect("shared state saved");
        let host = disk.hosts.get(host_key).expect("host state kept");
        assert_eq!(host.policy.as_deref(), Some("trade-search-request-limit"));
        assert!(host.retry_at.unwrap_or(0) > recorded_now);
        let bucket = host
            .buckets
            .iter()
            .find(|bucket| bucket.rule == "ip" && bucket.window == 60)
            .expect("penalty bucket kept");
        assert_eq!(bucket.remaining, Some(0));
        assert_eq!(bucket.penalty_timeout, 60);
        assert_eq!(disk.pending.get(host_key).map(Vec::len).unwrap_or(0), 0);

        let mut fresh = RateCoordinator::default();
        let error = fresh
            .acquire_at(host_key, Some(&path))
            .expect_err("fresh coordinator observes the shared retry window");
        let detail = error.to_value();
        assert_eq!(detail["kind"], "rate_limited");
        assert_eq!(detail["status"], 429);
        assert_eq!(detail["blockedBeforeSend"], true);
        assert_eq!(detail["retryAt"], json!(host.retry_at));
        assert_eq!(detail["rateLimit"]["policy"], "trade-search-request-limit");
        assert_eq!(detail["rateLimit"]["rules"]["ip"]["exhausted"], true);
        cleanup_rate_state(&path);
    }

    #[test]
    fn shared_rate_state_serializes_concurrent_coordinators_and_prunes_abandoned_reservations() {
        let path = temp_rate_state_path("concurrent-rate-state");
        let now = now_secs();
        let host_key = "https://poe.ninja:443";
        let mut seed = RateCoordinator::default();
        seed.hosts.insert(
            host_key.to_string(),
            HostRateState {
                policy: None,
                buckets: vec![CoordBucket {
                    rule: "ip".to_string(),
                    window: 60,
                    limit: Some(1),
                    used: 0,
                    remaining: Some(1),
                    reset_at: now.saturating_add(60),
                    penalty_timeout: 0,
                }],
                retry_at: None,
                pending: 0,
                last_rate: None,
            },
        );
        assert!(save_rate_state_to(&path, &seed));

        let barrier = std::sync::Arc::new(std::sync::Barrier::new(2));
        let mut handles = Vec::new();
        for _ in 0..2 {
            let path = path.clone();
            let barrier = barrier.clone();
            handles.push(std::thread::spawn(move || {
                let mut coordinator = RateCoordinator::default();
                barrier.wait();
                coordinator.acquire_at(host_key, Some(&path))
            }));
        }
        let results: Vec<Result<RateReservation, MarketError>> = handles
            .into_iter()
            .map(|handle| handle.join().unwrap())
            .collect();
        assert_eq!(results.iter().filter(|result| result.is_ok()).count(), 1);
        assert_eq!(results.iter().filter(|result| result.is_err()).count(), 1);
        assert_eq!(
            load_rate_state_from(&path).unwrap().pending.get(host_key).map(Vec::len),
            Some(1)
        );
        cleanup_rate_state(&path);

        let stale_path = temp_rate_state_path("stale-rate-state");
        let stale_now = now_secs();
        let mut stale = seed;
        stale.pending.insert(
            host_key.to_string(),
            vec![PendingReservation {
                id: 7,
                acquired_at: stale_now.saturating_sub(RATE_RESERVATION_TTL_SECS + 1),
            }],
        );
        assert!(save_rate_state_to(&stale_path, &stale));
        let mut recovered = RateCoordinator::default();
        let reservation = recovered
            .acquire_at(host_key, Some(&stale_path))
            .expect("abandoned reservation is pruned instead of blocking forever");
        let saved = load_rate_state_from(&stale_path).unwrap();
        let pending = saved.pending.get(host_key).expect("new reservation persisted");
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].id, reservation.id);
        cleanup_rate_state(&stale_path);
    }

    #[test]
    fn saved_login_persistence_replaces_safely_and_surfaces_failures() {
        let dir = std::env::temp_dir().join(format!("path-of-slop-saved-login-{}", std::process::id()));
        let settings_dir = dir.join("Path of Building (PoE2)");
        std::fs::create_dir_all(&settings_dir).unwrap();
        let settings = settings_dir.join("Settings.xml");
        std::fs::write(
            &settings,
            r#"<PathOfBuilding2><Accounts lastToken="old" lastRefreshToken="old-refresh" tokenExpiry="100" /></PathOfBuilding2>"#,
        )
        .unwrap();
        persist_saved_login(&settings, "new-access", Some("new-refresh"), 9999).unwrap();
        let saved = std::fs::read_to_string(&settings).unwrap();
        assert!(saved.contains("lastToken=\"new-access\""));
        assert!(saved.contains("lastRefreshToken=\"new-refresh\""));
        assert!(saved.contains("tokenExpiry=\"9999\""));

        let before = std::fs::read_to_string(&settings).unwrap();
        let error = replace_file_with(&settings, "damaged", &mut |_, _| {
            Err(std::io::Error::new(std::io::ErrorKind::Other, "disk full"))
        })
        .unwrap_err();
        assert!(error.contains("disk full") || error.contains("can't save"));
        assert_eq!(std::fs::read_to_string(&settings).unwrap(), before);

        let missing = settings_dir.join("Missing.xml");
        let error = persist_saved_login(&missing, "access", None, 1).unwrap_err();
        assert!(error.contains("can't read"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn expired_saved_login_with_refresh_token_is_accepted_for_refresh() {
        let dir = std::env::temp_dir().join(format!("path-of-slop-market-login-{}", std::process::id()));
        let settings = dir.join("Path of Building (PoE2)").join("Settings.xml");
        std::fs::create_dir_all(settings.parent().unwrap()).unwrap();
        let now = now_secs();
        std::fs::write(
            &settings,
            format!(
                r#"<PathOfBuilding2><Accounts lastToken="expired-access" lastRefreshToken="refresh-token" tokenExpiry="{}" /></PathOfBuilding2>"#,
                now.saturating_sub(120)
            ),
        )
        .unwrap();
        struct TestHost { documents: Option<PathBuf> }
        impl MarketHost for TestHost {
            fn documents_dir(&self) -> Option<PathBuf> { self.documents.clone() }
            fn pob_root(&self) -> Option<PathBuf> { None }
            fn ask_engine(&self, _request: &Value) -> Result<Value, String> { Err("no engine".to_string()) }
            fn build_request(&self, _request: &Value) -> Result<Value, String> { Err("no engine".to_string()) }
        }
        let shared = TestHost { documents: Some(dir.clone()) };
        let config = build_auth(Some(&shared), &json!({ "auth": "account" })).expect("expired login with refresh token can refresh");
        assert_eq!(config.saved_poe_token.as_deref(), Some("expired-access"));
        assert_eq!(config.saved_poe_refresh.as_deref(), Some("refresh-token"));
        assert!(config.saved_poe_needs_refresh);
        assert_eq!(config.summary["savedLoginExpired"], true);
        assert_eq!(config.summary["savedLoginRefreshAvailable"], true);

        std::fs::write(
            &settings,
            format!(
                r#"<PathOfBuilding2><Accounts lastToken="expired-access" tokenExpiry="{}" /></PathOfBuilding2>"#,
                now.saturating_sub(120)
            ),
        )
        .unwrap();
        let error = build_auth(Some(&shared), &json!({ "auth": "account" })).unwrap_err();
        assert_eq!(error.kind, "authentication_required");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
