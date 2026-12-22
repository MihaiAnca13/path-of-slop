//! Persistent assistant workspace: snapshots, experiments, prices, craft outcomes, notes and comparison
//! presentations, kept as one JSON file outside the build so PoB saves and unknown build sections stay untouched.
//!
//! The file is chosen by `PATH_OF_SLOP_ASSISTANT_STATE` when set (tests and custom setups), else the platform's
//! user configuration folder, else the temporary folder. Reads never create the file; writes create parent folders
//! and replace the file atomically (write a sibling temp file, then rename). An unwritable workspace is reported as
//! an error to the caller that tried to write it instead of crashing the app.

use crate::provenance::VersionIdentity;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

pub const WORKSPACE_VERSION: u32 = 2;

/// Serializes read-modify-write cycles across assistant request threads.
static STORE: Mutex<()> = Mutex::new(());
static ID_COUNTER: AtomicU64 = AtomicU64::new(0);

/// Provenance fields stored on snapshots and experiments. Missing fields in older records stay unknown
/// rather than being reported as clean or known.
#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ProvenanceFields {
    #[serde(default)]
    pub lua_dirty_known: Option<bool>,
    #[serde(default)]
    pub lua_short_revision: Option<String>,
    #[serde(default)]
    pub dirty_status: Option<String>,
    #[serde(default)]
    pub clean: Option<bool>,
    #[serde(default)]
    pub unknown: Option<bool>,
    #[serde(default)]
    pub identity_known: Option<bool>,
    #[serde(default)]
    pub dirty_contents_known: Option<bool>,
    #[serde(default)]
    pub unknown_reason: Option<String>,
    #[serde(default)]
    pub lua_content_digest: Option<String>,
    #[serde(default)]
    pub lua_dirty_digest: Option<String>,
    #[serde(default)]
    pub lua_diff_digest: Option<String>,
    #[serde(default)]
    pub lua_artifact_digest: Option<String>,
    #[serde(default)]
    pub lua_artifact_manifest: Value,
    #[serde(default)]
    pub lua_dirty_files: Value,
    #[serde(default)]
    pub lua_dirty_file_digests: Value,
    #[serde(default)]
    pub host_artifacts: Value,
    #[serde(default)]
    pub host_artifact_digest: Option<String>,
    #[serde(default)]
    pub provenance: Value,
}

impl ProvenanceFields {
    pub fn from_identity(identity: &VersionIdentity) -> Self {
        let json = identity.to_json();
        Self {
            lua_dirty_known: Some(identity.lua_dirty_known),
            lua_short_revision: identity.lua_short_revision.clone(),
            dirty_status: Some(identity.dirty_status.clone()),
            clean: Some(identity.clean),
            unknown: Some(identity.unknown),
            identity_known: Some(identity.identity_known),
            dirty_contents_known: Some(identity.dirty_contents_known),
            unknown_reason: identity.unknown_reason.clone(),
            lua_content_digest: identity.lua_content_digest.clone(),
            lua_dirty_digest: identity.lua_dirty_digest.clone(),
            lua_diff_digest: identity.lua_diff_digest.clone(),
            lua_artifact_digest: identity.lua_artifact_digest.clone(),
            lua_artifact_manifest: identity.lua_artifact_manifest.clone(),
            lua_dirty_files: identity.lua_dirty_files.clone(),
            lua_dirty_file_digests: identity.lua_dirty_file_digests.clone(),
            host_artifacts: identity.host_artifacts.clone(),
            host_artifact_digest: identity.host_artifact_digest.clone(),
            provenance: json.get("provenance").cloned().unwrap_or(Value::Null),
        }
    }

    pub fn to_public_map(&self) -> Map<String, Value> {
        let mut out = Map::new();
        out.insert("luaDirtyKnown".into(), json!(self.lua_dirty_known.unwrap_or(false)));
        out.insert("luaShortRevision".into(), json!(self.lua_short_revision));
        out.insert("dirtyStatus".into(), json!(self.dirty_status.clone().unwrap_or_else(|| "unknown".to_string())));
        out.insert("clean".into(), json!(self.clean.unwrap_or(false)));
        out.insert("unknown".into(), json!(self.unknown.unwrap_or(true)));
        out.insert("identityKnown".into(), json!(self.identity_known.unwrap_or(false)));
        out.insert("dirtyContentsKnown".into(), json!(self.dirty_contents_known.unwrap_or(false)));
        out.insert("unknownReason".into(), json!(self.unknown_reason));
        out.insert("luaContentDigest".into(), json!(self.lua_content_digest));
        out.insert("luaDirtyDigest".into(), json!(self.lua_dirty_digest));
        out.insert("luaDiffDigest".into(), json!(self.lua_diff_digest));
        out.insert("luaArtifactDigest".into(), json!(self.lua_artifact_digest));
        out.insert("luaArtifactManifest".into(), self.lua_artifact_manifest.clone());
        out.insert("luaDirtyFiles".into(), self.lua_dirty_files.clone());
        out.insert("luaDirtyFileDigests".into(), self.lua_dirty_file_digests.clone());
        out.insert("hostArtifacts".into(), self.host_artifacts.clone());
        out.insert("hostArtifactDigest".into(), json!(self.host_artifact_digest));
        out.insert("provenance".into(), self.provenance.clone());
        out
    }
}

fn merge_provenance_fields(value: &mut Value, fields: &ProvenanceFields) {
    if let Some(object) = value.as_object_mut() {
        for (key, field) in fields.to_public_map() {
            object.insert(key, field);
        }
    }
}

/// A stored baseline snapshot. The XML is immutable once captured; releasing a snapshot removes the record.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SnapshotRecord {
    pub id: String,
    /// "open", "character", "xml", "parts", "reference", "snapshot" or "experiment".
    pub source: String,
    pub name: String,
    pub created_at: String,
    /// Unix seconds, for sorting.
    pub timestamp: u64,
    #[serde(default)]
    pub engine_version: Option<String>,
    #[serde(default)]
    pub game_version: Option<String>,
    #[serde(default)]
    pub data_revision: Option<String>,
    #[serde(default)]
    pub lua_revision: Option<String>,
    #[serde(default)]
    pub lua_dirty: Value,
    #[serde(default)]
    pub lua_checkout: Option<serde_json::Value>,
    #[serde(default)]
    pub fork_version: Option<String>,
    #[serde(default)]
    pub fork_revision: Option<String>,
    #[serde(flatten)]
    pub provenance_fields: ProvenanceFields,
    pub xml_hash: String,
    pub xml: String,
    #[serde(default)]
    pub metadata: Value,
    #[serde(default)]
    pub summary: Option<Value>,
    #[serde(default)]
    pub note: Option<String>,
}

impl SnapshotRecord {
    /// The metadata clients see; full XML only when asked.
    pub fn public_json(&self, include_xml: bool) -> Value {
        let mut value = json!({
            "id": self.id,
            "source": self.source,
            "name": self.name,
            "createdAt": self.created_at,
            "timestamp": self.timestamp,
            "engineVersion": self.engine_version,
            "gameVersion": self.game_version,
            "dataRevision": self.data_revision,
            "luaRevision": self.lua_revision,
            "luaDirty": self.lua_dirty,
            "luaCheckout": self.lua_checkout,
            "forkVersion": self.fork_version,
            "forkRevision": self.fork_revision,
            "xmlHash": self.xml_hash,
            "xmlLength": self.xml.len(),
            "metadata": self.metadata,
            "summary": self.summary,
            "note": self.note,
        });
        merge_provenance_fields(&mut value, &self.provenance_fields);
        if include_xml {
            value["xml"] = json!(self.xml);
        }
        value
    }

