//! A new build, and the class, ascendancy and level of the open one: the requests of `src/Ext/Engine/BuildInfo.lua`.
//! Changes go to every engine through the journal, as the other edits do, so undo takes them back.

use crate::session::{Edited, Opened, Shared};
use pob_engine::{Error, Result};
use serde_json::{json, Value};
use std::sync::Arc;
use tauri::State;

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
