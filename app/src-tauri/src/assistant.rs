//! Local assistant access to the open build: a small HTTP server on 127.0.0.1.
//!
//! - `GET /build` returns the open build's summary, sheet, tree state, checks and setups (structured JSON, no codes).
//! - `POST /experiment` runs a list of engine requests on an isolated copy of the open build in the scratch engine and
//!   returns the numbers before and after. The open build is never changed.
//! - `POST /mcp` speaks JSON-RPC 2.0 for Model Context Protocol clients (initialize, tools/list, tools/call).
//!
//! The server is local only and has no write access to the open build.

use crate::compare;
use crate::session::Shared;
use serde_json::{json, Map, Value};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicU16, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

static PORT: AtomicU16 = AtomicU16::new(0);
const MAX_BODY: usize = 8 * 1024 * 1024;

fn tool_definitions() -> Vec<Value> {
    vec![
        json!({
            "name": "get_open_build",
            "description": "Inspect the open Path of Building build: summary, skill groups and items (sheet), tree state, checks and saved setups.",
            "inputSchema": { "type": "object", "properties": { "include": { "type": "array", "items": { "type": "string", "enum": ["summary", "sheet", "tree", "checks", "setups"] } } } }
        }),
        json!({
            "name": "pull_character",
            "description": "Pull the latest Path of Exile 2 character from GGG's API read-only (equipment, skills, passives and level) without changing the open build. Uses the login saved in PoB's Settings.xml; defaults to the open build's linked character.",
            "inputSchema": { "type": "object", "properties": {
                "name": { "type": "string", "description": "Character name; omit to use the open build's linked character" },
                "realm": { "type": "string", "description": "Realm: poe2 (default), pc, sony or xbox" }
            } }
        }),
        json!({
            "name": "experiment",
            "description": "Run a list of engine requests (such as tree.alloc, items.equip or config.set) on an isolated copy of the open build (or of your latest pulled character when `character` is given) and return the summary before and after. Nothing changes in the open build, and the character pull is read-only.",
            "inputSchema": { "type": "object", "properties": {
                "operations": { "type": "array", "items": { "type": "object", "description": "An engine request with cmd, such as {\"cmd\":\"tree.alloc\",\"id\":123}" } },
                "stat": { "type": "string" },
                "include": { "type": "array", "items": { "type": "string", "enum": ["sheet", "tree"] } },
                "character": { "type": "object", "description": "Base the experiment on a fresh API pull of this character instead of the open build; {} uses the open build's linked character.", "properties": { "name": { "type": "string" }, "realm": { "type": "string" } } }
            }, "required": ["operations"] }
        }),
        json!({
            "name": "get_checks",
            "description": "What's wrong with the open build: missing attributes, uncapped resistances, unusable supports, unread item lines, unreliable mechanics.",
            "inputSchema": { "type": "object", "properties": {} }
        }),
        json!({
            "name": "list_setups",
            "description": "List saved whole-build setups (current, cheap upgrade, goal...) with their saved stats.",
            "inputSchema": { "type": "object", "properties": {} }
        }),
        json!({
            "name": "rank_upgrades",
            "description": "Rank upgrades by benefit and cost respecting constraints (resistances, block, life, simple playstyle). Read-only.",
            "inputSchema": { "type": "object", "properties": {
                "budget": { "type": "number" }, "stat": { "type": "string" },
                "constraints": { "type": "object" }, "prices": { "type": "object" },
                "includeNodes": { "type": "boolean" }, "includeItems": { "type": "boolean" }, "includeGems": { "type": "boolean" },
                "limit": { "type": "number" }, "maxPoints": { "type": "number" }
            } }
        }),
        json!({
            "name": "transition_plan",
            "description": "Ordered route from the open build to a saved setup: refunds, levels, items to get/equip, passives and gems.",
            "inputSchema": { "type": "object", "properties": { "target": { "type": "string" } }, "required": ["target"] }
        }),
        json!({
            "name": "build_trade_search",
            "description": "Turn an upgrade target (a slot, item ref or pasted item text) into Path of Exile 2 trade search filters and URL.",
            "inputSchema": { "type": "object", "properties": { "slot": { "type": "string" }, "raw": { "type": "string" }, "item": { "type": "object" }, "league": { "type": "string" }, "maxPrice": { "type": "number" }, "currency": { "type": "string" } } }
        }),
        json!({
            "name": "simulate_listings",
            "description": "Simulate pasted trade listings in a slot on the open build before buying; reports stat changes, constraints and prices.",
            "inputSchema": { "type": "object", "properties": { "slot": { "type": "string" }, "listings": { "description": "Pasted item text, or an array of strings/{text,price}" }, "stat": { "type": "string" }, "constraints": { "type": "object" }, "budget": { "type": "number" } }, "required": ["listings"] }
        }),
        json!({
            "name": "crafting_help",
            "description": "Read an actual item (slot, item id or pasted text) and explain useful crafting steps, possible rune/affix outcomes and when buying makes more sense.",
            "inputSchema": { "type": "object", "properties": { "slot": { "type": "string" }, "item": { "type": "object" }, "raw": { "type": "string" }, "stat": { "type": "string" } } }
        }),
        json!({
            "name": "get_combat_settings",
            "description": "Get the shared combat profile (mapping, boss, uber or custom overrides) and the build's uptimes used by all rankings.",
            "inputSchema": { "type": "object", "properties": {} }
        }),
        json!({
            "name": "compare_builds",
            "description": "Compare the open build against poe.ninja/pobb.in/Maxroll links or build codes under the same settings and show what causes the gap.",
            "inputSchema": { "type": "object", "properties": { "references": { "type": "array", "items": { "type": "string" } }, "stat": { "type": "string" } }, "required": ["references"] }
        }),
    ]
}