    pub fn stored_identity_json(&self) -> Value {
        let mut value = json!({
            "engineVersion": self.engine_version,
            "gameVersion": self.game_version,
            "dataRevision": self.data_revision,
            "luaRevision": self.lua_revision,
            "luaDirty": self.lua_dirty,
            "luaCheckout": self.lua_checkout,
            "forkVersion": self.fork_version,
            "forkRevision": self.fork_revision,
        });
        merge_provenance_fields(&mut value, &self.provenance_fields);
        value
    }
}

/// What an experiment or evaluation was based on, with enough detail to find or reproduce the baseline.
#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct BaselineRecord {
    pub source: String,
    /// The immutable snapshot this baseline *is*, when source is "snapshot". Parentage of a parts-derived baseline
    /// belongs in `parent_snapshot_id`, never here.
    #[serde(default)]
    pub snapshot_id: Option<String>,
    /// The snapshot a parts-derived baseline was built on, when it differs from the evaluated baseline itself.
    #[serde(default)]
    pub parent_snapshot_id: Option<String>,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub xml_hash: Option<String>,
    /// The exact evaluated baseline XML, retained for every source so later results stay reproducible after a
    /// snapshot is released.
    #[serde(default)]
    pub xml: Option<String>,
    #[serde(default)]
    pub character: Option<Value>,
    #[serde(default)]
    pub metadata: Value,
    #[serde(default)]
    pub summary: Option<Value>,
    /// The baseline's own stored identity/provenance, kept separate from the result's executing identity.
    #[serde(default)]
    pub identity: Value,
}

impl BaselineRecord {
    pub fn public_json(&self) -> Value {
        json!({
            "source": self.source,
            "snapshotId": self.snapshot_id,
            "parentSnapshotId": self.parent_snapshot_id,
            "name": self.name,
            "xmlHash": self.xml_hash,
            "hasXml": self.xml.as_ref().is_some_and(|xml| !xml.is_empty()),
            "metadata": self.metadata,
            "summary": self.summary,
            "identity": self.identity,
        })
    }
}

/// One stored experiment or evaluation: its baseline, operations, context and results.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ExperimentRecord {
    pub id: String,
    /// "evaluate_changes", "evaluate_many" or "compare_snapshots".
    pub kind: String,
    pub created_at: String,
    pub timestamp: u64,
    #[serde(default)]
    pub baseline: BaselineRecord,
    #[serde(default)]
    pub operations: Vec<Value>,
    #[serde(default)]
    pub alternatives: Vec<Value>,
    /// Snapshot comparison targets, retaining each target's evaluated XML independently of snapshot lifetime.
    #[serde(default)]
    pub targets: Vec<Value>,
    #[serde(default)]
    pub settings: Value,
    #[serde(default)]
    pub engine_version: Option<String>,
    #[serde(default)]
    pub game_version: Option<String>,
    #[serde(default)]
    pub data_revision: Option<String>,
    #[serde(default)]
    pub lua_revision: Option<String>,
    #[serde(default)]
    pub lua_dirty: Value,
    #[serde(default)]
    pub lua_checkout: Option<serde_json::Value>,
    #[serde(default)]
    pub fork_version: Option<String>,
    #[serde(default)]
    pub fork_revision: Option<String>,
    #[serde(flatten)]
    pub provenance_fields: ProvenanceFields,
    #[serde(default)]
    pub results: Value,
    #[serde(default)]
    pub notes: Option<String>,
}

