# app/: the fork's own app

Fork-only code. Upstream never touches this folder, so it can't cause merge conflicts.

It holds three pieces:

- **The window** (`src/`, `src-tauri/`): a new user interface for Path of Building, built with Tauri: the
  build's stats, gear, passive tree, skills, calculations and configuration side by side in one window.
- **`engine/`**: a Rust program and library that runs Path of Building's calculations on every CPU core at
  once. The window gets all its numbers from it.
- **`gameart/`**: a Rust library that reads the game's own pictures and fonts from the player's Path of Exile 2
  install, so the window can show items, gems and skills the way the game does.

## The window

What it does today:

- **Manages builds as PoB's build list does.** The Builds button opens the builds in the folders PoB saves to,
  drawn like the game's character select: each build with its class art, level and class. New, New Folder,
  Copy, Rename and Delete; sorting by name, class, last edited or level; a search that also takes PoB's
  `class:` filter and looks in the folders inside; folders, with the path ("Builds ▸ League") to go back up.
  A build or folder moves by dragging it onto a folder or onto the path, or with `Ctrl+X` and `Ctrl+V`. Files
  and folders are named and placed as PoB's own window does it, so each window sees what the other made.
  Delete asks first and sends to the recycle bin. Builds also open from a build file anywhere or from a pasted
  build code. The build the tests use is always listed as "Sample build".
- **Logs in to Path of Exile.** The Log in button in the top bar opens GGG's OAuth page in the browser and
  saves the read-only tokens and account name in PoB's Settings.xml, with the same login PoB uses. While logged
  in it shows `Hi, <name>` and a Log out button, and stays logged in between starts until you log out or the
  refresh token expires (about a week). Under Builds, **Grab my character** lists your characters and applies
  the chosen one to the open build (or a new build), keeping planned changes; the Character tab and the
  assistant's `pull_character` tool read the same login.
- **Sets the class, ascendancy and level** of the open build, in the top bar, as PoB's top bar does: a class
  change that would cut the tree off asks whether to reset the tree or connect a path to the new start, as PoB
  asks. A new build (New) is PoB's empty build, at level 1 without an ascendancy.
  A link pasted there works too: a link to any site PoB's Import tab knows (pobb.in, pob.codes, poe.ninja,
  Maxroll's Path of Building links, poe2db, Pastebin, Rentry), or a page that links to one build on such a site
  or shows its code, such as a Maxroll build guide with a "Path of Building" button. The build is downloaded
  only then. Mobalytics pages and Maxroll's planner hold no Path of Building code, and the window says so and
  what to paste instead.
- **Opens the game's build planner files** (`.build`, JSON), from a file or pasted into the code box. One file is
  one build: class and ascendancy (matched by name, ignoring case), passives with their weapon sets, skill
  groups with supports, and items on their slots (read from the file's item text: all mods become explicit
  mods). Anything PoB can't take (a gem, ascendancy, passive or item it doesn't know, a passive that doesn't
  connect to the class) is shown after opening and written into the build's Notes. A guide of several files
  (stages) opens one file at a time; making loadouts of them is not done. The work is `buildfile` in
  `src/Ext/Engine/BuildFile.lua`; the Rust side hands the file to it and loads the XML it returns.
- **Keeps the build's numbers in view.** The Stats pane is PoB's sidebar of stats, with the main skill above
  it and, for DPS, life, energy shield, mana and effective HP, the change against the build as it was opened.
  When PoB splits the main skill into parts (Hexblast's "Curse at least half expired", a secondary explosion),
  "Skill part" under the main skill lists them by name, as PoB's sidebar does; choosing one recalculates the
  build, the Calcs pane included, and is saved with the build as PoB saves it.
- **Shows the parts of the build side by side.** The window is a workspace of eight panes: Stats, Gear, Tree,
  Skills, Best next nodes, Calcs, Config and Stash. The first arrangement is chosen from the width of the window.
  Stats starts as a column on the left. On the widest screens every other pane has its own column too; with
  less room panes stack (the tree over the skills, the calcs over the config) and then share a box as tabs.
  The tree starts in a box of its own. Best next nodes starts closed, also from a saved arrangement: it is
  node power, which is off when the app starts (below).
- **Lets you arrange the panes.** Drag a tab onto another box's tabs to share that box, or onto the edge of a
  box to split it. Drag the borders between boxes. Each box's header has "+" (add a closed pane as a tab),
  maximise, and a menu to pop the box out into a window of its own, float it over the others, dock it back
  in the main window, or close it. A popped-out window can go to another screen, and its tabs can be dragged
  back to the main window. A box docked back goes back where it was: into its place when it comes from a
  window, beside the box it was next to when it was floating (or to the right edge, when that was between
  two columns of stacked boxes). When a box leaves or comes back, only the tree changes width: the other
  columns keep theirs, and a box that comes back has the width it had. The Layout menu in the top bar shows
  or hides each pane, and "Reset layout" goes back to the arrangement for the window's width. Until you
  change the arrangement it follows the window's width; after that it is saved, pop-outs included, and comes
  back when the app starts.
- **Has layout tabs.** The top bar shows a tab for each layout: a named arrangement of the panes. A click
  switches the whole window to it, in a moment and without touching the build, node power, undo or the
  engines: only where the panes are changes. A layout keeps its own panes, box sizes, tabs, floating boxes
  and pop-out windows. Switching closes the pop-outs of the layout you leave and opens those of the one you
  enter. Two layouts come with the app. **Workspace** is the arrangement above, chosen by the window's width.
  **PoB classic** is PoB's own window: Stats is a column on the left, and Tree, Skills, Gear, Stash, Calcs and
  Config share one big box as tabs, in that order, with Best next nodes as a tab after them that starts
  closed. "+" at the end of the tabs adds a
  layout copied from the one in use. A tab's menu (right click, or the dots on the tab in use; double click
  renames) renames, duplicates, resets (back to the arrangement it came with) or deletes it. Deleting one of
  the two that come with the app asks first, and the last layout can't be deleted. The Layout menu acts on the
  layout in use. The layouts and the one in use are saved and come back when the app starts. An arrangement
  saved before there were layouts becomes the Workspace layout.
- **Has PoB's own window too.** "New UI | PoB UI" in the top bar switches between the panes and Path of
  Building's own window, which then fills everything under the top bar. It is PoB's real window, drawn by
  PoB's Lua in the first engine, so it looks and works like PoB: its tabs, sidebar, tree, popups and keys
  (`Ctrl+Z` is PoB's own undo there). An edit made in it reaches the panes, the top bar's Undo and Save as.
  PoB's "<< Back" opens the window's Builds list, which opens a build in every engine. The panes keep their
  places while it is shown, and it draws nothing while hidden. The choice is saved.
- **Shows the game's own pictures.** Item art, skill icons, gem art, the frames of the game's interface and
  its Fontin fonts are read at run time from your own Path of Exile 2 install, on the same PC. None of them is
  in this repository or shipped with the app. It needs the Steam version of the game (the standalone client
  keeps its files in one `Content.ggpk`, which can't be read yet); if the app doesn't find the install, set
  `POE2_PATH` to the folder the game is in. On a Mac it also looks in `~/Library/Application Support/Path of
  Exile 2`, where the Mac client is expected to keep the game, as Path of Exile 1's does (not checked on a Mac
  yet). Without the game every pane falls back to a text look and the app still works.
  The tree's own artwork is PoB's, from its `src/TreeData/`, and doesn't need the game.
- **Draws the passive tree with the game's artwork**, the way PoB draws it: node icons and frames, the
  connections, class and ascendancy art, jewels in their sockets. Drag to move, wheel to zoom, `/` to search
  node names and text.
- **Switches between saved passive trees.** When a build has more than one, the Tree list in the tree's
  toolbar selects one by name. Switching updates the tree and every pane, and keeps each tree's edits and
  jewels. Skill, item and config sets saved under the tree's name (a PoB loadout) switch with it. Undo and redo start again when switching. Save As keeps every tree and the selected one.
- **Puts the build's ascendancy in the middle of the tree.** Once the build has an ascendancy, its nodes are
  drawn in the centre circle and the other ascendancies are hidden.
- **Ranks nodes by what they would add when asked** (PoB's node power, like its "Show Node Power"). It is off
  when the app starts, and nothing is ranked while it is off. The "Power" button in the tree's toolbar and the
  `P` key turn it on; the "List" button next to it opens the best next nodes and turns power on, and turning
  power off closes the list.
- **Marks every node by what it would add** with a ring around it, while power is on. "Rank by" picks the
  stat; the default is PoB's combined offence/defence view, with an orange ring for the gain in DPS and a
  thinner blue one for the gain in defence. Brighter is more. Zoomed out, the rings become dots and the
  build's own path is drawn in gold, because PoB's art for the connections gets thinner than a pixel there.
- **Shows what a node would change.** Hovering a node shows, besides its text, what PoB says allocating it
  would change: for the node alone and with the whole path to it. For an allocated node it shows what the
  build would lose without it, and without what depends on it. Nothing in the build changes.
- **Lists the best next nodes** (node power on), ranked per passive point, by whole path, or by the node alone. The list can be
  narrowed to nodes within a few points, and to small, notable, keystone or ascendancy nodes. The five best
  carry their rank on the tree. Click a row to find the node; hovering shows the path a click would allocate.
- **Edits the tree**: click a node to allocate it with the path to it, click an allocated node to remove it and
  what only it connects. Str/Dex/Int above the tree sets what the "+5 to any Attribute" nodes on a new path
  become.
- **One undo history.** Tree edits, gem and skill group edits, item edits, the main skill and its part, configuration changes and the class,
  ascendancy and level share one history: Undo (`Ctrl+Z`) and redo (`Ctrl+Y` or `Ctrl+Shift+Z`) step through
  them in the order they were made. Reset goes back to the build as opened.
- **Gear**: the build's equipment as the game's inventory. The paper doll shows the weapon sets (I and II, and III
  when the build has a third set; the one PoB's calculation uses is marked), each item's art at its own size on a slot tinted by its rarity, rune sockets,
  the flasks and charms (a charm beyond the slots the belt gives is shown locked) and the tree's jewel sockets.
  Pointing at an item previews it and a click pins it. The tooltip is the game's frame around PoB's own tooltip
  text, ending with what the build would gain or lose without the item ("Without it" and "With it"). Items are
  put in from the Stash: while an item from it is held, the slots it can go in are lit.
- **Stash**: the build's items, PoB's uniques, PoB's rare templates and the items shared between builds, as tabs
  of the game's stash. Every tab is a list with a row per item: its picture, its name in its rarity's colour, its
  base and the slot it goes in. A narrow pane leaves out the slot, then the base. Only the rows in sight are drawn,
  so a list has no limit. The tabs have PoB's own filters, search and sorting (the uniques also by what a stat
  of the build would be with each, worked out across the engines), and the build's tab has PoB's loadout filter, Sort, Del Unused and Del All. Pointing at an item shows
  PoB's tooltip with what equipping it would change in each slot it fits, asked for once the pointer stays on
  it. To equip an item: click it to pick it up and click a lit slot of the Gear pane, drag it onto one, or
  Ctrl+click it as in PoB (Ctrl+Shift+click: the second ring slot). A picked-up item can also be added to the
  build without equipping it, shared, or deleted. Undo takes any of it back. The shared items are the ones in
  PoB's own `Settings.xml` (in `Documents/Path of Building (PoE2)/`, or PoB's own folder when only that one
  has settings), so PoB's window has the same ones.
- **Item viewer**: PoB's item viewer (the right half of its Items tab) and its windows, in a window of the game's
  look over the app. "Craft item…" in the Stash's build tab opens PoB's Craft Item window (rarity, name, type, and
  the base with its tooltip); "Create custom…" opens PoB's text window, which reads an item's text with PoB's
  parser; Ctrl+V anywhere outside a text field does the same with an item copied in the game (Ctrl+C on it there).
  "Edit…" on the item shown in the Gear pane, or on an item picked up in the Stash, opens that item. With an item
  in it, the window has PoB's controls on the left, part by part: variants, rune sockets, Anoint… and Corrupt…,
  quality, catalyst, runes (with their pictures), the affixes of a crafted item with each one's tier and roll,
  custom modifiers (Add modifier…, Remove) and the rolls of the other lines. On the right is PoB's tooltip for the
  item, with what equipping it in each slot would change; a click on a line switches it off and on, as in PoB. A
  list shows PoB's tooltip for the choice under the pointer (an affix: what adding it would give; a base: the
  base). The lines PoB can't read are listed under the tooltip: they count for nothing. "Add to build" (or "Save"
  for an item of the build, which puts it back in its place) and "Equip in …" are one edit each, undone with the
  others. "Edit text…" opens PoB's text window for the item.
