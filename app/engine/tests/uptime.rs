//! Uptimes on the pool: the states dealt to several engines give the numbers one engine gives, PoB's own numbers
//! where one state holds all of the time, and the engines go on holding the same build. Needs the PoB checkout this
//! crate lives in.

use pob_engine::{find_pob_root, Pool, PoolConfig};
use serde_json::{json, Value};
use std::path::PathBuf;

fn start(engines: usize, in_process: bool) -> (Pool, PathBuf) {
    let root = find_pob_root(None).expect("the PoB checkout");
    let fixture = root.join("spec").join("System").join("fixtures").join("Engine").join("witch61.xml");
    let mut config = PoolConfig::new(&root);
    config.engines = engines;
    config.pin = false;
    config.in_process = in_process;
    config.worker_exe = Some(PathBuf::from(env!("CARGO_BIN_EXE_pob-engine")));
    (Pool::start(config).expect("the pool starts"), fixture)
}

fn set(pool: &Pool, uptimes: Value) {
    pool.request(0, &json!({ "cmd": "uptime.set", "uptimes": uptimes })).expect("the uptimes are taken");
}

fn dps(stats: &Value) -> f64 {
    stats["CombinedDPS"].as_f64().expect("a DPS")
}

/// One test, because each start costs seconds. Onslaught (off in the fixture) and how many times the skill has
/// pierced both change its DPS.
#[test]
fn several_engines_average_the_states_as_one_does() {
    let (mut one, fixture) = start(1, true);
    let (mut three, _) = start(3, false);
    let summary = one.load_build_file(&fixture).expect("the build loads");
    assert_eq!(three.load_build_file(&fixture).expect("the build loads"), summary);
    let off = summary["stats"].clone();
    let on = one.edit(&json!({ "cmd": "config.set", "var": "buffOnslaught", "value": true })).expect("Onslaught")["summary"]["stats"].clone();
    one.edit(&json!({ "cmd": "undo" })).expect("undo");
    assert!(dps(&on) > dps(&off) * 1.05);

    // Without uptimes there is nothing to average
    assert!(three.uptime_plan().expect("a plan").is_empty());
    assert!(three.uptime_weigh(&three.uptime_plan().expect("a plan")).is_err());

    // Two uptimes: four states. None is the build's own: it has no pierce count typed in, which isn't the value 0
    let uptimes = json!([
        { "var": "buffOnslaught", "percent": 50 },
        { "var": "skillPierceCount", "spread": [{ "value": 0, "percent": 40 }, { "value": 5, "percent": 60 }] },
    ]);
    set(&one, uptimes.clone());
    set(&three, uptimes);
    let plan = three.uptime_plan().expect("a plan");
    assert_eq!((plan.states(), plan.to_run()), (4, 4));
    let alone = one.uptime_weigh(&one.uptime_plan().expect("a plan")).expect("one engine averages");
    let shared = three.uptime_weigh(&plan).expect("three engines average");
    assert_eq!(shared.timing.engines.len(), 3);
    assert_eq!(alone.timing.engines.len(), 1);
    assert_eq!(shared.numbers["states"], 4);
    for field in ["stats", "sidebar", "changed"] {
        assert_eq!(shared.numbers[field], alone.numbers[field], "{field}");
    }
    // Life isn't per second: it stays as the Configuration tab has it
    assert_eq!(shared.numbers["stats"]["Life"], off["Life"]);

    // All of the time with Onslaught: PoB's own numbers with Onslaught
    let full = json!([{ "var": "buffOnslaught", "percent": 100 }]);
    set(&one, full.clone());
    set(&three, full);
    let plan = three.uptime_plan().expect("a plan");
    assert_eq!((plan.states(), plan.to_run()), (1, 1));
    let averaged = three.uptime_weigh(&plan).expect("one state");
    assert_eq!(averaged.numbers["stats"]["CombinedDPS"], on["CombinedDPS"]);
    assert_eq!(averaged.numbers["stats"]["TotalDPS"], on["TotalDPS"]);

    // The engines still hold the same build: an edit finds them agreeing, and the build's own numbers are as they were
    let edited = three.edit(&json!({ "cmd": "config.set", "var": "enemyLevel", "value": 40 })).expect("the engines agree");
    assert_eq!(one.edit(&json!({ "cmd": "config.set", "var": "enemyLevel", "value": 40 })).expect("the same edit")["summary"], edited["summary"]);
    three.edit(&json!({ "cmd": "undo" })).expect("undo");
    for engine in 0..3 {
        assert_eq!(three.request(engine, &json!({ "cmd": "summary" })).expect("a summary")["summary"], summary);
    }
}
