//! Tests for the assistant client and `pob-engine tool`, against a local stub MCP server.

use pob_engine::client::{Client, ClientError};
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::{Command, Output};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

#[derive(Debug, Clone)]
struct Captured {
    method: String,
    path: String,
    headers: Vec<(String, String)>,
    body: Value,
}

impl Captured {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(key, _)| key.eq_ignore_ascii_case(name)).map(|(_, value)| value.as_str())
    }
}

struct Reply {
    status: u16,
    body: Value,
}

fn ok_reply(id: Value, result: Value) -> Reply {
    Reply { status: 200, body: json!({ "jsonrpc": "2.0", "id": id, "result": result }) }
}

fn respond(request: &Value) -> Reply {
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    let method = request["method"].as_str().unwrap_or("");
    match method {
        "initialize" => ok_reply(
            id,
            json!({
                "protocolVersion": request["params"]["protocolVersion"].as_str().unwrap_or("2025-03-26"),
                "capabilities": { "tools": {} },
                "serverInfo": { "name": "path-of-slop-stub", "version": "0" },
            }),
        ),
        "tools/list" => ok_reply(
            id,
            json!({
                "tools": [
                    { "name": "get_market_prices", "description": "prices", "inputSchema": { "type": "object", "properties": {} } },
                    { "name": "list_experiments", "description": "list experiments", "inputSchema": { "type": "object", "properties": {} } },
                    { "name": "present_comparison", "description": "present", "inputSchema": { "type": "object", "properties": {} } },
                    { "name": "apply_changes", "description": "apply", "inputSchema": { "type": "object", "properties": {} } },
                    { "name": "fail_tool", "description": "always fails", "inputSchema": { "type": "object", "properties": {} } },
                    { "name": "rpc_error", "description": "JSON-RPC error", "inputSchema": { "type": "object", "properties": {} } },
                    { "name": "http_error", "description": "HTTP error", "inputSchema": { "type": "object", "properties": {} } },
                ]
            }),
        ),
        "tools/call" => {
            let name = request["params"]["name"].as_str().unwrap_or("");
            let arguments = request["params"]["arguments"].clone();
            match name {
                "fail_tool" => ok_reply(
                    id,
                    json!({ "content": [{ "type": "text", "text": "bad item" }], "isError": true }),
                ),
                "rpc_error" => Reply {
                    status: 200,
                    body: json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "error": { "code": -32601, "message": "unknown method", "data": { "method": "tools/call" } }
                    }),
                },
                "http_error" => Reply { status: 500, body: json!({ "ok": false, "error": "boom" }) },
                _ => {
                    let payload = json!({ "ok": true, "tool": name, "args": arguments });
                    ok_reply(
                        id,
                        json!({ "content": [{ "type": "text", "text": payload.to_string() }], "isError": false }),
                    )
                }
            }
        }
        other => Reply {
            status: 200,
            body: json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": { "code": -32601, "message": format!("unknown method '{other}'") }
            }),
        },
    }
}

fn read_request(stream: &mut TcpStream) -> Captured {
    let mut data = Vec::new();
    let mut chunk = [0u8; 4096];
    let header_end = loop {
        if let Some(position) = data.windows(4).position(|window| window == b"\r\n\r\n") {
            break position;
        }
        let read = stream.read(&mut chunk).expect("read request headers");
        assert!(read > 0, "client closed before request headers");
        data.extend_from_slice(&chunk[..read]);
    };
    let head = String::from_utf8_lossy(&data[..header_end]).into_owned();
    let mut lines = head.split("\r\n");
    let mut first = lines.next().unwrap_or("").split_whitespace();
    let method = first.next().unwrap_or("").to_string();
    let path = first.next().unwrap_or("").to_string();
    let mut headers = Vec::new();
    let mut length = 0usize;
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            let name = name.trim().to_string();
            let value = value.trim().to_string();
            if name.eq_ignore_ascii_case("content-length") {
                length = value.parse().expect("Content-Length");
            }
            headers.push((name, value));
        }
    }
    let body_start = header_end + 4;
    while data.len() < body_start + length {
        let read = stream.read(&mut chunk).expect("read request body");
        assert!(read > 0, "client closed before request body");
        data.extend_from_slice(&chunk[..read]);
    }
    let body = serde_json::from_slice(&data[body_start..body_start + length]).expect("JSON request body");
    Captured { method, path, headers, body }
}

