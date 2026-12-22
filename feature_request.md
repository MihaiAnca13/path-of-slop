# Agentic build tools — final status

Reviewed on December 22, 2026. The authorized scope from the handoff is complete; this file now records what
was implemented and the remaining concrete blockers/limits. Completed requirement sections were removed per
the handoff instructions.

## Work completed

- **Correctness and integration:** authoritative `metrics.values` snapshot comparison/presentation round trips;
  per-state constraints with caller-selected `all`/`average`/`any` aggregation in planner, trade simulation and
  analysis search/replay (enforced per state, not only on the weighted average); transactional `apply_changes`
  with journal checkpoints preserving undo and redo history; recoverable experiment baselines/targets and
  dependency-safe snapshot release; budget/currency/observed-conversion/input-validation/truncation/
  spend-distribution/item-status fixes; live market rate-limit coordination persisted across restarts,
  structured retry/partial pagination, credential redaction, saved-login OAuth refresh/rotation back to
  Settings.xml, league-aware poe.ninja adapter with active-league verification by default, legacy
  currencyoverview/itemoverview adaptation, observed orderbook depth on fetched listings, and offline
  pasted/cached transport. Workspace/market/provenance logic lives in the shared `pob-tools` crate so the
  `pob-engine tool --offline` CLI can run workspace and market tools without the app server.
- **Contracts and clients:** machine-readable engine command schemas/response contracts, aligned MCP tool
  schemas and handlers, corrected Assistant pane HTTP examples (`Content-Type: application/json`), compact
  capability discovery by default (`get_capabilities`/engine `capabilities` omit full schemas; `get_schema`
  and engine `schema.get` retrieve individual schemas on demand), and `pob-engine tool` MCP CLI client
  (`--url`/`PATH_OF_SLOP_ASSISTANT_URL`, `--offline`, `--list`, `--json`) sharing the running assistant service
  semantics or running workspace/market tools directly against the workspace file.
- **Experiments and work control:** cooperative cancellation/timeouts inside long Lua searches with partial
  results and explicit coverage, bounded `evaluate_many` workers on demand, and a bounded provenance-keyed
  evaluation cache invalidated by state/operation/output/artifact changes.
- **Crafting:** verified deterministic quality target edits, rune socketing, Anoint (TreeData `1_0` recipes
  consuming mapped non-Ancient distilled emotion items and setting an `Allocates` enchant slot),
  catalyst/socket property edits and unique runeforging base transforms from repo data; basic currency orbs
  (transmute, alter, augment, regal, exalt, chaos, annul), fracture, sanctify, desecration, distilled-emotion
  jewel enchanting and spawn-weight add-affix outcomes modeled from cited game item text/repo data with
  spawn-weight or uniform model odds (explicitly not verified in-game odds); hypothetical essence experiment;
  corruption remains unsupported with its missing evidence; legal transitions, supplied action-sequence
  evaluation, outcome enumeration/sampling, reset/base costs, spend distributions, truncation bounds and
  currency/observed-rate provenance; lightweight caller-driven route quotes (`craft.quote` /
  `quote_crafting_route`) validate supplied steps, price bases/currencies/omens/materials, report one-attempt and
  specified-attempt total costs, compare total cost with a supplied buy price only when comparable (otherwise
  `comparable=false`, `cheaper=null` with reasons), and evaluate supplied outcome items through PoB with
  values/deltas/status; they report no success probabilities, expected cost per success, percentiles, spend
  distributions or expected-success estimates, keep unknown prices/quantities unknown, and state that N attempts
  cost N attempts and guarantee no outcome; item uncertainty separate from proven illegality and starting-state
  reachability; text item observation reconciliation separate from predicted changes.
- **Supplied packages:** caller-supplied raw/owned/listing/crafting-outcome items and coordinated
  item/tree/gem/config changes evaluated together with legality/requirements (base/slot, item level, affix
  capacity, attribute/resource checks), `lostStats`/`lostCurrentStats`/`gainedStats`/`statChanges`,
  currency-aware costs/unknown affordability, and replayable `replay` + apply-allowlisted `engineOperations`
  (`analysis.replay`). No automatic candidate/replacement/repair/acquisition planners.
- **Combo/rotation evaluation:** `Analysis.Encounter` keeps approximate `timeline`/`totals` separate from
  `executableTimeline`/`executableTotals`/`failedActions`/`triggerEvents`/`heavyStun`/`glory`/`execution`.
  Validates occupancy and rejects overlapping active/sustained action windows (`action_overlap`), charges
  discrete single-cast/hit mana/life costs upfront instead of spreading them across the action window,
  checks cooldowns/`storedUses` charges, resource use/recovery, trigger order with deterministic
  `triggerPriority`/index tie-break and Anchor Drop rarity, per-target heavy-stun buildup/decay from PoB
  `HeavyStunBuildupAvg`/`EnemyStunDuration` and Misc.lua poise constants, conditional damage recalculated with
  `conditionEnemyHeavyStunned`, Glory requirements/generation from all cited skill-data constants and caller
  events with Monster Power, Chariot travel/collision/banner events, optional caller-scheduled Squire actions,
  and typed incoming hits mitigated through PoB `CalcDefence.takenHitFromDamage`. Failed actions are excluded
  from executable results; validated rules, caller assumptions and unsupported interactions remain separate.
