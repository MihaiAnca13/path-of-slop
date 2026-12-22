//! The engine pool and the build it holds, shared by every command the window sends.

use crate::builds;
use crate::idle::{IdleTimer, Signal};
use base64::Engine as _;
use pob_engine::{find_pob_root, physical_core_count, Error, GemOptions, GemRow, Pool, PoolConfig, PowerMax, PowerNode, PowerOptions, PowerProgress, Result};
use serde::Serialize;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

/// The engines after engine 0 stop after this long without node power, gem power or uptimes.
pub const IDLE_STOP: Duration = Duration::from_secs(5 * 60);

/// Scratch workers requested by `evaluate_many` are clamped to at most this many engines (and to the
/// available physical cores). One worker is the default; extra workers start only when asked for.
pub const HARD_MAX_SCRATCH_WORKERS: usize = 8;

pub(crate) fn max_scratch_workers() -> usize {
    physical_core_count().min(HARD_MAX_SCRATCH_WORKERS).max(1)
}

struct ScratchPool {
    pool: Pool,
    workers: usize,
}

/// What the window shows while the engines start, and after.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    /// "starting", "ready" or "failed".
    pub state: &'static str,
    /// The engines running now: 1 while no node power, gem power or uptimes needs the others.
    pub engines: usize,
    /// The engines that run for node power, gem power and uptimes.
    pub capacity: usize,
    /// Some of the other engines are starting, because node power, gem power or uptimes asked for them. They don't
    /// wait for them: the engines join the work as they come up.
    pub growing: bool,
    pub pinned: bool,
    pub boot_ms: u64,
    pub error: Option<String>,
    pub pob_root: Option<String>,
    pub pob_version: Option<String>,
}

struct Loaded {
    name: String,
    xml: String,
}

pub(crate) struct Session {
    pool: Pool,
    build: Option<Loaded>,
    /// The build was edited in PoB's own window ("PoB UI"). The other engines can't repeat such an edit, so until the next build
    /// is loaded they stay off and engine 0 does node power, gem power and uptimes alone.
    pob_edited: bool,
}

impl Session {
    /// The engine pool of the open session, for callers that hold the session lock themselves.
    pub(crate) fn pool(&mut self) -> &mut Pool {
        &mut self.pool
    }

    /// Whether a build is open in this session.
    pub(crate) fn has_build(&self) -> bool {
        self.build.is_some()
    }
}

/// A build that was just loaded into every engine.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Opened {
    pub name: String,
    pub path: Option<String>,
    pub summary: Value,
    /// The whole passive tree: `src/Ext/Engine/Tree.lua`.
    pub tree: Value,
    /// The stats node power can rank by: `{ stat, label }`.
    pub power_stats: Value,
    /// Skill groups and equipped items: `src/Ext/Engine/Sheet.lua`.
    pub sheet: Value,
    pub load_ms: u64,
    /// What a game build planner file named that PoB can't take; empty for any other build.
    pub unknowns: Vec<String>,
}

/// The build after an edit.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Edited {
    pub summary: Value,
    pub state: Value,
    /// Skills, items, configuration and calcs as they are after the edit.
    pub sheet: Value,
    /// A different saved tree can have different nodes, art, class and ascendancy positions.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tree: Option<Value>,
    pub ms: u64,
}

/// One node's power. Name and position are in the tree the window already has.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PowerRow {
    pub id: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub distance: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub single_stat: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path_power: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub offence: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub defence: Option<f64>,
}

impl From<PowerNode> for PowerRow {
    fn from(node: PowerNode) -> PowerRow {
        PowerRow { id: node.id, distance: node.distance, single_stat: node.single_stat, path_power: node.path_power, offence: node.offence, defence: node.defence }
    }
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Power {
    pub ticket: u64,
    pub stat: Option<String>,
    pub max_depth: Option<u32>,
    pub nodes: Vec<PowerRow>,
    pub power_max: PowerMax,
    pub ms: u64,
    pub engines: usize,
}

/// Node power so far, while engines are starting: the nodes of one more slice. The `Power` that ends the request
/// holds all of them.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PowerPart {
    pub ticket: u64,
    pub nodes: Vec<PowerRow>,
    /// The largest values over every node so far.
    pub power_max: PowerMax,
    /// Slices that came back, of how many.
    pub done: usize,
    pub slices: usize,
    pub engines: usize,
    pub ms: u64,
}

/// The gems that could go into one socket, as PoB's gem list ranks them (`src/Ext/Engine/Gems.lua`).
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GemRanking {
    pub ticket: u64,
    /// "active", "support", or "new" for the first gem of a new skill group.
    pub kind: String,
    /// The skill group's index, or "new".
    pub group: Value,
    pub slot: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub current: Option<String>,
    pub stat: String,
    /// "main" (the build's main skill) or "group" (the group's own skill, as if it were the main one).
    pub measure: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base: Option<f64>,
    pub can_support: Vec<String>,
    /// Usable gems by value, best first, then the others.
    pub rows: Vec<GemRow>,
    pub ms: u64,
    pub engines: usize,
}

