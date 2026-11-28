// apis-io-mcp-rs: stdio MCP server for the apis.io API catalog.
//
// Why a home-made server rather than the official one: apis.io publishes its
// MCP server as a hosted Streamable HTTP endpoint (https://apis.io/mcp, a Lambda
// behind API Gateway) with 153 tools and 36 prompts, and no source. 153 tools is
// more context than an agent needs for "which API should I use", so this server
// exposes the free REST surface (https://apis.io/api/v1, open, no key) as a
// dozen typed tools, plus two gateways:
//   - apis_request: raw passthrough, so coverage stays exhaustive without
//     tracking every new endpoint;
//   - apis_official_tools / apis_official_call: the official MCP server's full
//     tool set, reachable by name, without loading 153 schemas into the context.
//
// Transport: stdio, newline-delimited JSON-RPC (Hermes spawns the process).
// Optional API key: APIS_IO_API_KEY_FILE (sops) or APIS_IO_API_KEY, sent as
// x-api-key. Without a key the catalog is read on the free tier.
// Writes (only meaningful with a key) need APIS_IO_ALLOW_WRITES=1 AND
// confirm=true on the call; without both the tool returns a dry-run preview.

use serde_json::{json, Map, Value};
use std::io::{self, BufRead, Write};
use std::time::Duration;

const TOOLS_JSON: &str = include_str!("../tools.json");
const DEFAULT_BASE: &str = "https://apis.io/api/v1";
const DEFAULT_MCP_URL: &str = "https://apis.io/mcp";
const UA: &str = "apis-io-mcp-rs/0.1 (hermes-research)";

struct Cfg {
    base: String,
    mcp_url: String,
    key: String,
    allow_writes: bool,
    timeout: u64,
}

fn env_or(k: &str, d: &str) -> String {
    std::env::var(k).unwrap_or_else(|_| d.to_string())
}

fn api_key() -> String {
    let key_file = env_or("APIS_IO_API_KEY_FILE", "");
    if !key_file.is_empty() {
        if let Ok(s) = std::fs::read_to_string(&key_file) {
            let s = s.trim().to_string();
            if !s.is_empty() {
                return s;
            }
        }
    }
    env_or("APIS_IO_API_KEY", "")
}

fn cfg() -> Cfg {
    Cfg {
        base: env_or("APIS_IO_BASE_URL", DEFAULT_BASE)
            .trim_end_matches('/')
            .to_string(),
        mcp_url: env_or("APIS_IO_MCP_URL", DEFAULT_MCP_URL),
        key: api_key(),
        allow_writes: env_or("APIS_IO_ALLOW_WRITES", "0") == "1",
        timeout: env_or("APIS_IO_TIMEOUT", "45").parse::<u64>().unwrap_or(45),
    }
}

fn pct(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => out.push(b as char),
            b' ' => out.push('+'),
            _ => out.push_str(&format!("%{:02X}", b)),
        }
    }
    out
}

fn scalar(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Bool(b) => b.to_string(),
        Value::Number(n) => n.to_string(),
        Value::Null => String::new(),
        Value::Array(a) => a.iter().map(scalar).collect::<Vec<_>>().join(","),
        other => other.to_string(),
    }
}

/// Comma-joined scalar for the array-valued filters (tags, artifact_types,
/// band, industry, region, area, providers), as the REST API expects them.
fn encode_query(q: &[(String, Value)]) -> String {
    let mut parts: Vec<String> = Vec::new();
    for (k, v) in q {
        match v {
            Value::Null => {}
            other => parts.push(format!("{}={}", pct(k), pct(&scalar(other)))),
        }
    }
    parts.join("&")
}

struct Resp {
    status: u16,
    ctype: String,
    body: String,
}

