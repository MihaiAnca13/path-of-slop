//! Commands for a build's saved passive trees.
use crate::session::{Edited, Shared};
use std::sync::Arc;
use tauri::State;

#[tauri::command]
pub async fn set_tree_spec(shared: State<'_, Arc<Shared>>, index: u32) -> Result<Edited, String> {
    crate::blocking(&shared, move |shared| shared.set_tree_spec(index)).await
}
