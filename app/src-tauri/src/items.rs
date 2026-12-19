//! The Stash: the build's items, PoB's uniques and rare templates, and the items shared between builds
//! (`src/Ext/Engine/Items.lua`). Lists and tooltips are asked of engine 0; edits go to every engine, as the other edits
//! do; sorting the uniques by a stat is shared between the engines, as gem rankings are. The list view's Gear list
//! equips and shows its items with the same commands (`equip_item`, `item_tooltip` with a slot).
//!
//! An item is named by a JSON object the window sends as it is: `{ id }` for one of the build's items,
//! `{ db, name }` for a unique ("unique") or a rare template ("rare"), `{ raw }` for an item's text.
//!
//! The item viewer (craft, an item's text, Ctrl+V, editing one of the build's) is asked of engine 0 too and keeps
//! nothing there: the window holds the item as its text and sends it with each request. Keeping it is an edit.
//!
//! The window's commands for them are at the end of this file.

use crate::blocking;
use crate::session::{Edited, Shared};
use pob_engine::{Error, Result};
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Instant;
use tauri::{Manager, State};

/// Counts the tooltip requests. One still waiting for the engines when a newer arrives gives up: the pointer has moved
/// on to another item.
static TOOLTIP_REQUESTS: AtomicU64 = AtomicU64::new(0);
/// The same for sorting the uniques by a stat, which, like node power, runs on every engine.
static POWER_REQUESTS: AtomicU64 = AtomicU64::new(0);

/// The same for the viewer's tooltips of a choice: one waiting when the pointer moved on gives up.
static BENCH_TIPS: AtomicU64 = AtomicU64::new(0);

/// The fields that name an item; anything else in what the window sent is refused.
const ITEM_FIELDS: [&str; 4] = ["id", "db", "name", "raw"];

/// A request with the fields that name the item in it.
fn naming(cmd: &str, item: &Value) -> Result<Map<String, Value>> {
    let fields = item.as_object().ok_or_else(|| Error::new("an item is named by an object: { id }, { db, name } or { raw }"))?;
    let mut request = Map::new();
    request.insert("cmd".to_string(), json!(cmd));
    for (key, value) in fields {
        if !ITEM_FIELDS.contains(&key.as_str()) {
            return Err(Error::new(format!("an item isn't named by '{key}'")));
        }
        request.insert(key.clone(), value.clone());
    }
    Ok(request)
}

/// The fields of a request to the item viewer (`items.bench` in Items.lua); anything else is refused.
const BENCH_FIELDS: [&str; 7] = ["open", "raw", "id", "act", "popup", "tip", "ui"];

/// The viewer's request with the fields the window sent.
fn bench_request(request: &Value) -> Result<Value> {
    let fields = request.as_object().ok_or_else(|| Error::new("a request to the item viewer is an object"))?;
    let mut bench = Map::new();
    bench.insert("cmd".to_string(), json!("items.bench"));
    for (key, value) in fields {
        if !BENCH_FIELDS.contains(&key.as_str()) {
            return Err(Error::new(format!("the item viewer takes no '{key}'")));
        }
        bench.insert(key.clone(), value.clone());
    }
    Ok(Value::Object(bench))
}

fn without_ok(mut answer: Value) -> Value {
    if let Some(fields) = answer.as_object_mut() {
        fields.remove("ok");
    }
    answer
}

/// Where PoB keeps the shared items: the Settings.xml of the installed PoB (`Path of Building (PoE2)` in Documents),
/// else the one of PoB run from this checkout (`src/`), when only that one exists; else the installed PoB's place,
/// where PoB will find it once it is installed.
pub fn settings_file(documents: Option<&Path>, pob_root: Option<&Path>) -> Option<PathBuf> {
    let installed = documents.map(|dir| dir.join("Path of Building (PoE2)").join("Settings.xml"));
    let checkout = pob_root.map(|root| root.join("src").join("Settings.xml"));
    match (&installed, &checkout) {
        (Some(file), _) if file.is_file() => installed,
        (_, Some(file)) if file.is_file() => checkout,
        _ => installed.or(checkout),
    }
}

impl Shared {
    /// The build's items, as PoB's list of them shows them; `loadout` is the 1-based choice of its loadout filter.
    pub fn item_list(&self, loadout: Option<u32>) -> Result<Value> {
        self.with_build(|pool| Ok(without_ok(pool.request(0, &json!({ "cmd": "items.list", "loadout": loadout }))?)))
    }

    /// Every unique ("unique") or rare template ("rare") PoB has.
    pub fn item_catalog(&self, db: &str) -> Result<Value> {
        self.with_build(|pool| Ok(without_ok(pool.request(0, &json!({ "cmd": "items.catalog", "db": db }))?)))
    }