fn http(
    method: &str,
    url: &str,
    body: Option<&Value>,
    extra: &[(&str, String)],
    timeout: u64,
) -> Result<Resp, String> {
    let agent = ureq::AgentBuilder::new()
        .timeout(Duration::from_secs(timeout))
        .user_agent(UA)
        .build();
    let mut req = agent.request(method, url).set("accept", "application/json");
    for (k, v) in extra {
        req = req.set(k, v);
    }
    let sent = match body {
        Some(b) => req
            .set("content-type", "application/json")
            .send_string(&b.to_string()),
        None => req.call(),
    };
    match sent {
        Ok(r) => {
            let status = r.status();
            let ctype = r.content_type().to_string();
            Ok(Resp {
                status,
                ctype,
                body: r.into_string().unwrap_or_default(),
            })
        }
        // A 4xx/5xx is not a transport failure: the API answers with a
        // machine-readable body (402 upgrade_required, 422, ...) that the
        // model must read.
        Err(ureq::Error::Status(code, r)) => {
            let ctype = r.content_type().to_string();
            Ok(Resp {
                status: code,
                ctype,
                body: r.into_string().unwrap_or_default(),
            })
        }
        Err(e) => Err(format!("unreachable: {}", e)),
    }
}

fn as_json(body: &str) -> Value {
    serde_json::from_str(body).unwrap_or_else(|_| {
        Value::String(body.chars().take(4000).collect::<String>())
    })
}

fn extra_headers(c: &Cfg) -> Vec<(&'static str, String)> {
    if c.key.is_empty() {
        Vec::new()
    } else {
        vec![("x-api-key", c.key.clone())]
    }
}

fn api(
    c: &Cfg,
    method: &str,
    path: &str,
    query: &[(String, Value)],
    body: Option<&Value>,
) -> Value {
    let mut url = format!("{}{}", c.base, path);
    let qs = encode_query(query);
    if !qs.is_empty() {
        url.push('?');
        url.push_str(&qs);
    }
    match http(method, &url, body, &extra_headers(c), c.timeout) {
        Ok(r) => json!({"status": r.status, "body": as_json(&r.body)}),
        Err(e) => json!({"status": 0, "error": e}),
    }
}

/// One JSON-RPC request to the official apis.io MCP server (Streamable HTTP,
/// stateless: no session header, verified against the live endpoint).
fn mcp_rpc(c: &Cfg, method: &str, params: Value) -> Result<Value, String> {
    let body = json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params});
    let mut extra: Vec<(&str, String)> =
        vec![("accept", "application/json, text/event-stream".to_string())];
    if !c.key.is_empty() {
        extra.push(("x-api-key", c.key.clone()));
    }
    let r = http("POST", &c.mcp_url, Some(&body), &extra, c.timeout)?;
    if r.status >= 400 {
        return Err(format!("HTTP {}: {}", r.status, r.body.chars().take(500).collect::<String>()));
    }
    let payload = if r.ctype.contains("text/event-stream") {
        r.body
            .lines()
            .filter_map(|l| l.strip_prefix("data:"))
            .last()
            .unwrap_or("")
            .trim()
            .to_string()
    } else {
        r.body.clone()
    };
    let v: Value = serde_json::from_str(&payload).map_err(|e| {
        format!(
            "unreadable JSON-RPC reply ({}): {}",
            e,
            payload.chars().take(300).collect::<String>()
        )
    })?;
    if let Some(err) = v.get("error") {
        return Err(err.to_string());
    }
    Ok(v.get("result").cloned().unwrap_or(Value::Null))
}

fn sarg(a: &Map<String, Value>, k: &str) -> Value {
    a.get(k).cloned().unwrap_or(Value::Null)
}

fn iarg(a: &Map<String, Value>, k: &str, d: i64) -> Value {
    a.get(k).cloned().unwrap_or(json!(d))
}

/// Copy an argument into the query string under its wire name, skipping the
/// nulls and the empty strings (the API rejects neither, but it counts them).
fn push(q: &mut Vec<(String, Value)>, a: &Map<String, Value>, arg: &str, wire: &str) {
    if let Some(v) = a.get(arg) {
        let empty = match v {
            Value::Null => true,
            Value::String(s) => s.is_empty(),
            Value::Array(x) => x.is_empty(),
            _ => false,
        };
        if !empty {
            q.push((wire.to_string(), v.clone()));
        }
    }
}

