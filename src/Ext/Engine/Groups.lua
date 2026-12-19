-- Path of Building (fork)
--
-- Module: Engine / Groups
-- What PoB's Skills tab does to whole skill groups, and its Gem Options box: what a list of the groups drawn as PoB
-- draws them needs beside the gem boxes (Ext/Engine/Gems). Every edit goes through the tab's own controls (their
-- callbacks in SkillsTab:SkillsTab and SkillListControl), so the rules and the undo steps are PoB's.
-- spec/System/TestEngineLists_spec.lua checks them against those controls.
--
local t_insert = table.insert

local Groups = { }

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

local function isWhole(value)
	return type(value) == "number" and value == math.floor(value)
end

-- Recalculates after an edit, with the gems counted again for PoB's warnings, as an edit of the gems does
local function rebuild(build)
	build.skillsTab:UpdateGlobalGemCountAssignments()
	build.buildFlag = true
	runCallback("OnFrame")
end

local function groupAt(tab, groupArg)
	local index = tonumber(groupArg)
	local group = index and tab.socketGroupList[index]
	if not group then
		error("there is no skill group "..tostring(groupArg), 0)
	end
	return group, index
end

-- Runs `work` with PoB's "Are you sure?" popups answered yes at once: the window that asks for the edit asks first
local function confirmed(work)
	local open = main.OpenConfirmPopup
	main.OpenConfirmPopup = function(_, _, _, _, onConfirm)
		onConfirm()
	end
	local ok, err = pcall(work)
	main.OpenConfirmPopup = open
	if not ok then
		error(err, 0)
	end
end

-- Ticks or unticks one of the Skills tab's checkboxes as a click does
local function click(box, state)
	box.state = state
	box.changeFunc(state)
end

-- The longest label PoB's Label box takes
local LABEL_LENGTH = 50

-- Why PoB doesn't let the group's weapon sets change, as the tooltip of its Set 1 and Set 2 boxes says; nil when it does
function Groups.SetsFixed(tab, group)
	if group.forcedBoth then
		return "This skill reserves Spirit in all weapon sets and must be enabled in both sets."
	elseif tab:IsSocketGroupWeaponSetLocked(group) then
		return group.source == "Default Attack" and "Default attack skills can only be used in the weapon set that grants them."
			or "Skills granted by items in weapon slots can only be used in that item's weapon set."
	end
end