/// The build's numbers averaged over the states of its uptimes (`src/Ext/Engine/Uptime.lua`).
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UptimeNumbers {
    pub ticket: u64,
    /// `uptime.combine`'s answer: `states`, `uptimes`, `stats`, `sidebar`, `changed`, `calcs`. None when the build
    /// has no uptimes.
    pub weighted: Option<Value>,
    /// How many states there are, and how many were worked out (the build's own state needs none).
    pub states: usize,
    pub ran: usize,
    pub ms: u64,
    pub engines: usize,
}

pub struct Shared {
    status: Mutex<Status>,
    /// None until the engines have started. Held for as long as a request runs, so that the
    /// engines never work on two things at once.
    session: Mutex<Option<Session>>,
    /// Counts the node power requests. One that is still waiting when a newer arrives gives up.
    power_requests: AtomicU64,
    /// The same for gem rankings.
    gem_requests: AtomicU64,
    /// And for the numbers averaged over the states of uptimes.
    uptime_requests: AtomicU64,
    /// A second pool for experiments and comparisons: builds loaded there never touch the open build.
    /// It starts with one engine and grows on demand when a caller asks for workers.
    scratch: Mutex<Option<ScratchPool>>,
    /// The user's documents folder, for PoB's installed Settings.xml.
    documents: Mutex<Option<PathBuf>>,
    /// When the engines after engine 0 stop, while they run.
    idle: IdleTimer,
    /// Raised by the pool when an engine that is starting is ready to join.
    engine_ready: Arc<Signal>,
    /// Tells the window the status changed.
    notify: Mutex<Option<Box<dyn Fn(Status) + Send + Sync>>>,
    /// Tests start both the session and scratch pools as threads of this process, so they need no worker binary.
    #[cfg(test)]
    test_in_process: bool,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // A panic in one command must not take the window down with it
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn millis(since: Instant) -> u64 {
    since.elapsed().as_millis() as u64
}

fn not_ready() -> Error {
    Error::new("the engines are still starting")
}

impl Shared {
    pub fn new() -> Shared {
        let status = Status { state: "starting", engines: 0, capacity: 0, growing: false, pinned: false, boot_ms: 0, error: None, pob_root: None, pob_version: None };
        Shared {
            status: Mutex::new(status),
            session: Mutex::new(None),
            power_requests: AtomicU64::new(0),
            gem_requests: AtomicU64::new(0),
            uptime_requests: AtomicU64::new(0),
            scratch: Mutex::new(None),
            documents: Mutex::new(None),
            idle: IdleTimer::default(),
            engine_ready: Arc::default(),
            notify: Mutex::new(None),
            #[cfg(test)]
            test_in_process: false,
        }
    }

    /// Calls `tell` with the status whenever it changes after the engines have started.
    pub fn on_status(&self, tell: impl Fn(Status) + Send + Sync + 'static) {
        *lock(&self.notify) = Some(Box::new(tell));
    }

    fn update_status(&self, change: impl FnOnce(&mut Status)) {
        let status = {
            let mut status = lock(&self.status);
            change(&mut status);
            status.clone()
        };
        if let Some(tell) = lock(&self.notify).as_ref() {
            tell(status);
        }
    }

    /// Starts the engines for node power, gem power and uptimes that aren't running, without waiting for them: they
    /// load the build and join the work as they come up. Engine 0 does the work alone if they can't start.
    fn prepare_power(&self, session: &mut Session) {
        if session.pool.needs_extra_engines() && !session.pob_edited {
            if let Err(error) = session.pool.begin_extra_engines() {
                eprintln!("path-of-slop: the engines for node power couldn't start: {error}");
            }
        }
        self.show_engines(&mut session.pool);
    }

    /// Adds the engines that have come up, and shows how many run and whether others are starting.
    fn show_engines(&self, pool: &mut Pool) {
        for problem in pool.adopt_started_engines() {
            eprintln!("path-of-slop: {problem}");
        }
        let (running, starting) = (pool.len(), pool.starting_engines() > 0);
        let changed = {
            let status = lock(&self.status);
            status.engines != running || status.growing != starting
        };
        if changed {
            self.update_status(|status| {
                status.engines = running;
                status.growing = starting;
            });
        }
    }

    /// The engines after engine 0 are only needed for a while after node power, gem power or uptimes.
    fn power_done(&self, session: &mut Session) {
        self.show_engines(&mut session.pool);
        if session.pool.len() > 1 || session.pool.starting_engines() > 0 {
            self.idle.restart(IDLE_STOP);
        }
    }