- **Skills**: each skill group is a row in the style of the game's Skills panel: the skill's icon, level and
  quality, and the support gems in their sockets with the game's art. The main skill shows its DPS; "Set main"
  on another group makes it the main skill, and the sidebar and node power follow. A click on a socket opens
  the gem picker for it, "+" is a new socket, "Add a skill" starts a new group, and a right-click takes a gem
  out. A skill that an item or the passive tree grants shows where it comes from; the granted gem itself can't
  be changed, but it takes supports like any other, as in PoB.
- **Gem picker**: a window in the shape of the game's Gemcutting window, with its tabs (Elemental, Occult,
  Primal, the weapon classes, Equipped Gems, All Gems), tiers, Skill / Spirit / Support, and a search. Under
  each gem is what it would change in that socket: PoB's own "sort gems by DPS" numbers, worked out for every
  gem at once across the engines (559 supports in about 0.2 s on 8 engines). Rank by any stat PoB's gem list
  offers, sort by tier or by change, choose the gem level the numbers are for, and hide unusable gems. A gem's
  tooltip is PoB's own. A click puts the gem in, and undo takes it back.
- **List view of Skills and Gear**: PoB's own Skills and Items tabs, as plain text lists with no pictures, for
  people who know PoB. Two buttons in the top bar, next to the layout tabs, switch the whole window: "Game look"
  (pictures, the start) and "PoB look" (lists). The choice is the same in every layout, and it comes back
  after a restart (local storage, `pob.look.v1`).
  - Skills: the socket groups ("(Active)" for the main skill, "(Disabled)", "(FullDPS)"), with New, Delete All
    and Delete. A click selects a group, a right-click makes it the main skill, `Ctrl` with a click switches it
    on or off and with a right-click switches its Full DPS box. The selected group's Label, Set 1, Set 2, Enabled
    and "Include in Full DPS", then its gems: × takes one out, the name box finds and picks a gem, Level and
    Quality have − and +, and Enabled. The name box opens PoB's text list, names coloured by attribute (red,
    green, blue), filtered by PoB's Gem Options box under the groups. With "Sort gems by DPS" on, the gems
    that change the chosen stat come first, best first, with PoB's marks (green better, red worse, yellow no
    change), from the same gem power as the gem picker; the engines only work that out while the list is open.
  - Gear: "Equipped items:" with the Weapon Set I/II switch, then a row per slot PoB shows (weapons, armour,
    jewellery, belt, flasks and charms with their Activate boxes, the tree's jewel sockets), each a dropdown of
    the build's items that fit, names coloured by rarity. Items can be put into slots and taken out, not
    created or changed. While an item from the Stash is held, the slots it can go in are tinted green, as PoB
    tints them while an item is dragged, and a click or a drop there puts it in.
  - Hovering a gem or an item, in a row or in an open list, shows the game's tooltip, then PoB's differences:
    "Selecting this gem will give you:" or "Equipping this item in Gloves will give you:", each stat with its
    change and percentage, green when better and red when worse. `Ctrl+D` hides and shows the differences.
  - The lists follow PoB's look on purpose: its font, its colours, black boxes with grey frames. Panes in list
    view fetch and decode no pictures; only a tooltip shows the game's frame.
- **Calcs**: the sections of PoB's Calcs tab, with a filter and sections that open and close.
- **Config**: the options of PoB's Configuration tab that apply to the build (the enemy, charges, conditions,
  quest rewards), shown by PoB's own rules, with a filter and a switch that shows only the options that were
  changed. Changing one recalculates the build; a gold mark shows what differs from PoB's default.
- **Uptimes**: the "%" button beside a ticked option or a number (it shows when the pointer is on the option)
  sets how much of the time it holds. A ticked
  option gets a percent ("Do you have Onslaught?" 40% of the time). A number gets a spread of values, each for
  a share of the time adding up to 100% (combo 0 for 30%, 5 for 70%). The build is then worked out in every
  combination of those states, each by PoB's own calculation with the options set that way, and the Stats and
  Calcs panes show DPS and the other per-second numbers as the average of the states, each weighted by its
  share of the time. A note over the numbers lists the uptimes, and "≈" marks each number that differs from
  PoB's own. Life, defences and everything that isn't per second stay as the options are set. It is an
  approximation: the uptimes are taken to hold independently of each other, and some effects don't add up
  linearly. Node power, gem rankings and item rankings average over the same uptimes (and the Planner's shared
  combat profile). Uptimes are saved with the build
  (see "Uptimes" below) and aren't part of undo.