-- Changes a group's Label, its Set 1 and Set 2 boxes, Enabled and "Include in Full DPS", through those controls of the
-- Skills tab. `changes` = { label?, set1?, set2?, enabled?, fullDPS? }; what is already so is left alone. Everything is
-- checked before anything changes, so that a refused request changes nothing.
function Groups.Edit(build, groupArg, changes)
	local tab = build.skillsTab
	local group = groupAt(tab, groupArg)
	local label, set1, set2, enabled, fullDPS = changes.label, changes.set1, changes.set2, changes.enabled, changes.fullDPS
	if label == nil and set1 == nil and set2 == nil and enabled == nil and fullDPS == nil then
		error("skills.group changes 'label', 'set1', 'set2', 'enabled' or 'fullDPS'", 0)
	end
	if label ~= nil and type(label) ~= "string" then
		error("label is text, not '"..tostring(label).."'", 0)
	end
	for name, value in pairs({ set1 = set1, set2 = set2, enabled = enabled, fullDPS = fullDPS }) do
		if type(value) ~= "boolean" then
			error(name.." is true or false, not '"..tostring(value).."'", 0)
		end
	end
	if label ~= nil then
		-- What the box lets be typed: no control characters, 50 at most
		label = label:gsub("%c", ""):sub(1, LABEL_LENGTH)
		if label == (group.label or "") then
			label = nil
		end
	end

	tab:SetDisplayGroup(group)
	local controls = tab.controls
	-- The weapon sets: ticks first, so that unticking the other set in the same request is checked against them
	local sets = { }
	local wants = { set1, set2 }
	for set = 1, 2 do
		local wanted = wants[set]
		if wanted ~= nil and wanted ~= (group["set"..set] ~= false) then
			local box = controls["set"..set.."Enabled"]
			if not box:IsEnabled() then
				error(Groups.SetsFixed(tab, group) or ("This skill cannot be used with the weapons equipped in Set "..set.."."), 0)
			end
			t_insert(sets, wanted and 1 or #sets + 1, { box = box, set = set, state = wanted })
		end
	end
	local after = { group.set1, group.set2 }
	for _, change in ipairs(sets) do
		-- PoB's box ticks itself again when the other set isn't ticked: a group is in one weapon set at least
		if not change.state and not after[3 - change.set] then
			error("A skill group is used in one weapon set at least: tick Set "..(3 - change.set).." first", 0)
		end
		after[change.set] = change.state
	end

	if label ~= nil then
		controls.groupLabel:SetText(label, true)
	end
	for _, change in ipairs(sets) do
		click(change.box, change.state)
	end
	if enabled ~= nil and enabled ~= (group.enabled and true or false) then
		click(controls.groupEnabled, enabled)
	end
	if fullDPS ~= nil and fullDPS ~= (group.includeInFullDPS and true or false) then
		click(controls.includeInFullDPS, fullDPS)
	end
	rebuild(build)
end

-- A new, empty skill group after the others, with the "New" button of PoB's list of groups
function Groups.New(build)
	build.skillsTab.controls.groupList.controls.new.onClick()
	rebuild(build)
end

-- Deletes a group with the "Delete" button of PoB's list of groups; a group an item or the tree makes stays
function Groups.Delete(build, groupArg)
	local tab = build.skillsTab
	local group, index = groupAt(tab, groupArg)
	if group.source then
		error("skill group "..index.." comes from an item or the passive tree: PoB doesn't let it be deleted", 0)
	end
	local list = tab.controls.groupList
	list.selIndex, list.selValue = index, group
	confirmed(function()
		list:OnSelDelete(index, group)
	end)
	list.selIndex, list.selValue = nil, nil
	rebuild(build)
end

-- Deletes every group with the "Delete All" button. PoB's calculation makes the groups of granted skills again.
function Groups.DeleteAll(build)
	local tab = build.skillsTab
	if not tab.socketGroupList[1] then
		error("the build has no skill groups", 0)
	end
	confirmed(function()
		tab.controls.groupList.controls.deleteAll.onClick()
	end)
	rebuild(build)
end

-- The choices of one of the Gem Options box's lists: { value, label }, `key` naming the value's field
local function choices(control, key)
	local list = { }
	for index, entry in ipairs(control.list) do
		list[index] = { value = entry[key], label = entry.label }
	end
	return jsonArray(list)
end

-- PoB's Gem Options box, as the build has it:
--   sortByDPS, sortStat     "Sort gems by DPS" and the stat beside it (one of `stats`)
--   defaultLevel            "Default gem level" (one of `levels`)
--   defaultQuality          "Default gem quality"
--   showSupports            "Show support gems" (one of `supports`)
--   showLegacy              "Show legacy gems"
--   stats, levels, supports the choices of the three lists, { value, label } each
function Groups.Options(build)
	local tab = build.skillsTab
	local controls = tab.controls
	return {
		sortByDPS = tab.sortGemsByDPS and true or false,
		sortStat = tab.sortGemsByDPSField,
		defaultLevel = tab.defaultGemLevel,
		defaultQuality = tab.defaultGemQuality or 0,
		showSupports = tab.showSupportGemTypes,
		showLegacy = tab.showLegacyGems and true or false,
		stats = choices(controls.sortGemsByDPSFieldControl, "type"),
		levels = choices(controls.defaultLevel, "gemLevel"),
		supports = choices(controls.showSupportGemTypes, "show"),
	}
end

-- The index of the choice `value` in a list of the Gem Options box
local function choiceIndex(control, key, value, name)
	local names = { }
	for index, entry in ipairs(control.list) do
		if entry[key] == value then
			return index
		end
		t_insert(names, tostring(entry[key]))
	end
	error(name.." is "..table.concat(names, ", ")..", not '"..tostring(value).."'", 0)
end

-- Changes the Gem Options box, through its controls: `changes` holds the fields of Groups.Options to change. They are
-- settings of the build, saved with it, which PoB's undo doesn't take back.
function Groups.SetOptions(build, changes)
	local tab = build.skillsTab
	local controls = tab.controls
	local sortByDPS, showLegacy, quality = changes.sortByDPS, changes.showLegacy, changes.defaultQuality
	for name, value in pairs({ sortByDPS = sortByDPS, showLegacy = showLegacy }) do
		if type(value) ~= "boolean" then
			error(name.." is true or false, not '"..tostring(value).."'", 0)
		end
	end
	if quality ~= nil and not (isWhole(quality) and quality >= 0 and quality <= 99) then
		error("defaultQuality is a whole number from 0 to 99, not '"..tostring(quality).."'", 0)
	end
	local lists = { }
	for _, entry in ipairs({
		{ "sortStat", controls.sortGemsByDPSFieldControl, "type" },
		{ "defaultLevel", controls.defaultLevel, "gemLevel" },
		{ "showSupports", controls.showSupportGemTypes, "show" },
	}) do
		local value = changes[entry[1]]
		if value ~= nil then
			t_insert(lists, { control = entry[2], index = choiceIndex(entry[2], entry[3], value, entry[1]) })
		end
	end
	if sortByDPS == nil and showLegacy == nil and quality == nil and not lists[1] then
		error("skills.options changes 'sortByDPS', 'sortStat', 'defaultLevel', 'defaultQuality', 'showSupports' or 'showLegacy'", 0)
	end

	if sortByDPS ~= nil then
		click(controls.sortGemsByDPS, sortByDPS)
	end
	for _, list in ipairs(lists) do
		-- As a click on the entry does
		list.control.selIndex = list.index
		list.control.selFunc(list.index, list.control.list[list.index])
	end
	if quality ~= nil then
		-- The box takes two digits, and PoB keeps at most 23
		controls.defaultQuality:SetText(quality, true)
	end
	if showLegacy ~= nil then
		click(controls.showLegacyGems, showLegacy)
	end
	build.modFlag = true
end

return Groups
