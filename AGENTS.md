# Instructions for coding agents

This repository is Path of Slop: a fork of Path of Building 2 (PoB) with a new window in `app/`. Most of the
repository is PoB itself and is merged from upstream every night. Read this file before changing anything;
[.github/CONTRIBUTING.md](.github/CONTRIBUTING.md) has the same rules in more detail for people.

## Your job

- Work on **one issue**, the one you were given. Things worth doing that aren't in it go into a new issue
  (the Task template), not into this change.
- Branch from `main`. Open a **draft** pull request whose description starts with `Closes #<issue>` and
  follows the pull request template. Your human marks it ready after checking it.
- Never push to `main` or `dev`, never merge, never force-push someone else's branch.
- Never touch `dev`: it mirrors upstream exactly.

## Where things live

| Path | What | Language |
|---|---|---|
| `app/src/` | The window: panes (`panels/`), the tree renderer (`tree/`), the gem picker, the look (`look/`) | TypeScript, React, dockview |
| `app/src-tauri/` | The program: commands (`main.rs`), engine session, builds, pop-outs, serving game art | Rust, Tauri 2 |
| `app/engine/` | Runs PoB's Lua engine in several processes and splits work between them | Rust |
| `app/gameart/` | Reads pictures, fonts and data tables from the player's Path of Exile 2 install | Rust |
| `src/Ext/Engine/` | The requests the engines answer; the list is at the top of `Engine.lua` | Lua |
| `src/Ext/LiveSync/` | Live character sync and build history in PoB's classic window; design in `DESIGN.md` | Lua |
| `src/Ext/Fixes/` | The fork's own fixes to PoB's calculations and data, one per issue (rule 2). Upstream files call them through `Fixes.lua` | Lua |
| `src/Ext/Data1_0/` | Path of Exile 2 1.0's gems, skills, stat descriptions and bases, loaded over PoB's own until upstream has them. The exported files are never edited: hand-made changes go in `Tune/`, one file per issue (`Tune/README.md`) | Lua |
| `spec/System/TestEngine*_spec.lua`, `TestLiveSync*_spec.lua`, `TestSlopFix*_spec.lua`, `TestSlopData*_spec.lua` | Specs for the four folders above | Lua, busted |
| everything else | Path of Building as upstream has it | Lua |

How the window works, and what it can't do yet: `app/README.md`. The fork's features: `FORK.md`.

## Rules

1. **New code goes in new files** in the folders above. Upstream files get small hooks at most (a line or two
   calling into `src/Ext/`). Don't reformat, rename or reorganise upstream code: it breaks the nightly merge.
2. **Wrong numbers are fixed here, once they're shown to be wrong.** Upstream doesn't take this fork's
   reports, so the fork fixes calculation and data bugs itself. Before you write a fix, put the case in the
   issue, then stop until a maintainer agrees there:
   - the build code, and the number Path of Slop shows;
   - the number the game shows for the same thing (tooltip, character sheet), with a screenshot or its exact
     text. If the game shows no number for it, quote the skill or mod text and work out what it should give;
   - where the difference comes from in the code (file and line), and why that code is wrong.

   Then the fix: in `src/Ext/Fixes/` where it can be, otherwise as a few lines in the upstream file marked
   `-- Path of Slop #<issue>`. Upstream code calls the fixes in `src/Ext/Fixes/` through `Fixes.lua` there, one
   line per place, marked the same way. Never edit a data file upstream generates (those that say so in their
   first lines, and `src/Data/ModCache.lua`): patch it from `src/Ext/Fixes/` after it loads. Add a
   `spec/System/TestSlopFix*_spec.lua` spec that fails without the fix. When a nightly merge brings upstream's
   own fix for the same thing, take the fork's out.
3. **Never commit files from the game** (pictures, fonts, data tables). The window reads them from the player's
   install at run time.
4. **Don't edit `manifest.xml`.**
5. **Dependencies:** permissive licences only (MIT, Apache-2.0, BSD, ISC, Zlib and the others in
   `app/deny.toml`). CI fails on anything else. No GPL, LGPL or AGPL code. Don't copy code from closed-source
   tools.
6. **The look comes from the game.** When there's a choice of how something should look, copy the game's own
   screen for it (its inventory, Skills panel, Gemcutting window). No generic dashboard styling. The tree is
   drawn as PoB draws it: don't add labels, markers or other things PoB doesn't show unless the issue asks.
   The list view of Skills and Gear (`app/src/panels/lists/`) copies PoB's own Skills and Items tabs on purpose,
   follows PoB's look.
   "PoB UI" (`app/src/pob/`, `src/Ext/Engine/Screen.lua`) is the exception: it is PoB's own window, drawn by
   PoB's Lua, and looks like PoB on purpose. It is a whole-window toggle; don't put PoB's screens in panes.