fn write_reply(stream: &mut TcpStream, reply: Reply) {
    let body = serde_json::to_vec(&reply.body).expect("JSON response");
    let reason = match reply.status {
        200 => "OK",
        400 => "Bad Request",
        403 => "Forbidden",
        500 => "Internal Server Error",
        _ => "Unknown",
    };
    let head = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        reply.status,
        reason,
        body.len()
    );
    stream.write_all(head.as_bytes()).expect("write response headers");
    stream.write_all(&body).expect("write response body");
    stream.flush().expect("flush response");
}

fn start_stub(expected: usize) -> (String, u16, Arc<Mutex<Vec<Captured>>>, JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind stub");
    let port = listener.local_addr().expect("stub address").port();
    let requests = Arc::new(Mutex::new(Vec::new()));
    let captured = requests.clone();
    let handle = thread::spawn(move || {
        for _ in 0..expected {
            let (mut stream, _) = listener.accept().expect("accept stub request");
            stream.set_read_timeout(Some(Duration::from_secs(10))).expect("stub read timeout");
            let request = read_request(&mut stream);
            let reply = respond(&request.body);
            captured.lock().expect("captured requests").push(request);
            write_reply(&mut stream, reply);
        }
    });
    (format!("http://127.0.0.1:{port}"), port, requests, handle)
}

fn run_cli(args: &[&str], env_url: Option<&str>) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_pob-engine"));
    command.args(args).env_remove("PATH_OF_SLOP_ASSISTANT_URL");
    if let Some(url) = env_url {
        command.env("PATH_OF_SLOP_ASSISTANT_URL", url);
    }
    command.output().expect("run pob-engine")
}

#[test]
fn client_speaks_jsonrpc_over_http_with_nested_arguments() {
    let (url, port, requests, stub) = start_stub(4);
    let client = Client::new(&url).expect("client URL");
    assert_eq!(client.url(), format!("http://127.0.0.1:{port}/mcp"));

    let initialized = client.initialize().expect("initialize");
    assert_eq!(initialized["protocolVersion"], "2025-03-26");
    assert_eq!(initialized["serverInfo"]["name"], "path-of-slop-stub");

    let tools = client.list_tools().expect("tools/list");
    let names: Vec<&str> = tools.iter().filter_map(|tool| tool["name"].as_str()).collect();
    for expected in ["get_market_prices", "list_experiments", "present_comparison", "apply_changes"] {
        assert!(names.contains(&expected), "missing {expected} in {names:?}");
    }

    let market_args = json!({
        "pasted": "Divine Orb: 5 exalted",
        "data": { "rows": [{ "name": "Divine Orb", "price": { "amount": 1, "currency": "divine" } }] },
        "rates": [{ "from": "exalted", "to": "divine", "rate": 0.01, "source": "pasted" }],
        "maxAge": 3600
    });
    let market = client.call_tool("get_market_prices", &market_args).expect("tools/call");
    assert!(!market.is_error);
    assert_eq!(market.value, Some(json!({ "ok": true, "tool": "get_market_prices", "args": market_args })));

    let listing_args = json!({ "limit": 5, "offset": 0, "filters": { "kind": "compare_snapshots" } });
    let listing = client.call_tool_json("list_experiments", &listing_args).expect("tools/call json");
    assert_eq!(listing, json!({ "ok": true, "tool": "list_experiments", "args": listing_args }));

    let captured = requests.lock().expect("captured requests");
    assert_eq!(captured.len(), 4);
    let expected_host = format!("127.0.0.1:{port}");
    for request in captured.iter() {
        assert_eq!(request.method, "POST");
        assert_eq!(request.path, "/mcp");
        assert_eq!(request.header("content-type"), Some("application/json"));
        assert_eq!(request.header("host"), Some(expected_host.as_str()));
        assert_eq!(request.body["jsonrpc"], "2.0");
    }
    assert_eq!(captured[0].body["id"], 1);
    assert_eq!(captured[0].body["method"], "initialize");
    assert_eq!(captured[0].body["params"]["clientInfo"]["name"], "pob-engine");
    assert_eq!(captured[1].body["id"], 2);
    assert_eq!(captured[1].body["method"], "tools/list");
    assert_eq!(captured[2].body["id"], 3);
    assert_eq!(captured[2].body["method"], "tools/call");
    assert_eq!(captured[2].body["params"]["name"], "get_market_prices");
    assert_eq!(captured[2].body["params"]["arguments"], market_args);
    assert_eq!(captured[3].body["params"]["name"], "list_experiments");
    assert_eq!(captured[3].body["params"]["arguments"], listing_args);
    drop(captured);
    stub.join().expect("stub finished");
}

