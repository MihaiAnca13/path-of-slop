//! Uptime: the build worked out in several states of its Configuration tab at once, the states dealt to the
//! engines, and the per-second numbers averaged by how much of the time each state holds. The requests are
//! `uptime.plan`, `uptime.run` and `uptime.combine` (`src/Ext/Engine/Uptime.lua`).

use crate::pool::{Pending, Pool, PowerTiming};
use crate::{Error, Result};
use serde::Deserialize;
use serde_json::{json, Value};
use std::time::Instant;

/// One state of the build's uptimes, as engine 0 plans it. Its share of the time stays with engine 0, which
/// averages.
#[derive(Debug, Clone, Deserialize)]
struct PlannedState {
    /// The options the uptimes are for, by name, and their values in this state.
    values: Value,
    /// It is the state the Configuration tab is in: engine 0's own numbers are this state's.
    #[serde(default)]
    declared: bool,
}

/// Every state the uptimes of the build make: empty when it has none.
#[derive(Debug, Clone)]
pub struct UptimePlan {
    states: Vec<PlannedState>,
}

impl UptimePlan {
    /// The build has no uptimes: its numbers are PoB's own as they are.
    pub fn is_empty(&self) -> bool {
        self.states.is_empty()
    }

    /// How many states there are.
    pub fn states(&self) -> usize {
        self.states.len()
    }

    /// How many of them need a calculation of their own: all but the one the build is in.
    pub fn to_run(&self) -> usize {
        self.states.iter().filter(|state| !state.declared).count()
    }
}

/// The build's numbers averaged over the states of its uptimes.
#[derive(Debug, Clone)]
pub struct Weighted {
    /// `uptime.combine`'s answer: `states`, `uptimes`, `stats`, `sidebar`, `changed` and `calcs`.
    pub numbers: Value,
    /// `plan` is engine 0 listing the states, `run` the states being worked out (the averaging included).
    pub timing: PowerTiming,
}

impl Pool {
    /// The states the uptimes of the build make, as engine 0 lists them.
    pub fn uptime_plan(&self) -> Result<UptimePlan> {
        let answer = self.request(0, &json!({ "cmd": "uptime.plan" }))?;
        let states: Vec<PlannedState> = serde_json::from_value(answer["states"].clone()).map_err(|e| Error::new(format!("an engine's uptime plan has an unexpected shape: {e}")))?;
        Ok(UptimePlan { states })
    }

    /// Works out every state of `plan` that the build isn't in, dealt in turn to the engines that run (never to
    /// more engines than there are states), and has engine 0 average them. Each engine puts the build back as it
    /// was after its states, so they all go on holding the same build. Every engine must hold the same build.
    pub fn uptime_weigh(&self, plan: &UptimePlan) -> Result<Weighted> {
        if plan.is_empty() {
            return Err(Error::new("the build has no uptimes"));
        }
        let began = Instant::now();
        let to_run: Vec<usize> = (0..plan.states.len()).filter(|index| !plan.states[*index].declared).collect();
        let engines = self.len().min(to_run.len()).max(1);
        let mut shares: Vec<Vec<usize>> = vec![Vec::new(); engines];
        for (turn, index) in to_run.iter().enumerate() {
            shares[turn % engines].push(*index);
        }
        let pending: Vec<(usize, Vec<usize>, Pending)> = shares
            .into_iter()
            .enumerate()
            .filter(|(_, share)| !share.is_empty())
            .map(|(engine, share)| {
                let states: Vec<&Value> = share.iter().map(|index| &plan.states[*index].values).collect();
                let pending = self.send(engine, &json!({ "cmd": "uptime.run", "states": states }));
                (engine, share, pending)
            })
            .collect();
        // The state the build is in is engine 0's own: false tells it to read its numbers itself
        let mut outputs = vec![Value::Bool(false); plan.states.len()];
        let mut engine_times = Vec::with_capacity(pending.len());
        for (engine, share, pending) in pending {
            let (answer, spent) = pending.wait_timed().map_err(|e| Error::new(format!("engine {engine}: {e}")))?;
            let numbers = answer["outputs"].as_array().filter(|list| list.len() == share.len()).ok_or_else(|| Error::new(format!("engine {engine} didn't answer one output per state")))?;
            for (index, output) in share.iter().zip(numbers) {
                outputs[*index] = output.clone();
            }
            engine_times.push(spent);
        }
        let mut numbers = self.request(0, &json!({ "cmd": "uptime.combine", "outputs": outputs }))?;
        if let Some(fields) = numbers.as_object_mut() {
            fields.remove("ok");
        }
        let run = began.elapsed();
        // As after node power: the states leave garbage in every engine that worked one out
        self.collect_garbage_later();
        Ok(Weighted { numbers, timing: PowerTiming { plan: Default::default(), run, engines: engine_times } })
    }

    /// Like [`Pool::uptime_weigh`], but hands each state to whichever engine is free first, as
    /// [`Pool::share_as_engines_join`] does for node power and gem power: engine 0 starts at once and engines that
    /// are starting take states as they join. Engine 0 averages the answers once every state came back. Every
    /// engine must hold the same build.
    pub fn uptime_weigh_as_engines_join(&mut self, plan: &UptimePlan) -> Result<Weighted> {
        if plan.is_empty() {
            return Err(Error::new("the build has no uptimes"));
        }
        let began = Instant::now();
        let to_run: Vec<usize> = (0..plan.states.len()).filter(|index| !plan.states[*index].declared).collect();
        let requests: Vec<String> = to_run
            .iter()
            .map(|&index| json!({ "cmd": "uptime.run", "states": [&plan.states[index].values] }).to_string())
            .collect();
        let mut outputs = vec![Value::Bool(false); plan.states.len()];
        if !requests.is_empty() {
            self.share_as_engines_join(&requests, &mut |slice, answer| {
                let output = answer["outputs"]
                    .as_array()
                    .and_then(|list| if list.len() == 1 { Some(&list[0]) } else { None })
                    .ok_or_else(|| Error::new("an engine didn't answer one output per state"))?;
                outputs[to_run[slice]] = output.clone();
                Ok(())
            })?;
        }
        let mut numbers = self.request(0, &json!({ "cmd": "uptime.combine", "outputs": outputs }))?;
        if let Some(fields) = numbers.as_object_mut() {
            fields.remove("ok");
        }
        let run = began.elapsed();
        // As after node power: the states leave garbage in every engine that worked one out
        self.collect_garbage_later();
        Ok(Weighted { numbers, timing: PowerTiming { plan: Default::default(), run, engines: Vec::new() } })
    }
}
