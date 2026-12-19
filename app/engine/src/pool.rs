//! A pool of PoB engines, one per thread, and the work that is split between them.

mod joining;

pub use joining::PowerProgress;

use crate::cores;
use crate::lua::Engine;
use crate::{Error, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::cmp::Ordering;
use std::collections::HashSet;
use std::io::{BufRead, BufReader, BufWriter, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::{mpsc, Arc};
use std::thread;
use std::time::{Duration, Instant};

/// PoB's XML and JSON parsers recurse; give them more room than Rust's 2 MB default.
const ENGINE_STACK_BYTES: usize = 16 * 1024 * 1024;

pub struct PoolConfig {
    /// The PoB checkout (the folder that holds `src/` and `runtime/`).
    pub pob_root: PathBuf,
    /// How many engines to start. 0 means one per physical core, at most 8.
    pub engines: usize,
    /// Keep each engine on its own physical core.
    pub pin: bool,
    /// After a node power run, let every engine collect its garbage while nobody waits.
    pub idle_gc: bool,
    /// false (the default): every engine is a child process. true: every engine is a thread
    /// of this process, which then changes its working directory to PoB's `src/`.
    /// Processes are faster once several engines run at the same time, because engines in
    /// one process compete for its memory bookkeeping. Measured on a Ryzen 7 5800X with 8
    /// engines: 0.54 s per node power run as processes, 0.74 s as threads.
    pub in_process: bool,
    /// The program started for each engine process; it must call
    /// [`crate::run_worker_if_requested`] first thing. Default: this program itself.
    pub worker_exe: Option<PathBuf>,
    /// Start only engine 0 now. The rest of the `engines` start when [`Pool::start_extra_engines`] or
    /// [`Pool::begin_extra_engines`] is called and stop with [`Pool::stop_extra_engines`]. Default: false, every
    /// engine starts at once.
    pub lazy: bool,
    /// Called, from an engine's thread, when an engine that [`Pool::begin_extra_engines`] started is ready to join:
    /// [`Pool::adopt_started_engines`] then adds it without waiting.
    pub on_engine_ready: Option<Arc<dyn Fn() + Send + Sync>>,
}

impl PoolConfig {
    pub fn new(pob_root: impl Into<PathBuf>) -> PoolConfig {
        PoolConfig { pob_root: pob_root.into(), engines: 0, pin: true, idle_gc: true, in_process: false, worker_exe: None, lazy: false, on_engine_ready: None }
    }
}

/// What is done with an engine's answer, and the time it spent on it.
type Reply = Box<dyn FnOnce(Result<String>, Duration) + Send>;

enum Job {
    Request(String, Reply),
    Stop,
}

struct Worker {
    jobs: mpsc::Sender<Job>,
    thread: Option<thread::JoinHandle<()>>,
}

impl Worker {
    /// Queues a request; `reply` gets the answer, or an error when the engine has stopped.
    fn send(&self, engine: usize, request: String, reply: Reply) {
        if let Err(mpsc::SendError(Job::Request(_, reply))) = self.jobs.send(Job::Request(request, reply)) {
            reply(Err(Error::new(format!("engine {engine} has stopped"))), Duration::ZERO);
        }
    }
}

/// Where the engines live.
#[derive(Clone)]
enum Backend {
    Threads,
    Processes { exe: PathBuf, pob_root: PathBuf },
}

/// One engine, as its worker thread sees it.
enum Link {
    Local(Engine),
    Remote { process: Child, input: Option<BufWriter<ChildStdin>>, output: BufReader<ChildStdout> },
}

impl Link {
    fn open(backend: &Backend, core: Option<usize>) -> Result<Link> {
        match backend {
            Backend::Threads => {
                if let Some(mask) = core {
                    cores::pin_current_thread(mask);
                }
                Ok(Link::Local(Engine::boot()?))
            }
            Backend::Processes { exe, pob_root } => {
                let mut command = Command::new(exe);
                command.arg(crate::worker::COMMAND).arg("--pob").arg(pob_root);
                if let Some(mask) = core {
                    command.arg("--core-mask").arg(mask.to_string());
                }
                command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::inherit());
                #[cfg(windows)]
                {
                    use std::os::windows::process::CommandExt;
                    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
                    command.creation_flags(CREATE_NO_WINDOW);
                }
                let mut process = command.spawn().map_err(|e| Error::new(format!("can't start {}: {e}", exe.display())))?;
                let input = process.stdin.take().map(BufWriter::new);
                let output = process.stdout.take().map(BufReader::new).ok_or_else(|| Error::new("the engine process has no output pipe"))?;
                let mut link = Link::Remote { process, input, output };
                // Its first line says whether PoB loaded
                let ready = link.read_line()?;
                let ready: Value = serde_json::from_str(&ready).map_err(|_| Error::new(format!("{} isn't an engine program: it printed '{}'", exe.display(), ready.trim())))?;
                if ready["ok"].as_bool() != Some(true) {
                    return Err(Error::new(ready["error"].as_str().unwrap_or("the engine process failed to start")));
                }
                Ok(link)
            }
        }
    }

    fn read_line(&mut self) -> Result<String> {
        let Link::Remote { output, .. } = self else {
            return Err(Error::new("an engine thread has no pipe to read"));
        };
        let mut line = String::new();
        match output.read_line(&mut line) {
            Ok(0) => Err(Error::new("the engine process exited")),
            Ok(_) => Ok(line),
            Err(e) => Err(Error::new(format!("can't read from the engine process: {e}"))),
        }
    }

    fn ask(&mut self, request: &str) -> Result<String> {
        match self {
            Link::Local(engine) => engine.handle(request),
            Link::Remote { input, .. } => {
                let pipe = input.as_mut().ok_or_else(|| Error::new("the engine process is closed"))?;
                pipe.write_all(request.as_bytes())
                    .and_then(|_| pipe.write_all(b"\n"))
                    .and_then(|_| pipe.flush())
                    .map_err(|e| Error::new(format!("can't write to the engine process: {e}")))?;
                self.read_line()
            }
        }
    }
}

impl Drop for Link {
    fn drop(&mut self) {
        if let Link::Remote { process, input, .. } = self {
            // Closing its input ends the engine process
            drop(input.take());
            let _ = process.wait();
        }
    }
}

/// An answer that an engine is still working on.
pub struct Pending {
    answer: mpsc::Receiver<(Result<String>, Duration)>,
}

impl Pending {
    /// A reply that the returned Pending waits for.
    fn channel() -> (Reply, Pending) {
        let (sender, answer) = mpsc::channel();
        (Box::new(move |result, spent| drop(sender.send((result, spent)))), Pending { answer })
    }

    /// Waits for the answer. A request the engine refused (`ok = false`) is an error.
    pub fn wait(self) -> Result<Value> {
        self.wait_timed().map(|(value, _)| value)
    }

    /// Like [`Pending::wait`], with the time the engine spent on the request.
    pub fn wait_timed(self) -> Result<(Value, Duration)> {
        let (text, spent) = self.answer.recv().map_err(|_| Error::new("an engine thread stopped before it answered"))?;
        Ok((answer_value(text)?, spent))
    }
}

/// An engine's answer as JSON. A request the engine refused (`ok = false`) is an error.
fn answer_value(text: Result<String>) -> Result<Value> {
    let value: Value = serde_json::from_str(&text?).map_err(|e| Error::new(format!("an engine answered with invalid JSON: {e}")))?;
    if value.get("ok").and_then(Value::as_bool) == Some(true) {
        Ok(value)
    } else {
        let message = value.get("error").and_then(Value::as_str).unwrap_or("the engine refused the request without saying why");
        Err(Error::new(message))
    }
}

/// What to work out for every passive node.
#[derive(Debug, Clone, Default)]
pub struct PowerOptions {
    /// A stat of PoB's power report ("Life", "CombinedDPS", "FullDPS"...). None is PoB's
    /// combined offence/defence view.
    pub stat: Option<String>,
    /// Only nodes at most this many points away from the allocated tree.
    pub max_depth: Option<u32>,
}

/// One passive node's power, as PoB's own PowerBuilder worked it out.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PowerNode {
    pub id: Value,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default, rename = "type")]
    pub kind: Option<String>,
    #[serde(default)]
    pub ascendancy: Option<String>,
    #[serde(default)]
    pub alloc: bool,
    /// Passive points needed to reach the node (1000 when it can't be reached).
    #[serde(default)]
    pub distance: Option<f64>,
    /// Change of the chosen stat from this node alone (or the offence value in the combined view).
    #[serde(default)]
    pub single_stat: Option<f64>,
    /// Change of the chosen stat from allocating the whole path to this node.
    #[serde(default)]
    pub path_power: Option<f64>,
    /// Combined view: DPS gained, as a fraction of current DPS.
    #[serde(default)]
    pub offence: Option<f64>,
    /// Combined view: PoB's defence score.
    #[serde(default)]
    pub defence: Option<f64>,
}

