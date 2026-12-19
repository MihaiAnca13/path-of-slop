//! Engines that start while the pool goes on working.
//!
//! Only engine 0 runs until node power or gem power needs the others, and starting them takes seconds: PoB loads in
//! each. So they start in the background. Each loads the build as it was loaded and repeats the edits made since,
//! and joins the pool once it holds exactly what engine 0 holds. Meanwhile node power and gem power cut their work
//! into more slices than there are engines, and each engine takes the next slice as soon as it is free: engine 0
//! starts at once, and an engine that joins on the way takes a share of what is left. How the work is cut doesn't
//! change a number, so the result is the one all engines, or one engine, give.

use super::{answer_value, compare_gem_rows, compare_ids, same_number, GemCandidates, GemOptions, GemPower, GemRunAnswer, Job, NodePower, Pending, Pool, PowerMax, PowerNode, PowerOptions, PowerTiming, SliceAnswer, Worker};
use crate::{Error, Result};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::sync::{mpsc, Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

/// While engines start, the work is cut into this many slices per engine the pool has when all of them run, so that
/// the ones that join late still find work, and node power's list fills in in small steps. A slice costs next to
/// nothing beyond its nodes: an empty one takes about 1 ms.
const SLICES_PER_ENGINE: usize = 4;

/// Node power so far, while the engines work it out.
#[derive(Debug, Clone, Copy)]
pub struct PowerProgress<'a> {
    /// The nodes of the slice that just came back.
    pub nodes: &'a [PowerNode],
    /// The largest values over every node so far.
    pub power_max: PowerMax,
    /// Slices that came back, of how many.
    pub done: usize,
    pub slices: usize,
    /// Engines working: engine 0 and those that have joined.
    pub engines: usize,
}

/// The engines that are starting.
pub(super) struct Joining {
    starting: Vec<Starting>,
    signal: Arc<Signal>,
    /// What engine 0 holds, its `tree.state` and `summary`, which an engine must match to join. None after an edit.
    reference: Option<(Value, Value)>,
}

struct Starting {
    worker: Worker,
    /// The number it was started as: its thread's name and the core it is kept on.
    index: usize,
    /// Set when PoB failed to load in it.
    failed: Arc<Mutex<Option<Error>>>,
    /// How many of the edits made since the build was loaded it was sent.
    edits: usize,
    /// The answers to `load`, to each edit and then to `summary`.
    replies: Vec<Pending>,
    /// Its answer to `tree.state`, the last request it was sent, once it has given it.
    ready: Arc<Mutex<Option<Result<String>>>>,
}

impl Starting {
    fn is_ready(&self) -> bool {
        lock(&self.failed).is_some() || lock(&self.ready).is_some()
    }
}

/// What a run of slices hears: a slice came back, or an engine may be ready to join.
enum Event {
    Answer { engine: usize, slice: usize, answer: Result<String>, spent: Duration },
    Ready,
}

/// Tells whoever listens that a starting engine may be ready to join: the run of slices going on, and the owner of
/// the pool ([`crate::PoolConfig::on_engine_ready`]).
struct Signal {
    run: Mutex<Option<mpsc::Sender<Event>>>,
    notify: Option<Arc<dyn Fn() + Send + Sync>>,
}

impl Signal {
    fn ready(&self) {
        if let Some(run) = lock(&self.run).as_ref() {
            let _ = run.send(Event::Ready);
        }
        if let Some(notify) = &self.notify {
            notify();
        }
    }
}

/// Fills a starting engine's `ready` with its last answer and gives the signal. Also when the engine stops before it
/// answers, because the request is then dropped unanswered, and this with it.
struct ReadyNote {
    ready: Arc<Mutex<Option<Result<String>>>>,
    signal: Arc<Signal>,
}

