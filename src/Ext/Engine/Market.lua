-- Path of Building (fork)
--
-- Module: Engine / Market
-- Owned resources: what the build and supplied inventory/stash snapshots, shared items, explicit imports and
-- currency counts hold. No connected stash/inventory/currency API is assumed; callers pass snapshots or imports,
-- and anything not supplied (or whose count is unknown) is reported as unknown rather than guessed.
-- Structured prices and observed conversions: Market.Price/NormalizePrice, Convert/ConvertPrice, ObservedRates,
-- Rate, NormalizePrices and Total preserve source/league/observation time/freshness and never guess a rate.
--
local t_insert = table.insert

local Sheet = LoadModule("Ext/Engine/Sheet")
local Trade = LoadModule("Ext/Engine/Trade")

local Market = { }

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

local function parseItem(raw)
	local ok, item = pcall(function() return new("Item"):Item(raw) end)
	if not ok or not item or not item.base then
		return nil
	end
	return item
end

local function isCurrencyEntry(entry, parsed)
	if type(entry) == "table" then
		if entry.kind == "currency" or entry.category == "currency" or entry.currency == true or entry.isCurrency == true then
			return true
		end
		if tonumber(entry.frameType) == 5 then return true end
	end
	if parsed then
		local base = parsed.base
		local baseType = base and base.type or parsed.type
		if type(baseType) == "string" and baseType:lower():find("currency", 1, true) then return true end
		if type(parsed.rarity) == "string" and parsed.rarity:upper() == "CURRENCY" then return true end
	end
	return false
end

local function isJsonNull(value)
	return type(value) == "table" and value.jsonNull == true
end

local function trimText(value)
	return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function finiteNumber(value)
	local numeric = tonumber(value)
	if not numeric or numeric ~= numeric or numeric == math.huge or numeric == -math.huge then
		return nil
	end
	return numeric
end

local function normalizeKey(value)
	return trimText(value):lower()
end

local function daysFromCivil(year, month, day)
	local y = year - (month <= 2 and 1 or 0)
	local era = math.floor((y >= 0 and y or (y - 399)) / 400)
	local yoe = y - era * 400
	local mp = month + (month > 2 and -3 or 9)
	local doy = math.floor((153 * mp + 2) / 5) + day - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	return era * 146097 + doe - 719468
end

local function parseObservedTime(value)
	if type(value) == "number" then
		local numeric = finiteNumber(value)
		if numeric and numeric >= 0 then return math.floor(numeric), nil end
		return nil, nil
	elseif type(value) ~= "string" then
		return nil, nil
	end
	local text = trimText(value)
	if text == "" then return nil, nil end
	local numeric = finiteNumber(text)
	if numeric and numeric >= 0 and text:match("^%d+%.?%d*$") then
		return math.floor(numeric), nil
	end
	local year, month, day, hour, minute, second = text:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)")
	if year then
		local days = daysFromCivil(tonumber(year), tonumber(month), tonumber(day))
		local seconds = days * 86400 + tonumber(hour) * 3600 + tonumber(minute) * 60 + tonumber(second)
		if days >= 0 then return seconds, text end
	end
	return nil, text
end

local function freshnessFor(observedAt, ageSeconds, maxAge, stale)
	if observedAt == nil then return "unknown" end
	if maxAge == nil then return "unchecked" end
	if stale == true then return "stale" end
	if stale == false then return "fresh" end
	return ageSeconds == nil and "unknown" or (ageSeconds > maxAge and "stale" or "fresh")
end

local function buildProvenance(fields)
	local ageSeconds = fields.ageSeconds
	local maxAge = fields.maxAgeSeconds
	local observedAt = fields.observedAt
	local stale = fields.stale
	if stale == nil and maxAge ~= nil and ageSeconds ~= nil then
		stale = ageSeconds > maxAge
	end
	return {
		source = fields.source,
		provider = fields.provider,
		league = fields.league,
		observedAt = observedAt,
		observedAtText = fields.observedAtText,
		observedAtSource = fields.observedAtSource,
		ageSeconds = ageSeconds,
		maxAgeSeconds = maxAge,
		stale = stale,
		freshness = fields.freshness or freshnessFor(observedAt, ageSeconds, maxAge, stale),
		depth = fields.depth,
		evidence = fields.evidence,
		priceType = fields.priceType,
		category = fields.category,
		location = fields.location,
	}
end

local function normalizeRateEntry(entry, options, now)
	if type(entry) ~= "table" then return nil end
	local from = entry.from or entry.fromCurrency
	local to = entry.to or entry.toCurrency
	if type(entry.pair) == "string" then
		local a, b = entry.pair:match("^([^:/]+)[:/](.+)$")
		from = from or a
		to = to or b
	end
	from = trimText(from)
	to = trimText(to)
	local rawRate = finiteNumber(entry.rate or entry.amount or entry.value)
	if from == "" or to == "" or from == to or not rawRate or rawRate <= 0 then
		return nil, "ignored a currency rate without from, to and a positive rate"
	end
	local observedAt, observedText = parseObservedTime(entry.observedAt or entry.timestamp or entry.updatedAt or entry.updated_at or entry.time)
	local observedAtSource = entry.observedAtSource or (observedAt and "payload" or "unknown")
	local maxAge = finiteNumber(options and (options.maxAge or options.maxAgeSeconds))
	if maxAge == nil then maxAge = finiteNumber(entry.maxAge or entry.maxAgeSeconds) end
	local ageSeconds
	if observedAt ~= nil then
		if now >= observedAt then ageSeconds = now - observedAt end
	end
	local stale
	if maxAge ~= nil then
		if ageSeconds ~= nil then stale = ageSeconds > maxAge end
	end
	return {
		from = from,
		to = to,
		rate = rawRate,
		observedAt = observedAt,
		observedAtText = observedText,
		observedAtSource = observedAtSource,
		ageSeconds = ageSeconds,
		maxAgeSeconds = maxAge,
		stale = stale,
		freshness = freshnessFor(observedAt, ageSeconds, maxAge, stale),
		source = entry.source or (options and options.source) or "pasted",
		depth = finiteNumber(entry.depth),
		league = entry.league or (options and options.league),
	}