    /// The names PoB's filters let through, sorted by name; `filters` holds the 1-based choice of each box and `search`.
    pub fn item_db(&self, db: &str, filters: &Value) -> Result<Value> {
        let mut request = filters.as_object().cloned().unwrap_or_default();
        request.insert("cmd".to_string(), json!("items.db"));
        request.insert("db".to_string(), json!(db));
        self.with_build(|pool| Ok(without_ok(pool.request(0, &Value::Object(request))?)))
    }

    /// The build's `stat` with each of these uniques, as the unique list's "Sort by" works it out, the names dealt to
    /// the engines in turn. Answers `{ ticket, stat, rows: [{ name, value? }], ms, engines }`, the rows sorted as PoB
    /// sorts them: by value, best first, then those without one, each in the order given (by name). None when a newer
    /// sort arrived while this one waited for the engines.
    pub fn item_power(&self, names: Vec<String>, stat: &str, ticket: u64) -> Result<Option<Value>> {
        let arrival = POWER_REQUESTS.fetch_add(1, Ordering::SeqCst) + 1;
        self.with_power(|| POWER_REQUESTS.load(Ordering::SeqCst) == arrival, |pool| {
            let began = Instant::now();
            // Engines that are still starting take a share as they come up
            let count = pool.work_slices();
            let mut shares: Vec<Vec<&String>> = vec![Vec::new(); count];
            for (index, name) in names.iter().enumerate() {
                shares[index % count].push(name);
            }
            let requests: Vec<String> = shares
                .iter()
                .filter(|share| !share.is_empty())
                .map(|share| json!({ "cmd": "items.power", "db": "unique", "names": share, "stat": stat }).to_string())
                .collect();
            let mut values: HashMap<String, Option<f64>> = HashMap::with_capacity(names.len());
            pool.share_as_engines_join(&requests, &mut |_, answer| {
                for row in answer["rows"].as_array().into_iter().flatten() {
                    if let Some(name) = row["name"].as_str() {
                        values.insert(name.to_string(), row["value"].as_f64());
                    }
                }
                Ok(())
            })?;
            let mut rows: Vec<(String, Option<f64>)> = names.into_iter().map(|name| {
                let value = values.get(&name).copied().flatten();
                (name, value)
            }).collect();
            // Stable: equal values keep the order by name
            rows.sort_by(|a, b| match (a.1, b.1) {
                (Some(x), Some(y)) => y.partial_cmp(&x).unwrap_or(std::cmp::Ordering::Equal),
                (Some(_), None) => std::cmp::Ordering::Less,
                (None, Some(_)) => std::cmp::Ordering::Greater,
                (None, None) => std::cmp::Ordering::Equal,
            });
            pool.collect_garbage_later();
            let rows: Vec<Value> = rows.into_iter().map(|(name, value)| json!({ "name": name, "value": value })).collect();
            Ok(json!({ "ticket": ticket, "stat": stat, "rows": rows, "ms": began.elapsed().as_millis() as u64, "engines": pool.len() }))
        })
    }

    /// PoB's tooltip for an item, with what equipping it would change (in `slot` alone, as that slot's dropdown shows
    /// it, or in every slot it fits), and the slots it can go in. None when the pointer has moved on to another item
    /// while this one waited for the engines.
    pub fn item_tooltip(&self, item: &Value, slot: Option<String>) -> Result<Option<Value>> {
        let mut request = naming("items.tooltip", item)?;
        if let Some(slot) = slot {
            request.insert("slot".to_string(), json!(slot));
        }
        let request = Value::Object(request);
        let arrival = TOOLTIP_REQUESTS.fetch_add(1, Ordering::SeqCst) + 1;
        self.with_build(|pool| {
            if TOOLTIP_REQUESTS.load(Ordering::SeqCst) != arrival {
                return Ok(None);
            }
            Ok(Some(without_ok(pool.request(0, &request)?)))
        })
    }

    /// A copy of an item into the build's items.
    pub fn add_item(&self, item: &Value) -> Result<Edited> {
        self.edit_sheet(&Value::Object(naming("items.add", item)?))
    }

    /// Equips an item: into `slot`, or where PoB's Ctrl+click puts it (`second`: as with Shift held). `{ id: 0 }`
    /// with a slot empties it, as "None" in the slot's dropdown.
    pub fn equip_item(&self, item: &Value, slot: Option<String>, second: bool) -> Result<Edited> {
        let mut request = naming("items.equip", item)?;
        request.insert("slot".to_string(), json!(slot));
        request.insert("second".to_string(), json!(second));
        self.edit_sheet(&Value::Object(request))
    }

