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
  the Assassin's, Infiltrator's, Master at Arms' and Knight's passives that PoB's mod parser doesn't read yet, and
  two Configuration options they need, "Is the Attack Ambushing?" and "Killstreak:"
  (`src/Ext/Fixes/ConfigOptions1_0.lua`). Each pattern comes out when a nightly merge brings upstream's own for
  the same line. Spec: `spec/System/TestSlopAscendancy1_0_spec.lua`.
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
  Power button or the `P` key. One engine runs the build; the others start when node power or gem power is
  asked for (the work starts at once on the first engine, and the others join it as they come up), and stop
  after 5 minutes without either, so the window stays light next to the game. Gear is shown as the game's inventory, and skills as rows in the style of the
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
  `spec/System/TestEngineBuildInfo_spec.lua`, `spec/System/TestEngineCraft_spec.lua`, `spec/System/TestEngineScreen_spec.lua`, and `cargo test --release` in `app/`.

- **Path of Exile 2 1.0's data** (`src/Ext/Data1_0/`). PoB 0.25.0 has the 1.0 passive tree but the 0.x skill gems
  and item bases. This folder holds 1.0's gems, skills, stat descriptions and item bases, as upstream's exporter
  wrote them for the 1.0.0.1 client (upstream pull request #2724, which its author closed unmerged). Only the files
  that export changed are there. `Overlay.lua` loads them over PoB's own while PoB starts: an entry with the same
  id replaces PoB's, a new one is added, and PoB's entries that 1.0 dropped stay, so older builds still load. It
  also adds the skill types 1.0 names, and makes `Hit`, `Strike` and `TriggersOtherSkill` stand for PoB's
  `Damage`, `MeleeSingleTarget` and `Triggers`, which 1.0 renamed. Where 1.0 gives one name to several gems (a
  unique item's or an ascendancy's own Withering Presence, Herald of Ash or Leylines, the weapon variants of Parry),
  the name finds the gem itself, the same one on every start; the other versions stay for what grants them. The stat
  describer (gem tooltips) and the trade helpers read 1.0's stat description files where the export has them. The hooks are a few lines marked
  `-- Path of Slop #58` in `src/Modules/Data.lua`, `src/Modules/StatDescriber.lua` and
  `src/Classes/TradeHelpers.lua`.
  - The exported files are never edited by hand, so a fresh export can replace them. Hand-made changes go in
    `src/Ext/Data1_0/Tune/`, one file per 1.0 skill issue, run in a fixed order after the export
    (`Tune/README.md`).
  - When upstream merges its own 1.0 export (its pull request #2725 is the one in progress), take the folder and
    its hooks out, and move what `Tune/` still needs into `src/Ext/Fixes/` or upstream.
  - Some 1.0 skills hit harder in a case PoB can't see, so the tunes give them skill parts to pick in the classic
    window: Hexblast (Curse at least half expired), Soul Extraction (target has Decay) and Firestorm
    (Fire-Infused). The new window has no part list yet: it uses the part the build was saved with, the first one
    if none.
  - Spec: `spec/System/TestSlopData1_0_spec.lua`. It puts every 1.0 gem in a build and calculates it, and takes
    about two and a half minutes.
  - Bow and Crossbow skills (#63): `Tune/Bows.lua` and `Tune/Crossbows.lua` add what the export leaves out, such
    as the attack time 1.0 adds to Spiral Volley, Escape Shot and Plasma Blast, and map the stats 1.0 renamed. In
    1.0 a crossbow skill pays its cost on each shot, not on reload: two lines marked `-- Path of Slop #63` in
    `src/Modules/CalcOffence.lua` do that. Spec: `spec/System/TestSlopData1_0_Ranged_spec.lua`.
  - 1.0's new and changed supports (#65): `Tune/Supports.lua` maps the stats 1.0 added or renamed, which the
    export leaves without a map, so those supports change the numbers as their text says. Conditions PoB had no
    option for (a Fire Infusion, Stun buildup, Honed Edge stacks, Jolts on the enemy and a few more) are on the
    Configuration tab, from `Tune/SupportsConfig.lua`; they show only while a support in the build uses them. The
    hook is one line marked `-- Path of Slop #65` in `src/Modules/ConfigOptions.lua`. Spec:
    `spec/System/TestSlopData1_0_Supports_spec.lua`.
  - `Tune/Swords.lua` (#61) makes the Duelist's sword skills calculate as their gem text says. Each stat set gets the
    flags its own stats give it (a strike is melee, its projectiles are not), and the 1.0 stats PoB didn't know get
    stat maps: hits at an interval of their own, both weapons hitting while dual wielding, Shock and Awe's and
    Slicing Winds' buffs, Intimidate, Worldcutter's stages and Blade Plunge's primed explosions. It also gives
    Worldcutter its own attack time, and corrects Shock and Awe's level values, which the export lines up with the
    wrong stats. Spec:
    `spec/System/TestSlopData1_0_Swords_spec.lua`, on the Duelist build in `spec/System/fixtures/SlopData1_0/`.
  - **#59: the Shadow's dagger skills** (`Tune/Daggers.lua`). The stats the export left unmapped: both weapons
    hitting while dual wielding, the extra Poison while dual wielding, Necrotic Poison's unlimited stacks, Ethereal
    Knives' 35% more projectiles, Blade of Night's Ambush, Pestilent Volley's wider explosion in a Poisoned target,
    Cobra Lash's chains and Whirling Blades' extra knives when Ambushing, Whispers of the Damned's chaos damage for
    Empowered attacks and Jagged Edge's damage per shard. It also sets Poison's base duration to 1.0's 4 seconds,
    until the 1.0 data brings the game's constants. Spec: `spec/System/TestSlopData1_0_Daggers_spec.lua`. It also
    checks the owner's test build, an Assassin with poison daggers
    (`spec/System/fixtures/Slop1_0/assassin_poison_daggers.xml`).
  - Mace, Spear and Quarterstaff skills (#62): `Tune/Maces.lua`, `Tune/Spears.lua` and `Tune/Quarterstaffs.lua` add
    the attack time 1.0 adds to 23 of these skills (the export leaves it out; the values come from the 1.0.0.1
    client), and map the 1.0 stats PoB didn't read for Rake, Tasalio's Charge, Glacial Cascade, Flicker Strike,
    Twister and a few more. Spec: `spec/System/TestSlopData1_0_Melee_spec.lua`.
  - Traps (#60): `Tune/Traps.lua` adds the trap weapons (the export's list of them is empty) and sets up the eight
    trap gems; `src/Ext/Fixes/Traps.lua` works out how they are thrown. A trap gem's damage is the skill its trap
    triggers, with the trap weapon's base damage. A trap is thrown at the weapon's attack rate, but no faster than
    the gem's cooldown allows, so damage per second is one trap's damage times the slower of the two. The trap limit
    is 5, and Shrapnel Trap is the trap weapons' own attack. Upstream code reaches the trap code through
    `src/Ext/Fixes/Fixes.lua`, from lines marked `-- Path of Slop #60` in `src/Modules/CalcOffence.lua` (three) and
    `src/Modules/ModParser.lua` (one). Spec: `spec/System/TestSlopData1_0_Traps_spec.lua`.

## Fork fixes

Fixes to PoB's calculations and data that upstream hasn't made (`src/Ext/Fixes/`, AGENTS.md rule 2). Upstream
files call them through `src/Ext/Fixes/Fixes.lua`, one line per place, marked `-- Path of Slop #<issue>`. Each
fix comes out when a nightly merge brings upstream's own fix for the same thing.

- **#68: the game's passive ids on the 1.0 tree** (`PassiveIds.lua`). PoB's 1.0 tree gives every passive its
  name where the game's id belongs ("Shock Chance" instead of `lightning42`). So PoB's export to the game's
  build planner wrote names the game can't find. The fix puts the game's ids on the tree's nodes as the tree
  loads, from `PassiveIds_1_0.lua`. That table comes from the game's own `PassiveSkills` table (game version
  1.0.0), made by `app/gameart/examples/passive_ids.rs`; its header says how to make it again. Take the fix out
  when upstream's `src/TreeData/1_0/tree.lua` has the game's ids; the top of `PassiveIds.lua` says how. Spec:
  `spec/System/TestSlopFix68_spec.lua`.
- **#59: Configuration options for the 1.0 dagger skills** (`Daggers1_0.lua`). The Darkness an Ambush expends
  (2% more damage each; it counts with #66's "Is the Attack Ambushing?"), the number of Jagged Edge shards (the
  maximum when left empty), and "Is the enemy Engulfed in Darkness?" (it is Blinded). Each shows for the skills
  it is for, next to the PoB option it belongs with. `src/Modules/ConfigOptions.lua` calls them through
  `Fixes.ConfigOptions`. They come out with `src/Ext/Data1_0/`. Spec:
  `spec/System/TestSlopData1_0_Daggers_spec.lua`.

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

- `fork-tests.yml`: all Lua specs (upstream's and the fork's), on pushes and pull requests to `main`.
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
