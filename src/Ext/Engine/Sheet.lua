-- Path of Building (fork)
--
-- Module: Engine / Sheet
-- The parts of a build a user interface shows beside the passive tree, as plain data: PoB's sidebar of stats, the
-- skill groups with their gems, the equipped items with the text of their tooltips, the options of the
-- Configuration tab and the sections of the Calcs tab.
--
-- Nothing is worded or formatted here. The sidebar lines are the ones PoB's own sidebar shows, and the item text is
-- what PoB's own tooltip says, both with PoB's colour codes ("^7", "^xRRGGBB") left in for the interface to colour.
--
local m_min = math.min
local t_insert = table.insert
local t_sort = table.sort

local gemTooltip = LoadModule("Classes/GemTooltip")
local Groups = LoadModule("Ext/Engine/Groups")
local Slots = LoadModule("Ext/Engine/Slots")

local Sheet = { }

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

-- What a tooltip says: { text, size } per line, false for a separator. Nil when PoB fails to write it.
local function tooltipLines(write)
	local lines = { }
	local ok = pcall(function()
		local tooltip = new("Tooltip"):Tooltip()
		write(tooltip)
		for _, line in ipairs(tooltip.lines) do
			if line.text then
				t_insert(lines, jsonArray({ tostring(line.text), line.size or 16 }))
			elseif lines[#lines] then
				t_insert(lines, false)
			end
		end
	end)
	return ok and #lines > 0 and jsonArray(lines) or nil
end

-- PoB's sidebar, top to bottom: { label, value } for a line (the value is "" on a heading or note), false for a gap.
function Sheet.Sidebar(build)
	local rows = { }
	local statBox = build.controls and build.controls.statBox
	for _, entry in ipairs(statBox and statBox.list or { }) do
		if entry[1] then
			t_insert(rows, jsonArray({ tostring(entry[1]), entry[2] and tostring(entry[2]) or "" }))
		else
			t_insert(rows, false)
		end
	end
	return jsonArray(rows)
end

-- The warnings PoB shows under the sidebar (too many passives, unmet requirements...)
function Sheet.Warnings(build)
	local lines = { }
	local warnings = build.controls and build.controls.warnings
	for _, line in ipairs(warnings and warnings.lines or { }) do
		t_insert(lines, tostring(line))
	end
	return jsonArray(lines)
end

-- The attribute a gem belongs to. PoB keeps it as grantedEffect.color, which its export script
-- (Export/Scripts/skills.lua) takes from the game's SkillGems table: 1 when half or more of what the gem asks of
-- attributes is Strength (a red gem), else 3 when it is Intelligence (blue), else 2 when it is Dexterity (green),
-- 4 when none of them is (white).
local GEM_ATTRIBUTES = { "Str", "Dex", "Int" }

-- PoB's tooltip for a gem, as its Skills tab shows it when the pointer is on the gem
function Sheet.GemTooltip(build, gem)
	if gem and gem.gemData then
		return tooltipLines(function(tooltip)
			gemTooltip.AddGemTooltip(tooltip, build, gem, { includeBuildPlannerNote = true })
		end)
	end
end

-- The weapon sets a group's skills can be used in, out of the sets the build has: two, or three with "Gain an
-- additional Weapon Set" (ItemsTab:GetWeaponSetCount). So { 1, 2 }, { 1 }, { 2, 3 } and so on. PoB keeps it as set1
-- to set3, where only false rules a set out and all false means all (SkillsTab:GetSocketGroupWeaponSet).
local function weaponSets(build, group)
	local count = build.itemsTab:GetWeaponSetCount()
	local sets, all = { }, { }
	for set = 1, count do
		t_insert(all, set)
		if group["set" .. set] ~= false then
			t_insert(sets, set)
		end
	end
	return jsonArray(#sets > 0 and sets or all)
end

-- The parts PoB splits a skill into (grantedEffect.parts: Hexblast's "Curse at least half expired", a secondary
-- explosion), as its sidebar lists them under the main skill when there are two or more (Build:RefreshSkillSelectControls):
-- their names, the one chosen, counted from 1, and the skill's effect. Nil for a skill of one part.
local function skillParts(activeSkill)
	local effect = activeSkill and activeSkill.activeEffect
	local parts = effect and effect.grantedEffect and effect.grantedEffect.parts
	if not parts or #parts < 2 or not effect.srcInstance then
		return nil
	end
	local names = { }
	for index, part in ipairs(parts) do
		names[index] = tostring(part.name or index)
	end
	return jsonArray(names), m_min(#parts, effect.srcInstance.skillPart or 1), effect
end

-- The skill the sidebar's numbers are for: the main group's main active skill, as PoB's sidebar picks it
local function mainActiveSkill(build)
	local group = build.skillsTab.socketGroupList[build.mainSocketGroup]
	local list = group and group.displaySkillList
	return list and list[group.mainActiveSkill or 1]
end

-- Skill groups in PoB's order. `main` marks the group the sidebar's numbers are for.
--   group: index, label, slot?, enabled, main, gems,
--          parts?, part?   on the main group only, when its main skill has two parts or more (skillParts above): the
--                      names of the parts, and the one the numbers are for, counted from 1
--          ownLabel    what the group's Label box holds ("" when PoB names the group after its skill)
--          inFullDPS   its "Include in Full DPS" box, ticked or not
--          setsFixed?  why PoB doesn't let its Set 1 and Set 2 boxes change; absent when it does
--          source?     PoB's group.source, what grants the skill: "Item:<item id>:<item name>", "Tree:<node id>",
--                      "Default Attack" (a weapon's own attack), "Explode" or "Thorns"; absent for gems the build put in
--          weaponSets  see weaponSets() above
--          fullDPS     the group counts towards Full DPS: ticked, and enabled
--   gem:   name, level?, quality?, enabled, color?, support,
--          slot        where the gem is in its group, counted from 1
--          id?         PoB's key in data.gems; absent for a skill an item or the tree grants
--          gameId?     the gem's BaseItemTypes id, which its art is found by
--          skillId?    the id of the skill it grants (data.skills)
--          icon?       the skill's icon in the game files; supports have none
--          attr?       "Str", "Dex" or "Int" (GEM_ATTRIBUTES); absent for a gem of none of them
--          tier?, maxLevel?   the gem's tier and the highest level it reaches without corruption
--          count       how many of it PoB counts (minions, totems...)
--          corrupted?  whether the gem is corrupted, when PoB has it
--          lines?      PoB's tooltip for the gem, as for items; absent when PoB has no gem data for it
function Sheet.Skills(build)
	local groups = { }
	for index, group in ipairs(build.skillsTab.socketGroupList) do
		local gems = { }
		for slot, gem in ipairs(group.gemList or { }) do
			local data = gem.gemData
			local effect = gem.grantedEffect or data and data.grantedEffect
			local corrupted
			if type(gem.corrupted) == "boolean" then
				corrupted = gem.corrupted
			end
			t_insert(gems, {
				name = gem.nameSpec ~= nil and gem.nameSpec ~= "" and gem.nameSpec or data and data.name or effect and effect.name or "?",
				level = gem.level,
				quality = gem.quality,
				enabled = gem.enabled and true or false,
				color = type(gem.color) == "string" and gem.color or nil,
				support = effect and effect.support and true or false,
				slot = slot,
				id = gem.gemId,
				gameId = data and data.gameId,
				skillId = effect and effect.id,
				icon = effect and effect.icon,
				attr = effect and GEM_ATTRIBUTES[effect.color],
				tier = data and data.Tier,
				maxLevel = data and data.naturalMaxLevel,
				count = gem.count or 1,
				corrupted = corrupted,
				lines = Sheet.GemTooltip(build, gem),
			})
		end
		local parts, part
		if index == build.mainSocketGroup then
			parts, part = skillParts(mainActiveSkill(build))
		end
		t_insert(groups, {
			index = index,
			label = group.displayLabel or group.label or "",
			slot = group.slot,
			enabled = group.enabled and true or false,
			main = index == build.mainSocketGroup,
			parts = parts,
			part = part,
			source = group.source,
			weaponSets = weaponSets(build, group),
			fullDPS = group.includeInFullDPS and group.enabled and true or false,
			ownLabel = group.label or "",
			inFullDPS = group.includeInFullDPS and true or false,
			setsFixed = Groups.SetsFixed(build.skillsTab, group),
			gems = jsonArray(gems),
		})
	end
	return jsonArray(groups)
end

-- What PoB's tooltip for an item says: { text, size } per line, false for a separator. `slot` is the slot it is shown
-- for (nil: every slot it fits, as PoB's lists show it); `dbMode` as PoB's lists of uniques and templates show it.
local function itemTooltip(itemsTab, item, slot, dbMode)
	local lines = tooltipLines(function(tooltip)
		itemsTab:AddItemTooltip(tooltip, item, slot, dbMode)
	end)
	if not lines then
		-- The item as its raw text, which is always there
		lines = { }
		for line in tostring(item.raw or item.name or ""):gmatch("[^\r\n]+") do
			t_insert(lines, jsonArray({ line, 16 }))
		end
	end
	return jsonArray(lines)
end
Sheet.ItemTooltip = itemTooltip

-- An item's own fields, the same wherever it is shown (a slot here, the Stash's lists in Ext/Engine/Items.lua):
--   name, title?, base?, baseId?, type?, rarity, quality?, corrupted, sockets, runes (see Sheet.Items)
function Sheet.ItemFields(item)
	local runes = { }
	for index = 1, item.itemSocketCount or 0 do
		local rune = item.runes and item.runes[index]
		runes[index] = rune ~= nil and rune ~= "None" and rune or false
	end
	return {
		name = item.name,
		title = item.title,
		base = item.baseName,
		baseId = item.base and item.base.id,
		type = item.type,
		rarity = item.rarity,
		quality = item.quality,
		corrupted = item.corrupted and true or false,
		sockets = item.itemSocketCount or 0,
		runes = jsonArray(runes),
	}
end

-- How many charms PoB applies, and which: the ticked ones in slot order, up to the limit the belt (and anything
-- else) gives, at most 3. The same rule as mergeCharms in CalcPerform, on the charms its calculation collected.
-- A charm beyond the limit is not applied, even when ticked.
local function charmsInUse(env)
	local modDB = env and env.modDB
	if not modDB then
		return 0, { }
	end
	local limit = m_min(modDB:Override(nil, "CharmLimit") or modDB:Sum("BASE", nil, "CharmLimit"), 3)
	local slotIndex = env.itemSlotIndex or { }
	local ordered = { }
	for item in pairs(env.charms or { }) do
		t_insert(ordered, item)
	end
	t_sort(ordered, function(a, b)
		local posA, posB = slotIndex[a] or 0, slotIndex[b] or 0
		if posA ~= posB then
			return posA < posB
		end
		return (a.id or 0) < (b.id or 0)
	end)
	local applied = { }
	for index = 1, m_min(limit, #ordered) do
		applied[ordered[index]] = true
	end
	return limit, applied
end

-- The weapon set PoB's calculation uses: the main skill's, or the Items tab's I/II/III when the skill works in all
local function weaponSetInUse(build)
	local env = build.calcsTab.mainEnv
	return env and env.weaponSet or build.itemsTab.activeItemSet.weaponSet or 1
end

-- Whether PoB's calculation uses the item in this slot now, as CalcSetup decides: only the weapon set in use, only
-- jewel sockets that are allocated or on an item that has them, Ring 3 only with the slot, nothing another item
-- disables; a flask or charm only when ticked, and a charm only within the limit (charmsInUse).
local function inUse(env, slot, item, charmsApplied)
	if not env or not env.player then
		return not slot.inactive
	end
	if slot.weaponSet and slot.weaponSet ~= env.weaponSet then
		return false
	end
	if item.type == "Flask" then
		return slot.active and env.flasks[item] and true or false
	elseif item.type == "Charm" then
		return slot.active and charmsApplied[item] and (env.itemSlotIndex or { })[item] == slot.slotNum and true or false
	end
	-- The calculation files every weapon set under the first set's slot names
	local name = slot.weaponSet and baseWeaponSlotName(slot.slotName) or slot.slotName
	return env.player.itemList[name] ~= nil
end

-- Every slot that holds an item, in PoB's order: equipment, flasks and charms, then the jewels in the tree.
--   slot, label, socket? (the passive node of a jewel socket in the tree), name, title?, base?, type?, rarity?, lines
--   active      PoB's calculation uses the item now (inUse)
--   on?         a flask's or charm's "Activate" box; absent for other slots
--   weaponSet?  1 to 3 for the weapon slots of each set ("Weapon 1", "Weapon 1 Swap", "Weapon 1 Set 3") and their jewel sockets
--   parent?     for a jewel socket on an item: the item's slot
--   baseId?     the item base's id in the game's BaseItemTypes table, which its art and size are found by
--   quality?, corrupted
--   sockets     how many rune sockets the item has
--   runes       what is in them, in socket order: a rune's (or soul core's) name, or false for an empty socket
function Sheet.Items(build)
	local itemsTab = build.itemsTab
	local env = build.calcsTab.mainEnv
	local _, charmsApplied = charmsInUse(env)
	local slots = { }
	for _, slot in ipairs(itemsTab.orderedSlots) do
		local item = itemsTab.items[slot.selItemId]
		if item then
			local row = Sheet.ItemFields(item)
			row.slot = slot.slotName
			row.label = slot.label or slot.slotName
			row.socket = slot.nodeId
			row.lines = itemTooltip(itemsTab, item, slot)
			if slot.controls and slot.controls.activate then
				row.on = slot.active and true or false
			end
			row.active = inUse(env, slot, item, charmsApplied)
			row.weaponSet = slot.weaponSet
			row.parent = slot.parentSlot and slot.parentSlot.slotName
			t_insert(slots, row)
		end
	end
	return jsonArray(slots)
end

-- What the inventory looks like for this build:
--   weaponSet   1 to 3: the weapon set PoB's calculation uses (weaponSetInUse)
--   shownSet    1 to 3: the weapon set the Items tab switch shows
--   charmSlots  how many charms PoB applies, 0 to 3 (charmsInUse)
--   ring3       whether PoB shows the third ring slot (something grants it)
function Sheet.Inventory(build)
	local env = build.calcsTab.mainEnv
	local charmSlots = charmsInUse(env)
	return {
		weaponSet = weaponSetInUse(build),
		shownSet = build.itemsTab.activeItemSet.weaponSet,
		weaponSetCount = build.itemsTab:GetWeaponSetCount(),
		charmSlots = charmSlots,
		ring3 = env and env.modDB and env.modDB:Flag(nil, "AdditionalRingSlot") and true or false,
	}
end

-- How an option of the Configuration tab is edited: ticked, typed as a number, or picked from a list.
-- PoB's free-text options (custom modifiers) aren't offered yet.
local optionKinds = { check = "check", count = "number", integer = "number", countAllowZero = "number", float = "number", list = "list" }

local function configOptions()
	return require("Modules.ConfigOptions")
end

-- Whether PoB would show the option for this build: its own rule, as its Configuration tab applies it
local function optionShown(control)
	local shown = control.shown
	if type(shown) == "function" then
		local ok, result = pcall(shown, control)
		return ok and result and true or false
	end
	return shown and true or false
end

local function optionTip(tab, varData)
	local tip = varData.tooltip
	if type(tip) == "function" then
		local ok, text = pcall(tip, tab.modList, tab.build)
		tip = ok and text or nil
	end
	return type(tip) == "string" and tip ~= "" and tip or nil
end

-- PoB's Configuration tab: its sections in order, each with the options that apply to the build as it is now.
-- An option is { var, kind, label, tip?, changed, value?, placeholder?, choices?, selected? }: `value` is true or
-- false for a "check" and the number typed for a "number" (absent when the field is empty, where PoB uses
-- `placeholder`); a "list" has its `choices` (labels) and `selected`, the index of the one in use.
function Sheet.Config(build)
	local tab = build.configTab
	local set = tab.configSets[tab.activeConfigSetId]
	local sections, current = { }, nil
	for _, varData in ipairs(configOptions()) do
		local control = varData.var and tab.varControls[varData.var]
		local kind = optionKinds[varData.type]
		if varData.section then
			current = { name = varData.section, options = jsonArray({ }) }
			t_insert(sections, current)
		elseif current and control and kind and varData.label and optionShown(control) then
			local value = set.input[varData.var]
			local default = tab:GetDefaultState(varData.var, type(value))
			local option = {
				var = varData.var,
				kind = kind,
				label = varData.label,
				tip = optionTip(tab, varData),
				changed = value ~= nil and value ~= default,
			}
			if kind == "check" then
				option.value = value and true or false
			elseif kind == "number" then
				option.value = tonumber(value)
				option.placeholder = tonumber(set.placeholder[varData.var])
			else
				local choices = { }
				for index, choice in ipairs(control.list or varData.list) do
					choices[index] = tostring(choice.label)
					if choice.val == value or (value == nil and choice.val == default and not option.selected) then
						option.selected = index
					end
				end
				option.choices = jsonArray(choices)
			end
			t_insert(current.options, option)
		end
	end
	local shown = { }
	for _, section in ipairs(sections) do
		if #section.options > 0 then
			t_insert(shown, section)
		end
	end
	return jsonArray(shown)
end

-- Sets one option of the Configuration tab. `value` is true or false for a "check", a number (or nil or "" to
-- empty the field) for a "number", and the index of the choice for a "list".
function Sheet.SetConfig(build, var, value)
	local tab = build.configTab
	local varData
	for _, candidate in ipairs(configOptions()) do
		if candidate.var == var then
			varData = candidate
			break
		end
	end
	local control = varData and tab.varControls[var]
	local kind = varData and optionKinds[varData.type]
	if not control or not kind then
		error("there is no configuration option "..tostring(var), 0)
	end
	local input = tab.configSets[tab.activeConfigSetId].input
	local before = input[var]
	if kind == "check" then
		if type(value) ~= "boolean" then
			error(var.." is ticked or not: its value must be true or false", 0)
		end
		input[var] = value
	elseif kind == "number" then
		if value == nil or value == "" then
			input[var] = nil
		else
			local number = tonumber(value)
			if not number or number ~= number or (varData.type ~= "float" and number ~= math.floor(number)) or (varData.type == "count" and number < 0) then
				error(tostring(value).." isn't a number "..var.." can take", 0)
			end
			input[var] = number
		end
	else
		local choice = (control.list or varData.list)[tonumber(value) or 0]
		if not choice then
			error(var.." has no choice number "..tostring(value), 0)
		end
		input[var] = choice.val
	end
	-- As the option's own control does, but only when it changed: a step that changes nothing can't be undone
	if input[var] ~= before then
		tab:AddUndoState()
	end
	tab:UpdateControls()
	tab:BuildModList()
	build.modFlag = true
	build.buildFlag = true
	runCallback("OnFrame")
end

-- The text of one cell of the Calcs tab, as PoB writes it there
local function calcCell(tab, actor, colData)
	if not colData.format or not tab:CheckFlag(colData) then
		return ""
	end
	local ok, text = pcall(formatCalcStr, colData.format, actor, colData)
	return ok and tostring(text) or ""
end

-- PoB's Calcs tab for the main skill: the sections it shows, in its order, each with its rows.
-- A section is { name, extra?, colour, collapsed, rows }; a row is { label?, colour?, cells }, where a section
-- with several columns starts with a row of column headings that has no label. `colour` is one of PoB's colour
-- codes, and the cells keep theirs. What a cell is made of (PoB's breakdown) isn't part of this.
function Sheet.Calcs(build)
	local tab = build.calcsTab
	local sections = { }
	if not tab.calcsEnv then
		return jsonArray(sections)
	end
	local actor = tab.input.showMinion and tab.calcsEnv.minion or tab.calcsEnv.player
	for _, section in ipairs(tab.sectionList) do
		-- "SkillSelect" is PoB's own controls for picking the skill, which the main skill selector replaces
		if section.id ~= "SkillSelect" and tab:CheckFlag(section) then
			for _, subSection in ipairs(section.subSection) do
				local rows, labelled = { }, false
				for _, rowData in ipairs(subSection.data) do
					if tab:CheckFlag(rowData) then
						local cells, filled = { }, false
						for index, colData in ipairs(rowData) do
							cells[index] = calcCell(tab, actor, colData)
							filled = filled or cells[index] ~= ""
						end
						if filled then
							t_insert(rows, { label = rowData.label, colour = rowData.color, cells = jsonArray(cells) })
							labelled = labelled or rowData.label ~= nil
						end
					end
				end
				-- Column headings with nothing under them say nothing
				if labelled then
					local extra = subSection.data.extra and calcCell(tab, actor, { format = subSection.data.extra })
					t_insert(sections, {
						name = subSection.label,
						extra = extra ~= "" and extra or nil,
						colour = section.colour,
						collapsed = subSection.defaultCollapsed and true or false,
						rows = jsonArray(rows),
					})
				end
			end
		end
	end
	return jsonArray(sections)
end

-- Also PoB's Items tab slot by slot and the build's items (`slots`, `stock`: Ext/Engine/Slots), and the Skills tab's Gem
-- Options box (`gemOptions`: Ext/Engine/Groups), for an interface that draws those tabs as PoB does
function Sheet.Export(build)
	local slots, stock = Slots.Export(build)
	return {
		skills = Sheet.Skills(build),
		items = Sheet.Items(build),
		inventory = Sheet.Inventory(build),
		config = Sheet.Config(build),
		calcs = Sheet.Calcs(build),
		slots = slots,
		stock = stock,
		gemOptions = Groups.Options(build),
	}
end

-- PoB's tooltip for a gem under the pointer in a gem box's list (GemSelectControl:Draw): the gem, then what it would
-- give in the socket. `compared` is what Gems.Compare answers.
function Sheet.GemCompareTooltip(build, compared)
	return tooltipLines(function(tooltip)
		gemTooltip.AddGemTooltip(tooltip, build, compared.gem, { })
		tooltip:AddSeparator(10)
		build:AddStatComparesToTooltip(tooltip, compared.base, compared.output, "^7Selecting this gem will give you:")
	end)
end

-- Makes a skill group the one the sidebar and node power are worked out for.
function Sheet.SetMainSkill(build, index)
	index = tonumber(index)
	if not index or not build.skillsTab.socketGroupList[index] then
		error("there is no skill group "..tostring(index), 0)
	end
	-- Right-clicking a group in PoB's list adds an undo state to the Skills tab
	if build.mainSocketGroup ~= index then
		build.mainSocketGroup = index
		build.skillsTab:AddUndoState()
	end
	build.modFlag = true
	build.buildFlag = true
	runCallback("OnFrame")
end

-- Chooses the part of the main skill the numbers are for, as PoB's sidebar does: it is kept on the skill's gem
-- (srcInstance.skillPart), which the build saves as the gem's skillPart. PoB's Calcs tab keeps a part of its own
-- (skillPartCalcs), with a control the window doesn't have: it follows, so that the Calcs pane shows the same part.
-- PoB's sidebar adds no undo state for it; this adds one to the Skills tab, so that undo takes it back.
function Sheet.SetSkillPart(build, part)
	local names, chosen, effect = skillParts(mainActiveSkill(build))
	if not names then
		error("the main skill has no parts to choose from", 0)
	end
	local asked = part
	part = tonumber(part)
	if not part or part ~= math.floor(part) or part < 1 or part > #names then
		error("the main skill has no part "..tostring(asked)..": it has "..#names, 0)
	end
	local gem = effect.srcInstance
	if chosen ~= part or m_min(#names, gem.skillPartCalcs or 1) ~= part then
		gem.skillPart = part
		gem.skillPartCalcs = part
		build.skillsTab:AddUndoState()
	end
	build.modFlag = true
	build.buildFlag = true
	runCallback("OnFrame")
end

return Sheet
