//! Path of Slop: a new window for Path of Building (PoE2).
//!
//! The window is a web page (`app/src/`). Everything it shows comes from PoB's own Lua code,
//! running in the engine pool (`app/engine/`); this program only passes requests along.

// No console window next to the app's window in release builds
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod art;
mod assistant;
mod build_files;
mod builds;
mod character;
mod compare;
mod gameart;
mod idle;
mod items;
mod links;
mod popout;
mod session;
mod tools;
mod updater;
mod tree_specs;

pub use pob_tools::{assistant_state, comparison, engine, market, provenance};
use pob_engine::GemOptions;
use session::{Edited, GemRanking, Opened, Power, PowerPart, Shared, Status, UptimeNumbers};
use std::path::PathBuf;
use std::sync::Arc;
use tauri::webview::PageLoadEvent;
use tauri::{Emitter, Manager, State, WebviewWindowBuilder, WindowEvent};

/// The event that tells the window the engines have started, or why they didn't.
const STATUS_EVENT: &str = "engine-status";
/// The label of the app's own window in tauri.conf.json.
const MAIN_WINDOW: &str = "main";

/// Engine work takes from milliseconds to seconds: keep it off the threads that serve the window.
async fn blocking<T, F>(shared: &State<'_, Arc<Shared>>, work: F) -> Result<T, String>
where
    T: Send + 'static,
    F: FnOnce(&Shared) -> pob_engine::Result<T> + Send + 'static,
{
    let shared = shared.inner().clone();
    tauri::async_runtime::spawn_blocking(move || work(&shared))
        .await
        .map_err(|error| format!("the request stopped unexpectedly: {error}"))?
        .map_err(|error| error.to_string())
}

#[tauri::command]
fn status(shared: State<'_, Arc<Shared>>) -> Status {
    shared.status()
}

/// The builds, the folders that were searched (to tell the user where to put builds) and the folders in them.
#[tauri::command]
async fn list_builds(app: tauri::AppHandle, shared: State<'_, Arc<Shared>>) -> Result<build_files::Listing, String> {
    let documents = app.path().document_dir().ok();
    blocking(&shared, move |shared| {
        let (builds, folders) = builds::list(shared.pob_root().as_deref(), documents.as_deref());
        Ok(build_files::listing(builds, folders))
    })
    .await
}

#[tauri::command]
async fn open_build(shared: State<'_, Arc<Shared>>, path: String) -> Result<Opened, String> {
    blocking(&shared, move |shared| shared.open_file(&PathBuf::from(path))).await
}

/// A build code, a build's XML, or a link to a build (downloaded first: src/links.rs).
#[tauri::command]
async fn import_code(shared: State<'_, Arc<Shared>>, code: String) -> Result<Opened, String> {
    blocking(&shared, move |shared| match links::build_behind(shared, &code)? {
        Some(xml) => shared.open_code(&xml),
        None => shared.open_code(&code),
    })
    .await
}

#[tauri::command]
async fn reload_build(shared: State<'_, Arc<Shared>>) -> Result<Edited, String> {
    blocking(&shared, |shared| shared.reload()).await
}

#[tauri::command]
async fn save_build(shared: State<'_, Arc<Shared>>, path: String) -> Result<String, String> {
    blocking(&shared, move |shared| shared.save_copy(&PathBuf::from(path))).await
}

#[tauri::command]
async fn edit_tree(shared: State<'_, Arc<Shared>>, op: String, id: Option<u64>, attribute: Option<String>) -> Result<Edited, String> {
    blocking(&shared, move |shared| shared.edit(&op, id, attribute)).await
}

/// `on_part` hears of the nodes worked out so far while the engines for node power are starting.
#[tauri::command]
async fn node_power(shared: State<'_, Arc<Shared>>, stat: Option<String>, max_depth: Option<u32>, ticket: u64, on_part: tauri::ipc::Channel<PowerPart>) -> Result<Option<Power>, String> {
    blocking(&shared, move |shared| shared.node_power(stat, max_depth, ticket, |part| drop(on_part.send(part)))).await
}

/// What allocating (or deallocating) a node would change, without doing it.
#[tauri::command]
async fn preview_node(shared: State<'_, Arc<Shared>>, id: u64) -> Result<serde_json::Value, String> {
    blocking(&shared, move |shared| shared.preview_node(id)).await
}

#[tauri::command]
async fn set_main_skill(shared: State<'_, Arc<Shared>>, index: u32) -> Result<Edited, String> {
    blocking(&shared, move |shared| shared.set_main_skill(index)).await
}

#[tauri::command]
async fn set_skill_part(shared: State<'_, Arc<Shared>>, part: u32) -> Result<Edited, String> {
    blocking(&shared, move |shared| shared.set_skill_part(part)).await
}

#[tauri::command]
async fn set_config(shared: State<'_, Arc<Shared>>, var: String, value: serde_json::Value) -> Result<Edited, String> {
    blocking(&shared, move |shared| shared.set_config(&var, value)).await
}

/// Every gem PoB knows, for the gem picker.
#[tauri::command]
async fn gem_catalog(shared: State<'_, Arc<Shared>>) -> Result<serde_json::Value, String> {
    blocking(&shared, |shared| shared.gem_catalog()).await
}

/// Ranks the gems for one socket; `options` holds kind, stat, level and measure, each optional.
#[tauri::command]
async fn gem_power(shared: State<'_, Arc<Shared>>, group: serde_json::Value, slot: u32, options: GemOptions, ticket: u64) -> Result<Option<GemRanking>, String> {
    blocking(&shared, move |shared| shared.gem_power(group, slot, options, ticket)).await
}

/// PoB's own tooltip for a gem of the picker; `level` is "max", "character" or a gem level.
#[tauri::command]
async fn gem_tooltip(shared: State<'_, Arc<Shared>>, gem_id: String, level: Option<serde_json::Value>) -> Result<serde_json::Value, String> {
    blocking(&shared, move |shared| shared.gem_tooltip(&gem_id, level)).await
}

#[tauri::command]
async fn set_gem(shared: State<'_, Arc<Shared>>, group: serde_json::Value, slot: Option<u32>, gem_id: String, level: Option<serde_json::Value>) -> Result<Edited, String> {
    blocking(&shared, move |shared| shared.set_gem(group, slot, &gem_id, level)).await
}

#[tauri::command]
async fn edit_gem(shared: State<'_, Arc<Shared>>, group: u32, slot: u32, level: Option<u32>, quality: Option<u32>, enabled: Option<bool>) -> Result<Edited, String> {
    blocking(&shared, move |shared| shared.edit_gem(group, slot, level, quality, enabled)).await
}

#[tauri::command]
async fn remove_gem(shared: State<'_, Arc<Shared>>, group: u32, slot: u32) -> Result<Edited, String> {
    blocking(&shared, move |shared| shared.remove_gem(group, slot)).await
}

/// An edit of the list view (PoB's Skills and Items tabs): skill groups, Gem Options, flask and charm boxes, weapon set.
#[tauri::command]
async fn list_edit(shared: State<'_, Arc<Shared>>, cmd: String, args: serde_json::Value) -> Result<Edited, String> {
    blocking(&shared, move |shared| shared.list_edit(&cmd, args)).await
}

/// A tooltip of the list view's gem dropdowns, with PoB's differences; changes nothing.
#[tauri::command]
async fn list_ask(shared: State<'_, Arc<Shared>>, cmd: String, args: serde_json::Value) -> Result<serde_json::Value, String> {
    blocking(&shared, move |shared| shared.list_ask(&cmd, args)).await
}

/// Replaces the build's uptimes (`src/Ext/Engine/Uptime.lua`); answers with them as the engine keeps them.
#[tauri::command]
async fn set_uptimes(shared: State<'_, Arc<Shared>>, uptimes: serde_json::Value) -> Result<serde_json::Value, String> {
    blocking(&shared, move |shared| shared.set_uptimes(uptimes)).await
}

/// The build's numbers averaged over the states of its uptimes.
#[tauri::command]
async fn uptime_numbers(shared: State<'_, Arc<Shared>>, ticket: u64) -> Result<Option<UptimeNumbers>, String> {
    blocking(&shared, move |shared| shared.uptime_numbers(ticket)).await
}

/// One file of the passive tree's artwork, ready for the graphics card (see art.rs).
#[tauri::command]
async fn tree_art(shared: State<'_, Arc<Shared>>, version: String, file: String) -> Result<tauri::ipc::Response, String> {
    let root = shared.pob_root().ok_or_else(|| "PoB hasn't been found yet".to_string())?;
    let bytes = tauri::async_runtime::spawn_blocking(move || art::read(&root, &version, &file))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())?;
    Ok(tauri::ipc::Response::new(bytes))
}

