//! Direct offline CLI path for workspace and market tools without the running Tauri assistant server.

use pob_tools::assistant_state::{self, PriceRecord};
use pob_tools::market;
use pob_tools::MarketHost;
use serde_json::{json, Value};
use std::path::PathBuf;

pub const OFFLINE_TOOLS: &[(&str, &str)] = &[
    ("get_capabilities", "Offline capabilities and workspace summary (no running app server)"),
    ("list_experiments", "List stored assistant experiments from the workspace JSON file"),
    ("get_experiment", "Read one stored experiment from the workspace JSON file"),
    ("release_snapshot", "Release a stored snapshot when no stored record depends on it"),
    ("get_market_prices", "Parse pasted/cached market data or fetch live prices using the shared market adapter"),
    ("search_trade", "Run a trade search with scripted responses/cache or live market transport"),
    ("fetch_listings", "Fetch listings with scripted responses/cache or live market transport, including observed orderbook depth"),
    ("get_owned_resources", "Summarize caller-supplied owned items/currency (no Lua engine required)"),
    ("cancel_work", "Offline no-op cancellation response"),
];

struct OfflineHost;

impl MarketHost for OfflineHost {
    fn documents_dir(&self) -> Option<PathBuf> {
        if let Some(dir) = std::env::var_os("PATH_OF_SLOP_DOCUMENTS").filter(|value| !value.is_empty()) {
            return Some(PathBuf::from(dir));
        }
        let home = std::env::var_os("HOME")
            .or_else(|| std::env::var_os("USERPROFILE"))
            .filter(|value| !value.is_empty())?;
        let docs = PathBuf::from(home).join("Documents");
        docs.is_dir().then_some(docs)
    }

    fn pob_root(&self) -> Option<PathBuf> {
        pob_engine::find_pob_root(None).ok()
    }

    fn ask_engine(&self, _request: &Value) -> Result<Value, String> {
        Err("the offline CLI has no running Lua engine; use pasted/cached/injected data or run the app for engine requests".to_string())
    }

    fn build_request(&self, _request: &Value) -> Result<Value, String> {
        Err("the offline CLI has no running Lua engine; supply owned items/currency directly".to_string())
    }
}

fn with_ok(mut value: Value) -> Value {
    if let Some(fields) = value.as_object_mut() {
        fields.entry("ok".to_string()).or_insert(json!(true));
    }
    value
}

fn str_arg<'a>(args: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter().find_map(|key| args.get(*key).and_then(Value::as_str).map(str::trim).filter(|value| !value.is_empty()))
}

fn number_arg(args: &Value, keys: &[&str]) -> Result<Option<u64>, String> {
    for key in keys {
        match args.get(*key) {
            None | Some(Value::Null) => {}
            Some(value) => {
                if let Some(number) = value.as_u64() {
                    return Ok(Some(number));
                }
                if let Some(number) = value.as_f64() {
                    if number.is_finite() && number >= 0.0 && number.fract() == 0.0 {
                        return Ok(Some(number as u64));
                    }
                }
                return Err(format!("'{key}' must be a non-negative whole number"));
            }
        }
    }
    Ok(None)
}

fn list_experiments(args: &Value) -> Result<Value, String> {
    let limit = number_arg(args, &["limit"])?.unwrap_or(50).clamp(1, 500) as usize;
    let offset = number_arg(args, &["offset"])?.unwrap_or(0) as usize;
    let kind = str_arg(args, &["kind"]).map(str::to_string);
    let include_results = args.get("includeResults").and_then(Value::as_bool).unwrap_or(false);
    let (total, rows) = assistant_state::read(|workspace| {
        let filtered: Vec<&assistant_state::ExperimentRecord> = workspace
            .experiments
            .iter()
            .rev()
            .filter(|record| kind.as_deref().is_none_or(|kind| record.kind == kind))
            .collect();
        let total = filtered.len();
        let rows: Vec<Value> = filtered.into_iter().skip(offset).take(limit).map(|record| record.summary_json(include_results)).collect();
        Ok((total, rows))
    })?;
    let returned = rows.len();
    Ok(with_ok(json!({
        "total": total,
        "offset": offset,
        "limit": limit,
        "returned": returned,
        "truncated": offset + returned < total,
        "hasMore": offset + returned < total,
        "experiments": rows,
        "workspace": assistant_state::info(),
    })))
}

fn get_experiment(args: &Value) -> Result<Value, String> {
    let id = str_arg(args, &["id", "experiment", "experimentId"]).ok_or_else(|| "get_experiment needs an experiment 'id'".to_string())?;
    let include_baseline_xml = args.get("includeBaselineXml").and_then(Value::as_bool).unwrap_or(false);
    let record = assistant_state::read(|workspace| workspace.experiment(id).cloned())?;
    let baseline_public = record.baseline.public_json();
    let baseline_xml_length = record.baseline.xml.as_ref().map(|xml| xml.len()).unwrap_or(0);
    let target_xml_lengths: Vec<usize> = record.targets.iter().map(|target| target.get("xml").and_then(Value::as_str).map(str::len).unwrap_or(0)).collect();
    let mut experiment = record;
    if !include_baseline_xml {
        experiment.baseline.xml = None;
        for target in &mut experiment.targets {
            if let Some(fields) = target.as_object_mut() {
                fields.remove("xml");
            }
        }
    }
    Ok(with_ok(json!({
        "experiment": experiment,
        "baseline": baseline_public,
        "baselineXmlLength": baseline_xml_length,
        "targetXmlLengths": target_xml_lengths,
        "workspace": assistant_state::info(),
    })))
}

