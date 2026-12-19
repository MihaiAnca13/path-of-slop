# Contributing to Path of Slop

Path of Slop is Path of Building 2 with a new window on top. Most of the repository is Path of Building itself
and is merged from upstream every night; the fork's own code lives in a few folders. Knowing which is which is
most of what you need. If you work through a coding agent, give it [AGENTS.md](../AGENTS.md): it has these
rules in a form agents follow.

## Where things live

| Folder | What it is | Language |
|---|---|---|
| `app/src/` | The window: panes, the tree renderer, the gem picker, the look | TypeScript, React |
| `app/src-tauri/` | The program around the window: commands, builds, pop-out windows, serving game art | Rust (Tauri 2) |
| `app/engine/` | Runs PoB's Lua engine in several processes and splits work between them | Rust |
| `app/gameart/` | Reads pictures, fonts and data tables from the player's Path of Exile 2 install | Rust |
| `src/Ext/Engine/` | The requests the engines answer (tree, sheet, gems, undo, node power) | Lua |
| `src/Ext/LiveSync/` | Live character sync and build history, in PoB's classic window | Lua |
| `src/Ext/Fixes/` | The fork's own fixes to PoB's calculations and data, one per issue. Upstream files call them through `Fixes.lua` | Lua |
| `src/Ext/Data1_0/` | Path of Exile 2 1.0's gems, skills, stat descriptions and bases, loaded over PoB's own until upstream has them. Don't edit the exported files: hand-made changes go in `Tune/` | Lua |
| `spec/System/TestEngine*`, `TestLiveSync*`, `TestSlopFix*`, `TestSlopData*` | Specs for the four folders above | Lua (busted) |
| everything else | Path of Building, as upstream has it | Lua |

[app/README.md](../app/README.md) explains how the window and the engines work, and lists what isn't done yet.

## The rule that keeps merges painless

Upstream is merged into `main` every night by `.github/workflows/fork-sync.yml`. To keep that merge clean:

- **Put new code in new files**, in the folders above. Upstream never touches them.
- **Upstream files get small hooks only**: a line or two that calls into `src/Ext/`. Don't reformat or
  reorganise upstream code.
- **Wrong numbers are fixed here, once they're shown to be wrong.** Upstream doesn't take this fork's
  reports, so the fork fixes calculation and data bugs itself. First open a Bug with the build code, the
  number Path of Slop shows, the number the game shows (tooltip or character sheet, with a screenshot), and
  where the code goes wrong. If the game shows no number for it, quote the skill or mod text and work out what
  it should give. A maintainer checks the case on the issue before anyone writes the fix.
- **The fix goes in `src/Ext/Fixes/`** where it can, otherwise as a few lines in the upstream file marked
  `-- Path of Slop #<issue>`, so a conflict in the nightly merge is easy to spot. Never edit a data file
  upstream generates (those that say so in their first lines, and `src/Data/ModCache.lua`): patch it from
  `src/Ext/Fixes/` after it loads. Each fix gets a `TestSlopFix*` spec that fails without it, and comes out
  again when upstream fixes the same thing.
- Leave `manifest.xml` and the `dev` branch alone.

## Setting up