    /// Adds each engine that has started to the pool as soon as it is ready, also when no node power, gem power or
    /// uptimes are running then. Never returns: run it on a thread of its own. It sleeps until an engine is ready.
    pub fn adopt_started_engines(&self) {
        loop {
            self.engine_ready.wait();
            if let Some(session) = lock(&self.session).as_mut() {
                self.show_engines(&mut session.pool);
            }
        }
    }

    /// Stops the engines after engine 0 once `IDLE_STOP` has passed without node power, gem power or uptimes. Never
    /// returns: run it on a thread of its own. It sleeps until the deadline, so it costs nothing while idle.
    pub fn stop_idle_engines(&self) {
        loop {
            self.idle.wait_until_due();
            // Wait for the scratch pool without holding the session, which window commands need. Node power
            // may have run while this waited, so check the deadline again after either lock.
            let mut scratch = lock(&self.scratch);
            if !self.idle.is_due() {
                continue;
            }
            let mut guard = lock(&self.session);
            if !self.idle.is_due() {
                continue;
            }
            self.idle.clear();
            let had_scratch = scratch.take().is_some();
            if let Some(session) = guard.as_mut() {
                session.pool.stop_extra_engines();
                self.update_status(|status| {
                    status.engines = 1;
                    status.growing = false;
                });
            } else if had_scratch {
                self.update_status(|status| {
                    status.engines = 1;
                    status.growing = false;
                });
            }
        }
    }

    pub fn status(&self) -> Status {
        lock(&self.status).clone()
    }

    /// The PoB checkout the engines run, once they have started.
    pub fn pob_root(&self) -> Option<PathBuf> {
        lock(&self.status).pob_root.as_ref().map(PathBuf::from)
    }

    /// Tests run engine pools as threads of the test process; isolated revision execution must use the same mode.
    #[cfg(test)]
    pub(crate) fn scratch_runs_in_process(&self) -> bool {
        self.test_in_process
    }

    /// Locks the open session for a whole transaction: the caller can check the baseline, edit the build,
    /// track the undo journal and roll back without another session command interleaving.
    pub(crate) fn lock_session(&self) -> MutexGuard<'_, Option<Session>> {
        lock(&self.session)
    }

    /// The user's documents folder, where PoB's installed Settings.xml lives.
    pub fn set_documents_dir(&self, dir: PathBuf) {
        *lock(&self.documents) = Some(dir);
    }

    pub fn documents_dir(&self) -> Option<PathBuf> {
        lock(&self.documents).clone()
    }

    /// Starts engine 0 and waits until PoB has loaded in it, then tells the window (if it listens yet: see
    /// [`Shared::on_status`]). The others start when node power, gem power or uptimes need them: one per physical core, at
    /// most 8 (`POB_ENGINES` overrides the number). Takes a few seconds; call it off the main thread.
    pub fn start_engines(&self) -> Status {
        let outcome = find_pob_root(None).and_then(|root| {
            let mut config = PoolConfig::new(&root);
            config.engines = std::env::var("POB_ENGINES").ok().and_then(|count| count.parse().ok()).unwrap_or(0);
            config.lazy = true;
            let ready = self.engine_ready.clone();
            config.on_engine_ready = Some(Arc::new(move || ready.raise()));
            let pool = Pool::start(config)?;
            let version = pool.request(0, &json!({ "cmd": "ping" }))?["version"].as_str().map(str::to_string);
            Ok((root, pool, version))
        });
        let status = match outcome {
            Ok((root, pool, version)) => {
                let status = Status {
                    state: "ready",
                    engines: pool.len(),
                    capacity: pool.capacity(),
                    growing: false,
                    pinned: pool.pinned(),
                    boot_ms: pool.boot_time().as_millis() as u64,
                    error: None,
                    pob_root: Some(root.to_string_lossy().into_owned()),
                    pob_version: version,
                };
                *lock(&self.session) = Some(Session { pool, build: None, pob_edited: false });
                status
            }
            Err(error) => Status { state: "failed", engines: 0, capacity: 0, growing: false, pinned: false, boot_ms: 0, error: Some(error.to_string()), pob_root: None, pob_version: None },
        };
        *lock(&self.status) = status.clone();
        if let Some(tell) = lock(&self.notify).as_ref() {
            tell(status.clone());
        }
        status
    }

    pub(crate) fn load(&self, name: String, path: Option<String>, xml: String) -> Result<Opened> {
        let mut guard = lock(&self.session);
        let session = guard.as_mut().ok_or_else(not_ready)?;
        let began = Instant::now();
        // A build that fails to load leaves the engines with nothing usable
        session.build = None;
        let summary = session.pool.load_build(&xml, &name)?;
        let load_ms = millis(began);
        let mut tree = session.pool.request(0, &json!({ "cmd": "tree" }))?;
        if let Some(fields) = tree.as_object_mut() {
            fields.remove("ok");
        }
        let power_stats = session.pool.request(0, &json!({ "cmd": "power.stats" }))?["stats"].take();
        let sheet = session.pool.request(0, &json!({ "cmd": "sheet" }))?["sheet"].take();
        session.build = Some(Loaded { name: name.clone(), xml });
        session.pob_edited = false;
        Ok(Opened { name, path, summary, tree, power_stats, sheet, load_ms, unknowns: Vec::new() })
    }

