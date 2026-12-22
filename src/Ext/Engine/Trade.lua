-- Path of Building (fork)
--
-- Module: Engine / Trade
-- Turns an upgrade target into a Path of Exile 2 trade search query (category, rarity, defence and mod filters with
-- their trade stat ids, and a shareable URL), and simulates pasted listings on the open build before buying. The
-- simulation replaces the target slot with each listing in PoB's own calculator; it never changes the build.
--
-- `Trade.Build` builds the query from an item (slot/item/raw) as before, or from explicit `criteria` alone, with
-- optional `similar` modes ("all" mods, "any" count of mods, or "weighted" by the build's own calculation), editable
-- `filterEdits`, and an inspectable `filters` list. `Trade.Listings` converts trade API listings into PoB item text
-- plus price, currency, availability, links and the properties/affixes needed for inspection.
--
local dkjson = require("dkjson")
local tradeHelpers = LoadModule("Classes/TradeHelpers")
local compareBuySimilar = LoadModule("Classes/CompareBuySimilar")
local Sheet = LoadModule("Ext/Engine/Sheet")
local Planner = LoadModule("Ext/Engine/Planner")
local Combat = LoadModule("Ext/Engine/Combat")
local Work = LoadModule("Ext/Engine/Work")

local Trade = { }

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

local function parseItem(raw)
	local ok, item = pcall(function() return new("Item"):Item(raw) end)
	if not ok or not item or not item.base then
		return nil, "PoB can't read this item"
	end
	return item
end

local function itemFromRequest(build, request)
	if type(request.raw) == "string" then
		return parseItem(request.raw)
	elseif type(request.text) == "string" then
		return parseItem(request.text)
	elseif request.item then
		local ref = request.item
		if type(ref) == "string" then
			return parseItem(ref)
		elseif type(ref) == "table" then
			if type(ref.raw) == "string" then
				return parseItem(ref.raw)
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
	return nil, "name the upgrade target: { slot } for the item there, { item } / { raw }, or give criteria"
end

local function encodeLeague(league)
	return tostring(league or "Standard"):gsub("[^%w%-%.%_%~]", function(c)
		return string.format("%%%02X", string.byte(c))
	end):gsub(" ", "+")
end

local function shallowCopy(value)
	if type(value) ~= "table" then return value end
	local copy = { }
	for key, entry in pairs(value) do copy[key] = entry end
	return copy
end

local function normalizeStatWeights(input, request)
	local weights = { }
	if type(input) == "table" then
		if #input > 0 then
			for _, entry in ipairs(input) do
				if type(entry) == "table" and type(entry.stat) == "string" then
					local mult = tonumber(entry.weightMult or entry.weight or entry.mult or 1) or 1
					table.insert(weights, {
						stat = entry.stat,
						label = entry.label or entry.stat,
						weightMult = mult,
					})
				elseif type(entry) == "string" then
					table.insert(weights, { stat = entry, label = entry, weightMult = 1 })
				end
			end
		else
			local names = { }
			for name in pairs(input) do table.insert(names, name) end
			table.sort(names)
			for _, name in ipairs(names) do
				local value = input[name]
				local mult = type(value) == "table" and tonumber(value.weightMult or value.weight or value.mult or 1) or tonumber(value) or 1
				table.insert(weights, { stat = name, label = type(value) == "table" and value.label or name, weightMult = mult })
			end
		end
	end
	if #weights == 0 then
		if type(request.stat) == "string" then
			table.insert(weights, { stat = request.stat, label = request.stat, weightMult = 1 })
		elseif type(request.stats) == "table" then
			for _, stat in ipairs(request.stats) do
				if type(stat) == "string" then
					table.insert(weights, { stat = stat, label = stat, weightMult = 1 })
				end
			end
		end
	end
	if #weights == 0 then
		table.insert(weights, { stat = "CombinedDPS", label = "Combined DPS", weightMult = 1 })
	end
	return weights
end

local function weightedScore(output, weights)
	local sum = 0
	for _, weight in ipairs(weights) do
		local value
		if weight.stat == "FullDPS" and type(output) == "table" and output.FullDPS == nil then
			value = statValue(output, "TotalDPS") + statValue(output, "TotalDotDPS") + statValue(output, "CombinedDPS")
		else
			value = statValue(output, weight.stat)
		end
		sum = sum + value * weight.weightMult
	end
	return sum
end

local function filterValueForEntry(entry, request)
	local value = { }
	if entry.isOption then
		if entry.value ~= nil then
			value.min, value.max = entry.value, entry.value
		end
	elseif entry.value ~= nil then
		local number = tonumber(entry.value)
		if number then
			if request.exact then
				value.min, value.max = number, number
			else
				value.min = math.floor(number >= 0 and number or number)
			end
		end
	end
	if entry.invert then
		value.min, value.max = value.max, value.min
		value.min = value.min and -value.min
		value.max = value.max and -value.max
	end
	return value
end

local function lineLookupForItem(item, modTypeSources)
	local lookup = { }
	for _, source in ipairs(modTypeSources) do
		for _, modLine in ipairs(source.list or { }) do
			local okVariant, matches = pcall(function() return item:CheckModLineVariant(modLine) end)
			if okVariant and matches then
				local copy = shallowCopy(modLine)
				copy.extra = nil
				local okFormat, formatted = pcall(function() return itemLib.formatModLine(copy) end)
				local resolvedLine = modLine.line
				if modLine.range then
					local okApply, applied = pcall(function() return itemLib.applyRange(modLine.line, modLine.range, modLine.valueScalar) end)
					if okApply and applied then resolvedLine = applied end
				end
				if okFormat and formatted and resolvedLine then
					if lookup[formatted] == nil then lookup[formatted] = resolvedLine end
				end
			end
		end
	end
	return lookup
end

local function applyFilterEdits(defs, editsTable, warnings)
	if type(editsTable) ~= "table" then return end
	local edits = { }
	if #editsTable > 0 then
		for _, edit in ipairs(editsTable) do
			if type(edit) == "table" then table.insert(edits, edit) end
		end
	else
		for key, value in pairs(editsTable) do
			if type(value) == "table" then
				local edit = shallowCopy(value)
				if edit.index == nil then
					local index = tonumber(key)
					if index then
						edit.index = index
					elseif edit.id == nil then
						edit.id = key
					end
				end
				table.insert(edits, edit)
			end
		end
	end
	for _, edit in ipairs(edits) do
		local matched = false
		local function apply(def)
			matched = true
			if edit.remove then
				def.removed = true
				def.enabled = false
			end
			if edit.enabled ~= nil then def.enabled = edit.enabled and true or false end
			if edit.value ~= nil then
				if type(edit.value) == "table" then
					def.value = shallowCopy(edit.value)
				else
					local number = tonumber(edit.value)
					def.value = number and { min = number } or { }
				end
			end
			if edit.min ~= nil then
				def.value = def.value or { }
				local number = tonumber(edit.min)
				def.value.min = number or edit.min
			end
			if edit.max ~= nil then
				def.value = def.value or { }
				local number = tonumber(edit.max)
				def.value.max = number or edit.max
			end
			if edit.option ~= nil then
				def.value = def.value or { }
				def.value.option = edit.option
			end
			if edit.weight ~= nil then
				def.callerWeight = tonumber(edit.weight)
				def.weight = def.callerWeight
				def.weighted = true
			end
		end
		for _, def in ipairs(defs) do
			if edit.index ~= nil and def.index == tonumber(edit.index) then
				apply(def)
			elseif edit.id ~= nil then
				for _, id in ipairs(def.ids or { }) do
					if id == edit.id then
						apply(def)
						break
					end
				end
			end
		end
		if not matched then
			table.insert(warnings, "filter edit didn't match any filter: " .. tostring(edit.index or edit.id))
		end
	end
end

local function mergeFilterSections(target, source)
	if type(source) ~= "table" then return end
	for section, value in pairs(source) do
		if type(value) == "table" and type(value.filters) == "table" then
			target[section] = target[section] or { filters = { } }
			target[section].filters = target[section].filters or { }
			for key, filterValue in pairs(value.filters) do
				target[section].filters[key] = filterValue
			end
			for key, entry in pairs(value) do
				if key ~= "filters" then target[section][key] = entry end
			end
		else
			target[section] = value
		end
	end
end

local function parseCriteriaStat(entry, request)
	if type(entry) ~= "table" or type(entry.id) ~= "string" then return nil end
	local value = nil
	if type(entry.value) == "table" then
		value = shallowCopy(entry.value)
	elseif entry.min ~= nil or entry.max ~= nil then
		value = { }
		if entry.min ~= nil then value.min = tonumber(entry.min) or entry.min end
		if entry.max ~= nil then value.max = tonumber(entry.max) or entry.max end
	elseif entry.option ~= nil then
		value = { option = entry.option }
	elseif entry.value ~= nil then
		local number = tonumber(entry.value)
		if number then
			if entry.exact or request.exact then
				value = { min = number, max = number }
			else
				value = { min = number }
			end
		end
	end
	return {
		ids = { entry.id },
		value = value,
		text = entry.text or entry.id,
		type = entry.type or "explicit",
		source = "criteria",
		enabled = entry.enabled ~= false and not entry.disabled,
	}
end

-- PoB's output tables hold shared/cyclic references, so keep only the flat values and minion numbers Trade reads
-- before Combat.AverageOutput merges them across states.
local function snapshotOutput(output)
	local copy = { }
	for key, value in pairs(output) do
		if type(value) == "number" or type(value) == "boolean" or type(value) == "string" then
			copy[key] = value
		elseif key == "Minion" and type(value) == "table" then
			local minion = { }
			for mkey, mvalue in pairs(value) do
				if type(mvalue) == "number" or type(mvalue) == "boolean" or type(mvalue) == "string" then
					minion[mkey] = mvalue
				end
			end
			copy.Minion = minion
		end
	end
	return copy
end

local function captureMiscOutput(build, override)
	local okCalc, calcFunc, calcBase = pcall(function()
		return build.calcsTab:GetMiscCalculator()
	end)
	if not okCalc or type(calcFunc) ~= "function" then
		error("no_calc", 0)
	end
	if override == nil then
		local output = calcBase or build.calcsTab.mainOutput
		if type(output) ~= "table" then
			error("no_calc", 0)
		end
		return snapshotOutput(output)
	end
	local okRun, output = pcall(calcFunc, override)
	if not okRun or type(output) ~= "table" then
		error("calc_failed", 0)
	end
	return snapshotOutput(output)
end

-- Runs a PoB calculator request in each state of the shared combat profile and uptimes.
-- Returns per-state outputs, normalized weights, scenario, or nil and "no_calc" / "calc_failed".
local function miscOutputStates(build, override)
	local ok, outputs, weights, scenario = pcall(function()
		return Combat.OutputStates(build, nil, function()
			return captureMiscOutput(build, override)
		end)
	end)
	if ok and type(outputs) == "table" then
		return outputs, weights, scenario
	end
	local reason = (not ok) and tostring(outputs) or "calc_failed"
	if reason == "no_calc" or reason == "calc_failed" then
		return nil, reason
	end
	return nil, "calc_failed"
end

-- Returns the averaged output, or nil and "no_calc" / "calc_failed".
local function averageMiscOutput(build, override)
	local outputs, weightsOrReason, scenario = miscOutputStates(build, override)
	if not outputs then
		return nil, weightsOrReason
	end
	return Combat.AverageOutputs(outputs, weightsOrReason), scenario
end

local function deriveWeightedFilters(build, item, slot, defs, lineLookup, request, similar, weights, warnings)
	if not build or not item then
		error("a weighted similar search needs an item and the open build to calculate weights", 0)
	end
	local tab = build.itemsTab
	local slotObj = slot and tab.slots[slot]
	if not slotObj then
		error("weighted similar search needs a slot the item can replace (name request.slot)", 0)
	end
	local rarity = item.rarity == "UNIQUE" and "RARE" or (item.rarity or "RARE")
	if rarity ~= "RARE" and rarity ~= "MAGIC" then rarity = "RARE" end
	local blankRaw = "Rarity: " .. rarity .. "\nWeight Tester\n" .. tostring(item.baseName or "") .. "\nImplicits: 0"
	local blankItem = select(1, parseItem(blankRaw))
	if not blankItem then
		error("weighted similar search can't make a test item of base " .. tostring(item.baseName), 0)
	end
	local baseOutput, baseErr = averageMiscOutput(build, { repSlotName = slotObj.slotName, repItem = blankItem })
	if not baseOutput then
		if baseErr == "no_calc" then
			error("PoB has no calculation of the build yet, so weighted similar search can't derive mod weights", 0)
		end
		error("PoB couldn't calculate a test item in " .. tostring(slotObj.slotName), 0)
	end
	local blankScore = weightedScore(baseOutput, weights)
	local evaluated = 0
	local failed = 0
	local missingAggregatedLines = 0
	for _, def in ipairs(defs) do
		if def.enabled ~= false and not def.removed and def.entry and #(def.ids or { }) > 0 then
			-- Aggregated entries (several item lines with the same trade stat) are evaluated together so the
			-- weight is the combined weighted gain per point of the summed trade stat value.
			local rawLines, missingLine = { }, false
			local formattedLines = def.entry.formattedLines or { }
			if #formattedLines > 0 then
				for _, formatted in ipairs(formattedLines) do
					local line = lineLookup[formatted]
					if type(line) == "string" and line ~= "" then
						table.insert(rawLines, line)
					else
						missingLine = true
					end
				end
			end
			if #rawLines == 0 then
				local fallback = def.rawLine or lineLookup[formattedLines[1] or ""]
				if type(fallback) == "string" and fallback ~= "" then
					rawLines = { fallback }
					missingLine = false
				end
			end
			if missingLine and #rawLines > 0 then missingAggregatedLines = missingAggregatedLines + 1 end
			if #rawLines > 0 then
				local modItem = select(1, parseItem(blankRaw .. "\n" .. table.concat(rawLines, "\n")))
				if modItem then
					local output = averageMiscOutput(build, { repSlotName = slotObj.slotName, repItem = modItem })
					if output then
						local delta = weightedScore(output, weights) - blankScore
						local tradeValue = tonumber(def.entry.value)
						if tradeValue == nil then
							local sum = 0
							for _, line in ipairs(rawLines) do
								sum = sum + (tradeHelpers.modLineValue(line) or 0)
							end
							tradeValue = sum
						end
						local weight = delta
						if tradeValue and tradeValue ~= 0 then weight = delta / tradeValue end
						if def.entry.invert then weight = -weight end
						if weight == weight and weight ~= math.huge and weight ~= -math.huge then
							if def.callerWeight ~= nil then
								def.derivedWeight = weight
								def.weight = def.callerWeight
							else
								def.weight = weight
							end
							def.weighted = true
							def.meanStatDiff = delta
							evaluated = evaluated + 1
						else
							failed = failed + 1
						end
					else
						failed = failed + 1
					end
				else
					failed = failed + 1
				end
			else
				failed = failed + 1
			end
		end
	end
	if missingAggregatedLines > 0 then
		table.insert(warnings, string.format("%d aggregated mod filter(s) had lines that couldn't be matched and were only partially weighted", missingAggregatedLines))
	end
	if failed > 0 then
		table.insert(warnings, string.format("%d mod filter(s) couldn't be evaluated for weighted weights and were left out", failed))
	end
	if evaluated == 0 then
		error("weighted similar search couldn't derive any mod weights from the build", 0)
	end
	local minWeight = tonumber(similar.minWeight) or tonumber(request.minWeight)
	if minWeight == nil then
		local origOutput = averageMiscOutput(build, { repSlotName = slotObj.slotName, repItem = item })
		if origOutput then
			local current = weightedScore(origOutput, weights) - blankScore
			minWeight = current > 0 and current * 0.5 or 0
		else
			minWeight = 0
			table.insert(warnings, "couldn't calculate the target item for a default minWeight; using 0")
		end
	end
	return minWeight
end

-- Builds a trade query and URL. `request` may name an item target ({ slot }, { item } or { raw }/`text`) as before,
-- or give explicit `criteria` alone:
--   criteria = { league?, status?, name?, type?, category? (trade category string), rarity? (option or false),
--                ilvl = { min?, max? } or ilvlMin/ilvlMax, includeDefences?, defences = { ar/ev/es/ward = { min?, max? } },
--                price = { currency?, min?, max? }, filters = { <trade filter sections> },
--                stats = { { id, min?, max?, value?, option?, text? }, ... } }
-- `similar` (default true for an item target) may be false, true, or
--   { match = "all" | "any" | "weighted", minMatches?, exact?, includeDefences?, minWeight?, statWeights? }
-- `statWeights` (array of { stat, weightMult? } or map stat -> multiplier) guides weighted search; default is the
-- request.stat or CombinedDPS. `filterEdits` edits derived filters by `index` (1-based) or trade stat `id`:
--   { index?, id?, min?, max?, value?, option?, enabled?, remove?, weight? }
-- Returns { slot, item, rarity, category, query, url, filters, criteria, statWeights?, warnings }.
function Trade.Build(build, request)
	request = type(request) == "table" and request or { }
	local criteria = type(request.criteria) == "table" and request.criteria or { }
	local hasTarget = request.raw ~= nil or request.text ~= nil or request.item ~= nil or request.slot ~= nil
	local item, why
	if hasTarget then
		item, why = itemFromRequest(build, request)
		if not item then
			error(why or "no item to search for", 0)
		end
	elseif next(criteria) == nil then
		error("name an upgrade target ({ slot } / { item } / { raw }) or give explicit criteria", 0)
	end
	local warnings = { }
	local slotName = request.slot or criteria.slot
	if not slotName and item and build then
		local okSlot, name = pcall(function() return build.itemsTab:GetComparisonSlotNameForItem(item) end)
		if okSlot then slotName = name end
	end
	local isUnique = criteria.rarity == "unique" or (item and (item.rarity == "UNIQUE" or item.rarity == "RELIC"))
	local criteriaOut = {
		league = criteria.league or request.league or "Standard",
		status = criteria.status or request.status or "online",
		name = type(criteria.name) == "string" and criteria.name or nil,
		type = criteria.type ~= nil and criteria.type ~= false and criteria.type or nil,
		category = criteria.category or nil,
		rarity = type(criteria.rarity) == "string" and criteria.rarity or nil,
	}
	local categoryOption, categoryLabel
	if criteria.category then
		categoryOption, categoryLabel = criteria.category, criteria.category
	elseif item and slotName then
		categoryOption, categoryLabel = tradeHelpers.getTradeCategory(slotName, item)
	elseif slotName then
		categoryOption, categoryLabel = tradeHelpers.getTradeCategory(slotName, { })
	end
	local league = criteria.league or request.league or "Standard"
	local statusOption = criteria.status or request.status or "online"
	local queryTable = {
		status = { option = statusOption },
		stats = { },
	}
	local queryFilters = { }
	criteriaOut.league = league
	criteriaOut.status = statusOption
	-- Item target: unique name/type, category/base type, defences, mod filters
	if item and isUnique then
		local tradeName = (item.title or item.name or ""):gsub("^Foulborn%s+", ""):gsub("%s+$", "")
		tradeName = (tradeName:match("^(.-)%s+%d+$") or tradeName):lower()
		for _, dbUnique in pairs((main.uniqueDB and main.uniqueDB.list) or { }) do
			if dbUnique.title and tradeName:find(dbUnique.title:lower(), 1, true) then
				queryTable.name = dbUnique.title
				break
			end
		end
		if criteria.name ~= false then
			if type(criteria.name) == "string" then
				queryTable.name = criteria.name
			end
		end
		if item.foulborn or criteria.foulborn then
			queryFilters.misc_filters = queryFilters.misc_filters or { filters = { } }
			queryFilters.misc_filters.filters.foulborn_item = { option = "true" }
		end
	end
	if type(criteria.name) == "string" then
		queryTable.name = criteria.name
	end
	if criteria.type ~= nil then
		if criteria.type ~= false then
			queryTable.type = criteria.type == true and item and item.baseName or criteria.type
		end
	elseif item then
		if isUnique or request.baseType then
			queryTable.type = item.baseName
		end
	end
	criteriaOut.name = queryTable.name
	criteriaOut.type = queryTable.type
	if categoryOption and criteria.category ~= false then
		queryFilters.type_filters = queryFilters.type_filters or { filters = { } }
		queryFilters.type_filters.filters.category = { option = categoryOption }
		criteriaOut.category = categoryOption
	end
	local rarityOption
	if criteria.rarity ~= nil then
		if criteria.rarity ~= false then
			if type(criteria.rarity) == "string" then
				rarityOption = criteria.rarity
			elseif isUnique then
				rarityOption = "unique"
			else
				rarityOption = "nonunique"
			end
		end
	elseif item and not isUnique and request.rarity ~= false then
		rarityOption = "nonunique"
	end
	if rarityOption then
		queryFilters.type_filters = queryFilters.type_filters or { filters = { } }
		queryFilters.type_filters.filters.rarity = { option = rarityOption }
		criteriaOut.rarity = rarityOption
	end
	local ilvl = criteria.ilvl
	local ilvlMin = criteria.ilvlMin or (type(ilvl) == "table" and ilvl.min)
	local ilvlMax = criteria.ilvlMax or (type(ilvl) == "table" and ilvl.max)
	if ilvlMin ~= nil or ilvlMax ~= nil then
		local filter = { }
		if tonumber(ilvlMin) then filter.min = tonumber(ilvlMin) end
		if tonumber(ilvlMax) then filter.max = tonumber(ilvlMax) end
		if next(filter) then
			queryFilters.misc_filters = queryFilters.misc_filters or { filters = { } }
			queryFilters.misc_filters.filters.ilvl = filter
			criteriaOut.ilvl = filter
		end
	end
	local similarRaw = request.similar
	if similarRaw ~= nil and similarRaw ~= true and similarRaw ~= false and type(similarRaw) ~= "table" then
		error("similar must be true, false, or a table with match = 'all', 'any', 'weighted' or 'none'", 0)
	end
	local similar = type(similarRaw) == "table" and similarRaw or { }
	local matchMode = "all"
	if similarRaw == false then
		matchMode = "none"
	elseif type(similarRaw) == "table" then
		matchMode = similar.match or similar.mode or (similar.weighted and "weighted") or "all"
	end
	if matchMode ~= "all" and matchMode ~= "any" and matchMode ~= "weighted" and matchMode ~= "none" then
		error("similar.match must be 'all', 'any', 'weighted' or 'none', not " .. tostring(matchMode), 0)
	end
	local includeDefences = request.includeDefences or criteria.includeDefences or similar.includeDefences
	if includeDefences and item and item.armourData then
		local defensive = { }
		for _, entry in ipairs({ { "Armour", "ar" }, { "Evasion", "ev" }, { "EnergyShield", "es" }, { "Ward", "ward" } }) do
			local value = item.armourData[entry[1]]
			if type(value) == "number" and value > 0 then
				defensive[entry[2]] = { min = math.floor(value) }
			end
		end
		if next(defensive) then
			queryFilters.equipment_filters = queryFilters.equipment_filters or { filters = { } }
			for key, value in pairs(defensive) do queryFilters.equipment_filters.filters[key] = value end
		end
	end
	if type(criteria.defences) == "table" then
		local defensive = { }
		for key, value in pairs(criteria.defences) do
			if type(value) == "number" then
				defensive[key] = { min = value }
			elseif type(value) == "table" then
				defensive[key] = value
			end
		end
		if next(defensive) then
			queryFilters.equipment_filters = queryFilters.equipment_filters or { filters = { } }
			for key, value in pairs(defensive) do queryFilters.equipment_filters.filters[key] = value end
		end
	end
	-- Item-derived mod filters
	local filterDefs = { }
	local lineLookup = { }
	if item and matchMode ~= "none" then
		local modTypeSources = {
			{ list = item.enchantModLines, type = "enchant" },
			{ list = item.implicitModLines, type = "implicit" },
			{ list = item.explicitModLines, type = "explicit" },
		}
		local modEntries = compareBuySimilar.addModEntries(item, modTypeSources)
		if matchMode == "weighted" then
			lineLookup = lineLookupForItem(item, modTypeSources)
		end
		local exact = request.exact or similar.exact
		for _, entry in ipairs(modEntries) do
			local ids = entry.tradeIds or { }
			local value = filterValueForEntry(entry, { exact = exact })
			local resolvedLine = lineLookup[entry.formattedLines and entry.formattedLines[1] or ""]
			table.insert(filterDefs, {
				entry = entry,
				ids = ids,
				value = value,
				text = table.concat(entry.formattedLines or { }, " / "),
				type = entry.type,
				unsupported = #ids == 0,
				enabled = #ids > 0,
				rawLine = resolvedLine,
				source = "item",
			})
		end
	end
	-- Explicit criteria stat filters
	if type(criteria.stats) == "table" then
		for _, entry in ipairs(criteria.stats) do
			local def = parseCriteriaStat(entry, request)
			if def then
				def.index = #filterDefs + 1
				table.insert(filterDefs, def)
			else
				table.insert(warnings, "criteria.stats entry needs a trade stat id")
			end
		end
	end
	for index, def in ipairs(filterDefs) do def.index = index end
	-- Also let filterEdits edit filter defs; criteria.stats are created before edits, so edits can target any filter.
	applyFilterEdits(filterDefs, request.filterEdits, warnings)
	-- Weighted similar search
	local statWeightsOut
	if matchMode == "weighted" then
		local supplied = similar.statWeights or request.statWeights
		local weights = normalizeStatWeights(supplied, request)
		statWeightsOut = jsonArray(weights)
		if not item then
			error("weighted similar search needs an item target to derive weights from", 0)
		end
		local minWeight = deriveWeightedFilters(build, item, slotName, filterDefs, lineLookup, request, similar, weights, warnings)
		criteriaOut.minWeight = minWeight
		criteriaOut.match = "weighted"
		criteriaOut.statWeights = statWeightsOut
		criteriaOut.minMatches = nil
	elseif matchMode == "any" then
		criteriaOut.match = "any"
		criteriaOut.minMatches = tonumber(similar.minMatches or similar.count) or 1
	else
		criteriaOut.match = item and matchMode or "criteria"
	end
	-- Criteria price and maxPrice
	local function priceAmount(value, label)
		if value == nil then return nil end
		local info = Planner.NormalizeAmount(value, nil, label)
		if not info.known or info.amount == nil then return nil end
		return info.amount
	end
	local priceOut, priceFilter = nil, nil
	local criteriaPrice = criteria.price
	local priceCurrency = (type(criteriaPrice) == "table" and (criteriaPrice.currency or criteriaPrice.option)) or request.currency or "exalted"
	local priceMin = priceAmount(type(criteriaPrice) == "table" and criteriaPrice.min or nil, "price.min")
	local requestMaxPrice = priceAmount(request.maxPrice, "maxPrice")
	local priceMax = nil
	if type(criteriaPrice) == "table" then
		priceMax = priceAmount(criteriaPrice.max, "price.max")
	elseif type(criteriaPrice) == "number" then
		priceMax = priceAmount(criteriaPrice, "price.max")
	end
	if requestMaxPrice ~= nil and requestMaxPrice > 0 and (type(criteriaPrice) ~= "table" or criteriaPrice.max == nil) then
		priceMax = requestMaxPrice
	end
	if type(criteriaPrice) == "table" and (priceMin ~= nil or priceMax ~= nil or criteriaPrice.currency) then
		priceOut = { currency = priceCurrency }
		if tonumber(priceMin) then priceOut.min = tonumber(priceMin) end
		if tonumber(priceMax) then priceOut.max = tonumber(priceMax) end
		priceFilter = { option = priceCurrency }
		if priceOut.min then priceFilter.min = priceOut.min end
		if priceOut.max and priceOut.max > 0 then priceFilter.max = priceOut.max end
	elseif tonumber(priceMax) and tonumber(priceMax) > 0 then
		priceOut = { currency = priceCurrency, max = tonumber(priceMax) }
		priceFilter = { option = priceCurrency, max = tonumber(priceMax) }
	end
	if priceFilter then
		queryFilters.trade_filters = queryFilters.trade_filters or { filters = { } }
		queryFilters.trade_filters.filters.price = priceFilter
		criteriaOut.price = priceOut
	end
	-- Raw criteria filter sections override generated ones
	if type(criteria.filters) == "table" then
		mergeFilterSections(queryFilters, criteria.filters)
		criteriaOut.filters = criteria.filters
	end
	-- Build query stats
	local andGroup = { type = "and", filters = { } }
	local extraGroups = { }
	local weightFilters = { }
	local anyFilters = { }
	local weightedMode = matchMode == "weighted"
	local minMatches = criteriaOut.minMatches or 1
	local function makeFilter(id, def)
		local filter = { id = id }
		if def.value and next(def.value) then filter.value = def.value end
		return filter
	end
	if weightedMode then
		for _, def in ipairs(filterDefs) do
			if def.enabled ~= false and not def.removed and not def.unsupported and def.source == "item" then
				local weight = tonumber(def.weight)
				if weight and weight == weight and weight ~= math.huge and weight ~= -math.huge and weight ~= 0 then
					for _, id in ipairs(def.ids or { }) do
						table.insert(weightFilters, { id = id, value = { weight = weight } })
					end
				end
			end
		end
		if #weightFilters == 0 then
			error("weighted similar search found no mods with a non-zero weight", 0)
		end
		table.insert(queryTable.stats, {
			type = "weight",
			value = { min = criteriaOut.minWeight or 0 },
			filters = weightFilters,
		})
	end
	local anyMode = matchMode == "any"
	for _, def in ipairs(filterDefs) do
		if def.enabled ~= false and not def.removed and not def.unsupported and #(def.ids or { }) > 0 then
			if weightedMode and def.source == "item" then
				-- already in the weighted group
			elseif anyMode and def.source == "item" then
				for _, id in ipairs(def.ids) do
					table.insert(anyFilters, makeFilter(id, def))
				end
			elseif #def.ids == 1 then
				table.insert(andGroup.filters, makeFilter(def.ids[1], def))
			else
				local countFilter = { type = "count", value = { min = 1 }, filters = { } }
				for _, id in ipairs(def.ids) do
					table.insert(countFilter.filters, makeFilter(id, def))
				end
				table.insert(extraGroups, countFilter)
			end
		end
	end
	table.insert(queryTable.stats, andGroup)
	if anyMode and #anyFilters > 0 then
		table.insert(queryTable.stats, { type = "count", value = { min = minMatches }, filters = anyFilters })
	end
	for _, group in ipairs(extraGroups) do table.insert(queryTable.stats, group) end
	-- criteria.not groups optional
	if type(criteria["not"]) == "table" then
		local notGroup = { type = "not", filters = { } }
		for _, entry in ipairs(criteria["not"]) do
			local def = parseCriteriaStat(entry, request)
			if def and def.ids and def.ids[1] then
				table.insert(notGroup.filters, makeFilter(def.ids[1], def))
			end
		end
		if #notGroup.filters > 0 then table.insert(queryTable.stats, notGroup) end
	end
	if next(queryFilters) then
		queryTable.filters = queryFilters
	end
	-- Inspectable filter rows
	local filtersShown = { }
	for _, def in ipairs(filterDefs) do
		local row = {
			index = def.index,
			text = def.text,
			ids = jsonArray(def.ids or { }),
			type = def.type,
			value = def.value and next(def.value) and def.value or nil,
			min = def.value and def.value.min,
			max = def.value and def.value.max,
			enabled = def.enabled and not def.removed and true or false,
			unsupported = def.unsupported or nil,
			source = def.source,
		}
		if def.weight ~= nil then row.weight = def.weight end
		if def.derivedWeight ~= nil then row.derivedWeight = def.derivedWeight end
		if def.callerWeight ~= nil then row.callerWeight = def.callerWeight end
		if def.removed then row.removed = true end
		table.insert(filtersShown, row)
	end
	local queryJson = dkjson.encode(queryTable)
	local encoded = tradeHelpers.B64GzipEncode(queryJson) or ""
	local url = "https://www.pathofexile.com/trade2/search/poe2/" .. encodeLeague(league) .. "/" .. encoded
	local fields
	if item then
		fields = Sheet.ItemFields(item)
	else
		fields = {
			name = criteria.name or criteria.type or "criteria",
			base = criteria.type,
			rarity = criteria.rarity or "rare",
		}
	end
	local result = {
		slot = slotName,
		item = fields,
		rarity = isUnique and "unique" or (type(criteria.rarity) == "string" and criteria.rarity or "rare"),
		category = categoryLabel,
		query = queryTable,
		url = url,
		filters = jsonArray(filtersShown),
		criteria = criteriaOut,
		warnings = jsonArray(warnings),
	}
	if statWeightsOut then result.statWeights = statWeightsOut end
	if build then result.scenario = Combat.Scenario(build) end
	return result
end

local function itemText(item)
	local parts = { item.name or "", item.baseName or "" }
	for _, listName in ipairs({ "implicitModLines", "explicitModLines", "runeModLines", "enchantModLines" }) do
		for _, line in ipairs(item[listName] or { }) do
			table.insert(parts, line.line)
		end
	end
	return table.concat(parts, "\n")
end

local function extractPrice(text)
	for line in text:gmatch("[^\r\n]+") do
		local number, currency = line:match("~price%s+([%d%.]+)%s+(%a+)")
		if not number then number, currency = line:match("[Pp]rice:%s*([%d%.]+)%s+(%a+)") end
		if not number then number, currency = line:match("^%s*([%d%.]+)%s+(%a+)%s*$") end
		if number then
			return tonumber(number), currency:lower()
		end
	end
end

local function cleanListingText(text)
	local lines = { }
	for line in text:gmatch("[^\r\n]+") do
		if not line:match("^Item Class:") and not line:match("^~price") and not line:match("^[Pp]rice:") then
			table.insert(lines, line)
		end
	end
	return table.concat(lines, "\n")
end

local function splitListings(text)
	text = tostring(text or ""):gsub("\r", "")
	local blocks, current, seenRarity = { }, { }, false
	local function flush()
		local joined = table.concat(current, "\n"):gsub("^%s+", ""):gsub("%s+$", "")
		if joined ~= "" and seenRarity then
			table.insert(blocks, joined)
		end
		current, seenRarity = { }, false
	end
	for line in (text .. "\n"):gmatch("(.-)\n") do
		if line:match("^Rarity:") and seenRarity then
			local last = current[#current]
			if last and last:match("^Item Class:") then
				table.remove(current)
				flush()
				table.insert(current, last)
			else
				flush()
			end
		end
		if line:match("^%-%-%-%-%-%-%-%-") then
			-- PoB's section separators inside a copied item carry no information
		else
			table.insert(current, line)
			if line:match("^Rarity:") then seenRarity = true end
		end
	end
	flush()
	return blocks
end

-- --- trade API listing conversion ---

local RARITY_BY_FRAME_TYPE = {
	[0] = "NORMAL",
	[1] = "MAGIC",
	[2] = "RARE",
	[3] = "UNIQUE",
	[4] = "GEM",
	[5] = "CURRENCY",
	[6] = "DIVINATION_CARD",
}

local function escapeMarkup(text)
	text = tostring(text or "")
	-- Same intent as escapeGGGString in Modules/Common: keep the visible text of GGG markup.
	text = text:gsub("<[^>]+>{([^}]+)}", "%1")
	text = text:gsub("%[([^|%]]+)%]", "%1")
	text = text:gsub("%[[^|]+|([^|]+)%]", "%1")
	return text
end

local function modDescription(mod)
	if type(mod) == "string" then return mod end
	if type(mod) == "table" then
		if type(mod.description) == "string" then return mod.description end
		if type(mod.text) == "string" then return mod.text end
	end
	return ""
end

local function modFlags(mod)
	if type(mod) == "table" and type(mod.flags) == "table" then return mod.flags end
	return { }
end

local function flagPrefix(flags, names)
	local prefix = ""
	for _, name in ipairs(names or { }) do
		if flags and flags[name] then prefix = prefix .. "{" .. name .. "}" end
	end
	return prefix
end

local function propertyValue(property)
	if type(property) ~= "table" or type(property.values) ~= "table" then return nil end
	local first = property.values[1]
	if type(first) == "table" then
		return first[1] ~= nil and tostring(first[1]) or nil
	elseif first ~= nil then
		return tostring(first)
	end
	return nil
end

local function listingProperties(itemData)
	local properties = { }
	for _, property in ipairs(type(itemData.properties) == "table" and itemData.properties or { }) do
		if type(property) == "table" then
			local name = property.name and escapeMarkup(property.name) or nil
			local valueText = propertyValue(property)
			table.insert(properties, {
				name = name,
				values = property.values,
				value = valueText,
				displayMode = property.displayMode,
				text = property.text,
			})
		end
	end
	return properties
end

-- Converts one trade API item object (the `item` of a fetch result, or any game item JSON with those fields) to PoB
-- item text. Returns { text, properties, requirements, affixes, sockets, flags, warnings, missing, ... }.
-- Missing fields are reported in `missing`/`warnings` instead of being invented.
function Trade.ListingItem(itemData)
	itemData = type(itemData) == "table" and itemData or { }
	local warnings, missing = { }, { }
	local rarityRaw = itemData.rarity
	local rarity
	if type(rarityRaw) == "string" and rarityRaw ~= "" then
		rarity = rarityRaw:upper()
		if rarity == "RARE" or rarity == "UNIQUE" or rarity == "NORMAL" or rarity == "MAGIC" or rarity == "RELIC" then
			-- fine
		end
	elseif itemData.frameType ~= nil and RARITY_BY_FRAME_TYPE[tonumber(itemData.frameType)] then
		rarity = RARITY_BY_FRAME_TYPE[tonumber(itemData.frameType)]
		table.insert(warnings, "item had no rarity; used frameType " .. tostring(itemData.frameType))
		table.insert(missing, "rarity")
	else
		rarity = "NORMAL"
		table.insert(warnings, "item had no rarity or frameType; assumed NORMAL")
		table.insert(missing, "rarity")
	end
	local name = itemData.name and escapeMarkup(itemData.name) or ""
	local typeLine = itemData.typeLine and escapeMarkup(itemData.typeLine) or ""
	local baseType = itemData.baseType and escapeMarkup(itemData.baseType) or ""
	if typeLine == "" then
		if baseType ~= "" then
			typeLine = baseType
			table.insert(missing, "typeLine")
		else
			table.insert(warnings, "item has no typeLine or baseType; cannot make item text")
			table.insert(missing, "typeLine")
			return {
				text = nil,
				parsed = false,
				error = "listing item has no typeLine or baseType",
				properties = jsonArray({ }),
				requirements = jsonArray({ }),
				affixes = { implicit = jsonArray({ }), explicit = jsonArray({ }), enchant = jsonArray({ }), rune = jsonArray({ }), fractured = jsonArray({ }), crafted = jsonArray({ }), desecrated = jsonArray({ }) },
				sockets = jsonArray({ }),
				flags = { },
				warnings = jsonArray(warnings),
				missing = jsonArray(missing),
				name = name ~= "" and name or "item",
				base = baseType,
				rarity = rarity,
			}
		end
	end
	local properties = listingProperties(itemData)
	local rawLines = { }
	table.insert(rawLines, "Rarity: " .. rarity)
	if rarity == "RARE" or rarity == "UNIQUE" or rarity == "RELIC" then
		if name ~= "" then
			table.insert(rawLines, name)
			if typeLine ~= "" and typeLine ~= name then table.insert(rawLines, typeLine) end
		else
			table.insert(rawLines, typeLine)
			table.insert(missing, "name")
		end
	else
		table.insert(rawLines, typeLine)
	end
	local function findProperty(wanted)
		for _, property in ipairs(properties) do
			if property.name == wanted then return property end
		end
	end
	local qualityProperty = findProperty("Quality")
	if qualityProperty and qualityProperty.value then
		local number = qualityProperty.value:match("(%d+)")
		if number then table.insert(rawLines, "Quality: " .. number) end
	end
	for _, property in ipairs(properties) do
		local propertyName = property.name
		local value = property.value
		if propertyName and value and value ~= "" then
			if propertyName:match("^Quality %(%a+ Modifiers%)$") then
				table.insert(rawLines, propertyName .. ": " .. value)
			elseif propertyName == "Armour" or propertyName == "Evasion Rating" or propertyName == "Energy Shield"
				or propertyName == "Runic Ward" or propertyName == "Ward" or propertyName == "Spirit"
				or propertyName == "Charm Slots" or propertyName == "Radius" or propertyName == "Limited to" then
				table.insert(rawLines, propertyName .. ": " .. value)
			elseif propertyName == "Item Level" then
				-- usually a separate field; avoid duplicating if it is also in properties
			end
		end
	end
	local ilvl = tonumber(itemData.ilvl)
	if ilvl then
		table.insert(rawLines, "Item Level: " .. ilvl)
	elseif itemData.ilvl == nil then
		table.insert(missing, "ilvl")
	end
	local sockets = { }
	if type(itemData.sockets) == "table" and #itemData.sockets > 0 then
		local socketParts = { }
		for _, socket in ipairs(itemData.sockets) do
			local kind = type(socket) == "table" and socket.type or nil
			table.insert(socketParts, kind == "jewel" and "J" or "S")
			table.insert(sockets, type(socket) == "table" and shallowCopy(socket) or { })
		end
		if #socketParts > 0 then table.insert(rawLines, "Sockets: " .. table.concat(socketParts, " ")) end
	end
	local requirements = { }
	for _, requirement in ipairs(type(itemData.requirements) == "table" and itemData.requirements or { }) do
		if type(requirement) == "table" then
			local reqName = requirement.name and escapeMarkup(requirement.name) or ""
			local value = propertyValue(requirement)
			table.insert(requirements, { name = reqName, values = requirement.values, value = value })
			if reqName == "Level" and value then
				table.insert(rawLines, "LevelReq: " .. value)
			elseif reqName == "Class" and value then
				table.insert(rawLines, "Requires Class: " .. value)
			end
		end
	end
	-- Affixes
	local affixes = { }
	local function addAffix(group, line)
		affixes[group] = affixes[group] or { }
		table.insert(affixes[group], line)
	end
	local enchantLines, runeLines, implicitLines, explicitLines = { }, { }, { }, { }
	for _, mod in ipairs(type(itemData.enchantMods) == "table" and itemData.enchantMods or { }) do
		for line in modDescription(mod):gmatch("[^\n]+") do
			local text = flagPrefix(modFlags(mod), { "fractured", "crafted", "desecrated", "mutated" }) .. escapeMarkup(line)
			table.insert(enchantLines, "{enchant}" .. text)
			addAffix("enchant", escapeMarkup(line))
		end
	end
	for _, mod in ipairs(type(itemData.runeMods) == "table" and itemData.runeMods or { }) do
		for line in modDescription(mod):gmatch("[^\n]+") do
			local text = flagPrefix(modFlags(mod), { "fractured", "crafted", "desecrated", "mutated" }) .. escapeMarkup(line)
			table.insert(runeLines, "{rune}" .. text)
			addAffix("rune", escapeMarkup(line))
		end
	end
	local function addModList(list, group, flags)
		for _, mod in ipairs(type(list) == "table" and list or { }) do
			local modFlag = modFlags(mod)
			for line in modDescription(mod):gmatch("[^\n]+") do
				local clean = escapeMarkup(line)
				table.insert(flags, flagPrefix(modFlag, { "fractured", "crafted", "desecrated", "mutated" }) .. clean)
				addAffix(group, clean)
			end
		end
	end
	addModList(itemData.implicitMods, "implicit", implicitLines)
	addModList(itemData.explicitMods, "explicit", explicitLines)
	addModList(itemData.fracturedMods, "fractured", explicitLines)
	addModList(itemData.craftedMods, "crafted", explicitLines)
	addModList(itemData.desecratedMods, "desecrated", explicitLines)
	if not itemData.implicitMods and not itemData.explicitMods and type(itemData.mods) == "table" then
		table.insert(warnings, "item had no explicitMods/implicitMods lists; only mod ids were present and were not converted")
		table.insert(missing, "explicitMods")
	end
	local implicitCount = #enchantLines + #runeLines + #implicitLines
	table.insert(rawLines, "Implicits: " .. implicitCount)
	for _, line in ipairs(enchantLines) do table.insert(rawLines, line) end
	for _, line in ipairs(runeLines) do table.insert(rawLines, line) end
	for _, line in ipairs(implicitLines) do table.insert(rawLines, line) end
	for _, line in ipairs(explicitLines) do table.insert(rawLines, line) end
	if itemData.mirrored then table.insert(rawLines, "Mirrored") end
	if itemData.doubleCorrupted then
		table.insert(rawLines, "Twice Corrupted")
	elseif itemData.corrupted then
		table.insert(rawLines, "Corrupted")
	end
	if itemData.sanctified then table.insert(rawLines, "Sanctified") end
	local flagsOut = {
		corrupted = itemData.corrupted and true or false,
		mirrored = itemData.mirrored and true or false,
		doubleCorrupted = itemData.doubleCorrupted and true or false,
		sanctified = itemData.sanctified and true or false,
		fractured = itemData.fractured and true or false,
		desecrated = itemData.desecrated and true or false,
		mutated = itemData.mutated and true or false,
		identified = itemData.identified ~= false,
	}
	local text = table.concat(rawLines, "\n")
	local parsedItem, parseError = parseItem(text)
	if not parsedItem then
		table.insert(warnings, "PoB couldn't read the converted item text: " .. tostring(parseError or "unknown error"))
	end
	-- Ensure all affix groups exist as arrays for dkjson
	for _, group in ipairs({ "enchant", "rune", "implicit", "explicit", "fractured", "crafted", "desecrated" }) do
		affixes[group] = jsonArray(affixes[group] or { })
	end
	return {
		text = text,
		parsed = parsedItem ~= nil,
		item = parsedItem and Sheet.ItemFields(parsedItem) or nil,
		name = name ~= "" and name or typeLine,
		base = baseType ~= "" and baseType or typeLine,
		rarity = rarity,
		itemLevel = ilvl,
		properties = jsonArray(properties),
		requirements = jsonArray(requirements),
		affixes = affixes,
		sockets = jsonArray(sockets),
		flags = flagsOut,
		warnings = jsonArray(warnings),
		missing = jsonArray(missing),
	}
end

local function formatPrice(price)
	if type(price) ~= "table" then return nil end
	local amount = tonumber(price.amount)
	local currency = price.currency
	if price.known == false or amount == nil or type(currency) ~= "string" or currency == "" then
		return {
			amount = amount,
			currency = currency,
			type = price.type,
			known = false,
		}
	end
	if amount ~= amount or amount == math.huge or amount == -math.huge or amount < 0 then
		return {
			amount = amount,
			currency = currency,
			type = price.type,
			known = false,
			invalid = true,
			reason = "listing price must be a finite non-negative number",
		}
	end
	return {
		amount = amount,
		currency = currency,
		type = price.type,
		known = true,
	}
end

local function listingLinkFor(league, realm, queryId, itemId)
	if not queryId or not itemId then return nil end
	local base = "https://www.pathofexile.com/trade2/search/"
	local path = realm and realm ~= "" and realm ~= "poe2" and realm ~= "pc" and (realm .. "/") or "poe2/"
	return base .. path .. encodeLeague(league or "Standard") .. "/" .. tostring(queryId) .. "/" .. tostring(itemId)
end

local function convertListingEntry(entry, index, request)
	entry = type(entry) == "table" and entry or { }
	local itemData = type(entry.item) == "table" and entry.item or entry
	local listing = type(entry.listing) == "table" and entry.listing or entry
	local warnings = { }
	local rowId = entry.id or itemData.id or listing.id
	local league = request.league or "Standard"
	local queryId = request.queryId or entry.queryId
	local conversion
	if type(entry.text) == "string" or type(entry.raw) == "string" then
		local text = entry.text or entry.raw
		local parsedItem, parseError = parseItem(cleanListingText(text))
		conversion = {
			text = text,
			parsed = parsedItem ~= nil,
			item = parsedItem and Sheet.ItemFields(parsedItem) or nil,
			name = parsedItem and (parsedItem.name or parsedItem.baseName) or text:match("[^\r\n]+") or "item",
			base = parsedItem and parsedItem.baseName or nil,
			rarity = parsedItem and parsedItem.rarity or nil,
			itemLevel = parsedItem and parsedItem.itemLevel or nil,
			properties = jsonArray({ }),
			requirements = jsonArray({ }),
			affixes = { implicit = jsonArray({ }), explicit = jsonArray({ }), enchant = jsonArray({ }), rune = jsonArray({ }), fractured = jsonArray({ }), crafted = jsonArray({ }), desecrated = jsonArray({ }) },
			sockets = jsonArray({ }),
			flags = { },
			warnings = parsedItem ~= nil and jsonArray(warnings) or jsonArray({ tostring(parseError) }),
		}
		if not parsedItem then table.insert(warnings, "PoB couldn't read this listing's item text: " .. tostring(parseError)) end
	else
		conversion = Trade.ListingItem(itemData)
		for _, warning in ipairs(conversion.warnings or { }) do table.insert(warnings, warning) end
	end
	local priceObj = formatPrice(listing.price or entry.price)
	local priceKnown = priceObj ~= nil and priceObj.known == true
	local amount = priceKnown and priceObj.amount or nil
	local currency = priceKnown and priceObj.currency or (priceObj and priceObj.currency)
	local priceProblem = false
	if not priceObj then
		table.insert(warnings, "listing has no price")
		priceProblem = true
	elseif priceObj.known ~= true then
		table.insert(warnings, priceObj.reason or "listing price is missing amount or currency")
		priceProblem = true
	end
	local account = type(listing.account) == "table" and listing.account or { }
	local stash = type(listing.stash) == "table" and listing.stash or nil
	local availability = {
		account = account.name or listing.trader or entry.account,
		indexed = listing.indexed or entry.indexed,
		stash = stash and stash.name or nil,
		stashX = stash and stash.x or nil,
		stashY = stash and stash.y or nil,
		whisper = listing.whisper,
		online = account.online,
	}
	if not availability.indexed then table.insert(warnings, "listing has no indexed time; availability age unknown") end
	local missing = { }
	if type(entry.item) ~= "table" and type(entry.text) ~= "string" and type(entry.raw) ~= "string" then
		table.insert(warnings, "listing has no item object")
		table.insert(missing, "item")
	end
	for _, name in ipairs(conversion.missing or { }) do table.insert(missing, name) end
	if priceProblem then table.insert(missing, "price") end
	local row = {
		index = index,
		id = rowId,
		itemId = rowId,
		queryId = queryId,
		name = conversion.name or (conversion.item and conversion.item.name) or "item",
		base = conversion.base or (conversion.item and conversion.item.base),
		rarity = conversion.rarity,
		itemLevel = conversion.itemLevel,
		text = conversion.text,
		raw = conversion.text,
		parsed = conversion.parsed,
		item = conversion.item or (conversion.parsed and { name = conversion.name, base = conversion.base, rarity = conversion.rarity } or nil),
		price = priceKnown and priceObj or nil,
		priceKnown = priceKnown,
		unpriced = not priceKnown,
		amount = amount,
		currency = currency,
		priceType = priceObj and priceObj.type or nil,
		availability = availability,
		account = availability.account,
		indexed = availability.indexed,
		currencyName = currency,
		listingLink = listingLinkFor(league, request.realm, queryId, rowId),
		properties = conversion.properties or jsonArray({ }),
		requirements = conversion.requirements or jsonArray({ }),
		affixes = conversion.affixes,
		sockets = conversion.sockets or jsonArray({ }),
		flags = conversion.flags or { },
		warnings = jsonArray(warnings),
		missing = jsonArray(missing),
	}
	if conversion.error then row.error = conversion.error end
	return row
end

-- Converts trade API listings (`request.listings`: a fetch response { result = [...] }, an array of fetch entries,
-- or a single entry) to inspectable rows with item text, price/currency, availability, listing link, properties and
-- affixes. Works with or without a build. Returns { rows, warnings }.
function Trade.Listings(build, request)
	request = type(request) == "table" and request or { }
	local entries = request.listings
	if type(entries) == "string" then
		local ok, decoded = pcall(dkjson.decode, entries)
		if not ok or type(decoded) ~= "table" then
			error("listings must be a trade API result (JSON or array of entries)", 0)
		end
		if type(decoded.result) == "table" then
			request = shallowCopy(request)
			request.league = request.league or decoded.league
			request.queryId = request.queryId or decoded.queryId or decoded.id
			entries = decoded.result
		elseif type(decoded.rows) == "table" then
			request = shallowCopy(request)
			request.league = request.league or decoded.league
			request.queryId = request.queryId or decoded.queryId or decoded.id
			entries = decoded.rows
		else
			entries = decoded
		end
	elseif type(entries) == "table" and type(entries.result) == "table" and entries.item == nil then
		request = shallowCopy(request)
		request.league = request.league or entries.league
		request.queryId = request.queryId or entries.queryId or entries.id
		entries = entries.result
	elseif type(entries) == "table" and type(entries.rows) == "table" and entries.item == nil then
		request = shallowCopy(request)
		request.league = request.league or entries.league
		request.queryId = request.queryId or entries.queryId or entries.id
		entries = entries.rows
	end
	if type(entries) ~= "table" or next(entries) == nil then
		error("listings needs trade API entries in request.listings", 0)
	end
	local list = entries
	if entries.item ~= nil or entries.listing ~= nil or entries.text ~= nil or entries.raw ~= nil or entries.typeLine ~= nil then
		list = { entries }
	end
	local rows = { }
	local warnings = { }
	local stopReason = nil
	local processed = 0
	for index, entry in ipairs(list) do
		stopReason = Work.Poll()
		if stopReason then break end
		processed = index
		local ok, row = pcall(convertListingEntry, entry, index, request)
		if ok then
			table.insert(rows, row)
			for _, warning in ipairs(row.warnings or { }) do
				table.insert(warnings, "listing " .. index .. ": " .. warning)
			end
			if row.unpriced then
				table.insert(warnings, "listing " .. index .. " has no known price")
			end
		else
			local failed = {
				index = index,
				error = "couldn't convert listing: " .. tostring(row),
				text = nil,
				parsed = false,
				unpriced = true,
				priceKnown = false,
				warnings = jsonArray({ tostring(row) }),
				missing = jsonArray({ "item" }),
			}
			table.insert(rows, failed)
			table.insert(warnings, "listing " .. index .. ": " .. tostring(row))
		end
	end
	local result = {
		rows = jsonArray(rows),
		warnings = jsonArray(warnings),
		queryId = request.queryId,
		league = request.league,
		coverage = {
			listingsRequested = #list,
			listingsConverted = #rows,
			complete = stopReason == nil,
		},
	}
	if stopReason then
		Work.Mark(result, stopReason, { listingsRequested = #list, listingsConverted = #rows, complete = false })
	end
	return result
end

-- Simulates pasted listings in `request.listings` (text, or a list of strings or { text, price }) in `request.slot`
-- (or the primary slot of the first listing). Returns each listing's stats with it in that slot, the change from the
-- build, whether it fits the slot, its price when one is in the listing, and the constraint check.
-- Constraints are checked per combat/uptime state and aggregated by `constraintAggregation` (all by default,
-- average or any; constraints.aggregation is an alias); each row's `stateConstraints` holds every state's values
-- and failed reasons even when aggregation hides a failure. Objective quantities (`base`, `value`, `delta`) are the
-- weighted average over states (`valueAggregation = "weighted_average"`) or the configured state's value
-- (`valueAggregation = "configured"`), kept separate from constraint satisfaction.
-- Budgets and prices may carry currencies; when they differ only an explicit observed rate in `currencyRates` /
-- `rates` / `conversions` converts them, with provenance on the row. Unknown affordability (`affordability =
-- "unknown"`, `withinBudget = nil`) is distinct from a proven over-budget row (`withinBudget = false`).
function Trade.Simulate(build, request)
	request = type(request) == "table" and request or { }
	local stat = request.stat or "CombinedDPS"
	local constraints = type(request.constraints) == "table" and request.constraints or { }
	local aggregation = Planner.ConstraintAggregation(request)
	local budgetInfo, rates = Planner.ParseBudget(request)
	local baseOutputs, baseWeightsOrReason, baseScenario = miscOutputStates(build, nil)
	if not baseOutputs then
		error("PoB has no calculation of the build yet", 0)
	end
	local baseOutput = Combat.AverageOutputs(baseOutputs, baseWeightsOrReason)
	local baseWeights = baseWeightsOrReason
	local baseValue = statValue(baseOutput, stat)
	local valueAggregation = #baseOutputs > 1 and "weighted_average" or "configured"
	local baseStateConstraints = Planner.StateConstraintRows(baseOutputs, baseOutputs, baseWeights, constraints, nil, { stat })
	local rawList = { }
	local function simulationPrice(entry)
		local rawPrice = entry.price
		if type(rawPrice) == "table" then
			local currency = rawPrice.currency or rawPrice.currencyName or entry.currency or entry.currencyName
			if rawPrice.known == false then
				return nil, currency, false
			end
			local rawAmount = rawPrice.amount
			if rawAmount == nil then rawAmount = rawPrice.value end
			if rawAmount == nil then
				return nil, currency, false
			end
			local info = Planner.NormalizeAmount({ amount = rawAmount, currency = currency, known = true }, entry.currency or entry.currencyName, "listing price")
			return info.amount, info.currency, true
		elseif rawPrice ~= nil then
			local currency = entry.currency or entry.currencyName
			local info = Planner.NormalizeAmount(rawPrice, currency, "listing price")
			if not info.known or info.amount == nil then return nil, info.currency or currency, false end
			return info.amount, info.currency, true
		end
		if entry.amount ~= nil or entry.currency ~= nil or entry.currencyName ~= nil then
			local currency = entry.currency or entry.currencyName
			if entry.known == false or entry.amount == nil then
				return nil, currency, false
			end
			local info = Planner.NormalizeAmount(entry.amount, currency, "listing price")
			if not info.known or info.amount == nil then return nil, info.currency or currency, false end
			return info.amount, info.currency, true
		end
		return nil, entry.currency or entry.currencyName, nil
	end
	local listingSource = request.listings
	if listingSource == nil and type(request.rows) == "table" then
		listingSource = { rows = request.rows }
	end
	if type(listingSource) == "table" then
		if type(listingSource.rows) == "table" then
			listingSource = listingSource.rows
		elseif type(listingSource.result) == "table" and listingSource.item == nil and #listingSource == 0 then
			local converted = Trade.Listings(build, { listings = listingSource, league = request.league, queryId = request.queryId, realm = request.realm })
			listingSource = converted.rows
		elseif #listingSource == 0 and (listingSource.item ~= nil or listingSource.listing ~= nil or type(listingSource.text) == "string" or type(listingSource.raw) == "string") then
			listingSource = { listingSource }
		end
	end
	if type(listingSource) == "string" then
		for _, block in ipairs(splitListings(listingSource)) do
			table.insert(rawList, { text = block })
		end
	elseif type(listingSource) == "table" then
		for _, entry in ipairs(listingSource) do
			if type(entry) == "string" then
				local blocks = splitListings(entry)
				if #blocks == 0 then blocks = { entry } end
				for _, block in ipairs(blocks) do table.insert(rawList, { text = block }) end
			elseif type(entry) == "table" then
				local text = entry.text or entry.raw or ""
				if text == "" and type(entry.item) == "table" then
					local conversion = Trade.ListingItem(entry.item)
					text = conversion.text or ""
				end
				local price, currency, priceKnown = simulationPrice(entry)
				local blocks = splitListings(text)
				if #blocks == 0 then blocks = { text } end
				for blockIndex, block in ipairs(blocks) do
					local rawEntry = { text = block }
					if blockIndex == 1 then
						rawEntry.price = price
						rawEntry.currency = currency
						rawEntry.priceKnown = priceKnown
					end
					table.insert(rawList, rawEntry)
				end
			end
		end
	end
	local slotName = request.slot
	local rows = { }
	local tab = build.itemsTab
	local function annotateAffordability(row, price, currency, priceKnown)
		if budgetInfo == nil then return end
		local budgetSummary = { amount = budgetInfo.amount, currency = budgetInfo.currency }
		if priceKnown ~= true or price == nil then
			row.withinBudget = nil
			row.affordability = "unknown"
			row.affordabilityKnown = false
			row.affordabilityReason = "listing price is unknown"
			row.budgetComparison = {
				status = "unknown",
				known = false,
				reason = "listing price is unknown",
				budget = budgetSummary,
			}
			return
		end
		local comparison = Planner.CompareAmount({ amount = price, currency = currency, known = true }, budgetInfo, rates)
		comparison.price = { amount = price, currency = currency }
		row.budgetComparison = comparison
		row.affordability = comparison.status
		row.affordabilityKnown = comparison.known
		if comparison.known then
			row.withinBudget = comparison.status == "within"
			if comparison.conversion then
				row.priceConversion = comparison.conversion
				row.convertedPrice = comparison.convertedCost
				row.comparablePrice = comparison.comparableAmount
				row.comparableCurrency = comparison.comparableCurrency
			end
		else
			row.withinBudget = nil
			row.affordabilityReason = comparison.reason
		end
	end
	local stopReason = nil
	local listingsEvaluated = 0
	for index, entry in ipairs(rawList) do
		stopReason = Work.Poll()
		if stopReason then break end
		listingsEvaluated = index
		local text = entry.text
		local price, currency, priceKnown = tonumber(entry.price), entry.currency, entry.priceKnown
		if entry.price ~= nil and entry.priceKnown ~= false then
			local info = Planner.NormalizeAmount(entry.price, entry.currency, "listing price")
			price, currency = info.amount, info.currency
		end
		if price == nil and priceKnown ~= false then
			local extractedPrice, extractedCurrency = extractPrice(text)
			if extractedPrice then
				local info = Planner.NormalizeAmount(extractedPrice, extractedCurrency, "listing price")
				price, currency, priceKnown = info.amount, info.currency, true
			end
		end
		local cleaned = cleanListingText(text)
		local item, why = parseItem(cleaned)
		local row = { index = index, price = price, currency = currency }
		if priceKnown == false then
			row.priceKnown = false
			row.unpriced = true
		elseif priceKnown == true then
			row.priceKnown = true
		end
		annotateAffordability(row, price, currency, priceKnown)
		if not item then
			row.error = why or "bad item text"
			row.raw = text
		else
			local fields = Sheet.ItemFields(item)
			row.item = fields
			row.name = item.name or item.title or fields.name or "item"
			row.raw = text
			local slot = slotName and tab.slots[slotName]
			if not slot then
				slot = tab.slots[item:GetPrimarySlot()]
				slotName = slot and slot.slotName or slotName
				row.slot = slotName
			end
			if not slot then
				row.error = "there is no item slot to compare this in"
			else
				local fits = true
				local okFit, result = pcall(tab.IsItemValidForSlot, tab, item, slot.slotName)
				if okFit and result == false then fits = false end
				row.slot = slot.slotName
				row.fits = fits
				local listingOutputs, listingWeightsOrReason = miscOutputStates(build, { repSlotName = slot.slotName, repItem = item })
				if not listingOutputs then
					row.error = "PoB couldn't calculate with this item in " .. slot.slotName
				else
					local listingWeights = listingWeightsOrReason
					local output = Combat.AverageOutputs(listingOutputs, listingWeights)
					local value = statValue(output, stat)
					row.value = value
					row.delta = value - baseValue
					local stateRows = Planner.StateConstraintRows(baseOutputs, listingOutputs, listingWeights, constraints, itemText(item), { stat })
					local averageReasons = Planner.ConstraintCheck(baseOutput, output, constraints, itemText(item))
					local reasons = Planner.AggregateConstraintReasons(stateRows, aggregation, averageReasons)
					row.reasons = jsonArray(reasons)
					row.stateConstraints = stateRows
					row.constraintAggregation = aggregation
					row.valueAggregation = valueAggregation
					row.ok = fits and #reasons == 0
				end
			end
		end
		table.insert(rows, row)
	end
	table.sort(rows, function(a, b)
		local da, db = a.delta or -math.huge, b.delta or -math.huge
		if da ~= db then return da > db end
		return a.index < b.index
	end)
	local result = {
		slot = slotName,
		stat = stat,
		base = baseValue,
		baseAggregation = valueAggregation,
		valueAggregation = valueAggregation,
		budget = budgetInfo and budgetInfo.amount or nil,
		budgetCurrency = budgetInfo and budgetInfo.currency or nil,
		budgetInfo = budgetInfo,
		constraintAggregation = aggregation,
		stateConstraints = baseStateConstraints,
		rows = jsonArray(rows),
		scenario = baseScenario or Combat.Scenario(build),
		coverage = {
			listingsRequested = #rawList,
			listingsEvaluated = listingsEvaluated,
			rows = #rows,
			complete = stopReason == nil,
		},
	}
	if #rates > 0 then result.currencyRates = jsonArray(rates) end
	if stopReason then
		Work.Mark(result, stopReason, { listingsRequested = #rawList, listingsEvaluated = listingsEvaluated, rows = #rows, complete = false })
	end
	return result
end


return Trade