/// A picture or font file PoB's own window draws with, for "PoB UI" (see art.rs).
#[tauri::command]
async fn pob_file(shared: State<'_, Arc<Shared>>, name: String) -> Result<tauri::ipc::Response, String> {
    let root = shared.pob_root().ok_or_else(|| "PoB hasn't been found yet".to_string())?;
    let bytes = tauri::async_runtime::spawn_blocking(move || art::read_pob_file(&root, &name))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())?;
    Ok(tauri::ipc::Response::new(bytes))
}

/// One frame of PoB's own window ("PoB UI"), after its input (see session.rs and
/// `src/Ext/Engine/Screen.lua`). Sent as bytes: the length of the frame's details, the details as JSON padded to
/// four bytes, then the frame's records.
#[tauri::command]
async fn pob_frame(shared: State<'_, Arc<Shared>>, request: serde_json::Value) -> Result<tauri::ipc::Response, String> {
    blocking(&shared, move |shared| {
        let (details, records) = shared.screen_frame(request)?;
        let mut json = serde_json::to_vec(&details).map_err(|e| pob_engine::Error::new(e.to_string()))?;
        let length = json.len() as u32;
        json.resize(json.len().div_ceil(4) * 4, b' ');
        let mut bytes = Vec::with_capacity(4 + json.len() + records.len());
        bytes.extend_from_slice(&length.to_le_bytes());
        bytes.extend_from_slice(&json);
        bytes.extend_from_slice(&records);
        Ok(tauri::ipc::Response::new(bytes))
    })
    .await
}

