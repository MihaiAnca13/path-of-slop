# Agentic build tools — remaining gaps

These are the remaining evidence/platform gaps that cannot be solved from the current repo/PoB data or local
environment without guessing or inventing rules. Unsupported cases stay named rather than guessed.

## Crafting

- **Corruption**: the corrupted flag, `ModCorrupted.lua` pools and `CorruptedModWeights.lua` whitelist/blacklist
  exist, but `CorruptDisplayItem` is a PoE 1 placeholder and 1.0 corruption eligibility, outcomes, item-state
  interactions and consumption rules are absent. Needs verified patch-specific corruption rules or in-game
  evidence/fixtures.
- **Exact game odds and roll distributions**: Transmute/Alter/Augment/Regal/Exalt/Chaos/Annul, Fracture, Sanctify,
  Desecrate, distilled-emotion jewel enchanting and add-affix outcomes use cited game text/repo-data rules but
  spawn-weight or uniform model odds, not verified in-game odds or roll distributions.
- **Desecration material identity/cost/odds**: `CurrencyNames.lua` has AbyssalBenchTicket* material names, but no
  repo mapping to desecration material, cost, quantity or odds.
- **Runeforging costs/rules**: unique base-variant mappings are in repo data, but exact Verisium/Alloy cost and
  consumption tables and non-unique/state eligibility rules are absent.
- **Catalyst/Artificer limits**: jewellery/jewel catalyst currency names and base socket limits are in repo data,
  but catalyst increment/quantity/caps beyond viewer defaults and Artificer special base exceptions/consumption
  beyond one orb are not.
- **Essence rules**: essence remains a hypothetical experiment; rarity transition, replacement/removal, crafted
  modifier limit and consumption rules are not in repo data.
- **Currency quality increments/quantity rules**: quality currency increment outcomes and consumed quantity are not
  modeled from repo data.

## Combat / rotation

- **Full Glory pool cap**: no max-Glory constant is established by repo or PoB data, so it remains caller-supplied.
  Quality-derived retain-40%/not-consume chances are applied as deterministic expected cost, not random rolls.
- **Chariot geometry/banner recalculation**: obstacle geometry/damage path is absent from MountedChargePlayer data,
  and PoB calculation modules do not consume `mounted_charge_banner_*` stats, so banner aura effects cannot be
  recalculated through PoB; duration/radius/grants are reported as unapplied metadata.
- **Squire AI/revive timing**: equipment/item-set hooks, socketed skills, minion output and MinionRevivalSpeed are
  available, but companion AI decisions, positioning and revive event timing are not defined by repo data.
- **Incoming hit avoidance rolls**: PoB exposes evasion/block/deflect/dodge chances, but applying them requires a
  roll outcome or an explicit expected-value/sampling policy; they remain reported as unsampled chances and are
  not applied.
- **General combat modeling**: enemy AI/movement/distance, general stuns/CC, buff/debuff stacking, boss phases and
  untyped incoming-hit mitigation are not data-driven models in the repo.

## Market

- Provider feeds without an order book cannot report depth; depth stays unknown/null and reflects fetched listings
  only where available.

## CLI

- Open-build inspection/mutation and write tools, experiment/compare operations against the open build, character
  login/pull, market calls needing the open build and full assistant tool-schema discovery still require the running
  app's local HTTP/MCP endpoint. Offline snapshot-backed read-only tools and `pob-engine ask` cover stored snapshots
  and arbitrary build XML.
