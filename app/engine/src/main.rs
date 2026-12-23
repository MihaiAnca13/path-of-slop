//! pob-engine: PoB's node power from the command line, on every core.
//!
//!   pob-engine power <build.xml> [--stat Life] [--top 20] [--sort point|power] [--max-depth N] [--json]
//!   pob-engine bench <build.xml> [--stat Life] [--engines 1,4,8] [--runs 5]
//!   pob-engine gems <build.xml> --group N --slot N [--kind support] [--stat CombinedDPS] [--level max] [--measure group] [--top 20] [--json]
//!   pob-engine ask <build.xml> '<request as JSON>'...
//!   pob-engine tool [--url URL] [--list] [--json] <name> ['<json args>']
//!   pob-engine mem <build.xml> [--stat Life] [--engines N]
//! All take [--engines N] [--no-pin] [--in-process] [--pob <PoB checkout>].

mod offline;

use pob_engine::client::{resolve_url, Client, ClientError};
use pob_engine::{find_pob_root, default_engine_count, Error, GemOptions, NodePower, Pool, PoolConfig, PowerNode, PowerOptions, Result};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::{Duration, Instant};

const USAGE: &str = "\
pob-engine: Path of Building's node power, calculated on every CPU core

  pob-engine power <build.xml> [options]    list the passive nodes that give the most
  pob-engine bench <build.xml> [options]    time node power with different numbers of engines
  pob-engine gems <build.xml> [options]     rank the gems for one socket of a skill group, as PoB's gem list
  pob-engine mem <build.xml> [options]      print each engine's memory as the system counts it, next to its Lua heap
  pob-engine ask <build.xml> <json>...      send Lua engine requests to one engine and print its answers,
                                            for example '{\"cmd\":\"tree.state\"}' (see src/Ext/Engine/Engine.lua)
  pob-engine tool [options] <name> [<json>] call a Rust-owned assistant tool (market, workspace, comparisons,
                                            snapshot engine tools...). args are one JSON object, for example:
                                            tool get_market_prices '{\"pasted\":\"...\",\"rates\":[...]}'
                                            tool list_experiments '{\"limit\":5}'
                                            tool present_comparison '{\"experiments\":[\"exp_...\"],\"metrics\":[\"Life\"]}'
                                            tool apply_changes '{\"experiment\":\"exp_...\"}'
                                            Needs the Path of Slop app running: pass --url or set
                                            PATH_OF_SLOP_ASSISTANT_URL (http://127.0.0.1:<port>)
  pob-engine tool --list [--json]           list assistant tools (with schemas when --json)
  pob-engine tool --offline <name> [<json>] run supported workspace, market, comparison and snapshot
                                            engine tools directly against the workspace file/PoB checkout
  pob-engine tool --offline --list [--json] list offline-supported tools

Options:
  --stat <name>      a stat of PoB's power report: Life, CombinedDPS, FullDPS, EnergyShield,
                     TotalEHP, Mana, Spirit... Without it: PoB's combined offence/defence view.
                     gems: one of PoB's 'Sort gems by DPS' list (default: the build's choice)
  --top <n>          power, gems: how many nodes or gems to list (default 20)
  --sort <how>       power: 'point' = best gain per passive point (default), 'power' = best single node
  --max-depth <n>    only nodes at most n points away from your tree
  --json             power, gems, tool: print everything as JSON instead of a table
  --url <url>        tool: assistant server URL (default: PATH_OF_SLOP_ASSISTANT_URL)
  --offline          tool: run supported workspace/market/comparison and snapshot engine tools directly
                     without the assistant server (PoB engine is started only when needed)
  --list             tool: list the assistant's tools and exit
  --group <n|new>    gems: the skill group, counted from 1, or 'new' for a new group (default: the main one)
  --slot <n>         gems: the socket in the group, counted from 1; one past its last gem is a new socket
                     (default: that new socket)
  --kind <kind>      gems: 'active' or 'support' (default: the kind of the gem in the socket; supports
                     for a new socket)
  --level <level>    gems: 'max', 'character', 'current' or a gem level (default: the build's setting)
  --measure <what>   gems: 'main' = the build's main skill, as PoB's gem list (default), 'group' = the
                     skill of the socket's group, as if it were the main one
  --engines <n>      number of engines (default: one per physical core, at most 8); bench takes a list: 1,4,8
  --runs <n>         bench: timed runs per engine count (default 5)
  --no-pin           don't keep each engine on its own physical core
  --in-process       run the engines as threads of this program instead of child processes
  --pob <folder>     the Path of Building checkout (default: found from the current folder, or POB_ROOT)
";

struct Args {
    command: String,
    build: PathBuf,
    requests: Vec<String>,
    stat: Option<String>,
    top: usize,
    sort_by_power: bool,
    max_depth: Option<u32>,
    json: bool,
    group: Option<Value>,
    slot: Option<u32>,
    kind: Option<String>,
    level: Option<Value>,
    measure: Option<String>,
    engines: Vec<usize>,
    runs: usize,
    pin: bool,
    in_process: bool,
    pob: Option<PathBuf>,
    url: Option<String>,
    list: bool,
    offline: bool,
}

fn parse_args() -> Result<Args> {
    let mut raw = std::env::args().skip(1);
    let command = raw.next().ok_or_else(|| Error::new(USAGE))?;
    if command == "--help" || command == "-h" || command == "help" {
        return Err(Error::new(USAGE));
    }
    if !matches!(command.as_str(), "power" | "bench" | "ask" | "gems" | "mem" | "tool") {
        return Err(Error::new(format!("unknown command '{command}'\n\n{USAGE}")));
    }
    let mut args = Args { command, build: PathBuf::new(), requests: Vec::new(), stat: None, top: 20, sort_by_power: false, max_depth: None, json: false, group: None, slot: None, kind: None, level: None, measure: None, engines: Vec::new(), runs: 5, pin: true, in_process: false, pob: None, url: None, list: false, offline: false };
    let mut positionals = Vec::new();
    while let Some(arg) = raw.next() {
        let mut value = |name: &str| raw.next().ok_or_else(|| Error::new(format!("{name} needs a value")));
        match arg.as_str() {
            "--stat" => args.stat = Some(value("--stat")?),
            "--top" => args.top = number(&value("--top")?, "--top")?,
            "--sort" => {
                args.sort_by_power = match value("--sort")?.as_str() {
                    "power" => true,
                    "point" => false,
                    other => return Err(Error::new(format!("--sort takes 'point' or 'power', not '{other}'"))),
                }
            }
            "--max-depth" => args.max_depth = Some(number(&value("--max-depth")?, "--max-depth")? as u32),
            "--json" => args.json = true,
            "--url" => args.url = Some(value("--url")?),
            "--list" => args.list = true,
            "--offline" => args.offline = true,
            "--group" => args.group = Some(word_or_number(value("--group")?)),
            "--slot" => args.slot = Some(number(&value("--slot")?, "--slot")? as u32),
            "--kind" => args.kind = Some(value("--kind")?),
            "--level" => args.level = Some(word_or_number(value("--level")?)),
            "--measure" => args.measure = Some(value("--measure")?),
            "--engines" => {
                for part in value("--engines")?.split(',') {
                    args.engines.push(number(part, "--engines")?);
                }
            }
            "--runs" => args.runs = number(&value("--runs")?, "--runs")?.max(1),
            "--no-pin" => args.pin = false,
            "--in-process" => args.in_process = true,
            "--pob" => args.pob = Some(PathBuf::from(value("--pob")?)),
            other if other.starts_with("--") => return Err(Error::new(format!("unknown option '{other}'\n\n{USAGE}"))),
            _ => positionals.push(arg),
        }
    }
    if args.command == "tool" {
        if args.list {
            if let Some(extra) = positionals.first() {
                return Err(Error::new(format!("tool --list takes no tool name, not '{extra}'")));
            }
        } else {
            match positionals.len() {
                0 => return Err(Error::new("which tool? Give a name, or --list to see the assistant's tools")),
                1 | 2 => {}
                _ => return Err(Error::new("tool takes <name> [<json arguments>]; quote the JSON as one argument")),
            }
        }
        args.requests = positionals;
        return Ok(args);
    }
    let mut positionals = positionals.into_iter();
    let build = PathBuf::from(positionals.next().ok_or_else(|| Error::new("which build? Give the path of a build's XML file"))?);
    if args.command == "ask" {
        args.requests = positionals.collect();
    } else if let Some(extra) = positionals.next() {
        return Err(Error::new(format!("unexpected argument '{extra}'")));
    }
    // The pool changes the working directory, so pin the path down first
    args.build = std::path::absolute(&build).map_err(|e| Error::new(format!("can't resolve {}: {e}", build.display())))?;
    if !args.build.is_file() {
        return Err(Error::new(format!("{} doesn't exist", args.build.display())));
    }
    Ok(args)
}

fn number(text: &str, name: &str) -> Result<usize> {
    text.trim().parse().map_err(|_| Error::new(format!("{name} takes a whole number, not '{text}'")))
}

/// A number where the engine takes one, else the word ("new", "max"...)
fn word_or_number(text: String) -> Value {
    text.trim().parse::<u64>().map(Value::from).unwrap_or(Value::String(text))
}

fn seconds(duration: Duration) -> String {
    format!("{:.2} s", duration.as_secs_f64())
}

fn describe(summary: &Value) -> String {
    let stat = |name: &str| summary["stats"][name].as_f64().unwrap_or(0.0);
    format!(
        "{} / {}, level {}, {} passives. Life {:.0}, energy shield {:.0}, DPS {:.0}",
        summary["className"].as_str().unwrap_or("?"),
        summary["ascendancy"].as_str().unwrap_or("no ascendancy"),
        summary["level"].as_f64().unwrap_or(0.0),
        summary["allocatedNodes"].as_f64().unwrap_or(0.0),
        stat("Life"),
        stat("EnergyShield"),
        stat("CombinedDPS"),
    )
}

/// Nodes worth taking: not allocated, reachable, not an ascendancy node, and with a gain.
fn candidates(power: &NodePower, by_power: bool) -> Vec<&PowerNode> {
    let score = |node: &PowerNode| if by_power { node.single_stat } else { node.per_point() };
    let mut nodes: Vec<&PowerNode> = power
        .nodes
        .iter()
        .filter(|node| !node.alloc && node.ascendancy.is_none() && node.distance.is_some_and(|d| d < 1000.0))
        .filter(|node| score(node).is_some_and(|gain| gain > 0.0))
        .collect();
    nodes.sort_by(|a, b| score(b).partial_cmp(&score(a)).unwrap_or(std::cmp::Ordering::Equal));
    nodes
}

fn run_power(args: &Args) -> Result<()> {
    let mut config = PoolConfig::new(find_pob_root(args.pob.as_deref())?);
    config.engines = args.engines.first().copied().unwrap_or(0);
    config.pin = args.pin;
    config.in_process = args.in_process;
    config.idle_gc = false;
    let mut pool = Pool::start(config)?;
    let summary = pool.load_build_file(&args.build)?;
    let options = PowerOptions { stat: args.stat.clone(), max_depth: args.max_depth };
    let power = pool.node_power(&options)?;

    if args.json {
        let out = json!({ "summary": summary, "stat": args.stat, "nodes": power.nodes, "powerMax": power.power_max });
        println!("{}", serde_json::to_string_pretty(&out).map_err(|e| Error::new(e.to_string()))?);
        return Ok(());
    }

    println!("{}", describe(&summary));
    println!(
        "{} engines{} started in {}; power of {} nodes for {} in {}",
        pool.len(),
        if pool.pinned() { ", one per core" } else { "" },
        seconds(pool.boot_time()),
        power.nodes.len(),
        args.stat.as_deref().unwrap_or("offence/defence"),
        seconds(power.timing.plan + power.timing.run),
    );
    println!();

    let nodes = candidates(&power, args.sort_by_power);
    let name_width = nodes.iter().take(args.top).map(|node| node.name.as_deref().unwrap_or("?").chars().count()).max().unwrap_or(4).max(4);
    if args.stat.is_some() {
        println!("{:>3}  {:<name_width$}  {:<8}  {:>6}  {:>11}  {:>11}  {:>11}", "#", "Node", "Type", "Points", "Node alone", "Whole path", "Per point");
        for (rank, node) in nodes.iter().take(args.top).enumerate() {
            println!(
                "{:>3}  {:<name_width$}  {:<8}  {:>6.0}  {:>+11.1}  {:>+11.1}  {:>+11.2}",
                rank + 1,
                node.name.as_deref().unwrap_or("?"),
                node.kind.as_deref().unwrap_or(""),
                node.distance.unwrap_or(0.0),
                node.single_stat.unwrap_or(0.0),
                node.path_power.unwrap_or(0.0),
                node.per_point().unwrap_or(0.0),
            );
        }
    } else {
        println!("{:>3}  {:<name_width$}  {:<8}  {:>6}  {:>8}  {:>8}  {:>13}", "#", "Node", "Type", "Points", "DPS", "Defence", "DPS per point");
        for (rank, node) in nodes.iter().take(args.top).enumerate() {
            println!(
                "{:>3}  {:<name_width$}  {:<8}  {:>6.0}  {:>+7.2}%  {:>+8.3}  {:>+12.2}%",
                rank + 1,
                node.name.as_deref().unwrap_or("?"),
                node.kind.as_deref().unwrap_or(""),
                node.distance.unwrap_or(0.0),
                node.offence.unwrap_or(0.0) * 100.0,
                node.defence.unwrap_or(0.0),
                node.per_point().unwrap_or(0.0) * 100.0,
            );
        }
    }
    if nodes.is_empty() {
        println!("No unallocated node improves this.");
    }
    Ok(())
}

/// The gems for one socket, best first, with the names PoB gives them.
fn run_gems(args: &Args) -> Result<()> {
    let mut config = PoolConfig::new(find_pob_root(args.pob.as_deref())?);
    config.engines = args.engines.first().copied().unwrap_or(0);
    config.pin = args.pin;
    config.in_process = args.in_process;
    config.idle_gc = false;
    let mut pool = Pool::start(config)?;
    let summary = pool.load_build_file(&args.build)?;
    // Without a group: the main skill's, at a new socket after its gems
    let (group, slot) = match (&args.group, args.slot) {
        (Some(group), Some(slot)) => (group.clone(), slot),
        (Some(group), None) if group == "new" => (group.clone(), 1),
        (group, slot) => {
            let sheet = pool.request(0, &json!({ "cmd": "sheet" }))?;
            let groups = sheet["sheet"]["skills"].as_array().cloned().unwrap_or_default();
            let wanted = |entry: &&Value| match group {
                Some(group) => entry["index"] == *group,
                None => entry["main"] == true,
            };
            let entry = groups.iter().find(wanted).ok_or_else(|| Error::new("the build has no such skill group: give --group"))?;
            let gems = entry["gems"].as_array().map_or(0, Vec::len) as u32;
            (entry["index"].clone(), slot.unwrap_or(gems + 1))
        }
    };
    let options = GemOptions { kind: args.kind.clone(), stat: args.stat.clone(), level: args.level.clone(), measure: args.measure.clone() };
    let ranking = pool.gem_power(&group, slot, &options)?;
    let catalog = pool.request(0, &json!({ "cmd": "gems.catalog" }))?;
    let name = |id: &str| -> String {
        let gems = catalog["gems"].as_array().map(Vec::as_slice).unwrap_or_default();
        gems.iter().find(|gem| gem["id"] == id).and_then(|gem| gem["name"].as_str()).unwrap_or(id).to_string()
    };

    if args.json {
        let rows: Vec<Value> = ranking.rows.iter().map(|row| json!({ "id": row.id, "name": name(&row.id), "value": row.value, "usable": row.usable, "reason": row.reason })).collect();
        let out = json!({
            "summary": summary, "kind": ranking.kind, "group": ranking.group, "slot": ranking.slot, "current": ranking.current,
            "stat": ranking.stat, "measure": ranking.measure, "base": ranking.base, "canSupport": ranking.can_support, "rows": rows,
        });
        println!("{}", serde_json::to_string_pretty(&out).map_err(|e| Error::new(e.to_string()))?);
        return Ok(());
    }

    let base = ranking.base.unwrap_or(0.0);
    let usable = ranking.rows.iter().filter(|row| row.usable).count();
    let calculated = if ranking.kind == "support" { ranking.can_support.len() } else { ranking.rows.len() };
    let measured = if ranking.measure == "group" { " of the group's own skill" } else { "" };
    println!("{}", describe(&summary));
    println!(
        "{} engines{} started in {}; {} {} gems for skill group {}, slot {}{} ranked by {}{} in {} ({} worked out: candidates {}, ranking {})",
        pool.len(),
        if pool.pinned() { ", one per core" } else { "" },
        seconds(pool.boot_time()),
        ranking.rows.len(),
        ranking.kind,
        ranking.group,
        ranking.slot,
        ranking.current.as_deref().map(|id| format!(" (now {})", name(id))).unwrap_or_default(),
        ranking.stat,
        measured,
        seconds(ranking.timing.plan + ranking.timing.run),
        calculated,
        seconds(ranking.timing.plan),
        seconds(ranking.timing.run),
    );
    println!("{}{} as the build is: {:.1}. {} of the gems can be used there.", ranking.stat, measured, base, usable);
    println!("Lua memory after collecting garbage: {:.0} MB in all engines", pool.collect_garbage()?);
    println!();

    let shown: Vec<_> = ranking.rows.iter().filter(|row| row.usable).take(args.top).collect();
    let name_width = shown.iter().map(|row| name(&row.id).chars().count()).max().unwrap_or(3).max(3);
    println!("{:>3}  {:<name_width$}  {:>12}  {:>12}  {:>8}", "#", "Gem", ranking.stat, "Change", "Change %");
    for (rank, row) in shown.iter().enumerate() {
        let value = row.value.unwrap_or(0.0);
        let percent = if base != 0.0 { format!("{:+7.1}%", (value - base) / base * 100.0) } else { String::new() };
        println!("{:>3}  {:<name_width$}  {:>12.1}  {:>+12.1}  {:>8}", rank + 1, name(&row.id), value, value - base, percent);
    }
    if shown.is_empty() {
        println!("No gem can be used in this socket.");
    }
    Ok(())
}

/// For working on the engine's requests: load the build into one engine and print what it
/// answers, one line per request. A refused request prints its error and the next one still runs.
fn run_ask(args: &Args) -> Result<()> {
    if args.requests.is_empty() {
        return Err(Error::new("ask what? Give at least one request, for example '{\"cmd\":\"summary\"}'"));
    }
    let mut config = PoolConfig::new(find_pob_root(args.pob.as_deref())?);
    config.engines = 1;
    config.pin = false;
    config.in_process = args.in_process;
    let mut pool = Pool::start(config)?;
    pool.load_build_file(&args.build)?;
    for text in &args.requests {
        let request: Value = serde_json::from_str(text).map_err(|e| Error::new(format!("'{text}' isn't JSON: {e}")))?;
        match pool.request(0, &request) {
            Ok(answer) => println!("{answer}"),
            Err(error) => println!("{}", json!({ "ok": false, "error": error.to_string() })),
        }
    }
    Ok(())
}

fn client_error(error: ClientError) -> Error {
    Error::new(error.to_string())
}

/// Call a Rust-owned assistant/MCP tool over its local HTTP JSON-RPC endpoint.
fn run_tool(args: &Args) -> Result<()> {
    if args.offline {
        if args.list {
            let tools = offline::list_tools_json();
            if args.json {
                println!("{}", serde_json::to_string_pretty(&tools).map_err(|e| Error::new(e.to_string()))?);
            } else if let Some(items) = tools.as_array() {
                for tool in items {
                    println!("{}\t{}", tool["name"].as_str().unwrap_or("?"), tool["description"].as_str().unwrap_or(""));
                }
            }
            return Ok(());
        }
        let name = args.requests.first().ok_or_else(|| Error::new("which tool? Give a name, or --list to see the offline tools"))?.clone();
        let arguments = match args.requests.get(1) {
            Some(text) => serde_json::from_str::<Value>(text).map_err(|e| Error::new(format!("tool arguments aren't JSON: {e}")))?,
            None => json!({}),
        };
        if !arguments.is_object() {
            return Err(Error::new("tool arguments must be a JSON object, for example '{\"limit\":5}'"));
        }
        let value = offline::call(&name, &arguments).map_err(Error::new)?;
        println!("{}", serde_json::to_string_pretty(&value).map_err(|e| Error::new(e.to_string()))?);
        return Ok(());
    }
    let call = if args.list {
        None
    } else {
        let name = args.requests.first().ok_or_else(|| Error::new("which tool? Give a name, or --list to see the assistant's tools"))?.clone();
        let arguments = match args.requests.get(1) {
            Some(text) => serde_json::from_str::<Value>(text).map_err(|e| Error::new(format!("tool arguments aren't JSON: {e}")))?,
            None => json!({}),
        };
        if !arguments.is_object() {
            return Err(Error::new("tool arguments must be a JSON object, for example '{\"limit\":5}'"));
        }
        Some((name, arguments))
    };

    let url = resolve_url(args.url.as_deref()).map_err(client_error)?;
    let client = Client::new(&url).map_err(client_error)?;
    client.initialize().map_err(client_error)?;

    if args.list {
        let tools = client.list_tools().map_err(client_error)?;
        if args.json {
            let value = Value::Array(tools);
            println!("{}", serde_json::to_string_pretty(&value).map_err(|e| Error::new(e.to_string()))?);
        } else {
            for tool in &tools {
                let name = tool["name"].as_str().unwrap_or("?");
                let description = tool["description"].as_str().unwrap_or("");
                println!("{name}\t{description}");
            }
        }
        return Ok(());
    }

    let (name, arguments) = call.ok_or_else(|| Error::new("which tool? Give a name, or --list to see the assistant's tools"))?;
    let result = client.call_tool(&name, &arguments).map_err(client_error)?;
    if result.is_error {
        let message = if result.text.is_empty() { format!("assistant tool '{name}' failed") } else { format!("assistant tool '{name}' failed: {}", result.text) };
        return Err(Error::new(message));
    }
    if args.json || result.value.is_some() {
        let value = result.value.clone().unwrap_or_else(|| Value::String(result.text.clone()));
        println!("{}", serde_json::to_string_pretty(&value).map_err(|e| Error::new(e.to_string()))?);
    } else {
        println!("{}", result.text);
    }
    Ok(())
}

/// One engine's memory at five moments: with PoB booted, with the build loaded, after a node power run, after
/// the collection the window asks for once a run is over, and after a second run and collection. The private
/// memory is what is left on the PC when the process ends (see memory.rs for what that is on each system).
fn run_mem(args: &Args) -> Result<()> {
    let mut config = PoolConfig::new(find_pob_root(args.pob.as_deref())?);
    config.engines = args.engines.first().copied().unwrap_or(1);
    config.pin = args.pin;
    config.in_process = args.in_process;
    config.idle_gc = false;
    let mut pool = Pool::start(config)?;
    let options = PowerOptions { stat: args.stat.clone(), max_depth: args.max_depth };

    println!("Memory per engine process, in MB, as {} counts it. {} engines.", std::env::consts::OS, pool.len());
    println!(
        "private = {} (memory only the process holds: add this up over engines); resident = in RAM, shared libraries included{}.",
        pob_engine::PRIVATE_MEMORY_NAME,
        if cfg!(target_os = "linux") { "; pss = resident with shared pages split between the processes that map them" } else { "" }
    );
    println!("Lua heap = collectgarbage(\"count\") of the engine.");
    println!();
    println!("{:<34}  {:>9}  {:>9}  {:>9}  {:>9}", "Engine 0, after", "Lua heap", "private", "resident", "pss");
    let show = |pool: &Pool, point: &str| -> Result<()> {
        let all = pool.memory()?;
        let first = &all[0];
        let pss = first.proportional_mb.map_or("-".to_string(), |pss| format!("{pss:.0}"));
        println!("{:<34}  {:>9.0}  {:>9.0}  {:>9.0}  {:>9}", point, first.heap_mb, first.private_mb, first.resident_mb, pss);
        if all.len() > 1 {
            let sum = |value: fn(&pob_engine::EngineMemory) -> f64| all.iter().map(value).sum::<f64>();
            println!("{:<34}  {:>9.0}  {:>9.0}  {:>9.0}", format!("  all {} engines", all.len()), sum(|m| m.heap_mb), sum(|m| m.private_mb), sum(|m| m.resident_mb));
        }
        Ok(())
    };
    show(&pool, "start, no build loaded")?;
    pool.load_build_file(&args.build)?;
    show(&pool, "the build loaded")?;
    pool.node_power(&options)?;
    show(&pool, "a node power run")?;
    pool.collect_garbage()?;
    show(&pool, "  and the collection")?;
    pool.node_power(&options)?;
    pool.collect_garbage()?;
    show(&pool, "a second run and collection")?;
    Ok(())
}

fn run_bench(args: &Args) -> Result<()> {
    let root = find_pob_root(args.pob.as_deref())?;
    let counts = if args.engines.is_empty() { vec![1, default_engine_count()] } else { args.engines.clone() };
    let options = PowerOptions { stat: args.stat.clone(), max_depth: args.max_depth };
    println!("Node power for {}, {} timed runs per row{}", args.stat.as_deref().unwrap_or("offence/defence"), args.runs, if args.pin { ", engines pinned one per core" } else { ", engines not pinned" });
    println!("Engines are {}", if args.in_process { "threads of this program" } else { "child processes" });
    println!();
    println!("{:>7}  {:>8}  {:>9}  {:>9}  {:>8}  {:>8}  {:>7}  {:>9}  same numbers", "engines", "start", "load", "first run", "best", "median", "speedup", "memory");

    let mut reference: Option<(String, f64)> = None;
    for count in counts {
        let mut config = PoolConfig::new(&root);
        config.engines = count;
        config.pin = args.pin;
        config.in_process = args.in_process;
        config.idle_gc = false;
        let mut pool = Pool::start(config)?;

        let began = Instant::now();
        let summary = pool.load_build_file(&args.build)?;
        let load = began.elapsed();
        if reference.is_none() {
            println!("        {}", describe(&summary));
        }

        let first = pool.node_power(&options)?;
        let first_time = first.timing.plan + first.timing.run;
        let mut times = Vec::with_capacity(args.runs);
        let mut memory = 0.0;
        for _ in 0..args.runs {
            // What a long-running app does between runs, while the user looks at the result
            memory = pool.collect_garbage()?;
            let power = pool.node_power(&options)?;
            times.push((power.timing.plan + power.timing.run).as_secs_f64());
        }
        times.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
        let best = times[0];
        let median = times[times.len() / 2];

        let numbers = serde_json::to_string(&first.nodes).map_err(|e| Error::new(e.to_string()))?;
        let (same, baseline) = match &reference {
            Some((expected, baseline)) => (if *expected == numbers { "yes" } else { "NO" }, *baseline),
            None => ("(reference)", median),
        };
        println!(
            "{:>7}  {:>8}  {:>9}  {:>9}  {:>6.2} s  {:>6.2} s  {:>6.1}x  {:>6.0} MB  {}",
            pool.len(),
            seconds(pool.boot_time()),
            seconds(load),
            seconds(first_time),
            best,
            median,
            baseline / median,
            memory,
            same
        );
        if reference.is_none() {
            reference = Some((numbers, median));
        }
    }
    Ok(())
}

fn main() -> ExitCode {
    pob_engine::run_worker_if_requested();
    let outcome = parse_args().and_then(|args| match args.command.as_str() {
        "bench" => run_bench(&args),
        "ask" => run_ask(&args),
        "tool" => run_tool(&args),
        "mem" => run_mem(&args),
        "gems" => run_gems(&args),
        _ => run_power(&args),
    });
    match outcome {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}