/// The game's own art for items and gems, read from the player's install: the version key the pictures are served
/// under, and which picture belongs to each base, unique and rune (see gameart.rs).
#[tauri::command]
async fn game_art(shared: State<'_, Arc<Shared>>, art: State<'_, Arc<gameart::GameArt>>) -> Result<gameart::Answer, String> {
    let (shared, art) = (shared.inner().clone(), art.inner().clone());
    tauri::async_runtime::spawn_blocking(move || {
        let pob_root = shared.pob_root().or_else(|| pob_engine::find_pob_root(None).ok());
        let ask = |request: &serde_json::Value| {
            let status = shared.status();
            match gameart::EngineError::of_status(status.state, status.error.as_deref()) {
                Some(error) => Err(error),
                None => shared.ask_engine(request).map_err(|error| gameart::EngineError::Failed(error.to_string())),
            }
        };
        art.answer(pob_root.as_deref(), &ask)
    })
    .await
    .map_err(|error| format!("the request stopped unexpectedly: {error}"))?
}

/// Closes the window of a pane that went back into the main window (see popout.rs).
#[tauri::command]
fn close_popout(app: tauri::AppHandle, id: String) {
    popout::close(&app, &id);
}

fn main() {
    // Every engine of the pool is this same program, started again as an engine
    pob_engine::run_worker_if_requested();
    // The copy of this program that swaps the folders during an update (updater.rs)
    updater::run_helper_if_requested();

    let shared = Arc::new(Shared::new());
    assistant::start(shared.clone());
    // PoB takes a few seconds to load in the first engine: start it before anything else, and open the window
    // meanwhile. The window hears when it is up (on_status below), or asks if it was up before the window listened
    let starter = shared.clone();
    std::thread::Builder::new().name("start-engines".to_string()).spawn(move || starter.start_engines()).expect("a thread to start the engines");
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(shared.clone())
        .manage(popout::Abandoned::default())
        .manage(updater::State::default())
        // Every web view the app makes gets the scheme, the pop-outs' too
        .register_asynchronous_uri_scheme_protocol(gameart::SCHEME, gameart::protocol)
        .setup(move |app| {
            if let Ok(dir) = app.path().document_dir() {
                shared.set_documents_dir(dir);
            }
            // The game's pictures are cached per game version, in the app's cache folder
            let cache = app.path().app_cache_dir().map(|dir| dir.join("gameart")).unwrap_or_else(|_| std::env::temp_dir().join("path-of-slop-gameart"));
            app.manage(Arc::new(gameart::GameArt::new(cache)));

            // The main window is made here and not by Tauri from its config ("create": false there),
            // because only a window built in code can let its page open pop-out windows
            let config = app.config().app.windows.iter().find(|window| window.label == MAIN_WINDOW).cloned().ok_or("tauri.conf.json has no main window")?;
            WebviewWindowBuilder::from_config(app, &config)?
                .on_new_window(popout::handler(app.handle().clone()))
                // A page that loads again opens its pop-outs again: the ones the last one filled are empty now
                .on_page_load(|window, payload| {
                    if payload.event() == PageLoadEvent::Started {
                        popout::close_all(window.app_handle());
                    }
                })
                .build()?;

            // Engine 0 is starting since the program started. The other engines start later, when node power,
            // gem power or uptimes need them, and the window hears of that too
            let handle = app.handle().clone();
            shared.on_status(move |status| {
                let _ = handle.emit(STATUS_EVENT, status);
            });
            let stopper = shared.clone();
            std::thread::Builder::new().name("stop-idle-engines".to_string()).spawn(move || stopper.stop_idle_engines())?;
            std::thread::Builder::new().name("adopt-started-engines".to_string()).spawn(move || shared.adopt_started_engines())?;
            Ok(())
        })
        .on_window_event(|window, event| match event {
            WindowEvent::CloseRequested { api, .. } if popout::put_off_close(window.label()) => api.prevent_close(),
            WindowEvent::Destroyed => {
                popout::gone(window.label());
                // The pop-out windows hold parts of the main window's page: the app ends with the main window
                if window.label() == MAIN_WINDOW {
                    window.app_handle().exit(0);
                }
            }
            _ => {}
        })
        .invoke_handler(tauri::generate_handler![status, list_builds, open_build, import_code, reload_build, save_build, edit_tree, tree_specs::set_tree_spec, node_power, tree_art, game_art, set_main_skill, set_skill_part, set_config, preview_node, close_popout, pob_file, pob_frame, gem_catalog, gem_power, gem_tooltip, set_gem, edit_gem, remove_gem, set_uptimes, uptime_numbers, updater::update_info, updater::set_update_checks, updater::check_update, updater::download_update, updater::restart_update, updater::open_release_notes, list_edit, list_ask,
            items::item_list, items::item_catalog, items::item_db, items::item_power, items::item_tooltip, items::add_item, items::equip_item, items::delete_items, items::sort_items, items::shared_items, items::share_item, items::unshare_item, items::item_bench, items::keep_item,
            // The build manager (build_files.rs) and the build's class, ascendancy and level (character.rs)
            build_files::make_build_folder, build_files::copy_build, build_files::rename_build, build_files::move_build, build_files::delete_build, build_files::save_build_in,
            character::new_build, character::build_classes, character::build_tree, character::set_class, character::set_ascendancy, character::set_level,
            character::character_fetch, character::character_apply, character::character_info, character::character_login,
            character::character_list, character::character_auth_status, character::character_logout,
            // The Planner: checks, upgrades, setups, transition, trade, crafting, combat settings, comparisons and the assistant endpoint
            tools::planner_checks, tools::planner_upgrades, tools::planner_transition, tools::setups_list, tools::setups_save, tools::setups_apply, tools::setups_delete,
            tools::trade_build, tools::trade_simulate, tools::craft_help, tools::combat_get, tools::combat_set, tools::compare_builds, tools::assistant_info])
        .run(tauri::generate_context!())
        .expect("the window couldn't be opened");
}