pub fn start(shared: Arc<Shared>) {
    let listener = match TcpListener::bind("127.0.0.1:0") {
        Ok(listener) => listener,
        Err(error) => {
            eprintln!("path-of-slop: the assistant server couldn't start: {error}");
            return;
        }
    };
    let port = match listener.local_addr() {
        Ok(address) => address.port(),
        Err(_) => return,
    };
    PORT.store(port, Ordering::SeqCst);
    if let Err(error) = thread::Builder::new().name("assistant-http".to_string()).spawn(move || {
        for stream in listener.incoming().flatten() {
            let shared = shared.clone();
            let _ = thread::Builder::new().name("assistant-request".to_string()).spawn(move || {
                let _ = handle(stream, &shared);
            });
        }
    }) {
        PORT.store(0, Ordering::SeqCst);
        eprintln!("path-of-slop: the assistant server couldn't start: {error}");
    }
}

pub fn info() -> Value {
    let port = PORT.load(Ordering::SeqCst);
    let tools: Vec<Value> = tool_definitions().into_iter().map(|tool| tool["name"].clone()).collect();
    if port == 0 {
        json!({ "running": false, "port": null, "url": null, "mcp": null, "tools": tools })
    } else {
        json!({
            "running": true,
            "port": port,
            "url": format!("http://127.0.0.1:{port}"),
            "mcp": format!("http://127.0.0.1:{port}/mcp"),
            "build": format!("http://127.0.0.1:{port}/build"),
            "experiment": format!("http://127.0.0.1:{port}/experiment"),
            "tools": tools,
        })
    }
}

fn build_info(shared: &Shared, include: Option<&[String]>) -> Result<Value, String> {
    let wants = |name: &str| include.map_or(true, |list| list.iter().any(|entry| entry == name));
    let mut out = Map::new();
    if wants("summary") {
        out.insert("summary".into(), shared.build_request(&json!({ "cmd": "summary" })).map_err(|e| e.to_string())?["summary"].clone());
    }
    if wants("sheet") {
        out.insert("sheet".into(), shared.build_request(&json!({ "cmd": "sheet" })).map_err(|e| e.to_string())?["sheet"].clone());
    }
    if wants("tree") {
        out.insert("treeState".into(), shared.build_request(&json!({ "cmd": "tree.state" })).map_err(|e| e.to_string())?["state"].clone());
    }
    if wants("checks") {
        out.insert("checks".into(), shared.build_request(&json!({ "cmd": "planner.checks" })).map_err(|e| e.to_string())?);
    }
    if wants("setups") {
        out.insert("setups".into(), shared.build_request(&json!({ "cmd": "setups.list" })).map_err(|e| e.to_string())?);
    }
    out.insert("name".into(), shared.build_request(&json!({ "cmd": "summary" })).map_err(|e| e.to_string())?["summary"]["name"].clone());
    Ok(Value::Object(out))
}

