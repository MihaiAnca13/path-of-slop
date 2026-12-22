# Remaining work: agentic build tools

Implement the remaining work below in this repository. This document is the handoff: a new session
should be able to read it and start implementing without the earlier conversation.

Reviewed on December 22, 2026 against commit `a9cafe844` **plus the existing uncommitted implementation**.
Read `AGENTS.md` and [app/README.md](app/README.md), inspect the current tree, and preserve unrelated work.
Many tool names already exist; extend useful primitives rather than registering another tool framework.
The review findings below describe the reviewed tree; check whether concurrent work has already fixed
each one before changing code. The scope correction below supersedes earlier versions of this document.

## Product intent

Make **“How can I improve my character within this budget?”** fast, broad and trustworthy, especially
when crafting, unusual interactions or several coordinated changes are useful.

Provide composable tools. The model interprets images, researches mechanics, proposes items/packages,
chooses crafting strategies and explains recommendations. Tools supply authoritative data, legal
transitions, probability/cost calculations and fast isolated evaluation of supplied candidates.
The model chooses what to investigate, in what order, how broadly and when to stop. Existing useful
search primitives remain independently usable. Do not introduce mandatory exploration quotas,
recommendation categories, investigation stages, automatic preference policies or a harness that
forces one approach.

Lua owns game calculations. Keep experiments isolated, work on demand, use the existing shared engine
commands, preserve official PoB saves and unknown sections, and keep prices/experiments outside core
PoB data. Distinguish unknown, unsupported, hypothetical, approximate and verified results in fields
that callers can consume, including after saving and reopening an experiment.

The numbered entries are remaining work packages, not a count of missing tool interfaces.

## Status report (December 22, 2026)

### Work completed in this pass
- Retained correctness fixes: authoritative `metrics.values` snapshot comparison/presentation round trips; per-state constraint checks and caller-selected `all`/`average`/`any` aggregation in planner/trade; transactional `apply_changes` rollback with journal checkpoints preserving undo and redo history; recoverable experiment baselines/targets and dependency-safe snapshot release; budget/currency/observed-conversion/input-validation/truncation/spend-distribution/item-status fixes; coordinated live-market rate limits, structured retry/partial pagination, credential redaction and league-aware poe.ninja adapter with offline transport.
- Retained tooling: machine-readable engine command contracts, corrected Assistant pane HTTP examples, `pob-engine tool` MCP CLI client, cooperative cancellation/partial coverage, bounded workers and provenance-keyed evaluation cache, verified/modeled/hypothetical crafting catalogue with legal transitions and supplied action-sequence evaluation, supplied-package search/replay, text item observation reconciliation, portable engine/data provenance with dirty content and host artifact identity (unknown kept distinct from clean), and combo/rotation validation foundations in the encounter tool.
- Removed per the scope correction: screenshot OCR/media extraction and its fixture, recorded-play observation comparison, application-authored mechanic explanation/upstream research layers, automatic replacement/repair/acquisition planners, conditional crafting plan language/policy search, remote build collection adapters/packages, generalized correlated-uncertainty/scenario modeling, automatic alternate-engine checkout/execution, the dedicated Workspace/branch-browser UI and its Tauri commands, plus their tool registrations, schemas, tests and docs.
- Checks at this checkpoint: `cargo test -p path-of-slop -- --test-threads=1` (142 passed, 1 ignored), `cargo test -p pob-engine` (passed), `npm run build` and `npm test` (60 passed), and Lua specs run in Docker groups (66 passed in Analysis/Crafting/Craft/Work; remaining retained specs verified separately).

