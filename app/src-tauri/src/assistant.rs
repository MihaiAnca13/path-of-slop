//! Local assistant access to the open build and the persistent experiment workspace: a small HTTP server on
//! 127.0.0.1.
//!
//! - `GET /build` returns the open build's summary, sheet, tree state, checks and setups (structured JSON, no codes).
//! - `GET /summary` returns the open build's summary.
//! - `POST /experiment` evaluates a list of engine requests on an isolated copy of the open build (or a snapshot or
//!   character baseline), returns before/after/delta, per-operation results and records the experiment.
//! - `POST /cancel` asks running evaluations and long Lua requests to stop cooperatively. WorkControl writes a
//!   per-request cancellation file polled by long Lua loops, so a single request can return partial results.
//! - `POST /mcp` speaks JSON-RPC 2.0 for Model Context Protocol clients (initialize, tools/list, tools/call).
//!
//! Snapshots, experiments, prices, craft outcomes, notes and comparison presentations live in the assistant workspace
//! JSON file (`assistant_state.rs`; `PATH_OF_SLOP_ASSISTANT_STATE` overrides the default user config location).
//! Experiments, comparisons and every analysis tool run on isolated scratch engines or read-only engine requests: the
//! open build is never changed. Only two write tools change the open build, through the ordinary editing commands
//! (broadcast to every engine, with undo): `apply_changes` (which checks snapshot/baseline staleness and can roll back
//! with undo) and `save_setup` (saves a named setup in the build). The server is local only.
//!
//! Work limits: `evaluate_changes` and `evaluate_many` accept `maxOperations`, `maxAlternatives`,
//! `maxDurationMs`/`timeoutMs` and (for `evaluate_many`) `workers` (clamped to the hard caps in `limits` and the
//! available scratch workers). Cancellation is checked between operations/alternatives and cooperatively inside
//! long Lua loops via `cancel_work` or `POST /cancel`; partial handler results carry `cancelled`/`partial`/
//! `stopReason`/coverage counts and restore the build. Truncated and cancelled results keep explicit metadata and
//! skipped operation entries instead of pretending to be complete. `maxDurationMs: 0` disables the timeout.
//! Complete exact evaluations are cached in memory by baseline XML/hash, settings, operations, requested outputs
//! and executing provenance/revision fields (`cached`/`reuse` metadata); cache hits still record experiments. `apply_changes` runs its staleness check, edits, journal cursor tracking,
//! rollback and final read under one session lock; rollback uses explicit `journal.state` cursor deltas (never XML
//! change inference), restores captured combat/uptime settings, reports journal resets and non-restorable saved
//! setups/UI choices in `rollbackErrors` instead of risking an unrelated undo. `applySnapshot` applies the snapshot's
//! parts and does not treat that snapshot as a staleness baseline; an experiment's recorded base still guards
//! staleness when present. Applying a recorded experiment/alternative applies only operations that succeeded in its
//! recorded evaluation and reports skipped ones.
//! Engine answers with `ok=false` or a non-empty top-level `errors` array are operation failures, not successes.
//!
//! Workspace records: `evaluate_changes`, `evaluate_many` and `compare_snapshots` are recorded as experiments with
//! the actual executing artifact identity/provenance (Lua checkout revision/dirty/content digests, host binary
//! manifest digest and unknown status) and app fork revision, keeping baseline provenance separate;
//! `present_comparison` stores a presentation; snapshots are immutable until `release_snapshot`. Auto-recording
//! failures are warnings (`experimentSaved: false`), while explicit snapshot/presentation writes report errors.
//!
//! Local only security: every HTTP request must have a local `Host` (`127.0.0.1` or `localhost`, optional port), a
//! present `Origin` must be a local http/https origin, and a non-empty `POST` body must have an
//! `application/json` Content-Type. Requests without Origin (MCP clients, curl) and GET requests are still allowed.

use crate::assistant_state::{self, BaselineRecord, ComparisonPresentation, CraftOutcomeRecord, ExperimentRecord, NoteRecord, PriceRecord, ProvenanceFields, SnapshotRecord};
use crate::builds;
use crate::compare;
use crate::links;
use crate::provenance::VersionIdentity;
use crate::session::{Session, Shared};
use pob_engine::Pool;
use serde_json::{json, Map, Value};
use std::collections::BTreeSet;
use std::collections::HashSet;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU16, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

static PORT: AtomicU16 = AtomicU16::new(0);
const MAX_BODY: usize = 8 * 1024 * 1024;
const FORK_VERSION: &str = env!("CARGO_PKG_VERSION");
const FORK_REVISION: &str = env!("PATH_OF_SLOP_GIT_REVISION");

/// Work limits: caller-selected limits are clamped to the hard caps and reported in truncation metadata.
const DEFAULT_MAX_ALTERNATIVES: usize = 100;
const HARD_MAX_ALTERNATIVES: usize = 1_000;
const DEFAULT_MAX_OPERATIONS: usize = 500;
const HARD_MAX_OPERATIONS: usize = 5_000;
const DEFAULT_MAX_DURATION_MS: u64 = 300_000;
const HARD_MAX_DURATION_MS: u64 = 3_600_000;

/// Incremented by `cancel_work` / `POST /cancel`. Each evaluation captures the value at its start and stops between
/// operations when it changes, so a stale cancellation never affects a later call.
static CANCEL_GENERATION: AtomicU64 = AtomicU64::new(0);

fn cancel_generation() -> u64 {
    CANCEL_GENERATION.load(Ordering::SeqCst)
}

fn request_cancel() -> u64 {
    CANCEL_GENERATION.fetch_add(1, Ordering::SeqCst) + 1
}

fn snap() -> Value {
    json!({
        "type": "string",
        "description": "Snapshot id from create_snapshot; runs on that stored baseline instead of the open build"
    })
}

fn include_outputs() -> Value {
    json!({
        "type": "array",
        "items": { "type": "string" },
        "description": "Outputs to return: sections (summary, stats, sheet, tree, treeState, checks, combat, uptimes, config, items, skills, parts) and/or metric ids from get_metrics or output field names (for example AverageHit, FireResist, ManaCost, Minion.CombinedDPS); arbitrary metric values are read through metrics.values"
    })
}

fn operations_prop() -> Value {
    json!({
        "type": "array",
        "items": { "type": "object", "description": "An engine request with cmd, e.g. {\"cmd\":\"tree.alloc\",\"id\":123} or {\"cmd\":\"config.set\",\"var\":\"enemyLevel\",\"value\":80}" },
        "description": "Engine operations applied in order on the isolated baseline"
    })
}

fn settings_prop() -> Value {
    json!({
        "type": "object",
        "description": "Optional full experiment settings applied before the baseline is measured: { config?: {var: value} | [requests], combat?: profile, uptimes?: [...], operations?: [engine requests] }. All four fields are accepted; config, combat and uptimes are converted to ordinary config.set, combat.set and uptime.set operations before any extra operations."
    })
}

fn analysis_settings_prop() -> Value {
    json!({
        "type": "object",
        "description": "Optional analysis settings: { config?: {var: value}, combat?: profile, uptimes?: [...] }. Configuration overrides and a combat profile are normalized for the analysis; engine operations are rejected, and tools that do not simulate uptimes reject them explicitly rather than ignoring them.",
        "properties": {
            "config": { "type": "object", "description": "Configuration option overrides as {var: value} pairs" },
            "combat": { "type": "object", "description": "Shared combat profile ({preset, overrides?}) converted to Configuration overrides" },
            "uptimes": { "type": "array", "items": { "type": "object" }, "description": "Build uptimes (rejected by analyses that do not simulate uptimes)" }
        }
    })
}

fn tool(name: &str, description: &str, properties: Value, required: &[&str]) -> Value {
    let mut schema = json!({ "type": "object", "properties": properties });
    if !required.is_empty() {
        schema["required"] = json!(required);
    }
    json!({ "name": name, "description": description, "inputSchema": schema })
}

fn item_selector_props(snapshot: bool) -> Value {
    let mut props = json!({
        "slot": { "type": "string", "description": "Item slot name" },
        "id": { "type": ["string", "number"], "description": "Build item id" },
        "raw": { "type": "string", "description": "Pasted Path of Exile item text" },
        "item": { "type": "object", "description": "Item object from another tool" }
    });
    if snapshot {
        props["snapshot"] = snap();
    }
    props
}

fn merge_props(mut base: Value, extra: Value) -> Value {
    if let (Some(base), Some(extra)) = (base.as_object_mut(), extra.as_object()) {
        for (key, value) in extra {
            base.insert(key.clone(), value.clone());
        }
    }
    base
}

fn budget_prop() -> Value {
    json!({
        "description": "Nonnegative finite budget: a number in the default currency or typed { amount|value, currency|currencyName }. Mixed currencies compare only through observed conversion rates; unknown affordability stays unknown, never over or within budget.",
        "anyOf": [
            { "type": "number", "minimum": 0 },
            {
                "type": "object",
                "properties": {
                    "amount": { "type": "number", "minimum": 0 },
                    "value": { "type": "number", "minimum": 0 },
                    "currency": { "type": "string" },
                    "currencyName": { "type": "string" }
                },
                "anyOf": [{ "required": ["amount"] }, { "required": ["value"] }]
            }
        ]
    })
}

fn prices_prop() -> Value {
    json!({
        "type": "object",
        "additionalProperties": true,
        "description": "Map of candidate/item/material name or id ('id:12') to a price: nonnegative number, numeric string, or typed { amount|value|price, currency?, known?, reason? }. Unknown prices stay unknown; currency/conversion metadata keys (currency, rates/currencyRates/conversions) are accepted. Costs/prices must be finite and nonnegative."
    })
}

fn rates_prop() -> Value {
    json!({
        "description": "Observed currency conversion rates with provenance: list of { from|fromCurrency, to|toCurrency, rate|value, known?, source?, observedAt?, timestamp?, updatedAt?, depth?, league? } records or an object map/source wrapper. Only explicit observed rates convert currencies; incompatible or missing rates leave affordability unknown.",
        "anyOf": [
            { "type": "array", "items": { "type": "object" } },
            { "type": "object" }
        ]
    })
}

fn currency_props() -> Value {
    json!({
        "currency": { "type": "string", "description": "Default currency for scalar prices/costs/budgets" },
        "defaultCurrency": { "type": "string" },
        "priceCurrency": { "type": "string" },
        "pricingCurrency": { "type": "string", "description": "Target currency for price comparison when no budget currency is given" },
        "costCurrency": { "type": "string", "description": "Alias of pricingCurrency" },
        "budgetCurrency": { "type": "string", "description": "Currency for the budget, overriding currency" },
        "baseCurrency": { "type": "string", "description": "Base currency for conversion records" },
        "targetCurrency": { "type": "string", "description": "Currency totals resolve into" },
        "source": { "type": "string", "description": "Price/rate source label" },
        "priceSource": { "type": "string", "description": "Conversion rate source label" },
        "marketSource": { "type": "string", "description": "Alias of source" },
        "observedAt": { "type": ["number", "string"], "description": "Observed rate timestamp" },
        "timestamp": { "type": ["number", "string"] },
        "updatedAt": { "type": ["number", "string"] },
        "depth": { "type": "number", "description": "Conversion path depth" },
        "league": { "type": "string", "description": "League the rates/prices were observed in" },
        "rates": rates_prop(),
        "currencyRates": rates_prop(),
        "conversions": rates_prop(),
        "conversionRates": rates_prop(),
        "observedRates": rates_prop()
    })
}

fn auth_props() -> Value {
    json!({
        "auth": {
            "description": "Authentication selection: 'account'/'poe' (saved Path of Exile login), 'none', or { type: bearer|header|account|none, token?, accessToken?, name?, value?, source? }. Credentials are redacted from diagnostics and never stored in experiments.",
            "anyOf": [{ "type": "string" }, { "type": "object" }]
        },
        "credentials": { "description": "Alias of auth", "anyOf": [{ "type": "string" }, { "type": "object" }] },
        "headers": { "type": "object", "additionalProperties": { "type": "string" }, "description": "Explicit credential headers; values are redacted in output and saved diagnostics" },
        "token": { "type": "string", "description": "Bearer token shorthand (redacted)" },
        "accessToken": { "type": "string", "description": "Bearer token alias (redacted)" },
        "apiKey": { "type": "string", "description": "API key shorthand sent as X-API-Key (redacted)" },
        "useSavedLogin": { "type": "boolean", "description": "Use PoB's saved Path of Exile login when present (default true)" }
    })
}

fn tool_definitions() -> Vec<Value> {
    vec![
        tool("get_open_build", "Inspect the open Path of Building build: summary, skill groups and items (sheet), tree state, checks and saved setups. Read-only.", json!({
            "include": { "type": "array", "items": { "type": "string", "enum": ["summary", "sheet", "tree", "checks", "setups"] } }
        }), &[]),
        tool("get_capabilities", "Compact discovery of assistant/MCP tools (names and summaries, no full schemas by default), executing engine/data provenance (Lua checkout revision, dirty/clean/unknown status with content and artifact digests, unknown reasons and host artifact identity/digest; unknown is never reported as clean), fork and fork revision versions, supported game-data versions, available metrics, data sources, limits, workspace info, write tools and schema access hints. Use get_schema for individual tool input schemas or engine command schemas; pass includeSchemas=true only when the full schema map is explicitly needed.", json!({
            "includeSchemas": { "type": "boolean", "description": "Include the full tool definitions and inputSchema map (large); default false, use get_schema instead." }
        }), &[]),
        tool("get_schema", "Retrieve individual assistant tool input schemas and/or engine command schemas by name without downloading the full schema map in get_capabilities.", json!({
            "tool": { "description": "Assistant tool name or array of names" },
            "tools": { "description": "Alias of tool" },
            "command": { "description": "Engine command name or array of names (e.g. craft.simulate)" },
            "commands": { "description": "Alias of command" },
            "name": { "description": "Single tool or engine command name; resolved against assistant tools first, then engine commands" },
            "includeResponse": { "type": "boolean", "description": "Include engine command response contracts (default true)" }
        }), &[]),
        tool("get_build", "Inspect a build: equipment, skills, passive trees, sets, configuration, selected skill/part, companion equipment and character linkage. Select sections and detail, or inspect a stored snapshot. Read-only.", json!({
            "sections": { "type": "array", "items": { "type": "string" }, "description": "Sections to return, e.g. summary, equipment, skills, trees, sets, configuration, selectedSkill, companion, character, stats, parts" },
            "detail": { "type": "string", "enum": ["summary", "full"], "description": "Summary omits large data; full returns everything requested" },
            "snapshot": snap()
        }), &[]),
        tool("pull_character", "Pull the latest Path of Exile 2 character from GGG's API read-only (equipment, skills, passives and level) without changing the open build. Uses the login saved in PoB's Settings.xml; defaults to the open build's linked character.", json!({
            "name": { "type": "string", "description": "Character name; omit to use the open build's linked character" },
            "realm": { "type": "string", "description": "Realm: poe2 (default), pc, sony or xbox" }
        }), &[]),
        tool("get_checks", "Structured warnings, unsupported mechanics, unmet requirements and affected sources for the open build or a snapshot. Read-only.", json!({
            "snapshot": snap()
        }), &[]),
        tool("search_game_data", "Search skills, supports, passives, uniques, bases, runes and modifiers. Returns stable ids, properties, applicability and source version.", json!({
            "query": { "type": "string" }, "categories": { "type": "array", "items": { "type": "string" } },
            "limit": { "type": "number" }, "snapshot": snap()
        }), &["query"]),
        tool("get_metrics", "Discover measurements available for this build and skill, including labels, units, kind (average_hit, rate, total_damage, pool, resistance, attribute, time, cost, recovery, other) and availability. Values are for the build's main skill in the currently configured state (not an average across combat/uptime states); an Average Damage mode skill reports CombinedDPS as damage per use and metrics.list warnings explain it. Read-only.", json!({
            "skill": { "type": "string" }, "scope": { "type": "string", "enum": ["all", "offense", "defense", "resources"] }, "snapshot": snap()
        }), &[]),
        tool("explain_stat", "Retrieve PoB's calculation breakdown, contributing sources, conditions, caps and rounding for a selected metric. detail='summary' limits sources/stages; default full. Supported=false and a reason are returned when PoB has no structured exposure.", json!({
            "stat": { "type": "string" },
            "source": {
                "type": "object",
                "description": "Optional drill-down source filter",
                "properties": { "slot": { "type": "string" }, "item": {}, "gem": {}, "passive": {}, "group": {} }
            },
            "detail": { "type": "string", "enum": ["summary", "full"], "description": "summary limits breakdown sources/stages; full is the default" },
            "snapshot": snap()
        }), &["stat"]),
        tool("get_combat_settings", "Get the shared combat profile (mapping, boss, uber or custom overrides), configuration assumptions and the build's uptimes.", json!({ "snapshot": snap() }), &[]),
        tool("experiment", "Run engine operations (such as tree.alloc, items.equip, skills.setGem or config.set) on an isolated copy of the open build, a stored snapshot or a freshly pulled character and return the summary before and after. Nothing changes in the open build. Accepts full settings (config/combat/uptimes/operations), arbitrary metric ids from get_metrics or output field names via metrics.values, work limits (maxOperations, maxDurationMs/timeoutMs) and cooperative cancellation (partial/cancelled/stopReason/coverage metadata); exact complete results report cache reuse (cached/reuse). This is an alias of evaluate_changes.", json!({
            "operations": operations_prop(),
            "stat": { "type": "string" },
            "include": include_outputs(), "outputs": include_outputs(),
            "metrics": { "type": "array", "items": { "type": "string" }, "description": "Metric ids from get_metrics or output field names; values are read through metrics.values" },
            "character": { "type": "object", "description": "Base the experiment on a fresh API pull of this character instead of the open build; {} uses the open build's linked character.", "properties": { "name": { "type": "string" }, "realm": { "type": "string" } } },
            "snapshot": snap(),
            "settings": settings_prop(),
            "returnSnapshot": { "description": "true or a snapshot name: save the resulting build as a new reusable snapshot when the evaluation succeeds", "type": ["boolean", "string"] },
            "saveAs": { "type": "string" }, "note": { "type": "string" }, "notes": { "type": "string" },
            "maxOperations": { "type": "number" }, "maxDurationMs": { "type": "number" }, "timeoutMs": { "type": "number" },
            "workers": { "type": "number", "description": "Accepted for compatibility; experiments are sequential (use evaluate_many for parallel alternatives)" }
        }), &["operations"]),
        tool("create_snapshot", "Capture an immutable reusable baseline from the open build (default), a character API pull, supplied XML, build parts applied to a base, a build reference/link/code, or by cloning a snapshot. Read-only for the open build.", json!({
            "source": { "type": "string", "enum": ["open", "character", "xml", "parts", "reference", "snapshot"], "description": "Optional explicit source; inferred from supplied fields when omitted" },
            "xml": { "type": "string", "description": "Path of Building XML to store" },
            "parts": { "type": "object", "description": "Build parts to apply to a base (the open build unless base/snapshot is given)" },
            "base": { "type": "string", "description": "Snapshot id used as the base when applying parts" },
            "which": { "type": "array", "items": { "type": "string" }, "description": "Parts to apply when source is parts (default all: tree, items, skills, config, level, uptimes, combat)" },
            "snapshot": { "type": "string", "description": "Snapshot id to clone, or to use as the base with parts" },
            "snapshotId": { "type": "string", "description": "Alias of snapshot" },
            "reference": { "type": "string", "description": "Build code, XML or poe.ninja/pobb.in/Maxroll link" },
            "character": { "description": "true/{} for the linked character, or { name, realm }", "type": ["object", "boolean"] },
            "name": { "type": "string" }, "note": { "type": "string" },
            "metadata": { "type": "object" }, "includeXml": { "type": "boolean" },
            "id": { "type": "string", "description": "Optional snapshot id; generated when omitted" }
        }), &[]),
        tool("evaluate_changes", "Apply an arbitrary ordered sequence of allowed engine operations to a snapshot, the open build or a character pull in an isolated scratch engine, after optional full settings (config, combat, uptimes, operations). Returns before/after/delta, per-operation results and errors (semantic ok=false or errors are failures that stop and skip later operations), warnings, selected sections and arbitrary metric ids from get_metrics or output field names (read through metrics.values), truncation/cancellation metadata (partial/cancelled/stopReason/coverage and skipped operations), executing-versus-baseline versions/provenance, cache reuse (cached/reuse) for exact repeated evaluations and optionally a resulting snapshot. Records the experiment with the scratch engine's actual versions in the workspace. Read-only for the open build.", json!({
            "operations": operations_prop(),
            "snapshot": snap(),
            "character": { "type": "object", "description": "Base on a fresh API pull of this character; {} uses the open build's linked character", "properties": { "name": { "type": "string" }, "realm": { "type": "string" } } },
            "settings": settings_prop(),
            "include": include_outputs(), "outputs": include_outputs(),
            "metrics": { "type": "array", "items": { "type": "string" }, "description": "Metric ids from get_metrics or output field names (same as include outputs); values are read through metrics.values" },
            "stat": { "type": "string" },
            "returnSnapshot": { "description": "true or a snapshot name: save the resulting build as a new reusable snapshot when the evaluation succeeds", "type": ["boolean", "string"] },
            "saveAs": { "type": "string", "description": "Name for the resulting snapshot; implies returnSnapshot" },
            "note": { "type": "string" }, "notes": { "type": "string" },
            "maxOperations": { "type": "number" }, "maxDurationMs": { "type": "number" }, "timeoutMs": { "type": "number" },
            "workers": { "type": "number", "description": "Accepted for compatibility; evaluate_changes is one sequential experiment (use evaluate_many to split alternatives across worker engines)" }
        }), &[]),
        tool("evaluate_many", "Evaluate independent alternatives against one common snapshot (or open/character baseline) in one call. Each alternative gets its own id, operations, full settings (config/combat/uptimes/operations), outputs and arbitrary metric ids from get_metrics or output field names; the baseline is reloaded before each alternative so failures and semantic errors are isolated and sequences keep their order. Supports maxAlternatives, maxOperations, maxDurationMs/timeoutMs and workers (independent scratch engines, default 1, clamped to the hard cap and available worker engines; falls back to one worker when maxOperations can truncate; results keep serial order and isolation). Cancellation is cooperative inside long Lua loops; results report partial/cancelled/stopReason/coverage counts, skipped operations and baseline-versus-executing versions, with cache reuse metadata (cached/reuse) for exact complete alternatives. Records the experiment with the scratch engine's actual versions.", json!({
            "snapshot": snap(),
            "character": { "type": "object", "properties": { "name": { "type": "string" }, "realm": { "type": "string" } } },
            "alternatives": {
                "type": "array",
                "items": {
                    "type": "object",
                    "properties": {
                        "id": { "type": "string" },
                        "operations": operations_prop(),
                        "settings": settings_prop(),
                        "include": include_outputs(), "outputs": include_outputs(),
                        "metrics": { "type": "array", "items": { "type": "string" } },
                        "stat": { "type": "string" },
                        "note": { "type": "string" }
                    },
                    "required": ["id", "operations"]
                }
            },
            "maxAlternatives": { "type": "number" }, "maxOperations": { "type": "number" },
            "maxDurationMs": { "type": "number" }, "timeoutMs": { "type": "number" },
            "workers": { "type": "number", "description": "Independent worker engines in the scratch pool to split alternatives across (default 1, clamped to available worker engines/limits); results keep serial order and isolation" },
            "note": { "type": "string" }
        }), &["alternatives"]),
        tool("compare_snapshots", "Compare stored snapshots and/or imported references (links, build codes or XML) as complete builds: summaries, authoritative selected metric values from metrics.values (including non-summary and nested outputs, with metric units/definitions, deltas and scenario), part diffs, settings differences and optional checks. Settings alignment reports settingsAligned only when parts.apply succeeded without semantic errors. Uses isolated scratch engines, retains the exact baseline and target XML for reproducibility, and records the executing scratch engine versions; a reference that cannot be resolved is reported clearly per target.", json!({
            "base": { "type": "string", "description": "Snapshot id or reference used as the baseline; defaults to the first snapshot or the open build" },
            "snapshots": { "type": "array", "items": { "type": "string" }, "description": "Snapshot ids to compare against the baseline" },
            "references": { "type": "array", "items": { "type": "string" }, "description": "Build links, build codes or XML" },
            "metrics": { "type": "array", "items": { "type": "string" } }, "stat": { "type": "string" },
            "include": { "type": "array", "items": { "type": "string" }, "description": "Optional extra details: parts, items, tree, skills, config, level, uptimes, combat, checks" },
            "alignSettings": { "type": "boolean", "description": "Apply the baseline's config, uptimes and combat profile to each target (default true); differences are always shown" }
        }), &[]),
        tool("rank_candidates", "Calculate and optionally sort supplied or catalogued nodes, gems and items by a caller-selected measurement. Constraints are checked per combat/uptime state; constraintAggregation chooses all states (default), weighted average or any state, and per-state stateConstraints values/failures remain visible even when aggregation hides a loss. Supports typed prices/budgets { amount, currency }, observed conversion rates (currencyRates/rates/conversions) with affordability/unknown distinctions, scenario/coverage metadata and warnings. Unsorted rows stay available and unsupported combinations are reported in warnings.", merge_props(json!({
            "kind": { "type": "string", "enum": ["node", "gem", "item"] },
            "candidates": { "type": "array", "description": "Node ids, gem ids or object candidates ({ raw | db+name | id | item, slot?, cost? })" },
            "metric": { "type": "string" }, "stat": { "type": "string", "description": "Alias of metric" },
            "sort": { "type": "boolean" }, "limit": { "type": "number" }, "snapshot": snap(),
            "group": { "description": "Skill group index or 'new' for gems" },
            "slot": { "description": "Item slot name or gem slot index", "type": ["string", "number"] },
            "level": { "description": "Gem level: max, character, current or a number" },
            "measure": { "type": "string", "enum": ["main", "group"] },
            "gemKind": { "type": "string", "description": "Socket kind override for gems: active or support" },
            "socketKind": { "type": "string", "description": "Alias of gemKind" },
            "prices": prices_prop(),
            "constraints": { "type": "object", "description": "Resistance/defence/playstyle constraints (including min<Stat> keys); constraints.aggregation is an alias of constraintAggregation" },
            "constraintAggregation": { "type": "string", "enum": ["all", "average", "any"], "description": "How multiple combat/uptime states satisfy constraints: all (default, every state must pass), average (weighted average) or any (at least one state passes)" },
            "budget": budget_prop(),
            "maxPoints": { "type": "number", "description": "Maximum passive points for node candidates" },
            "maxDepth": { "type": "number", "description": "Maximum node distance for node candidates" },
            "cluster": { "type": "boolean", "description": "Cluster node candidates for node ranking" },
            "db": { "type": "string", "description": "Catalog for item candidates when candidates are omitted (unique default)" },
            "names": { "type": "array", "items": { "type": "string" }, "description": "Item names for catalogue ranking" },
            "search": { "type": "string", "description": "Filter catalogue item names" }
        }), currency_props()), &["kind"]),
        tool("list_setups", "List saved whole-build setups (current, cheap upgrade, goal...) with their saved stats.", json!({ "snapshot": snap() }), &[]),
        tool("save_setup", "Write path: save the open build (or copy an existing setup with `from`) as a named whole-build setup inside the build, through the ordinary editing command.", json!({
            "name": { "type": "string" }, "from": { "type": "string", "description": "Existing setup name to copy" }
        }), &["name"]),
        tool("apply_changes", "Write path: apply operations, full settings, a saved setup, a stored snapshot's parts (applySnapshot), a recorded experiment or an evaluate_many alternative to the open build through ordinary broadcast editing commands with undo. Runs the whole transaction under one session lock: checks staleness against the exact baseline identity (distinguishing parts parentage from the evaluated baseline), refuses stale baselines unless allowStale or force is set, edits in order, tracks engine journal.state cursor deltas and edit sequence/epoch identities per step across eviction, folding and resets, and rolls back explicitly. For a recorded experiment/alternative only operations and settings successfully evaluated in its recorded results are applied; failed, skipped or truncated ones are listed in skipped with reasons and not applied. When rollbackOnError is requested, restoration support is checked before mutating; a journal checkpoint restores exact visible state, active sets, settings, setup metadata, and preexisting undo and redo histories, verified across the pool engines. Returns applied operations, per-operation evaluated/skipped/undoable flags and errors, top-level skipped, nonUndoableApplied, evaluatedOperations/skippedOperations counts, final summary/state and rollback status.", json!({
            "operations": operations_prop(),
            "setup": { "type": "string", "description": "Saved setup name to apply (alias setupName/savedSetup)" },
            "experiment": { "type": "string", "description": "Experiment id whose operations/settings to apply" },
            "alternative": { "type": "string", "description": "Alternative id inside a recorded evaluate_many experiment" },
            "snapshot": { "type": "string", "description": "Snapshot id used as the staleness baseline (with applySnapshot: true it is the build to apply instead of a staleness baseline)" },
            "snapshotId": { "type": "string", "description": "Alias of snapshot" },
            "applySnapshot": { "type": "boolean", "description": "Apply the snapshot's build parts to the open build" },
            "which": { "type": "array", "items": { "type": "string" }, "description": "Parts to apply with applySnapshot (default all)" },
            "settings": settings_prop(),
            "allowStale": { "type": "boolean" }, "force": { "type": "boolean" },
            "rollbackOnError": { "type": "boolean" },
            "include": include_outputs()
        }), &[]),
        tool("inspect_item", "Identify an item's actual affixes, groups, tiers, roll ranges, occupied prefixes/suffixes, item level, special flags, sockets, enchant lines/allocated notables and legal capacity. Returns ambiguous matches explicitly; uncertainty is separate from proven illegality (provenInvalid) and reachability requires a stated startingState/initialState (reachable/reachableKnown/reachability, transitions count). Reports modifiable=false for corrupted/mirrored/sanctified items and status validity/reasons. Read-only.", merge_props(item_selector_props(true), json!({
            "text": { "type": "string", "description": "Alias of raw item text" },
            "startingState": { "type": "string", "enum": ["fresh", "fresh_base", "owned", "current", "item", "as_is"], "description": "Reachability starting state: fresh base or the owned item itself" },
            "initialState": { "description": "Alias of startingState: state name, raw item text or observed item reference", "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "from": { "type": "string", "description": "Alias of startingState" }
        })), &[]),
        tool("get_crafting_actions", "Discover crafting operations applicable to an item with eligibility rules, required materials, outcome rules, ruleStatus (verified/partially_verified/modeled/hypothetical/unsupported), evidence and missingEvidence, plus ruleCoverage and explicitly named unsupported actions. Verified deterministic operations include quality target edits, rune socketing and Anoint (TreeData/1_0 recipes + LiquidEmotions); spawn-weight affix probabilities are a model, not verified game odds; essence operations are hypothetical experiments mapped from data and are labelled as such. Supports startingState/initialState.", merge_props(item_selector_props(true), json!({
            "text": { "type": "string", "description": "Alias of raw item text" },
            "startingState": { "type": "string", "enum": ["fresh", "fresh_base", "owned", "current", "item", "as_is"], "description": "Reachability starting state" },
            "initialState": { "description": "Alias of startingState: state name, raw item text or observed item reference", "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "from": { "type": "string", "description": "Alias of startingState" }
        })), &[]),
        tool("simulate_craft", "Apply one named crafting operation to an isolated item, enumerating outcomes or sampling them. Deterministic quality/rune outcomes report probabilitiesKnown=true; add-affix probabilities come from a spawn-weight model and are not verified game currency odds. Reports ruleStatus/evidence/missingEvidence, probabilityBasis/model flags, omittedOutcomes, samplingError, ruleCoverage and named unsupported actions; essence actions are hypothetical experiments. Supports startingState and typed action costs.", json!({
            "slot": { "type": "string" }, "id": { "type": ["string", "number"] }, "raw": { "type": "string" }, "text": { "type": "string" }, "item": { "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "action": { "type": ["string", "object"], "description": "Action id or { id|action|kind|name, side?, rune?, socket?, essence?, node?/notable?/nodeId?, enchantSlot?, quality?, targetQuality?, rolls?, samples?, seed?, maxOutcomes?, cost?, currency?, material? }" },
            "options": { "type": "object", "description": "Action options: { rune?, socket?, side?, essence?, node?/notable?, enchantSlot?, quality?, targetQuality?, rolls?, samples?, seed?, maxOutcomes? }" },
            "maxOutcomes": { "type": "number" }, "side": { "type": "string", "enum": ["Prefix", "Suffix"] },
            "rune": { "type": "string" }, "runeName": { "type": "string" },
            "socket": { "type": "number" }, "socketIndex": { "type": "number" },
            "quality": { "type": "number" }, "targetQuality": { "type": "number" },
            "rolls": { "description": "'mid'/'min'/'max', numeric roll or roll map" },
            "samples": { "type": "number" }, "seed": { "type": "number" },
            "essence": { "type": "string", "description": "Hypothetical essence experiment name/id (unverified game rule)" },
            "essenceName": { "type": "string" },
            "startingState": { "type": "string", "enum": ["fresh", "fresh_base", "owned", "current", "item", "as_is"] },
            "snapshot": snap()
        }), &["action"]),
        tool("evaluate_crafting_plan", "Evaluate a caller-supplied sequence of crafting actions (steps/action plan), including material consumption, reset/base costs, typed prices/budgets with currency and observed conversion rates, target success probability and bounds, cost percentiles/statistics, omitted outcomes, sampling error, loss risks and effects on the build. Supports startingState/initialState and continuing from an observed item text/state. spawn-weight affix model probabilities are not verified game odds; reports probabilityBasis/model flags, ruleCoverage, hypothetical essence limits and warnings when probabilities are unknown. Returns costKnown and withinBudget null when unknown, currency, probabilityBounds, costStatistics, omittedOutcomes, samplingError, attempts.spendDistribution and resaleEstimates (separate from material cost).", merge_props(merge_props(json!({
            "slot": { "type": "string" }, "id": { "type": ["string", "number"] }, "raw": { "type": "string" }, "text": { "type": "string" }, "item": { "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "plan": { "type": ["array", "object"], "description": "Sequence of crafting steps/actions, a single action or { steps?, action?, id?, ... }" },
            "steps": { "type": "array", "items": { "type": "object" }, "description": "Alias of plan steps" },
            "action": { "description": "Single action id or action object" },
            "target": {}, "successCondition": { "description": "Alias of target" },
            "budget": budget_prop(), "prices": prices_prop(),
            "stat": { "type": "string" }, "runs": { "type": "number" }, "maxAttempts": { "type": "number" },
            "options": { "type": "object" }, "maxSpendStates": { "type": "number" },
            "startingState": { "type": "string", "enum": ["fresh", "fresh_base", "owned", "current", "item", "as_is"] },
            "initialState": { "description": "Starting state name, raw item text or observed item reference", "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "from": { "type": "string" }, "observed": { "description": "Observed/confirmed item state or raw text to continue planning from", "anyOf": [{ "type": "string" }, { "type": "object" }] },
        }), json!({
            "side": { "type": "string", "enum": ["Prefix", "Suffix"] }, "rune": { "type": "string" }, "socket": { "type": "number" },
            "quality": { "type": "number" }, "targetQuality": { "type": "number" },
            "rolls": {}, "samples": { "type": "number" }, "seed": { "type": "number" }, "maxOutcomes": { "type": "number" },
            "essence": { "type": "string", "description": "Hypothetical essence experiment name/id (unverified)" }, "essenceName": { "type": "string" },
            "node": { "type": "string", "description": "Notable node name/id for verified anoint action" }, "notable": { "type": "string" },
            "nodeId": { "type": "string" }, "notableName": { "type": "string" },
            "enchantSlot": { "type": "number" }, "anointSlot": { "type": "number" },
            "baseCost": { "description": "Base cost: number or { amount, currency }" },
            "resetCost": { "description": "Reset cost: number or { amount, currency }" },
            "baseCostCurrency": { "type": "string" }, "resetCostCurrency": { "type": "string" },
            "salvage": { "description": "Salvage estimate: number or { amount, currency }" },
            "resale": { "description": "Resale estimate: number or { amount, currency }" },
            "salvagePrice": {}, "resalePrice": {},
            "maxDurationMs": { "type": "number" }, "timeoutMs": { "type": "number" },
            "snapshot": snap()
        })), currency_props()), &["plan"]),
        tool("quote_crafting_route", "Lightweight caller-driven crafting quote for a caller-supplied route/steps: validates each step's legality/support with reasons/evidence, prices bases/currencies/omens/materials with typed prices and observed conversion rates, reports one-attempt cost and the total cost of the caller-specified attempts (attempts/retries, default 1), compares total attempt cost against a caller-supplied buy/buyPrice only when currencies are comparable (otherwise comparable=false and cheaper=null with reasons), and evaluates caller-supplied outcome items through PoB in the target slot with values/deltas/status. No success probabilities, expected cost per success, percentiles, spend distributions or expected-success estimates are reported; unknown prices or unknown material quantities stay unknown (costKnown=false with unknownReasons); N attempts only cost N attempts and guarantee no outcome; no automatic route search, policy search or prescribed workflow.", merge_props(merge_props(item_selector_props(false), json!({
            "text": { "type": "string", "description": "Alias of raw item text" },
            "item": { "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "base": { "anyOf": [{ "type": "string" }, { "type": "object" }], "description": "Fresh base selector: base name or { name|base|baseName, rarity?, itemLevel?, quality? }" },
            "baseName": { "type": "string" }, "baseType": { "type": "string" },
            "rarity": { "type": "string", "enum": ["NORMAL", "MAGIC", "RARE"] },
            "itemLevel": { "type": "number" }, "baseQuality": { "type": "number" },
            "startingState": { "type": "string", "enum": ["fresh", "fresh_base", "owned", "current", "item", "as_is"] },
            "initialState": { "description": "Starting state name, raw item text or observed item reference", "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "from": { "type": "string" },
            "observed": { "description": "Observed/confirmed item state or raw text", "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "route": { "type": ["array", "object"], "description": "Caller-supplied route: array of action steps, a single action, or { steps, basePrice?, prices?, attempts?, options? }" },
            "steps": { "type": "array", "items": { "type": "object" }, "description": "Alias of route steps" },
            "prices": prices_prop(), "basePrice": {}, "baseCost": {}, "baseItemCost": {},
            "attempts": { "type": "number", "minimum": 1, "description": "Number of attempts priced (default 1); alias retries" },
            "retries": { "type": "number", "minimum": 1, "description": "Alias of attempts: total attempts priced" },
            "buy": {}, "buyPrice": {}, "buyCost": {},
            "outcomes": { "type": "array", "description": "Caller-supplied possible outcome items (raw text or item references) evaluated through PoB in the target slot" },
            "stat": { "type": "string", "description": "Calculated stat for outcome evaluation, default CombinedDPS" },
            "metric": { "type": "string", "description": "Alias of stat" }
        })), merge_props(json!({
            "options": { "type": "object" }, "side": { "type": "string", "enum": ["Prefix", "Suffix"] },
            "rune": { "type": "string" }, "runeName": { "type": "string" }, "socket": { "type": "number" },
            "quality": { "type": "number" }, "targetQuality": { "type": "number" },
            "essence": { "type": "string" }, "essenceName": { "type": "string" },
            "node": { "type": "string" }, "nodeId": { "type": "string" }, "notable": { "type": "string" },
            "notableId": { "type": "string" }, "notableName": { "type": "string" },
            "allocates": { "type": "string" }, "enchantSlot": { "type": "number" }, "anointSlot": { "type": "number" },
            "rolls": {}, "samples": { "type": "number" }, "seed": { "type": "number" }, "maxOutcomes": { "type": "number" },
            "material": {}, "snapshot": snap()
        }), currency_props())), &[]),
        tool("build_trade_query", "Turn explicit criteria, a similar item or build-derived stat weights into inspectable, editable Path of Exile 2 trade filters and URL. Supports criteria (league/status/name/type/category/rarity/ilvl/defences/stats/price), similar modes (all/any/weighted), statWeights, filterEdits and query ids. Does not perform live searches.", json!({
            "slot": { "type": "string" }, "raw": { "type": "string" }, "text": { "type": "string" }, "item": { "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "league": { "type": "string" }, "maxPrice": { "type": "number" }, "currency": { "type": "string" },
            "criteria": { "type": "object", "description": "Explicit filters: { league?, status?, name?, type?, category?, rarity?, foulborn?, ilvl?/ilvlMin/ilvlMax, includeDefences?, defences?, stats?, price?, filters? }" },
            "similar": { "description": "Similar-item mode: all/any/weighted object (match/mode, exact, minMatches, statWeights, includeDefences, minWeight), false or true" },
            "statWeights": { "description": "Caller-supplied or build-derived stat weights (stat id to weight map or list)" },
            "filterEdits": { "description": "Edits to derived filters by 1-based index or trade stat id (array or object)" },
            "status": { "type": "string", "enum": ["online", "securable", "available", "any"], "description": "Trade listing status" },
            "exact": { "type": "boolean", "description": "Require exact modifier matches" },
            "includeDefences": { "type": "boolean", "description": "Include item armour/evasion/energy shield/ward filters" },
            "baseType": { "type": "boolean", "description": "Use the item's base type as the trade type filter" },
            "rarity": { "type": ["string", "boolean"], "description": "Rarity filter option or false to omit" },
            "filters": { "type": "object", "description": "Raw trade API filter sections merged over generated filters" },
            "queryId": { "type": "string" },
            "snapshot": snap()
        }), &[]),
        tool("search_trade", "Submit a chosen trade search with pagination, persisted rate-limit state and structured errors (status, retryAfter/retryAt, rateLimit, redacted auth summary, provider/league/url). Returns query ids, result references and pagination; authentication uses explicit headers/token/apiKey or PoB's saved login (redacted; never saved; expired saved tokens refresh and rotate back into Settings.xml when a refresh token is present). Pasted/cached/injected responses remain usable offline.", merge_props(json!({
            "query": { "type": "object", "description": "Trade query object (from build_trade_query) or full { query, sort } body" },
            "sort": { "type": "object" }, "league": { "type": "string" }, "realm": { "type": "string" },
            "page": { "type": "number" }, "pageSize": { "type": "number" }, "limit": { "type": "number" },
            "baseUrl": { "type": "string" }, "base_url": { "type": "string" },
            "pasted": {}, "cache": {}, "responses": { "type": "array" }, "response": {}, "http": {}
        }), auth_props()), &[]),
        tool("fetch_listings", "Retrieve actual listings (item properties, prices, currencies, availability and listing links) for query ids/result ids or by running a query first. Supports startIndex resumable pagination (pagination.resume/nextRequest, partial rows with structured error/retry/rate-limit metadata, rate limits coordinated across calls and persisted across restarts), observed orderbook depth (orderbook.levels and per-row depth = fetched listings at the same price/currency), redacted auth summaries and cached/pasted/injected responses for offline use. Authentication uses explicit headers/token/apiKey or PoB's saved login (OAuth refresh/rotation supported).", merge_props(json!({
            "queryId": { "type": "string" }, "searchId": { "type": "string" }, "id": { "type": "string" },
            "resultIds": { "type": "array", "items": { "type": "string" } },
            "ids": { "type": "array", "items": { "type": "string" } },
            "result": { "type": "array", "items": { "type": "string" } },
            "results": { "type": "array", "items": { "type": "string" }, "description": "Alias of resultIds" },
            "query": { "type": "object", "description": "Trade query to search first when queryId/resultIds are omitted" },
            "page": { "type": "number" }, "pageSize": { "type": "number" }, "limit": { "type": "number" }, "maxListings": { "type": "number" },
            "startIndex": { "type": "number", "description": "Result index to resume from (resumable pagination)" },
            "baseUrl": { "type": "string" }, "base_url": { "type": "string" }, "realm": { "type": "string" },
            "cache": {}, "pasted": {}, "responses": { "type": "array" }, "response": {}, "http": {},
            "league": { "type": "string" }
        }), auth_props()), &[]),
        tool("simulate_listings", "Calculate pasted or fetched trade listings in a slot on the open build or a snapshot before buying; reports stat changes, prices and per-state constraint results. `listings` accepts pasted item text, an array of strings or {text, price} entries, or fetch_listings rows/wrappers (including price objects {amount, currency, known} and trade API result entries). Constraints use constraintAggregation (all default/average/any; constraints.aggregation is an alias) and return stateConstraints with per-state values and failures even when aggregation hides them. Typed prices/budgets convert only with observed currencyRates/rates/conversions; reports affordability/affordabilityKnown, budgetComparison, priceConversion, convertedPrice, currency and valueAggregation. withinBudget is absent/null when price or affordability is unknown, never treated as within budget.", merge_props(json!({
            "slot": { "type": "string" }, "listings": { "description": "Pasted listing text, an array of strings or listing objects ({text|raw, item?, listing?, price?: {amount, currency, known?}}), or fetch_listings rows/wrappers (result entries, {rows:[...]}, {result:[...]})" },
            "rows": { "description": "Alias of listings: fetch_listings rows or listing entries" },
            "stat": { "type": "string" },
            "constraints": { "type": "object", "description": "Resistance/defence/playstyle constraints; constraints.aggregation selects state aggregation" },
            "constraintAggregation": { "type": "string", "enum": ["all", "average", "any"], "description": "Per-state constraint aggregation: all (default, every state must pass), average (weighted average) or any" },
            "budget": budget_prop(),
            "maxDurationMs": { "type": "number" }, "timeoutMs": { "type": "number" },
            "snapshot": snap()
        }), currency_props()), &[]),
        tool("get_market_prices", "Retrieve prices, currency conversions and observed rates from pasted/cached/live market data, with source/provider, league, timestamp, age, freshness, depth and observed conversion provenance. Unknown/unavailable prices stay unknown; conversions require an explicit observed rate. Live HTTP uses the league-aware poe.ninja exchange adapter when priceSource/provider is poe.ninja (requires league, optional game poe1/poe2, type/category, verifyLeague/checkLeague default true) or its legacy currencyoverview/itemoverview feeds (endpoint/apiPath or source poe.ninja:currencyoverview), plus generic sourceUrl; structured errors keep status/retry/rate-limit and redacted auth, and saved OAuth tokens refresh/rotate when possible. Pasted/cached offline data remains fully usable; credentials are redacted.", merge_props(json!({
            "items": { "description": "Optional item/base name filter (array or string); absent items are reported missing" },
            "currency": { "type": "string", "description": "Optional price-currency filter" },
            "pasted": { "description": "Pasted price text, object or array" },
            "data": { "description": "Pasted/cached price data: array, object with prices/rows/items/records, or text" },
            "prices": { "description": "Alias of data" },
            "records": { "description": "Alias of data" },
            "cache": { "description": "Cached market data or injected HTTP responses/search/fetch cache" },
            "live": { "type": ["boolean", "object"], "description": "true or { url?, source?, provider?, headers?, auth?, useSavedLogin? } to fetch live data" },
            "sourceUrl": { "type": "string", "description": "URL for generic live data; {league} is substituted" },
            "url": { "type": "string", "description": "Alias of sourceUrl" },
            "baseUrl": { "type": "string", "description": "Alias of sourceUrl or adapter base URL" },
            "source": { "type": "string", "description": "Source label or 'poe.ninja' adapter selector" },
            "priceSource": { "type": "string", "description": "Price source/adapter (for example poe.ninja)" },
            "provider": { "type": "string", "description": "Alias of priceSource/provider selector" },
            "game": { "type": "string", "description": "poe.ninja game: poe1 or poe2 (default poe2)" },
            "type": { "type": "string", "description": "poe.ninja exchange category/type such as Currency, Runes, Essences" },
            "category": { "type": "string", "description": "Alias of type" },
            "verifyLeague": { "type": "boolean", "description": "Verify the league against poe.ninja's active league list before fetching (default true)" },
            "endpoint": { "type": "string", "description": "poe.ninja endpoint override: exchange (default), currencyoverview or itemoverview (or a path starting with /)" },
            "apiPath": { "type": "string", "description": "Alias of endpoint" },
            "legacy": { "type": "boolean", "description": "Use the legacy poe.ninja currencyoverview endpoint when true" },
            "checkLeague": { "type": "boolean", "description": "Alias of verifyLeague" },
            "rates": rates_prop(),
            "currencyRates": rates_prop(),
            "conversions": rates_prop(),
            "baseCurrency": { "type": "string" },
            "convertTo": { "type": "string", "description": "Target currency for explicit conversion using observed rates" },
            "targetCurrency": { "type": "string" }, "to": { "type": "string" },
            "maxAge": { "type": "number", "description": "Maximum age in seconds before a price/rate is considered stale" },
            "maxAgeSeconds": { "type": "number" },
            "depth": { "type": "number" }, "league": { "type": "string" },
            "responses": { "type": "array" }, "response": {}, "http": {}
        }), auth_props()), &[]),
        tool("get_owned_resources", "Inspect supplied inventory/stash snapshots, spare items and crafting materials; items from the open build plus explicit imports and GGG shared items when the default Settings.xml exists. Returns sources/limits; unknown currency counts stay unknown (never valued or summed) and no live account/stash connection is attempted.", json!({
            "items": { "description": "Raw item texts or item objects" }, "stash": { "description": "Stash snapshot object" },
            "inventory": { "description": "Inventory snapshot object" }, "currency": { "description": "Currency counts map or objects ({ amount, known? })" },
            "sharedItems": { "type": "array", "description": "Supplied shared item texts/objects" },
            "sharedFile": { "type": "string", "description": "Explicit PoB Settings.xml path; otherwise injected only when the default Settings.xml exists" }
        }), &[]),
        tool("measure_sensitivity", "Sample exact PoB calculations across a range of a supported property (attack speed, gem level, accuracy, resistance, cooldown recovery, etc.) with optional analysis settings (config/combat/uptimes; engine operations are rejected). Calculates on the build using the shared combat profile and build uptimes per the analysis contract, labels hypothetical injection as such, and reports scenario/assumptions/coverage, metricMetadata, warnings, hypothetical and partial/cancelled/stopReason/timedOut when interrupted. Supports maxDurationMs/timeoutMs cooperative cancellation.", json!({
            "stat": { "type": "string" }, "property": { "type": "string" },
            "operation": { "description": "Property/var shorthand or { property?, kind?, var?, mod?, rawTemplate?, baseRaw?, baseItem?, group?, slot?, settings? }", "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "var": { "type": "string" }, "mod": { "type": "string" }, "rawTemplate": { "type": "string" }, "baseRaw": { "type": "string" },
            "baseItem": { "type": "object" }, "group": { "type": "number" },
            "slot": { "type": ["string", "number"] },
            "values": { "type": "array", "items": { "anyOf": [{ "type": "number" }, { "type": "string" }] }, "description": "Sample values to evaluate" },
            "settings": analysis_settings_prop(),
            "maxDurationMs": { "type": "number" }, "timeoutMs": { "type": "number" },
            "snapshot": snap()
        }), &["values"]),
        tool("find_breakpoints", "Find bracketed breakpoints and discontinuities in a sensitivity curve, with samples and method (not exact thresholds). Uses optional analysis settings (config/combat/uptimes; operations and unsupported uptime simulation are rejected) and reports scenario/assumptions/coverage, metricMetadata, warnings, hypothetical and partial/cancelled/stopReason/timedOut when interrupted. Supports maxDurationMs/timeoutMs cooperative cancellation.", json!({
            "stat": { "type": "string" }, "property": { "type": "string" },
            "operation": { "description": "Property/var shorthand or structured operation descriptor", "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "var": { "type": "string" }, "mod": { "type": "string" }, "rawTemplate": { "type": "string" }, "baseRaw": { "type": "string" },
            "baseItem": { "type": "object" }, "group": { "type": "number" }, "slot": { "type": ["string", "number"] },
            "values": { "type": "array", "items": { "anyOf": [{ "type": "number" }, { "type": "string" }] }, "description": "Sample values" },
            "settings": analysis_settings_prop(),
            "minDelta": { "type": "number" }, "tolerance": { "type": "number" }, "minChange": { "type": "number" },
            "maxDurationMs": { "type": "number" }, "timeoutMs": { "type": "number" },
            "snapshot": snap()
        }), &["values"]),
        tool("search_changes", "Search combinations of caller-selected items, gems, passives, settings and crafting outcomes. Returns evaluated packages with replayable operations/replay block and engineOperations (apply-allowlisted commands), metrics/deltas, legality/requirements reports (base/slot, item level, affix capacity, attribute/resource requirements), lostStats/lostCurrentStats/gainedStats/statChanges, typed cost/currency/costKnown/conditional/withinBudget (null when unknown)/constraintSatisfied/constraintReasons, tradeoffs, actual scope/evaluated/examined/truncation and warnings. Accepts supplied raw/owned/listing/crafting-outcome items and coordinates item/tree/gem/config changes; candidate generation and repair choice stay with the caller. Constraints are checked per state (constraintAggregation all/average/any; constraints.aggregation alias) and requireConstraints drops failing packages when constraints are supplied. Supports settings, typed prices/budgets and observed currencyRates/rates/conversions; unknown or mixed-currency costs stay conditional/unknown.", merge_props(json!({
            "candidates": { "type": "object", "description": "Pools: { items?, gems?, nodes?, settings?, crafting? }" },
            "locked": { "description": "Locked categories: array of names or map name to boolean" },
            "pointLimit": { "type": "number" },
            "budget": budget_prop(), "prices": prices_prop(),
            "objectives": { "anyOf": [{ "type": "string" }, { "type": "array", "items": {} }], "description": "Objective metric ids or { stat|id|name|label } descriptors; default CombinedDPS" },
            "stat": { "type": "string", "description": "Single objective alias" },
            "constraints": { "type": "object", "description": "Resistance/defence/playstyle constraints; constraints.aggregation selects state aggregation" },
            "constraintAggregation": { "type": "string", "enum": ["all", "average", "any"] },
            "requireConstraints": { "type": "boolean", "description": "Drop packages that fail constraints instead of returning them with constraintSatisfied=false" },
            "limit": { "type": "number" }, "settings": analysis_settings_prop(),
            "maxEvaluations": { "type": "number" }, "maxExamined": { "type": "number" }, "maxOperations": { "type": "number" },
            "maxDurationMs": { "type": "number" }, "timeoutMs": { "type": "number" },
            "snapshot": snap()
        }), currency_props()), &[]),
        tool("get_craft_transitions", "Inspect supported crafting item states and operations as transitions, with coverage (including per-distribution truncation/remainingProbability semantics), omitted actions and named unsupported actions. Supports startingState/initialState/observed continuation and graph limits maxStates/maxDepth(maxSteps)/maxTransitions/maxOutcomes/maxRuneChoices. Reports status uncertainty separately from proven illegality, modifiable and reachability from the stated initial state.", merge_props(item_selector_props(true), json!({
            "text": { "type": "string", "description": "Alias of raw item text" },
            "startingState": { "type": "string", "enum": ["fresh", "fresh_base", "owned", "current", "item", "as_is"] },
            "initialState": { "description": "Starting state name, raw item text or observed item reference", "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "from": { "type": "string" },
            "observed": { "description": "Observed/confirmed item state or raw text for continuation", "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "maxStates": { "type": "number" }, "maxDepth": { "type": "number" }, "maxSteps": { "type": "number", "description": "Alias of maxDepth" },
            "maxOutcomes": { "type": "number" }, "maxTransitions": { "type": "number" }, "maxRuneChoices": { "type": "number" },
            "maxDurationMs": { "type": "number" }, "timeoutMs": { "type": "number" }
        })), &[]),
        tool("search_crafting_routes", "Explore crafting routes from an owned item or purchased base to acceptable outcomes, including partial coverage and truncation. Reports costKnown and withinBudget null when cost is unknown, currency, probabilityBounds, material consumption, ruleCoverage, resaleEstimates (separate from material cost), conversion provenance and per-distribution omitted probability semantics. Supports startingState/initialState/observed continuation, typed prices/budgets/currency/rates and graph limits maxStates/maxOutcomes/maxTransitions/maxRuneChoices/maxRoutes/maxSteps. Named unsupported actions and unverified currency operations stay explicit; no policy search.", merge_props(json!({
            "slot": { "type": "string" }, "id": { "type": ["string", "number"] }, "raw": { "type": "string" }, "text": { "type": "string" }, "item": { "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "startingState": { "type": "string", "enum": ["fresh", "fresh_base", "owned", "current", "item", "as_is"] },
            "initialState": { "description": "Starting state name, raw item text or observed item reference", "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "from": { "type": "string" },
            "observed": { "description": "Observed/confirmed item state or raw text for continuation", "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "target": {}, "successCondition": {},
            "maxSteps": { "type": "number" }, "budget": budget_prop(), "prices": prices_prop(),
            "maxRoutes": { "type": "number" }, "maxStates": { "type": "number" }, "maxOutcomes": { "type": "number" },
            "maxTransitions": { "type": "number" }, "maxRuneChoices": { "type": "number" },
            "stat": { "type": "string" },
            "salvage": {}, "resale": {}, "salvagePrice": {}, "resalePrice": {},
            "maxDurationMs": { "type": "number" }, "timeoutMs": { "type": "number" },
            "snapshot": snap()
        }), currency_props()), &[]),
        tool("observe_item_change", "Reconcile fresh observed item text (raw, text or listing) with a previous item after a craft; returns updated state/status, changes, observedChanges separated from caller-supplied predicted/predictedChanges (with predictionComparison matches/unmatched/unexpected), uncertain interpretations and missing information. Text reconciliation only; read-only for the open build.", json!({
            "previous": { "anyOf": [{ "type": "string" }, { "type": "object" }], "description": "Previous item raw text or item selector object" },
            "previousRaw": { "type": "string" }, "previousText": { "type": "string" },
            "slot": { "type": "string", "description": "Slot whose current item is the previous item" },
            "raw": { "type": "string", "description": "Fresh observed item text" }, "text": { "type": "string", "description": "Alias of raw" },
            "listing": { "anyOf": [{ "type": "string" }, { "type": "object" }], "description": "Listing text or { raw/text/item, rarity?, name?, title?, base?, baseName?, type? }" },
            "predictedChanges": { "description": "Caller-supplied expected/predicted change(s) to compare with observed changes" },
            "predicted": { "description": "Alias of predictedChanges" },
            "prediction": {}, "expectedChanges": {}, "expected": {},
            "planPrediction": {}, "plan": { "type": "object", "description": "Plan metadata that may carry predictedChanges/prediction/expectedChanges/expected" },
            "snapshot": snap()
        }), &[]),
        tool("simulate_encounter", "Evaluate a caller-defined combo/rotation: duration and supplied action sequence with enemy states, optional analysis settings (config/combat/uptimes; engine operations are rejected), and caller assumptions. Calculates on the build using the shared combat profile and build uptimes, reports scenario/coverage/metricMetadata, timelineValidation, mechanics with evidence/missingEvidence, validated/assumed/unsupported separately, and approximationLimits. Keeps approximate timeline/totals separate from executableTimeline/executableTotals/executableActions/failedActions using supported occupancy, cooldowns/storedUses charges, resource use/recovery, Glory generation/requirements, heavy-stun buildup/windows (PoB HeavyStunBuildupAvg/EnemyStunDuration and conditionEnemyHeavyStunned recalculation), trigger order and enemy rarity; reports triggerEvents/heavyStun/glory/execution state. Failed/unavailable actions are excluded from executable results; unsupported mechanics and caller multipliers stay unvalidated. Supports maxDurationMs/timeoutMs cooperative cancellation.", json!({
            "duration": { "type": "number" },
            "actions": { "type": "array", "items": { "type": "object", "description": "Action: { skill, group?, slot?, at?, until?, duration?, count?, uses?/casts?/attacks?, hits?, cooldown?, storedUses?/charges?, occupancy?, ramp?/rampSeconds?, impactDelay?, atIsImpact?, triggeredBy?, trigger?, heavyStun?, gloryGained?/glory?, requiresGlory?, ignoreGloryRequirement?, enemyRarity?, enemyStunDuration?, allowOverlap?, multiplier?, hitMultiplier?, assumptions? }" } },
            "enemy": { "type": "object", "description": "Enemy settings/options: { settings?, rarity? (normal/magic/rare/unique/boss), monsterPower? }" }, "assumptions": {},
            "incomingHits": { "type": "array", "items": { "type": "object" } },
            "resources": { "type": "object", "description": "{ life?, mana?, energyShield?, glory?, maxGlory?, monsterPower? }" },
            "initialGlory": { "type": "number" }, "glory": { "type": "number" }, "maxGlory": { "type": "number" },
            "enemyRarity": { "type": "string", "description": "Enemy rarity for trigger validation (e.g. rare/unique); default unknown" },
            "enemyStunDuration": { "type": "number", "description": "Caller override for heavy-stun window seconds; otherwise PoB EnemyStunDuration output" },
            "monsterPower": { "type": "number", "description": "Monster Power for Glory generation; defaults to build monsterPower option or PoB unique-enemy default 20" },
            "settings": analysis_settings_prop(), "step": { "type": "number" }, "maxSegments": { "type": "number" },
            "executionStep": { "type": "number", "description": "Time grid step for executable timeline evaluation" },
            "maxDurationMs": { "type": "number" }, "timeoutMs": { "type": "number" },
            "snapshot": snap()
        }), &["duration", "actions"]),
        tool("evaluate_uncertainty", "Evaluate supplied candidates or operations over basic uncertain numeric/config inputs (discrete values, ranges or uniform/discrete/constant distributions), returning outcome distributions, weighted percentiles, crossover conditions and coverage metadata. Deterministic sampling uses seed; unsupported distribution kinds are rejected.", json!({
            "inputs": {
                "type": "array",
                "description": "Uncertain inputs; at least one required",
                "items": {
                    "type": "object",
                    "description": "One uncertain input with a value source",
                    "properties": {
                        "name": { "type": "string" }, "var": { "type": "string" }, "property": { "type": "string" },
                        "template": { "type": "string" }, "line": { "type": "string" },
                        "values": { "type": "array", "items": {} },
                        "range": { "anyOf": [{ "type": "object" }, { "type": "array" }] },
                        "distribution": { "anyOf": [{ "type": "string" }, { "type": "object" }] },
                        "min": { "type": "number" }, "max": { "type": "number" },
                        "slot": { "type": "string" }, "mod": { "type": "string" }, "baseRaw": { "type": "string" }
                    }
                }
            },
            "candidates": {
                "type": "array",
                "items": {
                    "type": "object",
                    "properties": {
                        "id": { "type": "string" }, "name": { "type": "string" },
                        "operations": { "type": "array", "items": { "type": "object" } },
                        "changes": { "type": "object" }, "settings": { "type": "object" },
                        "items": { "type": "array" }, "item": { "type": "object" },
                        "raw": { "type": "string" }, "slot": { "type": "string" },
                        "property": { "type": "string" }, "value": { "type": "number" },
                        "mod": { "type": "string" }, "baseRaw": { "type": "string" }
                    }
                }
            },
            "operations": { "type": "array", "items": { "type": "object" }, "description": "Candidate operations; creates baseline vs candidate when candidates is omitted" },
            "metric": { "type": "string", "description": "Metric to evaluate, default CombinedDPS" },
            "stat": { "type": "string", "description": "Alias of metric" },
            "samples": { "type": "number", "description": "Sampled scenarios, default 24, capped 1..128" },
            "seed": { "type": "number", "description": "Deterministic LCG seed, default 1234567" },
            "settings": analysis_settings_prop(),
            "threshold": { "type": "number", "description": "Metric threshold for probability summaries" },
            "metricThreshold": { "type": "number" },
            "maxDurationMs": { "type": "number" }, "timeoutMs": { "type": "number" },
            "snapshot": snap()
        }), &["inputs"]),
        tool("get_mechanic_support", "Report whether named mechanics are supported, approximated or missing, with notes, source references and raw support facts/evidence. Unmatched queries stay unknown, not proven unsupported.", json!({
            "mechanic": { "type": "string" }, "text": { "type": "string" },
            "snapshot": snap()
        }), &[]),
        tool("compare_engine_versions", "Compare caller-supplied saved engine/data result records by version, metrics and provenance; supplied-result comparison only, with caller-provided stats/summary/measurements/results/version/identity records. Unknown provenance stays unknown and dirty contents without digests are flagged. A workspace snapshot/experiment id in snapshot is resolved to its supplied record. Returns current/currentIdentity, revisions, diffs, compatibilityFailures, method, warnings and reason.", json!({
            "snapshot": { "description": "Workspace snapshot/experiment id resolved by the host, or a supplied result record (stats/summary/version); string XML/ids are reported unresolved by Lua", "anyOf": [{ "type": "string" }, { "type": "object" }] },
            "revisions": {
                "type": "array",
                "description": "Supplied result records to compare (first baseline, later entries diffs): { id?, name?, revision?, commit?, ref?, version?, engineVersion?, gameVersion?, dataRevision?, luaRevision?, stats?, summary?, metrics?, measurements?, results?, result?, compatibilityFailures?, identity?, executionIdentity?, provenance?, warnings?, contentDigest?, dirtyDigest?, dirtyStatus? }",
                "items": {
                    "anyOf": [
                        { "type": "string", "description": "Revision label or referenced record id" },
                        {
                            "type": "object",
                            "properties": {
                                "id": { "type": "string" }, "name": { "type": "string" },
                                "version": { "type": ["string", "object"] }, "engineVersion": { "type": "string" },
                                "gameVersion": { "type": "string" }, "dataRevision": { "type": "string" }, "luaRevision": { "type": "string" },
                                "revision": { "type": "string" }, "commit": { "type": "string" }, "ref": { "type": "string" },
                                "stats": { "type": "object" }, "summary": { "type": "object" },
                                "metrics": { "type": ["object", "array"] }, "measurements": { "type": "object" },
                                "results": { "type": "object" }, "result": { "type": "object" },
                                "provenance": { "type": "object" }, "identity": { "type": "object" }, "executionIdentity": { "type": "object" },
                                "contentDigest": { "type": "string" }, "dirtyDigest": { "type": "string" }, "dirtyStatus": { "type": "string" },
                                "compatibilityFailures": { "type": "array" }, "warnings": { "type": "array" }
                            }
                        }
                    ]
                }
            },
            "engines": { "type": "array", "items": {}, "description": "Alias of revisions" },
            "stat": { "type": "string", "description": "Single metric alias for metrics" },
            "metrics": { "type": "array", "items": { "type": "string" }, "description": "Metric ids to compare from supplied result records" }
        }), &[]),
        tool("get_patch_impact", "Assess how a data/patch change affects a build: compare explicit baseline and changes result records (stats/summary/warnings/version/dataChanges), or compare a stored snapshot's summary/parts or workspace snapshot/experiment id against the current open build when only snapshot is given. Reports single-side limitations and never invents causes.", json!({
            "base": { "description": "Alias of baseline", "type": ["object", "string"] },
            "baseline": {
                "description": "Baseline result record (stats or summary.stats, warnings?, version?, dataChanges?, parts?) or a workspace snapshot/experiment id",
                "type": ["object", "string"],
                "properties": {
                    "name": { "type": "string" }, "stats": { "type": "object" }, "summary": { "type": "object" },
                    "warnings": { "type": "array" }, "version": { "type": ["object", "string"] },
                    "dataChanges": { "type": "array" }, "parts": { "type": "object" }, "results": { "type": "object" }
                }
            },
            "changes": {
                "description": "Changed result record (same shape as baseline) or a workspace snapshot/experiment id",
                "type": ["object", "string"],
                "properties": {
                    "name": { "type": "string" }, "stats": { "type": "object" }, "summary": { "type": "object" },
                    "warnings": { "type": "array" }, "version": { "type": ["object", "string"] },
                    "dataChanges": { "type": "array" }, "parts": { "type": "object" }, "results": { "type": "object" }
                }
            },
            "snapshot": {
                "description": "Workspace snapshot id, or a snapshot record with stats/summary/parts; compared against the current open build when baseline/changes are absent",
                "type": ["string", "object"]
            },
            "stat": { "type": "string" },
            "metrics": { "type": "array", "items": { "type": "string" } }
        }), &[]),
        tool("list_experiments", "List recorded experiments/evaluations in the assistant workspace with pagination and explicit truncation metadata. Results are included only when requested.", json!({
            "kind": { "type": "string" }, "limit": { "type": "number" }, "offset": { "type": "number" },
            "includeResults": { "type": "boolean" }
        }), &[]),
        tool("get_experiment", "Get one recorded experiment/evaluation: baseline metadata (including snapshot identity versus parts parentage), operations, alternatives, targets, settings, versions, notes and results. Pass includeBaselineXml for the retained baseline and comparison target XML.", json!({
            "id": { "type": "string" }, "includeBaselineXml": { "type": "boolean" }
        }), &["id"]),
        tool("present_comparison", "Build and store a comparison presentation from recorded experiments and/or snapshots, handling evaluate_changes, evaluate_many alternatives (including failed ones), compare_snapshots base/comparison records and snapshots with stored summary fields or authoritative metrics recalculated on demand. Preserves values, deltas, errors, scenario, historical results/versions and the executing revision separately.", json!({
            "title": { "type": "string" },
            "experiments": { "type": "array", "items": { "type": "string" } },
            "snapshots": { "type": "array", "items": { "type": "string" } },
            "metrics": { "type": "array", "items": { "type": "string" } },
            "rows": { "type": "array" }, "notes": { "type": "string" }, "payload": {}
        }), &[]),
        tool("release_snapshot", "Release a stored snapshot's XML and record after checking dependencies. Experiments retain their exact baseline XML (and snapshot comparison targets retain their target XML), so release preserves referenced data; a dependent record that lacks independent XML blocks the release with an explanation before anything changes.", json!({
            "id": { "type": "string" }
        }), &["id"]),
        tool("cancel_work", "Ask running evaluations and long Lua requests to stop cooperatively. The request's cancellation file is polled inside long search/ranking/crafting/knowledge loops, which return partial results with cancelled/partial/stopReason/coverage metadata and restore build state; stale cancellations do not affect later calls.", json!({}), &[]),
        tool("rank_upgrades", "Rank upgrades by benefit and cost respecting constraints (resistances, block, life, simple playstyle), constraintAggregation across combat/uptime states (all default, average or any) and per-state stateConstraints failures even when aggregation hides them. Reports base/baseAggregation/valueAggregation, typed costs/currency/costKnown, affordability/affordabilityKnown, withinBudget (null when unknown), budgetComparison with observed conversion provenance, scenario/coverage and partial/cancelled/stopReason when interrupted. Read-only.", merge_props(json!({
            "budget": budget_prop(), "stat": { "type": "string" },
            "constraints": { "type": "object", "description": "Resistance/defence/playstyle constraints; constraints.aggregation is an alias of constraintAggregation" },
            "constraintAggregation": { "type": "string", "enum": ["all", "average", "any"], "description": "How multiple combat/uptime states satisfy constraints: all (default, every state must pass), average (weighted average) or any (at least one state passes)" },
            "prices": prices_prop(),
            "candidates": { "type": "array", "description": "Explicit node/item candidates ({ kind, id|item|raw|db+name, slot?, cost? }) ranked alongside automatic ones unless candidatesOnly" },
            "includeNodes": { "type": "boolean" }, "includeItems": { "type": "boolean" }, "includeGems": { "type": "boolean" },
            "items": { "type": "array", "description": "Extra item references to rank" },
            "slot": { "type": "string", "description": "Slot for explicit item references" },
            "limit": { "type": "number" }, "nodeLimit": { "type": "number" }, "maxPoints": { "type": "number" },
            "candidatesOnly": { "type": "boolean" },
            "maxDurationMs": { "type": "number" }, "timeoutMs": { "type": "number" },
            "snapshot": snap()
        }), currency_props()), &[]),
        tool("transition_plan", "Ordered route from the open build to a saved setup: refunds, levels, items to get/equip, passives and gems.", json!({
            "target": { "type": "string" }
        }), &["target"]),
        tool("build_trade_search", "Existing alias of build_trade_query: turn an upgrade target into Path of Exile 2 trade search filters and URL.", json!({
            "slot": { "type": "string" }, "raw": { "type": "string" }, "text": { "type": "string" }, "item": { "type": "object" },
            "league": { "type": "string" }, "maxPrice": { "type": "number" }, "currency": { "type": "string" },
            "criteria": { "type": "object" }, "similar": {}, "statWeights": {}, "filterEdits": {},
            "status": { "type": "string" }, "exact": { "type": "boolean" }, "includeDefences": { "type": "boolean" },
            "baseType": { "type": "boolean" }, "rarity": { "type": ["string", "boolean"] }
        }), &[]),
        tool("crafting_help", "Existing crafting helper: read an actual item (slot, item id or pasted text) and report applicable deterministic crafting steps and possible rune/affix outcomes with material and outcome details; unsupported currency operations stay marked as unsupported rather than claimed verified.", merge_props(item_selector_props(false), json!({
            "text": { "type": "string", "description": "Alias of raw item text" },
            "stat": { "type": "string", "description": "Stat to compare, default CombinedDPS" },
            "maxOutcomes": { "type": "number" }, "maxCandidates": { "type": "number" }
        })), &[]),
        tool("compare_builds", "Compare the open build against poe.ninja/pobb.in/Maxroll links or build codes under the same settings and show what causes the gap.", json!({
            "references": { "type": "array", "items": { "type": "string" } }, "stat": { "type": "string" }
        }), &["references"]),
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
        json!({ "running": false, "port": null, "url": null, "mcp": null, "tools": tools, "writeTools": ["apply_changes", "save_setup"], "workspace": assistant_state::info() })
    } else {
        json!({
            "running": true,
            "port": port,
            "url": format!("http://127.0.0.1:{port}"),
            "mcp": format!("http://127.0.0.1:{port}/mcp"),
            "build": format!("http://127.0.0.1:{port}/build"),
            "experiment": format!("http://127.0.0.1:{port}/experiment"),
            "cancel": format!("http://127.0.0.1:{port}/cancel"),
            "tools": tools,
            "writeTools": ["apply_changes", "save_setup"],
            "workspace": assistant_state::info(),
        })
    }
}

fn with_ok(mut value: Value) -> Value {
    if let Some(fields) = value.as_object_mut() {
        fields.entry("ok").or_insert(json!(true));
    }
    value
}

fn strip_ok(value: &mut Value) {
    if let Some(fields) = value.as_object_mut() {
        fields.remove("ok");
    }
}

fn push_warning(value: &mut Value, warning: Value) {
    if let Some(fields) = value.as_object_mut() {
        let entry = fields.entry("warnings").or_insert_with(|| json!([]));
        if let Some(list) = entry.as_array_mut() {
            list.push(warning);
        } else {
            *entry = json!([warning]);
        }
    }
}

fn str_arg<'a>(args: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter().find_map(|key| args.get(*key).and_then(Value::as_str).map(str::trim).filter(|value| !value.is_empty()))
}

fn snapshot_id(args: &Value) -> Option<String> {
    str_arg(args, &["snapshot", "snapshotId"]).map(str::to_string)
}

fn string_array(value: Option<&Value>) -> Vec<String> {
    value
        .and_then(Value::as_array)
        .map(|items| items.iter().filter_map(Value::as_str).map(str::trim).filter(|value| !value.is_empty()).map(str::to_string).collect())
        .unwrap_or_default()
}

fn is_unknown_cmd(error: &str) -> bool {
    error.contains("unknown cmd")
}


fn build_info(shared: &Shared, include: Option<&[String]>) -> Result<Value, String> {
    let wants = |name: &str| include.map_or(true, |list| list.iter().any(|entry| entry == name));
    let mut out = Map::new();
    let summary = shared.build_request(&json!({ "cmd": "summary" })).map_err(|e| e.to_string())?["summary"].clone();
    if wants("summary") {
        out.insert("summary".into(), summary.clone());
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
    out.insert("name".into(), summary["name"].clone());
    Ok(Value::Object(out))
}

fn numeric_delta(before_stats: &Value, after_stats: &Value) -> Value {
    let mut delta = Map::new();
    if let (Some(a), Some(b)) = (before_stats.as_object(), after_stats.as_object()) {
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
    "capabilities", "build.inspect", "data.search", "metrics.list", "metrics.values", "stat.explain", "checks.inspect", "rank.candidates",
    "item.inspect", "craft.actions", "craft.simulate", "craft.plan", "craft.quote", "craft.transitions", "craft.routes", "item.observe",
    "trade.listings", "resources.owned",
    "analysis.sensitivity", "analysis.breakpoints", "analysis.search", "analysis.replay",
    "analysis.encounter", "analysis.uncertainty",
    "knowledge.mechanic_support", "knowledge.patch_impact", "knowledge.compare_versions",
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

/// Commands `apply_changes` may apply to the open build. Read-only queries and history undo/redo are left out so
/// rollback bookkeeping stays sound.
const APPLY_COMMANDS: &[&str] = &[
    "tree.spec", "tree.alloc", "tree.dealloc",
    "skills.main", "skills.part", "skills.setGem", "skills.gem", "skills.removeGem", "skills.group", "skills.newGroup",
    "skills.deleteGroup", "skills.deleteAll", "skills.options", "config.set",
    "items.add", "items.equip", "items.activate", "items.weaponSet", "items.delete", "items.sort", "items.keep",
    "build.class", "build.ascendancy", "build.level", "combat.set", "uptime.set",
    "parts.apply", "setups.save", "setups.apply", "setups.delete", "character.apply",
];

fn check_apply_operation(operation: &Value) -> Result<(), String> {
    if !operation.is_object() {
        return Err("each operation is a JSON object with cmd".to_string());
    }
    let cmd = operation.get("cmd").and_then(Value::as_str).ok_or_else(|| "each operation needs a 'cmd' string".to_string())?;
    if !APPLY_COMMANDS.contains(&cmd) {
        return Err(format!("operation '{cmd}' isn't an editing operation that apply_changes can apply"));
    }
    Ok(())
}

/// Engine answers a scratch engine or the open build's engine 0; the trait lets tests use a fake engine.
trait ScratchLink {
    fn load(&mut self, xml: &str, name: &str) -> Result<Value, String>;
    fn call(&mut self, request: &Value) -> Result<Value, String>;
}

impl ScratchLink for Pool {
    fn load(&mut self, xml: &str, name: &str) -> Result<Value, String> {
        self.load_build(xml, name).map_err(|error| error.to_string())
    }

    fn call(&mut self, request: &Value) -> Result<Value, String> {
        self.request(0, request).map_err(|error| error.to_string())
    }
}

/// Reads the executing engine's own version fields and provenance, including the Lua checkout it actually loaded
/// (revision, dirty state/content digests and checkout details), not only the app binary's build-time fork revision.
fn engine_versions_from_caps(caps: Option<&Value>, ping_version: Option<String>) -> VersionIdentity {
    let mut caps_value = caps.cloned().unwrap_or_else(|| json!({}));
    if let Some(fields) = caps_value.as_object_mut() {
        let has_engine_version = fields
            .get("engineVersion")
            .and_then(Value::as_str)
            .is_some_and(|version| !version.trim().is_empty());
        if !has_engine_version {
            if let Some(version) = ping_version.filter(|version| !version.trim().is_empty()) {
                fields.insert("engineVersion".into(), json!(version));
            }
        }
    }
    VersionIdentity::from_capabilities(&caps_value)
}

fn scratch_engine_info<L: ScratchLink>(engine: &mut L) -> Value {
    let mut warnings = Vec::new();
    let caps = match engine.call(&json!({ "cmd": "capabilities" })) {
        Ok(mut value) => {
            strip_ok(&mut value);
            Some(value)
        }
        Err(error) => {
            warnings.push(json!(format!("engine capabilities unavailable: {error}")));
            None
        }
    };
    let ping_version = engine.call(&json!({ "cmd": "ping" })).ok().and_then(|value| value["version"].as_str().map(str::to_string));
    let identity = engine_versions_from_caps(caps.as_ref(), ping_version);
    for warning in identity.warnings() {
        warnings.push(json!(warning));
    }
    let mut info = match identity.to_json() {
        Value::Object(map) => map,
        _ => Map::new(),
    };
    info.insert("capabilities".into(), caps.unwrap_or(Value::Null));
    info.insert("warnings".into(), Value::Array(warnings));
    Value::Object(info)
}

fn executing_versions(info: &Value) -> Value {
    VersionIdentity::from_capabilities(info).to_json()
}

fn baseline_versions(baseline: &Baseline) -> Value {
    baseline.identity.to_json()
}

fn evaluation_versions(info: &Value, baseline: &Baseline) -> Value {
    json!({
        "executing": executing_versions(info),
        "baseline": baseline_versions(baseline),
    })
}

fn versions_with_baseline(info: &Value, baseline: Value) -> Value {
    json!({
        "executing": executing_versions(info),
        "baseline": baseline,
    })
}

fn executing_identity(info: &Value) -> VersionIdentity {
    VersionIdentity::from_capabilities(info)
}

fn identity_string(value: &Value) -> Option<String> {
    value.as_str().map(str::trim).filter(|text| !text.is_empty()).map(str::to_string)
}

fn apply_identity_to_snapshot(record: &mut SnapshotRecord, identity: &VersionIdentity) {
    record.engine_version = identity_string(&identity.engine_version);
    record.game_version = identity_string(&identity.game_version);
    record.data_revision = identity_string(&identity.data_revision);
    record.lua_revision = identity.lua_revision.clone();
    record.lua_dirty = identity.lua_dirty.clone();
    record.lua_checkout = identity.lua_checkout.is_object().then(|| identity.lua_checkout.clone());
    record.fork_version = Some(identity.fork_version.clone());
    record.fork_revision = Some(identity.fork_revision.clone());
    record.provenance_fields = ProvenanceFields::from_identity(identity);
}

fn apply_identity_to_experiment(record: &mut ExperimentRecord, identity: &VersionIdentity) {
    record.engine_version = identity_string(&identity.engine_version);
    record.game_version = identity_string(&identity.game_version);
    record.data_revision = identity_string(&identity.data_revision);
    record.lua_revision = identity.lua_revision.clone();
    record.lua_dirty = identity.lua_dirty.clone();
    record.lua_checkout = identity.lua_checkout.is_object().then(|| identity.lua_checkout.clone());
    record.fork_version = Some(identity.fork_version.clone());
    record.fork_revision = Some(identity.fork_revision.clone());
    record.provenance_fields = ProvenanceFields::from_identity(identity);
}

fn with_provenance_fields(mut value: Value, fields: &ProvenanceFields) -> Value {
    if let Some(target) = value.as_object_mut() {
        for (key, field) in fields.to_public_map() {
            target.insert(key, field);
        }
    }
    value
}

/// A semantic failure in an engine answer that came back as `Ok`: the engine refused the request (`ok: false`) or
/// reported operation errors in a top-level `errors` array (parts.apply, setups.apply).
fn semantic_answer_error(answer: &Value) -> Option<String> {
    if answer.get("ok").and_then(Value::as_bool) == Some(false) {
        if let Some(error) = answer.get("error").and_then(Value::as_str).filter(|value| !value.is_empty()) {
            return Some(error.to_string());
        }
        if let Some(errors) = answer.get("errors").and_then(Value::as_array).filter(|list| !list.is_empty()) {
            return Some(format!("engine reported {} error(s): {}", errors.len(), join_errors(errors)));
        }
        return Some("engine reported ok=false".to_string());
    }
    if let Some(errors) = answer.get("errors").and_then(Value::as_array).filter(|list| !list.is_empty()) {
        return Some(format!("engine reported {} error(s): {}", errors.len(), join_errors(errors)));
    }
    None
}

fn join_errors(errors: &[Value]) -> String {
    errors.iter().map(|error| error.as_str().map(str::to_string).unwrap_or_else(|| error.to_string())).collect::<Vec<_>>().join("; ")
}

fn semantic_failure_result(index: usize, cmd: &Value, answer: &Value, message: &str) -> (Value, Value) {
    let mut result = json!({
        "ok": false,
        "index": index,
        "cmd": cmd,
        "evaluated": true,
        "skipped": false,
        "error": message,
    });
    let mut detail = json!({
        "index": index,
        "cmd": cmd,
        "evaluated": true,
        "skipped": false,
        "error": message,
    });
    if let Some(errors) = answer.get("errors").and_then(Value::as_array).filter(|list| !list.is_empty()) {
        result["errors"] = Value::Array(errors.clone());
        detail["errors"] = Value::Array(errors.clone());
    }
    if let Some(engine_error) = answer.get("error").cloned().filter(|value| !value.is_null()) {
        result["engineError"] = engine_error.clone();
        detail["engineError"] = engine_error;
    }
    (result, detail)
}

/// Authoritative values read through `metrics.values`, with metric definitions and the scenario they describe.
#[derive(Clone, Default)]
struct MetricReading {
    values: Map<String, Value>,
    missing: Vec<String>,
    metric_info: Map<String, Value>,
    scenario: Option<Value>,
}

fn read_scenario<L: ScratchLink>(engine: &mut L) -> Option<Value> {
    match engine.call(&json!({ "cmd": "metrics.list" })) {
        Ok(answer) if semantic_answer_error(&answer).is_none() => answer.get("scenario").cloned().filter(|value| !value.is_null()),
        _ => None,
    }
}

fn read_metric_details<L: ScratchLink>(engine: &mut L, metrics: &[String]) -> Result<Option<MetricReading>, String> {
    if metrics.is_empty() {
        return Ok(None);
    }
    let answer = match engine.call(&json!({ "cmd": "metrics.values", "metrics": metrics })) {
        Ok(answer) => answer,
        Err(error) if is_unknown_cmd(&error) => return Ok(None),
        Err(error) => return Err(format!("metrics.values failed: {error}")),
    };
    if let Some(problem) = semantic_answer_error(&answer) {
        return Err(format!("metrics.values failed: {problem}"));
    }
    let values = answer.get("values").and_then(Value::as_object).cloned().unwrap_or_default();
    let missing = answer
        .get("missing")
        .and_then(Value::as_array)
        .map(|list| list.iter().filter_map(Value::as_str).map(str::to_string).collect())
        .unwrap_or_default();
    let metric_info = answer.get("metricInfo").and_then(Value::as_object).cloned().unwrap_or_default();
    let scenario = answer.get("scenario").cloned().filter(|value| !value.is_null()).or_else(|| read_scenario(engine));
    Ok(Some(MetricReading { values, missing, metric_info, scenario }))
}

fn shared_versions(shared: &Shared) -> VersionIdentity {
    let caps = shared.build_request(&json!({ "cmd": "capabilities" })).ok();
    let ping_version = shared
        .build_request(&json!({ "cmd": "ping" }))
        .ok()
        .and_then(|value| value["version"].as_str().map(str::to_string))
        .or_else(|| shared.status().pob_version.clone());
    engine_versions_from_caps(caps.as_ref(), ping_version)
}


/// Limits and deadline for one assistant evaluation.
struct WorkLimits {
    max_operations: usize,
    max_alternatives: usize,
    max_duration_ms: Option<u64>,
    warnings: Vec<Value>,
}

fn number_arg(args: &Value, keys: &[&str]) -> Result<Option<u64>, String> {
    for key in keys {
        match args.get(*key) {
            None | Some(Value::Null) => {}
            Some(value) => {
                if let Some(number) = value.as_u64() {
                    return Ok(Some(number));
                }
                if let Some(number) = value.as_f64() {
                    if number.is_finite() && number >= 0.0 && number.fract() == 0.0 {
                        return Ok(Some(number as u64));
                    }
                }
                return Err(format!("'{key}' must be a non-negative whole number"));
            }
        }
    }
    Ok(None)
}

fn parse_limits(args: &Value, many: bool) -> Result<WorkLimits, String> {
    let mut warnings = Vec::new();
    let max_operations_raw = number_arg(args, &["maxOperations"])?;
    let max_operations = match max_operations_raw {
        Some(0) => {
            warnings.push(json!("maxOperations 0 uses the default limit"));
            DEFAULT_MAX_OPERATIONS
        }
        Some(value) if value as usize > HARD_MAX_OPERATIONS => {
            warnings.push(json!(format!("maxOperations is capped at {HARD_MAX_OPERATIONS}")));
            HARD_MAX_OPERATIONS
        }
        Some(value) => value as usize,
        None => DEFAULT_MAX_OPERATIONS,
    };
    let max_alternatives_raw = number_arg(args, &["maxAlternatives"])?;
    let max_alternatives = if many {
        match max_alternatives_raw {
            Some(0) => {
                warnings.push(json!("maxAlternatives 0 uses the default limit"));
                DEFAULT_MAX_ALTERNATIVES
            }
            Some(value) if value as usize > HARD_MAX_ALTERNATIVES => {
                warnings.push(json!(format!("maxAlternatives is capped at {HARD_MAX_ALTERNATIVES}")));
                HARD_MAX_ALTERNATIVES
            }
            Some(value) => value as usize,
            None => DEFAULT_MAX_ALTERNATIVES,
        }
    } else {
        1
    };
    let duration_raw = number_arg(args, &["maxDurationMs", "timeoutMs"])?;
    let max_duration_ms = match duration_raw {
        Some(0) => None,
        Some(value) if value > HARD_MAX_DURATION_MS => {
            warnings.push(json!(format!("maxDurationMs is capped at {HARD_MAX_DURATION_MS}")));
            Some(HARD_MAX_DURATION_MS)
        }
        Some(value) => Some(value),
        None => Some(DEFAULT_MAX_DURATION_MS),
    };
    Ok(WorkLimits { max_operations, max_alternatives, max_duration_ms, warnings })
}

fn stop_reason_at(cancel_gen: u64, deadline: Option<Instant>, now: Instant, cancel_now: u64) -> Option<&'static str> {
    if cancel_now != cancel_gen {
        Some("cancelled")
    } else if deadline.is_some_and(|deadline| now >= deadline) {
        Some("timeout")
    } else {
        None
    }
}

static WORK_FILE_ID: AtomicU64 = AtomicU64::new(0);

/// Cooperative cancellation for a single request: a per-request file that the engine's loops poll, plus a
/// watcher that writes `cancelled` or `timeout` into it when `cancel_work`/`POST /cancel` or the deadline
/// fires. The file is removed when the control is dropped, and the watcher exits promptly.
struct WorkControl {
    cancel_gen: u64,
    deadline: Option<Instant>,
    cancel_file: Option<PathBuf>,
    watcher: Option<(Arc<(Mutex<bool>, Condvar)>, thread::JoinHandle<()>)>,
}

impl WorkControl {
    fn new(max_duration_ms: Option<u64>) -> WorkControl {
        let cancel_gen = cancel_generation();
        let deadline = max_duration_ms.map(|ms| Instant::now() + Duration::from_millis(ms));
        let dir = std::env::temp_dir().join(format!("path-of-slop-work-{}", std::process::id()));
        let id = WORK_FILE_ID.fetch_add(1, Ordering::SeqCst) + 1;
        let cancel_file = dir.join(format!("{id}.cancel"));
        let mut control = WorkControl { cancel_gen, deadline, cancel_file: None, watcher: None };
        if std::fs::create_dir_all(&dir).is_err() {
            return control;
        }
        let _ = std::fs::remove_file(&cancel_file);
        let path = cancel_file.clone();
        let stop = Arc::new((Mutex::new(false), Condvar::new()));
        let thread_stop = stop.clone();
        let spawned = thread::Builder::new().name("assistant-work-watch".to_string()).spawn(move || {
            let (lock, ready) = &*thread_stop;
            loop {
                if let Some(reason) = stop_reason_at(cancel_gen, deadline, Instant::now(), cancel_generation()) {
                    let tmp = path.with_extension(format!("{id}.tmp"));
                    if std::fs::write(&tmp, reason).is_err() || std::fs::rename(&tmp, &path).is_err() {
                        let _ = std::fs::write(&path, reason);
                    }
                    break;
                }
                let guard = lock.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
                if *guard {
                    break;
                }
                let (guard, _) = ready.wait_timeout(guard, Duration::from_millis(5)).unwrap_or_else(|poisoned| poisoned.into_inner());
                if *guard {
                    break;
                }
            }
        });
        match spawned {
            Ok(handle) => {
                control.cancel_file = Some(cancel_file);
                control.watcher = Some((stop, handle));
            }
            Err(_) => {
                let _ = std::fs::remove_file(&cancel_file);
            }
        }
        control
    }

    fn stopped(&self) -> Option<&'static str> {
        stop_reason_at(self.cancel_gen, self.deadline, Instant::now(), cancel_generation())
    }

    /// Adds the per-request `_work` metadata the engine's Work.lua polls.
    fn annotate(&self, request: &mut Value) {
        if let Some(file) = &self.cancel_file {
            if let Some(fields) = request.as_object_mut() {
                fields.insert("_work".into(), json!({ "cancelFile": file.to_string_lossy() }));
            }
        }
    }

    fn annotated(&self, request: &Value) -> Value {
        let mut annotated = request.clone();
        self.annotate(&mut annotated);
        annotated
    }
}

impl Drop for WorkControl {
    fn drop(&mut self) {
        if let Some((stop, handle)) = self.watcher.take() {
            {
                let (lock, ready) = &*stop;
                *lock.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = true;
                ready.notify_all();
            }
            let _ = handle.join();
        }
        if let Some(file) = &self.cancel_file {
            let _ = std::fs::remove_file(file);
            let _ = std::fs::remove_file(file.with_extension(format!("{}.tmp", file.file_stem().and_then(|stem| stem.to_str()).unwrap_or("work"))));
        }
    }
}

/// Error/stop helpers for checking engine answers that stopped cooperatively inside Lua.
fn operation_stop_reason(answer: &Value) -> Option<&'static str> {
    if answer.get("cancelled").and_then(Value::as_bool) == Some(true) {
        return Some("cancelled");
    }
    if answer.get("timedOut").and_then(Value::as_bool) == Some(true) {
        return Some("timeout");
    }
    match answer.get("stopReason").and_then(Value::as_str) {
        Some("cancelled") => Some("cancelled"),
        Some("timeout") => Some("timeout"),
        _ => None,
    }
}

/// A bounded in-memory cache of complete, exact scratch evaluations. Keys include the baseline XML/hash,
/// settings operations, operations, requested outputs and executing provenance/revision fields; any change
/// to state, request inputs or engine/Lua revision invalidates reuse.
const EVALUATION_CACHE_MAX: usize = 64;

#[derive(Clone)]
struct CacheEntry {
    key: String,
    value: Value,
}

struct EvaluationCache {
    entries: Vec<CacheEntry>,
    hits: u64,
    misses: u64,
}

static EVALUATION_CACHE: Mutex<EvaluationCache> = Mutex::new(EvaluationCache { entries: Vec::new(), hits: 0, misses: 0 });

fn cache_lookup(key: &str) -> Option<(Value, u64)> {
    let mut cache = EVALUATION_CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let mut hits = cache.hits;
    let found = cache.entries.iter().find(|entry| entry.key == key).map(|entry| entry.value.clone());
    if found.is_some() {
        cache.hits += 1;
        hits = cache.hits;
    }
    found.map(|value| (value, hits))
}

fn cache_store(key: String, value: Value) {
    let mut cache = EVALUATION_CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    if let Some(entry) = cache.entries.iter_mut().find(|entry| entry.key == key) {
        entry.value = value;
        return;
    }
    if cache.entries.len() >= EVALUATION_CACHE_MAX {
        cache.entries.remove(0);
    }
    cache.entries.push(CacheEntry { key, value });
}

fn cache_miss() {
    let mut cache = EVALUATION_CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    cache.misses += 1;
}

#[cfg(test)]
fn clear_evaluation_cache() {
    let mut cache = EVALUATION_CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    cache.entries.clear();
    cache.hits = 0;
    cache.misses = 0;
}

fn cache_key_short(key: &str) -> String {
    assistant_state::hash_xml(key).chars().take(16).collect()
}

fn evaluation_cache_key(
    baseline: &Baseline,
    operations: &[Value],
    settings_ops: &[Value],
    requested: &RequestedOutputs,
    info: &Value,
) -> String {
    let identity = VersionIdentity::from_capabilities(info);
    json!({
        "version": 1,
        "baseline": {
            "source": baseline.source,
            "snapshotId": baseline.snapshot_id,
            "parentSnapshotId": baseline.parent_snapshot_id,
            "name": baseline.name,
            "xmlHash": baseline.xml_hash,
            "xml": baseline.xml,
        },
        "settings": settings_ops,
        "operations": operations,
        "outputs": {
            "sections": requested.sections,
            "metrics": requested.metrics,
            "warnings": requested.warnings,
        },
        "provenance": {
            // Artifact identity, not per-engine lifecycle tokens: a fresh scratch engine with the same
            // checkout/data/host artifacts may reuse the exact result.
            "executing": {
                "engineVersion": identity.engine_version,
                "gameVersion": identity.game_version,
                "dataRevision": identity.data_revision,
                "luaRevision": identity.lua_revision,
                "luaDirty": identity.lua_dirty,
                "luaDirtyKnown": identity.lua_dirty_known,
                "dirtyStatus": identity.dirty_status,
                "clean": identity.clean,
                "unknown": identity.unknown,
                "luaContentDigest": identity.lua_content_digest,
                "luaDirtyDigest": identity.lua_dirty_digest,
                "luaDiffDigest": identity.lua_diff_digest,
                "luaArtifactDigest": identity.lua_artifact_digest,
                "luaArtifactManifest": identity.lua_artifact_manifest,
                "luaDirtyFiles": identity.lua_dirty_files,
                "luaDirtyFileDigests": identity.lua_dirty_file_digests,
                "luaCheckout": identity.lua_checkout,
                "dirtyContentsKnown": identity.dirty_contents_known,
                "identityKnown": identity.identity_known,
                "hostArtifactDigest": identity.host_artifact_digest,
                "forkVersion": identity.fork_version,
                "forkRevision": identity.fork_revision,
            },
            "baseline": baseline_versions(baseline),
            "forkVersion": FORK_VERSION,
            "forkRevision": FORK_REVISION,
        },
    })
    .to_string()
}

fn can_cache_result(value: &Value) -> bool {
    value.get("success").and_then(Value::as_bool) == Some(true) && value.get("truncated").is_none()
}

fn apply_cache_metadata(value: &mut Value, cached: bool, key: &str, hits: u64) {
    if let Some(fields) = value.as_object_mut() {
        fields.insert("cached".into(), json!(cached));
        fields.insert(
            "reuse".into(),
            json!({
                "cached": cached,
                "executed": !cached,
                "source": if cached { "cache" } else { "engine" },
                "keyHash": cache_key_short(key),
                "hits": hits,
            }),
        );
    }
}

fn evaluate_with_cache<L: ScratchLink>(
    engine: &mut L,
    baseline: &Baseline,
    operations: &[Value],
    settings_ops: &[Value],
    requested: &RequestedOutputs,
    limits: &WorkLimits,
    control: &WorkControl,
    remaining_operations: &mut usize,
    info: Option<&Value>,
) -> Result<Value, String> {
    let key = info.map(|info| evaluation_cache_key(baseline, operations, settings_ops, requested, info));
    if let Some(key) = &key {
        if *remaining_operations >= operations.len() {
            if let Some((mut value, hits)) = cache_lookup(key) {
                *remaining_operations = remaining_operations.saturating_sub(operations.len());
                apply_cache_metadata(&mut value, true, key, hits);
                return Ok(value);
            }
        }
    }
    let mut value = evaluate_in_pool(engine, baseline, operations, settings_ops, requested, limits, control, remaining_operations)?;
    if let Some(key) = &key {
        cache_miss();
        if can_cache_result(&value) && control.stopped().is_none() {
            cache_store(key.clone(), value.clone());
        }
        let hits = {
            let cache = EVALUATION_CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            cache.hits
        };
        apply_cache_metadata(&mut value, false, key, hits);
    }
    Ok(value)
}

/// Wraps a scratch engine so every request carries the current request's cancellation metadata.
struct ControlledEngine<'a, L: ScratchLink> {
    inner: &'a mut L,
    control: &'a WorkControl,
}

impl<L: ScratchLink> ScratchLink for ControlledEngine<'_, L> {
    fn load(&mut self, xml: &str, name: &str) -> Result<Value, String> {
        self.inner.load(xml, name)
    }

    fn call(&mut self, request: &Value) -> Result<Value, String> {
        self.inner.call(&self.control.annotated(request))
    }
}

struct Baseline {
    source: String,
    snapshot_id: Option<String>,
    parent_snapshot_id: Option<String>,
    name: Option<String>,
    xml: String,
    xml_hash: String,
    character: Option<Value>,
    metadata: Value,
    summary: Option<Value>,
    identity: VersionIdentity,
    warnings: Vec<Value>,
}

fn baseline_from_snapshot(record: SnapshotRecord) -> Baseline {
    let identity = VersionIdentity::from_stored_json(&record.stored_identity_json());
    Baseline {
        source: "snapshot".to_string(),
        snapshot_id: Some(record.id),
        parent_snapshot_id: None,
        name: Some(record.name),
        xml_hash: record.xml_hash,
        xml: record.xml,
        character: None,
        metadata: record.metadata,
        summary: record.summary,
        identity,
        warnings: Vec::new(),
    }
}

fn baseline_record(baseline: &Baseline) -> BaselineRecord {
    BaselineRecord {
        source: baseline.source.clone(),
        snapshot_id: baseline.snapshot_id.clone(),
        parent_snapshot_id: baseline.parent_snapshot_id.clone(),
        name: baseline.name.clone(),
        xml_hash: Some(baseline.xml_hash.clone()),
        // Always retain the exact evaluated baseline, even when it came from a snapshot or parts on top of one.
        xml: Some(baseline.xml.clone()),
        character: baseline.character.clone(),
        metadata: baseline.metadata.clone(),
        summary: baseline.summary.clone(),
        identity: baseline.identity.to_json(),
    }
}

fn parse_character_spec(args: &Value) -> Result<Option<Value>, String> {
    match args.get("character") {
        None | Some(Value::Null) | Some(Value::Bool(false)) => Ok(None),
        Some(Value::Bool(true)) => Ok(Some(json!({}))),
        Some(value @ Value::Object(_)) => Ok(Some(value.clone())),
        Some(_) => Err("'character' must be an object with optional name and realm, or true".to_string()),
    }
}

fn resolve_reference(shared: &Shared, reference: &str) -> Result<String, String> {
    let text = reference.trim();
    if text.is_empty() {
        return Err("an empty build reference".to_string());
    }
    if text.starts_with('<') && text.contains("<PathOfBuilding") {
        return Ok(text.to_string());
    }
    if let Some(xml) = links::build_behind(shared, text).map_err(|error| error.to_string())? {
        return Ok(xml);
    }
    builds::decode_code(text).map_err(|error| error.to_string())
}

fn xml_from_character(shared: &Shared, spec: &Value) -> Result<(String, Value, String), String> {
    let (name, realm, character) = fetch_character(shared, spec)?;
    let character_name = character.get("name").and_then(Value::as_str).filter(|value| !value.is_empty()).unwrap_or(&name).to_string();
    let meta = json!({
        "name": character_name,
        "realm": character.get("realm").and_then(Value::as_str).unwrap_or(&realm),
        "class": character.get("class").cloned().unwrap_or(Value::Null),
        "level": character.get("level").cloned().unwrap_or(Value::Null),
        "league": character.get("league").cloned().unwrap_or(Value::Null),
        "source": "character",
    });
    let league = character.get("league").cloned().unwrap_or(Value::Null);
    let xml = shared
        .with_scratch(|pool| {
            let empty = pool.request(0, &json!({ "cmd": "build.new" }))?;
            let empty_xml = empty["xml"].as_str().ok_or_else(|| pob_engine::Error::new("the engine answered without the new build's XML"))?;
            pool.load_build(empty_xml, "Character")?;
            pool.request(0, &json!({
                "cmd": "character.apply",
                "character": &character,
                "preserve": false,
                "meta": { "realm": &realm, "league": league },
            }))?;
            let saved = pool.request(0, &json!({ "cmd": "save" }))?;
            saved["xml"].as_str().map(str::to_string).ok_or_else(|| pob_engine::Error::new("the engine answered without the character build's XML"))
        })
        .map_err(|error| error.to_string())?;
    Ok((xml, meta, character_name))
}

fn parts_xml(shared: &Shared, base_xml: &str, base_name: &str, parts: &Value, which: Option<&Value>) -> Result<String, String> {
    let mut request = json!({ "cmd": "parts.apply", "data": parts });
    if let Some(which) = which.filter(|value| value.is_array()) {
        request["which"] = which.clone();
    }
    shared
        .with_scratch(|pool| {
            pool.load_build(base_xml, base_name)?;
            pool.request(0, &request)?;
            let saved = pool.request(0, &json!({ "cmd": "save" }))?;
            saved["xml"].as_str().map(str::to_string).ok_or_else(|| pob_engine::Error::new("the engine answered without the build's XML"))
        })
        .map_err(|error| error.to_string())
}

fn resolve_baseline(shared: &Shared, args: &Value) -> Result<Baseline, String> {
    let snapshot = snapshot_id(args);
    let character_spec = parse_character_spec(args)?;
    let xml_arg = str_arg(args, &["xml"]).map(str::to_string);
    let reference = str_arg(args, &["reference"]).map(str::to_string);
    let parts = args.get("parts").or_else(|| args.get("data")).filter(|value| !value.is_null());
    let sources = [snapshot.is_some(), character_spec.is_some(), xml_arg.is_some(), reference.is_some(), parts.is_some()].iter().filter(|present| **present).count();
    if sources > 1 {
        return Err("provide only one baseline source (snapshot, character, xml, reference or parts)".to_string());
    }
    if let Some(id) = snapshot {
        let record = assistant_state::load_snapshot(&id)?;
        return Ok(baseline_from_snapshot(record));
    }
    if let Some(spec) = character_spec {
        let (xml, meta, name) = xml_from_character(shared, &spec)?;
        return Ok(Baseline {
            source: "character".to_string(),
            snapshot_id: None,
            parent_snapshot_id: None,
            name: Some(name),
            xml_hash: assistant_state::hash_xml(&xml),
            xml,
            character: Some(meta.clone()),
            metadata: meta,
            summary: None,
            identity: shared_versions(shared),
            warnings: Vec::new(),
        });
    }
    if let Some(xml) = xml_arg {
        return Ok(Baseline {
            source: "xml".to_string(),
            snapshot_id: None,
            parent_snapshot_id: None,
            name: str_arg(args, &["name"]).map(str::to_string),
            xml_hash: assistant_state::hash_xml(&xml),
            xml,
            character: None,
            metadata: json!({ "xmlProvided": true }),
            summary: None,
            identity: shared_versions(shared),
            warnings: Vec::new(),
        });
    }
    if let Some(reference) = reference {
        let xml = resolve_reference(shared, &reference)?;
        return Ok(Baseline {
            source: "reference".to_string(),
            snapshot_id: None,
            parent_snapshot_id: None,
            name: str_arg(args, &["name"]).map(str::to_string),
            xml_hash: assistant_state::hash_xml(&xml),
            xml,
            character: None,
            metadata: json!({ "reference": reference }),
            summary: None,
            identity: shared_versions(shared),
            warnings: Vec::new(),
        });
    }
    if let Some(parts) = parts {
        let base_id = str_arg(args, &["base"]).map(str::to_string);
        let (base_xml, base_name, parent) = match &base_id {
            Some(id) => {
                let record = assistant_state::load_snapshot(id)?;
                (record.xml, record.name, Some(id.clone()))
            }
            None => (shared.open_xml().map_err(|error| error.to_string())?, "Open build".to_string(), None),
        };
        let which = args.get("which").filter(|value| value.is_array());
        let xml = parts_xml(shared, &base_xml, &base_name, parts, which)?;
        return Ok(Baseline {
            source: "parts".to_string(),
            // The evaluated baseline is the derived XML; the snapshot is only its parent.
            snapshot_id: None,
            parent_snapshot_id: parent.clone(),
            name: str_arg(args, &["name"]).map(str::to_string),
            xml_hash: assistant_state::hash_xml(&xml),
            xml,
            character: None,
            metadata: json!({ "baseSnapshot": parent, "which": which.cloned().unwrap_or(Value::Null) }),
            summary: None,
            identity: shared_versions(shared),
            warnings: Vec::new(),
        });
    }
    let xml = shared.open_xml().map_err(|error| error.to_string())?;
    Ok(Baseline {
        source: "open".to_string(),
        snapshot_id: None,
        parent_snapshot_id: None,
        name: str_arg(args, &["name"]).map(str::to_string),
        xml_hash: assistant_state::hash_xml(&xml),
        xml,
        character: None,
        metadata: json!({ "source": "open" }),
        summary: None,
        identity: shared_versions(shared),
        warnings: Vec::new(),
    })
}

const OUTPUT_SECTIONS: &[&str] = &["summary", "stats", "sheet", "treeState", "checks", "combat", "uptimes", "config", "items", "skills", "parts"];

#[derive(Default)]
struct RequestedOutputs {
    sections: Vec<String>,
    metrics: Vec<String>,
    warnings: Vec<Value>,
}

impl RequestedOutputs {
    fn add(&mut self, name: &str) {
        let name = name.trim();
        if name.is_empty() {
            return;
        }
        let normalized = if name == "tree" { "treeState" } else { name };
        if OUTPUT_SECTIONS.contains(&normalized) {
            if !self.sections.iter().any(|entry| entry == normalized) {
                self.sections.push(normalized.to_string());
            }
        } else if !self.metrics.iter().any(|entry| entry == name) {
            self.metrics.push(name.to_string());
        }
    }
}

fn parse_outputs(args: &Value) -> RequestedOutputs {
    let mut outputs = RequestedOutputs::default();
    for key in ["include", "outputs"] {
        match args.get(key) {
            Some(Value::Array(items)) => {
                for item in items {
                    if let Some(name) = item.as_str() {
                        outputs.add(name);
                    }
                }
            }
            Some(Value::Object(fields)) => {
                for name in fields.keys() {
                    outputs.add(name);
                }
            }
            _ => {}
        }
    }
    if let Some(Value::Array(items)) = args.get("metrics") {
        for item in items {
            if let Some(name) = item.as_str() {
                outputs.add(name);
            }
        }
    }
    if let Some(stat) = str_arg(args, &["stat"]) {
        outputs.add(stat);
    }
    outputs
}

fn validate_settings_op(ops: &mut Vec<Value>, op: Value) -> Result<(), String> {
    check_experiment_operation(&op)?;
    ops.push(op);
    Ok(())
}

fn parse_settings(settings: Option<&Value>) -> Result<Vec<Value>, String> {
    let Some(value) = settings.filter(|value| !value.is_null()) else {
        return Ok(Vec::new());
    };
    let mut ops = Vec::new();
    match value {
        Value::Array(items) => {
            for item in items {
                validate_settings_op(&mut ops, item.clone())?;
            }
        }
        Value::Object(fields) => {
            if fields.contains_key("cmd") {
                validate_settings_op(&mut ops, value.clone())?;
                return Ok(ops);
            }
            for key in fields.keys() {
                if !matches!(key.as_str(), "config" | "combat" | "uptimes" | "operations") {
                    return Err(format!("unknown settings field '{key}' (expected config, combat, uptimes or operations)"));
                }
            }
            // Fixed order keeps the settings environment deterministic: config, combat, uptimes, then extra operations.
            if let Some(field) = fields.get("config").filter(|value| !value.is_null()) {
                match field {
                    Value::Object(map) => {
                        for (var, val) in map {
                            validate_settings_op(&mut ops, json!({ "cmd": "config.set", "var": var, "value": val }))?;
                        }
                    }
                    Value::Array(items) => {
                        for item in items {
                            if item.get("cmd").and_then(Value::as_str).is_some() {
                                validate_settings_op(&mut ops, item.clone())?;
                            } else if let Some(var) = item.get("var").and_then(Value::as_str) {
                                let value = item.get("value").cloned().unwrap_or(Value::Null);
                                validate_settings_op(&mut ops, json!({ "cmd": "config.set", "var": var, "value": value }))?;
                            } else {
                                return Err("settings.config entries need a var (and value) or an engine cmd".to_string());
                            }
                        }
                    }
                    _ => return Err("settings.config must be an object of var/value pairs or a list".to_string()),
                }
            }
            if let Some(field) = fields.get("combat").filter(|value| !value.is_null()) {
                validate_settings_op(&mut ops, json!({ "cmd": "combat.set", "profile": field }))?;
            }
            if let Some(field) = fields.get("uptimes").filter(|value| !value.is_null()) {
                validate_settings_op(&mut ops, json!({ "cmd": "uptime.set", "uptimes": field }))?;
            }
            if let Some(field) = fields.get("operations").filter(|value| !value.is_null()) {
                match field {
                    Value::Array(items) => {
                        for item in items {
                            validate_settings_op(&mut ops, item.clone())?;
                        }
                    }
                    _ => return Err("settings.operations must be a list of engine requests".to_string()),
                }
            }
        }
        _ => return Err("settings must be an object or a list of engine requests".to_string()),
    }
    Ok(ops)
}

struct SettingsOutcome {
    applied: bool,
    stop: Option<&'static str>,
    error: Option<Value>,
    results: Vec<Value>,
    skipped: Vec<Value>,
}

fn apply_settings<L: ScratchLink>(engine: &mut L, settings_ops: &[Value], control: &WorkControl) -> SettingsOutcome {
    let mut outcome = SettingsOutcome { applied: true, stop: None, error: None, results: Vec::new(), skipped: Vec::new() };
    for (index, op) in settings_ops.iter().enumerate() {
        let cmd = skip_cmd(op);
        let stop_reason = if outcome.error.is_some() {
            Some("a setting failed".to_string())
        } else {
            outcome.stop.map(str::to_string)
        };
        if let Some(reason) = stop_reason {
            outcome.results.push(json!({
                "ok": false, "index": index, "cmd": cmd,
                "evaluated": false, "skipped": true, "error": format!("not run: {reason}"),
            }));
            outcome.skipped.push(json!({ "index": index, "cmd": cmd, "reason": reason }));
            continue;
        }
        if let Some(reason) = control.stopped() {
            outcome.stop = Some(reason);
            outcome.applied = false;
            outcome.results.push(json!({
                "ok": false, "index": index, "cmd": cmd,
                "evaluated": false, "skipped": true, "error": format!("not run: {reason}"),
            }));
            outcome.skipped.push(json!({ "index": index, "cmd": cmd, "reason": reason }));
            continue;
        }
        match engine.call(op) {
            Ok(answer) => {
                if let Some(message) = semantic_answer_error(&answer) {
                    let (result, detail) = semantic_failure_result(index, &cmd, &answer, &message);
                    outcome.results.push(result);
                    outcome.error = Some(detail);
                    outcome.applied = false;
                } else if let Some(reason) = operation_stop_reason(&answer) {
                    outcome.stop = Some(reason);
                    outcome.applied = false;
                    outcome.results.push(json!({
                        "ok": false, "index": index, "cmd": cmd,
                        "evaluated": true, "skipped": false,
                        "partial": true, "stopReason": reason,
                    }));
                } else {
                    outcome.results.push(json!({ "ok": true, "index": index, "cmd": cmd, "evaluated": true, "skipped": false }));
                }
            }
            Err(error) => {
                let entry = json!({
                    "ok": false, "index": index, "cmd": cmd,
                    "evaluated": true, "skipped": false, "error": error,
                });
                outcome.results.push(entry.clone());
                outcome.error = Some(entry);
                outcome.applied = false;
            }
        }
    }
    if outcome.stop.is_some() || outcome.error.is_some() {
        outcome.applied = false;
    }
    outcome
}

#[derive(Default)]
struct ExecOutcome {
    results: Vec<Value>,
    errors: Vec<Value>,
    skipped: Vec<Value>,
    stop: Option<String>,
    evaluated: usize,
    truncated: Option<Value>,
}

fn skip_cmd(operation: &Value) -> Value {
    operation.get("cmd").cloned().unwrap_or(Value::Null)
}

fn skipped_operation_entries(index: usize, cmd: &Value, reason: &str) -> (Value, Value, Value) {
    let message = format!("not run: {reason}");
    (
        json!({
            "ok": false, "index": index, "cmd": cmd,
            "evaluated": false, "skipped": true, "error": message,
        }),
        json!({
            "index": index, "cmd": cmd,
            "evaluated": false, "skipped": true, "error": message,
        }),
        json!({ "index": index, "cmd": cmd, "reason": reason }),
    )
}

fn execute_operations<L: ScratchLink>(
    engine: &mut L,
    operations: &[Value],
    control: &WorkControl,
    remaining_operations: &mut usize,
    operation_limit: usize,
) -> ExecOutcome {
    let total = operations.len();
    let mut outcome = ExecOutcome::default();
    let mut stop_kind: Option<&'static str> = None;

    for (index, operation) in operations.iter().enumerate() {
        let cmd = skip_cmd(operation);
        let reason = match stop_kind {
            Some("cancelled") => Some("cancelled".to_string()),
            Some("timeout") => Some("timeout".to_string()),
            Some("maxOperations") => Some(format!("maxOperations limit ({operation_limit}) reached")),
            Some("failed") => Some("an earlier operation failed".to_string()),
            Some(_) => Some("evaluation stopped".to_string()),
            None => {
                if let Some(reason) = control.stopped() {
                    stop_kind = Some(reason);
                    Some(reason.to_string())
                } else if *remaining_operations == 0 {
                    stop_kind = Some("maxOperations");
                    Some(format!("maxOperations limit ({operation_limit}) reached"))
                } else {
                    None
                }
            }
        };
        if let Some(reason) = reason {
            let (result, error, skipped) = skipped_operation_entries(index, &cmd, &reason);
            outcome.results.push(result);
            outcome.errors.push(error);
            outcome.skipped.push(skipped);
            continue;
        }
        *remaining_operations -= 1;
        outcome.evaluated += 1;
        match engine.call(operation) {
            Ok(mut answer) => {
                if let Some(message) = semantic_answer_error(&answer) {
                    let (result, detail) = semantic_failure_result(index, &cmd, &answer, &message);
                    outcome.results.push(result);
                    outcome.errors.push(detail);
                    stop_kind = Some("failed");
                    continue;
                }
                if answer.get("ok").and_then(Value::as_bool).is_none() {
                    if let Some(fields) = answer.as_object_mut() {
                        fields.insert("ok".into(), json!(true));
                    }
                }
                let partial_reason = operation_stop_reason(&answer);
                if let Some(fields) = answer.as_object_mut() {
                    fields.insert("index".into(), json!(index));
                    fields.insert("cmd".into(), cmd.clone());
                    fields.insert("evaluated".into(), json!(true));
                    fields.insert("skipped".into(), json!(false));
                }
                outcome.results.push(answer);
                if let Some(reason) = partial_reason {
                    stop_kind = Some(reason);
                }
            }
            Err(error) => {
                outcome.results.push(json!({
                    "ok": false, "index": index, "cmd": cmd,
                    "evaluated": true, "skipped": false, "error": error,
                }));
                outcome.errors.push(json!({
                    "index": index, "cmd": cmd,
                    "evaluated": true, "skipped": false, "error": error,
                }));
                stop_kind = Some("failed");
            }
        }
    }

    outcome.stop = stop_kind.map(str::to_string);
    outcome.truncated = match stop_kind {
        Some("cancelled") | Some("timeout") => Some(json!({
            "reason": stop_kind,
            "operations": true,
            "partial": true,
            "total": total,
            "evaluated": outcome.evaluated,
        })),
        Some("maxOperations") => Some(json!({
            "reason": "maxOperations",
            "operations": true,
            "limit": operation_limit,
            "total": total,
            "evaluated": outcome.evaluated,
        })),
        _ => None,
    };
    outcome
}

fn skip_all_operations(operations: &[Value], reason: &str) -> ExecOutcome {
    let mut outcome = ExecOutcome::default();
    for (index, operation) in operations.iter().enumerate() {
        let cmd = skip_cmd(operation);
        let (result, error, skipped) = skipped_operation_entries(index, &cmd, reason);
        outcome.results.push(result);
        outcome.errors.push(error);
        outcome.skipped.push(skipped);
    }
    outcome.stop = Some(reason.to_string());
    outcome.truncated = Some(json!({
        "reason": reason,
        "operations": true,
        "total": operations.len(),
        "evaluated": 0,
    }));
    outcome
}

fn skip_all_operations_after_failure(operations: &[Value], reason: &str) -> ExecOutcome {
    let mut outcome = ExecOutcome::default();
    for (index, operation) in operations.iter().enumerate() {
        let cmd = skip_cmd(operation);
        let (result, error, skipped) = skipped_operation_entries(index, &cmd, reason);
        outcome.results.push(result);
        outcome.errors.push(error);
        outcome.skipped.push(skipped);
    }
    outcome.stop = Some("failed".to_string());
    outcome
}

fn checks_on<L: ScratchLink>(engine: &mut L) -> Result<Value, String> {
    match engine.call(&json!({ "cmd": "checks.inspect" })) {
        Ok(mut answer) => {
            strip_ok(&mut answer);
            Ok(answer)
        }
        Err(error) if is_unknown_cmd(&error) => {
            let mut answer = engine.call(&json!({ "cmd": "planner.checks" }))?;
            strip_ok(&mut answer);
            Ok(answer)
        }
        Err(error) => Err(error),
    }
}

fn collect_outputs<L: ScratchLink>(engine: &mut L, sections: &[String]) -> Result<Map<String, Value>, String> {
    let mut out = Map::new();
    let needs_sheet = sections.iter().any(|section| matches!(section.as_str(), "sheet" | "items" | "skills" | "config" | "uptimes"));
    let sheet = if needs_sheet {
        let answer = engine.call(&json!({ "cmd": "sheet" }))?;
        Some(answer.get("sheet").cloned().unwrap_or(Value::Null))
    } else {
        None
    };
    for section in sections {
        match section.as_str() {
            "summary" | "stats" => {}
            "sheet" => {
                if let Some(sheet) = &sheet {
                    out.insert("sheet".into(), sheet.clone());
                }
            }
            "items" => {
                if let Some(sheet) = &sheet {
                    out.insert("items".into(), sheet.get("items").cloned().unwrap_or(Value::Null));
                }
            }
            "skills" => {
                if let Some(sheet) = &sheet {
                    out.insert("skills".into(), sheet.get("skills").cloned().unwrap_or(Value::Null));
                }
            }
            "config" => {
                if let Some(sheet) = &sheet {
                    out.insert("config".into(), sheet.get("config").cloned().unwrap_or(Value::Null));
                }
            }
            "uptimes" => {
                let uptimes = sheet.as_ref().and_then(|sheet| sheet.get("uptimes")).cloned().unwrap_or(Value::Null);
                out.insert("uptimes".into(), uptimes);
            }
            "treeState" => {
                let answer = engine.call(&json!({ "cmd": "tree.state" }))?;
                out.insert("treeState".into(), answer.get("state").cloned().unwrap_or(Value::Null));
            }
            "checks" => {
                out.insert("checks".into(), checks_on(engine)?);
            }
            "combat" => {
                let mut answer = engine.call(&json!({ "cmd": "combat.get" }))?;
                strip_ok(&mut answer);
                out.insert("combat".into(), answer);
            }
            "parts" => {
                let mut answer = engine.call(&json!({ "cmd": "parts.export" }))?;
                strip_ok(&mut answer);
                out.insert("parts".into(), answer.get("parts").cloned().unwrap_or(answer));
            }
            _ => {}
        }
    }
    Ok(out)
}

fn evaluate_in_pool<L: ScratchLink>(
    engine: &mut L,
    baseline: &Baseline,
    operations: &[Value],
    settings_ops: &[Value],
    requested: &RequestedOutputs,
    limits: &WorkLimits,
    control: &WorkControl,
    remaining_operations: &mut usize,
) -> Result<Value, String> {
    let mut controlled = ControlledEngine { inner: engine, control };
    evaluate_in_pool_inner(&mut controlled, baseline, operations, settings_ops, requested, limits, control, remaining_operations)
}

fn evaluate_in_pool_inner<L: ScratchLink>(
    engine: &mut L,
    baseline: &Baseline,
    operations: &[Value],
    settings_ops: &[Value],
    requested: &RequestedOutputs,
    limits: &WorkLimits,
    control: &WorkControl,
    remaining_operations: &mut usize,
) -> Result<Value, String> {
    let baseline_name = baseline.name.as_deref().unwrap_or("Baseline");
    engine.load(&baseline.xml, baseline_name)?;
    let settings_result = apply_settings(engine, settings_ops, control);
    let before = engine.call(&json!({ "cmd": "summary" }))?["summary"].clone();
    let before_metrics = read_metric_details(engine, &requested.metrics)?;
    let outcome = if let Some(error) = &settings_result.error {
        let mut outcome = skip_all_operations_after_failure(operations, "a setting failed");
        outcome.errors.insert(0, error.clone());
        outcome
    } else if let Some(reason) = settings_result.stop {
        skip_all_operations(operations, reason)
    } else {
        execute_operations(engine, operations, control, remaining_operations, limits.max_operations)
    };
    let after = engine.call(&json!({ "cmd": "summary" }))?["summary"].clone();
    let after_metrics = read_metric_details(engine, &requested.metrics)?;

    let mut warnings: Vec<Value> = Vec::new();
    warnings.extend(requested.warnings.clone());
    warnings.extend(baseline.warnings.clone());
    if let Some(list) = after.get("warnings").and_then(Value::as_array) {
        warnings.extend(list.iter().cloned());
    }

    let summary_before_stats = before.get("stats").and_then(Value::as_object).cloned().unwrap_or_default();
    let summary_after_stats = after.get("stats").and_then(Value::as_object).cloned().unwrap_or_default();
    let mut before_stats = summary_before_stats.clone();
    let mut after_stats = summary_after_stats.clone();
    let mut before_values = Map::new();
    let mut after_values = Map::new();
    let mut delta_values = Map::new();
    if !requested.metrics.is_empty() {
        for metric in &requested.metrics {
            let (from_value, to_value) = match (&before_metrics, &after_metrics) {
                (Some(before_reading), Some(after_reading)) => (
                    before_reading.values.get(metric).filter(|value| !value.is_null()).cloned(),
                    after_reading.values.get(metric).filter(|value| !value.is_null()).cloned(),
                ),
                _ => (
                    summary_before_stats.get(metric).cloned(),
                    summary_after_stats.get(metric).cloned(),
                ),
            };
            let delta = match (from_value.as_ref().and_then(Value::as_f64), to_value.as_ref().and_then(Value::as_f64)) {
                (Some(from), Some(to)) => json!(to - from),
                _ => Value::Null,
            };
            if from_value.is_none() && to_value.is_none() {
                warnings.push(json!(format!("output metric '{metric}' was not found in metrics.values or the summary stats")));
            }
            if let Some(value) = &from_value {
                before_stats.insert(metric.clone(), value.clone());
            }
            if let Some(value) = &to_value {
                after_stats.insert(metric.clone(), value.clone());
            }
            before_values.insert(metric.clone(), from_value.unwrap_or(Value::Null));
            after_values.insert(metric.clone(), to_value.unwrap_or(Value::Null));
            delta_values.insert(metric.clone(), delta);
        }
    }
    let before_stats_value = Value::Object(before_stats);
    let after_stats_value = Value::Object(after_stats);
    let delta = numeric_delta(&before_stats_value, &after_stats_value);

    let mut answer = Map::new();
    answer.insert(
        "baseline".into(),
        json!({
            "source": baseline.source,
            "snapshotId": baseline.snapshot_id,
            "parentSnapshotId": baseline.parent_snapshot_id,
            "name": baseline.name,
            "xmlHash": baseline.xml_hash,
        }),
    );
    answer.insert("source".into(), json!(baseline.source));
    if let Some(character) = &baseline.character {
        answer.insert("character".into(), character.clone());
    }
    answer.insert("before".into(), json!({ "stats": before_stats_value, "summary": before }));
    answer.insert("after".into(), json!({ "stats": after_stats_value, "summary": after }));
    answer.insert("delta".into(), delta);
    let success = outcome.errors.is_empty() && outcome.truncated.is_none();
    answer.insert("results".into(), Value::Array(outcome.results));
    answer.insert("errors".into(), Value::Array(outcome.errors));
    if !outcome.skipped.is_empty() {
        answer.insert("skipped".into(), Value::Array(outcome.skipped));
    }
    if let Some(truncated) = outcome.truncated {
        answer.insert("truncated".into(), truncated);
    }
    if outcome.stop.as_deref() == Some("cancelled") {
        answer.insert("cancelled".into(), json!(true));
        answer.insert("partial".into(), json!(true));
        answer.insert("stopReason".into(), json!("cancelled"));
    } else if outcome.stop.as_deref() == Some("timeout") {
        answer.insert("timedOut".into(), json!(true));
        answer.insert("partial".into(), json!(true));
        answer.insert("stopReason".into(), json!("timeout"));
    } else if outcome.stop.as_deref() == Some("maxOperations") {
        answer.insert("stopReason".into(), json!("maxOperations"));
    } else if outcome.stop.as_deref() == Some("failed") {
        answer.insert("stopReason".into(), json!("failed"));
    }
    if !settings_ops.is_empty() {
        let applied = settings_result.error.is_none() && settings_result.stop.is_none();
        let mut settings = json!({
            "operations": settings_ops,
            "applied": applied,
            "results": settings_result.results,
        });
        if !settings_result.skipped.is_empty() {
            settings["skipped"] = json!(settings_result.skipped);
        }
        if let Some(error) = &settings_result.error {
            settings["error"] = error.clone();
        }
        answer.insert("settings".into(), settings);
    }
    answer.insert("success".into(), json!(success));
    answer.insert("operationCount".into(), json!(operations.len()));
    answer.insert("evaluatedOperations".into(), json!(outcome.evaluated));

    if !requested.metrics.is_empty() {
        answer.insert(
            "outputs".into(),
            json!({ "metrics": requested.metrics, "before": before_values, "after": after_values, "delta": delta_values }),
        );
    }
    let metric_info = after_metrics
        .as_ref()
        .map(|reading| reading.metric_info.clone())
        .filter(|info| !info.is_empty())
        .or_else(|| before_metrics.as_ref().map(|reading| reading.metric_info.clone()).filter(|info| !info.is_empty()));
    if let Some(info) = metric_info {
        answer.insert("metricInfo".into(), Value::Object(info));
    }
    let scenario = after_metrics.as_ref().and_then(|reading| reading.scenario.clone()).or_else(|| read_scenario(engine));
    if let Some(scenario) = scenario {
        answer.insert("scenario".into(), scenario);
    }
    for (key, value) in collect_outputs(engine, &requested.sections)? {
        answer.insert(key, value);
    }
    answer.insert("warnings".into(), Value::Array(warnings));
    Ok(Value::Object(answer))
}

fn requested_note(args: &Value) -> Option<String> {
    str_arg(args, &["note", "notes"]).map(str::to_string)
}

fn raw_operations(args: &Value) -> Result<Vec<Value>, String> {
    let Some(value) = args.get("operations").or_else(|| args.get("commands")) else {
        return Ok(Vec::new());
    };
    if value.is_null() {
        return Ok(Vec::new());
    }
    let items = value.as_array().ok_or_else(|| "'operations' must be a list of engine requests".to_string())?;
    Ok(items.clone())
}

fn evaluate_changes(shared: &Shared, args: &Value) -> Result<Value, String> {
    let operations = raw_operations(args)?;
    for operation in &operations {
        check_experiment_operation(operation)?;
    }
    let settings_input = args.get("settings").cloned().unwrap_or(Value::Null);
    let settings_ops = parse_settings(args.get("settings"))?;
    let requested = parse_outputs(args);
    let mut limits = parse_limits(args, false)?;
    let (requested_workers, worker_warnings) = parse_workers(args)?;
    limits.warnings.extend(worker_warnings);
    if requested_workers > 1 {
        limits.warnings.push(json!("evaluate_changes runs one sequential experiment; use evaluate_many to split alternatives across workers"));
    }
    let baseline = resolve_baseline(shared, args)?;
    let save_as = match args.get("returnSnapshot") {
        Some(Value::String(name)) if !name.trim().is_empty() => Some(name.trim().to_string()),
        _ => str_arg(args, &["saveAs", "snapshotName"]).map(str::to_string),
    };
    let snapshot_requested = save_as.is_some() || args.get("returnSnapshot").and_then(Value::as_bool).unwrap_or(false);
    let control = WorkControl::new(limits.max_duration_ms);
    let mut remaining_operations = limits.max_operations;
    let experiment_id = assistant_state::new_id("exp");

    let (mut computed, snapshot_xml, info) = shared
        .with_scratch(|pool| {
            let info = scratch_engine_info(pool);
            let cache_info = if snapshot_requested { None } else { Some(&info) };
            let computed = evaluate_with_cache(
                pool,
                &baseline,
                &operations,
                &settings_ops,
                &requested,
                &limits,
                &control,
                &mut remaining_operations,
                cache_info,
            )
            .map_err(pob_engine::Error::new)?;
            let saved = if snapshot_requested && can_save_result_snapshot(&computed) {
                let answer = pool.request(0, &json!({ "cmd": "save" }))?;
                let xml = answer["xml"].as_str().ok_or_else(|| pob_engine::Error::new("the engine answered without the resulting build's XML"))?.to_string();
                Some(xml)
            } else {
                None
            };
            Ok((computed, saved, info))
        })
        .map_err(|error| error.to_string())?;

    for warning in &limits.warnings {
        push_warning(&mut computed, warning.clone());
    }
    computed["experimentId"] = json!(experiment_id);
    computed["workers"] = json!(1);
    computed["workersRequested"] = json!(requested_workers);
    computed["versions"] = evaluation_versions(&info, &baseline);
    let active_identity = executing_identity(&info);

    if snapshot_requested && snapshot_xml.is_none() {
        computed["snapshotSaved"] = json!(false);
        computed["snapshotSkipped"] = json!(true);
        computed["snapshotSkippedReason"] = json!("the evaluation did not succeed; no resulting snapshot was saved");
        push_warning(&mut computed, json!("the resulting snapshot wasn't saved because the evaluation did not succeed"));
    }

    if let Some(xml) = snapshot_xml {
        let (timestamp, created_at) = assistant_state::now_timestamp();
        let name = save_as.unwrap_or_else(|| format!("Experiment snapshot ({experiment_id})"));
        let snapshot_id = assistant_state::new_id("snap");
        let mut snapshot = SnapshotRecord {
            id: snapshot_id.clone(),
            source: "experiment".to_string(),
            name,
            created_at,
            timestamp,
            engine_version: None,
            game_version: None,
            data_revision: None,
            lua_revision: None,
            lua_dirty: Value::Null,
            lua_checkout: None,
            fork_version: None,
            fork_revision: None,
            provenance_fields: ProvenanceFields::default(),
            xml_hash: assistant_state::hash_xml(&xml),
            xml,
            metadata: json!({
                "experimentId": experiment_id,
                "baseline": json!({ "source": baseline.source, "snapshotId": baseline.snapshot_id, "xmlHash": baseline.xml_hash }),
                "operations": operations.len(),
                "success": computed["success"],
            }),
            summary: computed.pointer("/after/summary").cloned(),
            note: requested_note(args),
        };
        apply_identity_to_snapshot(&mut snapshot, &active_identity);
        match assistant_state::save_snapshot(snapshot.clone()) {
            Ok(record) => {
                computed["snapshot"] = record.public_json(false);
                computed["snapshotId"] = json!(record.id);
                computed["snapshotSaved"] = json!(true);
            }
            Err(error) => {
                computed["snapshotSaved"] = json!(false);
                computed["snapshotError"] = json!(error);
                push_warning(&mut computed, json!(format!("the resulting snapshot couldn't be saved: {error}")));
            }
        }
    }

    let (timestamp, created_at) = assistant_state::now_timestamp();
    let mut record_settings = json!({ "input": settings_input, "operations": settings_ops });
    if let Some(value) = computed.pointer("/settings/applied") {
        record_settings["applied"] = value.clone();
    }
    if let Some(value) = computed.pointer("/settings/error") {
        record_settings["error"] = value.clone();
    }
    if let Some(value) = computed.pointer("/settings/skipped") {
        record_settings["skipped"] = value.clone();
    }
    let mut record = ExperimentRecord {
        id: experiment_id.clone(),
        kind: "evaluate_changes".to_string(),
        created_at,
        timestamp,
        baseline: baseline_record(&baseline),
        operations: operations.clone(),
        alternatives: Vec::new(),
        targets: Vec::new(),
        settings: record_settings,
        engine_version: None,
        game_version: None,
        data_revision: None,
        lua_revision: None,
        lua_dirty: Value::Null,
        lua_checkout: None,
        fork_version: None,
        fork_revision: None,
        provenance_fields: ProvenanceFields::default(),
        results: computed.clone(),
        notes: requested_note(args),
    };
    apply_identity_to_experiment(&mut record, &active_identity);
    match assistant_state::append_experiment(record) {
        Ok(()) => computed["experimentSaved"] = json!(true),
        Err(error) => {
            computed["experimentSaved"] = json!(false);
            computed["experimentError"] = json!(error);
            push_warning(&mut computed, json!(format!("the experiment couldn't be saved: {error}")));
        }
    }
    if let Some(text) = requested_note(args) {
        let (timestamp, created_at) = assistant_state::now_timestamp();
        let _ = assistant_state::append_note(NoteRecord {
            id: assistant_state::new_id("note"),
            created_at,
            timestamp,
            text,
            tags: vec!["evaluate_changes".to_string()],
            data: json!({ "experimentId": experiment_id }),
        });
    }
    Ok(with_ok(computed))
}

struct PreparedAlternative {
    id: String,
    operations: Vec<Value>,
    settings_input: Value,
    settings_ops: Vec<Value>,
    requested: RequestedOutputs,
    error: Option<String>,
}

fn prepare_alternative(value: &Value, index: usize) -> PreparedAlternative {
    let id = value
        .get("id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| format!("alt_{}", index + 1));
    let mut prepared = PreparedAlternative {
        id,
        operations: Vec::new(),
        settings_input: Value::Null,
        settings_ops: Vec::new(),
        requested: RequestedOutputs::default(),
        error: None,
    };
    let Some(fields) = value.as_object() else {
        prepared.error = Some("each alternative must be an object with id and operations".to_string());
        return prepared;
    };
    if let Some(operations) = fields.get("operations").or_else(|| fields.get("commands")) {
        if !operations.is_null() {
            match operations.as_array() {
                Some(items) => prepared.operations = items.clone(),
                None => {
                    prepared.error = Some("alternative operations must be a list of engine requests".to_string());
                    return prepared;
                }
            }
        }
    }
    for operation in &prepared.operations {
        if let Err(error) = check_experiment_operation(operation) {
            prepared.error = Some(error);
            return prepared;
        }
    }
    prepared.settings_input = fields.get("settings").cloned().unwrap_or(Value::Null);
    match parse_settings(fields.get("settings")) {
        Ok(ops) => prepared.settings_ops = ops,
        Err(error) => {
            prepared.error = Some(error);
            return prepared;
        }
    }
    prepared.requested = parse_outputs(value);
    prepared
}

fn evaluate_many_on_engine<L: ScratchLink>(
    engine: &mut L,
    baseline: &Baseline,
    prepared: &[PreparedAlternative],
    limits: &WorkLimits,
    control: &WorkControl,
    remaining_operations: &mut usize,
    info: Option<&Value>,
) -> Result<Value, String> {
    let total = prepared.len();
    let mut results = Vec::new();
    let mut hard_errors: Vec<Value> = Vec::new();
    let mut evaluated = 0usize;
    let mut skipped_alternatives = 0usize;
    let truncated_alternatives = total > limits.max_alternatives;
    let mut truncated_operations = false;
    let mut cancelled = false;
    let mut timed_out = false;
    let mut extra_warnings: Vec<Value> = Vec::new();
    if truncated_alternatives {
        extra_warnings.push(json!(format!("maxAlternatives limited evaluation to {} of {total}", limits.max_alternatives)));
    }

    for (index, alternative) in prepared.iter().enumerate() {
        if index >= limits.max_alternatives {
            results.push(json!({
                "id": alternative.id,
                "ok": false,
                "skipped": true,
                "error": format!("not evaluated: maxAlternatives limit ({}) reached", limits.max_alternatives),
            }));
            skipped_alternatives += 1;
            continue;
        }
        if let Some(reason) = control.stopped() {
            if reason == "cancelled" {
                cancelled = true;
            } else if reason == "timeout" {
                timed_out = true;
            }
            results.push(json!({
                "id": alternative.id,
                "ok": false,
                "skipped": true,
                "error": format!("not evaluated: {reason}"),
            }));
            skipped_alternatives += 1;
            continue;
        }
        if let Some(error) = &alternative.error {
            hard_errors.push(json!({ "id": alternative.id, "error": error }));
            results.push(json!({ "id": alternative.id, "ok": false, "error": error }));
            continue;
        }
        if !alternative.operations.is_empty() && *remaining_operations == 0 {
            truncated_operations = true;
            truncation_reason(limits.max_operations, &mut extra_warnings, "maxOperations");
            results.push(json!({
                "id": alternative.id,
                "ok": false,
                "skipped": true,
                "error": format!("not run: maxOperations limit ({}) reached", limits.max_operations),
            }));
            skipped_alternatives += 1;
            continue;
        }
        evaluated += 1;
        match evaluate_with_cache(
            engine,
            baseline,
            &alternative.operations,
            &alternative.settings_ops,
            &alternative.requested,
            limits,
            control,
            remaining_operations,
            info,
        ) {
            Ok(mut value) => {
                let alternative_ok = value.get("success").and_then(Value::as_bool).unwrap_or(false);
                if value.get("truncated").is_some() {
                    if let Some(reason) = value.get("stopReason").and_then(Value::as_str) {
                        if reason == "cancelled" {
                            cancelled = true;
                        } else if reason == "timeout" {
                            timed_out = true;
                        } else if reason == "maxOperations" {
                            truncated_operations = true;
                        }
                    } else {
                        truncated_operations = true;
                    }
                }
                if let Some(fields) = value.as_object_mut() {
                    fields.insert("id".into(), json!(alternative.id));
                    fields.insert("ok".into(), json!(alternative_ok));
                }
                results.push(value);
            }
            Err(error) => {
                hard_errors.push(json!({ "id": alternative.id, "error": error }));
                results.push(json!({ "id": alternative.id, "ok": false, "error": error }));
            }
        }
    }

    Ok(many_answer(
        baseline,
        total,
        results,
        hard_errors,
        evaluated,
        skipped_alternatives,
        truncated_alternatives,
        truncated_operations,
        cancelled,
        timed_out,
        remaining_operations,
        &extra_warnings,
        limits,
    ))
}

#[allow(clippy::too_many_arguments)]
fn many_answer(
    baseline: &Baseline,
    total: usize,
    results: Vec<Value>,
    hard_errors: Vec<Value>,
    evaluated: usize,
    skipped_alternatives: usize,
    truncated_alternatives: bool,
    truncated_operations: bool,
    cancelled: bool,
    timed_out: bool,
    remaining_operations: &usize,
    extra_warnings: &[Value],
    limits: &WorkLimits,
) -> Value {
    let all_ok = results.iter().all(|entry| entry.get("ok").and_then(Value::as_bool) == Some(true));
    let mut answer = Map::new();
    answer.insert(
        "baseline".into(),
        json!({
            "source": baseline.source,
            "snapshotId": baseline.snapshot_id,
            "parentSnapshotId": baseline.parent_snapshot_id,
            "name": baseline.name,
            "xmlHash": baseline.xml_hash,
        }),
    );
    answer.insert("source".into(), json!(baseline.source));
    if let Some(character) = &baseline.character {
        answer.insert("character".into(), character.clone());
    }
    answer.insert("total".into(), json!(total));
    answer.insert("evaluated".into(), json!(evaluated));
    answer.insert("alternatives".into(), Value::Array(results));
    answer.insert("success".into(), json!(all_ok && !truncated_alternatives && !truncated_operations && !cancelled && !timed_out));
    if !hard_errors.is_empty() {
        answer.insert("errors".into(), Value::Array(hard_errors));
    }
    if truncated_alternatives || truncated_operations || cancelled || timed_out {
        let mut truncated = Map::new();
        if truncated_alternatives {
            truncated.insert(
                "alternatives".into(),
                json!({
                    "total": total,
                    "limit": limits.max_alternatives,
                    "evaluated": evaluated,
                    "skipped": skipped_alternatives,
                }),
            );
        }
        if truncated_operations {
            truncated.insert(
                "operations".into(),
                json!({
                    "limit": limits.max_operations,
                    "evaluated": limits.max_operations.saturating_sub(*remaining_operations),
                }),
            );
        }
        let reason = if cancelled {
            Some("cancelled")
        } else if timed_out {
            Some("timeout")
        } else if truncated_operations {
            Some("maxOperations")
        } else {
            Some("maxAlternatives")
        };
        if let Some(reason) = reason {
            truncated.insert("reason".into(), json!(reason));
        }
        answer.insert("truncated".into(), Value::Object(truncated));
    }
    if cancelled {
        answer.insert("cancelled".into(), json!(true));
    }
    if timed_out {
        answer.insert("timedOut".into(), json!(true));
    }
    let mut warnings: Vec<Value> = baseline.warnings.clone();
    warnings.extend(extra_warnings.iter().cloned());
    warnings.extend(limits.warnings.clone());
    answer.insert("warnings".into(), Value::Array(warnings));
    Value::Object(answer)
}

fn truncation_reason(_limit: usize, warnings: &mut Vec<Value>, reason: &str) {
    if !warnings.iter().any(|entry| entry.as_str() == Some(reason)) {
        warnings.push(json!(reason));
    }
}

fn can_save_result_snapshot(result: &Value) -> bool {
    result.get("success").and_then(Value::as_bool) == Some(true)
}

fn check_unique_alternative_ids(prepared: &[PreparedAlternative]) -> Result<(), String> {
    let mut seen = HashSet::new();
    for alternative in prepared {
        if !seen.insert(alternative.id.clone()) {
            return Err(format!("evaluate_many has duplicate alternative id '{}'", alternative.id));
        }
    }
    Ok(())
}


fn parse_workers(args: &Value) -> Result<(usize, Vec<Value>), String> {
    let mut warnings = Vec::new();
    let allowed = crate::session::max_scratch_workers();
    let requested = number_arg(args, &["workers"])?;
    let workers = match requested {
        None => 1,
        Some(0) => {
            warnings.push(json!("workers 0 uses 1 worker"));
            1
        }
        Some(value) if value as usize > allowed => {
            warnings.push(json!(format!("workers is capped at {allowed} available worker engines")));
            allowed
        }
        Some(value) => value as usize,
    };
    Ok((workers, warnings))
}

struct WorkerMessage {
    engine: usize,
    request: Value,
    reply: std::sync::mpsc::Sender<pob_engine::Pending>,
}

/// One scratch engine reached through the coordinator thread that owns the Pool. Requests for different
/// engines can be in flight at once; each worker waits for its own Pending reply.
struct WorkerLink {
    sender: std::sync::mpsc::Sender<WorkerMessage>,
    engine: usize,
}

impl ScratchLink for WorkerLink {
    fn load(&mut self, xml: &str, name: &str) -> Result<Value, String> {
        let answer = self.call(&json!({ "cmd": "load", "xml": xml, "name": name }))?;
        Ok(answer.get("summary").cloned().unwrap_or(Value::Null))
    }

    fn call(&mut self, request: &Value) -> Result<Value, String> {
        let (reply_tx, reply_rx) = std::sync::mpsc::channel();
        self.sender
            .send(WorkerMessage { engine: self.engine, request: request.clone(), reply: reply_tx })
            .map_err(|_| "the scratch coordinator stopped".to_string())?;
        let pending = reply_rx.recv().map_err(|_| "the scratch coordinator stopped".to_string())?;
        pending.wait().map_err(|error| error.to_string())
    }
}

#[derive(Default)]
struct ParallelFlags {
    cancelled: bool,
    timed_out: bool,
    truncated_operations: bool,
}

#[allow(clippy::too_many_arguments)]
fn evaluate_many_parallel(
    pool: &Pool,
    workers: usize,
    baseline: &Baseline,
    prepared: &[PreparedAlternative],
    limits: &WorkLimits,
    control: &WorkControl,
    remaining_operations: &mut usize,
    info: Option<&Value>,
) -> Result<Value, String> {
    let total = prepared.len();
    let workers = workers.clamp(1, pool.len().max(1));
    let truncated_alternatives = total > limits.max_alternatives;
    let mut extra_warnings: Vec<Value> = Vec::new();
    if truncated_alternatives {
        extra_warnings.push(json!(format!("maxAlternatives limited evaluation to {} of {total}", limits.max_alternatives)));
    }
    let mut slots: Vec<Option<Value>> = vec![None; total];
    let mut hard_errors: Vec<(usize, Value)> = Vec::new();
    let mut planning_skipped = 0usize;
    let mut flags = ParallelFlags::default();
    let mut budget = *remaining_operations;
    let mut eval_indices: Vec<(usize, usize)> = Vec::new();
    for (index, alternative) in prepared.iter().enumerate() {
        if index >= limits.max_alternatives {
            slots[index] = Some(json!({
                "id": alternative.id,
                "ok": false,
                "skipped": true,
                "error": format!("not evaluated: maxAlternatives limit ({}) reached", limits.max_alternatives),
            }));
            planning_skipped += 1;
            continue;
        }
        if let Some(reason) = control.stopped() {
            if reason == "cancelled" {
                flags.cancelled = true;
            } else if reason == "timeout" {
                flags.timed_out = true;
            }
            slots[index] = Some(json!({
                "id": alternative.id,
                "ok": false,
                "skipped": true,
                "error": format!("not evaluated: {reason}"),
            }));
            planning_skipped += 1;
            continue;
        }
        if let Some(error) = &alternative.error {
            hard_errors.push((index, json!({ "id": alternative.id, "error": error })));
            slots[index] = Some(json!({ "id": alternative.id, "ok": false, "error": error }));
            continue;
        }
        if !alternative.operations.is_empty() && budget == 0 {
            if !flags.truncated_operations {
                flags.truncated_operations = true;
                truncation_reason(limits.max_operations, &mut extra_warnings, "maxOperations");
            }
            slots[index] = Some(json!({
                "id": alternative.id,
                "ok": false,
                "skipped": true,
                "error": format!("not run: maxOperations limit ({}) reached", limits.max_operations),
            }));
            planning_skipped += 1;
            continue;
        }
        let quota = if alternative.operations.is_empty() { 0 } else { alternative.operations.len().min(budget) };
        budget -= quota;
        eval_indices.push((index, quota));
    }
    let leftover = AtomicUsize::new(budget);
    let evaluated = AtomicUsize::new(0);
    let cancelled_skips = AtomicUsize::new(0);
    let results = Mutex::new(slots);
    let errors = Mutex::new(hard_errors);
    let flags = Mutex::new(flags);
    let next_index = AtomicUsize::new(0);
    let worker_count = workers.min(eval_indices.len().max(1));
    if !eval_indices.is_empty() {
        let (tx, rx) = std::sync::mpsc::channel::<WorkerMessage>();
        {
            let pool = pool;
            thread::scope(|scope| {
                for slot in 0..worker_count {
                    let tx = tx.clone();
                    let results = &results;
                    let errors = &errors;
                    let flags = &flags;
                    let leftover = &leftover;
                    let evaluated = &evaluated;
                    let cancelled_skips = &cancelled_skips;
                    let next_index = &next_index;
                    let eval_indices = &eval_indices;
                    scope.spawn(move || {
                        let mut link = WorkerLink { sender: tx, engine: slot };
                        loop {
                            let pos = next_index.fetch_add(1, Ordering::SeqCst);
                            let Some(&(index, quota)) = eval_indices.get(pos) else { break };
                            let alternative = &prepared[index];
                            if let Some(reason) = control.stopped() {
                                let mut current = flags.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
                                if reason == "cancelled" {
                                    current.cancelled = true;
                                } else if reason == "timeout" {
                                    current.timed_out = true;
                                }
                                drop(current);
                                leftover.fetch_add(quota, Ordering::SeqCst);
                                cancelled_skips.fetch_add(1, Ordering::SeqCst);
                                results.lock().unwrap_or_else(|poisoned| poisoned.into_inner())[index] = Some(json!({
                                    "id": alternative.id,
                                    "ok": false,
                                    "skipped": true,
                                    "error": format!("not evaluated: {reason}"),
                                }));
                                continue;
                            }
                            evaluated.fetch_add(1, Ordering::SeqCst);
                            let mut local_remaining = quota;
                            let outcome = evaluate_with_cache(
                                &mut link,
                                baseline,
                                &alternative.operations,
                                &alternative.settings_ops,
                                &alternative.requested,
                                limits,
                                control,
                                &mut local_remaining,
                                info,
                            );
                            if local_remaining > 0 {
                                leftover.fetch_add(local_remaining, Ordering::SeqCst);
                            }
                            match outcome {
                                Ok(mut value) => {
                                    let alternative_ok = value.get("success").and_then(Value::as_bool).unwrap_or(false);
                                    let mut stop_reason_update = None;
                                    if value.get("truncated").is_some() {
                                        if let Some(reason) = value.get("stopReason").and_then(Value::as_str) {
                                            match reason {
                                                "cancelled" | "timeout" => stop_reason_update = Some(reason.to_string()),
                                                "maxOperations" => flags.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).truncated_operations = true,
                                                _ => {}
                                            }
                                        } else {
                                            flags.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).truncated_operations = true;
                                        }
                                    }
                                    if let Some(reason) = stop_reason_update {
                                        let mut current = flags.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
                                        if reason == "cancelled" {
                                            current.cancelled = true;
                                        } else {
                                            current.timed_out = true;
                                        }
                                    }
                                    if let Some(fields) = value.as_object_mut() {
                                        fields.insert("id".into(), json!(alternative.id));
                                        fields.insert("ok".into(), json!(alternative_ok));
                                    }
                                    results.lock().unwrap_or_else(|poisoned| poisoned.into_inner())[index] = Some(value);
                                }
                                Err(error) => {
                                    errors.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).push((index, json!({ "id": alternative.id, "error": error })));
                                    results.lock().unwrap_or_else(|poisoned| poisoned.into_inner())[index] = Some(json!({ "id": alternative.id, "ok": false, "error": error }));
                                }
                            }
                        }
                    });
                }
                drop(tx);
                while let Ok(message) = rx.recv() {
                    let pending = pool.send(message.engine, &message.request);
                    let _ = message.reply.send(pending);
                }
            });
        }
    }
    let results_guard = results.into_inner().unwrap_or_else(|poisoned| poisoned.into_inner());
    let results: Vec<Value> = results_guard
        .into_iter()
        .enumerate()
        .map(|(index, entry)| entry.unwrap_or_else(|| json!({
            "id": prepared[index].id,
            "ok": false,
            "skipped": true,
            "error": "not evaluated: stopped",
        })))
        .collect();
    let mut hard_errors = errors.into_inner().unwrap_or_else(|poisoned| poisoned.into_inner());
    hard_errors.sort_by_key(|(index, _)| *index);
    let hard_errors: Vec<Value> = hard_errors.into_iter().map(|(_, value)| value).collect();
    let final_flags = flags.into_inner().unwrap_or_else(|poisoned| poisoned.into_inner());
    let evaluated = evaluated.into_inner();
    let planning_skipped = planning_skipped + cancelled_skips.into_inner();
    *remaining_operations = leftover.into_inner();
    Ok(many_answer(
        baseline,
        total,
        results,
        hard_errors,
        evaluated,
        planning_skipped,
        truncated_alternatives,
        final_flags.truncated_operations,
        final_flags.cancelled,
        final_flags.timed_out,
        remaining_operations,
        &extra_warnings,
        limits,
    ))
}

fn evaluate_many(shared: &Shared, args: &Value) -> Result<Value, String> {
    let raw_alternatives = args
        .get("alternatives")
        .and_then(Value::as_array)
        .ok_or_else(|| "evaluate_many needs 'alternatives', a list of objects with id and operations".to_string())?;
    if raw_alternatives.is_empty() {
        return Err("evaluate_many needs at least one alternative".to_string());
    }
    let mut limits = parse_limits(args, true)?;
    let (workers, worker_warnings) = parse_workers(args)?;
    limits.warnings.extend(worker_warnings);
    let baseline = resolve_baseline(shared, args)?;
    let prepared: Vec<PreparedAlternative> = raw_alternatives.iter().enumerate().map(|(index, value)| prepare_alternative(value, index)).collect();
    check_unique_alternative_ids(&prepared)?;
    let control = WorkControl::new(limits.max_duration_ms);
    let mut remaining_operations = limits.max_operations;
    let experiment_id = assistant_state::new_id("exp");
    let planned_operations: usize = prepared
        .iter()
        .enumerate()
        .filter(|(index, alternative)| *index < limits.max_alternatives && alternative.error.is_none())
        .map(|(_, alternative)| alternative.operations.len())
        .sum();
    let requested_worker_count = workers.min(prepared.len().max(1));
    let used_workers = if requested_worker_count > 1 && planned_operations > limits.max_operations {
        limits.warnings.push(json!("workers fell back to 1 because maxOperations can truncate alternatives; serial order is preserved"));
        1
    } else {
        requested_worker_count
    };

    let (mut answer, info) = shared
        .with_scratch_workers(used_workers, |pool| {
            let info = scratch_engine_info(pool);
            let answer = if used_workers > 1 {
                evaluate_many_parallel(pool, used_workers, &baseline, &prepared, &limits, &control, &mut remaining_operations, Some(&info))
            } else {
                evaluate_many_on_engine(pool, &baseline, &prepared, &limits, &control, &mut remaining_operations, Some(&info))
            }
            .map_err(pob_engine::Error::new)?;
            Ok((answer, info))
        })
        .map_err(|error| error.to_string())?;
    answer["workers"] = json!(used_workers);
    answer["workersRequested"] = json!(workers);
    answer["experimentId"] = json!(experiment_id);
    answer["versions"] = evaluation_versions(&info, &baseline);
    let active_identity = executing_identity(&info);

    let (timestamp, created_at) = assistant_state::now_timestamp();
    let mut record = ExperimentRecord {
        id: experiment_id.clone(),
        kind: "evaluate_many".to_string(),
        created_at,
        timestamp,
        baseline: baseline_record(&baseline),
        operations: Vec::new(),
        alternatives: raw_alternatives.clone(),
        targets: Vec::new(),
        settings: json!({ "input": args.get("settings").cloned().unwrap_or(Value::Null), "note": requested_note(args) }),
        engine_version: None,
        game_version: None,
        data_revision: None,
        lua_revision: None,
        lua_dirty: Value::Null,
        lua_checkout: None,
        fork_version: None,
        fork_revision: None,
        provenance_fields: ProvenanceFields::default(),
        results: answer.clone(),
        notes: requested_note(args),
    };
    apply_identity_to_experiment(&mut record, &active_identity);
    match assistant_state::append_experiment(record) {
        Ok(()) => answer["experimentSaved"] = json!(true),
        Err(error) => {
            answer["experimentSaved"] = json!(false);
            answer["experimentError"] = json!(error);
            push_warning(&mut answer, json!(format!("the experiment couldn't be saved: {error}")));
        }
    }
    Ok(with_ok(answer))
}

fn create_snapshot(shared: &Shared, args: &Value) -> Result<Value, String> {
    let xml_arg = str_arg(args, &["xml"]).map(str::to_string);
    let reference = str_arg(args, &["reference"]).map(str::to_string);
    let snapshot_clone = snapshot_id(args);
    let character_spec = parse_character_spec(args)?;
    let parts = args.get("parts").or_else(|| args.get("data")).filter(|value| !value.is_null());
    let explicit_source = str_arg(args, &["source"]);
    let mut source_candidates = Vec::new();
    if xml_arg.is_some() {
        source_candidates.push("xml");
    }
    if reference.is_some() {
        source_candidates.push("reference");
    }
    if character_spec.is_some() {
        source_candidates.push("character");
    }
    if parts.is_some() || str_arg(args, &["base"]).is_some() {
        source_candidates.push("parts");
    }
    if snapshot_clone.is_some() && source_candidates.is_empty() {
        source_candidates.push("snapshot");
    }
    if source_candidates.len() > 1 {
        return Err("create_snapshot accepts one source (xml, reference, character, parts or snapshot)".to_string());
    }
    let source = explicit_source.map(str::to_string).or_else(|| source_candidates.first().map(|value| value.to_string())).unwrap_or_else(|| "open".to_string());
    let mut metadata = Map::new();
    let mut default_name: Option<String> = None;
    let xml = match source.as_str() {
        "open" => {
            metadata.insert("source".into(), json!("open"));
            shared.open_xml().map_err(|error| error.to_string())?
        }
        "xml" => {
            let xml = xml_arg.ok_or_else(|| "create_snapshot source 'xml' needs 'xml'".to_string())?;
            if !xml.contains("<PathOfBuilding") {
                return Err("the supplied XML isn't a Path of Building build".to_string());
            }
            metadata.insert("source".into(), json!("xml"));
            default_name = Some("XML snapshot".to_string());
            xml
        }
        "reference" => {
            let reference = reference.ok_or_else(|| "create_snapshot source 'reference' needs a 'reference' link or code".to_string())?;
            let xml = resolve_reference(shared, &reference)?;
            metadata.insert("reference".into(), json!(reference));
            default_name = Some("Reference snapshot".to_string());
            xml
        }
        "character" => {
            let spec = character_spec.ok_or_else(|| "create_snapshot source 'character' needs 'character'".to_string())?;
            let (xml, meta, name) = xml_from_character(shared, &spec)?;
            metadata.insert("character".into(), meta);
            default_name = Some(name);
            xml
        }
        "parts" => {
            let parts = parts.ok_or_else(|| "create_snapshot source 'parts' needs 'parts'".to_string())?;
            let base_id = str_arg(args, &["base", "snapshot", "snapshotId"]).map(str::to_string);
            let (base_xml, base_name, parent) = match &base_id {
                Some(id) => {
                    let record = assistant_state::load_snapshot(id)?;
                    (record.xml, record.name, Some(id.clone()))
                }
                None => (shared.open_xml().map_err(|error| error.to_string())?, "Open build".to_string(), None),
            };
            let which = args.get("which").filter(|value| value.is_array());
            let xml = parts_xml(shared, &base_xml, &base_name, parts, which)?;
            metadata.insert("baseSnapshot".into(), json!(parent));
            metadata.insert("which".into(), which.cloned().unwrap_or(Value::Null));
            default_name = Some("Parts snapshot".to_string());
            xml
        }
        "snapshot" => {
            let id = snapshot_clone.ok_or_else(|| "create_snapshot source 'snapshot' needs a snapshot id".to_string())?;
            let record = assistant_state::load_snapshot(&id)?;
            metadata.insert("parentSnapshot".into(), json!(id));
            default_name = Some(record.name.clone());
            record.xml
        }
        other => return Err(format!("unknown snapshot source '{other}' (expected open, character, xml, parts, reference or snapshot)")),
    };
    if let Some(user) = args.get("metadata").and_then(Value::as_object) {
        for (key, value) in user {
            metadata.insert(key.clone(), value.clone());
        }
    }
    let name = str_arg(args, &["name"]).map(str::to_string).or(default_name).unwrap_or_else(|| "Snapshot".to_string());
    let (summary, info) = shared
        .with_scratch(|pool| {
            let summary = pool.load_build(&xml, &name)?;
            let info = scratch_engine_info(pool);
            Ok((summary, info))
        })
        .map_err(|error| format!("couldn't capture snapshot: {error}"))?;
    let id = str_arg(args, &["id"]).map(str::to_string).unwrap_or_else(|| assistant_state::new_id("snap"));
    let (timestamp, created_at) = assistant_state::now_timestamp();
    let active_identity = executing_identity(&info);
    let mut record = SnapshotRecord {
        id: id.clone(),
        source,
        name,
        created_at,
        timestamp,
        engine_version: None,
        game_version: None,
        data_revision: None,
        lua_revision: None,
        lua_dirty: Value::Null,
        lua_checkout: None,
        fork_version: None,
        fork_revision: None,
        provenance_fields: ProvenanceFields::default(),
        xml_hash: assistant_state::hash_xml(&xml),
        xml,
        metadata: Value::Object(metadata),
        summary: Some(summary),
        note: requested_note(args),
    };
    apply_identity_to_snapshot(&mut record, &active_identity);
    let saved = assistant_state::save_snapshot(record)?;
    let include_xml = args.get("includeXml").and_then(Value::as_bool).unwrap_or(false);
    Ok(with_ok(json!({
        "id": saved.id,
        "snapshotId": saved.id,
        "snapshot": saved.public_json(include_xml),
    })))
}

fn release_snapshot(args: &Value) -> Result<Value, String> {
    let id = str_arg(args, &["id", "snapshot", "snapshotId"]).ok_or_else(|| "release_snapshot needs a snapshot 'id'".to_string())?;
    let (released, dependents) = assistant_state::release_snapshot_detailed(id)?;
    Ok(with_ok(json!({
        "id": released.id,
        "released": true,
        "dependents": dependents,
        "preservedDependencies": dependents,
    })))
}

fn item_name(raw: &str) -> String {
    let lines: Vec<&str> = raw.lines().collect();
    if lines.len() >= 3 && lines[0].starts_with("Rarity:") {
        if lines[0].contains("RARE") || lines[0].contains("UNIQUE") || lines[0].contains("RELIC") {
            return format!("{}, {}", lines[1], lines[2]);
        }
        return lines[1].to_string();
    }
    lines.first().copied().unwrap_or("item").to_string()
}

fn diff_parts(base: &Value, other: &Value) -> Value {
    let mut item_changes = Vec::new();
    let items = |parts: &Value| -> std::collections::HashMap<String, String> {
        let mut map = std::collections::HashMap::new();
        for entry in parts["items"].as_array().into_iter().flatten() {
            if let (Some(slot), Some(raw)) = (entry["slot"].as_str(), entry["raw"].as_str()) {
                map.insert(slot.to_string(), raw.to_string());
            }
        }
        map
    };
    let mine = items(base);
    let theirs = items(other);
    let mut slots: Vec<&String> = mine.keys().chain(theirs.keys()).collect();
    slots.sort();
    slots.dedup();
    for slot in slots {
        if mine.get(slot) != theirs.get(slot) {
            item_changes.push(json!({
                "slot": slot,
                "base": mine.get(slot).map(|raw| item_name(raw)),
                "target": theirs.get(slot).map(|raw| item_name(raw)),
            }));
        }
    }
    let hash_set = |parts: &Value| -> BTreeSet<i64> {
        parts["tree"]["hashList"].as_array().into_iter().flatten().filter_map(Value::as_i64).collect()
    };
    let our_nodes = hash_set(base);
    let their_nodes = hash_set(other);
    let added: Vec<i64> = their_nodes.difference(&our_nodes).copied().collect();
    let removed: Vec<i64> = our_nodes.difference(&their_nodes).copied().collect();
    let skill_names = |parts: &Value| -> Vec<String> {
        let mut list = Vec::new();
        for group in parts["skills"].as_array().into_iter().flatten() {
            let mut names = Vec::new();
            for gem in group["gems"].as_array().into_iter().flatten() {
                let id = gem["id"].as_str().unwrap_or("?").rsplit('/').next().unwrap_or("?").to_string();
                names.push(id);
            }
            list.push(names.join("+"));
        }
        list
    };
    json!({
        "items": item_changes,
        "tree": {
            "base": our_nodes.len(),
            "target": their_nodes.len(),
            "added": added,
            "removed": removed,
            "class": other["tree"]["classId"],
            "ascendancy": other["tree"]["ascendClassId"],
        },
        "skills": { "base": skill_names(base), "target": skill_names(other) },
        "level": { "base": base["level"]["level"], "target": other["level"]["level"] },
    })
}

fn settings_differences(base: &Value, other: &Value) -> Value {
    let mut out = Map::new();
    let mut all_equal = true;
    for key in ["config", "uptimes", "combat"] {
        let base_value = base.get(key).cloned().unwrap_or(Value::Null);
        let target_value = other.get(key).cloned().unwrap_or(Value::Null);
        let differs = base_value != target_value;
        all_equal &= !differs;
        let mut entry = Map::new();
        entry.insert("differs".into(), json!(differs));
        if differs {
            entry.insert("base".into(), base_value);
            entry.insert("target".into(), target_value);
        }
        out.insert(key.to_string(), Value::Object(entry));
    }
    out.insert("equal".into(), json!(all_equal));
    Value::Object(out)
}

fn selected_parts(parts: &Value, include: &[String]) -> Option<Value> {
    if include.iter().any(|section| section == "parts" || section == "allParts") {
        return Some(parts.clone());
    }
    let mut selected = Map::new();
    for key in ["items", "tree", "skills", "config", "level", "uptimes", "combat"] {
        if include.iter().any(|section| section == key) {
            if let Some(value) = parts.get(key) {
                selected.insert(key.to_string(), value.clone());
            }
        }
    }
    if selected.is_empty() {
        None
    } else {
        Some(Value::Object(selected))
    }
}

struct CompareInput {
    kind: &'static str,
    id: Option<String>,
    source: String,
    name: Option<String>,
    load: Result<String, String>,
}

fn snapshot_compare_input(id: String) -> CompareInput {
    match assistant_state::load_snapshot(&id) {
        Ok(record) => CompareInput {
            kind: "snapshot",
            id: Some(id),
            source: "snapshot".to_string(),
            name: Some(record.name.clone()),
            load: Ok(record.xml),
        },
        Err(error) => CompareInput { kind: "snapshot", id: Some(id.clone()), source: "snapshot".to_string(), name: None, load: Err(error) },
    }
}

fn reference_compare_input(shared: &Shared, reference: String) -> CompareInput {
    let load = resolve_reference(shared, &reference);
    CompareInput { kind: "reference", id: None, source: reference, name: None, load }
}

fn metric_values_for(reading: Option<&MetricReading>, stats: Option<&Value>, metrics: &[String]) -> Map<String, Value> {
    let stats_map = stats.and_then(Value::as_object);
    let mut values = Map::new();
    for metric in metrics {
        let value = match reading {
            Some(reading) => reading.values.get(metric).cloned().unwrap_or(Value::Null),
            None => stats_map.and_then(|map| map.get(metric)).cloned().unwrap_or(Value::Null),
        };
        values.insert(metric.clone(), value);
    }
    values
}

fn metric_deltas(base: &Map<String, Value>, target: &Map<String, Value>, metrics: &[String]) -> Map<String, Value> {
    let mut deltas = Map::new();
    for metric in metrics {
        let delta = match (base.get(metric).and_then(Value::as_f64), target.get(metric).and_then(Value::as_f64)) {
            (Some(base_value), Some(target_value)) => json!(target_value - base_value),
            _ => Value::Null,
        };
        deltas.insert(metric.clone(), delta);
    }
    deltas
}

fn metric_scenario(reading: Option<&MetricReading>, settings_aligned: Option<bool>, align_settings: bool) -> Value {
    let mut scenario = reading
        .and_then(|reading| reading.scenario.clone())
        .filter(Value::is_object)
        .unwrap_or_else(|| json!({}));
    if let Some(fields) = scenario.as_object_mut() {
        fields.insert("alignSettings".into(), json!(align_settings));
        if let Some(aligned) = settings_aligned {
            fields.insert("settingsAligned".into(), json!(aligned));
        }
        fields.insert("valueSource".into(), json!("metrics.values (build.calcsTab.mainOutput current configured state)"));
        fields.insert("averaged".into(), json!(false));
    }
    scenario
}

fn compare_snapshots(shared: &Shared, args: &Value) -> Result<Value, String> {
    let base_arg = str_arg(args, &["base", "baseline"]).map(str::to_string);
    let mut snapshot_ids = string_array(args.get("snapshots"));
    let reference_strings = string_array(args.get("references"));
    if base_arg.is_none() && snapshot_ids.is_empty() && reference_strings.is_empty() {
        return Err("compare_snapshots needs snapshot ids and/or references".to_string());
    }
    let base_input = match &base_arg {
        Some(base) => {
            if snapshot_ids.iter().any(|id| id == base) {
                snapshot_ids.retain(|id| id != base);
            }
            match assistant_state::load_snapshot(base) {
                Ok(_) => snapshot_compare_input(base.clone()),
                Err(error) if error.starts_with("no snapshot") => reference_compare_input(shared, base.clone()),
                Err(error) => return Err(error),
            }
        }
        None if !snapshot_ids.is_empty() => {
            let base = snapshot_ids.remove(0);
            snapshot_compare_input(base)
        }
        None => CompareInput {
            kind: "open",
            id: None,
            source: "open".to_string(),
            name: None,
            load: shared.open_xml().map_err(|error| error.to_string()),
        },
    };
    let base_xml = base_input.load.as_ref().map_err(|error| format!("couldn't resolve the comparison baseline: {error}"))?.clone();
    let base_name = base_input.name.clone().unwrap_or_else(|| "Comparison baseline".to_string());

    let mut targets: Vec<CompareInput> = snapshot_ids.into_iter().map(snapshot_compare_input).collect();
    targets.extend(reference_strings.into_iter().map(|reference| reference_compare_input(shared, reference)));
    if targets.is_empty() {
        return Err("compare_snapshots needs at least one target snapshot or reference besides the baseline".to_string());
    }

    let include = string_array(args.get("include"));
    let requested_metrics = string_array(args.get("metrics"));
    let stat = str_arg(args, &["stats", "stat"]).map(str::to_string);
    let align_settings = args.get("alignSettings").and_then(Value::as_bool).unwrap_or(true);
    let include_checks = include.iter().any(|section| section == "checks");
    let base_kind = base_input.kind;
    let base_id = base_input.id.clone();
    let base_source = base_input.source.clone();
    let base_xml_record = base_xml.clone();
    let base_versions_record = base_id.as_deref().and_then(|id| assistant_state::load_snapshot(id).ok());
    let base_identity = match &base_versions_record {
        Some(record) => VersionIdentity::from_stored_json(&record.stored_identity_json()),
        None => shared_versions(shared),
    };
    let base_xml_hash = assistant_state::hash_xml(&base_xml_record);

    let (mut answer, info, target_records) = shared
        .with_scratch(|pool| {
            pool.load_build(&base_xml, &base_name)?;
            let base_summary = pool.request(0, &json!({ "cmd": "summary" }))?["summary"].clone();
            let base_parts = pool.request(0, &json!({ "cmd": "parts.export" }))?["parts"].clone();
            let base_checks = if include_checks { Some(checks_on(pool).map_err(pob_engine::Error::new)?) } else { None };
            let mut metrics = requested_metrics.clone();
            if let Some(stat) = &stat {
                if !metrics.iter().any(|entry| entry == stat) {
                    metrics.push(stat.clone());
                }
            }
            if metrics.is_empty() {
                if let Some(stats) = base_summary["stats"].as_object() {
                    metrics = stats.keys().cloned().collect();
                    metrics.sort();
                }
            }
            let base_reading = read_metric_details(pool, &metrics).map_err(pob_engine::Error::new)?;
            let base_values = metric_values_for(base_reading.as_ref(), base_summary.get("stats"), &metrics);
            let base_metric_info = base_reading.as_ref().map(|reading| reading.metric_info.clone()).unwrap_or_default();
            let mut merged_metric_info = base_metric_info.clone();
            let mut comparisons = Vec::new();
            let mut target_records: Vec<Value> = Vec::new();
            for target in targets {
                let Some(xml) = target.load.clone().ok() else {
                    comparisons.push(json!({
                        "kind": target.kind,
                        "id": target.id,
                        "source": target.source,
                        "supported": false,
                        "error": target.load.err().unwrap_or_else(|| "couldn't resolve this target".to_string()),
                        "values": {},
                        "deltas": {},
                        "scenario": { "valueSource": "none (target couldn't be resolved)", "settingsAligned": false, "alignSettings": align_settings },
                    }));
                    continue;
                };
                let target_name = target.name.clone().unwrap_or_else(|| target.source.clone());
                if let Err(error) = pool.load_build(&xml, &target_name) {
                    comparisons.push(json!({
                        "kind": target.kind,
                        "id": target.id,
                        "source": target.source,
                        "name": target_name,
                        "supported": false,
                        "error": format!("couldn't load build: {error}"),
                        "values": {},
                        "deltas": {},
                        "scenario": { "valueSource": "none (target couldn't be loaded)", "settingsAligned": false, "alignSettings": align_settings },
                    }));
                    continue;
                }
                let own_summary = pool.request(0, &json!({ "cmd": "summary" }))?["summary"].clone();
                let own_parts = pool.request(0, &json!({ "cmd": "parts.export" }))?["parts"].clone();
                let mut warnings: Vec<Value> = Vec::new();
                let mut aligned = false;
                let summary = if align_settings {
                    let data = json!({
                        "config": base_parts.get("config").cloned().unwrap_or(Value::Null),
                        "uptimes": base_parts.get("uptimes").cloned().unwrap_or(Value::Null),
                        "combat": base_parts.get("combat").cloned().unwrap_or(Value::Null),
                    });
                    match pool.request(0, &json!({ "cmd": "parts.apply", "data": data, "which": ["config", "uptimes", "combat"] })) {
                        Ok(applied) => {
                            if let Some(message) = semantic_answer_error(&applied) {
                                let errors = applied.get("errors").and_then(Value::as_array).cloned().unwrap_or_default();
                                warnings.push(json!({ "kind": "settingsApplyErrors", "error": message, "errors": errors }));
                                aligned = false;
                            } else {
                                aligned = true;
                            }
                            pool.request(0, &json!({ "cmd": "summary" }))?["summary"].clone()
                        }
                        Err(error) => {
                            warnings.push(json!({ "kind": "settingsApplyFailed", "error": error.to_string() }));
                            own_summary.clone()
                        }
                    }
                } else {
                    own_summary.clone()
                };
                let target_reading = read_metric_details(pool, &metrics).map_err(pob_engine::Error::new)?;
                let target_values = metric_values_for(target_reading.as_ref(), summary.get("stats"), &metrics);
                let deltas = metric_deltas(&base_values, &target_values, &metrics);
                if let Some(reading) = &target_reading {
                    for (key, value) in &reading.metric_info {
                        merged_metric_info.insert(key.clone(), value.clone());
                    }
                }
                let target_metric_info = target_reading
                    .as_ref()
                    .map(|reading| reading.metric_info.clone())
                    .filter(|info| !info.is_empty())
                    .unwrap_or_else(|| base_metric_info.clone());
                let mut entry = Map::new();
                entry.insert("kind".into(), json!(target.kind));
                if let Some(id) = &target.id {
                    entry.insert("id".into(), json!(id));
                }
                entry.insert("source".into(), json!(target.source));
                entry.insert("name".into(), json!(summary.get("name").cloned().unwrap_or(Value::Null)));
                entry.insert("supported".into(), json!(true));
                entry.insert("xmlHash".into(), json!(assistant_state::hash_xml(&xml)));
                entry.insert("summary".into(), summary.clone());
                entry.insert("stats".into(), summary["stats"].clone());
                entry.insert("values".into(), Value::Object(target_values.clone()));
                entry.insert("missing".into(), json!(target_reading.as_ref().map(|reading| reading.missing.clone()).unwrap_or_default()));
                entry.insert("deltas".into(), Value::Object(deltas.clone()));
                entry.insert("gaps".into(), Value::Object(deltas.clone()));
                entry.insert("metricInfo".into(), Value::Object(target_metric_info));
                entry.insert("scenario".into(), metric_scenario(target_reading.as_ref(), Some(aligned), align_settings));
                if let Some(stat) = &stat {
                    entry.insert("gap".into(), deltas.get(stat).cloned().unwrap_or(Value::Null));
                }
                entry.insert("diff".into(), diff_parts(&base_parts, &own_parts));
                entry.insert("settingsDifferences".into(), settings_differences(&base_parts, &own_parts));
                entry.insert("settingsAligned".into(), json!(aligned));
                if let Some(parts) = selected_parts(&own_parts, &include) {
                    entry.insert("parts".into(), parts);
                }
                if include_checks {
                    match checks_on(pool) {
                        Ok(checks) => {
                            entry.insert("checks".into(), checks);
                        }
                        Err(error) => warnings.push(json!({ "kind": "checksFailed", "error": error })),
                    }
                }
                if !warnings.is_empty() {
                    entry.insert("warnings".into(), Value::Array(warnings));
                }
                comparisons.push(Value::Object(entry));
                target_records.push(json!({
                    "kind": target.kind,
                    "id": target.id,
                    "source": target.source,
                    "name": target_name,
                    "xmlHash": assistant_state::hash_xml(&xml),
                    "xml": xml,
                }));
            }
            let mut base_entry = Map::new();
            base_entry.insert("kind".into(), json!(base_kind));
            if let Some(id) = &base_id {
                base_entry.insert("id".into(), json!(id));
            }
            base_entry.insert("source".into(), json!(base_source.clone()));
            base_entry.insert("name".into(), json!(base_summary.get("name").cloned().unwrap_or(Value::Null)));
            base_entry.insert("summary".into(), base_summary.clone());
            base_entry.insert("stats".into(), base_summary["stats"].clone());
            base_entry.insert("values".into(), Value::Object(base_values.clone()));
            base_entry.insert("missing".into(), json!(base_reading.as_ref().map(|reading| reading.missing.clone()).unwrap_or_default()));
            base_entry.insert("deltas".into(), json!({}));
            base_entry.insert("xmlHash".into(), json!(assistant_state::hash_xml(&base_xml_record)));
            base_entry.insert("metricInfo".into(), Value::Object(base_metric_info.clone()));
            base_entry.insert("scenario".into(), metric_scenario(base_reading.as_ref(), None, align_settings));
            if let Some(parts) = selected_parts(&base_parts, &include) {
                base_entry.insert("parts".into(), parts);
            }
            if let Some(checks) = base_checks {
                base_entry.insert("checks".into(), checks);
            }
            let mut answer = Map::new();
            answer.insert("stat".into(), json!(stat));
            answer.insert("metrics".into(), json!(metrics));
            answer.insert("metricInfo".into(), Value::Object(merged_metric_info));
            answer.insert("base".into(), Value::Object(base_entry));
            answer.insert("comparisons".into(), Value::Array(comparisons));
            answer.insert("alignSettings".into(), json!(align_settings));
            answer.insert("success".into(), json!(true));
            answer.insert("note".into(), json!("Gaps are target minus base from authoritative metrics.values readings. Settings differences show config/uptimes/combat before alignment; settingsAligned is true only when alignment succeeded without errors."));
            let info = scratch_engine_info(pool);
            Ok((Value::Object(answer), info, target_records))
        })
        .map_err(|error: pob_engine::Error| error.to_string())?;
    let experiment_id = assistant_state::new_id("exp");
    answer["experimentId"] = json!(experiment_id);
    let mut baseline_versions = match base_identity.to_json() {
        Value::Object(map) => map,
        _ => Map::new(),
    };
    baseline_versions.insert("source".into(), json!(base_kind));
    baseline_versions.insert("snapshotId".into(), json!(base_id));
    baseline_versions.insert("name".into(), json!(base_name));
    baseline_versions.insert("xmlHash".into(), json!(base_xml_hash));
    answer["versions"] = versions_with_baseline(&info, Value::Object(baseline_versions));
    let active_identity = executing_identity(&info);
    let (timestamp, created_at) = assistant_state::now_timestamp();
    let baseline = BaselineRecord {
        source: base_kind.to_string(),
        snapshot_id: if base_kind == "snapshot" { base_id.clone() } else { None },
        parent_snapshot_id: None,
        name: Some(base_name.clone()),
        xml_hash: Some(base_xml_hash),
        xml: Some(base_xml_record),
        character: None,
        metadata: json!({ "source": base_source }),
        summary: answer.pointer("/base/summary").cloned(),
        identity: base_identity.to_json(),
    };
    let mut record = ExperimentRecord {
        id: experiment_id.clone(),
        kind: "compare_snapshots".to_string(),
        created_at,
        timestamp,
        baseline,
        operations: Vec::new(),
        alternatives: Vec::new(),
        targets: target_records,
        settings: json!({
            "alignSettings": align_settings,
            "include": include,
            "metrics": requested_metrics,
            "stat": stat,
        }),
        engine_version: None,
        game_version: None,
        data_revision: None,
        lua_revision: None,
        lua_dirty: Value::Null,
        lua_checkout: None,
        fork_version: None,
        fork_revision: None,
        provenance_fields: ProvenanceFields::default(),
        results: answer.clone(),
        notes: requested_note(args),
    };
    apply_identity_to_experiment(&mut record, &active_identity);
    match assistant_state::append_experiment(record) {
        Ok(()) => answer["experimentSaved"] = json!(true),
        Err(error) => {
            answer["experimentSaved"] = json!(false);
            answer["experimentError"] = json!(error);
            push_warning(&mut answer, json!(format!("the comparison experiment couldn't be saved: {error}")));
        }
    }
    Ok(with_ok(answer))
}

struct ApplyStep {
    request: Value,
    cmd: String,
    undoable: bool,
    skip_reason: Option<String>,
}

fn refused_stale(baseline_changed: bool, allow_stale: bool, force: bool) -> bool {
    baseline_changed && !allow_stale && !force
}

fn non_undoable_apply(cmd: &str) -> bool {
    matches!(
        cmd,
        "combat.set" | "uptime.set" | "setups.save" | "setups.delete" | "tree.spec" | "skills.options" | "items.activate" | "items.weaponSet"
    )
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct JournalPosition {
    cursor: u64,
    length: u64,
    sequence: u64,
    epoch: u64,
}

fn push_apply_step(steps: &mut Vec<ApplyStep>, operation: Value) -> Result<(), String> {
    check_apply_operation(&operation)?;
    let cmd = operation["cmd"].as_str().unwrap_or("").to_string();
    steps.push(ApplyStep { request: operation, undoable: !non_undoable_apply(&cmd), cmd, skip_reason: None });
    Ok(())
}

fn skipped_apply_step(cmd: String, reason: String) -> ApplyStep {
    ApplyStep { request: Value::Null, cmd, undoable: false, skip_reason: Some(reason) }
}

fn append_apply_operations(steps: &mut Vec<ApplyStep>, operations: impl IntoIterator<Item = Value>) -> Result<(), String> {
    for operation in operations {
        push_apply_step(steps, operation)?;
    }
    Ok(())
}

fn recorded_entry_failure_reason(entry: &Value) -> Option<String> {
    if entry.get("skipped").and_then(Value::as_bool) == Some(true)
        || entry.get("evaluated").and_then(Value::as_bool) == Some(false)
    {
        let detail = entry
            .get("error")
            .and_then(Value::as_str)
            .or_else(|| entry.get("reason").and_then(Value::as_str))
            .unwrap_or("it was skipped");
        return Some(detail.to_string());
    }
    if entry.get("ok").and_then(Value::as_bool) != Some(true) {
        let detail = entry
            .get("error")
            .and_then(Value::as_str)
            .map(str::to_string)
            .or_else(|| {
                entry
                    .get("errors")
                    .and_then(Value::as_array)
                    .filter(|errors| !errors.is_empty())
                    .map(|errors| join_errors(errors))
            })
            .or_else(|| entry.get("reason").and_then(Value::as_str).map(str::to_string))
            .unwrap_or_else(|| "the recorded operation failed".to_string());
        return Some(detail);
    }
    None
}

fn recorded_settings_reason(stored_settings: Option<&Value>, result_settings: Option<&Value>) -> Option<String> {
    let stored_applied = stored_settings.and_then(|settings| settings.get("applied")).and_then(Value::as_bool);
    let result_applied = result_settings.and_then(|settings| settings.get("applied")).and_then(Value::as_bool);
    let applied = stored_applied.or(result_applied);
    if applied == Some(false) {
        let detail = result_settings
            .and_then(|settings| settings.get("error"))
            .and_then(|error| error.get("error").and_then(Value::as_str).or_else(|| error.as_str()))
            .or_else(|| {
                stored_settings
                    .and_then(|settings| settings.get("error"))
                    .and_then(|error| error.get("error").and_then(Value::as_str).or_else(|| error.as_str()))
            });
        return Some(match detail {
            Some(detail) => format!("settings were not applied in the recorded evaluation: {detail}"),
            None => "settings were not applied in the recorded evaluation".to_string(),
        });
    }
    let skipped = |settings: &Value| settings.get("skipped").and_then(Value::as_array).is_some_and(|list| !list.is_empty());
    if stored_settings.is_some_and(skipped) || result_settings.is_some_and(skipped) {
        return Some("settings were skipped in the recorded evaluation".to_string());
    }
    if applied != Some(true) {
        return Some("the recorded evaluation did not verify that settings were applied".to_string());
    }
    None
}

fn append_recorded_settings_steps(
    steps: &mut Vec<ApplyStep>,
    stored_settings: Option<&Value>,
    stored_ops: Option<&[Value]>,
    raw_input: Option<&Value>,
    result_settings: Option<&Value>,
    fallback_reason: Option<&str>,
) -> Result<(), String> {
    let ops: Vec<Value> = match stored_ops {
        Some(ops) if !ops.is_empty() => ops.to_vec(),
        _ => match raw_input.filter(|value| !value.is_null()) {
            Some(input) => parse_settings(Some(input))?,
            None => Vec::new(),
        },
    };
    if ops.is_empty() {
        return Ok(());
    }
    let global_reason = fallback_reason.map(str::to_string).or_else(|| recorded_settings_reason(stored_settings, result_settings));
    let results = result_settings.and_then(|settings| settings.get("results")).and_then(Value::as_array);
    for (index, op) in ops.into_iter().enumerate() {
        let cmd = op.get("cmd").and_then(Value::as_str).unwrap_or("?").to_string();
        let mut reason = global_reason.clone();
        if reason.is_none() {
            if let Some(entries) = results {
                match entries.get(index) {
                    Some(entry) => {
                        if let Some(failure) = recorded_entry_failure_reason(entry) {
                            reason = Some(format!("setting was not successfully evaluated in the recorded experiment: {failure}"));
                        }
                    }
                    None => reason = Some("setting was not evaluated in the recorded experiment (missing or truncated result)".to_string()),
                }
            }
        }
        if let Some(reason) = reason {
            steps.push(skipped_apply_step(cmd, reason));
        } else {
            push_apply_step(steps, op)?;
        }
    }
    Ok(())
}

fn append_recorded_operation_steps(
    steps: &mut Vec<ApplyStep>,
    operations: &[Value],
    results: Option<&[Value]>,
    fallback_reason: Option<&str>,
) -> Result<(), String> {
    for (index, operation) in operations.iter().enumerate() {
        let cmd = operation.get("cmd").and_then(Value::as_str).unwrap_or("?").to_string();
        let reason = if let Some(reason) = fallback_reason {
            Some(reason.to_string())
        } else {
            match results.and_then(|list| list.get(index)) {
                None => Some("operation was not evaluated in the recorded experiment (missing or truncated result)".to_string()),
                Some(entry) => recorded_entry_failure_reason(entry)
                    .map(|failure| format!("operation was not successfully evaluated in the recorded experiment: {failure}")),
            }
        };
        if let Some(reason) = reason {
            steps.push(skipped_apply_step(cmd, reason));
        } else {
            push_apply_step(steps, operation.clone())?;
        }
    }
    Ok(())
}

fn choose_baseline_snapshot(apply_snapshot: bool, explicit_snapshot: Option<&str>, experiment_baseline: Option<&str>) -> Option<String> {
    if apply_snapshot {
        match experiment_baseline {
            Some(base) if explicit_snapshot != Some(base) => Some(base.to_string()),
            _ => None,
        }
    } else {
        explicit_snapshot.or(experiment_baseline).map(str::to_string)
    }
}

fn locked_build_request(session: &mut Session, request: &Value) -> Result<Value, String> {
    let mut answer = session.pool().request(0, request).map_err(|error| error.to_string())?;
    if let Some(fields) = answer.as_object_mut() {
        fields.remove("ok");
    }
    Ok(answer)
}

fn locked_save_xml(session: &mut Session) -> Result<String, String> {
    let answer = locked_build_request(session, &json!({ "cmd": "save" }))?;
    answer
        .get("xml")
        .and_then(Value::as_str)
        .map(str::to_string)
        .ok_or_else(|| "the engine answered without the build's XML".to_string())
}

fn locked_journal_position(session: &mut Session) -> Result<JournalPosition, String> {
    let answer = locked_build_request(session, &json!({ "cmd": "journal.state" }))?;
    if let Some(problem) = semantic_answer_error(&answer) {
        return Err(format!("journal.state failed: {problem}"));
    }
    let state = answer.get("state").ok_or_else(|| "journal.state answered without a state".to_string())?;
    let cursor = state
        .get("cursor")
        .and_then(Value::as_u64)
        .ok_or_else(|| "journal.state answered without a cursor".to_string())?;
    let length = state.get("length").and_then(Value::as_u64).unwrap_or(cursor);
    let sequence = state.get("sequence").and_then(Value::as_u64).unwrap_or(cursor);
    let epoch = state.get("epoch").and_then(Value::as_u64).unwrap_or(0);
    Ok(JournalPosition { cursor, length, sequence, epoch })
}

fn journal_position_of_answer(answer: &Value) -> Result<JournalPosition, String> {
    let state = answer.get("state").ok_or_else(|| "journal.state answered without a state".to_string())?;
    let cursor = state.get("cursor").and_then(Value::as_u64).ok_or_else(|| "journal.state answered without a cursor".to_string())?;
    let length = state.get("length").and_then(Value::as_u64).unwrap_or(cursor);
    let sequence = state.get("sequence").and_then(Value::as_u64).unwrap_or(cursor);
    let epoch = state.get("epoch").and_then(Value::as_u64).unwrap_or(0);
    Ok(JournalPosition { cursor, length, sequence, epoch })
}

fn locked_journal_positions(session: &mut Session) -> Result<Vec<JournalPosition>, String> {
    let answers = session.pool().broadcast(&json!({ "cmd": "journal.state" })).map_err(|error| error.to_string())?;
    answers.iter().map(|answer| {
        let answer = if let Some(fields) = answer.as_object() {
            let mut copy = fields.clone();
            copy.remove("ok");
            Value::Object(copy)
        } else {
            answer.clone()
        };
        if let Some(problem) = semantic_answer_error(&answer) {
            return Err(format!("journal.state failed: {problem}"));
        }
        journal_position_of_answer(&answer)
    }).collect()
}

fn locked_edit(session: &mut Session, request: &Value) -> Result<Value, String> {
    let answer = session.pool().edit(request).map_err(|error| error.to_string())?;
    let mut after = session.pool().request(0, &json!({ "cmd": "sheet.state" })).map_err(|error| error.to_string())?;
    if let Some(fields) = after.as_object_mut() {
        fields.remove("ok");
        for key in ["character", "setups", "errors"] {
            if let Some(value) = answer.get(key) {
                fields.insert(key.into(), value.clone());
            }
        }
    }
    Ok(after)
}

fn experiment_baseline_staleness(baseline: &BaselineRecord, current_xml: &str) -> (bool, Value) {
    if let Some(xml) = baseline.xml.as_ref().filter(|xml| !xml.is_empty()) {
        let changed = assistant_state::baseline_changed(xml, current_xml);
        let xml_hash = baseline.xml_hash.clone().unwrap_or_else(|| assistant_state::hash_xml(xml));
        return (
            changed,
            json!({
                "kind": "experimentBaseline",
                "source": baseline.source,
                "snapshotId": baseline.snapshot_id,
                "parentSnapshotId": baseline.parent_snapshot_id,
                "xmlHash": xml_hash,
            }),
        );
    }
    if baseline.source == "snapshot" {
        if let Some(id) = baseline.snapshot_id.as_deref() {
            if let Ok(snapshot) = assistant_state::load_snapshot(id) {
                let changed = assistant_state::baseline_changed(&snapshot.xml, current_xml);
                return (
                    changed,
                    json!({
                        "kind": "experimentBaseline",
                        "source": baseline.source,
                        "snapshotId": id,
                        "xmlHash": snapshot.xml_hash,
                    }),
                );
            }
        }
    }
    if let Some(hash) = baseline.xml_hash.as_deref() {
        let current_hash = assistant_state::hash_xml(current_xml);
        return (
            hash != current_hash,
            json!({
                "kind": "experimentBaseline",
                "source": baseline.source,
                "snapshotId": baseline.snapshot_id,
                "parentSnapshotId": baseline.parent_snapshot_id,
                "xmlHash": hash,
            }),
        );
    }
    (false, Value::Null)
}

fn apply_changes(shared: &Shared, args: &Value) -> Result<Value, String> {
    let apply_snapshot = args.get("applySnapshot").and_then(Value::as_bool).unwrap_or(false);
    let explicit_snapshot = str_arg(args, &["snapshot", "snapshotId", "baseline"]).map(str::to_string);
    let mut experiment_baseline_record: Option<BaselineRecord> = None;
    let mut steps: Vec<ApplyStep> = Vec::new();

    if let Some(experiment_id) = str_arg(args, &["experiment", "experimentId"]) {
        let record = assistant_state::read(|workspace| workspace.experiment(experiment_id).cloned())?;
        let alternative_id = str_arg(args, &["alternative", "alternativeId"]).map(str::to_string);
        let alternative = alternative_id
            .as_deref()
            .map(|id| {
                record
                    .alternatives
                    .iter()
                    .find(|entry| entry.get("id").and_then(Value::as_str) == Some(id))
                    .cloned()
                    .ok_or_else(|| format!("experiment '{experiment_id}' has no alternative '{id}'"))
            })
            .transpose()?;
        if record.kind == "evaluate_many" && alternative.is_none() && alternative_id.is_none() && !record.alternatives.is_empty() {
            return Err(format!("experiment '{experiment_id}' has several alternatives: pass 'alternative' to choose one"));
        }
        if record.kind == "evaluate_many" && !record.alternatives.is_empty() {
            let alt = alternative.clone().ok_or_else(|| format!("experiment '{experiment_id}' has several alternatives: pass 'alternative' to choose one"))?;
            let alt_id = alt
                .get("id")
                .and_then(Value::as_str)
                .map(str::to_string)
                .or_else(|| {
                    record
                        .alternatives
                        .iter()
                        .position(|entry| entry == &alt)
                        .map(|index| format!("alt_{}", index + 1))
                })
                .unwrap_or_else(|| "alt_1".to_string());
            let alt_result = record
                .results
                .get("alternatives")
                .and_then(Value::as_array)
                .and_then(|alternatives| alternatives.iter().find(|entry| entry.get("id").and_then(Value::as_str) == Some(alt_id.as_str())));
            let alt_fallback = match alt_result {
                None => Some("alternative was not evaluated in the recorded experiment".to_string()),
                Some(entry) if entry.get("skipped").and_then(Value::as_bool) == Some(true) => Some(
                    recorded_entry_failure_reason(entry).unwrap_or_else(|| "alternative was skipped in the recorded evaluation".to_string()),
                ),
                Some(entry) if entry.get("results").is_none() && entry.get("ok").and_then(Value::as_bool) != Some(true) => Some(
                    recorded_entry_failure_reason(entry).unwrap_or_else(|| "alternative failed in the recorded evaluation".to_string()),
                ),
                Some(_) => None,
            };
            let alt_result_settings = alt_result.and_then(|entry| entry.get("settings"));
            let alt_stored_ops = alt_result_settings.and_then(|settings| settings.get("operations")).and_then(Value::as_array);
            append_recorded_settings_steps(
                &mut steps,
                None,
                alt_stored_ops.map(Vec::as_slice),
                alt.get("settings"),
                alt_result_settings,
                alt_fallback.as_deref(),
            )?;
            let alt_ops = alt
                .get("operations")
                .or_else(|| alt.get("commands"))
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            let alt_results = alt_result.and_then(|entry| entry.get("results")).and_then(Value::as_array).map(Vec::as_slice);
            append_recorded_operation_steps(&mut steps, &alt_ops, alt_results, alt_fallback.as_deref())?;
        } else {
            let results = record.results.get("results").and_then(Value::as_array).map(Vec::as_slice);
            let result_settings = record.results.get("settings");
            let stored_ops = record.settings.get("operations").and_then(Value::as_array);
            append_recorded_settings_steps(
                &mut steps,
                Some(&record.settings),
                stored_ops.map(Vec::as_slice),
                record.settings.get("input"),
                result_settings,
                None,
            )?;
            append_recorded_operation_steps(&mut steps, &record.operations, results, None)?;
        }
        experiment_baseline_record = Some(record.baseline.clone());
    }

    if let Some(setup_name) = str_arg(args, &["setup", "setupName", "savedSetup"]).map(str::to_string) {
        steps.push(ApplyStep {
            request: json!({ "cmd": "setups.apply", "name": setup_name }),
            cmd: "setups.apply".to_string(),
            undoable: true,
            skip_reason: None,
        });
    }

    if let Some(settings) = args.get("settings") {
        append_apply_operations(&mut steps, parse_settings(Some(settings))?)?;
    }

    if apply_snapshot {
        let id = explicit_snapshot.clone().ok_or_else(|| "applySnapshot needs a snapshot id".to_string())?;
        let record = assistant_state::load_snapshot(&id)?;
        let which = args.get("which").filter(|value| value.is_array()).cloned();
        let parts = shared
            .with_scratch(|pool| {
                pool.load_build(&record.xml, &record.name)?;
                let answer = pool.request(0, &json!({ "cmd": "parts.export" }))?;
                Ok(answer["parts"].clone())
            })
            .map_err(|error| error.to_string())?;
        let mut request = json!({ "cmd": "parts.apply", "data": parts });
        if let Some(which) = which.filter(|value| value.is_array()) {
            request["which"] = which;
        }
        steps.push(ApplyStep {
            request,
            cmd: "parts.apply".to_string(),
            undoable: true,
            skip_reason: None,
        });
    }

    append_apply_operations(&mut steps, raw_operations(args)?)?;

    if steps.is_empty() {
        return Err("apply_changes needs operations, a setup, an experiment/alternative, or applySnapshot".to_string());
    }

    let allow_stale = args.get("allowStale").and_then(Value::as_bool).unwrap_or(false);
    let force = args.get("force").and_then(Value::as_bool).unwrap_or(false);
    let rollback_on_error = args.get("rollbackOnError").and_then(Value::as_bool).unwrap_or(false);
    let include = string_array(args.get("include"));

    // Everything from the baseline check through the edits, rollback bookkeeping and final read happens under
    // this one session lock, so no other session command can interleave.
    let mut guard = shared.lock_session();
    let session = guard.as_mut().ok_or_else(|| "the engines are still starting".to_string())?;
    if !session.has_build() {
        return Err("no build is open".to_string());
    }
    let current_xml = locked_save_xml(session)?;
    let mut baseline_changed = false;
    let mut baseline_source = Value::Null;
    if apply_snapshot {
        if let Some(baseline) = &experiment_baseline_record {
            let applied_same_snapshot = baseline.source == "snapshot"
                && explicit_snapshot.is_some()
                && baseline.snapshot_id.as_deref() == explicit_snapshot.as_deref();
            if !applied_same_snapshot {
                let (changed, source) = experiment_baseline_staleness(baseline, &current_xml);
                baseline_changed = changed;
                baseline_source = source;
            }
        }
    } else if let Some(id) = &explicit_snapshot {
        let record = assistant_state::load_snapshot(id)?;
        baseline_changed = assistant_state::baseline_changed(&record.xml, &current_xml);
        baseline_source = json!({ "kind": "snapshot", "id": id, "xmlHash": record.xml_hash });
    } else if let Some(baseline) = &experiment_baseline_record {
        let (changed, source) = experiment_baseline_staleness(baseline, &current_xml);
        baseline_changed = changed;
        baseline_source = source;
    }
    if refused_stale(baseline_changed, allow_stale, force) {
        return Err(format!(
            "the open build has changed since the baseline was captured (baselineChanged: true); pass allowStale:true or force:true to apply anyway"
        ));
    }

    let initial_summary = locked_build_request(session, &json!({ "cmd": "summary" })).ok().and_then(|value| value.get("summary").cloned());
    let starting_journal = locked_journal_position(session)?;
    let mut journal_position = starting_journal;
    let mut journal_synced = true;
    let mut rollback_snapshot_captured = false;
    if rollback_on_error {
        // Determine unsupported restoration before mutating anything: all editing commands are restored from this
        // journal checkpoint, so a refusal to capture one is an error before the first edit.
        if let Err(error) = session.pool().edit(&json!({ "cmd": "journal.snapshot" })) {
            return Err(format!("rollbackOnError requested but the engine can't capture a rollback snapshot before editing: {error}"));
        }
        rollback_snapshot_captured = true;
    }
    let mut operations_result: Vec<Value> = Vec::new();
    let mut errors: Vec<Value> = Vec::new();
    let mut skipped: Vec<Value> = Vec::new();
    let mut applied_names: Vec<String> = Vec::new();
    let mut non_undoable_applied: Vec<(usize, String)> = Vec::new();
    let mut journal_resets: Vec<Value> = Vec::new();
    let mut journal_errors: Vec<Value> = Vec::new();
    let mut evaluated_operations = 0usize;
    let mut skipped_operations = 0usize;
    let mut failed = false;
    let mut failure_reason: Option<String> = None;
    let mut warnings: Vec<Value> = Vec::new();
    if baseline_changed && allow_stale {
        warnings.push(json!("the baseline changed since it was captured; applied because allowStale/force was set"));
    }

    for (index, step) in steps.iter().enumerate() {
        if failed {
            let reason = failure_reason.clone().unwrap_or_else(|| "an earlier operation failed".to_string());
            operations_result.push(json!({
                "index": index, "cmd": step.cmd, "ok": false,
                "evaluated": false, "skipped": true, "error": format!("not applied: {reason}"),
            }));
            skipped.push(json!({ "index": index, "cmd": step.cmd, "reason": reason }));
            skipped_operations += 1;
            continue;
        }
        if let Some(reason) = &step.skip_reason {
            operations_result.push(json!({
                "index": index, "cmd": step.cmd, "ok": false,
                "evaluated": false, "skipped": true, "error": format!("not applied: {reason}"),
            }));
            skipped.push(json!({ "index": index, "cmd": step.cmd, "reason": reason }));
            skipped_operations += 1;
            continue;
        }
        evaluated_operations += 1;
        let edit_result = locked_edit(session, &step.request);
        if !step.undoable {
            non_undoable_applied.push((index, step.cmd.clone()));
        }

        // Read the journal identity after every attempted step, including a semantic failure that may have
        // partially applied changes. The sequence/epoch catch edits across eviction, folding and resets.
        let mut undo_steps_added: Option<u64> = None;
        match locked_journal_position(session) {
            Ok(after) if journal_synced => {
                if after.epoch != journal_position.epoch {
                    journal_resets.push(json!({
                        "index": index, "cmd": step.cmd,
                        "before": journal_position.cursor, "after": after.cursor,
                        "beforeEpoch": journal_position.epoch, "afterEpoch": after.epoch,
                        "beforeSequence": journal_position.sequence, "afterSequence": after.sequence,
                    }));
                    warnings.push(json!(format!(
                        "step {index} ({}) reset the undo journal (epoch {} -> {}); earlier undo history is gone",
                        step.cmd, journal_position.epoch, after.epoch
                    )));
                }
                let recorded = after.sequence.saturating_sub(journal_position.sequence);
                let delta = if recorded > 0 {
                    recorded
                } else if after.epoch == journal_position.epoch {
                    after.cursor.saturating_sub(journal_position.cursor)
                } else {
                    0
                };
                undo_steps_added = Some(delta);
                journal_position = after;
            }
            Ok(after) if !journal_synced => {
                journal_position = after;
                journal_synced = true;
            }
            Err(error) => {
                journal_synced = false;
                journal_errors.push(json!({ "index": index, "cmd": step.cmd, "error": error }));
                warnings.push(json!(format!(
                    "couldn't read the undo journal after step {index} ({}): {error}",
                    step.cmd
                )));
            }
            Ok(_) => {}
        }
        let undo_steps_value = undo_steps_added.map_or(Value::Null, |count| json!(count));

        match edit_result {
            Ok(answer) => {
                let semantic = if answer.get("ok").and_then(Value::as_bool) == Some(false) {
                    Some(
                        answer
                            .get("error")
                            .and_then(Value::as_str)
                            .map(str::to_string)
                            .unwrap_or_else(|| "engine reported ok=false".to_string()),
                    )
                } else {
                    answer
                        .get("errors")
                        .and_then(Value::as_array)
                        .filter(|list| !list.is_empty())
                        .map(|errors| format!("engine reported {} error(s): {}", errors.len(), join_errors(errors)))
                };
                if let Some(message) = semantic {
                    let mut entry = json!({
                        "index": index, "cmd": step.cmd, "ok": false,
                        "evaluated": true, "skipped": false, "error": message,
                        "undoable": step.undoable, "undoSteps": undo_steps_value,
                    });
                    let mut detail = json!({
                        "index": index, "cmd": step.cmd,
                        "evaluated": true, "skipped": false, "error": message,
                    });
                    if let Some(op_errors) = answer.get("errors").and_then(Value::as_array).filter(|list| !list.is_empty()) {
                        entry["errors"] = Value::Array(op_errors.clone());
                        detail["errors"] = Value::Array(op_errors.clone());
                    }
                    if let Some(engine_error) = answer.get("error").cloned().filter(|value| !value.is_null()) {
                        entry["engineError"] = engine_error.clone();
                        detail["engineError"] = engine_error;
                    }
                    operations_result.push(entry);
                    errors.push(detail);
                    failed = true;
                    failure_reason = Some("an earlier operation failed".to_string());
                    continue;
                }
                let mut entry = Map::new();
                entry.insert("index".into(), json!(index));
                entry.insert("cmd".into(), json!(step.cmd));
                entry.insert("ok".into(), json!(true));
                entry.insert("evaluated".into(), json!(true));
                entry.insert("skipped".into(), json!(false));
                entry.insert("undoable".into(), json!(step.undoable));
                entry.insert("undoSteps".into(), undo_steps_value);
                if let Some(stats) = answer.get("summary").and_then(|summary| summary.get("stats")) {
                    entry.insert("stats".into(), stats.clone());
                }
                applied_names.push(step.cmd.clone());
                operations_result.push(Value::Object(entry));
            }
            Err(error) => {
                operations_result.push(json!({
                    "index": index, "cmd": step.cmd, "ok": false,
                    "evaluated": true, "skipped": false, "error": error,
                    "undoable": step.undoable, "undoSteps": undo_steps_value,
                }));
                errors.push(json!({
                    "index": index, "cmd": step.cmd,
                    "evaluated": true, "skipped": false, "error": error,
                }));
                failed = true;
                failure_reason = Some("an earlier operation failed".to_string());
            }
        }
    }

    let mut rolled_back = false;
    let mut rollback_errors: Vec<Value> = Vec::new();
    if failed && rollback_on_error {
        if rollback_snapshot_captured {
            match session.pool().edit(&json!({ "cmd": "journal.restore" })) {
                Ok(_) => {}
                Err(error) => rollback_errors.push(json!(format!("couldn't restore the journal snapshot: {error}"))),
            }
            match locked_journal_positions(session) {
                Ok(positions) => {
                    for (engine, position) in positions.iter().enumerate() {
                        if position != &starting_journal {
                            rollback_errors.push(json!(format!(
                                "rollback verification: engine {engine} journal is at cursor {} length {} sequence {} epoch {}, expected cursor {} length {} sequence {} epoch {}",
                                position.cursor, position.length, position.sequence, position.epoch,
                                starting_journal.cursor, starting_journal.length, starting_journal.sequence, starting_journal.epoch
                            )));
                        }
                    }
                }
                Err(error) => rollback_errors.push(json!(format!("couldn't verify the undo journal after rollback: {error}"))),
            }
        } else {
            rollback_errors.push(json!("rollbackOnError was requested but no journal snapshot was captured"));
        }
        let mut xml_matches = false;
        match locked_save_xml(session) {
            Ok(xml_after) => {
                xml_matches = xml_after == current_xml;
                if !xml_matches {
                    rollback_errors.push(json!("rollback verification: the build XML differs from before apply"));
                }
            }
            Err(error) => rollback_errors.push(json!(format!("couldn't verify the rollback XML: {error}"))),
        }
        let mut state_matches = false;
        match &initial_summary {
            Some(initial) => match locked_build_request(session, &json!({ "cmd": "summary" })) {
                Ok(summary) => {
                    let summary = summary.get("summary").cloned().unwrap_or(Value::Null);
                    state_matches = &summary == initial;
                    if !state_matches {
                        rollback_errors.push(json!("rollback verification: the build summary differs from before apply"));
                    }
                }
                Err(error) => rollback_errors.push(json!(format!("couldn't verify the rollback summary: {error}"))),
            },
            None => rollback_errors.push(json!("couldn't capture the build summary before apply; rollback state wasn't verified")),
        }
        rolled_back = xml_matches && state_matches && rollback_errors.is_empty();
    }
    if rollback_snapshot_captured && !failed {
        if let Err(error) = session.pool().edit(&json!({ "cmd": "journal.discard" })) {
            warnings.push(json!(format!("couldn't discard the rollback checkpoint: {error}")));
        }
    }

    let final_state = locked_build_request(session, &json!({ "cmd": "sheet.state" }))?;
    let mut final_value = Map::new();
    final_value.insert("summary".into(), final_state.get("summary").cloned().unwrap_or(Value::Null));
    final_value.insert("state".into(), final_state.get("state").cloned().unwrap_or(Value::Null));
    if include.iter().any(|section| section == "sheet" || section == "parts" || section == "items" || section == "skills" || section == "config") {
        final_value.insert("sheet".into(), final_state.get("sheet").cloned().unwrap_or(Value::Null));
    }
    let non_undoable_value: Vec<Value> = non_undoable_applied
        .iter()
        .map(|(index, cmd)| {
            json!({
                "index": index,
                "cmd": cmd,
                "restoredBySnapshot": rolled_back,
                "restoredByCheckpoint": rolled_back,
            })
        })
        .collect();

    Ok(with_ok(json!({
        "baselineChanged": baseline_changed,
        "baseline": baseline_source,
        "stale": baseline_changed,
        "allowStale": allow_stale,
        "success": !failed,
        "applied": applied_names,
        "operations": operations_result,
        "skipped": skipped,
        "evaluatedOperations": evaluated_operations,
        "skippedOperations": skipped_operations,
        "errors": errors,
        "nonUndoableApplied": non_undoable_value,
        "journalResets": journal_resets,
        "journalErrors": journal_errors,
        "rolledBack": rolled_back,
        "rollbackErrors": rollback_errors,
        "final": Value::Object(final_value),
        "warnings": warnings,
    })))
}
fn save_setup(shared: &Shared, args: &Value) -> Result<Value, String> {
    let name = str_arg(args, &["name", "setup", "setupName"]).ok_or_else(|| "save_setup needs a 'name'".to_string())?;
    let from = args.get("from").and_then(Value::as_str).map(str::to_string);
    shared
        .edit_value(&json!({ "cmd": "setups.save", "name": name, "from": from }))
        .map_err(|error| error.to_string())
}

fn engine_request_args(args: &Value, cmd: &str) -> Value {
    let mut request = match args {
        Value::Object(fields) => fields.clone(),
        _ => Map::new(),
    };
    request.remove("snapshot");
    request.remove("snapshotId");
    request.remove("cmd");
    request.insert("cmd".into(), json!(cmd));
    Value::Object(request)
}

fn engine_call_request(shared: &Shared, snapshot: Option<&str>, request: &Value) -> Result<Value, String> {
    let timeout = number_arg(request, &["maxDurationMs", "timeoutMs"])?
        .filter(|value| *value > 0)
        .map(|value| value.min(HARD_MAX_DURATION_MS));
    let control = WorkControl::new(timeout);
    let annotated = control.annotated(request);
    if let Some(id) = snapshot {
        let record = assistant_state::load_snapshot(id)?;
        return shared
            .with_scratch(|pool| {
                pool.load_build(&record.xml, &record.name)?;
                let mut answer = pool.request(0, &annotated)?;
                strip_ok(&mut answer);
                Ok(answer)
            })
            .map_err(|error| error.to_string());
    }
    let mut answer = shared.build_request(&annotated).map_err(|error| error.to_string())?;
    strip_ok(&mut answer);
    Ok(answer)
}

fn engine_call(shared: &Shared, args: &Value, cmd: &str) -> Result<Value, String> {
    let snapshot = snapshot_id(args);
    let request = engine_request_args(args, cmd);
    engine_call_request(shared, snapshot.as_deref(), &request)
}

fn legacy_build_info_on<L: ScratchLink>(engine: &mut L, include: Option<&[String]>) -> Result<Value, String> {
    let wants = |name: &str| include.map_or(true, |list| list.iter().any(|entry| entry == name));
    let mut summary = engine.call(&json!({ "cmd": "summary" }))?;
    strip_ok(&mut summary);
    let summary = summary["summary"].clone();
    let mut out = Map::new();
    if wants("summary") {
        out.insert("summary".into(), summary.clone());
    }
    if wants("sheet") {
        let mut answer = engine.call(&json!({ "cmd": "sheet" }))?;
        strip_ok(&mut answer);
        out.insert("sheet".into(), answer["sheet"].clone());
    }
    if wants("tree") {
        let mut answer = engine.call(&json!({ "cmd": "tree.state" }))?;
        strip_ok(&mut answer);
        out.insert("treeState".into(), answer["state"].clone());
    }
    if wants("checks") {
        out.insert("checks".into(), checks_on(engine)?);
    }
    if wants("setups") {
        let mut answer = engine.call(&json!({ "cmd": "setups.list" }))?;
        strip_ok(&mut answer);
        out.insert("setups".into(), answer);
    }
    out.insert("name".into(), summary["name"].clone());
    Ok(Value::Object(out))
}

fn get_build(shared: &Shared, args: &Value) -> Result<Value, String> {
    let snapshot = snapshot_id(args);
    let request = engine_request_args(args, "build.inspect");
    match engine_call_request(shared, snapshot.as_deref(), &request) {
        Ok(value) => Ok(value),
        Err(error) if is_unknown_cmd(&error) => {
            let include = if args.get("sections").is_some() {
                Some(vec!["summary".to_string(), "sheet".to_string(), "tree".to_string(), "checks".to_string(), "setups".to_string()])
            } else {
                None
            };
            if let Some(id) = snapshot {
                let record = assistant_state::load_snapshot(&id)?;
                return shared
                    .with_scratch(|pool| {
                        pool.load_build(&record.xml, &record.name)?;
                        legacy_build_info_on(pool, include.as_deref()).map_err(pob_engine::Error::new)
                    })
                    .map_err(|error| error.to_string());
            }
            build_info(shared, include.as_deref())
        }
        Err(error) => Err(error),
    }
}

fn get_checks(shared: &Shared, args: &Value) -> Result<Value, String> {
    let snapshot = snapshot_id(args);
    let request = engine_request_args(args, "checks.inspect");
    match engine_call_request(shared, snapshot.as_deref(), &request) {
        Ok(value) => Ok(value),
        Err(error) if is_unknown_cmd(&error) => engine_call_request(shared, snapshot.as_deref(), &json!({ "cmd": "planner.checks" })),
        Err(error) => Err(error),
    }
}

fn get_combat_settings(shared: &Shared, args: &Value) -> Result<Value, String> {
    let mut answer = engine_call(shared, args, "combat.get")?;
    let sheet = engine_call(shared, args, "sheet")?;
    let sheet_uptimes = sheet
        .get("sheet")
        .and_then(|sheet| sheet.get("uptimes"))
        .cloned()
        .or_else(|| sheet.get("uptimes").cloned())
        .unwrap_or(Value::Null);
    if let Some(fields) = answer.as_object_mut() {
        let missing_uptimes = fields.get("uptimes").is_none_or(Value::is_null);
        if missing_uptimes {
            fields.insert("uptimes".into(), sheet_uptimes.clone());
        }
        fields.insert("sheetUptimes".into(), sheet_uptimes);
    }
    Ok(answer)
}

fn capabilities(shared: &Shared, args: &Value) -> Value {
    let definitions = tool_definitions();
    let mut warnings: Vec<Value> = Vec::new();
    let caps = match shared.build_request(&json!({ "cmd": "capabilities" })) {
        Ok(value) => Some(value),
        Err(error) => {
            warnings.push(json!(format!("engine capabilities unavailable: {error}")));
            None
        }
    };
    let ping_version = shared
        .build_request(&json!({ "cmd": "ping" }))
        .ok()
        .and_then(|value| value["version"].as_str().map(str::to_string))
        .or_else(|| shared.status().pob_version.clone());
    let identity = engine_versions_from_caps(caps.as_ref(), ping_version);
    for warning in identity.warnings() {
        warnings.push(json!(warning));
    }
    let identity_json = identity.to_json();
    let identity_map = identity_json.as_object().cloned().unwrap_or_default();
    let game_version = identity.game_version.clone();
    let metrics_answer = match shared.build_request(&json!({ "cmd": "metrics.list" })) {
        Ok(value) => Some(value),
        Err(error) => {
            warnings.push(json!(format!("metrics.list unavailable: {error}")));
            None
        }
    };
    let metrics = match &metrics_answer {
        Some(answer) => answer.get("metrics").cloned().unwrap_or_else(|| json!([])),
        None => caps.as_ref().and_then(|value| value.get("metrics")).filter(|value| value.is_array()).cloned().unwrap_or_else(|| json!([])),
    };
    let data_sources = caps
        .as_ref()
        .and_then(|value| value.get("dataSources").or_else(|| value.get("sources")))
        .cloned()
        .unwrap_or_else(|| json!([]));
    let supported_game_data_versions = caps
        .as_ref()
        .and_then(|value| value.get("supportedGameDataVersions").or_else(|| value.get("gameVersions")).or_else(|| value.get("gameDataVersions")))
        .cloned()
        .unwrap_or_else(|| match game_version.as_str() {
            Some(version) => json!([version]),
            None => json!([]),
        });
    let tool_names: Vec<Value> = definitions.iter().filter_map(|definition| definition.get("name").cloned()).collect();
    let tool_summaries: Vec<Value> = definitions
        .iter()
        .map(|definition| {
            json!({
                "name": definition.get("name").cloned().unwrap_or(Value::Null),
                "description": definition.get("description").cloned().unwrap_or(Value::Null),
            })
        })
        .collect();
    let include_schemas = args.get("includeSchemas").and_then(Value::as_bool).unwrap_or(false);
    let mut schemas = Map::new();
    if include_schemas {
        for definition in &definitions {
            if let Some(name) = definition["name"].as_str() {
                schemas.insert(name.to_string(), definition["inputSchema"].clone());
            }
        }
    }
    let engine_limits = caps.as_ref().and_then(|value| value.get("limits")).cloned().unwrap_or(Value::Null);
    let caps_commands = caps.as_ref().and_then(|value| value.get("commands")).cloned();
    let caps_command_summaries = caps.as_ref().and_then(|value| value.get("commandSummaries")).cloned();
    let caps_schema_access = caps.as_ref().and_then(|value| value.get("schemaAccess")).cloned();
    let mut engine_block = identity_map.clone();
    engine_block.insert("version".into(), identity.engine_version.clone());
    engine_block.insert("commands".into(), caps_commands.unwrap_or(Value::Null));
    engine_block.insert("commandSummaries".into(), caps_command_summaries.unwrap_or(Value::Null));
    if let Some(access) = caps_schema_access {
        engine_block.insert("schemaAccess".into(), access);
    }
    engine_block.insert("limits".into(), engine_limits);
    engine_block.insert("capabilities".into(), caps.unwrap_or(Value::Null));
    let tools_value = if include_schemas { json!(definitions) } else { json!(tool_summaries) };
    let mut answer = json!({
        "tools": tools_value,
        "toolNames": tool_names,
        "schemaAccess": {
            "tool": "get_schema",
            "request": "{ tool?: name | [names], command?: name | [names], includeResponse? }",
            "note": "get_capabilities is compact by default; call get_schema for individual tool or engine command schemas, or pass includeSchemas=true explicitly."
        },
        "supportedGameDataVersions": supported_game_data_versions,
        "engine": Value::Object(engine_block),
        "metrics": metrics,
        "metricsDetail": metrics_answer,
        "dataSources": data_sources,
        "writeTools": ["apply_changes", "save_setup"],
        "limits": {
            "maxBodyBytes": MAX_BODY,
            "maxAlternatives": DEFAULT_MAX_ALTERNATIVES,
            "hardMaxAlternatives": HARD_MAX_ALTERNATIVES,
            "maxOperations": DEFAULT_MAX_OPERATIONS,
            "hardMaxOperations": HARD_MAX_OPERATIONS,
            "maxDurationMs": DEFAULT_MAX_DURATION_MS,
            "hardMaxDurationMs": HARD_MAX_DURATION_MS,
            "cancellation": "Checked between operations/alternatives and cooperatively inside long Lua loops via a per-request cancellation file; partial results carry cancelled/partial/stopReason/coverage metadata and restore build state. Use cancel_work or POST /cancel; stale cancellations do not affect later calls.",
            "security": "Local only: Host must be 127.0.0.1 or localhost (optional port); a present Origin must be a local http(s) origin; POST bodies need Content-Type application/json.",
            "workspace": "JSON file; PATH_OF_SLOP_ASSISTANT_STATE overrides the default user config folder",
        },
        "workspace": assistant_state::info(),
        "warnings": warnings,
    });
    if include_schemas {
        if let Some(fields) = answer.as_object_mut() {
            fields.insert("schemas".into(), Value::Object(schemas));
        }
    }
    if let Some(fields) = answer.as_object_mut() {
        for (key, value) in identity_map {
            fields.insert(key, value);
        }
    }
    answer
}

fn experiment_result_stats(record: &ExperimentRecord) -> Value {
    if let Some(after) = record
        .results
        .get("after")
        .and_then(|after| after.get("stats").or_else(|| after.get("summary").and_then(|summary| summary.get("stats"))))
    {
        return after.clone();
    }
    if let Some(alternative) = record.results.get("alternatives").and_then(Value::as_array).and_then(|alternatives| alternatives.first()) {
        if let Some(after) = alternative
            .get("after")
            .and_then(|after| after.get("stats").or_else(|| after.get("summary").and_then(|summary| summary.get("stats"))))
        {
            return after.clone();
        }
    }
    Value::Null
}

fn experiment_result_warnings(record: &ExperimentRecord) -> Value {
    record
        .results
        .get("warnings")
        .cloned()
        .or_else(|| record.results.pointer("/after/summary/warnings").cloned())
        .unwrap_or_else(|| json!([]))
}

fn snapshot_patch_record(record: &SnapshotRecord, summary: Option<&Value>, parts: Option<&Value>) -> Value {
    let summary_value = summary.cloned().or_else(|| record.summary.clone());
    let stats = summary_value.as_ref().and_then(|summary| summary.get("stats")).cloned().unwrap_or(Value::Null);
    let warnings = summary_value
        .as_ref()
        .and_then(|summary| summary.get("warnings"))
        .cloned()
        .unwrap_or_else(|| json!([]));
    let mut value = Map::new();
    value.insert("snapshotId".into(), json!(record.id));
    value.insert("name".into(), json!(record.name));
    value.insert("source".into(), json!("snapshot"));
    if !stats.is_null() {
        value.insert("stats".into(), stats);
    }
    if let Some(summary) = summary_value {
        value.insert("summary".into(), summary);
    }
    value.insert("warnings".into(), warnings);
    value.insert(
        "version".into(),
        with_provenance_fields(json!({
            "engineVersion": record.engine_version,
            "gameVersion": record.game_version,
            "dataRevision": record.data_revision,
            "luaRevision": record.lua_revision,
            "luaDirty": record.lua_dirty,
            "luaCheckout": record.lua_checkout,
            "forkVersion": record.fork_version,
            "forkRevision": record.fork_revision,
        }), &record.provenance_fields),
    );
    if let Some(parts) = parts {
        value.insert("parts".into(), parts.clone());
    }
    Value::Object(value)
}

fn experiment_patch_record(record: &ExperimentRecord) -> Value {
    let stats = experiment_result_stats(record);
    let mut value = Map::new();
    value.insert("name".into(), json!(record.baseline.name.clone().unwrap_or_else(|| record.id.clone())));
    value.insert("source".into(), json!(format!("experiment {}", record.id)));
    if !stats.is_null() {
        value.insert("stats".into(), stats.clone());
        value.insert("summary".into(), json!({ "stats": stats }));
    }
    value.insert("warnings".into(), experiment_result_warnings(record));
    value.insert(
        "version".into(),
        with_provenance_fields(json!({
            "engineVersion": record.engine_version,
            "gameVersion": record.game_version,
            "dataRevision": record.data_revision,
            "luaRevision": record.lua_revision,
            "luaDirty": record.lua_dirty,
            "luaCheckout": record.lua_checkout,
            "forkVersion": record.fork_version,
            "forkRevision": record.fork_revision,
        }), &record.provenance_fields),
    );
    Value::Object(value)
}

fn load_workspace_patch_snapshot(shared: &Shared, id: &str) -> Result<Value, String> {
    let record = assistant_state::load_snapshot(id)?;
    let loaded = shared
        .with_scratch(|pool| {
            let summary = pool.load_build(&record.xml, &record.name)?;
            let parts = pool.request(0, &json!({ "cmd": "parts.export" }))?["parts"].clone();
            Ok((summary, parts))
        })
        .map_err(|error| error.to_string());
    match loaded {
        Ok((summary, parts)) => Ok(snapshot_patch_record(&record, Some(&summary), if parts.is_null() { None } else { Some(&parts) })),
        Err(_) => Ok(snapshot_patch_record(&record, None, None)),
    }
}

fn load_patch_side_by_id(shared: &Shared, id: &str) -> Result<Value, String> {
    match assistant_state::load_snapshot(id) {
        Ok(record) => {
            let loaded = shared
                .with_scratch(|pool| {
                    let summary = pool.load_build(&record.xml, &record.name)?;
                    let parts = pool.request(0, &json!({ "cmd": "parts.export" }))?["parts"].clone();
                    Ok((summary, parts))
                })
                .map_err(|error| error.to_string());
            match loaded {
                Ok((summary, parts)) => Ok(snapshot_patch_record(&record, Some(&summary), if parts.is_null() { None } else { Some(&parts) })),
                Err(_) => Ok(snapshot_patch_record(&record, None, None)),
            }
        }
        Err(error) if error.starts_with("no snapshot") => match assistant_state::read(|workspace| workspace.experiment(id).cloned()) {
            Ok(record) => Ok(experiment_patch_record(&record)),
            Err(_) => Err(format!("get_patch_impact couldn't find workspace snapshot or experiment '{id}'")),
        },
        Err(error) => Err(error),
    }
}

fn compare_engine_versions(shared: &Shared, args: &Value) -> Result<Value, String> {
    let fields = args
        .as_object()
        .ok_or_else(|| "compare_engine_versions arguments must be a JSON object".to_string())?;
    let mut prepared = fields.clone();
    prepared.remove("cmd");
    prepared.remove("snapshotId");
    if let Some(Value::String(id)) = prepared.get("snapshot").cloned() {
        let trimmed = id.trim();
        if !trimmed.is_empty() && !trimmed.contains("<PathOfBuilding") && !trimmed.contains("<Build") {
            let record = load_patch_side_by_id(shared, trimmed)?;
            prepared.insert("snapshot".into(), record);
        }
    }
    prepared.insert("cmd".into(), json!("knowledge.compare_versions"));
    engine_call_request(shared, None, &Value::Object(prepared))
}

fn get_patch_impact(shared: &Shared, args: &Value) -> Result<Value, String> {
    let mut prepared = match args {
        Value::Object(fields) => fields.clone(),
        _ => Map::new(),
    };
    for key in ["baseline", "changes"] {
        if let Some(value) = prepared.get(key).cloned() {
            if let Value::String(id) = value {
                if id.trim().is_empty() {
                    return Err(format!("get_patch_impact '{key}' workspace id is empty"));
                }
                let record = load_patch_side_by_id(shared, id.trim())?;
                prepared.insert(key.to_string(), record);
            } else if !value.is_object() && !value.is_null() {
                return Err(format!("get_patch_impact '{key}' must be a result record object or a workspace snapshot/experiment id"));
            }
        }
    }
    if let Some(value) = prepared.get("snapshot").cloned() {
        if let Value::String(id) = value {
            if id.trim().is_empty() {
                return Err("get_patch_impact 'snapshot' id is empty".to_string());
            }
            let record = load_workspace_patch_snapshot(shared, id.trim())?;
            prepared.insert("snapshot".into(), record);
        } else if !value.is_object() && !value.is_null() {
            return Err("get_patch_impact 'snapshot' must be a snapshot workspace id or object".to_string());
        }
    }
    prepared.remove("cmd");
    prepared.insert("cmd".into(), json!("knowledge.patch_impact"));
    engine_call_request(shared, None, &Value::Object(prepared))
}

fn owned_resources_args(args: &Value, default_shared_file: Option<&Path>) -> Value {
    let mut request = match args.as_object() {
        Some(fields) => fields.clone(),
        None => Map::new(),
    };
    if !request.contains_key("sharedFile") {
        match default_shared_file.filter(|path| path.is_file()) {
            Some(path) => {
                request.insert("sharedFile".into(), json!(path.to_string_lossy()));
            }
            None if !request.contains_key("sharedItems") => {
                // Block market.rs's automatic default-path injection when the default file doesn't exist; Lua sees null/nil.
                request.insert("sharedFile".into(), Value::Null);
            }
            None => {}
        }
    }
    Value::Object(request)
}

fn get_owned_resources(shared: &Shared, args: &Value) -> Result<Value, String> {
    let documents = shared.documents_dir();
    let root = shared.pob_root();
    let settings = crate::items::settings_file(documents.as_deref(), root.as_deref());
    let existing = settings.as_deref().filter(|path| path.is_file());
    let fields = args.as_object();
    let blocks_missing_default = fields.is_none_or(|fields| !fields.contains_key("sharedFile") && !fields.contains_key("sharedItems")) && existing.is_none();
    let prepared = owned_resources_args(args, settings.as_deref());
    let mut answer = crate::market::get_owned_resources(shared, &prepared)?;
    if blocks_missing_default {
        // market.rs's fallback warns whenever sharedFile is present; remove that warning when it was only our null
        // sentinel that stopped it from injecting a nonexistent default path.
        if let Some(warnings) = answer.get_mut("warnings").and_then(Value::as_array_mut) {
            warnings.retain(|warning| warning.as_str() != Some("shared items file could only be read by the Lua engine; supplied data was used instead"));
        }
    }
    Ok(answer)
}

fn record_price_best_effort(args: &Value, result: &Value) {
    let (timestamp, created_at) = assistant_state::now_timestamp();
    let source = result
        .get("source")
        .and_then(Value::as_str)
        .or_else(|| result.get("currency").and_then(Value::as_str))
        .or_else(|| args.get("source").and_then(Value::as_str))
        .map(str::to_string);
    let league = result.get("league").and_then(Value::as_str).or_else(|| args.get("league").and_then(Value::as_str)).map(str::to_string);
    let _ = assistant_state::append_price(PriceRecord {
        id: assistant_state::new_id("price"),
        created_at,
        timestamp,
        source,
        league,
        note: None,
        data: result.clone(),
    });
}

fn record_craft_outcome_best_effort(tool_name: &str, args: &Value, result: &Value) {
    let (timestamp, created_at) = assistant_state::now_timestamp();
    let _ = assistant_state::append_craft_outcome(CraftOutcomeRecord {
        id: assistant_state::new_id("craft"),
        created_at,
        timestamp,
        tool: tool_name.to_string(),
        note: requested_note(args),
        data: result.clone(),
    });
}

fn list_experiments(args: &Value) -> Result<Value, String> {
    let limit = number_arg(args, &["limit"])?.unwrap_or(50).clamp(1, 500) as usize;
    let offset = number_arg(args, &["offset"])?.unwrap_or(0) as usize;
    let kind = str_arg(args, &["kind"]).map(str::to_string);
    let include_results = args.get("includeResults").and_then(Value::as_bool).unwrap_or(false);
    let (total, rows) = assistant_state::read(|workspace| {
        let filtered: Vec<&ExperimentRecord> = workspace.experiments.iter().rev().filter(|record| kind.as_deref().is_none_or(|kind| record.kind == kind)).collect();
        let total = filtered.len();
        let rows: Vec<Value> = filtered.into_iter().skip(offset).take(limit).map(|record| record.summary_json(include_results)).collect();
        Ok((total, rows))
    })?;
    let returned = rows.len();
    Ok(with_ok(json!({
        "total": total,
        "offset": offset,
        "limit": limit,
        "returned": returned,
        "truncated": offset + returned < total,
        "hasMore": offset + returned < total,
        "experiments": rows,
        "workspace": assistant_state::info(),
    })))
}

fn get_experiment(args: &Value) -> Result<Value, String> {
    let id = str_arg(args, &["id", "experiment", "experimentId"]).ok_or_else(|| "get_experiment needs an experiment 'id'".to_string())?;
    let include_baseline_xml = args.get("includeBaselineXml").and_then(Value::as_bool).unwrap_or(false);
    let record = assistant_state::read(|workspace| workspace.experiment(id).cloned())?;
    let baseline_public = record.baseline.public_json();
    let baseline_xml_length = record.baseline.xml.as_ref().map(|xml| xml.len()).unwrap_or(0);
    let target_xml_lengths: Vec<usize> = record.targets.iter().map(|target| target.get("xml").and_then(Value::as_str).map(str::len).unwrap_or(0)).collect();
    let mut experiment = record;
    if !include_baseline_xml {
        experiment.baseline.xml = None;
        for target in &mut experiment.targets {
            if let Some(fields) = target.as_object_mut() {
                fields.remove("xml");
            }
        }
    }
    Ok(with_ok(json!({
        "experiment": experiment,
        "baseline": baseline_public,
        "baselineXmlLength": baseline_xml_length,
        "targetXmlLengths": target_xml_lengths,
        "workspace": assistant_state::info(),
    })))
}

fn object_map(value: Option<&Value>) -> Map<String, Value> {
    value.and_then(Value::as_object).cloned().unwrap_or_default()
}

fn stats_map_from(value: Option<&Value>) -> Map<String, Value> {
    value.and_then(Value::as_object).cloned().unwrap_or_default()
}

fn entry_stats(entry: &Value) -> Value {
    entry
        .get("stats")
        .cloned()
        .or_else(|| entry.get("summary").and_then(|summary| summary.get("stats")).cloned())
        .unwrap_or(Value::Null)
}

fn entry_before_after(entry: &Value) -> (Value, Value) {
    let before = entry
        .get("before")
        .and_then(|before| before.get("stats").or_else(|| before.get("summary").and_then(|summary| summary.get("stats"))))
        .cloned()
        .unwrap_or(Value::Null);
    let after = entry
        .get("after")
        .and_then(|after| after.get("stats").or_else(|| after.get("summary").and_then(|summary| summary.get("stats"))))
        .cloned()
        .unwrap_or(Value::Null);
    (before, after)
}

fn record_versions(record: &ExperimentRecord) -> Value {
    with_provenance_fields(
        json!({
            "engineVersion": record.engine_version,
            "gameVersion": record.game_version,
            "dataRevision": record.data_revision,
            "luaRevision": record.lua_revision,
            "luaDirty": record.lua_dirty,
            "luaCheckout": record.lua_checkout,
            "forkVersion": record.fork_version,
            "forkRevision": record.fork_revision,
        }),
        &record.provenance_fields,
    )
}

fn snapshot_versions(snapshot: &SnapshotRecord) -> Value {
    with_provenance_fields(
        json!({
            "engineVersion": snapshot.engine_version,
            "gameVersion": snapshot.game_version,
            "dataRevision": snapshot.data_revision,
            "luaRevision": snapshot.lua_revision,
            "luaDirty": snapshot.lua_dirty,
            "luaCheckout": snapshot.lua_checkout,
            "forkVersion": snapshot.fork_version,
            "forkRevision": snapshot.fork_revision,
        }),
        &snapshot.provenance_fields,
    )
}

fn add_metric_keys(set: &mut BTreeSet<String>, value: Option<&Value>) {
    if let Some(fields) = value.and_then(Value::as_object) {
        for key in fields.keys() {
            set.insert(key.clone());
        }
    }
}

fn first_error_text(entry: &Value) -> Value {
    if let Some(error) = entry.get("error").filter(|value| !value.is_null()) {
        return error.clone();
    }
    if let Some(errors) = entry.get("errors").and_then(Value::as_array).filter(|list| !list.is_empty()) {
        return json!(join_errors(errors));
    }
    Value::Null
}

fn present_comparison(shared: &Shared, args: &Value) -> Result<Value, String> {
    let title = str_arg(args, &["title", "name"]).unwrap_or("Comparison").to_string();
    let experiment_ids = string_array(args.get("experiments").or_else(|| args.get("experimentIds")));
    let snapshot_ids = string_array(args.get("snapshots").or_else(|| args.get("snapshotIds")));
    let requested_metrics = string_array(args.get("metrics").or_else(|| args.get("stats")));
    let (experiments, snapshots) = assistant_state::read(|workspace| {
        let mut experiments = Vec::new();
        for id in &experiment_ids {
            experiments.push(workspace.experiment(id)?.clone());
        }
        let mut snapshots = Vec::new();
        for id in &snapshot_ids {
            snapshots.push(workspace.snapshot(id)?.clone());
        }
        Ok((experiments, snapshots))
    })?;
    let mut rows: Vec<Value> = Vec::new();
    let mut row_sources: Vec<Option<(String, String)>> = Vec::new();
    let mut metric_set: BTreeSet<String> = requested_metrics.iter().cloned().collect();

    for record in &experiments {
        let baseline_label = record.baseline.name.clone().unwrap_or_else(|| record.id.clone());
        let historical_versions = record_versions(record);
        if record.kind == "compare_snapshots" {
            if let Some(base) = record.results.get("base") {
                let base_stats = entry_stats(base);
                let mut base_values = object_map(base.get("values"));
                if base_values.is_empty() {
                    base_values = stats_map_from(Some(&base_stats));
                }
                add_metric_keys(&mut metric_set, Some(&Value::Object(base_values.clone())));
                add_metric_keys(&mut metric_set, Some(&base_stats));
                let base_name = base.get("name").and_then(Value::as_str).unwrap_or("base").to_string();
                let source = record.baseline.xml.as_ref().filter(|xml| !xml.is_empty()).map(|xml| (xml.clone(), base_name.clone()));
                let mut row = json!({
                    "kind": "base",
                    "targetKind": base.get("kind"),
                    "id": format!("{}:base", record.id),
                    "experimentId": record.id,
                    "label": format!("{baseline_label} / base"),
                    "baseline": record.baseline.public_json(),
                    "source": base.get("source"),
                    "name": base.get("name"),
                    "supported": true,
                    "summary": base.get("summary"),
                    "stats": base_stats,
                    "values": Value::Object(base_values),
                    "deltas": {},
                    "metricInfo": base.get("metricInfo").or_else(|| record.results.get("metricInfo")),
                    "scenario": base.get("scenario").or_else(|| record.results.get("scenario")),
                    "parts": base.get("parts"),
                    "checks": base.get("checks"),
                    "historicalVersions": historical_versions,
                    "success": true,
                });
                if let Some(fields) = row.as_object_mut() {
                    if fields.get("scenario").is_some_and(Value::is_null) {
                        fields.remove("scenario");
                    }
                }
                rows.push(row);
                row_sources.push(source);
            }
            if let Some(comparisons) = record.results.get("comparisons").and_then(Value::as_array) {
                for (index, comparison) in comparisons.iter().enumerate() {
                    let target_stats = entry_stats(comparison);
                    let mut target_values = object_map(comparison.get("values"));
                    if target_values.is_empty() {
                        target_values = stats_map_from(Some(&target_stats));
                    }
                    let mut deltas = object_map(comparison.get("deltas"));
                    if deltas.is_empty() {
                        deltas = object_map(comparison.get("gaps"));
                    }
                    if deltas.is_empty() {
                        deltas = object_map(comparison.get("delta"));
                    }
                    add_metric_keys(&mut metric_set, Some(&Value::Object(target_values.clone())));
                    add_metric_keys(&mut metric_set, Some(&Value::Object(deltas.clone())));
                    add_metric_keys(&mut metric_set, Some(&target_stats));
                    let target_kind = comparison.get("kind").and_then(Value::as_str).unwrap_or("target");
                    let target_id = comparison.get("id").and_then(Value::as_str);
                    let target_source = comparison.get("source").and_then(Value::as_str);
                    let target_name = comparison.get("name").and_then(Value::as_str);
                    let label = format!(
                        "{baseline_label} / {}",
                        target_name.or(target_id).or(target_source).unwrap_or(target_kind)
                    );
                    let source = record
                        .targets
                        .iter()
                        .find(|target| {
                            let same_id = match (target_id, target.get("id").and_then(Value::as_str)) {
                                (Some(left), Some(right)) => left == right,
                                _ => false,
                            };
                            let same_source = match (target_source, target.get("source").and_then(Value::as_str)) {
                                (Some(left), Some(right)) => left == right,
                                _ => false,
                            };
                            let same_name = match (target_name, target.get("name").and_then(Value::as_str)) {
                                (Some(left), Some(right)) => left == right,
                                _ => false,
                            };
                            same_id || same_source || same_name
                        })
                        .and_then(|target| {
                            target
                                .get("xml")
                                .and_then(Value::as_str)
                                .filter(|xml| !xml.is_empty())
                                .map(|xml| (xml.to_string(), target_name.unwrap_or("Target").to_string()))
                        })
                        .or_else(|| {
                            if target_kind == "snapshot" {
                                target_id
                                    .and_then(|id| assistant_state::load_snapshot(id).ok())
                                    .map(|snapshot| (snapshot.xml, snapshot.name))
                            } else {
                                None
                            }
                        });
                    let supported = comparison.get("supported").and_then(Value::as_bool).unwrap_or(true);
                    let mut row = json!({
                        "kind": "comparison",
                        "targetKind": target_kind,
                        "id": target_id.map(|id| format!("{}:{}", record.id, id)).unwrap_or_else(|| format!("{}:target:{}", record.id, index + 1)),
                        "experimentId": record.id,
                        "targetId": target_id,
                        "source": target_source,
                        "name": target_name,
                        "label": label,
                        "baseline": record.baseline.public_json(),
                        "supported": supported,
                        "summary": comparison.get("summary"),
                        "stats": target_stats,
                        "values": Value::Object(target_values),
                        "deltas": Value::Object(deltas.clone()),
                        "gaps": comparison.get("gaps").cloned().unwrap_or(Value::Object(deltas.clone())),
                        "delta": comparison.get("delta").cloned().unwrap_or(Value::Object(deltas)),
                        "error": first_error_text(comparison),
                        "errors": comparison.get("errors"),
                        "warnings": comparison.get("warnings"),
                        "scenario": comparison.get("scenario").or_else(|| record.results.get("scenario")),
                        "metricInfo": comparison.get("metricInfo").or_else(|| record.results.get("metricInfo")),
                        "settingsAligned": comparison.get("settingsAligned"),
                        "settingsDifferences": comparison.get("settingsDifferences"),
                        "diff": comparison.get("diff"),
                        "parts": comparison.get("parts"),
                        "checks": comparison.get("checks"),
                        "xmlHash": comparison.get("xmlHash"),
                        "success": supported,
                        "historicalVersions": historical_versions,
                    });
                    if let Some(fields) = row.as_object_mut() {
                        for key in ["scenario", "metricInfo", "settingsAligned", "settingsDifferences", "diff", "parts", "checks", "xmlHash", "errors", "warnings", "error"] {
                            if fields.get(key).is_some_and(Value::is_null) {
                                fields.remove(key);
                            }
                        }
                    }
                    rows.push(row);
                    row_sources.push(source);
                }
            }
            continue;
        }
        if let Some(alternatives) = record.results.get("alternatives").and_then(Value::as_array) {
            for alternative in alternatives {
                let (before_stats, after_stats) = entry_before_after(alternative);
                let mut after_values = object_map(alternative.pointer("/outputs/after"));
                if after_values.is_empty() {
                    after_values = stats_map_from(Some(&after_stats));
                }
                let mut before_values = object_map(alternative.pointer("/outputs/before"));
                if before_values.is_empty() {
                    before_values = stats_map_from(Some(&before_stats));
                }
                let mut deltas = object_map(alternative.pointer("/outputs/delta"));
                if deltas.is_empty() {
                    deltas = object_map(alternative.get("delta"));
                }
                add_metric_keys(&mut metric_set, Some(&Value::Object(after_values.clone())));
                add_metric_keys(&mut metric_set, Some(&Value::Object(before_values)));
                add_metric_keys(&mut metric_set, Some(&Value::Object(deltas.clone())));
                add_metric_keys(&mut metric_set, Some(&after_stats));
                let alternative_id = alternative.get("id").and_then(Value::as_str).unwrap_or("alternative");
                let error = first_error_text(alternative);
                let mut row = json!({
                    "kind": "alternative",
                    "id": format!("{}:{}", record.id, alternative_id),
                    "experimentId": record.id,
                    "alternativeId": alternative_id,
                    "label": format!("{baseline_label} / {alternative_id}"),
                    "baseline": record.baseline.public_json(),
                    "before": before_stats,
                    "after": after_stats,
                    "stats": after_stats,
                    "values": Value::Object(after_values),
                    "deltas": Value::Object(deltas.clone()),
                    "delta": alternative.get("delta").cloned().unwrap_or(Value::Object(deltas)),
                    "success": alternative.get("success").cloned().unwrap_or_else(|| alternative.get("ok").cloned().unwrap_or(Value::Null)),
                    "ok": alternative.get("ok").cloned().unwrap_or(Value::Null),
                    "skipped": alternative.get("skipped").cloned().unwrap_or(Value::Null),
                    "evaluated": alternative.get("evaluated").cloned().unwrap_or(Value::Null),
                    "error": error,
                    "errors": alternative.get("errors"),
                    "warnings": alternative.get("warnings"),
                    "scenario": alternative.get("scenario"),
                    "metricInfo": alternative.get("metricInfo"),
                    "settings": alternative.get("settings"),
                    "operationResults": alternative.get("results"),
                    "truncated": alternative.get("truncated"),
                    "stopReason": alternative.get("stopReason"),
                    "historicalVersions": historical_versions,
                });
                if let Some(fields) = row.as_object_mut() {
                    for key in ["error", "errors", "warnings", "scenario", "metricInfo", "settings", "operationResults", "truncated", "stopReason", "skipped", "evaluated", "ok"] {
                        if fields.get(key).is_some_and(Value::is_null) {
                            fields.remove(key);
                        }
                    }
                }
                rows.push(row);
                row_sources.push(None);
            }
            continue;
        }
        let (before_stats, after_stats) = entry_before_after(&record.results);
        let mut after_values = object_map(record.results.pointer("/outputs/after"));
        if after_values.is_empty() {
            after_values = stats_map_from(Some(&after_stats));
        }
        let mut before_values = object_map(record.results.pointer("/outputs/before"));
        if before_values.is_empty() {
            before_values = stats_map_from(Some(&before_stats));
        }
        let mut deltas = object_map(record.results.pointer("/outputs/delta"));
        if deltas.is_empty() {
            deltas = object_map(record.results.get("delta"));
        }
        add_metric_keys(&mut metric_set, Some(&Value::Object(after_values.clone())));
        add_metric_keys(&mut metric_set, Some(&Value::Object(before_values)));
        add_metric_keys(&mut metric_set, Some(&Value::Object(deltas.clone())));
        add_metric_keys(&mut metric_set, Some(&after_stats));
        let error = first_error_text(&record.results);
        let mut row = json!({
            "kind": "experiment",
            "experimentKind": record.kind,
            "id": record.id,
            "label": baseline_label,
            "baseline": record.baseline.public_json(),
            "before": before_stats,
            "after": after_stats,
            "stats": after_stats,
            "values": Value::Object(after_values),
            "deltas": Value::Object(deltas.clone()),
            "delta": record.results.get("delta").cloned().unwrap_or(Value::Object(deltas)),
            "success": record.results.get("success").cloned().unwrap_or(Value::Null),
            "error": error,
            "errors": record.results.get("errors"),
            "warnings": record.results.get("warnings"),
            "scenario": record.results.get("scenario"),
            "metricInfo": record.results.get("metricInfo"),
            "settings": record.results.get("settings"),
            "operationResults": record.results.get("results"),
            "truncated": record.results.get("truncated"),
            "stopReason": record.results.get("stopReason"),
            "historicalVersions": historical_versions,
        });
        if let Some(fields) = row.as_object_mut() {
            for key in ["error", "errors", "warnings", "scenario", "metricInfo", "settings", "operationResults", "truncated", "stopReason", "success"] {
                if fields.get(key).is_some_and(Value::is_null) {
                    fields.remove(key);
                }
            }
        }
        rows.push(row);
        row_sources.push(None);
    }
    for snapshot in &snapshots {
        let summary = snapshot.summary.clone().unwrap_or(Value::Null);
        let stats = summary.get("stats").cloned().unwrap_or(Value::Null);
        let values = stats_map_from(Some(&stats));
        add_metric_keys(&mut metric_set, Some(&Value::Object(values.clone())));
        let mut row = json!({
            "kind": "snapshot",
            "id": snapshot.id,
            "snapshotId": snapshot.id,
            "label": snapshot.name,
            "source": snapshot.source,
            "stats": stats,
            "values": Value::Object(values),
            "deltas": {},
            "summary": summary,
            "xmlHash": snapshot.xml_hash,
            "metadata": snapshot.metadata,
            "historicalVersions": snapshot_versions(snapshot),
        });
        if row["summary"].is_null() {
            if let Some(fields) = row.as_object_mut() {
                fields.remove("summary");
            }
        }
        rows.push(row);
        row_sources.push(Some((snapshot.xml.clone(), snapshot.name.clone())));
    }
    if let Some(extra) = args.get("rows") {
        match extra {
            Value::Array(items) => {
                for item in items {
                    add_metric_keys(&mut metric_set, item.get("values"));
                    add_metric_keys(&mut metric_set, item.get("stats"));
                    add_metric_keys(&mut metric_set, item.get("deltas"));
                    add_metric_keys(&mut metric_set, item.get("delta"));
                    rows.push(item.clone());
                    row_sources.push(None);
                }
            }
            Value::Null => {}
            other => {
                add_metric_keys(&mut metric_set, other.get("values"));
                add_metric_keys(&mut metric_set, other.get("stats"));
                rows.push(other.clone());
                row_sources.push(None);
            }
        }
    }
    let metrics: Vec<String> = if !requested_metrics.is_empty() {
        let mut ordered = Vec::new();
        for metric in &requested_metrics {
            if !ordered.iter().any(|entry| entry == metric) {
                ordered.push(metric.clone());
            }
        }
        ordered
    } else {
        metric_set.into_iter().collect()
    };

    // Recalculate metrics a snapshot or stored comparison row does not carry, on demand, keeping historical values
    // and versions separate from the executing engine's revision and scenario.
    for (index, row) in rows.iter_mut().enumerate() {
        let Some((xml, name)) = row_sources[index].clone() else { continue };
        if xml.is_empty() {
            continue;
        }
        let existing = object_map(row.get("values"));
        let missing_any = metrics.iter().any(|metric| !existing.get(metric).is_some_and(|value| !value.is_null()));
        if !missing_any {
            continue;
        }
        let recalculated = shared.with_scratch(|pool| {
            pool.load_build(&xml, &name)?;
            let reading = read_metric_details(pool, &metrics).map_err(pob_engine::Error::new)?;
            let info = scratch_engine_info(pool);
            Ok((reading, info))
        });
        match recalculated {
            Ok((Some(reading), info)) => {
                let mut values = Map::new();
                for metric in &metrics {
                    let value = if reading.values.contains_key(metric) {
                        reading.values.get(metric).cloned().unwrap_or(Value::Null)
                    } else if reading.missing.iter().any(|missing| missing == metric) {
                        Value::Null
                    } else {
                        existing.get(metric).cloned().unwrap_or(Value::Null)
                    };
                    values.insert(metric.clone(), value);
                }
                if let Some(fields) = row.as_object_mut() {
                    fields.insert("historicalValues".into(), Value::Object(existing));
                    fields.insert("values".into(), Value::Object(values));
                    fields.insert("recalculated".into(), json!(true));
                    fields.insert("recalculatedMetrics".into(), json!(metrics));
                    fields.insert("executingVersions".into(), executing_versions(&info));
                    if let Some(scenario) = reading.scenario.clone() {
                        if let Some(previous) = fields.get("scenario").cloned().filter(|value| !value.is_null()) {
                            fields.insert("historicalScenario".into(), previous);
                        }
                        fields.insert("scenario".into(), scenario);
                    }
                    if !reading.metric_info.is_empty() {
                        let mut info_map = fields.get("metricInfo").and_then(Value::as_object).cloned().unwrap_or_default();
                        for (key, value) in reading.metric_info {
                            info_map.insert(key, value);
                        }
                        fields.insert("metricInfo".into(), Value::Object(info_map));
                    }
                }
            }
            Ok((None, _)) => {
                if let Some(fields) = row.as_object_mut() {
                    fields.insert("recalculationError".into(), json!("metrics.values is unavailable in the executing engine"));
                }
            }
            Err(error) => {
                if let Some(fields) = row.as_object_mut() {
                    fields.insert("recalculationError".into(), json!(error.to_string()));
                }
            }
        }
    }

    // Recompute comparison deltas after any on-demand recalculation, using the matching base row.
    let mut base_values_by_experiment: std::collections::HashMap<String, Map<String, Value>> = std::collections::HashMap::new();
    for row in &rows {
        if row.get("kind").and_then(Value::as_str) == Some("base") {
            if let (Some(experiment_id), Some(values)) = (row.get("experimentId").and_then(Value::as_str), row.get("values").and_then(Value::as_object)) {
                base_values_by_experiment.insert(experiment_id.to_string(), values.clone());
            }
        }
    }
    for row in &mut rows {
        if row.get("kind").and_then(Value::as_str) == Some("comparison") {
            if let Some(experiment_id) = row.get("experimentId").and_then(Value::as_str) {
                if let Some(base_values) = base_values_by_experiment.get(experiment_id) {
                    let target_values = object_map(row.get("values"));
                    let deltas = metric_deltas(base_values, &target_values, &metrics);
                    if let Some(fields) = row.as_object_mut() {
                        fields.insert("deltas".into(), Value::Object(deltas.clone()));
                        fields.insert("gaps".into(), Value::Object(deltas.clone()));
                        fields.insert("delta".into(), Value::Object(deltas));
                    }
                }
            }
        }
    }

    for row in &mut rows {
        let after = row.get("after").cloned().or_else(|| row.get("stats").cloned()).unwrap_or(Value::Null);
        let before = row.get("before").cloned().unwrap_or(Value::Null);
        let mut values = object_map(row.get("values"));
        let mut deltas = object_map(row.get("deltas"));
        let delta_object = row.get("delta").and_then(Value::as_object).cloned();
        let gaps_object = row.get("gaps").and_then(Value::as_object).cloned();
        for metric in &metrics {
            if !values.contains_key(metric) {
                let fallback = after
                    .get(metric)
                    .cloned()
                    .or_else(|| before.get(metric).cloned())
                    .unwrap_or(Value::Null);
                values.insert(metric.clone(), fallback);
            }
            if !deltas.contains_key(metric) {
                let fallback = delta_object
                    .as_ref()
                    .and_then(|fields| fields.get(metric))
                    .cloned()
                    .or_else(|| gaps_object.as_ref().and_then(|fields| fields.get(metric)).cloned())
                    .unwrap_or(Value::Null);
                deltas.insert(metric.clone(), fallback);
            }
        }
        if let Some(fields) = row.as_object_mut() {
            fields.insert("values".into(), Value::Object(values));
            fields.insert("deltas".into(), Value::Object(deltas));
        }
    }

    let (timestamp, created_at) = assistant_state::now_timestamp();
    let record = ComparisonPresentation {
        id: assistant_state::new_id("cmp"),
        title,
        created_at,
        timestamp,
        metrics,
        rows: Value::Array(rows),
        notes: requested_note(args),
        experiment_ids,
        snapshot_ids,
        payload: args.get("payload").or_else(|| args.get("comparison")).cloned().unwrap_or(Value::Null),
    };
    assistant_state::append_comparison(record.clone())?;
    Ok(with_ok(json!({ "id": record.id, "presentation": record })))
}

fn get_schema(shared: &Shared, args: &Value) -> Result<Value, String> {
    let definitions = tool_definitions();
    let names_arg = |value: Option<&Value>| {
        let mut names = string_array(value);
        if names.is_empty() {
            if let Some(text) = value.and_then(Value::as_str).map(str::trim).filter(|value| !value.is_empty()) {
                names.push(text.to_string());
            }
        }
        names
    };
    let mut tool_names = names_arg(args.get("tool").or_else(|| args.get("tools")));
    let mut command_names = names_arg(args.get("command").or_else(|| args.get("commands")));
    if tool_names.is_empty() && command_names.is_empty() {
        if let Some(name) = str_arg(args, &["name", "id"]) {
            if definitions.iter().any(|definition| definition["name"].as_str() == Some(name)) {
                tool_names.push(name.to_string());
            } else {
                command_names.push(name.to_string());
            }
        }
    }
    if tool_names.is_empty() && command_names.is_empty() {
        return Err("get_schema needs a tool name and/or engine command name (string or array)".to_string());
    }
    let mut tools = Map::new();
    for name in &tool_names {
        let Some(definition) = definitions.iter().find(|definition| definition["name"].as_str() == Some(name.as_str())) else {
            return Err(format!("unknown assistant tool '{name}'"));
        };
        tools.insert(
            name.clone(),
            json!({
                "name": name,
                "description": definition.get("description").cloned().unwrap_or(Value::Null),
                "inputSchema": definition.get("inputSchema").cloned().unwrap_or(Value::Null),
            }),
        );
    }
    let mut warnings: Vec<Value> = Vec::new();
    let commands = if command_names.is_empty() {
        Value::Null
    } else {
        let request = json!({
            "cmd": "schema.get",
            "names": command_names,
            "includeResponse": args.get("includeResponse").and_then(Value::as_bool).unwrap_or(true),
        });
        match shared.build_request(&request) {
            Ok(answer) => answer.get("schemas").cloned().unwrap_or(Value::Null),
            Err(error) => {
                warnings.push(json!(format!("engine command schemas unavailable: {error}")));
                Value::Null
            }
        }
    };
    Ok(json!({
        "tools": Value::Object(tools),
        "commands": commands,
        "warnings": warnings,
    }))
}

fn call_tool(shared: &Shared, name: &str, args: &Value) -> Result<Value, String> {
    let result: Result<Value, String> = match name {
        "get_open_build" => {
            let include = args["include"].as_array().map(|list| list.iter().filter_map(|value| value.as_str().map(str::to_string)).collect::<Vec<_>>());
            build_info(shared, include.as_deref())
        }
        "get_build" => get_build(shared, args),
        "get_capabilities" => Ok(capabilities(shared, args)),
        "get_schema" => get_schema(shared, args),
        "pull_character" => pull_character(shared, args),
        "get_checks" => get_checks(shared, args),
        "search_game_data" => engine_call(shared, args, "data.search"),
        "get_metrics" => engine_call(shared, args, "metrics.list"),
        "explain_stat" => engine_call(shared, args, "stat.explain"),
        "get_combat_settings" => get_combat_settings(shared, args),
        "experiment" => evaluate_changes(shared, args),
        "create_snapshot" => create_snapshot(shared, args),
        "evaluate_changes" => evaluate_changes(shared, args),
        "evaluate_many" => evaluate_many(shared, args),
        "compare_snapshots" => compare_snapshots(shared, args),
        "rank_candidates" => engine_call(shared, args, "rank.candidates"),
        "list_setups" => engine_call(shared, args, "setups.list"),
        "save_setup" => save_setup(shared, args),
        "apply_changes" => apply_changes(shared, args),
        "inspect_item" => engine_call(shared, args, "item.inspect"),
        "get_crafting_actions" => engine_call(shared, args, "craft.actions"),
        "simulate_craft" => engine_call(shared, args, "craft.simulate").map(|value| {
            record_craft_outcome_best_effort("simulate_craft", args, &value);
            value
        }),
        "evaluate_crafting_plan" => engine_call(shared, args, "craft.plan").map(|value| {
            record_craft_outcome_best_effort("evaluate_crafting_plan", args, &value);
            value
        }),
        "quote_crafting_route" => engine_call(shared, args, "craft.quote"),
        "build_trade_query" | "build_trade_search" => engine_call(shared, args, "trade.build"),
        "search_trade" => crate::market::search_trade(shared, args),
        "fetch_listings" => crate::market::fetch_listings(shared, args),
        "simulate_listings" => engine_call(shared, args, "trade.simulate"),
        "get_market_prices" => crate::market::get_market_prices(shared, args).map(|value| {
            record_price_best_effort(args, &value);
            value
        }),
        "get_owned_resources" => get_owned_resources(shared, args),
        "measure_sensitivity" => engine_call(shared, args, "analysis.sensitivity"),
        "find_breakpoints" => engine_call(shared, args, "analysis.breakpoints"),
        "search_changes" => engine_call(shared, args, "analysis.search"),
        "get_craft_transitions" => engine_call(shared, args, "craft.transitions"),
        "search_crafting_routes" => engine_call(shared, args, "craft.routes"),
        "observe_item_change" => engine_call(shared, args, "item.observe"),
        "simulate_encounter" => engine_call(shared, args, "analysis.encounter"),
        "evaluate_uncertainty" => engine_call(shared, args, "analysis.uncertainty"),
        "get_mechanic_support" => engine_call(shared, args, "knowledge.mechanic_support"),
        "compare_engine_versions" => compare_engine_versions(shared, args),
        "get_patch_impact" => get_patch_impact(shared, args),
        "list_experiments" => list_experiments(args),
        "get_experiment" => get_experiment(args),
        "present_comparison" => present_comparison(shared, args),
        "release_snapshot" => release_snapshot(args),
        "cancel_work" => Ok(json!({ "cancelled": true, "generation": request_cancel() })),
        "rank_upgrades" => engine_call(shared, args, "planner.upgrades"),
        "transition_plan" => engine_call(shared, args, "planner.transition"),
        "crafting_help" => engine_call(shared, args, "craft.help"),
        "compare_builds" => {
            let references = string_array(args.get("references"));
            compare::compare(shared, &references, args["stat"].as_str()).map_err(|error| error.to_string())
        }
        other => Err(format!("unknown tool '{other}'")),
    };
    result.map(with_ok)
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
        "notifications/initialized" => return (None, true),
        "notifications/cancelled" => {
            request_cancel();
            return (None, true);
        }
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

struct HttpRequest {
    method: String,
    path: String,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

impl HttpRequest {
    fn header_values(&self, name: &str) -> Vec<&str> {
        self.headers.iter().filter(|(key, _)| key.eq_ignore_ascii_case(name)).map(|(_, value)| value.as_str()).collect()
    }
}

fn host_is_local(host: &str) -> bool {
    let host = host.trim();
    if host.is_empty() {
        return false;
    }
    let (hostname, port) = match host.rsplit_once(':') {
        Some((name, port)) if !name.contains(':') => (name, Some(port)),
        _ => (host, None),
    };
    if let Some(port) = port {
        if port.is_empty() || !port.chars().all(|c| c.is_ascii_digit()) || port.parse::<u16>().is_err() {
            return false;
        }
    }
    hostname.eq_ignore_ascii_case("localhost") || hostname == "127.0.0.1"
}

fn origin_is_local(origin: &str) -> bool {
    let origin = origin.trim();
    let bytes = origin.as_bytes();
    let rest = if bytes.get(..7).is_some_and(|prefix| prefix.eq_ignore_ascii_case(b"http://")) {
        origin.get(7..)
    } else if bytes.get(..8).is_some_and(|prefix| prefix.eq_ignore_ascii_case(b"https://")) {
        origin.get(8..)
    } else {
        None
    };
    let Some(rest) = rest else { return false; };
    if rest.contains('/') || rest.contains('@') || rest.contains('?') || rest.contains('#') {
        return false;
    }
    host_is_local(rest)
}

fn media_type_is_json(value: &str) -> bool {
    value.split(';').next().map(str::trim).is_some_and(|media| media.eq_ignore_ascii_case("application/json"))
}

fn validate_http_request(request: &HttpRequest) -> Result<(), (u16, String)> {
    let hosts = request.header_values("host");
    if hosts.is_empty() {
        return Err((403, "missing Host header; the assistant server only accepts localhost or 127.0.0.1".to_string()));
    }
    if hosts.len() > 1 {
        return Err((403, "multiple Host headers are not allowed".to_string()));
    }
    if !host_is_local(hosts[0]) {
        return Err((403, format!("Host '{}' is not localhost or 127.0.0.1", hosts[0])));
    }
    let origins = request.header_values("origin");
    if origins.len() > 1 {
        return Err((403, "multiple Origin headers are not allowed".to_string()));
    }
    if let Some(origin) = origins.first() {
        if !origin_is_local(origin) {
            return Err((403, format!("cross-origin request rejected (Origin '{}')", origin)));
        }
    }
    if request.method.eq_ignore_ascii_case("POST") {
        let content_types = request.header_values("content-type");
        if content_types.len() > 1 {
            return Err((415, "multiple Content-Type headers are not allowed".to_string()));
        }
        match (request.body.is_empty(), content_types.first()) {
            (false, Some(value)) if media_type_is_json(value) => {}
            (false, Some(value)) => return Err((415, format!("POST bodies require Content-Type application/json, not '{}'", value))),
            (false, None) => return Err((415, "POST bodies require Content-Type application/json".to_string())),
            (true, Some(value)) if !media_type_is_json(value) => {
                return Err((415, format!("POST Content-Type must be application/json, not '{}'", value)))
            }
            _ => {}
        }
    }
    Ok(())
}

fn read_request(stream: &mut TcpStream) -> std::io::Result<HttpRequest> {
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
    let mut headers: Vec<(String, String)> = Vec::new();
    let mut length = 0usize;
    let mut expect_continue = false;
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            let name = name.trim().to_ascii_lowercase();
            let value = value.trim().to_string();
            if name == "content-length" {
                length = value.parse().map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidData, "invalid Content-Length"))?;
            }
            if name == "expect" && value.eq_ignore_ascii_case("100-continue") {
                expect_continue = true;
            }
            headers.push((name, value));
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
    Ok(HttpRequest { method, path, headers, body })
}

fn respond(stream: &mut TcpStream, status: u16, body: &str) -> std::io::Result<()> {
    let reason = match status {
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        415 => "Unsupported Media Type",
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
    let request = match read_request(&mut stream) {
        Ok(request) => request,
        Err(error) => return respond(&mut stream, 400, &json!({ "ok": false, "error": error.to_string() }).to_string()),
    };
    if let Err((status, error)) = validate_http_request(&request) {
        return respond(&mut stream, status, &json!({ "ok": false, "error": error }).to_string());
    }
    let HttpRequest { method, path: full_path, body, .. } = request;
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
            Ok(value) => respond(&mut stream, 200, &with_ok(value).to_string()),
            Err(error) => respond(&mut stream, 400, &json!({ "ok": false, "error": error }).to_string()),
        },
        ("GET", "/summary") => match shared.build_request(&json!({ "cmd": "summary" })) {
            Ok(value) => respond(&mut stream, 200, &value.to_string()),
            Err(error) => respond(&mut stream, 400, &json!({ "ok": false, "error": error.to_string() }).to_string()),
        },
        ("POST", "/experiment") => match evaluate_changes(shared, &body_value) {
            Ok(value) => respond(&mut stream, 200, &value.to_string()),
            Err(error) => respond(&mut stream, 400, &json!({ "ok": false, "error": error }).to_string()),
        },
        ("POST", "/cancel") => {
            let generation = request_cancel();
            respond(&mut stream, 200, &json!({ "ok": true, "cancelled": true, "generation": generation }).to_string())
        }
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
    use std::collections::HashSet;
    use std::ffi::OsString;
    use std::path::PathBuf;
    use std::sync::Mutex;

    static REAL_ENGINE_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn experiment_operations_are_limited_to_scratch_safe_commands() {
        assert!(check_experiment_operation(&json!({ "cmd": "tree.alloc", "id": 1 })).is_ok());
        assert!(check_experiment_operation(&json!({ "cmd": "items.equip", "id": 1 })).is_ok());
        assert!(check_experiment_operation(&json!({ "cmd": "craft.simulate" })).is_ok());
        assert!(check_experiment_operation(&json!({ "cmd": "analysis.replay" })).is_ok());
        assert!(check_experiment_operation(&json!({ "cmd": "knowledge.compare_versions" })).is_ok());
        assert!(check_experiment_operation(&json!({ "cmd": "analysis.uncertainty" })).is_ok());
        assert!(check_experiment_operation(&json!({ "cmd": "analysis.item_targets" })).is_err());
        assert!(check_experiment_operation(&json!({ "cmd": "analysis.acquisition_routes" })).is_err());
        assert!(check_experiment_operation(&json!({ "cmd": "knowledge.explain_interaction" })).is_err());
        assert!(check_experiment_operation(&json!({ "cmd": "knowledge.compare_observation" })).is_err());
        assert!(check_experiment_operation(&json!({ "cmd": "knowledge.search_builds" })).is_err());
        assert!(check_experiment_operation(&json!({ "cmd": "knowledge.compare_collection" })).is_err());
        assert!(check_experiment_operation(&json!({ "cmd": "load", "file": "/etc/passwd" })).is_err());
        assert!(check_experiment_operation(&json!({ "cmd": "items.share", "file": "/tmp/x" })).is_err());
        assert!(check_experiment_operation(&json!({ "cmd": "gameart.map", "dir": "/tmp" })).is_err());
        assert!(check_experiment_operation(&json!({ "cmd": "not.a.command" })).is_err());
        assert!(check_apply_operation(&json!({ "cmd": "tree.alloc", "id": 1 })).is_ok());
        assert!(check_apply_operation(&json!({ "cmd": "undo" })).is_err());
        assert!(check_apply_operation(&json!({ "cmd": "summary" })).is_err());
    }

    #[test]
    fn every_contract_tool_is_defined_with_an_object_schema() {
        let definitions = tool_definitions();
        let names: HashSet<String> = definitions.iter().filter_map(|definition| definition["name"].as_str().map(str::to_string)).collect();
        for required in [
            "get_open_build", "get_capabilities", "get_build", "pull_character", "get_checks", "search_game_data",
            "get_metrics", "explain_stat", "get_combat_settings", "experiment", "create_snapshot", "evaluate_changes",
            "evaluate_many", "compare_snapshots", "rank_candidates", "list_setups", "save_setup", "apply_changes",
            "inspect_item", "get_crafting_actions", "simulate_craft", "evaluate_crafting_plan", "quote_crafting_route", "build_trade_query",
            "search_trade", "fetch_listings", "simulate_listings", "get_market_prices", "get_owned_resources",
            "measure_sensitivity", "find_breakpoints", "search_changes",
            "get_craft_transitions", "search_crafting_routes", "observe_item_change", "simulate_encounter",
            "evaluate_uncertainty", "get_mechanic_support", "compare_engine_versions",
            "get_patch_impact", "list_experiments",
            "get_experiment", "present_comparison", "rank_upgrades", "transition_plan", "build_trade_search",
            "crafting_help", "compare_builds",
        ] {
            assert!(names.contains(required), "missing tool definition {required}");
        }
        for definition in &definitions {
            assert!(definition["description"].as_str().is_some_and(|text| !text.is_empty()), "{}", definition["name"]);
            assert_eq!(definition["inputSchema"]["type"], "object", "{}", definition["name"]);
        }
        // Names are unique
        assert_eq!(names.len(), definitions.len());
        let schema_of = |name: &str| definitions.iter().find(|definition| definition["name"] == name).unwrap()["inputSchema"].clone();
        let description = |name: &str| definitions.iter().find(|definition| definition["name"] == name).unwrap()["description"].as_str().unwrap().to_string();
        let full_schema = |name: &str| definitions.iter().find(|definition| definition["name"] == name).unwrap().clone();
        let fetch = schema_of("fetch_listings");
        for key in ["results", "query", "resultIds", "page", "pageSize"] {
            assert!(fetch["properties"].get(key).is_some(), "fetch_listings missing {key}");
        }
        let market = schema_of("get_market_prices");
        for key in ["pasted", "data", "prices", "records", "live", "sourceUrl", "rates", "currencyRates", "convertTo", "maxAge", "source", "depth"] {
            assert!(market["properties"].get(key).is_some(), "get_market_prices missing {key}");
        }
        let trade = schema_of("build_trade_query");
        for key in ["filterEdits", "status", "exact", "includeDefences", "baseType", "rarity"] {
            assert!(trade["properties"].get(key).is_some(), "build_trade_query missing {key}");
        }
        let snapshot = schema_of("create_snapshot");
        for key in ["snapshot", "snapshotId", "which"] {
            assert!(snapshot["properties"].get(key).is_some(), "create_snapshot missing {key}");
        }
        assert!(schema_of("apply_changes")["properties"].get("settings").is_some());
        assert!(schema_of("get_patch_impact")["properties"].get("baseline").is_some());
        assert!(schema_of("get_patch_impact")["properties"].get("base").is_some());
        assert!(schema_of("get_patch_impact")["properties"].get("changes").is_some());
        assert_eq!(schema_of("explain_stat")["properties"]["detail"]["enum"], json!(["summary", "full"]));
        for key in ["budget", "maxDepth", "cluster", "gemKind", "socketKind", "db", "names", "search", "constraintAggregation", "prices", "currencyRates", "rates", "conversions"] {
            assert!(schema_of("rank_candidates")["properties"].get(key).is_some(), "rank_candidates missing {key}");
        }
        assert_eq!(schema_of("rank_candidates")["properties"]["constraintAggregation"]["enum"], json!(["all", "average", "any"]));
        assert_eq!(schema_of("rank_upgrades")["properties"]["constraintAggregation"]["enum"], json!(["all", "average", "any"]));
        for key in ["budget", "prices", "currencyRates", "constraints", "candidates", "nodeLimit", "candidatesOnly", "maxDurationMs"] {
            assert!(schema_of("rank_upgrades")["properties"].get(key).is_some(), "rank_upgrades missing {key}");
        }
        let apply_definition = definitions.iter().find(|definition| definition["name"] == "apply_changes").unwrap();
        let apply_description = apply_definition["description"].as_str().unwrap().to_string();
        assert!(apply_description.contains("session lock") && apply_description.contains("journal.state"));

        // Cancelled feature endpoints stay out of discovery.
        for cancelled in [
            "extract_screenshot", "find_item_targets", "find_acquisition_routes", "explain_interaction",
            "compare_observation", "search_builds", "compare_build_collection",
        ] {
            assert!(!names.contains(cancelled), "cancelled tool {cancelled} must not be defined");
        }
        let observe = schema_of("observe_item_change");
        for key in ["previous", "previousRaw", "previousText", "slot", "raw", "text", "listing", "predictedChanges", "predicted", "prediction", "expectedChanges", "expected", "planPrediction", "plan", "snapshot"] {
            assert!(observe["properties"].get(key).is_some(), "observe_item_change missing {key}");
        }
        for cancelled in ["screenshot", "extraction", "image", "path", "base64", "data", "ocr", "lines", "regions", "confirmation", "confirmedReadings", "resolved", "readings", "observed", "initialState", "startingState", "settings"] {
            assert!(observe["properties"].get(cancelled).is_none(), "observe_item_change must not advertise cancelled field {cancelled}");
        }
        let observe_description = description("observe_item_change");
        assert!(observe_description.contains("observedChanges") && observe_description.contains("predictedChanges"));
        let listing = schema_of("simulate_listings");
        assert_eq!(listing["properties"]["constraintAggregation"]["enum"], json!(["all", "average", "any"]));
        for key in ["constraints", "budget", "currencyRates", "rates", "conversions", "currency", "budgetCurrency"] {
            assert!(listing["properties"].get(key).is_some(), "simulate_listings missing {key}");
        }
        let listing_description = full_schema("simulate_listings")["description"].as_str().unwrap().to_string();
        let listing_description = listing_description.as_str();
        for phrase in ["stateConstraints", "affordability", "affordabilityKnown", "budgetComparison", "priceConversion", "convertedPrice", "withinBudget"] {
            assert!(listing_description.contains(phrase), "simulate_listings description missing {phrase}");
        }
        for tool_name in ["search_trade", "fetch_listings", "get_market_prices"] {
            let schema = schema_of(tool_name);
            for key in ["auth", "credentials", "headers", "token", "accessToken", "apiKey", "useSavedLogin"] {
                assert!(schema["properties"].get(key).is_some(), "{tool_name} missing auth field {key}");
            }
        }
        let market_schema = schema_of("get_market_prices");
        for key in ["priceSource", "provider", "game", "type", "category", "verifyLeague", "rates", "currencyRates", "conversions", "live", "pasted", "cache"] {
            assert!(market_schema["properties"].get(key).is_some(), "get_market_prices missing {key}");
        }
        assert!(schema_of("fetch_listings")["properties"].get("startIndex").is_some());
        let plan = schema_of("evaluate_crafting_plan");
        for key in ["startingState", "initialState", "observed", "baseCost", "resetCost", "salvage", "resale", "budget", "prices", "currencyRates", "rates", "target"] {
            assert!(plan["properties"].get(key).is_some(), "evaluate_crafting_plan missing {key}");
        }
        for cancelled in ["branches", "when", "condition", "if", "else", "stopWhen", "stopIf", "retry", "onFailure", "onSuccess", "confirmation", "confirmedReadings"] {
            assert!(plan["properties"].get(cancelled).is_none(), "evaluate_crafting_plan must not advertise cancelled field {cancelled}");
        }
        for tool_name in ["inspect_item", "get_crafting_actions", "get_craft_transitions", "search_crafting_routes"] {
            for key in ["startingState", "initialState"] {
                assert!(schema_of(tool_name)["properties"].get(key).is_some(), "{tool_name} missing {key}");
            }
        }
        for tool_name in ["search_crafting_routes", "get_craft_transitions"] {
            for key in ["observed", "initialState", "startingState"] {
                assert!(schema_of(tool_name)["properties"].get(key).is_some(), "{tool_name} missing {key}");
            }
        }
        let search = schema_of("search_changes");
        for key in ["constraints", "requireConstraints", "constraintAggregation", "budget", "prices", "currencyRates", "settings", "maxDurationMs"] {
            assert!(search["properties"].get(key).is_some(), "search_changes missing {key}");
        }
        let encounter = schema_of("simulate_encounter");
        for key in ["incomingHits", "resources", "step", "maxSegments", "maxDurationMs", "timeoutMs", "enemyRarity", "enemyStunDuration", "monsterPower", "executionStep"] {
            assert!(encounter["properties"].get(key).is_some(), "simulate_encounter missing {key}");
        }
        let encounter_description = description("simulate_encounter");
        for phrase in ["executableTimeline", "executableTotals", "failedActions", "heavyStun", "glory", "triggerEvents"] {
            assert!(encounter_description.contains(phrase), "simulate_encounter description missing {phrase}");
        }
        let search_description = description("search_changes");
        for phrase in ["legality", "requirements", "lostStats", "engineOperations"] {
            assert!(search_description.contains(phrase), "search_changes description missing {phrase}");
        }
        let plan = schema_of("evaluate_crafting_plan");
        for key in ["node", "notable", "enchantSlot"] {
            assert!(plan["properties"].get(key).is_some(), "evaluate_crafting_plan missing {key}");
        }
        let quote = schema_of("quote_crafting_route");
        for key in ["base", "route", "steps", "prices", "basePrice", "attempts", "retries", "buy", "buyPrice", "outcomes", "stat", "currencyRates", "rates"] {
            assert!(quote["properties"].get(key).is_some(), "quote_crafting_route missing {key}");
        }
        let quote_description = description("quote_crafting_route");
        for phrase in ["No success probabilities", "guarantee no outcome", "comparable=false", "cheaper=null", "unknown"] {
            assert!(quote_description.contains(phrase), "quote_crafting_route description missing {phrase}");
        }
        for tool_name in ["measure_sensitivity", "find_breakpoints"] {
            for key in ["maxDurationMs", "timeoutMs", "settings", "values"] {
                assert!(schema_of(tool_name)["properties"].get(key).is_some(), "{tool_name} missing {key}");
            }
        }
        let uncertainty = schema_of("evaluate_uncertainty");
        for key in ["inputs", "candidates", "operations", "metric", "stat", "samples", "seed", "settings", "threshold", "snapshot"] {
            assert!(uncertainty["properties"].get(key).is_some(), "evaluate_uncertainty missing {key}");
        }
        for cancelled in ["scenarios", "jointScenarios", "coverage", "omittedWeight", "correlatedWith", "correlated", "price", "craft", "acquisition", "availableWhen", "requires"] {
            assert!(uncertainty["properties"].get(cancelled).is_none(), "evaluate_uncertainty must not advertise cancelled field {cancelled}");
        }
        assert_eq!(uncertainty["required"], json!(["inputs"]));
        let mechanic = schema_of("get_mechanic_support");
        for key in ["mechanic", "text", "snapshot"] {
            assert!(mechanic["properties"].get(key).is_some(), "get_mechanic_support missing {key}");
        }
        for cancelled in ["conditions", "context", "claims", "upstreamReferences", "evidenceConflicts", "uncertainty"] {
            assert!(mechanic["properties"].get(cancelled).is_none(), "get_mechanic_support must not advertise cancelled field {cancelled}");
        }
        let versions = schema_of("compare_engine_versions");
        for key in ["snapshot", "revisions", "engines", "stat", "metrics"] {
            assert!(versions["properties"].get(key).is_some(), "compare_engine_versions missing {key}");
        }
        for cancelled in ["operations", "settings", "path", "inProcess", "executionRequests", "executionIdentities", "changedMeasurements"] {
            assert!(versions["properties"].get(cancelled).is_none(), "compare_engine_versions must not advertise cancelled field {cancelled}");
        }
        let versions_description = description("compare_engine_versions");
        for phrase in ["supplied", "provenance", "currentIdentity"] {
            assert!(versions_description.contains(phrase), "compare_engine_versions description missing {phrase}");
        }
        for cancelled in ["worktree", "checkout", "pinned"] {
            assert!(!versions_description.contains(cancelled), "compare_engine_versions description still claims {cancelled}");
        }
        let capabilities_desc = description("get_capabilities");
        for phrase in ["provenance", "dirty", "unknown", "host artifact"] {
            assert!(capabilities_desc.contains(phrase), "get_capabilities description missing {phrase}");
        }
        for tool_name in ["experiment", "evaluate_changes", "evaluate_many"] {
            let schema = schema_of(tool_name);
            for key in ["maxDurationMs", "timeoutMs"] {
                assert!(schema["properties"].get(key).is_some(), "{tool_name} missing {key}");
            }
            let text = description(tool_name);
            assert!(text.contains("cancelled") && text.contains("partial") && text.contains("coverage") && text.contains("cached"), "{tool_name} description missing work metadata");
        }
        assert!(schema_of("evaluate_many")["properties"].get("workers").is_some());
        assert!(description("evaluate_many").contains("clamped"));
        assert!(description("cancel_work").contains("cooperatively") && description("cancel_work").contains("partial") && description("cancel_work").contains("coverage"));
    }

    #[test]
    fn settings_become_ordered_engine_operations() {
        let ops = parse_settings(Some(&json!({
            "config": { "enemyLevel": 80, "buffOnslaught": true },
            "combat": { "profile": "boss" },
            "uptimes": [{ "var": "buffOnslaught", "percent": 50 }]
        })))
        .unwrap();
        let commands: Vec<&str> = ops.iter().filter_map(|op| op["cmd"].as_str()).collect();
        assert_eq!(commands, vec!["config.set", "config.set", "combat.set", "uptime.set"]);
        let config_ops: Vec<&Value> = ops.iter().filter(|op| op["cmd"] == "config.set").collect();
        assert!(config_ops.iter().any(|op| op["var"] == "enemyLevel" && op["value"] == 80));
        assert!(config_ops.iter().any(|op| op["var"] == "buffOnslaught" && op["value"] == true));
        // A list may contain whole engine operations; unknown settings fields and disallowed commands are errors.
        assert_eq!(parse_settings(Some(&json!([{ "cmd": "config.set", "var": "enemyLevel", "value": 1 }]))).unwrap().len(), 1);
        assert!(parse_settings(Some(&json!({ "mystery": 1 }))).unwrap_err().contains("unknown settings field"));
        assert!(parse_settings(Some(&json!({ "operations": [{ "cmd": "load", "file": "/etc/passwd" }] }))).is_err());
        assert_eq!(parse_settings(None).unwrap().len(), 0);
    }

    #[test]
    fn requested_outputs_split_sections_from_metrics_and_normalize_tree() {
        let outputs = parse_outputs(&json!({ "include": ["sheet", "tree", "Life", "treeState"], "outputs": ["CombinedDPS"], "stat": "Mana" }));
        assert_eq!(outputs.sections, vec!["sheet", "treeState"]);
        assert_eq!(outputs.metrics, vec!["Life", "CombinedDPS", "Mana"]);
    }

    #[test]
    fn limits_are_clamped_with_explicit_warnings() {
        let limits = parse_limits(&json!({ "maxOperations": 999999, "maxAlternatives": 999999, "maxDurationMs": 0 }), true).unwrap();
        assert_eq!(limits.max_operations, HARD_MAX_OPERATIONS);
        assert_eq!(limits.max_alternatives, HARD_MAX_ALTERNATIVES);
        assert_eq!(limits.max_duration_ms, None);
        assert_eq!(limits.warnings.len(), 2);
        assert!(parse_limits(&json!({ "maxOperations": -1 }), false).is_err());
        let defaults = parse_limits(&json!({}), false).unwrap();
        assert_eq!(defaults.max_operations, DEFAULT_MAX_OPERATIONS);
        assert_eq!(defaults.max_duration_ms, Some(DEFAULT_MAX_DURATION_MS));
    }

    #[test]
    fn stop_reason_prefers_cancellation_then_timeout() {
        let now = Instant::now();
        let past = now - Duration::from_secs(1);
        let future = now + Duration::from_secs(60);
        assert_eq!(stop_reason_at(1, None, now, 1), None);
        assert_eq!(stop_reason_at(1, Some(future), now, 1), None);
        assert_eq!(stop_reason_at(1, Some(past), now, 1), Some("timeout"));
        assert_eq!(stop_reason_at(1, Some(future), now, 2), Some("cancelled"));
        assert_eq!(stop_reason_at(1, Some(past), now, 2), Some("cancelled"));
    }

    #[test]
    fn stale_baselines_are_refused_unless_allowed() {
        let stored = "<PathOfBuilding2><Build level=\"71\" /></PathOfBuilding2>";
        let current = stored.replace("71", "72");
        let changed = assistant_state::baseline_changed(stored, &current);
        assert!(changed);
        assert!(refused_stale(changed, false, false), "stale baseline is refused without allowStale/force");
        assert!(!refused_stale(changed, true, false));
        assert!(!refused_stale(changed, false, true));
        assert!(!refused_stale(false, false, false));
        assert!(!assistant_state::baseline_changed(stored, stored));
    }

    #[test]
    fn structural_and_settings_diffs_are_visible() {
        let base = json!({
            "items": [{ "slot": "Body Armour", "raw": "Rarity: RARE\nBase\nName\nLine" }],
            "tree": { "hashList": [1, 2], "classId": 1, "ascendClassId": 0 },
            "skills": [{ "gems": [{ "id": "Skill/Foo" }] }],
            "level": { "level": 71 },
            "config": { "input": { "enemyLevel": 80 } },
            "uptimes": [],
            "combat": { "profile": "mapping" }
        });
        let mut other = base.clone();
        other["items"][0]["raw"] = json!("Rarity: UNIQUE\nBase\nOther\nLine");
        other["tree"]["hashList"] = json!([2, 3]);
        other["level"]["level"] = json!(72);
        other["config"]["input"]["enemyLevel"] = json!(85);
        let diff = diff_parts(&base, &other);
        assert_eq!(diff["items"][0]["slot"], "Body Armour");
        assert_eq!(diff["tree"]["added"], json!([3]));
        assert_eq!(diff["tree"]["removed"], json!([1]));
        assert_eq!(diff["level"]["target"], json!(72));
        let settings = settings_differences(&base, &other);
        assert_eq!(settings["config"]["differs"], json!(true));
        assert_eq!(settings["combat"]["differs"], json!(false));
        assert_eq!(settings["equal"], json!(false));
    }

    /// A fake scratch engine for testing batch isolation, settings, failures and limits without Lua.
    struct FakeEngine {
        loads: usize,
        loaded: Option<String>,
        counter: f64,
        metrics_values: bool,
    }

    impl ScratchLink for FakeEngine {
        fn load(&mut self, xml: &str, _name: &str) -> Result<Value, String> {
            self.loads += 1;
            self.loaded = Some(xml.to_string());
            self.counter = 0.0;
            Ok(json!({ "ok": true }))
        }

        fn call(&mut self, request: &Value) -> Result<Value, String> {
            match request["cmd"].as_str().unwrap_or("") {
                "summary" => Ok(json!({
                    "ok": true,
                    "summary": {
                        "name": "Fake",
                        "stats": { "Life": 100.0 + self.counter, "CombinedDPS": 10.0 + self.counter },
                        "warnings": ["fake warning"]
                    }
                })),
                "metrics.values" => {
                    if !self.metrics_values {
                        return Err("unknown cmd 'metrics.values'".to_string());
                    }
                    let mut values = Map::new();
                    for metric in request["metrics"].as_array().into_iter().flatten().filter_map(Value::as_str) {
                        let value = match metric {
                            "Life" => 100.0 + self.counter,
                            "CombinedDPS" => 10.0 + self.counter,
                            "AverageHit" => 50.0 + self.counter,
                            "FireResist" => 30.0 + self.counter,
                            _ => continue,
                        };
                        values.insert(metric.to_string(), json!(value));
                    }
                    Ok(json!({ "ok": true, "values": values, "missing": [] }))
                }
                "config.set" => {
                    if request["var"] == "bonus" {
                        self.counter += request["value"].as_f64().unwrap_or(0.0);
                        Ok(json!({ "ok": true }))
                    } else if request["var"] == "fail" {
                        Err("config refused".to_string())
                    } else {
                        Ok(json!({ "ok": true }))
                    }
                }
                "tree.alloc" => {
                    if request["id"].as_f64() == Some(999.0) {
                        Err("node 999 can't be allocated".to_string())
                    } else {
                        self.counter += 10.0;
                        Ok(json!({ "ok": true }))
                    }
                }
                "semantic.errors" => Ok(json!({ "ok": true, "errors": ["bad"] })),
                "semantic.refused" => Ok(json!({ "ok": false, "error": "no" })),
                "sheet" => Ok(json!({ "ok": true, "sheet": { "skills": [], "items": [], "config": {}, "uptimes": [] } })),
                "checks.inspect" | "planner.checks" => Ok(json!({ "ok": true, "problems": [], "counts": {} })),
                "capabilities" => Err("unknown cmd 'capabilities'".to_string()),
                "ping" => Ok(json!({ "ok": true, "version": "fake-1" })),
                other => Err(format!("unknown cmd '{other}'")),
            }
        }
    }

    fn fake_baseline() -> Baseline {
        Baseline {
            source: "snapshot".to_string(),
            snapshot_id: Some("snap".to_string()),
            parent_snapshot_id: None,
            name: Some("Fake".to_string()),
            xml: "<PathOfBuilding2 />".to_string(),
            xml_hash: "hash".to_string(),
            character: None,
            metadata: json!({}),
            summary: None,
            identity: VersionIdentity::from_capabilities(&json!({})),
            warnings: Vec::new(),
        }
    }

    #[test]
    fn evaluate_many_isolates_failures_and_keeps_order_within_alternatives() {
        let baseline = Baseline {
            source: "snapshot".to_string(),
            snapshot_id: Some("snap".to_string()),
            parent_snapshot_id: None,
            name: Some("Fake".to_string()),
            xml: "<PathOfBuilding2 />".to_string(),
            xml_hash: "hash".to_string(),
            character: None,
            metadata: json!({}),
            summary: None,
            identity: VersionIdentity::from_capabilities(&json!({})),
            warnings: Vec::new(),
        };
        let raw = json!([
            { "id": "a", "operations": [{ "cmd": "config.set", "var": "bonus", "value": 5 }] },
            { "id": "b", "operations": [{ "cmd": "tree.alloc", "id": 1 }, { "cmd": "config.set", "var": "bonus", "value": 2 }] },
            { "id": "c", "operations": [{ "cmd": "tree.alloc", "id": 999 }, { "cmd": "config.set", "var": "bonus", "value": 50 }] },
            { "id": "d", "operations": [{ "cmd": "config.set", "var": "bonus", "value": 3 }] },
            { "id": "bad", "operations": [{ "cmd": "load", "file": "/etc/passwd" }] },
            { "id": "setting", "settings": { "config": { "bonus": 7 } }, "operations": [{ "cmd": "tree.alloc", "id": 2 }] },
        ]);
        let prepared: Vec<PreparedAlternative> = raw.as_array().unwrap().iter().enumerate().map(|(index, value)| prepare_alternative(value, index)).collect();
        let limits = parse_limits(&json!({}), true).unwrap();
        let control = WorkControl::new(Some(60_000));
        let mut remaining = limits.max_operations;
        let mut engine = FakeEngine { loads: 0, loaded: None, counter: 0.0, metrics_values: true };
        let result = evaluate_many_on_engine(&mut engine, &baseline, &prepared, &limits, &control, &mut remaining, None).unwrap();
        // Six alternatives, each gets its own baseline reload so no state leaks, even after failure or validation error.
        assert_eq!(engine.loads, 5, "bad alternative has no engine evaluation, the other five reload the baseline");
        let alternatives = result["alternatives"].as_array().unwrap();
        let by_id = |id: &str| alternatives.iter().find(|entry| entry["id"] == id).unwrap();
        assert_eq!(by_id("a")["after"]["stats"]["Life"], json!(105.0));
        assert_eq!(by_id("a")["ok"], json!(true));
        // Order within b: alloc (+10), then config (+2) -> 112, not 105 or 110.
        assert_eq!(by_id("b")["after"]["stats"]["Life"], json!(112.0));
        assert_eq!(by_id("b")["results"].as_array().unwrap().len(), 2);
        // Failure in c is reported, its second operation is skipped, and it doesn't contaminate d.
        let c = by_id("c");
        assert_eq!(c["ok"], json!(false));
        assert_eq!(c["success"], json!(false));
        assert_eq!(c["errors"][0]["cmd"], json!("tree.alloc"));
        assert_eq!(c["results"][1]["skipped"], json!(true));
        assert_eq!(by_id("d")["after"]["stats"]["Life"], json!(103.0));
        // Disallowed operations are isolated per alternative.
        let bad = by_id("bad");
        assert_eq!(bad["ok"], json!(false));
        assert!(bad["error"].as_str().unwrap().contains("isn't allowed"));
        // Settings apply before the baseline summary is measured.
        let setting = by_id("setting");
        assert_eq!(setting["before"]["stats"]["Life"], json!(107.0));
        assert_eq!(setting["after"]["stats"]["Life"], json!(117.0));
        // Warnings from summary are surfaced.
        assert!(setting["warnings"].as_array().unwrap().iter().any(|warning| warning == "fake warning"));
        assert_eq!(result["success"], json!(false));
    }

    #[test]
    fn evaluate_many_truncates_by_alternatives_and_operations_with_metadata() {
        let baseline = Baseline {
            source: "open".to_string(),
            snapshot_id: None,
            parent_snapshot_id: None,
            name: Some("Fake".to_string()),
            xml: "<PathOfBuilding2 />".to_string(),
            xml_hash: "hash".to_string(),
            character: None,
            metadata: json!({}),
            summary: None,
            identity: VersionIdentity::from_capabilities(&json!({})),
            warnings: Vec::new(),
        };
        let raw = json!([
            { "id": "a", "operations": [{ "cmd": "tree.alloc", "id": 1 }, { "cmd": "tree.alloc", "id": 2 }] },
            { "id": "b", "operations": [{ "cmd": "tree.alloc", "id": 3 }] },
            { "id": "c", "operations": [{ "cmd": "tree.alloc", "id": 4 }] },
        ]);
        let prepared: Vec<PreparedAlternative> = raw.as_array().unwrap().iter().enumerate().map(|(index, value)| prepare_alternative(value, index)).collect();
        // One alternative allowed, one operation allowed: a is truncated after one op, b and c are skipped.
        let limits = parse_limits(&json!({ "maxAlternatives": 1, "maxOperations": 1 }), true).unwrap();
        let control = WorkControl::new(Some(60_000));
        let mut remaining = limits.max_operations;
        let mut engine = FakeEngine { loads: 0, loaded: None, counter: 0.0, metrics_values: true };
        let result = evaluate_many_on_engine(&mut engine, &baseline, &prepared, &limits, &control, &mut remaining, None).unwrap();
        let alternatives = result["alternatives"].as_array().unwrap();
        assert_eq!(alternatives.len(), 3);
        assert_eq!(alternatives[0]["ok"], json!(false));
        assert_eq!(alternatives[0]["results"][1]["skipped"], json!(true));
        assert_eq!(alternatives[1]["skipped"], json!(true));
        assert_eq!(alternatives[2]["skipped"], json!(true));
        assert_eq!(result["truncated"]["alternatives"]["limit"], json!(1));
        assert_eq!(result["truncated"]["operations"]["limit"], json!(1));
        assert_eq!(result["truncated"]["reason"], json!("maxOperations"));
        assert_eq!(result["success"], json!(false));
        assert_eq!(engine.loads, 1);
    }

    #[test]
    fn a_past_deadline_stops_before_operations() {
        let baseline = Baseline {
            source: "open".to_string(),
            snapshot_id: None,
            parent_snapshot_id: None,
            name: Some("Fake".to_string()),
            xml: "<PathOfBuilding2 />".to_string(),
            xml_hash: "hash".to_string(),
            character: None,
            metadata: json!({}),
            summary: None,
            identity: VersionIdentity::from_capabilities(&json!({})),
            warnings: Vec::new(),
        };
        let limits = parse_limits(&json!({}), false).unwrap();
        let mut control = WorkControl::new(None);
        control.deadline = Some(Instant::now() - Duration::from_secs(1));
        let mut remaining = limits.max_operations;
        let mut engine = FakeEngine { loads: 0, loaded: None, counter: 0.0, metrics_values: true };
        let result = evaluate_in_pool(
            &mut engine,
            &baseline,
            &[json!({ "cmd": "tree.alloc", "id": 1 })],
            &[],
            &RequestedOutputs::default(),
            &limits,
            &control,
            &mut remaining,
        )
        .unwrap();
        assert_eq!(result["success"], json!(false));
        assert_eq!(result["timedOut"], json!(true));
        assert_eq!(result["results"][0]["skipped"], json!(true));
        assert_eq!(result["after"]["stats"]["Life"], json!(100.0));
    }

    #[test]
    fn apply_snapshot_does_not_use_the_applied_snapshot_as_base() {
        // applySnapshot uses that snapshot as the build to apply, not as a staleness baseline.
        assert_eq!(choose_baseline_snapshot(true, Some("snap"), None), None);
        assert_eq!(choose_baseline_snapshot(true, Some("snap"), Some("snap")), None);
        // An experiment's recorded base still guards when it differs from the applied snapshot.
        assert_eq!(choose_baseline_snapshot(true, Some("snap"), Some("base")), Some("base".to_string()));
        // Without applySnapshot, explicit snapshot wins over the experiment's base.
        assert_eq!(choose_baseline_snapshot(false, Some("snap"), Some("base")), Some("snap".to_string()));
        assert_eq!(choose_baseline_snapshot(false, None, Some("base")), Some("base".to_string()));
        assert_eq!(choose_baseline_snapshot(false, None, None), None);
    }

    #[test]
    fn experiment_settings_cannot_bypass_apply_command_validation() {
        // Settings parsing allows experiment commands, but apply_changes must validate every generated step.
        let settings_ops = parse_settings(Some(&json!({
            "operations": [{ "cmd": "undo" }, { "cmd": "build.new" }, { "cmd": "config.set", "var": "enemyLevel", "value": 80 }]
        })))
        .unwrap();
        let mut steps = Vec::new();
        let error = append_apply_operations(&mut steps, settings_ops).unwrap_err();
        assert!(error.contains("isn't an editing operation"), "{error}");
        assert!(steps.is_empty(), "no partial steps should be added when validation fails");
        let mut steps = Vec::new();
        append_apply_operations(&mut steps, parse_settings(Some(&json!({ "config": { "enemyLevel": 80 } }))).unwrap()).unwrap();
        assert_eq!(steps.len(), 1);
        assert_eq!(steps[0].cmd, "config.set");
        assert!(push_apply_step(&mut steps, json!({ "cmd": "undo" })).is_err());
        assert!(push_apply_step(&mut steps, json!({ "cmd": "build.new" })).is_err());
        // A mixed list must not append the allowed op before rejecting the disallowed one either.
        let mut steps = Vec::new();
        let mixed = vec![json!({ "cmd": "config.set", "var": "a", "value": 1 }), json!({ "cmd": "undo" })];
        assert!(append_apply_operations(&mut steps, mixed).is_err());
    }

    fn http_request(method: &str, headers: &[(&str, &str)], body: &str) -> HttpRequest {
        HttpRequest {
            method: method.to_string(),
            path: "/mcp".to_string(),
            headers: headers.iter().map(|(name, value)| (name.to_ascii_lowercase(), value.to_string())).collect(),
            body: body.as_bytes().to_vec(),
        }
    }

    #[test]
    fn http_validation_enforces_local_host_origin_and_json_content_type() {
        let mcp = r#"{"jsonrpc":"2.0","method":"ping"}"#;
        assert!(validate_http_request(&http_request("POST", &[("Host", "127.0.0.1:4321"), ("Content-Type", "application/json")], mcp)).is_ok());
        assert!(validate_http_request(&http_request("POST", &[("Host", "localhost:4321"), ("Content-Type", "application/json; charset=utf-8")], mcp)).is_ok());
        assert!(validate_http_request(&http_request("POST", &[("Host", "127.0.0.1"), ("Origin", "http://localhost:5173"), ("Content-Type", "application/json")], mcp)).is_ok());
        assert!(validate_http_request(&http_request("GET", &[("Host", "127.0.0.1:4321")], "")).is_ok());
        assert!(validate_http_request(&http_request("POST", &[("Host", "127.0.0.1:4321")], "")).is_ok(), "empty POST body needs no content type");
        // Host checks
        assert_eq!(validate_http_request(&http_request("GET", &[("Host", "evil.example")], "")).unwrap_err().0, 403);
        assert_eq!(validate_http_request(&http_request("GET", &[("Host", "127.0.0.1.evil.example")], "")).unwrap_err().0, 403);
        assert_eq!(validate_http_request(&http_request("GET", &[("Host", "127.0.0.1:notaport")], "")).unwrap_err().0, 403);
        assert_eq!(validate_http_request(&http_request("GET", &[], "")).unwrap_err().0, 403);
        // Cross-origin Origin is rejected; local origins are allowed.
        assert_eq!(validate_http_request(&http_request("GET", &[("Host", "127.0.0.1"), ("Origin", "https://evil.example")], "")).unwrap_err().0, 403);
        assert_eq!(validate_http_request(&http_request("GET", &[("Host", "127.0.0.1"), ("Origin", "http://127.0.0.1:4321/path")], "")).unwrap_err().0, 403);
        assert!(validate_http_request(&http_request("GET", &[("Host", "127.0.0.1"), ("Origin", "https://127.0.0.1:4321")], "")).is_ok());
        // POST bodies need application/json.
        assert_eq!(validate_http_request(&http_request("POST", &[("Host", "127.0.0.1")], mcp)).unwrap_err().0, 415);
        assert_eq!(validate_http_request(&http_request("POST", &[("Host", "127.0.0.1"), ("Content-Type", "text/plain")], mcp)).unwrap_err().0, 415);
        assert_eq!(validate_http_request(&http_request("POST", &[("Host", "127.0.0.1")], mcp)).unwrap_err().0, 415);
        assert_eq!(validate_http_request(&http_request("POST", &[("Host", "127.0.0.1"), ("Content-Type", "text/plain")], "")).unwrap_err().0, 415);
        // Non-ASCII or malformed origins are rejected without panicking.
        assert!(validate_http_request(&http_request("GET", &[("Host", "127.0.0.1"), ("Origin", "http://é")], "")).unwrap_err().0 == 403);
    }

    #[test]
    fn read_request_parses_headers_for_validation() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let client = thread::spawn(move || {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            let request = format!(
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: 2\r\n\r\n{{}}"
            );
            stream.write_all(request.as_bytes()).unwrap();
        });
        let (mut stream, _) = listener.accept().unwrap();
        let request = read_request(&mut stream).unwrap();
        assert_eq!((request.method.as_str(), request.path.as_str()), ("POST", "/mcp"));
        assert_eq!(request.header_values("content-type"), vec!["application/json; charset=utf-8"]);
        assert_eq!(request.body, b"{}");
        assert!(validate_http_request(&request).is_ok());
        client.join().unwrap();
    }

    #[test]
    fn duplicate_alternative_ids_and_snapshot_success_gate_are_enforced() {
        let raw = json!([
            { "id": "same", "operations": [] },
            { "id": "same", "operations": [] },
        ]);
        let prepared: Vec<PreparedAlternative> = raw.as_array().unwrap().iter().enumerate().map(|(index, value)| prepare_alternative(value, index)).collect();
        let error = check_unique_alternative_ids(&prepared).unwrap_err();
        assert!(error.contains("duplicate alternative id 'same'"), "{error}");
        let raw_unique = json!([{ "id": "a", "operations": [] }, { "id": "b", "operations": [] }]);
        let unique: Vec<PreparedAlternative> = raw_unique.as_array().unwrap().iter().enumerate().map(|(index, value)| prepare_alternative(value, index)).collect();
        assert!(check_unique_alternative_ids(&unique).is_ok());

        assert!(can_save_result_snapshot(&json!({ "success": true })));
        assert!(!can_save_result_snapshot(&json!({ "success": false })));
        assert!(!can_save_result_snapshot(&json!({})));
    }

    #[test]
    fn experiment_returns_arbitrary_metric_values_from_metrics_values() {
        let limits = parse_limits(&json!({}), false).unwrap();
        let control = WorkControl::new(Some(60_000));
        let mut remaining = limits.max_operations;
        let mut engine = FakeEngine { loads: 0, loaded: None, counter: 0.0, metrics_values: true };
        let requested = RequestedOutputs { metrics: vec!["Life".to_string(), "AverageHit".to_string(), "FireResist".to_string()], ..Default::default() };
        let result = evaluate_in_pool(
            &mut engine,
            &fake_baseline(),
            &[json!({ "cmd": "config.set", "var": "bonus", "value": 5 })],
            &[],
            &requested,
            &limits,
            &control,
            &mut remaining,
        )
        .unwrap();
        assert_eq!(result["success"], json!(true));
        assert_eq!(result["outputs"]["metrics"], json!(["Life", "AverageHit", "FireResist"]));
        assert_eq!(result["outputs"]["before"]["Life"], json!(100.0));
        assert_eq!(result["outputs"]["after"]["Life"], json!(105.0));
        assert_eq!(result["outputs"]["delta"]["Life"], json!(5.0));
        assert_eq!(result["outputs"]["before"]["AverageHit"], json!(50.0));
        assert_eq!(result["outputs"]["after"]["AverageHit"], json!(55.0));
        assert_eq!(result["outputs"]["delta"]["AverageHit"], json!(5.0));
        assert_eq!(result["outputs"]["before"]["FireResist"], json!(30.0));
        assert_eq!(result["outputs"]["after"]["FireResist"], json!(35.0));
        assert_eq!(result["before"]["stats"]["AverageHit"], json!(50.0));
        assert_eq!(result["after"]["stats"]["AverageHit"], json!(55.0));
        assert_eq!(result["after"]["stats"]["FireResist"], json!(35.0));
        assert_eq!(result["delta"]["FireResist"], json!(5.0));
        // Summary stats stay intact while requested metric values are added.
        assert_eq!(result["before"]["stats"]["CombinedDPS"], json!(10.0));
        assert_eq!(result["after"]["stats"]["CombinedDPS"], json!(15.0));
        assert!(result["before"]["summary"]["stats"].get("AverageHit").is_none());
    }

    #[test]
    fn experiment_falls_back_to_summary_stats_only_for_unknown_metrics_values() {
        let limits = parse_limits(&json!({}), false).unwrap();
        let control = WorkControl::new(Some(60_000));
        let mut remaining = limits.max_operations;
        let mut engine = FakeEngine { loads: 0, loaded: None, counter: 0.0, metrics_values: false };
        let requested = RequestedOutputs { metrics: vec!["Life".to_string(), "AverageHit".to_string()], ..Default::default() };
        let result = evaluate_in_pool(
            &mut engine,
            &fake_baseline(),
            &[json!({ "cmd": "config.set", "var": "bonus", "value": 5 })],
            &[],
            &requested,
            &limits,
            &control,
            &mut remaining,
        )
        .unwrap();
        assert_eq!(result["outputs"]["before"]["Life"], json!(100.0));
        assert_eq!(result["outputs"]["after"]["Life"], json!(105.0));
        assert_eq!(result["outputs"]["before"]["AverageHit"], Value::Null);
        assert_eq!(result["outputs"]["after"]["AverageHit"], Value::Null);
        let warnings = result["warnings"].as_array().unwrap();
        assert!(warnings.iter().any(|warning| warning.as_str().is_some_and(|text| text.contains("AverageHit"))));
    }

    #[test]
    fn semantic_engine_errors_fail_evaluation_and_skip_later_operations() {
        let limits = parse_limits(&json!({}), false).unwrap();
        let control = WorkControl::new(Some(60_000));
        for (command, expected) in [("semantic.errors", "bad"), ("semantic.refused", "no")] {
            let mut remaining = limits.max_operations;
            let mut engine = FakeEngine { loads: 0, loaded: None, counter: 0.0, metrics_values: true };
            let result = evaluate_in_pool(
                &mut engine,
                &fake_baseline(),
                &[json!({ "cmd": command }), json!({ "cmd": "config.set", "var": "bonus", "value": 5 })],
                &[],
                &RequestedOutputs::default(),
                &limits,
                &control,
                &mut remaining,
            )
            .unwrap();
            assert_eq!(result["success"], json!(false), "{command}");
            assert_eq!(result["results"][0]["ok"], json!(false), "{command}");
            assert_eq!(result["results"][0]["evaluated"], json!(true), "{command}");
            assert_eq!(result["results"][0]["skipped"], json!(false), "{command}");
            assert!(result["results"][0]["error"].as_str().unwrap().contains(expected), "{command}");
            assert_eq!(result["errors"][0]["index"], json!(0), "{command}");
            assert_eq!(result["results"][1]["skipped"], json!(true), "{command}");
            assert_eq!(result["results"][1]["evaluated"], json!(false), "{command}");
            assert_eq!(result["skipped"][0]["index"], json!(1), "{command}");
            assert_eq!(result["after"]["stats"]["Life"], json!(100.0), "the later operation must not run");
        }
        // A semantic failure in a setting also stops and skips every operation.
        let mut remaining = limits.max_operations;
        let mut engine = FakeEngine { loads: 0, loaded: None, counter: 0.0, metrics_values: true };
        let result = evaluate_in_pool(
            &mut engine,
            &fake_baseline(),
            &[json!({ "cmd": "config.set", "var": "bonus", "value": 5 })],
            &[json!({ "cmd": "semantic.refused" })],
            &RequestedOutputs::default(),
            &limits,
            &control,
            &mut remaining,
        )
        .unwrap();
        assert_eq!(result["success"], json!(false));
        assert_eq!(result["settings"]["applied"], json!(false));
        assert!(result["settings"]["error"]["error"].as_str().unwrap().contains("no"));
        assert_eq!(result["results"][0]["skipped"], json!(true));
        assert_eq!(result["results"][0]["evaluated"], json!(false));
        assert_eq!(result["errors"][0]["error"], result["settings"]["error"]["error"]);
        assert_eq!(result["after"]["stats"]["Life"], json!(100.0));
    }

    #[test]
    fn recorded_experiment_steps_only_apply_operations_that_succeeded() {
        let operations = vec![
            json!({ "cmd": "config.set", "var": "a", "value": 1 }),
            json!({ "cmd": "config.set", "var": "b", "value": 2 }),
            json!({ "cmd": "config.set", "var": "c", "value": 3 }),
            json!({ "cmd": "config.set", "var": "d", "value": 4 }),
        ];
        let results = vec![
            json!({ "ok": true, "evaluated": true, "skipped": false }),
            json!({ "ok": false, "evaluated": true, "skipped": false, "error": "refused b" }),
            json!({ "ok": false, "evaluated": false, "skipped": true, "error": "not run: an earlier operation failed" }),
        ];
        let mut steps = Vec::new();
        append_recorded_operation_steps(&mut steps, &operations, Some(&results), None).unwrap();
        assert_eq!(steps.len(), 4);
        assert!(steps[0].skip_reason.is_none());
        assert!(steps[1].skip_reason.as_deref().unwrap().contains("refused b"));
        assert!(steps[2].skip_reason.as_deref().unwrap().contains("not run"));
        assert!(steps[3].skip_reason.as_deref().unwrap().contains("missing or truncated"));
        // Settings recorded as not applied (or skipped) are not applied either.
        let stored = json!({
            "input": { "config": { "bonus": 7 } },
            "operations": [{ "cmd": "config.set", "var": "bonus", "value": 7 }],
            "applied": false,
        });
        let result_settings = json!({
            "applied": false,
            "error": { "error": "setting config.set failed: no" },
            "results": [{ "ok": false, "evaluated": true, "skipped": false, "error": "setting config.set failed: no" }],
        });
        let mut steps = Vec::new();
        append_recorded_settings_steps(
            &mut steps,
            Some(&stored),
            stored["operations"].as_array().map(Vec::as_slice),
            stored.get("input"),
            Some(&result_settings),
            None,
        )
        .unwrap();
        assert_eq!(steps.len(), 1);
        assert!(steps[0].skip_reason.as_deref().unwrap().contains("not applied"));
        // Applied settings become ordinary validated apply steps.
        let applied = json!({
            "input": { "config": { "bonus": 7 } },
            "operations": [{ "cmd": "config.set", "var": "bonus", "value": 7 }],
            "applied": true,
        });
        let applied_result = json!({ "applied": true, "results": [{ "ok": true, "evaluated": true, "skipped": false }] });
        let mut steps = Vec::new();
        append_recorded_settings_steps(
            &mut steps,
            Some(&applied),
            applied["operations"].as_array().map(Vec::as_slice),
            applied.get("input"),
            Some(&applied_result),
            None,
        )
        .unwrap();
        assert_eq!(steps.len(), 1);
        assert!(steps[0].skip_reason.is_none());
        assert_eq!(steps[0].cmd, "config.set");
    }

    #[test]
    fn tool_descriptions_match_supported_behavior() {
        let definitions = tool_definitions();
        let schema_of = |name: &str| definitions.iter().find(|definition| definition["name"] == name).unwrap().clone();
        let description = |name: &str| schema_of(name)["description"].as_str().unwrap().to_string();
        assert!(!description("apply_changes").contains("candidate"));
        assert!(description("apply_changes").contains("skipped"));
        assert!(description("apply_changes").contains("rollback"));
        for name in ["measure_sensitivity", "find_breakpoints", "simulate_encounter"] {
            let settings = &schema_of(name)["inputSchema"]["properties"]["settings"];
            assert!(settings["properties"].get("config").is_some(), "{name}");
            assert!(settings["properties"].get("combat").is_some(), "{name}");
            assert!(settings["properties"].get("uptimes").is_some(), "{name}");
            assert!(settings["properties"].get("operations").is_none(), "{name} must not accept experiment operations");
            assert!(settings["description"].as_str().unwrap().contains("operations are rejected"), "{name}");
        }
        assert!(description("get_metrics").contains("cost") && description("get_metrics").contains("recovery"));
        assert!(description("simulate_craft").contains("spawn-weight"));
        assert!(description("evaluate_crafting_plan").contains("spawn-weight"));
        assert!(description("get_crafting_actions").contains("spawn-weight"));
        assert!(description("simulate_listings").contains("price objects"));
        assert!(description("get_capabilities").contains("fork revision"));
        let evaluate = schema_of("evaluate_changes");
        let include = evaluate["inputSchema"]["properties"]["include"]["description"].as_str().unwrap();
        assert!(include.contains("get_metrics") && include.contains("output field"));
    }

    #[test]
    fn patch_impact_snapshot_and_owned_resources_helpers() {
        let (timestamp, created_at) = assistant_state::now_timestamp();
        let record = SnapshotRecord {
            id: "snap_p".to_string(),
            source: "open".to_string(),
            name: "Knight".to_string(),
            created_at,
            timestamp,
            engine_version: Some("0.27".to_string()),
            game_version: Some("0.3".to_string()),
            data_revision: Some("rev".to_string()),
            lua_revision: Some("abc123".to_string()),
            lua_dirty: json!(false),
            lua_checkout: Some(json!({ "revision": "abc123", "dirty": false })),
            fork_version: Some("0.1.0".to_string()),
            fork_revision: Some("abc123".to_string()),
            provenance_fields: ProvenanceFields::default(),
            xml_hash: "hash".to_string(),
            xml: "<PathOfBuilding2 />".to_string(),
            metadata: json!({}),
            summary: Some(json!({ "stats": { "Life": 100.0 }, "warnings": ["w"] })),
            note: None,
        };
        let summary = json!({ "stats": { "Life": 120.0 }, "warnings": [] });
        let parts = json!({ "level": { "level": 71 }, "items": [] });
        let patch = snapshot_patch_record(&record, Some(&summary), Some(&parts));
        assert_eq!(patch["stats"]["Life"], json!(120.0));
        assert_eq!(patch["parts"]["level"]["level"], json!(71));
        assert_eq!(patch["version"]["dataRevision"], json!("rev"));
        assert_eq!(patch["snapshotId"], json!("snap_p"));
        let fallback = snapshot_patch_record(&record, None, None);
        assert_eq!(fallback["stats"]["Life"], json!(100.0));

        let dir = std::env::temp_dir().join(format!("path-of-slop-owned-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let existing = dir.join("Settings.xml");
        std::fs::write(&existing, "<PathOfBuilding2 />").unwrap();
        let missing = dir.join("Missing.xml");
        let injected = owned_resources_args(&json!({}), Some(&existing));
        assert_eq!(injected["sharedFile"], json!(existing.to_string_lossy()));
        let missing_args = owned_resources_args(&json!({}), Some(&missing));
        assert!(missing_args["sharedFile"].is_null(), "nonexistent default sharedFile must not be injected as a path");
        let explicit = owned_resources_args(&json!({ "sharedFile": "/custom/Settings.xml" }), Some(&missing));
        assert_eq!(explicit["sharedFile"], json!("/custom/Settings.xml"));
        let with_items = owned_resources_args(&json!({ "sharedItems": [] }), Some(&missing));
        assert!(with_items.get("sharedFile").is_none(), "no need to block injection when sharedItems is supplied");
        let _ = std::fs::remove_dir_all(&dir);
    }

    struct RestoreCwd(PathBuf);

    impl Drop for RestoreCwd {
        fn drop(&mut self) {
            let _ = std::env::set_current_dir(&self.0);
        }
    }

    struct EnvGuard {
        key: &'static str,
        previous: Option<OsString>,
    }

    impl EnvGuard {
        fn set(key: &'static str, value: impl AsRef<std::ffi::OsStr>) -> EnvGuard {
            let previous = std::env::var_os(key);
            std::env::set_var(key, value);
            EnvGuard { key, previous }
        }
    }

    impl Drop for EnvGuard {
        fn drop(&mut self) {
            match &self.previous {
                Some(value) => std::env::set_var(self.key, value),
                None => std::env::remove_var(self.key),
            }
        }
    }

    fn lock_real_engine() -> (std::sync::MutexGuard<'static, ()>, RestoreCwd) {
        let guard = REAL_ENGINE_LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        let cwd = RestoreCwd(std::env::current_dir().expect("the test process has a working directory"));
        (guard, cwd)
    }

    fn shared_summary(shared: &Shared) -> Value {
        shared.build_request(&json!({ "cmd": "summary" })).expect("the build summary")["summary"].clone()
    }

    fn start_real_shared() -> Shared {
        let shared = Shared::start_in_process_for_tests().expect("the in-process engine starts");
        let root = shared.pob_root().expect("the PoB root");
        let fixture = root.join("spec").join("System").join("fixtures").join("Engine").join("witch61.xml");
        shared.open_file(&fixture).expect("the fixture build opens");
        shared
    }

    #[test]
    fn real_engine_apply_changes_preserves_state_and_undo() {
        let (_lock, _cwd) = lock_real_engine();
        let shared = start_real_shared();
        let initial_xml = shared.open_xml().unwrap();
        let initial_stats = shared_summary(&shared)["stats"].clone();

        // Apply a real config edit through apply_changes, then undo it with the shared editing command.
        let applied = apply_changes(&shared, &json!({
            "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }]
        }))
        .unwrap();
        assert_eq!(applied["success"], json!(true), "{applied}");
        assert_eq!(applied["applied"], json!(["config.set"]));
        assert_eq!(applied["evaluatedOperations"], json!(1));
        assert_eq!(applied["skippedOperations"], json!(0));
        assert!(applied["skipped"].as_array().unwrap().is_empty());
        assert_eq!(applied["operations"][0]["evaluated"], json!(true));
        assert_eq!(applied["operations"][0]["skipped"], json!(false));
        assert_ne!(shared.open_xml().unwrap(), initial_xml);
        assert_ne!(shared_summary(&shared)["stats"], initial_stats);
        shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
        assert_eq!(shared.open_xml().unwrap(), initial_xml);
        assert_eq!(shared_summary(&shared)["stats"], initial_stats);

        // A later failure with rollbackOnError restores XML, summary, undoable edits and combat/uptime settings,
        // and reports every remaining step as skipped instead of dropping it silently.
        let combat_before = shared.build_request(&json!({ "cmd": "combat.get" })).unwrap();
        let failed = apply_changes(&shared, &json!({
            "operations": [
                { "cmd": "combat.set", "profile": { "preset": "boss", "overrides": {} } },
                { "cmd": "config.set", "var": "buffOnslaught", "value": true },
                { "cmd": "config.set", "var": "notARealOption", "value": 1 },
                { "cmd": "config.set", "var": "buffArcaneSurge", "value": true }
            ],
            "rollbackOnError": true
        }))
        .unwrap();
        assert_eq!(failed["success"], json!(false), "{failed}");
        assert_eq!(failed["rolledBack"], json!(true), "rollback errors: {}", failed["rollbackErrors"]);
        assert!(failed["rollbackErrors"].as_array().unwrap().is_empty(), "{}", failed["rollbackErrors"]);
        assert_eq!(failed["errors"][0]["index"], json!(2));
        assert_eq!(failed["operations"][0]["evaluated"], json!(true));
        assert_eq!(failed["operations"][1]["evaluated"], json!(true));
        assert_eq!(failed["operations"][2]["ok"], json!(false));
        assert_eq!(failed["operations"][2]["evaluated"], json!(true));
        assert_eq!(failed["operations"][3]["evaluated"], json!(false));
        assert_eq!(failed["operations"][3]["skipped"], json!(true));
        assert_eq!(failed["skipped"][0]["index"], json!(3));
        assert_eq!(failed["evaluatedOperations"], json!(3));
        assert_eq!(failed["skippedOperations"], json!(1));
        assert_eq!(shared.open_xml().unwrap(), initial_xml);
        assert_eq!(shared_summary(&shared)["stats"], initial_stats);
        let combat_after = shared.build_request(&json!({ "cmd": "combat.get" })).unwrap();
        assert_eq!(combat_after["profile"], combat_before["profile"]);
        assert_eq!(combat_after["uptimes"], combat_before["uptimes"]);

        // A top-level errors array from the engine is a semantic operation failure, not success.
        let semantic = apply_changes(&shared, &json!({
            "operations": [{
                "cmd": "parts.apply",
                "data": { "items": [{ "slot": "Ring 3", "raw": "Rarity: RARE\nBad Item\nNot A Real Base\nImplicit" }] },
                "which": ["items"]
            }],
            "rollbackOnError": true
        }))
        .unwrap();
        assert_eq!(semantic["success"], json!(false), "{semantic}");
        assert_eq!(semantic["rolledBack"], json!(true), "rollback errors: {}", semantic["rollbackErrors"]);
        assert_eq!(semantic["operations"][0]["ok"], json!(false));
        assert_eq!(semantic["operations"][0]["evaluated"], json!(true));
        assert_eq!(semantic["operations"][0]["skipped"], json!(false));
        assert!(semantic["operations"][0]["error"].as_str().unwrap().contains("engine reported"));
        assert!(semantic["errors"][0]["errors"].as_array().is_some_and(|errors| !errors.is_empty()));
        assert!(semantic["applied"].as_array().unwrap().is_empty());
        assert_eq!(shared.open_xml().unwrap(), initial_xml);
        assert_eq!(shared_summary(&shared)["stats"], initial_stats);

        // parts.apply applies a recorded part through one undo step; one undo restores the whole build.
        let mut parts = shared.build_request(&json!({ "cmd": "parts.export" })).unwrap()["parts"].clone();
        parts["config"]["input"]["buffOnslaught"] = json!(true);
        let applied_parts = apply_changes(&shared, &json!({
            "operations": [{ "cmd": "parts.apply", "data": parts, "which": ["config"] }]
        }))
        .unwrap();
        assert_eq!(applied_parts["success"], json!(true), "{applied_parts}");
        assert_eq!(applied_parts["applied"], json!(["parts.apply"]));
        assert_ne!(shared.open_xml().unwrap(), initial_xml);
        shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
        assert_eq!(shared.open_xml().unwrap(), initial_xml);
        assert_eq!(shared_summary(&shared)["stats"], initial_stats);
    }

    #[test]
    fn real_engine_compare_engine_versions_compares_supplied_records_only() {
        let (_lock, _cwd) = lock_real_engine();
        let shared = start_real_shared();
        let compared = compare_engine_versions(&shared, &json!({
            "revisions": [
                { "id": "old", "version": "0.27.0", "stats": { "CombinedDPS": 100.0, "Life": 1000.0 } },
                { "id": "new", "version": "0.28.0", "stats": { "CombinedDPS": 120.0, "Life": 1000.0 } }
            ],
            "metrics": ["CombinedDPS"]
        }))
        .unwrap();
        assert_eq!(compared["available"], json!(true), "{compared}");
        assert_eq!(compared["revisions"][0]["suppliedResult"], json!(true));
        assert_eq!(compared["revisions"][1]["suppliedResult"], json!(true));
        let diffs = compared["diffs"].as_array().unwrap();
        let dps = diffs.iter().find(|diff| diff["metric"] == json!("CombinedDPS")).expect("supplied result diff");
        assert_eq!(dps["delta"].as_f64(), Some(20.0));
        assert!(compared.get("executionRequests").is_none(), "supplied comparison must not request alternate engine execution");
        assert!(compared.get("executionIdentities").is_none());
    }

    #[test]
    fn real_engine_records_executing_versions_and_applies_only_evaluated_operations() {
        let (_lock, _cwd) = lock_real_engine();
        let state_path = std::env::temp_dir().join(format!(
            "path-of-slop-assistant-real-{}-{}.json",
            std::process::id(),
            assistant_state::new_id("test")
        ));
        let _env = EnvGuard::set("PATH_OF_SLOP_ASSISTANT_STATE", &state_path);
        let shared = start_real_shared();
        let initial_xml = shared.open_xml().unwrap();
        let initial_stats = shared_summary(&shared)["stats"].clone();

        // The engine reports the actual Lua checkout loaded (revision, dirty state and dataRevision).
        let caps = shared.build_request(&json!({ "cmd": "capabilities" })).unwrap();
        let lua_revision = caps["luaRevision"].as_str().expect("capabilities expose luaRevision").to_string();
        assert!(!lua_revision.is_empty());
        let lua_dirty = caps["luaDirty"].as_bool().expect("capabilities expose luaDirty boolean");
        assert!(caps["luaCheckout"].is_object(), "capabilities expose luaCheckout");
        assert_eq!(caps["luaCheckout"]["revision"], json!(lua_revision));
        let repo_root = shared.pob_root().expect("PoB checkout root");
        let head = std::process::Command::new("git")
            .args(["rev-parse", "HEAD"])
            .current_dir(&repo_root)
            .output()
            .expect("git rev-parse HEAD");
        assert!(head.status.success());
        let head = String::from_utf8_lossy(&head.stdout).trim().to_string();
        assert_eq!(lua_revision, head, "luaRevision must be the actual checkout HEAD");
        let caps_data_revision = caps["dataRevision"].as_str().expect("capabilities expose dataRevision").to_string();
        assert_ne!(caps_data_revision, "1_0");
        assert!(caps_data_revision.contains("checkout="), "{caps_data_revision}");
        let assert_executing_data_revision = |value: &str| {
            assert!(value.contains(&format!("checkout={}", &lua_revision[..7])), "{value}");
            if lua_dirty {
                // Dirty source files can legitimately change while the test runs; the content digest must still
                // identify the dirty checkout that actually executed.
                assert!(value.contains("+dirty"), "{value}");
                assert!(value.contains("content="), "{value}");
            } else {
                assert_eq!(value, caps_data_revision);
            }
        };

        let caps_response = capabilities(&shared, &json!({}));
        assert_eq!(caps_response["dataRevision"], json!(caps_data_revision));
        assert_eq!(caps_response["luaRevision"], json!(lua_revision));
        assert_eq!(caps_response["luaDirty"], json!(lua_dirty));
        assert_eq!(caps_response["luaDirtyKnown"], json!(true));
        assert_eq!(caps_response["dirtyStatus"], json!(if lua_dirty { "dirty" } else { "clean" }));
        assert_eq!(caps_response["clean"], json!(!lua_dirty));
        assert_eq!(caps_response["unknown"], json!(false));
        assert!(caps_response["hostArtifactDigest"].is_string(), "{caps_response}");
        assert!(caps_response["hostArtifacts"]["known"].as_bool() == Some(true));
        assert!(caps_response["luaContentDigest"].is_string(), "{caps_response}");
        assert!(caps_response["provenance"].is_object(), "{caps_response}");
        assert_eq!(caps_response["engine"]["luaRevision"], json!(lua_revision));
        assert_eq!(caps_response["engine"]["luaDirty"], json!(lua_dirty));
        assert_eq!(caps_response["engine"]["luaDirtyKnown"], json!(true));
        assert_eq!(caps_response["engine"]["hostArtifactDigest"], caps_response["hostArtifactDigest"]);
        assert_eq!(caps_response["fork"]["luaRevision"], json!(lua_revision));
        assert_eq!(caps_response["fork"]["luaDirty"], json!(lua_dirty));
        assert!(caps_response["engine"]["luaCheckout"].is_object());

        // An open snapshot record carries the actual Lua checkout metadata too.
        let open_snapshot = create_snapshot(&shared, &json!({ "id": "snap_lua_open" })).unwrap();
        assert_eq!(open_snapshot["snapshot"]["luaRevision"], json!(lua_revision));
        assert_eq!(open_snapshot["snapshot"]["luaDirty"], json!(lua_dirty));
        assert_eq!(open_snapshot["snapshot"]["luaDirtyKnown"], json!(true));
        assert_eq!(open_snapshot["snapshot"]["dirtyStatus"], json!(if lua_dirty { "dirty" } else { "clean" }));
        assert!(open_snapshot["snapshot"]["hostArtifactDigest"].is_string());
        assert!(open_snapshot["snapshot"]["luaContentDigest"].is_string());
        assert!(open_snapshot["snapshot"]["luaArtifactDigest"].is_string() || open_snapshot["snapshot"]["luaContentDigest"].is_string());
        assert!(open_snapshot["snapshot"]["luaArtifactManifest"].is_array());
        assert!(open_snapshot["snapshot"]["provenance"].is_object());
        assert!(open_snapshot["snapshot"]["luaCheckout"].is_object());
        let open_record = assistant_state::load_snapshot("snap_lua_open").unwrap();
        assert_eq!(open_record.lua_revision.as_deref(), Some(lua_revision.as_str()));
        assert_eq!(open_record.lua_dirty, json!(lua_dirty));
        assert!(open_record.lua_checkout.is_some());
        assert_eq!(open_record.provenance_fields.lua_dirty_known, Some(true));
        assert!(open_record.provenance_fields.host_artifact_digest.is_some());
        assert!(open_record.provenance_fields.lua_content_digest.is_some());
        assert!(open_record.provenance_fields.provenance.is_object());
        let open_public = open_record.public_json(false);
        assert!(open_public["hostArtifactDigest"].is_string());
        assert_eq!(open_public["luaDirtyKnown"], json!(true));
        assert!(open_public["luaContentDigest"].is_string());
        assert!(open_public["provenance"].is_object());

        // A successful evaluation returning a snapshot records the same executing checkout in both records.
        let good_eval = evaluate_changes(&shared, &json!({
            "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }],
            "returnSnapshot": "Lua checkout snapshot"
        }))
        .unwrap();
        assert_eq!(good_eval["success"], json!(true), "{good_eval}");
        assert_eq!(good_eval["versions"]["executing"]["luaRevision"], json!(lua_revision));
        assert_eq!(good_eval["versions"]["executing"]["luaDirty"], json!(lua_dirty));
        let good_data_revision = good_eval["versions"]["executing"]["dataRevision"].as_str().expect("executing dataRevision").to_string();
        assert_executing_data_revision(&good_data_revision);
        assert_eq!(good_eval["snapshot"]["luaRevision"], json!(lua_revision));
        assert_eq!(good_eval["snapshot"]["luaDirty"], json!(lua_dirty));
        assert_eq!(good_eval["snapshot"]["dataRevision"], json!(good_data_revision));
        assert!(good_eval["snapshot"]["luaCheckout"].is_object());
        let good_snapshot_id = good_eval["snapshotId"].as_str().unwrap();
        let good_snapshot = assistant_state::load_snapshot(good_snapshot_id).unwrap();
        assert_eq!(good_snapshot.lua_revision.as_deref(), Some(lua_revision.as_str()));
        assert_eq!(good_snapshot.lua_dirty, json!(lua_dirty));
        assert_eq!(good_snapshot.data_revision.as_deref(), Some(good_data_revision.as_str()));
        assert!(good_snapshot.lua_checkout.is_some());
        let good_experiment_id = good_eval["experimentId"].as_str().unwrap();
        let good_experiment = assistant_state::read(|workspace| workspace.experiment(good_experiment_id).cloned()).unwrap();
        assert_eq!(good_experiment.lua_revision.as_deref(), Some(lua_revision.as_str()));
        assert_eq!(good_experiment.lua_dirty, json!(lua_dirty));
        assert!(good_experiment.lua_checkout.is_some());
        assert_eq!(good_experiment.data_revision.as_deref(), Some(good_data_revision.as_str()));

        // A failed evaluation records the scratch engine's actual versions and fork metadata.
        let evaluation = evaluate_changes(&shared, &json!({
            "operations": [
                { "cmd": "config.set", "var": "buffOnslaught", "value": true },
                { "cmd": "config.set", "var": "notARealOption", "value": 1 },
                { "cmd": "config.set", "var": "buffArcaneSurge", "value": true }
            ]
        }))
        .unwrap();
        assert_eq!(evaluation["success"], json!(false), "{evaluation}");
        assert_eq!(evaluation["results"][0]["ok"], json!(true));
        assert_eq!(evaluation["results"][0]["evaluated"], json!(true));
        assert_eq!(evaluation["results"][1]["ok"], json!(false));
        assert_eq!(evaluation["results"][1]["evaluated"], json!(true));
        assert_eq!(evaluation["results"][2]["skipped"], json!(true));
        assert_eq!(evaluation["results"][2]["evaluated"], json!(false));
        assert_eq!(evaluation["versions"]["executing"]["forkVersion"], json!(FORK_VERSION));
        assert_eq!(evaluation["versions"]["executing"]["forkRevision"], json!(FORK_REVISION));
        assert_eq!(evaluation["versions"]["executing"]["luaRevision"], json!(lua_revision));
        assert_eq!(evaluation["versions"]["executing"]["luaDirty"], json!(lua_dirty));
        assert!(evaluation["versions"]["executing"]["luaCheckout"].is_object());
        let evaluation_data_revision = evaluation["versions"]["executing"]["dataRevision"].as_str().expect("executing dataRevision").to_string();
        assert_executing_data_revision(&evaluation_data_revision);
        assert!(evaluation["versions"]["baseline"].get("engineVersion").is_some());
        assert_eq!(evaluation["versions"]["baseline"]["luaRevision"], json!(lua_revision));
        assert_eq!(evaluation["versions"]["baseline"]["luaDirty"], json!(lua_dirty));
        let experiment_id = evaluation["experimentId"].as_str().unwrap().to_string();
        let record = assistant_state::read(|workspace| workspace.experiment(&experiment_id).cloned()).unwrap();
        assert_eq!(record.fork_version.as_deref(), Some(FORK_VERSION));
        assert_eq!(record.fork_revision.as_deref(), Some(FORK_REVISION));
        assert_eq!(record.lua_revision.as_deref(), Some(lua_revision.as_str()));
        assert_eq!(record.lua_dirty, json!(lua_dirty));
        assert!(record.lua_checkout.is_some());
        assert_eq!(record.provenance_fields.lua_dirty_known, Some(true));
        assert!(record.provenance_fields.host_artifact_digest.is_some());
        assert!(record.provenance_fields.lua_content_digest.is_some());
        assert!(record.provenance_fields.provenance.is_object());
        let summary = record.summary_json(false);
        assert!(summary["hostArtifactDigest"].is_string());
        assert_eq!(summary["luaDirtyKnown"], json!(true));
        assert!(summary["luaContentDigest"].is_string());
        assert!(summary["provenance"].is_object());
        assert_eq!(record.data_revision.as_deref(), Some(evaluation_data_revision.as_str()));
        assert_eq!(record.engine_version, evaluation["versions"]["executing"]["engineVersion"].as_str().map(str::to_string).or_else(|| record.engine_version.clone()));
        assert_eq!(
            open_xml_unchanged(&shared, &initial_xml),
            true,
            "evaluating an experiment must not change the open build"
        );

        // Applying the experiment applies only its successfully evaluated operation and reports the rest skipped.
        let applied = apply_changes(&shared, &json!({ "experiment": experiment_id })).unwrap();
        assert_eq!(applied["success"], json!(true), "{applied}");
        assert_eq!(applied["applied"], json!(["config.set"]));
        assert_eq!(applied["evaluatedOperations"], json!(1));
        assert_eq!(applied["skippedOperations"], json!(2));
        assert_eq!(applied["operations"][0]["evaluated"], json!(true));
        assert_eq!(applied["operations"][1]["evaluated"], json!(false));
        assert_eq!(applied["operations"][1]["skipped"], json!(true));
        assert_eq!(applied["operations"][2]["evaluated"], json!(false));
        assert_eq!(applied["operations"][2]["skipped"], json!(true));
        let skipped = applied["skipped"].as_array().unwrap();
        assert_eq!(skipped.len(), 2);
        assert_eq!(skipped[0]["index"], json!(1));
        assert!(skipped[0]["reason"].as_str().unwrap().contains("not successfully evaluated"));
        assert_ne!(shared.open_xml().unwrap(), initial_xml);
        shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
        assert_eq!(shared.open_xml().unwrap(), initial_xml);
        assert_eq!(shared_summary(&shared)["stats"], initial_stats);

        // Settings that failed are not applied from the recorded experiment.
        let bad_settings = evaluate_changes(&shared, &json!({
            "settings": { "config": { "notARealOption": 1 } },
            "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }]
        }))
        .unwrap();
        assert_eq!(bad_settings["success"], json!(false));
        assert_eq!(bad_settings["settings"]["applied"], json!(false));
        let bad_settings_id = bad_settings["experimentId"].as_str().unwrap();
        let skipped_apply = apply_changes(&shared, &json!({ "experiment": bad_settings_id })).unwrap();
        assert!(skipped_apply["applied"].as_array().unwrap().is_empty(), "{skipped_apply}");
        assert_eq!(skipped_apply["evaluatedOperations"], json!(0));
        assert_eq!(skipped_apply["skipped"][0]["cmd"], json!("config.set"));
        assert_eq!(shared.open_xml().unwrap(), initial_xml);

        // evaluate_many records actual versions and applying an alternative applies only its successful operations.
        let many = evaluate_many(&shared, &json!({
            "alternatives": [
                { "id": "good", "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }] },
                { "id": "bad", "operations": [{ "cmd": "config.set", "var": "notARealOption", "value": 1 }] }
            ]
        }))
        .unwrap();
        assert_eq!(many["success"], json!(false));
        assert_eq!(many["alternatives"][0]["ok"], json!(true));
        assert_eq!(many["alternatives"][1]["ok"], json!(false));
        assert_eq!(many["versions"]["executing"]["forkRevision"], json!(FORK_REVISION));
        assert_eq!(many["versions"]["executing"]["luaRevision"], json!(lua_revision));
        assert_eq!(many["versions"]["executing"]["luaDirty"], json!(lua_dirty));
        assert!(many["versions"]["executing"]["luaCheckout"].is_object());
        let many_id = many["experimentId"].as_str().unwrap().to_string();
        let many_record = assistant_state::read(|workspace| workspace.experiment(&many_id).cloned()).unwrap();
        assert_eq!(many_record.fork_version.as_deref(), Some(FORK_VERSION));
        assert_eq!(many_record.fork_revision.as_deref(), Some(FORK_REVISION));
        assert_eq!(many_record.lua_revision.as_deref(), Some(lua_revision.as_str()));
        assert_eq!(many_record.lua_dirty, json!(lua_dirty));
        assert!(many_record.lua_checkout.is_some());
        let good = apply_changes(&shared, &json!({ "experiment": many_id, "alternative": "good" })).unwrap();
        assert_eq!(good["success"], json!(true), "{good}");
        assert_eq!(good["applied"], json!(["config.set"]));
        assert!(good["skipped"].as_array().unwrap().is_empty());
        assert_ne!(shared.open_xml().unwrap(), initial_xml);
        shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
        assert_eq!(shared.open_xml().unwrap(), initial_xml);
        let bad = apply_changes(&shared, &json!({ "experiment": many_id, "alternative": "bad" })).unwrap();
        assert!(bad["applied"].as_array().unwrap().is_empty(), "{bad}");
        assert_eq!(bad["operations"][0]["evaluated"], json!(false));
        assert_eq!(bad["operations"][0]["skipped"], json!(true));
        assert_eq!(bad["skipped"][0]["index"], json!(0));
        assert_eq!(shared.open_xml().unwrap(), initial_xml);

        // applySnapshot applies the snapshot's parts through scratch export and one undo restores the build.
        let snapshot_xml = {
            let temp = apply_changes(&shared, &json!({
                "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }]
            }))
            .unwrap();
            assert_eq!(temp["success"], json!(true));
            let xml = shared.open_xml().unwrap();
            shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
            xml
        };
        assert_ne!(snapshot_xml, initial_xml);
        let snapshot = SnapshotRecord {
            id: "snap_real".to_string(),
            source: "open".to_string(),
            name: "Onslaught".to_string(),
            created_at: "2026-12-22T00:00:00Z".to_string(),
            timestamp: 1,
            engine_version: None,
            game_version: None,
            data_revision: None,
            lua_revision: None,
            lua_dirty: Value::Null,
            lua_checkout: None,
            fork_version: Some(FORK_VERSION.to_string()),
            fork_revision: Some(FORK_REVISION.to_string()),
            provenance_fields: ProvenanceFields::default(),
            xml_hash: assistant_state::hash_xml(&snapshot_xml),
            xml: snapshot_xml,
            metadata: json!({}),
            summary: None,
            note: None,
        };
        assistant_state::save_snapshot(snapshot).unwrap();
        let applied_snapshot = apply_changes(&shared, &json!({ "applySnapshot": true, "snapshot": "snap_real" })).unwrap();
        assert_eq!(applied_snapshot["success"], json!(true), "{applied_snapshot}");
        assert_eq!(applied_snapshot["applied"], json!(["parts.apply"]));
        assert_ne!(shared.open_xml().unwrap(), initial_xml);
        shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
        assert_eq!(shared.open_xml().unwrap(), initial_xml);
        assert_eq!(shared_summary(&shared)["stats"], initial_stats);
        drop(shared);
        let _ = std::fs::remove_file(&state_path);
    }

    #[test]
    fn real_engine_rollback_does_not_undo_prior_unrelated_history() {
        let (_lock, _cwd) = lock_real_engine();
        let state_path = std::env::temp_dir().join(format!(
            "path-of-slop-assistant-rollback-{}-{}.json",
            std::process::id(),
            assistant_state::new_id("test")
        ));
        let _env = EnvGuard::set("PATH_OF_SLOP_ASSISTANT_STATE", &state_path);
        let shared = start_real_shared();
        let initial_xml = shared.open_xml().unwrap();
        let initial_stats = shared_summary(&shared)["stats"].clone();

        // A prior, unrelated edit stays in the undo history.
        let prior = apply_changes(&shared, &json!({
            "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }]
        }))
        .unwrap();
        assert_eq!(prior["success"], json!(true), "{prior}");
        let xml_after_prior = shared.open_xml().unwrap();
        assert_ne!(xml_after_prior, initial_xml);
        let summary_after_prior = shared_summary(&shared);
        assert_ne!(summary_after_prior["stats"], initial_stats);
        let combat_before = shared.build_request(&json!({ "cmd": "combat.get" })).unwrap();
        let journal_before = shared.build_request(&json!({ "cmd": "journal.state" })).unwrap()["state"].clone();
        let cursor_before = journal_before["cursor"].as_u64().unwrap();
        assert!(cursor_before >= 1, "the prior config edit is in the undo journal: {journal_before}");

        // combat.set changes XML without an undo journal entry; the invalid config.set then fails.
        // Rollback must restore combat/uptimes and the XML without undoing the prior config edit.
        let failed = apply_changes(&shared, &json!({
            "operations": [
                { "cmd": "combat.set", "profile": { "preset": "boss", "overrides": {} } },
                { "cmd": "config.set", "var": "notARealOption", "value": 1 }
            ],
            "rollbackOnError": true
        }))
        .unwrap();
        assert_eq!(failed["success"], json!(false), "{failed}");
        assert_eq!(failed["rolledBack"], json!(true), "rollback errors: {}", failed["rollbackErrors"]);
        assert!(failed["rollbackErrors"].as_array().unwrap().is_empty(), "{}", failed["rollbackErrors"]);
        assert_eq!(failed["operations"][0]["cmd"], json!("combat.set"));
        assert_eq!(failed["operations"][0]["undoable"], json!(false));
        assert_eq!(failed["operations"][0]["undoSteps"], json!(0));
        assert_eq!(failed["operations"][1]["ok"], json!(false));
        assert_eq!(failed["nonUndoableApplied"][0]["cmd"], json!("combat.set"));
        assert_eq!(failed["nonUndoableApplied"][0]["restoredBySnapshot"], json!(true));
        assert_eq!(shared.open_xml().unwrap(), xml_after_prior, "the prior edit must remain applied");
        assert_eq!(shared_summary(&shared)["stats"], summary_after_prior["stats"]);
        let combat_after = shared.build_request(&json!({ "cmd": "combat.get" })).unwrap();
        assert_eq!(combat_after["profile"], combat_before["profile"]);
        assert_eq!(combat_after["uptimes"], combat_before["uptimes"]);
        let journal_after = shared.build_request(&json!({ "cmd": "journal.state" })).unwrap()["state"].clone();
        assert_eq!(journal_after["cursor"].as_u64(), Some(cursor_before));

        // The prior undo entry is still there: one undo reverts only the prior config edit.
        shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
        assert_eq!(shared.open_xml().unwrap(), initial_xml);
        assert_eq!(shared_summary(&shared)["stats"], initial_stats);
        drop(shared);
        let _ = std::fs::remove_file(&state_path);
    }

    #[test]
    fn real_engine_apply_changes_baseline_check_is_atomic_across_threads() {
        let (_lock, _cwd) = lock_real_engine();
        let state_path = std::env::temp_dir().join(format!(
            "path-of-slop-assistant-concurrent-{}-{}.json",
            std::process::id(),
            assistant_state::new_id("test")
        ));
        let _env = EnvGuard::set("PATH_OF_SLOP_ASSISTANT_STATE", &state_path);
        let shared = std::sync::Arc::new(start_real_shared());
        let initial_xml = shared.open_xml().unwrap();
        let (timestamp, created_at) = assistant_state::now_timestamp();
        let snapshot = SnapshotRecord {
            id: "snap_concurrent".to_string(),
            source: "open".to_string(),
            name: "Concurrent baseline".to_string(),
            created_at,
            timestamp,
            engine_version: None,
            game_version: None,
            data_revision: None,
            lua_revision: None,
            lua_dirty: Value::Null,
            lua_checkout: None,
            fork_version: Some(FORK_VERSION.to_string()),
            fork_revision: Some(FORK_REVISION.to_string()),
            provenance_fields: ProvenanceFields::default(),
            xml_hash: assistant_state::hash_xml(&initial_xml),
            xml: initial_xml.clone(),
            metadata: json!({}),
            summary: None,
            note: None,
        };
        assistant_state::save_snapshot(snapshot).unwrap();

        let barrier = std::sync::Arc::new(std::sync::Barrier::new(2));
        let mut handles = Vec::new();
        for var in ["buffOnslaught", "buffArcaneSurge"] {
            let shared = shared.clone();
            let barrier = barrier.clone();
            handles.push(std::thread::spawn(move || {
                barrier.wait();
                apply_changes(
                    &shared,
                    &json!({
                        "snapshot": "snap_concurrent",
                        "operations": [{ "cmd": "config.set", "var": var, "value": true }]
                    }),
                )
            }));
        }
        let results: Vec<Result<Value, String>> = handles.into_iter().map(|handle| handle.join().unwrap()).collect();
        let successes: Vec<&Value> = results.iter().filter_map(|result| result.as_ref().ok()).collect();
        let errors: Vec<&String> = results.iter().filter_map(|result| result.as_ref().err()).collect();
        assert_eq!(successes.len(), 1, "exactly one concurrent apply must succeed: {results:?}");
        assert_eq!(errors.len(), 1, "the other concurrent apply must be refused stale: {results:?}");
        assert!(
            errors[0].contains("the open build has changed since the baseline was captured"),
            "unexpected refusal: {}",
            errors[0]
        );
        assert_eq!(successes[0]["success"], json!(true), "{}", successes[0]);
        assert_eq!(successes[0]["applied"].as_array().map(Vec::len), Some(1));
        let xml_after = shared.open_xml().unwrap();
        assert_ne!(xml_after, initial_xml);
        // One edit only: a single undo returns to the baseline, proving the loser did not interleave a second edit.
        shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
        assert_eq!(shared.open_xml().unwrap(), initial_xml);
        drop(shared);
        let _ = std::fs::remove_file(&state_path);
    }

    #[test]
    fn real_engine_compare_snapshots_and_presentation_keep_authoritative_metrics() {
        let (_lock, _cwd) = lock_real_engine();
        let state_path = std::env::temp_dir().join(format!(
            "path-of-slop-assistant-metrics-{}-{}.json",
            std::process::id(),
            assistant_state::new_id("test")
        ));
        let _env = EnvGuard::set("PATH_OF_SLOP_ASSISTANT_STATE", &state_path);
        let shared = start_real_shared();
        create_snapshot(&shared, &json!({ "id": "snap_metric_base", "name": "Metric base" })).unwrap();
        let ring = "Rarity: RARE\nCompare Ring\nGold Ring\nImplicits: 0\n+30% to Fire Resistance\n+80 to maximum Life";
        let target = evaluate_changes(&shared, &json!({
            "operations": [{ "cmd": "items.equip", "raw": ring, "slot": "Ring 1" }],
            "metrics": ["FireResist", "ManaCost", "Life"],
            "returnSnapshot": "Metric target"
        }))
        .unwrap();
        assert_eq!(target["success"], json!(true), "{target}");
        let target_id = target["snapshotId"].as_str().expect("target snapshot").to_string();
        let compared = compare_snapshots(&shared, &json!({
            "base": "snap_metric_base",
            "snapshots": [target_id, "snap_missing_target"],
            "metrics": ["FireResist", "ManaCost", "Life", "Minion.CombinedDPS"],
            "alignSettings": false
        }))
        .unwrap();
        assert_eq!(compared["success"], json!(true), "{compared}");
        let comparisons = compared["comparisons"].as_array().unwrap();
        assert_eq!(comparisons.len(), 2);
        let row = &comparisons[0];
        assert_eq!(row["supported"], json!(true));
        let base_fire = compared["base"]["values"]["FireResist"].as_f64().expect("base FireResist value");
        let target_fire = row["values"]["FireResist"].as_f64().expect("target FireResist value");
        assert!(target_fire > base_fire, "non-summary FireResist should compare: {base_fire} -> {target_fire}");
        assert_eq!(row["deltas"]["FireResist"], json!(target_fire - base_fire));
        assert_eq!(row["gaps"]["FireResist"], json!(target_fire - base_fire));
        assert!(row["values"]["Life"].as_f64().is_some());
        assert!(row["values"]["ManaCost"].as_f64().is_some());
        assert!(row["values"].as_object().unwrap().contains_key("Minion.CombinedDPS"));
        assert!(row["values"]["Minion.CombinedDPS"].is_null(), "missing metric must stay null, not zero");
        assert!(row["deltas"]["Minion.CombinedDPS"].is_null());
        assert_eq!(row["metricInfo"]["FireResist"]["unit"].as_str(), Some("%"));
        assert!(row["metricInfo"]["FireResist"]["definition"].as_str().is_some());
        assert!(row["scenario"].is_object(), "comparison scenario is preserved");
        assert_eq!(row["settingsAligned"], json!(false));
        let failed_target = &comparisons[1];
        assert_eq!(failed_target["supported"], json!(false));
        assert!(failed_target["error"].as_str().is_some_and(|error| !error.is_empty()));
        let experiment_id = compared["experimentId"].as_str().expect("comparison experiment id").to_string();

        // Reload the persisted workspace from disk and present the comparison without losing anything.
        let loaded = assistant_state::load_from(&state_path).unwrap();
        let stored = loaded.experiment(&experiment_id).unwrap();
        assert_eq!(stored.baseline.xml.as_deref(), Some(assistant_state::load_snapshot("snap_metric_base").unwrap().xml.as_str()));
        assert!(!stored.targets.is_empty(), "snapshot comparison targets retain their evaluated XML");
        let presented = present_comparison(
            &shared,
            &json!({
                "title": "Metric round trip",
                "experiments": [experiment_id],
                "metrics": ["FireResist", "ManaCost", "Life", "Minion.CombinedDPS"]
            }),
        )
        .unwrap();
        let rows = presented["presentation"]["rows"].as_array().unwrap();
        assert!(rows.len() >= 3, "base, supported target and failed target rows: {rows:?}");
        let base_row = rows.iter().find(|row| row["kind"] == "base").expect("base row");
        assert_eq!(base_row["values"]["FireResist"], compared["base"]["values"]["FireResist"]);
        assert!(base_row["scenario"].is_object());
        let target_row = rows
            .iter()
            .find(|row| row["kind"] == "comparison" && row["supported"] == json!(true))
            .expect("supported comparison row");
        assert_eq!(target_row["values"]["FireResist"], row["values"]["FireResist"]);
        assert_eq!(target_row["deltas"]["FireResist"], row["deltas"]["FireResist"]);
        assert_eq!(target_row["values"]["Minion.CombinedDPS"], Value::Null);
        assert!(target_row["scenario"].is_object());
        let failed_row = rows
            .iter()
            .find(|row| row["kind"] == "comparison" && row["supported"] == json!(false))
            .expect("failed comparison row");
        assert!(failed_row["error"].as_str().is_some_and(|error| !error.is_empty()));
        drop(shared);
        let _ = std::fs::remove_file(&state_path);
    }

    #[test]
    fn real_engine_present_comparison_handles_failed_alternatives_and_snapshots_on_demand() {
        let (_lock, _cwd) = lock_real_engine();
        let state_path = std::env::temp_dir().join(format!(
            "path-of-slop-assistant-present-{}-{}.json",
            std::process::id(),
            assistant_state::new_id("test")
        ));
        let _env = EnvGuard::set("PATH_OF_SLOP_ASSISTANT_STATE", &state_path);
        let shared = start_real_shared();
        create_snapshot(&shared, &json!({ "id": "snap_present", "name": "Present snapshot" })).unwrap();
        let many = evaluate_many(&shared, &json!({
            "metrics": ["FireResist", "Life"],
            "alternatives": [
                { "id": "good", "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }], "metrics": ["FireResist", "Life"] },
                { "id": "bad", "operations": [{ "cmd": "config.set", "var": "notARealOption", "value": 1 }], "metrics": ["FireResist", "Life"] }
            ]
        }))
        .unwrap();
        let many_id = many["experimentId"].as_str().unwrap().to_string();
        let presented = present_comparison(
            &shared,
            &json!({
                "experiments": [many_id],
                "snapshots": ["snap_present"],
                "metrics": ["FireResist", "ManaCost", "Life"]
            }),
        )
        .unwrap();
        let rows = presented["presentation"]["rows"].as_array().unwrap();
        assert!(rows.iter().any(|row| row["kind"] == "alternative" && row["alternativeId"] == "good"));
        let bad = rows
            .iter()
            .find(|row| row["kind"] == "alternative" && row["alternativeId"] == "bad")
            .expect("failed alternative row");
        assert!(bad["error"].as_str().is_some_and(|error| !error.is_empty()), "{bad}");
        let good = rows
            .iter()
            .find(|row| row["kind"] == "alternative" && row["alternativeId"] == "good")
            .unwrap();
        assert!(good["values"]["FireResist"].as_f64().is_some());
        let snapshot_row = rows.iter().find(|row| row["kind"] == "snapshot").expect("snapshot row");
        assert!(snapshot_row["stats"]["Life"].as_f64().is_some(), "stored summary fields stay available");
        assert!(snapshot_row["values"]["ManaCost"].as_f64().is_some(), "additional snapshot metric recalculated on demand");
        assert_eq!(snapshot_row["recalculated"], json!(true));
        assert!(snapshot_row["scenario"].is_object());
        assert!(snapshot_row["executingVersions"]["luaRevision"].as_str().is_some());
        assert!(snapshot_row["historicalVersions"].is_object());
        assert!(snapshot_row["historicalVersions"]["luaRevision"].as_str().is_some());
        drop(shared);
        let _ = std::fs::remove_file(&state_path);
    }

    #[test]
    fn real_engine_apply_changes_rollback_preserves_full_journal_and_redo_history() {
        let (_lock, _cwd) = lock_real_engine();
        let state_path = std::env::temp_dir().join(format!(
            "path-of-slop-assistant-full-journal-{}-{}.json",
            std::process::id(),
            assistant_state::new_id("test")
        ));
        let _env = EnvGuard::set("PATH_OF_SLOP_ASSISTANT_STATE", &state_path);
        let shared = start_real_shared();
        for index in 0..105 {
            shared
                .edit_value(&json!({ "cmd": "config.set", "var": "conditionFullLife", "value": index % 2 == 0 }))
                .unwrap();
        }
        let full = shared.build_request(&json!({ "cmd": "journal.state" })).unwrap()["state"].clone();
        assert_eq!(full["cursor"], json!(100));
        assert_eq!(full["length"], json!(100));
        let xml_before = shared.open_xml().unwrap();
        let summary_before = shared_summary(&shared);
        let failed = apply_changes(
            &shared,
            &json!({
                "operations": [
                    { "cmd": "config.set", "var": "conditionFullLife", "value": false },
                    { "cmd": "config.set", "var": "notARealOption", "value": 1 }
                ],
                "rollbackOnError": true
            }),
        )
        .unwrap();
        assert_eq!(failed["success"], json!(false), "{failed}");
        assert_eq!(failed["rolledBack"], json!(true), "rollback errors: {}", failed["rollbackErrors"]);
        assert!(failed["rollbackErrors"].as_array().unwrap().is_empty(), "{}", failed["rollbackErrors"]);
        assert_eq!(failed["operations"][0]["undoSteps"], json!(1), "sequence identifies the edit even at the 100-entry limit");
        assert_eq!(failed["journalResets"].as_array().unwrap().len(), 0);
        assert_eq!(shared.open_xml().unwrap(), xml_before);
        assert_eq!(shared_summary(&shared)["stats"], summary_before["stats"]);
        let restored = shared.build_request(&json!({ "cmd": "journal.state" })).unwrap()["state"].clone();
        assert_eq!(restored["cursor"], full["cursor"]);
        assert_eq!(restored["length"], full["length"]);
        assert_eq!(restored["sequence"], full["sequence"]);
        assert_eq!(restored["epoch"], full["epoch"]);
        // The prior full history still undoes.
        shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
        assert_ne!(shared.open_xml().unwrap(), xml_before);

        // A preexisting redo branch survives a failed transaction that would normally clear it.
        let shared = start_real_shared();
        let initial_xml = shared.open_xml().unwrap();
        shared.edit_value(&json!({ "cmd": "config.set", "var": "buffOnslaught", "value": true })).unwrap();
        let xml_a = shared.open_xml().unwrap();
        shared.edit_value(&json!({ "cmd": "config.set", "var": "buffArcaneSurge", "value": true })).unwrap();
        let xml_b = shared.open_xml().unwrap();
        assert_ne!(xml_b, xml_a);
        shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
        assert_eq!(shared.open_xml().unwrap(), xml_a);
        let journal_before = shared.build_request(&json!({ "cmd": "journal.state" })).unwrap()["state"].clone();
        assert_eq!(journal_before["canRedo"], json!(true));
        let combat_before = shared.build_request(&json!({ "cmd": "combat.get" })).unwrap();
        let setups_before = shared.build_request(&json!({ "cmd": "setups.list" })).unwrap();
        let options_before = shared.build_request(&json!({ "cmd": "sheet" })).unwrap()["sheet"]["gemOptions"].clone();
        let failed = apply_changes(
            &shared,
            &json!({
                "operations": [
                    { "cmd": "config.set", "var": "buffOnslaught", "value": false },
                    { "cmd": "combat.set", "profile": { "preset": "boss", "overrides": {} } },
                    { "cmd": "setups.save", "name": "rollback_temporary_setup" },
                    { "cmd": "skills.options", "sortByDPS": false, "showLegacy": true },
                    { "cmd": "parts.apply", "data": { "items": [{ "slot": "Ring 1", "raw": "Rarity: RARE\nBad Item\nNot A Real Base\nImplicit" }] }, "which": ["items"] }
                ],
                "rollbackOnError": true
            }),
        )
        .unwrap();
        assert_eq!(failed["success"], json!(false), "{failed}");
        assert_eq!(failed["rolledBack"], json!(true), "rollback errors: {}", failed["rollbackErrors"]);
        assert!(failed["rollbackErrors"].as_array().unwrap().is_empty(), "{}", failed["rollbackErrors"]);
        assert_eq!(shared.open_xml().unwrap(), xml_a);
        let combat_after = shared.build_request(&json!({ "cmd": "combat.get" })).unwrap();
        assert_eq!(combat_after["profile"], combat_before["profile"]);
        assert_eq!(combat_after["uptimes"], combat_before["uptimes"]);
        let setups_after = shared.build_request(&json!({ "cmd": "setups.list" })).unwrap();
        assert_eq!(setups_after["setups"], setups_before["setups"]);
        let options_after = shared.build_request(&json!({ "cmd": "sheet" })).unwrap()["sheet"]["gemOptions"].clone();
        assert_eq!(options_after["sortByDPS"], options_before["sortByDPS"]);
        assert_eq!(options_after["showLegacy"], options_before["showLegacy"]);
        let journal_after = shared.build_request(&json!({ "cmd": "journal.state" })).unwrap()["state"].clone();
        assert_eq!(journal_after["cursor"], journal_before["cursor"]);
        assert_eq!(journal_after["length"], journal_before["length"]);
        assert_eq!(journal_after["sequence"], journal_before["sequence"]);
        assert_eq!(journal_after["epoch"], journal_before["epoch"]);
        assert_eq!(journal_after["canRedo"], json!(true));
        // The preexisting redo branch comes back and redo restores edit B.
        shared.edit_value(&json!({ "cmd": "redo" })).unwrap();
        assert_eq!(shared.open_xml().unwrap(), xml_b);
        shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
        assert_eq!(shared.open_xml().unwrap(), xml_a);
        shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
        assert_eq!(shared.open_xml().unwrap(), initial_xml);
        drop(shared);
        let _ = std::fs::remove_file(&state_path);
    }

    #[test]
    fn real_engine_apply_changes_rollback_restores_journal_resetting_tree_spec() {
        let (_lock, _cwd) = lock_real_engine();
        let state_path = std::env::temp_dir().join(format!(
            "path-of-slop-assistant-tree-spec-{}-{}.json",
            std::process::id(),
            assistant_state::new_id("test")
        ));
        let _env = EnvGuard::set("PATH_OF_SLOP_ASSISTANT_STATE", &state_path);
        let shared = start_real_shared();
        let xml = shared.open_xml().unwrap();
        let start = xml.find("\t\t<Spec ").expect("a tree spec");
        let end = start + xml[start..].find("</Spec>").expect("spec end") + "</Spec>".len();
        let spec = &xml[start..end];
        let second = spec.replacen("<Spec ", "<Spec title=\"Second\" ", 1);
        let multi = format!("{}{}{}", &xml[..end], second, &xml[end..]);
        shared.load("Multi spec".to_string(), None, multi).unwrap();
        let initial_xml = shared.open_xml().unwrap();
        shared.edit_value(&json!({ "cmd": "config.set", "var": "buffOnslaught", "value": true })).unwrap();
        let edited_xml = shared.open_xml().unwrap();
        let journal_before = shared.build_request(&json!({ "cmd": "journal.state" })).unwrap()["state"].clone();
        let failed = apply_changes(
            &shared,
            &json!({
                "operations": [
                    { "cmd": "tree.spec", "index": 2 },
                    { "cmd": "config.set", "var": "notARealOption", "value": 1 }
                ],
                "rollbackOnError": true
            }),
        )
        .unwrap();
        assert_eq!(failed["success"], json!(false), "{failed}");
        assert_eq!(failed["rolledBack"], json!(true), "rollback errors: {}", failed["rollbackErrors"]);
        assert!(failed["rollbackErrors"].as_array().unwrap().is_empty(), "{}", failed["rollbackErrors"]);
        assert!(!failed["journalResets"].as_array().unwrap().is_empty(), "journal reset was detected");
        assert_eq!(shared.open_xml().unwrap(), edited_xml);
        let state = shared.build_request(&json!({ "cmd": "tree.state" })).unwrap();
        assert_eq!(state["state"]["activeSpec"], json!(1));
        let journal_after = shared.build_request(&json!({ "cmd": "journal.state" })).unwrap()["state"].clone();
        assert_eq!(journal_after["cursor"], journal_before["cursor"]);
        assert_eq!(journal_after["sequence"], journal_before["sequence"]);
        assert_eq!(journal_after["epoch"], journal_before["epoch"]);
        shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
        assert_eq!(shared.open_xml().unwrap(), initial_xml);
        drop(shared);
        let _ = std::fs::remove_file(&state_path);
    }

    #[test]
    fn real_engine_experiment_baselines_survive_snapshot_release_and_parts_identity() {
        let (_lock, _cwd) = lock_real_engine();
        let state_path = std::env::temp_dir().join(format!(
            "path-of-slop-assistant-baseline-{}-{}.json",
            std::process::id(),
            assistant_state::new_id("test")
        ));
        let _env = EnvGuard::set("PATH_OF_SLOP_ASSISTANT_STATE", &state_path);
        let shared = start_real_shared();
        let parent = create_snapshot(&shared, &json!({ "id": "snap_parent", "name": "Parent snapshot" })).unwrap();
        let parent_xml = assistant_state::load_snapshot("snap_parent").unwrap().xml;
        assert_eq!(parent["id"], json!("snap_parent"));

        let snapshot_experiment = evaluate_changes(
            &shared,
            &json!({
                "snapshot": "snap_parent",
                "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }],
                "metrics": ["Life", "FireResist"]
            }),
        )
        .unwrap();
        let snapshot_experiment_id = snapshot_experiment["experimentId"].as_str().unwrap().to_string();
        let stored = assistant_state::read(|workspace| workspace.experiment(&snapshot_experiment_id).cloned()).unwrap();
        assert_eq!(stored.baseline.snapshot_id.as_deref(), Some("snap_parent"));
        assert_eq!(stored.baseline.xml.as_deref(), Some(parent_xml.as_str()));

        let mut parts = shared.build_request(&json!({ "cmd": "parts.export" })).unwrap()["parts"].clone();
        parts["config"]["input"]["buffOnslaught"] = json!(true);
        let derived = evaluate_changes(
            &shared,
            &json!({
                "base": "snap_parent",
                "parts": parts,
                "which": ["config"],
                "operations": [{ "cmd": "config.set", "var": "buffArcaneSurge", "value": true }],
                "metrics": ["Life"]
            }),
        )
        .unwrap();
        assert_eq!(derived["success"], json!(true), "{derived}");
        let derived_id = derived["experimentId"].as_str().unwrap().to_string();
        let derived_record = assistant_state::read(|workspace| workspace.experiment(&derived_id).cloned()).unwrap();
        assert_eq!(derived_record.baseline.source, "parts");
        assert!(derived_record.baseline.snapshot_id.is_none(), "parts parentage must not be the baseline identity");
        assert_eq!(derived_record.baseline.parent_snapshot_id.as_deref(), Some("snap_parent"));
        let derived_xml = derived_record.baseline.xml.clone().expect("parts-derived baseline XML retained");
        assert_ne!(derived_xml, parent_xml);
        assert_eq!(derived_record.baseline.xml_hash.as_deref(), Some(assistant_state::hash_xml(&derived_xml).as_str()));
        let got = get_experiment(&json!({ "id": derived_id })).unwrap();
        assert_eq!(got["baseline"]["parentSnapshotId"], json!("snap_parent"));
        assert_eq!(got["baseline"]["snapshotId"], Value::Null);
        assert_eq!(got["baseline"]["hasXml"], json!(true));
        let stale = apply_changes(&shared, &json!({ "experiment": derived_id })).unwrap_err();
        assert!(stale.contains("open build has changed since the baseline was captured"), "{stale}");

        // A snapshot comparison also retains its base and target XML independently.
        let target_eval = evaluate_changes(
            &shared,
            &json!({
                "operations": [{ "cmd": "config.set", "var": "buffArcaneSurge", "value": true }],
                "metrics": ["FireResist"],
                "returnSnapshot": "Comparison target"
            }),
        )
        .unwrap();
        let target_id = target_eval["snapshotId"].as_str().unwrap().to_string();
        let compared = compare_snapshots(
            &shared,
            &json!({
                "base": "snap_parent",
                "snapshots": [target_id],
                "metrics": ["FireResist", "ManaCost"]
            }),
        )
        .unwrap();
        let compare_id = compared["experimentId"].as_str().unwrap().to_string();
        let compare_record = assistant_state::read(|workspace| workspace.experiment(&compare_id).cloned()).unwrap();
        assert!(compare_record.baseline.xml.as_deref().is_some_and(|xml| xml == parent_xml));
        assert!(compare_record.targets.iter().any(|target| target["id"] == json!(target_id) && target["xml"].as_str().is_some()));

        // Releasing the parent snapshot succeeds because every dependent retains its evaluated XML.
        let released = release_snapshot(&json!({ "id": "snap_parent" })).unwrap();
        assert_eq!(released["released"], json!(true), "{released}");
        let reloaded = assistant_state::read(|workspace| workspace.experiment(&snapshot_experiment_id).cloned()).unwrap();
        assert_eq!(reloaded.baseline.xml.as_deref(), Some(parent_xml.as_str()));
        let loaded = assistant_state::load_from(&state_path).unwrap();
        assert!(loaded.experiment(&derived_id).unwrap().baseline.xml.is_some());
        let applied = apply_changes(&shared, &json!({ "experiment": snapshot_experiment_id })).unwrap();
        assert_eq!(applied["success"], json!(true), "{applied}");
        shared.edit_value(&json!({ "cmd": "undo" })).unwrap();
        assert_eq!(shared.open_xml().unwrap(), parent_xml);

        // Releasing the comparison target snapshot also leaves the comparison reproducible.
        let released_target = release_snapshot(&json!({ "id": target_id })).unwrap();
        assert_eq!(released_target["released"], json!(true), "{released_target}");
        let presented = present_comparison(
            &shared,
            &json!({ "experiments": [compare_id], "metrics": ["FireResist", "ManaCost", "Life"] }),
        )
        .unwrap();
        let rows = presented["presentation"]["rows"].as_array().unwrap();
        assert!(rows.iter().any(|row| row["kind"] == "comparison" && row["values"]["FireResist"].as_f64().is_some()));

        // With the open build loaded at the derived baseline, the parts-derived experiment validates and applies.
        shared.load("Parent snapshot".to_string(), None, derived_xml.clone()).unwrap();
        let current_xml = shared.open_xml().unwrap();
        assert_eq!(Some(assistant_state::hash_xml(&current_xml)), derived_record.baseline.xml_hash);
        let applied_derived = apply_changes(&shared, &json!({ "experiment": derived_id })).unwrap();
        assert_eq!(applied_derived["success"], json!(true), "{applied_derived}");
        drop(shared);
        let _ = std::fs::remove_file(&state_path);
    }

    #[test]
    fn work_control_writes_timeout_file_injects_metadata_and_cleans_up() {
        let control = WorkControl::new(Some(10));
        let file = control.cancel_file.clone().expect("the control has a cancellation file");
        let mut waited = 0;
        while !file.exists() && waited < 100 {
            thread::sleep(Duration::from_millis(5));
            waited += 1;
        }
        assert!(file.exists(), "the watcher wrote the timeout file");
        assert_eq!(std::fs::read_to_string(&file).unwrap().trim(), "timeout");
        let request = control.annotated(&json!({ "cmd": "summary" }));
        assert_eq!(request["_work"]["cancelFile"], json!(file.to_string_lossy()));
        let path = file.clone();
        drop(control);
        assert!(!path.exists(), "the cancellation file is removed on drop");
    }

    #[test]
    fn workers_default_limits_and_clamp() {
        let (workers, warnings) = parse_workers(&json!({})).unwrap();
        assert_eq!(workers, 1);
        assert!(warnings.is_empty());
        let (workers, warnings) = parse_workers(&json!({ "workers": 0 })).unwrap();
        assert_eq!(workers, 1);
        assert!(!warnings.is_empty());
        let (workers, warnings) = parse_workers(&json!({ "workers": 9999 })).unwrap();
        assert_eq!(workers, crate::session::max_scratch_workers());
        assert!(!warnings.is_empty());
    }

    #[test]
    fn evaluation_cache_key_invalidates_on_state_operations_outputs_and_provenance() {
        let baseline = fake_baseline();
        let operations = vec![json!({ "cmd": "config.set", "var": "buffOnslaught", "value": true })];
        let settings_ops = vec![json!({ "cmd": "combat.set", "profile": { "preset": "boss" } })];
        let mut requested = RequestedOutputs::default();
        requested.add("summary");
        requested.add("Life");
        let info = json!({
            "engineVersion": "0.27", "gameVersion": "0.3", "dataRevision": "data1",
            "luaRevision": "abc", "luaDirty": false, "luaCheckout": { "revision": "abc", "dirty": false }
        });
        let key = evaluation_cache_key(&baseline, &operations, &settings_ops, &requested, &info);
        assert_eq!(key, evaluation_cache_key(&baseline, &operations, &settings_ops, &requested, &info));
        // Operation change invalidates.
        let changed_ops = vec![json!({ "cmd": "config.set", "var": "buffOnslaught", "value": false })];
        assert_ne!(key, evaluation_cache_key(&baseline, &changed_ops, &settings_ops, &requested, &info));
        // Settings change invalidates.
        assert_ne!(key, evaluation_cache_key(&baseline, &operations, &[], &requested, &info));
        // Requested output change invalidates.
        let mut changed_requested = RequestedOutputs::default();
        changed_requested.add("summary");
        assert_ne!(key, evaluation_cache_key(&baseline, &operations, &settings_ops, &changed_requested, &info));
        // Baseline state change invalidates.
        let mut changed_baseline = fake_baseline();
        changed_baseline.xml = "<PathOfBuilding2><Build /></PathOfBuilding2>".to_string();
        changed_baseline.xml_hash = assistant_state::hash_xml(&changed_baseline.xml);
        assert_ne!(key, evaluation_cache_key(&changed_baseline, &operations, &settings_ops, &requested, &info));
        // Executing revision or dirty provenance change invalidates.
        let dirty = json!({
            "engineVersion": "0.27", "gameVersion": "0.3", "dataRevision": "data1",
            "luaRevision": "abc", "luaDirty": true, "luaCheckout": { "revision": "abc", "dirty": true }
        });
        assert_ne!(key, evaluation_cache_key(&baseline, &operations, &settings_ops, &requested, &dirty));
        let revised = json!({
            "engineVersion": "0.27", "gameVersion": "0.3", "dataRevision": "data1",
            "luaRevision": "def", "luaDirty": false, "luaCheckout": { "revision": "def", "dirty": false }
        });
        assert_ne!(key, evaluation_cache_key(&baseline, &operations, &settings_ops, &requested, &revised));
        // Engine/game/data revisions invalidate reuse.
        for (field, value) in [
            ("engineVersion", "0.28"),
            ("gameVersion", "0.4"),
            ("dataRevision", "data2"),
        ] {
            let mut changed = info.clone();
            changed[field] = json!(value);
            assert_ne!(
                key,
                evaluation_cache_key(&baseline, &operations, &settings_ops, &requested, &changed),
                "changing {field} must invalidate the cache"
            );
        }
        // Dirty content/diff/artifact digests distinguish two edits with the same revision and filenames.
        let dirty_with_digests = |content: &str, diff: &str, artifact: &str| {
            json!({
                "engineVersion": "0.27", "gameVersion": "0.3", "dataRevision": "data1",
                "luaRevision": "abc", "luaDirty": true, "luaDirtyKnown": true,
                "luaContentDigest": content, "luaDirtyDigest": content,
                "luaDiffDigest": diff, "luaArtifactDigest": artifact,
                "luaCheckout": {
                    "revision": "abc", "dirty": true, "dirtyKnown": true, "status": "dirty",
                    "dirtyFiles": ["src/Ext/Engine/Inspect.lua"],
                    "contentDigest": content, "dirtyDigest": content,
                    "diffDigest": diff, "artifactDigest": artifact
                }
            })
        };
        let dirty_a = dirty_with_digests("content-a", "diff-a", "artifact-a");
        let dirty_b = dirty_with_digests("content-b", "diff-a", "artifact-a");
        let dirty_c = dirty_with_digests("content-a", "diff-b", "artifact-a");
        let dirty_d = dirty_with_digests("content-a", "diff-a", "artifact-b");
        let key_a = evaluation_cache_key(&baseline, &operations, &settings_ops, &requested, &dirty_a);
        assert_ne!(key_a, evaluation_cache_key(&baseline, &operations, &settings_ops, &requested, &dirty_b));
        assert_ne!(key_a, evaluation_cache_key(&baseline, &operations, &settings_ops, &requested, &dirty_c));
        assert_ne!(key_a, evaluation_cache_key(&baseline, &operations, &settings_ops, &requested, &dirty_d));
        // Host artifact digest changes invalidate reuse too.
        let mut host_a = info.clone();
        host_a["hostArtifactDigest"] = json!("host-a");
        host_a["hostArtifacts"] = json!({ "known": true, "digest": "host-a" });
        let mut host_b = host_a.clone();
        host_b["hostArtifactDigest"] = json!("host-b");
        host_b["hostArtifacts"] = json!({ "known": true, "digest": "host-b" });
        assert_ne!(
            evaluation_cache_key(&baseline, &operations, &settings_ops, &requested, &host_a),
            evaluation_cache_key(&baseline, &operations, &settings_ops, &requested, &host_b)
        );
        // Baseline identity (not only its XML) is part of the key.
        let mut baseline_identity_changed = fake_baseline();
        baseline_identity_changed.identity.lua_revision = Some("old-revision".to_string());
        assert_ne!(key, evaluation_cache_key(&baseline_identity_changed, &operations, &settings_ops, &requested, &info));
    }

    #[test]
    fn real_engine_long_operation_cancels_promptly_and_successor_succeeds() {
        let (_lock, _cwd) = lock_real_engine();
        let state_path = std::env::temp_dir().join(format!(
            "path-of-slop-assistant-work-{}-{}.json",
            std::process::id(),
            assistant_state::new_id("test")
        ));
        let _env = EnvGuard::set("PATH_OF_SLOP_ASSISTANT_STATE", &state_path);
        let shared = start_real_shared();
        clear_evaluation_cache();
        let before_xml = shared.open_xml().unwrap();
        let before_stats = shared_summary(&shared)["stats"].clone();
        // Warm the scratch engine and provenance caches, then measure the setup/load overhead of an otherwise
        // empty evaluation so the cancellation lands inside the long Lua operation, not during setup.
        let warmup = evaluate_changes(&shared, &json!({
            "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": false }],
        }))
        .unwrap();
        assert_eq!(warmup["success"], json!(true));
        clear_evaluation_cache();
        let began = Instant::now();
        let setup_probe = evaluate_changes(&shared, &json!({
            "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }],
        }))
        .unwrap();
        assert_eq!(setup_probe["success"], json!(true));
        let setup_ms = began.elapsed().as_millis() as u64;
        clear_evaluation_cache();
        let values: Vec<Value> = (0..400).map(|index| json!(index * 2)).collect();
        let args = json!({
            "operations": [{
                "cmd": "analysis.sensitivity",
                "property": "life",
                "values": values,
                "stat": "Life",
                "slot": "Ring 1",
            }],
            "maxDurationMs": 60_000,
        });
        let began = Instant::now();
        let result = thread::scope(|scope| {
            let handle = scope.spawn(|| evaluate_changes(&shared, &args));
            thread::sleep(Duration::from_millis(setup_ms + 250));
            request_cancel();
            handle.join().expect("the evaluation thread returns")
        });
        let elapsed = began.elapsed();
        let result = result.expect("cancellation returns a partial result, not an error");
        assert!(elapsed < Duration::from_secs(5), "cancellation took {elapsed:?}");
        assert_eq!(result["cancelled"], json!(true), "{result}");
        assert_eq!(result["partial"], json!(true), "{result}");
        assert_eq!(result["stopReason"], json!("cancelled"), "{result}");
        assert_eq!(result["truncated"]["reason"], json!("cancelled"), "{result}");
        assert_eq!(result["success"], json!(false));
        let operation = &result["results"][0];
        assert_eq!(operation["cancelled"], json!(true), "{operation}");
        assert_eq!(operation["partial"], json!(true), "{operation}");
        assert_eq!(operation["stopReason"], json!("cancelled"), "{operation}");
        assert!(operation["coverage"].is_object(), "partial operation coverage missing: {operation}");
        assert_eq!(operation["coverage"]["complete"], json!(false));
        let evaluated = operation["coverage"]["samplesEvaluated"].as_u64().expect("partial sample count");
        assert!(evaluated < 400, "cancelled early with {evaluated} samples");
        assert_eq!(shared.open_xml().unwrap(), before_xml, "the open build is untouched");

        let successor = evaluate_changes(&shared, &json!({
            "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }],
            "include": ["summary", "Life"],
        }))
        .unwrap();
        assert_eq!(successor["success"], json!(true), "{successor}");
        assert_eq!(successor["cached"], json!(false));
        assert_ne!(successor["after"]["stats"]["CombinedDPS"], before_stats["CombinedDPS"]);
        assert_eq!(shared.open_xml().unwrap(), before_xml);
        eprintln!("cancellation stopped in {elapsed:?}; successor succeeded");
        drop(shared);
        let _ = std::fs::remove_file(&state_path);
    }

    #[test]
    fn real_engine_cache_reuses_exact_results_and_invalidates_on_changes() {
        let (_lock, _cwd) = lock_real_engine();
        let state_path = std::env::temp_dir().join(format!(
            "path-of-slop-assistant-work-{}-{}.json",
            std::process::id(),
            assistant_state::new_id("test")
        ));
        let _env = EnvGuard::set("PATH_OF_SLOP_ASSISTANT_STATE", &state_path);
        let shared = start_real_shared();
        clear_evaluation_cache();
        let args = json!({
            "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }],
            "include": ["summary", "Life"],
        });
        let began = Instant::now();
        let first = evaluate_changes(&shared, &args).unwrap();
        let miss_ms = began.elapsed().as_secs_f64() * 1000.0;
        assert_eq!(first["cached"], json!(false), "{first}");
        assert_eq!(first["reuse"]["executed"], json!(true));
        assert_eq!(first["experimentSaved"], json!(true));
        let began = Instant::now();
        let second = evaluate_changes(&shared, &args).unwrap();
        let hit_ms = began.elapsed().as_secs_f64() * 1000.0;
        assert_eq!(second["cached"], json!(true), "{second}");
        assert_eq!(second["reuse"]["cached"], json!(true));
        assert_eq!(second["reuse"]["source"], json!("cache"));
        assert_eq!(second["reuse"]["executed"], json!(false));
        assert_eq!(second["experimentSaved"], json!(true), "cached results still record an experiment");
        assert_eq!(second["before"], first["before"]);
        assert_eq!(second["after"], first["after"]);
        assert_eq!(second["delta"], first["delta"]);
        assert_eq!(second["results"], first["results"]);
        assert_ne!(second["experimentId"], first["experimentId"]);

        // Operation change invalidates reuse.
        let changed = evaluate_changes(&shared, &json!({
            "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": false }],
            "include": ["summary", "Life"],
        }))
        .unwrap();
        assert_eq!(changed["cached"], json!(false));
        // Complete build state change invalidates reuse.
        shared.edit_value(&json!({ "cmd": "config.set", "var": "conditionFullLife", "value": true })).unwrap();
        let state_changed = evaluate_changes(&shared, &args).unwrap();
        assert_eq!(state_changed["cached"], json!(false));
        // Requested output change invalidates reuse.
        let other_output = evaluate_changes(&shared, &json!({
            "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }],
            "include": ["summary"],
        }))
        .unwrap();
        assert_eq!(other_output["cached"], json!(false));
        assert_eq!(shared_summary(&shared).is_object(), true);
        eprintln!("evaluate_changes repeat: miss {miss_ms:.1} ms, cache hit {hit_ms:.2} ms");
        drop(shared);
        let _ = std::fs::remove_file(&state_path);
    }

    #[test]
    fn real_engine_workers_match_serial_order_and_isolation() {
        let (_lock, _cwd) = lock_real_engine();
        let state_path = std::env::temp_dir().join(format!(
            "path-of-slop-assistant-work-{}-{}.json",
            std::process::id(),
            assistant_state::new_id("test")
        ));
        let _env = EnvGuard::set("PATH_OF_SLOP_ASSISTANT_STATE", &state_path);
        let shared = start_real_shared();
        let alternatives = json!([
            { "id": "onslaught", "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }] },
            { "id": "no-onslaught", "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": false }] },
            { "id": "bad", "operations": [{ "cmd": "config.set", "var": "notARealOption", "value": 1 }] },
            { "id": "full-life", "operations": [{ "cmd": "config.set", "var": "conditionFullLife", "value": true }] },
            {
                "id": "combined",
                "operations": [
                    { "cmd": "config.set", "var": "buffOnslaught", "value": true },
                    { "cmd": "config.set", "var": "conditionFullLife", "value": true },
                ],
            },
        ]);
        clear_evaluation_cache();
        let began = Instant::now();
        let serial = evaluate_many(&shared, &json!({ "alternatives": alternatives, "include": ["summary", "Life"] })).unwrap();
        let serial_ms = began.elapsed().as_secs_f64() * 1000.0;
        clear_evaluation_cache();
        let began = Instant::now();
        let parallel = evaluate_many(&shared, &json!({
            "alternatives": alternatives,
            "include": ["summary", "Life"],
            "workers": 2,
        }))
        .unwrap();
        let parallel_ms = began.elapsed().as_secs_f64() * 1000.0;
        assert_eq!(serial["workers"], json!(1));
        assert_eq!(parallel["workers"], json!(2));
        assert_eq!(serial["alternatives"], parallel["alternatives"], "worker split preserves values, order and isolation");
        assert_eq!(serial["success"], parallel["success"]);
        assert_eq!(serial["evaluated"], parallel["evaluated"]);
        assert_eq!(parallel["alternatives"][2]["id"], json!("bad"));
        assert_eq!(parallel["alternatives"][2]["ok"], json!(false));
        assert_eq!(parallel["alternatives"][3]["ok"], json!(true));
        assert_eq!(parallel["alternatives"][4]["ok"], json!(true));
        assert_eq!(shared_summary(&shared).is_object(), true);
        eprintln!("evaluate_many 5 alternatives: serial {serial_ms:.1} ms, 2 workers {parallel_ms:.1} ms");
        drop(shared);
        let _ = std::fs::remove_file(&state_path);
    }

    #[test]
    #[ignore = "timing probe, run manually with --ignored --nocapture"]
    fn probe_repeated_evaluation_timings() {
        let (_lock, _cwd) = lock_real_engine();
        let state_path = std::env::temp_dir().join(format!(
            "path-of-slop-assistant-work-{}-{}.json",
            std::process::id(),
            assistant_state::new_id("test")
        ));
        let _env = EnvGuard::set("PATH_OF_SLOP_ASSISTANT_STATE", &state_path);
        let shared = start_real_shared();
        clear_evaluation_cache();
        let args = json!({
            "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": true }],
            "include": ["summary", "Life"],
        });
        let mut times = Vec::new();
        for index in 0..5 {
            let began = Instant::now();
            let result = evaluate_changes(&shared, &args).unwrap();
            times.push((result["cached"].as_bool().unwrap(), began.elapsed().as_secs_f64() * 1000.0));
            assert_eq!(result["cached"], json!(index > 0));
        }
        eprintln!("repeated evaluate_changes: {times:?}");
        let alternatives: Vec<Value> = (0..8)
            .map(|index| {
                let mut operations = vec![
                    json!({ "cmd": "config.set", "var": "buffOnslaught", "value": index % 2 == 0 }),
                    json!({ "cmd": "config.set", "var": "conditionFullLife", "value": index % 3 == 0 }),
                ];
                // Make each alternative's operation sequence unique so cache reuse does not mix with the timing.
                for _ in 0..index {
                    operations.push(json!({ "cmd": "config.set", "var": "buffArcaneSurge", "value": index % 2 == 0 }));
                }
                json!({ "id": format!("alt{index}"), "operations": operations })
            })
            .collect();
        clear_evaluation_cache();
        let began = Instant::now();
        let serial = evaluate_many(&shared, &json!({ "alternatives": alternatives })).unwrap();
        let serial_ms = began.elapsed().as_secs_f64() * 1000.0;
        assert_eq!(serial["success"], json!(true));
        // Warm the 4-worker scratch pool once so the timed parallel run excludes engine startup.
        clear_evaluation_cache();
        let warm_alternatives: Vec<Value> = (0..4)
            .map(|index| json!({
                "id": format!("warm{index}"),
                "operations": [{ "cmd": "config.set", "var": "buffOnslaught", "value": index % 2 == 0 }],
            }))
            .collect();
        let warm = evaluate_many(&shared, &json!({
            "alternatives": warm_alternatives,
            "workers": 4,
        }))
        .unwrap();
        assert_eq!(warm["success"], json!(true));
        clear_evaluation_cache();
        let began = Instant::now();
        let parallel = evaluate_many(&shared, &json!({ "alternatives": alternatives, "workers": 4 })).unwrap();
        let parallel_ms = began.elapsed().as_secs_f64() * 1000.0;
        assert_eq!(parallel["success"], json!(true));
        let serial_stats: Vec<Value> = serial["alternatives"].as_array().unwrap().iter().map(|entry| entry["after"]["stats"].clone()).collect();
        let parallel_stats: Vec<Value> = parallel["alternatives"].as_array().unwrap().iter().map(|entry| entry["after"]["stats"].clone()).collect();
        assert_eq!(serial_stats, parallel_stats);
        eprintln!("evaluate_many 8 alternatives: serial {serial_ms:.1} ms, 4 warm workers {parallel_ms:.1} ms");
        drop(shared);
        let _ = std::fs::remove_file(&state_path);
    }

    #[test]
    fn capabilities_report_unknown_provenance_without_an_engine() {
        let shared = Shared::new();
        let caps = capabilities(&shared, &json!({}));
        assert_eq!(caps["luaDirty"], json!("unknown"));
        assert_eq!(caps["luaDirtyKnown"], json!(false));
        assert_eq!(caps["dirtyStatus"], json!("unknown"));
        assert_eq!(caps["clean"], json!(false));
        assert_eq!(caps["unknown"], json!(true));
        assert_eq!(caps["identityKnown"], json!(false));
        assert_eq!(caps["engine"]["luaDirty"], json!("unknown"));
        assert_eq!(caps["engine"]["luaDirtyKnown"], json!(false));
        assert!(caps["hostArtifacts"].is_object());
        assert!(caps["hostArtifactDigest"].is_string());
        assert!(caps["provenance"].is_object());
        assert!(caps["provenance"]["unknownReason"].as_str().is_some_and(|reason| reason.contains("unknown")));
        assert!(caps["warnings"].as_array().unwrap().iter().any(|warning| warning.as_str().is_some_and(|text| text.contains("unknown"))));
        assert!(caps.get("schemas").is_none(), "capabilities is compact by default");
        assert_eq!(caps["schemaAccess"]["tool"], json!("get_schema"));
        assert!(caps["tools"].as_array().unwrap().iter().all(|tool| tool.get("inputSchema").is_none()));
        let single = get_schema(&shared, &json!({ "tool": "get_capabilities" })).unwrap();
        assert!(single["tools"]["get_capabilities"]["inputSchema"].is_object());
        let full = capabilities(&shared, &json!({ "includeSchemas": true }));
        assert!(full["schemas"]["get_capabilities"].is_object());
        assert!(full["tools"][0].get("inputSchema").is_some());
    }

    fn open_xml_unchanged(shared: &Shared, initial_xml: &str) -> bool {
        shared.open_xml().map(|xml| xml == initial_xml).unwrap_or(false)
    }
}