- **Provenance:** executing engine/game/data versions, Lua checkout revision, dirty status/files with
  content/diff/artifact digests, host executable manifest/digest, unknown never reported as clean, baseline
  identity separate from recalculation, portable Git command quoting/redirection and disk-file fallback.
- **Removed per scope correction:** screenshot OCR/media extraction and fixture, recorded-play observation
  comparison, application-authored mechanic explanation/upstream research layers, automatic
  replacement/repair/acquisition planners, conditional crafting plan language/policy search, remote build
  collection adapters/packages, generalized correlated uncertainty/scenario modeling, automatic
  alternate-engine checkout/execution, the dedicated Workspace/branch-browser UI and its Tauri commands, plus
  their tool registrations, schemas, tests and documentation.

## Checks

- Rust: `cargo test -p path-of-slop -- --test-threads=1` — **105 passed, 1 ignored**; `cargo test -p pob-engine -p pob-tools -- --test-threads=1` — **59 passed**; `cargo check --workspace --all-targets` — passed.
- Frontend: `npm run build` and `npm test` — **60 passed**.
- Lua in Docker (one container at a time): Analysis/Crafting/Inspect/Craft/Work/Planner/ToolDispatch/TradeTools/
  Knowledge/Uptime — **156 passed, 0 failures** (plus focused lightweight-quote omen-pricing test).

## Remaining concrete blockers and limits

These are evidence/platform limits, not unimplemented retained requirements; unsupported cases stay named
rather than guessed.

- **Crafting evidence/model limits:**
  - Corrupt remains unsupported: the corrupted flag and `ModCorrupted.lua` exist, but `CorruptDisplayItem` is a
    PoE 1 placeholder and 1.0 corruption outcome/state/consumption rules are absent. Required input: verified
    patch-specific corruption rules or in-game evidence/fixtures.
  - Transmute/Alter/Augment/Regal/Exalt/Chaos/Annul, Fracture, Sanctify, Desecrate and distilled-emotion jewel
    enchanting have cited game item text/repo-data effects and eligibility, but their exact in-game odds, roll
    distributions and some material costs/selection rules are modeled or unknown, not verified. Desecration
    material identity/cost/odds and runeforge exact Verisium/Alloy cost tables are absent from repo data.
  - Runeforging base-variant transformation is verified from repo data, but exact cost/consumption and
    non-unique/state eligibility rules are not; catalyst quality increment/quantity/caps and Artificer's Orb
    exact limits beyond repo socket-limit data remain partially modeled.
  - Essence remains a hypothetical experiment; add-affix probabilities remain a spawn-weight model; currency
    quality increments/quantity rules remain unmodeled. Spend DP truncates at `maxSpendStates`/attempt caps and
    reports tail mass separately. Lightweight quotes (`craft.quote`) intentionally omit success probabilities,
    expected cost per success, percentiles, spend distributions and expected-success estimates; unknown prices
    and unknown material quantities stay unknown, and N priced attempts guarantee no outcome.
- **Market:** Saved-login OAuth refresh/rotation is best-effort (a missing refresh token or unwritable
  Settings.xml returns authentication errors and keeps diagnostics redacted). Rate-limit state persists to a
  shared file across restarts, but live in-flight coordination remains process-local. Provider feeds without an
  order book report depth as unknown/null; orderbook depth reflects fetched listings only. `verifyLeague`
  defaults true and can be disabled by callers; legacy currencyoverview/itemoverview feeds are adapted.
- **Combo/rotation limits:** Full Game Glory pool cap/retain chances, Chariot obstacle geometry/banner aura
  recalculation, Squire AI/revive/equipment derivation, enemy AI/movement, general stuns/CC, buff/debuff
  stacking, boss phases and untyped/evasion/block roll incoming hits are not simulated. Caller-supplied
  multipliers/assumptions and unsupported mechanics stay explicitly unvalidated.
- **Provenance/platform:** missing Git, packaged builds and unreadable host artifacts report unknown rather
  than clean; Windows-specific command quoting/fallback paths are implemented and unit/fallback tested, but
  an actual Windows host was not available in this environment.
- **CLI:** `pob-engine tool --offline` runs workspace inspection/release and market/owned-resource tools
  directly against the workspace file, but engine-backed tools and comparison recalculation still require the
  running app's local HTTP/MCP endpoint. `pob-engine ask` remains the Lua-engine request tool.
