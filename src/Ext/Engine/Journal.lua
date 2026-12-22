-- Path of Building (fork)
--
-- Module: Engine / Journal
-- One undo history for the edits the engine makes to the passive tree, the skills, the items and the configuration.
--
-- PoB keeps an undo stack in each of the four (UndoHandler in build.spec, build.skillsTab, build.itemsTab and
-- build.configTab), and its window undoes whichever tab is open. Here edits arrive in one order from one interface, so
-- the journal notes which of the four each edit changed, and undo and redo walk it and call that part's own Undo or
-- Redo: what comes back is what PoB brings back. A part PoB keeps no undo stack for can be added (Journal.AddPart):
-- the character level (Ext/Engine/BuildInfo.lua).
-- The Items tab's edits come from the Stash and the list view alike (Ext/Engine/Items.lua, Ext/Engine/Slots.lua). Its
-- first undo state is taken again once a build has loaded (Ext/Engine/Engine.lua, `load`), and its undo is followed
-- by the flask and charm Activate boxes (restoreActive below): two things PoB's own Items tab gets wrong.
--
-- An edit is recognised by the undo states PoB added for it: Note compares the top of each stack with the one it saw
-- last. Every state added during one edit is folded into its newest, so one undo goes back to where the edit started.
-- That covers an edit that adds two (a new group, then its gem), and states PoB adds of its own while it recalculates
-- (SkillsTab:ReconcileSocketGroupWeaponSets moves skill groups between weapon sets). An edit that adds no state
-- changed nothing and is not recorded.
-- PoB's calculation also adds a skill group for a skill an item or the passive tree grants, and takes it away when the
-- item or the node is gone, moving the groups after it and the main skill (CalcSetup), without an undo state: PoB's own
-- undo of the tree brings the node back, but not the groups as they were. An edit after which the skill groups are not
-- the ones of the top skills state gets a skills state too, so that undoing it puts them back.
-- PoB keeps 100 steps per stack and drops the oldest when a state is added to a full one: an edit that adds two to a
-- full stack leaves 99 after folding. The journal keeps at most 100 entries of at most one step per part, and drops its
-- oldest ones when a stack holds fewer steps than the entries need, so a stack never runs out before the journal does.
--
local t_insert = table.insert
local t_remove = table.remove

local Journal = { }

Journal.LIMIT = 100

local PARTS = { "tree", "skills", "items", "config" }

-- Oldest first; `cursor` is the entry the next undo takes back, 0 when there is none
local entries, entryIds, cursor = { }, { }, 0
-- The part objects the journal belongs to, and the top of each one's undo stack when it last looked
local objects, tops = { }, { }

-- Monotonic edit identity and reset epoch: a bounded cursor alone cannot tell an evicted edit from none.
local sequence, epoch = 0, 0
-- A transaction checkpoint of the build, its undo/redo stacks and the journal itself (Journal.Capture).
local captured = nil

-- Parts PoB keeps no undo stack for, which the engine keeps one for itself (Journal.AddPart)
local addedParts = { }

local function objectOf(build, part)
	if addedParts[part] then
		return addedParts[part](build)
	end
	if part == "tree" then
		return build.spec
	elseif part == "skills" then
		return build.skillsTab
	elseif part == "items" then
		return build.itemsTab
	end
	return build.configTab
end

local function indexOf(list, value)
	for index, item in ipairs(list) do
		if item == value then
			return index
		end
	end
end

local function look(build)
	for _, part in ipairs(PARTS) do
		local object = objectOf(build, part)
		objects[part] = object
		tops[part] = object.undo[1]
	end
end