end

local function collectNormalizedRates(source, options)
	options = type(options) == "table" and options or { }
	local rates = { }
	local warnings = { }
	local now = finiteNumber(options.now) or os.time()
	if type(source) ~= "table" then
		return rates, warnings
	end
	local wrapper = source
	local wrapperSource = options.source or source.source
	local wrapperObserved = source.observedAt or source.timestamp or source.updatedAt
	local wrapperObservedSource = source.observedAtSource
	local wrapperLeague = options.league or source.league
	if source.currencyRates ~= nil then source = source.currencyRates end
	if type(source) == "table" and source.rates ~= nil then source = source.rates end
	if type(source) == "table" and source.conversions ~= nil then source = source.conversions end
	if type(source) ~= "table" then
		return rates, warnings
	end
	local base = trimText(options.baseCurrency or options.base or (type(wrapper) == "table" and wrapper.base))
	if base == "" then base = nil end
	local function add(entry, defaultFrom, defaultTo)
		if type(entry) ~= "table" then return end
		local merged = { }
		for k, v in pairs(entry) do merged[k] = v end
		if merged.from == nil and merged.fromCurrency == nil and defaultFrom then merged.from = defaultFrom end
		if merged.to == nil and merged.toCurrency == nil and defaultTo then merged.to = defaultTo end
		if merged.source == nil then merged.source = wrapperSource end
		if merged.observedAt == nil and merged.timestamp == nil and merged.updatedAt == nil and wrapperObserved ~= nil then
			merged.observedAt = wrapperObserved
			merged.observedAtSource = merged.observedAtSource or wrapperObservedSource or "payload"
		end
		if merged.league == nil then merged.league = wrapperLeague end
		local row, warning = normalizeRateEntry(merged, options, now)
		if row then t_insert(rates, row) elseif warning then t_insert(warnings, warning) end
	end
	if #source > 0 then
		for _, entry in ipairs(source) do add(entry) end
		return rates, warnings
	end
	-- Explicit pair keys such as ["chaos:exalted"] = 0.5
	local pairKeys = { }
	for key, entry in pairs(source) do
		if type(key) == "string" and key:find("[:/]") and not key:match("^%a+$") then
			local from, to = key:match("^([^:/]+)[:/](.+)$")
			if from and to then
				local row = type(entry) == "table" and entry or { rate = entry }
				add(row, trimText(from), trimText(to))
				pairKeys[key] = true
			end
		end
	end
	-- {"base": "exalted", "rates": {"divine": 200}} style is already unwrapped by caller; plain map keys
	for key, entry in pairs(source) do
		if not pairKeys[key] and type(key) == "string" and not (type(entry) == "table" and (entry.from or entry.to)) then
			if not (key == "source" or key == "timestamp" or key == "observedAt" or key == "updatedAt" or key == "base" or key == "league" or key == "depth" or key == "observedAtSource") then
				if type(entry) == "table" then
					add(entry, key, base)
				elseif finiteNumber(entry) then
					if base then add({ rate = entry }, key, base)
					else t_insert(warnings, ("ignored rate '%s': it needs an explicit target currency and positive rate"):format(key)) end
				end
			end
		end
	end
	return rates, warnings
end

-- Structured observed conversion rates from arrays, maps, get_market_prices results or rate wrappers.
-- Returns { rates = [...], warnings = [...], count = n }; never invents a rate.
function Market.ObservedRates(source, options)
	options = type(options) == "table" and options or { }
	local rates, warnings = collectNormalizedRates(source, options)
	return {
		rates = jsonArray(rates),
		warnings = jsonArray(warnings),
		count = #rates,
	}
end

local function findObservedRate(rates, from, to, options)
	from = trimText(from)
	to = trimText(to)
	if from == "" or to == "" or from:lower() == to:lower() then return nil end
	local best, bestTime, bestInverted
	local function consider(entry, inverted)
		local observedAt = entry.observedAt or 0
		if not best or observedAt > (bestTime or 0) then
			best, bestTime, bestInverted = entry, observedAt, inverted
		end
	end
	for _, entry in ipairs(rates or { }) do
		if entry.from and entry.to then
			if entry.from:lower() == from:lower() and entry.to:lower() == to:lower() then
				consider(entry, false)
			elseif entry.from:lower() == to:lower() and entry.to:lower() == from:lower() then
				consider(entry, true)
			end
		end
	end
	if not best then return nil end
	local maxAge = finiteNumber(options and (options.maxAge or options.maxAgeSeconds))
	local ageSeconds = best.observedAt and (finiteNumber(options and options.now) or os.time()) - best.observedAt or nil
	if ageSeconds and ageSeconds < 0 then ageSeconds = nil end
	local stale
	if maxAge ~= nil then
		if ageSeconds ~= nil then stale = ageSeconds > maxAge end
	end
	local observedRate = best.rate
	local effectiveRate = bestInverted and (1 / observedRate) or observedRate
	return {
		from = from,
		to = to,
		rate = effectiveRate,
		effectiveRate = effectiveRate,
		observedRate = observedRate,
		inverted = bestInverted and true or false,
		observedFrom = best.from,
		observedTo = best.to,
		observedAt = best.observedAt,
		observedAtText = best.observedAtText,
		observedAtSource = best.observedAtSource,
		ageSeconds = ageSeconds,
		maxAgeSeconds = maxAge,
		stale = stale,
		freshness = freshnessFor(best.observedAt, ageSeconds, maxAge, stale),
		source = best.source,
		depth = best.depth,
		league = best.league,
	}
end

-- Finds the latest observed rate from any supported rate source. Direct pairs are preferred over inverted ones.
-- Returns the structured conversion rate or nil when no explicit observed rate exists.
function Market.Rate(source, from, to, options)
	options = type(options) == "table" and options or { }
	local rates = collectNormalizedRates(source, options)
	return findObservedRate(rates, from, to, options)
end

