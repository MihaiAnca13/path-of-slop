//! Needs the PoB checkout this crate lives in, (LuaJIT is built into the crate).

use pob_engine::{find_pob_root, NodePower, Pool, PoolConfig, PowerOptions};
use serde_json::json;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

fn start(engines: usize, in_process: bool) -> (Pool, PathBuf) {
    let root = find_pob_root(None).expect("the PoB checkout");
    let fixture = root.join("spec").join("System").join("fixtures").join("Engine").join("witch61.xml");
    let mut config = PoolConfig::new(&root);
    config.engines = engines;
    config.pin = false;
    config.in_process = in_process;
    // A test program can't act as an engine process; the pob-engine program can
    config.worker_exe = Some(PathBuf::from(env!("CARGO_BIN_EXE_pob-engine")));
    (Pool::start(config).expect("the pool starts"), fixture)
}

fn power(pool: &Pool, stat: Option<&str>, max_depth: Option<u32>) -> NodePower {
    pool.node_power(&PowerOptions { stat: stat.map(str::to_string), max_depth }).expect("node power")
}

/// One test, because each start costs seconds. The reference is one engine as a thread of
/// this process; the pool under test is three engine processes.
#[test]
fn several_engines_give_the_numbers_of_one() {
    let (mut one, fixture) = start(1, true);
    let summary = one.load_build_file(&fixture).expect("the build loads");
    assert_eq!(summary["className"], "Witch");
    assert_eq!(summary["level"], 61);
    assert!(summary["stats"]["CombinedDPS"].as_f64().unwrap() > 0.0);

    let (mut three, _) = start(3, false);
    assert_eq!(three.len(), 3);
    assert_eq!(three.load_build_file(&fixture).expect("the build loads"), summary);
    // Of two equally short paths to a node, every engine takes the same (src/Ext/Engine/Tree.lua)
    let state = one.request(0, &json!({ "cmd": "tree.state" })).expect("the state")["state"].clone();
    assert!(three.broadcast(&json!({ "cmd": "tree.state" })).expect("every engine's state").iter().all(|answer| answer["state"] == state));

    // A single stat near the tree: includes path power
    let expected = power(&one, Some("Life"), Some(3));
    let split = power(&three, Some("Life"), Some(3));
    assert!(expected.nodes.len() > 1000);
    assert_eq!(expected.nodes, split.nodes);
    assert_eq!(expected.power_max, split.power_max);
    assert!(split.nodes.iter().any(|node| node.path_power.is_some_and(|gain| gain > 0.0)));
    assert_eq!(split.timing.engines.len(), 3);

    // The combined offence/defence view over the whole tree
    let expected = power(&one, None, None);
    let split = power(&three, None, None);
    assert_eq!(expected.nodes, split.nodes);
    assert_eq!(expected.power_max, split.power_max);
    assert!(split.power_max.offence > 0.0);

    // The engines stay usable: idle collection, then the same answer again
    assert!(three.collect_garbage().expect("garbage collection") > 100.0);
    // Memory as the system counts it, one entry per engine process, next to the Lua heap
    let memory = three.memory().expect("each engine's memory");
    assert_eq!(memory.len(), 3);
    // Commit/footprint can include compressed or swapped pages outside the resident set. The OS counters
    // and Lua's heap measure different things, so their relative sizes are not an invariant.
    for engine in &memory {
        assert!(engine.heap_mb.is_finite() && engine.heap_mb > 50.0, "{engine:?}");
        assert!(engine.private_mb.is_finite() && engine.private_mb > 0.0, "{engine:?}");
        assert!(engine.resident_mb.is_finite() && engine.resident_mb > 0.0, "{engine:?}");
    }
    assert!(memory[0].pid != memory[1].pid && memory[1].pid != memory[2].pid);
    assert!(one.memory().is_err(), "engines that are threads can't be told apart");
    assert_eq!(power(&three, Some("Life"), Some(3)).nodes, power(&one, Some("Life"), Some(3)).nodes);

    // An edit reaches every engine: the pool then gives the numbers of one engine with the same edit
    let tree = one.request(0, &json!({ "cmd": "tree" })).expect("the tree");
    let target = tree["state"]["reach"].as_array().expect("reachable nodes").iter().find(|entry| entry[1] == 2).expect("a node two points away")[0].clone();
    let alloc = json!({ "cmd": "tree.alloc", "id": target });
    let edited = one.edit(&alloc).expect("one engine allocates");
    let split = three.edit(&alloc).expect("three engines allocate");
    assert_eq!(edited["summary"], split["summary"]);
    assert_eq!(edited["state"], split["state"]);
    assert_eq!(split["summary"]["allocatedNodes"].as_u64(), summary["allocatedNodes"].as_u64().map(|count| count + 2));
    assert_eq!(power(&one, Some("Life"), Some(2)).nodes, power(&three, Some("Life"), Some(2)).nodes);

    // An edit PoB refuses is an error and changes nothing, and undo brings the build back
    assert!(three.edit(&alloc).unwrap_err().to_string().contains("already allocated"));
    assert_eq!(three.request(2, &json!({ "cmd": "tree.state" })).expect("the state")["state"], split["state"]);
    assert_eq!(three.edit(&json!({ "cmd": "tree.undo" })).expect("undo")["summary"], summary);
    assert_eq!(one.edit(&json!({ "cmd": "tree.undo" })).expect("undo")["summary"], summary);

    // A refused request is an error, and the engine carries on
    let refused = three.request(1, &serde_json::json!({ "cmd": "power.plan", "slices": 2, "stat": "NoSuchStat" }));
    assert!(refused.unwrap_err().to_string().contains("unknown power stat"));
    assert!(three.request(1, &serde_json::json!({ "cmd": "summary" })).is_ok());
    assert!(three.request(7, &serde_json::json!({ "cmd": "summary" })).is_err());
}