-- What the calculation changes in a skills state (SkillsTab:CreateUndoState) when it adds or takes away a group of a
-- granted skill: the groups in order, by where they come from (none for the user's own), and the main skill of the
-- sidebar and of the Calcs tab
local function groupsShape(groups, main, calcsMain)
	local parts = { tostring(main), tostring(calcsMain) }
	for _, group in ipairs(groups) do
		t_insert(parts, tostring(group.source))
	end
	return table.concat(parts, "|")
end

-- Adds a skills state when the calculation changed the skill groups since the top one
local function keepGroups(build, noClearRedo)
	local tab = build.skillsTab
	local state = tab.undo[1]
	local set = state and state.skillSets[state.activeSkillSetId]
	if set and groupsShape(set.socketGroupList, state.activeSocketGroup, state.activeSocketGroup2) ~= groupsShape(tab.socketGroupList, build.mainSocketGroup, build.calcsTab.input.skill_number) then
		tab:AddUndoState(noClearRedo)
	end
end

-- Drops the oldest entries until every part's undo stack holds a step for each entry that can be undone in it
local function trim()
	while cursor > 0 do
		local needed = { }
		for index = 1, cursor do
			for _, part in ipairs(entries[index]) do
				needed[part] = (needed[part] or 0) + 1
			end
		end
		local short = false
		for part, count in pairs(needed) do
			short = short or #objects[part].undo - 1 < count
		end
		if not short then
			return
		end
		t_remove(entries, 1)
		t_remove(entryIds, 1)
		cursor = cursor - 1
	end
end

-- Starts an empty history for the build as it is: call it after loading a build.
function Journal.Reset(build)
	entries, entryIds, cursor = { }, { }, 0
	epoch = epoch + 1
	keepGroups(build)
	look(build)
end

-- A build that was loaded without Reset has new parts, and nothing in the journal applies to it
local function inStep(build)
	for _, part in ipairs(PARTS) do
		if objectOf(build, part) ~= objects[part] then
			Journal.Reset(build)
			return false
		end
	end
	return true
end

-- Records the edit just made: every part whose undo stack grew since the journal last looked. Call it after every
-- edit; after anything else it finds nothing and records nothing.
function Journal.Note(build)
	if not inStep(build) then
		return
	end
	local grew = false
	for _, part in ipairs(PARTS) do
		grew = grew or objects[part].undo[1] ~= tops[part]
	end
	if not grew then
		return
	end
	keepGroups(build)
	local changed = { }
	for _, part in ipairs(PARTS) do
		local undo = objects[part].undo
		if undo[1] ~= tops[part] then
			local at = indexOf(undo, tops[part])
			if not at then
				-- The stack was started again (UndoHandler:ResetUndo): what came before is gone
				Journal.Reset(build)
				return
			end
			for _ = 2, at - 1 do
				t_remove(undo, 2)
			end
			t_insert(changed, part)
		end
	end
	look(build)
	if #changed == 0 then
		return
	end
	-- After an undo, a new edit drops what could have been redone, in every part
	for index = #entries, cursor + 1, -1 do
		entries[index] = nil
		entryIds[index] = nil
	end
	for _, part in ipairs(PARTS) do
		wipeTable(objects[part].redo)
	end
	sequence = sequence + 1
	t_insert(entries, changed)
	t_insert(entryIds, sequence)
	if #entries > Journal.LIMIT then
		t_remove(entries, 1)
		t_remove(entryIds, 1)
	end
	cursor = #entries
	trim()
end

-- PoB's Items tab undo (ItemsTab:RestoreUndoState) brings back the item sets but not the flask and charm "Activate" boxes
-- of the slots, which the calculation reads: they are set from the item set in use, as ItemsTab:SetActiveItemSet does
local function restoreActive(itemsTab)
	for slotName, slot in pairs(itemsTab.slots) do
		local saved = not slot.nodeId and itemsTab.activeItemSet[slotName]
		if saved and slot.controls.activate then
			slot.active = saved.active
			slot.controls.activate.state = slot.active
		end
	end
end

-- Recalculates with the gems counted again for PoB's warnings, as an edit of the gems does (Ext/Engine/Gems.lua)
local function rebuild(build)
	build.skillsTab:UpdateGlobalGemCountAssignments()
	build.buildFlag = true
	runCallback("OnFrame")
end

-- Undoes or redoes one entry in every part it names, then recalculates once. A state PoB adds while recalculating, or
-- the skills state for groups the calculation changed, belongs to this step: it takes the place of the state before
-- it, and the redo states it threw away come back.
local function step(build, entry, method)
	for _, part in ipairs(entry) do
		local object = objects[part]
		if (method == "Undo" and not object.undo[2]) or (method == "Redo" and not object.redo[1]) then
			Journal.Reset(build)
			error("PoB's own undo history of the "..part.." is shorter than the engine's: the history starts again here", 0)
		end
	end
	for _, part in ipairs(entry) do
		objects[part][method](objects[part])
		if part == "items" then
			restoreActive(objects[part])
		end
	end
	look(build)
	local redos = { }
	for _, part in ipairs(PARTS) do
		redos[part] = { unpack(objects[part].redo) }
	end
	rebuild(build)
	keepGroups(build, true)
	for _, part in ipairs(PARTS) do
		local object = objects[part]
		local undo = object.undo
		if undo[1] ~= tops[part] then
			local at = indexOf(undo, tops[part])
			if not at then
				Journal.Reset(build)
				return
			end
			for _ = 2, at do
				t_remove(undo, 2)
			end
			wipeTable(object.redo)
			for index, state in ipairs(redos[part]) do
				object.redo[index] = state
			end
		end
	end
	look(build)
end

function Journal.Undo(build)
	inStep(build)
	local entry = entries[cursor]
	if not entry then
		error("there is nothing to undo", 0)
	end
	step(build, entry, "Undo")
	cursor = cursor - 1
	trim()
end

function Journal.Redo(build)
	inStep(build)
	local entry = entries[cursor + 1]
	if not entry then
		error("there is nothing to redo", 0)
	end
	step(build, entry, "Redo")
	cursor = cursor + 1
	trim()
end

function Journal.CanUndo(build)
	return inStep(build) and cursor > 0
end

function Journal.CanRedo(build)
	return inStep(build) and cursor < #entries
end

-- Adds a part PoB keeps no undo stack for, such as the character level (Ext/Engine/BuildInfo). `objectFor(build)` gives
-- the part's UndoHandler for the loaded build: a new one for each build loaded, the same one until the next. Call it
-- before the first build is loaded.
function Journal.AddPart(name, objectFor)
	if not addedParts[name] then
		t_insert(PARTS, name)
	end
	addedParts[name] = objectFor
end

-- The parts of every entry, oldest first, and how many of them can be undone: for tests and for looking into it
function Journal.Entries()
	local list = { }
	for index, entry in ipairs(entries) do
		list[index] = { unpack(entry) }
	end
	return list, cursor
end

-- The journal's current position: `cursor` counts undoable steps, `length` total entries. `sequence` identifies
-- every recorded edit even when a full journal evicts an older entry and the cursor stays put; `epoch` changes when
-- the history starts again (load, tree.spec, an undo stack reset).
function Journal.State(build)
	inStep(build)
	return {
		cursor = cursor,
		length = #entries,
		sequence = sequence,
		epoch = epoch,
		entryId = entryIds[cursor] or 0,
		canUndo = cursor > 0,
		canRedo = cursor < #entries,
	}
end

-- Deep copy of plain data for the settings and setup metadata kept outside PoB's undo stacks
local function copyPlain(value)
	if type(value) ~= "table" then
		return value
	end
	local out = { }
	for key, item in pairs(value) do
		out[key] = copyPlain(item)
	end
	return out
end

local function captureStack(object)
	local undo, redo = { }, { }
	for index, state in ipairs(object.undo or { }) do
		undo[index] = state
	end
	for index, state in ipairs(object.redo or { }) do
		redo[index] = state
	end
	return {
		object = object,
		state = object:CreateUndoState(),
		undo = undo,
		redo = redo,
	}
end

local function restoreStack(entry)
	local object = entry.object
	if not object then
		return
	end
	object:RestoreUndoState(entry.state)
	local undo = object.undo
	if undo then
		for index = #undo, 1, -1 do
			undo[index] = nil
		end
		for index, state in ipairs(entry.undo) do
			undo[index] = state
		end
	end
	local redo = object.redo
	if redo then
		for index = #redo, 1, -1 do
			redo[index] = nil
		end
		for index, state in ipairs(entry.redo) do
			redo[index] = state
		end
	end
end

-- Restores a saved plain table into the same table when it existed before, so savers that captured it stay valid.
local function restoreField(build, key, savedRef, savedCopy)
	if savedRef == nil then
		build[key] = nil
		return
	end
	if type(savedRef) == "table" and type(savedCopy) == "table" then
		for field in pairs(savedRef) do
			savedRef[field] = nil
		end
		for field, value in pairs(savedCopy) do
			savedRef[field] = copyPlain(value)
		end
		build[key] = savedRef
	else
		build[key] = copyPlain(savedCopy)
	end
end

local function captureSettings(build)
	local tab = build.skillsTab
	return {
		slopCombatRef = build.slopCombat,
		slopCombat = copyPlain(build.slopCombat),
		slopUptimesRef = build.slopUptimes,
		slopUptimes = copyPlain(build.slopUptimes),
		slopSetupsRef = build.slopSetups,
		slopSetups = copyPlain(build.slopSetups),
		slopCharacterRef = build.slopCharacter,
		slopCharacter = copyPlain(build.slopCharacter),
		savers = build.savers and (function()
			local copy = { }
			for key, value in pairs(build.savers) do
				copy[key] = value
			end
			return copy
		end)(),
		activeConfigSetId = build.configTab and build.configTab.activeConfigSetId,
		activeSpec = build.treeTab and build.treeTab.activeSpec,
		options = tab and {
			sortByDPS = tab.sortGemsByDPS and true or false,
			sortStat = tab.sortGemsByDPSField,
			defaultLevel = tab.defaultGemLevel,
			defaultQuality = tab.defaultGemQuality,
			showSupports = tab.showSupportGemTypes,
			showLegacy = tab.showLegacyGems and true or false,
		},
	}
end

local function restoreSettings(build, saved)
	restoreField(build, "slopCombat", saved.slopCombatRef, saved.slopCombat)
	restoreField(build, "slopUptimes", saved.slopUptimesRef, saved.slopUptimes)
	restoreField(build, "slopSetups", saved.slopSetupsRef, saved.slopSetups)
	restoreField(build, "slopCharacter", saved.slopCharacterRef, saved.slopCharacter)
	if build.savers and saved.savers then
		wipeTable(build.savers)
		for key, value in pairs(saved.savers) do
			build.savers[key] = value
		end
	end
	local tab = build.skillsTab
	if tab and saved.options then
		local options = saved.options
		tab.sortGemsByDPS = options.sortByDPS and true or false
		tab.sortGemsByDPSField = options.sortStat
		tab.defaultGemLevel = options.defaultLevel
		tab.defaultGemQuality = options.defaultQuality
		tab.showSupportGemTypes = options.showSupports
		tab.showLegacyGems = options.showLegacy and true or false
		local controls = tab.controls
		if controls then
			if controls.sortGemsByDPS then controls.sortGemsByDPS.state = tab.sortGemsByDPS end
			if controls.sortGemsByDPSFieldControl then pcall(controls.sortGemsByDPSFieldControl.SelByValue, controls.sortGemsByDPSFieldControl, tab.sortGemsByDPSField, "type") end
			if controls.defaultLevel then pcall(controls.defaultLevel.SelByValue, controls.defaultLevel, tab.defaultGemLevel, "gemLevel") end
			if controls.defaultQuality then pcall(controls.defaultQuality.SetText, controls.defaultQuality, tab.defaultGemQuality or "", true) end
			if controls.showSupportGemTypes then pcall(controls.showSupportGemTypes.SelByValue, controls.showSupportGemTypes, tab.showSupportGemTypes, "show") end
			if controls.showLegacyGems then controls.showLegacyGems.state = tab.showLegacyGems end
		end
	end
end

-- A transaction checkpoint: the journal, every part's undo and redo stacks and current state, all passive tree
-- specs, active sets, settings, setup metadata and savers. Restoring it puts the visible build and its history back
-- exactly, even across evicted entries, folding and journal resets.
function Journal.Capture(build)
	inStep(build)
	local parts = { }
	for _, part in ipairs(PARTS) do
		parts[part] = captureStack(objectOf(build, part))
	end
	local specs = { }
	for _, spec in ipairs(build.treeTab and build.treeTab.specList or { }) do
		local entry = captureStack(spec)
		entry.spec = spec
		entry.jewels = copyPlain(spec.jewels)
		entry.jewel_data = spec.jewel_data
		t_insert(specs, entry)
	end
	local savedEntries = { }
	for index, entry in ipairs(entries) do
		savedEntries[index] = { unpack(entry) }
	end
	local savedIds = { }
	for index, id in ipairs(entryIds) do
		savedIds[index] = id
	end
	captured = {
		parts = parts,
		specs = specs,
		entries = savedEntries,
		entryIds = savedIds,
		cursor = cursor,
		sequence = sequence,
		epoch = epoch,
		settings = captureSettings(build),
	}
end

function Journal.Restore(build)
	local saved = captured
	if not saved then
		error("there is no journal snapshot to restore", 0)
	end
	captured = nil
	local settings = saved.settings or { }
	-- Put the active tree spec back first: restoring the items tab writes tree socket jewels into build.spec.
	local treeTab = build.treeTab
	local activeSpec = settings.activeSpec or (treeTab and treeTab.activeSpec)
	if treeTab and activeSpec then
		treeTab.activeSpec = activeSpec
		build.spec = treeTab.specList[activeSpec] or (saved.specs[activeSpec] and saved.specs[activeSpec].spec) or build.spec
	end
	local configTab = build.configTab
	if configTab and settings.activeConfigSetId then
		local set = configTab.configSets and configTab.configSets[settings.activeConfigSetId]
		if set then
			configTab.activeConfigSetId = settings.activeConfigSetId
			configTab.input = set.input
			configTab.placeholder = set.placeholder
		end
	end
	for _, part in ipairs(PARTS) do
		if part ~= "tree" and saved.parts[part] then
			restoreStack(saved.parts[part])
			if part == "items" then
				restoreActive(saved.parts[part].object)
			end
		end
	end
	for _, entry in ipairs(saved.specs or { }) do
		entry.spec.jewels = copyPlain(entry.jewels)
		entry.spec.jewel_data = entry.jewel_data
		restoreStack(entry)
	end
	if treeTab then
		local spec = build.spec
		if treeTab.controls then
			if treeTab.controls.specSelect then
				treeTab.controls.specSelect.selIndex = treeTab.activeSpec
			end
			if treeTab.controls.versionSelect and spec then
				pcall(treeTab.controls.versionSelect.SelByValue, treeTab.controls.versionSelect, spec.treeVersion, "value")
			end
		end
		if spec then
			if latestTreeVersion then
				treeTab.showConvert = not tostring(spec.treeVersion):match("^" .. latestTreeVersion)
			end
			if spec.SetWindowTitleWithBuildClass then
				pcall(spec.SetWindowTitleWithBuildClass, spec)
			end
		end
		if build.itemsTab and build.itemsTab.controls and build.itemsTab.controls.specSelect then
			build.itemsTab.controls.specSelect.selIndex = treeTab.activeSpec
		end
		if build.UpdateClassDropdowns and spec then
			pcall(build.UpdateClassDropdowns, build, spec.treeVersion)
		end
	end
	restoreSettings(build, settings)
	entries = { }
	for index, entry in ipairs(saved.entries) do
		entries[index] = { unpack(entry) }
	end
	entryIds = { }
	for index, id in ipairs(saved.entryIds) do
		entryIds[index] = id
	end
	cursor = saved.cursor
	sequence = saved.sequence
	epoch = saved.epoch
	look(build)
	build.skillsTab:UpdateGlobalGemCountAssignments()
	build.buildFlag = true
	runCallback("OnFrame")
end

function Journal.Discard()
	captured = nil
end

return Journal
