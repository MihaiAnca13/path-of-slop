-- Path of Building (fork)
--
-- Module: Engine / Character
-- Refreshes the open build from a PoE2 API character (the JSON of /character/poe2/<name> or PoB's own character
-- import), keeping the planned changes made since the last refresh. The first refresh records the imported
-- character as the base; later refreshes update gear, gems and passives from the character and reapply the
-- differences between the open build and that base (items, passives, gem shapes and rolls, configuration, level).
--
-- The base is saved in the build file's own <SlopCharacter> section (PoB's classic window skips it), so closing
-- and opening the build keeps the plan.
--
local dkjson = require("dkjson")
local Parts = LoadModule("Ext/Engine/Parts")
local BuildInfo = LoadModule("Ext/Engine/BuildInfo")

local Character = { }

Character.SECTION = "SlopCharacter"

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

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

-- The state, undo and redo stacks of every part a refresh touches, so a failed import can put them back exactly and
-- leave no rollback step for the next edit to fold in.
local function captureUndo(build)
	local saved = { }
	for _, part in ipairs({ build.spec, build.itemsTab, build.skillsTab, build.configTab, BuildInfo.LevelHistory(build) }) do
		local undo, redo = { }, { }
		for index, state in ipairs(part.undo or { }) do undo[index] = state end
		for index, state in ipairs(part.redo or { }) do redo[index] = state end
		table.insert(saved, { part = part, state = part:CreateUndoState(), undo = undo, redo = redo })
	end
	return function()
		for _, entry in ipairs(saved) do
			pcall(entry.part.RestoreUndoState, entry.part, entry.state)
		end
		pcall(build.itemsTab.UpdateSockets, build.itemsTab)
		pcall(build.itemsTab.PopulateSlots, build.itemsTab)
		pcall(build.skillsTab.UpdateGlobalGemCountAssignments, build.skillsTab)
		build.buildFlag = true
		pcall(runCallback, "OnFrame")
		for _, entry in ipairs(saved) do
			local part = entry.part
			for index = #part.undo, 1, -1 do part.undo[index] = nil end
			for index, state in ipairs(entry.undo) do part.undo[index] = state end
			for index = #part.redo, 1, -1 do part.redo[index] = nil end
			for index, state in ipairs(entry.redo) do part.redo[index] = state end
		end
	end
end

local function attachSaver(build)
	if not build.savers then
		return
	end
	local info = build.slopCharacter
	if not info then
		build.savers[Character.SECTION] = nil
		return
	end
	build.savers[Character.SECTION] = {
		Save = function(_, xml)
			xml.attrib = {
				realm = info.realm or "",
				league = info.league or "",
				name = info.name or "",
				hash = info.hash or "",
				data = dkjson.encode(info.baseline or { }),
			}
		end,
	}
end

function Character.Attach(build)
	build.slopCharacter = nil
	for _, node in ipairs(build.xmlSectionList or { }) do
		if node.elem == Character.SECTION and node.attrib then
			local ok, baseline = pcall(dkjson.decode, node.attrib.data or "{}")
			if ok and type(baseline) == "table" and next(baseline) ~= nil then
				build.slopCharacter = {
					realm = node.attrib.realm ~= "" and node.attrib.realm or nil,
					league = node.attrib.league ~= "" and node.attrib.league or nil,
					name = node.attrib.name ~= "" and node.attrib.name or nil,
					hash = node.attrib.hash ~= "" and node.attrib.hash or nil,
					baseline = baseline,
				}
			end
		end
	end
	attachSaver(build)
end

local function itemsMap(list)
	local map = { }
	for _, entry in ipairs(list or { }) do
		map[entry.slot] = entry.raw
	end
	return map
end

local function snapshotBaseline(build)
	local snap = Parts.Snapshot(build)
	return {
		items = itemsMap(snap.items),
		tree = snap.tree,
		skills = snap.skills,
		mainIndex = snap.mainIndex,
		mainGem = snap.mainGem,
		config = snap.config.input,
		level = snap.level,
	}
end

local function coreShape(group)
	local parts = { }
	for _, gem in ipairs(group.gems or { }) do
		table.insert(parts, tostring(gem.id or ""))
	end
	return table.concat(parts, "|")
end

local function liveCoreShape(group)
	local parts = { }
	for _, gem in ipairs(group.gemList or { }) do
		table.insert(parts, tostring(gem.gemId or (gem.gemData and gem.gemData.id) or ""))
	end
	-- The caller's own group has only the gems of the shape, not a separate `gemId`
	return table.concat(parts, "|")