local function parsePriceText(text)
	local trimmed = trimText(text)
	if trimmed == "" then return nil, nil end
	local tokens = { }
	for token in trimmed:gmatch("%S+") do t_insert(tokens, token) end
	if #tokens == 1 then return finiteNumber(tokens[1]), nil end
	for _, token in ipairs(tokens) do
		local numeric = finiteNumber(token:gsub(",", ""))
		if numeric then
			local currency
			for _, other in ipairs(tokens) do
				if other ~= token then currency = other break end
			end
			return numeric, currency
		end
	end
	return nil, tokens[2]
end

local function normalizePrice(value, options, fallback)
	options = type(options) == "table" and options or { }
	fallback = type(fallback) == "table" and fallback or { }
	if value == nil or isJsonNull(value) then
		return nil
	end
	local amount, currency, known, explicitUnpriced, priceType
	local sourceTable = type(value) == "table" and value or nil
	local inner = sourceTable and type(sourceTable.price) == "table" and sourceTable.price or nil
	if type(value) == "number" or type(value) == "string" then
		if type(value) == "number" then amount = finiteNumber(value) else amount, currency = parsePriceText(value) end
	elseif type(value) == "table" then
		if sourceTable.known ~= nil then known = sourceTable.known ~= false and sourceTable.known ~= 0 and sourceTable.known ~= "false" end
		if sourceTable.known == false or sourceTable.known == "false" then explicitUnpriced = true end
		if sourceTable.unpriced == true or sourceTable.priceKnown == false then explicitUnpriced = true end
		if inner then
			amount = finiteNumber(inner.amount or inner.value)
			currency = inner.currency or sourceTable.currency or sourceTable.currencyName
			if inner.known == false then explicitUnpriced = true end
			priceType = inner.type or inner.priceType or sourceTable.priceType or sourceTable.type
		end
		if amount == nil then
			amount = finiteNumber(sourceTable.amount or sourceTable.value or sourceTable.priceAmount or (type(sourceTable.price) == "number" and sourceTable.price or nil))
		end
		if amount == nil and type(sourceTable.price) == "string" then
			amount, currency = parsePriceText(sourceTable.price)
		end
		if currency == nil then
			currency = sourceTable.currency or sourceTable.priceCurrency or sourceTable.currencyName
		end
		if priceType == nil then priceType = sourceTable.priceType or sourceTable.type end
	end
	if isJsonNull(currency) then currency = nil end
	currency = trimText(currency)
	if currency == "" then currency = nil end
	if amount ~= nil and amount < 0 then amount = nil end
	if known == nil then known = true end
	local priceKnown = known ~= false and not explicitUnpriced and amount ~= nil and currency ~= nil
	local observedSourceValue = sourceTable and (sourceTable.observedAt or sourceTable.timestamp or sourceTable.updatedAt or sourceTable.updated_at or sourceTable.time) or nil
	if observedSourceValue == nil and inner then observedSourceValue = inner.observedAt or inner.timestamp end
	if observedSourceValue == nil then observedSourceValue = fallback.observedAt or fallback.timestamp or fallback.updatedAt end
	local observedAt, observedText = parseObservedTime(observedSourceValue)
	local observedAtSource = (sourceTable and sourceTable.observedAtSource) or fallback.observedAtSource or (observedAt and "payload" or "unknown")
	local source = (sourceTable and (sourceTable.source or sourceTable.provider)) or fallback.source or options.source or "pasted"
	local provider = sourceTable and sourceTable.provider or fallback.provider
	local league = (sourceTable and sourceTable.league) or fallback.league or options.league
	local maxAge = finiteNumber(options.maxAge or options.maxAgeSeconds or (sourceTable and (sourceTable.maxAge or sourceTable.maxAgeSeconds)))
	local now = finiteNumber(options.now) or os.time()
	local ageSeconds
	if observedAt ~= nil and now >= observedAt then ageSeconds = now - observedAt end
	local stale
	if maxAge ~= nil and ageSeconds ~= nil then stale = ageSeconds > maxAge end
	local fields = {
		source = source,
		provider = provider,
		league = league,
		observedAt = observedAt,
		observedAtText = observedText or (sourceTable and sourceTable.observedAtText) or fallback.observedAtText,
		observedAtSource = observedAtSource,
		ageSeconds = ageSeconds,
		maxAgeSeconds = maxAge,
		stale = stale,
		freshness = freshnessFor(observedAt, ageSeconds, maxAge, stale),
		depth = sourceTable and finiteNumber(sourceTable.depth) or finiteNumber(fallback.depth) or finiteNumber(options.depth),
		evidence = sourceTable and (sourceTable.evidence or sourceTable.kind) or fallback.evidence,
		priceType = priceType or (sourceTable and sourceTable.priceType) or fallback.priceType,
		category = sourceTable and sourceTable.category or fallback.category,
	}
	local row = {
		name = sourceTable and (sourceTable.name or sourceTable.item or sourceTable.label) or nil,
		category = fields.category,
		priceKnown = priceKnown,
		unpriced = not priceKnown,
		amount = priceKnown and amount or nil,
		currency = currency,
		priceType = fields.priceType,
		observedAt = observedAt,
		observedAtText = fields.observedAtText,
		observedAtSource = observedAtSource,
		ageSeconds = ageSeconds,
		maxAgeSeconds = maxAge,
		stale = stale,
		freshness = fields.freshness,
		source = source,
		provider = provider,
		league = league,
		depth = fields.depth,
		evidence = fields.evidence,
		provenance = buildProvenance(fields),
		converted = sourceTable and type(sourceTable.converted) == "table" and sourceTable.converted or nil,
		conversionUnavailable = sourceTable and sourceTable.conversionUnavailable or nil,
	}
	if sourceTable then
		for _, key in ipairs({ "id", "detailsId", "volumePrimaryValue", "maxVolumeCurrency", "maxVolumeRate", "sparkline", "currencyName", "unavailableReason" }) do
			if sourceTable[key] ~= nil then row[key] = sourceTable[key] end
		end
	end
	if priceKnown then
		row.price = { amount = amount, currency = currency, type = fields.priceType, known = true }
	else
		row.price = nil
		if explicitUnpriced or not known then
			row.unavailableReason = row.unavailableReason or "marked unpriced"
		elseif amount == nil then
			row.unavailableReason = row.unavailableReason or "missing or invalid amount"
		else
			row.unavailableReason = row.unavailableReason or "missing currency"
		end
	end
	return row
