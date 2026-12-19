-- Path of Building (fork)
--
-- Module: Engine / Gems
-- What a gem picker needs from PoB: every gem it knows, the gems that could go into one socket of a skill group, what
-- the build's numbers would be with each of them there, and the edits PoB's gem boxes make.
--
-- The numbers are upstream's GemSelectControl, unchanged: its UpdateSortCache works out which supports can support
-- the group and sets the calculation up, its DPSBuilder runs one calculation per gem. Here DPSBuilder only gets a
-- list of gems to work out, the way NodePower hands PowerBuilder a slice of the tree, so that several engines can
-- share one ranking. The edits go through the callbacks of the Skills tab's own gem slot controls, so the rules are
-- PoB's. spec/System/TestEngineGems_spec.lua checks both against upstream's controls.
--
local m_floor = math.floor
local m_huge = math.huge
local t_insert = table.insert
local t_sort = table.sort

local Gems = { }

-- The gem boxes key their list by "Default:" and the gem's id (GemSelectControl:PopulateGemList)
local KEY_PREFIX = "Default:"

-- What PoB's tooltip of a skill group says about a support that supports nothing in it (SkillsTab:AddSocketGroupTooltip)
local CANNOT_SUPPORT = "Cannot apply to any of the active skills"

-- A gem's colour in PoB (grantedEffect.color): red, green, blue. White gems (4) have none.
local ATTRIBUTES = { "Str", "Dex", "Int" }

-- The "level" of a ranking, as the defaultGemLevel PoB's gem list then uses
local LEVEL_MODES = { max = "normalMaximum", character = "characterLevel" }

-- What a ranking measures: the build's main skill, as PoB's gem list does, or the skill of the socket's own group as
-- if it were the main one
local MEASURES = { main = true, group = true }

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

local function isWhole(value)
	return type(value) == "number" and value == m_floor(value)
end

local function shallowCopy(source)
	local copy = { }
	for key, value in pairs(source) do
		copy[key] = value
	end
	return copy
end

-- Makes `target` hold exactly `fields` again
local function restoreFields(target, fields)
	for key in pairs(target) do
		if fields[key] == nil then
			target[key] = nil
		end
	end
	for key, value in pairs(fields) do
		target[key] = value
	end
end

-- Recalculates after an edit of the gems. The gem counts PoB's warnings come from (GlobalGemAssignments) are counted
-- first, as PoB's window counts them every frame its Skills tab is shown (SkillsTab:UpdateGemSlots): the gem boxes
-- here count them when a group is shown, which is before its gem changes.
local function rebuild(build)
	build.skillsTab:UpdateGlobalGemCountAssignments()
	build.buildFlag = true
	runCallback("OnFrame")
end

-- "support", "spirit" or "active". Spirit gems are the active gems the game cuts from Uncut Spirit Gems (tiers 4, 8
-- and 14), and the persistent buffs that come from elsewhere (tier 0, such as Leylines).
function Gems.Kind(gemData)
	if gemData.grantedEffect.support then
		return "support"
	end
	local tier = gemData.Tier
	if tier == 4 or tier == 8 or tier == 14 or (gemData.tags.persistent and gemData.tags.buff) then
		return "spirit"
	end
	return "active"
end

-- Every gem PoB knows, for a picker to filter and search, and the stats a ranking can be by (the choices of the Skills
-- tab's "Sort gems by DPS" list, with the build's own first choice as `stat`).
function Gems.Catalog(build)
	local tab = build.skillsTab
	local gems = { }
	for id, gemData in pairs(build.data.gems) do
		local effect = gemData.grantedEffect
		local tags = { }
		for tag, on in pairs(gemData.tags or { }) do
			if on == true then
				t_insert(tags, tag)
			end
		end
		t_sort(tags)
		local first = effect.levels and effect.levels[1]
		t_insert(gems, {
			id = id,
			gameId = gemData.gameId,
			skillId = gemData.grantedEffectId,
			name = gemData.name,
			kind = Gems.Kind(gemData),
			tier = gemData.Tier,
			tags = jsonArray(tags),
			tagString = gemData.tagString,
			gemType = gemData.gemType,
			family = gemData.gemFamily,
			lineage = effect.isLineage and true or false,
			weapon = gemData.weaponRequirements,
			attr = ATTRIBUTES[effect.color],
			reqStr = gemData.reqStr,
			reqDex = gemData.reqDex,
			reqInt = gemData.reqInt,
			levelReq = first and first.levelRequirement,
			maxLevel = gemData.naturalMaxLevel,
			icon = effect.icon,
			granted = effect.fromItem and "item" or effect.fromTree and "tree" or nil,
			legacy = effect.legacy and true or nil,
		})
	end
	t_sort(gems, function(a, b)
		if a.name ~= b.name then
			return a.name < b.name
		end
		return a.id < b.id
	end)
	local stats = { }
	for _, entry in ipairs(tab.controls.sortGemsByDPSFieldControl.list) do
		t_insert(stats, { stat = entry.type, label = entry.label })
	end
	return { gems = jsonArray(gems), stats = jsonArray(stats), stat = tab.sortGemsByDPSField }