impl Drop for ReadyNote {
    fn drop(&mut self) {
        lock(&self.ready).get_or_insert_with(|| Err(Error::new("the engine stopped before it held the build")));
        self.signal.ready();
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

impl Joining {
    pub(super) fn new(notify: Option<Arc<dyn Fn() + Send + Sync>>) -> Joining {
        Joining { starting: Vec::new(), signal: Arc::new(Signal { run: Mutex::new(None), notify }), reference: None }
    }

    /// The build changed: engine 0 holds something else now.
    pub(super) fn build_changed(&mut self) {
        self.reference = None;
    }

    /// Stops the engines that are starting, without waiting: each ends once it has done what it was sent.
    pub(super) fn stop_all(&mut self) {
        for starting in self.starting.drain(..) {
            let _ = starting.worker.jobs.send(Job::Stop);
        }
    }
}

impl Pool {
    /// How many engines are starting: begun by [`Pool::begin_extra_engines`] and not joined yet.
    pub fn starting_engines(&self) -> usize {
        self.joining.starting.len()
    }

    /// Starts the engines that aren't running or starting, and doesn't wait for them. Each loads the build as it was
    /// loaded and repeats every edit made since, in order, so that it holds the same build with the same history of
    /// edits (undo and redo work on it) and agrees with the others on everything, such as which of two equally short
    /// paths leads to a node. An engine joins when it is ready and holds what engine 0 holds: in
    /// [`Pool::adopt_started_engines`], and during node power and gem power. Needs a loaded build.
    pub fn begin_extra_engines(&mut self) -> Result<()> {
        let from = self.workers.len() + self.joining.starting.len();
        if from >= self.capacity {
            return Ok(());
        }
        if self.origin.is_none() {
            return Err(Error::new("no build is loaded"));
        }
        for index in from..self.capacity {
            let failed = Arc::new(Mutex::new(None));
            let booted = {
                let (failed, signal) = (failed.clone(), self.joining.signal.clone());
                move |result: Result<()>| {
                    if let Err(error) = result {
                        *lock(&failed) = Some(error);
                        signal.ready();
                    }
                }
            };
            let worker = self.spawn_worker(index, booted)?;
            let mut starting = Starting { worker, index, failed, edits: 0, replies: Vec::new(), ready: Arc::new(Mutex::new(None)) };
            self.bring_up(&mut starting);
            self.joining.starting.push(starting);
        }
        Ok(())
    }

    /// Sends a starting engine the build as it was loaded, the edits and saved settings made since, and the
    /// requests that say what it holds then. It answers once PoB has loaded in it.
    fn bring_up(&self, starting: &mut Starting) {
        let Some(origin) = &self.origin else { return };
        let send = |request: String| {
            let (reply, pending) = Pending::channel();
            starting.worker.send(starting.index, request, reply);
            pending
        };
        let mut replies = vec![send(json!({ "cmd": "load", "xml": origin.xml, "name": origin.name }).to_string())];
        replies.extend(origin.edits.iter().map(|edit| send(edit.clone())));
        replies.push(send(json!({ "cmd": "summary" }).to_string()));
        starting.replies = replies;
        starting.edits = origin.edits.len();
        starting.ready = Arc::new(Mutex::new(None));
        let note = ReadyNote { ready: starting.ready.clone(), signal: self.joining.signal.clone() };
        let state = json!({ "cmd": "tree.state" }).to_string();
        starting.worker.send(starting.index, state, Box::new(move |answer, _| *lock(&note.ready) = Some(answer)));
    }

    /// A build was loaded: the engines that are starting load it too, once they are done with the one before.
    pub(super) fn retarget_started_engines(&mut self) {
        self.joining.build_changed();
        let mut starting = std::mem::take(&mut self.joining.starting);
        for engine in &mut starting {
            self.bring_up(engine);
        }
        self.joining.starting = starting;
    }

    /// Adds the engines that have started and hold what engine 0 holds; doesn't wait for the others. One that holds
    /// something else, or failed to start, is stopped, and the returned list says why.
    pub fn adopt_started_engines(&mut self) -> Vec<Error> {
        let mut problems = Vec::new();
        let mut index = 0;
        while index < self.joining.starting.len() {
            if !self.joining.starting[index].is_ready() {
                index += 1;
                continue;
            }
            let starting = self.joining.starting.remove(index);
            let number = starting.index;
            match self.check_started(starting) {
                Ok(worker) => self.workers.push(worker),
                Err(error) => problems.push(Error::new(format!("engine {number} couldn't join: {error}"))),
            }
        }
        problems
    }

    /// Brings a started engine up to the edits made since it was sent the build, and checks that it holds what
    /// engine 0 holds. Stops it when it doesn't.
    fn check_started(&mut self, starting: Starting) -> Result<Worker> {
        let Starting { worker, index, failed, edits, replies, ready } = starting;
        let checked = (|| {
            if let Some(error) = lock(&failed).take() {
                return Err(error);
            }
            let answer = lock(&ready).take().unwrap_or_else(|| Err(Error::new("the engine isn't ready")));
            let mut state = answer_value(answer)?["state"].take();
            let mut summary = Value::Null;
            for reply in replies {
                summary = reply.wait().map_err(|e| Error::new(format!("it couldn't repeat the edits of the build: {e}")))?["summary"].take();
            }
            let since = self.origin.as_ref().map(|origin| origin.edits[edits.min(origin.edits.len())..].to_vec()).unwrap_or_default();
            if !since.is_empty() {
                let ask = |request: String| {
                    let (reply, pending) = Pending::channel();
                    worker.send(index, request, reply);
                    pending
                };
                let pending: Vec<Pending> = since.into_iter().map(ask).collect();
                for reply in pending {
                    reply.wait().map_err(|e| Error::new(format!("it couldn't repeat the edits of the build: {e}")))?;
                }
                state = ask(json!({ "cmd": "tree.state" }).to_string()).wait()?["state"].take();
                summary = ask(json!({ "cmd": "summary" }).to_string()).wait()?["summary"].take();
            }
            let (reference_state, reference_summary) = self.reference()?;
            if state != reference_state || summary != reference_summary {
                return Err(Error::new("it holds the build differently from engine 0"));
            }
            Ok(())
        })();
        match checked {
            Ok(()) => Ok(worker),
            Err(error) => {
                let _ = worker.jobs.send(Job::Stop);
                Err(error)
            }
        }
    }

    /// What engine 0 holds: its `tree.state` and `summary`, asked for once per state of the build.
    fn reference(&mut self) -> Result<(Value, Value)> {
        if self.joining.reference.is_none() {
            let state = self.request(0, &json!({ "cmd": "tree.state" }))?["state"].take();
            let summary = self.request(0, &json!({ "cmd": "summary" }))?["summary"].take();
            self.joining.reference = Some((state, summary));
        }
        self.joining.reference.clone().ok_or_else(|| Error::new("engine 0 didn't say what it holds"))
    }

    /// Waits until every engine that is starting has joined or failed. Returns the first failure.
    pub(super) fn wait_for_started_engines(&mut self) -> Result<()> {
        let (events, inbox) = mpsc::channel();
        *lock(&self.joining.signal.run) = Some(events);
        let mut first = None;
        loop {
            if let Some(problem) = self.adopt_started_engines().into_iter().next() {
                first.get_or_insert(problem);
            }
            if self.joining.starting.is_empty() || inbox.recv().is_err() {
                break;
            }
        }
        *lock(&self.joining.signal.run) = None;
        first.map_or(Ok(()), Err)
    }

    /// Engines that couldn't join are no reason to stop: the work goes on without them.
    fn adopt_quietly(&mut self) {
        for problem in self.adopt_started_engines() {
            eprintln!("pob-engine: {problem}");
        }
    }

    /// How many pieces to cut other work into, so that it is shared as [`Pool::share_as_engines_join`] shares it: one
    /// per engine when none is starting, otherwise enough for the engines that join late to find some left.
    pub fn work_slices(&self) -> usize {
        if self.joining.starting.is_empty() {
            self.len().max(1)
        } else {
            self.capacity * SLICES_PER_ENGINE
        }
    }

    /// Hands each of `requests` to whichever engine is free first, as node power and gem power do: engine 0 starts at
    /// once, and engines that are starting take a share as they join. `take` gets each answer with the request's
    /// place in `requests`. For other work cut into pieces (see [`Pool::work_slices`]), such as sorting the uniques by
    /// a stat.
    pub fn share_as_engines_join(&mut self, requests: &[String], take: &mut dyn FnMut(usize, Value) -> Result<()>) -> Result<()> {
        self.share_out(requests, &mut |slice, answer, _, _| take(slice, answer))
    }

    /// Hands the requests in `slices` to the engines, the next to whichever is free first, engine 0 first and the
    /// engines that join on the way included. `take` gets each answer with the slice's number, the time spent on it
    /// and the number of engines now working.
    fn share_out(&mut self, slices: &[String], take: &mut dyn FnMut(usize, Value, Duration, usize) -> Result<()>) -> Result<()> {
        let (events, inbox) = mpsc::channel::<Event>();
        *lock(&self.joining.signal.run) = Some(events.clone());
        let outcome = self.share_out_with(slices, take, &events, &inbox);
        *lock(&self.joining.signal.run) = None;
        outcome
    }

    fn share_out_with(&mut self, slices: &[String], take: &mut dyn FnMut(usize, Value, Duration, usize) -> Result<()>, events: &mpsc::Sender<Event>, inbox: &mpsc::Receiver<Event>) -> Result<()> {
        // Engines that join compare themselves with engine 0, which is busy from here on
        if !self.joining.starting.is_empty() {
            self.reference()?;
        }
        self.adopt_quietly();
        let mut free: Vec<usize> = (0..self.len()).rev().collect();
        let (mut next, mut busy) = (0, 0);
        loop {
            while next < slices.len() {
                let Some(engine) = free.pop() else { break };
                let (events, slice) = (events.clone(), next);
                let reply = Box::new(move |answer, spent| drop(events.send(Event::Answer { engine, slice, answer, spent })));
                self.workers[engine].send(engine, slices[slice].clone(), reply);
                next += 1;
                busy += 1;
            }
            if busy == 0 {
                return Ok(());
            }
            match inbox.recv() {
                Ok(Event::Answer { engine, slice, answer, spent }) => {
                    busy -= 1;
                    let answer = answer_value(answer).map_err(|e| Error::new(format!("engine {engine}: {e}")))?;
                    take(slice, answer, spent, self.len())?;
                    free.push(engine);
                }
                Ok(Event::Ready) => {
                    let before = self.len();
                    self.adopt_quietly();
                    free.extend(before..self.len());
                }
                Err(_) => return Err(Error::new("the engines stopped answering")),
            }
        }
    }

    /// Like [`Pool::node_power`], without waiting for the engines that are starting: engine 0 starts at once and
    /// the others take slices as they join. `progress` hears of each slice as it comes back. When no engine is
    /// starting this is [`Pool::node_power`], and `progress` hears nothing.
    pub fn node_power_as_engines_join(&mut self, options: &PowerOptions, progress: &mut dyn FnMut(PowerProgress)) -> Result<NodePower> {
        self.adopt_quietly();
        if self.joining.starting.is_empty() {
            return self.node_power(options);
        }
        let began = Instant::now();
        let count = self.capacity * SLICES_PER_ENGINE;
        let plan = self.request(0, &json!({ "cmd": "power.plan", "slices": count, "stat": options.stat }))?;
        let planned = plan["slices"].as_array().filter(|slices| slices.len() == count).ok_or_else(|| Error::new("the plan doesn't have the slices asked for"))?;
        let slices: Vec<String> = planned
            .iter()
            .filter(|ids| ids.as_array().is_some_and(|ids| !ids.is_empty()))
            .enumerate()
            .map(|(slice, ids)| json!({ "cmd": "power.run", "ids": ids, "stat": options.stat, "maxDepth": options.max_depth, "cluster": slice == 0 }).to_string())
            .collect();
        let plan_time = began.elapsed();

        let began = Instant::now();
        let total = slices.len();
        let (mut nodes, mut seen, mut power_max, mut engine_times) = (Vec::new(), HashSet::new(), PowerMax::default(), Vec::with_capacity(total));
        self.share_out(&slices, &mut |_, answer, spent, engines| {
            let slice: SliceAnswer = serde_json::from_value(answer).map_err(|e| Error::new(format!("an engine's node power answer has an unexpected shape: {e}")))?;
            if let Some(node) = slice.nodes.iter().find(|node| !seen.insert(node.id.to_string())) {
                return Err(Error::new(format!("node {} came back from more than one engine", node.id)));
            }
            power_max.merge(&slice.power_max);
            engine_times.push(spent);
            progress(PowerProgress { nodes: &slice.nodes, power_max, done: engine_times.len(), slices: total, engines });
            nodes.extend(slice.nodes);
            Ok(())
        })?;
        let run_time = began.elapsed();
        nodes.sort_by(|a, b| compare_ids(&a.id, &b.id));

        if self.idle_gc {
            self.collect_garbage_later();
        }
        Ok(NodePower { nodes, power_max, timing: PowerTiming { plan: plan_time, run: run_time, engines: engine_times } })
    }

    /// Like [`Pool::gem_power`], without waiting for the engines that are starting, as
    /// [`Pool::node_power_as_engines_join`] does.
    pub fn gem_power_as_engines_join(&mut self, group: &Value, slot: u32, options: &GemOptions) -> Result<GemPower> {
        self.adopt_quietly();
        if self.joining.starting.is_empty() {
            return self.gem_power(group, slot, options);
        }
        let began = Instant::now();
        let request = json!({ "cmd": "gems.candidates", "group": group, "slot": slot, "kind": options.kind, "stat": options.stat, "level": options.level, "measure": options.measure });
        let candidates: GemCandidates = serde_json::from_value(self.request(0, &request)?).map_err(|e| Error::new(format!("an engine's gem candidates have an unexpected shape: {e}")))?;
        let plan_time = began.elapsed();

        let began = Instant::now();
        let mut shares: Vec<Vec<&String>> = vec![Vec::new(); self.capacity * SLICES_PER_ENGINE];
        let count = shares.len();
        for (index, id) in candidates.ids.iter().enumerate() {
            shares[index % count].push(id);
        }
        let slices: Vec<String> = shares
            .iter()
            .filter(|ids| !ids.is_empty())
            .map(|ids| json!({ "cmd": "gems.run", "group": candidates.group, "slot": candidates.slot, "kind": candidates.kind, "ids": ids, "stat": candidates.stat, "level": options.level, "measure": candidates.measure }).to_string())
            .collect();
        let (mut rows, mut seen, mut engine_times) = (Vec::with_capacity(candidates.ids.len()), HashSet::new(), Vec::with_capacity(slices.len()));
        let base = candidates.base;
        self.share_out(&slices, &mut |_, answer, spent, _| {
            let share: GemRunAnswer = serde_json::from_value(answer).map_err(|e| Error::new(format!("an engine's gem ranking has an unexpected shape: {e}")))?;
            // Each engine works its share out from the build it holds: a different base is a different build
            if !same_number(share.base, base) {
                let show = |base: Option<f64>| base.map_or_else(|| "none".to_string(), |base| base.to_string());
                return Err(Error::new(format!("the engines no longer hold the same build (base: {} on engine 0, {} on another): load the build again", show(base), show(share.base))));
            }
            for row in share.rows {
                if !seen.insert(row.id.clone()) {
                    return Err(Error::new(format!("gem {} came back from more than one engine", row.id)));
                }
                rows.push(row);
            }
            engine_times.push(spent);
            Ok(())
        })?;
        let run_time = began.elapsed();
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
}