    /// A game build planner file (`.build`, JSON): `buildfile` in `src/Ext/Engine/BuildFile.lua` makes a build of
    /// it, which then loads like any other.
    fn open_build_file(&self, name: String, json: &str) -> Result<Opened> {
        let answer = {
            let mut guard = lock(&self.session);
            let session = guard.as_mut().ok_or_else(not_ready)?;
            // The request builds in engine 0, which leaves it with a build that isn't the open one. If it fails
            // part way, engine 0 gets the open build back so it still matches the others.
            let open = session.build.take();
            match session.pool.request(0, &json!({ "cmd": "buildfile", "json": json, "name": name })) {
                Ok(answer) => answer,
                Err(error) => {
                    if let Some(open) = open {
                        session.pool.request(0, &json!({ "cmd": "load", "xml": open.xml, "name": open.name }))?;
                        session.build = Some(open);
                    }
                    return Err(error.into());
                }
            }
        };
        let xml = answer["xml"].as_str().ok_or_else(|| Error::new("the engine answered without the build's XML"))?.to_string();
        let name = answer["name"].as_str().unwrap_or(&name).to_string();
        let mut opened = self.load(name, None, xml)?;
        opened.unknowns = answer["unknowns"].as_array().map(|list| list.iter().filter_map(|line| line.as_str().map(str::to_string)).collect()).unwrap_or_default();
        Ok(opened)
    }

    pub fn open_file(&self, path: &Path) -> Result<Opened> {
        if path.extension().is_some_and(|ext| ext.eq_ignore_ascii_case("build")) {
            let json = builds::read_text(path)?;
            let name = path.file_stem().and_then(|stem| stem.to_str()).unwrap_or("Build").to_string();
            return self.open_build_file(name, &json);
        }
        let (name, xml) = builds::read_file(path)?;
        self.load(name, Some(path.to_string_lossy().into_owned()), xml)
    }

    pub fn open_code(&self, pasted: &str) -> Result<Opened> {
        if pasted.trim_start().starts_with('{') {
            return self.open_build_file("Imported build".to_string(), pasted.trim());
        }
        self.load("Imported build".to_string(), None, builds::decode_code(pasted)?)
    }

    /// Loads the open build again as it was opened, dropping every edit.
    pub fn reload(&self) -> Result<Edited> {
        let mut guard = lock(&self.session);
        let session = guard.as_mut().ok_or_else(not_ready)?;
        let loaded = session.build.as_ref().ok_or_else(|| Error::new("no build is open"))?;
        let began = Instant::now();
        let summary = session.pool.load_build(&loaded.xml, &loaded.name)?;
        let mut answer = session.pool.request(0, &json!({ "cmd": "sheet.state" }))?;
        let tree = Some(session.pool.request(0, &json!({ "cmd": "tree" }))?);
        Ok(Edited { summary, state: answer["state"].take(), sheet: answer["sheet"].take(), tree, ms: millis(began) })
    }

    /// Writes the open build, with its edits, to a build file that PoB can open. Returns
    /// the path it was written to.
    pub fn save_copy(&self, path: &Path) -> Result<String> {
        let guard = lock(&self.session);
        let session = guard.as_ref().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        let answer = session.pool.request(0, &json!({ "cmd": "save" }))?;
        let xml = answer["xml"].as_str().ok_or_else(|| Error::new("the engine answered without the build's XML"))?;
        Ok(builds::write_file(path, xml)?.to_string_lossy().into_owned())
    }

    /// What allocating a passive node (or deallocating an allocated one) would change, as PoB's tree tooltip
    /// says it: `tree.preview` in `src/Ext/Engine/Tree.lua`. Changes nothing, so one engine is enough.
    pub fn preview_node(&self, id: u64) -> Result<Value> {
        let guard = lock(&self.session);
        let session = guard.as_ref().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        Ok(session.pool.request(0, &json!({ "cmd": "tree.preview", "id": id }))?["preview"].take())
    }

    /// `op` is "alloc", "dealloc", "undo" or "redo".
    pub fn edit(&self, op: &str, id: Option<u64>, attribute: Option<String>) -> Result<Edited> {
        let cmd = match op {
            "alloc" => "tree.alloc",
            "dealloc" => "tree.dealloc",
            "undo" => "tree.undo",
            "redo" => "tree.redo",
            other => return Err(Error::new(format!("unknown edit '{other}'"))),
        };
        self.edit_sheet(&json!({ "cmd": cmd, "id": id, "attribute": attribute }))
    }

