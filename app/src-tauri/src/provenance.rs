//! Executing artifact provenance: the app's own binary and the Lua/data checkout that actually ran.
//!
//! Unknown is not clean. Missing dirty state, unreadable sources or an unreadable host executable are
//! reported as explicit unknown values instead of being coerced to `false` or omitted. Baseline
//! provenance (for example a stored snapshot) is kept separate from the executing identity.

use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::fs::File;
use std::io::Read;
use std::path::Path;
use std::sync::OnceLock;

/// The fork version compiled into the executing app.
pub const FORK_VERSION: &str = env!("CARGO_PKG_VERSION");
/// The fork revision compiled into the executing app (see `build.rs`).
pub const FORK_REVISION: &str = env!("PATH_OF_SLOP_GIT_REVISION");
/// Version of the provenance JSON schema.
pub const PROVENANCE_SCHEMA_VERSION: u32 = 1;

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(out, "{byte:02x}");
    }
    out
}

/// JSON with object keys sorted recursively, so a manifest's digest never depends on map iteration order.
fn canonical_json(value: &Value) -> String {
    match value {
        Value::Null => "null".to_string(),
        Value::Bool(value) => if *value { "true" } else { "false" }.to_string(),
        Value::Number(value) => value.to_string(),
        Value::String(value) => serde_json::to_string(value).unwrap_or_else(|_| "\"\"".to_string()),
        Value::Array(items) => {
            let parts: Vec<String> = items.iter().map(canonical_json).collect();
            format!("[{}]", parts.join(","))
        }
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            let parts: Vec<String> = keys
                .into_iter()
                .map(|key| format!("{}:{}", serde_json::to_string(key).unwrap_or_else(|_| "\"\"".to_string()), canonical_json(&map[key])))
                .collect();
            format!("{{{}}}", parts.join(","))
        }
    }
}

fn build_identity() -> Value {
    json!({
        "profile": if cfg!(debug_assertions) { "debug" } else { "release" },
        "debugAssertions": cfg!(debug_assertions),
        "package": env!("CARGO_PKG_NAME"),
        "version": env!("CARGO_PKG_VERSION"),
        "forkVersion": FORK_VERSION,
        "forkRevision": FORK_REVISION,
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
    })
}

fn unknown_host(path: Option<&str>, error: String) -> Value {
    let build = build_identity();
    let executable = json!({
        "path": path,
        "resolvedPath": Value::Null,
        "size": Value::Null,
        "sha256": Value::Null,
        "known": false,
        "error": error,
    });
    let manifest = json!({
        "schemaVersion": PROVENANCE_SCHEMA_VERSION,
        "kind": "host",
        "executable": executable,
        "build": build,
    });
    json!({
        "schemaVersion": PROVENANCE_SCHEMA_VERSION,
        "kind": "host",
        "known": false,
        "identityKnown": false,
        "status": "unknown",
        "unknown": true,
        "executable": executable,
        "build": build,
        "manifest": manifest,
        "digest": Value::Null,
        "unknownReason": format!("host executable could not be read: {error}"),
    })
}

/// Host artifact identity for one executable path. Never guesses: a missing, unreadable or directory path
/// produces an explicit unknown identity with no digest.
pub fn host_artifacts_for(exe: &Path) -> Value {
    let path = exe.to_string_lossy().into_owned();
    let resolved = std::fs::canonicalize(exe).ok().map(|path| path.to_string_lossy().into_owned());
    let mut file = match File::open(exe) {
        Ok(file) => file,
        Err(error) => return unknown_host(Some(&path), format!("{error}")),
    };
    let mut hasher = Sha256::new();
    let mut buffer = [0u8; 64 * 1024];
    let mut size = 0u64;
    loop {
        match file.read(&mut buffer) {
            Ok(0) => break,
            Ok(read) => {
                hasher.update(&buffer[..read]);
                size += read as u64;
            }
            Err(error) => return unknown_host(Some(&path), format!("{error}")),
        }
    }
    let digest = hasher.finalize();
    let mut sha = String::with_capacity(64);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(sha, "{byte:02x}");
    }
    let build = build_identity();
    let executable = json!({
        "path": path,
        "resolvedPath": resolved,
        "size": size,
        "sha256": sha,
        "known": true,
        "error": Value::Null,
    });
    let manifest = json!({
        "schemaVersion": PROVENANCE_SCHEMA_VERSION,
        "kind": "host",
        "executable": executable,
        "build": build,
    });
    let digest = sha256_hex(canonical_json(&manifest).as_bytes());
    json!({
        "schemaVersion": PROVENANCE_SCHEMA_VERSION,
        "kind": "host",
        "known": true,
        "identityKnown": true,
        "status": "known",
        "unknown": false,
        "executable": executable,
        "build": build,
        "manifest": manifest,
        "digest": digest,
        "unknownReason": Value::Null,
    })
}

static HOST_ARTIFACTS: OnceLock<Value> = OnceLock::new();

/// Host artifact identity of the currently executing program, hashed once per process.
pub fn host_artifacts() -> Value {
    HOST_ARTIFACTS
        .get_or_init(|| match std::env::current_exe() {
            Ok(exe) => host_artifacts_for(&exe),
            Err(error) => unknown_host(None, format!("can't find this program's own executable path: {error}")),
        })
        .clone()
}