    /// Deletes one of the build's items (`id`), the unused ones (`unused`), or all (`all`).
    pub fn delete_items(&self, id: Option<u64>, unused: bool, all: bool) -> Result<Edited> {
        self.edit_sheet(&json!({ "cmd": "items.delete", "id": id, "unused": unused, "all": all }))
    }

    /// Sorts the build's items as the Sort button of PoB's list does.
    pub fn sort_items(&self) -> Result<Edited> {
        self.edit_sheet(&json!({ "cmd": "items.sort" }))
    }

    /// PoB's item viewer with an item in it and one thing done there (`request`: see `items.bench` in Items.lua):
    /// the item as it is then, with its controls and tooltip. `tip`: the request only asks for a tooltip, and gives
    /// up (None) when a newer one arrived while it waited for the engines.
    pub fn item_bench(&self, request: &Value, tip: bool) -> Result<Option<Value>> {
        let request = bench_request(request)?;
        let arrival = if tip { BENCH_TIPS.fetch_add(1, Ordering::SeqCst) + 1 } else { 0 };
        self.with_build(|pool| {
            if tip && BENCH_TIPS.load(Ordering::SeqCst) != arrival {
                return Ok(None);
            }
            Ok(Some(without_ok(pool.request(0, &request)?)))
        })
    }

    /// Puts the viewer's item (its text) in the build, as PoB's "Add to build" does, or back in place of the build's
    /// item `id` ("Save"); with `slot`, equips it there too.
    pub fn keep_item(&self, raw: &str, id: Option<u64>, slot: Option<String>) -> Result<Edited> {
        self.edit_sheet(&json!({ "cmd": "items.keep", "raw": raw, "id": id, "slot": slot }))
    }

    /// The items shared between builds, from PoB's Settings.xml.
    pub fn shared_items(&self, file: &Path) -> Result<Value> {
        self.ask_engine(&json!({ "cmd": "items.shared", "file": file })).map(without_ok)
    }

    /// Adds an item to the shared items and writes PoB's Settings.xml (and its folder, when there is none yet).
    pub fn share_item(&self, file: &Path, item: &Value) -> Result<Value> {
        if let Some(folder) = file.parent() {
            std::fs::create_dir_all(folder).map_err(|error| Error::new(format!("can't make {}: {error}", folder.display())))?;
        }
        let mut request = naming("items.share", item)?;
        request.insert("file".to_string(), json!(file));
        self.with_build(|pool| Ok(without_ok(pool.request(0, &Value::Object(request))?)))
    }

    /// Takes the shared item at `index` (from 1) out of the list; `raw` is its text, to be sure it is still that one.
    pub fn unshare_item(&self, file: &Path, index: u32, raw: &str) -> Result<Value> {
        self.ask_engine(&json!({ "cmd": "items.unshare", "file": file, "index": index, "raw": raw })).map(without_ok)
    }
}

/// What a command answers the window: the engines' error as text.
type Answer<T> = std::result::Result<T, String>;

fn shared_file(app: &tauri::AppHandle, shared: &Shared) -> Result<PathBuf> {
    let documents = app.path().document_dir().ok();
    settings_file(documents.as_deref(), shared.pob_root().as_deref()).ok_or_else(|| Error::new("can't find the Documents folder, where PoB keeps its settings"))
}

/// The build's items; `loadout` is the 1-based choice of the list's loadout filter.
#[tauri::command]
pub async fn item_list(shared: State<'_, Arc<Shared>>, loadout: Option<u32>) -> Answer<Value> {
    blocking(&shared, move |shared| shared.item_list(loadout)).await
}

/// Every unique ("unique") or rare template ("rare") PoB has.
#[tauri::command]
pub async fn item_catalog(shared: State<'_, Arc<Shared>>, db: String) -> Answer<Value> {
    blocking(&shared, move |shared| shared.item_catalog(&db)).await
}

/// The names PoB's filters let through: `filters` holds the choice of each box and `search`.
#[tauri::command]
pub async fn item_db(shared: State<'_, Arc<Shared>>, db: String, filters: Value) -> Answer<Value> {
    blocking(&shared, move |shared| shared.item_db(&db, &filters)).await
}

/// The uniques sorted by a stat of the build, as the unique list's "Sort by" does.
#[tauri::command]
pub async fn item_power(shared: State<'_, Arc<Shared>>, names: Vec<String>, stat: String, ticket: u64) -> Answer<Option<Value>> {
    blocking(&shared, move |shared| shared.item_power(names, &stat, ticket)).await
}

/// PoB's tooltip for an item of any list, with its comparison: in `slot` alone, or in every slot it fits.
#[tauri::command]
pub async fn item_tooltip(shared: State<'_, Arc<Shared>>, item: Value, slot: Option<String>) -> Answer<Option<Value>> {
    blocking(&shared, move |shared| shared.item_tooltip(&item, slot)).await
}