impl PowerNode {
    /// Gain per passive point: the whole path's gain divided by its length, as PoB's power
    /// report shows it. In the combined view, the node's DPS gain divided by the distance.
    pub fn per_point(&self) -> Option<f64> {
        let distance = self.distance.filter(|d| *d >= 1.0)?;
        self.path_power.or(self.offence).map(|gain| gain / distance)
    }
}

/// The largest values over the tree, which PoB uses to scale its heat map.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PowerMax {
    pub single_stat: f64,
    pub offence: f64,
    pub offence_per_point: f64,
    pub defence: f64,
    pub defence_per_point: f64,
}

impl PowerMax {
    fn merge(&mut self, other: &PowerMax) {
        self.single_stat = self.single_stat.max(other.single_stat);
        self.offence = self.offence.max(other.offence);
        self.offence_per_point = self.offence_per_point.max(other.offence_per_point);
        self.defence = self.defence.max(other.defence);
        self.defence_per_point = self.defence_per_point.max(other.defence_per_point);
    }
}

#[derive(Debug, Clone, Default)]
pub struct PowerTiming {
    /// Dividing the tree between the engines.
    pub plan: Duration,
    /// From sending the slices until the last engine answered.
    pub run: Duration,
    /// What each engine spent on its slice.
    pub engines: Vec<Duration>,
}