    /// Makes a skill group the one the sidebar's numbers and node power are for.
    pub fn set_main_skill(&self, index: u32) -> Result<Edited> {
        self.edit_sheet(&json!({ "cmd": "skills.main", "index": index }))
    }

    pub fn set_tree_spec(&self, index: u32) -> Result<Edited> {
        self.edit_sheet(&json!({ "cmd": "tree.spec", "index": index }))
    }

    /// Chooses the part of the main skill the numbers are for, counted from 1 (the sheet lists the parts).
    pub fn set_skill_part(&self, part: u32) -> Result<Edited> {
        self.edit_sheet(&json!({ "cmd": "skills.part", "part": part }))
    }

    /// Sets one option of PoB's Configuration tab: true or false, a number (or "" to empty the field), or the
    /// number of the choice in a list.
    pub fn set_config(&self, var: &str, value: Value) -> Result<Edited> {
        self.edit_sheet(&json!({ "cmd": "config.set", "var": var, "value": value }))
    }

    /// An edit on every engine; answers with the build as it is afterwards.
    pub(crate) fn edit_sheet(&self, request: &Value) -> Result<Edited> {
        let mut guard = lock(&self.session);
        let session = guard.as_mut().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        let began = Instant::now();
        session.pool.edit(request)?;
        // The item texts hold "removing this would give you" numbers, which differ in the last digits between
        // engines, so the sheet is asked of one engine instead of compared across all
        let mut answer = session.pool.request(0, &json!({ "cmd": "sheet.state" }))?;
        let tree = if request["cmd"] == "tree.spec" { Some(session.pool.request(0, &json!({ "cmd": "tree" }))?) } else { None };
        Ok(Edited { summary: answer["summary"].take(), state: answer["state"].take(), sheet: answer["sheet"].take(), tree, ms: millis(began) })
    }

    /// One frame of PoB's own window ("PoB UI"), drawn by engine 0 after its input
    /// (`src/Ext/Engine/Screen.lua`): the frame's details, and its records as bytes. When the input edited the
    /// build, the other engines stop, since they can't repeat that edit.
    pub fn screen_frame(&self, mut request: Value) -> Result<(Value, Vec<u8>)> {
        let mut guard = lock(&self.session);
        let session = guard.as_mut().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        request["cmd"] = json!("screen.frame");
        let mut answer = session.pool.request(0, &request)?;
        let frame = answer.as_object_mut().and_then(|fields| fields.remove("frame"));
        let records = match frame {
            Some(Value::String(text)) => base64::engine::general_purpose::STANDARD.decode(text).map_err(|e| Error::new(format!("the PoB frame isn't base64: {e}")))?,
            _ => return Err(Error::new("engine 0 answered without a frame")),
        };
        if answer["edited"] == json!(true) && !session.pob_edited {
            session.pob_edited = true;
            session.pool.stop_extra_engines();
            self.update_status(|status| {
                status.engines = 1;
                status.growing = false;
            });
        }
        Ok((answer, records))
    }

    /// Runs `work` with the engines while a build is open, holding them for as long as it takes.
    pub(crate) fn with_build<T>(&self, work: impl FnOnce(&Pool) -> Result<T>) -> Result<T> {
        let guard = lock(&self.session);
        let session = guard.as_ref().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        work(&session.pool)
    }

    /// Runs `work` with every engine, as node power, gem power and uptimes do: the engines after engine 0 start for it without
    /// being waited for (`work` shares itself out with [`Pool::share_as_engines_join`] so that they join it), and stop
    /// again once nothing has needed them for a while. `wanted` is asked once the engines are free: false gives up (a
    /// newer request came in meanwhile) and answers None.
    pub(crate) fn with_power<T>(&self, wanted: impl FnOnce() -> bool, work: impl FnOnce(&mut Pool) -> Result<T>) -> Result<Option<T>> {
        let mut guard = lock(&self.session);
        if !wanted() {
            return Ok(None);
        }
        let session = guard.as_mut().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        self.prepare_power(session);
        let result = work(&mut session.pool);
        self.power_done(session);
        result.map(Some)
    }

    /// One request to engine 0 that doesn't touch the build, such as `gameart.map` (see gameart.rs). Holds the
    /// engines for that request alone.
    pub fn ask_engine(&self, request: &Value) -> Result<Value> {
        let guard = lock(&self.session);
        let session = guard.as_ref().ok_or_else(not_ready)?;
        session.pool.request(0, request)
    }

    /// A read-only or analysis request about the open build, asked of engine 0. Answers without `ok`.
    pub fn build_request(&self, request: &Value) -> Result<Value> {
        let mut answer = self.ask_engine(request)?;
        if let Some(fields) = answer.as_object_mut() {
            fields.remove("ok");
        }
        Ok(answer)
    }