end

-- The shape of a snapshot's selected main group, or nil when the snapshot has no usable selection.
local function mainGroupShape(skills, index)
	local group = index and skills and skills[index]
	return group and coreShape(group) or nil
end

-- Finds the live socket group matching a main selection from a snapshot: by its gem shape first, then by main gem.
local function findMainGroup(groups, selection)
	if not selection then
		return nil
	end
	if selection.shape then
		for index, group in ipairs(groups) do
			if not group.source and not group.explodeSources and liveCoreShape(group) == selection.shape then
				return index
			end
		end
	end
	if selection.gem then
		for index, group in ipairs(groups) do
			local first = group.gemList and group.gemList[1]
			if first and first.gemId == selection.gem then
				return index
			end
		end
	end
end

local function gemKey(gem)
	local parts = { }
	for _, name in ipairs({ "level", "quality", "enabled", "corrupted", "corruptLevel", "count", "skillPart", "skillPartCalcs" }) do
		table.insert(parts, tostring(gem[name]))
	end
	return table.concat(parts, ",")
end

local function groupKey(group)
	local parts = { gemKey(group), tostring(group.enabled), tostring(group.label), tostring(group.includeInFullDPS), tostring(group.set1), tostring(group.set2), tostring(group.set3) }
	for _, gem in ipairs(group.gems or { }) do
		table.insert(parts, gemKey(gem))
	end
	return table.concat(parts, ";")
end

local function sameValue(a, b)
	if type(a) ~= type(b) then
		return false
	end
	if type(a) ~= "table" then
		return a == b
	end
	for key, value in pairs(a) do
		if not sameValue(value, b[key]) then
			return false
		end
	end
	for key in pairs(b) do
		if a[key] == nil then
			return false
		end
	end
	return true
end

-- Values the user changed from the base, and base values the user removed, for one map of the tree state.
local function mapChanges(base, now)
	local changes = { }
	base = base or { }
	now = now or { }
	for key, value in pairs(now) do
		if not sameValue(value, base[key]) then
			changes[key] = { value = copyPlain(value) }
		end
	end
	for key in pairs(base) do
		if now[key] == nil then
			changes[key] = { remove = true }
		end
	end
	return changes
end

