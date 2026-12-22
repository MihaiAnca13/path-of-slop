-- Path of Building (fork)
--
-- Module: Engine / Planner
-- Ranked upgrades for a budget under constraints, and an ordered route from the open build to a saved setup.
-- Upgrades use PoB's own misc calculator: each candidate is calculated as a replacement in a slot or a path of
-- passive nodes, then checked against the resistance, block, life and playstyle limits. Nothing changes the build.
--
local m_floor = math.floor
local t_insert = table.insert
local t_sort = table.sort

local Parts = LoadModule("Ext/Engine/Parts")
local Setups = LoadModule("Ext/Engine/Setups")
local Combat = LoadModule("Ext/Engine/Combat")
local Work = LoadModule("Ext/Engine/Work")

local Planner = { }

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

local function statValue(output, stat)
	if type(output) ~= "table" then
		return 0
	end
	if stat == "FullDPS" then
		local value = tonumber(output.FullDPS)
		if value and value ~= 0 then return value end
	end
	if stat == "CombinedDPS" or stat == "TotalDPS" or stat == "FullDPS" then
		local value = tonumber(output[stat]) or 0
		if value == 0 and type(output.Minion) == "table" and tonumber(output.Minion.CombinedDPS) then
			value = tonumber(output.Minion.CombinedDPS) or 0
		end
		return value
	end
	return tonumber(output[stat]) or 0
end

local function itemName(item)
	return item and (item.name or item.title or item.baseName or "item") or "?"
end

local function describeRaw(raw)
	if type(raw) ~= "string" then return nil end
	local ok, item = pcall(function() return new("Item"):Item(raw) end)
	if ok and item then
		return item.name or item.title or item.baseName or "item"
	end
	return raw:match("^[^\n]*\n([^\n]+)") or "item"
end

local function constraintCheck(baseOutput, newOutput, constraints, text)
	local reasons = { }
	if type(constraints) ~= "table" then
		return reasons
	end
	-- Resistances: keep every one at least as high, and/or at its cap
	for _, element in ipairs({ "Fire", "Cold", "Lightning", "Chaos" }) do
		if not (element == "Chaos" and newOutput.ChaosInoculation) then
			local base = tonumber(baseOutput[element .. "Resist"]) or 0
			local now = tonumber(newOutput[element .. "Resist"]) or 0
			if constraints.keepResistances and now + 0.5 < base then
				t_insert(reasons, ("loses %d%% %s resistance"):format(math.floor(base - now + 0.5), element))
			end
			if constraints.cappedResistances then
				local missing = tonumber(newOutput["Missing" .. element .. "Resist"]) or 0
				if missing > 0.5 then
					t_insert(reasons, ("%s resistance is %d%% below cap"):format(element, math.floor(missing + 0.5)))
				end
			end
		end
	end
	if constraints.keepBlock then
		for _, name in ipairs({ "BlockChance", "SpellBlockChance" }) do
			local base = tonumber(baseOutput[name]) or 0
			local now = tonumber(newOutput[name]) or 0
			if now + 0.5 < base then
				t_insert(reasons, ("loses %d%% %s"):format(math.floor(base - now + 0.5), name == "BlockChance" and "block" or "spell block"))
			end
		end
	end
	if constraints.keepLife then
		local base = tonumber(baseOutput.Life) or 0
		local now = tonumber(newOutput.Life) or 0
		if now + 0.5 < base then
			t_insert(reasons, ("loses %d life"):format(math.floor(base - now + 0.5)))
		end
	end
	if constraints.keepEHP then
		local base = tonumber(baseOutput.TotalEHP) or 0
		local now = tonumber(newOutput.TotalEHP) or 0
		if now + 0.5 < base then
			t_insert(reasons, ("loses %d effective hit pool"):format(math.floor(base - now + 0.5)))
		end
	end
	if constraints.minLife and (tonumber(newOutput.Life) or 0) < constraints.minLife then
		t_insert(reasons, ("life falls below %d"):format(constraints.minLife))
	end
	if constraints.minBlock and (tonumber(newOutput.BlockChance) or 0) < constraints.minBlock then
		t_insert(reasons, ("block falls below %d%%"):format(constraints.minBlock))
	end
	if constraints.keepAttributes then
		for _, attr in ipairs({ "Str", "Dex", "Int" }) do
			local base = tonumber(baseOutput[attr]) or 0
			local now = tonumber(newOutput[attr]) or 0
			if now + 0.5 < base then
				t_insert(reasons, ("loses %d %s"):format(math.floor(base - now + 0.5), attr))
			end
		end
	end
	if constraints.simplePlaystyle and text then
		local lower = tostring(text):lower()
		for _, phrase in ipairs({ "trigger", "on hit", "on kill", "when you", "whenever", "chance to", "recently", "if you've", "while you have" }) do
			if lower:find(phrase, 1, true) then
				t_insert(reasons, "needs a trigger or temporary condition")
				break
			end
		end
	end
	return reasons
end

Planner.ConstraintCheck = constraintCheck

local STATE_VALUE_NAMES = {
	"Life", "TotalEHP", "FireResist", "ColdResist", "LightningResist", "ChaosResist",
	"MissingFireResist", "MissingColdResist", "MissingLightningResist", "MissingChaosResist",
	"BlockChance", "SpellBlockChance", "Str", "Dex", "Int",
}