#[test]
fn a_pool_that_cannot_start_says_why() {
    let root = find_pob_root(None).expect("the PoB checkout");
    let mut config = PoolConfig::new(root.join("spec"));
    config.engines = 1;
    let error = Pool::start(config).err().expect("no PoB there").to_string();
    assert!(error.contains("Boot.lua"), "{error}");

    let mut config = PoolConfig::new(&root);
    config.engines = 1;
    config.worker_exe = Some(root.join("no-such-program.exe"));
    let error = Pool::start(config).err().expect("no such program").to_string();
    assert!(error.contains("can't start"), "{error}");
}

/// The main skill group of the build an engine holds, and the new socket after its gems.
fn main_socket(pool: &Pool) -> (serde_json::Value, u32) {
    let sheet = pool.request(0, &json!({ "cmd": "sheet" })).expect("the sheet");
    let groups = sheet["sheet"]["skills"].as_array().expect("skill groups");
    let main = groups.iter().find(|group| group["main"] == true).expect("a main skill group");
    (main["index"].clone(), main["gems"].as_array().expect("its gems").len() as u32 + 1)
}

/// One test, as above: the reference is one engine as a thread, the pool under test three engine processes.
#[test]
fn gem_rankings_and_edits_keep_the_engines_in_step() {
    let (mut one, fixture) = start(1, true);
    let summary = one.load_build_file(&fixture).expect("the build loads");
    let (mut three, _) = start(3, false);
    assert_eq!(three.load_build_file(&fixture).expect("the build loads"), summary);

    // Supports for a new socket of the main skill: the pool ranks them as one engine does
    let (group, slot) = main_socket(&one);
    let supports = pob_engine::GemOptions::default();
    let expected = one.gem_power(&group, slot, &supports).expect("one engine ranks");
    let split = three.gem_power(&group, slot, &supports).expect("three engines rank");
    assert_eq!(expected.kind, "support");
    assert_eq!(expected.base, split.base);
    assert_eq!(expected.can_support, split.can_support);
    assert_eq!(expected.rows, split.rows);
    assert_eq!(split.timing.engines.len(), 3);
    let (best, stat) = (split.rows[0].clone(), split.stat.clone());
    assert!(best.usable && best.value > split.base, "{best:?}");
    assert!(split.rows.iter().any(|row| !row.usable && row.reason.is_some()));
    // ... and in the order one engine gives them all at once
    let candidates = one.request(0, &json!({ "cmd": "gems.candidates", "group": group, "slot": slot })).expect("candidates");
    let whole = one.request(0, &json!({ "cmd": "gems.run", "group": group, "slot": slot, "kind": "support", "ids": candidates["ids"] })).expect("one run");
    let whole: Vec<pob_engine::GemRow> = serde_json::from_value(whole["rows"].clone()).expect("rows");
    assert_eq!(whole, split.rows);

    // Active gems for the group's first socket, by another stat and at their highest level
    let actives = pob_engine::GemOptions { stat: Some("AverageDamage".to_string()), level: Some(json!("max")), ..Default::default() };
    let expected = one.gem_power(&group, 1, &actives).expect("one engine ranks");
    let split = three.gem_power(&group, 1, &actives).expect("three engines rank");
    assert_eq!(expected.kind, "active");
    assert_eq!(expected.current, split.current);
    assert!(expected.current.is_some());
    assert_eq!(expected.rows, split.rows);
    // A ranking leaves the build as it was
    assert_eq!(three.request(2, &json!({ "cmd": "summary" })).expect("the summary")["summary"], summary);

    // The best support goes in on every engine, and the build gets the number the ranking promised
    let set = json!({ "cmd": "skills.setGem", "group": group, "slot": slot, "gemId": best.id });
    let edited = three.edit(&set).expect("three engines put the gem in");
    assert_eq!(one.edit(&set).expect("one engine puts the gem in")["summary"], edited["summary"]);
    assert_eq!(edited["summary"]["stats"][&stat].as_f64(), best.value);
    let saved = three.broadcast(&json!({ "cmd": "save" })).expect("every engine saves");
    assert!(saved.windows(2).all(|pair| pair[0]["xml"] == pair[1]["xml"]));

    // Edits to the tree, the configuration and a gem, then undo and redo through all of them
    let tree = one.request(0, &json!({ "cmd": "tree" })).expect("the tree");
    let target = tree["state"]["reach"].as_array().expect("reachable nodes").iter().find(|entry| entry[1] == 2).expect("a node two points away")[0].clone();
    let edits = [
        json!({ "cmd": "tree.alloc", "id": target }),
        json!({ "cmd": "config.set", "var": "enemyLevel", "value": 40 }),
        json!({ "cmd": "skills.gem", "group": group, "slot": 1, "level": 9 }),
    ];
    let mut summaries = vec![summary.clone(), edited["summary"].clone()];
    for edit in &edits {
        let answer = three.edit(edit).expect("three engines edit");
        assert_eq!(one.edit(edit).expect("one engine edits")["summary"], answer["summary"]);
        assert_eq!(answer["state"]["canUndo"], true);
        assert_eq!(answer["state"]["canRedo"], false);
        summaries.push(answer["summary"].clone());
    }
    for back in (0..summaries.len() - 1).rev() {
        let answer = three.edit(&json!({ "cmd": "undo" })).expect("three engines undo");
        assert_eq!(answer["summary"], summaries[back]);
        assert_eq!(answer["state"]["canUndo"], back > 0);
        assert_eq!(one.edit(&json!({ "cmd": "undo" })).expect("one engine undoes")["summary"], summaries[back]);
    }
    assert!(three.edit(&json!({ "cmd": "undo" })).unwrap_err().to_string().contains("nothing to undo"));
    for forward in 1..summaries.len() {
        // tree.redo is the same request as redo
        let cmd = if forward % 2 == 0 { "tree.redo" } else { "redo" };
        let answer = three.edit(&json!({ "cmd": cmd })).expect("three engines redo");
        assert_eq!(answer["summary"], summaries[forward]);
        assert_eq!(answer["state"]["canRedo"], forward < summaries.len() - 1);
    }
    let saved = three.broadcast(&json!({ "cmd": "save" })).expect("every engine saves");
    assert!(saved.windows(2).all(|pair| pair[0]["xml"] == pair[1]["xml"]));

    // Loading the build again starts the history again on every engine, and they still rank alike
    assert_eq!(three.load_build_file(&fixture).expect("the build loads again"), summary);
    one.load_build_file(&fixture).expect("the build loads again");
    assert!(three.edit(&json!({ "cmd": "undo" })).unwrap_err().to_string().contains("nothing to undo"));
    let states = three.broadcast(&json!({ "cmd": "tree.state" })).expect("every engine's state");
    assert!(states.iter().all(|state| state["state"]["canUndo"] == false && state["state"]["canRedo"] == false));
    let other = if group == 1 { 2 } else { 1 };
    let own = pob_engine::GemOptions { measure: Some("group".to_string()), ..Default::default() };
    let expected = one.gem_power(&json!(other), 1, &own).expect("one engine ranks a group by its own skill");
    let split = three.gem_power(&json!(other), 1, &own).expect("three engines rank a group by its own skill");
    assert_eq!(expected.measure, "group");
    assert_eq!(expected.base, split.base);
    assert_eq!(expected.rows, split.rows);
    assert_ne!(Some(summary["stats"][&stat].as_f64().expect("the main skill's number")), split.base);
}