/// The filter set shared by /search, /providers and /apis.
fn common_filters(q: &mut Vec<(String, Value)>, a: &Map<String, Value>) {
    for (arg, wire) in [
        ("q", "q"),
        ("tags", "tags"),
        ("match", "match"),
        ("providers", "providers"),
        ("artifact_types", "artifact_types"),
        ("band", "band"),
        ("min_score", "min_score"),
        ("industry", "industry"),
        ("region", "region"),
        ("area", "area"),
        ("sort", "sort"),
    ] {
        push(q, a, arg, wire);
    }
}

fn text_result(payload: &Value) -> Value {
    let pretty = env_or("APIS_IO_RS_PRETTY", "0") == "1";
    let text = if pretty {
        serde_json::to_string_pretty(payload).unwrap_or_default()
    } else {
        payload.to_string()
    };
    let status = payload.get("status").and_then(|s| s.as_u64()).unwrap_or(200);
    let is_err = payload.get("error").is_some() || status == 0 || status >= 400;
    json!({"content": [{"type": "text", "text": text}], "isError": is_err})
}

fn dry_run(c: &Cfg, method: &str, path: &str, query: &[(String, Value)], body: &Option<Value>, confirm: bool) -> Value {
    let mut reason = Vec::new();
    if !c.allow_writes {
        reason.push("APIS_IO_ALLOW_WRITES=0: mutating calls are disabled in the MCP server config");
    }
    if !confirm {
        reason.push("pass confirm=true to actually send this request");
    }
    json!({
        "dry_run": true,
        "reason": reason.join("; "),
        "request": {"method": method, "path": path, "query": encode_query(query), "body": body},
    })
}

