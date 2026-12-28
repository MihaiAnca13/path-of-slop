# AGENTS.md

Path of Slop is our fork of Path of Building 2, with a React/Tauri window in `app/`.
Start with [docs/howTo.md](docs/howTo.md) for where to look first. If you spent a long time on something that
should have been straightforward and it isn't covered there, add generic advice to that doc — not notes about
one build. Read the relevant code and [app/README.md](app/README.md) before changing a feature.

## Taste — the Zen of Python (PEP 20)

Beautiful is better than ugly. Explicit is better than implicit.
Simple is better than complex. Complex is better than complicated.
Flat is better than nested. Sparse is better than dense. Readability counts.
Special cases aren't special enough to break the rules. Practicality beats purity.
Errors should never pass silently. Unless explicitly silenced.
In the face of ambiguity, refuse the temptation to guess.
There should be one—and preferably only one—obvious way to do it.
Now is better than never. Although never is often better than right now.
If the implementation is hard to explain, it's a bad idea.
If the implementation is easy to explain, it may be a good idea.
Namespaces are one honking great idea—let's do more of those!

## Process — Ponytail, lazy senior dev

Best code is the code never written: solve the whole problem with the least new code.

Before writing: read the task and the code it touches. Identify everywhere the change must reach
(callers, tests, fixtures, config, exports) and what it could break. That is scope; extra features are not.

Smallest complete change — first option that fully works:

1. Does it need to exist? Skip unrequested features, options and flexibility.
2. Already in this codebase (helper, component, pattern)? Use it the way surrounding code does.
3. Standard library or platform feature? Use it, unless the project has its own.
4. An installed dependency? Use it. Never add one for a few lines.
5. One line a reader gets at a glance? One line.
6. Otherwise: the minimum code that works.

Lazy about the solution, never about the change: finish every part the task needs, including the callers,
tests and fixtures your change breaks. Keep the structure, interfaces and conventions the codebase has.
No abstraction, wrapper, conversion, option or "for later" code nobody asked for. Deletion beats addition.
Shortest working diff wins, once you know everything it must touch. A one-liner that needs decoding is not short.
Comment the why the code cannot show. For a bug fix, trace every caller and fix the root cause once.
Code you move or merge keeps its error handling and validation. Equal-size options: take the one correct on edge cases.
Non-trivial new logic gets a small, meaningful test or self-check. Trivial changes need none.
A shortcut with a known limit gets: `shortcut: <the limit>, <when to upgrade>`.

Never cut validation at trust boundaries, error handling that prevents data loss, security, accessibility,
or anything the user asked for. Preserve saved builds, settings and unrelated local work.

## Working together

- If the app is not running, start it first; prefer headless mode when available.
- The user's request defines the task. An issue, draft PR or separate maintainer sign-off is not a prerequisite.
  Investigate and implement within the authorized scope; ask only when missing information blocks the work.
- Work on the current branch by default; direct commits to `main` are allowed in this personal fork.
  Branches and PRs are optional, for tasks that need them or when the user asks for them.
- Follow the user's requested delivery scope. When GitHub delivery is authorized, commit, push, inspect CI
  and fix failures. If using a PR, carry it through merging within that scope; do not stop at an unnecessary
  approval handoff. Do not merge a PR with unresolved failures.
- `origin` is `MihaiAnca13/path-of-slop`; `slop-upstream` is the parent fork; `pob-upstream` is community PoB.
  Target our fork for PRs. Do not push to either upstream without an explicit request.
- `dev` is reserved for the upstream mirror. Do not put feature work there. Do not discard unrelated work
  or force-push someone else's branch.
- For CI, inspect the checks and logs for the current PR head. A failing upstream spec may be treated as a
  known failure only after reproducing it on the matching clean upstream revision and recording the cause.
  Keep the fork's own regressions failing normally; remove exceptions when upstream fixes them.
- Finish with a brief account of what changed, how it was checked, and any material limits or remaining work.

## Answering app queries

