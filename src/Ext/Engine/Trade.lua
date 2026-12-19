-- Path of Building (fork)
--
-- Module: Engine / Trade
-- Turns an upgrade target into a Path of Exile 2 trade search query (category, rarity, defence and mod filters with
-- their trade stat ids, and a shareable URL), and simulates pasted listings on the open build before buying. The
-- simulation replaces the target slot with each listing in PoB's own calculator; it never changes the build.
--
local dkjson = require("dkjson")
local tradeHelpers = LoadModule("Classes/TradeHelpers")
local compareBuySimilar = LoadModule("Classes/CompareBuySimilar")
local Sheet = LoadModule("Ext/Engine/Sheet")
local Planner = LoadModule("Ext/Engine/Planner")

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
	return nil, "name the upgrade target: { slot } for the item there, or { item } / { raw }"
end

local function encodeLeague(league)
	return tostring(league or "Standard"):gsub("[^%w%-%.%_%~]", function(c)
		return string.format("%%%02X", string.byte(c))
	end):gsub(" ", "+")
end

-- Builds a trade query and URL for the item named by `request`: { slot } | { item = ref } | { raw = text }, plus
-- optional league, maxPrice, currency, includeDefences.
function Trade.Build(build, request)
	request = type(request) == "table" and request or { }
	local item, why = itemFromRequest(build, request)
	if not item then
		error(why or "no item to search for", 0)
	end
	local slotName = request.slot or build.itemsTab:GetComparisonSlotNameForItem(item)
	local isUnique = item.rarity == "UNIQUE" or item.rarity == "RELIC"
	local categoryOption, categoryLabel = tradeHelpers.getTradeCategory(slotName, item)
	local modTypeSources = {
		{ list = item.enchantModLines, type = "enchant" },
		{ list = item.implicitModLines, type = "implicit" },
		{ list = item.explicitModLines, type = "explicit" },
	}
	local modEntries = compareBuySimilar.addModEntries(item, modTypeSources)
	local queryTable = {
		status = { option = request.status or "online" },
		stats = { { type = "and", filters = { } } },
	}
	local queryFilters = { }
	if isUnique then
		local tradeName = (item.title or item.name or ""):gsub("^Foulborn%s+", ""):gsub("%s+$", "")
		tradeName = (tradeName:match("^(.-)%s+%d+$") or tradeName):lower()
		for _, dbUnique in pairs((main.uniqueDB and main.uniqueDB.list) or { }) do
			if dbUnique.title and tradeName:find(dbUnique.title:lower(), 1, true) then
				queryTable.name = dbUnique.title
				break
			end
		end
		queryTable.type = item.baseName
		if item.foulborn then
			queryFilters.misc_filters = queryFilters.misc_filters or { filters = { } }
			queryFilters.misc_filters.filters.foulborn_item = { option = "true" }
		end
	else
		if categoryOption then
			queryFilters.type_filters = { filters = { category = { option = categoryOption } } }
		end
		if request.baseType then
			queryTable.type = item.baseName
		end
		if request.includeDefences and item.armourData then
			local defensive = { }
			for _, entry in ipairs({ { "Armour", "ar" }, { "Evasion", "ev" }, { "EnergyShield", "es" }, { "Ward", "ward" } }) do
				local value = item.armourData[entry[1]]
				if type(value) == "number" and value > 0 then
					defensive[entry[2]] = { min = math.floor(value) }
				end
			end
			if next(defensive) then
				queryFilters.equipment_filters = { filters = defensive }
			end
		end
		if request.rarity ~= false then
			queryFilters.type_filters = queryFilters.type_filters or { filters = { } }
			queryFilters.type_filters.filters.rarity = { option = "nonunique" }
		end
	end
	local filtersShown = { }
	for _, entry in ipairs(modEntries) do
		local ids = entry.tradeIds or { }
		if #ids > 0 then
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
			local function makeFilter(id)
				return { id = id, value = next(value) and value or nil }
			end
			if #ids == 1 then
				table.insert(queryTable.stats[1].filters, makeFilter(ids[1]))
			else
				local countFilter = { type = "count", value = { min = 1 }, filters = { } }
				for _, id in ipairs(ids) do
					table.insert(countFilter.filters, makeFilter(id))
				end
				table.insert(queryTable.stats, countFilter)
			end
			table.insert(filtersShown, {
				text = table.concat(entry.formattedLines or { }, " / "),
				ids = jsonArray(ids),
				value = next(value) and value or nil,
				type = entry.type,
			})
		else
			table.insert(filtersShown, {
				text = table.concat(entry.formattedLines or { }, " / "),
				ids = jsonArray({ }),
				unsupported = true,
				type = entry.type,
			})
		end
	end
	local maxPrice = tonumber(request.maxPrice)
	if maxPrice and maxPrice > 0 then
		queryFilters.trade_filters = {
			filters = {
				price = { option = request.currency or "exalted", max = maxPrice },
			},
		}
	end
	if next(queryFilters) then
		queryTable.filters = queryFilters
	end
	local queryJson = dkjson.encode(queryTable)
	local encoded = tradeHelpers.B64GzipEncode(queryJson) or ""
	local url = "https://www.pathofexile.com/trade2/search/poe2/" .. encodeLeague(request.league or "Standard") .. "/" .. encoded
	local fields = Sheet.ItemFields(item)
	return {
		slot = slotName,
		item = fields,
		rarity = isUnique and "unique" or "rare",
		category = categoryLabel,
		query = queryTable,
		url = url,
		filters = jsonArray(filtersShown),
	}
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