    /// The open build, edits included, as the XML PoB saves. Does not change the build.
    pub fn open_xml(&self) -> Result<String> {
        let guard = lock(&self.session);
        let session = guard.as_ref().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        let answer = session.pool.request(0, &json!({ "cmd": "save" }))?;
        answer["xml"].as_str().map(str::to_string).ok_or_else(|| Error::new("the engine answered without the build's XML"))
    }

    /// Runs `work` with a pool of one engine kept apart from the open build. It is started on first use and stops
    /// when the ordinary extra engines stop after idling.
    pub fn with_scratch<T>(&self, work: impl FnOnce(&mut Pool) -> Result<T>) -> Result<T> {
        self.with_scratch_workers(1, work)
    }

    /// Runs `work` with a scratch pool holding at least `workers` engines (clamped to
    /// [`max_scratch_workers`]). Engines are started only when a caller asks for more than are running, and
    /// the whole scratch pool still stops after idling. Callers keep their own ordering and isolation.
    pub(crate) fn with_scratch_workers<T>(&self, workers: usize, work: impl FnOnce(&mut Pool) -> Result<T>) -> Result<T> {
        let root = self.pob_root().ok_or_else(not_ready)?;
        let desired = workers.clamp(1, max_scratch_workers());
        let mut guard = lock(&self.scratch);
        let needs_start = guard.as_ref().map_or(true, |scratch| scratch.workers < desired);
        if needs_start {
            // Dropping the old pool stops its engines before the new pool starts, so scratch memory stays bounded.
            *guard = None;
            let mut config = PoolConfig::new(root);
            config.engines = desired;
            config.lazy = false;
            config.idle_gc = true;
            config.on_engine_ready = None;
            #[cfg(test)]
            if self.test_in_process {
                config.in_process = true;
                config.pin = false;
            }
            *guard = Some(ScratchPool { pool: Pool::start(config)?, workers: desired });
        }
        let scratch = guard.as_mut().expect("the scratch pool was just started");
        let result = work(&mut scratch.pool);
        self.idle.restart(IDLE_STOP);
        result
    }

    /// An edit on every engine whose answer carries extra fields (a character import report, the setup list). Also
    /// takes the sheet, state and summary as the window wants them afterwards.
    pub fn edit_value(&self, request: &Value) -> Result<Value> {
        let mut guard = lock(&self.session);
        let session = guard.as_mut().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        let began = Instant::now();
        let answer = session.pool.edit(request)?;
        let mut after = session.pool.request(0, &json!({ "cmd": "sheet.state" }))?;
        if let Some(fields) = after.as_object_mut() {
            fields.remove("ok");
            fields.insert("ms".into(), json!(millis(began)));
            for key in ["character", "setups", "errors"] {
                if let Some(value) = answer.get(key) {
                    fields.insert(key.into(), value.clone());
                }
            }
        }
        Ok(after)
    }

    /// The power of every passive node for `stat` (None: PoB's combined offence/defence view).
    /// Returns None when a newer request arrived while this one waited for the engines.
    /// `ticket` is the caller's own name for the request and comes back with the answer. While engines are starting,
    /// `on_part` gets the nodes slice by slice as they are worked out.
    pub fn node_power(&self, stat: Option<String>, max_depth: Option<u32>, ticket: u64, mut on_part: impl FnMut(PowerPart)) -> Result<Option<Power>> {
        let arrival = self.power_requests.fetch_add(1, Ordering::SeqCst) + 1;
        let mut guard = lock(&self.session);
        if self.power_requests.load(Ordering::SeqCst) != arrival {
            return Ok(None);
        }
        let session = guard.as_mut().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        let began = Instant::now();
        self.prepare_power(session);
        let options = PowerOptions { stat: stat.clone(), max_depth };
        let power = session.pool.node_power_as_engines_join(&options, &mut |part: PowerProgress| {
            let engines = part.engines;
            if lock(&self.status).engines != engines {
                self.update_status(|status| status.engines = engines);
            }
            let nodes = part.nodes.iter().cloned().map(PowerRow::from).collect();
            on_part(PowerPart { ticket, nodes, power_max: part.power_max, done: part.done, slices: part.slices, engines, ms: millis(began) });
        });
        self.power_done(session);
        let power = power?;
        Ok(Some(Power { ticket, stat, max_depth, nodes: power.nodes.into_iter().map(PowerRow::from).collect(), power_max: power.power_max, ms: millis(began), engines: session.pool.len() }))
    }

    /// Every gem PoB knows and the stats a gem ranking can be by: `gems.catalog` in `src/Ext/Engine/Gems.lua`.
    pub fn gem_catalog(&self) -> Result<Value> {
        let guard = lock(&self.session);
        let session = guard.as_ref().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        let mut catalog = session.pool.request(0, &json!({ "cmd": "gems.catalog" }))?;
        if let Some(fields) = catalog.as_object_mut() {
            fields.remove("ok");
        }
        Ok(catalog)
    }