#[derive(Debug, Clone)]
pub struct NodePower {
    /// Every node PoB gave a power to, sorted by id.
    pub nodes: Vec<PowerNode>,
    pub power_max: PowerMax,
    pub timing: PowerTiming,
}

/// How to rank the gems for one socket (`gems.candidates` in `src/Ext/Engine/Gems.lua`). A missing field
/// is None, so that a window can send only what it chooses.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct GemOptions {
    /// "active" or "support". None: the kind of the gem in the socket; for a new socket supports, or
    /// active gems in a group without gems.
    pub kind: Option<String>,
    /// One of the stats of PoB's "Sort gems by DPS" list ("CombinedDPS", "FullDPS", "TotalEHP"...).
    /// None is the build's own choice.
    pub stat: Option<String>,
    /// The level every gem is worked out at: "max", "character", "current" (the level of the gem in the
    /// socket) or a gem level. None is the build's default gem level setting.
    pub level: Option<Value>,
    /// "main": the stat of the build's main skill, as PoB's gem list measures it (None is this). "group":
    /// the stat of the socket's own skill group, as if it were the main skill.
    pub measure: Option<String>,
}

/// One gem in the socket, as PoB's gem list worked it out.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct GemRow {
    /// The gem's key in PoB's gem data.
    pub id: String,
    /// The stat with this gem in the socket. None when PoB's number isn't finite.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<f64>,
    /// false when the gem can't work there; `reason` then says why, in PoB's words where it has them.
    pub usable: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Debug, Clone)]
pub struct GemPower {
    /// "active", "support", or "new" for the first gem of a new skill group.
    pub kind: String,
    /// The skill group's index, or "new".
    pub group: Value,
    pub slot: u32,
    /// The gem in the socket now.
    pub current: Option<String>,
    pub stat: String,
    /// "main" or "group", as in [`GemOptions::measure`].
    pub measure: String,
    /// The stat as the build is now. None when PoB's number isn't finite.
    pub base: Option<f64>,
    /// Supports that can support a skill of the group; empty for active sockets.
    pub can_support: Vec<String>,
    /// Every candidate: the usable ones by value, best first, then the others.
    pub rows: Vec<GemRow>,
    /// `plan` is listing the candidates on engine 0, `run` working them out.
    pub timing: PowerTiming,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GemCandidates {
    kind: String,
    group: Value,
    slot: u32,
    #[serde(default)]
    current: Option<String>,
    stat: String,
    measure: String,
    #[serde(default)]
    base: Option<f64>,
    ids: Vec<String>,
    #[serde(default)]
    can_support: Vec<String>,
}

#[derive(Deserialize)]
struct GemRunAnswer {
    #[serde(default)]
    base: Option<f64>,
    rows: Vec<GemRow>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SliceAnswer {
    nodes: Vec<PowerNode>,
    #[serde(default)]
    power_max: PowerMax,
}

/// One engine process's memory in MB. `private_mb` is Private_Dirty on Linux, PrivateUsage on Windows and
/// phys_footprint on macOS; `resident_mb` is the resident set (the working set on Windows).
#[derive(Debug, Clone, Copy)]
pub struct EngineMemory {
    pub pid: u32,
    pub heap_mb: f64,
    pub private_mb: f64,
    pub resident_mb: f64,
    pub proportional_mb: Option<f64>,
}

pub struct Pool {
    workers: Vec<Worker>,
    boot_time: Duration,
    pinned: bool,
    idle_gc: bool,
    backend: Backend,
    /// The physical cores engines are pinned to; empty when they aren't.
    cores: Vec<usize>,
    /// How many engines the pool has when every one of them runs.
    capacity: usize,
    /// The build as it was loaded, and every request that changed it since, in order: what an engine that starts
    /// later is given, so that it holds the build as it is now and has the same history of edits.
    origin: Option<Origin>,
    /// Engines that are starting and join when they hold the build (joining.rs).
    joining: joining::Joining,
}

struct Origin {
    xml: String,
    name: String,
    edits: Vec<String>,
}

impl Pool {
    /// Starts the engines and waits until PoB has loaded in every one of them.
    pub fn start(config: PoolConfig) -> Result<Pool> {
        let started = Instant::now();
        let backend = if config.in_process {
            open_pob(&config.pob_root)?;
            Backend::Threads
        } else {
            if !config.pob_root.join("src").join("Ext").join("Engine").join("Boot.lua").is_file() {
                return Err(Error::new(format!("{} has no src/Ext/Engine/Boot.lua", config.pob_root.display())));
            }
            let exe = match &config.worker_exe {
                Some(exe) => exe.clone(),
                None => std::env::current_exe().map_err(|e| Error::new(format!("can't find this program's own path: {e}")))?,
            };
            Backend::Processes { exe, pob_root: config.pob_root.clone() }
        };

        let cores = if config.pin { cores::physical_cores() } else { Vec::new() };
        let capacity = if config.engines == 0 { cores::default_engine_count() } else { config.engines };
        let mut pool = Pool {
            workers: Vec::with_capacity(capacity),
            boot_time: Duration::ZERO,
            pinned: !cores.is_empty(),
            idle_gc: config.idle_gc,
            backend,
            cores,
            capacity,
            origin: None,
            joining: joining::Joining::new(config.on_engine_ready),
        };
        pool.start_workers(0, if config.lazy { 1 } else { capacity })?;
        pool.boot_time = started.elapsed();
        Ok(pool)
    }