- For new build ideas, start from a skill's limit (cooldown, cost, charges, targets, condition) and look for what removes it across skills, supports, passives, ascendancies, runes and uniques; do not start from a list of strong or cheap items.
- Judge build ideas by how strong they look and how well they play, not by novelty; link any existing build you borrow from. Pitch the loop, its pieces and the cheapest in-game test in a few lines, and get the user's interest before optimizing trees or gear.
- A modifier PoB does not parse is unknown, not worthless: report it as a lead and estimate it separately. Compare ideas with a control at the same level, points, budget and enemy settings.
- Before optimizing gear or quoting build performance, establish the operating loop: resource generation/spending, buff uptime, damage sources, boss rotation and recovery. Check that it works against a lone boss without on-kill effects.
- Discover and use existing engine/encounter tools to validate burst and sustained performance. Distinguish damage per hit/combo from DPS; label assumed uptime and unsupported interactions rather than treating enabled conditions as sustainable.
- Build around enabling interactions before brute-forcing stats. Preserve the user's defence/playstyle constraints, and only call a version budget-ready when its complete gear and required enablers have been priced and checked.
- Use the running app's assistant/engine tools for build, character and item queries instead of re-fetching data, refreshing tokens or re-implementing its API paths yourself, and reuse that app for the whole query.
- When testing hypothetical item or build edits, start from the build's existing raw item text and verify that an unchanged variant reproduces the baseline before trusting any deltas.
- Prefer the project's data tables and engine commands for modifier and game-data lookups over many ad-hoc search calls.
- Batch engine requests or call the local assistant endpoint directly instead of spawning `pob-engine` once per lookup.
- Run live trade or market searches only when prices affect the answer, and do not wait serially on rate limits for data that will not change the recommendation.
- Only recommend support gems available in Path of Exile 2 1.0. PoB's gem table includes retired/placeholder supports such as Bleed I-IV; verify against the current gemcutting/trade list before suggesting one.
- If the local assistant endpoint is not running, start Vite (`cd app && npm run dev`) and the debug app under Xvfb (`DISPLAY=:99 GDK_BACKEND=x11 LIBGL_ALWAYS_SOFTWARE=1 app/target/debug/path-of-slop`); the release binary can be stale. Read the app PID's listening port and call it with `app/target/debug/pob-engine tool --url http://127.0.0.1:<port> ...`.
- For gear upgrades, work target-first: fix free build/main-skill settings, use PoB to choose slot priorities and stat thresholds, run tight live trade searches per slot (poe.ninja first for bulk prices), simulate only the shortlist with `evaluate_many`, then search again only for the winner's missing gap (res/rune/anoint). Avoid broad search-first sweeps.

## Project rules

- PoB's Lua owns game calculations. React renders the engine's results; do not duplicate game formulas in TypeScript.
  Commands cross `src/Ext/Engine/`, `app/engine/`, `app/src-tauri/` and `app/src/`; update affected callers and contracts together.
- Extend existing fork code where it fits. Prefer `src/Ext/` for Lua additions and keep necessary upstream edits
  small and identifiable. Avoid unrelated upstream reformatting or reorganizing that makes future merges harder.
- Calculation fixes need a reproducible build, the actual and expected numbers, and an explanation of the cause.
  Check game text or in-game evidence and the corresponding upstream code. Record the evidence with the fix
  and add a regression that fails without it. Do not change formulas just to match a desired result.
- Keep remaining calculation/data patches in `src/Ext/Fixes/`; retire them when upstream supplies the same fix.
  Do not hand-edit generated data, including `src/Data/ModCache.lua`. Patch it after loading or use its generator.
  Gems, skills, bases and stat descriptions come from upstream; do not restore the retired exported overlay.
- Never commit extracted game pictures, fonts or data tables. `app/gameart/` reads the player's install at runtime.
  Leave `manifest.xml` alone unless the task explicitly concerns it.
- Follow the game's inventory, Skills and Gemcutting screens for the window's look. Skills/Gear lists deliberately
  follow PoB. "PoB UI" is PoB's own whole-window renderer. Keep the tree faithful to PoB unless the task asks otherwise.
- Keep the app light beside the game: no continuous repainting or background recalculation while idle.
  Expensive calculations and extra engine processes run on demand.
- New dependencies must meet `app/deny.toml`; prefer permissive licences. Preserve existing licence notices
  and distribution requirements in `app/licenses/`. Do not copy closed-source code.
- Update `app/README.md` when app behavior or fork features change. Keep the docs short and true.

## Keeping PoB updates easy

- The UI, CLI and any MCP integration use the same commands in `src/Ext/Engine/`. Adapt to upstream changes
  there once; do not let each client depend on PoB's internal tables and classes.
- Run comparisons and upgrade searches on isolated build copies. Preserve the open build, its undo history
  and settings until the user applies a result through the existing editing commands.
- Keep budgets, prices, plans and comparison metadata in fork-owned storage, separate from PoB's core build data.
- Keep website/API importers separate from game calculations. A site's format change should affect its importer.
- Preserve official PoB's save format and unknown build sections. Changes to importing or saving need a
  round-trip regression with upstream-compatible fixtures; check official PoB interoperability when affected.
- Keep upstream updates separate from feature work. Record the upstream revision, retire duplicate patches
  and run the relevant calculation, import/save and editing regressions before treating the update as complete.

## Checks

Run checks appropriate to the change. From `app/`:

```sh
npm run build                     # TypeScript and bundle
npm test                          # Frontend logic and command contracts
cargo test --release --workspace  # Rust and engine integration
```

For Lua, run the affected specs, one Docker container at a time. From the repository root on Linux or macOS:

```sh
docker run --rm --memory=2g -v "$(pwd):/workdir" -w /workdir \
  ghcr.io/pathofbuildingcommunity/pathofbuilding-tests:latest \
  busted --lua=luajit ../spec/System/TestEngineGems_spec.lua
```

In Windows Git Bash, prefix `docker` with `MSYS_NO_PATHCONV=1` and use `$(pwd -W)` for the mounted path.
Use CI for the full suite and the Windows, Linux and macOS builds; do not repeatedly run everything locally.
Documentation-only changes need link and diff checks, not application tests.

Visible changes need a real window check, including an ultrawide layout when affected. Use
`app/tools/window-shot` and `app/tools/window-drive` on Linux; see [app tests](app/README.md#tests).
Capture screenshots of the affected flow.
Without the game installed, art tests skip their game-dependent checks and screenshots show the text fallback;
do not report that as verification of game art.