-- The differences between the open build and the stored character base: what the user planned.
local function plannedFrom(build, baseline)
	local snap = Parts.Snapshot(build)
	local plan = { items = { }, tree = nil, skills = nil, config = { }, level = nil }

	-- Items
	local nowItems = itemsMap(snap.items)
	local baseItems = baseline.items or { }
	local slots = { }
	for slot in pairs(nowItems) do slots[slot] = true end
	for slot in pairs(baseItems) do slots[slot] = true end
	for slot in pairs(slots) do
		if nowItems[slot] ~= baseItems[slot] then
			plan.items[slot] = nowItems[slot] or false
		end
	end

	-- Tree
	local baseTree = baseline.tree or { }
	local nowTree = snap.tree
	local baseHashes, nowHashes = { }, { }
	for _, id in ipairs(baseTree.hashList or { }) do baseHashes[tonumber(id)] = true end
	for _, id in ipairs(nowTree.hashList or { }) do nowHashes[tonumber(id)] = true end
	local classChanged = tonumber(baseTree.classId) ~= tonumber(nowTree.classId)
		or tonumber(baseTree.ascendClassId) ~= tonumber(nowTree.ascendClassId)
		or tonumber(baseTree.secondaryAscendClassId or 0) ~= tonumber(nowTree.secondaryAscendClassId or 0)
	if classChanged then
		plan.tree = { whole = nowTree }
	else
		local add, remove = { }, { }
		for id in pairs(nowHashes) do
			if not baseHashes[id] then table.insert(add, id) end
		end
		for id in pairs(baseHashes) do
			if not nowHashes[id] then table.insert(remove, id) end
		end
		table.sort(add)
		table.sort(remove)
		local treePlan = {
			add = add,
			remove = remove,
			weaponSets = mapChanges(baseTree.weaponSets, nowTree.weaponSets),
			masteryEffects = mapChanges(baseTree.masteryEffects, nowTree.masteryEffects),
			hashOverrides = mapChanges(baseTree.hashOverrides, nowTree.hashOverrides),
			nodeNotes = mapChanges(baseTree.nodeNotes, nowTree.nodeNotes),
		}
		local any = #add > 0 or #remove > 0
		for _, name in ipairs({ "weaponSets", "masteryEffects", "hashOverrides", "nodeNotes" }) do
			if next(treePlan[name]) then any = true end
		end
		if any then
			plan.tree = treePlan
		end
	end

	-- Skills
	local baseList = baseline.skills or { }
	local nowList = snap.skills or { }
	local baseByShape = { }
	for _, group in ipairs(baseList) do
		local shape = coreShape(group)
		if not baseByShape[shape] then baseByShape[shape] = group end
	end
	local nowByShape = { }
	local groups = { }
	for _, group in ipairs(nowList) do
		local shape = coreShape(group)
		nowByShape[shape] = true
		local old = baseByShape[shape]
		if not old then
			table.insert(groups, group)
		elseif groupKey(group) ~= groupKey(old) then
			-- Same gems and shape: preserve the rolls and group boxes the user changed
			local gemChanges = { }
			for index, gem in ipairs(group.gems or { }) do
				local oldGem = old.gems and old.gems[index]
				if oldGem then
					local fields = { }
					for _, name in ipairs({ "level", "quality", "enabled", "corrupted", "corruptLevel", "count", "skillPart", "skillPartCalcs" }) do
						if gem[name] ~= oldGem[name] then
							fields[name] = gem[name]
						end
					end
					if next(fields) then
						gemChanges[index] = fields
					end
				end
			end
			local box = { }
			for _, name in ipairs({ "label", "enabled", "includeInFullDPS", "set1", "set2", "set3" }) do
				if group[name] ~= old[name] then
					box[name] = group[name]
				end
			end
			plan.skills = plan.skills or { groups = { }, removedShapes = { }, overrides = { } }
			if next(gemChanges) or next(box) then
				table.insert(plan.skills.overrides, { shape = shape, gems = gemChanges, box = box })
			end
		end
	end
	for shape in pairs(baseByShape) do
		if not nowByShape[shape] then
			plan.skills = plan.skills or { groups = { }, removedShapes = { }, overrides = { } }
			table.insert(plan.skills.removedShapes, shape)
		end
	end
	if #groups > 0 then
		plan.skills = plan.skills or { groups = { }, removedShapes = { }, overrides = { } }
		for _, group in ipairs(groups) do table.insert(plan.skills.groups, group) end
	end

	-- Configuration
	local baseConfig = baseline.config or { }
	local nowConfig = snap.config.input or { }
	local seen = { }
	for var, value in pairs(nowConfig) do
		seen[var] = true
		if not sameValue(value, baseConfig[var]) then
			plan.config[var] = { value = copyPlain(value) }
		end
	end
	for var in pairs(baseConfig) do
		if not seen[var] then
			plan.config[var] = { remove = true }
		end
	end

	-- Level
	local baseLevel = baseline.level or { }
	if tonumber(baseLevel.level) ~= tonumber(snap.level.level) or (baseLevel.auto and true or false) ~= (snap.level.auto and true or false) then
		plan.level = snap.level
	end

	local baseMainShape = mainGroupShape(baseline.skills, baseline.mainIndex)
	local nowMainShape = mainGroupShape(snap.skills, snap.mainIndex)
	if baseline.mainGem ~= snap.mainGem or (baseMainShape and nowMainShape and baseMainShape ~= nowMainShape) then
		plan.mainGroup = { gem = snap.mainGem, shape = nowMainShape }
	end
	return plan
end

local function hasPlan(plan)
	if next(plan.items) then return true end
	if plan.tree then return true end
	if plan.skills then return true end
	if plan.mainGroup then return true end
	if next(plan.config) then return true end
	if plan.level then return true end
	return false
end

local function findItemRaw(build, raw)
	for _, item in pairs(build.itemsTab.items) do
		local ok, text = pcall(function()
			return item:BuildRaw()
		end)
		if ok and text == raw then
			return item.id
		end
	end
end

local function reapplyItems(build, changes)
	local errors = { }
	local Items = LoadModule("Ext/Engine/Items")
	for slot, raw in pairs(changes) do
		if raw then
			local id = findItemRaw(build, raw)
			local ok, err = pcall(Items.Equip, build, id and { id = id, slot = slot } or { raw = raw, slot = slot })
			if not ok then table.insert(errors, slot .. ": " .. tostring(err)) end
		else
			local ok, err = pcall(Items.Equip, build, { id = 0, slot = slot })
			if not ok then table.insert(errors, slot .. ": " .. tostring(err)) end
		end
	end
	if next(errors) or true then
		build.itemsTab:AddUndoState()
	end
	return errors
