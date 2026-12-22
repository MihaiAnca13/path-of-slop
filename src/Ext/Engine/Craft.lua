-- Path of Building (fork)
--
-- Module: Engine / Craft
-- Reads an actual item (one of the build's, or pasted text) and explains the useful next steps on this build:
-- runes that fit empty sockets, affixes that fit open slots, quality, what PoB cannot read, and when buying a
-- finished item makes more sense than crafting further. Every outcome is tested by PoB's own calculator with the
-- changed item in its slot; nothing is changed in the build.
--
local t_insert = table.insert
local t_sort = table.sort

local Sheet = LoadModule("Ext/Engine/Sheet")
local Crafting = LoadModule("Ext/Engine/Crafting")
local Combat = LoadModule("Ext/Engine/Combat")

local Craft = { }

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

local function statValue(output, stat)
	if type(output) ~= "table" then return 0 end
	if stat == "CombinedDPS" or stat == "TotalDPS" or stat == "FullDPS" then
		local value = tonumber(output[stat]) or 0
		if value == 0 and type(output.Minion) == "table" and tonumber(output.Minion.CombinedDPS) then
			value = tonumber(output.Minion.CombinedDPS) or 0
		end
		return value
	elseif stat == "TotalEHP" then
		local value = tonumber(output.TotalEHP)
		if value and value ~= 0 then return value end
		return (tonumber(output.Life) or 0) + (tonumber(output.EnergyShield) or 0)
	end
	return tonumber(output[stat]) or 0
end

local function itemFromRequest(build, request)
	if type(request.raw) == "string" then
		local ok, item = pcall(function() return new("Item"):Item(request.raw) end)
		if not ok or not item or not item.base then return nil, "PoB can't read this item" end
		return item
	elseif request.id ~= nil then
		local item = build.itemsTab.items[tonumber(request.id)]
		if not item then return nil, "the build has no item " .. tostring(request.id) end
		return item
	elseif request.item then
		local ref = request.item
		if type(ref) == "table" then
			if type(ref.raw) == "string" then
				local ok, item = pcall(function() return new("Item"):Item(ref.raw) end)
				if not ok or not item or not item.base then return nil, "PoB can't read this item" end
				return item
			elseif ref.id ~= nil then
				local item = build.itemsTab.items[tonumber(ref.id)]
				if not item then return nil, "the build has no item " .. tostring(ref.id) end
				return item
			elseif ref.db and ref.name then
				pcall(function() LoadModule("Ext/Engine/Items").Catalog(build, ref.db) end)
				local db = ref.db == "unique" and main.uniqueDB or main.rareDB
				local item = db and db.list and db.list[ref.name]
				if not item then return nil, "PoB has no " .. tostring(ref.db) .. " named " .. tostring(ref.name) end
				return item
			end
		end
	elseif request.slot then
		local slot = build.itemsTab.slots[request.slot]
		local item = slot and build.itemsTab.items[slot.selItemId]
		if not item then return nil, "there is no item in " .. tostring(request.slot) end
		return item
	end
	return nil, "name the item: { slot } for the item there, { id } for one of the build's, or { raw } for its text"
end

local function unreadLines(item)
	local lines = { }
	for _, listName in ipairs({ "implicitModLines", "explicitModLines", "runeModLines", "enchantModLines" }) do
		for _, line in ipairs(item[listName] or { }) do
			if line.extra and item:CheckModLineVariant(line) and not line.disabled then
				t_insert(lines, tostring(line.line))
			end
		end
	end
	return lines
end

local function cloneItem(item)
	local copy, err = pcall(function() return new("Item"):Item(item:BuildRaw()) end)
	if not copy then
		return nil
	end
	return err
end

local function applyRune(item, index, runeName)
	local copy = cloneItem(item)
	if not copy then return nil end
	copy.runes[index] = runeName
	copy:UpdateRunes()
	copy:BuildAndParseRaw()
	return copy
end

local function lineOfMod(mod, range)
	local lines = { }
	for _, template in ipairs(mod) do
		if type(template) == "string" then
			local line = itemLib.applyRange(template, range or 0.5)
			t_insert(lines, line)
		end
	end
	return lines
end

local function applyAffix(item, modId, mod, side)
	local copy = cloneItem(item)
	if not copy then return nil end
	local lines = lineOfMod(mod, 0.5)
	if copy.crafted then
		local list = side == "Prefix" and copy.prefixes or copy.suffixes
		local limit = list.limit or (copy.affixLimit / 2)
		local placed = false
		for index = 1, math.max(#list, limit) do
			if not list[index] then
				list[index] = { modId = modId, range = 0.5 }
				placed = true
				break
			elseif list[index].modId == "None" then
				list[index] = { modId = modId, range = 0.5 }
				placed = true
				break
			end
		end
		if not placed then
			if #list >= limit then return nil end
			t_insert(list, { modId = modId, range = 0.5 })
		end
		copy:Craft()
		return copy
	end
	-- A game item's text: add the lines as explicit mods
	local raw = item:BuildRaw()
	for _, line in ipairs(lines) do
		raw = raw .. "\n" .. line
	end
	local ok, parsed = pcall(function() return new("Item"):Item(raw) end)
	if ok and parsed and parsed.base then
		return parsed
	end
	return nil
end

function Craft.Help(build, request)
	request = type(request) == "table" and request or { }
	local item, why = itemFromRequest(build, request)
	if not item then
		error(why or "no item to analyze", 0)
	end
	local stat = request.stat or "CombinedDPS"
	local slotName = request.slot or build.itemsTab:GetComparisonSlotNameForItem(item)
	local slot = slotName and build.itemsTab.slots[slotName]
	if not slot then
		error("there is no item slot for this item to compare in", 0)
	end
	local probeCalcFunc = build.calcsTab:GetMiscCalculator()
	if type(probeCalcFunc) ~= "function" then
		error("PoB has no calculation of the build yet", 0)
	end
	local scenario = Combat.Scenario(build)
	local function averageBaseOutput()
		local got = false
		local ok, output = pcall(Combat.AverageOutput, build, nil, function()
			local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
			if type(calcFunc) ~= "function" then return nil end
			if type(calcBase) == "table" then
				got = true
				return calcBase
			end
			if type(build.calcsTab.mainOutput) == "table" then
				got = true
				return build.calcsTab.mainOutput
			end
			return nil
		end)
		if ok and got and type(output) == "table" then return output end
		return nil
	end
	local function averageRequestOutput(replacement)
		local got = false
		local ok, output = pcall(Combat.AverageOutput, build, nil, function()
			local calcFunc = build.calcsTab:GetMiscCalculator()
			if type(calcFunc) ~= "function" then return nil end
			local calcOk, result = pcall(calcFunc, replacement)
			if calcOk and type(result) == "table" then
				got = true
				return result
			end
			return nil
		end)
		if ok and got and type(output) == "table" then return output end
		return nil
	end
	local baseOutput = averageBaseOutput() or build.calcsTab.mainOutput
	local currentOutput = averageRequestOutput({ repSlotName = slot.slotName, repItem = item }) or baseOutput
	local currentValue = statValue(currentOutput, stat)

	local inspected = Crafting.InspectItem(item)
	local inspectedItem = inspected.item
	local fields = Sheet.ItemFields(item)
	local unread = unreadLines(item)
	local prefixes, suffixes = { }, { }
	local occupiedUnknown = 0
	for _, affix in ipairs(inspectedItem.affixes) do
		if affix.side == "Prefix" then
			t_insert(prefixes, affix.modId or (affix.lines and affix.lines[1]) or "ambiguous")
		elseif affix.side == "Suffix" then
			t_insert(suffixes, affix.modId or (affix.lines and affix.lines[1]) or "ambiguous")
		else
			occupiedUnknown = occupiedUnknown + 1
		end
	end
	local prefixLimit = inspectedItem.capacity.prefixes or 0
	local suffixLimit = inspectedItem.capacity.suffixes or 0
	local limit = prefixLimit + suffixLimit
	local active = #prefixes + #suffixes
	local modifiable = not item.corrupted and not item.mirrored and item.rarity ~= "UNIQUE" and item.rarity ~= "RELIC"
	local capacityUncertain = inspectedItem.capacityUncertain and true or false
	local ambiguousOccupancy = inspectedItem.ambiguousOccupancy and true or false
	local maxPrefixOccupied = #prefixes
	local maxSuffixOccupied = #suffixes
	if ambiguousOccupancy and inspectedItem.occupancyPossibilities then
		maxPrefixOccupied = math.max(maxPrefixOccupied, inspectedItem.occupancyPossibilities.prefixes.max or maxPrefixOccupied)
		maxSuffixOccupied = math.max(maxSuffixOccupied, inspectedItem.occupancyPossibilities.suffixes.max or maxSuffixOccupied)
	end
	local unknownOccupied = math.max(occupiedUnknown, inspectedItem.occupied.unknown or 0)
	local openPrefixes, openSuffixes, open = 0, 0, 0
	if modifiable and not capacityUncertain then
		openPrefixes = math.max(0, prefixLimit - maxPrefixOccupied - unknownOccupied)
		openSuffixes = math.max(0, suffixLimit - maxSuffixOccupied - unknownOccupied)
		open = openPrefixes + openSuffixes
	end

	local steps = { }
	if #unread > 0 then
		t_insert(steps, { step = "Fix the unread lines", detail = "PoB counts these lines for nothing: " .. table.concat(unread, "; "), kind = "warning" })
	end
	if #inspectedItem.ambiguousMatches > 0 then
		local summaries = { }
		for _, match in ipairs(inspectedItem.ambiguousMatches) do
			t_insert(summaries, table.concat(match.lines or { }, "; "))
		end
		t_insert(steps, {
			step = "Resolve ambiguous affixes",
			detail = ("%d affix group(s) matched multiple modifiers; exact identity is uncertain: %s"):format(#inspectedItem.ambiguousMatches, table.concat(summaries, " | ")),
			kind = "warning",
		})
	end
	if #inspectedItem.unmatchedLines > 0 then
		t_insert(steps, {
			step = "Unmatched modifier lines",
			detail = "These explicit lines were not matched to an affix: " .. table.concat(inspectedItem.unmatchedLines, "; "),
			kind = "warning",
		})
	end
	if inspected.status.provenInvalid and #inspectedItem.unreadLines == 0 and #inspectedItem.unmatchedLines == 0 and #inspectedItem.ambiguousMatches == 0 then
		t_insert(steps, {
			step = "Item state has structural issues",
			detail = table.concat(inspected.status.reasons.structurallyValid, "; "),
			kind = "warning",
		})
	end
	if inspected.status.uncertain and #inspectedItem.ambiguousMatches == 0 and #inspectedItem.unreadLines == 0 and #inspectedItem.unmatchedLines == 0 then
		t_insert(steps, {
			step = "Item state is uncertain",
			detail = table.concat(inspected.status.reasons.uncertain, "; "),
			kind = "warning",
		})
	end
	if inspected.status.reachable == false and not item.corrupted and not item.mirrored then
		t_insert(steps, {
			step = "Not reachable from a fresh base through supported crafting operations",
			detail = table.concat(inspected.status.reasons.reachable, "; "),
			kind = "warning",
		})
	end
	if inspected.status.modifiable == false then
		t_insert(steps, {
			step = "Item cannot be modified further",
			detail = table.concat(inspected.status.reasons.modifiable, "; "),
			kind = "warning",
		})
	end
	if capacityUncertain then
		t_insert(steps, {
			step = "Affix capacity is uncertain",
			detail = "Custom modifier lines are not verified game affixes; open affix slots are not claimed.",
			kind = "warning",
		})
	end
	if ambiguousOccupancy then
		t_insert(steps, {
			step = "Affix occupancy is uncertain",
			detail = "Multiple affix covers fit these modifier lines; open slots use the largest possible occupancy on each side.",
			kind = "warning",
		})
	end
	if unknownOccupied > 0 then
		t_insert(steps, {
			step = "Affix side is ambiguous",
			detail = "One or more affixes have an unknown side; open slots are reduced conservatively on both sides.",
			kind = "warning",
		})
	end
	if item.corrupted then
		t_insert(steps, { step = "Corrupted: no further crafting", detail = "Only a new item or a corrupted replacement can improve it.", kind = "warning" })
	elseif item.mirrored then
		t_insert(steps, { step = "Mirrored: cannot be changed", detail = "It cannot be crafted or modified further.", kind = "warning" })
	else
		local quality = tonumber(item.quality) or 0
		local maxQuality = item.base and tonumber(item.base.quality) or nil
		if maxQuality and quality < maxQuality and item.type ~= "Charm" then
			t_insert(steps, {
				step = "Increase quality",
				detail = ("Quality %d -> %d with quality currency; helps defences and the base's local stats."):format(quality, maxQuality),
				kind = "quality",
			})
		end
		local emptyRunes = { }
		for index = 1, item.itemSocketCount or 0 do
			local rune = item.runes[index]
			if not rune or rune == "None" then t_insert(emptyRunes, index) end
		end
		if #emptyRunes > 0 then
			t_insert(steps, {
				step = ("Socket %d rune%s"):format(#emptyRunes, #emptyRunes == 1 and "" or "s"),
				detail = "Empty rune socket" .. (#emptyRunes == 1 and "" or "s") .. " " .. table.concat(emptyRunes, ", ") .. "; compare the rune outcomes below.",
				kind = "rune",
			})
		end
		if open > 0 then
			t_insert(steps, {
				step = ("Use the open affix slot%s"):format(open == 1 and "" or "s"),
				detail = ("This %s has room for %d more mod%s (%d prefix, %d suffix); the hypothetical outcomes below are PoB calculations, not verified crafting operations."):format(
					item.rarity == "MAGIC" and "magic item" or "rare item", open, open == 1 and "" or "s", openPrefixes, openSuffixes),
				kind = "affix",
			})
		end
		if item.rarity == "UNIQUE" or item.rarity == "RELIC" then
			t_insert(steps, {
				step = "Unique item: no random affixes",
				detail = "Only quality, runes and sockets can be changed; a better roll or a finished item is usually bought rather than crafted.",
				kind = "unique",
			})
		elseif open == 0 and item.rarity ~= "UNIQUE" and item.rarity ~= "RELIC" then
			t_insert(steps, {
				step = "The affixes are full",
				detail = "Changing them needs a reroll (Chaos/Annul) or a new base; compare buying a finished item below.",
				kind = "full",
			})
		end
	end

	-- Rune outcomes
	local runeOutcomes = { }
	local emptyRunes = { }
	for index = 1, item.itemSocketCount or 0 do
		local rune = item.runes[index]
		if not rune or rune == "None" then t_insert(emptyRunes, index) end
	end
	if #emptyRunes > 0 and not item.corrupted and not item.mirrored then
		local valid = build.itemsTab:GetValidRunesForItem(item)
		for _, rune in ipairs(valid) do
			if rune.name ~= "None" then
				for _, socketIndex in ipairs(emptyRunes) do
					local copy = applyRune(item, socketIndex, rune.name)
					if copy then
						local output = averageRequestOutput({ repSlotName = slot.slotName, repItem = copy })
						if output then
							local value = statValue(output, stat)
							t_insert(runeOutcomes, {
								socket = socketIndex,
								rune = rune.name,
								label = rune.label or rune.name,
								lines = jsonArray(rune.lines or { }),
								value = value,
								gain = value - currentValue,
							})
						end
					end
				end
			end
		end
		t_sort(runeOutcomes, function(a, b)
			if a.gain ~= b.gain then return a.gain > b.gain end
			if a.rune ~= b.rune then return a.rune < b.rune end
			return a.socket < b.socket
		end)
		local kept = { }
		local maxRows = tonumber(request.maxOutcomes) or 8
		for index = 1, math.min(#runeOutcomes, maxRows) do kept[index] = runeOutcomes[index] end
		runeOutcomes = kept
	end

	-- Affix outcomes
	local affixOutcomes = { }
	if open > 0 and not item.corrupted and not item.mirrored and item.rarity ~= "UNIQUE" and item.rarity ~= "RELIC" and item.affixes then
		local itemLevel = tonumber(inspectedItem.itemLevel)
		if itemLevel then
			local existingGroups = { }
			local function addGroupList(list)
				for _, entry in ipairs(list or { }) do
					if entry.group then existingGroups[entry.group] = true end
				end
			end
			for _, affix in ipairs(inspectedItem.affixes) do
				if affix.group then existingGroups[affix.group] = true end
				addGroupList(affix.matches)
			end
			for _, ambiguous in ipairs(inspectedItem.ambiguousMatches or { }) do
				addGroupList(ambiguous.candidates)
				for _, hypothesis in ipairs(ambiguous.hypotheses or { }) do
					for _, affix in ipairs(hypothesis.affixes or { }) do
						if affix.group then existingGroups[affix.group] = true end
						addGroupList(affix.candidates)
					end
				end
			end
			local candidates = { }
			for modId, mod in pairs(item.affixes) do
				local kind = mod.type
				if kind == "Prefix" or kind == "Suffix" then
					local canOpen = kind == "Prefix" and openPrefixes > 0 or kind == "Suffix" and openSuffixes > 0
					local level = tonumber(mod.level) or 1
					if canOpen and not existingGroups[mod.group] and level <= itemLevel and item:GetModSpawnWeight(mod) > 0 then
						t_insert(candidates, { id = modId, mod = mod, side = kind, level = level })
					end
				end
			end
			t_sort(candidates, function(a, b)
				if a.level ~= b.level then return a.level > b.level end
				return tostring(a.id) < tostring(b.id)
			end)
			-- Test a spread of the highest tiers that can spawn; every one is a real PoB calculation
			local maxTest = math.min(#candidates, tonumber(request.maxCandidates) or 36)
			for index = 1, maxTest do
				local entry = candidates[index]
				local copy = applyAffix(item, entry.id, entry.mod, entry.side)
				if copy then
					local output = averageRequestOutput({ repSlotName = slot.slotName, repItem = copy })
					if output then
						local value = statValue(output, stat)
						local lines = lineOfMod(entry.mod, 0.5)
						t_insert(affixOutcomes, {
							modId = entry.id,
							affix = entry.mod.affix,
							side = entry.side,
							level = entry.level,
							lines = jsonArray(lines),
							value = value,
							gain = value - currentValue,
							hypothetical = true,
						})
					end
				end
			end
			t_sort(affixOutcomes, function(a, b)
				if a.gain ~= b.gain then return a.gain > b.gain end
				if a.level ~= b.level then return a.level > b.level end
				return tostring(a.modId) < tostring(b.modId)
			end)
			local kept = { }
			local maxRows = tonumber(request.maxOutcomes) or 8
			for index = 1, math.min(#affixOutcomes, maxRows) do kept[index] = affixOutcomes[index] end
			affixOutcomes = kept
		else
			t_insert(steps, {
				step = "Affix eligibility is unknown",
				detail = "Item level is missing, so spawn-level eligibility cannot be checked.",
				kind = "warning",
			})
		end
	end

	-- Buying may make more sense than crafting
	local buyReasons = { }
	if #unread > 0 then
		t_insert(buyReasons, ("%d modifier line%s cannot be read by PoB"):format(#unread, #unread == 1 and "" or "s"))
	end
	if item.corrupted or item.mirrored then
		t_insert(buyReasons, item.corrupted and "the item is corrupted and cannot be crafted further" or "the item is mirrored and cannot be changed")
	end
	if item.rarity == "UNIQUE" or item.rarity == "RELIC" then
		t_insert(buyReasons, "uniques cannot gain random affixes; buying the right roll or runes is usually cheaper")
	end
	if open == 0 and (item.rarity == "RARE" or item.rarity == "MAGIC") then
		t_insert(buyReasons, "it has no open affix slots; improving it needs a reroll or a replacement")
	end
	if item.itemLevel and open > 0 then
		local topTier = 0
		for _, mod in pairs(item.affixes or { }) do
			if (mod.type == "Prefix" or mod.type == "Suffix") and (tonumber(mod.level) or 0) > topTier then
				topTier = tonumber(mod.level) or 0
			end
		end
		if topTier > 0 and (tonumber(item.itemLevel) or 0) < topTier then
			t_insert(buyReasons, ("item level %d is below the top affix tiers (%d), so a higher item level base bought for crafting can roll better"):format(item.itemLevel, topTier))
		end
	end
	local bestGain = 0
	for _, outcome in ipairs(affixOutcomes) do if outcome.gain > bestGain then bestGain = outcome.gain end end
	for _, outcome in ipairs(runeOutcomes) do if outcome.gain > bestGain then bestGain = outcome.gain end end
	local scale = math.max(math.abs(currentValue), 1)
	if bestGain > 0 and bestGain / scale < 0.01 and open == 0 then
		t_insert(buyReasons, "no remaining change would add even 1% to this stat; buying a finished replacement makes more sense")
	end
	if #buyReasons > 0 then
		t_insert(steps, {
			step = "Consider buying instead",
			detail = table.concat(buyReasons, "; "),
			kind = "buy",
		})
	end

	return {
		slot = slot.slotName,
		stat = stat,
		item = fields,
		scenario = scenario,
		status = inspected.status,
		warnings = inspected.warnings,
		inspection = inspected.item,
		value = currentValue,
		analysis = {
			rarity = item.rarity,
			type = item.type,
			base = item.baseName,
			itemLevel = item.itemLevel,
			quality = item.quality,
			corrupted = item.corrupted and true or false,
			crafted = item.crafted and true or false,
			flags = inspectedItem.flags,
			prefixes = #prefixes,
			suffixes = #suffixes,
			affixLimit = limit,
			openPrefixes = openPrefixes,
			openSuffixes = openSuffixes,
			open = open,
			emptyRunes = jsonArray(emptyRunes),
			runeSockets = item.itemSocketCount or 0,
			unread = jsonArray(unread),
			ambiguousMatches = inspectedItem.ambiguousMatches,
			unmatchedLines = inspectedItem.unmatchedLines,
			occupiedUnknown = unknownOccupied,
			ambiguousOccupancy = ambiguousOccupancy,
			capacityUncertain = capacityUncertain,
			occupancyPossibilities = inspectedItem.occupancyPossibilities,
			provenInvalid = inspected.status.provenInvalid,
			uncertain = inspected.status.uncertain,
			modifiable = inspected.status.modifiable,
			reachable = inspected.status.reachable,
			reachability = inspected.status.reachability,
		},
		steps = jsonArray(steps),
		outcomes = {
			runes = jsonArray(runeOutcomes),
			affixes = jsonArray(affixOutcomes),
		},
		buyInstead = {
			recommended = #buyReasons > 0,
			reasons = jsonArray(buyReasons),
		},
	}
end

return Craft