end

local function attachConversion(row, targetCurrency, rates, options)
	options = type(options) == "table" and options or { }
	targetCurrency = trimText(targetCurrency)
	if targetCurrency == "" then
		row.conversionUnavailable = true
		row.conversionReason = "missing target currency"
		return row
	end
	if not row.priceKnown then
		row.converted = nil
		row.conversionUnavailable = true
		row.conversionReason = "price unknown"
		return row
	end
	local currency = trimText(row.currency)
	if currency == "" then
		row.converted = nil
		row.conversionUnavailable = true
		row.conversionReason = "source currency unknown"
		return row
	end
	if currency:lower() == targetCurrency:lower() then
		row.converted = {
			currency = targetCurrency,
			amount = row.amount,
			rate = 1,
			inverted = false,
			sameCurrency = true,
			provenance = { source = "sameCurrency", rate = 1 },
		}
		row.conversionUnavailable = false
		row.conversionReason = nil
		return row
	end
	local rate = findObservedRate(rates, currency, targetCurrency, options)
	if not rate then
		row.converted = nil
		row.conversionUnavailable = true
		row.conversionReason = "no observed rate"
		return row
	end
	if rate.stale == true and (options.requireFresh == true or options.allowStale == false) then
		row.converted = nil
		row.conversionUnavailable = true
		row.conversionReason = "stale observed rate"
		return row
	end
	local convertedAmount = row.amount * rate.effectiveRate
	if not finiteNumber(convertedAmount) or convertedAmount < 0 then
		row.converted = nil
		row.conversionUnavailable = true
		row.conversionReason = "invalid converted amount"
		return row
	end
	row.converted = {
		currency = targetCurrency,
		amount = convertedAmount,
		rate = rate.effectiveRate,
		inverted = rate.inverted,
		from = currency,
		to = targetCurrency,
		observedRate = {
			from = rate.observedFrom,
			to = rate.observedTo,
			rate = rate.observedRate,
			observedAt = rate.observedAt,
			observedAtText = rate.observedAtText,
			observedAtSource = rate.observedAtSource,
			ageSeconds = rate.ageSeconds,
			stale = rate.stale,
			freshness = rate.freshness,
			source = rate.source,
			depth = rate.depth,
		},
		provenance = {
			source = rate.source,
			observedAt = rate.observedAt,
			observedAtText = rate.observedAtText,
			observedAtSource = rate.observedAtSource,
			depth = rate.depth,
			inverted = rate.inverted,
			from = rate.observedFrom,
			to = rate.observedTo,
			rate = rate.observedRate,
			effectiveRate = rate.effectiveRate,
			freshness = rate.freshness,
			stale = rate.stale,
		},
	}
	row.conversionUnavailable = false
	row.conversionReason = nil
	return row
end

-- Normalizes a scalar/string/price object/trade price into structured price and provenance fields. Never guesses
-- unknown prices or currencies; optional convertTo uses only explicit observed rates from options.
function Market.Price(value, options)
	options = type(options) == "table" and options or { }
	local fallback = {
		source = options.source or (type(options.meta) == "table" and options.meta.source) or "pasted",
		league = options.league or (type(options.meta) == "table" and options.meta.league),
		observedAt = options.observedAt or (type(options.meta) == "table" and (options.meta.observedAt or options.meta.timestamp)),
		observedAtText = type(options.meta) == "table" and options.meta.observedAtText or nil,
		observedAtSource = type(options.meta) == "table" and options.meta.observedAtSource or nil,
		provider = type(options.meta) == "table" and options.meta.provider or nil,
	}
	local row = normalizePrice(value, options, fallback)
	if not row then return nil end
	local convertTo = options.convertTo or options.targetCurrency or options.to
	if convertTo then
		local rates = options.currencyRates or options.rates or options.conversions or { }
		local normalizedRates = collectNormalizedRates(rates, options)
		attachConversion(row, convertTo, normalizedRates, options)
	end
	return row
end

Market.NormalizePrice = Market.Price

-- Converts a price only through an explicit observed rate. Unknown prices, missing rates and (optionally) stale
-- rates stay unavailable with a structured reason rather than being treated as zero or a shared unit.
function Market.Convert(value, targetCurrency, options)
	options = type(options) == "table" and options or { }
	local row = normalizePrice(value, options, {
		source = options.source or (type(options.meta) == "table" and options.meta.source) or "pasted",
		league = options.league or (type(options.meta) == "table" and options.meta.league),
		observedAt = options.observedAt or (type(options.meta) == "table" and (options.meta.observedAt or options.meta.timestamp)),
		observedAtSource = type(options.meta) == "table" and options.meta.observedAtSource or nil,
	})
	if not row then return nil end
	local rates = options.currencyRates or options.rates or options.conversions or { }
	local normalizedRates = collectNormalizedRates(rates, options)
	attachConversion(row, targetCurrency, normalizedRates, options)
	return row
end

Market.ConvertPrice = Market.Convert

