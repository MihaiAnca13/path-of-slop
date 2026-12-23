//! Shared bridge from Rust assistant/offline tools to a PoB Lua engine: scratch-engine links,
//! authoritative metric reads, engine provenance and request argument shaping.

use crate::provenance::VersionIdentity;
use serde_json::{json, Map, Value};

/// An engine a scratch operation can load a build into and send requests to. The Tauri assistant
/// uses its scratch pool; the offline CLI uses a directly started `pob_engine::Pool`; tests use fakes.
pub trait EngineLink {
    fn load(&mut self, xml: &str, name: &str) -> Result<Value, String>;
    fn call(&mut self, request: &Value) -> Result<Value, String>;
}

pub fn str_arg<'a>(args: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter().find_map(|key| args.get(*key).and_then(Value::as_str).map(str::trim).filter(|value| !value.is_empty()))
}

pub fn string_array(value: Option<&Value>) -> Vec<String> {
    value
        .and_then(Value::as_array)
        .map(|items| items.iter().filter_map(Value::as_str).map(str::trim).filter(|value| !value.is_empty()).map(str::to_string).collect())
        .unwrap_or_default()
}

pub fn snapshot_id(args: &Value) -> Option<String> {
    str_arg(args, &["snapshot", "snapshotId"]).map(str::to_string)
}

pub fn strip_ok(value: &mut Value) {
    if let Some(fields) = value.as_object_mut() {
        fields.remove("ok");
    }
}

pub fn is_unknown_cmd(error: &str) -> bool {
    error.contains("unknown cmd")
}

pub fn semantic_answer_error(answer: &Value) -> Option<String> {
    if answer.get("ok").and_then(Value::as_bool) == Some(false) {
        if let Some(error) = answer.get("error").and_then(Value::as_str).filter(|value| !value.is_empty()) {
            return Some(error.to_string());
        }
        if let Some(errors) = answer.get("errors").and_then(Value::as_array).filter(|list| !list.is_empty()) {
            return Some(format!("engine reported {} error(s): {}", errors.len(), join_errors(errors)));
        }
        return Some("engine reported ok=false".to_string());
    }
    if let Some(errors) = answer.get("errors").and_then(Value::as_array).filter(|list| !list.is_empty()) {
        return Some(format!("engine reported {} error(s): {}", errors.len(), join_errors(errors)));
    }
    None
}

pub fn join_errors(errors: &[Value]) -> String {
    errors.iter().map(|error| error.as_str().map(str::to_string).unwrap_or_else(|| error.to_string())).collect::<Vec<_>>().join("; ")
}

/// The engine request for an assistant engine-backed tool: caller fields minus snapshot/id/cmd,
/// with the mapped command inserted. Shared by the app server and the offline CLI so both send
/// the same request shape.
pub fn engine_request_args(args: &Value, cmd: &str) -> Value {
    let mut request = match args {
        Value::Object(fields) => fields.clone(),
        _ => Map::new(),
    };
    request.remove("snapshot");
    request.remove("snapshotId");
    request.remove("cmd");
    request.insert("cmd".into(), json!(cmd));
    Value::Object(request)
}

/// Reads the executing engine's own version fields and provenance, including the Lua checkout it actually loaded
/// (revision, dirty state/content digests and checkout details), not only the app binary's build-time fork revision.
pub fn engine_versions_from_caps(caps: Option<&Value>, ping_version: Option<String>) -> VersionIdentity {
    let mut caps_value = caps.cloned().unwrap_or_else(|| json!({}));
    if let Some(fields) = caps_value.as_object_mut() {
        let has_engine_version = fields
            .get("engineVersion")
            .and_then(Value::as_str)
            .is_some_and(|version| !version.trim().is_empty());
        if !has_engine_version {
            if let Some(version) = ping_version.filter(|version| !version.trim().is_empty()) {
                fields.insert("engineVersion".into(), json!(version));
            }
        }
    }
    VersionIdentity::from_capabilities(&caps_value)
}