end

-- One of the stats of the Skills tab's "Sort gems by DPS" list; none is the build's own choice
local function resolveStat(tab, stat)
	if stat == nil or stat == "" then
		return tab.sortGemsByDPSField
	end
	local names = { }
	for _, entry in ipairs(tab.controls.sortGemsByDPSFieldControl.list) do
		if entry.type == stat then
			return stat
		end
		t_insert(names, entry.type)
	end
	error("gems are ranked by "..table.concat(names, ", ")..", not '"..tostring(stat).."'", 0)
end

local function groupAt(tab, groupArg)
	local index = tonumber(groupArg)
	local group = index and tab.socketGroupList[index]
	if not group then
		error("there is no skill group "..tostring(groupArg), 0)
	end
	if group.explodeSources then
		error("skill group "..index.." comes from the explosions of items: PoB's Skills tab has no gem slots for it", 0)
	end
	return group, index
end

-- A slot of the group: 1 to the number of its gems, or one more for a new gem when `allowNew`
local function slotIn(group, index, slotArg, allowNew)
	local slot = tonumber(slotArg)
	local last = #group.gemList + (allowNew and 1 or 0)
	if not isWhole(slot) or slot < 1 or slot > last then
		if last == 0 then
			error("skill group "..index.." has no gems", 0)
		end
		error(("skill group %d has slots 1 to %d%s, not %s"):format(index, last, allowNew and " (the last for a new gem)" or "", tostring(slotArg)), 0)
	end
	return slot
end

local function gemName(gem)
	return gem.gemData and gem.gemData.name or gem.grantedEffect and gem.grantedEffect.name or gem.nameSpec ~= "" and gem.nameSpec or "the gem"
end

-- Why PoB's Skills tab won't let a gem slot change: its first gem was put there by an item or the tree
local function lockedReason(group, slot)
	local gem = group.gemList[slot]
	local source = group.sourceItem and group.sourceItem.name or group.sourceNode and group.sourceNode.dn or "an item or the passive tree"
	return (gem and gemName(gem) or "the gem").." in slot "..slot.." comes from "..source..": PoB doesn't let it be changed"
end

-- Why a gem isn't in the list PoB's gem boxes offer (GemSelectControl:PopulateGemList)
local function notOffered(tab, gemData)
	local effect = gemData.grantedEffect
	if effect.fromItem then
		return "comes from an item, not from a gem"
	elseif effect.fromTree then
		return "comes from the passive tree, not from a gem"
	end
	local first = effect.levels and effect.levels[1]
	if tab.defaultGemLevel == "characterLevel" and first and first.levelRequirement and first.levelRequirement > (tab.build.characterLevel or 1) then
		return "Requires level "..first.levelRequirement
	end
	return "is not in PoB's list of gems"
end

-- The gems PoB's gem boxes offer, worked out by their own code without a box
local function offeredGems(tab)
	local probe = { gems = { }, skillsTab = tab }
	common.classes.GemSelectControl.PopulateGemList(probe)
	return probe.gems
end

local function isSupport(gemData)
	return gemData.grantedEffect.support and true or false
end

-- "support" or "active" for a gem in a socket; nil for a gem PoB doesn't know
local function kindOf(gem)
	local effect = gem.gemData and gem.gemData.grantedEffect or gem.grantedEffect
	if effect then
		return effect.support and "support" or "active"
	end
end

-- The socket a request names: { group (nil for "new"), index, slot, kind }. `group` is a group's index or "new"; `slot`
-- counts from 1 in the group's gem list, one past the last gem being a new socket. A socket holding a gem ranks gems of
-- that gem's kind: a support put where the active gem is would rank the skill PoB falls back to. A new socket ranks
-- supports without `kind`, or actives in a group without gems.
local function resolveSocket(tab, request)
	local kind = request.kind
	if request.group == "new" then
		if request.slot ~= nil and tonumber(request.slot) ~= 1 then
			error("a new skill group has one socket: slot 1", 0)
		end
		if kind ~= nil and kind ~= "new" then
			error("a new skill group is ranked with kind 'new', not '"..tostring(kind).."'", 0)
		end
		return { slot = 1, kind = "new" }
	end
	local group, index = groupAt(tab, request.group)
	local slot = slotIn(group, index, request.slot, true)
	local gem = group.gemList[slot]
	local occupant = gem and kindOf(gem)
	if kind == nil then
		if gem then
			kind = occupant or "active"
		else
			kind = #group.gemList == 0 and "active" or "support"
		end
	elseif kind ~= "active" and kind ~= "support" then
		error("a socket of a skill group is ranked with kind 'active' or 'support', not '"..tostring(kind).."'", 0)
	elseif occupant and kind ~= occupant then
		error(("slot %d of skill group %d holds %s, %s gem: it is ranked with kind '%s', not '%s'"):format(slot, index, gemName(gem), occupant == "active" and "an active" or "a support", occupant, kind), 0)
	end
	return { group = group, index = index, slot = slot, kind = kind }
