//! Shared comparison presentation: builds rows from stored workspace experiments/snapshots and
//! recalculates missing metrics on demand through a caller-supplied scratch engine, keeping
//! historical values/versions separate from the executing revision.

use crate::assistant_state::{self, ComparisonPresentation, ExperimentRecord, ProvenanceFields, SnapshotRecord};
use crate::engine::{executing_versions, join_errors, string_array, MetricReading};
use serde_json::{json, Map, Value};
use std::collections::BTreeSet;

fn with_ok(mut value: Value) -> Value {
    if let Some(fields) = value.as_object_mut() {
        fields.entry("ok".to_string()).or_insert(json!(true));
    }
    value
}

fn requested_note(args: &Value) -> Option<String> {
    crate::engine::str_arg(args, &["note", "notes"]).map(str::to_string)
}

pub fn with_provenance_fields(mut value: Value, fields: &ProvenanceFields) -> Value {
    if let Some(target) = value.as_object_mut() {
        for (key, field) in fields.to_public_map() {
            target.insert(key, field);
        }
    }
    value
}

fn object_map(value: Option<&Value>) -> Map<String, Value> {
    value.and_then(Value::as_object).cloned().unwrap_or_default()
}

fn stats_map_from(value: Option<&Value>) -> Map<String, Value> {
    value.and_then(Value::as_object).cloned().unwrap_or_default()
}

fn entry_stats(entry: &Value) -> Value {
    entry
        .get("stats")
        .cloned()
        .or_else(|| entry.get("summary").and_then(|summary| summary.get("stats")).cloned())
        .unwrap_or(Value::Null)
}

fn entry_before_after(entry: &Value) -> (Value, Value) {
    let before = entry
        .get("before")
        .and_then(|before| before.get("stats").or_else(|| before.get("summary").and_then(|summary| summary.get("stats"))))
        .cloned()
        .unwrap_or(Value::Null);
    let after = entry
        .get("after")
        .and_then(|after| after.get("stats").or_else(|| after.get("summary").and_then(|summary| summary.get("stats"))))
        .cloned()
        .unwrap_or(Value::Null);
    (before, after)
}

fn record_versions(record: &ExperimentRecord) -> Value {
    with_provenance_fields(
        json!({
            "engineVersion": record.engine_version,
            "gameVersion": record.game_version,
            "dataRevision": record.data_revision,
            "luaRevision": record.lua_revision,
            "luaDirty": record.lua_dirty,
            "luaCheckout": record.lua_checkout,
            "forkVersion": record.fork_version,
            "forkRevision": record.fork_revision,
        }),
        &record.provenance_fields,
    )
}

fn snapshot_versions(snapshot: &SnapshotRecord) -> Value {
    with_provenance_fields(
        json!({
            "engineVersion": snapshot.engine_version,
            "gameVersion": snapshot.game_version,
            "dataRevision": snapshot.data_revision,
            "luaRevision": snapshot.lua_revision,
            "luaDirty": snapshot.lua_dirty,
            "luaCheckout": snapshot.lua_checkout,
            "forkVersion": snapshot.fork_version,
            "forkRevision": snapshot.fork_revision,
        }),
        &snapshot.provenance_fields,
    )
}

fn add_metric_keys(set: &mut BTreeSet<String>, value: Option<&Value>) {
    if let Some(fields) = value.and_then(Value::as_object) {
        for key in fields.keys() {
            set.insert(key.clone());
        }
    }
}

fn first_error_text(entry: &Value) -> Value {
    if let Some(error) = entry.get("error").filter(|value| !value.is_null()) {
        return error.clone();
    }
    if let Some(errors) = entry.get("errors").and_then(Value::as_array).filter(|list| !list.is_empty()) {
        return json!(join_errors(errors));
    }
    Value::Null
}

pub fn metric_deltas(base: &Map<String, Value>, target: &Map<String, Value>, metrics: &[String]) -> Map<String, Value> {
    let mut deltas = Map::new();
    for metric in metrics {
        let delta = match (base.get(metric).and_then(Value::as_f64), target.get(metric).and_then(Value::as_f64)) {
            (Some(base_value), Some(target_value)) => json!(target_value - base_value),
            _ => Value::Null,
        };
        deltas.insert(metric.clone(), delta);
    }
    deltas
}

