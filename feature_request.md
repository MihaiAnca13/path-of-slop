# Agentic build tools — final status

Reviewed on December 22, 2026. The authorized scope from the handoff is complete; this file now records what
was implemented and the remaining concrete blockers/limits. Completed requirement sections were removed per
the handoff instructions.

## Work completed

- **Correctness and integration:** authoritative `metrics.values` snapshot comparison/presentation round trips;
  per-state constraints with caller-selected `all`/`average`/`any` aggregation in planner and trade simulation;
  transactional `apply_changes` with journal checkpoints preserving undo and redo history; recoverable
  experiment baselines/targets and dependency-safe snapshot release; budget/currency/observed-conversion/
  input-validation/truncation/spend-distribution/item-status fixes; live market rate-limit coordination,
  structured retry/partial pagination, credential redaction and league-aware poe.ninja adapter with offline
  pasted/cached transport.
- **Contracts and clients:** machine-readable engine command schemas/response contracts, aligned MCP tool
  schemas and handlers, corrected Assistant pane HTTP examples (`Content-Type: application/json`), and
  `pob-engine tool` MCP CLI client (`--url`/`PATH_OF_SLOP_ASSISTANT_URL`, `--list`, `--json`) sharing the
  running assistant service semantics.
- **Experiments and work control:** cooperative cancellation/timeouts inside long Lua searches with partial
  results and explicit coverage, bounded `evaluate_many` workers on demand, and a bounded provenance-keyed
  evaluation cache invalidated by state/operation/output/artifact changes.
- **Crafting:** verified deterministic quality target edits, rune socketing and Anoint (TreeData `1_0` recipes
  consuming mapped non-Ancient distilled emotion items and setting an `Allocates` enchant slot); spawn-weight
  affix model explicitly not verified odds; hypothetical essence experiment; legal transitions, supplied
  action-sequence evaluation, outcome enumeration/sampling, reset/base costs, spend distributions, truncation
  bounds and currency/observed-rate provenance; item uncertainty separate from proven illegality and
  starting-state reachability; text item observation reconciliation separate from predicted changes.
- **Supplied packages:** caller-supplied raw/owned/listing/crafting-outcome items and coordinated
  item/tree/gem/config changes evaluated together with legality/requirements (base/slot, item level, affix
  capacity, attribute/resource checks), `lostStats`/`lostCurrentStats`/`gainedStats`/`statChanges`,
  currency-aware costs/unknown affordability, and replayable `replay` + apply-allowlisted `engineOperations`
  (`analysis.replay`). No automatic candidate/replacement/repair/acquisition planners.
- **Combo/rotation evaluation:** `Analysis.Encounter` keeps approximate `timeline`/`totals` separate from
  `executableTimeline`/`executableTotals`/`failedActions`/`triggerEvents`/`heavyStun`/`glory`/`execution`.
  Validates occupancy, cooldowns/`storedUses` charges, resource use/recovery, trigger order and Anchor Drop
  rarity, heavy-stun buildup from PoB `HeavyStunBuildupAvg`/`EnemyStunDuration`, conditional damage
  recalculated with `conditionEnemyHeavyStunned`, and Glory requirements/generation from cited skill constants
  and Monster Power. Failed actions are excluded from executable results; validated rules, caller assumptions
  and unsupported interactions remain separate.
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

- Rust: `cargo test -p path-of-slop -- --test-threads=1` — **143 passed, 1 ignored**; `cargo test -p pob-engine` — passed.
- Frontend: `npm run build` and `npm test` — **60 passed**.
- Lua in Docker (one container at a time): Analysis/Crafting/Craft/Work — **77 passed**;
  Inspect/Planner/ToolDispatch/TradeTools/Knowledge/Uptime — **67 passed**; **0 failures**.

## Remaining concrete blockers and limits

These are evidence/platform limits, not unimplemented retained requirements; unsupported cases stay named
rather than guessed.

- **Verified crafting currency/special rules absent from repo data:**
  - Transmute, Alter, Augment, Regal, Exalt, Chaos, Annul: eligibility, consumption, effects and exact
    odds/roll distributions are not in repo data; spawn weights are not game odds. Required input: verified
    patch-specific currency rules or in-game evidence/fixtures.
  - Desecrate: pools/source exist but currency/source identity, eligibility/rarity rules, consumption,
    replacement/limit behavior and odds are absent.
  - Fracture: fractured flags exist but eligibility, selected-modifier rules/odds, consumption and
    success/failure outcomes are absent.
  - Sanctify: sanctified flag exists but source/currency, eligibility, effects, roll/quality rules and
    consumption are absent.
  - Corrupt: corrupted flag and `ModCorrupted.lua` exist but `CorruptDisplayItem` is a PoE 1 placeholder;
    1.0 corruption outcomes, state interactions and consumption are absent.
  - Runeforge: base mappings/stats exist but Verisium/Alloy cost/consumption, eligibility, item-level rules,
    variant selection and existing mod/quality handling are absent.
  - Liquid-emotion jewel enchanting: mappings/`radiusJewel` exist but jewel eligibility,
    application/replacement/capacity rules, consumption/tier rules and roll distributions are absent.
  - Catalyst quality and Artificer's Orb socket: scaling/socket-limit data exists but currency increments,
    caps, eligibility, consumption and replacement rules are absent.
  - Essence remains a hypothetical experiment; add-affix probabilities remain a spawn-weight model; quality
    currency increments/quantity rules remain unmodeled. Spend DP truncates at `maxSpendStates`/attempt caps
    and reports tail mass separately.
- **Market:** OAuth token refresh/rotation is not implemented (saved login can be read, expired tokens return
  authentication errors); rate-limit coordination is in-process only and resets on restart; `verifyLeague`
  defaults false; orderbook depth is unavailable from the adapter; legacy currencyoverview feeds are not
  specially adapted (generic `sourceUrl` remains available).
- **Combo/rotation limits:** heavy-stun buildup decay/poise recovery, multi-target tracking and simultaneous
  trigger ordering beyond supplied action order are unsupported; full Game Glory pool cap and unlisted Glory
  accrual triggers are unsupported beyond cited constants/overrides; Chariot travel/collision/banner placement
  and Squire automatic AI scheduling are unsupported (Squire is evaluated only when explicitly referenced);
  enemy AI/movement, general stuns/CC, stacking, boss phases and mitigated incoming hits are not simulated.
  Unsupported mechanics and caller multipliers stay explicitly unvalidated.
- **Provenance/platform:** missing Git, packaged builds and unreadable host artifacts report unknown rather
  than clean; Windows-specific command quoting/fallback paths are implemented and unit/fallback tested, but
  an actual Windows host was not available in this environment.
- **CLI:** `pob-engine tool` requires the running assistant server; there is no direct offline
  workspace/market CLI path. `pob-engine ask` remains the Lua-engine request tool.