/// Deterministic digest of the executing host artifact manifest, or None when the executable is unknown.
pub fn host_artifact_digest() -> Option<String> {
    host_artifacts().get("digest").and_then(Value::as_str).map(str::to_string)
}

fn non_empty_string(value: Option<&Value>) -> Option<String> {
    value.and_then(Value::as_str).map(str::trim).filter(|text| !text.is_empty()).map(str::to_string)
}

fn scalar_value(value: Option<&Value>) -> Value {
    match value {
        Some(Value::String(text)) if !text.trim().is_empty() => Value::String(text.trim().to_string()),
        Some(Value::Number(number)) => Value::String(number.to_string()),
        _ => Value::Null,
    }
}

fn string_from_layers(layers: &[Option<&Value>], keys: &[&str]) -> Option<String> {
    for layer in layers.iter().flatten() {
        for key in keys {
            if let Some(value) = non_empty_string(layer.get(*key)) {
                return Some(value);
            }
        }
    }
    None
}

fn value_from_layers(layers: &[Option<&Value>], keys: &[&str]) -> Value {
    for layer in layers.iter().flatten() {
        for key in keys {
            match layer.get(*key) {
                Some(Value::Null) | None => {}
                Some(value) => return value.clone(),
            }
        }
    }
    Value::Null
}

fn bool_from_layers(layers: &[Option<&Value>], keys: &[&str]) -> Option<bool> {
    for layer in layers.iter().flatten() {
        for key in keys {
            if let Some(value) = layer.get(*key).and_then(Value::as_bool) {
                return Some(value);
            }
        }
    }
    None
}

fn dirty_contents_known_for(
    state: &DirtyState,
    explicit: Option<bool>,
    complete: Option<bool>,
    content_digest: Option<&String>,
    dirty_digest: Option<&String>,
    artifact_digest: Option<&String>,
    artifacts_known: Option<bool>,
) -> bool {
    match state {
        DirtyState::Clean => true,
        DirtyState::Dirty => {
            if explicit == Some(false) || complete == Some(false) {
                return false;
            }
            if explicit == Some(true) {
                return true;
            }
            content_digest.is_some()
                || dirty_digest.is_some()
                || (artifact_digest.is_some() && artifacts_known.unwrap_or(true))
        }
        DirtyState::Unknown => false,
    }
}

#[derive(Clone, Debug, PartialEq)]
enum DirtyState {
    Clean,
    Dirty,
    Unknown,
}

impl DirtyState {
    fn as_str(&self) -> &'static str {
        match self {
            DirtyState::Clean => "clean",
            DirtyState::Dirty => "dirty",
            DirtyState::Unknown => "unknown",
        }
    }
}

fn determine_dirty_state(caps: &Value, checkout: Option<&Value>, provenance: Option<&Value>) -> DirtyState {
    let layers = [checkout, provenance];
    let mut known_flags = Vec::new();
    if let Some(known) = caps.get("luaDirtyKnown").and_then(Value::as_bool) {
        known_flags.push(known);
    }
    for layer in layers.iter().flatten() {
        if let Some(known) = layer.get("dirtyKnown").and_then(Value::as_bool) {
            known_flags.push(known);
        }
    }
    if known_flags.iter().any(|known| !known) {
        return DirtyState::Unknown;
    }
    let raw = std::iter::once(caps.get("luaDirty"))
        .chain(layers.iter().map(|layer| layer.and_then(|value| value.get("dirty"))))
        .flatten()
        .next()
        .cloned();
    let status_raw = string_from_layers(&[Some(caps), checkout, provenance], &["dirtyStatus", "status"]);
    if matches!(raw, Some(Value::String(ref text)) if text.eq_ignore_ascii_case("unknown"))
        || status_raw.as_deref().is_some_and(|status| status.eq_ignore_ascii_case("unknown"))
    {
        return DirtyState::Unknown;
    }
    match raw {
        Some(Value::Bool(true)) => return DirtyState::Dirty,
        Some(Value::Bool(false)) => return DirtyState::Clean,
        Some(Value::String(ref text)) if text.eq_ignore_ascii_case("dirty") => return DirtyState::Dirty,
        Some(Value::String(ref text)) if text.eq_ignore_ascii_case("clean") => return DirtyState::Clean,
        _ => {}
    }
    match status_raw.as_deref() {
        Some(status) if status.eq_ignore_ascii_case("dirty") => DirtyState::Dirty,
        Some(status) if status.eq_ignore_ascii_case("clean") => DirtyState::Clean,
        _ => DirtyState::Unknown,
    }
}

