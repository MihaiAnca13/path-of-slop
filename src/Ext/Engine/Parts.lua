-- Path of Building (fork)
--
-- Module: Engine / Parts
-- A whole-build view of the parts a setup or comparison can share: the passive tree, equipped items, skill
-- groups, configuration, uptimes, combat profile and level. Parts.Snapshot takes it from the open build; Parts.Apply
-- puts any or all of it back through the build's own controls and undo stacks. Nothing is calculated here: PoB's
-- next frame does that.
--
local Items = LoadModule("Ext/Engine/Items")
local BuildInfo = LoadModule("Ext/Engine/BuildInfo")
local Uptime = LoadModule("Ext/Engine/Uptime")

local Parts = { }

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

-- A deep copy of plain data (no functions, no userdata)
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

local function numericKeys(map)
	local out = { }
	for key, value in pairs(map or { }) do
		local number = tonumber(key)
		out[number or key] = value
	end
	return out
end

-- The active spec's state in the shape PassiveSpec:RestoreUndoState takes.
local function treeState(spec)
	local state = spec:CreateUndoState()
	local weaponSets, hashOverrides, masteryEffects, nodeNotes = { }, { }, { }, { }
	for id, mode in pairs(state.weaponSets or { }) do
		weaponSets[tostring(id)] = mode
	end
	for id, override in pairs(state.hashOverrides or { }) do
		if type(override) == "table" then
			local simple = { }
			if override.variantEffectId then
				simple.variantEffectId = override.variantEffectId
			end
			local base = spec.tree.nodes[id] or spec.nodes[id]
			if (base and base.isAttribute) or override.isAttribute then
				simple.attribute = override.dn or override.name
			end
			if next(simple) then
				hashOverrides[tostring(id)] = simple
			end
		end
	end
	for id, effect in pairs(state.masteryEffects or { }) do
		masteryEffects[tostring(id)] = effect
	end
	for id, note in pairs(state.nodeNotes or { }) do
		nodeNotes[tostring(id)] = note
	end
	return {
		classId = state.classId,
		ascendClassId = state.ascendClassId,
		secondaryAscendClassId = state.secondaryAscendClassId,
		classInternalId = state.classInternalId,
		ascendancyInternalId = state.ascendancyInternalId,
		hashList = jsonArray(copyPlain(state.hashList)),
		weaponSets = weaponSets,
		hashOverrides = hashOverrides,
		masteryEffects = masteryEffects,
		nodeNotes = nodeNotes,
		treeVersion = state.treeVersion,
	}
end

local function skillGroup(group)
	local gems = { }
	for _, gem in ipairs(group.gemList or { }) do
		local id = gem.gemId or (gem.gemData and gem.gemData.id)
		if id then
			table.insert(gems, {
				id = id,
				nameSpec = gem.nameSpec,
				skillId = gem.skillId,
				level = gem.level,
				quality = gem.quality,
				enabled = gem.enabled and true or false,
				corrupted = gem.corrupted and true or nil,
				corruptLevel = gem.corruptLevel,
				count = gem.count,
				skillPart = gem.skillPart,
				skillPartCalcs = gem.skillPartCalcs,
			})
		end
	end
	return {
		label = group.label or "",
		enabled = group.enabled and true or false,
		includeInFullDPS = group.includeInFullDPS and true or false,
		set1 = group.set1,
		set2 = group.set2,
		set3 = group.set3,
		gems = jsonArray(gems),
	}
end

local function configState(build)
	local tab = build.configTab
	local set = tab.configSets[tab.activeConfigSetId]
	return {
		input = copyPlain(set.input or { }),
		customModsList = copyPlain(set.customModsList),
	}
end

-- The whole build as plain data. `summary` is left to the caller.
function Parts.Snapshot(build)
	local items = { }
	for _, slot in ipairs(build.itemsTab.orderedSlots) do
		local item = build.itemsTab.items[slot.selItemId]
		if item then
			local on
			if slot.controls and slot.controls.activate then
				on = slot.active and true or false
			end
			table.insert(items, {
				slot = slot.slotName,
				raw = item:BuildRaw(),
				active = slot.active and true or nil,
				on = on,
			})
		end
	end
	local groups = { }
	local mainIndex
	for index, group in ipairs(build.skillsTab.socketGroupList) do
		if not group.source and not group.explodeSources then
			table.insert(groups, skillGroup(group))
			if index == build.mainSocketGroup then
				mainIndex = #groups
			end
		end
	end
	local mainGem
	local mainGroup = build.skillsTab.socketGroupList[build.mainSocketGroup]
	if mainGroup and mainGroup.gemList and mainGroup.gemList[1] then
		mainGem = mainGroup.gemList[1].gemId
	end
	local uptimes = { }
	for _, entry in ipairs(build.slopUptimes or { }) do
		table.insert(uptimes, copyPlain(entry))
	end
	local combat = build.slopCombat and copyPlain(build.slopCombat) or nil
	return {
		tree = treeState(build.spec),
		items = jsonArray(items),
		skills = jsonArray(groups),
		mainIndex = mainIndex,
		mainGem = mainGem,
		config = configState(build),
		level = { level = build.characterLevel, auto = build.characterLevelAutoMode and true or false },
		uptimes = jsonArray(uptimes),
		combat = combat,
	}
