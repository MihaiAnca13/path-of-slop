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
local entries, cursor = { }, 0
-- The part objects the journal belongs to, and the top of each one's undo stack when it last looked
local objects, tops = { }, { }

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
		cursor = cursor - 1
	end
end

-- Starts an empty history for the build as it is: call it after loading a build.
function Journal.Reset(build)
	entries, cursor = { }, 0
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
	end
	for _, part in ipairs(PARTS) do
		wipeTable(objects[part].redo)
	end
	t_insert(entries, changed)
	if #entries > Journal.LIMIT then
		t_remove(entries, 1)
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

return Journal