/// The executing engine's identity plus the host artifact identity, as stored on snapshots,
/// experiments, comparison records and capabilities.
#[derive(Clone, Debug, PartialEq)]
pub struct VersionIdentity {
    pub engine_version: Value,
    pub game_version: Value,
    pub data_revision: Value,
    pub lua_revision: Option<String>,
    pub lua_short_revision: Option<String>,
    pub lua_dirty: Value,
    pub lua_dirty_known: bool,
    pub dirty_status: String,
    pub clean: bool,
    pub unknown: bool,
    pub identity_known: bool,
    pub dirty_contents_known: bool,
    pub unknown_reason: Option<String>,
    pub lua_checkout: Value,
    pub lua_content_digest: Option<String>,
    pub lua_dirty_digest: Option<String>,
    pub lua_diff_digest: Option<String>,
    pub lua_artifact_digest: Option<String>,
    pub lua_artifact_manifest: Value,
    pub lua_dirty_files: Value,
    pub lua_dirty_file_digests: Value,
    pub lua_provenance: Value,
    pub fork_version: String,
    pub fork_revision: String,
    pub host_artifacts: Value,
    pub host_artifact_digest: Option<String>,
}

impl Default for VersionIdentity {
    fn default() -> Self {
        Self::from_capabilities(&json!({}))
    }
}

impl VersionIdentity {
    /// Parses an engine `capabilities` answer (either the whole answer or its fields) and combines it
    /// with the host artifact identity of this process. Missing dirty information stays `"unknown"`.
    pub fn from_capabilities(caps: &Value) -> Self {
        let checkout = caps.get("luaCheckout").filter(|value| value.is_object());
        let provenance = caps.get("provenance").filter(|value| value.is_object());
        let layers = [Some(caps), checkout, provenance];

        let engine_version = scalar_value(
            caps.get("engineVersion")
                .or_else(|| caps.get("version"))
                .or_else(|| caps.get("engine").and_then(|engine| engine.get("version"))),
        );
        let game_version = scalar_value(caps.get("gameVersion").or_else(|| caps.get("gameDataVersion")));
        let data_revision = scalar_value(caps.get("dataRevision").or_else(|| caps.get("dataVersion")));
        let lua_revision = string_from_layers(&layers, &["luaRevision", "revision"]);
        let lua_short_revision = string_from_layers(&[checkout, Some(caps)], &["shortRevision"]);
        let state = determine_dirty_state(caps, checkout, provenance);

        let lua_content_digest = string_from_layers(
            &layers,
            &["luaContentDigest", "contentDigest"],
        );
        let lua_dirty_digest = string_from_layers(&layers, &["luaDirtyDigest", "dirtyDigest"]);
        let lua_diff_digest = string_from_layers(&layers, &["luaDiffDigest", "diffDigest"]);
        let lua_artifact_digest = string_from_layers(
            &layers,
            &["luaArtifactDigest", "artifactDigest"],
        );
        let lua_artifact_manifest = value_from_layers(&layers, &["luaArtifactManifest", "artifactManifest"]);
        let lua_dirty_files = value_from_layers(
            &layers,
            &["dirtyFiles", "luaDirtyFiles"],
        );
        let lua_dirty_file_digests = value_from_layers(
            &layers,
            &["dirtyFileDigests", "luaDirtyFileDigests"],
        );
        let lua_dirty_complete = bool_from_layers(&layers, &["luaDirtyComplete", "dirtyComplete"]);
        let lua_artifacts_known = bool_from_layers(&layers, &["luaArtifactsKnown", "artifactsKnown"]);

        let dirty_known = state != DirtyState::Unknown;
        let lua_dirty = match state {
            DirtyState::Clean => json!(false),
            DirtyState::Dirty => json!(true),
            DirtyState::Unknown => json!("unknown"),
        };
        let clean = state == DirtyState::Clean;
        let unknown = state == DirtyState::Unknown;
        let explicit_dirty_contents_known = bool_from_layers(
            &layers,
            &["luaDirtyContentsKnown", "dirtyContentsKnown"],
        );
        let dirty_contents_known = dirty_contents_known_for(
            &state,
            explicit_dirty_contents_known,
            lua_dirty_complete,
            lua_content_digest.as_ref(),
            lua_dirty_digest.as_ref(),
            lua_artifact_digest.as_ref(),
            lua_artifacts_known,
        );
        let explicit_identity_known = checkout
            .and_then(|value| value.get("identityKnown"))
            .and_then(Value::as_bool)
            .or_else(|| provenance.and_then(|value| value.get("identityKnown")).and_then(Value::as_bool));
        let has_digest = lua_content_digest.is_some()
            || lua_dirty_digest.is_some()
            || lua_diff_digest.is_some()
            || lua_artifact_digest.is_some();
        let identity_known = explicit_identity_known.unwrap_or(false)
            || has_digest
            || (!unknown && (lua_revision.is_some() || !engine_version.is_null()));

        let unknown_reason = if unknown {
            Some(
                string_from_layers(&[Some(caps), checkout, provenance], &["unknownReason"])
                    .unwrap_or_else(|| {
                        "executing checkout revision/dirty state is unavailable (missing Git, packaged build or unreadable checkout); unknown is not clean".to_string()
                    }),
            )
        } else if state == DirtyState::Dirty && !dirty_contents_known {
            let reason = string_from_layers(&layers, &["unknownReason"]);
            Some(match reason {
                Some(reason) => format!(
                    "dirty checkout has no content digest; dirty filenames alone do not identify the modified contents that ran ({reason})"
                ),
                None => "dirty checkout has no content digest; dirty filenames alone do not identify the modified contents that ran".to_string(),
            })
        } else {
            None
        };

        let fork_object = caps.get("fork").filter(|fork| fork.is_object());
        let fork_version = non_empty_string(caps.get("forkVersion"))
            .or_else(|| fork_object.and_then(|fork| non_empty_string(fork.get("version"))))
            .unwrap_or_else(|| FORK_VERSION.to_string());
        let fork_revision = non_empty_string(caps.get("forkRevision"))
            .or_else(|| fork_object.and_then(|fork| non_empty_string(fork.get("revision"))))
            .unwrap_or_else(|| FORK_REVISION.to_string());

        // The host artifact identity is the current process's own executable unless the supplied capabilities
        // already carry a known host manifest/digest (for example merged scratch-engine info or stored records).
        let provided_host = caps
            .get("hostArtifacts")
            .filter(|value| value.is_object() && value.get("known").and_then(Value::as_bool) == Some(true))
            .cloned();
        let host_artifacts = provided_host.unwrap_or_else(host_artifacts);
        let host_artifact_digest = non_empty_string(caps.get("hostArtifactDigest"))
            .or_else(|| non_empty_string(host_artifacts.get("digest")));
        let lua_provenance = provenance.cloned().unwrap_or(Value::Null);

        VersionIdentity {
            engine_version,
            game_version,
            data_revision,
            lua_revision,
            lua_short_revision,
            lua_dirty,
            lua_dirty_known: dirty_known,
            dirty_status: state.as_str().to_string(),
            clean,
            unknown,
            identity_known,
            dirty_contents_known,
            unknown_reason,
            lua_checkout: checkout.cloned().unwrap_or(Value::Null),
            lua_content_digest,
            lua_dirty_digest,
            lua_diff_digest,
            lua_artifact_digest,
            lua_artifact_manifest,
            lua_dirty_files,
            lua_dirty_file_digests,
            lua_provenance,
            fork_version,
            fork_revision,
            host_artifacts,
            host_artifact_digest,
        }
    }