end

local function currentRaw(build, slotName)
	local slot = build.itemsTab.slots[slotName]
	local item = slot and build.itemsTab.items[slot.selItemId]
	return item and item:BuildRaw() or nil
end

local function itemIdForRaw(build, raw)
	for id, item in pairs(build.itemsTab.items) do
		local ok, text = pcall(function()
			return item:BuildRaw()
		end)
		if ok and text == raw then
			return id
		end
	end
end

local function applyTree(build, state)
	local spec = build.spec
	local restore = {
		classId = tonumber(state.classId) or spec.curClassId,
		ascendClassId = tonumber(state.ascendClassId) or spec.curAscendClassId,
		secondaryAscendClassId = tonumber(state.secondaryAscendClassId) or 0,
		classInternalId = state.classInternalId,
		ascendancyInternalId = state.ascendancyInternalId,
		hashList = copyPlain(state.hashList or { }),
		weaponSets = numericKeys(state.weaponSets),
		hashOverrides = { },
		masteryEffects = numericKeys(copyPlain(state.masteryEffects)),
		nodeNotes = numericKeys(copyPlain(state.nodeNotes)),
		treeVersion = state.treeVersion,
	}
	spec:RestoreUndoState(restore)
	local overrides = numericKeys(copyPlain(state.hashOverrides))
	for id, override in pairs(overrides) do
		if type(override) == "table" then
			if override.variantEffectId and spec.SwitchVariantNode then
				pcall(spec.SwitchVariantNode, spec, id, override.variantEffectId)
			end
			if override.attribute and spec.GetAttributeIndexForNodeId then
				local index = spec:GetAttributeIndexForNodeId(id, override.attribute)
				if index and index > 0 then
					pcall(spec.SwitchAttributeNode, spec, id, index)
				end
			end
		end
	end
	spec:AddUndoState()
	build.itemsTab:UpdateSockets()
	build.itemsTab:PopulateSlots()
end

local function applyItems(build, list, errors)
	local desired = { }
	for _, entry in ipairs(list or { }) do
		desired[entry.slot] = entry.raw
	end
	-- Clear or replace every slot that differs. Tree sockets can appear or vanish with the tree step.
	local tab = build.itemsTab
	tab:UpdateSockets()
	for _, slot in ipairs(tab.orderedSlots) do
		local name = slot.slotName
		local have = currentRaw(build, name)
		local want = desired[name]
		if have ~= want then
			if have then
				local ok, err = pcall(Items.Equip, build, { id = 0, slot = name })
				if not ok and errors then
					table.insert(errors, name..": "..tostring(err))
				end
			end
		end
	end
	-- Equip what is wanted, in slot order (weapons before off-hands and sockets after the tree)
	for _, entry in ipairs(list or { }) do
		local name = entry.slot
		local slot = tab.slots[name]
		if slot then
			if currentRaw(build, name) ~= entry.raw then
				local id = itemIdForRaw(build, entry.raw)
				local ok, err = pcall(Items.Equip, build, id and { id = id, slot = name } or { raw = entry.raw, slot = name })
				if not ok and errors then
					table.insert(errors, name..": "..tostring(err))
				end
			end
			if entry.on ~= nil and slot.controls and slot.controls.activate
				and currentRaw(build, name) == entry.raw
				and (slot.active and true or false) ~= entry.on then
				local ok, err = pcall(function()
					slot.controls.activate.state = entry.on
					slot.controls.activate.changeFunc(entry.on)
				end)
				if not ok and errors then
					table.insert(errors, name..": "..tostring(err))
				end
			end
		end
	end
	tab:AddUndoState()
end

local function gemInstance(build, data)
	local gemData = type(data.id) == "string" and build.data.gems[data.id]
	if not gemData then
		return nil
	end
	return {
		level = data.level or 1,
		quality = data.quality or 0,
		enabled = data.enabled ~= false,
		enableGlobal1 = true,
		enableGlobal2 = true,
		count = data.count or 1,
		gemId = gemData.id,
		nameSpec = data.nameSpec or gemData.name,
		skillId = data.skillId or gemData.grantedEffectId,
		gemData = gemData,
		corrupted = data.corrupted and true or nil,
		corruptLevel = data.corruptLevel,
		skillPart = data.skillPart,
		skillPartCalcs = data.skillPartCalcs,
	}