- **Has a Planner** (the Planner button in the top bar) with ten tools:
  - **What's wrong?** flags missing attributes, uncapped resistances, supports that apply to nothing, unread item
    lines, disabled skills and mechanics PoB approximates (triggered skills assumed self-cast, averaged uptimes,
    custom configuration mods).
  - **Best upgrade** ranks passive nodes, stash or named items and (optionally) gems by the gain in a chosen stat and
    cost, under a budget and limits: keep or cap resistances, keep block, life or effective hit pool, and a simple
    playstyle that avoids triggers or temporary conditions. Item prices are entered as name/id = cost; listings
    from the Trade tab can be priced too.
  - **Saved setups** stores the whole build — gear, gems, tree, configuration, uptimes and combat profile — under a
    name ("current", "cheap upgrade", "goal"…) in the build's own `<SlopSetups>` section. Switching applies the build
    parts (tree, items, skills, configuration, level) in one undo step; uptimes and combat profile switch with it but
    aren't part of undo.
  - **Transition** plans an ordered route from the open build to a saved setup: passive refunds first, levels needed
    for the target tree, items to get and equip before switching, passives nearest the current tree, gems and
    configuration.
  - **Trade** turns an upgrade target (a slot or pasted item text) into PoE 2 trade filters and a shareable search
    URL, then simulates pasted listings in that slot with PoB's calculator before buying.
  - **Crafting** reads an actual item and lists useful next steps, rune and affix outcomes calculated on the build,
    unread lines, and when buying a finished item makes more sense.
  - **Compare** loads poe.ninja, pobb.in, Maxroll or other links/codes into an isolated engine under your
    Configuration tab and shows the gap's causes by swapping items, tree/class, skills and level one at a time.
  - **Character** refreshes gear, gems and passives from your Path of Exile 2 character (using the login saved in
    PoB's Settings.xml, or pasted character JSON). The first refresh records the character as the base; later
    refreshes reapply changes you made since (items, passives on the active tree spec, gem shapes and rolls,
    configuration, level, and the main skill group). A Knight's Squire's items from the API's `squire` list go into a
    `Squire` item set that the Summon Squire companion uses, with the skills socketed into Summon Squire. The
    assistant's `pull_character` tool reads the same character through the API without changing the open build.
  - **Combat settings** picks one mapping/boss (Pinnacle or Uber) profile and optional Configuration overrides for
    node power, gem rankings and unique comparisons; the Config pane's uptimes are averaged into all three.
  - **Assistant** shows the local-only HTTP/MCP endpoint (`GET /build`, `POST /experiment`, `POST /cancel`, `POST /mcp`)
    that lets an assistant inspect the open build's structured data; discover tools, metrics and data with
    `get_capabilities`, `get_build`, `get_checks`, `get_metrics`, `explain_stat` and `search_game_data` (its `role`
    filter finds what needs, produces, removes or converts something, and `unparsed` what PoB cannot calculate); pull your
    latest Path of Exile 2 character read-only with `pull_character` (or experiment on it in an isolated copy); and
    explore on isolated scratch engines with immutable snapshots and the persistent workspace (`create_snapshot`,
    `release_snapshot`, `evaluate_changes`/`experiment`, `evaluate_many`, `compare_snapshots`, `apply_changes`,
    `list_experiments`, `get_experiment`, `present_comparison`). POST bodies require `Content-Type: application/json`;
    the pane's curl examples include it. Two write tools (`apply_changes`, `save_setup`) change the open build through
    ordinary editing commands and undo. `apply_changes` runs under one session lock, checks staleness against the
    exact baseline identity (separating parts parentage from the evaluated baseline), tracks journal edit
    sequence/epoch identities across eviction/folding/resets, applies only successfully evaluated operations, reports
    failed and skipped operations separately, refuses stale baselines unless told to proceed, and with
    `rollbackOnError` preflights restoration before mutating and restores visible state, active sets, settings, setup
    metadata and preexisting undo/redo histories from a journal checkpoint across the pool (verification failures are
    reported in `rollbackErrors`). Experiments can request any metric discovered with `get_metrics`, not only summary
    fields, read through `metrics.values`; `compare_snapshots` uses the same authoritative values and retains the
    exact baseline and target XML independently of snapshot lifetime; `present_comparison` handles persisted
    experiments, `evaluate_many` failed alternatives and `compare_snapshots` base/comparison records as well as
    snapshots, recalculating missing snapshot/comparison metrics on demand while keeping historical values and
    versions separate from the executing revision. Rankers, listing simulation and analysis search/replay check constraints per combat/uptime
    state, return per-state `stateConstraints` and accept `constraintAggregation` (`all` default, `average` or `any`),
    keeping weighted objective values separate from constraint satisfaction; listing simulation handles typed prices,
    currency-aware budgets with observed-rate provenance and unknown affordability. Crafting tools (`inspect_item`,
    `get_crafting_actions`, `simulate_craft`, `evaluate_crafting_plan`, `quote_crafting_route`, `get_craft_transitions`,
    `observe_item_change`) expose a versioned action catalogue: deterministic quality target edits, rune socketing,
    Anoint recipes, catalyst/socket property edits and unique runeforging base transforms are verified from repo data;
    basic currency orbs (transmute, alter, augment, regal, exalt, chaos, annul), fracture, sanctify, desecration,
    distilled-emotion jewel enchanting and add-affix outcomes use cited game item text/repo data with spawn-weight or
    uniform model odds (not verified in-game odds); essence operations remain hypothetical experiments; corruption
    stays unsupported with its missing outcome evidence. Supplied action-sequence evaluation reports rule
    status/coverage, cost statistics, truncation scoped to each state/action distribution, spend distributions and
    separate resale/salvage estimates; item status keeps proven invalidity distinct from uncertainty and checks
    reachability from a stated starting state, and observation reconciliation from pasted/listing item text keeps
    observed changes separate from predicted ones. Lightweight caller-driven quotes (`quote_crafting_route` /
    `craft.quote`) validate a caller-supplied route's steps, price bases/currencies/omens/materials, report one-attempt
    and specified-attempt total costs, compare total cost with a supplied buy price only when currencies are comparable
    (otherwise `comparable=false`, `cheaper=null` with reasons), and evaluate supplied outcome items through PoB with
    values/deltas/status. They report no success probabilities, expected cost per success, percentiles, spend
    distributions or expected-success estimates; unknown prices and unknown material quantities stay unknown
    (`costKnown=false`/`unknownReasons`), specified attempts only cost those attempts and guarantee no outcome, and no
    route search, policy or workflow is prescribed. Trade/market tools build/edit queries, search/fetch listings and
    prices, and simulate listings; pasted/cached data works offline, live requests use HTTPS on official hosts only,
    and prices include a league-aware poe.ninja exchange adapter (`verifyLeague` defaults to true), legacy
    currencyoverview/itemoverview feed adaptation and caller-supplied sources. Caller auth headers/tokens or the saved
    PoE login can authenticate; secrets are redacted from diagnostics and errors, saved OAuth tokens refresh/rotate
    back to Settings.xml through safe replacement with persistence failures surfaced, rate-limit state/retry/partial
    pagination are structured and coordinated live reservations across processes sharing the state file and persisted
    across restarts, fetched trade listings report observed orderbook depth (provider feeds without depth leave it
    null), unknown prices stay unknown and conversions require explicit observed rates. Supplied replacements and coordinated item/tree/gem/config changes are evaluated for legality, lost current
    stats, requirements and costs, with replayable operation packages (`analysis.replay`) and unknown
    costs/availability kept explicit; candidate generation, repair choice and acquisition strategy stay with the
    caller. Combo/rotation evaluation (`simulate_encounter`) uses supported action timing, cooldowns/charges, triggers,
    resource use, per-target heavy-stun buildup/decay, Glory constants/events with quality-derived retain-40%/
    not-consume expected consumption, Chariot travel/banner metadata events, optional Squire schedule expansion with
    selected equipment/socketed skills/minion/revival output, and PoB-mitigated typed incoming hits with unsampled
    evade/block chance reporting, keeping validated rules/evidence separate from approximate totals and unsupported
    interactions. Discovery is compact by default (`get_capabilities` omits full
    schemas; `get_schema` retrieves individual assistant tool input schemas or engine command schemas), while MCP
    `tools/list` and engine `schema.get` expose machine-readable schemas on demand (engine command summaries are in
    `capabilities.commandSummaries`), and provenance records executing engine/game/data versions, fork version/revision, Lua
    checkout revision, dirty status/files with dirty content/diff/artifact digests and the host executable
    manifest/digest (SHA-256; unknown is not clean, baseline identity stays separate). Work control and reuse are
    cooperative/in-process: cancellation/timeouts poll a per-request cancel file inside long Lua searches via
    `Work.lua` and are checked between operations/alternatives and between recalc/sample boundaries (not inside a
    single PoB recalc; some non-owned engine modules only at handler boundaries; an in-flight engine request finishes
    first); `evaluate_many` accepts optional `workers` (default 1, capped by available scratch engines/cores, started
    on demand and stopped after idle); complete successful scratch evaluations are reused from a bounded 64-entry
    in-memory cache keyed by baseline/settings/operations/outputs/provenance (lost on restart, invalidated by key
    changes; worker speedup is modest under in-process contention). All other tools are read-only or work on isolated
    scratch engines. The server is local-only, checks Host/Origin/JSON content type, and keeps the open build untouched
    unless a write tool is called. Tools are independent; no fixed investigation order, exploration quota or
    recommendation policy is prescribed. The pane also shows workspace counts, the tool list and a capability summary.
- **Saves the result** as a normal build file that PoB opens. Save (`Ctrl+S`) writes the open build to its
  file; a build without one (new, imported, the sample) asks for a name and a folder, as PoB's Save does.
  "Save as..." writes it anywhere. A `*` after the name means changes not saved yet. Before such a build is
  replaced (opening another, New, importing) the window asks whether to save it, as PoB does. Renaming or
  moving the open build's file keeps it open under the new name; deleting it keeps it open with no file.

While node power is on, the whole tree is ranked again after every change. On the PC below that takes about
0.75 s for the combined view and 1.7 to 2.4 s for a single stat with per-point values, with 8 engines.

### Running it

Needs Rust (`winget install Rustlang.Rustup`), Node.js, and WebView2, which Windows 11 has. LuaJIT and the
`lua-utf8` module are compiled as part of the Rust build (`app/engine/build.rs`), which needs a C compiler:
the MSVC build tools on Windows, `gcc` and `make` on Linux. Nothing else has to be installed.

On a Mac (Apple silicon): the Xcode Command Line Tools (`xcode-select --install`, for the C compiler and
`make`), Rust from [rustup.rs](https://rustup.rs) and Node.js. The window uses the system's WebKit. The
commands are the same; `npm run app:build` makes the bare program, `app/target/release/path-of-slop`. The
`Path of Slop.app` that testers get is made by the release workflow (see `../.github/workflows/slop-release.yml`).

```
cd app
npm install
npm run app          # development: opens the window, reloads when the code changes
npm run app:build    # release: builds app\target\release\path-of-slop.exe
```

For the game's pictures the game has to be installed on the same PC (see above); nothing needs setting up
when it is the Steam version in a Steam library.

The first run compiles for a few minutes. The program has to stay inside this checkout: it finds PoB's `src/`
and `runtime/` by walking up from its own folder (or set `POB_ROOT`). In the macOS app they are inside
the app, in `Contents/Resources`. `POB_ENGINES=4` sets the number of engines
node power and gem power use (see "Engines on demand" below).

The window keeps its own data in `%LOCALAPPDATA%\io.github.aleynikovich.pathofslop`: the saved arrangement and
preferences (in the web view's storage), the cache of the game's pictures (`gameart\`) and the update setting
(`updates.json`). Builds stay where PoB keeps them. None of this is in the program's folder, so an update
never touches it. On a Mac the cache is in
`~/Library/Caches/io.github.aleynikovich.pathofslop/gameart` and web view storage is under `~/Library/WebKit`.

### Updating

A release copy of the window updates itself, the way PoB's own updater does:

- **It checks** GitHub for a newer release once when the window starts and then at most once a day while it
  stays open (a timer, nothing in between). Only published releases count: drafts and pre-releases don't. The
  small `v0.3.0` at the right of the top bar opens a menu with "Check for updates now" and "Check for updates by
  itself"; the second turns the checks off (saved in `updates.json`).
- **It asks first.** A newer release shows "Path of Slop slop-v0.3.0 is out" in the top bar, with a link to the
  release notes and an Update button. Nothing is downloaded before that click.
- **It downloads, checks and unpacks** the archive for this system next to the program's folder (`Path of Slop.new`).
  The archive must match the size and SHA-256 in the release's `update-manifest.json` and carry a minisign
  signature from the key in `src-tauri/update-key.pub`. One that doesn't is deleted and never unpacked.
- **"Restart to update"** stops the engines (they run from the same program file), copies the program to a temp
  folder and exits. The copy renames the folder to `Path of Slop.old` and the new one into its place, starts
  the new program and deletes `.old`. If a rename or the start fails, it puts the old folder back and starts that
  one, and the window says so. A failed or interrupted update leaves the version that was running.
- **Builds and settings stay.** Builds are in Documents, the window's data in the app data folder. PoB's
  `src/Builds` and `src/Settings.xml` (only there if PoB runs from the folder) are copied into the new one.

The program knows its version from `src-tauri/Cargo.toml`; the release workflow stamps the tag's version in
(`tools/stamp_version.py`). A copy run from a checkout or `target/` is never updated. Until the real key is in
`src-tauri/update-key.pub` (it is a placeholder), the updater is off and says so in that menu.
`src-tauri/src/updater.rs` has the code and its tests; `panels/UpdateNotice.tsx` the notice.

#### On Linux (in progress, issue #2)

The window and the engines build and run on Ubuntu 24.04: a build opens, the tree draws, and node power gives the
same numbers as on Windows. So far that has been checked in a container without a GPU, not on a desktop. Besides
Rust, it needs:

- Node.js 22 or newer, from nodejs.org or nvm. Ubuntu's own package (Node 18) is too old for Vite.
- Tauri's system packages: `sudo apt install build-essential pkg-config curl file libwebkit2gtk-4.1-dev
  libxdo-dev libssl-dev libayatana-appindicator3-dev librsvg2-dev`.

LuaJIT and `lua-utf8` need no installing: they are built into the program (see above). Then `npm install` and
`npm run app` as above.

Checking the window on Linux needs no window of your own: `app/tools/window-shot` draws it on a hidden X
display (Xvfb) and saves a picture at each width you ask for, and `app/tools/window-drive` drives it over
WebDriver, which also works there. Both need a few packages; each says which when they are missing. Neither
uses your own screen. `window-shot` gives the window a fresh data folder of its own each run; `window-drive`
uses your real one, so it opens your own build and arrangement (`--forget-layouts` drops the arrangement).

### How it is built

- `src-tauri/` (Rust) is the program. `main.rs` holds the commands the window can send; `session.rs` owns the
  engine pool and the open build, starts and stops the other engines (`idle.rs` is the timer) and lets one request at the engines at a time (a node preview goes to
  one engine and changes nothing); `builds.rs` finds builds,
  unpacks build codes and writes build files; `build_files.rs` makes, copies, renames, moves and deletes
  builds and folders, only inside the builds folders, with PoB's naming rules, and deletes through the
  recycle bin (the `trash` crate); `character.rs` starts new builds and sets class, ascendancy and level;
  `links.rs` downloads the build behind a pasted link using PoB's site list; `art.rs` reads the tree's artwork from `src/TreeData/` and
  unpacks it; `gameart.rs` serves the game's pictures and fonts (see below); `popout.rs` makes the pop-out
  windows (see below); `updater.rs` updates the program from GitHub releases (see Updating).
- `src/` (TypeScript, React) is the window. `tree/renderer.ts` draws the tree with WebGL and handles the
  pointer; `tree/art.ts` puts PoB's texture files on the graphics card as they are (they are compressed
  textures already), and its PNG and WebP pictures once the browser has decoded them (the 1.0 tree has only WebP); `tree/model.ts` ranks the nodes; `panels/` is everything around the tree, one file for
  each pane, with the larger ones also having a folder (`GearPane.tsx` with `panels/gear/`, `SkillsView.tsx`
  with `panels/skills/`, `GemPicker.tsx` with `panels/gempicker/`, `StashPane.tsx` with `panels/stash/`, where
  `Workbench.tsx` and `panels/bench/` hold the item viewer; `model.ts` holds the Stash's lists and choices apart from how they are drawn; the list view of Skills and Gear is
  `panels/lists/`; the Builds list and the class, ascendancy and level controls are in `panels/buildmanager/`);
  `text/PobText.tsx` colours text that
  carries PoB's colour codes. `gameart/` is the provider every pane gets pictures from: it asks the program
  for the art once the engines are ready, injects one style per window (the Fontin fonts and the interface
  pictures as CSS variables), and switches every pane to its text look when there is no game. `look/` holds
  the look's stylesheets: shared, gear, skills, picker, stash and builds, and lists for the list view, which
  copies PoB.
- The workspace is [dockview](https://dockview.dev) (`dockview-react`, pinned to one exact version), themed
  with our own CSS in `panels/dock.css`. `panels/layout.ts` holds the table of first arrangements by width
  and PoB classic's columns; `panels/layouts.ts` holds the set of layouts, the one in use and what is saved of
  each (local storage, `pob.layouts.v1`; the older `pob.layout.v1`
  is read once and becomes the Workspace layout); `panels/LayoutTabs.tsx` is the tabs in the top bar; `panels/Workspace.tsx` hosts the dock, the box
  headers and the pop-outs, and switches layouts (the dock's `toJSON` saved into the layout left, `fromJSON` of
  the one entered; the pop-out windows close and open one after the other, as for any change of arrangement). The panes keep running in the main page: a pop-out window is
  `public/popout.html`, an empty page the main page draws into, so the tree keeps its renderer and its
  artwork on the graphics card when it moves to another window.
- Pop-out windows: Tauri only lets a page open a window when the main window is built in code with a handler
  for it (`main.rs`, `popout.rs`), which allows only `popout.html` on the app's own address. Closing is done
  by the app, never by the page: a page's own `window.close()` leaves an empty frame behind. Tauri 2.13 also
  hangs if a window finishes closing while another is being made (both need the same lock, and making a
  window runs Windows' message loop), so `popout.rs` lets a closing pop-out finish before making the next one,
  and puts off a close that arrives while one is being made. On macOS making a window runs no message loop of
  its own, so there is nothing to wait for there; whether the hang can happen on a Mac hasn't been checked.
- The game's pictures: `gameart.rs` serves them to every window, pop-outs included, over a `gameart` address
  scheme (`http://gameart.localhost/` on Windows), as PNG, and serves the game's fonts as they are. The
  crate in `gameart/` finds the install (the `POE2_PATH` folder, else Steam's library folders, else what the
  Windows registry says), reads the game's bundle index, unpacks only the blocks of the files asked for (Oodle,
  with the `oozextract` crate), decodes DDS to PNG, and keeps the results on disk in the app's cache, in a
  folder per game version. Which picture belongs to which item base, unique, rune, gem and support, and the
  tabs of the Gemcutting window, comes from the game's own data tables: the program extracts the tables the
  engine names (`gameart.tables`), and an engine reads them with upstream's table reader and the layouts in
  `src/Export/spec.lua` (`src/Ext/Engine/GameArt.lua`, request `gameart.map`). On one install that gave 3090
  bases, 441 uniques, 305 runes, 12 tabs, 684 of PoB's 966 gems on a tab and 545 of 567 supports with a socket
  icon; the 22 supports without are ones the game gives no icon. The map is cached with the pictures. A
  table that doesn't match its layout is refused, not guessed at. On the page, a picture (`GameImg`) is loaded
  when it is drawn and decoded when painted, not lazily and not off to the side, so a grid doesn't fill in
  while it scrolls; a picture a pane only needs on hover or on a click (the gem picker's glow, its selected tab)
  is loaded when the pane opens (`gameart/preload.ts`). Nothing is loaded at start, and nothing while the window
  is idle.
  The Planner's engine modules are `src/Ext/Engine/Checks.lua` (`planner.checks`), `Combat.lua` (`combat.get`,
  `combat.set`), `Parts.lua` (`parts.export`, `parts.apply`), `Setups.lua` (`setups.*`), `Planner.lua`
  (`planner.upgrades`, `planner.transition`), `Trade.lua` (`trade.build`, `trade.simulate`, `trade.listings`),
  `Market.lua` (`resources.owned`), `Craft.lua` (`craft.help`), `Crafting.lua` (`item.inspect`, `craft.*`,
  `item.observe`), `Inspect.lua` (`capabilities`, `build.inspect`, `data.search`, `metrics.list`, `stat.explain`,
  `checks.inspect`, `rank.candidates`), `Analysis.lua` (`analysis.*`, including `analysis.replay` and
  `analysis.encounter`), `Knowledge.lua` (`knowledge.*`), `Character.lua` (`character.apply`, `character.info`) and
  `Work.lua` (cooperative cancellation polling). Node power, gem rankings and item power run through
  `Combat.WithStates`, so the same mapping/boss profile and uptimes apply to all three. The Rust side (`tools.rs`,
  `compare.rs`, `character.rs`, `market.rs`, `provenance.rs`, `assistant.rs`, `assistant_state.rs`) adds the scratch
  engine used only for comparisons and assistant experiments, the character login (OAuth, saving tokens to PoB's
  Settings.xml) and download (refreshing and rotating the saved tokens), trade/market HTTP access with offline
  pasted/cached fallbacks, the comparisons, the persistent assistant workspace, executing-artifact provenance
  (engine/data identity, dirty contents and host executable manifest/digest) and the local assistant HTTP server.
  Its regression spec is `spec/System/TestEnginePlanner_spec.lua`; the tool modules have their own
  `TestEngineInspect_spec.lua`, `TestEngineCrafting_spec.lua`, `TestEngineTradeTools_spec.lua`,
  `TestEngineAnalysis_spec.lua`, `TestEngineKnowledge_spec.lua`, `TestEngineToolDispatch_spec.lua` and
  `TestEngineWork_spec.lua`, with Rust unit tests for provenance and the assistant/server.
- Everything shown comes from the engines, which got requests for it. `src/Ext/Engine/Tree.lua`: `tree` (every
  node with position, text and artwork, the connections, what is allocated, how to reach the rest),
  `tree.alloc`, `tree.dealloc`, and `tree.preview` (what allocating or removing one node would change, for the
  tooltip). `src/Ext/Engine/Sheet.lua`: `sheet` (skills, items, the inventory, configuration, calcs),
  `skills.main`, `skills.part`, `config.set`. `src/Ext/Engine/Gems.lua`: `gems.catalog`, `gems.candidates`, `gems.run`,
  `gems.tooltip` and the gem edits `skills.setGem`, `skills.gem` and `skills.removeGem`.
  `src/Ext/Engine/Items.lua`: the Stash's lists `items.list`, `items.catalog`, `items.db`, `items.power`, the
  tooltip `items.tooltip`, the edits `items.add`, `items.equip`, `items.delete`, `items.sort`, and the shared
  items `items.shared`, `items.share`, `items.unshare`; they run the Items tab's own controls (its lists, their
  filters and buttons, a drop on a slot, Ctrl+click). The item viewer uses `items.bench`; `items.keep` puts its item in the build. The window holds the item as PoB's `Item:BuildRaw` text and sends it with each request; the engine applies the requested viewer action and returns its text, controls and tooltip. The Gear list uses the same `items.equip` and
  `items.tooltip`, which with a slot do what that slot's dropdown does. For the rest of the list view,
  `src/Ext/Engine/Groups.lua` (`skills.group`, `skills.newGroup`, `skills.deleteGroup`, `skills.deleteAll`,
  `skills.options`) and `src/Ext/Engine/Slots.lua` (`items.activate`, `items.weaponSet`) work PoB's Skills and
  Items tabs through their own controls, and `gems.compare` gives the tooltip of a gem dropdown.
  `src/Ext/Engine/BuildInfo.lua`: `build.new`, `build.classes`, `build.class`, `build.ascendancy` and
  `build.level`. `undo` and `redo` go through one journal of the edits to the tree, the skills, the items, the
  configuration and the level (`src/Ext/Engine/Journal.lua`). And `save`. A change goes to every engine that
  runs, so they keep holding the same build and nothing is loaded again; after each change the window takes
  the summary, the tree state and the sheet again. `src/Ext/Engine/Links.lua` answers `links.match` with PoB's supported sites and download addresses. The list at the top of `src/Ext/Engine/Engine.lua` is the
  reference.
- The look follows the game's own screens: its frames, fonts and pictures where there is a game to read them
  from, and near-black neutral surfaces, hairlines and dense text elsewhere. The colour comes from the game:
  its artwork in the tree and in the panes, PoB's own colours for stats, gems and item text.

## The engine pool: why it exists

PoB works out "node power" (which passive nodes add the most DPS, life or defence, and how much per point)
by recalculating the whole build once per node, one after another, on one core. For the level 61 test build
that is 3 seconds for the combined offence/defence view and almost 9 seconds for a single stat with
per-point values.

The calculation code is not rewritten. It stays upstream's Lua, so every upstream fix and new game mechanic
arrives with the nightly sync. The speed comes from running several copies of PoB side by side, each taking
a share of the passive tree. The results are the same numbers PoB itself produces; tests check that.

## Engines on demand

Every engine is a whole copy of PoB, so engines cost memory: about 0.15 GB of live Lua data each, and 0.3 GB
for the process around it (see "Memory per engine" below). The window keeps that low while you aren't asking for node power, gem power or uptimes:

- One engine, engine 0, runs from the start. It serves the build, its stats, the calcs, the tree and every
  tooltip.
- Node power and gem power start the other engines when they are asked for. The number is one per physical
  core, at most 8; `POB_ENGINES` sets it (1 keeps one engine and never starts others). The new engines get
  the build as it is at that moment: each loads the build as it was opened and repeats every edit made since,
  in order, so it holds the same build with the same undo history as engine 0, unsaved changes included.
  (Loading a saved copy instead would not do: PoB breaks ties between equally short paths to a node by the
  order the nodes were allocated in, so engines with another history can disagree.)
- Node power and gem power don't wait for them. Engine 0 starts on the work at once, cut into 4 slices per
  engine, and takes the next slice whenever it is free. Each other engine joins as soon as it holds the build
  (an edit made while it started is repeated on it then) and is checked against engine 0, and takes slices
  too. How the work is cut doesn't change a number, so the result is the one all engines give. Node power
  sends the window each slice as it comes back, so the list of the best nodes fills in while the engines
  start: "1,234 nodes so far on 3 engines, more starting". The top bar reads "Starting engines... 3 of 8".
  Engines that come up after the work is done join at once, so the next run has them.
- The other engines stop after 5 minutes without node power, gem power or uptimes, and the memory comes back. Each
  run starts the 5 minutes again. The timer is a thread asleep until the deadline (`idle.rs`), not a poll, so
  it uses no CPU.
- While the other engines run, a change goes to all of them, as before.
- Uptimes start the other engines too, when two states or more need working out. When only one does (one
  uptime on a ticked option), engine 0 works it out and the others stay as they are.

## Uptimes

A build with uptimes (see the Config pane above) is worked out in each state its uptimes make, every
combination of one value per uptime, at most 64. That happens only when something changed: the build, an
edit or the uptimes. The state the options are set to in Configuration needs no work: engine 0 has its
numbers already. The other states are dealt to the engines in turn. Each engine sets the options of a state,
lets PoB recalculate the whole build as its Configuration tab would, keeps the per-second numbers, and after
its last state sets the options back and recalculates once more, so that every engine holds the build as it
was. Engine 0 then averages the numbers and has PoB's own sidebar and Calcs tab show them.

What counts as per second is decided by the name of PoB's number (`PER_SECOND` in
`src/Ext/Engine/Uptime.lua`): damage per second of every kind, attack, cast and hit rates, costs per second,
and recovery and degeneration per second. The numbers go from engine to engine as text with all 17 digits,
so a state that holds all of the time gives PoB's own numbers exactly.

The build file keeps them in a section of the fork's own, which PoB's classic window skips:

```xml
<SlopUptime>
  <Check var="buffOnslaught" percent="40"/>
  <Spread var="multiplierCombo"><Part value="0" percent="30"/><Part value="5" percent="70"/></Spread>
</SlopUptime>
```

The build still opens in PoB's classic window, with the same numbers; saving it there drops the section.

## Using it

Build it once (needs Rust: `winget install Rustlang.Rustup`):

```
cd app
cargo build --release
```

List the nodes that give the most of a stat per passive point:

```
app\target\release\pob-engine.exe power <build.xml> --stat CombinedDPS
```

```
8 engines, one per core started in 2.40 s; power of 3722 nodes for CombinedDPS in 2.37 s

  #  Node                     Type      Points   Node alone   Whole path    Per point
  1  Breath of Fire           Notable        1        +74.5        +74.5       +74.46
  2  Potent Incantation       Notable        1        +46.2        +46.2       +46.22
  3  Blackflame Covenant      Keystone       3       +116.6       +116.6       +38.88
```

- `<build.xml>` is a build saved by PoB (its Builds folder), or `spec/System/fixtures/Engine/witch61.xml`.
- `--stat` takes the stats of PoB's power report: `Life`, `CombinedDPS`, `FullDPS`, `EnergyShield`,
  `TotalEHP`, `Mana`, `Spirit` and so on (the `stat` names in `data.powerStatList`, `src/Modules/Data.lua`).
  Without `--stat` you get PoB's combined offence/defence view.
- `--sort power` ranks by the single best node instead of the best gain per point.
- `--json` prints every node instead of a table.
- `pob-engine bench <build.xml>` times node power with different numbers of engines.
- `pob-engine mem <build.xml>` prints what each engine process uses, as the system counts it, next to the
  Lua heap (see "Memory per engine").
- `pob-engine ask <build.xml> <request>...` sends JSON requests to one engine and prints the answers, for
  working on the engine: `pob-engine ask build.xml "{\"cmd\":\"tree.state\"}"`.
- `pob-engine tool [--url URL] [--offline] [--list] [--json] <name> [<json args>]` calls a Rust-owned assistant tool
  through the running app's local HTTP/MCP endpoint. Pass `--url` or set `PATH_OF_SLOP_ASSISTANT_URL`; the assistant
  server must be running. With `--offline`, workspace inspection/release tools (`get_capabilities`, `list_experiments`,
  `get_experiment`, `release_snapshot`), market/owned-resource tools (`get_market_prices`, `search_trade`,
  `fetch_listings`, `get_owned_resources`), `present_comparison` (recalculating missing metrics directly with the local
  PoB checkout), `get_schema` (engine command schemas) and read-only snapshot engine tools (`get_build`, `get_checks`,
  `get_metrics`, `explain_stat`, `search_game_data`, `get_combat_settings`, `list_setups`, `rank_candidates`,
  `inspect_item`, `get_crafting_actions`) run without the app server against the same workspace file; snapshot engine
  tools require a workspace `snapshot` id. `--list` lists tools (`--json` includes their schemas) and results print as
  JSON. Only loopback `http://localhost` or `http://127.0.0.1` URLs (path `/` or `/mcp`) are accepted; HTTPS, IPv6 and
  remote hosts are rejected. `ask` remains a Lua-engine request tool, not a client for these services.
- `pob-engine --help` lists the rest.

## Measured

Ryzen 7 5800X (8 cores, 16 threads), 32 GB, Windows 11, PoB's own LuaJIT (before LuaJIT was built into the program), 2026-12-09. Build: the level 61
Infernalist in `spec/System/fixtures/Engine/witch61.xml`, whole tree (3722 nodes with a power). Times are the
median of repeated runs in a pool that is already running.

| Engines | Offence/defence view | One stat, with per-point | Memory |
|---|---|---|---|
| 1 (what PoB does today) | 3.12 s | 8.72 s | 0.13 GB |
| 4 | 0.78 s | not measured | 0.5 GB |
| 8, one per core (the default) | 0.62 s | 1.73 s | 1.0 GB |
| 16, one per thread | 0.55 s | 1.50 s | 2.0 GB |

- Starting 8 engines takes 2.4 s. Loading a build into all of them takes 0.3 s.
- The first run after starting is slower (0.7 s instead of 0.6 s) while LuaJIT warms up.
- Every row gave exactly the same numbers as one engine.

### Turning node power on

The same PC, 2026-12-10, release builds, `witch61.xml`, game art cached. Other programs kept the CPU 13 to 25%
busy throughout. Starting one engine, by phase:

| Phase | One engine alone | Seven at once |
|---|---|---|
| Start the process | 3 to 6 ms | 3 to 6 ms each, all within 30 ms |
| PoB's own start (`HeadlessWrapper.lua`, then `Engine.lua`) | 1.9 to 2.1 s | 2.2 to 3.1 s; 5 to 8 s while other programs are busy |
| Load the build | 0.2 to 0.6 s | the same |
| Repeat the edits made since | what each edit took on engine 0 (none in these runs) | the same |
| Check it against engine 0 (`tree.state`, `summary`) | 55 to 135 ms | the same |
| Node power, whole tree, offence/defence | 3.1 to 3.8 s on engine 0 alone | 0.6 to 0.7 s on 8 |

- PoB's start is 0.3 s for `Modules/Main`, 0.5 s for its `OnInit` and 1.8 to 2.4 s for its first frame (the
  Items tab alone 0.6 to 0.9 s). It reads 27 MB in 6,591 reads, all from the file cache.