    /// Starts the engines with the indices `from..to` and waits until PoB has loaded in each of them. When one
    /// fails, none of them stays.
    fn start_workers(&mut self, from: usize, to: usize) -> Result<()> {
        let (ready_tx, ready_rx) = mpsc::channel::<(usize, Result<()>)>();
        for index in from..to {
            let ready = ready_tx.clone();
            match self.spawn_worker(index, move |booted| drop(ready.send((index, booted)))) {
                Ok(worker) => self.workers.push(worker),
                Err(error) => {
                    self.stop_workers(from);
                    return Err(error);
                }
            }
        }
        drop(ready_tx);
        let mut failure = None;
        for _ in from..to {
            match ready_rx.recv() {
                Ok((_, Ok(()))) => {}
                Ok((index, Err(error))) => failure = failure.or(Some(Error::new(format!("engine {index} failed to start: {error}")))),
                Err(_) => failure = failure.or(Some(Error::new("an engine thread died while PoB was loading"))),
            }
        }
        match failure {
            Some(error) => {
                self.stop_workers(from);
                Err(error)
            }
            None => Ok(()),
        }
    }

    /// Starts the thread of engine `index`, which starts the engine and then answers the requests sent to it, in
    /// order. Doesn't wait: `booted` hears whether PoB loaded. Requests sent meanwhile wait for the engine.
    fn spawn_worker(&self, index: usize, booted: impl FnOnce(Result<()>) + Send + 'static) -> Result<Worker> {
        let (jobs_tx, jobs_rx) = mpsc::channel::<Job>();
        let backend = self.backend.clone();
        let core = if self.cores.is_empty() { None } else { Some(self.cores[index % self.cores.len()]) };
        let thread = thread::Builder::new()
            .name(format!("pob-engine-{index}"))
            .stack_size(ENGINE_STACK_BYTES)
            .spawn(move || {
                let mut engine = match Link::open(&backend, core) {
                    Ok(engine) => {
                        booted(Ok(()));
                        engine
                    }
                    Err(error) => {
                        booted(Err(error));
                        // Requests that were waiting for it hear that it stopped; later ones can't be sent
                        for job in jobs_rx.try_iter() {
                            if let Job::Request(_, reply) = job {
                                reply(Err(Error::new(format!("engine {index} failed to start"))), Duration::ZERO);
                            }
                        }
                        return;
                    }
                };
                for job in jobs_rx {
                    match job {
                        Job::Request(request, reply) => {
                            let began = Instant::now();
                            let answer = engine.ask(&request);
                            reply(answer, began.elapsed());
                        }
                        Job::Stop => break,
                    }
                }
            })
            .map_err(|e| Error::new(format!("can't start an engine thread: {e}")))?;
        Ok(Worker { jobs: jobs_tx, thread: Some(thread) })
    }

    /// Stops the engines from index `from` on and waits until they have ended.
    fn stop_workers(&mut self, from: usize) {
        let stopped = self.workers.split_off(from.min(self.workers.len()));
        for worker in &stopped {
            let _ = worker.jobs.send(Job::Stop);
        }
        for mut worker in stopped {
            if let Some(thread) = worker.thread.take() {
                let _ = thread.join();
            }
        }
    }

    /// How many engines the pool has when all of them run.
    pub fn capacity(&self) -> usize {
        self.capacity
    }

    /// Whether some engines aren't running, and [`Pool::start_extra_engines`] has something to do.
    pub fn needs_extra_engines(&self) -> bool {
        self.workers.len() < self.capacity
    }

    /// Starts the engines that aren't running and brings them to the build as it is now: each loads the build
    /// as it was loaded and repeats every edit made since, in order, so that it holds the same build with the
    /// same history of edits (undo and redo work on it) and the engines still agree on everything, such as which
    /// of two equally short paths leads to a node. Needs a loaded build. Waits until every one of them has joined
    /// ([`Pool::begin_extra_engines`] doesn't wait). Does nothing when every engine runs.
    pub fn start_extra_engines(&mut self) -> Result<()> {
        self.begin_extra_engines()?;
        self.wait_for_started_engines()
    }