end

function Parts.MakeGroup(build, saved)
	local gems = { }
	for _, data in ipairs(saved.gems or { }) do
		local gem = gemInstance(build, data)
		if gem then
			table.insert(gems, gem)
		end
	end
	if #gems == 0 then
		return nil
	end
	return {
		label = saved.label or "",
		enabled = saved.enabled ~= false,
		includeInFullDPS = saved.includeInFullDPS and true or false,
		set1 = saved.set1,
		set2 = saved.set2,
		set3 = saved.set3,
		gemList = gems,
	}
end

local function applySkills(build, groups, mainIndex, mainGem)
	local tab = build.skillsTab
	local list = { }
	for _, saved in ipairs(groups or { }) do
		local group = Parts.MakeGroup(build, saved)
		if group then
			table.insert(list, group)
		end
	end
	tab.socketGroupList = list
	local skillSet = tab.skillSets and tab.skillSets[tab.activeSkillSetId]
	if skillSet then
		skillSet.socketGroupList = list
	end
	tab.controls.groupList.list = list
	tab.controls.groupList.selIndex = nil
	tab.controls.groupList.selValue = nil
	local main = tonumber(mainIndex) or 1
	if not list[main] then
		main = 1
	end
	build.mainSocketGroup = main
	if list[main] then
		tab:SetDisplayGroup(list[main])
	else
		tab:SetDisplayGroup()
	end
	tab:AddUndoState()
	return mainGem
end

local function applyConfig(build, state)
	local tab = build.configTab
	local set = tab.configSets[tab.activeConfigSetId]
	wipeTable(set.input)
	for key, value in pairs(copyPlain(state.input or { })) do
		set.input[key] = value
	end
	if state.customModsList then
		set.customModsList = copyPlain(state.customModsList)
	end
	tab:UpdateControls()
	tab:BuildModList()
	tab:AddUndoState()
end

local function applyUptimes(build, uptimes)
	local ok = pcall(Uptime.Set, build, copyPlain(uptimes))
	if not ok then
		-- A setup saved by an older tree or with an option this PoB no longer has: keep none
		pcall(Uptime.Set, build, { })
	end
end

local function applyCombat(build, profile)
	if not profile then
		return
	end
	local Combat = LoadModule("Ext/Engine/Combat")
	local ok = pcall(Combat.Set, build, profile)
	if not ok then
		pcall(Combat.Set, build, { preset = "current" })
	end
end

-- Applies `data` (a Snapshot or a subset of its fields). `which` is nil for all, or a list of
-- "tree", "items", "skills", "config", "level", "uptimes", "combat".
function Parts.Apply(build, data, which)
	local wanted = { }
	if which then
		for _, name in ipairs(which) do
			wanted[name] = true
		end
	else
		for _, name in ipairs({ "tree", "items", "skills", "config", "level", "uptimes", "combat" }) do
			wanted[name] = true
		end
	end
	local errors = { }
	if wanted.tree and data.tree then
		applyTree(build, data.tree)
	end
	if wanted.items and data.items then
		applyItems(build, data.items, errors)
	end
	local mainGem
	if wanted.skills and data.skills then
		mainGem = applySkills(build, data.skills, data.mainIndex, data.mainGem)
	end
	if wanted.config and data.config then
		applyConfig(build, data.config)
	end
	if wanted.level and data.level then
		BuildInfo.ApplyLevel(build, data.level.level or build.characterLevel, data.level.auto and true or false)
		BuildInfo.LevelHistory(build):AddUndoState()
	end
	if wanted.uptimes and data.uptimes then
		applyUptimes(build, data.uptimes)
	end
	if wanted.combat and data.combat then
		applyCombat(build, data.combat)
	end
	build.skillsTab:UpdateGlobalGemCountAssignments()
	build.buildFlag = true
	runCallback("OnFrame")
	-- If the main group was moved by granted skills, follow the gem it had
	if mainGem then
		local group = build.skillsTab.socketGroupList[build.mainSocketGroup]
		local gem = group and group.gemList and group.gemList[1]
		if not (gem and gem.gemId == mainGem) then
			for index, candidate in ipairs(build.skillsTab.socketGroupList) do
				if candidate.gemList and candidate.gemList[1] and candidate.gemList[1].gemId == mainGem then
					build.mainSocketGroup = index
					build.buildFlag = true
					runCallback("OnFrame")
					break
				end
			end
		end
	end
	return errors
end

return Parts