### Gaps still to cover
1. **Package 10:** supplied replacement/multi-part package evaluation still needs explicit base/level restriction checks, affix-capacity legality and lost-current-stat reporting; verify supplied listings/owned items/crafting outputs and total costs flow through the same evaluation primitives, with replay agreement.
2. **Package 11:** `Analysis.Encounter` still mostly sums sustained outputs. It needs real combo/rotation interaction evaluation: action timing/occupancy, cooldowns/charges, trigger order, resource use/recovery, heavy-stun/Glory/buff-debuff dependencies, time-resolved damage and resource availability, failed/unavailable actions, and at least one supported multi-action interaction that differs from adding independent outputs with versioned evidence and regressions.
3. **Concrete evidence/data blockers (not invented):** verified currency rules/odds for transmute, alter, augment, regal, exalt, chaos, annul, desecrate, fracture, sanctify, corrupt, runeforge, emotion and anoint are absent from repo data; essence remains a hypothetical experiment; add-affix probabilities remain a spawn-weight model; market OAuth refresh/rotation is not implemented, rate-limit coordination is in-process only, `verifyLeague` defaults false, orderbook depth is unavailable and the legacy currencyoverview endpoint is not specially adapted; `pob-engine tool` requires the running assistant server and has no direct offline workspace/market path.

## Scope correction: cancel and remove unnecessary additions

Stop work on these requirements from earlier versions. Remove new code, tool endpoints, wiring,
dependencies, fixtures and documentation dedicated solely to them if already added:

- Screenshot OCR, image/video extraction and recorded-play interpretation infrastructure.
- Application-authored mechanic explanations, upstream issue research and diagnosis/recommendation
  layers. Keep access to raw calculation breakdowns, game data, source references and support facts.
- Automatic replacement generation, repair-package recommendation and acquisition-strategy planners.
  Keep supplied-item/package evaluation, legality checks, listing access and cost calculations.
- Automatic crafting-policy search and new conditional-plan languages/executors. Keep verified
  crafting operations, outcome distributions and cost/probability evaluation of supplied actions.
- Remote build discovery/indexing services and automatic build-collection recommendation layers.
  Keep existing build import/resolution and general isolated comparison/evaluation primitives.
- Generalized correlated-uncertainty/scenario-modeling infrastructure.
- Automatic alternate-engine checkout/build/execution and historical artifact-archiving infrastructure.
  Keep accurate identification of the engine/data that actually ran.
- A dedicated experiment-workspace/branch-browser UI added for this request. Keep persistence,
  ordinary comparison result data and existing application screens.

Remove feature-specific implementations, not whole mixed-purpose modules. Preserve existing useful
primitives, unrelated work, saved builds/experiments, import compatibility and correctness fixes.
Update callers, schemas, tests and docs with removals; remove dependencies only when unused elsewhere.
Do not replace removed features with another planner, workflow framework or background service.
If a correctness finding below concerns a cancelled wrapper, remove that wrapper and fix any shared
retained helper that is affected; do not keep or rebuild the wrapper just to satisfy the old finding.
The remaining requirements below are the authorized implementation scope.

Combo/rotation evaluation remains included: the agent supplies a combo, and the tools calculate its
timing, interactions, resource use and results using supported game rules and PoB calculations.

## Correctness and integration

### 1. Complete metric comparisons and presentation round trips

`compare_snapshots` still obtains requested metrics from `summary.stats`, bypassing `metrics.values`.
Discovered outputs such as `Speed`, `FireResist`, `ManaCost` and nested `Minion.*` therefore cannot be
compared reliably through this path. `present_comparison` expects experiment `before`/`after` fields,
but persisted snapshot comparisons contain `base`/`comparisons`; those records produce empty rows.
Snapshot presentation also has only the stored summary fields.

- Use authoritative selected metric values throughout snapshot/reference comparisons, persisted
  records and presentation rows. Preserve units, definitions and effective scenario semantics;
  missing values stay distinct from zero.
- Handle every persisted experiment kind, including each snapshot comparison target and failed
  alternatives. Retrieve/recalculate additional snapshot metrics on demand when needed, recording
  the executing revision separately from historical results.
- Settings alignment currently sets `settingsAligned: true` even when `parts.apply` reports errors.
  Reuse experiment semantic-error handling; incomplete alignment must not be advertised as successful.

Done when: real-engine tests compare a non-summary metric and a companion metric where available,
then save/reload/present the result without losing values, deltas, errors or scenario information.

Start in [assistant.rs](app/src-tauri/src/assistant.rs): `compare_snapshots`, `present_comparison`,
`read_metric_values`; [Inspect.lua](src/Ext/Engine/Inspect.lua): `Values`.

### 2. Carry per-state constraint semantics through trade and structured outputs