    /// Stops every engine but engine 0, which frees their memory. [`Pool::start_extra_engines`] starts them again.
    pub fn stop_extra_engines(&mut self) {
        self.joining.stop_all();
        self.stop_workers(1);
    }

    /// The number of engines.
    pub fn len(&self) -> usize {
        self.workers.len()
    }

    pub fn is_empty(&self) -> bool {
        self.workers.is_empty()
    }

    /// How long it took to start every engine.
    pub fn boot_time(&self) -> Duration {
        self.boot_time
    }

    /// Whether each engine is kept on its own physical core.
    pub fn pinned(&self) -> bool {
        self.pinned
    }

    /// Queues a request for one engine without waiting for the answer.
    pub fn send(&self, engine: usize, request: &Value) -> Pending {
        self.send_text(engine, request.to_string())
    }

    fn send_text(&self, engine: usize, request: String) -> Pending {
        let (reply, pending) = Pending::channel();
        match self.workers.get(engine) {
            Some(worker) => worker.send(engine, request, reply),
            None => reply(Err(Error::new(format!("there is no engine {engine}"))), Duration::ZERO),
        }
        pending
    }

    /// Sends a request to one engine and waits for its answer.
    pub fn request(&self, engine: usize, request: &Value) -> Result<Value> {
        self.send(engine, request).wait()
    }

    /// Sends the same request to every engine at once and waits for all answers.
    pub fn broadcast(&self, request: &Value) -> Result<Vec<Value>> {
        let pending: Vec<Pending> = (0..self.len()).map(|engine| self.send(engine, request)).collect();
        pending.into_iter().map(Pending::wait).collect()
    }

    /// Loads a build from its XML into every running engine and returns its summary.
    pub fn load_build(&mut self, xml: &str, name: &str) -> Result<Value> {
        let answers = self.broadcast(&json!({ "cmd": "load", "xml": xml, "name": name }))?;
        let summary = answers.first().map(|answer| answer["summary"].clone()).ok_or_else(|| Error::new("the pool has no engines"))?;
        self.origin = Some(Origin { xml: xml.to_string(), name: name.to_string(), edits: Vec::new() });
        self.retarget_started_engines();
        for (engine, answer) in answers.iter().enumerate().skip(1) {
            if answer["summary"] != summary {
                return Err(Error::new(format!("engine {engine} loaded the build differently from engine 0")));
            }
        }
        Ok(summary)
    }

    /// Sends an edit of the build (`tree.alloc`, `tree.dealloc`, `tree.undo`, `tree.redo`) or a
    /// setting saved with it (`combat.set`, `uptime.set`) to every engine, so that they keep
    /// holding the same build and settings, and returns the answer from engine 0 (`summary` and
    /// `state` for build edits). A request PoB refuses is an error and changes nothing. Engines
    /// that answer differently are an error that says which, and where their answers first differ.
    ///
    pub fn edit(&mut self, request: &Value) -> Result<Value> {
        let pending: Vec<Pending> = (0..self.len()).map(|engine| self.send(engine, request)).collect();
        let mut answers: Vec<Result<Value>> = pending.into_iter().map(Pending::wait).collect();
        if answers.is_empty() {
            return Err(Error::new("the pool has no engines"));
        }
        if let Some(disagreement) = disagreement(&answers) {
            return Err(Error::new(format!("the engines no longer hold the same build ({disagreement}): load the build again")));
        }
        if answers[0].is_ok() {
            if let Some(origin) = &mut self.origin {
                origin.edits.push(request.to_string());
            }
            self.joining.build_changed();
        }
        answers.swap_remove(0)
    }

    /// Loads a build file into every engine.
    pub fn load_build_file(&mut self, path: &Path) -> Result<Value> {
        let xml = std::fs::read_to_string(path).map_err(|e| Error::new(format!("can't read {}: {e}", path.display())))?;
        let name = path.file_stem().and_then(|stem| stem.to_str()).unwrap_or("Build");
        self.load_build(&xml, name)
    }