7. **Light on the PC.** People run this next to the game. Nothing may use CPU or GPU while the window is idle;
   heavy work runs only when asked for.
8. **Keep the docs true.** When behaviour changes, update `app/README.md` (window, engines, game art) or
   `FORK.md` (fork features) in the same pull request. Plain English, short sentences.

## Commands

Windows, where the window is developed and used. CI also builds and tests it on Linux and on macOS (Apple
silicon). Needs Node.js LTS and Rust (stable; MSVC on Windows, the Xcode Command Line Tools on a Mac). From `app/`:

```
npm install
npm run app                       # the window, in development: reloads on TypeScript changes, restarts on Rust ones
npm run build                     # type check (tsc) and bundle: what CI runs
cargo test --release --workspace  # Rust tests: what CI runs
```

Lua specs, with Docker running, from Git Bash at the repository root:

```
MSYS_NO_PATHCONV=1 docker run --rm --memory=2g -v "$(pwd -W):/workdir" -w /workdir \
  ghcr.io/pathofbuildingcommunity/pathofbuilding-tests:latest busted --lua=luajit ../spec/System/TestEngineGems_spec.lua
```

Locally, run only the specs your change touches, one container at a time: several agents often share one PC. CI
runs the whole suite and builds the window on every pull request, whatever its base, so push and read the checks
(`gh api repos/Aleynikovich/path-of-slop/commits/<sha>/check-runs`) instead of running everything yourself.

Environment: `POE2_PATH` points at the game if it isn't found in Steam; `POB_ENGINES=4` limits the engines (the
default is one per physical core; on a Mac, one per performance core).
Without the game, the game-art tests pass without doing anything and the window shows text.

## Checking the window

The window's logic is tested (`npm test` in `app/`), but nothing tests what it looks like on screen. So look at
it, and click through it.

On Linux both are done with the tools in `app/tools/`, without touching the desktop:

```
app/tools/window-shot --widths 1600,5120 --out /tmp/shots     # a picture at each width
app/tools/window-drive --size 5120x1300 --out /tmp/shots \
    shot start hover .dock-tab click .dock-tab wait 300 shot open \
    eval 'return document.querySelectorAll(".dv-groupview").length'
```

- `window-shot` draws the window on a hidden X display (Xvfb) and screenshots it with ImageMagick. Needs
  `xvfb`, `imagemagick`, `xdotool`.
- `window-drive` drives a real window over WebDriver (`cargo install tauri-driver`, plus `webkit2gtk-driver`
  from apt). Steps are `size`, `shot`, `click`, `hover`, `keys`, `eval`, `wait` and `reload`; `eval` prints
  what the script *returns*, so write `return ...`.
- Set the size with `--size` (before the build opens) when you want the arrangement for that width: the
  arrangement only follows the width while the user hasn't arranged anything, and `--forget-layouts` forgets
  a saved one. Resizing a window that has already drawn can leave the tree without its node icons on this
  software-GL setup.
- Both start a dev server if one isn't running, and the window finds `src/` and `runtime/` by itself.

On Windows, drive it over the Chrome DevTools Protocol instead (screenshots, clicks, `Runtime.evaluate`):

```
WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--remote-debugging-port=9223" npx tauri dev --release
```

That is Windows' WebView2. A Mac's WebKit has no DevTools protocol: there, Safari's Develop menu opens the Web
Inspector on the window of `npm run app`.

- In development `window.tree` is the tree renderer, for finding nodes and their positions.
- A window size set with `Emulation.setDeviceMetricsOverride` lasts only while that DevTools connection is
  open, so resize, act and take the screenshot in one connection.
- Check wide layouts too (for example 5120 px wide): people run it full screen on ultrawide monitors.
- Saving a Rust file restarts the window, and the connection with it.

Without Path of Exile 2 on the machine the screenshots show the text look, not the game's.

Put the screenshots in the pull request.

## Commits and pull requests

- Commit messages: one plain sentence saying what the change does, e.g. "Show the gem's level in the picker",
  with detail below when it helps.
- The pull request says what changed, why, and how it was checked (tests run, what was clicked through), with
  screenshots for anything visible.