fn numeric_delta(before: &Value, after: &Value) -> Value {
    let mut delta = Map::new();
    if let (Some(a), Some(b)) = (before.get("stats").and_then(Value::as_object), after.get("stats").and_then(Value::as_object)) {
        for key in a.keys().chain(b.keys()) {
            let from = a.get(key).and_then(Value::as_f64).unwrap_or(0.0);
            let to = b.get(key).and_then(Value::as_f64).unwrap_or(0.0);
            if (to - from).abs() > 1e-9 {
                delta.insert(key.clone(), json!(to - from));
            }
        }
    }
    Value::Object(delta)
}

fn character_target(shared: &Shared, args: &Value) -> Result<(String, String), String> {
    let name = args.get("name").and_then(Value::as_str).map(str::trim).filter(|value| !value.is_empty());
    let realm = args.get("realm").and_then(Value::as_str).map(str::trim).filter(|value| !value.is_empty());
    if let Some(name) = name {
        return Ok((name.to_string(), realm.unwrap_or("poe2").to_string()));
    }
    let info = shared.build_request(&json!({ "cmd": "character.info" })).ok();
    let linked = info.as_ref().and_then(|value| value["name"].as_str()).filter(|value| !value.is_empty());
    let Some(name) = linked else {
        return Err("the open build isn't linked to a character: pass its name (and realm, if not poe2)".to_string());
    };
    let realm = realm
        .or_else(|| info.as_ref().and_then(|value| value["realm"].as_str()).filter(|value| !value.is_empty()))
        .unwrap_or("poe2");
    Ok((name.to_string(), realm.to_string()))
}

/// The latest character from GGG's read-only API: its name, realm and character object.
fn fetch_character(shared: &Shared, args: &Value) -> Result<(String, String, Value), String> {
    let (name, realm) = character_target(shared, args)?;
    let response = crate::character::fetch(shared, &name, &realm).map_err(|error| error.to_string())?;
    let character = response.get("character").cloned().unwrap_or(response);
    Ok((name, realm, character))
}

fn pull_character(shared: &Shared, args: &Value) -> Result<Value, String> {
    let (name, realm, character) = fetch_character(shared, args)?;
    let answer_name = character.get("name").and_then(Value::as_str).unwrap_or(&name).to_string();
    let answer_realm = character.get("realm").and_then(Value::as_str).unwrap_or(&realm).to_string();
    let league = character.get("league").cloned().unwrap_or(Value::Null);
    let class = character.get("class").cloned().unwrap_or(Value::Null);
    let level = character.get("level").cloned().unwrap_or(Value::Null);
    Ok(json!({
        "name": answer_name,
        "realm": answer_realm,
        "league": league,
        "class": class,
        "level": level,
        "character": character,
    }))
}

/// Engine requests an experiment may run on the scratch engine. File-backed commands (`load`, `save`,
/// `buildfile`, `items.shared`/`share`/`unshare`, `gameart.*`) and the PoB UI (`screen.frame`) are left out.
const EXPERIMENT_COMMANDS: &[&str] = &[
    "ping", "summary", "sheet", "sheet.state", "tree", "tree.state", "tree.spec", "tree.alloc", "tree.dealloc",
    "tree.preview", "tree.undo", "tree.redo", "undo", "redo",
    "skills.main", "skills.part", "skills.setGem", "skills.gem", "skills.removeGem", "skills.group", "skills.newGroup",
    "skills.deleteGroup", "skills.deleteAll", "skills.options", "config.set",
    "gems.catalog", "gems.candidates", "gems.run", "gems.tooltip", "gems.compare",
    "items.list", "items.catalog", "items.db", "items.power", "items.tooltip", "items.add", "items.equip",
    "items.activate", "items.weaponSet", "items.delete", "items.sort", "items.bench", "items.keep",
    "build.new", "build.classes", "build.class", "build.ascendancy", "build.level",
    "power.plan", "power.run", "power.stats",
    "parts.export", "parts.apply", "setups.list", "setups.save", "setups.apply", "setups.delete",
    "planner.checks", "planner.upgrades", "planner.transition", "trade.build", "trade.simulate", "craft.help",
    "combat.get", "combat.set", "uptime.set", "uptime.plan", "uptime.run", "uptime.combine",
    "character.info", "character.apply", "links.match", "gc", "mem",
];