/// The pool the window runs: engine 0 alone until node power asks for the others, which then hold the build as it
/// is, edits included, and give the numbers of one engine.
#[test]
fn engines_started_later_hold_the_build_as_it_is() {
    let (mut one, fixture) = start(1, true);
    let summary = one.load_build_file(&fixture).expect("the build loads");

    let root = find_pob_root(None).expect("the PoB checkout");
    let mut config = PoolConfig::new(&root);
    config.engines = 3;
    config.pin = false;
    config.lazy = true;
    config.worker_exe = Some(PathBuf::from(env!("CARGO_BIN_EXE_pob-engine")));
    let mut lazy = Pool::start(config).expect("the pool starts");
    assert_eq!((lazy.len(), lazy.capacity(), lazy.needs_extra_engines()), (1, 3, true));
    assert_eq!(lazy.load_build_file(&fixture).expect("the build loads"), summary);

    // An unsaved edit before the other engines exist
    let tree = one.request(0, &json!({ "cmd": "tree" })).expect("the tree");
    let target = tree["state"]["reach"].as_array().expect("reachable nodes").iter().find(|entry| entry[1] == 2).expect("a node two points away")[0].clone();
    let alloc = json!({ "cmd": "tree.alloc", "id": target });
    let edited = one.edit(&alloc).expect("one engine allocates");
    assert_eq!(lazy.edit(&alloc).expect("the first engine allocates")["summary"], edited["summary"]);
    assert_eq!(lazy.len(), 1);

    lazy.start_extra_engines().expect("the others start");
    assert_eq!((lazy.len(), lazy.needs_extra_engines()), (3, false));
    let states = lazy.broadcast(&json!({ "cmd": "summary" })).expect("every engine's summary");
    assert!(states.iter().all(|answer| answer["summary"] == edited["summary"]));
    assert_eq!(power(&lazy, Some("Life"), Some(3)).nodes, power(&one, Some("Life"), Some(3)).nodes);
    assert_eq!(power(&lazy, None, None).nodes, power(&one, None, None).nodes);

    // Edits reach all three, and so do undo and redo: the engines that started later have the history too
    let setting = json!({ "cmd": "config.set", "var": "enemyLevel", "value": 40 });
    let next = lazy.edit(&setting).expect("a configuration edit");
    assert_eq!(one.edit(&setting).expect("the same edit")["summary"], next["summary"]);
    let undone = lazy.edit(&json!({ "cmd": "undo" })).expect("undo");
    assert_eq!(undone["summary"], edited["summary"]);
    assert_eq!(one.edit(&json!({ "cmd": "undo" })).expect("undo")["summary"], edited["summary"]);
    assert_eq!(power(&lazy, Some("Life"), Some(3)).nodes, power(&one, Some("Life"), Some(3)).nodes);
    assert_eq!(lazy.edit(&json!({ "cmd": "redo" })).expect("redo")["summary"], next["summary"]);
    one.edit(&json!({ "cmd": "redo" })).expect("redo");
    assert_eq!(power(&lazy, Some("Life"), Some(3)).nodes, power(&one, Some("Life"), Some(3)).nodes);

    // Stopped, the pool is one engine that still works, and starts the others again, with the undo and redo
    // of the edits so far
    lazy.stop_extra_engines();
    assert_eq!((lazy.len(), lazy.needs_extra_engines()), (1, true));
    assert_eq!(lazy.request(0, &json!({ "cmd": "summary" })).expect("the summary")["summary"], next["summary"]);
    lazy.start_extra_engines().expect("the others start again");
    assert_eq!(lazy.len(), 3);
    assert_eq!(power(&lazy, Some("Life"), Some(3)).nodes, power(&one, Some("Life"), Some(3)).nodes);
    for engine in 0..3 {
        assert_eq!(lazy.request(engine, &json!({ "cmd": "tree.state" })).expect("the state")["state"]["canRedo"], false);
    }
    assert_eq!(lazy.edit(&json!({ "cmd": "undo" })).expect("undo on three engines")["summary"], edited["summary"]);
}