/// Builds and stores a comparison presentation from recorded experiments, snapshots and extra rows.
/// `recalc(xml, name, metrics)` runs on a scratch engine only when a row lacks a requested metric.
pub fn present_comparison<F>(args: &Value, mut recalc: F) -> Result<Value, String>
where
    F: FnMut(&str, &str, &[String]) -> Result<(Option<MetricReading>, Value), String>,
{
    let title = crate::engine::str_arg(args, &["title", "name"]).unwrap_or("Comparison").to_string();
    let experiment_ids = string_array(args.get("experiments").or_else(|| args.get("experimentIds")));
    let snapshot_ids = string_array(args.get("snapshots").or_else(|| args.get("snapshotIds")));
    let requested_metrics = string_array(args.get("metrics").or_else(|| args.get("stats")));
    let (experiments, snapshots) = assistant_state::read(|workspace| {
        let mut experiments = Vec::new();
        for id in &experiment_ids {
            experiments.push(workspace.experiment(id)?.clone());
        }
        let mut snapshots = Vec::new();
        for id in &snapshot_ids {
            snapshots.push(workspace.snapshot(id)?.clone());
        }
        Ok((experiments, snapshots))
    })?;
    let mut rows: Vec<Value> = Vec::new();
    let mut row_sources: Vec<Option<(String, String)>> = Vec::new();
    let mut metric_set: BTreeSet<String> = requested_metrics.iter().cloned().collect();

    for record in &experiments {
        let baseline_label = record.baseline.name.clone().unwrap_or_else(|| record.id.clone());
        let historical_versions = record_versions(record);
        if record.kind == "compare_snapshots" {
            if let Some(base) = record.results.get("base") {
                let base_stats = entry_stats(base);
                let mut base_values = object_map(base.get("values"));
                if base_values.is_empty() {
                    base_values = stats_map_from(Some(&base_stats));
                }
                add_metric_keys(&mut metric_set, Some(&Value::Object(base_values.clone())));
                add_metric_keys(&mut metric_set, Some(&base_stats));
                let base_name = base.get("name").and_then(Value::as_str).unwrap_or("base").to_string();
                let source = record.baseline.xml.as_ref().filter(|xml| !xml.is_empty()).map(|xml| (xml.clone(), base_name.clone()));
                let mut row = json!({
                    "kind": "base",
                    "targetKind": base.get("kind"),
                    "id": format!("{}:base", record.id),
                    "experimentId": record.id,
                    "label": format!("{baseline_label} / base"),
                    "baseline": record.baseline.public_json(),
                    "source": base.get("source"),
                    "name": base.get("name"),
                    "supported": true,
                    "summary": base.get("summary"),
                    "stats": base_stats,
                    "values": Value::Object(base_values),
                    "deltas": {},
                    "metricInfo": base.get("metricInfo").or_else(|| record.results.get("metricInfo")),
                    "scenario": base.get("scenario").or_else(|| record.results.get("scenario")),
                    "parts": base.get("parts"),
                    "checks": base.get("checks"),
                    "historicalVersions": historical_versions,
                    "success": true,
                });
                if let Some(fields) = row.as_object_mut() {
                    if fields.get("scenario").is_some_and(Value::is_null) {
                        fields.remove("scenario");
                    }
                }
                rows.push(row);
                row_sources.push(source);
            }
            if let Some(comparisons) = record.results.get("comparisons").and_then(Value::as_array) {
                for (index, comparison) in comparisons.iter().enumerate() {
                    let target_stats = entry_stats(comparison);
                    let mut target_values = object_map(comparison.get("values"));
                    if target_values.is_empty() {
                        target_values = stats_map_from(Some(&target_stats));
                    }
                    let mut deltas = object_map(comparison.get("deltas"));
                    if deltas.is_empty() {
                        deltas = object_map(comparison.get("gaps"));
                    }
                    if deltas.is_empty() {
                        deltas = object_map(comparison.get("delta"));
                    }
                    add_metric_keys(&mut metric_set, Some(&Value::Object(target_values.clone())));
                    add_metric_keys(&mut metric_set, Some(&Value::Object(deltas.clone())));
                    add_metric_keys(&mut metric_set, Some(&target_stats));
                    let target_kind = comparison.get("kind").and_then(Value::as_str).unwrap_or("target");
                    let target_id = comparison.get("id").and_then(Value::as_str);
                    let target_source = comparison.get("source").and_then(Value::as_str);
                    let target_name = comparison.get("name").and_then(Value::as_str);
                    let label = format!(
                        "{baseline_label} / {}",
                        target_name.or(target_id).or(target_source).unwrap_or(target_kind)
                    );
                    let source = record
                        .targets
                        .iter()
                        .find(|target| {
                            let same_id = match (target_id, target.get("id").and_then(Value::as_str)) {
                                (Some(left), Some(right)) => left == right,
                                _ => false,
                            };
                            let same_source = match (target_source, target.get("source").and_then(Value::as_str)) {
                                (Some(left), Some(right)) => left == right,
                                _ => false,
                            };
                            let same_name = match (target_name, target.get("name").and_then(Value::as_str)) {
                                (Some(left), Some(right)) => left == right,
                                _ => false,
                            };
                            same_id || same_source || same_name
                        })
                        .and_then(|target| {
                            target
                                .get("xml")
                                .and_then(Value::as_str)
                                .filter(|xml| !xml.is_empty())
                                .map(|xml| (xml.to_string(), target_name.unwrap_or("Target").to_string()))
                        })
                        .or_else(|| {
                            if target_kind == "snapshot" {
                                target_id
                                    .and_then(|id| assistant_state::load_snapshot(id).ok())
                                    .map(|snapshot| (snapshot.xml, snapshot.name))
                            } else {
                                None
                            }
                        });
                    let supported = comparison.get("supported").and_then(Value::as_bool).unwrap_or(true);
                    let mut row = json!({
                        "kind": "comparison",
                        "targetKind": target_kind,
                        "id": target_id.map(|id| format!("{}:{}", record.id, id)).unwrap_or_else(|| format!("{}:target:{}", record.id, index + 1)),
                        "experimentId": record.id,
                        "targetId": target_id,
                        "source": target_source,
                        "name": target_name,
                        "label": label,
                        "baseline": record.baseline.public_json(),
                        "supported": supported,
                        "summary": comparison.get("summary"),
                        "stats": target_stats,
                        "values": Value::Object(target_values),
                        "deltas": Value::Object(deltas.clone()),
                        "gaps": comparison.get("gaps").cloned().unwrap_or(Value::Object(deltas.clone())),
                        "delta": comparison.get("delta").cloned().unwrap_or(Value::Object(deltas)),
                        "error": first_error_text(comparison),
                        "errors": comparison.get("errors"),
                        "warnings": comparison.get("warnings"),
                        "scenario": comparison.get("scenario").or_else(|| record.results.get("scenario")),
                        "metricInfo": comparison.get("metricInfo").or_else(|| record.results.get("metricInfo")),
                        "settingsAligned": comparison.get("settingsAligned"),
                        "settingsDifferences": comparison.get("settingsDifferences"),
                        "diff": comparison.get("diff"),
                        "parts": comparison.get("parts"),
                        "checks": comparison.get("checks"),
                        "xmlHash": comparison.get("xmlHash"),
                        "success": supported,
                        "historicalVersions": historical_versions,
                    });
                    if let Some(fields) = row.as_object_mut() {
                        for key in ["scenario", "metricInfo", "settingsAligned", "settingsDifferences", "diff", "parts", "checks", "xmlHash", "errors", "warnings", "error"] {
                            if fields.get(key).is_some_and(Value::is_null) {
                                fields.remove(key);
                            }
                        }
                    }
                    rows.push(row);
                    row_sources.push(source);
                }
            }
            continue;
        }
        if let Some(alternatives) = record.results.get("alternatives").and_then(Value::as_array) {
            for alternative in alternatives {
                let (before_stats, after_stats) = entry_before_after(alternative);
                let mut after_values = object_map(alternative.pointer("/outputs/after"));
                if after_values.is_empty() {
                    after_values = stats_map_from(Some(&after_stats));
                }
                let mut before_values = object_map(alternative.pointer("/outputs/before"));
                if before_values.is_empty() {
                    before_values = stats_map_from(Some(&before_stats));
                }
                let mut deltas = object_map(alternative.pointer("/outputs/delta"));
                if deltas.is_empty() {
                    deltas = object_map(alternative.get("delta"));
                }
                add_metric_keys(&mut metric_set, Some(&Value::Object(after_values.clone())));
                add_metric_keys(&mut metric_set, Some(&Value::Object(before_values)));
                add_metric_keys(&mut metric_set, Some(&Value::Object(deltas.clone())));
                add_metric_keys(&mut metric_set, Some(&after_stats));
                let alternative_id = alternative.get("id").and_then(Value::as_str).unwrap_or("alternative");
                let error = first_error_text(alternative);
                let mut row = json!({
                    "kind": "alternative",
                    "id": format!("{}:{}", record.id, alternative_id),
                    "experimentId": record.id,
                    "alternativeId": alternative_id,
                    "label": format!("{baseline_label} / {alternative_id}"),
                    "baseline": record.baseline.public_json(),
                    "before": before_stats,
                    "after": after_stats,
                    "stats": after_stats,
                    "values": Value::Object(after_values),
                    "deltas": Value::Object(deltas.clone()),
                    "delta": alternative.get("delta").cloned().unwrap_or(Value::Object(deltas)),
                    "success": alternative.get("success").cloned().unwrap_or_else(|| alternative.get("ok").cloned().unwrap_or(Value::Null)),
                    "ok": alternative.get("ok").cloned().unwrap_or(Value::Null),
                    "skipped": alternative.get("skipped").cloned().unwrap_or(Value::Null),
                    "evaluated": alternative.get("evaluated").cloned().unwrap_or(Value::Null),
                    "error": error,
                    "errors": alternative.get("errors"),
                    "warnings": alternative.get("warnings"),
                    "scenario": alternative.get("scenario"),
                    "metricInfo": alternative.get("metricInfo"),
                    "settings": alternative.get("settings"),
                    "operationResults": alternative.get("results"),
                    "truncated": alternative.get("truncated"),
                    "stopReason": alternative.get("stopReason"),
                    "historicalVersions": historical_versions,
                });
                if let Some(fields) = row.as_object_mut() {
                    for key in ["error", "errors", "warnings", "scenario", "metricInfo", "settings", "operationResults", "truncated", "stopReason", "skipped", "evaluated", "ok"] {
                        if fields.get(key).is_some_and(Value::is_null) {
                            fields.remove(key);
                        }
                    }
                }
                rows.push(row);
                row_sources.push(None);
            }
            continue;
        }
        let (before_stats, after_stats) = entry_before_after(&record.results);
        let mut after_values = object_map(record.results.pointer("/outputs/after"));
        if after_values.is_empty() {
            after_values = stats_map_from(Some(&after_stats));
        }
        let mut before_values = object_map(record.results.pointer("/outputs/before"));
        if before_values.is_empty() {
            before_values = stats_map_from(Some(&before_stats));
        }
        let mut deltas = object_map(record.results.pointer("/outputs/delta"));
        if deltas.is_empty() {
            deltas = object_map(record.results.get("delta"));
        }
        add_metric_keys(&mut metric_set, Some(&Value::Object(after_values.clone())));
        add_metric_keys(&mut metric_set, Some(&Value::Object(before_values)));
        add_metric_keys(&mut metric_set, Some(&Value::Object(deltas.clone())));
        add_metric_keys(&mut metric_set, Some(&after_stats));
        let error = first_error_text(&record.results);
        let mut row = json!({
            "kind": "experiment",
            "experimentKind": record.kind,
            "id": record.id,
            "label": baseline_label,
            "baseline": record.baseline.public_json(),
            "before": before_stats,
            "after": after_stats,
            "stats": after_stats,
            "values": Value::Object(after_values),
            "deltas": Value::Object(deltas.clone()),
            "delta": record.results.get("delta").cloned().unwrap_or(Value::Object(deltas)),
            "success": record.results.get("success").cloned().unwrap_or(Value::Null),
            "error": error,
            "errors": record.results.get("errors"),
            "warnings": record.results.get("warnings"),
            "scenario": record.results.get("scenario"),
            "metricInfo": record.results.get("metricInfo"),
            "settings": record.results.get("settings"),
            "operationResults": record.results.get("results"),
            "truncated": record.results.get("truncated"),
            "stopReason": record.results.get("stopReason"),
            "historicalVersions": historical_versions,
        });
        if let Some(fields) = row.as_object_mut() {
            for key in ["error", "errors", "warnings", "scenario", "metricInfo", "settings", "operationResults", "truncated", "stopReason", "success"] {
                if fields.get(key).is_some_and(Value::is_null) {
                    fields.remove(key);
                }
            }
        }
        rows.push(row);
        row_sources.push(None);
    }
    for snapshot in &snapshots {
        let summary = snapshot.summary.clone().unwrap_or(Value::Null);
        let stats = summary.get("stats").cloned().unwrap_or(Value::Null);
        let values = stats_map_from(Some(&stats));
        add_metric_keys(&mut metric_set, Some(&Value::Object(values.clone())));
        let mut row = json!({
            "kind": "snapshot",
            "id": snapshot.id,
            "snapshotId": snapshot.id,
            "label": snapshot.name,
            "source": snapshot.source,
            "stats": stats,
            "values": Value::Object(values),
            "deltas": {},
            "summary": summary,
            "xmlHash": snapshot.xml_hash,
            "metadata": snapshot.metadata,
            "historicalVersions": snapshot_versions(snapshot),
        });
        if row["summary"].is_null() {
            if let Some(fields) = row.as_object_mut() {
                fields.remove("summary");
            }
        }
        rows.push(row);
        row_sources.push(Some((snapshot.xml.clone(), snapshot.name.clone())));
    }
    if let Some(extra) = args.get("rows") {
        match extra {
            Value::Array(items) => {
                for item in items {
                    add_metric_keys(&mut metric_set, item.get("values"));
                    add_metric_keys(&mut metric_set, item.get("stats"));
                    add_metric_keys(&mut metric_set, item.get("deltas"));
                    add_metric_keys(&mut metric_set, item.get("delta"));
                    rows.push(item.clone());
                    row_sources.push(None);
                }
            }
            Value::Null => {}
            other => {
                add_metric_keys(&mut metric_set, other.get("values"));
                add_metric_keys(&mut metric_set, other.get("stats"));
                rows.push(other.clone());
                row_sources.push(None);
            }
        }
    }
    let metrics: Vec<String> = if !requested_metrics.is_empty() {
        let mut ordered = Vec::new();
        for metric in &requested_metrics {
            if !ordered.iter().any(|entry| entry == metric) {
                ordered.push(metric.clone());
            }
        }
        ordered
    } else {
        metric_set.into_iter().collect()
    };

    // Recalculate metrics a snapshot or stored comparison row does not carry, on demand, keeping historical values
    // and versions separate from the executing engine's revision and scenario.
    for (index, row) in rows.iter_mut().enumerate() {
        let Some((xml, name)) = row_sources[index].clone() else { continue };
        if xml.is_empty() {
            continue;
        }
        let existing = object_map(row.get("values"));
        let missing_any = metrics.iter().any(|metric| !existing.get(metric).is_some_and(|value| !value.is_null()));
        if !missing_any {
            continue;
        }
        let recalculated = recalc(&xml, &name, &metrics);
        match recalculated {
            Ok((Some(reading), info)) => {
                let mut values = Map::new();
                for metric in &metrics {
                    let value = if reading.values.contains_key(metric) {
                        reading.values.get(metric).cloned().unwrap_or(Value::Null)
                    } else if reading.missing.iter().any(|missing| missing == metric) {
                        Value::Null
                    } else {
                        existing.get(metric).cloned().unwrap_or(Value::Null)
                    };
                    values.insert(metric.clone(), value);
                }
                if let Some(fields) = row.as_object_mut() {
                    fields.insert("historicalValues".into(), Value::Object(existing));
                    fields.insert("values".into(), Value::Object(values));
                    fields.insert("recalculated".into(), json!(true));
                    fields.insert("recalculatedMetrics".into(), json!(metrics));
                    fields.insert("executingVersions".into(), executing_versions(&info));
                    if let Some(scenario) = reading.scenario.clone() {
                        if let Some(previous) = fields.get("scenario").cloned().filter(|value| !value.is_null()) {
                            fields.insert("historicalScenario".into(), previous);
                        }
                        fields.insert("scenario".into(), scenario);
                    }
                    if !reading.metric_info.is_empty() {
                        let mut info_map = fields.get("metricInfo").and_then(Value::as_object).cloned().unwrap_or_default();
                        for (key, value) in reading.metric_info {
                            info_map.insert(key, value);
                        }
                        fields.insert("metricInfo".into(), Value::Object(info_map));
                    }
                }
            }
            Ok((None, _)) => {
                if let Some(fields) = row.as_object_mut() {
                    fields.insert("recalculationError".into(), json!("metrics.values is unavailable in the executing engine"));
                }
            }
            Err(error) => {
                if let Some(fields) = row.as_object_mut() {
                    fields.insert("recalculationError".into(), json!(error));
                }
            }
        }
    }

    // Recompute comparison deltas after any on-demand recalculation, using the matching base row.
    let mut base_values_by_experiment: std::collections::HashMap<String, Map<String, Value>> = std::collections::HashMap::new();
    for row in &rows {
        if row.get("kind").and_then(Value::as_str) == Some("base") {
            if let (Some(experiment_id), Some(values)) = (row.get("experimentId").and_then(Value::as_str), row.get("values").and_then(Value::as_object)) {
                base_values_by_experiment.insert(experiment_id.to_string(), values.clone());
            }
        }
    }
    for row in &mut rows {
        if row.get("kind").and_then(Value::as_str) == Some("comparison") {
            if let Some(experiment_id) = row.get("experimentId").and_then(Value::as_str) {
                if let Some(base_values) = base_values_by_experiment.get(experiment_id) {
                    let target_values = object_map(row.get("values"));
                    let deltas = metric_deltas(base_values, &target_values, &metrics);
                    if let Some(fields) = row.as_object_mut() {
                        fields.insert("deltas".into(), Value::Object(deltas.clone()));
                        fields.insert("gaps".into(), Value::Object(deltas.clone()));
                        fields.insert("delta".into(), Value::Object(deltas));
                    }
                }
            }
        }
    }

    for row in &mut rows {
        let after = row.get("after").cloned().or_else(|| row.get("stats").cloned()).unwrap_or(Value::Null);
        let before = row.get("before").cloned().unwrap_or(Value::Null);
        let mut values = object_map(row.get("values"));
        let mut deltas = object_map(row.get("deltas"));
        let delta_object = row.get("delta").and_then(Value::as_object).cloned();
        let gaps_object = row.get("gaps").and_then(Value::as_object).cloned();
        for metric in &metrics {
            if !values.contains_key(metric) {
                let fallback = after
                    .get(metric)
                    .cloned()
                    .or_else(|| before.get(metric).cloned())
                    .unwrap_or(Value::Null);
                values.insert(metric.clone(), fallback);
            }
            if !deltas.contains_key(metric) {
                let fallback = delta_object
                    .as_ref()
                    .and_then(|fields| fields.get(metric))
                    .cloned()
                    .or_else(|| gaps_object.as_ref().and_then(|fields| fields.get(metric)).cloned())
                    .unwrap_or(Value::Null);
                deltas.insert(metric.clone(), fallback);
            }
        }
        if let Some(fields) = row.as_object_mut() {
            fields.insert("values".into(), Value::Object(values));
            fields.insert("deltas".into(), Value::Object(deltas));
        }
    }

    let (timestamp, created_at) = assistant_state::now_timestamp();
    let record = ComparisonPresentation {
        id: assistant_state::new_id("cmp"),
        title,
        created_at,
        timestamp,
        metrics,
        rows: Value::Array(rows),
        notes: requested_note(args),
        experiment_ids,
        snapshot_ids,
        payload: args.get("payload").or_else(|| args.get("comparison")).cloned().unwrap_or(Value::Null),
    };
    assistant_state::append_comparison(record.clone())?;
    Ok(with_ok(json!({ "id": record.id, "presentation": record })))
}
