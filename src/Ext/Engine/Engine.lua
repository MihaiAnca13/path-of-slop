-- Path of Building (fork)
--
-- Module: Engine
-- PoB as a calculation engine without a window: one JSON request in, one JSON answer out.
-- A host (the Rust engine pool in app/engine, or Ext/Engine/Stdio.lua as a child process) loads
-- HeadlessWrapper.lua, then this module, and calls Engine.Handle for every request.
--
-- Requests ("cmd"):
--   ping                                    -> { version }
--   load       { xml | file, name? }        -> { summary }     load a build from its XML
--   buildfile  { json, name? }              -> { xml, name, unknowns }   a game build planner .build file as a build's XML for
--                                                              load; what PoB can't take is in unknowns; see Ext/Engine/BuildFile.lua
--   summary                                 -> { summary }
--   save                                    -> { xml }         the build as PoB saves it, edits included
--   power.plan { slices, stat? }            -> { slices = { { id, ... }, ... } }
--   power.run  { ids, stat?, maxDepth?, cluster? } -> { nodes, powerMax, cluster? }
--   power.stats                             -> { stats = { { stat, label }, ... } }   what power.run can rank by
--   tree                                    -> { version, nodes, links, art, classStart, state }   see Ext/Engine/Tree.lua
--   sheet                                   -> { sheet = { skills, items, inventory, config, calcs } }   see Ext/Engine/Sheet.lua
--   skills.main  { index }                  -> { summary, state }                             the group the numbers are for
--   skills.part  { part }                   -> { summary, state }   the part of the main skill the numbers are for,
--                                                              counted from 1; sheet lists the parts on the main group
--   config.set   { var, value? }            -> { summary, state }   one option of the Configuration tab
--   sheet.state                             -> { summary, state, sheet }
--   tree.state                              -> { state }
--   tree.spec  { index }                    -> { summary, state }   select a saved tree; starts a new undo history
--   tree.alloc   { id, attribute? }         -> { summary, state }   allocate a node and the path to it
--   tree.dealloc { id }                     -> { summary, state }   deallocate a node and what hangs off it
--   tree.undo, tree.redo                    -> { summary, state }
--   undo, redo                              -> { summary, state }   one step back or forward through the edits to
--                                                              the tree, the skills, the items and the configuration
--                                                              (Ext/Engine/Journal.lua); tree.undo and tree.redo are
--                                                              the same
--   journal.state                           -> { state = { cursor, length, sequence, epoch, entryId, canUndo, canRedo } }
--   journal.snapshot / journal.restore / journal.discard  transaction checkpoint of the journal, undo/redo stacks,
--                                                              active sets, settings and setup metadata
--   gems.catalog                            -> { gems, stats, stat }   every gem PoB knows; see Ext/Engine/Gems.lua
--   gems.candidates { group, slot, kind?, stat?, level?, measure? }
--                                           -> { kind, group, slot, current?, stat, measure, base, ids, canSupport }
--                                                              the gems a picker offers for one socket, to rank
--   gems.run   { group, slot, kind, ids, stat?, level?, measure? }
--                                           -> { base, stat, measure, rows = { { id, value?, usable, reason? } } }
--                                                              the build's number with each gem in that socket
--   gems.tooltip { gemId, level? }          -> { lines }       PoB's tooltip for a gem that isn't in a socket, as
--                                                              its gem list shows it; changes nothing
--   skills.setGem    { group | "new", slot, gemId, level? } -> { summary, state }   put a gem in a socket
--   skills.gem       { group, slot, level?, quality?, enabled? } -> { summary, state }
--   skills.removeGem { group, slot }                       -> { summary, state }
--   gems.compare { group, slot, gemId }     -> { lines }       PoB's tooltip for a gem under the pointer in a gem box's
--                                                              list: the gem and "Selecting this gem will give you:"
--   skills.group  { group, label?, set1?, set2?, enabled?, fullDPS? } -> { summary, state }   a group's own boxes
--   skills.newGroup                         -> { summary, state }   a new empty group, as PoB's "New" button
--   skills.deleteGroup { group }            -> { summary, state }
--   skills.deleteAll                        -> { summary, state }
--   skills.options { sortByDPS?, sortStat?, defaultLevel?, defaultQuality?, showSupports?, showLegacy? }
--                                           -> { summary, state }   the Gem Options box; see Ext/Engine/Groups.lua
--   items.list    { loadout? }              -> { items, loadouts, loadout }   the build's items, as PoB's list of them
--                                                              shows them for one choice of its loadout filter; see
--                                                              Ext/Engine/Items.lua, also for how an item is named
--   items.catalog { db }                    -> { items }       every unique ("unique") or rare template ("rare") PoB has
--   items.db      { db, slot?, type?, league?, requirement?, obtainable?, searchMode?, search? }
--                                           -> { db, names, filters, search, sorts? }   the names PoB's filters let
--                                                              through, sorted by name, and the filters' choices
--   items.power   { db, names, stat }       -> { stat, rows = { { name, value? } } }   the build's stat with each unique,
--                                                              as the unique list's "Sort by" works it out
--   items.tooltip { id | db, name | raw, slot? }  -> { lines, slots, item }   PoB's tooltip for an item of any list,
--                                                              with what equipping it would change in each slot it
--                                                              fits; with `slot`, as that slot's dropdown shows it
--                                                              ("Equipping this item in <slot> will give you:");
--                                                              changes nothing
--   items.add     { db, name | raw }        -> { summary, state }   a copy into the build's items
--   items.equip   { id | db, name | raw, slot?, second? }  -> { summary, state }   into a slot, or where Ctrl+click
--                                                              (with Shift: `second`) puts it; id 0 with a slot
--                                                              empties it, as "None" in the slot's dropdown
--   items.activate { slot, on }             -> { summary, state }   a flask's or charm's Activate box
--   items.weaponSet { set }                 -> { summary, state }   the Items tab's weapon set I or II
--   items.delete  { id | unused | all }     -> { summary, state }   one of the build's items, the unused ones, or all
--   items.sort                              -> { summary, state }   the build's items, with its list's Sort button
--   items.shared  { file }                  -> { file, items }  the items shared between builds, in PoB's Settings.xml
--   items.share   { file, id | db, name | raw }  -> { file, items }   adds one to them, and writes the file
--   items.unshare { file, index, raw? }     -> { file, items }  takes one out of them, and writes the file
--   items.bench   { raw?, id?, open?, ui?, act? | popup? | tip? }  -> { bench?, popup?, tip?, unread?, next? }
--                                                              PoB's item viewer: crafting, an item's text, Ctrl+V, an
--                                                              item opened to change it, and its windows (Add modifier,
--                                                              Anoint, Corrupt); changes nothing. See Items.Bench
--   items.keep    { raw, id?, slot? }       -> { summary, state }   the viewer's item into the build: "Add to build", or
--                                                              "Save" for one of the build's; with `slot`, equipped there
--   tree.preview { id }                     -> { preview }     what allocating (or deallocating) a node would
--                                                              change, as PoB's tooltip says; changes nothing
--   build.new                               -> { xml }         the empty build PoB's New button makes, to load into
--                                                              every engine; replaces this engine's build
--   build.classes                           -> { classes = { { name, ascendancies, connected }, ... }, className,
--                                                ascendancy, level, levelAuto }   what the class and ascendancy boxes
--                                                              offer; see Ext/Engine/BuildInfo.lua
--   build.class  { name, tree? }            -> { summary, state }   change class; tree = "reset" or "connect" when
--                                                              the class isn't connected to the allocated tree
--   build.ascendancy { name }               -> { summary, state }   change ascendancy, or "None"
--   build.level  { level } | { auto = true } -> { summary, state }   character level (Manual), or back to Auto
--   gc                                      -> { heapMB }      full garbage collection; send it while idle
--   mem                                     -> { heapMB }      the Lua heap as it is, nothing collected (pob-engine mem)
--   gameart.tables                          -> { tables }      the game's data tables gameart.map reads, as <name>.datc64
--   gameart.map  { dir }                    -> { map = { bases, uniques, runes, icons, tabs, gemTabs, supports, counts, problems } }   art and size of items, the Gemcutting window's tabs and the support icons, from those tables in dir; see Ext/Engine/GameArt.lua
--   links.match  { links }                  -> { matches = { { index, link, site, url }, ... } }   the links PoB's Import tab
--                                                              knows a build site for, and where each one's code downloads
--                                                              from; see Ext/Engine/Links.lua
--   screen.frame { width, height, x, y, keys, events, time, paste? }
--                                           -> { frame, words, strings, images, clips, busy, edited, copy?, urls, builds, summary?, state?, sheet? }
--                                                              one frame of PoB's own window ("PoB UI"), after its
--                                                              input; summary, state and sheet when the input
--                                                              edited the build. See Ext/Engine/Screen.lua
--   uptime.set   { uptimes }                -> { uptimes }     how much of the time options of the Configuration tab
--                                                              hold; saved with the build. See Ext/Engine/Uptime.lua
--   uptime.plan                             -> { states = { { values, weight, declared } }, uptimes }   the states those make
--   uptime.run   { states }                 -> { outputs }     the build's per-second numbers in each state (each the
--                                                              values of options); the build is as it was afterwards
--   uptime.combine { outputs }              -> { states, uptimes, stats, sidebar, changed, calcs }   the numbers of the
--                                                              states averaged by how much of the time each holds
--   combat.get                              -> { profile, presets, active, states, uptimes }   the shared ranking profile; see Ext/Engine/Combat.lua
--   combat.set   { profile }                -> { profile }  mapping/boss/custom conditions saved with the build
--   parts.export                            -> { parts }    tree, items, skills, config, level, uptimes and combat profile; see Ext/Engine/Parts.lua
--   parts.apply  { data | parts, which? }   -> { errors }   puts any of those parts back
--   setups.list, setups.save { name, from? }, setups.apply { name }, setups.delete { name }   whole-build setups; see Ext/Engine/Setups.lua
--   planner.checks                          -> { problems, counts }   what's wrong; see Ext/Engine/Checks.lua
--   planner.upgrades { ... }                -> { stat, base, rows }   budget upgrade ranking; see Ext/Engine/Planner.lua
--   planner.transition { target }           -> { steps, counts, ... } ordered route to a saved setup
--   trade.build  { slot | item | raw, ... } -> { query, url, filters, ... }   trade search builder; see Ext/Engine/Trade.lua
--   trade.simulate { slot?, listings, ... } -> { rows, base, ... }   pasted listings calculated in the slot
--   craft.help   { slot | raw | item, ... } -> { analysis, steps, outcomes, buyInstead }   crafting helper; see Ext/Engine/Craft.lua
--   item.inspect / craft.actions / craft.simulate / craft.plan / craft.quote / craft.transitions / craft.routes / item.observe
--                                           structured item inspection, crafting actions, simulation, plans, lightweight route quotes,
--                                           state graph, routes and observation reconciliation; see Ext/Engine/Crafting.lua
--   capabilities                            -> { engineVersion, gameVersion, dataRevision, commands, metrics, dataSources, limits }
--   build.inspect / data.search / metrics.list / metrics.values / stat.explain / checks.inspect / rank.candidates
--                                           core inspection, discovery, metrics, breakdowns, checks and ranking; see Ext/Engine/Inspect.lua
--   trade.build / trade.simulate / trade.listings / resources.owned
--                                           trade query builder, listing simulation/conversion and owned resources; see Trade.lua/Market.lua
--   analysis.sensitivity / analysis.breakpoints / analysis.search / analysis.replay /
--   analysis.encounter / analysis.uncertainty
--                                           sensitivity curves, breakpoints, package search, package replay,
--                                           encounters and uncertainty; see Ext/Engine/Analysis.lua
--   analysis.replay { operations | replay?, objectives? | metric? | stat?, budget?, currency?, currencyRates?, constraints? }
--                                           -> { metrics, cost, costKnown, withinBudget?, constraintReasons, replayable, operations }
--                                           re-evaluates a returned package/replay operation list on this build
--   knowledge.mechanic_support / knowledge.patch_impact / knowledge.compare_versions
--                                           raw mechanic support facts, patch/snapshot comparisons and supplied
--                                           engine-result comparisons; see Ext/Engine/Knowledge.lua
--   character.info, character.apply { character, preserve?, meta? }   refresh from a character keeping planned changes; see Ext/Engine/Character.lua
-- Every request accepts optional host cancellation metadata `_work = { cancelFile? }`; a cancellation or timeout
-- file stops long loops early and returns partial/cancelled/stopReason/coverage fields with the build restored.
-- Every answer has ok = true, or ok = false and error = "...".
-- JSON has no NaN or infinity: such numbers are left out of the answer.
--
local dkjson = require("dkjson")
local NodePower = LoadModule("Ext/Engine/NodePower")
local Tree = LoadModule("Ext/Engine/Tree")
local Sheet = LoadModule("Ext/Engine/Sheet")
local GameArt = LoadModule("Ext/Engine/GameArt")
local Gems = LoadModule("Ext/Engine/Gems")
local Journal = LoadModule("Ext/Engine/Journal")
local Groups = LoadModule("Ext/Engine/Groups")
local Slots = LoadModule("Ext/Engine/Slots")
local Items = LoadModule("Ext/Engine/Items")
local BuildInfo = LoadModule("Ext/Engine/BuildInfo")
local Links = LoadModule("Ext/Engine/Links")
local Screen = LoadModule("Ext/Engine/Screen")
local BuildFile = LoadModule("Ext/Engine/BuildFile")
local TreeSpecs = LoadModule("Ext/Engine/TreeSpecs")
local Uptime = LoadModule("Ext/Engine/Uptime")
local Combat = LoadModule("Ext/Engine/Combat")
local Parts = LoadModule("Ext/Engine/Parts")
local Setups = LoadModule("Ext/Engine/Setups")
local Character = LoadModule("Ext/Engine/Character")
local Checks = LoadModule("Ext/Engine/Checks")
local Planner = LoadModule("Ext/Engine/Planner")
local Trade = LoadModule("Ext/Engine/Trade")
local Market = LoadModule("Ext/Engine/Market")
local Craft = LoadModule("Ext/Engine/Craft")
local Crafting = LoadModule("Ext/Engine/Crafting")
local Inspect = LoadModule("Ext/Engine/Inspect")
local Analysis = LoadModule("Ext/Engine/Analysis")
local Knowledge = LoadModule("Ext/Engine/Knowledge")
local Work = LoadModule("Ext/Engine/Work")