#[test]
fn client_returns_structured_protocol_http_and_tool_errors() {
    let (url, _, _, stub) = start_stub(4);
    let client = Client::new(&url).expect("client URL");

    assert_eq!(
        client.call_tool("get_market_prices", &json!([1, 2])).unwrap_err(),
        ClientError::Input("tool 'get_market_prices' arguments must be a JSON object".to_string())
    );

    let failed = client.call_tool("fail_tool", &json!({})).expect("tool result");
    assert!(failed.is_error);
    assert_eq!(failed.text, "bad item");
    assert_eq!(failed.value, None);
    assert_eq!(
        client.call_tool_json("fail_tool", &json!({})).unwrap_err(),
        ClientError::Tool { name: "fail_tool".to_string(), message: "bad item".to_string() }
    );

    let rpc = client.call_tool("rpc_error", &json!({})).unwrap_err();
    match rpc {
        ClientError::Rpc { code, message, data } => {
            assert_eq!(code, -32601);
            assert_eq!(message, "unknown method");
            assert_eq!(data, Some(json!({ "method": "tools/call" })));
        }
        other => panic!("expected RPC error, got {other:?}"),
    }

    let http = client.call_tool("http_error", &json!({})).unwrap_err();
    match http {
        ClientError::Http { status, body } => {
            assert_eq!(status, 500);
            assert!(body.contains("boom"), "{body}");
        }
        other => panic!("expected HTTP error, got {other:?}"),
    }

    stub.join().expect("stub finished");
}

#[test]
fn cli_lists_tools_and_round_trips_nested_arguments() {
    let (url, port, requests, stub) = start_stub(6);

    let listed = run_cli(&["tool", "--url", &url, "--list"], None);
    assert!(listed.status.success(), "stdout: {}\nstderr: {}", String::from_utf8_lossy(&listed.stdout), String::from_utf8_lossy(&listed.stderr));
    let list_text = String::from_utf8_lossy(&listed.stdout);
    assert!(list_text.contains("get_market_prices\tprices"), "{list_text}");
    assert!(list_text.contains("list_experiments\tlist experiments"), "{list_text}");

    let listed_json = run_cli(&["tool", "--url", &url, "--list", "--json"], None);
    assert!(listed_json.status.success(), "stderr: {}", String::from_utf8_lossy(&listed_json.stderr));
    let tools: Value = serde_json::from_slice(&listed_json.stdout).expect("tools JSON");
    let tools = tools.as_array().expect("tools array");
    assert!(tools.iter().any(|tool| tool["name"] == "get_market_prices" && tool["inputSchema"]["type"] == "object"));

    let market_args = json!({
        "pasted": "Divine Orb: 5 exalted",
        "rates": [{ "from": "exalted", "to": "divine", "rate": 0.01, "source": "pasted", "depth": 3 }]
    });
    let args_text = serde_json::to_string(&market_args).unwrap();
    let called = run_cli(&["tool", "--url", &url, "get_market_prices", &args_text], None);
    assert!(called.status.success(), "stdout: {}\nstderr: {}", String::from_utf8_lossy(&called.stdout), String::from_utf8_lossy(&called.stderr));
    let output: Value = serde_json::from_slice(&called.stdout).expect("payload JSON");
    assert_eq!(output, json!({ "ok": true, "tool": "get_market_prices", "args": market_args }));

    let captured = requests.lock().expect("captured requests");
    assert_eq!(captured.len(), 6);
    let expected_host = format!("127.0.0.1:{port}");
    assert_eq!(captured[0].body["method"], "initialize");
    assert_eq!(captured[1].body["method"], "tools/list");
    assert_eq!(captured[2].body["method"], "initialize");
    assert_eq!(captured[3].body["method"], "tools/list");
    assert_eq!(captured[4].body["method"], "initialize");
    assert_eq!(captured[5].body["method"], "tools/call");
    assert_eq!(captured[5].body["params"]["name"], "get_market_prices");
    assert_eq!(captured[5].body["params"]["arguments"], market_args);
    for request in captured.iter() {
        assert_eq!(request.method, "POST");
        assert_eq!(request.path, "/mcp");
        assert_eq!(request.header("content-type"), Some("application/json"));
        assert_eq!(request.header("host"), Some(expected_host.as_str()));
    }
    drop(captured);
    stub.join().expect("stub finished");
}