pub fn scratch_engine_info<L: EngineLink + ?Sized>(engine: &mut L) -> Value {
    let mut warnings = Vec::new();
    let caps = match engine.call(&json!({ "cmd": "capabilities" })) {
        Ok(mut value) => {
            strip_ok(&mut value);
            Some(value)
        }
        Err(error) => {
            warnings.push(json!(format!("engine capabilities unavailable: {error}")));
            None
        }
    };
    let ping_version = engine.call(&json!({ "cmd": "ping" })).ok().and_then(|value| value["version"].as_str().map(str::to_string));
    let identity = engine_versions_from_caps(caps.as_ref(), ping_version);
    for warning in identity.warnings() {
        warnings.push(json!(warning));
    }
    let mut info = match identity.to_json() {
        Value::Object(map) => map,
        _ => Map::new(),
    };
    info.insert("capabilities".into(), caps.unwrap_or(Value::Null));
    info.insert("warnings".into(), Value::Array(warnings));
    Value::Object(info)
}

pub fn executing_versions(info: &Value) -> Value {
    VersionIdentity::from_capabilities(info).to_json()
}

/// Authoritative values read through `metrics.values`, with metric definitions and the scenario they describe.
#[derive(Clone, Default)]
pub struct MetricReading {
    pub values: Map<String, Value>,
    pub missing: Vec<String>,
    pub metric_info: Map<String, Value>,
    pub scenario: Option<Value>,
}

pub fn read_scenario<L: EngineLink + ?Sized>(engine: &mut L) -> Option<Value> {
    match engine.call(&json!({ "cmd": "metrics.list" })) {
        Ok(answer) if semantic_answer_error(&answer).is_none() => answer.get("scenario").cloned().filter(|value| !value.is_null()),
        _ => None,
    }
}

pub fn read_metric_details<L: EngineLink + ?Sized>(engine: &mut L, metrics: &[String]) -> Result<Option<MetricReading>, String> {
    if metrics.is_empty() {
        return Ok(None);
    }
    let answer = match engine.call(&json!({ "cmd": "metrics.values", "metrics": metrics })) {
        Ok(answer) => answer,
        Err(error) if is_unknown_cmd(&error) => return Ok(None),
        Err(error) => return Err(format!("metrics.values failed: {error}")),
    };
    if let Some(problem) = semantic_answer_error(&answer) {
        return Err(format!("metrics.values failed: {problem}"));
    }
    let values = answer.get("values").and_then(Value::as_object).cloned().unwrap_or_default();
    let missing = answer
        .get("missing")
        .and_then(Value::as_array)
        .map(|list| list.iter().filter_map(Value::as_str).map(str::to_string).collect())
        .unwrap_or_default();
    let metric_info = answer.get("metricInfo").and_then(Value::as_object).cloned().unwrap_or_default();
    let scenario = answer.get("scenario").cloned().filter(|value| !value.is_null()).or_else(|| read_scenario(engine));
    Ok(Some(MetricReading { values, missing, metric_info, scenario }))
}

/// Loads a stored XML and reads requested metrics plus the executing engine's provenance. Shared by on-demand
/// comparison recalculation in the app and the offline CLI.
pub fn recalculate_metrics<L: EngineLink + ?Sized>(
    engine: &mut L,
    xml: &str,
    name: &str,
    metrics: &[String],
) -> Result<(Option<MetricReading>, Value), String> {
    engine.load(xml, name)?;
    let reading = read_metric_details(engine, metrics)?;
    let info = scratch_engine_info(engine);
    Ok((reading, info))
}

/// Combines `combat.get` with the build's sheet uptimes, as `get_combat_settings` exposes them.
pub fn merge_combat_settings(mut answer: Value, sheet: Value) -> Value {
    let sheet_uptimes = sheet
        .get("sheet")
        .and_then(|sheet| sheet.get("uptimes"))
        .cloned()
        .or_else(|| sheet.get("uptimes").cloned())
        .unwrap_or(Value::Null);
    if let Some(fields) = answer.as_object_mut() {
        let missing_uptimes = fields.get("uptimes").is_none_or(Value::is_null);
        if missing_uptimes {
            fields.insert("uptimes".into(), sheet_uptimes.clone());
        }
        fields.insert("sheetUptimes".into(), sheet_uptimes);
    }
    answer
}