-- Simulates pasted listings in `request.listings` (text, or a list of strings or { text, price }) in `request.slot`
-- (or the primary slot of the first listing). Returns each listing's stats with it in that slot, the change from the
-- build, whether it fits the slot, its price when one is in the listing, and the constraint check.
function Trade.Simulate(build, request)
	request = type(request) == "table" and request or { }
	local stat = request.stat or "CombinedDPS"
	local constraints = request.constraints or { }
	local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
	if not calcFunc then
		error("PoB has no calculation of the build yet", 0)
	end
	local baseOutput = calcBase or build.calcsTab.mainOutput
	local baseValue = statValue(baseOutput, stat)
	local rawList = { }
	if type(request.listings) == "string" then
		for _, block in ipairs(splitListings(request.listings)) do
			table.insert(rawList, { text = block })
		end
	elseif type(request.listings) == "table" then
		for _, entry in ipairs(request.listings) do
			if type(entry) == "string" then
				local blocks = splitListings(entry)
				if #blocks == 0 then blocks = { entry } end
				for _, block in ipairs(blocks) do table.insert(rawList, { text = block }) end
			elseif type(entry) == "table" then
				local text = entry.text or entry.raw or ""
				local blocks = splitListings(text)
				if #blocks == 0 then blocks = { text } end
				for index, block in ipairs(blocks) do
					table.insert(rawList, { text = block, price = index == 1 and entry.price or nil, currency = index == 1 and entry.currency or nil })
				end
			end
		end
	end
	local slotName = request.slot
	local rows = { }
	local tab = build.itemsTab
	for index, entry in ipairs(rawList) do
		local text = entry.text
		local price, currency = entry.price, entry.currency
		if price == nil then
			price, currency = extractPrice(text)
		end
		local cleaned = cleanListingText(text)
		local item, why = parseItem(cleaned)
		local row = { index = index, price = tonumber(price), currency = currency }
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
				local ok, output = pcall(calcFunc, { repSlotName = slot.slotName, repItem = item })
				if not ok or not output then
					row.error = "PoB couldn't calculate with this item in " .. slot.slotName
				else
					local value = statValue(output, stat)
					row.value = value
					row.delta = value - baseValue
					row.reasons = jsonArray(Planner.ConstraintCheck(baseOutput, output, constraints, itemText(item)))
					row.ok = fits and #row.reasons == 0
					local budget = tonumber(request.budget)
					if budget and budget > 0 and row.price then
						row.withinBudget = row.price <= budget
					end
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
	return {
		slot = slotName,
		stat = stat,
		base = baseValue,
		rows = jsonArray(rows),
	}
end


return Trade