    /// Parses a stored identity (record fields produced by [`VersionIdentity::to_json`] or a snapshot/experiment
    /// record) without consulting the current host process. Records written before provenance fields existed are
    /// kept unknown and not clean: missing `luaDirtyKnown`/`clean`/`unknown` fields never imply a known/clean run.
    pub fn from_stored_json(value: &Value) -> Self {
        let checkout = value.get("luaCheckout").filter(|value| value.is_object());
        let stored_provenance = value.get("provenance").filter(|value| value.is_object());
        let layers = [Some(value), checkout, stored_provenance];

        let engine_version = scalar_value(
            value
                .get("engineVersion")
                .or_else(|| value.get("version"))
                .or_else(|| value.get("engine").and_then(|engine| engine.get("version"))),
        );
        let game_version = scalar_value(value.get("gameVersion").or_else(|| value.get("gameDataVersion")));
        let data_revision = scalar_value(value.get("dataRevision").or_else(|| value.get("dataVersion")));
        let lua_revision = string_from_layers(&layers, &["luaRevision", "revision"]);
        let lua_short_revision = string_from_layers(&[checkout, Some(value), stored_provenance], &["shortRevision"]);
        let explicit_known = value.get("luaDirtyKnown").and_then(Value::as_bool).unwrap_or(false);
        let state = match value.get("luaDirtyKnown").and_then(Value::as_bool) {
            Some(true) => determine_dirty_state(value, checkout, stored_provenance),
            Some(false) | None => DirtyState::Unknown,
        };
        let lua_dirty = match state {
            DirtyState::Clean => json!(false),
            DirtyState::Dirty => json!(true),
            DirtyState::Unknown => json!("unknown"),
        };
        let clean = value.get("clean").and_then(Value::as_bool).unwrap_or(explicit_known && state == DirtyState::Clean);
        let unknown = value.get("unknown").and_then(Value::as_bool).unwrap_or(!explicit_known || state == DirtyState::Unknown);
        let identity_known = value.get("identityKnown").and_then(Value::as_bool).unwrap_or(false);
        let lua_content_digest = string_from_layers(&layers, &["luaContentDigest", "contentDigest"]);
        let lua_dirty_digest = string_from_layers(&layers, &["luaDirtyDigest", "dirtyDigest"]);
        let lua_diff_digest = string_from_layers(&layers, &["luaDiffDigest", "diffDigest"]);
        let lua_artifact_digest = string_from_layers(&layers, &["luaArtifactDigest", "artifactDigest"]);
        let lua_artifact_manifest = value_from_layers(&layers, &["luaArtifactManifest", "artifactManifest"]);
        let lua_dirty_files = value_from_layers(&layers, &["luaDirtyFiles", "dirtyFiles"]);
        let lua_dirty_file_digests = value_from_layers(&layers, &["luaDirtyFileDigests", "dirtyFileDigests"]);
        let lua_dirty_complete = bool_from_layers(&layers, &["luaDirtyComplete", "dirtyComplete"]);
        let lua_artifacts_known = bool_from_layers(&layers, &["luaArtifactsKnown", "artifactsKnown"]);
        let explicit_dirty_contents_known = bool_from_layers(&layers, &["luaDirtyContentsKnown", "dirtyContentsKnown"]);
        let dirty_contents_known = dirty_contents_known_for(
            &state,
            explicit_dirty_contents_known,
            lua_dirty_complete,
            lua_content_digest.as_ref(),
            lua_dirty_digest.as_ref(),
            lua_artifact_digest.as_ref(),
            lua_artifacts_known,
        );
        let unknown_reason = non_empty_string(value.get("unknownReason"))
            .or_else(|| string_from_layers(&[stored_provenance, checkout], &["unknownReason"]))
            .or_else(|| {
                (state == DirtyState::Dirty && !dirty_contents_known).then(|| {
                    "dirty checkout has no content digest; dirty filenames alone do not identify the modified contents that ran".to_string()
                })
            });
        let stored_host = value.get("hostArtifacts").filter(|value| value.is_object()).cloned();
        let host_artifacts = stored_host.unwrap_or_else(|| {
            json!({
                "schemaVersion": PROVENANCE_SCHEMA_VERSION,
                "kind": "host",
                "known": false,
                "identityKnown": false,
                "status": "unknown",
                "unknown": true,
                "digest": Value::Null,
                "unknownReason": "no stored host artifact identity",
            })
        });
        let host_artifact_digest = non_empty_string(value.get("hostArtifactDigest"))
            .or_else(|| non_empty_string(host_artifacts.get("digest")));
        let fork_object = value.get("fork").filter(|fork| fork.is_object());
        let fork_version = non_empty_string(value.get("forkVersion"))
            .or_else(|| fork_object.and_then(|fork| non_empty_string(fork.get("version"))))
            .unwrap_or_else(|| FORK_VERSION.to_string());
        let fork_revision = non_empty_string(value.get("forkRevision"))
            .or_else(|| fork_object.and_then(|fork| non_empty_string(fork.get("revision"))))
            .unwrap_or_else(|| FORK_REVISION.to_string());

        VersionIdentity {
            engine_version,
            game_version,
            data_revision,
            lua_revision,
            lua_short_revision,
            lua_dirty,
            lua_dirty_known: state != DirtyState::Unknown,
            dirty_status: state.as_str().to_string(),
            clean: clean && state == DirtyState::Clean,
            unknown: unknown || state == DirtyState::Unknown,
            identity_known,
            dirty_contents_known,
            unknown_reason,
            lua_checkout: checkout.cloned().unwrap_or(Value::Null),
            lua_content_digest,
            lua_dirty_digest,
            lua_diff_digest,
            lua_artifact_digest,
            lua_artifact_manifest,
            lua_dirty_files,
            lua_dirty_file_digests,
            lua_provenance: stored_provenance.cloned().unwrap_or(Value::Null),
            fork_version,
            fork_revision,
            host_artifacts,
            host_artifact_digest,
        }
    }

