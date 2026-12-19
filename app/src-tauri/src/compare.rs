//! Fair comparisons against other Path of Building builds (paste poe.ninja, pobb.in, Maxroll or other links/codes).
//!
//! Every comparison build is loaded into a scratch engine kept apart from the open build and given the open build's
//! Configuration tab. Each part (items, tree/class, skills, level) is then swapped onto your build one at a time to
//! show how much of the gap it causes; whatever the four do not explain (synergy, rounding) is "other".

use crate::builds;
use crate::links;
use crate::session::Shared;
use pob_engine::{Error, Result};
use serde_json::{json, Map, Value};
use std::collections::HashMap;

fn resolve_build(shared: &Shared, reference: &str) -> Result<String> {
    let text = reference.trim();
    if text.is_empty() {
        return Err(Error::new("an empty comparison link"));
    }
    if let Some(xml) = links::build_behind(shared, text)? {
        return Ok(xml);
    }
    builds::decode_code(text)
}

fn stat_value(summary: &Value, stat: &str) -> f64 {
    let value = summary["stats"][stat].as_f64().unwrap_or(0.0);
    if value == 0.0 && matches!(stat, "CombinedDPS" | "TotalDPS" | "FullDPS") {
        return summary["stats"]["MinionCombinedDPS"].as_f64().unwrap_or(0.0);
    }
    value
}

fn item_name(raw: &str) -> String {
    let lines: Vec<&str> = raw.lines().collect();
    if lines.len() >= 3 && lines[0].starts_with("Rarity:") {
        if lines[0].contains("RARE") || lines[0].contains("UNIQUE") || lines[0].contains("RELIC") {
            return format!("{}, {}", lines[1], lines[2]);
        }
        return lines[1].to_string();
    }
    lines.first().copied().unwrap_or("item").to_string()
}

fn item_map(parts: &Value) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for entry in parts["items"].as_array().into_iter().flatten() {
        if let (Some(slot), Some(raw)) = (entry["slot"].as_str(), entry["raw"].as_str()) {
            map.insert(slot.to_string(), raw.to_string());
        }
    }
    map
}

fn structural_diff(open: &Value, theirs: &Value) -> Value {
    let mut item_changes = Vec::new();
    let mine = item_map(open);
    let other = item_map(theirs);
    let mut slots: Vec<&String> = mine.keys().chain(other.keys()).collect();
    slots.sort();
    slots.dedup();
    for slot in slots {
        if mine.get(slot) != other.get(slot) {
            item_changes.push(json!({
                "slot": slot,
                "yours": mine.get(slot).map(|raw| item_name(raw)),
                "theirs": other.get(slot).map(|raw| item_name(raw)),
            }));
        }
    }
    let hash_set = |parts: &Value| -> Vec<i64> {
        let mut list: Vec<i64> = parts["tree"]["hashList"].as_array().into_iter().flatten().filter_map(|v| v.as_i64()).collect();
        list.sort();
        list.dedup();
        list
    };
    let (our_nodes, their_nodes) = (hash_set(open), hash_set(theirs));
    let our_set: std::collections::HashSet<i64> = our_nodes.iter().copied().collect();
    let their_set: std::collections::HashSet<i64> = their_nodes.iter().copied().collect();
    let mut added: Vec<i64> = their_nodes.iter().copied().filter(|id| !our_set.contains(id)).collect();
    let mut removed: Vec<i64> = our_nodes.iter().copied().filter(|id| !their_set.contains(id)).collect();
    added.sort();
    removed.sort();
    let skill_names = |parts: &Value| -> Vec<String> {
        let mut list = Vec::new();
        for group in parts["skills"].as_array().into_iter().flatten() {
            let mut names = Vec::new();
            for gem in group["gems"].as_array().into_iter().flatten() {
                let id = gem["id"].as_str().unwrap_or("?").rsplit('/').next().unwrap_or("?").to_string();
                names.push(id);
            }
            list.push(names.join("+"));
        }
        list
    };
    json!({
        "items": item_changes,
        "tree": { "yours": our_nodes.len(), "theirs": their_nodes.len(), "added": added, "removed": removed,
                  "class": theirs["tree"]["classId"], "ascendancy": theirs["tree"]["ascendClassId"] },
        "skills": { "yours": skill_names(open), "theirs": skill_names(theirs) },
        "level": { "yours": open["level"]["level"], "theirs": theirs["level"]["level"] },
    })
}

/// Compares the open build with each reference under the open build's Configuration tab. Returns
/// `{ stat, yours: { stats }, comparisons: [ { name, source, summary, gap, causes, diff } ] }`.
pub fn compare(shared: &Shared, references: &[String], stat: Option<&str>) -> Result<Value> {
    if references.is_empty() {
        return Err(Error::new("paste at least one build link or code to compare"));
    }
    let open_xml = shared.open_xml()?;
    let summary_answer = shared.build_request(&json!({ "cmd": "summary" }))?;
    let open_summary = summary_answer["summary"].clone();
    let parts_answer = shared.build_request(&json!({ "cmd": "parts.export" }))?;
    let open_parts = parts_answer["parts"].clone();
    let stat = stat.unwrap_or("CombinedDPS").to_string();
    let open_base = stat_value(&open_summary, &stat);
    let mut comparisons = Vec::new();
    for (index, reference) in references.iter().enumerate() {
        let xml = resolve_build(shared, reference)?;
        let result = shared.with_scratch(|pool| {
            pool.load_build(&xml, &format!("Comparison {}", index + 1))?;
            let settings = json!({
                "config": open_parts["config"],
                "uptimes": open_parts["uptimes"],
                "combat": open_parts["combat"],
            });
            pool.request(0, &json!({ "cmd": "parts.apply", "data": settings, "which": ["config", "uptimes", "combat"] }))?;
            let summary = pool.request(0, &json!({ "cmd": "summary" }))?["summary"].clone();
            let their_parts = pool.request(0, &json!({ "cmd": "parts.export" }))?["parts"].clone();
            let full = stat_value(&summary, &stat);
            let mut causes = Map::new();
            let mut explained = 0.0;
            for key in ["items", "tree", "skills", "level"] {
                pool.load_build(&open_xml, "Your build")?;
                let data = json!({ key: their_parts[key] });
                pool.request(0, &json!({ "cmd": "parts.apply", "data": data, "which": [key] }))?;
                let swapped = pool.request(0, &json!({ "cmd": "summary" }))?["summary"].clone();
                let delta = stat_value(&swapped, &stat) - open_base;
                explained += delta;
                causes.insert(key.to_string(), json!(delta));
            }
            causes.insert("other".to_string(), json!(full - open_base - explained));
            // Leave a useful build name when the XML's Build name is empty
            let name = summary["name"].as_str().filter(|n| !n.is_empty() && *n != "Build").map(str::to_string).unwrap_or_else(|| format!("Comparison {}", index + 1));
            Ok(json!({
                "name": name,
                "source": reference,
                "summary": summary,
                "gap": full - open_base,
                "causes": causes,
                "diff": structural_diff(&open_parts, &their_parts),
            }))
        })?;
        comparisons.push(result);
    }
    Ok(json!({
        "stat": stat,
        "yours": {
            "name": open_summary["name"],
            "summary": open_summary,
            "stats": open_summary["stats"],
        },
        "comparisons": comparisons,
        "note": "Each cause is what swapping that one part onto your build changed; interactions are in other.",
    }))
}