    /// PoB's tooltip for a gem that isn't in a socket, at the level a ranking worked it out at: `gems.tooltip`.
    pub fn gem_tooltip(&self, gem_id: &str, level: Option<Value>) -> Result<Value> {
        let guard = lock(&self.session);
        let session = guard.as_ref().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        let mut tooltip = session.pool.request(0, &json!({ "cmd": "gems.tooltip", "gemId": gem_id, "level": level }))?;
        if let Some(fields) = tooltip.as_object_mut() {
            fields.remove("ok");
        }
        Ok(tooltip)
    }

    /// Ranks the gems for one socket: `group` is a skill group's index or "new", `slot` counts from 1 (one past
    /// the last gem is a new socket); `options` are those of [`GemOptions`], None leaving them to the socket and
    /// the build. Returns None when a newer ranking arrived while this one waited for the engines; `ticket`
    /// comes back with the answer, as for node power.
    pub fn gem_power(&self, group: Value, slot: u32, options: GemOptions, ticket: u64) -> Result<Option<GemRanking>> {
        let arrival = self.gem_requests.fetch_add(1, Ordering::SeqCst) + 1;
        let mut guard = lock(&self.session);
        if self.gem_requests.load(Ordering::SeqCst) != arrival {
            return Ok(None);
        }
        let session = guard.as_mut().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        let began = Instant::now();
        self.prepare_power(session);
        let ranking = session.pool.gem_power_as_engines_join(&group, slot, &options);
        self.power_done(session);
        let ranking = ranking?;
        Ok(Some(GemRanking {
            ticket,
            kind: ranking.kind,
            group: ranking.group,
            slot: ranking.slot,
            current: ranking.current,
            stat: ranking.stat,
            measure: ranking.measure,
            base: ranking.base,
            can_support: ranking.can_support,
            rows: ranking.rows,
            ms: millis(began),
            engines: session.pool.len(),
        }))
    }

    /// Puts a gem into a socket as PoB's gem box does; `group` "new" makes a new skill group for it. `level` is
    /// a ranking's: the gem goes in at the level it was worked out at. None is PoB's default gem level.
    pub fn set_gem(&self, group: Value, slot: Option<u32>, gem_id: &str, level: Option<Value>) -> Result<Edited> {
        self.edit_sheet(&json!({ "cmd": "skills.setGem", "group": group, "slot": slot, "gemId": gem_id, "level": level }))
    }

    /// Changes a gem's level, quality or whether it is enabled; None leaves that as it is.
    pub fn edit_gem(&self, group: u32, slot: u32, level: Option<u32>, quality: Option<u32>, enabled: Option<bool>) -> Result<Edited> {
        self.edit_sheet(&json!({ "cmd": "skills.gem", "group": group, "slot": slot, "level": level, "quality": quality, "enabled": enabled }))
    }

    /// Takes a gem out of its skill group; the gems after it move up.
    pub fn remove_gem(&self, group: u32, slot: u32) -> Result<Edited> {
        self.edit_sheet(&json!({ "cmd": "skills.removeGem", "group": group, "slot": slot }))
    }

    /// Starts engine 0 in-process for tests, so they need no worker binary. Tests must serialize use of this
    /// (in-process engines enter the PoB `src/` folder and share the room's Lua state only per thread).
    #[cfg(test)]
    pub fn start_in_process_for_tests() -> Result<Shared> {
        let root = find_pob_root(None)?;
        let mut config = PoolConfig::new(&root);
        config.engines = 1;
        config.lazy = false;
        config.in_process = true;
        config.pin = false;
        config.idle_gc = false;
        config.on_engine_ready = None;
        let pool = Pool::start(config)?;
        let version = pool.request(0, &json!({ "cmd": "ping" }))?["version"].as_str().map(str::to_string);
        let status = Status {
            state: "ready",
            engines: pool.len(),
            capacity: pool.capacity(),
            growing: false,
            pinned: pool.pinned(),
            boot_ms: pool.boot_time().as_millis() as u64,
            error: None,
            pob_root: Some(root.to_string_lossy().into_owned()),
            pob_version: version,
        };
        let shared = Shared::new();
        *lock(&shared.session) = Some(Session { pool, build: None, pob_edited: false });
        *lock(&shared.status) = status;
        #[cfg(test)]
        {
            let mut shared = shared;
            shared.test_in_process = true;
            Ok(shared)
        }
    }

    /// Stops every engine (the update replaces the program file they run from). Waits for a request in progress.
    pub fn stop_engines(&self) {
        *lock(&self.session) = None;
        *lock(&self.scratch) = None;
    }
    /// An edit of the list view, which works PoB's Skills and Items tabs as their own controls do: `cmd` is one
    /// of [`LIST_EDITS`] and `args` holds the request's other fields (see `src/Ext/Engine/Engine.lua`).
    pub fn list_edit(&self, cmd: &str, args: Value) -> Result<Edited> {
        if !LIST_EDITS.contains(&cmd) {
            return Err(Error::new(format!("'{cmd}' isn't an edit of the list view")));
        }
        self.edit_sheet(&with_cmd(cmd, args)?)
    }