    /// Warnings for provenance that is unknown or dirty without content identity.
    pub fn warnings(&self) -> Vec<String> {
        let mut warnings = Vec::new();
        if self.unknown {
            warnings.push(format!(
                "executing provenance is unknown ({}); unknown is not treated as clean",
                self.unknown_reason.as_deref().unwrap_or("dirty state/revision was not established")
            ));
        } else if self.dirty_status == "dirty" && !self.dirty_contents_known {
            warnings.push(
                "executing checkout is dirty without a content digest; dirty filename lists do not identify the modified contents that ran"
                    .to_string(),
            );
        }
        if self.host_artifacts.get("known").and_then(Value::as_bool) != Some(true) {
            warnings.push(format!(
                "host artifact identity is unknown: {}",
                self.host_artifacts
                    .get("unknownReason")
                    .and_then(Value::as_str)
                    .unwrap_or("host executable could not be identified")
            ));
        }
        warnings
    }

    /// Flat identity fields used by assistant records, snapshots, experiments and comparison results.
    pub fn to_json(&self) -> Value {
        let mut provenance = match &self.lua_provenance {
            Value::Object(map) => map.clone(),
            _ => Map::new(),
        };
        provenance.insert("schemaVersion".into(), json!(PROVENANCE_SCHEMA_VERSION));
        provenance.entry("kind").or_insert_with(|| json!("executing"));
        provenance.insert("engineVersion".into(), self.engine_version.clone());
        provenance.insert("gameVersion".into(), self.game_version.clone());
        provenance.insert("dataRevision".into(), self.data_revision.clone());
        provenance.insert("revision".into(), json!(self.lua_revision));
        provenance.insert("shortRevision".into(), json!(self.lua_short_revision));
        provenance.insert("luaRevision".into(), json!(self.lua_revision));
        provenance.insert("status".into(), json!(self.dirty_status));
        provenance.insert("dirtyStatus".into(), json!(self.dirty_status));
        provenance.insert("dirtyKnown".into(), json!(self.lua_dirty_known));
        provenance.insert("dirty".into(), self.lua_dirty.clone());
        provenance.insert("clean".into(), json!(self.clean));
        provenance.insert("unknown".into(), json!(self.unknown));
        provenance.insert("identityKnown".into(), json!(self.identity_known));
        provenance.insert("dirtyContentsKnown".into(), json!(self.dirty_contents_known));
        provenance.insert("contentDigest".into(), json!(self.lua_content_digest));
        provenance.insert("dirtyDigest".into(), json!(self.lua_dirty_digest));
        provenance.insert("diffDigest".into(), json!(self.lua_diff_digest));
        provenance.insert("artifactDigest".into(), json!(self.lua_artifact_digest));
        provenance.entry("artifactManifest").or_insert_with(|| self.lua_artifact_manifest.clone());
        provenance.entry("dirtyFiles").or_insert_with(|| self.lua_dirty_files.clone());
        provenance.entry("dirtyFileDigests").or_insert_with(|| self.lua_dirty_file_digests.clone());
        provenance.insert("hostArtifacts".into(), self.host_artifacts.clone());
        provenance.insert("hostArtifactDigest".into(), json!(self.host_artifact_digest));
        if let Some(reason) = &self.unknown_reason {
            provenance.insert("unknownReason".into(), json!(reason));
        }

        let mut out = Map::new();
        out.insert("engineVersion".into(), self.engine_version.clone());
        out.insert("gameVersion".into(), self.game_version.clone());
        out.insert("dataRevision".into(), self.data_revision.clone());
        out.insert("luaRevision".into(), json!(self.lua_revision));
        out.insert("luaShortRevision".into(), json!(self.lua_short_revision));
        out.insert("luaDirty".into(), self.lua_dirty.clone());
        out.insert("luaDirtyKnown".into(), json!(self.lua_dirty_known));
        out.insert("dirtyStatus".into(), json!(self.dirty_status));
        out.insert("clean".into(), json!(self.clean));
        out.insert("unknown".into(), json!(self.unknown));
        out.insert("identityKnown".into(), json!(self.identity_known));
        out.insert("dirtyContentsKnown".into(), json!(self.dirty_contents_known));
        out.insert("unknownReason".into(), json!(self.unknown_reason));
        out.insert("luaCheckout".into(), self.lua_checkout.clone());
        out.insert("luaContentDigest".into(), json!(self.lua_content_digest));
        out.insert("luaDirtyDigest".into(), json!(self.lua_dirty_digest));
        out.insert("luaDiffDigest".into(), json!(self.lua_diff_digest));
        out.insert("luaArtifactDigest".into(), json!(self.lua_artifact_digest));
        out.insert("luaArtifactManifest".into(), self.lua_artifact_manifest.clone());
        out.insert("luaDirtyFiles".into(), self.lua_dirty_files.clone());
        out.insert("luaDirtyFileDigests".into(), self.lua_dirty_file_digests.clone());
        out.insert("forkVersion".into(), json!(self.fork_version));
        out.insert("forkRevision".into(), json!(self.fork_revision));
        out.insert("hostArtifacts".into(), self.host_artifacts.clone());
        out.insert("hostArtifactDigest".into(), json!(self.host_artifact_digest));
        out.insert("provenance".into(), Value::Object(provenance));
        out.insert(
            "fork".into(),
            json!({
                "version": self.fork_version,
                "revision": self.fork_revision,
                "luaRevision": self.lua_revision,
                "luaDirty": self.lua_dirty,
                "luaCheckout": self.lua_checkout,
            }),
        );
        Value::Object(out)
    }
}

