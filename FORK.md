# Path of Slop: how the fork is kept

Path of Slop is a fork of [PathOfBuildingCommunity/PathOfBuilding-PoE2](https://github.com/PathOfBuildingCommunity/PathOfBuilding-PoE2),
built by a few friends. This file is about how the fork is kept. For contributors: the front page is
`.github/README.md` (GitHub shows it instead of upstream's `README.md`), the guide `.github/CONTRIBUTING.md`, and
the instructions for coding agents `AGENTS.md`. Upstream's own `README.md` and `CONTRIBUTING.md` stay as
upstream has them, so they never conflict in the nightly merge.

## Branches

- `main`: the working branch, upstream plus this fork's changes. Default branch.
- `dev`: an exact mirror of upstream `dev`. Never commit to it.

## Staying in sync

`.github/workflows/fork-sync.yml` runs nightly (or by hand from the Actions tab):

1. Mirrors upstream `dev` into `dev`.
2. Merges it into a `sync/upstream` branch and runs the tests.
3. If they pass, fast-forwards `main`. If the merge conflicts or the tests fail,
   `main` is left alone and an issue titled "Upstream sync needs attention" is opened.

`main` takes changes only through pull requests with one approval (the ruleset "main: changes come in through
pull requests"), without force pushes or deletion. Repository admins and deploy keys bypass it. The sync pushes
with a deploy key for that reason: its private half is the secret `SYNC_DEPLOY_KEY` (see the top of
`fork-sync.yml`).

The tests run through `fork-tests.yml`, which keeps a short `known_broken` list of upstream's own specs that
fail upstream too. They still run: a failure is a warning, and a pass prints a notice to take the spec off the
list. Only upstream's specs may go on it, never the fork's own (`TestEngine*`, `TestLiveSync*`, `TestSlopFix*`), and the cause
goes in a comment beside the entry.

Manual sync:

```
git fetch upstream
git checkout main
git merge upstream/dev
git push origin main
```

Local remotes: `origin` is this fork, `upstream` is the community repo (fetch only).

## Fork features

- **More of the 1.0 ascendancies' passives read** (#66, `src/Ext/Fixes/ModParser1_0.lua`). Patterns for lines of
  the Assassin's, Infiltrator's and Master at Arms' passives that PoB's mod parser doesn't read yet, and two
  Configuration options they need, "Is the Attack Ambushing?" and "Killstreak:"
  (`src/Ext/Fixes/ConfigOptions1_0.lua`). Each pattern comes out when a nightly merge brings upstream's own for
  the same line; the Knight's went that way with PoB 0.26.0. PoB takes a line from its mod cache before it parses
  it, and since 0.26.0 the cache has upstream's result for the 1.0 tree's lines, so
  `src/Ext/Fixes/ModCacheLines.lua` takes the lines the patterns read out of the cache as it loads (#104).
  Spec: `spec/System/TestSlopAscendancy1_0_spec.lua`.
- **Open the game's build planner files** (`src/Ext/Engine/BuildFile.lua`). A `.build` file opens in the new
  window as one build, with what PoB can't take listed and kept in the notes. Spec:
  `spec/System/TestEngineBuildFile_spec.lua`.
- **Live character sync and build history** (`src/Ext/LiveSync/`). Link a build to a PoE2 character in the
  build's **Live** tab. PoB then polls the character and records a snapshot whenever it changes, with a summary,
  stat deltas, diffs between snapshots and "branch from here". Snapshots are stored in
  `<user data>/LiveSync/characters/`. Design and hook list: `src/Ext/LiveSync/DESIGN.md`.
  Specs: `spec/System/TestLiveSync*_spec.lua`.
- **Engine pool: node power on every core** (`src/Ext/Engine/`, `app/engine/`). Runs one copy of PoB per CPU
  core (at most 8 by default), each working out a share of the passive tree, with upstream's calculation code
  unchanged. About 5 times faster than PoB's own node power on an 8-core PC. It comes as a command-line program, `pob-engine`, and is
  what the new window below runs on; PoB's own window doesn't use it. Usage, design and measurements:
  `app/README.md`. Specs: `spec/System/TestEngineNodePower_spec.lua`, and `cargo test --release` in `app/`.
- **A new window** (`app/src/`, `app/src-tauri/`, `app/gameart/`). A separate program, `path-of-slop.exe`,
  built with Tauri. One window for the build, made of eight panes (PoB's stats, gear, the passive tree, skills, the best
  next nodes, calcs, configuration and a stash of items) laid out side by side to fit the window's width. Panes can be dragged
  into other boxes, share a box as tabs, float, or pop out into windows of their own, and the arrangement is
  saved. The tree is drawn with the game's artwork, with the build's ascendancy in the middle circle. Node
  power (a mark on every node for what it would add, and the best next nodes) is off until asked for with the
  Power button or the `P` key. One engine runs the build; the others start when node power, gem power or
  uptimes are asked for (the work starts at once on the first engine, and the others join it as they come up),
  and stop after 5 minutes without them, so the window stays light next to the game. Gear is shown as the game's inventory, and skills as rows in the style of the
  game's Skills panel, with a gem picker in the shape of the game's Gemcutting window that shows what each gem
  would change in its socket. Skills and Gear can also be shown as plain lists in the shape of PoB's own Skills
  and Items tabs, where skill groups, gems, the Gem Options and the items in each slot can be changed; the PoB
  classic layout starts with them. The Stash holds the build's items, PoB's uniques and rare templates and the
  items shared between builds (in PoB's own settings), as tabs of the game's stash with PoB's filters; its
  tooltips show what equipping an item would change, and an item is equipped by dragging it onto the Gear pane,
  picking it up and clicking a slot, or Ctrl+click. Items are crafted, made from text, pasted with Ctrl+V from the game, and edited in PoB's own item viewer. Item art, skill and gem icons, the game's interface frames and
  its fonts are read at run time from your own Path of Exile 2 install (the Steam version; `POE2_PATH` points at
  it by hand); none of it is in the repository, and without the game the panes show text. Tree edits, skill and
  gem edits, item edits, configuration changes and the class, ascendancy and level share one undo history, and
  the main skill can be changed. Builds are managed as in PoB's build list (new builds, folders, copy, rename,
  delete to the recycle bin, sorting and search), drawn like the game's character select, and the open build's
  class, ascendancy and level can be set. "PoB UI" in the top bar shows PoB's own window, drawn by the first engine (`src/Ext/Engine/Screen.lua`). How to run it, and what it can't do yet: `app/README.md`.
  Specs: `spec/System/TestEngineTree_spec.lua`, `spec/System/TestEngineSheet_spec.lua`,
  `spec/System/TestEngineGameArt_spec.lua`, `spec/System/TestEngineGems_spec.lua`,
  `spec/System/TestEngineLists_spec.lua`, `spec/System/TestEngineItems_spec.lua`,
  `spec/System/TestEngineBuildInfo_spec.lua`, `spec/System/TestEngineCraft_spec.lua`, `spec/System/TestEngineScreen_spec.lua`,
  `spec/System/TestEngineUptime_spec.lua`, and `cargo test --release` in `app/`.
- **Uptimes** (`src/Ext/Engine/Uptime.lua`, `app/engine/src/uptime.rs`, the window's Config pane). An option of
  the Configuration tab can hold for part of the time: a ticked option for a percent, a number as a spread of
  values. The window works the build out in each state on the engine pool, with PoB's own calculation, and
  shows DPS and the other per-second numbers as the average weighted by the time each state holds, saying
  which numbers are averaged. No new calculation. Saved in the build file in a `<SlopUptime>` section that
  PoB's classic window skips. Spec: `spec/System/TestEngineUptime_spec.lua`.

- **Path of Exile 2 1.0 skill fixes** (`src/Ext/Fixes/Skills1_0/`). Gems, skills, bases and stat descriptions
  come from upstream PoB. The old exported overlay from parent PR #72 has been retired. The remaining patches
  from parent issues #58–65 run after upstream data loads, through `src/Ext/Fixes/Skills1_0.lua`.
  They cover daggers, traps, swords, maces, spears, quarterstaffs, bows, crossbows, spells and supports.
  Configuration options expose the conditions those patches need. Regression specs are
  `spec/System/TestSlopData1_0*_spec.lua`.
  Upstream supplies Added Attack Time, Flicker Strike's repeat speed and Bone Shrapnel's life multiplier;
  the duplicate fork patches for those have been removed. Escape Shot's triggered Ice Fragments still inherit
  their parent's added attack time through the fork patch.
- **Path of Exile 2 1.0 unique items**. PoB's unique templates were updated for 1.0 and the new 1.0 uniques added,
  so the unique lists and the window's Stash show them and PoB reads their modifiers. Spec:
  `spec/System/TestUniqueReleaseData_spec.lua`, `spec/System/TestUniqueChoices_spec.lua`,
  `spec/System/TestUnbornLich_spec.lua`, `spec/System/TestLegacyUniqueRolls_spec.lua`.
- **A faster engine start**. Lines the 1.0 unique and passive-tree data parse during startup that upstream's
  generated `src/Data/ModCache.lua` does not have yet are kept in `src/Ext/Fixes/ModCacheExtra.lua` (loaded after
  upstream's cache, never editing it). Spec: `spec/System/TestSlopFix74_spec.lua`.
- **Gear pane: weapon set III**. When a build has the third weapon set, the paper doll has its two weapon places,
  marked with a "III" plaque like sets I and II, and set III's weapons no longer appear with the tree's jewels.
  The look is inferred from sets I and II. Spec: `app/src/panels/gear/model.test.ts`.

## Working fork

This working fork is `MihaiAnca13/path-of-slop`. Its parent is `Aleynikovich/path-of-slop`; its calculation
upstream is `PathOfBuildingCommunity/PathOfBuilding-PoE2`.

On 19 December 2026, the fork integrated every open parent PR: #27, #41, #44, #46, #47, #52, #55, #72,
#85, #86, #87, #89, #91, #94, #95, #96, #98, #99, #100, #103, #105 and #108. Each PR's head remains in
the merge history. PoB was then updated to upstream `2e216b11fc941eb494bbd5ac59c4d72723766a0d`.

The local remotes are `origin` (this fork), `slop-upstream` (the parent) and `pob-upstream` (PoB).
Release signing and unattended sync need this fork's own secrets; GitHub does not copy them from its parent.

## Fork fixes

Fixes to PoB's calculations and data that upstream hasn't made (`src/Ext/Fixes/`, AGENTS.md rule 2). Upstream
files call them through `src/Ext/Fixes/Fixes.lua`, one line per place, marked `-- Path of Slop #<issue>`. Each
fix comes out when a nightly merge brings upstream's own fix for the same thing.

The passive-id fix #68 was retired with PoB 0.26.0, which supplies the game ids.

- **#59: Configuration options for the 1.0 dagger skills** (`Daggers1_0.lua`). The Darkness an Ambush expends
  (2% more damage each; it counts with #66's "Is the Attack Ambushing?"), the number of Jagged Edge shards (the
  maximum when left empty), Shadowcloak stacks, and "Is the enemy Engulfed in Darkness?" (it is Blinded). Each
  shows for the skills it is for, next to the PoB option it belongs with. `src/Modules/ConfigOptions.lua` calls
  them through `Fixes.ConfigOptions`. They can be removed when upstream supports the same options. Spec:
  `spec/System/TestSlopData1_0_Daggers_spec.lua`.
- **#76: build planner ascendancy names** (`BuildExport1_0.lua`). The `.build` export writes Assassin, Infiltrator,
  Master at Arms and Knight by name as the game's files do, keeping the internal ids of the older ascendancies.
  Spec: `spec/System/TestSlopFix76_spec.lua`.
- **#81: 1.0 Darkness, Ambush and Shadowcloak** (`Darkness1_0.lua`). Default 30 maximum Darkness plus modifiers,
  2% more Ambushing Attack damage per Darkness expended, Darkness Effect's increased amount consumed, and
  Shadowcloak stacks' flat Physical damage reduction, with Configuration options. Spec: `spec/System/TestSlopFix81_spec.lua`.
- **#82: Lethal Venom and Necrotic Poison** (`LethalVenom1_0.lua`). Lethal Venom limits regular Poison to one
  target stack, adds Necrotic Poison re-inflicted on expiry with its fixed 16 second duration, and skips already
  Necrotic skills. Spec: `spec/System/TestSlopFix82_spec.lua`.
- **#83: the Knight's Squire training notables** (`Tree1_0.lua`). Engagement Training, Defensive Training and
  Mastery Training are added to the 1.0 tree and grant Rapid Reposition, Bolstered Bulwark and Fervent Cry.
  Spec: `spec/System/TestSlopFix83_spec.lua`.
- **#84: Master at Arms training skills**. The six skills granted by Lessons in War and Formative Years are in the
  1.0 data and granted when allocated. Spec: `spec/System/TestSlopFix84_spec.lua`.
- **#90: main-hand skills with their own attack time** (`Skills1_0/Export.lua`). Main-hand skills with an exported
  `attackTime` use it (worldcutter, supercharged slam, perfect draw, the parries and voltaic barrier), and skills
  whose attack speed cannot be modified ignore attack speed modifiers. Spec: `spec/System/TestSlopFix90_spec.lua`.

## Running the tests locally

With Docker running, from Git Bash at the repo root:

```
MSYS_NO_PATHCONV=1 docker run --rm -v "$(pwd -W):/workdir" -w /workdir \
  ghcr.io/pathofbuildingcommunity/pathofbuilding-tests:latest busted --lua=luajit ../spec/System/TestLiveSyncDiff_spec.lua
```

Leave out the spec path to run the whole suite (slow), or loop over `spec/System/*_spec.lua` the way
`.github/workflows/fork-tests.yml` does.

## Keeping merges painless

- Put new features in new files and folders (for example `src/Ext/`); upstream never touches them.
- Keep edits to upstream files to small hooks, and don't reformat upstream code.
- Leave `manifest.xml` alone: running from a clone is dev mode and never self-updates,
  so the manifest only matters for installers.

## CI

- `fork-tests.yml`: all Lua specs (upstream's and the fork's), on pushes and pull requests to `main`. It has no
  ModCache check: that file is generated upstream and the fork doesn't edit it, and the fork's mod patterns change
  entries; upstream's own `test.yml` checks it.
- `slop-app.yml`: the window on Windows, Ubuntu 24.04 and macOS on Apple silicon (`macos-latest`): type check,
  bundle, `cargo test --release`. And `cargo deny check licenses` against `app/deny.toml`, for all three. It runs
  when `app/` or `src/Ext/` changes.
- Upstream's own workflows are switched off in this repository, except "Run Tests" and "Spell Checker", which
  only run when the nightly sync updates `dev`.

## Releases

Push a tag `slop-vX.Y.Z` (never `vX.Y.Z`: those are upstream's). `slop-release.yml` builds the program three times
and puts each build with `src/`, `runtime/lua/` (PoB's pure-Lua modules; LuaJIT and lua-utf8 are inside
the program), `manifest.xml`, `LICENSE.md`, `THIRD-PARTY-NOTICES.txt` (from `app/tools/notices.py`, for that
build's own target) and `GPL-3.0.txt`:

- Windows: `path-of-slop.exe`, zipped as `PathOfSlop-<version>-win64.zip`.
- Linux (Ubuntu 24.04, x86_64): `path-of-slop`, packed as `PathOfSlop-<version>-linux-x86_64.tar.gz`. It needs the
  system's WebKitGTK 4.1: `sudo apt install libwebkit2gtk-4.1-0`.
- macOS (Apple silicon): `Path of Slop.app`, made by Tauri's bundler, with `src/`, `runtime/lua/`
  and `manifest.xml` inside it in `Contents/Resources`, where the program looks for them. The app is in a folder
  with the licences and a `README.txt`, zipped as `PathOfSlop-<version>-macos-arm64.zip`. It is signed ad hoc only
  (Apple silicon runs nothing unsigned) and not notarised, because that needs a paid Apple developer account. So
  macOS stops it on its first start; System Settings > Privacy & Security > Open Anyway lets it run, as the
  README and the release notes say. The workflow also starts the app once and keeps a screenshot with the run.

All three go into one draft release, signed: the workflow signs each archive with the minisign key in the repository
secret `UPDATE_SIGNING_KEY` and attaches `update-manifest.json` (version, and per system the archive's name, size,
SHA-256 and signature). A tag fails without the secret. It becomes public when the draft is published. Run the
workflow by hand to get the archives as workflow artifacts instead (unsigned).

The window updates itself from published releases: it checks at start and once a day, tells the player, and
swaps the folder after a click. The program's version is the tag's. How it works: `app/README.md` (Updating);
how to make the key: `RELEASE.md`.

Only the new window is in the archives. PoB's classic window with LiveSync runs from a clone: LiveSync logs in with
PoB's own OAuth client id (`pob`), which shouldn't be handed out in builds.

## Licences

The source is MIT, like upstream. `oozextract` (used in `app/gameart/src/oodle.rs`) is labelled MIT but is a
port of `ooz`, which is GPL-3.0-or-later, so built copies of `path-of-slop.exe` are distributed under the
GPL-3.0-or-later, with the licence text and the source link in every release. Replacing the decoder would make
builds MIT again: it is one function and one line in `app/gameart/Cargo.toml`.

The integration also removes the old Soul Extraction Decay override and Shock and Awe level rewrite. Upstream now
handles both. The parser cache is invalidated for the fork's trap modifiers as well as its passive modifiers.
