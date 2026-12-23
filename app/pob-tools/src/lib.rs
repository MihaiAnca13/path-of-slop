//! Fork-owned assistant workspace, provenance and market code shared by the app and the offline CLI.

use serde_json::Value;
use std::path::PathBuf;

pub mod assistant_state;
pub mod comparison;
pub mod engine;
pub mod market;
pub mod provenance;

/// Minimal host context used by market adapters. The Tauri app implements this with its open build
/// and Settings.xml locations; the offline CLI implements it without a running app server.
pub trait MarketHost {
    fn documents_dir(&self) -> Option<PathBuf>;
    fn pob_root(&self) -> Option<PathBuf>;
    fn ask_engine(&self, request: &Value) -> Result<Value, String>;
    fn build_request(&self, request: &Value) -> Result<Value, String>;
}