    /// A question of the list view that changes nothing, asked of engine 0: one of [`LIST_ASKS`].
    pub fn list_ask(&self, cmd: &str, args: Value) -> Result<Value> {
        if !LIST_ASKS.contains(&cmd) {
            return Err(Error::new(format!("'{cmd}' isn't a question of the list view")));
        }
        let guard = lock(&self.session);
        let session = guard.as_ref().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        let mut answer = session.pool.request(0, &with_cmd(cmd, args)?)?;
        if let Some(fields) = answer.as_object_mut() {
            fields.remove("ok");
        }
        Ok(answer)
    }

    /// Replaces the build's uptimes: `uptime.set` in `src/Ext/Engine/Uptime.lua`. The rankings average over the
    /// states of the uptimes on every engine, so it goes to all of them through the edit path and is recorded for
    /// engines that start later. Answers with the uptimes as the engine keeps them.
    pub fn set_uptimes(&self, uptimes: Value) -> Result<Value> {
        let mut guard = lock(&self.session);
        let session = guard.as_mut().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        Ok(session.pool.edit(&json!({ "cmd": "uptime.set", "uptimes": uptimes }))?["uptimes"].take())
    }

    /// The build's numbers averaged over the states of its uptimes, each state worked out on an engine of its own
    /// where there are several. The other engines start for this when two states or more need working out, and the
    /// states are handed to them as they join; one state runs on the engines there are. Returns None when a newer
    /// request arrived while this one waited for the engines; `ticket` comes back with the answer, as for node power.
    pub fn uptime_numbers(&self, ticket: u64) -> Result<Option<UptimeNumbers>> {
        let arrival = self.uptime_requests.fetch_add(1, Ordering::SeqCst) + 1;
        let mut guard = lock(&self.session);
        if self.uptime_requests.load(Ordering::SeqCst) != arrival {
            return Ok(None);
        }
        let session = guard.as_mut().ok_or_else(not_ready)?;
        if session.build.is_none() {
            return Err(Error::new("no build is open"));
        }
        let began = Instant::now();
        let plan = session.pool.uptime_plan()?;
        if plan.is_empty() {
            return Ok(Some(UptimeNumbers { ticket, weighted: None, states: 0, ran: 0, ms: millis(began), engines: session.pool.len() }));
        }
        let extra = plan.to_run() >= 2;
        if extra {
            self.prepare_power(session);
        }
        let weighted = if extra { session.pool.uptime_weigh_as_engines_join(&plan) } else { session.pool.uptime_weigh(&plan) };
        if extra {
            self.power_done(session);
        }
        let weighted = weighted?;
        let engines = if extra { session.pool.len() } else { weighted.timing.engines.len() };
        Ok(Some(UptimeNumbers {
            ticket,
            weighted: Some(weighted.numbers),
            states: plan.states(),
            ran: plan.to_run(),
            ms: millis(began),
            engines,
        }))
    }
}

/// The edits of PoB's Skills and Items tabs that the list view makes: skill groups, the Gem Options box, the flask
/// and charm Activate boxes and the weapon set. Its item slots use the Stash's commands (items.rs), which do what a
/// slot's dropdown does.
const LIST_EDITS: &[&str] = &[
    "skills.group",
    "skills.newGroup",
    "skills.deleteGroup",
    "skills.deleteAll",
    "skills.options",
    "items.activate",
    "items.weaponSet",
];

/// The tooltips of the list view's gem dropdowns, with PoB's differences; an item's is items.rs's `item_tooltip`.
const LIST_ASKS: &[&str] = &["gems.compare"];

/// A request: `args` (an object, or null for none) with `cmd` set.
fn with_cmd(cmd: &str, args: Value) -> Result<Value> {
    let mut request = match args {
        Value::Object(fields) => fields,
        Value::Null => serde_json::Map::new(),
        _ => return Err(Error::new("a request's arguments are an object")),
    };
    request.insert("cmd".into(), Value::String(cmd.into()));
    Ok(Value::Object(request))
}

impl pob_tools::MarketHost for Shared {
    fn documents_dir(&self) -> Option<PathBuf> {
        Shared::documents_dir(self)
    }

    fn pob_root(&self) -> Option<PathBuf> {
        Shared::pob_root(self)
    }

    fn ask_engine(&self, request: &Value) -> std::result::Result<Value, String> {
        Shared::ask_engine(self, request).map_err(|error| error.to_string())
    }

    fn build_request(&self, request: &Value) -> std::result::Result<Value, String> {
        Shared::build_request(self, request).map_err(|error| error.to_string())
    }
}