local Engine = { NodePower = NodePower, Tree = Tree }

-- Every engine takes the tree's nodes in the same order, so that they all take the same of two equally short paths
-- (Ext/Engine/Tree)
Tree.LoadTreesSteadily(main, build)

-- PoB keeps no undo for the character level; the engine does, in the same journal (Ext/Engine/BuildInfo)
Journal.AddPart("level", BuildInfo.LevelHistory)

local SUMMARY_STATS = {
	"Life", "Mana", "EnergyShield", "Spirit", "SpiritUnreserved", "Armour", "Evasion", "TotalEHP",
	"CombinedDPS", "FullDPS", "TotalDPS", "Str", "Dex", "Int",
}

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

-- Drops NaN and infinities, which JSON can't carry, all the way down
local function finite(value)
	if type(value) == "number" then
		if value ~= value or value == math.huge or value == -math.huge then
			return nil
		end
	elseif type(value) == "table" then
		for key, item in pairs(value) do
			value[key] = finite(item)
		end
	end
	return value
end

local function requireBuild()
	if not build or not build.spec or not build.calcsTab or not build.calcsTab.mainOutput then
		error("no build is loaded", 0)
	end
end

-- The gem counts PoB's warnings come from (GlobalGemAssignments), counted from the build as it is. A ranking counts
-- them when it shows a group (SkillsTab:UpdateGemSlots); counted after every load and edit, they are the same on an
-- engine that ran one and on one that didn't.
local function countGems()
	build.skillsTab:UpdateGlobalGemCountAssignments()