end

-- A ranking's or a new gem's `level`: "max", "character", "current", a gem level, or nil for the build's own setting
local function checkLevel(level)
	if level == "" then
		return nil
	end
	if level ~= nil and not LEVEL_MODES[level] and level ~= "current" and not (isWhole(level) and level >= 1) then
		error("level is 'character', 'max', 'current' or a gem level, not '"..tostring(level).."'", 0)
	end
	return level
end

-- Makes PoB's Skills tab give a gem it puts into a socket the level `level` names (ProcessGemLevel), `current` being
-- the gem in the socket now, and starts the corruption a new gem gets where a run of PoB's gem list starts it. A
-- ranking and skills.setGem both use it, so that a gem goes in as it was worked out. Returns what puts the tab back.
local function useLevel(tab, level, current)
	local saved = { level = tab.defaultGemLevel, corruptionLevel = tab.defaultCorruptionLevel, corruptionState = tab.defaultCorruptionState }
	if LEVEL_MODES[level] then
		tab.defaultGemLevel = LEVEL_MODES[level]
	end
	local wanted = isWhole(level) and level or level == "current" and current and current.level or nil
	if wanted then
		-- Every gem at this level, or the nearest it has (as calcLib.validateGemLevel limits a gem's level)
		tab.ProcessGemLevel = function(_, gemData)
			local probe = { level = wanted, gemData = gemData }
			calcLib.validateGemLevel(probe)
			return probe.level
		end
	end
	-- ProcessGemLevel sets the corruption a new gem gets as it goes, so the first gem would get whatever the last one
	-- before it left: start as the level setting does
	if tab.defaultGemLevel == "corruptedMaximum" then
		tab.defaultCorruptionLevel, tab.defaultCorruptionState = 1, true
	elseif tab.defaultGemLevel ~= "awakenedMaximum" then
		tab.defaultCorruptionLevel, tab.defaultCorruptionState = 0, false
	end
	return function()
		tab.ProcessGemLevel = nil
		tab.defaultGemLevel = saved.level
		tab.defaultCorruptionLevel = saved.corruptionLevel
		tab.defaultCorruptionState = saved.corruptionState
	end
end

-- Makes the gem box's calculations measure the skill of the group at `index` as if it were the build's main skill.
-- Upstream's calculator takes the main group as an override, as calcs.calcFullDPS does for each skill of Full DPS; the
-- base is then that skill as the build is, worked out the way UpdateSortCache works out its own.
local function measureGroup(sortCache, index)
	local calcFunc = sortCache.calcFunc
	sortCache.calcFunc = function(override, ...)
		local own = copyTable(override or { }, true)
		own.mainSocketGroup = index
		return calcFunc(own, ...)
	end
	local output = sortCache.calcFunc(nil, sortCache.useFullDPS)
	local field = sortCache.dpsField
	local base = (field == "FullDPS" and output[field] ~= nil and output[field]) or (output.Minion and output.Minion.CombinedDPS) or (output[field] ~= nil and output[field]) or 0
	sortCache.baseDPS = base
	for key in pairs(sortCache.dps) do
		sortCache.dps[key] = base
	end
end

-- A copy of every skill group and gem as it is, for putting back exactly: upstream's calculations write to the gems
-- they calculate (CalcActiveSkill clears skillPart on a gem whose skill has no parts, for one), and the gem box puts
-- back only the fields it changed itself.
local function snapshotSkills(tab)
	local groups = { }
	for _, group in ipairs(tab.socketGroupList) do
		local gems = { }
		for _, gem in ipairs(group.gemList) do
			t_insert(gems, { gem = gem, fields = shallowCopy(gem) })
		end
		t_insert(groups, { group = group, fields = shallowCopy(group), gemList = shallowCopy(group.gemList), gems = gems })
	end
	return { list = tab.socketGroupList, groups = shallowCopy(tab.socketGroupList), saved = groups }
end

local function restoreSkills(snapshot)
	restoreFields(snapshot.list, snapshot.groups)
	for _, saved in ipairs(snapshot.saved) do
		restoreFields(saved.group, saved.fields)
		restoreFields(saved.group.gemList, saved.gemList)
		for _, entry in ipairs(saved.gems) do
			restoreFields(entry.gem, entry.fields)
		end
	end
end

-- Sets PoB's Skills tab up as its gem box at the socket would be when its list drops down, with the stat, the gem
-- level and the measure of the request, and calls `work`. Everything is put back afterwards, also when `work` fails:
-- the gem lists, the shown group, the tab's settings, and the calculator's cache.
-- With `calculates`, the box gets a calculator of its own, as it would get right after the build was calculated.
-- Upstream's calculator keeps the environment of its first quick calculation for the ones after it, items included
-- (getMiscCalculator's fastEnv, with the gem box's requirementsItems), until the build is calculated again. The build's
-- own calculator would therefore work a ranking out with the items of the weapon set of whichever ranking came first
-- since the last edit on this engine; one of its own costs one calculation of the build per request.
local function atSocket(build, request, work, calculates)
	local tab = build.skillsTab
	local socket = resolveSocket(tab, request)
	local stat = resolveStat(tab, request.stat)
	local level = checkLevel(request.level)
	local measure = request.measure
	if measure == nil or measure == "" then
		measure = "main"
	elseif not MEASURES[measure] then
		error("a ranking measures 'main' (the build's main skill) or 'group' (the skill of the socket's group), not '"..tostring(measure).."'", 0)
	end

	local saved = { displayGroup = tab.displayGroup, sortField = tab.sortGemsByDPSField }
	local skills = snapshotSkills(tab)
	local calculatorCache = shallowCopy(GlobalCache.cachedData.CALCULATOR)
	local control, searchStr, restoreLevel
	local ok, result = pcall(function()
		local calcFunc = calculates and build.calcsTab.calcs.getMiscCalculator(build)
		local group = socket.group
		if socket.kind == "new" then
			-- A group as the "New" button of PoB's list of skill groups makes it, after the others, for this run only
			group = { label = "", enabled = true, gemList = { } }
			t_insert(tab.socketGroupList, group)
		end
		local current = group.gemList[socket.slot]
		tab.sortGemsByDPSField = stat
		restoreLevel = useLevel(tab, level, current)

		tab:SetDisplayGroup(group)
		control = tab.gemSlots[socket.slot].nameSpec
		if not control:IsEnabled() then
			error(lockedReason(group, socket.slot), 0)
		end
		searchStr = control.searchStr
		control.searchStr = control.searchStr or ""
		control.sortGemsBy = nil
		control.sortCache = nil
		control:UpdateSortCache()
		if calcFunc then
			control.sortCache.calcFunc = calcFunc
		end
		-- The box would start DPSBuilder on its next frame; here the caller runs it
		control.dpsBuildFlag = false
		local index = isValueInArray(tab.socketGroupList, group)
		if measure == "group" and index ~= build.mainSocketGroup then
			measureGroup(control.sortCache, index)
		end
		return work({ tab = tab, control = control, group = group, socket = socket, stat = stat, measure = measure, current = current })
	end)

	if control then
		control.sortCache = nil
		control.dpsBuildFlag = false
		control.searchStr = searchStr
	end
	if restoreLevel then
		restoreLevel()
	end
	tab.sortGemsByDPSField = saved.sortField
	-- Once without the group of a "new" run before showing the group that was shown (which counts the groups' gems),
	-- and once more because showing a group processes its gems again
	restoreSkills(skills)
	tab:SetDisplayGroup(saved.displayGroup)
	restoreSkills(skills)
	restoreFields(GlobalCache.cachedData.CALCULATOR, calculatorCache)
	if not ok then
		error(result, 0)
	end
	return result
end

local function currentId(gem)
	if gem then
		return gem.gemData and gem.gemData.id or gem.gemId
	end
end

-- The base a ranking reports across states, averaged as Gems.Run averages each row's value
local function weightedBase(results, weights)
	local base = 0
	for index, result in ipairs(results) do
		if result.base ~= nil then
			base = base + (weights[index] or 1) * result.base
		end
	end
	return base
end

-- The gems that could go into a socket, for gems.run. `ids` holds every gem of the socket's kind that PoB's gem list
-- offers (legacy gems only when the build shows them): first the ones that get a calculation, then the rest, each
-- part sorted by id. For a support socket, the ones that get a calculation are those that can support a skill of the
-- group, `canSupport`; the others can't change anything.
function Gems.Candidates(build, request)
	local Combat = LoadModule("Ext/Engine/Combat")
	local profile = Combat.Get(build)
	local states = Combat.States(build, profile)
	local function candidates()
		return atSocket(build, request, function(at)
			local sortCache = at.control.sortCache
			local wantSupport = at.socket.kind == "support"
			local calculated, others, canSupport = { }, { }, { }
			for key, gemData in pairs(at.control.gems) do
				if isSupport(gemData) == wantSupport and (at.tab.showLegacyGems or not gemData.grantedEffect.legacy) then
					if not wantSupport or sortCache.canSupport[key] then
						t_insert(calculated, gemData.id)
						if wantSupport then
							t_insert(canSupport, gemData.id)
						end
					else
						t_insert(others, gemData.id)
					end
				end
			end
			t_sort(calculated)
			t_sort(others)
			t_sort(canSupport)
			for _, id in ipairs(others) do
				t_insert(calculated, id)
			end
			return {
				kind = at.socket.kind,
				group = at.socket.index or "new",
				slot = at.socket.slot,
				current = currentId(at.current),
				stat = at.stat,
				measure = at.measure,
				base = sortCache.baseDPS,
				ids = jsonArray(calculated),
				canSupport = jsonArray(canSupport),
			}
		end)
	end
	if #states == 1 and next(states[1].values) == nil then
		return candidates()
	end
	local weights = { }
	local results = Combat.WithStates(build, profile, function(_, weight, index)
		weights[index] = weight
		return candidates()
	end)
	local merged = results[1]
	merged.base = weightedBase(results, weights)
	return merged
end

-- Whether a calculated active gem works in its socket: one of the skills it gives in that calculation is not disabled.
-- Otherwise PoB's reason, as its sidebar shows it under "Skill disabled:".
local function activeVerdict(env, gemInstance, group)
	local found, reason = false, nil
	for _, skill in ipairs(env.player.activeSkillList) do
		local effect = skill.activeEffect
		if effect and effect.srcInstance == gemInstance then
			found = true
			local flags = effect.statSet and effect.statSet.skillFlags
			if not (flags and flags.disable) then
				return true
			end
			reason = reason or skill.disableReason
		end
	end
	if found then
		return false, reason or "PoB disables this skill here"
	elseif not group.enabled then
		return false, "The skill group is disabled"
	end
	return false, "PoB makes no skill of it in this group"
end

-- Runs upstream's DPSBuilder over `pending` (keys of the gem box's list), through a field of this one box that wraps
-- the class's CalcOutputWithThisGem (put back afterwards).
-- A gem worked out in place of another is corrupted as picking it in the box would make it: upstream's list leaves
-- the gem there as it is, but the box's callback corrupts the gem it puts in (+1 level) whenever PoB's gem level
-- setting has started corrupting new gems (SkillsTab:CreateGemSlot), and skills.setGem goes through that callback.
-- The same gem again stays as it is, as it does there.
-- For active gems it also notes, per gem, the calculation PoB set up for it, to tell from it whether the gem's skill
-- works (activeVerdict). Two things are watched for that, both put back afterwards:
-- * the box's CalcOutputWithThisGem, which gives the gem instance it calculated with;
-- * calcs.initEnv, the one way PoB's calculator sets up a calculation: the first set up during a gem's calculation is
--   that gem's (the calculator's fast pass, or for FullDPS the pass of calcFullDPS, which holds every skill).
-- Upstream's calculator keeps its environment in a local of a closure (getMiscCalculator's fastEnv); reading that
-- with debug.getupvalue would depend on the local's name and see nothing on the FullDPS pass. A gem whose calculation
-- can't be seen this way is an error, never a guess, so a change upstream fails spec/System/TestEngineGems_spec.lua.
local function runBuilder(build, control, pending, group, watchActives)
	control.sortCache.pendingGems = pending
	local verdicts = { }
	local tab = build.skillsTab
	local calcsModule = build.calcsTab.calcs
	local initEnv = calcsModule.initEnv
	local watching, seen = false, nil
	if watchActives then
		local function keep(env, ...)
			if watching and seen == nil then
				seen = env
			end
			return env, ...
		end
		calcsModule.initEnv = function(initBuild, mode, override, specEnv, ...)
			-- PoB's fast pass works in the environment of the gem before it (fastEnv in Calcs.lua) and picks a main
			-- skill only when the group has one (CalcSetup.lua), so a gem PoB makes no skill of would keep the skill
			-- of the gem before it and get that gem's number. Without that skill PoB takes its default attack, as it
			-- does on its first pass and when the gem goes into the build. With accelerate.skills PoB doesn't set
			-- the skills up again and needs the one it has.
			local last = watching and specEnv and specEnv.env
			if last and not (specEnv.accelerate and specEnv.accelerate.skills) then
				last.player.mainSkill = nil
			end
			return keep(initEnv(initBuild, mode, override, specEnv, ...))
		end
	end
	local calcOne = control.CalcOutputWithThisGem
	control.CalcOutputWithThisGem = function(self, calcFunc, gemData, ...)
		local old = group.gemList[self.index]
		local corruption = old and old.gemId ~= gemData.id and { old.corrupted, old.corruptLevel }
		local function calcCorrupted(...)
			-- As the callback does after ProcessGemLevel has given the gem its level
			if corruption and tab.defaultCorruptionLevel == 1 then
				old.corrupted, old.corruptLevel = true, 1
			end
			return calcFunc(...)
		end
		watching, seen = watchActives, nil
		local output, gemInstance = calcOne(self, calcCorrupted, gemData, ...)
		watching = false
		if corruption then
			old.corrupted, old.corruptLevel = corruption[1], corruption[2]
		end
		if watchActives then
			if not seen or not gemInstance then
				error("PoB worked out "..gemData.name.." without a calculation this engine can see: upstream's gem list has changed (see Ext/Engine/Gems.lua)", 0)
			end
			local usable, reason = activeVerdict(seen, gemInstance, group)
			verdicts[gemData.id] = { usable = usable, reason = reason }
			seen = nil
		end
		return output, gemInstance
	end
	local builder = coroutine.create(control.DPSBuilder)
	local ok, err = true, nil
	while ok and coroutine.status(builder) ~= "dead" do
		ok, err = coroutine.resume(builder, control)
	end
	calcsModule.initEnv = initEnv
	control.CalcOutputWithThisGem = nil
	if not ok then
		error(err, 0)
	end
	return verdicts