/// Convenience builder: executing identity JSON from an engine capabilities answer.
pub fn execution_identity(caps: &Value) -> Value {
    VersionIdentity::from_capabilities(caps).to_json()
}

/// Versions block that keeps the baseline identity separate from the executing identity.
pub fn versions_with_baseline(executing: &VersionIdentity, baseline: &Value) -> Value {
    json!({
        "executing": executing.to_json(),
        "baseline": baseline.clone(),
    })
}

/// Attaches the executing identity to a record without overwriting baseline identity/provenance fields.
/// Any existing `versions.baseline`, `baselineIdentity` or `baselineProvenance` is retained.
pub fn attach_executing_identity(record: &mut Value, executing: &VersionIdentity) {
    let Some(fields) = record.as_object_mut() else {
        return;
    };
    let executing_json = executing.to_json();
    let baseline = fields
        .get("versions")
        .and_then(|versions| versions.get("baseline"))
        .cloned()
        .or_else(|| fields.get("baselineIdentity").cloned());
    let mut versions = fields
        .get("versions")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    versions.insert("executing".into(), executing_json.clone());
    if let Some(baseline) = baseline {
        versions.entry("baseline").or_insert(baseline);
    }
    fields.insert("versions".into(), Value::Object(versions));
    fields.insert("executionIdentity".into(), executing_json.clone());
    fields.insert("executingIdentity".into(), executing_json);
    if let Some(baseline_provenance) = fields.get("baselineProvenance").cloned() {
        fields.entry("baselineProvenance").or_insert(baseline_provenance);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

    fn temp_path(name: &str) -> PathBuf {
        let n = TEMP_COUNTER.fetch_add(1, Ordering::SeqCst);
        std::env::temp_dir().join(format!("path-of-slop-provenance-{}-{n}-{name}", std::process::id()))
    }

    #[test]
    fn host_manifest_is_deterministic_and_hashes_the_executable() {
        let path = temp_path("host.bin");
        std::fs::write(&path, b"hello").unwrap();
        let first = host_artifacts_for(&path);
        let second = host_artifacts_for(&path);
        assert_eq!(first, second, "the same executable must have the same manifest and digest");
        assert_eq!(first["known"], json!(true));
        assert_eq!(first["status"], json!("known"));
        assert_eq!(first["executable"]["size"], json!(5));
        assert_eq!(first["executable"]["sha256"], json!("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"));
        let digest = first["digest"].as_str().expect("a readable executable has a manifest digest").to_string();
        assert_eq!(digest.len(), 64);
        assert_eq!(first["manifest"]["build"]["forkRevision"], json!(FORK_REVISION));
        assert_eq!(first["manifest"]["build"]["profile"], json!(if cfg!(debug_assertions) { "debug" } else { "release" }));

        std::fs::write(&path, b"hello!").unwrap();
        let changed = host_artifacts_for(&path);
        assert_ne!(changed["digest"], first["digest"], "different executable bytes must change the manifest digest");
        assert_ne!(changed["executable"]["sha256"], first["executable"]["sha256"]);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn missing_or_unreadable_host_artifact_is_unknown_not_clean() {
        let missing = temp_path("missing.bin");
        let identity = host_artifacts_for(&missing);
        assert_eq!(identity["known"], json!(false));
        assert_eq!(identity["status"], json!("unknown"));
        assert_eq!(identity["unknown"], json!(true));
        assert_eq!(identity["digest"], Value::Null);
        assert_eq!(identity["executable"]["sha256"], Value::Null);
        assert!(identity["unknownReason"].as_str().unwrap().contains("could not be read"));

        let directory = temp_path("directory");
        std::fs::create_dir_all(&directory).unwrap();
        let unreadable = host_artifacts_for(&directory);
        assert_eq!(unreadable["known"], json!(false));
        assert_eq!(unreadable["status"], json!("unknown"));
        assert_eq!(unreadable["digest"], Value::Null);
        let _ = std::fs::remove_dir_all(&directory);
    }

    #[test]
    fn unknown_dirty_provenance_is_not_coerced_to_clean() {
        let caps = json!({
            "engineVersion": "0.27.0",
            "gameVersion": "0.3.0",
            "dataRevision": "tree=0_3;checkout=abc1234+unknown",
            "luaRevision": "abcdef1234567890",
            "luaDirty": "unknown",
            "luaDirtyKnown": false,
            "luaCheckout": {
                "revision": "abcdef1234567890",
                "shortRevision": "abcdef1",
                "dirtyKnown": false,
                "dirty": "unknown",
                "status": "unknown",
                "clean": false,
                "contentDigest": null,
                "unknownReason": "git status unavailable"
            }
        });
        let identity = VersionIdentity::from_capabilities(&caps);
        assert_eq!(identity.lua_dirty, json!("unknown"));
        assert_eq!(identity.lua_dirty_known, false);
        assert_eq!(identity.dirty_status, "unknown");
        assert!(identity.unknown);
        assert!(!identity.clean);
        assert!(!identity.identity_known);
        assert!(!identity.dirty_contents_known);
        let json = identity.to_json();
        assert_eq!(json["luaDirty"], json!("unknown"));
        assert_eq!(json["luaDirtyKnown"], json!(false));
        assert_eq!(json["clean"], json!(false));
        assert_eq!(json["unknown"], json!(true));
        assert_eq!(json["luaRevision"], json!("abcdef1234567890"));
        assert!(json["hostArtifacts"].is_object());
        assert!(json["hostArtifactDigest"].is_string());
        assert!(json["provenance"]["unknownReason"].as_str().unwrap().contains("git status unavailable"));
        assert!(identity.warnings().iter().any(|warning| warning.contains("unknown is not treated as clean")));

        // An explicit clean checkout stays clean and keeps its content digest.
        let clean_caps = json!({
            "luaRevision": "abcdef1234567890",
            "luaDirty": false,
            "luaDirtyKnown": true,
            "luaCheckout": { "dirty": false, "dirtyKnown": true, "status": "clean", "clean": true, "contentDigest": "clean-digest" }
        });
        let clean = VersionIdentity::from_capabilities(&clean_caps);
        assert_eq!(clean.lua_dirty, json!(false));
        assert!(clean.clean && !clean.unknown && clean.dirty_contents_known);
        assert_eq!(clean.lua_content_digest.as_deref(), Some("clean-digest"));
    }

    #[test]
    fn different_dirty_contents_do_not_share_an_execution_identity() {
        let make = |digest: &str| {
            VersionIdentity::from_capabilities(&json!({
                "luaRevision": "abcdef1234567890",
                "luaDirty": true,
                "luaDirtyKnown": true,
                "luaCheckout": {
                    "dirty": true,
                    "dirtyKnown": true,
                    "status": "dirty",
                    "revision": "abcdef1234567890",
                    "dirtyFiles": ["src/Ext/Engine/Inspect.lua"],
                    "contentDigest": digest,
                    "dirtyDigest": digest,
                    "artifactDigest": "same-manifest"
                }
            }))
        };
        let first = make("dirty-content-a").to_json();
        let second = make("dirty-content-b").to_json();
        assert_ne!(first["luaContentDigest"], second["luaContentDigest"]);
        assert_ne!(first["luaDirtyDigest"], second["luaDirtyDigest"]);
        assert_ne!(first["provenance"], second["provenance"]);
        assert_eq!(first["luaDirty"], json!(true));
        assert_eq!(first["dirtyStatus"], json!("dirty"));
        assert_eq!(first["clean"], json!(false));

        // Dirty without a content digest is known dirty but has unknown contents, with a warning.
        let unresolved = VersionIdentity::from_capabilities(&json!({
            "luaRevision": "abcdef1234567890",
            "luaDirty": true,
            "luaDirtyKnown": true,
            "luaCheckout": { "dirty": true, "dirtyKnown": true, "status": "dirty", "dirtyFiles": ["a.lua"] }
        }));
        assert_eq!(unresolved.dirty_status, "dirty");
        assert!(!unresolved.dirty_contents_known);
        assert!(unresolved.warnings().iter().any(|warning| warning.contains("without a content digest")));

        // A diff digest alone does not identify unreadable/untracked dirty contents; dirtyComplete=false stays unknown.
        let diff_only = VersionIdentity::from_capabilities(&json!({
            "luaRevision": "abcdef1234567890",
            "luaDirty": true,
            "luaDirtyKnown": true,
            "luaDiffDigest": "diff-only",
            "luaArtifactDigest": "partial-artifact",
            "luaCheckout": {
                "dirty": true, "dirtyKnown": true, "status": "dirty",
                "diffDigest": "diff-only", "artifactDigest": "partial-artifact",
                "dirtyComplete": false, "artifactsKnown": false, "dirtyContentsKnown": false,
                "unknownReason": "dirty file content unavailable: a.lua"
            }
        }));
        assert_eq!(diff_only.dirty_status, "dirty");
        assert!(!diff_only.dirty_contents_known);
        assert!(diff_only.warnings().iter().any(|warning| warning.contains("without a content digest")));
    }

    #[test]
    fn stored_provenance_keeps_dirty_digests_and_legacy_unknowns() {
        let stored = json!({
            "engineVersion": "0.27",
            "luaRevision": "abcdef1234567890",
            "luaDirty": true,
            "luaDirtyKnown": true,
            "luaContentDigest": "content-a",
            "luaDirtyDigest": "dirty-a",
            "luaDiffDigest": "diff-a",
            "luaArtifactDigest": "artifact-a",
            "luaArtifactManifest": [{ "path": "src/Ext/Engine/Inspect.lua", "digest": "artifact-a" }],
            "hostArtifacts": { "known": true, "digest": "host-a" },
            "hostArtifactDigest": "host-a"
        });
        let identity = VersionIdentity::from_stored_json(&stored);
        assert_eq!(identity.lua_dirty, json!(true));
        assert!(identity.lua_dirty_known);
        assert!(identity.dirty_contents_known);
        assert_eq!(identity.lua_content_digest.as_deref(), Some("content-a"));
        assert_eq!(identity.lua_diff_digest.as_deref(), Some("diff-a"));
        assert_eq!(identity.lua_artifact_digest.as_deref(), Some("artifact-a"));
        assert_eq!(identity.host_artifact_digest.as_deref(), Some("host-a"));
        assert!(identity.to_json()["provenance"]["dirtyDigest"].is_string());
        assert_eq!(identity.to_json()["provenance"]["dirtyDigest"], json!("dirty-a"));

        let legacy = VersionIdentity::from_stored_json(&json!({
            "engineVersion": "0.27", "luaRevision": "abc", "luaDirty": false,
            "luaCheckout": { "revision": "abc", "dirty": false }
        }));
        assert_eq!(legacy.lua_dirty, json!("unknown"));
        assert!(!legacy.lua_dirty_known);
        assert!(!legacy.clean);
        assert!(legacy.unknown);
        assert!(!legacy.dirty_contents_known);
    }

    #[test]
    fn baseline_identity_stays_separate_when_attaching_executing_identity() {
        let executing = VersionIdentity::from_capabilities(&json!({
            "luaRevision": "new-revision",
            "luaDirty": false,
            "luaDirtyKnown": true,
            "luaCheckout": { "dirty": false, "dirtyKnown": true, "status": "clean", "contentDigest": "new-digest" }
        }));
        let baseline = json!({
            "engineVersion": "old",
            "luaRevision": "old-revision",
            "luaDirty": true,
            "luaCheckout": { "contentDigest": "old-digest" }
        });
        let versions = versions_with_baseline(&executing, &baseline);
        assert_eq!(versions["baseline"], baseline);
        assert_eq!(versions["executing"]["luaRevision"], json!("new-revision"));
        assert_eq!(versions["executing"]["luaContentDigest"], json!("new-digest"));

        let mut record = json!({
            "versions": { "baseline": baseline.clone() },
            "baselineProvenance": { "contentDigest": "old-digest" }
        });
        attach_executing_identity(&mut record, &executing);
        assert_eq!(record["versions"]["baseline"], baseline);
        assert_eq!(record["baselineProvenance"], json!({ "contentDigest": "old-digest" }));
        assert_eq!(record["versions"]["executing"]["luaRevision"], json!("new-revision"));
        assert_eq!(record["executionIdentity"]["hostArtifactDigest"], executing.to_json()["hostArtifactDigest"]);
    }
}