fn dispatch(c: &Cfg, name: &str, args: &Map<String, Value>) -> Value {
    match name {
        // --- discovery over the REST API --------------------------------
        "apis_io_search" => {
            let mut q: Vec<(String, Value)> = Vec::new();
            common_filters(&mut q, args);
            push(&mut q, args, "return", "return");
            push(&mut q, args, "limit", "limit");
            push(&mut q, args, "page", "page");
            api(c, "GET", "/search", &q, None)
        }
        "find_providers" => {
            let mut q: Vec<(String, Value)> = Vec::new();
            common_filters(&mut q, args);
            push(&mut q, args, "api_tags", "api_tags");
            push(&mut q, args, "country", "country");
            push(&mut q, args, "platform", "platform");
            push(&mut q, args, "page", "page");
            push(&mut q, args, "limit", "limit");
            api(c, "GET", "/providers", &q, None)
        }
        "get_provider" => {
            let slug = scalar(&sarg(args, "slug"));
            if slug.is_empty() {
                return json!({"error": "slug is required (use find_providers or apis_io_search first)"});
            }
            let mut q: Vec<(String, Value)> = Vec::new();
            push(&mut q, args, "view", "view");
            push(&mut q, args, "fields", "fields");
            api(c, "GET", &format!("/providers/{}", pct(&slug)), &q, None)
        }
        "get_provider_artifacts" => {
            let slug = scalar(&sarg(args, "slug"));
            if slug.is_empty() {
                return json!({"error": "slug is required"});
            }
            let mut q: Vec<(String, Value)> = Vec::new();
            push(&mut q, args, "type", "type");
            api(c, "GET", &format!("/providers/{}/artifacts", pct(&slug)), &q, None)
        }
        "get_provider_operations" => {
            let slug = scalar(&sarg(args, "slug"));
            if slug.is_empty() {
                return json!({"error": "slug is required"});
            }
            let mut q: Vec<(String, Value)> = Vec::new();
            for (arg, wire) in [
                ("method", "method"),
                ("api", "api"),
                ("path", "path"),
                ("consequence", "consequence"),
                ("action_class", "action_class"),
                ("q", "q"),
            ] {
                push(&mut q, args, arg, wire);
            }
            q.push(("page".into(), iarg(args, "page", 1)));
            q.push(("limit".into(), iarg(args, "limit", 50)));
            api(c, "GET", &format!("/providers/{}/operations", pct(&slug)), &q, None)
        }
        "find_apis" => {
            let mut q: Vec<(String, Value)> = Vec::new();
            common_filters(&mut q, args);
            push(&mut q, args, "page", "page");
            push(&mut q, args, "limit", "limit");
            api(c, "GET", "/apis", &q, None)
        }
        "get_api" => {
            let aid = scalar(&sarg(args, "aid"));
            if aid.is_empty() {
                return json!({"error": "aid is required, shaped provider:api-slug (e.g. twilio:twilio-accounts-api)"});
            }
            let mut q: Vec<(String, Value)> = Vec::new();
            push(&mut q, args, "artifact_types", "artifact_types");
            push(&mut q, args, "include", "include");
            api(c, "GET", &format!("/apis/{}", pct(&aid)), &q, None)
        }
        "get_openapi" => {
            let aid = scalar(&sarg(args, "aid"));
            if aid.is_empty() {
                return json!({"error": "aid is required"});
            }
            let mut q: Vec<(String, Value)> = Vec::new();
            push(&mut q, args, "include", "include");
            api(c, "GET", &format!("/openapis/{}", pct(&aid)), &q, None)
        }
        "find_tags" => {
            let mut q: Vec<(String, Value)> = Vec::new();
            for (arg, wire) in [
                ("q", "q"),
                ("band", "band"),
                ("min_api_count", "min_api_count"),
                ("sort", "sort"),
            ] {
                push(&mut q, args, arg, wire);
            }
            push(&mut q, args, "page", "page");
            push(&mut q, args, "limit", "limit");
            api(c, "GET", "/tags", &q, None)
        }
        "find_cohorts" => {
            let mut q: Vec<(String, Value)> = Vec::new();
            for (arg, wire) in [
                ("kind", "kind"),
                ("tier", "tier"),
                ("q", "q"),
                ("min_providers", "min_providers"),
            ] {
                push(&mut q, args, arg, wire);
            }
            push(&mut q, args, "page", "page");
            push(&mut q, args, "limit", "limit");
            api(c, "GET", "/cohorts", &q, None)
        }
        "get_cohort" => {
            let kind = scalar(&sarg(args, "kind"));
            let slug = scalar(&sarg(args, "slug"));
            if kind.is_empty() || slug.is_empty() {
                return json!({"error": "kind and slug are required (kind: tag|industry|region|area|vc)"});
            }
            api(c, "GET", &format!("/cohorts/{}/{}", pct(&kind), pct(&slug)), &[], None)
        }

        // --- raw passthrough --------------------------------------------
        "apis_request" => {
            let mut method = scalar(&sarg(args, "method")).to_uppercase();
            if method.is_empty() {
                method = "GET".to_string();
            }
            if !matches!(method.as_str(), "GET" | "POST" | "PUT" | "PATCH" | "DELETE") {
                return json!({"error": format!("unsupported method: {}", method)});
            }
            let mut path = scalar(&sarg(args, "path"));
            if !path.starts_with('/') {
                path.insert(0, '/');
            }
            if path.starts_with("//") {
                return json!({"error": "absolute URLs are not accepted: pass a path relative to /api/v1"});
            }
            let mut q: Vec<(String, Value)> = Vec::new();
            if let Some(Value::Object(m)) = args.get("query") {
                for (k, v) in m {
                    q.push((k.clone(), v.clone()));
                }
            }
            let body = args.get("body").filter(|v| !v.is_null()).cloned();
            let confirm = args.get("confirm").and_then(|v| v.as_bool()).unwrap_or(false);
            if method != "GET" && !(c.allow_writes && confirm) {
                return dry_run(c, &method, &path, &q, &body, confirm);
            }
            api(c, &method, &path, &q, body.as_ref())
        }

        // --- gateway to the official hosted MCP server -------------------
        "apis_official_tools" => {
            let needle = scalar(&sarg(args, "query")).to_lowercase();
            let limit = args.get("limit").and_then(|v| v.as_u64()).unwrap_or(20).min(60) as usize;
            match mcp_rpc(c, "tools/list", json!({})) {
                Ok(res) => {
                    let tools = res.get("tools").and_then(|t| t.as_array()).cloned().unwrap_or_default();
                    let total = tools.len();
                    let matched: Vec<Value> = tools
                        .iter()
                        .filter(|t| {
                            if needle.is_empty() {
                                return true;
                            }
                            let name = t.get("name").and_then(|n| n.as_str()).unwrap_or("").to_lowercase();
                            let desc = t.get("description").and_then(|d| d.as_str()).unwrap_or("").to_lowercase();
                            name.contains(&needle) || desc.contains(&needle)
                        })
                        .take(limit)
                        .map(|t| {
                            let desc = t.get("description").and_then(|d| d.as_str()).unwrap_or("");
                            let desc: String = desc.chars().take(220).collect();
                            json!({"name": t.get("name"), "description": desc})
                        })
                        .collect();
                    json!({
                        "official_mcp": c.mcp_url,
                        "total_tools": total,
                        "matched": matched.len(),
                        "tools": matched,
                        "hint": "call one with apis_official_call {name, arguments}",
                    })
                }
                Err(e) => json!({"status": 0, "error": e}),
            }
        }
        "apis_official_call" => {
            let tool = scalar(&sarg(args, "name"));
            if tool.is_empty() {
                return json!({"error": "name is required (see apis_official_tools)"});
            }
            let arguments = args.get("arguments").cloned().unwrap_or(json!({}));
            match mcp_rpc(c, "tools/call", json!({"name": tool, "arguments": arguments})) {
                Ok(res) => {
                    // Unwrap the official envelope: content[0].text carries the
                    // catalog JSON as a string.
                    let mut body = res.clone();
                    if let Some(arr) = res.get("content").and_then(|v| v.as_array()) {
                        if arr.len() == 1 {
                            if let Some(t) = arr[0].get("text").and_then(|v| v.as_str()) {
                                body = as_json(t);
                            }
                        }
                    }
                    json!({
                        "tool": tool,
                        "body": body,
                        "isError": res.get("isError").cloned().unwrap_or(json!(false)),
                    })
                }
                Err(e) => json!({"status": 0, "error": e}),
            }
        }
        other => json!({"error": format!("unknown tool: {}", other)}),
    }
}