You need Windows 10 or 11, [Git](https://git-scm.com/), [Node.js](https://nodejs.org/) (current LTS),
and Rust (`winget install Rustlang.Rustup`, then the default stable MSVC toolchain). Path of Exile 2 from
Steam is optional: without it the window shows text instead of the game's pictures. On a Mac with Apple silicon
it builds too: install the Xcode Command Line Tools (`xcode-select --install`), Node.js and Rust from
[rustup.rs](https://rustup.rs) instead; the rest is the same.

```
git clone https://github.com/Aleynikovich/path-of-slop.git
cd path-of-slop/app
npm install
npm run app
```

The first start compiles for a few minutes. After that the window reloads when you change TypeScript, and
restarts when you save a Rust file. The program finds PoB's `src/` and `runtime/` by walking up from its own
folder, so keep it inside the checkout.

Handy variables: `POE2_PATH` (the game's folder, if it isn't found), `POB_ENGINES=4` (fewer engines than one
per core).

## Tests

- Rust: `cargo test --release --workspace` in `app/`. The game-art tests use the game when it is installed and
  pass without doing anything when it isn't.
- TypeScript: `npm run build` in `app/` (type check, then bundle), and `npm test` for the window's own logic:
  the layout table, the saved layouts, the tree's ranking, the gem picker's sums, and that the commands the
  window asks for are the ones the program answers.
- Lua specs: with Docker running, from Git Bash at the repository root:

  ```
  MSYS_NO_PATHCONV=1 docker run --rm -v "$(pwd -W):/workdir" -w /workdir \
    ghcr.io/pathofbuildingcommunity/pathofbuilding-tests:latest busted --lua=luajit ../spec/System/TestEngineTree_spec.lua
  ```

  Leave out the spec path to run them all (slow). CI runs them all, and builds the window, on every pull request,
  so locally the specs your change touches are usually enough.
- Nothing tests what the window looks like on screen, so look at it yourself. Say in your pull request what
  you clicked through to check it, and put the screenshots in the pull request.
  [AGENTS.md](../AGENTS.md#checking-the-window) shows how: two tools in `app/tools/` do it on Linux without
  touching your desktop, and Windows still uses the DevTools protocol.

CI runs the Rust tests, the type check, a licence check and all Lua specs on every pull request.

## Issues

- **Task**: a change to make. Write it so someone, or someone's agent, can do it without asking: what, where,
  and when it counts as done.
- **Bug**: something in Path of Slop that doesn't work. Include the build code if a build is involved, and a
  screenshot if the window is.
- A number Path of Building gets wrong too belongs at
  [Path of Building](https://github.com/PathOfBuildingCommunity/PathOfBuilding-PoE2/issues).

Assign yourself before you start, so two people don't do the same thing.

## Pull requests

1. Branch from `main` (with write access, in this repository; otherwise in your fork).
2. One issue, one pull request. Start the description with `Closes #<issue>`.
3. When you open it from a fork, check the base: it should be **Aleynikovich/path-of-slop, branch `main`**.
   Because this repository is itself a fork, GitHub sometimes offers Path of Building's repository instead.
4. For anything you can see, add a screenshot, ideally on a wide window too: many people run it full screen on
   an ultrawide monitor.
5. Say what changed and how you checked it.
6. If an agent wrote it, open it as a draft and mark it ready once you have read the whole diff and run it.
7. **After a base change** (a stacked pull request moved to `main` once its base merged), GitHub can keep the
   merge commit it built against the old base, and closing and reopening or re-running the checks tests that
   old one. Push a new commit instead: merge `main` into the branch, or use "Update branch". GitHub then builds
   a fresh merge commit. The checks print the commit they tested and its parents (`Print what is tested`
   step); one parent should be the current `main`. The workflows can't force a fresh one: the merge ref is GitHub's.

Commit messages: one plain sentence saying what the change does ("Show the gem's level in the picker"), with
more detail below when it helps.

## How the window should look and feel

- **Like the game.** When there's a choice of how something should look, copy the game's own screen for it
  (inventory, Skills panel, Gemcutting) rather than inventing a new one. No generic dashboard look.
- **The game's art comes from the player's install, at run time.** Never commit pictures, fonts or data
  extracted from the game.
- **The tree is drawn the way PoB draws it.** Don't add things to it (labels, markers) that PoB doesn't show;
  propose them in an issue first.
- **Light on the PC.** People run this next to the game. Nothing should use CPU or GPU while the window is
  idle, and heavy work (node power) only runs when asked for.

## Licences

- Your contribution is under the MIT licence, like the rest of the source and like Path of Building.
- New dependencies must have a permissive licence (MIT, Apache-2.0, BSD, ISC, Zlib and similar). `cargo deny`
  checks the Rust ones in CI against `app/deny.toml`. GPL and other copyleft libraries need a talk in an issue
  first.
- One exception is already in: the `oozextract` crate, which unpacks the game's files, is a port of the GPL
  `ooz`, so built copies of the program are distributed under the GPL-3.0-or-later (`app/licenses/`).
- Don't use code from closed-source tools, or from projects whose licence doesn't allow it.