fn release_snapshot(args: &Value) -> Result<Value, String> {
    let id = str_arg(args, &["id", "snapshot", "snapshotId"]).ok_or_else(|| "release_snapshot needs a snapshot 'id'".to_string())?;
    let (released, dependents) = assistant_state::release_snapshot_detailed(id)?;
    Ok(with_ok(json!({
        "id": released.id,
        "released": true,
        "dependents": dependents,
        "preservedDependencies": dependents,
    })))
}

fn record_price_best_effort(args: &Value, result: &Value) {
    let (timestamp, created_at) = assistant_state::now_timestamp();
    let source = result
        .get("source")
        .and_then(Value::as_str)
        .or_else(|| result.get("currency").and_then(Value::as_str))
        .or_else(|| args.get("source").and_then(Value::as_str))
        .map(str::to_string);
    let league = result.get("league").and_then(Value::as_str).or_else(|| args.get("league").and_then(Value::as_str)).map(str::to_string);
    let _ = assistant_state::append_price(PriceRecord {
        id: assistant_state::new_id("price"),
        created_at,
        timestamp,
        source,
        league,
        note: None,
        data: result.clone(),
    });
}

pub fn list_tools_json() -> Value {
    Value::Array(
        OFFLINE_TOOLS
            .iter()
            .map(|(name, description)| json!({ "name": name, "description": description, "offline": true }))
            .collect(),
    )
}

pub fn call(name: &str, args: &Value) -> Result<Value, String> {
    let host = OfflineHost;
    match name {
        "get_capabilities" => Ok(with_ok(json!({
            "offline": true,
            "server": false,
            "workspace": assistant_state::info(),
            "documentsDir": host.documents_dir().map(|path| path.to_string_lossy().into_owned()),
            "pobRoot": host.pob_root().map(|path| path.to_string_lossy().into_owned()),
            "tools": OFFLINE_TOOLS.iter().map(|(name, _)| *name).collect::<Vec<_>>(),
            "limits": [
                "The offline CLI has no running Lua engine; engine-backed tools and comparison recalculation need the app server.",
                "Market tools work from pasted/cached/injected data, or live HTTP when network access and saved/caller credentials are available.",
                "Workspace tools read and update the same PATH_OF_SLOP_ASSISTANT_STATE workspace file as the app."
            ],
        }))),
        "list_experiments" => list_experiments(args),
        "get_experiment" => get_experiment(args),
        "release_snapshot" => release_snapshot(args),
        "get_market_prices" => {
            let value = with_ok(market::get_market_prices(&host, args)?);
            record_price_best_effort(args, &value);
            Ok(value)
        }
        "search_trade" => Ok(with_ok(market::search_trade(&host, args)?)),
        "fetch_listings" => Ok(with_ok(market::fetch_listings(&host, args)?)),
        "get_owned_resources" => Ok(with_ok(market::get_owned_resources(&host, args)?)),
        "cancel_work" => Ok(with_ok(json!({
            "cancelled": false,
            "offline": true,
            "note": "the offline CLI runs one tool call per process; there is no shared in-process work to cancel",
        }))),
        "present_comparison" => Err(
            "present_comparison needs the running app to recalculate and persist comparison rows; offline workspace tools are list_experiments, get_experiment and release_snapshot"
                .to_string(),
        ),
        other => Err(format!(
            "offline tool '{other}' is not available; offline tools: {}",
            OFFLINE_TOOLS.iter().map(|(name, _)| *name).collect::<Vec<_>>().join(", ")
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn offline_workspace_and_market_tools_run_without_the_app_server() {
        let path = std::env::temp_dir().join(format!("path-of-slop-offline-{}.json", std::process::id()));
        let previous = std::env::var_os("PATH_OF_SLOP_ASSISTANT_STATE");
        std::env::set_var("PATH_OF_SLOP_ASSISTANT_STATE", &path);
        let capabilities = call("get_capabilities", &json!({})).unwrap();
        assert_eq!(capabilities["offline"], true);
        assert_eq!(capabilities["server"], false);
        assert_eq!(capabilities["workspace"]["path"], path.to_string_lossy().as_ref());
        let listed = call("list_experiments", &json!({ "limit": 5 })).unwrap();
        assert_eq!(listed["total"], 0);
        let prices = call(
            "get_market_prices",
            &json!({ "pasted": [{ "name": "Divine Orb", "amount": 2, "currency": "divine" }] }),
        )
        .unwrap();
        assert_eq!(prices["prices"][0]["amount"], 2);
        let after = call("get_capabilities", &json!({})).unwrap();
        assert!(after["workspace"]["prices"].as_u64().unwrap() >= 1);
        assert!(call("get_owned_resources", &json!({ "currency": { "divine": 3 } })).unwrap()["ok"].as_bool().unwrap());
        assert!(call("present_comparison", &json!({})).is_err());
        match previous {
            Some(value) => std::env::set_var("PATH_OF_SLOP_ASSISTANT_STATE", value),
            None => std::env::remove_var("PATH_OF_SLOP_ASSISTANT_STATE"),
        }
        let _ = std::fs::remove_file(path);
    }
}