local function finiteNumber(value)
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function stateValues(output, extraNames)
	local values = { }
	if type(output) ~= "table" then
		return values
	end
	local names = STATE_VALUE_NAMES
	if type(extraNames) == "table" and #extraNames > 0 then
		names = { }
		for _, name in ipairs(STATE_VALUE_NAMES) do
			names[#names + 1] = name
		end
		for _, name in ipairs(extraNames) do
			if type(name) == "string" then names[#names + 1] = name end
		end
	end
	for _, name in ipairs(names) do
		local value = tonumber(output[name])
		if finiteNumber(value) then
			values[name] = value
		end
	end
	return values
end

local function stateConstraintRows(baseOutputs, outputs, weights, constraints, text, extraNames)
	local rows = { }
	for index, output in ipairs(outputs or { }) do
		local base = baseOutputs and baseOutputs[index] or output
		local reasons = constraintCheck(base, output, constraints, text)
		rows[index] = {
			index = index,
			weight = weights and weights[index] or 1,
			pass = #reasons == 0,
			reasons = jsonArray(reasons),
			values = stateValues(output, extraNames),
		}
	end
	return jsonArray(rows)
end

local function aggregateConstraintReasons(stateRows, aggregation, averageReasons)
	if aggregation == "average" then
		return averageReasons or { }
	end
	local passCount = 0
	for _, state in ipairs(stateRows) do
		if state.pass then
			passCount = passCount + 1
		end
	end
	if aggregation == "any" and passCount > 0 then
		return { }
	end
	if aggregation == "all" and passCount == #stateRows then
		return { }
	end
	local reasons = { }
	local multi = #stateRows > 1
	for _, state in ipairs(stateRows) do
		if not state.pass then
			for _, reason in ipairs(state.reasons) do
				t_insert(reasons, multi and ("state %d: %s"):format(state.index, reason) or reason)
			end
		end
	end
	return reasons
end

local function constraintAggregationOf(request)
	local value = request.constraintAggregation
	if value == nil and type(request.constraints) == "table" then
		value = request.constraints.aggregation
	end
	if value == nil then
		return "all"
	end
	if value ~= "all" and value ~= "average" and value ~= "any" then
		error("constraintAggregation is 'all', 'average' or 'any', not '" .. tostring(value) .. "'", 0)
	end
	return value
end

Planner.StateConstraintRows = stateConstraintRows
Planner.AggregateConstraintReasons = aggregateConstraintReasons
Planner.ConstraintAggregation = constraintAggregationOf
Planner.StateValues = stateValues

-- --- prices, budgets and observed currency conversions -----------------------------------------------
-- Costs and prices may be numbers (an unspecified currency, kept compatible with a numbered budget as before)
-- or { amount, currency } objects. An observed rate is { from, to, rate, observedAt?, source?, depth? }; a rate is
-- only ever used for conversion when both units are explicit and differ, and the provenance travels with the result.

local function trimCurrency(value)
	if type(value) ~= "string" then return nil end
	local text = value:gsub("^%s+", ""):gsub("%s+$", "")
	if text == "" then return nil end
	return text
end

local function sameCurrency(a, b)
	if a == nil or b == nil then return false end
	return tostring(a):lower() == tostring(b):lower()
end

local function parseObservedTime(value)
	if type(value) == "number" then
		if finiteNumber(value) then return value, nil end
		return nil, tostring(value)
	elseif type(value) == "string" then
		local number = tonumber(value)
		if finiteNumber(number) then return number, nil end
		return nil, value
	end
	return nil, nil
end

local function addObservedRate(out, from, to, rateRaw, entry, defaults)
	from, to = trimCurrency(from), trimCurrency(to)
	if not from or not to or sameCurrency(from, to) then return end
	local rate = tonumber(rateRaw)
	if not finiteNumber(rate) or rate <= 0 then
		error(("currency rate from %s to %s must be a finite positive number, not '%s'"):format(from, to, tostring(rateRaw)), 0)
	end
	local timeValue = type(entry) == "table" and (entry.observedAt or entry.timestamp or entry.updatedAt or entry.updated_at or entry.time) or nil
	if timeValue == nil then timeValue = defaults.observedAt end
	local observedAt, observedAtText = parseObservedTime(timeValue)
	if observedAtText == nil then
		if type(entry) == "table" and entry.observedAtText ~= nil then
			observedAtText = tostring(entry.observedAtText)
		elseif observedAt == nil then
			observedAtText = defaults.observedAtText
		end
	end
	local source = type(entry) == "table" and entry.source or nil
	source = source or defaults.source
	local depth = type(entry) == "table" and tonumber(entry.depth) or nil
	depth = depth or defaults.depth
	t_insert(out, {
		from = from,
		to = to,
		rate = rate,
		observedAt = observedAt,
		observedAtText = observedAtText,
		source = source and tostring(source) or nil,
		depth = depth,
	})
end

local function parseRateSource(source, defaults, out)
	if type(source) ~= "table" then return end
	local inner = source.rates or source.conversions or source.currencyRates
	if inner ~= nil and type(inner) == "table" then
		local defaultsChild = {
			base = trimCurrency(source.base or source.baseCurrency) or defaults.base,
			source = source.source or defaults.source,
			observedAt = source.observedAt or source.timestamp or source.updatedAt or defaults.observedAt,
			depth = tonumber(source.depth) or defaults.depth,
		}
		parseRateSource(inner, defaultsChild, out)
		return
	end
	if #source > 0 then
		for _, entry in ipairs(source) do
			if type(entry) == "table" then
				local from = trimCurrency(entry.from or entry.fromCurrency)
				local to = trimCurrency(entry.to or entry.toCurrency)
				if type(entry.pair) == "string" then
					local a, b = entry.pair:match("^%s*([^:/]+)%s*[:/]%s*([^:/]+)%s*$")
					from = from or trimCurrency(a)
					to = to or trimCurrency(b)
				end
				local rateRaw = entry.rate
				if rateRaw == nil then rateRaw = entry.value end
				if rateRaw == nil then rateRaw = entry.amount end
				if from and to and rateRaw ~= nil then
					addObservedRate(out, from, to, rateRaw, entry, defaults)
				elseif rateRaw ~= nil then
					error("currency rate needs explicit from and to currencies", 0)
				end
			end
		end
		return
	end
	if source.from ~= nil and source.to ~= nil and (source.rate ~= nil or source.value ~= nil) then
		addObservedRate(out, source.from, source.to, source.rate ~= nil and source.rate or source.value, source, defaults)
		return
	end
	local keys = { }
	for key in pairs(source) do
		if type(key) == "string" then t_insert(keys, key) end
	end
	t_sort(keys)
	for _, key in ipairs(keys) do
		if key ~= "source" and key ~= "timestamp" and key ~= "observedAt" and key ~= "updatedAt"
			and key ~= "base" and key ~= "baseCurrency" and key ~= "league" and key ~= "depth" and key ~= "currency" then
			local entry = source[key]
			local from, to = key:match("^([^:]+):(.+)$")
			local rateRaw, entryTable
			if from and to then
				if type(entry) == "table" then
					entryTable = entry
					rateRaw = entry.rate
					if rateRaw == nil then rateRaw = entry.value end
				else
					rateRaw = entry
				end
			else
				from = key
				if type(entry) == "table" then
					entryTable = entry
					to = trimCurrency(entry.to or entry.currency or entry.toCurrency) or defaults.base
					rateRaw = entry.rate
					if rateRaw == nil then rateRaw = entry.value end
					if rateRaw == nil then rateRaw = entry.amount end
				else
					to = defaults.base
					rateRaw = entry
				end
			end
			if from and to and rateRaw ~= nil then
				addObservedRate(out, from, to, rateRaw, entryTable, defaults)
			end
		end
	end
end

local function normalizeRates(request, defaultTargetCurrency)
	local rates = { }
	local source = request or { }
	local defaults = {
		base = trimCurrency(source.baseCurrency or source.base) or trimCurrency(defaultTargetCurrency),
		source = source.priceSource or source.marketSource or source.source or "pasted",
		observedAt = source.observedAt or source.timestamp or source.updatedAt,
		observedAtText = nil,
		depth = tonumber(source.depth),
	}
	if defaults.observedAt ~= nil then
		defaults.observedAt, defaults.observedAtText = parseObservedTime(defaults.observedAt)
	end
	for _, field in ipairs({ "currencyRates", "rates", "conversions", "observedRates" }) do
		if source[field] ~= nil then
			parseRateSource(source[field], defaults, rates)
		end
	end
	local unique = { }
	for _, rate in ipairs(rates) do
		local duplicate = false
		for _, seen in ipairs(unique) do
			if sameCurrency(seen.from, rate.from) and sameCurrency(seen.to, rate.to)
				and seen.rate == rate.rate and seen.observedAt == rate.observedAt
				and seen.source == rate.source and seen.depth == rate.depth then
				duplicate = true
				break
			end
		end
		if not duplicate then t_insert(unique, rate) end
	end
	return unique
end

local function findObservedRate(rates, from, to)
	if not from or not to or sameCurrency(from, to) then return nil end
	local best, inverted
	for _, rate in ipairs(rates or { }) do
		local isInverted
		if sameCurrency(rate.from, from) and sameCurrency(rate.to, to) then
			isInverted = false
		elseif sameCurrency(rate.from, to) and sameCurrency(rate.to, from) then
			isInverted = true
		end
		if isInverted ~= nil then
			if best == nil or (rate.observedAt or 0) > (best.observedAt or 0) then
				best = rate
				inverted = isInverted
			end
		end
	end
	return best, inverted
end

local function convertAmount(amount, fromCurrency, toCurrency, rates)
	if not finiteNumber(amount) then
		error("amount to convert must be a finite number", 0)
	end
	local from = trimCurrency(fromCurrency)
	local to = trimCurrency(toCurrency)
	if not from or not to or sameCurrency(from, to) then
		return amount, nil, nil
	end
	local rate, inverted = findObservedRate(rates, from, to)
	if not rate then
		return nil, nil, ("no observed conversion rate from %s to %s"):format(from, to)
	end
	local effectiveRate = inverted and (1 / rate.rate) or rate.rate
	local converted = amount * effectiveRate
	if not finiteNumber(converted) then
		return nil, nil, ("currency conversion from %s to %s isn't finite"):format(from, to)
	end
	local conversion = {
		from = from,
		to = to,
		amount = converted,
		rate = effectiveRate,
		inverted = inverted and true or false,
		observedRate = {
			from = rate.from,
			to = rate.to,
			rate = rate.rate,
			observedAt = rate.observedAt,
			observedAtText = rate.observedAtText,
			source = rate.source,
			depth = rate.depth,
		},
	}
	return converted, conversion, nil
end

local function normalizeAmount(value, defaultCurrency, label)
	label = label or "amount"
	local fallback = trimCurrency(defaultCurrency)
	if value == nil then
		return { amount = nil, currency = fallback, known = false }
	end
	if type(value) == "table" then
		local currency = trimCurrency(value.currency or value.currencyName or value.option) or fallback
		if value.known == false then
			return { amount = nil, currency = currency, known = false }
		end
		local raw = value.amount
		if raw == nil then raw = value.value end
		if raw == nil then
			return { amount = nil, currency = currency, known = false }
		end
		local amount = tonumber(raw)
		if not finiteNumber(amount) or amount < 0 then
			error(("%s must be a finite non-negative number, not '%s'"):format(label, tostring(raw)), 0)
		end
		return { amount = amount, currency = currency, known = true }
	end
	local amount = tonumber(value)
	if not finiteNumber(amount) or amount < 0 then
		error(("%s must be a finite non-negative number, not '%s'"):format(label, tostring(value)), 0)
	end
	return { amount = amount, currency = fallback, known = true }
end

local function parseBudget(request)
	local source = type(request) == "table" and request or { }
	local fallbackCurrency = trimCurrency(source.budgetCurrency) or trimCurrency(source.currency)
	local budgetInfo
	if source.budget ~= nil then
		local info = normalizeAmount(source.budget, fallbackCurrency, "budget")
		if not info.known or info.amount == nil then
			error("budget must be a non-negative number, not '" .. tostring(source.budget) .. "'", 0)
		end
		budgetInfo = { amount = info.amount, currency = info.currency }
	end
	local targetCurrency = budgetInfo and budgetInfo.currency
		or trimCurrency(source.pricingCurrency or source.costCurrency or source.currency or source.baseCurrency)
	local rates = normalizeRates(source, targetCurrency)
	return budgetInfo, rates
end

local function compareAmount(costInfo, budgetInfo, rates)
	local comparison = {
		status = "unknown",
		known = false,
		budget = { amount = budgetInfo.amount, currency = budgetInfo.currency },
	}
	if costInfo == nil or costInfo.known ~= true or costInfo.amount == nil then
		comparison.reason = "cost is unknown"
		return comparison
	end
	comparison.cost = { amount = costInfo.amount, currency = costInfo.currency }
	local converted, conversion, reason = convertAmount(costInfo.amount, costInfo.currency, budgetInfo.currency, rates)
	if converted == nil then
		comparison.reason = reason or "cost can't be converted to the budget currency"
		comparison.conversionUnavailable = true
		return comparison
	end
	comparison.known = true
	if conversion then
		comparison.conversion = conversion
		comparison.convertedCost = { amount = converted, currency = budgetInfo.currency }
		comparison.comparableAmount = converted
		comparison.comparableCurrency = budgetInfo.currency
	else
		comparison.comparableAmount = costInfo.amount
		comparison.comparableCurrency = costInfo.currency or budgetInfo.currency
	end
	comparison.status = comparison.comparableAmount <= budgetInfo.amount and "within" or "over"
	return comparison
end

Planner.NormalizeAmount = normalizeAmount
Planner.NormalizeRates = normalizeRates
Planner.ParseBudget = parseBudget
Planner.ConvertAmount = convertAmount
Planner.CompareAmount = compareAmount
Planner.SameCurrency = sameCurrency

local function refKey(ref)
	if type(ref) ~= "table" then return nil end
	if ref.id ~= nil then return "id:" .. tostring(ref.id) end
	if ref.db and ref.name then return ref.db .. ":" .. tostring(ref.name) end
	if ref.raw then return "raw:" .. tostring(ref.raw) end
	return nil
end

local function cleanItem(build, ref)
	if type(ref) ~= "table" then return nil end
	if ref.id ~= nil then
		return build.itemsTab.items[tonumber(ref.id)]
	elseif ref.db and ref.name then
		pcall(function() LoadModule("Ext/Engine/Items").Catalog(build, ref.db) end)
		local db = ref.db == "unique" and main.uniqueDB or main.rareDB
		return db and db.list and db.list[ref.name]
	elseif type(ref.raw) == "string" then
		local ok, item = pcall(function() return new("Item"):Item(ref.raw) end)
		if ok and item and item.base then return item end
	end
end

local function itemText(item)
	local parts = { item.name or "", item.baseName or "" }
	for _, listName in ipairs({ "implicitModLines", "explicitModLines", "runeModLines", "enchantModLines" }) do
		for _, line in ipairs(item[listName] or { }) do
			t_insert(parts, line.line)
		end
	end
	return table.concat(parts, "\n")
end

local function priceFor(request, item, key)
	local prices = request.prices
	if type(prices) ~= "table" then
		return normalizeAmount(nil, request.currency, "price")
	end
	local keys = { key, item.name, item.title }
	if item.id ~= nil then t_insert(keys, tostring(item.id)) end
	for _, name in ipairs(keys) do
		if name ~= nil and name ~= "" and prices[name] ~= nil then
			return normalizeAmount(prices[name], request.currency, "price for " .. tostring(item.name or name))
		end
	end
	return normalizeAmount(nil, request.currency, "price")
end

local function slotsFor(build, item, requested)
	local tab = build.itemsTab
	tab:UpdateSockets()
	local slots = { }
	if requested then
		if tab.slots[requested] then t_insert(slots, tab.slots[requested]) end
		return slots
	end
	for _, slot in ipairs(tab.orderedSlots) do
		if not slot.inactive and (slot.weaponSet or slot:shown()) then
			local ok, can = pcall(slot.CanReceiveDrag, slot, "Item", item)
			if ok and can then
				t_insert(slots, slot)
				-- Two ring slots give the same candidate; one is enough
				if #slots >= 3 then break end
			end
		end
	end
	if #slots == 0 then
		local ok, name = pcall(tab.GetComparisonSlotNameForItem, tab, item)
		if ok and name and tab.slots[name] then
			t_insert(slots, tab.slots[name])
		end
	end
	return slots
end

local function makeRow(kind, name, benefit, costInfo, extra)
	local known = costInfo ~= nil and costInfo.known == true and costInfo.amount ~= nil
	local cost = known and costInfo.amount or 0
	local row = {
		kind = kind,
		name = name,
		benefit = benefit,
		cost = cost,
		costKnown = known,
	}
	if known then
		row.costCurrency = costInfo.currency
		if cost > 0 then
			row.ratio = benefit / cost
		else
			row.ratio = benefit
		end
	end
	for key, value in pairs(extra or { }) do row[key] = value end
	return row
end

local function finishRows(rows, request, budgetInfo, rates, valueAggregation)
	for _, row in ipairs(rows) do
		if valueAggregation then row.valueAggregation = valueAggregation end
		row.eligible = #(row.reasons or { }) == 0
		if budgetInfo ~= nil then
			local costInfo = {
				amount = row.costKnown and row.cost or nil,
				currency = row.costCurrency,
				known = row.costKnown,
			}
			local comparison = compareAmount(costInfo, budgetInfo, rates)
			row.budgetComparison = comparison
			row.affordability = comparison.status
			row.affordabilityKnown = comparison.known
			row.withinBudget = nil
			if comparison.known then
				row.withinBudget = comparison.status == "within"
				row.comparableCost = comparison.comparableAmount
				if comparison.comparableCurrency then row.comparableCurrency = comparison.comparableCurrency end
				if comparison.convertedCost then
					row.convertedCost = comparison.convertedCost
					row.costConversion = comparison.conversion
				end
				if row.costKnown and comparison.comparableAmount then
					if comparison.comparableAmount > 0 then
						row.ratio = row.benefit / comparison.comparableAmount
					else
						row.ratio = row.benefit
					end
				end
				if not row.withinBudget then
					row.eligible = false
					row.reasons = row.reasons or { }
					local costText = tostring(row.cost)
					if row.costCurrency then costText = costText .. " " .. row.costCurrency end
					local budgetText = tostring(budgetInfo.amount)
					if budgetInfo.currency then budgetText = budgetText .. " " .. budgetInfo.currency end
					t_insert(row.reasons, ("costs %s, over the %s budget"):format(costText, budgetText))
				end
			else
				-- Unknown affordability stays unknown: not a proven over-budget failure.
				if row.costKnown and row.costCurrency and budgetInfo.currency
					and not sameCurrency(row.costCurrency, budgetInfo.currency) and row.costCurrency ~= "" then
					row.costComparable = false
					row.ratio = nil
				end
			end
		end
	end
	-- Without a currency to convert to, rankings must not compare benefit-per-cost ratios across different units.
	local budgetCurrency = budgetInfo and budgetInfo.currency or nil
	if budgetCurrency == nil then
		local currencies = { }
		for _, row in ipairs(rows) do
			if row.costKnown and row.costCurrency and row.costCurrency ~= "" then
				currencies[tostring(row.costCurrency):lower()] = true
			end
		end
		local distinct = 0
		for _ in pairs(currencies) do distinct = distinct + 1 end
		if distinct > 1 then
			for _, row in ipairs(rows) do
				if row.costKnown and row.costCurrency and row.costCurrency ~= "" then
					row.costComparable = false
					row.ratio = nil
				end
			end
		end
	end
	t_sort(rows, function(a, b)
		if a.eligible ~= b.eligible then return a.eligible end
		if a.costKnown ~= b.costKnown then return a.costKnown end
		if a.costKnown then
			local ratioA = a.ratio or -math.huge
			local ratioB = b.ratio or -math.huge
			if ratioA ~= ratioB then return ratioA > ratioB end
		end
		if a.benefit ~= b.benefit then return a.benefit > b.benefit end
		return tostring(a.name) < tostring(b.name)
	end)
	local limit = tonumber(request.limit) or 30
	if limit > 0 and #rows > limit then
		local kept = { }
		for index = 1, limit do kept[index] = rows[index] end
		rows = kept
	end
	return jsonArray(rows)
end

-- Rank changes by benefit and cost while respecting the given limits. `request`:
--   stat (default CombinedDPS), budget? (number or { amount, currency }), constraints?, prices? (map of number or
--   { amount, currency }), maxPoints?, limit?, currencyRates? / rates? / conversions? (observed conversion rates)
--   includeNodes (default true), includeItems (default true), includeGems (default false)
--   items? = { itemRef... }, slot? for those items
--   candidates? = { { kind = "node", id, cost? } | { kind = "item", item = ref, slot?, cost? } | ... }
--   candidates are ranked together with the automatic ones unless candidatesOnly = true
function Planner.Upgrades(build, request)
	request = type(request) == "table" and request or { }
	local stat = request.stat or "CombinedDPS"
	local constraints = request.constraints or { }
	local aggregation = constraintAggregationOf(request)
	local budgetInfo, rates = parseBudget(request)
	local budget = budgetInfo and budgetInfo.amount or nil
	local profile = Combat.Get(build)
	local scenario
	local function calcStates(changes)
		local outputs, weights, usedScenario = Combat.OutputStates(build, profile, function()
			local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
			if not calcFunc then
				error("PoB has no calculation of the build yet", 0)
			end
			if changes == nil then
				return calcBase or build.calcsTab.mainOutput
			end
			return calcFunc(changes)
		end)
		scenario = scenario or usedScenario
		return {
			outputs = outputs,
			weights = weights,
			average = Combat.AverageOutputs(outputs, weights),
		}
	end
	local baseStates = calcStates(nil)
	local baseOutput = baseStates.average
	local baseValue = statValue(baseOutput, stat)
	local valueAggregation = #baseStates.outputs > 1 and "weighted_average" or "configured"
	local baseStateConstraints = stateConstraintRows(baseStates.outputs, baseStates.outputs, baseStates.weights, constraints, nil, { stat })
	local rows = { }
	local stopReason = nil
	local evaluatedCandidates = 0
	local NodePower = LoadModule("Ext/Engine/NodePower")

	local function nodeCandidate(id, costRaw, explicit)
		if stopReason then return end
		stopReason = Work.Poll()
		if stopReason then return end
		local costInfo
		if costRaw ~= nil then
			costInfo = normalizeAmount(costRaw, request.currency, "node cost")
		else
			costInfo = { amount = 0, currency = trimCurrency(request.currency), known = true }
		end
		local node = build.spec.nodes[tonumber(id)]
		if not node or node.alloc then return end
		local path = node.path
		if not path or #path == 0 then return end
		local pathNodes = { }
		for _, pathNode in ipairs(path) do pathNodes[pathNode] = true end
		local points = #path
		if request.maxPoints and points > request.maxPoints then return end
		stopReason = Work.Poll()
		if stopReason then return end
		evaluatedCandidates = evaluatedCandidates + 1
		local states = calcStates({ addNodes = pathNodes })
		local output = states.average
		local value = statValue(output, stat)
		local benefit = value - baseValue
		if benefit <= 0 then return end
		local text = table.concat(node.sd or { }, "\n")
		local stateRows = stateConstraintRows(baseStates.outputs, states.outputs, states.weights, constraints, text, { stat })
		local averageReasons = constraintCheck(baseOutput, output, constraints, text)
		local reasons = aggregateConstraintReasons(stateRows, aggregation, averageReasons)
		local row = makeRow("node", node.dn or ("Node " .. id), benefit, costInfo, {
			id = node.id,
			points = points,
			value = value,
			baseValue = baseValue,
			constraintAggregation = aggregation,
			reasons = jsonArray(reasons),
			stateConstraints = stateRows,
			detail = table.concat(node.sd or { }, "; "),
		})
		t_insert(rows, row)
	end

	local function itemCandidate(ref, slotName, costRaw, explicit)
		if stopReason then return end
		stopReason = Work.Poll()
		if stopReason then return end
		local fallbackCurrency = (type(ref) == "table" and (ref.currency or ref.currencyName)) or request.currency
		local costInfo
		if costRaw ~= nil then
			costInfo = normalizeAmount(costRaw, fallbackCurrency, "item cost")
		elseif type(ref) == "table" and ref.cost ~= nil then
			costInfo = normalizeAmount(ref.cost, fallbackCurrency, "item cost")
		end
		local item = cleanItem(build, ref)
		if not item then return end
		local text = itemText(item)
		local slots = explicit and slotName and { build.itemsTab.slots[slotName] } or slotsFor(build, item, slotName)
		local key = refKey(ref) or item.name or ""
		if costInfo == nil then costInfo = priceFor(request, item, key) end
		local best
		for _, slot in ipairs(slots) do
			if stopReason then break end
			if slot then
				stopReason = Work.Poll()
				if stopReason then break end
				evaluatedCandidates = evaluatedCandidates + 1
				local ok, states = pcall(calcStates, { repSlotName = slot.slotName, repItem = item })
				if ok and states then
					local output = states.average
					local value = statValue(output, stat)
					local benefit = value - baseValue
					if benefit > 0 then
						local stateRows = stateConstraintRows(baseStates.outputs, states.outputs, states.weights, constraints, text, { stat })
						local averageReasons = constraintCheck(baseOutput, output, constraints, text)
						local reasons = aggregateConstraintReasons(stateRows, aggregation, averageReasons)
						local eligible = #reasons == 0
						local row = makeRow("item", item.name or item.title or "item", benefit, costInfo, {
							slot = slot.slotName,
							ref = ref,
							itemId = ref and ref.id,
							value = value,
							baseValue = baseValue,
							eligible = eligible,
							constraintAggregation = aggregation,
							reasons = jsonArray(reasons),
							stateConstraints = stateRows,
							detail = item.type or item.baseName or "",
						})
						if not best
							or (eligible and not best.eligible)
							or (eligible == best.eligible and row.benefit > best.benefit) then
							best = row
						end
					end
				end
			end
		end
		if best then t_insert(rows, best) end
	end

	-- Explicit candidates are always ranked, together with the automatic ones unless candidatesOnly
	if type(request.candidates) == "table" then
		for _, candidate in ipairs(request.candidates) do
			if stopReason then break end
			stopReason = Work.Poll()
			if stopReason then break end
			if type(candidate) == "table" then
				local kind = candidate.kind
				local cost = candidate.cost
				if kind == "node" or candidate.id and not kind then
					nodeCandidate(candidate.id, cost, true)
				elseif kind == "item" or candidate.item then
					itemCandidate(candidate.item or { id = candidate.id, raw = candidate.raw, db = candidate.db, name = candidate.name }, candidate.slot, cost, true)
				end
			end
		end
	end
	if request.candidatesOnly ~= true then
		if request.includeNodes ~= false then
			local power = NodePower.RunAll(build, { stat = stat })
			local candidates = { }
			for _, entry in ipairs(power.nodes or { }) do
				if not entry.alloc and entry.distance and entry.distance < 1000 and entry.distance >= 1 then
					local score = entry.pathPower or entry.singleStat or entry.offence
					if score and score > 0 then
						t_insert(candidates, { id = entry.id, score = score, distance = entry.distance })
					end
				end
			end
			t_sort(candidates, function(a, b)
				local pa, pb = a.score / math.max(1, a.distance), b.score / math.max(1, b.distance)
				if pa ~= pb then return pa > pb end
				return a.id < b.id
			end)
			local limit = math.min(#candidates, tonumber(request.nodeLimit) or 25)
			for index = 1, limit do
				if stopReason then break end
				nodeCandidate(candidates[index].id, nil, false)
			end
		end
		if request.includeItems ~= false then
			-- Items of the build not equipped, then any items the request names
			local equipped = { }
			for _, slot in ipairs(build.itemsTab.orderedSlots) do
				local item = build.itemsTab.items[slot.selItemId]
				if item then equipped[item.id] = true end
			end
			local seen = { }
			for _, id in ipairs(build.itemsTab.itemOrderList) do
				if stopReason then break end
				stopReason = Work.Poll()
				if stopReason then break end
				local item = build.itemsTab.items[id]
				if item and not equipped[id] then
					local key = item:BuildRaw()
					if not seen[key] then
						seen[key] = true
						itemCandidate({ id = id }, nil, nil, true)
					end
				end
			end
			for _, ref in ipairs(request.items or { }) do
				if stopReason then break end
				itemCandidate(ref, request.slot, nil, true)
			end
		end
		if request.includeGems then
			local Gems = LoadModule("Ext/Engine/Gems")
			for groupIndex, group in ipairs(build.skillsTab.socketGroupList) do
				if stopReason then break end
				if groupIndex == build.mainSocketGroup then
					for slot = 1, #group.gemList + 1 do
						if stopReason then break end
						stopReason = Work.Poll()
						if stopReason then break end
						local ok, candidates = pcall(Gems.Candidates, build, { group = groupIndex, slot = slot })
						if ok and candidates then
							local ok2, result = pcall(Gems.Run, build, { group = groupIndex, slot = slot, kind = candidates.kind, ids = candidates.ids, stat = stat })
							if ok2 and result then
								local shown = 0
								for _, gemRow in ipairs(result.rows) do
									if gemRow.usable and gemRow.value and gemRow.value > (result.base or 0) then
										local gemData = build.data.gems[gemRow.id]
										local benefit = gemRow.value - (result.base or 0)
										local rawPrice
										if type(request.prices) == "table" then
											rawPrice = request.prices[gemRow.id]
											if rawPrice == nil and gemData then rawPrice = request.prices[gemData.name] end
										end
										local priceInfo
										if rawPrice ~= nil then
											priceInfo = normalizeAmount(rawPrice, request.currency, "price for " .. tostring(gemData and gemData.name or gemRow.id))
										else
											priceInfo = { amount = nil, currency = trimCurrency(request.currency), known = false }
										end
										local stateRows = stateConstraintRows(baseStates.outputs, baseStates.outputs, baseStates.weights, constraints, gemData.name, { stat })
										local averageReasons = constraintCheck(baseOutput, baseOutput, constraints, gemData.name)
										local reasons = aggregateConstraintReasons(stateRows, aggregation, averageReasons)
										local warnings = { }
										if constraints.keepResistances or constraints.keepBlock or constraints.keepLife or constraints.keepEHP
											or constraints.cappedResistances or constraints.minLife or constraints.minBlock or constraints.keepAttributes then
											t_insert(warnings, "resistance/defence constraints are only checked for nodes and items")
										end
										t_insert(rows, makeRow("gem", gemData.name, benefit, priceInfo, {
											group = groupIndex,
											slot = slot,
											gemId = gemRow.id,
											value = gemRow.value,
											baseValue = result.base,
											constraintAggregation = aggregation,
											reasons = jsonArray(reasons),
											stateConstraints = stateRows,
											warnings = jsonArray(warnings),
											detail = "replaces the gem in group " .. groupIndex .. ", slot " .. slot,
										}))
										shown = shown + 1
										if shown >= 8 then break end
									end
								end
							end
						end
						if slot > #group.gemList then break end
					end
				end
			end
		end
	end

	local result = {
		stat = stat,
		base = baseValue,
		baseAggregation = valueAggregation,
		valueAggregation = valueAggregation,
		budget = budget,
		budgetCurrency = budgetInfo and budgetInfo.currency or nil,
		budgetInfo = budgetInfo,
		constraintAggregation = aggregation,
		stateConstraints = baseStateConstraints,
		rows = finishRows(rows, request, budgetInfo, rates, valueAggregation),
		scenario = scenario or Combat.Scenario(build, profile),
		coverage = {
			candidatesEvaluated = evaluatedCandidates,
			rows = #rows,
			complete = stopReason == nil,
		},
	}
	if stopReason then
		Work.Mark(result, stopReason, { candidatesEvaluated = evaluatedCandidates, rows = #rows, complete = false })
	end
	return result
end

-- The minimum character level at which the target passive points fit, using PoB's own act table.
local function requiredLevel(build, tree)
	local normal, weaponSets, ascend = 0, { 0, 0, 0 }, 0
	for _, rawId in ipairs(tree.hashList or { }) do
		local id = tonumber(rawId)
		local node = id and build.spec.nodes[id]
		if node then
			if node.type ~= "ClassStart" and node.type ~= "AscendClassStart" then
				if node.ascendancyName then
					ascend = ascend + 1
				else
					normal = normal + 1
					local mode = tree.weaponSets and tonumber(tree.weaponSets[tostring(id)] or tree.weaponSets[id]) or 0
					if mode and mode > 0 and weaponSets[mode] then
						weaponSets[mode] = weaponSets[mode] + 1
					end
				end
			end
		end
	end
	local extra = build.calcsTab.mainOutput and build.calcsTab.mainOutput.ExtraPoints or 0
	local maxWeaponSets = build.maxWeaponSets or 0
	local acts = build.acts or { }
	local shared = math.max(weaponSets[1], weaponSets[2], weaponSets[3])
	local setPointsShared = weaponSets[1] + weaponSets[2] + weaponSets[3] - shared
	local pointsUsed = normal - setPointsShared
	local level = 1
	local act = 1
	local maxActs = build.maxActs or #acts
	repeat
		act = act + 1
		local actData = acts[act] or acts[maxActs]
		if not actData then break end
		level = math.min(math.max(pointsUsed + 1 - (actData.questPoints or 0) - extra - setPointsShared, actData.level or 1), 100)
	until act >= maxActs
	return level, pointsUsed, ascend
end

-- An ordered route from the open build to a saved setup: refunds, levels, items to acquire/equip, passives, gems
-- and configuration. `target` is the setup name.
function Planner.Transition(build, target)
	local name = type(target) == "table" and (target.name or target.setup) or target
	if type(name) ~= "string" then
		error("planner.transition needs 'target', the name of a saved setup", 0)
	end
	local targetParts = Setups.Parts(build, name)
	if not targetParts then
		error("there is no setup named " .. name, 0)
	end
	local now = Parts.Snapshot(build)
	local steps = { }
	local itemNeeds = { }
	local function itemRequires()
		return jsonArray({ unpack(itemNeeds) })
	end
	local required, pointsUsed, ascendUsed = requiredLevel(build, targetParts.tree or { })
	local currentLevel = build.characterLevel or 1
	local targetLevel = targetParts.level and targetParts.level.level or currentLevel

	-- 1. Refunds: target doesn't need these nodes
	local nowNodes, targetNodes = { }, { }
	for _, id in ipairs(now.tree.hashList or { }) do nowNodes[tonumber(id)] = true end
	for _, id in ipairs((targetParts.tree and targetParts.tree.hashList) or { }) do targetNodes[tonumber(id)] = true end
	for id in pairs(nowNodes) do
		if not targetNodes[id] then
			local node = build.spec.nodes[id]
			t_insert(steps, {
				kind = "refund",
				title = "Refund " .. ((node and node.dn) or ("node " .. id)),
				detail = "Take back this passive point" .. (ascendUsed and (node and node.ascendancyName) and " (ascendancy)" or ""),
				nodeId = id,
				points = 1,
			})
		end
	end
	t_sort(steps, function(a, b) return (a.nodeId or 0) < (b.nodeId or 0) end)

	-- 1b. Class and ascendancy, if the target tree was saved for another one
	local nowTree, targetTree = now.tree or { }, targetParts.tree
	if targetTree and (nowTree.classId ~= nil or targetTree.classId ~= nil) then
		local fromClassId = tonumber(nowTree.classId) or build.spec.curClassId
		local toClassId = tonumber(targetTree.classId) or build.spec.curClassId
		local fromAscendId = tonumber(nowTree.ascendClassId) or build.spec.curAscendClassId
		local toAscendId = tonumber(targetTree.ascendClassId) or 0
		local classChanged = fromClassId ~= nil and toClassId ~= nil and fromClassId ~= toClassId
		local ascendChanged = fromClassId == toClassId and fromAscendId ~= toAscendId
		if classChanged or ascendChanged then
			local function treeLabels(classId, ascendId)
				local class = build.spec.tree.classes[classId]
				if not class then
					return tostring(classId or "?"), tostring(ascendId or "?")
				end
				local ascend = class.classes and class.classes[ascendId or 0]
				return class.name or tostring(classId), (ascend and ascend.name) or "None"
			end
			local fromClass, fromAscend = treeLabels(fromClassId, fromAscendId)
			local toClass, toAscend = treeLabels(toClassId, toAscendId)
			t_insert(steps, {
				kind = "class",
				title = classChanged and ("Change class to " .. toClass) or ("Change ascendancy to " .. toAscend),
				detail = classChanged
					and ("From " .. fromClass .. " (" .. fromAscend .. ") to " .. toClass .. " (" .. toAscend .. ")")
					or ("From " .. fromAscend),
			})
		end
	end

	-- 2. Levels
	local needLevel = math.max(required, targetLevel)
	if needLevel > currentLevel then
		t_insert(steps, {
			kind = "level",
			title = ("Level up to %d"):format(needLevel),
			detail = ("From level %d: %d more level%s to afford the target tree."):format(currentLevel, needLevel - currentLevel, needLevel - currentLevel == 1 and "" or "s"),
			from = currentLevel,
			to = needLevel,
			levels = needLevel - currentLevel,
		})
	end

	-- 3. Items: acquire and equip before tree and gem switches
	local nowItems, targetItems = { }, { }
	for _, entry in ipairs(now.items or { }) do nowItems[entry.slot] = entry end
	for _, entry in ipairs(targetParts.items or { }) do targetItems[entry.slot] = entry end
	local slots = { }
	for slot in pairs(nowItems) do slots[slot] = true end
	for slot in pairs(targetItems) do slots[slot] = true end
	local sortedSlots = { }
	for slot in pairs(slots) do t_insert(sortedSlots, slot) end
	t_sort(sortedSlots)
	for _, slot in ipairs(sortedSlots) do
		local from, to = nowItems[slot], targetItems[slot]
		if (from and from.raw or "") ~= (to and to.raw or "") then
			local toName = to and describeRaw(to.raw) or nil
			local fromName = from and describeRaw(from.raw) or nil
			if to then
				t_insert(steps, {
					kind = "buy",
					title = "Get " .. (toName or "an item") .. " for " .. slot,
					detail = fromName and ("Replaces " .. fromName) or "The slot is empty now",
					slot = slot,
					item = toName,
				})
				t_insert(steps, {
					kind = "equip",
					title = "Equip " .. (toName or "the item") .. " in " .. slot,
					detail = "Needed before the passive and gem switches below",
					slot = slot,
					item = toName,
					requires = itemRequires(),
				})
				t_insert(itemNeeds, toName or slot)
			else
				t_insert(steps, {
					kind = "unequip",
					title = "Take off " .. (fromName or "the item") .. " from " .. slot,
					detail = "The target has nothing in this slot",
					slot = slot,
				})
			end
		end
	end

	-- 4. Passives to allocate: nearest to the current tree first
	local added = { }
	for id in pairs(targetNodes) do
		if not nowNodes[id] then t_insert(added, id) end
	end
	if #added > 0 then
		local distance = { }
		local queue = { }
		for id in pairs(nowNodes) do
			distance[id] = 0
			t_insert(queue, id)
		end
		-- Width-first walk of the tree links from everything allocated now
		local head = 1
		while head <= #queue do
			local id = queue[head]
			head = head + 1
			local node = build.spec.nodes[id]
			local neighbors = node and node.linked or { }
			local nextDistance = distance[id] + 1
			for _, other in ipairs(neighbors) do
				if distance[other.id] == nil then
					distance[other.id] = nextDistance
					t_insert(queue, other.id)
				end
			end
		end
		t_sort(added, function(a, b)
			local da, db = distance[a] or 9999, distance[b] or 9999
			if da ~= db then return da < db end
			return a < b
		end)
		for _, id in ipairs(added) do
			local node = build.spec.nodes[id]
			t_insert(steps, {
				kind = "alloc",
				title = "Allocate " .. ((node and node.dn) or ("node " .. id)),
				detail = (node and node.type == "Ascendancy" and "Ascendancy point" or "Passive point") .. " on the path to the target tree",
				nodeId = id,
				requires = itemRequires(),
			})
		end
	end

	-- 5. Gems: groups and gems that differ
	local function activeName(group)
		local first = group and group.gems and group.gems[1]
		local id = first and first.id
		return id and (build.data.gems[id] and build.data.gems[id].name or id) or "skill"
	end
	local nowGroups, targetGroups = { }, { }
	for _, group in ipairs(now.skills or { }) do t_insert(nowGroups, group) end
	for _, group in ipairs(targetParts.skills or { }) do t_insert(targetGroups, group) end
	-- Simple signatures: active gem + sorted support ids
	local function groupSig(group)
		local ids = { }
		for _, gem in ipairs(group.gems or { }) do t_insert(ids, tostring(gem.id)) end
		return table.concat(ids, "|")
	end
	local nowBySig, targetBySig = { }, { }
	for _, group in ipairs(nowGroups) do nowBySig[groupSig(group)] = group end
	for _, group in ipairs(targetGroups) do targetBySig[groupSig(group)] = group end
	for sig, group in pairs(nowBySig) do
		if not targetBySig[sig] then
			t_insert(steps, {
				kind = "gem",
				title = "Remove skill group " .. activeName(group),
				detail = "It is not used in the target setup",
				requires = itemRequires(),
			})
		end
	end
	for sig, group in pairs(targetBySig) do
		if not nowBySig[sig] then
			t_insert(steps, {
				kind = "gem",
				title = "Add skill group " .. activeName(group),
				detail = table.concat((function()
					local names = { }
					for _, gem in ipairs(group.gems or { }) do
						t_insert(names, gem.id and (build.data.gems[gem.id] and build.data.gems[gem.id].name or gem.id) or "?")
					end
					return names
				end)(), ", "),
				requires = itemRequires(),
			})
		else
			local before = nowBySig[sig]
			for index, gem in ipairs(group.gems or { }) do
				local old = before.gems and before.gems[index]
				if old and (gem.level ~= old.level or gem.quality ~= old.quality or gem.enabled ~= old.enabled) then
					t_insert(steps, {
						kind = "gem",
						title = "Change " .. (build.data.gems[gem.id] and build.data.gems[gem.id].name or gem.id),
						detail = ("Level %s -> %s, quality %s -> %s%s"):format(tostring(old.level or 1), tostring(gem.level or 1), tostring(old.quality or 0), tostring(gem.quality or 0), gem.enabled ~= old.enabled and (", " .. (gem.enabled and "enable" or "disable")) or ""),
						requires = itemRequires(),
					})
				end
			end
		end
	end

	-- 6. Configuration
	local nowConfig = now.config and now.config.input or { }
	local targetConfig = targetParts.config and targetParts.config.input or { }
	local seenConfig = { }
	for _, varData in ipairs(require("Modules.ConfigOptions")) do
		local var = varData.var
		if var and not seenConfig[var] then
			seenConfig[var] = true
			local from, to = nowConfig[var], targetConfig[var]
			if tostring(from) ~= tostring(to) then
				t_insert(steps, {
					kind = "config",
					title = "Set " .. (varData.label and varData.label:gsub("%^x%x%x%x%x%x%x", ""):gsub("%^%d", ""):gsub(":$", "") or var),
					detail = ("%s -> %s"):format(from == nil and "default" or tostring(from), to == nil and "default" or tostring(to)),
					var = var,
					from = from,
					to = to,
					requires = itemRequires(),
				})
			end
		end
	end

	t_insert(steps, {
		kind = "done",
		title = "The build matches " .. name,
		detail = "",
	})
	-- Fill the last step with the counts
	local counts = { refunds = 0, allocs = #added, items = #itemNeeds, gems = 0, config = 0, levels = math.max(0, needLevel - currentLevel), points = pointsUsed, ascendancy = ascendUsed }
	for _, step in ipairs(steps) do
		if step.kind == "refund" then counts.refunds = counts.refunds + 1
		elseif step.kind == "gem" then counts.gems = counts.gems + 1
		elseif step.kind == "config" then counts.config = counts.config + 1 end
	end
	steps[#steps].detail = ("%d refund%s, %d passive%s to allocate, %d item%s to change, %d gem step%s, %d config change%s, %d level%s to gain."):format(
		counts.refunds, counts.refunds == 1 and "" or "s",
		counts.allocs, counts.allocs == 1 and "" or "s",
		counts.items, counts.items == 1 and "" or "s",
		counts.gems, counts.gems == 1 and "" or "s",
		counts.config, counts.config == 1 and "" or "s",
		counts.levels, counts.levels == 1 and "" or "s")
	return {
		target = name,
		currentLevel = currentLevel,
		requiredLevel = required,
		targetLevel = targetLevel,
		steps = jsonArray(steps),
		counts = counts,
	}
end

return Planner