fn main() {
    let c = cfg();
    if c.key.is_empty() {
        eprintln!("apis-io-mcp-rs: no API key (free tier, keyless catalog access)");
    }
    let stdin = io::stdin();
    let mut out = io::stdout().lock();
    for line in stdin.lock().lines() {
        let line = match line {
            Ok(l) => l,
            Err(_) => break,
        };
        if line.trim().is_empty() {
            continue;
        }
        let msg: Value = match serde_json::from_str(&line) {
            Ok(v) => v,
            Err(_) => continue,
        };
        let id = msg.get("id").cloned().unwrap_or(Value::Null);
        let method = msg.get("method").and_then(|m| m.as_str()).unwrap_or("");
        if id.is_null() {
            continue; // notification (notifications/initialized): no reply
        }
        let result = match method {
            "initialize" => json!({
                "protocolVersion": "2025-06-18",
                "capabilities": {"tools": {"listChanged": false}},
                "serverInfo": {"name": "apis-io", "version": "0.1.0-rs"},
                "instructions": "API discovery over the apis.io catalog (43k+ providers, 213k+ APIs): search, resolve, read providers/APIs/artifacts. Start with apis_io_search. apis_request covers the raw REST v1 surface; apis_official_tools/apis_official_call reach the official apis.io MCP server's full tool set.",
            }),
            "tools/list" => {
                let tools: Value = serde_json::from_str(TOOLS_JSON).unwrap_or(json!([]));
                json!({"tools": tools})
            }
            "tools/call" => {
                let p = msg.get("params").cloned().unwrap_or(json!({}));
                let name = p.get("name").and_then(|n| n.as_str()).unwrap_or("");
                let empty = Map::new();
                let args = p.get("arguments").and_then(|a| a.as_object()).unwrap_or(&empty);
                text_result(&dispatch(&c, name, args))
            }
            "ping" => json!({}),
            other => {
                let err = json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32601, "message": format!("unknown method: {}", other)}});
                let _ = writeln!(out, "{}", err);
                let _ = out.flush();
                continue;
            }
        };
        let resp = json!({"jsonrpc": "2.0", "id": id, "result": result});
        let _ = writeln!(out, "{}", resp);
        let _ = out.flush();
    }
}
