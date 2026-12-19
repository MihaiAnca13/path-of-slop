//! The window's commands for the Planner: checks, ranked upgrades, saved setups, transition route, trade search and
//! listing simulation, crafting help, the shared combat settings, comparisons and the assistant endpoint.
//!
//! Analysis commands go to engine 0 and change nothing; setup and combat commands go to every engine through the
//! edit path so the build stays the same on all of them.

use crate::assistant;
use crate::compare;
use crate::session::Shared;
use pob_engine::Result;
use serde_json::{json, Value};
use std::sync::Arc;
use tauri::State;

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
pub async fn planner_checks(shared: State<'_, Arc<Shared>>) -> std::result::Result<Value, String> {
    blocking(&shared, |shared| shared.build_request(&json!({ "cmd": "planner.checks" }))).await
}

#[tauri::command]
pub async fn planner_upgrades(shared: State<'_, Arc<Shared>>, request: Value) -> std::result::Result<Value, String> {
    blocking(&shared, move |shared| {
        let mut request = request.as_object().cloned().unwrap_or_default();
        request.insert("cmd".into(), json!("planner.upgrades"));
        shared.build_request(&Value::Object(request))
    })
    .await
}

#[tauri::command]
pub async fn planner_transition(shared: State<'_, Arc<Shared>>, target: String) -> std::result::Result<Value, String> {
    blocking(&shared, move |shared| shared.build_request(&json!({ "cmd": "planner.transition", "target": target }))).await
}

#[tauri::command]
pub async fn setups_list(shared: State<'_, Arc<Shared>>) -> std::result::Result<Value, String> {
    blocking(&shared, |shared| shared.build_request(&json!({ "cmd": "setups.list" }))).await
}

#[tauri::command]
pub async fn setups_save(shared: State<'_, Arc<Shared>>, name: String, from: Option<String>) -> std::result::Result<Value, String> {
    blocking(&shared, move |shared| shared.edit_value(&json!({ "cmd": "setups.save", "name": name, "from": from }))).await
}

#[tauri::command]
pub async fn setups_apply(shared: State<'_, Arc<Shared>>, name: String) -> std::result::Result<Value, String> {
    blocking(&shared, move |shared| shared.edit_value(&json!({ "cmd": "setups.apply", "name": name }))).await
}

#[tauri::command]
pub async fn setups_delete(shared: State<'_, Arc<Shared>>, name: String) -> std::result::Result<Value, String> {
    blocking(&shared, move |shared| shared.edit_value(&json!({ "cmd": "setups.delete", "name": name }))).await
}

#[tauri::command]
pub async fn trade_build(shared: State<'_, Arc<Shared>>, request: Value) -> std::result::Result<Value, String> {
    blocking(&shared, move |shared| {
        let mut request = request.as_object().cloned().unwrap_or_default();
        request.insert("cmd".into(), json!("trade.build"));
        shared.build_request(&Value::Object(request))
    })
    .await
}

#[tauri::command]
pub async fn trade_simulate(shared: State<'_, Arc<Shared>>, request: Value) -> std::result::Result<Value, String> {
    blocking(&shared, move |shared| {
        let mut request = request.as_object().cloned().unwrap_or_default();
        request.insert("cmd".into(), json!("trade.simulate"));
        shared.build_request(&Value::Object(request))
    })
    .await
}

#[tauri::command]
pub async fn craft_help(shared: State<'_, Arc<Shared>>, request: Value) -> std::result::Result<Value, String> {
    blocking(&shared, move |shared| {
        let mut request = request.as_object().cloned().unwrap_or_default();
        request.insert("cmd".into(), json!("craft.help"));
        shared.build_request(&Value::Object(request))
    })
    .await
}

#[tauri::command]
pub async fn combat_get(shared: State<'_, Arc<Shared>>) -> std::result::Result<Value, String> {
    blocking(&shared, |shared| shared.build_request(&json!({ "cmd": "combat.get" }))).await
}

#[tauri::command]
pub async fn combat_set(shared: State<'_, Arc<Shared>>, profile: Value) -> std::result::Result<Value, String> {
    blocking(&shared, move |shared| shared.edit_value(&json!({ "cmd": "combat.set", "profile": profile }))).await
}

#[tauri::command]
pub async fn compare_builds(shared: State<'_, Arc<Shared>>, references: Vec<String>, stat: Option<String>) -> std::result::Result<Value, String> {
    blocking(&shared, move |shared| compare::compare(shared, &references, stat.as_deref())).await
}

#[tauri::command]
pub async fn assistant_info() -> Value {
    assistant::info()
}