The planner now exposes per-state checks and caller-selected `all`/`average`/`any` aggregation.
`Trade.Simulate` still calls `Planner.ConstraintCheck` once on averaged output and ignores
`constraintAggregation`.

Reproduction with [witch61.xml](spec/System/fixtures/Engine/witch61.xml): set `conditionFullLife` uptime
to 50%, then simulate a Gold Ring with `+1000 to maximum Life while on Full Life`, `stat: "Life"`,
`constraints: {"minLife": 1500}`. Life is 1172/2172 in the two states, averaging 1672; the listing
currently returns `ok: true` with no failed-state diagnostic. Passing `constraintAggregation: "all"`
does not change that result.

- Reuse the planner's state checks and aggregation contract in listing simulation and other tools
  that advertise constraints. Keep weighted objective values separate from constraint satisfaction.
- Audit `Combat.AverageOutputs`: it recursively averages every numeric field and combines tables by
  key/index. Average measurements, preserve identifiers/categorical metadata, and match changing
  skill/companion rows by identity rather than accidentally averaging different rows.
- Expose per-state values/failures when aggregation would hide a relevant loss. Document whether a
  returned quantity is configured, averaged, minimum or otherwise aggregated.

Done when: the example fails under `all`, passes under explicit `average`, and structured-output
regressions cover identifiers, missing rows and nonnumeric state changes.

Start in [Trade.lua](src/Ext/Engine/Trade.lua), [Planner.lua](src/Ext/Engine/Planner.lua),
[Combat.lua](src/Ext/Engine/Combat.lua), and the `simulate_listings` schema in `assistant.rs`.

### 3. Finish apply/rollback history guarantees

`apply_changes` now holds one session lock and tracks journal cursor deltas. A bounded cursor is not
an edit identity: after 105 alternating `config.set` operations on `conditionFullLife`,
`journal.state` reports cursor/length 100; another real edit leaves both at 100. The current delta
calculation records zero new undo steps, so a later failure cannot roll that edit back correctly.

- Track changes across journal eviction, folding and reset. Preserve preexisting undo and redo
  histories when an apply transaction fails; undoing newly applied edits alone does not restore a
  redo branch destroyed by those edits.
- Restore accepted changes outside ordinary undo, including active sets, settings and setup metadata
  where applicable. When `rollbackOnError` is requested, determine unsupported restoration before
  mutating; reporting irreversible partial changes afterward does not satisfy rollback.
- Keep the atomic staleness check and broadcast editing behavior. Verify both visible state and
  subsequent undo/redo behavior, including the other pool engines.

Done when: real-engine regressions cover a full journal, existing redo history, mixed edits,
journal-resetting operations and a mid-transaction semantic failure without losing prior work.

Start in [assistant.rs](app/src-tauri/src/assistant.rs): `apply_changes`;
[Journal.lua](src/Ext/Engine/Journal.lua), [session.rs](app/src-tauri/src/session.rs).

### 4. Keep experiment baselines recoverable independently of snapshot lifetime

Snapshot-backed experiments omit baseline XML, while `release_snapshot` removes the snapshot without
checking dependencies. Releasing it can make a retained experiment unreproducible. Parts-derived
baselines also carry their parent snapshot ID, and `baseline_record` omits their XML because that ID
is present, even though the derived baseline differs from its parent.

- Retain the exact evaluated baseline, including parts-derived changes, or retain an immutable
  recoverable dependency. Snapshot release must preserve referenced data or explain the dependency
  before removal.
- Distinguish parentage from baseline identity in retrieval, staleness checks and application.
  Retain enough target state or immutable references to reproduce snapshot comparisons too.
- Preserve existing records through a backward-compatible storage migration if needed.

Done when: an experiment remains reproducible after parent snapshot release, and a parts-derived
experiment resolves and validates against its actual derived baseline.

Start in [assistant_state.rs](app/src-tauri/src/assistant_state.rs), and `resolve_baseline`,
`baseline_record`, `get_experiment`, `apply_changes` in `assistant.rs`.

### 5. Finish budget, cost-distribution and item-status correctness

