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
	local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
	if not calcFunc then
		error("PoB has no calculation of the build yet", 0)
	end
	local baseOutput = calcBase or build.calcsTab.mainOutput
	local slotItem = build.itemsTab.items[slot.selItemId]
	local currentOutput = baseOutput
	if slotItem and slotItem ~= item then
		local ok, output = pcall(calcFunc, { repSlotName = slot.slotName, repItem = item })
		if ok and output then currentOutput = output end
	else
		local ok, output = pcall(calcFunc, { repSlotName = slot.slotName, repItem = item })
		if ok and output then currentOutput = output end
	end
	local currentValue = statValue(currentOutput, stat)

	local fields = Sheet.ItemFields(item)
	local unread = unreadLines(item)
	local prefixes, suffixes = { }, { }
	local limit = item.affixLimit and tonumber(item.affixLimit) or 0
	if item.crafted then
		for _, entry in ipairs(item.prefixes or { }) do
			if entry.modId and entry.modId ~= "None" then t_insert(prefixes, entry.modId) end
		end
		for _, entry in ipairs(item.suffixes or { }) do
			if entry.modId and entry.modId ~= "None" then t_insert(suffixes, entry.modId) end
		end
	else
		for _, line in ipairs(item.explicitModLines or { }) do
			if not line.extra then t_insert(prefixes, line.line) end
		end
	end
	if limit == 0 and item.rarity == "RARE" then
		limit = item.type == "Jewel" and 4 or 6
	elseif limit == 0 and item.rarity == "MAGIC" then
		limit = 2
	end
	local active = #prefixes + #suffixes
	local open = 0
	if not item.corrupted and not item.mirrored and item.rarity ~= "UNIQUE" and item.rarity ~= "RELIC" and limit > 0 then
		open = math.max(0, limit - active)
	end
	local openPrefixes, openSuffixes
	if item.crafted then
		local prefixLimit = item.prefixes.limit or (limit / 2)
		local suffixLimit = item.suffixes.limit or (limit / 2)
		openPrefixes = math.max(0, prefixLimit - #prefixes)
		openSuffixes = math.max(0, suffixLimit - #suffixes)
	else
		-- A pasted game item does not say which open mods are prefixes or suffixes
		openPrefixes = math.min(math.floor(limit / 2), open)
		openSuffixes = math.min(math.floor(limit / 2), open)
	end

	local steps = { }
	if #unread > 0 then
		t_insert(steps, { step = "Fix the unread lines", detail = "PoB counts these lines for nothing: " .. table.concat(unread, "; "), kind = "warning" })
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
				detail = ("This %s has room for %d more mod%s (%d prefix, %d suffix); the possible outcomes are ranked below."):format(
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
	if #emptyRunes > 0 and not item.corrupted then
		local valid = build.itemsTab:GetValidRunesForItem(item)
		for _, rune in ipairs(valid) do
			if rune.name ~= "None" then
				for _, socketIndex in ipairs(emptyRunes) do
					local copy = applyRune(item, socketIndex, rune.name)
					if copy then
						local ok, output = pcall(calcFunc, { repSlotName = slot.slotName, repItem = copy })
						if ok and output then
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
		local itemLevel = tonumber(item.itemLevel) or (item.base and item.base.req and item.base.req.level) or 100
		local candidates = { }
		for modId, mod in pairs(item.affixes) do
			local kind = mod.type
			if kind == "Prefix" or kind == "Suffix" then
				local canOpen = kind == "Prefix" and openPrefixes > 0 or kind == "Suffix" and openSuffixes > 0
				local level = tonumber(mod.level) or 1
				if canOpen and level * 0.8 <= itemLevel and item:GetModSpawnWeight(mod) > 0 then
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
				local ok, output = pcall(calcFunc, { repSlotName = slot.slotName, repItem = copy })
				if ok and output then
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
		value = currentValue,
		analysis = {
			rarity = item.rarity,
			type = item.type,
			base = item.baseName,
			itemLevel = item.itemLevel,
			quality = item.quality,
			corrupted = item.corrupted and true or false,
			crafted = item.crafted and true or false,
			prefixes = #prefixes,
			suffixes = #suffixes,
			affixLimit = limit,
			openPrefixes = openPrefixes,
			openSuffixes = openSuffixes,
			open = open,
			emptyRunes = jsonArray(emptyRunes),
			runeSockets = item.itemSocketCount or 0,
			unread = jsonArray(unread),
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
