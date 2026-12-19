# Live character sync and build history (fork feature)

PoB tracks a live PoE2 character and keeps a version history of it, like git commits.
Everything lives in `src/Ext/LiveSync/`; keep upstream hooks small (see [AGENTS.md](../../../AGENTS.md#project-rules)).

## Milestone 1 (built)

### Flow

1. A build is **linked** to a character (realm, league, name) from the **Live** tab. It becomes a
   read-only mirror: every sync overwrites it. Editing it shows a warning that offers a branch instead.
2. The **Manager** (one per PoB process, created in `main:Init`) polls every tracked character on a
   configurable interval (default 300 s), even when the linked build is not open. It goes through
   `main.api:DownloadCharacter`, i.e. through the existing `TradeQueryRateLimiter`, so the
   `X-Rate-Limit-*` and `Retry-After` headers are respected. On 429 it waits until the limiter's
   next allowed time, and backs off exponentially on repeated failures.
3. **Change detection:** the fetched character is normalized (`CharModel.Normalize`) and hashed
   (`CharModel.Hash`). Volatile data (experience, flask charges, gem experience, item ids, icons,
   ordering) is excluded. Same hash: only `lastChecked` is updated. New hash: a **pending** snapshot
   is stored with the raw JSON and a summary computed from character data alone.
4. **Materialization:** while the linked build is open and no popup is showing, the Live tab takes the
   oldest pending snapshot, imports it into the build (`Importer.Apply`), recalculates, captures the
   stats, saves the build XML into the snapshot, and recomputes the summary with stat deltas. The build
   file itself is saved after the last pending snapshot. When PoB's importer opens a popup of its own
   during this (since PoB 0.26.0 it lists gems it doesn't recognise), the Manager closes it and writes
   what it said to the console: left open, it would hold back every later snapshot.
5. **History panel** (Live tab): timeline newest first with headlines, the full summary of the
   selection, a diff between any two snapshots, and **Branch from here**, which writes the snapshot's
   XML as a normal editable build (LiveSync link removed, `branchOf` recorded) and opens it.

### Upstream hooks (each one line)

| File | Where | Line |
|---|---|---|
| `src/Modules/Main.lua` | `main:Init`, after `ChangeUserPath` | `local liveSyncOk, liveSync = pcall(function() return LoadModule("Ext/LiveSync/Manager").new(self) end) if liveSyncOk then self.liveSync = liveSync else ConPrintf("LiveSync disabled: %s", tostring(liveSync)) end` |
| `src/Modules/Main.lua` | `main:OnFrame`, after the mode switch loop | `if self.liveSync then self.liveSync:OnFrame() end` |
| `src/Modules/Build.lua` | `buildMode:Init`, after `self.legacyLoaders = {...}` | `if main.liveSync then main.liveSync:AttachBuild(self) end` |
| `src/Modules/Build.lua` | `buildMode:OnFrame`, after the tab draw chain | `if self.liveLink then self.liveLink:OnBuildFrame(tabViewPort, inputEvents) end` |
| `src/Classes/PoEAPI.lua` | 3 OAuth strings | `client_id=pob` becomes `client_id=" .. (self.clientId or "pob") .. "` |

### Modules and contracts

All modules are plain Lua, loaded with `LoadModule("Ext/LiveSync/<Name>")`, which returns a table.
`LoadModule` re-runs the file on every call, so long-lived objects load their dependencies once and keep them.

**CharModel.lua** (pure)
- `Normalize(char)`: `char` is the API `character` object; the `{ character = ... }` wrapper is accepted too, and missing
  sections (equipment, skills, jewels, passives or any of their fields) are treated as empty. Returns
  `{ name, realm, league, class, level, passives = { hashes = {sorted ints}, weaponSet1 = {...}, weaponSet2 = {...}, weaponSet3 = {...},
  attributes = { ["nodeId"] = "Strength"|"Dexterity"|"Intelligence" }, alternateAscendancy, questStats = {sorted} },
  items = { [slotKey] = Item }, jewels = { [slotKey] = Item }, skills = { Skill... } }`.
  `Item = { slot = "Helmet", name, baseType, typeLine, rarity, quality (0 when none), corrupted, flags = {sorted}, mods = {sorted strings},
  runes = {sorted strings}, label = "Name, Base" }` (label is the type line for magic and normal items).
  `Skill = { key, name, support = false, level, quality, corruptLevel, corrupted, supports = { { name, level, quality, corruptLevel, corrupted }... } }`,
  sorted by `key`.
  - Slot keys are ImportTab's slot names (`Weapon 1`, `Body Armour`, `Ring 1`, ...), plus `Flask 1|2`, `Charm N` (Flask x >= 2),
    `Jewel <x>` (tree jewels, x of the API item) and `Chakra <x+1>`.
  - Mod lines come from `implicitMods`/`explicitMods` (ItemMod objects `{ description, flags }` or plain strings), `enchantMods`,
    `runeMods`, `bondedMods` and `grantedSkills`, with GGG markup stripped. Every kind but explicit gets a prefix
    (`implicit: `, `enchant: `, `rune: `, `bonded: `, `granted: Grants Skill: ...`), and ItemMod flags add theirs
    (`crafted: `, `desecrated: `, `fractured: `, `mutated: `). `flags` holds the item bools sanctified, desecrated, mutated,
    fractured, mirrored, doubleCorrupted, split. `runes` holds socketed runes/soul cores by base type, socketed jewels as `Label {mods}`.
  - Left out (volatile): experience, ids, icons, w/h, x/y (except for the slot), properties other than Quality (and gem Level),
    additionalProperties, requirements, flavour/description text, item level, frameType/frameTypeId, `current`, `metadata`.
  - A skill's `key` is its gem name; duplicates of one gem are ordered by content and keyed `Name`, `Name #2`, ...
    Gem level is ImportTab's: the "N Levels from Gem" value when the API lists it, else the Level property. `corruptLevel` is
    the "N Levels from Corruption" value (0 when absent) and `corrupted` the gem's `corrupted` bool; both are part of the identity.
- `Serialize(model)`: deterministic string (sorted keys), identity fields only (no name, league or realm).
- `Hash(model)`: hex sha1 of `Serialize(model)`.
- Helpers: `SlotKey(inventoryId, x)`, `CleanText(text)`, `SLOT_MAP`, `SLOT_ORDER`, `CompareSlots(a, b)` (display order of slots).

**Stats.lua** (pure)
- `LIST`: ordered `{ key, label, fmt = "d"|".1f", lowerIsBetter?, percent?, showPct? }`: DPS, TotalEHP, Life, EnergyShield, Mana, Spirit,
  Fire/Cold/Lightning/ChaosResist (percent), Armour, Evasion, Str, Dex, Int. `BY_KEY[key]` gives the entry.
- `Extract(output)`: takes `build.calcsTab.mainOutput` and returns a flat `{ key = number }`, rounded to the display precision;
  `DPS` is FullDPS when present and > 0, otherwise CombinedDPS (TotalDPS if there is no CombinedDPS).
- `Deltas(prev, next, list?)`: list of `{ key, label, from, to, delta, pct, better, showPct }` for changed stats only, in LIST order.
  A stat changed when its displayed value changed; `pct` is nil when `from == 0`; `better` follows `lowerIsBetter`.
  Stats missing on either side are skipped.
- `Format(key, value)`: display string ("1,234", "857.4", "75%"). Also `FormatDelta(key, delta)` ("+66", "-5%"),
  `FormatPct(pct)` ("+12.3%"), `FormatDeltaLine(delta, arrow)` ("Life 1,234 -> 1,300 (+66)", "DPS 857.4 -> 977.3 (+119.9, +14.0%)").

**Diff.lua** (pure)
- `Compute(prevModel|nil, nextModel, opts)`, where `opts.nodeName(id)` returns a display name or nil (then `#<id>`). Returns
  `{ initial, empty, level = {from,to}?, class = {from,to}?, alternateAscendancy = {from,to}?,
  passivesAdded = {{id,name,attribute?}}, passivesRemoved = {...}, attributeChanges = {{id,name,from,to}},
  weaponSetChanges = {{id,name,from,to}} (0 = main tree), questStatsAdded = {...}, questStatsRemoved = {...},
  items = {{ slot, kind = "added"|"removed"|"swapped"|"modified", from, to, fromItem, toItem, modsAdded, modsRemoved,
  runesAdded?, runesRemoved?, flagsAdded?, flagsRemoved?, qualityFrom?, qualityTo?, corruptedFrom?, corruptedTo?, isJewel }},
  skills = {{ kind = "added"|"removed"|"changed", key, name, supportsAdded, supportsRemoved, supportsChanged?, levelFrom, levelTo, qualityFrom, qualityTo,
  corruptLevelFrom?, corruptLevelTo?, corruptedFrom?, corruptedTo? }},
  current = { level, class, passives, items, jewels, skills } }`.
  - `from`/`to` of an item change are labels ("Doom Crown, Jade Tiara"); `fromItem`/`toItem` are the model Items.
    Jewels are diffed with the items (slot `Jewel <x>`). Swapped = other name, base type or rarity; else modified.
  - Passive names of attribute nodes get the chosen attribute: "Attribute (Strength)". Passive lists are sorted by node id.
  - Initial (`prev == nil`): everything is added, `level = { to }`, `class = { to }`. `empty` is never true for an initial diff.
- `Summarize(diff, prevStats|nil, nextStats|nil, opts?)`: `{ headline, lines = {...}, deltas = Stats.Deltas(...) }`, e.g.
  headline `"Lv 61 | Helmet swapped | Ring 1 modified | Fireball changed | +1 skill | DPS +14.0%"`, lines
  `"Helmet: Doom Crown, Jade Tiara -> Gale Crown, Desert Circlet"`, `"Ring 1 gained: +15% to Chaos Resistance"`,
  `"Passives +2: Affliction Enforcer, Elemental Ailment Chance"`, `"Fireball: corrupted, +1 level from corruption"`,
  `"Life 1,234 -> 1,300 (+66)"`.
  Initial: headline `"Initial snapshot: Lv 60 Infernalist, 51 passives, 13 items, 3 skills"`, lines = headline + current stat values.
  Nothing changed: `"Lv 60 | no changes"` (or `"| stats changed"`), line `"No build changes"`.
  Text is plain ASCII, no color codes: separator `Diff.SEP = " | "`, arrow `Diff.ARROW = " -> "` (PoB's bitmap fonts have no
  middle dot or arrow glyph); `opts.sep` / `opts.arrow` override them. More than `Diff.HEADLINE_MAX_ITEMS` (3) item changes
  read "N items changed" in the headline.

**SnapshotStore.lua**
- `SafeName(charKey)`; `charKey = realm .. "/" .. name` (character names are unique per realm). Non `[%w-_]` become `_`.
- `Open(rootDir, charKey, opts)`: `opts = { codec = { compress, decompress }, makeDir, now, open, listFiles }`. The default
  codec is `Deflate`/`Inflate`; every compressed write is checked by a round trip, with a fallback to raw storage, because headless
  `Deflate` returns `""`. Creates `rootDir` and the character folder with `makeDir` (default `MakeDir`; parents of rootDir are the caller's).
  `open` (default `io.open`) is used for all file access; `listFiles(dir)` (default `NewFileSearch`) only to rebuild a lost index.
- Layout: `rootDir/<SafeName>/index.json` (dkjson, `version = 1`, the entries), `state.json` (dkjson, `version = 1`, `meta`),
  `<id>.char.json[.z]`, `<id>.xml[.z]`, with ids like `"000001-20261205-201500"` (sequence + UTC time; `TimeOfId(id)` reads it back).
- Writes: data goes to `<file>.tmp`; the write and close results and the size on disk are checked, and on any failure the old file is left
  alone and the call returns nil, err. Then `os.remove(file)` + `os.rename(tmp, file)` (Windows' rename does not overwrite).
- Loading: `index.json`; if it is missing or unreadable, `index.json.tmp` (what an interrupted replace leaves) is renamed into place
  (`store.recoveredFrom = "tmp"`); failing that, the entries are rebuilt from the `<id>.char.json[.z]` files, with hash, level, class
  and league recomputed from the JSON and a minimal summary (`recovered = true`, `store.recoveredFrom = "files"`). An unreadable
  index.json (or another version) is renamed to `index.json.bad-<UTC time>` (`store.badIndex`). A new id never reuses the name of a file
  still on disk.
- `store:Add{ time, hash, level, class, league, summary, stats?, charJson, xml? }` returns an entry (`pending = xml == nil`), or nil, err
  (and adds nothing). `charJson` is the response text (a table is JSON encoded). Entry fields: `id, seq, time, hash, level, class, league,
  summary, stats, pending, charFile, encoding ("deflate"|"raw"), xmlFile?, xmlEncoding?, failed?, failedTime?`.
- `store:Update(id, { xml?, stats?, summary?, failed? })` returns the entry, or nil, err (and changes nothing). Writing `xml` clears
  `pending` and `failed`. `failed = "message"` records a failed import with `failedTime`; `failed = false` clears both.
- `store:List()` (newest first), `Latest()`, `Get(id)`, `Pending()` (pending and not failed, oldest first), `Failed()` (failed, oldest
  first), `LoadXML(id)`, `LoadCharJSON(id)` (nil when there is no such entry or file), `LastHash()`.
- `store.index.meta` (`lastChecked`, ...) is kept in `state.json`, not in index.json, so a poll that finds no change never rewrites the
  index. `SetMeta(t)` merges `t` into `store.index.meta` and writes `state.json` (returns true or nil, err). Meta that an older index.json
  kept inline is still read.

**Manager.lua** (one per PoB process; can be injected for tests)
- `new(main, opts)`, with `opts = { api, now, userPath }`; `settings = { clientId = "pob", pollIntervalSec = 300, characters = { [charKey] = { realm, league, name, buildFile, enabled } } }`,
  stored at `<userPath>/LiveSync/settings.json`. It never writes anything until something is linked or a setting changes.
- Engine: `OnFrame()`, `HandleResponse(charKey, body, errMsg)` (returns `"changed"|"unchanged"|"error"`),
  `Track(link, buildFile)`, `Untrack(charKey)`, `AttachBuild(build)`, `MaterializeNext(build)` (returns true if it imported one).
- Used by the UI:
  - `Now()`, `IsAuthenticated()`, `Login(callback(ok, err))`
  - `FetchCharacterList(callback(list, err))`, where `list = {{ name, league, class, level, realm }}` and `err` is `"noauth"`, `"ratelimited"` or a message
  - `LinkBuild(build, { realm, league, name })` (saves an unsaved build as `Live - <name>.xml`, tracks it, syncs now), `UnlinkBuild(build)`
  - `SyncNow(charKey)`
  - `Status(charKey)`, which returns `{ state = "idle"|"fetching"|"waiting"|"backoff"|"noauth"|"error"|"disabled", lastChecked, nextPoll, lastError, lastChange, pendingCount, snapshotCount }`
  - `GetStore(charKey)` (read access to `List`/`Get`)
  - `DiffSnapshots(charKey, baseId, targetId)`, which returns `{ headline, lines }` (stat deltas when both have stats)
  - `BranchSnapshot(charKey, id, buildName)`, which returns `path, buildName` or `nil, err`; the UI then calls `main:SetMode("BUILD", path, buildName)`
  - `settings.pollIntervalSec`, `SetPollInterval(sec)`, `settings.clientId`, `SetClientId(id)` (logs out when the id changes)

**Importer.lua**: `Apply(build, char)` sets the import tab's clear options, imports items and skills, then the tree and jewels,
recalculates synchronously, and returns `stats, xml`.

**BuildLink.lua**: one per open build, created by `Manager:AttachBuild(build)` as `build.liveLink`.
- It is the saver for the `<LiveSync>` build section (`build.savers["LiveSync"]`): attributes `realm`, `league`, `character`
  for a live build, or `branchOf` + `fromSnapshot` for a branch. An unlinked build writes an empty element.
- `IsLive()`, `CharKey()`, `link = { realm, league, name }|nil`, `branchOf`, `fromSnapshot`.
- Adds the **Live** sidebar button (`build.controls.modeLive`, next to Compare) that sets `build.viewMode = "LIVE"`.
- `OnBuildFrame(viewPort, inputEvents)`: materializes one pending snapshot per frame (live builds only, no popup open),
  warns once when the live mirror's tree or items are edited (offering a branch), and draws the tab when
  `build.viewMode == "LIVE"`. It creates the `LiveSyncTab` lazily, the first time the tab is shown.

**LiveTab.lua**: class `LiveSyncTab` (`ControlHost`, `Control`), constructed as `new("LiveSyncTab"):LiveSyncTab(build, manager)`,
and drawn with `Draw(viewPort, inputEvents)`. It is UI only: it talks to the manager API above and to `build.liveLink`.

**UI requests** (from the Live tab; the Manager already behaves this way, the contract above doesn't say so yet):
- `FetchCharacterList` passes a third argument on `"ratelimited"`: `retryAt`, the time (in `Now()` units) when a retry is allowed.
  The tab shows "try again in Ns" when it is there, "in a minute" otherwise.
- `Login` reports a login that wasn't completed (timeout, closed browser) as `callback(false, "No auth token")`
  (`api.ERROR_NO_AUTH`); the tab shows it as "not completed", not as a failure.
- Snapshot ids are opaque strings (`"000012-20251205T160000Z"`); the tab never parses them and shows the snapshot's `time` instead.

**Engine additions** (backward compatible with the contracts above):
- `Manager.new(main, opts)` also takes `opts.rootDir` (store root, default `<userPath>LiveSync/characters/`) and `opts.makeDir`
  (default `MakeDir`). Folders are made one level at a time, before the first write or the first `GetStore`. If a module
  can't be loaded, the manager is disabled (`manager.broken`), PoB keeps working and `Status()` reports `"error"`.
- Scheduling: one request in flight overall, dropped after 180 s without an answer. The limiter is asked first
  (`NextRequestTime`), so a request it would refuse is never sent and isn't counted as a failure. Failures back off
  `min(interval * 2^(failures-1), 3600)`; a 429 waits for `max(limiter time, backoff)`. Every 4xx except 429 counts toward
  GGG's invalid request threshold: after 3 in a row the character is halted (`settings.characters[key].halted = message`,
  `Status().state = "error"`), until `SyncNow` (which allows one more try) or a relink. API error bodies
  (`{"error":{"message":...}}`) become `Status().lastError`.
- Tokens: after every answer, and at the top of every `OnFrame` (a cheap compare, so refreshes made by ImportTab's downloads are
  saved too), if `main.api.authToken ~= main.lastToken` the manager calls `main.api:UpdateMain()`. Refresh tokens rotate and are
  single-use, and `DownloadWithRateLimit` drops PoEAPI's "settings changed" flag.
- Token refresh: upstream `ValidateAuth`/`DownloadWithRefresh` log out on *any* refresh error, network errors included (a laptop
  waking after the 10 h expiry would be logged out for good). So before a poll, when `api.refreshToken` exists and `api.tokenExpiry`
  is less than 60 s away, the manager refreshes itself (`Manager:RefreshToken`, one at a time, no poll meanwhile, dropped after
  180 s): a 4xx answer is a rejection and logs out (`ResetDetails`, unless another refresh rotated the token meanwhile); any other
  error, an unreadable answer or one without `access_token` keeps the tokens, sets `"waiting"` with lastError
  "Couldn't refresh the login (network): ..." and retries after `max(60, backoff)` (`SyncNow` retries at once). The 60 s margin
  keeps `ValidateAuth` from refreshing again inside `DownloadCharacter`. **Residual race:** ImportTab's `RefreshAuthStatus` or
  its own downloads still refresh through `ValidateAuth`. If one of them refreshes with the same refresh token within the same
  second as the manager, one side gets a 400. The manager then keeps the other side's rotated tokens (it only logs out when the
  rejected token is still the current one), but if ImportTab's refresh is the one rejected, upstream logs out.
- Sleep: a gap of more than 60 s between two `OnFrame` calls means the computer slept; every next poll moves to at least 30 s later.
- `FetchCharacterList` drops `retryAt` when it is the limiter's "another request in flight" placeholder (more than 7 days ahead).
- `settings.characters[key]` may also hold `class` and `halted`.
- `Manager:BranchBuild(build, buildName?)` branches the current (possibly edited) state of a live build, `fromSnapshot` = its
  latest imported snapshot. `BranchSnapshot` names branches `<name> Lv<level> #<seq>` by default; names get " (2)", " (3)"...
  when the file exists.
- `Manager:HasPending(charKey)` (cached), `Manager:IsMirrorFile(charKey, file)`, `Manager:OnLiveBuildLoaded(link)` (from the saver's
  `PostLoad`). The link travels inside the file, so copies carry it too; only the tracked file stays live (paths compared with
  `/` for `\` and in lower case):
  - no `dbFileName` (an import code, an unsaved copy): demoted to a branch (`branchOf = charKey`, no `fromSnapshot`, `demotedFrom = charKey`);
  - character not tracked at all: tracked again with this file (the settings were lost);
  - tracked with this file: live;
  - tracked with another file that no longer exists (renamed or moved in the build list): this file is adopted as the mirror;
  - tracked with another file that exists (Save As, the build list's Copy): demoted.
  `OnBuildFrame` also demotes a live build (in memory, `build.modFlag` set) when its `dbFileName` stops matching the tracked file (Save As).
- BuildLink: `SetLink(link)`, `ClearLink()`, `Demote()`, `demotedFrom`, `importing` (true while the manager imports into the
  build). After each import the manager clears the tree, spec and items mod flags, sets `build.modFlag` and takes a new baseline.
- Edit warning: content based. `BuildLink:Signature()` is the allocated nodes and attribute overrides of every tree plus the raw
  text of the item in every slot of every item set; the baseline is taken after each import and on the first frame of a live
  build. The warning shows only when the tree/spec/items mod flags are set **and** the signature differs from the baseline,
  checked at most once per second (by `manager:Now()`) while the flags are set. Viewing weapon set II or switching item sets or
  trees sets the flags (`AddUndoState`) but changes no content. The warning offers **Branch**, **Unlink** and Cancel, waits until
  no popup is open, and switches to the branch from `OnBuildFrame` on the frame after the click (setting `build.abortSave` from
  a popup button would close the build in non-dev mode).
- A snapshot whose import raises an error is marked `failed` in the store (`store:Update(id, { failed = message })`, and for the
  session in `failedImports`), so `Pending()` skips it, now and in later sessions; `Status().lastError` says why, the Live tab
  shows it as "(import failed)" and it can't be branched. When no importable snapshot is left after a failure, the build is put
  back so a half-imported state is never saved: the newest imported snapshot's raw JSON is applied again (`Importer.Apply`,
  the store is not touched) and the build saved; with no imported snapshot, the build is reloaded from its file
  (`build.abortSave = true`, `main:SetMode("BUILD", dbFileName, buildName)`).
- When the manager is broken, `AttachBuild` switches a build saved on the Live view to the Tree view and registers a pass-through
  `LiveSync` saver that writes the loaded attributes back unchanged.
- The `main:Init` hook wraps `LoadModule(...).new(self)` in `pcall`, so a broken or missing Manager.lua only logs
  "LiveSync disabled". In that case no `LiveSync` saver exists and saving a live build drops its link.

### Auth

The fork reuses PoB's OAuth client `pob`. The client id can be changed in the Live tab settings, for a client registered
with GGG. Changing it logs out, because refresh tokens are bound to the client that issued them. A custom client needs
`http://localhost` redirect URIs registered (LaunchServer.lua listens on a local port) and the `account:characters` scope.

Facts from GGG's developer docs (checked 2026-12-05):

- **Registration:** the docs currently say "We are currently unable to process new applications". Existing apps are managed at
  pathofexile.com/my-account/applications. A desktop app must be a **public** client (PKCE, local redirect URI).
- **Token lifetimes:** a public client gets a 10 h access token and a refresh token that lasts 7 days.
  - Refresh tokens rotate and are single-use.
  - The rotated token keeps the original expiry, so the user has to authorize again every 7 days.
  - Upstream's `DownloadWithRateLimit` drops the `updateSettings` flag, so the Manager persists the rotated token itself
    (`PersistToken` after every answer). Without that, a restart would reuse a dead refresh token.
- **Request limits:** every 4xx answer counts toward an "invalid requests" threshold that can restrict the app or the user.
  That is why the Manager halts a character after 3 client errors in a row.
- **User-Agent:** GGG asks for `OAuth <clientId>/<version> (contact: ...)`. Upstream PoB doesn't set it. Worth adding when a
  registered client is used.

## Later (designed for, not built)

- **Compare a planning branch with the live character.** Branches record `branchOf`/`fromSnapshot` in their `<LiveSync>`
  section, so a branch can find its character's latest materialized snapshot XML and load it into the
  Compare tab (which already takes build XML).
- **Stat timeline chart.** Each imported index entry carries `time`, `level` and the `Stats.LIST` values, so a chart can read
  `index.json` alone, without inflating any XML. Pending entries have no stats yet and are skipped.
- **Tauri UI with PoB as a headless engine.** The store is plain files plus JSON; CharModel, Diff, Stats and the store have no UI
  dependencies; `Importer.Apply` runs under `HeadlessWrapper.lua` (the integration spec exercises it there).
  A Tauri shell can read the store directly and drive Importer and Diff through mlua.