fn check_experiment_operation(operation: &Value) -> Result<(), String> {
    if !operation.is_object() {
        return Err("each operation is a JSON object with cmd".to_string());
    }
    let cmd = operation.get("cmd").and_then(Value::as_str).ok_or_else(|| "each operation needs a 'cmd' string".to_string())?;
    if !EXPERIMENT_COMMANDS.contains(&cmd) {
        return Err(format!("operation '{cmd}' isn't allowed in an experiment"));
    }
    Ok(())
}

fn experiment(shared: &Shared, args: &Value) -> Result<Value, String> {
    let operations = args["operations"].as_array().or_else(|| args["commands"].as_array()).ok_or_else(|| "experiment needs 'operations', a list of engine requests".to_string())?;
    for operation in operations {
        check_experiment_operation(operation)?;
    }
    let include = args["include"].as_array().map(|list| list.iter().filter_map(|v| v.as_str().map(str::to_string)).collect::<Vec<_>>()).unwrap_or_default();
    let character = match args.get("character") {
        None | Some(Value::Null) | Some(Value::Bool(false)) => None,
        Some(Value::Bool(true)) => Some(fetch_character(shared, &json!({}))?),
        Some(spec @ Value::Object(_)) => Some(fetch_character(shared, spec)?),
        Some(_) => return Err("'character' must be an object with optional name and realm".to_string()),
    };
    let from_character = character.is_some();
    let character_meta = character.as_ref().map(|(name, realm, char)| json!({
        "name": char.get("name").and_then(Value::as_str).unwrap_or(name),
        "realm": char.get("realm").and_then(Value::as_str).unwrap_or(realm),
        "class": char.get("class").cloned().unwrap_or(Value::Null),
        "level": char.get("level").cloned().unwrap_or(Value::Null),
    }));
    let xml = if from_character { None } else { Some(shared.open_xml().map_err(|e| e.to_string())?) };
    shared
        .with_scratch(|pool| {
            match &xml {
                Some(xml) => {
                    pool.load_build(xml, "Open build")?;
                }
                None => {
                    let empty = pool.request(0, &json!({ "cmd": "build.new" }))?;
                    let empty_xml = empty["xml"].as_str().ok_or_else(|| pob_engine::Error::new("the engine answered without the new build's XML"))?;
                    pool.load_build(empty_xml, "Character")?;
                }
            }
            if let Some((_, realm, char)) = &character {
                pool.request(0, &json!({
                    "cmd": "character.apply",
                    "character": char,
                    "preserve": false,
                    "meta": { "realm": realm, "league": char.get("league").and_then(Value::as_str) },
                }))?;
            }
            let before = pool.request(0, &json!({ "cmd": "summary" }))?["summary"].clone();
            let mut results = Vec::new();
            for operation in operations {
                let answer = pool.request(0, operation)?;
                results.push(answer);
            }
            let after = pool.request(0, &json!({ "cmd": "summary" }))?["summary"].clone();
            let mut answer = json!({
                "source": if from_character { "character" } else { "open" },
                "before": { "stats": before["stats"], "summary": before },
                "after": { "stats": after["stats"], "summary": after },
                "delta": numeric_delta(&before, &after),
                "results": results,
            });
            if let Some(meta) = character_meta {
                answer["character"] = meta;
            }
            if include.iter().any(|name| name == "sheet") {
                answer["sheet"] = pool.request(0, &json!({ "cmd": "sheet" }))?["sheet"].clone();
            }
            if include.iter().any(|name| name == "tree") {
                answer["treeState"] = pool.request(0, &json!({ "cmd": "tree.state" }))?["state"].clone();
            }
            if include.iter().any(|name| name == "checks") {
                answer["checks"] = pool.request(0, &json!({ "cmd": "planner.checks" }))?;
            }
            Ok(answer)
        })
        .map_err(|e| e.to_string())
}