end

local function reapplyTree(build, treePlan)
	if treePlan.whole then
		Parts.Apply(build, { tree = treePlan.whole }, { "tree" })
		return
	end
	local snap = Parts.Snapshot(build)
	local state = copyPlain(snap.tree)
	local set, list = { }, { }
	for _, id in ipairs(state.hashList or { }) do
		local number = tonumber(id)
		if number and not set[number] then
			set[number] = true
			table.insert(list, number)
		end
	end
	for _, id in ipairs(treePlan.add or { }) do
		local number = tonumber(id)
		if number and build.spec.nodes[number] and not set[number] then
			set[number] = true
			table.insert(list, number)
		end
	end
	for _, id in ipairs(treePlan.remove or { }) do
		local number = tonumber(id)
		if number and set[number] then
			set[number] = nil
			for index, entry in ipairs(list) do
				if entry == number then table.remove(list, index); break end
			end
			if state.weaponSets and state.weaponSets[tostring(number)] then
				state.weaponSets[tostring(number)] = nil
			end
		end
	end
	table.sort(list)
	state.hashList = jsonArray(list)
	local function overlay(field, changes)
		local target = state[field] or { }
		for id, change in pairs(changes or { }) do
			if change.remove then
				target[id] = nil
			elseif change.value ~= nil then
				target[id] = copyPlain(change.value)
			end
		end
		state[field] = target
	end
	overlay("weaponSets", treePlan.weaponSets)
	overlay("masteryEffects", treePlan.masteryEffects)
	overlay("hashOverrides", treePlan.hashOverrides)
	overlay("nodeNotes", treePlan.nodeNotes)
	Parts.Apply(build, { tree = state }, { "tree" })
end