end

function Engine.Summary()
	requireBuild()
	local output = build.calcsTab.mainOutput
	local stats = { }
	for _, stat in ipairs(SUMMARY_STATS) do
		stats[stat] = output[stat]
	end
	-- A minion skill's damage is its minion's: the player's own CombinedDPS is 0 for it
	stats.MinionCombinedDPS = output.Minion and output.Minion.CombinedDPS
	local allocated = 0
	for _ in pairs(build.spec.allocNodes) do
		allocated = allocated + 1
	end
	return {
		name = build.buildName,
		className = build.spec.curClassName,
		ascendancy = build.spec.curAscendClassName,
		level = build.characterLevel,
		-- PoB works the level out from the points spent (its Auto button), or the level was set (Manual)
		levelAuto = build.characterLevelAutoMode,
		allocatedNodes = allocated,
		stats = stats,
		-- PoB's sidebar and its warnings, line by line (Ext/Engine/Sheet)
		sidebar = Sheet.Sidebar(build),
		warnings = Sheet.Warnings(build),
	}
end

local handlers = { }

handlers["ping"] = function()
	return { version = launch.versionNumber }
end

handlers["load"] = function(request)
	local xml = request.xml
	if not xml and request.file then
		local file, err = io.open(request.file, "r")
		if not file then
			error("can't read "..tostring(request.file)..": "..tostring(err), 0)
		end
		xml = file:read("*a")
		file:close()
	end
	if type(xml) ~= "string" or not xml:match("<PathOfBuilding2?[%s>]") then
		error("load needs the build's XML in 'xml' or its path in 'file'", 0)
	end
	launch.promptMsg = nil
	local current = rawget(_G, "build")
	if current then
		-- PoB runs in developer mode here, which saves the build it closes to ~~temp~~.xml in the builds folder (and
		-- opens an error popup, which "PoB UI" would show, when it can't). The window keeps its builds itself.
		current.abortSave = true
		-- What PoB's window had in focus, and its popups, belong to the build that closes. PoB keeps its build object
		-- for the next build, focus included, so the first clicks would go to a box that is gone.
		if current.selControl then
			current.selControl:SetFocus(false)
			current.selControl = nil
		end
		local popups = launch.main and launch.main.popups or { }
		for index = #popups, 1, -1 do
			popups[index] = nil
		end
	end
	loadBuildFromXML(xml, request.name or "Build")
	if launch.promptMsg then
		-- PoB reports a build it can't load as an on-screen prompt
		local message = launch.promptMsg
		launch.promptMsg = nil
		error("PoB couldn't load the build: "..tostring(message), 0)
	end
	-- PoB takes the Items tab's first undo state while it loads the items, before the tree puts its jewels in their
	-- sockets, so undoing the first item edit would take the jewels out. Take it again now that the build is whole.
	build.itemsTab:ResetUndo()
	Journal.Reset(build)
	Uptime.Attach(build)
	Combat.Attach(build)
	Setups.Attach(build)
	Character.Attach(build)
	countGems()
	return { summary = Engine.Summary() }
end

-- Not a load: it only makes the XML (in this engine's build, which the load that follows replaces)
handlers["buildfile"] = function(request)
	if type(request.json) ~= "string" then
		error("buildfile needs the file's text in 'json'", 0)
	end
	return BuildFile.Import(request.json, request.name or "Build")
end

handlers["summary"] = function()
	return { summary = Engine.Summary() }
end

handlers["save"] = function()
	requireBuild()
	launch.promptMsg = nil
	local xml = build:SaveDB("Engine")
	if type(xml) ~= "string" then
		local message = launch.promptMsg
		launch.promptMsg = nil
		error("PoB couldn't write the build: "..tostring(message), 0)
	end
	return { xml = xml }
end

handlers["power.plan"] = function(request)
	requireBuild()
	local sliceCount = tonumber(request.slices)
	if not sliceCount or sliceCount < 1 or sliceCount ~= math.floor(sliceCount) then
		error("power.plan needs 'slices', a whole number of at least 1", 0)
	end
	local slices = NodePower.Plan(build, sliceCount, request.stat)
	for index, ids in ipairs(slices) do
		slices[index] = jsonArray(ids)
	end
	return { slices = jsonArray(slices) }
end

handlers["power.run"] = function(request)
	requireBuild()
	if type(request.ids) ~= "table" then
		error("power.run needs 'ids', the node ids of one slice from power.plan", 0)
	end
	local result = NodePower.RunSlice(build, request.ids, {
		stat = request.stat,
		maxDepth = tonumber(request.maxDepth),
		cluster = request.cluster and true or false,
	})
	jsonArray(result.nodes)
	if result.cluster then
		jsonArray(result.cluster)
	end
	return result
end

handlers["power.stats"] = function()
	local stats = { }
	for _, entry in ipairs(data.powerStatList) do
		if entry.stat and not entry.ignoreForNodes then
			stats[#stats + 1] = { stat = entry.stat, label = entry.label }
		end
	end
	return { stats = jsonArray(stats) }
end

-- Whether undo and redo can go anywhere is the journal's answer (Ext/Engine/Journal), not the passive tree's
local function withHistory(state)
	state.canUndo = Journal.CanUndo(build)
	state.canRedo = Journal.CanRedo(build)
	state.activeSpec = build.treeTab.activeSpec
	state.specs = jsonArray(TreeSpecs.List(build))
	return state
end

handlers["tree"] = function()
	requireBuild()
	local answer = Tree.Export(build)
	withHistory(answer.state)
	return answer
end

handlers["tree.state"] = function()
	requireBuild()
	return { state = withHistory(Tree.State(build)) }
end

-- An edit answers with what the build is now, and goes into the journal if it changed anything
local function edited()
	Journal.Note(build)
	countGems()
	return { summary = Engine.Summary(), state = withHistory(Tree.State(build)) }
end

handlers["tree.spec"] = function(request)
	requireBuild()
	if TreeSpecs.Select(build, request.index) then
		-- The old tree's undo states belong to that tree. Its edits remain in its spec.
		Journal.Reset(build)
	end
	return edited()
end

handlers["tree.alloc"] = function(request)
	requireBuild()
	Tree.Alloc(build, request.id, request.attribute)
	return edited()
end

handlers["tree.dealloc"] = function(request)
	requireBuild()
	Tree.Dealloc(build, request.id)
	return edited()
end

-- Not an edit: the build stays as it is
handlers["tree.preview"] = function(request)
	requireBuild()
	return { preview = Tree.Preview(build, request.id) }
end

handlers["tree.undo"] = function()
	requireBuild()
	Journal.Undo(build)
	return edited()
end

handlers["tree.redo"] = function()
	requireBuild()
	Journal.Redo(build)
	return edited()
end

-- Skill groups and equipped items, for the parts of an interface beside the tree
handlers["sheet"] = function()
	requireBuild()
	local sheet = Sheet.Export(build)
	sheet.uptimes = Uptime.List(build)
	return { sheet = sheet }
end

handlers["skills.main"] = function(request)
	requireBuild()
	Sheet.SetMainSkill(build, request.index)
	return edited()
end

handlers["skills.part"] = function(request)
	requireBuild()
	Sheet.SetSkillPart(build, request.part)
	return edited()
end

handlers["config.set"] = function(request)
	requireBuild()
	Sheet.SetConfig(build, request.var, request.value)
	return edited()
end

handlers["undo"] = handlers["tree.undo"]
handlers["redo"] = handlers["tree.redo"]

-- The undo journal's position, for transactional callers that need to know how many steps an edit added.
handlers["journal.state"] = function()
	requireBuild()
	return { state = Journal.State(build) }
end

-- Transaction checkpoint/restore for apply_changes rollback across evicted entries, folding and journal resets.
handlers["journal.snapshot"] = function()
	requireBuild()
	Journal.Capture(build)
	return { captured = true }
end

handlers["journal.restore"] = function()
	requireBuild()
	Journal.Restore(build)
	countGems()
	return { restored = true }
end

handlers["journal.discard"] = function()
	Journal.Discard()
	return { discarded = true }
end

-- Not an edit: the engines all load the XML afterwards
handlers["build.new"] = function()
	return { xml = BuildInfo.NewXML() }
end

handlers["build.classes"] = function()
	requireBuild()
	return BuildInfo.Classes(build)
end

handlers["build.class"] = function(request)
	requireBuild()
	BuildInfo.SetClass(build, request.name, request.tree)
	return edited()
end

handlers["build.ascendancy"] = function(request)
	requireBuild()
	BuildInfo.SetAscendancy(build, request.name)
	return edited()
end

handlers["build.level"] = function(request)
	requireBuild()
	BuildInfo.SetLevel(build, request.level, request.auto)
	return edited()
end

handlers["gems.catalog"] = function()
	requireBuild()
	return Gems.Catalog(build)
end

handlers["gems.candidates"] = function(request)
	requireBuild()
	return Gems.Candidates(build, request)
end

-- Not an edit: the build stays as it is
handlers["gems.run"] = function(request)
	requireBuild()
	return Gems.Run(build, request)
end

-- Not an edit either. Without the gem list's "Selecting this gem will give you": a ranking has those numbers
handlers["gems.tooltip"] = function(request)
	requireBuild()
	local lines = Sheet.GemTooltip(build, Gems.Instance(build, request.gemId, request.level))
	if not lines then
		error("PoB has no tooltip for the gem "..tostring(request.gemId), 0)
	end
	return { lines = lines }
end

handlers["skills.setGem"] = function(request)
	requireBuild()
	Gems.SetGem(build, request.group, request.slot, request.gemId, request.level)
	return edited()
end

handlers["skills.gem"] = function(request)
	requireBuild()
	Gems.Edit(build, request.group, request.slot, { level = request.level, quality = request.quality, enabled = request.enabled })
	return edited()
end

handlers["skills.removeGem"] = function(request)
	requireBuild()
	Gems.Remove(build, request.group, request.slot)
	return edited()
end

-- Not an edit: the build stays as it is. The numbers are a calculation of the build with the gem in the socket
handlers["gems.compare"] = function(request)
	requireBuild()
	local lines = Sheet.GemCompareTooltip(build, Gems.Compare(build, request))
	if not lines then
		error("PoB has no tooltip for the gem "..tostring(request.gemId), 0)
	end
	return { lines = lines }
end

handlers["skills.group"] = function(request)
	requireBuild()
	Groups.Edit(build, request.group, { label = request.label, set1 = request.set1, set2 = request.set2, enabled = request.enabled, fullDPS = request.fullDPS })
	return edited()
end

handlers["skills.newGroup"] = function()
	requireBuild()
	Groups.New(build)
	return edited()
end

handlers["skills.deleteGroup"] = function(request)
	requireBuild()
	Groups.Delete(build, request.group)
	return edited()
end

handlers["skills.deleteAll"] = function()
	requireBuild()
	Groups.DeleteAll(build)
	return edited()
end

handlers["skills.options"] = function(request)
	requireBuild()
	Groups.SetOptions(build, request)
	return edited()
end

handlers["items.list"] = function(request)
	requireBuild()
	return Items.List(build, request.loadout)
end

handlers["items.catalog"] = function(request)
	requireBuild()
	return Items.Catalog(build, request.db)
end

handlers["items.db"] = function(request)
	requireBuild()
	return Items.Db(build, request)
end

-- Not an edit: the build stays as it is
handlers["items.power"] = function(request)
	requireBuild()
	return Items.Power(build, request)
end

-- Not an edit either: the numbers are a calculation of the build with the item in a slot
handlers["items.tooltip"] = function(request)
	requireBuild()
	return Items.Tooltip(build, request)
end

handlers["items.add"] = function(request)
	requireBuild()
	Items.Add(build, request)
	return edited()
end

-- The Stash's drop and Ctrl+click, and the list view's slot dropdowns
handlers["items.equip"] = function(request)
	requireBuild()
	Items.Equip(build, request)
	return edited()
end

handlers["items.activate"] = function(request)
	requireBuild()
	Slots.Activate(build, request.slot, request.on)
	return edited()
end

handlers["items.weaponSet"] = function(request)
	requireBuild()
	Slots.WeaponSet(build, request.set)
	return edited()
end

handlers["items.delete"] = function(request)
	requireBuild()
	Items.Delete(build, request)
	return edited()
end

handlers["items.sort"] = function()
	requireBuild()
	Items.Sort(build)
	return edited()
end

-- The shared items are PoB's, not the build's: these change no build and go into no undo history
handlers["items.shared"] = function(request)
	return Items.Shared(request.file)
end

handlers["items.share"] = function(request)
	requireBuild()
	return Items.Share(build, request)
end

handlers["items.unshare"] = function(request)
	return Items.Unshare(request)
end

-- Not an edit: the window holds the item, and the build stays as it is
handlers["items.bench"] = function(request)
	requireBuild()
	return Items.Bench(build, request)
end

handlers["items.keep"] = function(request)
	requireBuild()
	Items.Keep(build, request)
	return edited()
end

handlers["sheet.state"] = function()
	requireBuild()
	local answer = edited()
	answer.sheet = Sheet.Export(build)
	answer.sheet.uptimes = Uptime.List(build)
	return answer
end

-- A calculation run leaves a lot of garbage behind. Collecting it between runs, while nobody waits,
-- keeps LuaJIT's collector from stepping in during the next run.
handlers["gc"] = function()
	collectgarbage("collect")
	collectgarbage("collect")
	return { heapMB = collectgarbage("count") / 1024 }
end

handlers["mem"] = function()
	return { heapMB = collectgarbage("count") / 1024 }
end

-- The game's art for items and gems. Needs no build: it is read from the game's tables, which the host extracts.
handlers["gameart.tables"] = function()
	local tables = { }
	for index, name in ipairs(GameArt.TABLES) do
		tables[index] = name
	end
	return { tables = jsonArray(tables) }
end

handlers["gameart.map"] = function(request)
	return { map = GameArt.Map(request.dir) }
end

-- Links to builds: needs no build. The host downloads what PoB's list says.
handlers["links.match"] = function(request)
	if type(request.links) ~= "table" then
		error("links.match needs a list of links in 'links'", 0)
	end
	return { matches = jsonArray(Links.MatchAll(request.links)) }
end

handlers["screen.frame"] = function(request)
	requireBuild()
	local answer = Screen.Frame(request)
	if answer.edited then
		-- Into the journal, and the build as the new panes show it
		local after = handlers["sheet.state"]()
		answer.summary, answer.state, answer.sheet = after.summary, after.state, after.sheet
	end
	return answer
end

-- Combat profile shared by the rankings (Ext/Engine/Combat). Saved with the build; not an undo step.
handlers["combat.get"] = function()
	requireBuild()
	return Combat.Info(build)
end

handlers["combat.set"] = function(request)
	requireBuild()
	return { profile = Combat.Set(build, request.profile) }
end

-- Whole-build parts for saved setups, comparisons and experiments (Ext/Engine/Parts)
handlers["parts.export"] = function()
	requireBuild()
	return { parts = Parts.Snapshot(build) }
end

handlers["parts.apply"] = function(request)
	requireBuild()
	local data = request.data or request.parts
	if type(data) ~= "table" then
		error("parts.apply needs 'data' or 'parts', a build's parts", 0)
	end
	local errors = Parts.Apply(build, data, request.which)
	local answer = edited()
	answer.errors = jsonArray(errors or { })
	return answer
end

-- Named whole-build setups (Ext/Engine/Setups)
handlers["setups.list"] = function()
	requireBuild()
	return Setups.List(build)
end

handlers["setups.save"] = function(request)
	requireBuild()
	Setups.Save(build, request.name, request.from)
	local answer = edited()
	answer.setups = Setups.List(build)
	return answer
end

handlers["setups.apply"] = function(request)
	requireBuild()
	local errors = Setups.Apply(build, request.name)
	local answer = edited()
	answer.setups = Setups.List(build)
	answer.errors = jsonArray(errors or { })
	return answer
end

handlers["setups.delete"] = function(request)
	requireBuild()
	Setups.Delete(build, request.name)
	local answer = edited()
	answer.setups = Setups.List(build)
	return answer
end

-- "What's wrong?" checks (Ext/Engine/Checks)
handlers["planner.checks"] = function()
	requireBuild()
	return Checks.Run(build)
end

-- Budget upgrade ranking and transition route (Ext/Engine/Planner)
handlers["planner.upgrades"] = function(request)
	requireBuild()
	return Planner.Upgrades(build, request)
end

handlers["planner.transition"] = function(request)
	requireBuild()
	return Planner.Transition(build, request.target)
end

-- Trade search and listing simulation (Ext/Engine/Trade)
handlers["trade.build"] = function(request)
	if not build and (request.slot or request.raw or request.text or request.item or request.similar) then
		requireBuild()
	end
	return Trade.Build(build, request)
end

handlers["trade.simulate"] = function(request)
	requireBuild()
	return Trade.Simulate(build, request)
end

handlers["trade.listings"] = function(request)
	return Trade.Listings(build, request)
end

handlers["resources.owned"] = function(request)
	return Market.Owned(build, request)
end

-- Crafting helper (Ext/Engine/Craft)
handlers["craft.help"] = function(request)
	requireBuild()
	return Craft.Help(build, request)
end

-- Item inspection and crafting operations (Ext/Engine/Crafting)
handlers["item.inspect"] = function(request)
	requireBuild()
	return Crafting.Inspect(build, request)
end

handlers["craft.actions"] = function(request)
	requireBuild()
	return Crafting.Actions(build, request)
end

handlers["craft.simulate"] = function(request)
	requireBuild()
	return Crafting.Simulate(build, request)
end

handlers["craft.plan"] = function(request)
	requireBuild()
	return Crafting.Plan(build, request)
end

handlers["craft.quote"] = function(request)
	requireBuild()
	return Crafting.Quote(build, request)
end

handlers["craft.transitions"] = function(request)
	requireBuild()
	return Crafting.Transitions(build, request)
end

handlers["craft.routes"] = function(request)
	requireBuild()
	return Crafting.Routes(build, request)
end

handlers["item.observe"] = function(request)
	requireBuild()
	return Crafting.Observe(build, request)
end

-- Core inspection, discovery, metrics and candidate ranking (Ext/Engine/Inspect)
handlers["capabilities"] = function(request)
	return Inspect.Capabilities(build, request)
end

handlers["schema.get"] = function(request)
	return Inspect.CommandSchema(request)
end

handlers["build.inspect"] = function(request)
	requireBuild()
	return Inspect.Build(build, request)
end

handlers["data.search"] = function(request)
	return Inspect.SearchData(build, request)
end

handlers["metrics.list"] = function(request)
	requireBuild()
	return Inspect.Metrics(build, request)
end

handlers["metrics.values"] = function(request)
	requireBuild()
	return Inspect.Values(build, request)
end

handlers["stat.explain"] = function(request)
	requireBuild()
	return Inspect.ExplainStat(build, request)
end

handlers["checks.inspect"] = function()
	requireBuild()
	return Inspect.Checks(build)
end

handlers["rank.candidates"] = function(request)
	requireBuild()
	return Inspect.Candidates(build, request)
end

-- Advanced analysis: sensitivity, search, replay, encounters and uncertainty (Ext/Engine/Analysis)
handlers["analysis.sensitivity"] = function(request)
	requireBuild()
	return Analysis.Sensitivity(build, request)
end

handlers["analysis.breakpoints"] = function(request)
	requireBuild()
	return Analysis.Breakpoints(build, request)
end

handlers["analysis.search"] = function(request)
	requireBuild()
	return Analysis.Search(build, request)
end

handlers["analysis.replay"] = function(request)
	requireBuild()
	return Analysis.Replay(build, request)
end

handlers["analysis.encounter"] = function(request)
	requireBuild()
	return Analysis.Encounter(build, request)
end

handlers["analysis.uncertainty"] = function(request)
	requireBuild()
	return Analysis.Uncertainty(build, request)
end

-- Knowledge: mechanic support and supplied version/patch comparisons (Ext/Engine/Knowledge)
handlers["knowledge.mechanic_support"] = function(request)
	requireBuild()
	return Knowledge.MechanicSupport(build, request)
end

handlers["knowledge.patch_impact"] = function(request)
	requireBuild()
	return Knowledge.PatchImpact(build, request)
end

handlers["knowledge.compare_versions"] = function(request)
	requireBuild()
	return Knowledge.CompareVersions(build, request)
end

-- Refreshing from a character (Ext/Engine/Character)
handlers["character.info"] = function()
	requireBuild()
	return Character.Info(build)
end

handlers["character.apply"] = function(request)
	requireBuild()
	local report = Character.Apply(build, request.character, request.preserve, request.meta)
	local answer = edited()
	answer.character = report
	return answer
end

-- Uptimes (Ext/Engine/Uptime). Setting them is not an edit of the build: its numbers stay PoB's own.
handlers["uptime.set"] = function(request)
	requireBuild()
	Uptime.Set(build, request.uptimes)
	return { uptimes = Uptime.List(build) }
end

handlers["uptime.plan"] = function()
	requireBuild()
	return { states = jsonArray(Uptime.Plan(build)), uptimes = Uptime.List(build) }
end

handlers["uptime.run"] = function(request)
	requireBuild()
	return { outputs = Uptime.RunPacked(build, request.states) }
end

handlers["uptime.combine"] = function(request)
	requireBuild()
	return Uptime.Combine(build, request.outputs, SUMMARY_STATS)
end

-- JSON null has to reach resources.owned so an unknown currency count keeps its key; other commands keep treating
-- null as absent.
local JSON_NULL = setmetatable({ jsonNull = true }, { __tostring = function() return "null" end })
local function stripNulls(value)
	if value == JSON_NULL then
		return nil
	end
	if type(value) == "table" then
		for key, item in pairs(value) do
			value[key] = stripNulls(item)
		end
	end
	return value
end

-- Takes one JSON request, returns one JSON answer (a single line). Never raises.
function Engine.Handle(requestText)
	local ok, answer = xpcall(function()
		local request, _, err = dkjson.decode(requestText, 1, JSON_NULL)
		if type(request) ~= "table" then
			error("the request isn't a JSON object: "..tostring(err), 0)
		end
		if request.cmd ~= "resources.owned" then
			stripNulls(request)
		end
		-- Host-side cooperative cancellation metadata is accepted on every request.
		Work.Configure(request._work)
		local handler = handlers[request.cmd]
		if not handler then
			error("unknown cmd '"..tostring(request.cmd).."'", 0)
		end
		local result = handler(request) or { }
		result.ok = true
		return result
	end, function(message)
		return tostring(message)
	end)
	Work.Reset()
	if not ok then
		answer = { ok = false, error = answer }
	end
	return dkjson.encode(finite(answer))
end

return Engine