fn engine_tool(shared: &Shared, cmd: &str, args: &Value) -> Result<Value, String> {
    let mut request = match args {
        Value::Object(fields) => fields.clone(),
        _ => Map::new(),
    };
    request.remove("cmd");
    request.insert("cmd".into(), json!(cmd));
    shared.build_request(&Value::Object(request)).map_err(|e| e.to_string())
}

fn call_tool(shared: &Shared, name: &str, args: &Value) -> Result<Value, String> {
    match name {
        "get_open_build" => {
            let include = args["include"].as_array().map(|list| list.iter().filter_map(|v| v.as_str().map(str::to_string)).collect::<Vec<_>>());
            build_info(shared, include.as_deref())
        }
        "pull_character" => pull_character(shared, args),
        "experiment" => experiment(shared, args),
        "get_checks" => engine_tool(shared, "planner.checks", args),
        "list_setups" => engine_tool(shared, "setups.list", args),
        "rank_upgrades" => engine_tool(shared, "planner.upgrades", args),
        "transition_plan" => engine_tool(shared, "planner.transition", args),
        "build_trade_search" => engine_tool(shared, "trade.build", args),
        "simulate_listings" => engine_tool(shared, "trade.simulate", args),
        "crafting_help" => engine_tool(shared, "craft.help", args),
        "get_combat_settings" => engine_tool(shared, "combat.get", args),
        "compare_builds" => {
            let references: Vec<String> = args["references"].as_array().into_iter().flatten().filter_map(|v| v.as_str().map(str::to_string)).collect();
            compare::compare(shared, &references, args["stat"].as_str()).map_err(|e| e.to_string())
        }
        other => Err(format!("unknown tool '{other}'")),
    }
}

fn mcp(shared: &Shared, request: &Value) -> (Option<Value>, bool) {
    let id = request.get("id").cloned();
    let method = request["method"].as_str().unwrap_or("");
    let result = match method {
        "initialize" => Ok(json!({
            "protocolVersion": request["params"]["protocolVersion"].as_str().unwrap_or("2025-03-26"),
            "capabilities": { "tools": {} },
            "serverInfo": { "name": "path-of-slop", "version": env!("CARGO_PKG_VERSION") },
        })),
        "notifications/initialized" | "notifications/cancelled" => return (None, true),
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({ "tools": tool_definitions() })),
        "tools/call" => {
            let name = request["params"]["name"].as_str().unwrap_or("");
            let args = &request["params"]["arguments"];
            match call_tool(shared, name, args) {
                Ok(value) => Ok(json!({
                    "content": [{ "type": "text", "text": serde_json::to_string(&value).unwrap_or_else(|_| "{}".to_string()) }],
                    "isError": false,
                })),
                Err(error) => Ok(json!({
                    "content": [{ "type": "text", "text": error }],
                    "isError": true,
                })),
            }
        }
        other => Err(format!("unknown method '{other}'")),
    };
    let response = match result {
        Ok(result) => json!({ "jsonrpc": "2.0", "id": id.unwrap_or(Value::Null), "result": result }),
        Err(error) => json!({ "jsonrpc": "2.0", "id": id.unwrap_or(Value::Null), "error": { "code": -32601, "message": error } }),
    };
    (Some(response), false)
}

fn read_request(stream: &mut TcpStream) -> std::io::Result<(String, String, Vec<u8>)> {
    let mut buffer = Vec::new();
    let mut chunk = [0u8; 4096];
    let header_end = loop {
        let read = stream.read(&mut chunk)?;
        if read == 0 {
            return Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "connection closed"));
        }
        buffer.extend_from_slice(&chunk[..read]);
        if let Some(at) = buffer.windows(4).position(|window| window == b"\r\n\r\n") {
            break at;
        }
        if buffer.len() > 1024 * 1024 {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "request headers too large"));
        }
    };
    let head = String::from_utf8_lossy(&buffer[..header_end]).into_owned();
    let mut lines = head.lines();
    let first = lines.next().unwrap_or("");
    let mut parts = first.split_whitespace();
    let method = parts.next().unwrap_or("GET").to_string();
    let path = parts.next().unwrap_or("/").to_string();
    let mut length = 0usize;
    let mut expect_continue = false;
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            let value = value.trim();
            if name.eq_ignore_ascii_case("content-length") {
                length = value.parse().map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidData, "invalid Content-Length"))?;
            }
            if name.eq_ignore_ascii_case("expect") && value.eq_ignore_ascii_case("100-continue") {
                expect_continue = true;
            }
        }
    }
    if length > MAX_BODY {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "request body too large"));
    }
    if expect_continue {
        stream.write_all(b"HTTP/1.1 100 Continue\r\n\r\n")?;
        stream.flush()?;
    }
    let body_start = header_end + 4;
    let mut body = buffer[body_start..].to_vec();
    while body.len() < length {
        let read = stream.read(&mut chunk)?;
        if read == 0 {
            break;
        }
        body.extend_from_slice(&chunk[..read]);
    }
    body.truncate(length);
    Ok((method, path, body))
}

