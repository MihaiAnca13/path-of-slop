//! Offline CLI checks with a real PoB checkout: comparison recalculation and snapshot-backed
//! read-only engine tools run without the Tauri app server.

use serde_json::{json, Value};
use std::path::PathBuf;
use std::process::{Command, Output};

fn offline_state() -> (PathBuf, PathBuf) {
    let root = pob_engine::find_pob_root(None).expect("the PoB checkout");
    let xml_path = root.join("spec").join("System").join("fixtures").join("Engine").join("witch61.xml");
    let xml = std::fs::read_to_string(&xml_path).expect("the fixture build");
    let state_path = std::env::temp_dir().join(format!(
        "path-of-slop-offline-engine-{}-{}.json",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_nanos()
    ));
    let state = json!({
        "version": 2,
        "snapshots": {
            "snap_base": {
                "id": "snap_base",
                "source": "open",
                "name": "Offline base",
                "createdAt": "2026-12-22T00:00:00Z",
                "timestamp": 1,
                "engineVersion": "0.27.0",
                "luaRevision": "historical-revision",
                "luaDirty": false,
                "xmlHash": pob_tools::assistant_state::hash_xml(&xml),
                "xml": xml,
                "summary": { "stats": { "Life": 123.0 } }
            }
        }
    });
    std::fs::write(&state_path, serde_json::to_vec(&state).unwrap()).expect("write workspace");
    (root, state_path)
}

fn run_offline(state: &PathBuf, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_pob-engine"))
        .args(args)
        .env_remove("PATH_OF_SLOP_ASSISTANT_URL")
        .env("PATH_OF_SLOP_ASSISTANT_STATE", state)
        .output()
        .expect("run pob-engine")
}

fn parse(output: Output) -> Value {
    assert!(
        output.status.success(),
        "stdout: {}\nstderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).expect("JSON output")
}

#[test]
fn offline_present_comparison_recalculates_and_keeps_historical_values() {
    let (_root, state) = offline_state();
    let presented = parse(run_offline(
        &state,
        &["tool", "--offline", "present_comparison", r#"{"snapshots":["snap_base"],"metrics":["Life","FireResist"]}"#],
    ));
    assert_eq!(presented["ok"], json!(true), "{presented}");
    let presentation = &presented["presentation"];
    assert_eq!(presentation["metrics"], json!(["Life", "FireResist"]));
    let row = &presentation["rows"][0];
    assert_eq!(row["kind"], json!("snapshot"));
    assert_eq!(row["snapshotId"], json!("snap_base"));
    assert_eq!(row["recalculated"], json!(true));
    assert_eq!(row["recalculatedMetrics"], json!(["Life", "FireResist"]));
    assert_eq!(row["historicalValues"]["Life"], json!(123.0));
    assert!(row["values"]["Life"].as_f64().is_some_and(|life| life != 123.0), "{row}");
    assert!(row["values"]["FireResist"].as_f64().is_some(), "{row}");
    assert!(row["scenario"].is_object(), "{row}");
    assert!(row["executingVersions"]["luaRevision"].as_str().is_some(), "{row}");
    assert_eq!(row["historicalVersions"]["luaRevision"], json!("historical-revision"));
    assert_eq!(row["executingVersions"]["luaRevision"] == json!("historical-revision"), json!(false));
    let saved: Value = serde_json::from_slice(&std::fs::read(&state).unwrap()).unwrap();
    assert_eq!(saved["comparisons"].as_array().unwrap().len(), 1);
    assert_eq!(saved["comparisons"][0]["id"], presentation["id"]);
    let _ = std::fs::remove_file(state);
}

#[test]
fn offline_snapshot_engine_tools_and_schema_use_the_local_checkout() {
    let (_root, state) = offline_state();
    let schema = parse(run_offline(&state, &["tool", "--offline", "get_schema", r#"{"command":"metrics.values"}"#]));
    assert_eq!(schema["ok"], json!(true), "{schema}");
    assert!(schema["commands"]["metrics.values"]["arguments"].is_array(), "{schema}");
    let built = parse(run_offline(&state, &["tool", "--offline", "get_build", r#"{"snapshot":"snap_base","sections":["summary"]}"#]));
    assert_eq!(built["ok"], json!(true), "{built}");
    assert!(built["build"]["summary"]["stats"]["Life"].as_f64().is_some(), "{built}");
    let metrics = parse(run_offline(&state, &["tool", "--offline", "get_metrics", r#"{"snapshot":"snap_base","scope":"resources"}"#]));
    assert_eq!(metrics["ok"], json!(true), "{metrics}");
    assert!(metrics["metrics"].as_array().is_some_and(|list| !list.is_empty()), "{metrics}");
    let missing = run_offline(&state, &["tool", "--offline", "get_metrics", "{}"]);
    assert!(!missing.status.success());
    assert!(String::from_utf8_lossy(&missing.stderr).contains("snapshot"), "{}", String::from_utf8_lossy(&missing.stderr));
    let tool_schema = run_offline(&state, &["tool", "--offline", "get_schema", r#"{"tool":"get_build"}"#]);
    assert!(!tool_schema.status.success());
    assert!(String::from_utf8_lossy(&tool_schema.stderr).contains("assistant tool schemas"), "{}", String::from_utf8_lossy(&tool_schema.stderr));
    let _ = std::fs::remove_file(state);
}