- **Unknown cost:** `craft.routes` with a budget but no prices returns `costKnown: false` alongside
  `withinBudget: false`. Return unknown affordability, distinct from a proven over-budget route.
- **Currency:** listing simulation compares numeric asking prices directly with a numeric budget;
  crafting plans accept untyped scalar prices. Carry currency and observed conversion provenance
  through trade, crafting, ranking and acquisition costs. Never compare or sum incompatible amounts
  as though they shared a unit. Reuse existing observed-rate pricing.
- **Input validity:** validate finite, nonnegative costs/prices as well as budgets. Route pruning
  assumes nonnegative costs, but `stepCost` currently accepts a negative explicit cost.
- **Truncation:** graph `remainingProbability` sums omitted mass from different action distributions.
  A one-step Fur Plate graph (`maxStates: 5`, `maxOutcomes: 1`, `maxRuneChoices: 1`) returned 1.968966.
  Scope mass to its state/action distribution and expose route/plan bounds separately. Keep
  percentile denominators and conditional/unconditional interpretations explicit after truncation.
- **Repeated attempts:** budget-limited attempts currently use `floor(budget / meanAttemptCost)`.
  This is insufficient for variable costs, resets, consumed bases and stopping rules. Model the spend
  distribution or expose a structured approximation. Separate eventual target probability from
  probability of reaching it within budget, especially when costs are unknown.
- **Item status:** `inspectItem` marks uncertain affix identities as structurally invalid and derives
  `reachable` largely from capacity/flags without a starting state. Represent uncertainty separately
  from proven illegality. Reachability needs supported transitions from a stated initial state;
  owning an already-corrupted/fractured item differs from modifying it.

Done when: hand-checkable small models verify affordability, probability bounds and spend percentiles;
mixed currencies, unknown/zero prices, truncation and ambiguous item states have unambiguous fields
across retained crafting, listing and supplied-package evaluation tools.

Start in [Crafting.lua](src/Ext/Engine/Crafting.lua): `inspectItem`, `priceFor`, `stepCost`, `Plan`,
`Routes`; [Trade.lua](src/Ext/Engine/Trade.lua), [Market.lua](src/Ext/Engine/Market.lua).

### 6. Complete usable live market adapters

The live transport parses rate headers and limits individual fetch loops, but creates a new client
per call without shared rate-limit state. Search, fetch and concurrent requests can ignore each
other's observed limits. HTTP failures become strings rather than structured retry information.
The transport also has no credential/header input despite documentation referring to credentials.

- Coordinate observed rate limits across requests, including search followed by fetch; surface
  status, retry timing, partial results and resumable pagination structurally.
- Implement supported source/authentication adapters where needed, using existing account facilities
  where applicable. Keep credentials out of saved experiments and diagnostic output.
- Provide a verified league-aware price-source adapter, not merely a generic JSON URL. Preserve
  original observation times, freshness, source, currency conversions and unavailable prices.
- Keep pasted/cached transport usable offline and importer formats separate from calculations.

Done when: provider fixtures and a local HTTP server exercise actual response shapes, authentication,
pagination, rate exhaustion across separate/concurrent calls and offline use.

Start in [market.rs](app/src-tauri/src/market.rs), [Market.lua](src/Ext/Engine/Market.lua),
[Trade.lua](src/Ext/Engine/Trade.lua).

### 7. Make contracts discoverable and access consistent across clients

- Replace `commandSchemas` request strings/ellipses with machine-readable argument contracts.
  Describe nested operations, candidates, crafting actions, prices, metrics and scenario inputs with
  types, supported options and examples for retained tools; expose unsupported combinations before
  expensive work. Remove cancelled tools from discovery instead of documenting them as future work.
- Keep MCP schemas, engine discovery and actual handlers aligned using existing contract patterns.
  An object-shaped schema and successful dispatch alone do not verify advertised semantics.
- Make CLI access to Rust-owned market/workspace services concrete through a shared service/client
  boundary. `pob-engine ask` currently exposes Lua commands, not those services. Avoid duplicating
  calculations or provider adapters in each client.
- Update the Assistant pane to describe the actual capabilities. Its POST example lacks the required
  `Content-Type: application/json`. Correct related examples and overbroad claims, including calling
  synthetic spawn-weight additions verified currency operations.