#[test]
fn cli_uses_env_url_and_reports_failures() {
    let (url, _, requests, stub) = start_stub(6);

    // Explicit --url wins over the environment.
    let listed = run_cli(&["tool", "--url", &url, "--list"], Some("http://example.com:9"));
    assert!(listed.status.success(), "stderr: {}", String::from_utf8_lossy(&listed.stderr));
    assert!(String::from_utf8_lossy(&listed.stdout).contains("get_market_prices"));

    // Environment selects the URL when --url is omitted.
    let listed_env = run_cli(&["tool", "--list"], Some(&url));
    assert!(listed_env.status.success(), "stderr: {}", String::from_utf8_lossy(&listed_env.stderr));
    assert!(String::from_utf8_lossy(&listed_env.stdout).contains("list_experiments"));

    let failed = run_cli(&["tool", "--url", &url, "fail_tool"], None);
    assert!(!failed.status.success());
    assert!(String::from_utf8_lossy(&failed.stderr).contains("assistant tool 'fail_tool' failed: bad item"));

    let missing = run_cli(&["tool", "--list"], None);
    assert!(!missing.status.success());
    assert!(String::from_utf8_lossy(&missing.stderr).contains("PATH_OF_SLOP_ASSISTANT_URL"));

    let bad_args = run_cli(&["tool", "--url", "http://127.0.0.1:1", "get_market_prices", "not-json"], None);
    assert!(!bad_args.status.success());
    assert!(String::from_utf8_lossy(&bad_args.stderr).contains("tool arguments aren't JSON"));

    let non_object = run_cli(&["tool", "--url", "http://127.0.0.1:1", "get_market_prices", "[1,2]"], None);
    assert!(!non_object.status.success());
    assert!(String::from_utf8_lossy(&non_object.stderr).contains("tool arguments must be a JSON object"));

    let bad_url = run_cli(&["tool", "--url", "http://example.com:4321", "--list"], None);
    assert!(!bad_url.status.success());
    assert!(String::from_utf8_lossy(&bad_url.stderr).contains("host must be localhost or 127.0.0.1"));

    let captured = requests.lock().expect("captured requests");
    assert_eq!(captured.len(), 6);
    assert_eq!(captured[0].body["method"], "initialize");
    assert_eq!(captured[1].body["method"], "tools/list");
    assert_eq!(captured[2].body["method"], "initialize");
    assert_eq!(captured[3].body["method"], "tools/list");
    assert_eq!(captured[4].body["method"], "initialize");
    assert_eq!(captured[5].body["method"], "tools/call");
    assert_eq!(captured[5].body["params"]["name"], "fail_tool");
    drop(captured);
    stub.join().expect("stub finished");
}