local function reapplySkills(build, skillPlan, selection)
	local tab = build.skillsTab
	local groups = { }
	for _, group in ipairs(tab.socketGroupList) do table.insert(groups, group) end
	for _, shape in ipairs(skillPlan.removedShapes or { }) do
		for index = #groups, 1, -1 do
			local group = groups[index]
			if not group.source and liveCoreShape(group) == shape then
				table.remove(groups, index)
			end
		end
	end
	for _, override in ipairs(skillPlan.overrides or { }) do
		for _, group in ipairs(groups) do
			if not group.source and liveCoreShape(group) == override.shape then
				for index, fields in pairs(override.gems or { }) do
					local gem = group.gemList[index]
					if gem then
						for name, value in pairs(fields) do gem[name] = value end
					end
				end
				for name, value in pairs(override.box or { }) do
					if name == "label" or name == "enabled" or name == "includeInFullDPS" or name == "set1" or name == "set2" or name == "set3" then
						group[name] = value
					end
				end
				break
			end
		end
	end
	for _, data in ipairs(skillPlan.groups or { }) do
		local group = Parts.MakeGroup(build, data)
		if group then
			local core = liveCoreShape(group)
			local at
			for index, existing in ipairs(groups) do
				if not existing.source and liveCoreShape(existing) == core then at = index; break end
			end
			if not at and group.gemList[1] then
				local active = group.gemList[1].gemId
				for index, existing in ipairs(groups) do
					local first = existing.gemList and existing.gemList[1]
					if not existing.source and first and first.gemId == active then at = index; break end
				end
			end
			if at then groups[at] = group else table.insert(groups, group) end
		end
	end
	tab.socketGroupList = groups
	local skillSet = tab.skillSets and tab.skillSets[tab.activeSkillSetId]
	if skillSet then skillSet.socketGroupList = groups end
	tab.controls.groupList.list = groups
	tab.controls.groupList.selIndex = nil
	tab.controls.groupList.selValue = nil
	local main = math.min(tonumber(build.mainSocketGroup) or 1, math.max(1, #groups))
	local selected = findMainGroup(groups, selection)
	if selected then
		main = selected
	end
	build.mainSocketGroup = main
	tab:SetDisplayGroup(groups[main] or groups[1])
	tab:AddUndoState()
end

local function reapplyConfig(build, changes)
	local tab = build.configTab
	local set = tab.configSets[tab.activeConfigSetId]
	local any = false
	for var, change in pairs(changes) do
		if change.remove then
			if set.input[var] ~= nil then set.input[var] = nil; any = true end
		elseif not sameValue(set.input[var], change.value) then
			set.input[var] = copyPlain(change.value)
			any = true
		end
	end
	if any then
		tab:UpdateControls()
		tab:BuildModList()
		tab:AddUndoState()
		build.buildFlag = true
	end
end

-- Applies the character JSON to the open build, keeping the user's planned differences from the previous base unless
-- `preserve` is false. Returns a small report of what was kept and the character's name and level.
function Character.Apply(build, char, preserve, meta)
	local CharModel = LoadModule("Ext/LiveSync/CharModel")
	local Importer = LoadModule("Ext/LiveSync/Importer")
	if type(char) ~= "table" then
		error("character.apply needs 'character', the character JSON object", 0)
	end
	if type(char.character) == "table" then char = char.character end
	local model = CharModel.Normalize(char)
	local old = build.slopCharacter
	local plan
	if preserve ~= false and old and old.baseline then
		plan = plannedFrom(build, old.baseline)
	end
	local restoreUndo = captureUndo(build)
	local jewelData = build.spec.jewel_data
	local ok, err = pcall(Importer.Apply, build, char)
	if not ok then
		restoreUndo()
		build.spec.jewel_data = jewelData
		error("couldn't import the character: " .. tostring(err), 0)
	end
	-- What the character itself now has, before the plan is put back on top: this becomes the new base.
	local baseline = snapshotBaseline(build)
	local report = { name = model.name, level = model.level, className = model.class, league = model.league, kept = { items = 0, nodes = 0, groups = 0, gems = 0, config = 0, level = false } }
	if plan and hasPlan(plan) then
		if next(plan.items) then
			reapplyItems(build, plan.items)
			for _ in pairs(plan.items) do report.kept.items = report.kept.items + 1 end
		end
		if plan.tree then
			reapplyTree(build, plan.tree)
			report.kept.nodes = plan.tree.whole and #(plan.tree.whole.hashList or { }) or (#(plan.tree.add or { }) + #(plan.tree.remove or { }))
		end
		if plan.skills then
			local selection = plan.mainGroup or {
				gem = baseline.mainGem,
				shape = mainGroupShape(baseline.skills, baseline.mainIndex),
			}
			reapplySkills(build, plan.skills, selection)
			report.kept.groups = #(plan.skills.groups or { })
			report.kept.removedGroups = #(plan.skills.removedShapes or { })
			report.kept.gems = #(plan.skills.overrides or { })
		elseif plan.mainGroup then
			local index = findMainGroup(build.skillsTab.socketGroupList, plan.mainGroup)
			if index and build.mainSocketGroup ~= index then
				build.mainSocketGroup = index
				build.skillsTab:AddUndoState()
			end
		end
		if next(plan.config) then
			reapplyConfig(build, plan.config)
			for _ in pairs(plan.config) do report.kept.config = report.kept.config + 1 end
		end
		if plan.level then
			BuildInfo.ApplyLevel(build, plan.level.level, plan.level.auto)
			BuildInfo.LevelHistory(build):AddUndoState()
			report.kept.level = true
		end
	end
	-- Recalculate the merged build and keep its undo as one step
	build.skillsTab:UpdateGlobalGemCountAssignments()
	build.buildFlag = true
	runCallback("OnFrame")
	build.slopCharacter = {
		realm = (meta and meta.realm) or old and old.realm or model.realm,
		league = (meta and meta.league) or old and old.league or model.league,
		name = model.name or (meta and meta.name) or old and old.name,
		hash = CharModel.Hash(model),
		baseline = baseline,
	}
	attachSaver(build)
	report.first = not (old and old.baseline)
	report.character = { name = build.slopCharacter.name, realm = build.slopCharacter.realm, league = build.slopCharacter.league, hash = build.slopCharacter.hash }
	return report
end

function Character.Info(build)
	local info = build.slopCharacter
	if not info or not info.baseline then
		return { linked = false }
	end
	return {
		linked = true,
		name = info.name,
		realm = info.realm,
		league = info.league,
		hash = info.hash,
		items = info.baseline.items and (function()
			local n = 0
			for _ in pairs(info.baseline.items) do n = n + 1 end
			return n
		end)() or 0,
		nodes = info.baseline.tree and #(info.baseline.tree.hashList or { }) or 0,
		groups = info.baseline.skills and #info.baseline.skills or 0,
	}
end

return Character