/// The pool the window runs, when node power or gem power is asked for: engine 0 starts on the work at once and the
/// others join as they come up, holding the build as it is (edits made while they started included). The numbers
/// are those of one engine.
#[test]
fn engines_join_the_work_as_they_come_up() {
    let (mut one, fixture) = start(1, true);
    let summary = one.load_build_file(&fixture).expect("the build loads");

    let root = find_pob_root(None).expect("the PoB checkout");
    let mut config = PoolConfig::new(&root);
    config.engines = 3;
    config.pin = false;
    config.lazy = true;
    config.worker_exe = Some(PathBuf::from(env!("CARGO_BIN_EXE_pob-engine")));
    let ready = Arc::new(AtomicUsize::new(0));
    let heard = ready.clone();
    config.on_engine_ready = Some(Arc::new(move || {
        heard.fetch_add(1, Ordering::SeqCst);
    }));
    let mut lazy = Pool::start(config).expect("the pool starts");
    assert_eq!(lazy.load_build_file(&fixture).expect("the build loads"), summary);
    // Engines can be stopped while they start
    lazy.begin_extra_engines().expect("the others start");
    assert_eq!((lazy.len(), lazy.starting_engines()), (1, 2));
    lazy.stop_extra_engines();
    assert_eq!((lazy.len(), lazy.starting_engines()), (1, 0));

    // An edit sent before the others started, and one while they start: they catch up on it when they join
    let tree = one.request(0, &json!({ "cmd": "tree" })).expect("the tree");
    let target = tree["state"]["reach"].as_array().expect("reachable nodes").iter().find(|entry| entry[1] == 2).expect("a node two points away")[0].clone();
    let edits = [json!({ "cmd": "tree.alloc", "id": target }), json!({ "cmd": "config.set", "var": "enemyLevel", "value": 40 })];
    let edited = one.edit(&edits[0]).expect("one engine allocates");
    assert_eq!(lazy.edit(&edits[0]).expect("engine 0 allocates")["summary"], edited["summary"]);
    lazy.begin_extra_engines().expect("the others start");
    assert_eq!((lazy.len(), lazy.starting_engines()), (1, 2));
    let edited = one.edit(&edits[1]).expect("one engine sets an option");
    assert_eq!(lazy.edit(&edits[1]).expect("engine 0 sets an option")["summary"], edited["summary"]);
    assert_eq!(lazy.len(), 1);

    // The others join while one stat runs over the whole tree. Whether an engine starts before engine 0 is done
    // depends on the machine and on how much PoB parses as it starts, so the test holds the first slice's answer
    // until an engine has started: the work then goes on with the others joining. Its slices come back one by
    // one, and together they are the whole answer
    let life = PowerOptions { stat: Some("Life".to_string()), max_depth: None };
    let mut parts = Vec::new();
    let joined = lazy
        .node_power_as_engines_join(&life, &mut |part| {
            let waiting = Instant::now();
            while part.done == 1 && ready.load(Ordering::SeqCst) == 0 && waiting.elapsed() < Duration::from_secs(120) {
                thread::sleep(Duration::from_millis(20));
            }
            parts.push((part.nodes.len(), part.done, part.slices, part.engines));
        })
        .expect("node power while engines join");
    assert!(parts.len() > 3, "{} parts", parts.len());
    assert_eq!(parts.iter().map(|part| part.0).sum::<usize>(), joined.nodes.len());
    assert!(parts.iter().enumerate().all(|(index, part)| part.1 == index + 1 && part.2 == parts.len()));
    assert!(parts.last().expect("a part").3 > 1, "no engine joined while one stat ran over the whole tree: {:?}", parts.iter().map(|part| part.3).collect::<Vec<_>>());
    assert!(ready.load(Ordering::SeqCst) >= 1);

    // Once all have joined, they hold the build as engine 0 does, and work as one pool, which gives the same numbers
    lazy.start_extra_engines().expect("the others join");
    assert_eq!((lazy.len(), lazy.starting_engines()), (3, 0));
    assert!(lazy.broadcast(&json!({ "cmd": "summary" })).expect("every engine's summary").iter().all(|answer| answer["summary"] == edited["summary"]));
    let expected = power(&lazy, Some("Life"), None);
    assert_eq!(joined.nodes, expected.nodes);
    assert_eq!(joined.power_max, expected.power_max);
    let mut quiet = |_: pob_engine::PowerProgress| panic!("no slices are reported when every engine runs");
    assert_eq!(lazy.node_power_as_engines_join(&PowerOptions::default(), &mut quiet).expect("node power").nodes, power(&one, None, None).nodes);
    assert_eq!(lazy.edit(&json!({ "cmd": "undo" })).expect("undo on every engine")["state"], one.edit(&json!({ "cmd": "undo" })).expect("undo")["state"]);

    // Gem power doesn't wait for them either
    lazy.stop_extra_engines();
    lazy.begin_extra_engines().expect("the others start again");
    let (group, slot) = main_socket(&one);
    let supports = pob_engine::GemOptions::default();
    let ranking = lazy.gem_power_as_engines_join(&group, slot, &supports).expect("gem power while engines join");
    let expected = one.gem_power(&group, slot, &supports).expect("one engine ranks");
    assert_eq!((ranking.base, &ranking.rows), (expected.base, &expected.rows));

    // Nor does other work shared out among them: each request is answered once, in its place
    lazy.stop_extra_engines();
    lazy.begin_extra_engines().expect("the others start again");
    assert_eq!(lazy.work_slices(), 3 * 4);
    let held = one.request(0, &json!({ "cmd": "summary" })).expect("one engine's summary")["summary"].clone();
    let requests = vec![json!({ "cmd": "summary" }).to_string(); lazy.work_slices()];
    let mut answered = vec![0; requests.len()];
    lazy.share_as_engines_join(&requests, &mut |slice, answer| {
        assert_eq!(answer["summary"], held);
        answered[slice] += 1;
        Ok(())
    })
    .expect("shared work while engines join");
    assert!(answered.iter().all(|&count| count == 1), "{answered:?}");
    lazy.start_extra_engines().expect("the others join");
    assert_eq!(lazy.work_slices(), 3);

    // A build opened while engines start: they open it too
    lazy.stop_extra_engines();
    lazy.begin_extra_engines().expect("the others start again");
    assert_eq!(lazy.load_build_file(&fixture).expect("the build loads again"), summary);
    one.load_build_file(&fixture).expect("the build loads again");
    lazy.start_extra_engines().expect("the others join");
    assert_eq!(lazy.len(), 3);
    assert_eq!(power(&lazy, Some("Life"), Some(3)).nodes, power(&one, Some("Life"), Some(3)).nodes);
    assert!(lazy.broadcast(&json!({ "cmd": "tree.state" })).expect("every engine's state").iter().all(|answer| answer["state"]["canUndo"] == false));
}