-- Normalizes pasted/cached/provider price tables or get_market_prices results into one structured shape with
-- original observation times, freshness, source, currency conversions and unavailable prices preserved.
function Market.NormalizePrices(source, options)
	options = type(options) == "table" and options or { }
	local meta = type(source) == "table" and source or { }
	local entries = source
	if type(source) == "table" and source.prices ~= nil then
		entries = source.prices
	elseif type(source) == "table" and type(source.data) == "table" then
		entries = source.data
	end
	local fallback = {
		source = options.source or meta.source or "pasted",
		league = options.league or meta.league,
		observedAt = options.observedAt or meta.observedAt or meta.timestamp or meta.updatedAt,
		observedAtText = meta.observedAtText,
		observedAtSource = meta.observedAtSource,
		provider = meta.provider,
	}
	local maxAge = options.maxAge or options.maxAgeSeconds or meta.maxAge or meta.maxAgeSeconds
	local now = finiteNumber(options.now) or os.time()
	local rateOptions = { }
	for k, v in pairs(options) do rateOptions[k] = v end
	if rateOptions.source == nil then rateOptions.source = meta.source or fallback.source end
	if rateOptions.league == nil then rateOptions.league = fallback.league end
	if rateOptions.maxAge == nil and maxAge ~= nil then rateOptions.maxAge = maxAge end
	if rateOptions.now == nil then rateOptions.now = now end
	local currencyRates = collectNormalizedRates(options.currencyRates or options.rates or options.conversions or meta.currencyRates or meta.rates or meta.conversions or { }, rateOptions)
	local rows = { }
	local warnings = { }
	local unpriced = { }
	local index = 0
	local function addRow(name, value)
		index = index + 1
		local merged = value
		if type(merged) == "table" and merged.name == nil and name ~= nil then
			merged = { }
			for k, v in pairs(value) do merged[k] = v end
			merged.name = name
		elseif type(merged) ~= "table" then
			merged = { name = name, amount = value }
		end
		local priceOptions = { }
		for k, v in pairs(options) do priceOptions[k] = v end
		priceOptions.maxAge = maxAge
		priceOptions.now = now
		local row = normalizePrice(merged, priceOptions, fallback)
		if not row then return end
		if row.name == nil then row.name = name or ("price " .. index) end
		local convertTo = options.convertTo or options.targetCurrency or options.to or meta.convertTo
		if convertTo then attachConversion(row, convertTo, currencyRates, rateOptions) end
		t_insert(rows, row)
		if not row.priceKnown then t_insert(unpriced, row.name) end
	end
	if type(entries) == "table" then
		if #entries > 0 then
			for _, entry in ipairs(entries) do
				if isJsonNull(entry) then
					-- bare null has no price name
				elseif type(entry) == "table" then
					local name = entry.name or entry.item or entry.key or entry.label
					if name ~= nil then addRow(tostring(name), entry)
					else t_insert(warnings, "ignored a market price row without a name") end
				elseif type(entry) == "string" then
					local name, rest = entry:match("^(.-)%s*[:=]%s*(.+)$")
					if name and rest then
						if normalizeKey(rest) == "unpriced" then addRow(trimText(name), { unpriced = true })
						else
							local amount, currency = parsePriceText(rest)
							addRow(trimText(name), { amount = amount, currency = currency })
						end
					else
						addRow(trimText(entry), { unpriced = true })
					end
				end
			end
		else
			local keys = { }
			for name in pairs(entries) do t_insert(keys, name) end
			table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
			for _, name in ipairs(keys) do
				if not (normalizeKey(name):match("^rates$") or normalizeKey(name):match("^conversions$") or normalizeKey(name):match("^currencyrates$") or normalizeKey(name):match("^base$") or normalizeKey(name):match("^source$") or normalizeKey(name):match("^league$") or normalizeKey(name):match("^timestamp$") or normalizeKey(name):match("^observedat$")) then
					local entry = entries[name]
					if isJsonNull(entry) then t_insert(unpriced, tostring(name))
					else addRow(tostring(name), entry) end
				end
			end
		end
	end
	local sourceObservedAt, sourceObservedText = parseObservedTime(fallback.observedAt)
	local ageSeconds
	if sourceObservedAt ~= nil and now >= sourceObservedAt then ageSeconds = now - sourceObservedAt end
	local numericMaxAge = finiteNumber(maxAge)
	local stale
	if numericMaxAge ~= nil and ageSeconds ~= nil then stale = ageSeconds > numericMaxAge end
	local convertTo = options.convertTo or options.targetCurrency or options.to or meta.convertTo
	return {
		prices = jsonArray(rows),
		unpriced = jsonArray(unpriced),
		currencyRates = jsonArray(currencyRates),
		source = fallback.source,
		provider = fallback.provider,
		league = fallback.league,
		retrievedAt = meta.retrievedAt or now,
		observedAt = sourceObservedAt,
		observedAtText = sourceObservedText or fallback.observedAtText,
		observedAtSource = fallback.observedAtSource or (sourceObservedAt and "payload" or "unknown"),
		ageSeconds = ageSeconds,
		maxAgeSeconds = numericMaxAge,
		stale = stale,
		freshness = freshnessFor(sourceObservedAt, ageSeconds, numericMaxAge, stale),
		convertTo = convertTo,
		warnings = jsonArray(warnings),
	}
end