#[tauri::command]
pub async fn add_item(shared: State<'_, Arc<Shared>>, item: Value) -> Answer<Edited> {
    blocking(&shared, move |shared| shared.add_item(&item)).await
}

#[tauri::command]
pub async fn equip_item(shared: State<'_, Arc<Shared>>, item: Value, slot: Option<String>, second: Option<bool>) -> Answer<Edited> {
    blocking(&shared, move |shared| shared.equip_item(&item, slot, second.unwrap_or(false))).await
}

#[tauri::command]
pub async fn delete_items(shared: State<'_, Arc<Shared>>, id: Option<u64>, unused: Option<bool>, all: Option<bool>) -> Answer<Edited> {
    blocking(&shared, move |shared| shared.delete_items(id, unused.unwrap_or(false), all.unwrap_or(false))).await
}

#[tauri::command]
pub async fn sort_items(shared: State<'_, Arc<Shared>>) -> Answer<Edited> {
    blocking(&shared, |shared| shared.sort_items()).await
}

/// PoB's item viewer: crafting, an item's text, editing an item (see `Shared::item_bench`).
#[tauri::command]
pub async fn item_bench(shared: State<'_, Arc<Shared>>, request: Value, tip: Option<bool>) -> Answer<Option<Value>> {
    blocking(&shared, move |shared| shared.item_bench(&request, tip.unwrap_or(false))).await
}

#[tauri::command]
pub async fn keep_item(shared: State<'_, Arc<Shared>>, raw: String, id: Option<u64>, slot: Option<String>) -> Answer<Edited> {
    blocking(&shared, move |shared| shared.keep_item(&raw, id, slot)).await
}

/// The items shared between builds, in PoB's Settings.xml.
#[tauri::command]
pub async fn shared_items(app: tauri::AppHandle, shared: State<'_, Arc<Shared>>) -> Answer<Value> {
    blocking(&shared, move |shared| shared.shared_items(&shared_file(&app, shared)?)).await
}

#[tauri::command]
pub async fn share_item(app: tauri::AppHandle, shared: State<'_, Arc<Shared>>, item: Value) -> Answer<Value> {
    blocking(&shared, move |shared| shared.share_item(&shared_file(&app, shared)?, &item)).await
}

#[tauri::command]
pub async fn unshare_item(app: tauri::AppHandle, shared: State<'_, Arc<Shared>>, index: u32, raw: String) -> Answer<Value> {
    blocking(&shared, move |shared| shared.unshare_item(&shared_file(&app, shared)?, index, &raw)).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_item_is_named_by_its_fields_only() {
        let request = naming("items.tooltip", &json!({ "db": "unique", "name": "Andvarius, Gold Ring" })).unwrap();
        assert_eq!(Value::Object(request), json!({ "cmd": "items.tooltip", "db": "unique", "name": "Andvarius, Gold Ring" }));
        assert!(naming("items.tooltip", &json!({ "cmd": "save" })).is_err());
        assert!(naming("items.tooltip", &json!("Andvarius")).is_err());
    }

    #[test]
    fn the_item_viewer_takes_its_own_fields_only() {
        let request = bench_request(&json!({ "raw": "Rarity: RARE", "act": { "control": "displayItemQualityEdit", "text": "20" } })).unwrap();
        assert_eq!(request, json!({ "cmd": "items.bench", "raw": "Rarity: RARE", "act": { "control": "displayItemQualityEdit", "text": "20" } }));
        assert!(bench_request(&json!({ "cmd": "save" })).is_err());
        assert!(bench_request(&json!([])).is_err());
    }

    #[test]
    fn shared_items_are_where_pob_keeps_them() {
        let base = std::env::temp_dir().join(format!("slop-settings-{}", std::process::id()));
        let documents = base.join("Documents");
        let root = base.join("pob");
        let installed = documents.join("Path of Building (PoE2)").join("Settings.xml");
        let checkout = root.join("src").join("Settings.xml");
        // Neither exists: the installed PoB's place
        assert_eq!(settings_file(Some(&documents), Some(&root)), Some(installed.clone()));
        // Only PoB run from the checkout has settings
        std::fs::create_dir_all(checkout.parent().unwrap()).unwrap();
        std::fs::write(&checkout, "<PathOfBuilding2/>").unwrap();
        assert_eq!(settings_file(Some(&documents), Some(&root)), Some(checkout.clone()));
        // Both: the installed one
        std::fs::create_dir_all(installed.parent().unwrap()).unwrap();
        std::fs::write(&installed, "<PathOfBuilding2/>").unwrap();
        assert_eq!(settings_file(Some(&documents), Some(&root)), Some(installed));
        assert_eq!(settings_file(None, Some(&root)), Some(checkout));
        let _ = std::fs::remove_dir_all(&base);
    }
}