impl ExperimentRecord {
    /// Compact row for `list_experiments` (results left out unless asked).
    pub fn summary_json(&self, include_results: bool) -> Value {
        let mut value = json!({
            "id": self.id,
            "kind": self.kind,
            "createdAt": self.created_at,
            "timestamp": self.timestamp,
            "baseline": self.baseline.public_json(),
            "operations": self.operations.len(),
            "alternatives": self.alternatives.len(),
            "targets": self.targets.iter().map(|target| {
                let mut target = target.clone();
                if let Some(fields) = target.as_object_mut() {
                    fields.remove("xml");
                }
                target
            }).collect::<Vec<_>>(),
            "settings": self.settings,
            "engineVersion": self.engine_version,
            "gameVersion": self.game_version,
            "dataRevision": self.data_revision,
            "luaRevision": self.lua_revision,
            "luaDirty": self.lua_dirty,
            "luaCheckout": self.lua_checkout,
            "forkVersion": self.fork_version,
            "forkRevision": self.fork_revision,
            "notes": self.notes,
        });
        merge_provenance_fields(&mut value, &self.provenance_fields);
        if include_results {
            value["results"] = self.results.clone();
        }
        value
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PriceRecord {
    pub id: String,
    pub created_at: String,
    pub timestamp: u64,
    #[serde(default)]
    pub source: Option<String>,
    #[serde(default)]
    pub league: Option<String>,
    #[serde(default)]
    pub note: Option<String>,
    #[serde(default)]
    pub data: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct CraftOutcomeRecord {
    pub id: String,
    pub created_at: String,
    pub timestamp: u64,
    pub tool: String,
    #[serde(default)]
    pub note: Option<String>,
    #[serde(default)]
    pub data: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct NoteRecord {
    pub id: String,
    pub created_at: String,
    pub timestamp: u64,
    pub text: String,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub data: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ComparisonPresentation {
    pub id: String,
    pub title: String,
    pub created_at: String,
    pub timestamp: u64,
    #[serde(default)]
    pub metrics: Vec<String>,
    #[serde(default)]
    pub rows: Value,
    #[serde(default)]
    pub notes: Option<String>,
    #[serde(default)]
    pub experiment_ids: Vec<String>,
    #[serde(default)]
    pub snapshot_ids: Vec<String>,
    #[serde(default)]
    pub payload: Value,
}

fn default_version() -> u32 {
    WORKSPACE_VERSION
}

/// The whole workspace file. Unknown fields are ignored, so a newer file still opens.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceData {
    #[serde(default = "default_version")]
    pub version: u32,
    #[serde(default)]
    pub snapshots: BTreeMap<String, SnapshotRecord>,
    #[serde(default)]
    pub experiments: Vec<ExperimentRecord>,
    #[serde(default)]
    pub prices: Vec<PriceRecord>,
    #[serde(default)]
    pub craft_outcomes: Vec<CraftOutcomeRecord>,
    #[serde(default)]
    pub notes: Vec<NoteRecord>,
    #[serde(default)]
    pub comparisons: Vec<ComparisonPresentation>,
}

impl Default for WorkspaceData {
    fn default() -> Self {
        WorkspaceData {
            version: WORKSPACE_VERSION,
            snapshots: BTreeMap::new(),
            experiments: Vec::new(),
            prices: Vec::new(),
            craft_outcomes: Vec::new(),
            notes: Vec::new(),
            comparisons: Vec::new(),
        }
    }
}

impl WorkspaceData {
    pub fn add_snapshot(&mut self, record: SnapshotRecord) -> Result<(), String> {
        if record.id.trim().is_empty() {
            return Err("a snapshot needs an id".to_string());
        }
        if self.snapshots.contains_key(&record.id) {
            return Err(format!("a snapshot named '{}' already exists; snapshots are immutable", record.id));
        }
        self.snapshots.insert(record.id.clone(), record);
        Ok(())
    }

    pub fn snapshot(&self, id: &str) -> Result<&SnapshotRecord, String> {
        self.snapshots.get(id).ok_or_else(|| format!("no snapshot '{id}' in the assistant workspace"))
    }

    pub fn remove_snapshot(&mut self, id: &str) -> Result<SnapshotRecord, String> {
        self.snapshots.remove(id).ok_or_else(|| format!("no snapshot '{id}' in the assistant workspace"))
    }

    /// Removes a snapshot only after checking every stored record that depends on it. Snapshot-backed experiments
    /// have their baseline XML copied from the snapshot when an older record lacks it; derived baselines and
    /// comparison targets without their own XML block the release with an explanation before anything changes.
    pub fn release_snapshot(&mut self, id: &str) -> Result<(SnapshotRecord, Vec<Value>), String> {
        self.migrate();
        let snapshot = self.snapshots.get(id).cloned().ok_or_else(|| format!("no snapshot '{id}' in the assistant workspace"))?;
        let mut copied_baselines: Vec<usize> = Vec::new();
        let mut copied_targets: Vec<(usize, usize)> = Vec::new();
        let mut dependents: Vec<Value> = Vec::new();
        for (experiment_index, experiment) in self.experiments.iter().enumerate() {
            let baseline_refs = experiment.baseline.snapshot_id.as_deref() == Some(id)
                || experiment.baseline.parent_snapshot_id.as_deref() == Some(id);
            if baseline_refs {
                if experiment.baseline.xml.as_deref().is_some_and(|xml| !xml.is_empty()) {
                    dependents.push(json!({
                        "experimentId": experiment.id,
                        "kind": "baseline",
                        "retained": "independentBaselineXml",
                    }));
                } else if experiment.baseline.source == "snapshot" && experiment.baseline.snapshot_id.as_deref() == Some(id) {
                    copied_baselines.push(experiment_index);
                    dependents.push(json!({
                        "experimentId": experiment.id,
                        "kind": "baseline",
                        "retained": "copiedSnapshotXml",
                    }));
                } else {
                    let relation = if experiment.baseline.parent_snapshot_id.as_deref() == Some(id) { "parts-derived parent" } else { "snapshot" };
                    return Err(format!(
                        "can't release snapshot '{id}': experiment '{}' has a {relation} baseline without its own stored XML, so releasing the snapshot would make it unreproducible",
                        experiment.id
                    ));
                }
            }
            for (target_index, target) in experiment.targets.iter().enumerate() {
                let target_id = target.get("id").and_then(Value::as_str);
                let target_snapshot = target.get("snapshotId").and_then(Value::as_str);
                if target_id == Some(id) || target_snapshot == Some(id) {
                    if target.get("xml").and_then(Value::as_str).is_some_and(|xml| !xml.is_empty()) {
                        dependents.push(json!({
                            "experimentId": experiment.id,
                            "kind": "target",
                            "targetId": id,
                            "retained": "independentTargetXml",
                        }));
                    } else if target.get("kind").and_then(Value::as_str) == Some("snapshot") {
                        copied_targets.push((experiment_index, target_index));
                        dependents.push(json!({
                            "experimentId": experiment.id,
                            "kind": "target",
                            "targetId": id,
                            "retained": "copiedSnapshotXml",
                        }));
                    } else {
                        return Err(format!(
                            "can't release snapshot '{id}': experiment '{}' has a comparison target '{id}' without its own stored XML, so releasing the snapshot would make it unreproducible",
                            experiment.id
                        ));
                    }
                }
            }
        }
        for experiment_index in copied_baselines {
            let baseline = &mut self.experiments[experiment_index].baseline;
            baseline.xml = Some(snapshot.xml.clone());
            if baseline.xml_hash.is_none() {
                baseline.xml_hash = Some(snapshot.xml_hash.clone());
            }
        }
        for (experiment_index, target_index) in copied_targets {
            let target = &mut self.experiments[experiment_index].targets[target_index];
            if let Some(fields) = target.as_object_mut() {
                fields.insert("xml".into(), json!(snapshot.xml));
                fields.insert("xmlHash".into(), json!(snapshot.xml_hash));
            }
        }
        let released = self.snapshots.remove(id).ok_or_else(|| format!("no snapshot '{id}' in the assistant workspace"))?;
        Ok((released, dependents))
    }

    /// Backward-compatible normalization of stored experiments: separate parts parentage from baseline identity and
    /// recover missing baseline/target XML from still-present snapshots where possible.
    pub fn migrate(&mut self) {
        let snapshots = self.snapshots.clone();
        for experiment in &mut self.experiments {
            if experiment.baseline.source == "parts" {
                if experiment.baseline.parent_snapshot_id.is_none() {
                    experiment.baseline.parent_snapshot_id = experiment
                        .baseline
                        .snapshot_id
                        .take()
                        .or_else(|| experiment.baseline.metadata.get("baseSnapshot").and_then(Value::as_str).map(str::to_string));
                } else {
                    experiment.baseline.snapshot_id = None;
                }
            }
            if experiment.baseline.xml.as_deref().is_none_or(|xml| xml.is_empty()) {
                if experiment.baseline.source == "snapshot" {
                    if let Some(snapshot) = experiment.baseline.snapshot_id.as_deref().and_then(|id| snapshots.get(id)) {
                        experiment.baseline.xml = Some(snapshot.xml.clone());
                        if experiment.baseline.xml_hash.is_none() {
                            experiment.baseline.xml_hash = Some(snapshot.xml_hash.clone());
                        }
                    }
                }
            }
            if experiment.baseline.xml_hash.is_none() {
                if let Some(xml) = &experiment.baseline.xml {
                    experiment.baseline.xml_hash = Some(hash_xml(xml));
                }
            }
            if experiment.kind == "compare_snapshots" {
                let mut known: BTreeSet<String> = experiment
                    .targets
                    .iter()
                    .filter_map(|target| target.get("id").and_then(Value::as_str).map(str::to_string))
                    .collect();
                if let Some(comparisons) = experiment.results.get("comparisons").and_then(Value::as_array) {
                    for comparison in comparisons {
                        let Some(target_id) = comparison.get("id").and_then(Value::as_str) else { continue };
                        if known.contains(target_id) {
                            continue;
                        }
                        let kind = comparison.get("kind").and_then(Value::as_str).unwrap_or("");
                        if kind == "snapshot" {
                            if let Some(snapshot) = snapshots.get(target_id) {
                                experiment.targets.push(json!({
                                    "kind": kind,
                                    "id": target_id,
                                    "source": comparison.get("source"),
                                    "name": comparison.get("name"),
                                    "xmlHash": snapshot.xml_hash,
                                    "xml": snapshot.xml,
                                }));
                                known.insert(target_id.to_string());
                            }
                        }
                    }
                }
            }
        }
        if self.version < WORKSPACE_VERSION {
            self.version = WORKSPACE_VERSION;
        }
    }

    pub fn add_experiment(&mut self, record: ExperimentRecord) -> Result<(), String> {
        if self.experiments.iter().any(|existing| existing.id == record.id) {
            return Err(format!("an experiment named '{}' already exists", record.id));
        }
        self.experiments.push(record);
        Ok(())
    }

    pub fn experiment(&self, id: &str) -> Result<&ExperimentRecord, String> {
        self.experiments.iter().find(|record| record.id == id).ok_or_else(|| format!("no experiment '{id}' in the assistant workspace"))
    }

    pub fn add_price(&mut self, record: PriceRecord) {
        self.prices.push(record);
    }

    pub fn add_craft_outcome(&mut self, record: CraftOutcomeRecord) {
        self.craft_outcomes.push(record);
    }

    pub fn add_note(&mut self, record: NoteRecord) {
        self.notes.push(record);
    }

    pub fn add_comparison(&mut self, record: ComparisonPresentation) {
        self.comparisons.push(record);
    }
}

/// Resolves the workspace file path: an explicit override first, then the platform's user configuration folder,
/// then a folder under the temporary directory.
pub fn resolve_path(override_value: Option<&str>) -> PathBuf {
    if let Some(value) = override_value.map(str::trim).filter(|value| !value.is_empty()) {
        return PathBuf::from(value);
    }
    #[cfg(target_os = "windows")]
    {
        if let Some(appdata) = std::env::var_os("APPDATA").filter(|value| !value.is_empty()) {
            return PathBuf::from(appdata).join("path-of-slop").join("assistant-state.json");
        }
    }
    #[cfg(target_os = "macos")]
    {
        if let Some(home) = std::env::var_os("HOME").filter(|value| !value.is_empty()) {
            return PathBuf::from(home).join("Library").join("Application Support").join("path-of-slop").join("assistant-state.json");
        }
    }
    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    {
        if let Some(config) = std::env::var_os("XDG_CONFIG_HOME").filter(|value| !value.is_empty()) {
            return PathBuf::from(config).join("path-of-slop").join("assistant-state.json");
        }
        if let Some(home) = std::env::var_os("HOME").filter(|value| !value.is_empty()) {
            return PathBuf::from(home).join(".config").join("path-of-slop").join("assistant-state.json");
        }
    }
    std::env::temp_dir().join("path-of-slop").join("assistant-state.json")
}

/// The workspace file for this process: `PATH_OF_SLOP_ASSISTANT_STATE` wins when set.
pub fn default_path() -> PathBuf {
    let override_value = std::env::var("PATH_OF_SLOP_ASSISTANT_STATE").ok();
    resolve_path(override_value.as_deref())
}

/// Loads the workspace at `path`; a missing file is an empty workspace, while an unreadable or malformed file is an
/// error so a later write never silently discards saved work.
pub fn load_from(path: &Path) -> Result<WorkspaceData, String> {
    match fs::read_to_string(path) {
        Ok(text) => {
            let mut data: WorkspaceData = serde_json::from_str(&text).map_err(|error| format!("the assistant workspace {} isn't valid JSON: {error}", path.display()))?;
            if data.version == 0 {
                data.version = WORKSPACE_VERSION;
            }
            data.migrate();
            Ok(data)
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(WorkspaceData::default()),
        Err(error) => Err(format!("can't read the assistant workspace {}: {error}", path.display())),
    }
}

fn temp_sibling(path: &Path) -> PathBuf {
    let name = path.file_name().and_then(|name| name.to_str()).unwrap_or("assistant-state.json");
    let counter = ID_COUNTER.fetch_add(1, Ordering::Relaxed);
    path.with_file_name(format!(".{name}.{}.{}.tmp", std::process::id(), counter))
}

fn backup_sibling(path: &Path) -> PathBuf {
    let name = path.file_name().and_then(|name| name.to_str()).unwrap_or("assistant-state.json");
    let counter = ID_COUNTER.fetch_add(1, Ordering::Relaxed);
    path.with_file_name(format!(".{name}.{}.{}.bak", std::process::id(), counter))
}

/// Moves `temporary` over `path` without losing the existing file if the final rename fails: if the direct rename
/// fails (Windows won't replace an existing file), the old file is moved aside first, the temporary file takes its
/// place, and the old file is moved back if that rename fails.
fn replace_with(path: &Path, temporary: &Path, rename: &mut dyn FnMut(&Path, &Path) -> std::io::Result<()>) -> Result<(), String> {
    match rename(temporary, path) {
        Ok(()) => Ok(()),
        Err(first_error) => {
            if !path.exists() {
                return Err(format!("can't save the assistant workspace {}: {first_error}", path.display()));
            }
            let backup = backup_sibling(path);
            if let Err(error) = rename(path, &backup) {
                return Err(format!(
                    "can't save the assistant workspace {}: {first_error}; can't move the existing file aside: {error}",
                    path.display()
                ));
            }
            match rename(temporary, path) {
                Ok(()) => {
                    let _ = fs::remove_file(&backup);
                    Ok(())
                }
                Err(second_error) => match rename(&backup, path) {
                    Ok(()) => Err(format!(
                        "can't save the assistant workspace {}: {second_error}; the existing file was kept",
                        path.display()
                    )),
                    Err(restore_error) => Err(format!(
                        "can't save the assistant workspace {}: {second_error}; putting the existing file back from {} failed: {restore_error}",
                        path.display(),
                        backup.display()
                    )),
                },
            }
        }
    }
}

/// Writes the workspace to `path`, creating parent folders and replacing the file without losing an existing
/// workspace if replacement fails.
pub fn save_to(path: &Path, data: &WorkspaceData) -> Result<(), String> {
    save_to_with(path, data, &mut |from, to| fs::rename(from, to))
}

fn save_to_with(path: &Path, data: &WorkspaceData, rename: &mut dyn FnMut(&Path, &Path) -> std::io::Result<()>) -> Result<(), String> {
    if let Some(parent) = path.parent().filter(|parent| !parent.as_os_str().is_empty()) {
        fs::create_dir_all(parent).map_err(|error| format!("can't make the assistant workspace folder {}: {error}", parent.display()))?;
    }
    let json = serde_json::to_string_pretty(data).map_err(|error| format!("can't encode the assistant workspace: {error}"))?;
    let temporary = temp_sibling(path);
    let written = fs::File::create(&temporary).and_then(|mut file| {
        file.write_all(json.as_bytes())?;
        file.sync_all()
    });
    if let Err(error) = written {
        let _ = fs::remove_file(&temporary);
        return Err(format!("can't write the assistant workspace {}: {error}", path.display()));
    }
    let result = replace_with(path, &temporary, rename);
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result
}

/// Reads the current workspace under the store lock.
pub fn read<T>(work: impl FnOnce(&WorkspaceData) -> Result<T, String>) -> Result<T, String> {
    let _guard = STORE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let path = default_path();
    let data = load_from(&path)?;
    work(&data)
}

/// Loads the current workspace, lets `work` change it and saves it. A failed `work` or save leaves the previous
/// file as it was.
pub fn update<T>(work: impl FnOnce(&mut WorkspaceData) -> Result<T, String>) -> Result<T, String> {
    let _guard = STORE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let path = default_path();
    let mut data = load_from(&path)?;
    let result = work(&mut data)?;
    save_to(&path, &data)?;
    Ok(result)
}

/// Saves one snapshot, rejecting an id that is already in the workspace.
pub fn save_snapshot(record: SnapshotRecord) -> Result<SnapshotRecord, String> {
    update(|data| {
        data.add_snapshot(record.clone())?;
        Ok(record)
    })
}

pub fn load_snapshot(id: &str) -> Result<SnapshotRecord, String> {
    read(|data| data.snapshot(id).cloned())
}

pub fn release_snapshot(id: &str) -> Result<SnapshotRecord, String> {
    update(|data| data.release_snapshot(id).map(|(released, _)| released))
}

pub fn release_snapshot_detailed(id: &str) -> Result<(SnapshotRecord, Vec<Value>), String> {
    update(|data| data.release_snapshot(id))
}

pub fn append_experiment(record: ExperimentRecord) -> Result<(), String> {
    update(|data| data.add_experiment(record))
}

pub fn append_price(record: PriceRecord) -> Result<(), String> {
    update(|data| {
        data.add_price(record);
        Ok(())
    })
}

pub fn append_craft_outcome(record: CraftOutcomeRecord) -> Result<(), String> {
    update(|data| {
        data.add_craft_outcome(record);
        Ok(())
    })
}

pub fn append_note(record: NoteRecord) -> Result<(), String> {
    update(|data| {
        data.add_note(record);
        Ok(())
    })
}

pub fn append_comparison(record: ComparisonPresentation) -> Result<(), String> {
    update(|data| {
        data.add_comparison(record);
        Ok(())
    })
}

/// Small summary of the workspace file and what it holds.
pub fn info() -> Value {
    let path = default_path();
    match read(|data| {
        Ok(json!({
            "path": path.to_string_lossy().into_owned(),
            "exists": path.is_file(),
            "version": data.version,
            "snapshots": data.snapshots.len(),
            "experiments": data.experiments.len(),
            "prices": data.prices.len(),
            "craftOutcomes": data.craft_outcomes.len(),
            "notes": data.notes.len(),
            "comparisons": data.comparisons.len(),
        }))
    }) {
        Ok(value) => value,
        Err(error) => json!({ "path": path.to_string_lossy().into_owned(), "error": error }),
    }
}

/// Whether `current_xml` differs from the XML a snapshot or experiment baseline was captured from.
pub fn baseline_changed(stored_xml: &str, current_xml: &str) -> bool {
    stored_xml != current_xml
}

/// Hex SHA-256 of a build's XML, for identifying an immutable baseline without storing it twice in metadata.
pub fn hash_xml(xml: &str) -> String {
    let digest = Sha256::digest(xml.as_bytes());
    let mut out = String::with_capacity(64);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(out, "{byte:02x}");
    }
    out
}

/// A fresh id that stays unique across processes and rapid calls: `<prefix>_<seconds>_<nanos>_<counter>`.
pub fn new_id(prefix: &str) -> String {
    let duration = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let counter = ID_COUNTER.fetch_add(1, Ordering::Relaxed);
    format!("{prefix}_{}_{}_{}", duration.as_secs(), duration.subsec_nanos(), counter)
}

/// Current Unix seconds and an ISO-8601 UTC timestamp.
pub fn now_timestamp() -> (u64, String) {
    let seconds = SystemTime::now().duration_since(UNIX_EPOCH).map(|duration| duration.as_secs()).unwrap_or(0);
    (seconds, iso_utc(seconds))
}

/// Seconds since the Unix epoch as `YYYY-MM-DDTHH:MM:SSZ`.
pub fn iso_utc(seconds: u64) -> String {
    let days = (seconds / 86_400) as i64;
    let rest = seconds % 86_400;
    let (year, month, day) = civil_from_days(days);
    format!("{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z", rest / 3600, (rest % 3600) / 60, rest % 60)
}

fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let year = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let month = (if mp < 10 { mp + 3 } else { mp - 9 }) as u32;
    (if month <= 2 { year + 1 } else { year }, month, day)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(label: &str) -> PathBuf {
        std::env::temp_dir().join(format!("path-of-slop-assistant-state-{label}-{}-{}", std::process::id(), new_id("t")))
    }

    fn sample_snapshot(id: &str, xml: &str) -> SnapshotRecord {
        let (timestamp, created_at) = now_timestamp();
        SnapshotRecord {
            id: id.to_string(),
            source: "open".to_string(),
            name: "Knight".to_string(),
            created_at,
            timestamp,
            engine_version: Some("0.27.0".to_string()),
            game_version: Some("0.3.0".to_string()),
            data_revision: Some("rev-a".to_string()),
            lua_revision: Some("abc123".to_string()),
            lua_dirty: json!(false),
            lua_checkout: Some(json!({ "revision": "abc123", "dirty": false })),
            fork_version: Some("0.1.0".to_string()),
            fork_revision: Some("abc123".to_string()),
            provenance_fields: ProvenanceFields::default(),
            xml_hash: hash_xml(xml),
            xml: xml.to_string(),
            metadata: json!({ "level": 71 }),
            summary: Some(json!({ "stats": { "Life": 1234 } })),
            note: Some("baseline".to_string()),
        }
    }

    #[test]
    fn workspace_round_trips_every_record_kind() {
        let path = scratch("roundtrip").join("nested").join("assistant-state.json");
        let mut workspace = WorkspaceData::default();
        let xml = "<PathOfBuilding2><Build level=\"71\" /></PathOfBuilding2>";
        workspace.add_snapshot(sample_snapshot("snap_a", xml)).unwrap();
        assert!(workspace.add_snapshot(sample_snapshot("snap_a", xml)).unwrap_err().contains("immutable"));
        workspace
            .add_experiment(ExperimentRecord {
                id: "exp_a".to_string(),
                kind: "evaluate_changes".to_string(),
                created_at: "2026-12-22T00:00:00Z".to_string(),
                timestamp: 1,
                baseline: BaselineRecord {
                    source: "snapshot".to_string(),
                    snapshot_id: Some("snap_a".to_string()),
                    xml_hash: Some(hash_xml(xml)),
                    xml: Some(xml.to_string()),
                    name: Some("Knight".to_string()),
                    ..Default::default()
                },
                operations: vec![json!({ "cmd": "config.set", "var": "enemyLevel", "value": 80 })],
                alternatives: vec![],
                targets: vec![],
                settings: json!({ "operations": [] }),
                engine_version: Some("0.27.0".to_string()),
                game_version: None,
                data_revision: None,
                lua_revision: None,
                lua_dirty: Value::Null,
                lua_checkout: None,
                fork_version: Some("0.1.0".to_string()),
                fork_revision: Some("abc123".to_string()),
                provenance_fields: ProvenanceFields::default(),
                results: json!({ "before": { "stats": { "Life": 1 } }, "after": { "stats": { "Life": 2 } } }),
                notes: Some("note".to_string()),
            })
            .unwrap();
        workspace.add_price(PriceRecord {
            id: "price_1".to_string(),
            created_at: "2026-12-22T00:00:00Z".to_string(),
            timestamp: 1,
            source: Some("cache".to_string()),
            league: Some("Standard".to_string()),
            note: None,
            data: json!({ "currency": "chaos", "amount": 12 }),
        });
        workspace.add_craft_outcome(CraftOutcomeRecord {
            id: "craft_1".to_string(),
            created_at: "2026-12-22T00:00:00Z".to_string(),
            timestamp: 1,
            tool: "simulate_craft".to_string(),
            note: None,
            data: json!({ "outcomes": [] }),
        });
        workspace.add_note(NoteRecord {
            id: "note_1".to_string(),
            created_at: "2026-12-22T00:00:00Z".to_string(),
            timestamp: 1,
            text: "check resistances".to_string(),
            tags: vec!["plan".to_string()],
            data: Value::Null,
        });
        workspace.add_comparison(ComparisonPresentation {
            id: "cmp_1".to_string(),
            title: "Knight options".to_string(),
            created_at: "2026-12-22T00:00:00Z".to_string(),
            timestamp: 1,
            metrics: vec!["Life".to_string(), "CombinedDPS".to_string()],
            rows: json!([{ "id": "exp_a", "Life": 2 }]),
            notes: Some("best".to_string()),
            experiment_ids: vec!["exp_a".to_string()],
            snapshot_ids: vec!["snap_a".to_string()],
            payload: Value::Null,
        });

        save_to(&path, &workspace).unwrap();
        let loaded = load_from(&path).unwrap();
        assert_eq!(loaded, workspace);
        assert_eq!(loaded.snapshot("snap_a").unwrap().xml, xml);
        assert_eq!(loaded.experiment("exp_a").unwrap().operations[0]["cmd"], "config.set");
        // Missing and malformed files behave differently: absent is empty, corrupt is an error.
        assert_eq!(load_from(&scratch("missing")).unwrap(), WorkspaceData::default());
        let corrupt = scratch("corrupt");
        fs::write(&corrupt, "{ not json").unwrap();
        assert!(load_from(&corrupt).unwrap_err().contains("isn't valid JSON"));
        fs::remove_file(&corrupt).unwrap();
        let _ = fs::remove_dir_all(path.parent().unwrap().parent().unwrap());
    }

    #[test]
    fn snapshots_are_immutable_and_release_removes_them() {
        let mut workspace = WorkspaceData::default();
        workspace.add_snapshot(sample_snapshot("snap_a", "<PathOfBuilding2 />")).unwrap();
        assert!(workspace.remove_snapshot("snap_a").is_ok());
        assert!(workspace.snapshot("snap_a").is_err());
        assert!(workspace.remove_snapshot("snap_a").is_err());
    }

    #[test]
    fn baseline_changes_when_the_xml_does_and_hashes_identify_it() {
        let xml = "<PathOfBuilding2><Build level=\"71\" /></PathOfBuilding2>";
        let edited = xml.replace("71", "72");
        assert!(!baseline_changed(xml, xml));
        assert!(baseline_changed(xml, &edited));
        assert_eq!(hash_xml(xml), hash_xml(xml));
        assert_ne!(hash_xml(xml), hash_xml(&edited));
        assert_eq!(hash_xml(xml).len(), 64);
    }

    #[test]
    fn the_environment_override_wins_for_the_state_path() {
        assert_eq!(resolve_path(Some("/tmp/custom.json")), PathBuf::from("/tmp/custom.json"));
        assert_eq!(resolve_path(Some("   ")), resolve_path(None));
        assert!(resolve_path(None).ends_with("assistant-state.json"));
    }

    #[test]
    fn save_replaces_an_existing_workspace_without_leaving_temps() {
        let dir = scratch("replace").join("dir");
        let path = dir.join("assistant-state.json");
        let old = WorkspaceData::default();
        let mut new = WorkspaceData::default();
        let mut snapshot = sample_snapshot("snap", "<PathOfBuilding2 />");
        snapshot.fork_revision = Some("rev-new".to_string());
        new.add_snapshot(snapshot).unwrap();
        save_to(&path, &old).unwrap();
        save_to(&path, &new).unwrap();
        assert_eq!(load_from(&path).unwrap(), new);
        let leftovers: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .filter_map(|entry| entry.ok())
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .filter(|name| name != "assistant-state.json")
            .collect();
        assert!(leftovers.is_empty(), "unexpected temporary files: {leftovers:?}");
        let _ = fs::remove_dir_all(path.parent().unwrap().parent().unwrap());
    }

    #[test]
    fn failed_save_and_update_leave_the_previous_workspace_content() {
        let dir = scratch("failed-save").join("dir");
        let path = dir.join("assistant-state.json");
        let mut original = WorkspaceData::default();
        original.add_snapshot(sample_snapshot("keep", "<PathOfBuilding2 />")).unwrap();
        save_to(&path, &original).unwrap();
        let original_text = fs::read_to_string(&path).unwrap();
        // The update closure can fail before saving; the old file stays.
        let result: Result<(), String> = Err("the update failed".to_string());
        assert!(result.is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), original_text);
        assert_eq!(load_from(&path).unwrap(), original);
        // A replacement failure also keeps the old file and cleans up the temp file.
        let mut replacement = WorkspaceData::default();
        assert!(save_to_with(&path, &replacement, &mut |_, _| {
            Err(std::io::Error::new(std::io::ErrorKind::PermissionDenied, "can't replace"))
        })
        .unwrap_err()
        .contains("can't save"));
        replacement.add_snapshot(sample_snapshot("new", "<PathOfBuilding2 />")).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), original_text);
        assert_eq!(load_from(&path).unwrap(), original);
        let leftovers: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .filter_map(|entry| entry.ok())
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .filter(|name| name != "assistant-state.json")
            .collect();
        assert!(leftovers.is_empty(), "unexpected leftovers: {leftovers:?}");
        let _ = fs::remove_dir_all(path.parent().unwrap().parent().unwrap());
    }