fn respond(stream: &mut TcpStream, status: u16, body: &str) -> std::io::Result<()> {
    let reason = match status {
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        500 => "Internal Server Error",
        _ => "OK",
    };
    let response = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    stream.write_all(response.as_bytes())?;
    stream.flush()
}

fn handle(mut stream: TcpStream, shared: &Shared) -> std::io::Result<()> {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(120)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(30)));
    let (method, full_path, body) = match read_request(&mut stream) {
        Ok(request) => request,
        Err(error) => return respond(&mut stream, 400, &json!({ "ok": false, "error": error.to_string() }).to_string()),
    };
    let path = full_path.split('?').next().unwrap_or("/");
    let body_value: Value = if body.is_empty() {
        Value::Null
    } else {
        match serde_json::from_slice(&body) {
            Ok(value) => value,
            Err(error) => return respond(&mut stream, 400, &json!({ "ok": false, "error": format!("invalid JSON body: {error}") }).to_string()),
        }
    };
    match (method.as_str(), path) {
        ("GET", "/health") => respond(&mut stream, 200, &json!({ "ok": true, "engines": shared.status().state }).to_string()),
        ("GET", "/build") => match build_info(shared, None) {
            Ok(value) => respond(&mut stream, 200, &value.to_string()),
            Err(error) => respond(&mut stream, 400, &json!({ "ok": false, "error": error }).to_string()),
        },
        ("GET", "/summary") => match shared.build_request(&json!({ "cmd": "summary" })) {
            Ok(value) => respond(&mut stream, 200, &value.to_string()),
            Err(error) => respond(&mut stream, 400, &json!({ "ok": false, "error": error.to_string() }).to_string()),
        },
        ("POST", "/experiment") => match experiment(shared, &body_value) {
            Ok(value) => respond(&mut stream, 200, &value.to_string()),
            Err(error) => respond(&mut stream, 400, &json!({ "ok": false, "error": error }).to_string()),
        },
        ("POST", "/mcp") | ("GET", "/mcp") => {
            if method == "GET" {
                return respond(&mut stream, 200, &json!({ "name": "path-of-slop", "transport": "http-jsonrpc" }).to_string());
            }
            let (response, accepted) = mcp(shared, &body_value);
            match response {
                Some(value) => respond(&mut stream, 200, &value.to_string()),
                None if accepted => respond(&mut stream, 202, "{}"),
                None => respond(&mut stream, 202, "{}"),
            }
        }
        ("GET", "/") => respond(&mut stream, 200, &info().to_string()),
        ("OPTIONS", _) => respond(&mut stream, 200, "{}"),
        _ => respond(&mut stream, 404, &json!({ "ok": false, "error": "not found" }).to_string()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn experiment_operations_are_limited_to_scratch_safe_commands() {
        assert!(check_experiment_operation(&json!({ "cmd": "tree.alloc", "id": 1 })).is_ok());
        assert!(check_experiment_operation(&json!({ "cmd": "items.equip", "id": 1 })).is_ok());
        assert!(check_experiment_operation(&json!({ "cmd": "load", "file": "/etc/passwd" })).is_err());
        assert!(check_experiment_operation(&json!({ "cmd": "items.share", "file": "/tmp/x" })).is_err());
        assert!(check_experiment_operation(&json!({ "cmd": "gameart.map", "dir": "/tmp" })).is_err());
        assert!(check_experiment_operation(&json!({ "cmd": "not.a.command" })).is_err());
    }
}