    /// Works out the power of every passive node, each engine taking a share of the tree.
    /// Every engine must hold the same build ([`Pool::load_build`]).
    pub fn node_power(&self, options: &PowerOptions) -> Result<NodePower> {
        let began = Instant::now();
        let plan = self.request(0, &json!({ "cmd": "power.plan", "slices": self.len(), "stat": options.stat }))?;
        let slices = plan["slices"].as_array().filter(|slices| slices.len() == self.len()).ok_or_else(|| Error::new("the plan doesn't have one slice per engine"))?;
        let plan_time = began.elapsed();

        let began = Instant::now();
        let pending: Vec<Pending> = slices
            .iter()
            .enumerate()
            .map(|(engine, ids)| self.send(engine, &json!({ "cmd": "power.run", "ids": ids, "stat": options.stat, "maxDepth": options.max_depth, "cluster": engine == 0 })))
            .collect();
        let mut answers = Vec::with_capacity(pending.len());
        for (engine, pending) in pending.into_iter().enumerate() {
            answers.push(pending.wait_timed().map_err(|e| Error::new(format!("engine {engine}: {e}")))?);
        }
        let run_time = began.elapsed();

        let mut nodes = Vec::new();
        let mut seen = HashSet::new();
        let mut power_max = PowerMax::default();
        let mut engine_times = Vec::with_capacity(answers.len());
        for (answer, spent) in answers {
            let slice: SliceAnswer = serde_json::from_value(answer).map_err(|e| Error::new(format!("an engine's node power answer has an unexpected shape: {e}")))?;
            for node in slice.nodes {
                if !seen.insert(node.id.to_string()) {
                    return Err(Error::new(format!("node {} came back from more than one engine", node.id)));
                }
                nodes.push(node);
            }
            power_max.merge(&slice.power_max);
            engine_times.push(spent);
        }
        nodes.sort_by(|a, b| compare_ids(&a.id, &b.id));

        if self.idle_gc {
            self.collect_garbage_later();
        }
        Ok(NodePower { nodes, power_max, timing: PowerTiming { plan: plan_time, run: run_time, engines: engine_times } })
    }

    /// Ranks the gems that could go into one socket of a skill group, as PoB's gem list does. `group` is
    /// the group's index (counted from 1) or "new" for a new group; `slot` counts from 1, one past the
    /// group's last gem being a new socket. Engine 0 lists the candidates, which are dealt to the engines
    /// in turn, so that each gets as many of those that need a calculation. Every engine must hold the
    /// same build ([`Pool::load_build`]).
    pub fn gem_power(&self, group: &Value, slot: u32, options: &GemOptions) -> Result<GemPower> {
        let began = Instant::now();
        let request = json!({ "cmd": "gems.candidates", "group": group, "slot": slot, "kind": options.kind, "stat": options.stat, "level": options.level, "measure": options.measure });
        let candidates: GemCandidates = serde_json::from_value(self.request(0, &request)?).map_err(|e| Error::new(format!("an engine's gem candidates have an unexpected shape: {e}")))?;
        let plan_time = began.elapsed();

        let began = Instant::now();
        let mut shares: Vec<Vec<&String>> = vec![Vec::new(); self.len()];
        for (index, id) in candidates.ids.iter().enumerate() {
            shares[index % self.len()].push(id);
        }
        let pending: Vec<(usize, Pending)> = shares
            .iter()
            .enumerate()
            .filter(|(_, ids)| !ids.is_empty())
            .map(|(engine, ids)| {
                let request = json!({ "cmd": "gems.run", "group": candidates.group, "slot": candidates.slot, "kind": candidates.kind, "ids": ids, "stat": candidates.stat, "level": options.level, "measure": candidates.measure });
                (engine, self.send(engine, &request))
            })
            .collect();
        let mut answers = Vec::with_capacity(pending.len());
        for (engine, pending) in pending {
            answers.push((engine, pending.wait_timed().map_err(|e| Error::new(format!("engine {engine}: {e}")))?));
        }
        let run_time = began.elapsed();

        let mut rows = Vec::with_capacity(candidates.ids.len());
        let mut seen = HashSet::new();
        let mut engine_times = Vec::with_capacity(answers.len());
        for (engine, (answer, spent)) in answers {
            let share: GemRunAnswer = serde_json::from_value(answer).map_err(|e| Error::new(format!("an engine's gem ranking has an unexpected shape: {e}")))?;
            // Each engine works its share out from the build it holds: a different base is a different build
            if !same_number(share.base, candidates.base) {
                let show = |base: Option<f64>| base.map_or_else(|| "none".to_string(), |base| base.to_string());
                return Err(Error::new(format!(
                    "the engines no longer hold the same build (base: {} on engine 0, {} on engine {engine}): load the build again",
                    show(candidates.base),
                    show(share.base)
                )));
            }
            for row in share.rows {
                if !seen.insert(row.id.clone()) {
                    return Err(Error::new(format!("gem {} came back from more than one engine", row.id)));
                }
                rows.push(row);
            }
            engine_times.push(spent);
        }
        rows.sort_by(compare_gem_rows);

        if self.idle_gc {
            self.collect_garbage_later();
        }
        Ok(GemPower {
            kind: candidates.kind,
            group: candidates.group,
            slot: candidates.slot,
            current: candidates.current,
            stat: candidates.stat,
            measure: candidates.measure,
            base: candidates.base,
            can_support: candidates.can_support,
            rows,
            timing: PowerTiming { plan: plan_time, run: run_time, engines: engine_times },
        })
    }