end

-- A value that isn't a finite number sorts as none: the answer leaves it out (Engine.lua), and app/engine/src/pool.rs
-- puts a row without one after those with one, so the rows of one engine and of several come in the same order
local function sortValue(value)
	if type(value) ~= "number" or value ~= value or value == m_huge or value == -m_huge then
		return -m_huge
	end
	return value
end

-- Usable rows first, then by value, best first (none last); equal values by id
local function rowBefore(a, b)
	if a.usable ~= b.usable then
		return a.usable
	end
	local valueA, valueB = sortValue(a.value), sortValue(b.value)
	if valueA ~= valueB then
		return valueA > valueB
	end
	return a.id < b.id
end

-- What the build's `stat` would be with each gem of `ids` in the socket, as PoB's gem list works it out:
-- { base, stat, measure, rows = { { id, value, usable, reason? }, ... } }, rows sorted usable first, then best first.
-- The stat is the build's main skill's, or with `measure` "group" the socket's group's as if it were the main one.
-- `ids` must all be of the socket's kind (gems.candidates); any slice of them can be asked for, in any order.
-- A gem that can't work there is usable = false with PoB's reason: a support that supports none of the group's skills
-- (value: the stat as it is), an active gem whose skill PoB disables (value: what PoB worked out, often 0), an
-- active gem PoB makes no skill of (value: the stat of PoB's default attack, which the group is left with), or a gem
-- PoB's list doesn't offer at this gem level (value: the stat as it is).
local function runOnce(build, request)
	if type(request.ids) ~= "table" then
		error("gems.run needs 'ids', the gems to work out (from gems.candidates)", 0)
	end
	if request.kind == nil then
		error("gems.run needs 'kind', the one gems.candidates answered", 0)
	end
	return atSocket(build, request, function(at)
		local control, sortCache = at.control, at.control.sortCache
		local wantSupport = at.socket.kind == "support"
		local rows, pending, seen = { }, { }, { }
		for _, id in ipairs(request.ids) do
			local gemData = type(id) == "string" and build.data.gems[id]
			if not gemData then
				error("there is no gem "..tostring(id), 0)
			end
			if seen[id] then
				error("gem "..id.." is in 'ids' twice", 0)
			end
			seen[id] = true
			if isSupport(gemData) ~= wantSupport then
				error(gemData.name.." is "..(wantSupport and "an active gem" or "a support gem")..": this socket ranks "..(wantSupport and "supports" or "active gems"), 0)
			end
			local key = KEY_PREFIX..id
			local row = { id = id }
			if not control.gems[key] then
				row.value, row.usable, row.reason = sortCache.baseDPS, false, notOffered(at.tab, gemData)
			elseif wantSupport and not sortCache.canSupport[key] then
				row.usable, row.reason = false, CANNOT_SUPPORT
			else
				t_insert(pending, key)
			end
			t_insert(rows, row)
		end
		local verdicts = runBuilder(build, control, pending, at.group, not wantSupport)
		for _, row in ipairs(rows) do
			if row.value == nil then
				row.value = sortCache.dps[KEY_PREFIX..row.id]
			end
			if row.usable == nil then
				local verdict = verdicts[row.id]
				if wantSupport then
					row.usable = true
				elseif verdict then
					row.usable, row.reason = verdict.usable, verdict.reason
				else
					error("PoB didn't work out "..build.data.gems[row.id].name, 0)
				end
			end
		end
		t_sort(rows, rowBefore)
		return { base = sortCache.baseDPS, stat = at.stat, measure = at.measure, rows = jsonArray(rows) }
	end, true)
end

-- Public entry: with a combat profile or uptimes, ranks in every state and averages the values by share of time.
function Gems.Run(build, request)
	local Combat = LoadModule("Ext/Engine/Combat")
	local profile = Combat.Get(build)
	local states = Combat.States(build, profile)
	if #states == 1 and next(states[1].values) == nil then
		return runOnce(build, request)
	end
	local weights = { }
	local results = Combat.WithStates(build, profile, function(_, weight, index)
		weights[index] = weight
		return runOnce(build, request)
	end)
	local merged = { base = weightedBase(results, weights), stat = results[1].stat, measure = results[1].measure, rows = { } }
	local byId, order = { }, { }
	for index, result in ipairs(results) do
		local weight = weights[index] or 1
		for _, row in ipairs(result.rows) do
			local target = byId[row.id]
			if not target then
				target = { id = row.id, usable = row.usable, reason = row.reason }
				byId[row.id] = target
				t_insert(order, target)
			end
			if row.usable then
				target.usable = true
				target.reason = nil
			elseif target.usable == nil then
				target.usable = false
				target.reason = row.reason
			end
			if row.value ~= nil and (target.usable or row.usable) then
				target.value = (target.value or 0) + weight * row.value
			end
		end
	end
	merged.rows = jsonArray(order)
	t_sort(merged.rows, rowBefore)
	return merged
end

-- A gem that isn't in a socket, as PoB's gem list makes one for the tooltip of the gem under the pointer
-- (GemSelectControl:Draw): at the level `level` names ("max", "character", a gem level, or nil for the build's own
-- setting) and PoB's default quality. "current" is the level of a gem in a socket, which this gem isn't in. Changes
-- nothing.
function Gems.Instance(build, gemId, level)
	local tab = build.skillsTab
	local gemData = type(gemId) == "string" and build.data.gems[gemId]
	if not gemData then
		error("there is no gem "..tostring(gemId), 0)
	end
	level = checkLevel(level)
	if level == "current" then
		error("a gem that isn't in a socket has no current level: level is 'character', 'max' or a gem level", 0)
	end
	local restoreLevel = useLevel(tab, level)
	local ok, gemLevel = pcall(tab.ProcessGemLevel, tab, gemData)
	local corruptLevel, corrupted = tab.defaultCorruptionLevel, tab.defaultCorruptionState == true
	restoreLevel()
	if not ok then
		error(gemLevel, 0)
	end
	return {
		level = gemLevel,
		quality = tab.defaultGemQuality or 0,
		count = 1,
		enabled = true,
		enableGlobal1 = true,
		enableGlobal2 = true,
		gemId = gemData.id,
		nameSpec = gemData.name,
		skillId = gemData.grantedEffectId,
		gemData = gemData,
		corruptLevel = corruptLevel,
		corrupted = corrupted,
	}
end

-- What PoB's gem list shows for the gem under the pointer while it is dropped down at a socket (GemSelectControl:Draw):
-- the gem as it would go in, at the build's gem level and quality settings, and the build's numbers with it there, for
-- "Selecting this gem will give you:". `group` and `slot` name the socket as for gems.candidates. Changes nothing.
-- Returns { gem = the gem instance, base = the build's output, output = the output with the gem in the socket }.
function Gems.Compare(build, request)
	local gemData = type(request.gemId) == "string" and build.data.gems[request.gemId]
	if not gemData then
		error("there is no gem "..tostring(request.gemId), 0)
	end
	return atSocket(build, { group = request.group, slot = request.slot }, function(at)
		local tab = at.tab
		local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
		if not calcFunc then
			error("PoB has no calculation of the build yet", 0)
		end
		local output = at.control:CalcOutputWithThisGem(calcFunc, gemData, at.stat == "FullDPS")
		return {
			gem = {
				level = tab:ProcessGemLevel(gemData),
				quality = tab.defaultGemQuality or 0,
				count = 1,
				enabled = true,
				enableGlobal1 = true,
				enableGlobal2 = true,
				gemId = gemData.id,
				nameSpec = gemData.name,
				skillId = gemData.grantedEffectId,
				gemData = gemData,
				corruptLevel = tab.defaultCorruptionLevel,
				corrupted = tab.defaultCorruptionState == true,
			},
			base = calcBase,
			output = output,
		}
	end)
end

-- Puts a gem into a socket the way picking it in the gem box of PoB's Skills tab does (SkillsTab:CreateGemSlot, the
-- callback of slot.nameSpec): a new gem keeps the quality of the gem it replaces, or gets PoB's default quality. Its
-- level is the one `level` names, as gems.run works it out ("max", "character", "current", a gem level), or the one
-- PoB's default gem level setting gives. `group` "new" makes a new skill group with the "New" button of PoB's list of
-- groups and puts the gem in its slot 1. The same gem again changes nothing but its level, through the level box.
-- Returns whether anything changed.
local function putGem(tab, gemData, groupArg, group, slot, level)
	if not offeredGems(tab)[KEY_PREFIX..gemData.id] then
		error(gemData.name.." "..notOffered(tab, gemData), 0)
	end
	if groupArg == "new" then
		tab.controls.groupList.controls.new.onClick()
	else
		local gem = group.gemList[slot]
		if gem and gem.gemId == gemData.id and gem.gemData == gemData then
			local wanted = level ~= nil and tab:ProcessGemLevel(gemData)
			if not wanted or wanted == gem.level then
				return false
			end
			tab:SetDisplayGroup(group)
			if not tab.gemSlots[slot].level:IsEnabled() then
				error(lockedReason(group, slot), 0)
			end
			tab.gemSlots[slot].level:SetText(wanted, true)
			return true
		end
		tab:SetDisplayGroup(group)
		if not tab.gemSlots[slot].nameSpec:IsEnabled() then
			error(lockedReason(group, slot), 0)
		end
	end
	local box = tab.gemSlots[slot].nameSpec
	box:SetText(gemData.name)
	-- What the box's UpdateGem passes on when a gem is picked from its list: the gem, an undo step, the name matches
	box.gemChangeFunc(gemData.id, true, false, true)
	return true
end

function Gems.SetGem(build, groupArg, slotArg, gemId, level)
	local tab = build.skillsTab
	local gemData = type(gemId) == "string" and build.data.gems[gemId]
	if not gemData then
		error("there is no gem "..tostring(gemId), 0)
	end
	level = checkLevel(level)
	local group, slot = nil, 1
	if groupArg == "new" then
		if slotArg ~= nil and tonumber(slotArg) ~= 1 then
			error("a new skill group has one socket: slot 1", 0)
		end
	else
		local index
		group, index = groupAt(tab, groupArg)
		slot = slotIn(group, index, slotArg, true)
	end
	local restoreLevel = useLevel(tab, level, group and group.gemList[slot])
	local ok, result = pcall(putGem, tab, gemData, groupArg, group, slot, level)
	restoreLevel()
	if not ok then
		error(result, 0)
	end
	if result then
		rebuild(build)
	end
end

-- Changes a gem's level, quality or whether it is enabled, through the Skills tab's level box, quality box and
-- checkbox of its slot (their callbacks in SkillsTab:CreateGemSlot), as typing into them or clicking does. The boxes
-- take two digits; PoB keeps a level within what the gem has. A field that is already so is left alone.
function Gems.Edit(build, groupArg, slotArg, changes)
	local tab = build.skillsTab
	local group, index = groupAt(tab, groupArg)
	local slot = slotIn(group, index, slotArg, false)
	local gem = group.gemList[slot]
	local level, quality, enabled = changes.level, changes.quality, changes.enabled
	if level == nil and quality == nil and enabled == nil then
		error("skills.gem changes 'level', 'quality' or 'enabled'", 0)
	end
	if level ~= nil and not (isWhole(level) and level >= 1 and level <= 99) then
		error("level is a whole number from 1 to 99, not '"..tostring(level).."'", 0)
	end
	if quality ~= nil and not (isWhole(quality) and quality >= 0 and quality <= 99) then
		error("quality is a whole number from 0 to 99, not '"..tostring(quality).."'", 0)
	end
	if enabled ~= nil and type(enabled) ~= "boolean" then
		error("enabled is true or false, not '"..tostring(enabled).."'", 0)
	end
	tab:SetDisplayGroup(group)
	local controls = tab.gemSlots[slot]
	level = level ~= gem.level and level or nil
	quality = quality ~= gem.quality and quality or nil
	if enabled ~= nil and enabled == (gem.enabled and true or false) then
		enabled = nil
	end
	for _, change in ipairs({ { level, controls.level }, { quality, controls.quality }, { enabled, controls.enabled } }) do
		if change[1] ~= nil and not change[2]:IsEnabled() then
			error(lockedReason(group, slot), 0)
		end
	end
	if enabled ~= nil and not gem.gemData then
		error("PoB can't switch "..gemName(gem).." on or off: it doesn't know the gem", 0)
	end
	if level ~= nil then
		controls.level:SetText(level, true)
	end
	if quality ~= nil then
		controls.quality:SetText(quality, true)
	end
	if enabled ~= nil then
		controls.enabled.state = enabled
		controls.enabled.changeFunc(enabled)
	end
	rebuild(build)
end

-- Takes a gem out of its group with the "x" button of its slot in PoB's Skills tab; the gems after it move up.
function Gems.Remove(build, groupArg, slotArg)
	local tab = build.skillsTab
	local group, index = groupAt(tab, groupArg)
	local slot = slotIn(group, index, slotArg, false)
	tab:SetDisplayGroup(group)
	local button = tab.gemSlots[slot].delete
	if not button:IsEnabled() then
		error(lockedReason(group, slot), 0)
	end
	button.onClick()
	rebuild(build)
end

return Gems