- Nothing makes the engines wait for each other: each one's CPU time equals its wall time, so none waits on a
  lock, the disk or a pipe. Seven at once take longer because each needs more CPU, 2.8 to 3.3 s instead of
  2.0 s: PoB's start, like its calculation, waits on memory and cache, which the cores share. Engines are pinned
  to their core, so while other programs are busy an engine waits for its own core to be free.
- Before, node power waited for the slowest engine, then checked the engines one after another (0.5 to 0.9 s
  for seven), and only then started. Now engine 0 starts at once, and each engine joins when its own check is
  done.

In the window, from launch, three runs each (#14 is the build before this change):

| | #14 | Now |
|---|---|---|
| Launch to engine 0 ready | 2.4, 2.5, 2.9 s | 2.2, 2.3, 2.4 s |
| Open the build | 0.8, 0.8, 0.9 s | 0.9, 1.0, 1.6 s |
| Power on to the first nodes in the list | 4.2, 4.4, 5.3 s | 0.3, 0.5, 0.7 s |
| Power on to the full list | 4.2, 4.4, 5.3 s | 4.0, 4.0, 5.1 s |
| New skill group (Power off) to the gem ranking | 3.6, 3.8, 4.0 s | 1.1, 1.3, 1.9 s |

- The full list takes as long as before: it is done when the other engines are up, and they come up 3 to 5 s
  after the click on this PC while engine 0 calculates beside them.
- Engine 0 starts before the window is made, which brings it about 0.2 s earlier.
- Memory: engine 0 with the build open, 0.45 GB (working set). All 8 engines after a node power run,
  3.4 GB.

### A PC with more cores

Intel Core i9-14900HX (24 cores: 8 with two threads and 16 with one, 32 threads), 32 GB, Linux, LuaJIT built
into the program, 2026-12-10. The same build, `pob-engine bench ... --engines 1,4,8,12,16,24 --runs 5`, the
offence/defence view. The engines aren't pinned (pinning works on Windows only so far). A laptop, so the two
batches of runs differ by up to 25%. Medians of 5 runs, the two batches side by side:

| Engines | Median | Speedup | Memory (Lua heap, after collecting) |
|---|---|---|---|
| 1 | 2.72 s, 2.80 s | 1.0x | 157 MB |
| 4 | 0.75 s, 0.71 s | 3.7x | 0.6 GB |
| 8 (the default) | 0.47 s, 0.52 s | 5.6x | 1.2 GB |
| 12 | 0.46 s, 0.59 s | 5.3x | 1.8 GB |
| 16 | 0.42 s, 0.56 s | 5.7x | 2.5 GB |
| 24, one per core | 0.38 s, 0.44 s | 6.8x | 3.7 GB |

Going from 8 to 24 engines is 3 times the engines and memory for about 20% less time. So the default is one
engine per physical core, at most 8 (`DEFAULT_ENGINES_MAX` in `cores.rs`); `POB_ENGINES` or
`pob-engine --engines` asks for more. The two PCs agree: past 8 engines each one adds little, because the
calculation waits on memory and cache. `cores.rs` also counts the physical cores on Linux now (24 here, from
`/sys/devices/system/cpu`; it guessed 16 before).

What decides the speed, each measured:

- **One engine per physical core, pinned.** Two engines on the two threads of one core get in each other's
  way. Windows did that on its own with only two engines running.
- **Engines as separate processes, not threads.** Eight engines inside one process took 0.74 s; as eight
  processes, 0.62 s. Engines in one process compete for that process's memory bookkeeping.
- **Garbage collection while idle.** One whole-tree run produces about 560 MB of garbage. The pool tells
  the engines to collect it after a run, while nobody waits, so the collector doesn't step in during the next.
  (Memory: during a run the engine also collects whenever its heap grew by 128 MB; see "Memory per engine".)
- **It doesn't scale to 8 times.** With all 8 cores busy each engine runs at about 60% of its solo speed:
  PoB's calculation is limited by memory and cache, which the cores share.

### Memory per engine

`pob-engine mem <build.xml> [--engines N]` starts N engines (default 1), loads the build, runs node power
twice and prints, for engine 0 (and the total over all engines), the memory after each step. It is the same
on every system; only the name of the number differs, because each system counts memory its own way:

| Column | Linux | Windows | macOS |
|---|---|---|---|
| private | `Private_Dirty` (`/proc/self/smaps_rollup`) | `PrivateUsage` (`GetProcessMemoryInfo`) | `phys_footprint` (`proc_pid_rusage`) |
| resident | `Rss` | working set | resident size |
| pss | `Pss`: resident with each shared page split between the processes that map it | | |

"Private" is memory only that process holds: it is what the PC gets back when the engine stops, and the number to add up over engines.
"Resident" counts pages currently in RAM, including shared libraries. Windows private commit and macOS footprint
can include compressed or swapped pages, so they can be higher than the resident set. "Lua heap" is
`collectgarbage("count")` inside the engine. CI exercises the readers on Linux, Windows and macOS.

Linux, i9-14900HX, release build, `witch61.xml`, 2026-12-10, MB for engine 0. The run is the whole tree in one
engine (`--engines 1`), where one engine has all the garbage; with 8 engines each has an eighth.
The collection is the one the pool asks for after every run (`idle_gc`):

| Point | Lua heap | Private, before | Private, after | Resident, after |
|---|---|---|---|---|
| Started, no build | 305 / 192 | 341 | 248 | 252 |
| Build loaded | 339 / 226 | 372 | 253 | 257 |
| Node power run, 1 engine | 667 / 308 | 728 | 389 | 392 |
| ...and the collection | 156 / 155 | 725 | 387 | 390 |
| Second run and collection | 156 / 156 | 754 | 388 | 391 |
| With 8 engines, after a run and the collection, one engine | 155 / 154 | 440 | 290 | 293 |
| With 8 engines, all together | 1235 / 1232 | 3537 | 2186 | 2216 |

(Lua heap: before / after. Before is the state of PR #14.) So the Lua data is 155 MB and always was; the rest
was other things:

- **The collector let garbage pile up, and the process kept it.** An engine returns nothing to the system
  after it has used it. Booting PoB made 150 MB of garbage on top of 150 MB of live data, because
  `Launch.lua` asks the collector to wait until the heap is four times what is alive. And a node power run
  makes about 560 MB of garbage which LuaJIT's collector does not catch up with while compiled code runs: the heap
  reached 670 MB whatever pause and step settings were tried (they only work on code the interpreter runs).
  This was most of the difference between the Lua heap (156 MB after collecting) and the process (330 to
  750 MB). The fix is in Lua: the boot collects more often (`Boot.lua`, `BOOT_GC_PAUSE`), and node power
  collects every time the heap has grown by 128 MB, between two nodes (`NodePower.lua`). The numbers are
  unchanged (the same nodes and powers as before for the combined view, Life and FullDPS, with 1 and 8
  engines). Starting 8 engines takes the same time. One whole-tree run in one engine takes 0.4 s longer
  (3.2 s to 3.6 s) for its four collections; 8 engines take the same time as before (0.55 s median).
- **Freed memory the allocator keeps.** After the heap shrinks again the process stays as big as its peak:
  LuaJIT's own allocator only gives back whole mappings. Linux's own `malloc` with `malloc_trim` after
  each collection did give it back (290 to 215 MB per engine after a run) but made node power 20% slower
  (0.69 s against 0.57 s with 8 engines), so it is not used. What is left after this change is this: the
  engine peaks at about 130 MB over its live data and keeps that.
- **The shared libraries of the window's program.** In the window an engine is the window's own program started
  again, so it maps WebKitGTK, GTK and the graphics driver too. Measured with the same engine, run by the window
  program instead of `pob-engine`: 70 MB more resident (54 MB of it shared libraries, the same pages in all
  engines) and 16 MB more private (relocations of those libraries). On this PC the biggest of them in `smaps` are
  the NVIDIA driver's `libnvidia-gpucomp` (22 MB) and `libwebkit2gtk` (10 MB). Over 8 engines that is about 130 MB of real
  memory and 560 MB of what a task manager lists. A small worker program next to the window would take it away;
  that means shipping a second program, so it is not done yet.
- **Machine code and things PoB loads but the engine doesn't use**: not a cause. LuaJIT's machine code is
  under 10 MB (the one `r-xp` mapping that isn't a library). The other big mappings are all the Lua heap.
- **Windows' 0.13 GB per engine** in "Measured" above was measured before LuaJIT was built in, and it is not
  written down which number it was (probably Task Manager). It cannot be compared with these; the Windows
  run below replaces it.

Measured on Windows 11, `pob-engine.exe mem ..\spec\System\fixtures\Engine\witch61.xml`, release build with the
built-in LuaJIT. "Private" is `PrivateUsage` (`K32GetProcessMemoryInfo`), "resident" is the working set. Both match
what `Get-Process` shows for the engine processes (`PrivateMemorySize64`, `WorkingSet64`) during the run: 255 to
283 MB each with 8 engines, 383 and 386 MB with one. In MB, engine 0 (and the sum of all engines):

| after | Lua heap | private | resident |
| --- | --- | --- | --- |
| start, no build loaded | 206 (1575) | 244 (1962) | 247 (1988) |
| the build loaded | 174 (1569) | 259 (2032) | 263 (2057) |
| a node power run | 251 (1974) | 278 (2195) | 281 (2221) |
| and the collection | 154 (1230) | 276 (2173) | 279 (2200) |
| a second run and collection | 154 (1230) | 276 (2174) | 279 (2201) |

With `--engines 1` (one engine, the whole-tree run): private 248, 251, 385, 382, 383 MB for the same five rows;
resident 251, 254, 388, 385, 386 MB.

Private memory does not go down after the collection on Windows (276 MB, Lua heap 154 MB): the heap is freed
inside LuaJIT but the process keeps the pages. Eight engines cost about 2.2 GB private.

## How it works

Lua side (`src/Ext/Engine/`, runs inside each engine):

- `Boot.lua` starts PoB without a window (through upstream's `HeadlessWrapper.lua`) in any LuaJIT host. It
  tells PoB the real size of each image, which PoB's layout of the tree's connections depends on.
- `Engine.lua` answers JSON requests: `load` a build's XML, `summary`, `save`, `power.plan`, `power.run`,
  `power.stats`, `tree`, the tree edits and `tree.preview`, `sheet` and its edits (`skills.main`,
  `skills.part`, `config.set`, the gem edits, the list view's skill group edits), `undo` and `redo`, the `gems.` requests,
  the `items.` requests, the `build.` requests, the `gameart.` requests, `gc`, `mem`. The list is at the top of
  the file.
- `Screen.lua` draws PoB's own window for "PoB UI". While it draws a frame it stands in for SimpleGraphic's
  drawing functions (images, quads, text, colour, layers, viewports) and PoB's questions about the screen
  (size, cursor, keys held, text width, time, clipboard), and runs PoB's input callbacks with the window's
  mouse and keys. Between frames every function is what it was. `ScreenFonts.lua` measures text with the
  bitmap fonts PoB's own window uses (`runtime/SimpleGraphic/Fonts`), which the window paints with too
  (`app/src/pob/`). The engines run PoB in developer mode (for its folders); "PoB UI" hides the two notices
  that say so.
- `Tree.lua` gives the passive tree as plain data, with the artwork PoB draws each part with and where, and
  makes the edits, with upstream's `PassiveSpec` doing the allocating, so the rules are PoB's. It also works
  out what a node would change, from PoB's own node tooltip, without touching the build. And it makes every
  engine load the tree's nodes in the same order (LuaJIT's string hashing differs from process to process, and
  one line of upstream's tree loading let that reorder them in about one process in eight), so that of two
  equally short paths to a node every engine takes the same one.
- `Sheet.lua` gives what PoB shows beside the tree: its sidebar, the skill groups, the items and their
  tooltips, the inventory (weapon set in use, charm slots), the configuration options and the sections of the
  Calcs tab, each read from PoB's own controls.
- `Gems.lua` lists every gem PoB knows and ranks the gems a socket could take: it puts each in the socket the
  way PoB's gem list does, reads the build's number, and takes it out again. It also edits the gems with the
  rules of PoB's gem boxes.
- `Items.lua` gives the Items tab's lists (the build's items, PoB's uniques and rare templates) and tooltips,
  and adds, equips, deletes and sorts items through the tab's own controls; it reads and writes the shared
  items in PoB's `Settings.xml`. `Groups.lua` and `Slots.lua` work the rest of PoB's Skills and Items tabs for
  the list view: skill groups and the Gem Options box, the flask and charm Activate boxes and the weapon set.
- `BuildInfo.lua` starts a new build the way PoB's New does and sets the class, ascendancy and level with
  PoB's own calls, the ones its top bar makes. The class and ascendancy are undone with the tree (PoB keeps
  them in the tree's history); the level gets a history of its own in the journal.
- `Journal.lua` is the one undo history of tree, skill, item, configuration and level edits. Another file can add
  a part to it (`Journal.AddPart`). After loading a build, `Engine.lua` takes the Items tab's first undo state
  again, once the tree's jewels are in their sockets (PoB takes it before), and after an item undo or redo the
  journal sets the flask and charm Activate boxes from the item set (PoB's own undo leaves them).
- `Uptime.lua` keeps a build's uptimes and saves them with it, lists the states they make, works the build out
  in some of them (`uptime.run`, which puts the build back afterwards) and averages the per-second numbers
  (`uptime.combine`), showing them through PoB's own sidebar and Calcs tab.
- `GameArt.lua` turns the game's data tables into the art map: the picture and size of each base, unique and
  rune, the Gemcutting tabs, and the supports' icons.
- `NodePower.lua` splits node power into slices. It runs upstream's `CalcsTab:PowerBuilder` unchanged and
  only hides the nodes of the other slices from it. Nodes with the same modifiers stay in one slice, because
  PowerBuilder calculates each distinct set of modifiers once.
- `Stdio.lua` runs an engine as a plain `luajit` process with JSON lines on stdin and stdout, for hosts
  that aren't this Rust program.

Rust side (`app/engine/`):

- `lua.rs` calls LuaJIT 2.1, which `build.rs` compiles from the source in `vendor/luajit-2.1/` (commit `2460b3ff`,
  the one PoB's own `lua51.dll` is built from) and links into the program statically, together with starwing/luautf8 (`vendor/luautf8/`, MIT), which each engine registers
  as `lua-utf8` in `package.preload`. No `lua51.dll`, `lua-utf8.dll` or system LuaJIT is loaded. To move
  to a newer LuaJIT, replace `vendor/luajit-2.1/` (`src/`, `dynasm/`, `COPYRIGHT`) and put the commit's timestamp
  in `.relver`. LuaJIT after 2460b3ff skips only a `#!` first line, which breaks PoB's `#@` first lines.
- `pool.rs` starts the engines, sends requests, and runs node power: one engine makes the plan, every engine
  works on its slice at the same time, the answers are merged. It can start with engine 0 only
  (`PoolConfig::lazy`): `start_extra_engines` starts the rest and brings them to the current build,
  `stop_extra_engines` stops them again. It remembers the build as loaded and the edits made since for that.
  `pool/joining.rs` does the same without waiting: `begin_extra_engines` starts them, each joins when it is
  ready (`adopt_started_engines`, or `PoolConfig::on_engine_ready` to hear of it), and
  `node_power_as_engines_join` and `gem_power_as_engines_join` hand out slices to whichever engine is free,
  the ones that join on the way included. `edit` sends an edit to every engine and
  checks that they still agree; when they don't, the error names the engines, the first place the answers
  differ and both values.
- `uptime.rs` deals the states of a build's uptimes to the engines and has engine 0 average them.
- `worker.rs` is the engine process. The pool starts its own program again with `engine-worker` as the first
  argument, so a program that uses a pool must call `pob_engine::run_worker_if_requested()` first in `main`.
- `cores.rs` finds the physical cores and pins threads (Windows only so far). On a Mac it counts the
  performance cores: one engine each (see Limits).
- `main.rs` is the `pob-engine` command line; `client.rs` is its loopback-only MCP JSON-RPC client for
  `pob-engine tool` (URL validation, HTTP framing and structured tool errors).

The game's pictures (`app/gameart/`): `install.rs` finds the game, `index.rs` reads its bundle index, `bundle.rs`
and `oodle.rs` unpack the blocks of the files asked for, `dds.rs` and `picture.rs` turn them into PNG, and
`cache.rs` keeps what was made. Everything read from the game's files is checked before use: a damaged or
changed file is an error, never a crash. Two tools use the crate on this PC's install: `examples/art.rs` tries
it out, with timings, and `examples/passive_ids.rs` writes the game's passive ids for a PoB tree as a Lua table.
PoB's 1.0 tree lacked those ids until PoB 0.26.0, and a fix of the fork's put them on from that table; the tool
is kept for a tree that comes without them.

## Tests

- `spec/System/TestEngineNodePower_spec.lua` (runs with the other specs, also in the fork's CI): sliced node
  power equals upstream's PowerBuilder, node by node, for the combined view and for single stats.
- `spec/System/TestEngineTree_spec.lua` (same): the exported tree is PoB's tree (nodes, paths, connections,
  artwork), edits do what a click in PoB does, a saved build loads again with its edits, and the preview of a
  node is what PoB's tooltip says and changes nothing.
- `spec/System/TestEngineSheet_spec.lua` (same): the sidebar, skills, items, Calcs sections and configuration
  options are the ones PoB shows, and setting the main skill, its part or an option does what PoB's own controls
  do, with undo.
- `spec/System/TestEngineLists_spec.lua` (same): the list view's edits of skill groups, the Gem Options, item
  slots, flasks and the weapon set do what PoB's own controls do and are undone in order, refusals change
  nothing, and the dropdowns' tooltips end with PoB's differences.
- `spec/System/TestEngineGameArt_spec.lua` (same): the art map from made-up tables, and that tables which
  don't match their layout are refused.
- `spec/System/TestEngineGems_spec.lua` (same): the rankings equal PoB's own gem list, a gem put in gives the
  number promised, gem edits do what PoB's gem boxes do, and undo and redo work across tree, gems and
  configuration.
- `spec/System/TestEngineLinks_spec.lua` (same): for a link to each site PoB's Import tab knows, the address is
  the one PoB itself downloads, and links it doesn't know aren't matched.
- `spec/System/TestEngineItems_spec.lua` (same): the Stash's lists and filters are PoB's, sorting the uniques by
  a stat equals PoB's unique list, tooltips equal PoB's, adding, equipping (into a slot and with Ctrl+click),
  deleting and sorting do what PoB's Items tab does and are undone and redone in order, and shared items are
  read and written in a `Settings.xml` that PoB reads, with the rest of the file kept.
- `spec/System/TestEngineCraft_spec.lua` (same): the item viewer makes the item PoB's own Craft Item window and
  affix lists make, reads an item's text and a game paste as PoB does and lists the lines it can't read, opens an
  item of the build and changes it, adds modifiers, anoints and corrupts, moves rolls, refuses what it can't do and
  leaves PoB's Items tab as it was; keeping an item adds or equips it, undo and redo take it back, and a saved
  build has the crafted item as PoB writes it.
- `spec/System/TestEngineBuildInfo_spec.lua` (same): a new build is PoB's new build, and setting the class,
  ascendancy and level does what PoB's top bar does, with undo and redo.
- `spec/System/TestEngineUptime_spec.lua` (same): a ticked option at 0% and 100% gives PoB's own numbers
  exactly, at 50% their mean, and a spread the weighted mean of each value's numbers; what isn't per second
  stays; the build is as it was afterwards; uptimes are saved in their own section and load again; uptimes
  that aren't right are refused.
- `cargo test --release` in `app/` (Windows, Linux and macOS; CI runs it, `.github/workflows/slop-app.yml`): three engine
  processes give the numbers of one engine, over real pipes, also after an edit; engines started later give
  the numbers of one engine too, after edits, undo and redo, and after stopping and starting again; the states
  of uptimes dealt to three engines give the numbers of one engine, and the engines still agree afterwards; build codes, build files, the build list and pasted links;
  making, copying, renaming, moving and deleting builds and folders, in a temporary folder (the test empties
  what it put in the recycle bin); which
  addresses may open a pop-out window, and the bookkeeping that keeps a closing pop-out from hanging the app;
  the `pob-gameart` crate (finding the install, the index, bundles, pictures, the cache) and the `gameart`
  address scheme; where the shared items' `Settings.xml` is.
- `npm test` in `app/` (vitest; CI runs it, `.github/workflows/slop-app.yml`): the window's own logic, which
  nothing used to check. The arrangement each width starts with and where a closed pane goes back; the saved
  layouts, including the one that came before layouts and the panes the app starts without; the ranking of
  nodes and what the tree's search finds; the gem picker's sums, its tab order and its list of blocks. And that
  every command the window asks for in `src/`, with the arguments it gives it, is a command the program
  registers in `src-tauri/src/main.rs`, and the other way round: a window that asks for something else fails when
  it is clicked and not before.
- What the window looks like on screen is still checked by hand, with a real window:
  - `app/tools/window-shot` takes a picture of the window at a list of widths under Xvfb (needs `xvfb`,
    `imagemagick` and `xdotool`), for a quick look at how a change sits next to the game's own screens.
  - `app/tools/window-drive` drives a real window over WebDriver (needs `tauri-driver` and WebKit's
    `WebKitWebDriver`): click, hover, keys, JavaScript and screenshots, in steps given on the command line. It
    is what says what a pane shows after a click, rather than just what it shows at the start.

## Limits

- Items can be crafted, made from text, pasted, edited, equipped, added, shared, sorted and deleted. The item
  viewer has no item level: PoB's has none either, and doesn't limit the affixes by it ("Edit text…" can add an
  "Item Level:" line). Its tooltips are worked out on one engine. Item sets can't be switched or edited from the
  window. PoB's own window keeps its shared items while it runs and writes
  them when it closes: an item shared here while PoB is open is gone once PoB closes. The list view leaves out
  some of PoB's Skills tab: skill sets, the Corrupt and Count columns, dragging groups into another order, and
  the S and A buttons of PoB's gem list (searching by `:tag` works). The Stash has no list view yet. Not there
  yet: the breakdown behind each
  number in the Calcs pane, notes, custom modifiers, weapon set passives,
  creating, renaming or deleting tree specs. The build is calculated with them as saved.
- The crafting model verifies deterministic quality target edits, rune socketing, Anoint (TreeData/1_0 notable
  recipes consuming mapped non-Ancient distilled emotion items and setting an Allocates enchant slot),
  catalyst/socket property edits and unique runeforging base transforms from repo data; catalyst materials use
  distinct `<Type> Catalyst` (jewellery) and `Refined <Type> Catalyst` (jewel) names and crafted/sanctified state
  guards match the other currency actions. Basic currency orbs (transmute, alter, augment, regal, exalt, chaos,
  annul), fracture, sanctify, desecration, distilled-emotion jewel enchanting and add-affix outcomes use cited game
  item text/repo data with spawn-weight or uniform model odds, not verified in-game odds or roll distributions;
  essence actions are hypothetical experiments, currency quality increments/consumed-item counts are not modeled,
  and corruption remains unsupported with its missing outcome evidence rather than guessed. Supplied action sequences
  report partial/truncated coverage with omitted probability scoped per state/action distribution, sampling error,
  spend distributions/budget success using supplied costs and attempts (spend DP truncates at `maxSpendStates`/
  attempt caps with tail mass reported separately), and resale/salvage estimates separate from material costs.
  Lightweight caller-driven quotes (`craft.quote` / `quote_crafting_route`) validate supplied steps and rules
  independently of the probability/odds model, prefer an explicit base over a comparison slot, price bases and
  materials with typed prices/observed rates, report one-attempt and N-attempt costs, compare total cost with a
  supplied buy price only when currencies are comparable, and evaluate supplied outcome items through PoB; they
  report no probabilities/expected-success estimates/percentiles/spend distributions, keep unknown prices and
  unknown material quantities unknown, and state that N attempts cost N attempts without guaranteeing any outcome.
  Item status keeps uncertainty separate from proven invalidity, and reachability depends on the stated starting
  state (an owned corrupted/fractured item is reachable as-is but may be unmodifiable); observation reconciliation
  uses pasted/listing item text and keeps observed changes separate from predicted ones. Ranking tools, listing
  simulation and analysis search/replay evaluate constraints per combat/uptime state with `constraintAggregation`
  (`all` default, `average` or `any`) and return per-state `stateConstraints`; weighted objective values stay separate from constraint
  satisfaction. Budgets, prices and costs keep currency and observed-rate provenance: mixed currencies without
  explicit rates stay unknown/not comparable, and unknown affordability is distinct from proven over-budget.
- Combo/rotation evaluation (`simulate_encounter`) uses caller-supplied action sequences with PoB skill outputs and
  caller timings. It keeps the approximate `timeline`/`totals` separate from `executableTimeline`/`executableTotals`
  (with `failedActions`, `triggerEvents`, `heavyStun`, `glory`, `execution` and `approximationLimits`): occupancy,
  active-window overlap rejection, upfront discrete-hit cost checks, cooldowns/`storedUses` charges, resource
  use/recovery, trigger order/Anchor Drop rarity checks with deterministic triggerPriority/index tie-break, per-target
  heavy-stun buildup/decay from PoB `HeavyStunBuildupAvg`/`EnemyStunDuration` and Misc.lua poise constants
  (recalculating conditional damage with `conditionEnemyHeavyStunned`), explicit-hit damage independent of
  cooldown throttling, Glory requirements/generation from cited skill constants/events and Monster Power with
  quality-derived retain-40%/not-consume expected consumption, Chariot travel/banner metadata events, optional
  caller-interval Squire schedule expansion with selected equipment/socketed skills/minion/revival output, and typed
  incoming-hit mitigation through PoB `CalcDefence.takenHitFromDamage` with unsampled evade/block/deflect chance
  reporting are validated separately with evidence/missing evidence, while unsupported interactions and caller
  multipliers stay unvalidated. Failed/unavailable actions are excluded from executable results but remain in the
  approximate view. Full Game Glory pool cap remains caller-supplied; Chariot obstacle geometry/banner aura
  recalculation, Squire AI/positioning/revive timing, evasion/block roll application, enemy AI/movement, general
  stuns/CC, stacking and boss phases are not simulated. Supplied replacements
  and coordinated item/tree/gem/config
  changes are evaluated for legality (base/slot, item level, affix capacity, attribute/resource requirements), lost
  current stats (`lostStats`/`lostCurrentStats`/`gainedStats`/`statChanges`) and costs, accept supplied raw/owned/
  listing/crafting-outcome items, and return replayable `replay` operations plus apply-allowlisted
  `engineOperations` (`analysis.replay`); candidate generation, repair choice and acquisition strategy stay with the
  caller.
- Live trade/market requests are limited to HTTPS on official hosts (`pathofexile.com`, `poe.ninja`; loopback only
  in tests). The poe.ninja price adapter is league-aware for poe1/poe2 exchange overview data, verifies the active
  league by default (`verifyLeague`/`checkLeague`, default true), adapts legacy currencyoverview/itemoverview feeds,
  returns provider estimates in the provider's currency, and generic live price fetches require a caller-supplied
  URL. Rate-limit state including live reservations/retry state is coordinated across processes sharing the state
  file with an OS advisory lock and persisted atomically across restarts (stale reservations expire; lock timeout
  falls back best-effort); errors, retry timing and partial pagination are structured for callers to resume. Fetched
  trade listings report observed orderbook depth (fetched listings at each price and currency); provider feeds without
  an order book leave depth null/missing. Caller auth headers/tokens or the saved PoE login are supported and redacted
  from diagnostics/errors; the market adapter refreshes expired saved tokens and rotates the new refresh token back
  into Settings.xml with safe replacement, surfacing read/write failures as authentication errors. Pasted/cached data works offline, unknown prices
  stay unknown and conversions require explicit observed rates.
- Assistant provenance identifies what actually ran: executing engine/game/data versions, fork version/revision,
  Lua checkout revision, dirty status/files with dirty content/diff/artifact digests and the host executable
  manifest/digest (SHA-256 or a deterministic fallback; missing Git, a packaged build or an unreadable host executable
  reports unknown, never clean, and baseline identity is kept separate from recalculation). Git commands use
  platform-specific quoting/redirection and fall back to hashing executing files on disk when Git status/tree data is
  unavailable; an actual Windows host has not been run in this test environment. There is no automatic
  alternate-engine checkout/execution or historical artifact archive.
- Assistant work control and reuse are cooperative and in-process: cancellation/timeouts poll a per-request cancel
  file inside long Lua searches via `Work.lua` and are checked between operations/alternatives and between
  recalc/sample boundaries (not inside a single PoB recalc; some non-owned engine modules cancel only at surrounding
  handler boundaries; an in-flight engine request finishes first). `evaluate_many` optional workers default to 1 and
  are capped by available scratch engines/cores (at most 8), with scratch engines started on demand and stopped after
  idle; the exact-evaluation cache holds at most 64 complete successful results in memory and is lost on restart
  (invalidated when baseline, settings, operations, outputs or provenance change; worker speedup is modest under
  in-process contention).
- The assistant workspace is one JSON file outside PoB XML; there is no dedicated experiment/branch-browser UI in
  the window. Status labels (pending, failed/partial, historical, recalculated) are derived from stored
  result/version fields rather than a separate persisted workflow state. Applying a recorded `evaluate_changes`
  experiment or `evaluate_many` alternative uses only operations that succeeded when it was evaluated and reports
  skipped ones; with rollback requested a journal checkpoint restores visible state, settings and undo/redo history,
  and any verification failure is reported in `rollbackErrors`. Snapshot release removes the snapshot record and
  stored XML, copies the snapshot XML into snapshot-backed baselines/targets that need it, and refuses release when
  an unreproducible dependency remains. Deleting another record leaves comparison rows that copied their data intact.
- The local HTTP/MCP server, the assistant and the `pob-engine` CLI (`tool`) share one workspace file and one tool
  implementation for comparisons and applies (`present_comparison`, `apply_changes`). Discovery is compact by
  default: `get_capabilities` returns tool names/summaries, provenance, metrics, data sources and engine command
  summaries without full schemas; `get_schema` retrieves individual assistant tool input schemas and/or engine
  command schemas on demand; engine `schema.get` does the same for Lua commands, and `capabilities.includeSchemas=true`
  remains an explicit opt-in. MCP `tools/list` still exposes tool schemas per protocol. `pob-engine tool` reaches
  Rust-owned assistant tools, workspace records and market adapters through the running app's local HTTP/MCP endpoint
  (`--url` or `PATH_OF_SLOP_ASSISTANT_URL`, loopback HTTP only, rejecting HTTPS/IPv6/remote hosts) or, with
  `--offline`, runs workspace list/get/release and market/owned-resource tools directly against the same workspace
  file, `present_comparison` with on-demand recalculation through the local PoB checkout, `get_schema` for engine
  command schemas, and read-only snapshot-backed engine tools without the app server; open-build inspection/mutation
  and write tools, character login/pull and full assistant tool-schema discovery still need the app server.
  `pob-engine ask` remains a Lua-engine request tool.
- The third weapon set ("Gain an additional Weapon Set" in 1.0) has places on the paper doll when the build has
  it, drawn with a "III" plaque in the same style as sets I and II. The look is inferred from sets I and II and
  hasn't been checked against the game.
- The pictures need Path of Exile 2 installed on the same PC. The standalone (non-Steam) client's files, which
  are in one `Content.ggpk`, can't be read yet; without the game the panes show text.
- Windows is the only platform the window has been used on. On Linux it builds, opens a build and draws the tree
  (Ubuntu 24.04, in a container without a GPU); the rest is issue #2, macOS builds and passes tests in CI, but needs testing on a real Mac.
- Closing the window does not ask about unsaved changes yet.
- In "PoB UI", PoB's own Save, Save As, Options, links and imports into a new build still use PoB's folders and
  the first engine only; the window's Builds list and Save as are the ways in and out. An edit made there stops
  the extra engines until the next build is opened. Text widths follow SimpleGraphic's rules as read from its
  font files; they were not compared with PoB's own program.
- A node power run can't be stopped. An edit made while one is running waits for it to finish.
- Node power, the gem picker's rankings, sorting the uniques by a stat and the states of uptimes are split across
  engines. Item comparisons (the tooltips) are not.
- Uptimes are averaged over the options as they are set, one value per uptime per state, taken to hold
  independently. Node power, gem rankings and item rankings average over them too; the DPS beside each skill in the
  Skills pane does not. An option picked from a list can't have one yet. Saving the build in PoB's classic window
  drops them.
- Pinning is Windows only. LuaJIT and `lua-utf8` are built into the program on every platform, so nothing has
  to be installed.
- On a Mac one engine starts per performance core. `POB_ENGINES` can override it. On arm64 macOS LuaJIT's JIT is off:
  its mcode allocator thrashes there (node power took 53-70 s with it on, 11 s off), so calculations run interpreted.
- If upstream changes how PowerBuilder walks the tree, the slicing may stop matching. The spec catches
  that, and the nightly sync then leaves `main` alone and opens an issue.

## Licence

The code in this folder is MIT, like the rest of the source. Built copies of `path-of-slop.exe` are distributed
under the GPL-3.0-or-later, because `oozextract` is a port of the GPL `ooz`: see `licenses/GPL-3.0.txt`
and `tools/notices.py`, which lists everything a build is made from.

## Working fork

Use `MihaiAnca13/path-of-slop` for this fork's builds and releases. Git's merge history records the integrated
parent PRs and upstream revisions. The engine uses upstream 1.0 data, with the remaining skill fixes in `src/Ext/Fixes/Skills1_0/`.
Torchoak Step's totem ignite is calculated as a skill of its own (`src/Ext/Fixes/TotemIgnite1_0.lua`); it assumes that
modifiers to Fire damage scale it, as they do Radiance's ignite. Levinstone's "Lightning Skills Chain +1 times" is
read in `src/Ext/Fixes/ModParser1_0.lua` so Lightning skills, Spark included, get its extra chain. Orb of Storms is
calculated per bolt in `src/Ext/Fixes/Skills1_0/Elemental.lua`: its timer, nearby spell casts (the Configuration's
"Spells cast per second near the Orb"), 6-bolt limit, duration and Limit (Overabundance and orb-limit passives).
Coursing Current's triggered projectile (`src/Ext/Fixes/CoursingCurrent1_0.lua`) is estimated from the supported
skill's hit rate and chance to Shock, with an optional trigger-rate override; "Is the enemy Drenched?" adds Drenched's
50% more chance to Shock and 25% more Freeze buildup.
The old exported overlay is no longer loaded. The updater checks this fork's releases. Signed release publishing
needs an update signing key; unattended upstream sync needs a suitable credential, as described in `RELEASE.md`
and `.github/workflows/fork-sync.yml`.