-- Adds priced amounts without comparing incompatible currencies as one unit. Same-currency amounts sum directly;
-- mixed currencies need a target currency and an explicit observed rate for every non-target group. Unknown prices
-- and unconvertible currencies keep `comparable = false` / `total = nil` instead of producing a false total.
function Market.Total(entries, options)
	options = type(options) == "table" and options or { }
	local target = trimText(options.currency or options.convertTo or options.targetCurrency)
	if target == "" then target = nil end
	local rates = collectNormalizedRates(options.currencyRates or options.rates or options.conversions or { }, options)
	local groups = { }
	local order = { }
	local unknown = { }
	local unknownCount = 0
	local list = type(entries) == "table" and (#entries > 0 and entries or entries.prices or entries) or { }
	if type(entries) ~= "table" then list = { entries } end
	local function entryRow(value, key)
		if type(value) == "table" and value.amount == nil and value.price == nil and value.known ~= nil then return value end
		if type(value) == "table" and value.currency ~= nil then return value end
		if type(value) == "table" and value.amount ~= nil then return value end
		if key ~= nil then return { name = key, amount = value } end
		return value
	end
	if type(list) == "table" and #list == 0 and type(entries) == "table" and entries.prices == nil then
		local keys = { }
		for key in pairs(list) do t_insert(keys, key) end
		table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
		local convertedList = { }
		for _, key in ipairs(keys) do t_insert(convertedList, entryRow(list[key], key)) end
		list = convertedList
	end
	for _, item in ipairs(list or { }) do
		local row = type(item) == "table" and item or normalizePrice(item, options, { source = options.source or "pasted", league = options.league })
		if type(row) == "table" and row.priceKnown == nil then
			row = normalizePrice(row, options, { source = options.source or "pasted", league = options.league })
		end
		if not row or not row.priceKnown then
			unknownCount = unknownCount + 1
			t_insert(unknown, row and row.name or "unknown")
		else
			local currency = trimText(row.currency)
			if currency == "" then currency = "unspecified" end
			local key = currency:lower()
			if not groups[key] then
				groups[key] = { currency = currency, amount = 0, entries = 0, sources = { } }
				t_insert(order, key)
			end
			groups[key].amount = groups[key].amount + row.amount
			groups[key].entries = groups[key].entries + 1
			if row.source then groups[key].sources[row.source] = true end
		end
	end
	local priced = unknownCount == 0
	local comparable = priced
	local total = priced and 0 or nil
	local rows = { }
	local unconverted = { }
	local conversions = { }
	if priced then
		if #order == 0 then
			total = 0
		elseif #order == 1 and (target == nil or groups[order[1]].currency:lower() == target:lower()) then
			local group = groups[order[1]]
			if group.currency == "unspecified" and target ~= nil then
				comparable = false
				total = nil
				t_insert(unconverted, { currency = group.currency, amount = group.amount, reason = "unspecified currency" })
			else
				total = group.amount
				t_insert(rows, { currency = group.currency, amount = group.amount, entries = group.entries, convertedAmount = group.amount, rate = 1 })
			end
		elseif target then
			for _, key in ipairs(order) do
				local group = groups[key]
				if group.currency:lower() == target:lower() then
					total = total + group.amount
					t_insert(rows, { currency = group.currency, amount = group.amount, entries = group.entries, convertedAmount = group.amount, rate = 1 })
				elseif group.currency == "unspecified" then
					comparable = false
					total = nil
					t_insert(unconverted, { currency = group.currency, amount = group.amount, reason = "unspecified currency" })
				else
					local rate = findObservedRate(rates, group.currency, target, options)
					if not rate then
						comparable = false
						total = nil
						t_insert(unconverted, { currency = group.currency, amount = group.amount, reason = "no observed rate" })
					elseif rate.stale == true and (options.requireFresh == true or options.allowStale == false) then
						comparable = false
						total = nil
						t_insert(unconverted, { currency = group.currency, amount = group.amount, reason = "stale observed rate" })
					else
						local convertedAmount = group.amount * rate.effectiveRate
						total = total + convertedAmount
						t_insert(rows, {
							currency = group.currency,
							amount = group.amount,
							entries = group.entries,
							convertedAmount = convertedAmount,
							rate = rate.effectiveRate,
							provenance = {
								source = rate.source,
								observedAt = rate.observedAt,
								observedAtText = rate.observedAtText,
								observedAtSource = rate.observedAtSource,
								depth = rate.depth,
								inverted = rate.inverted,
								from = rate.observedFrom,
								to = rate.observedTo,
								rate = rate.observedRate,
								freshness = rate.freshness,
								stale = rate.stale,
							},
						})
						t_insert(conversions, {
							from = group.currency,
							to = target,
							rate = rate.effectiveRate,
							inverted = rate.inverted,
							source = rate.source,
							observedAt = rate.observedAt,
							depth = rate.depth,
						})
					end
				end
			end
		else
			comparable = false
			total = nil
			for _, key in ipairs(order) do
				local group = groups[key]
				t_insert(unconverted, { currency = group.currency, amount = group.amount, reason = "mixed currencies need a target currency and observed rates" })
			end
		end
	end
	local byCurrency = { }
	for _, key in ipairs(order) do byCurrency[groups[key].currency] = groups[key].amount end
	return {
		known = priced,
		comparable = comparable,
		total = comparable and total or nil,
		currency = target or (#order == 1 and groups[order[1]].currency or nil),
		byCurrency = byCurrency,
		groups = jsonArray(rows),
		conversions = jsonArray(conversions),
		unknown = jsonArray(unknown),
		unknownCount = unknownCount,
		unconverted = jsonArray(unconverted),
		limits = jsonArray({
			"Amounts in different currencies are summed only through explicit observed conversions; unknown prices stay unknown.",
		}),
	}
end

local function rowCurrency(name, amount, source, known, extra)
	if isJsonNull(name) then return nil end
	if isJsonNull(amount) then
		amount = nil
		known = false
	end
	if isJsonNull(known) then known = nil end
	name = tostring(name or ""):gsub("^%s+", ""):gsub("%s+$", "")
	if name == "" then return nil end
	local numeric = tonumber(amount)
	local provenance = {
		source = source,
		kind = source,
		snapshot = true,
		connected = false,
		location = extra and extra.location or nil,
		tab = extra and extra.tab or nil,
		observedAt = extra and extra.observedAt or nil,
		observedAtText = extra and extra.observedAtText or nil,
	}
	if extra then
		for key, value in pairs(extra) do
			if key ~= "location" and key ~= "tab" and key ~= "observedAt" and key ~= "observedAtText" then
				provenance[key] = value
			end
		end
	end
	if known == false or numeric == nil then
		return { name = name, amount = nil, known = false, source = source, provenance = provenance }
	end
	return { name = name, amount = numeric, known = true, source = source, provenance = provenance }
end

local function addCurrencyMap(rows, value, source)
	if type(value) ~= "table" then return end
	if #value > 0 then
		for _, entry in ipairs(value) do
			if type(entry) == "table" then
				if entry.jsonNull == true then
					-- a bare null in an array has no currency name
				else
					local name = entry.name or entry.code or entry.id or entry.currency
					local amount = entry.amount
					if amount == nil then amount = entry.count end
					if amount == nil then amount = entry.quantity end
					if amount == nil then amount = entry.value end
					local row = rowCurrency(name, amount, entry.source or source, entry.known, {
						location = source,
						observedAt = entry.observedAt or entry.timestamp,
					})
					if row then t_insert(rows, row) end
				end
			elseif type(entry) == "string" then
				local name, amount = entry:match("^(.-)%s*[:=]%s*([%d%.]+)$")
				if name then
					local row = rowCurrency(name, amount, source, true)
					if row then t_insert(rows, row) end
				else
					local row = rowCurrency(entry, nil, source, false)
					if row then t_insert(rows, row) end
				end
			end
		end
		return
	end
	local keys = { }
	for name in pairs(value) do t_insert(keys, name) end
	table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
	for _, name in ipairs(keys) do
		local entry = value[name]
		local amount, known
		if type(entry) == "table" then
			if entry.jsonNull == true then
				amount, known = nil, false
			else
				amount = entry.amount
				if amount == nil then amount = entry.count end
				if amount == nil then amount = entry.quantity end
				if amount == nil then amount = entry.value end
				known = entry.known
				if isJsonNull(amount) then amount, known = nil, false end
			end
		else
			amount = entry
		end
		local row = rowCurrency(name, amount, source, known, {
			location = source,
			observedAt = type(entry) == "table" and (entry.observedAt or entry.timestamp) or nil,
		})
		if row then t_insert(rows, row) end
	end
end

local function describeOwnedItem(entry, source, location, extra, warnings)
	local raw, parsed, convertedName, convertedBase, convertedRarity
	local metadata = type(entry) == "table" and entry or { }
	if type(entry) == "string" then
		raw = entry
	elseif type(entry) == "table" then
		if type(entry.raw) == "string" then
			raw = entry.raw
		elseif type(entry.text) == "string" then
			raw = entry.text
		elseif type(entry.typeLine) == "string" or type(entry.baseType) == "string" then
			local conversion = Trade.ListingItem(entry)
			raw = conversion.text
			convertedName = conversion.name
			convertedBase = conversion.base
			convertedRarity = conversion.rarity
			for _, warning in ipairs(conversion.warnings or { }) do t_insert(warnings, warning) end
		end
	end
	if raw then parsed = parseItem(raw) end
	if not raw and type(entry) == "table" then
		-- Metadata-only item: no PoB item text, keep what the caller supplied and say so.
		local row = {
			name = entry.name or entry.title or entry.base or "item",
			base = entry.base or entry.baseType or entry.typeLine,
			rarity = entry.rarity,
			source = source,
			location = location,
			equipped = false,
			spare = true,
			parsed = false,
			raw = nil,
			missingRaw = true,
		}
		for key, value in pairs(extra or { }) do row[key] = value end
		return row
	end
	local fields = parsed and Sheet.ItemFields(parsed) or { }
	local row = {
		name = fields.name or convertedName or (type(entry) == "table" and (entry.name or entry.typeLine)) or "item",
		title = fields.title,
		base = fields.base or convertedBase or (type(entry) == "table" and entry.baseType),
		baseId = fields.baseId,
		type = fields.type or (type(entry) == "table" and entry.type),
		rarity = fields.rarity or convertedRarity or (type(entry) == "table" and entry.rarity),
		quality = fields.quality,
		itemLevel = parsed and parsed.itemLevel or nil,
		corrupted = fields.corrupted,
		sockets = fields.sockets,
		runes = fields.runes,
		source = source,
		location = location,
		equipped = false,
		spare = true,
		parsed = parsed ~= nil,
		raw = raw,
	}
	if type(entry) == "table" then
		row.stackSize = tonumber(entry.stackSize or entry.count or entry.stack)
		row.label = entry.label
	end
	for key, value in pairs(extra or { }) do row[key] = value end
	if raw and not parsed then
		t_insert(warnings, string.format("supplied item %s couldn't be read by PoB; kept its text", tostring(row.name or "?")))
	end
	return row
end

local function addContainer(state, container, kind)
	if type(container) ~= "table" then return end
	local function addTab(tabName, tab)
		local count = 0
		local items = type(tab) == "table" and (tab.items or tab) or { }
		if type(tab) == "table" and tab.items == nil and (tab.raw or tab.text or tab.typeLine or tab.name) and type(tab[1]) ~= "table" then
			items = { tab }
		end
		for _, entry in ipairs(items) do
			if type(entry) == "table" or type(entry) == "string" then
				local parsed = type(entry) == "string" and parseItem(entry) or nil
				if isCurrencyEntry(entry, parsed) then
					local amount = type(entry) == "table" and (entry.stackSize or entry.count or entry.amount or entry.stack) or 1
					local name = type(entry) == "table" and (entry.name or entry.typeLine or entry.baseType) or (parsed and parsed.name) or entry
					local row = rowCurrency(name, amount, kind, type(entry) == "table" and entry.known, {
						location = tabName,
						tab = tabName,
						observedAt = type(entry) == "table" and (entry.observedAt or entry.timestamp) or nil,
					})
					if row then
						t_insert(state.currency, row)
						count = count + 1
					end
				else
					local row = describeOwnedItem(entry, kind, tabName, { tab = tabName }, state.warnings)
					row.spare = true
					t_insert(state.items, row)
					t_insert(state.spareItems, row)
					count = count + 1
				end
			end
		end
		if type(tab) == "table" and tab.currency ~= nil then
			local before = #state.currency
			addCurrencyMap(state.currency, tab.currency, kind)
			count = count + (#state.currency - before)
		end
		t_insert(state.sources, {
			kind = kind,
			name = tabName,
			count = count,
			provided = true,
			connected = false,
			note = "supplied snapshot; no connected API",
		})
	end
	if type(container.tabs) == "table" then
		for index, tab in ipairs(container.tabs) do
			local tabName = type(tab) == "table" and (tab.name or tab.title) or ("Tab " .. index)
			addTab(tabName, tab)
		end
		return
	end
	if #container > 0 then
		local hasTabs = false
		for _, entry in ipairs(container) do
			if type(entry) == "table" and type(entry.items) == "table" then
				hasTabs = true
				break
			end
		end
		if hasTabs then
			for index, tab in ipairs(container) do
				if type(tab) == "table" and type(tab.items) == "table" then
					addTab(tab.name or tab.title or ("Tab " .. index), tab)
				end
			end
		else
			addTab(kind, container)
		end
		return
	end
	addTab(kind, container)
end

local function addBuildItems(build, state)
	if not build or not build.itemsTab then
		t_insert(state.limits, "No build is open, so build items and equipped slots were not inspected.")
		return
	end
	local tab = build.itemsTab
	local control = tab.controls and tab.controls.itemList
	local ids = tab.itemOrderList or { }
	if #ids == 0 then
		local sorted = { }
		for id in pairs(tab.items or { }) do t_insert(sorted, id) end
		table.sort(sorted)
		ids = sorted
	end
	local count = 0
	for _, id in ipairs(ids) do
		local item = tab.items[id]
		if item then
			local okRaw, buildRaw = pcall(item.BuildRaw, item)
			local itemRaw = (okRaw and type(buildRaw) == "string" and buildRaw) or item.raw
			local row = describeOwnedItem({ raw = itemRaw }, "build", "Items tab", { id = id }, state.warnings)
			local equippedSlot = tab:GetEquippedSlotForItem(item)
			local used = equippedSlot ~= nil
			if not used and control then
				local okSocket, socketed = pcall(control.FindEquippedItemSocket, control, item.id, false)
				if okSocket and socketed then used = true end
				local okJewel, socketedJewel = pcall(control.FindSocketedJewel, control, item.id, false)
				if okJewel and socketedJewel then used = true end
			end
			row.equipped = equippedSlot ~= nil
			row.slot = equippedSlot and equippedSlot.slotName or nil
			row.location = row.slot or (used and "socketed" or "Items tab")
			row.spare = not used
			t_insert(state.items, row)
			if row.spare then t_insert(state.spareItems, row) end
			count = count + 1
		end
	end
	t_insert(state.sources, {
		kind = "build",
		name = "open build",
		count = count,
		provided = true,
		connected = true,
		note = "items of the open build, equipped and spare",
	})
end

-- Owned resources from the open build (when `build` is given), supplied `items`, `stash`/`inventory` snapshots,
-- `currency` counts, `sharedItems` or `sharedFile`. Returns:
--   items        every owned item row (source, location, equipped?, spare, raw, fields)
--   spareItems   the items not equipped/used in the build
--   currency     currency/material rows: { name, amount, known, source }; unknown amounts stay known = false, amount = nil
--   unknownCurrency  the rows whose amount is unknown
--   sources      where each group came from and how many rows it contributed
--   limits       what was not available (connected stash/inventory/currency APIs, missing build/shared file)
--   warnings     anything that couldn't be read
function Market.Owned(build, request)
	request = type(request) == "table" and request or { }
	local state = {
		items = { },
		spareItems = { },
		currency = { },
		sources = { },
		limits = { },
		warnings = { },
	}
	t_insert(state.limits, "Connected stash, inventory and currency APIs are unavailable; only supplied snapshots and explicit imports were inspected.")
	addBuildItems(build, state)
	if request.items ~= nil then
		local before = #state.items
		local list = type(request.items) == "table" and request.items or { request.items }
		for _, entry in ipairs(list) do
			if type(entry) == "table" and isCurrencyEntry(entry, nil) then
				local row = rowCurrency(entry.name or entry.typeLine, entry.stackSize or entry.count or entry.amount, "import", entry.known, {
					location = entry.location or "supplied items",
					observedAt = entry.observedAt or entry.timestamp,
				})
				if row then t_insert(state.currency, row) end
			else
				local row = describeOwnedItem(entry, "import", entry.location or "supplied items", { }, state.warnings)
				row.spare = true
				t_insert(state.items, row)
				t_insert(state.spareItems, row)
			end
		end
		t_insert(state.sources, { kind = "import", name = "supplied items", count = #state.items - before, provided = true, connected = false })
	end
	if request.stash ~= nil then addContainer(state, request.stash, "stash") end
	if request.inventory ~= nil then addContainer(state, request.inventory, "inventory") end
	if request.currency ~= nil then
		local before = #state.currency
		addCurrencyMap(state.currency, request.currency, "currency")
		t_insert(state.sources, { kind = "currency", name = "supplied currency", count = #state.currency - before, provided = true, connected = false })
	end
	if request.sharedItems ~= nil then
		local before = #state.items
		local list = type(request.sharedItems) == "table" and request.sharedItems or { request.sharedItems }
		for _, entry in ipairs(list) do
			local row = describeOwnedItem(entry, "shared", "Shared items", { }, state.warnings)
			row.spare = true
			t_insert(state.items, row)
			t_insert(state.spareItems, row)
		end
		t_insert(state.sources, { kind = "shared", name = "supplied shared items", count = #state.items - before, provided = true, connected = false })
	end
	if type(request.sharedFile) == "string" and request.sharedFile ~= "" then
		local Items = LoadModule("Ext/Engine/Items")
		local ok, shared = pcall(Items.Shared, request.sharedFile)
		if ok and shared and type(shared.items) == "table" then
			local count = 0
			for _, entry in ipairs(shared.items) do
				local row = describeOwnedItem(entry.raw or entry, "shared", "Shared items", { sharedIndex = entry.index }, state.warnings)
				row.spare = true
				t_insert(state.items, row)
				t_insert(state.spareItems, row)
				count = count + 1
			end
			t_insert(state.sources, {
				kind = "shared",
				name = request.sharedFile,
				count = count,
				provided = true,
				connected = false,
				note = "PoB shared items from Settings.xml",
			})
		else
			t_insert(state.warnings, "couldn't read shared items from " .. tostring(request.sharedFile) .. ": " .. tostring(shared))
			t_insert(state.limits, "Shared items file couldn't be read.")
		end
	elseif request.sharedItems == nil then
		t_insert(state.limits, "No shared items file or sharedItems list was supplied; shared items were not read.")
	end
	-- One shared row table is in both items and spareItems; keep a single JSON-friendly copy for each list.
	local unknownCurrency = { }
	for _, row in ipairs(state.currency) do
		if row.known ~= true then t_insert(unknownCurrency, row) end
	end
	if #unknownCurrency > 0 then
		t_insert(state.limits, "Currency counts marked known = false have unknown amounts and were left unpriced/unsummed.")
	end
	t_insert(state.limits, "Owned items were not valued; market prices and resale estimates are separate.")
	return {
		items = jsonArray(state.items),
		spareItems = jsonArray(state.spareItems),
		currency = jsonArray(state.currency),
		unknownCurrency = jsonArray(unknownCurrency),
		sources = jsonArray(state.sources),
		limits = jsonArray(state.limits),
		warnings = jsonArray(state.warnings),
	}
end

return Market