    /// What each engine process uses, as the system counts it, next to its Lua heap. Needs engines that are
    /// processes (not threads of this one).
    pub fn memory(&self) -> Result<Vec<EngineMemory>> {
        if matches!(self.backend, Backend::Threads) {
            return Err(Error::new("engines that are threads share one process, so their memory can't be told apart: leave out --in-process"));
        }
        let answers = self.broadcast(&json!({ "cmd": "proc.mem" }))?;
        answers
            .into_iter()
            .enumerate()
            .map(|(engine, answer)| {
                let memory = &answer["memory"];
                let number = |name: &str| memory[name].as_f64().ok_or_else(|| Error::new(format!("engine {engine} didn't say its {name}")));
                Ok(EngineMemory {
                    pid: answer["pid"].as_u64().unwrap_or(0) as u32,
                    heap_mb: answer["heapMB"].as_f64().unwrap_or(0.0),
                    private_mb: number("private_mb")?,
                    resident_mb: number("resident_mb")?,
                    proportional_mb: memory["proportional_mb"].as_f64(),
                })
            })
            .collect()
    }

    /// Collects garbage in every engine and waits. Returns the engines' Lua memory in MB.
    pub fn collect_garbage(&self) -> Result<f64> {
        let answers = self.broadcast(&json!({ "cmd": "gc" }))?;
        Ok(answers.iter().filter_map(|answer| answer["heapMB"].as_f64()).sum())
    }

