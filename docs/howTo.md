# How to find where to change things

Start here when you need to add or fix a calculation, a gem, an item modifier or an engine command.
This file is a signpost, not a full reference.

If you spent a long time on something that should have been straightforward and the answer is not here, add
the generic lesson. Keep this file about how the repository works, not about one build or one character.

## First stops

- `AGENTS.md` — project rules, taste and the checks to run.
- `app/README.md` — how the app, the assistant and the engine pool work, and how to test them.
- `docs/rundown.md` — what the main PoB Lua modules are for.
- `docs/addingMods.md`, `docs/modSyntax.md` — how item text becomes PoB modifiers.
- `docs/addingSkills.md`, `docs/calcOffence.md` — skill data and the offence calculation.
- `docs/updatingUniques.md` — how unique item data is generated and updated.
- `src/Ext/Fixes/Fixes.lua` — the fork's calculation and data patches and where upstream calls them.
- `src/Ext/Fixes/Skills1_0/README.md` — how the fork's 1.0 skill fixes are written and tested.
- `spec/System/TestSlopFix*_spec.lua` — regression tests for fork fixes. A fix belongs with a test that fails without it.

For broad "where is this handled?" questions, use the code graph first if `graphify-out/` exists.

## Find the code from a game name or stat

Search for the most unusual exact identifier, not a general word like "shock" or "damage".

- **Skill text or stat:** start in `src/Data/Skills/`. Each skill has `description`, `stats`, `constantStats`,
  `statMap`, `levels` and `statSets`. Search its internal stat key (for example a `*_maybe_mechanical_key`) across
  `src/Data/SkillStatMap.lua`, `src/Ext/Fixes/` and `src/Modules/`. The data tables are generated from upstream;
  patch them after loading in `src/Ext/Fixes/`, don't hand-edit generated data.
- **Gem:** `src/Data/Gems.lua` maps a gem id to its `grantedEffectId`, tags, attribute requirement and tier.
  `src/Modules/Data.lua` connects gems to skills and additional granted effects.
- **Item modifier:** read `docs/addingMods.md` and `docs/modSyntax.md`. The parser is
  `src/Modules/ModParser.lua`; fork additions are in `src/Ext/Fixes/ModParser1_0.lua`, `ModCacheLines.lua` and
  `ModCacheExtra.lua`. `src/Data/ModCache.lua` is generated — patch it after loading, don't edit it by hand.
- **Configuration option:** `src/Modules/ConfigOptions.lua`; fork options are in
  `src/Ext/Fixes/ConfigOptions1_0.lua` and `src/Ext/Fixes/Skills1_0/SupportsConfig.lua`.
- **Calculation result:** `src/Modules/CalcSetup.lua` builds the modifiers and active skills;
  `CalcActiveSkill.lua` builds a skill's modifiers; `CalcPerform.lua` runs the passes (defence, offence, triggers);
  `CalcOffence.lua`, `CalcDefence.lua` and `CalcTriggers.lua` contain the formulas; `Calcs.lua` combines skills
  and Full DPS; `CalcSections.lua` declares how outputs are displayed.
- **Engine or window command:** the Lua command contract is `src/Ext/Engine/Engine.lua`, its response shapes are in
  `src/Ext/Engine/Sheet.lua` and `src/Ext/Engine/Checks.lua`, and the clients are `app/engine/`, `app/src-tauri/` and
  `app/src/`. Change the contract and its callers together. `app/README.md` lists the commands and tests.

## Common flow: a support gem that grants its own triggered skill

These supports are not normal active gems. Their damage is easy to miss if you only read the main attack.

1. `src/Data/Gems.lua` lists `additionalGrantedEffectId1`, `2`, ... and `Data.lua` builds
   `gem.grantedEffectList` and `gem.additionalGrantedEffects`.
2. `CalcSetup.lua` creates an active skill for each non-support granted effect in the socket group.
   When a support has attack and spell versions, `supportContext` keeps the one matching the supported skill.
3. `CalcActiveSkill.lua` makes a support-granted skill inherit the level of the skill the support applies to.
4. `CalcTriggers.lua` has a `configTable` keyed by triggered skill id. `fromSupport = true` limits sources to
   skills supported by the same gem instance; `sourceCond` filters attack/spell sources; `sourceRate`, `comparer`,
   `chanceFromMods`, `allowTriggered` and the other fields cover common trigger conditions. The default handler
   sets `skillData.triggerRate` and the trigger cooldown cap. Without an entry the triggered skill may exist and
   show an average hit while its DPS stays 0.
5. `CalcOffence.lua` turns `skillData.triggered` plus `skillData.triggerRate` into `output.Speed` and DPS.
6. `Calcs.lua` (`calcFullDPS`) counts every active skill in a group when the group's `includeInFullDPS` is ticked,
   including extra granted skills.

## Testing without changing the user's build

- Use a temporary copy of the build XML for experiments; don't save over a user's build unless the task asks.
- The engine accepts batched requests in one process:
  `app/target/debug/pob-engine ask <build.xml> --engines 1 '<json>' '<json>' ...`.
  See the comment at the top of `src/Ext/Engine/Engine.lua` for commands such as `tree.spec`, `skills.setGem`,
  `skills.gem`, `skills.main`, `config.set`, `summary`, `sheet`, `planner.checks`, `save`.
- `tree.spec` switches the tree/item/skill set; read the spec and skill set structure before editing XML by hand.
- To inspect a secondary active skill in a group, check whether the engine already exposes it; if not, add a
  read-only engine test helper rather than hand-editing many temporary XML files.
- Add a focused `spec/System/TestSlopFix*_spec.lua` for the fix and run only the affected specs with the Docker
  `busted --lua=luajit` command in `AGENTS.md`. Do not run the whole suite locally.

## Working efficiently

- After two or three targeted searches, write down the integration point and the files to change. Stop exploring
  once that point is known; only keep looking if a required detail is still unknown.
- Batch independent searches and reads; read the needed section of a file once instead of opening the same file
  in many slices.
- Prefer exact stat ids, module function names and output field names over broad concept searches.
- When you learn a flow the hard way, add the generic map here so the next person does not repeat it.