    #[test]
    fn replacement_restores_the_existing_workspace_when_the_final_rename_fails() {
        let dir = scratch("restore").join("dir");
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("assistant-state.json");
        let temporary = dir.join("new.tmp");
        fs::write(&path, "old workspace").unwrap();
        fs::write(&temporary, "new workspace").unwrap();
        let mut calls = 0usize;
        let mut failing = |from: &Path, to: &Path| -> std::io::Result<()> {
            calls += 1;
            match calls {
                // Simulate a platform that refuses to rename over an existing file.
                1 => Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, "destination exists")),
                // The temporary file can't take the old file's place.
                2 => fs::rename(from, to),
                3 => Err(std::io::Error::new(std::io::ErrorKind::PermissionDenied, "simulated failure")),
                _ => fs::rename(from, to),
            }
        };
        let error = replace_with(&path, &temporary, &mut failing).unwrap_err();
        assert!(error.contains("existing file was kept"), "{error}");
        assert_eq!(fs::read_to_string(&path).unwrap(), "old workspace");
        assert_eq!(fs::read_to_string(&temporary).unwrap(), "new workspace");
        let leftovers: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .filter_map(|entry| entry.ok())
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .filter(|name| name.ends_with(".bak"))
            .collect();
        assert!(leftovers.is_empty(), "backup should be restored, not left: {leftovers:?}");
        let _ = fs::remove_dir_all(path.parent().unwrap().parent().unwrap());
    }

    #[test]
    fn replacement_falls_back_to_a_backup_and_removes_it_on_success() {
        let dir = scratch("fallback").join("dir");
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("assistant-state.json");
        let temporary = dir.join("new.tmp");
        fs::write(&path, "old workspace").unwrap();
        fs::write(&temporary, "new workspace").unwrap();
        let mut calls = 0usize;
        let mut fallback = |from: &Path, to: &Path| -> std::io::Result<()> {
            calls += 1;
            if calls == 1 {
                Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, "destination exists"))
            } else {
                fs::rename(from, to)
            }
        };
        replace_with(&path, &temporary, &mut fallback).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "new workspace");
        assert_eq!(calls, 3, "direct rename, move old aside, move temp in");
        let leftovers: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .filter_map(|entry| entry.ok())
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .filter(|name| name.ends_with(".bak") || name.ends_with(".tmp"))
            .collect();
        assert!(leftovers.is_empty(), "backup/temp should be cleaned: {leftovers:?}");
        let _ = fs::remove_dir_all(path.parent().unwrap().parent().unwrap());
    }

    #[test]
    fn snapshot_release_migrates_snapshot_baselines_and_blocks_unrecoverable_parts_dependencies() {
        let xml = "<PathOfBuilding2><Build level=\"71\" /></PathOfBuilding2>";
        let mut workspace = WorkspaceData::default();
        workspace.add_snapshot(sample_snapshot("snap_parent", xml)).unwrap();
        let experiment = |id: &str, source: &str, snapshot_id: Option<&str>, parent_snapshot_id: Option<&str>, baseline_xml: Option<&str>| ExperimentRecord {
            id: id.to_string(),
            kind: "evaluate_changes".to_string(),
            created_at: "2026-12-22T00:00:00Z".to_string(),
            timestamp: 1,
            baseline: BaselineRecord {
                source: source.to_string(),
                snapshot_id: snapshot_id.map(str::to_string),
                parent_snapshot_id: parent_snapshot_id.map(str::to_string),
                name: Some("Knight".to_string()),
                xml_hash: baseline_xml.map(hash_xml),
                xml: baseline_xml.map(str::to_string),
                character: None,
                metadata: json!({}),
                summary: None,
                identity: Value::Null,
            },
            operations: vec![],
            alternatives: vec![],
            targets: vec![],
            settings: json!({}),
            engine_version: None,
            game_version: None,
            data_revision: None,
            lua_revision: None,
            lua_dirty: Value::Null,
            lua_checkout: None,
            fork_version: None,
            fork_revision: None,
            provenance_fields: ProvenanceFields::default(),
            results: json!({}),
            notes: None,
        };
        // A legacy snapshot-backed baseline without its own XML gets the snapshot XML during migration.
        workspace
            .add_experiment(experiment("legacy_snapshot", "snapshot", Some("snap_parent"), None, None))
            .unwrap();
        // A parts-derived baseline with parentage but no stored derived XML cannot be recovered and blocks release.
        workspace
            .add_experiment(experiment("legacy_parts", "parts", Some("snap_parent"), None, None))
            .unwrap();
        let error = workspace.release_snapshot("snap_parent").unwrap_err();
        assert!(error.contains("legacy_parts") && error.contains("unreproducible"), "{error}");
        assert!(workspace.snapshots.contains_key("snap_parent"), "a blocked release leaves the snapshot in place");

        workspace.experiments.retain(|record| record.id != "legacy_parts");
        let (released, dependents) = workspace.release_snapshot("snap_parent").unwrap();
        assert_eq!(released.id, "snap_parent");
        assert!(!workspace.snapshots.contains_key("snap_parent"));
        let legacy = workspace.experiment("legacy_snapshot").unwrap();
        assert_eq!(legacy.baseline.xml.as_deref(), Some(xml));
        assert_eq!(legacy.baseline.snapshot_id.as_deref(), Some("snap_parent"));
        assert!(!dependents.is_empty());

        // New parts-derived records carry parentage separately from the retained derived baseline XML.
        let mut workspace = WorkspaceData::default();
        workspace.add_snapshot(sample_snapshot("snap_parent", xml)).unwrap();
        let derived_xml = xml.replace("71", "72");
        workspace
            .add_experiment(experiment("parts_ok", "parts", None, Some("snap_parent"), Some(&derived_xml)))
            .unwrap();
        let (_, dependents) = workspace.release_snapshot("snap_parent").unwrap();
        assert!(dependents.iter().any(|entry| entry["experimentId"] == json!("parts_ok")));
        let derived = workspace.experiment("parts_ok").unwrap();
        assert_eq!(derived.baseline.xml.as_deref(), Some(derived_xml.as_str()));
        assert_eq!(derived.baseline.parent_snapshot_id.as_deref(), Some("snap_parent"));
        assert!(derived.baseline.snapshot_id.is_none());
    }

    #[test]
    fn loading_a_version_1_workspace_migrates_parts_parentage_and_snapshot_targets() {
        let xml = "<PathOfBuilding2><Build level=\"71\" /></PathOfBuilding2>";
        let mut workspace = WorkspaceData::default();
        workspace.version = 1;
        workspace.add_snapshot(sample_snapshot("snap_parent", xml)).unwrap();
        let legacy_parts = ExperimentRecord {
            id: "parts_legacy".to_string(),
            kind: "evaluate_changes".to_string(),
            created_at: "2026-12-22T00:00:00Z".to_string(),
            timestamp: 1,
            baseline: BaselineRecord {
                source: "parts".to_string(),
                snapshot_id: Some("snap_parent".to_string()),
                parent_snapshot_id: None,
                name: Some("Parts".to_string()),
                xml_hash: Some("derived".to_string()),
                xml: None,
                character: None,
                metadata: json!({ "baseSnapshot": "snap_parent" }),
                summary: None,
                identity: Value::Null,
            },
            operations: vec![],
            alternatives: vec![],
            targets: vec![],
            settings: json!({}),
            engine_version: None,
            game_version: None,
            data_revision: None,
            lua_revision: None,
            lua_dirty: Value::Null,
            lua_checkout: None,
            fork_version: None,
            fork_revision: None,
            provenance_fields: ProvenanceFields::default(),
            results: json!({}),
            notes: None,
        };
        workspace.add_experiment(legacy_parts).unwrap();
        let legacy_compare = ExperimentRecord {
            id: "compare_legacy".to_string(),
            kind: "compare_snapshots".to_string(),
            created_at: "2026-12-22T00:00:00Z".to_string(),
            timestamp: 1,
            baseline: BaselineRecord {
                source: "snapshot".to_string(),
                snapshot_id: Some("snap_parent".to_string()),
                parent_snapshot_id: None,
                name: Some("Parent".to_string()),
                xml_hash: Some(hash_xml(xml)),
                xml: None,
                character: None,
                metadata: json!({}),
                summary: None,
                identity: Value::Null,
            },
            operations: vec![],
            alternatives: vec![],
            targets: vec![],
            settings: json!({}),
            engine_version: None,
            game_version: None,
            data_revision: None,
            lua_revision: None,
            lua_dirty: Value::Null,
            lua_checkout: None,
            fork_version: None,
            fork_revision: None,
            provenance_fields: ProvenanceFields::default(),
            results: json!({ "comparisons": [{ "kind": "snapshot", "id": "snap_parent", "source": "snap_parent" }] }),
            notes: None,
        };
        workspace.add_experiment(legacy_compare).unwrap();
        let path = scratch("migrate").join("assistant-state.json");
        save_to(&path, &workspace).unwrap();
        let loaded = load_from(&path).unwrap();
        assert_eq!(loaded.version, WORKSPACE_VERSION);
        let parts = loaded.experiment("parts_legacy").unwrap();
        assert!(parts.baseline.snapshot_id.is_none());
        assert_eq!(parts.baseline.parent_snapshot_id.as_deref(), Some("snap_parent"));
        let compare = loaded.experiment("compare_legacy").unwrap();
        assert_eq!(compare.baseline.xml.as_deref(), Some(xml));
        assert!(compare.targets.iter().any(|target| target["id"] == json!("snap_parent") && target["xml"] == json!(xml)));
        let _ = fs::remove_dir_all(path.parent().unwrap().parent().unwrap());
    }

    #[test]
    fn legacy_records_missing_provenance_are_not_advertised_clean_or_known() {
        let xml = "<PathOfBuilding2 />";
        let legacy_snapshot: SnapshotRecord = serde_json::from_value(json!({
            "id": "snap_old", "source": "open", "name": "Old", "createdAt": "2026-12-22T00:00:00Z", "timestamp": 1,
            "engineVersion": "0.27", "luaRevision": "abc", "luaDirty": false,
            "luaCheckout": { "revision": "abc", "dirty": false },
            "xmlHash": hash_xml(xml), "xml": xml
        }))
        .unwrap();
        let public = legacy_snapshot.public_json(false);
        assert_eq!(public["luaDirty"], json!(false));
        assert_eq!(public["luaDirtyKnown"], json!(false));
        assert_eq!(public["dirtyStatus"], json!("unknown"));
        assert_eq!(public["clean"], json!(false));
        assert_eq!(public["unknown"], json!(true));
        assert_eq!(public["identityKnown"], json!(false));
        assert_eq!(public["luaContentDigest"], Value::Null);
        assert_eq!(public["luaArtifactManifest"], Value::Null);
        assert_eq!(public["hostArtifacts"], Value::Null);
        assert_eq!(public["hostArtifactDigest"], Value::Null);
        assert_eq!(public["provenance"], Value::Null);
        let identity = VersionIdentity::from_stored_json(&legacy_snapshot.stored_identity_json());
        assert_eq!(identity.lua_dirty, json!("unknown"));
        assert!(!identity.lua_dirty_known && !identity.clean && identity.unknown && !identity.identity_known);

        let legacy_experiment: ExperimentRecord = serde_json::from_value(json!({
            "id": "exp_old", "kind": "evaluate_changes", "createdAt": "2026-12-22T00:00:00Z", "timestamp": 1,
            "engineVersion": "0.27", "luaDirty": false, "results": {}
        }))
        .unwrap();
        let summary = legacy_experiment.summary_json(false);
        assert_eq!(summary["luaDirty"], json!(false));
        assert_eq!(summary["luaDirtyKnown"], json!(false));
        assert_eq!(summary["dirtyStatus"], json!("unknown"));
        assert_eq!(summary["clean"], json!(false));
        assert_eq!(summary["unknown"], json!(true));
        assert_eq!(summary["identityKnown"], json!(false));
        assert_eq!(summary["luaContentDigest"], Value::Null);
        assert_eq!(summary["hostArtifactDigest"], Value::Null);
    }

    #[test]
    fn provenance_fields_round_trip_unknown_and_dirty_content_identity() {
        let unknown = VersionIdentity::from_capabilities(&json!({
            "engineVersion": "0.27.0",
            "luaRevision": "abcdef1234567890",
            "luaDirty": "unknown",
            "luaDirtyKnown": false,
            "luaCheckout": {
                "revision": "abcdef1234567890",
                "dirtyKnown": false,
                "dirty": "unknown",
                "status": "unknown",
                "contentDigest": null,
                "unknownReason": "git status unavailable"
            }
        }));
        let fields = ProvenanceFields::from_identity(&unknown);
        let public = fields.to_public_map();
        assert_eq!(public["luaDirtyKnown"], json!(false));
        assert_eq!(public["dirtyStatus"], json!("unknown"));
        assert_eq!(public["clean"], json!(false));
        assert_eq!(public["unknown"], json!(true));
        assert_eq!(public["identityKnown"], json!(false));
        assert_eq!(public["luaContentDigest"], Value::Null);
        assert!(public["hostArtifactDigest"].is_string());
        assert!(public["provenance"].is_object());

        let dirty = VersionIdentity::from_capabilities(&json!({
            "luaRevision": "abcdef1234567890",
            "luaDirty": true,
            "luaDirtyKnown": true,
            "luaCheckout": {
                "dirty": true,
                "dirtyKnown": true,
                "status": "dirty",
                "contentDigest": "dirty-content",
                "artifactDigest": "artifact",
                "dirtyFiles": ["src/Ext/Engine/Inspect.lua"]
            }
        }));
        let dirty_fields = ProvenanceFields::from_identity(&dirty);
        let public = dirty_fields.to_public_map();
        assert_eq!(public["luaDirtyKnown"], json!(true));
        assert_eq!(public["dirtyStatus"], json!("dirty"));
        assert_eq!(public["clean"], json!(false));
        assert_eq!(public["unknown"], json!(false));
        assert_eq!(public["luaContentDigest"], json!("dirty-content"));
        assert_eq!(public["luaArtifactDigest"], json!("artifact"));
        assert_eq!(public["luaDirtyFiles"], json!(["src/Ext/Engine/Inspect.lua"]));

        // The flattened provenance fields survive JSON round trips on stored records.
        let mut record = sample_snapshot("snap_dirty", "<PathOfBuilding2 />");
        record.lua_dirty = dirty.lua_dirty.clone();
        record.provenance_fields = dirty_fields;
        let encoded = serde_json::to_value(&record).unwrap();
        let decoded: SnapshotRecord = serde_json::from_value(encoded).unwrap();
        assert_eq!(decoded, record);
        assert_eq!(decoded.public_json(false)["luaContentDigest"], json!("dirty-content"));
    }

    #[test]
    fn timestamps_are_utc_and_round_trip_in_ids() {
        assert_eq!(iso_utc(0), "1970-01-01T00:00:00Z");
        assert_eq!(iso_utc(1_700_000_000), "2023-11-14T22:13:20Z");
        let (seconds, text) = now_timestamp();
        assert!(seconds > 1_700_000_000);
        assert_eq!(text, iso_utc(seconds));
        assert_ne!(new_id("snap"), new_id("snap"));
    }
}