    /// Asks every engine to collect garbage once it has nothing else to do. Doesn't wait;
    /// a request sent right after simply queues behind the collection.
    pub fn collect_garbage_later(&self) {
        for engine in 0..self.len() {
            drop(self.send(engine, &json!({ "cmd": "gc" })));
        }
    }
}

impl Drop for Pool {
    fn drop(&mut self) {
        self.joining.stop_all();
        for worker in &self.workers {
            let _ = worker.jobs.send(Job::Stop);
        }
        for worker in &mut self.workers {
            if let Some(thread) = worker.thread.take() {
                let _ = thread.join();
            }
        }
    }
}

/// Numbers before text, numbers by value.
fn compare_ids(a: &Value, b: &Value) -> Ordering {
    match (a.as_f64(), b.as_f64()) {
        (Some(x), Some(y)) => x.partial_cmp(&y).unwrap_or(Ordering::Equal),
        (Some(_), None) => Ordering::Less,
        (None, Some(_)) => Ordering::Greater,
        (None, None) => a.to_string().cmp(&b.to_string()),
    }
}

/// Whether two engines' numbers for the same build agree. Some of PoB's numbers differ in the last digits between
/// engines (the "removing this would give you" of item texts does), so they agree within a billionth of their size.
fn same_number(a: Option<f64>, b: Option<f64>) -> bool {
    match (a, b) {
        (Some(a), Some(b)) => (a - b).abs() <= 1e-9 * a.abs().max(b.abs()),
        (a, b) => a.is_none() && b.is_none(),
    }
}

/// What the engines' answers to one edit disagree on, in a few words: which engines differ from engine 0, and the first
/// place in the answer (`summary` and `state`, or the refusal) where the first of them does, with both values. None
/// when they all agree.
fn disagreement(answers: &[Result<Value>]) -> Option<String> {
    let compared = |answer: &Result<Value>| match answer {
        Ok(answer) => json!({ "summary": answer["summary"], "state": answer["state"] }),
        Err(error) => json!({ "error": error.to_string() }),
    };
    let first = compared(answers.first()?);
    let mut engines = Vec::new();
    let mut place = None;
    for (engine, answer) in answers.iter().enumerate().skip(1) {
        let other = compared(answer);
        if let Some((path, a, b)) = first_difference(&first, &other, String::new()) {
            engines.push(engine.to_string());
            place.get_or_insert_with(|| format!("{path}: {} vs {}", shown(a), shown(b)));
        }
    }
    let place = place?;
    let who = match engines.as_slice() {
        [one] => format!("engine {one} differs from engine 0 at"),
        [first, ..] => format!("engines {} differ from engine 0; engine {first} at", engines.join(", ")),
        [] => return None,
    };
    Some(format!("{who} {place}"))
}

/// The first path (`summary.stats.Life`, `state.reach[3]`) at which two answers differ, keys in sorted order, with
/// the value of each there (None where one has nothing).
fn first_difference<'a>(a: &'a Value, b: &'a Value, path: String) -> Option<(String, Option<&'a Value>, Option<&'a Value>)> {
    if a == b {
        return None;
    }
    let inner = |x: Option<&'a Value>, y: Option<&'a Value>, path: String| match (x, y) {
        (Some(x), Some(y)) => first_difference(x, y, path),
        (x, y) => Some((path, x, y)),
    };
    match (a, b) {
        (Value::Object(x), Value::Object(y)) => {
            let keys: std::collections::BTreeSet<&String> = x.keys().chain(y.keys()).collect();
            let key = keys.into_iter().find(|key| x.get(*key) != y.get(*key))?;
            inner(x.get(key), y.get(key), if path.is_empty() { key.clone() } else { format!("{path}.{key}") })
        }
        (Value::Array(x), Value::Array(y)) => {
            let index = (0..x.len().max(y.len())).find(|index| x.get(*index) != y.get(*index))?;
            inner(x.get(index), y.get(index), format!("{path}[{index}]"))
        }
        _ => Some((path, Some(a), Some(b))),
    }
}

/// A value of an answer for a one-line message: JSON, cut short.
fn shown(value: Option<&Value>) -> String {
    const MOST: usize = 60;
    let Some(value) = value else { return "nothing".to_string() };
    let text = value.to_string();
    match text.char_indices().nth(MOST) {
        Some((end, _)) => format!("{}...", &text[..end]),
        None => text,
    }
}

/// The order of `gems.run`: usable gems first, then by value, best first (no value last), then by id.
fn compare_gem_rows(a: &GemRow, b: &GemRow) -> Ordering {
    let value = |row: &GemRow| row.value.filter(|value| !value.is_nan()).unwrap_or(f64::NEG_INFINITY);
    b.usable.cmp(&a.usable).then_with(|| value(b).partial_cmp(&value(a)).unwrap_or(Ordering::Equal)).then_with(|| a.id.cmp(&b.id))
}

/// Makes this process ready to run PoB: enters its `src/` folder (PoB loads its files by
/// relative path). LuaJIT and the `lua-utf8` module are part of the program.
pub(crate) fn open_pob(pob_root: &Path) -> Result<()> {
    let src = pob_root.join("src");
    if !src.join("Ext").join("Engine").join("Boot.lua").is_file() {
        return Err(Error::new(format!("{} has no src/Ext/Engine/Boot.lua", pob_root.display())));
    }
    std::env::set_current_dir(&src).map_err(|e| Error::new(format!("can't enter {}: {e}", src.display())))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn engines_agree_on_a_number_up_to_its_last_digits() {
        let dps = 123_456.789_012_345;
        assert!(same_number(Some(dps), Some(dps)) && same_number(None, None) && same_number(Some(0.0), Some(0.0)));
        assert!(same_number(Some(dps), Some(dps * (1.0 + 4.0 * f64::EPSILON))));
        assert!(same_number(Some(-dps), Some(-dps - 1e-6)));
        // Another build
        for (a, b) in [(Some(dps), Some(dps + 0.01)), (Some(dps), None), (None, Some(0.0)), (Some(0.0), Some(1e-300)), (Some(1.0), Some(-1.0))] {
            assert!(!same_number(a, b) && !same_number(b, a), "{a:?} {b:?}");
        }
    }

    #[test]
    fn a_disagreement_says_which_engines_where_and_both_values() {
        let answer = |life: f64, reach: Value| -> Result<Value> { Ok(json!({ "ok": true, "summary": { "stats": { "Life": life } }, "state": { "reach": reach }, "ms": life })) };
        let refused = |message: &str| -> Result<Value> { Err(Error::new(message)) };
        let reach = || json!([[1, 2], [3, 1]]);

        // Only the summary and the state count, and the same refusal is agreement
        assert_eq!(disagreement(&[answer(100.0, reach()), answer(100.0, reach()), answer(100.0, reach())]), None);
        assert_eq!(disagreement(&[answer(100.0, reach()), Ok(json!({ "summary": { "stats": { "Life": 100.0 } }, "state": { "reach": reach() }, "ms": 7 }))]), None);
        assert_eq!(disagreement(&[refused("there is nothing to undo"), refused("there is nothing to undo")]), None);
        assert_eq!(disagreement(&[]), None);

        // A last digit
        let text = disagreement(&[answer(100.0, reach()), answer(100.0, reach()), answer(100.000_000_000_000_01, reach())]).expect("a difference");
        assert_eq!(text, "engine 2 differs from engine 0 at summary.stats.Life: 100.0 vs 100.00000000000001");
        // Two engines, the first of them in an array that is shorter
        let text = disagreement(&[answer(1.0, reach()), answer(1.0, json!([[1, 2]])), answer(1.0, json!([[1, 3], [3, 1]]))]).expect("a difference");
        assert_eq!(text, "engines 1, 2 differ from engine 0; engine 1 at state.reach[1]: [3,1] vs nothing");
        // One engine refused
        let text = disagreement(&[answer(1.0, reach()), refused("node 7 is already allocated")]).expect("a difference");
        assert_eq!(text, "engine 1 differs from engine 0 at error: nothing vs \"node 7 is already allocated\"");
        // A long value is cut short
        let long = json!("x".repeat(500));
        let text = disagreement(&[answer(1.0, long.clone()), answer(1.0, json!(["x"]))]).expect("a difference");
        assert!(text.starts_with("engine 1 differs from engine 0 at state.reach: \"xxx") && text.ends_with("... vs [\"x\"]") && text.len() < 160, "{text}");
    }
}