Done when: a client can discover and execute representative nested requests without reading Lua,
documented HTTP examples work, and supported UI/CLI/MCP paths share the same semantics.

Start in [Inspect.lua](src/Ext/Engine/Inspect.lua): `COMMAND_INFO`; `tool_definitions` in
[assistant.rs](app/src-tauri/src/assistant.rs), [Planner.tsx](app/src/panels/Planner.tsx),
[main.rs](app/engine/src/main.rs), [app/README.md](app/README.md).

### 8. Interrupt expensive work and improve repeated experimentation

Cancellation/timeouts are checked between operations and alternatives, not inside long Lua searches.
`evaluate_many` reloads the baseline serially in one scratch engine.

- Make expensive searches/rankings interruptible with useful partial results and explicit coverage.
  A cancelled scratch calculation must leave the open build and the next experiment intact.
- Support optional independent workers through the existing pool, with caller-controlled resource
  bounds. Reuse exact calculations when complete build/settings state and executing artifacts match;
  invalidate reuse when relevant state or revisions change.
- Measure representative repeated evaluations before/after. Keep workers/memory on demand and retain
  idle cleanup; do not add continuous background exploration.

Done when: a long single operation can be cancelled promptly, its successor succeeds, and measured
reuse/concurrency preserves serial results and isolation within explicit resource limits.

Start in `WorkControl`, `evaluate_many_on_engine` in [assistant.rs](app/src-tauri/src/assistant.rs),
[session.rs](app/src-tauri/src/session.rs), [app/engine](app/engine), and long-running Lua handlers.

## Remaining calculation capabilities

### 9. Verified crafting operations and outcome calculations

Extend deterministic quality/rune edits and the synthetic affix model into a patch-specific crafting
model. Start from the existing action catalogue; verify which named currencies and special systems
actually exist and how they work in the supported game version. Do not infer rules from Path of
Exile 1 or treat PoB spawn weights as proof of in-game probabilities.

- Implement verified eligibility, material consumption, effects and actual roll distributions.
  Include special item states/interactions with versioned evidence. Retain hypothetical operations
  as independently callable experiments with their limits explicit.
- Given a supplied item and action, return legal transitions, resulting states, probabilities,
  consumed materials and costs. Let the agent inspect outcomes, choose subsequent actions and
  reconcile observed item text with predicted states.
- Evaluate caller-supplied action sequences where useful, with correct reset/base costs and
  budget/spend statistics. The agent chooses targets, strategies, branching decisions and stopping
  rules; a new strategy-search engine or conditional-plan language is not required.
- Enumerate small outcome spaces exactly and sample larger ones reproducibly. Expose rule coverage,
  omitted outcomes, sampling error and unverified assumptions separately.

Done when: evidenced operations have independent regressions, small outcome/cost distributions agree
with hand enumeration, and supplied actions can be evaluated without mutating the open build.
Unsupported catalogue entries remain named with the exact missing evidence rather than claimed done.

Start in [Crafting.lua](src/Ext/Engine/Crafting.lua), [Craft.lua](src/Ext/Engine/Craft.lua),
[TestEngineCrafting_spec.lua](spec/System/TestEngineCrafting_spec.lua).

### 10. Evaluate complete supplied replacements and coordinated changes

Let the agent supply full items and combinations of item/tree/gem/config changes. Tools must make
those combinations cheap to test, check legality/requirements and preserve exactly what was tested.

- Account for base/level restrictions, affix capacity, lost current stats, attributes, resistances
  and resources when evaluating complete replacements and multi-part changes.
- Accept supplied/fetched listings, owned items and outputs of supported crafting operations through
  the same evaluation primitives. Calculate total costs using known prices and observed conversions;
  report unknown costs and availability honestly.
- Return replayable operations or immutable result references so a supplied package can be
  independently evaluated, compared and applied without reconstructing item text or node paths.
- Remove automatic target/replacement/repair recommendation wrappers introduced for the earlier
  requirement while retaining reusable parsing, legality, evaluation and pricing helpers.

Done when: an agent-supplied replacement plus a repair change is evaluated together, and its full
result/budget agree when replayed. Candidate generation and choosing repairs stay with the agent.

Start in [Analysis.lua](src/Ext/Engine/Analysis.lua), [Parts.lua](src/Ext/Engine/Parts.lua), and the
existing crafting, trade and isolated evaluation commands.

### 11. Evaluate combos and rotations accurately

Keep this capability. The agent chooses a combo/rotation; tools calculate how its actions interact
over time. The current encounter tool assembles an explicitly approximate timeline from sustained
outputs and caller timings; overlapping actions can be summed without checking executability.

- Evaluate supplied actions with supported action timing, cooldowns/charges, trigger order,
  resource use/recovery, ramp-up and buff/debuff dependencies.
- Account for interactions between actions rather than simply adding sustained DPS values.
  Expose time-resolved damage, resource availability and failed/unavailable actions where supported.
- Validate game rules against versioned evidence and reuse PoB calculations for each relevant state.
  Expose validated rules, caller assumptions and unsupported interactions separately. Preserve
  approximate evaluation when requested, with its limits explicit.

Relevant examples include Sunder, heavy stun, Anchor Drop, Glory, Hammer of the Gods, Chariot and
Squire when present in the supplied build and supported game version. The agent supplies what to
compare; the application does not need to discover or recommend rotations automatically.

Done when: small timelines verify action occupancy, cooldowns, triggers and resource use; at least
one supported multi-action interaction differs correctly from adding independent outputs, with
reproducible game/upstream evidence. Unsupported mechanics must not silently produce validated results.

Start in [Analysis.lua](src/Ext/Engine/Analysis.lua): `Encounter`, and the corresponding upstream
skill/calculation code. Keep game rules in Lua.

### 12. Identify executing engine and data accurately

Runtime checkout revision/dirty fields now exist, but a commit plus dirty filenames does not identify
the modified contents that ran. Two different edits can have identical provenance. The Lua Git
helper uses POSIX shell quoting/redirection, and missing Git information currently reports
`dirty: false`; portability and unknown provenance need explicit handling.

- Identify the executing Lua/data and host artifacts, including dirty contents, with portable
  provenance tied to the engine lifecycle. Keep baseline provenance separate from recalculation.
- Distinguish unavailable provenance from a clean checkout, including packaged builds and Windows.
- Use that identity when reusing results so changes to relevant source/data invalidate cached values.
  A checkout/build runner for alternate revisions and an archive of historical artifacts are not
  required; the agent can orchestrate separate revisions using ordinary development tools if needed.

Done when: different dirty source contents produce different execution identities, unavailable Git
and packaged builds report uncertainty accurately, and provenance works on supported platforms.

Start in [Inspect.lua](src/Ext/Engine/Inspect.lua), [build.rs](app/src-tauri/build.rs), and existing
Rust engine/provenance code. Keep this limited to identifying what actually ran.

## Execution and completion

Implement and validate behavior, not just tool names, response metadata or dispatch stubs. Extend
existing helpers/contracts; avoid another parallel tool framework. For evidence-dependent features,
research the supported patch's rules and record sources with regression fixtures. If a rule/source
really cannot be verified or accessed, leave that specific subtask in this file with the exact blocker
and required input; continue independent work rather than inventing rules or stopping the backlog.

Use focused observable regressions. The fixture
[witch61.xml](spec/System/fixtures/Engine/witch61.xml) and existing `TestEngine*` specs provide a start.
Calculation changes need actual/expected values and game/upstream evidence per `AGENTS.md`.
Apply/save changes need real-engine history and upstream-compatible round-trip checks. Update
[app/README.md](app/README.md) with behavior and actual limits as each feature lands.

Run relevant checks from `AGENTS.md`; run Lua Docker specs one container at a time. Any UI changes
required by cleanup need the prescribed real-window checks. Remove completed requirements from this
file and leave only unfinished work with accurate limits. Report implementation, tests and remaining
concrete blockers.

Earlier review evidence: source inspection and isolated `pob-engine ask` probes against the
current Lua tree; `cargo test -p path-of-slop real_engine_ -- --test-threads=1` passed all four selected
tests. This review did not rerun or certify the full Lua/Rust/frontend suites.
