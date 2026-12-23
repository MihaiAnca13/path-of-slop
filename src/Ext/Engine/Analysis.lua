-- Path of Building (fork)
--
-- Module: Engine / Analysis
-- Experiments built on PoB's own calculator: property sensitivity, breakpoint brackets, bounded supplied-
-- candidate search and replay, approximate encounter timelines and basic uncertainty distributions.
-- Hypothetical injections are always named as such. The open build is restored after every evaluation;
-- item evaluations use cloned items and isolated calculator overrides where possible.
--
local m_abs = math.abs
local m_floor = math.floor
local m_max = math.max
local m_min = math.min
local m_modf = math.modf
local t_insert = table.insert
local t_remove = table.remove
local t_sort = table.sort
local s_format = string.format

local Analysis = { }

local Work = LoadModule("Ext/Engine/Work")

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

local function isFinite(value)
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function pushUnique(list, value)
	if value == nil then
		return
	end
	local text = tostring(value)
	for _, existing in ipairs(list) do
		if existing == text then
			return
		end
	end
	t_insert(list, text)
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

local function shallowCopy(source)
	local out = { }
	for key, value in pairs(source or { }) do
		out[key] = value
	end
	return out
end

local function restoreFields(target, fields)
	for key in pairs(target) do
		if fields[key] == nil then
			target[key] = nil
		end
	end
	for key, value in pairs(fields) do
		target[key] = value
	end
end

local function normalizeName(text)
	return tostring(text or ""):lower():gsub("[%s_%-]", "")
end

-- --- configuration and calculation helpers ---------------------------------------------------------

local function configOptions()
	return require("Modules.ConfigOptions")
end

local function optionOf(var)
	for _, varData in ipairs(configOptions()) do
		if varData.var == var then
			return varData
		end
	end
end

local function coerceSetting(var, value)
	local varData = optionOf(var)
	if not varData then
		error("there is no configuration option " .. tostring(var), 0)
	end
	local kind = varData.type
	if kind == "check" then
		if type(value) == "boolean" then
			return value
		end
		if type(value) == "number" then
			return value ~= 0
		end
		error(var .. " is ticked or not: its value must be true or false", 0)
	elseif kind == "list" then
		local list = varData.list or { }
		for _, choice in ipairs(list) do
			if choice.val == value or choice.label == value then
				return choice.val
			end
		end
		if type(value) == "number" and list[value] then
			return list[value].val
		end
		error("there is no choice " .. tostring(value) .. " for " .. var, 0)
	elseif kind == "float" or kind == "count" or kind == "integer" or kind == "countAllowZero" then
		local number = tonumber(value)
		if not isFinite(number) or (kind ~= "float" and number ~= m_floor(number))
			or ((kind == "count" or kind == "countAllowZero") and number < 0) then
			error(tostring(value) .. " isn't a number " .. var .. " can take", 0)
		end
		return number
	end
	error("cannot set configuration option " .. tostring(var), 0)
end

local function recalculate(build)
	local tab = build.configTab
	tab:UpdateControls()
	tab:BuildModList()
	build.buildFlag = true
	runCallback("OnFrame")
end

local function keepHistory(build)
	local stacks = { }
	for _, object in ipairs({ build.spec, build.skillsTab, build.configTab }) do
		t_insert(stacks, { object = object, undo = { unpack(object.undo or { }) }, redo = { unpack(object.redo or { }) } })
	end
	local groups = { }
	for _, group in ipairs(build.skillsTab.socketGroupList or { }) do
		t_insert(groups, { group = group, set1 = group.set1, set2 = group.set2, set3 = group.set3 })
	end
	return function()
		for _, stack in ipairs(stacks) do
			for _, field in ipairs({ "undo", "redo" }) do
				local list = stack.object[field]
				if list then
					wipeTable(list)
					for index, state in ipairs(stack[field]) do
						list[index] = state
					end
				end
			end
		end
		for _, kept in ipairs(groups) do
			kept.group.set1, kept.group.set2, kept.group.set3 = kept.set1, kept.set2, kept.set3
		end
	end
end

-- Accepts both a flat Configuration override map { var = value } and the documented
-- { config?, combat?, uptimes?, operations? } shape. settings.combat temporarily selects a combat
-- profile (preset and overrides), settings.uptimes temporarily replaces the build's uptimes through
-- Uptime.Set, settings.config overrides Configuration options, and settings.operations is rejected.
local function resolveSettings(build, settings)
	local resolved = {
		_resolved = true,
		config = { },
		profile = nil,
		uptimes = nil,
		structured = false,
		assumptions = { },
		warnings = { },
		hasOverrides = false,
	}
	if type(settings) ~= "table" or next(settings) == nil then
		return resolved
	end
	local structured = settings.config ~= nil or settings.combat ~= nil or settings.uptimes ~= nil or settings.operations ~= nil
	resolved.structured = structured
	if not structured then
		for var, value in pairs(settings) do
			resolved.config[var] = value
		end
		resolved.hasOverrides = next(resolved.config) ~= nil
		return resolved
	end
	local config = settings.config
	if config ~= nil then
		if type(config) ~= "table" then
			error("settings.config must be a map of configuration option names to values", 0)
		end
		for var, settingValue in pairs(config) do
			resolved.config[var] = settingValue
		end
	end
	if settings.combat ~= nil then
		local value = settings.combat
		if type(value) ~= "table" then
			error("settings.combat must be a combat profile object", 0)
		end
		local Combat = LoadModule("Ext/Engine/Combat")
		local preset = value.preset or "current"
		local found = false
		for _, presetEntry in ipairs(Combat.PRESETS or { }) do
			if presetEntry.id == preset then
				found = true
				break
			end
		end
		if not found then
			error("unknown combat preset '" .. tostring(value.preset) .. "' in settings.combat", 0)
		end
		if value.overrides ~= nil and type(value.overrides) ~= "table" then
			error("settings.combat.overrides must be a map of Configuration options", 0)
		end
		local profile = { preset = preset, overrides = copyPlain(value.overrides or { }) }
		Combat.Overrides(profile)
		resolved.profile = profile
		resolved.hasOverrides = true
		t_insert(resolved.assumptions, "settings.combat selected a combat profile and its preset/overrides were applied through Combat.Overrides/Combat.States.")
	end
	if settings.uptimes ~= nil then
		if type(settings.uptimes) ~= "table" then
			error("settings.uptimes must be a list of uptime entries", 0)
		end
		resolved.uptimes = settings.uptimes
		resolved.hasOverrides = true
	end
	if settings.operations ~= nil then
		error("settings.operations is not supported inside settings; supply candidates/operations on the analysis command itself", 0)
	end
	for key in pairs(settings) do
		if key ~= "config" and key ~= "combat" and key ~= "uptimes" and key ~= "operations" then
			error("unknown settings key '" .. tostring(key) .. "'; use flat Configuration overrides or settings.config/combat/uptimes", 0)
		end
	end
	if next(resolved.config) ~= nil then
		resolved.hasOverrides = true
	end
	t_insert(resolved.assumptions, "Structured settings were normalized (settings.config, settings.combat and settings.uptimes); no hidden settings were applied.")
	return resolved
end

local function asResolvedSettings(settings)
	if type(settings) == "table" and settings._resolved then
		return settings
	end
	local resolved = {
		_resolved = true,
		config = { },
		structured = false,
		assumptions = { },
		warnings = { },
		hasOverrides = false,
	}
	for var, value in pairs(type(settings) == "table" and settings or { }) do
		resolved.config[var] = value
	end
	resolved.hasOverrides = next(resolved.config) ~= nil
	return resolved
end

-- Applies caller-supplied Configuration overrides, combat profile and uptimes, recalculates PoB, runs
-- work(profile, scenario) and restores the Configuration tab, combat profile, uptimes and undo history.
local function withSettings(build, settings, work)
	local resolved = asResolvedSettings(settings)
	local checked = { }
	for var, value in pairs(resolved.config or { }) do
		checked[var] = coerceSetting(var, value)
	end
	local configChanged = next(checked) ~= nil
	local Combat = LoadModule("Ext/Engine/Combat")
	local Uptime = LoadModule("Ext/Engine/Uptime")
	local appliedCombat, appliedUptimes = false, false
	local savedCombat, savedUptimes
	local function restoreScenarioOverrides()
		local firstErr
		if appliedCombat then
			appliedCombat = false
			local ok, err = pcall(Combat.Set, build, savedCombat)
			if not ok then
				firstErr = err
			end
		end
		if appliedUptimes then
			appliedUptimes = false
			local ok, err = pcall(Uptime.Set, build, savedUptimes)
			if not ok and not firstErr then
				firstErr = err
			end
		end
		if firstErr then
			error(firstErr, 0)
		end
	end
	if resolved.profile ~= nil then
		savedCombat = copyPlain(build.slopCombat or { preset = "current", overrides = { } })
		local ok, err = pcall(Combat.Set, build, resolved.profile)
		if not ok then
			error(err, 0)
		end
		appliedCombat = true
	end
	if resolved.uptimes ~= nil then
		savedUptimes = copyPlain(build.slopUptimes or { })
		local ok, err = pcall(Uptime.Set, build, resolved.uptimes)
		if not ok then
			restoreScenarioOverrides()
			error(err, 0)
		end
		appliedUptimes = true
	end
	local input = build.configTab.configSets[build.configTab.activeConfigSetId].input
	local savedConfig = { }
	if configChanged then
		for var in pairs(checked) do
			savedConfig[var] = { present = input[var] ~= nil, value = input[var] }
		end
	end
	local putBack = configChanged and keepHistory(build) or nil
	local profile = Combat.Get(build)
	local scenario = Combat.Scenario(build, profile)
	local result
	local ok, err = pcall(function()
		if configChanged then
			for var, value in pairs(checked) do
				input[var] = value
			end
			recalculate(build)
		end
		result = work(profile, scenario)
	end)
	if configChanged then
		for var, kept in pairs(savedConfig) do
			input[var] = kept.present and kept.value or nil
		end
	end
	local restoreOk, restoreErr = pcall(restoreScenarioOverrides)
	if configChanged then
		putBack()
		recalculate(build)
	end
	if not ok then
		error(err, 0)
	end
	if not restoreOk then
		error(restoreErr, 0)
	end
	return result
end

local function getCalculator(build)
	local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
	if not calcFunc then
		error("PoB has no calculation of the build yet", 0)
	end
	return calcFunc, calcBase
end

local function averageMainOutput(build, profile)
	local Combat = LoadModule("Ext/Engine/Combat")
	return (Combat.AverageOutput(build, profile, function()
		getCalculator(build)
		return build.calcsTab.mainOutput
	end))
end

local function averageCalcOutput(build, profile, override)
	local Combat = LoadModule("Ext/Engine/Combat")
	return (Combat.AverageOutput(build, profile, function()
		local calcFunc = getCalculator(build)
		local output = calcFunc(override or { })
		if not output then
			error("PoB couldn't calculate this change package", 0)
		end
		return output
	end))
end

local function statValue(output, stat)
	if type(output) ~= "table" or type(stat) ~= "string" then
		return 0
	end
	if stat:find("%.") then
		local value = output
		for part in stat:gmatch("[^%.]+") do
			if type(value) ~= "table" then
				return 0
			end
			value = value[part]
		end
		return tonumber(value) or 0
	end
	if stat == "FullDPS" then
		local value = tonumber(output.FullDPS)
		if value and value ~= 0 then
			return value
		end
	end
	if stat == "CombinedDPS" or stat == "TotalDPS" or stat == "FullDPS" then
		local value = tonumber(output[stat]) or 0
		if value == 0 and type(output.Minion) == "table" then
			value = tonumber(output.Minion[stat]) or tonumber(output.Minion.CombinedDPS) or 0
		end
		return value
	end
	return tonumber(output[stat]) or 0
end

-- --- metric semantics -------------------------------------------------------------------------------

local function skillShowsAverage(build, groupIndex)
	local calcs = build and build.calcsTab
	local env = calcs and calcs.mainEnv
	if not env or not env.player then
		return false
	end
	local mainGroup = build.mainSocketGroup or 1
	local mainSkill = env.player.mainSkill
	if (not groupIndex or groupIndex == mainGroup) and mainSkill and mainSkill.skillData then
		return mainSkill.skillData.showAverage and true or false
	end
	local targetGroup, targetSkill
	if groupIndex then
		local group = build.skillsTab and build.skillsTab.socketGroupList and build.skillsTab.socketGroupList[groupIndex]
		targetGroup = group
		for _, skill in ipairs(env.player.activeSkillList or { }) do
			if skill.socketGroup == targetGroup and skill.skillData then
				targetSkill = skill
				break
			end
		end
	end
	if not targetSkill then
		targetSkill = mainSkill
	end
	return targetSkill and targetSkill.skillData and targetSkill.skillData.showAverage and true or false
end

local function metricSemantics(build, stat, opts)
	local showAverage = skillShowsAverage(build, opts and opts.group)
	local info = {
		id = stat,
		label = tostring(stat),
		unit = "unknown",
		kind = "other",
		scope = "other",
		perSecond = nil,
		showAverageMode = showAverage,
		definition = "Caller-selected PoB output field '" .. tostring(stat) .. "'; this engine does not classify its unit or quantity kind.",
	}
	local known = {
		Life = { label = "Total Life", unit = "life", kind = "pool", scope = "defense" },
		LifeUnreserved = { label = "Unreserved Life", unit = "life", kind = "pool", scope = "defense" },
		Mana = { label = "Total Mana", unit = "mana", kind = "pool", scope = "defense" },
		ManaUnreserved = { label = "Unreserved Mana", unit = "mana", kind = "pool", scope = "defense" },
		ManaReserved = { label = "Reserved Mana", unit = "mana", kind = "pool", scope = "defense" },
		Spirit = { label = "Spirit", unit = "spirit", kind = "pool", scope = "defense" },
		SpiritUnreserved = { label = "Unreserved Spirit", unit = "spirit", kind = "pool", scope = "defense" },
		SpiritReserved = { label = "Reserved Spirit", unit = "spirit", kind = "pool", scope = "defense" },
		EnergyShield = { label = "Energy Shield", unit = "energy shield", kind = "pool", scope = "defense" },
		TotalEHP = { label = "Effective Hit Pool", unit = "life", kind = "pool", scope = "defense" },
		Armour = { label = "Armour", unit = "armour", kind = "other", scope = "defense" },
		Evasion = { label = "Evasion", unit = "evasion", kind = "other", scope = "defense" },
		Str = { label = "Strength", unit = "attribute", kind = "attribute", scope = "defense" },
		Dex = { label = "Dexterity", unit = "attribute", kind = "attribute", scope = "defense" },
		Int = { label = "Intelligence", unit = "attribute", kind = "attribute", scope = "defense" },
		FireResist = { label = "Fire Resistance", unit = "percent", kind = "resistance", scope = "defense" },
		ColdResist = { label = "Cold Resistance", unit = "percent", kind = "resistance", scope = "defense" },
		LightningResist = { label = "Lightning Resistance", unit = "percent", kind = "resistance", scope = "defense" },
		ChaosResist = { label = "Chaos Resistance", unit = "percent", kind = "resistance", scope = "defense" },
		AverageHit = { label = "Average Hit", unit = "damage", kind = "average_hit", scope = "offense" },
		AverageDamage = { label = "Average Damage", unit = "damage", kind = "average_hit", scope = "offense" },
	}
	if stat == "CombinedDPS" then
		info.scope = "offense"
		if showAverage then
			info.label = "Combined Damage per Use (PoB CombinedDPS)"
			info.unit = "damage"
			info.kind = "total_damage"
			info.perSecond = false
			info.definition = "In Average Damage mode PoB sets CombinedDPS from AverageDamage (plus added ailment/impale damage), not TotalDPS. It is damage per use, so attack/cast speed can lower or leave it unchanged. Use TotalDPS for per-second hit DPS."
			info.warnings = jsonArray({ "CombinedDPS is damage per use in Average Damage mode, not per-second DPS; use TotalDPS for per-second calculations." })
		else
			info.label = "Combined DPS"
			info.unit = "damage/second"
			info.kind = "total_damage"
			info.perSecond = true
			info.definition = "PoB's CombinedDPS: per-second damage including combined DoT/impale/other effects."
		end
	elseif stat == "TotalDPS" then
		info.label = "Hit DPS"
		info.unit = "damage/second"
		info.kind = "total_damage"
		info.scope = "offense"
		info.perSecond = true
		info.definition = showAverage
			and "PoB's TotalDPS is the per-second hit DPS product even when the main skill uses Average Damage mode."
			or "PoB's per-second hit DPS product of average hit and hit rate."
	elseif stat == "FullDPS" then
		info.label = "Full DPS"
		info.unit = "damage/second"
		info.kind = "total_damage"
		info.scope = "offense"
		info.perSecond = true
		info.definition = "PoB's FullDPS roll-up of ticked skill groups, per second."
	elseif stat == "CombinedAvg" then
		info.scope = "offense"
		if showAverage then
			info.label = "Combined Average Damage (PoB CombinedAvg)"
			info.unit = "damage"
			info.kind = "average_hit"
			info.perSecond = false
			info.definition = "In Average Damage mode PoB's CombinedAvg is AverageDamage plus added ailment/impale damage, before culling/reservation multipliers."
		else
			info.label = "Combined Average (PoB CombinedAvg)"
			info.unit = "damage/second"
			info.kind = "total_damage"
			info.perSecond = true
			info.definition = "In non-Average-Damage mode PoB's CombinedAvg starts from TotalDPS before TotalDotDPS is added to CombinedDPS."
		end
	elseif known[stat] then
		local entry = known[stat]
		info.label = entry.label
		info.unit = entry.unit
		info.kind = entry.kind
		info.scope = entry.scope
		info.perSecond = false
		info.definition = "PoB output field " .. stat .. " (" .. entry.label .. ")."
	end
	return info
end

local function appendWarnings(target, list)
	for _, warning in ipairs(list or { }) do
		local text = tostring(warning)
		local seen = false
		for _, existing in ipairs(target) do
			if existing == text then
				seen = true
				break
			end
		end
		if not seen then
			t_insert(target, text)
		end
	end
end

local function appendAssumptions(target, list)
	for _, assumption in ipairs(list or { }) do
		local text = tostring(assumption)
		local seen = false
		for _, existing in ipairs(target) do
			if existing == text then
				seen = true
				break
			end
		end
		if not seen then
			t_insert(target, text)
		end
	end
end

-- --- item helpers ----------------------------------------------------------------------------------

local function parseItemRaw(raw)
	if type(raw) ~= "string" then
		return nil, "item text is not a string"
	end
	local ok, item = pcall(function()
		return new("Item"):Item(raw)
	end)
	if not ok or not item or not item.base then
		return nil, "PoB can't read this item text"
	end
	return item
end

local function loadOptionalModule(name)
	local ok, module = pcall(LoadModule, name)
	if ok and type(module) == "table" then
		return module
	end
	return nil
end

-- Finds item text in the input shapes produced by listings, owned-resource rows and crafting outcomes.
local function extractItemRaw(ref, seen)
	seen = seen or { }
	if type(ref) == "string" then
		return ref
	end
	if type(ref) ~= "table" or seen[ref] then
		return nil
	end
	seen[ref] = true
	if type(ref.BuildRaw) == "function" and ref.base then
		local ok, raw = pcall(ref.BuildRaw, ref)
		if ok and type(raw) == "string" then
			return raw
		end
	end
	for _, key in ipairs({ "raw", "text", "itemRaw", "itemText", "modText" }) do
		if type(ref[key]) == "string" and ref[key] ~= "" then
			return ref[key]
		end
	end
	if type(ref.properties) == "table" and type(ref.properties.raw) == "string" and ref.properties.raw ~= "" then
		return ref.properties.raw
	end
	for _, key in ipairs({ "item", "result", "outcome", "state", "observed", "observation", "updated" }) do
		local raw = extractItemRaw(ref[key], seen)
		if raw then
			return raw
		end
	end
	-- A trade API item object without item text is converted through the same importer as listings.
	if type(ref.typeLine) == "string" or type(ref.baseType) == "string" then
		local Trade = loadOptionalModule("Ext/Engine/Trade")
		if Trade and type(Trade.ListingItem) == "function" then
			local ok, conversion = pcall(Trade.ListingItem, ref)
			if ok and type(conversion) == "table" and type(conversion.text) == "string" then
				return conversion.text
			end
		end
	end
	return nil
end

local function resolveItemRef(build, ref)
	if type(ref) == "string" then
		return parseItemRaw(ref)
	end
	if type(ref) ~= "table" then
		return nil, "item reference is missing"
	end
	if type(ref.BuildRaw) == "function" and ref.base then
		return ref
	end
	if type(ref.raw) == "string" then
		return parseItemRaw(ref.raw)
	end
	for _, key in ipairs({ "text", "itemRaw", "itemText", "modText" }) do
		if type(ref[key]) == "string" and ref[key] ~= "" then
			return parseItemRaw(ref[key])
		end
	end
	if type(ref.properties) == "table" and type(ref.properties.raw) == "string" and ref.properties.raw ~= "" then
		return parseItemRaw(ref.properties.raw)
	end
	-- Listing rows carry a build/listing id alongside item text; only treat id as a build item when no text exists.
	if ref.id ~= nil and extractItemRaw(ref) == nil then
		local item = build.itemsTab and build.itemsTab.items[tonumber(ref.id)]
		if not item then
			return nil, "the build has no item " .. tostring(ref.id)
		end
		return item
	end
	if ref.db and ref.name then
		pcall(function()
			LoadModule("Ext/Engine/Items").Catalog(build, ref.db)
		end)
		local db = ref.db == "unique" and main.uniqueDB or main.rareDB
		local item = db and db.list and db.list[ref.name]
		if not item then
			return nil, "PoB has no " .. tostring(ref.db) .. " named " .. tostring(ref.name)
		end
		return item
	end
	if ref.item ~= nil then
		return resolveItemRef(build, ref.item)
	end
	local raw = extractItemRaw(ref)
	if raw then
		return parseItemRaw(raw)
	end
	return nil, "name an item with raw, text, id, db/name, a listing row or an item/state object"
end

local function defaultSlotName(build, requested, item)
	local tab = build.itemsTab
	if requested ~= nil then
		if tab.slots[requested] then
			return requested
		end
		error("there is no item slot '" .. tostring(requested) .. "'", 0)
	end
	if item then
		local ok, name = pcall(function()
			return item:GetPrimarySlot()
		end)
		if ok and name and tab.slots[name] then
			return name
		end
	end
	if tab.slots["Ring 1"] then
		return "Ring 1"
	end
	for _, slot in ipairs(tab.orderedSlots or { }) do
		if not slot.inactive then
			return slot.slotName
		end
	end
	error("the build has no item slot", 0)
end

local function numText(value)
	if type(value) ~= "number" then
		return tostring(value)
	end
	if value == m_floor(value) then
		return s_format("%d", value)
	end
	return s_format("%.10g", value)
end

local function renderTemplate(template, value)
	local text = tostring(template)
	text = text:gsub("%+{value}", function()
		if type(value) == "number" and value < 0 then
			return numText(value)
		end
		return "+" .. numText(value)
	end)
	text = text:gsub("%-{value}", function()
		if type(value) == "number" and value < 0 then
			return "+" .. numText(-value)
		end
		return "-" .. numText(value)
	end)
	text = text:gsub("{value}", function()
		return numText(value)
	end)
	return text
end

local function assertValueTemplate(template, what)
	if type(template) ~= "string" or not template:find("{value}", 1, true) then
		error((what or "mod template") .. " must be a string containing {value}", 0)
	end
	return template
end

local function syntheticRingRaw()
	return "Rarity: RARE\nAnalysis Hypothetical\nGold Ring\nImplicits: 0"
end

local function isRingSlot(slotName)
	return type(slotName) == "string" and slotName:match("Ring") ~= nil
end

local function baseRawForSlot(build, slotName)
	local slot = slotName and build.itemsTab.slots[slotName]
	local item = slot and build.itemsTab.items[slot.selItemId]
	if item then
		return item:BuildRaw(), item
	end
	if isRingSlot(slotName) then
		return syntheticRingRaw(), nil
	end
	return nil, nil
end


-- --- skill snapshot helpers (same shape as Gems.lua's gem box snapshot) ----------------------------

local function snapshotSkills(tab)
	local groups = { }
	for _, group in ipairs(tab.socketGroupList) do
		local gems = { }
		for _, gem in ipairs(group.gemList or { }) do
			t_insert(gems, { gem = gem, fields = shallowCopy(gem) })
		end
		t_insert(groups, { group = group, fields = shallowCopy(group), gemList = shallowCopy(group.gemList), gems = gems })
	end
	return { list = tab.socketGroupList, groups = shallowCopy(tab.socketGroupList), saved = groups }
end

local function restoreSkills(snapshot)
	restoreFields(snapshot.list, snapshot.groups)
	for _, saved in ipairs(snapshot.saved) do
		restoreFields(saved.group, saved.fields)
		restoreFields(saved.group.gemList, saved.gemList)
		for _, entry in ipairs(saved.gems) do
			restoreFields(entry.gem, entry.fields)
		end
	end
end

-- --- supported sensitivity properties --------------------------------------------------------------

local PROPERTY_MODS = {
	life = { template = "+{value} to maximum Life", goal = "life" },
	energyShield = { template = "+{value} to maximum Energy Shield", goal = "energyShield" },
	mana = { template = "+{value} to maximum Mana", goal = "mana" },
	resistance = { template = "+{value}% to Fire Resistance", goal = "fireResistance" },
	fireResistance = { template = "+{value}% to Fire Resistance", goal = "fireResistance" },
	coldResistance = { template = "+{value}% to Cold Resistance", goal = "coldResistance" },
	lightningResistance = { template = "+{value}% to Lightning Resistance", goal = "lightningResistance" },
	chaosResistance = { template = "+{value}% to Chaos Resistance", goal = "chaosResistance" },
	accuracy = { template = "+{value} to Accuracy Rating" },
	attackSpeed = { template = "{value}% increased Attack Speed" },
	castSpeed = { template = "{value}% increased Cast Speed" },
	cooldownRecovery = { template = "{value}% increased Cooldown Recovery Rate" },
	movementSpeed = { template = "{value}% increased Movement Speed" },
	spellDamage = { template = "{value}% increased Spell Damage" },
	damage = { template = "{value}% increased Damage" },
	critChance = { template = "{value}% increased Critical Strike Chance" },
	critMultiplier = { template = "+{value}% to Critical Damage Bonus" },
	lifeRegen = { template = "Regenerate {value} Life per second" },
	armour = { template = "+{value} to Armour" },
	evasion = { template = "+{value} to Evasion Rating" },
	allAttributes = { template = "+{value} to all Attributes" },
	strength = { template = "+{value} to Strength" },
	dexterity = { template = "+{value} to Dexterity" },
	intelligence = { template = "+{value} to Intelligence" },
}

local PROPERTY_LOOKUP = { }
for key, entry in pairs(PROPERTY_MODS) do
	PROPERTY_LOOKUP[normalizeName(key)] = entry
end

local function describeProperty(build, request)
	local op = type(request.operation) == "table" and request.operation or { }
	local property = request.property or op.property or op.kind or request.operation
	if type(property) ~= "string" or property == "" then
		error("a property or operation is required for a sensitivity analysis", 0)
	end
	local norm = normalizeName(property)
	local modEntry = PROPERTY_LOOKUP[norm]
	local configPrefix = property:match("^config:(.+)$")
	if norm == "config" or norm == "setting" or configPrefix then
		local var = request.var or op.var or configPrefix or property
		if not optionOf(var) then
			error("sensitivity over a configuration option needs a valid 'var'", 0)
		end
		return { kind = "config", property = property, var = var }
	end
	if norm == "skilllevel" or norm == "gemlevel" then
		return {
			kind = "gemLevel",
			property = property,
			group = request.group or op.group or build.mainSocketGroup or 1,
			slot = request.slot or op.slot or 1,
		}
	end
	if modEntry or norm == "itemmod" or norm == "item" or norm == "itemstat" or norm == "custommod" or norm == "custom" or norm == "mod" then
		local template = request.mod or op.mod or (modEntry and modEntry.template)
		local rawTemplate = request.rawTemplate or op.rawTemplate
		if not rawTemplate and type(request.raw) == "string" and request.raw:find("{value}", 1, true) then
			rawTemplate = request.raw
		end
		if rawTemplate then
			assertValueTemplate(rawTemplate, "item-mod rawTemplate")
		else
			if not template then
				error("item-mod sensitivity needs 'mod', a line template containing {value}", 0)
			end
			assertValueTemplate(template, "item-mod mod template")
		end
		local baseRaw = request.baseRaw or op.baseRaw
		if type(request.raw) == "string" and not rawTemplate then
			baseRaw = request.raw
		end
		return {
			kind = "item",
			property = property,
			template = template,
			rawTemplate = rawTemplate,
			baseRaw = baseRaw,
			baseItem = request.baseItem or op.baseItem or request.item or op.item,
			slot = request.slot or op.slot,
		}
	end
	if optionOf(property) then
		return { kind = "config", property = property, var = property }
	end
	local names = { }
	for key in pairs(PROPERTY_MODS) do
		t_insert(names, key)
	end
	t_sort(names)
	error("unknown sensitivity property '" .. property .. "'; supported: " .. table.concat(names, ", ") .. ", config, skillLevel, itemMod", 0)
end

local function sampleProperty(build, request)
	request = type(request) == "table" and request or { }
	local desc = describeProperty(build, request)
	local stat = request.stat or "CombinedDPS"
	local values = request.values
	if type(values) ~= "table" or #values == 0 then
		error("sensitivity needs 'values', a non-empty list of numbers", 0)
	end
	local settingsRaw = request.settings or (request.operation and request.operation.settings) or nil
	local settings = resolveSettings(build, settingsRaw)
	local samples = { }
	local warnings = { }
	local assumptions = { }
	local method
	local base
	local scenario
	local propertyLabel = desc.property
	local stopReason = nil

	local function record(value, metric, extra)
		local row = {
			value = value,
			metric = metric,
			stat = stat,
			hypothetical = true,
		}
		if base ~= nil then
			row.delta = metric - base
		end
		if extra then
			for key, item in pairs(extra) do
				row[key] = item
			end
		end
		t_insert(samples, row)
	end

	if desc.kind == "item" then
		method = "PoB calculator replacement with a cloned hypothetical item built from a mod template; no build edits"
		assumptions[#assumptions + 1] = "Each sample replaces the item in the chosen slot with a hypothetical item carrying the injected mod line; it is not claimed to be a legal crafted item."
		assumptions[#assumptions + 1] = "The value in samples is the injected mod value, not a character-sheet stat roll."
		withSettings(build, settings, function(profile, effectiveScenario)
			scenario = effectiveScenario
			local baseOutput = averageCalcOutput(build, profile, { })
			base = statValue(baseOutput, stat)
			local baseRaw = desc.baseRaw
			local baseItem
			if desc.baseItem then
				local item, why = resolveItemRef(build, desc.baseItem)
				if not item then
					error(why or "base item not found", 0)
				end
				baseItem = item
				baseRaw = item:BuildRaw()
			end
			local resolvedSlot = desc.slot
			if not resolvedSlot then
				local probe
				if desc.rawTemplate then
					probe = parseItemRaw(renderTemplate(desc.rawTemplate, values[1]))
				elseif baseRaw then
					probe = parseItemRaw(baseRaw)
				end
				resolvedSlot = defaultSlotName(build, nil, probe or baseItem)
			end
			if not baseRaw and not desc.rawTemplate then
				if isRingSlot(resolvedSlot) and not build.itemsTab.slots[resolvedSlot] then
					baseRaw = syntheticRingRaw()
				elseif isRingSlot(resolvedSlot) and not desc.slot then
					baseRaw = syntheticRingRaw()
				elseif isRingSlot(resolvedSlot) and not desc.baseRaw then
					baseRaw = syntheticRingRaw()
				else
					baseRaw = baseRawForSlot(build, resolvedSlot)
					if not baseRaw then
						error("no generic hypothetical base for slot " .. tostring(resolvedSlot) .. "; supply baseItem, baseRaw or rawTemplate", 0)
					end
				end
			end
			if not build.itemsTab.slots[resolvedSlot] then
				error("there is no item slot '" .. tostring(resolvedSlot) .. "'", 0)
			end
			for _, value in ipairs(values) do
				stopReason = Work.Poll()
				if stopReason then break end
				local raw = desc.rawTemplate and renderTemplate(desc.rawTemplate, value)
					or (baseRaw .. "\n" .. renderTemplate(desc.template, value))
				local item, why = parseItemRaw(raw)
				if not item then
					error("PoB can't read the hypothetical item for value " .. tostring(value) .. ": " .. tostring(why), 0)
				end
				local slot = desc.slot or resolvedSlot
				local output = averageCalcOutput(build, profile, { repSlotName = slot, repItem = item })
				if not output then
					error("PoB couldn't calculate the hypothetical item for value " .. tostring(value), 0)
				end
				record(value, statValue(output, stat), {
					hypothetical = true,
					slot = slot,
					itemRaw = raw,
					modLine = desc.rawTemplate and nil or renderTemplate(desc.template, value),
				})
			end
		end)
	elseif desc.kind == "config" then
		method = "temporary Configuration value change with PoB recalculation, restored after sampling (Combat/Uptime state pattern)"
		assumptions[#assumptions + 1] = "Each sample is PoB's own calculation with the named Configuration option set to the sampled value; original settings are restored."
		withSettings(build, settings, function(profile, effectiveScenario)
			scenario = effectiveScenario
			local tab = build.configTab
			local input = tab.configSets[tab.activeConfigSetId].input
			local savedPresent = input[desc.var] ~= nil
			local savedValue = input[desc.var]
			base = statValue(averageMainOutput(build, profile), stat)
			local ok, err = pcall(function()
				for _, rawValue in ipairs(values) do
					stopReason = Work.Poll()
					if stopReason then break end
					local value = coerceSetting(desc.var, rawValue)
					input[desc.var] = value
					recalculate(build)
					local output = averageMainOutput(build, profile)
					record(rawValue, statValue(output, stat), {
						setting = desc.var,
						effectiveValue = value,
					})
				end
			end)
			input[desc.var] = savedPresent and savedValue or nil
			recalculate(build)
			if not ok then
				error(err, 0)
			end
		end)
	elseif desc.kind == "gemLevel" then
		method = "temporary gem level edit through PoB's Skills tab edit path with recalculation, restored after sampling"
		assumptions[#assumptions + 1] = "Each sample changes the gem level, recalculates through PoB, then puts the Skills tab and undo history back."
		local Gems = LoadModule("Ext/Engine/Gems")
		withSettings(build, settings, function(profile, effectiveScenario)
			scenario = effectiveScenario
			local tab = build.skillsTab
			local savedDisplayGroup = tab.displayGroup
			local skills = snapshotSkills(tab)
			local putBack = keepHistory(build)
			base = statValue(averageMainOutput(build, profile), stat)
			local ok, err = pcall(function()
				for _, level in ipairs(values) do
					stopReason = Work.Poll()
					if stopReason then break end
					if type(level) ~= "number" or level ~= m_floor(level) or level < 1 or level > 99 then
						error("gem level must be a whole number from 1 to 99", 0)
					end
					Gems.Edit(build, desc.group, desc.slot, { level = level })
					local output = averageMainOutput(build, profile)
					record(level, statValue(output, stat), {
						gemLevel = level,
						group = desc.group,
						gemSlot = desc.slot,
					})
				end
			end)
			restoreSkills(skills)
			pcall(tab.SetDisplayGroup, tab, savedDisplayGroup)
			restoreSkills(skills)
			putBack()
			recalculate(build)
			if not ok then
				error(err, 0)
			end
		end)
	else
		error("unsupported sensitivity property kind " .. tostring(desc.kind), 0)
	end

	appendAssumptions(assumptions, settings.assumptions)
	appendWarnings(warnings, settings.warnings)
	if settings.hasOverrides then
		assumptions[#assumptions + 1] = "Request settings overrides were applied to every sample and restored afterwards."
	end
	if scenario and scenario.active then
		assumptions[#assumptions + 1] = "Baseline and samples are weighted averages over the build's combat/uptime states (" .. tostring(scenario.states) .. " states)."
	end
	if #samples < 2 then
		warnings[#warnings + 1] = "Fewer than two samples were evaluated; trend or breakpoint conclusions are limited."
	end
	local metricInfo = metricSemantics(build, stat)
	appendWarnings(warnings, metricInfo.warnings)
	local sampled = {
		property = propertyLabel,
		stat = stat,
		base = base,
		samples = samples,
		hypothetical = true,
		method = method,
		assumptions = assumptions,
		warnings = warnings,
		propertyKind = desc.kind,
		metricMetadata = metricInfo,
		scenario = scenario,
		coverage = {
			samplesRequested = #values,
			samplesEvaluated = #samples,
			complete = stopReason == nil,
		},
	}
	if stopReason then
		Work.Mark(sampled, stopReason, { samplesRequested = #values, samplesEvaluated = #samples, complete = false })
	end
	return sampled
end

function Analysis.Sensitivity(build, request)
	local result = sampleProperty(build, request)
	local answer = {
		property = result.property,
		stat = result.stat,
		base = result.base,
		samples = jsonArray(result.samples),
		method = result.method,
		hypothetical = true,
		propertyKind = result.propertyKind,
		metricMetadata = result.metricMetadata,
		assumptions = jsonArray(result.assumptions),
		warnings = jsonArray(result.warnings),
		scenario = result.scenario,
		coverage = result.coverage,
	}
	if result.partial then
		answer.partial = true
		answer.stopReason = result.stopReason
		answer.cancelled = result.cancelled
		answer.timedOut = result.timedOut
	end
	return answer
end

function Analysis.Breakpoints(build, request)
	request = type(request) == "table" and request or { }
	local result = sampleProperty(build, request)
	local ordered = { }
	for index, sample in ipairs(result.samples) do
		ordered[index] = { value = tonumber(sample.value) or 0, metric = tonumber(sample.metric) or 0, original = sample }
	end
	t_sort(ordered, function(a, b)
		if a.value ~= b.value then
			return a.value < b.value
		end
		return false
	end)
	local warnings = { }
	for key, value in ipairs(result.warnings) do
		warnings[key] = value
	end
	local breakpoints = { }
	local discontinuities = { }
	if #ordered < 2 then
		warnings[#warnings + 1] = "At least two samples are needed to infer a breakpoint."
	else
		local scale = 1
		for _, sample in ipairs(ordered) do
			scale = m_max(scale, m_abs(sample.metric))
		end
		local minDelta = tonumber(request.minDelta)
		local tolerance = tonumber(request.tolerance) or 0.15
		local changeFloor = m_max(scale * 1e-9, tonumber(request.minChange) or 0)
		local deltas = { }
		for index = 1, #ordered - 1 do
			deltas[index] = ordered[index + 1].metric - ordered[index].metric
		end
		local function addTransition(entry)
			t_insert(breakpoints, entry)
			t_insert(discontinuities, copyPlain(entry))
		end
		-- Winner: slope changes between successive intervals
		for index = 1, #deltas - 1 do
			local before, after = deltas[index], deltas[index + 1]
			local change = after - before
			local mag = m_max(m_abs(before), m_abs(after), scale * 1e-9)
			local relative = m_abs(change) / mag
			local threshold = (minDelta and m_abs(minDelta) or 0) * 0.5
			if m_abs(change) > m_max(changeFloor, threshold) and (relative >= tolerance or before * after < 0) then
				local first, middle, last = ordered[index], ordered[index + 1], ordered[index + 2]
				local kind
				if m_abs(after) <= changeFloor and m_abs(before) > changeFloor then
					kind = "plateau"
				elseif m_abs(before) <= changeFloor and m_abs(after) > changeFloor then
					kind = "onset"
				elseif before * after < 0 then
					kind = "turning_point"
				else
					kind = "slope_change"
				end
				addTransition({
					kind = kind,
					between = jsonArray({ first.value, last.value }),
					estimate = middle.value,
					precision = (last.value - first.value) / 2,
					deltaBefore = before,
					deltaAfter = after,
					deltaChange = change,
					metricBefore = first.metric,
					metricAt = middle.metric,
					metricAfter = last.metric,
					exact = false,
					note = "bracketed only by the sampled values; sample more finely to narrow it",
				})
			end
		end
		-- Explicit discontinuity threshold: adjacent changes at least minDelta
		if minDelta and minDelta > 0 then
			for index = 1, #deltas do
				local delta = deltas[index]
				if m_abs(delta) >= minDelta then
					local first, last = ordered[index], ordered[index + 1]
					local entry = {
						kind = "step",
						between = jsonArray({ first.value, last.value }),
						estimate = (first.value + last.value) / 2,
						precision = (last.value - first.value) / 2,
						delta = delta,
						metricBefore = first.metric,
						metricAfter = last.metric,
						exact = false,
						note = "step between adjacent samples; not an exact threshold",
					}
					-- Avoid copying the exact same bracket twice
					local duplicate = false
					for _, existing in ipairs(discontinuities) do
						if existing.between[1] <= first.value and existing.between[2] >= last.value and existing.kind ~= "step" then
							duplicate = true
							break
						end
					end
					if not duplicate then
						addTransition(entry)
					end
				end
			end
		end
	end
	warnings[#warnings + 1] = "Breakpoints are brackets between adjacent sampled values, not exact thresholds."
	local method = result.method .. "; breakpoints are brackets inferred from adjacent differences of exact samples without interpolation of extra points"
	local answer = {
		property = result.property,
		stat = result.stat,
		base = result.base,
		samples = jsonArray(result.samples),
		breakpoints = jsonArray(breakpoints),
		discontinuities = jsonArray(discontinuities),
		method = method,
		hypothetical = true,
		metricMetadata = result.metricMetadata,
		assumptions = jsonArray(result.assumptions),
		warnings = jsonArray(warnings),
		scenario = result.scenario,
		coverage = result.coverage,
	}
	if result.partial then
		answer.partial = true
		answer.stopReason = result.stopReason
		answer.cancelled = result.cancelled
		answer.timedOut = result.timedOut
	end
	return answer
end

-- --- isolated change evaluation --------------------------------------------------------------------

local function itemChangeRaw(change)
	return change.raw or (change.item and change.item:BuildRaw())
end

-- Combines overlapping item changes for the same slot. A hypothetical line list applied on top of a
-- concrete candidate item is appended to that item; two concrete replacements for one slot conflict and
-- the later one wins. Every slot appears once so restoration cannot interleave saved ids.
local function combineItemChanges(list)
	local order, bySlot = { }, { }
	for _, change in ipairs(list or { }) do
		if type(change) == "table" and type(change.slot) == "string" then
			local existing = bySlot[change.slot]
			if not existing then
				local copy = shallowCopy(change)
				if change.lines then
					copy.lines = copyPlain(change.lines)
				end
				bySlot[change.slot] = copy
				t_insert(order, change.slot)
			else
				local existingRaw = itemChangeRaw(existing)
				local incomingRaw = itemChangeRaw(change)
				local mergedLines = { }
				for _, line in ipairs(existing.lines or { }) do
					t_insert(mergedLines, line)
				end
				for _, line in ipairs(change.lines or { }) do
					t_insert(mergedLines, line)
				end
				if type(change.lines) == "table" and #change.lines > 0 and existingRaw then
					local raw = existingRaw .. "\n" .. table.concat(change.lines, "\n")
					local item = parseItemRaw(raw)
					if not item then
						error("could not combine overlapping item changes in slot " .. tostring(change.slot), 0)
					end
					bySlot[change.slot] = { slot = change.slot, raw = raw, item = item, lines = #mergedLines > 0 and mergedLines or nil }
				elseif type(existing.lines) == "table" and #existing.lines > 0 and incomingRaw then
					local raw = incomingRaw .. "\n" .. table.concat(existing.lines, "\n")
					local item = parseItemRaw(raw)
					if not item then
						error("could not combine overlapping item changes in slot " .. tostring(change.slot), 0)
					end
					bySlot[change.slot] = { slot = change.slot, raw = raw, item = item, lines = #mergedLines > 0 and mergedLines or nil }
				else
					-- Two concrete items target the same slot: the later action replaces the earlier one.
					local copy = shallowCopy(change)
					if change.lines then
						copy.lines = copyPlain(change.lines)
					end
					bySlot[change.slot] = copy
				end
			end
		end
	end
	local out = { }
	for _, slotName in ipairs(order) do
		t_insert(out, bySlot[slotName])
	end
	return out
end

local function withTempChanges(build, changes, work)
	local itemsTab = build.itemsTab
	local skillsTab = build.skillsTab
	local itemChanges = combineItemChanges(changes.items or { })
	local gemChanges = changes.gems or { }
	local savedSlots = { }
	local tempIds = { }
	local skillsSnapshot = #gemChanges > 0 and snapshotSkills(skillsTab) or nil
	local savedDisplayGroup = skillsTab.displayGroup
	local result
	local ok, err = pcall(function()
		for index, change in ipairs(itemChanges) do
			local slot = itemsTab.slots[change.slot]
			if not slot then
				error("there is no item slot '" .. tostring(change.slot) .. "'", 0)
			end
			local id = -1000000 - index
			while itemsTab.items[id] ~= nil do
				id = id - 1000000
			end
			local item = change.item
			if not item then
				local why
				item, why = parseItemRaw(change.raw)
				if not item then
					error(why or "can't build candidate item", 0)
				end
			end
			local copyRaw = item:BuildRaw()
			local copy = parseItemRaw(copyRaw) or item
			itemsTab.items[id] = copy
			t_insert(savedSlots, { slot = slot, id = slot.selItemId })
			t_insert(tempIds, id)
			slot.selItemId = id
		end
		for _, change in ipairs(gemChanges) do
			local group = skillsTab.socketGroupList[change.group]
			if not group then
				error("there is no skill group " .. tostring(change.group), 0)
			end
			local slot = tonumber(change.slot) or 1
			if slot < 1 or slot > #(group.gemList or { }) then
				error("skill group " .. tostring(change.group) .. " has no gem socket " .. tostring(slot), 0)
			end
			local instance = change.instance
			local copy = shallowCopy(instance)
			copy.gemData = instance.gemData
			copy.grantedEffect = instance.grantedEffect
			group.gemList[slot] = copy
		end
		result = work()
	end)
	for _, saved in ipairs(savedSlots) do
		saved.slot.selItemId = saved.id
	end
	for _, id in ipairs(tempIds) do
		itemsTab.items[id] = nil
	end
	if skillsSnapshot then
		restoreSkills(skillsSnapshot)
		pcall(skillsTab.SetDisplayGroup, skillsTab, savedDisplayGroup)
		restoreSkills(skillsSnapshot)
	end
	if not ok then
		error(err, 0)
	end
	return result
end

local function nodeObjectMap(build, source)
	local out = { }
	for key, value in pairs(source or { }) do
		if type(key) == "table" then
			out[key] = value
		else
			local id = tonumber(key)
			local node = id and build.spec.nodes[id]
			if not node then
				error("unknown passive node " .. tostring(key), 0)
			end
			out[node] = value
		end
	end
	return out
end

local function evaluateChanges(build, changes, objectives)
	changes = changes or { }
	local settings = changes.settings
	return withSettings(build, settings, function(profile, scenario)
		local override = { }
		if changes.nodes and next(changes.nodes) ~= nil then
			override.addNodes = nodeObjectMap(build, changes.nodes)
		end
		if changes.removeNodes and next(changes.removeNodes) ~= nil then
			override.removeNodes = nodeObjectMap(build, changes.removeNodes)
		end
		return withTempChanges(build, changes, function()
			local Combat = LoadModule("Ext/Engine/Combat")
			local outputs, weights, combatScenario = Combat.OutputStates(build, profile, function()
				local calcFunc = getCalculator(build)
				local output = calcFunc(override or { })
				if not output then
					error("PoB couldn't calculate this change package", 0)
				end
				return output
			end)
			local output = combatScenario and combatScenario.active and Combat.AverageOutputs(outputs, weights) or outputs[1]
			if not output then
				error("PoB couldn't calculate this change package", 0)
			end
			local metrics = { }
			local metricMetadata = { }
			for _, objective in ipairs(objectives) do
				metrics[objective] = statValue(output, objective)
				metricMetadata[objective] = metricSemantics(build, objective, { group = override.mainSocketGroup })
			end
			return {
				metrics = metrics,
				output = output,
				outputs = outputs,
				weights = weights,
				metricMetadata = metricMetadata,
				scenario = combatScenario or scenario,
			}
		end)
	end)
end

-- --- bounded search --------------------------------------------------------------------------------

local function cleanCurrency(value)
	if type(value) == "string" then
		local text = value:gsub("^%s+", ""):gsub("%s+$", "")
		if text ~= "" then
			return text
		end
	end
	return nil
end

local function normalizeAmountInfo(value, fallbackCurrency, label)
	fallbackCurrency = cleanCurrency(fallbackCurrency)
	if type(value) == "table" then
		local inner = type(value.price) == "table" and value.price or nil
		local knownFlag = value.known
		if inner and inner.known ~= nil then
			knownFlag = inner.known
		end
		local unpriced = value.unpriced == true or value.priceKnown == false
			or (inner and (inner.unpriced == true or inner.priceKnown == false))
		local currency = cleanCurrency(inner and (inner.currency or inner.currencyName or inner.option))
			or cleanCurrency(value.currency or value.currencyName or value.option) or fallbackCurrency
		if knownFlag == false or unpriced then
			return {
				amount = nil,
				currency = currency,
				known = false,
				reason = value.reason or (inner and inner.reason) or "marked unknown",
			}
		end
		local raw
		if inner then
			raw = inner.amount
			if raw == nil then raw = inner.value end
			if raw == nil then raw = inner.price end
		else
			raw = value.amount
			if raw == nil then raw = value.value end
			if raw == nil then raw = value.cost end
			if raw == nil and type(value.price) == "number" then raw = value.price end
		end
		if raw == nil then
			return {
				amount = nil,
				currency = currency and tostring(currency) or nil,
				known = false,
				reason = value.reason or "missing amount",
			}
		end
		value = { amount = raw, currency = currency, known = true }
	elseif type(value) == "string" and not tonumber(value) then
		local amountText, currencyText = value:match("^%s*([%d]+%.?[%d]*)%s+([%a][%w_]*).*$")
		if not amountText then
			return { amount = nil, currency = fallbackCurrency, known = false, reason = "price text isn't numeric" }
		end
		value = { amount = tonumber(amountText), currency = currencyText or fallbackCurrency, known = true }
	end
	local Planner = loadOptionalModule("Ext/Engine/Planner")
	if Planner and type(Planner.NormalizeAmount) == "function" then
		local ok, info = pcall(Planner.NormalizeAmount, value, fallbackCurrency, label or "amount")
		if not ok then
			error(info, 0)
		end
		return info
	end
	local amount
	local currency = fallbackCurrency
	if type(value) == "table" then
		amount = tonumber(value.amount ~= nil and value.amount or value.value)
		currency = value.currency or value.currencyName or fallbackCurrency
		if value.known == false then
			return { amount = nil, currency = currency, known = false }
		end
	else
		amount = tonumber(value)
	end
	if amount == nil then
		return { amount = nil, currency = currency, known = false }
	end
	if not isFinite(amount) or amount < 0 then
		error(((label or "amount") .. " must be a finite non-negative number, not '" .. tostring(amount) .. "'"), 0)
	end
	return { amount = amount, currency = currency, known = true }
end

local function lookupPrice(prices, keys)
	if type(prices) ~= "table" then
		return { amount = nil, currency = nil, known = false }
	end
	for _, key in ipairs(keys or { }) do
		if key ~= nil then
			local value = prices[key]
			if value == nil then
				value = prices[tostring(key)]
			end
			if value ~= nil then
				local info = normalizeAmountInfo(value, nil, "price for " .. tostring(key))
				if info.known then
					return info
				end
			end
		end
	end
	return { amount = nil, currency = nil, known = false }
end

local function priceInfo(request, keys)
	local prices = request and request.prices
	local info = lookupPrice(prices, keys)
	if info.known then
		return info.amount, info.currency
	end
	return nil, nil
end

local function itemEntrySource(entry)
	local source = entry.source or entry.provenanceSource
	if type(entry.provenance) == "table" and entry.provenance.source then
		source = source or entry.provenance.source
	end
	if source ~= nil then
		return tostring(source)
	end
	if entry.location ~= nil or entry.equipped ~= nil or entry.spare ~= nil then
		return "owned"
	end
	if entry.listingLink ~= nil or entry.availability ~= nil or entry.priceKnown ~= nil
		or entry.unpriced ~= nil or entry.queryId ~= nil or entry.itemId ~= nil
		or entry.priceType ~= nil or type(entry.listing) == "table" then
		return "listing"
	end
	if entry.probability ~= nil or entry.action ~= nil or entry.method ~= nil
		or (type(entry.properties) == "table" and type(entry.properties.raw) == "string") then
		return "crafting"
	end
	for _, key in ipairs({ "item", "outcome", "result", "state" }) do
		local nested = entry[key]
		if type(nested) == "table" and (nested.probability ~= nil or nested.action ~= nil
			or nested.method ~= nil or (type(nested.properties) == "table" and type(nested.properties.raw) == "string")) then
			return "crafting"
		end
	end
	if type(entry.item) == "table" and (type(entry.item.typeLine) == "string" or type(entry.item.baseType) == "string") then
		return "listing"
	end
	return "supplied"
end

local function itemEntryMeta(entry, item, key, slot, pricesRequest)
	local source = itemEntrySource(entry)
	local inputKind
	if source == "build" or source == "import" or source == "shared" or source == "owned" then
		inputKind = "owned"
	elseif source == "listing" then
		inputKind = "listing"
	elseif source == "crafting" then
		inputKind = "crafting"
	else
		inputKind = "supplied"
	end
	local listing = type(entry.listing) == "table" and entry.listing or nil
	local currencyHint = cleanCurrency(entry.currency) or cleanCurrency(entry.currencyName)
		or cleanCurrency(entry.costCurrency) or cleanCurrency(entry.priceCurrency)
	if listing then
		if type(listing.price) == "table" then
			currencyHint = currencyHint or cleanCurrency(listing.price.currency) or cleanCurrency(listing.price.currencyName)
		elseif type(listing.price) == "string" then
			local _, parsedCurrency = tostring(listing.price):match("^%s*([%d%.]+)%s+([%a][%w_]*)")
			currencyHint = currencyHint or cleanCurrency(parsedCurrency)
		end
		if type(entry.price) == "table" then
			currencyHint = currencyHint or cleanCurrency(entry.price.currency) or cleanCurrency(entry.price.currencyName)
		end
	end
	local explicitUnknown = entry.priceKnown == false or entry.unpriced == true
		or entry.costKnown == false
	local explicitPrice = nil
	local explicitPresent = false
	if entry.cost ~= nil then
		explicitPrice = entry.cost
		explicitPresent = true
		if type(entry.cost) == "table" then
			currencyHint = currencyHint or entry.cost.currency or entry.cost.currencyName
		end
	elseif entry.price ~= nil then
		explicitPrice = entry.price
		explicitPresent = true
	elseif listing and listing.price ~= nil then
		explicitPrice = listing.price
		explicitPresent = true
	elseif entry.amount ~= nil or currencyHint ~= nil or entry.priceKnown ~= nil or entry.unpriced ~= nil then
		explicitPresent = true
		if explicitUnknown then
			explicitPrice = { amount = nil, currency = currencyHint, known = false }
		elseif entry.amount ~= nil then
			explicitPrice = { amount = entry.amount, currency = currencyHint, known = true }
		else
			explicitPrice = { amount = nil, currency = currencyHint, known = false }
		end
	end
	local info
	if explicitUnknown then
		local currency = currencyHint
		if type(explicitPrice) == "table" then
			local inner = type(explicitPrice.price) == "table" and explicitPrice.price or explicitPrice
			currency = currency or cleanCurrency(inner.currency) or cleanCurrency(inner.currencyName)
		end
		info = { amount = nil, currency = cleanCurrency(currency), known = false, reason = entry.priceReason or entry.reason or "price is marked unknown" }
	elseif explicitPresent then
		info = normalizeAmountInfo(explicitPrice, currencyHint, "item price")
	else
		info = lookupPrice(pricesRequest and pricesRequest.prices, {
			key, entry.key, entry.name, item and item.name, item and item.baseName,
			type(entry.properties) == "table" and entry.properties.name or nil,
			type(entry.item) == "table" and entry.item.name or nil,
			type(entry.item) == "table" and entry.item.base or nil,
			entry.id and ("id:" .. tostring(entry.id)) or nil, slot,
		})
	end
	local priceOut = nil
	if info.known then
		if type(entry.price) == "table" and entry.price.known ~= false then
			priceOut = copyPlain(entry.price)
			priceOut.amount = info.amount
			priceOut.currency = info.currency
			priceOut.known = true
		elseif type(listing) == "table" and type(listing.price) == "table" and listing.price.known ~= false then
			priceOut = copyPlain(listing.price)
			priceOut.amount = info.amount
			priceOut.currency = info.currency
			priceOut.known = true
		else
			priceOut = { amount = info.amount, currency = info.currency, known = true }
			if entry.priceType then
				priceOut.type = entry.priceType
			end
		end
	end
	local availability = nil
	if type(entry.availability) == "table" then
		availability = copyPlain(entry.availability)
	elseif listing and (listing.account ~= nil or listing.indexed ~= nil or listing.stash ~= nil or listing.whisper ~= nil) then
		local account = type(listing.account) == "table" and listing.account or nil
		local stash = type(listing.stash) == "table" and listing.stash or nil
		availability = {
			account = (account and account.name) or listing.trader,
			indexed = listing.indexed,
			stash = stash and stash.name or nil,
			stashX = stash and stash.x or nil,
			stashY = stash and stash.y or nil,
			whisper = listing.whisper,
			online = account and account.online or nil,
		}
	end
	if availability == nil and inputKind == "owned" then
		availability = {
			owned = true,
			source = source,
			location = entry.location,
			equipped = entry.equipped,
			spare = entry.spare,
			id = entry.id,
		}
	end
	local provenance = type(entry.provenance) == "table" and copyPlain(entry.provenance) or { }
	local function put(name, value)
		if value ~= nil then provenance[name] = value end
	end
	put("source", source)
	put("inputKind", inputKind)
	put("id", entry.id)
	put("itemId", entry.itemId)
	put("queryId", entry.queryId)
	put("listingLink", entry.listingLink)
	put("account", entry.account or (availability and availability.account))
	put("indexed", entry.indexed or (availability and availability.indexed))
	put("location", entry.location)
	put("equipped", entry.equipped)
	put("spare", entry.spare)
	put("action", entry.action)
	put("method", entry.method)
	put("ruleStatus", entry.ruleStatus)
	put("ruleVerified", entry.ruleVerified)
	put("hypothetical", entry.hypothetical)
	put("probability", entry.probability)
	if type(entry.path) == "table" then put("path", copyPlain(entry.path)) end
	if type(entry.warnings) == "table" then put("warnings", copyPlain(entry.warnings)) end
	if type(entry.missing) == "table" then put("missing", copyPlain(entry.missing)) end
	return {
		cost = info.known and info.amount or nil,
		currency = info.currency,
		costKnown = info.known and true or false,
		price = priceOut,
		priceReason = info.known and nil or (info.reason or "price is unknown"),
		source = source,
		inputKind = inputKind,
		availability = availability,
		provenance = provenance,
		listingLink = entry.listingLink,
		queryId = entry.queryId,
		account = entry.account or (availability and availability.account),
		indexed = entry.indexed or (availability and availability.indexed),
	}
end

local function expandItemEntries(list, out, depth)
	depth = depth or 0
	if type(list) ~= "table" or depth > 4 then
		return
	end
	for _, entry in ipairs(list) do
		if type(entry) == "table" and entry.raw == nil and entry.text == nil then
			if type(entry.rows) == "table" and type(entry.typeLine) ~= "string" and type(entry.baseType) ~= "string" then
				expandItemEntries(entry.rows, out, depth + 1)
			elseif type(entry.result) == "table" and type(entry.typeLine) ~= "string" and type(entry.baseType) ~= "string" then
				expandItemEntries(entry.result, out, depth + 1)
			elseif type(entry.listings) == "table" then
				expandItemEntries(entry.listings, out, depth + 1)
			elseif type(entry.outcomes) == "table" then
				local parent = shallowCopy(entry)
				parent.outcomes = nil
				parent.partialOutcomes = nil
				local wrapped = { }
				for _, outcome in ipairs(entry.outcomes) do
					if type(outcome) == "table" then
						local merged = shallowCopy(outcome)
						for name, value in pairs(parent) do
							if merged[name] == nil then merged[name] = value end
						end
						t_insert(wrapped, merged)
					end
				end
				expandItemEntries(wrapped, out, depth + 1)
			elseif type(entry.partialOutcomes) == "table" then
				local parent = shallowCopy(entry)
				parent.outcomes = nil
				parent.partialOutcomes = nil
				local wrapped = { }
				for _, outcome in ipairs(entry.partialOutcomes) do
					if type(outcome) == "table" then
						local merged = shallowCopy(outcome)
						for name, value in pairs(parent) do
							if merged[name] == nil then merged[name] = value end
						end
						t_insert(wrapped, merged)
					end
				end
				expandItemEntries(wrapped, out, depth + 1)
			else
				t_insert(out, entry)
			end
		else
			t_insert(out, entry)
		end
	end
end

local function entryList(value)
	if type(value) ~= "table" then
		return { }
	end
	if #value > 0 then
		return value
	end
	if value.raw ~= nil or value.text ~= nil or value.item ~= nil or value.typeLine ~= nil
		or value.baseType ~= nil or value.rows ~= nil or value.result ~= nil
		or value.listings ~= nil or value.outcomes ~= nil or value.partialOutcomes ~= nil then
		return { value }
	end
	return { }
end

local function normalizeItemCandidate(build, rawEntry, index, pricesRequest, category)
	local entry = rawEntry
	if type(entry) == "string" then
		entry = { raw = entry }
	end
	if type(entry) ~= "table" then
		return nil, "item candidate is not text or a table"
	end
	local item, why = resolveItemRef(build, entry)
	if not item then
		return nil, why
	end
	if entry.source == nil and item and build and build.itemsTab and item.id ~= nil
		and build.itemsTab.items[item.id] == item then
		entry = shallowCopy(entry)
		entry.source = "build"
		if entry.location == nil then
			local okSlot, slotObj = pcall(function()
				return build.itemsTab:GetEquippedSlotForItem(item)
			end)
			if okSlot and slotObj and slotObj.slotName then
				entry.location = slotObj.slotName
				entry.equipped = true
				entry.spare = false
			else
				entry.location = "Items tab"
				entry.equipped = false
				entry.spare = true
			end
		end
	end
	local nestedMeta = nil
	for _, key in ipairs({ "item", "outcome", "result", "state" }) do
		local nested = entry[key]
		if type(nested) == "table" and (nested.probability ~= nil or nested.action ~= nil
			or nested.method ~= nil or (type(nested.properties) == "table" and type(nested.properties.raw) == "string")) then
			nestedMeta = nested
			break
		end
	end
	if nestedMeta then
		local merged = shallowCopy(entry)
		for _, key in ipairs({
			"cost", "currency", "costCurrency", "costKnown", "priceKnown", "price",
			"probability", "action", "method", "ruleStatus", "ruleVerified",
			"hypothetical", "conditional", "notes",
		}) do
			if merged[key] == nil and nestedMeta[key] ~= nil then
				merged[key] = nestedMeta[key]
			end
		end
		entry = merged
	end
	local raw = extractItemRaw(entry)
	if type(raw) ~= "string" or raw == "" then
		raw = item:BuildRaw()
	end
	local slot = entry.slot
	if not slot then
		local ok, primary = pcall(function()
			return item:GetPrimarySlot()
		end)
		slot = (ok and primary and build.itemsTab and build.itemsTab.slots[primary]) and primary or defaultSlotName(build, nil, item)
	end
	local key = entry.key or entry.id or entry.name or item.name or ((category or "item") .. " " .. index)
	local meta = itemEntryMeta(entry, item, key, slot, pricesRequest)
	local crafting = category == "crafting"
	return {
		kind = crafting and "crafting" or "items",
		id = tostring(key),
		name = entry.name or item.name or ((category or "item") .. " " .. index),
		slot = slot,
		raw = raw,
		item = item,
		cost = meta.cost,
		currency = meta.currency,
		costKnown = meta.costKnown,
		priceKnown = meta.costKnown,
		price = meta.price,
		priceReason = meta.priceReason,
		source = meta.source,
		inputKind = meta.inputKind,
		availability = meta.availability,
		provenance = meta.provenance,
		listingLink = meta.listingLink,
		queryId = meta.queryId,
		account = meta.account,
		indexed = meta.indexed,
		conditional = entry.conditional or (crafting and true or nil),
		notes = entry.notes,
		probability = entry.probability,
		action = entry.action,
		method = entry.method,
		ruleStatus = entry.ruleStatus,
		ruleVerified = entry.ruleVerified,
		hypothetical = entry.hypothetical,
	}
end

local function lockedCategories(request)
	local locked = { }
	local source = request.locked
	if type(source) == "table" then
		for _, value in ipairs(source) do
			if type(value) == "string" then
				locked[normalizeName(value)] = true
			end
		end
		for key, value in pairs(source) do
			if type(key) == "string" and value == true then
				locked[normalizeName(key)] = true
			end
		end
	end
	return locked
end

local function categoryLocked(locked, name)
	local norm = normalizeName(name)
	return locked[norm] == true or locked[norm .. "s"] == true or (norm:sub(-1) == "s" and locked[norm:sub(1, -2)] == true)
end

local function normalizeObjectives(request)
	local raw = request.objectives or request.stat or "CombinedDPS"
	if type(raw) == "string" then
		raw = { raw }
	end
	local objectives = { }
	local labels = { }
	for index, entry in ipairs(raw) do
		if type(entry) == "table" then
			local stat = entry.stat or entry.id or entry.name
			if stat then
				t_insert(objectives, stat)
				labels[stat] = entry.label or stat
			end
		elseif type(entry) == "string" then
			t_insert(objectives, entry)
			labels[entry] = entry
		end
	end
	if #objectives == 0 then
		t_insert(objectives, "CombinedDPS")
		labels.CombinedDPS = "CombinedDPS"
	end
	return objectives, labels
end

local function prepareSearchCandidates(build, request, warnings)
	local candidates = type(request.candidates) == "table" and request.candidates or { }
	local pricesRequest = { prices = request.prices }
	local all = { }
	local counts = { items = 0, gems = 0, nodes = 0, settings = 0, crafting = 0 }
	local function add(category, op)
		counts[category] = counts[category] + 1
		op.category = category
		op.uid = category .. ":" .. counts[category]
		t_insert(all, op)
	end

	-- items (supplied items, listing rows/wrappers, owned rows and crafting outcomes share this path)
	local itemInputs = { }
	if candidates.items ~= nil then
		expandItemEntries(entryList(candidates.items), itemInputs)
	end
	if candidates.listings ~= nil then
		expandItemEntries(entryList(candidates.listings), itemInputs)
	end
	if candidates.owned ~= nil then
		expandItemEntries(entryList(candidates.owned), itemInputs)
	end
	if request.listings ~= nil then
		expandItemEntries(entryList(request.listings), itemInputs)
	end
	if request.owned ~= nil then
		expandItemEntries(entryList(request.owned), itemInputs)
	end
	for index, rawEntry in ipairs(itemInputs) do
		local op, why = normalizeItemCandidate(build, rawEntry, index, pricesRequest, "items")
		if op then
			add("items", op)
		else
			warnings[#warnings + 1] = "items candidate " .. tostring(index) .. " skipped: " .. tostring(why)
		end
	end

	-- gems
	local Gems = LoadModule("Ext/Engine/Gems")
	if type(candidates.gems) == "table" then
		for index, rawEntry in ipairs(candidates.gems) do
			local entry = rawEntry
			if type(entry) == "string" then
				entry = { gemId = entry }
			end
			if type(entry) == "table" then
				local gemId = entry.gemId or entry.id or entry.gem
				if not gemId and entry.name and build.data and build.data.gems then
					for id, gemData in pairs(build.data.gems) do
						if gemData.name == entry.name then
							gemId = id
							break
						end
					end
				end
				local gemData = type(gemId) == "string" and build.data.gems[gemId]
				if gemData then
					local group = tonumber(entry.group) or build.mainSocketGroup or 1
					local slot = tonumber(entry.slot) or 1
					local groupObj = build.skillsTab.socketGroupList[group]
					if groupObj and groupObj.gemList and groupObj.gemList[slot] then
						local level = entry.level or "max"
						local ok, instance = pcall(Gems.Instance, build, gemData.id, level)
						if ok and instance then
							if entry.quality ~= nil then
								instance.quality = tonumber(entry.quality) or instance.quality
							end
							if entry.enabled ~= nil then
								instance.enabled = entry.enabled and true or false
							end
							local key = entry.key or entry.id or (gemData.id .. ":" .. tostring(group) .. ":" .. tostring(slot))
							local cost, currency = tonumber(entry.cost), entry.currency
							if cost == nil then
								cost, currency = priceInfo(pricesRequest, { key, gemData.id, gemData.name })
							end
							add("gems", {
								kind = "gems",
								id = tostring(key),
								name = gemData.name .. " (level " .. tostring(instance.level) .. ")",
								gemId = gemData.id,
								group = group,
								slot = slot,
								instance = instance,
								level = instance.level,
								quality = instance.quality,
								enabled = entry.enabled,
								cost = cost,
								currency = currency,
								conditional = entry.conditional,
							})
						else
							warnings[#warnings + 1] = "gems candidate " .. tostring(index) .. " skipped: " .. tostring(instance)
						end
					else
						warnings[#warnings + 1] = "gems candidate " .. tostring(index) .. " skipped: no skill group/socket " .. tostring(group) .. "/" .. tostring(slot)
					end
				else
					warnings[#warnings + 1] = "gems candidate " .. tostring(index) .. " skipped: unknown gem " .. tostring(gemId)
				end
			end
		end
	end

	-- nodes
	if type(candidates.nodes) == "table" then
		for index, rawEntry in ipairs(candidates.nodes) do
			local entry = rawEntry
			if type(entry) == "number" then
				entry = { id = entry }
			elseif type(entry) == "string" and tonumber(entry) then
				entry = { id = tonumber(entry) }
			end
			if type(entry) == "table" then
				local nodeId = tonumber(entry.id or entry.nodeId)
				local node = nodeId and build.spec.nodes[nodeId]
				if node then
					local isRemove = entry.remove == true or entry.kind == "removeNode"
					if node.alloc and not isRemove then
						warnings[#warnings + 1] = "nodes candidate " .. tostring(index) .. " already allocated: " .. tostring(node.dn or nodeId)
					elseif isRemove and not node.alloc then
						warnings[#warnings + 1] = "nodes candidate " .. tostring(index) .. " is not allocated, so it cannot be removed: " .. tostring(node.dn or nodeId)
					else
						local key = entry.key or entry.id or ("node:" .. tostring(nodeId))
						local cost, currency = tonumber(entry.cost), entry.currency
						if cost == nil then
							cost, currency = priceInfo(pricesRequest, { key, "node:" .. tostring(nodeId), node.dn })
						end
						add("nodes", {
							kind = isRemove and "removeNode" or "node",
							id = tostring(key),
							name = node.dn or ("Node " .. tostring(nodeId)),
							nodeId = nodeId,
							points = tonumber(entry.points) or 1,
							cost = cost,
							currency = currency,
							conditional = entry.conditional,
						})
					end
				else
					warnings[#warnings + 1] = "nodes candidate " .. tostring(index) .. " skipped: unknown node " .. tostring(nodeId)
				end
			end
		end
	end

	-- settings
	if type(candidates.settings) == "table" then
		local function addSetting(entry, var, value)
			local varData = optionOf(var)
			if not varData then
				warnings[#warnings + 1] = "settings candidate skipped: unknown option " .. tostring(var)
				return
			end
			local ok, checked = pcall(coerceSetting, var, value)
			if not ok then
				warnings[#warnings + 1] = "settings candidate skipped: " .. tostring(checked)
				return
			end
			local key = tostring(entry.key or (var .. "=" .. tostring(checked)))
			local cost, currency = tonumber(entry.cost), entry.currency
			if cost == nil then
				cost, currency = priceInfo(pricesRequest, { key, var })
			end
			add("settings", {
				kind = "setting",
				id = key,
				name = var .. " = " .. tostring(checked),
				var = var,
				value = checked,
				cost = cost,
				currency = currency,
				conditional = entry.conditional,
			})
		end
		if candidates.settings.config ~= nil or candidates.settings.combat ~= nil
			or candidates.settings.uptimes ~= nil or candidates.settings.operations ~= nil then
			local parsed = resolveSettings(build, candidates.settings)
			appendWarnings(warnings, parsed.warnings)
			for var, value in pairs(parsed.config) do
				addSetting({ }, var, value)
			end
			if parsed.profile then
				local Combat = LoadModule("Ext/Engine/Combat")
				for var, value in pairs(Combat.Overrides(parsed.profile)) do
					addSetting({ }, var, value)
				end
			end
			if parsed.uptimes ~= nil then
				warnings[#warnings + 1] = "candidates.settings.uptimes is a scenario, not a single setting candidate; pass it in request.settings or list explicit setting candidates instead."
			end
		else
			local settingsIsList = false
			for _ in ipairs(candidates.settings) do
				settingsIsList = true
				break
			end
			if not settingsIsList then
				for var, value in pairs(candidates.settings) do
					if var ~= "cost" and var ~= "currency" and var ~= "conditional" then
						addSetting({ }, var, value)
					end
				end
			else
				for index, rawEntry in ipairs(candidates.settings) do
					if type(rawEntry) == "table" then
						if rawEntry.var then
							if type(rawEntry.values) == "table" then
								for valueIndex, value in ipairs(rawEntry.values) do
									addSetting({
										key = rawEntry.key and (rawEntry.key .. ":" .. tostring(valueIndex)) or nil,
										cost = rawEntry.cost,
										currency = rawEntry.currency,
										conditional = rawEntry.conditional,
									}, rawEntry.var, value)
								end
							else
								addSetting(rawEntry, rawEntry.var, rawEntry.value)
							end
						else
							for var, value in pairs(rawEntry) do
								if var ~= "cost" and var ~= "currency" and var ~= "conditional" then
									addSetting(rawEntry, var, value)
								end
							end
						end
					end
				end
			end
		end
	end

	-- crafting outcomes are candidate items with a conditional route note
	local craftingSource = candidates.crafting
	if craftingSource == nil then
		craftingSource = request.crafting
	end
	if craftingSource ~= nil then
		local craftingInputs = { }
		expandItemEntries(entryList(craftingSource), craftingInputs)
		for index, rawEntry in ipairs(craftingInputs) do
			local op, why = normalizeItemCandidate(build, rawEntry, index, pricesRequest, "crafting")
			if op then
				op.name = op.name or ("crafting outcome " .. index)
				add("crafting", op)
			else
				warnings[#warnings + 1] = "crafting candidate " .. tostring(index) .. " skipped: " .. tostring(why)
			end
		end
	end

	return all, counts
end

local function operationSummary(op, build)
	local summary = {
		kind = op.kind,
		id = op.id,
		name = op.name,
		slot = op.slot,
		gemId = op.gemId,
		group = op.group,
		nodeId = op.nodeId,
		points = op.points,
		var = op.var,
		value = op.value,
		cost = op.cost,
		currency = op.currency,
		category = op.category,
		conditional = op.conditional,
		raw = op.raw,
		level = op.level,
		quality = op.quality,
		enabled = op.enabled,
		notes = op.notes,
		probability = op.probability,
		source = op.source,
		inputKind = op.inputKind,
		costKnown = op.costKnown,
		priceKnown = op.priceKnown,
		price = op.price and copyPlain(op.price) or nil,
		priceReason = op.priceReason,
		availability = op.availability and copyPlain(op.availability) or nil,
		provenance = op.provenance and copyPlain(op.provenance) or nil,
		listingLink = op.listingLink,
		queryId = op.queryId,
		account = op.account,
		indexed = op.indexed,
		action = op.action,
		method = op.method,
		ruleStatus = op.ruleStatus,
		ruleVerified = op.ruleVerified,
		hypothetical = op.hypothetical,
	}
	if op.kind == "node" or op.kind == "removeNode" then
		local node = op.nodeId and build and build.spec and build.spec.nodes[op.nodeId]
		if node then
			summary.nodeName = node.dn
			summary.nodePath = jsonArray({ })
			for _, pathNode in ipairs(node.path or { }) do
				t_insert(summary.nodePath, pathNode.id or pathNode)
			end
			if node.pathRoot then
				summary.pathRootId = node.pathRoot.id or node.pathRoot
			end
		end
	end
	return summary
end

local function operationConflicts(op, selected)
	for _, other in ipairs(selected) do
		if (op.kind == "items" or op.kind == "crafting") and (other.kind == "items" or other.kind == "crafting") then
			if op.slot == other.slot then
				return true
			end
		elseif op.kind == "gems" and other.kind == "gems" then
			if op.group == other.group and op.slot == other.slot then
				return true
			end
		elseif op.kind == "setting" and other.kind == "setting" then
			if op.var == other.var then
				return true
			end
		elseif (op.kind == "node" or op.kind == "removeNode") and (other.kind == "node" or other.kind == "removeNode") then
			if op.nodeId == other.nodeId then
				return true
			end
		end
	end
	return false
end

local function buildPackageChanges(selected)
	local changes = { settings = { }, items = { }, gems = { }, nodes = { }, removeNodes = { } }
	local conditional = false
	for _, op in ipairs(selected) do
		if op.kind == "items" or op.kind == "crafting" then
			t_insert(changes.items, { slot = op.slot, item = op.item, raw = op.raw })
		elseif op.kind == "gems" then
			t_insert(changes.gems, { group = op.group, slot = op.slot, instance = op.instance })
		elseif op.kind == "node" then
			changes.nodes[op.nodeId] = true
		elseif op.kind == "removeNode" then
			changes.removeNodes[op.nodeId] = true
		elseif op.kind == "setting" then
			changes.settings[op.var] = op.value
		end
		if op.conditional then
			conditional = true
		end
	end
	return changes, conditional
end

local function normalizeBudget(request)
	request = type(request) == "table" and request or { }
	local raw = request.budget
	local amount, currency
	if raw ~= nil then
		if type(raw) == "table" then
			amount = tonumber(raw.amount ~= nil and raw.amount or raw.value)
			currency = raw.currency or raw.currencyName or request.currency or request.budgetCurrency
		else
			amount = tonumber(raw)
			currency = request.currency or request.budgetCurrency
		end
		if not isFinite(amount) or amount < 0 then
			error("search 'budget' must be a non-negative number (or { amount, currency })", 0)
		end
	else
		currency = request.currency or request.budgetCurrency
	end
	currency = currency and tostring(currency) or nil
	if currency == "" then
		currency = nil
	end
	local Planner = loadOptionalModule("Ext/Engine/Planner")
	local rates = { }
	local rateSource = {
		base = request.baseCurrency or request.base or currency,
		baseCurrency = request.baseCurrency or request.base or currency,
		priceSource = request.priceSource or request.marketSource or request.source,
		source = request.priceSource or request.marketSource or request.source,
		observedAt = request.observedAt or request.timestamp or request.updatedAt,
		depth = request.depth,
	}
	if request.currencyRates ~= nil then
		rateSource.currencyRates = request.currencyRates
	end
	if request.conversionRates ~= nil then
		if rateSource.currencyRates == nil then
			rateSource.currencyRates = request.conversionRates
		else
			rateSource.conversions = request.conversionRates
		end
	end
	if request.rates ~= nil then
		rateSource.rates = request.rates
	end
	if request.observedRates ~= nil then
		rateSource.observedRates = request.observedRates
	end
	if request.conversions ~= nil then
		rateSource.conversions = request.conversions
	end
	if Planner and type(Planner.NormalizeRates) == "function" then
		local ok, normalized = pcall(Planner.NormalizeRates, rateSource, currency)
		if not ok then
			error(normalized, 0)
		end
		rates = normalized or { }
	else
		local source = request.currencyRates or request.conversionRates or request.rates
		if type(source) == "table" then
			for from, entry in pairs(source) do
				local fromKey, toKey = tostring(from):match("^([^:]+):(.+)$")
				if fromKey then
					local rateValue = type(entry) == "table" and tonumber(entry.rate or entry.value) or tonumber(entry)
					if rateValue then
						t_insert(rates, { from = fromKey, to = toKey, rate = rateValue })
					end
				elseif type(entry) == "table" then
					local rateValue = tonumber(entry.rate or entry.value)
					if rateValue then
						t_insert(rates, { from = tostring(from), to = entry.to or entry.currency or currency, rate = rateValue })
					end
				elseif tonumber(entry) then
					t_insert(rates, { from = tostring(from), to = currency, rate = tonumber(entry) })
				end
			end
		end
	end
	return amount, currency, rates
end

local function sameCurrencyName(a, b)
	if a == nil or b == nil then
		return false
	end
	return tostring(a):lower() == tostring(b):lower()
end

local function convertWithRates(amount, fromCurrency, toCurrency, rates)
	local Planner = loadOptionalModule("Ext/Engine/Planner")
	if Planner and type(Planner.ConvertAmount) == "function" then
		local ok, converted, conversion, reason = pcall(Planner.ConvertAmount, amount, fromCurrency, toCurrency, rates)
		if not ok then
			return nil, nil, tostring(converted)
		end
		return converted, conversion, reason
	end
	for _, rate in ipairs(rates or { }) do
		if sameCurrencyName(rate.from, fromCurrency) and sameCurrencyName(rate.to, toCurrency) then
			local converted = amount * rate.rate
			return converted, {
				from = fromCurrency, to = toCurrency, amount = converted,
				rate = rate.rate, inverted = false, observedRate = copyPlain(rate),
			}, nil
		elseif sameCurrencyName(rate.from, toCurrency) and sameCurrencyName(rate.to, fromCurrency) then
			local effectiveRate = 1 / rate.rate
			local converted = amount * effectiveRate
			return converted, {
				from = fromCurrency, to = toCurrency, amount = converted,
				rate = effectiveRate, inverted = true, observedRate = copyPlain(rate),
			}, nil
		end
	end
	return nil, nil, ("no observed conversion rate from %s to %s"):format(tostring(fromCurrency), tostring(toCurrency))
end

local function packageCostInfo(selected, budgetCurrency, rates)
	local byCurrency = { }
	local priced = true
	local unknownReasons = { }
	local unknownOperations = { }
	for _, op in ipairs(selected) do
		local free = op.kind == "node" or op.kind == "removeNode" or op.kind == "setting" or op.kind == "config"
		local knownFlag = op.costKnown
		if knownFlag == nil then
			knownFlag = op.priceKnown
		end
		if isFinite(op.cost) then
			if op.cost < 0 then
				error("package cost must be a finite non-negative number", 0)
			end
			if knownFlag == false then
				priced = false
				local reason = op.priceReason or "price is marked unknown"
				t_insert(unknownOperations, { id = op.id, kind = op.kind, reason = reason })
				pushUnique(unknownReasons, reason)
			else
				local key = op.currency ~= nil and tostring(op.currency) or "unspecified"
				byCurrency[key] = (byCurrency[key] or 0) + op.cost
			end
		elseif knownFlag == false or not free then
			priced = false
			local reason = op.priceReason or ("no known price for " .. tostring(op.name or op.id or op.kind or "operation"))
			t_insert(unknownOperations, { id = op.id, kind = op.kind, reason = reason })
			pushUnique(unknownReasons, reason)
		end
	end
	local keys = { }
	for key in pairs(byCurrency) do
		t_insert(keys, key)
	end
	t_sort(keys)
	local comparable = false
	local total = nil
	local reason = nil
	local conversions = { }
	if priced then
		if #keys == 0 then
			comparable = true
			total = 0
		elseif budgetCurrency == nil then
			if #keys == 1 then
				comparable = true
				total = byCurrency[keys[1]]
			else
				comparable = false
				reason = "costs use multiple currencies without a budget currency"
			end
		else
			comparable = true
			total = 0
			for _, key in ipairs(keys) do
				local amount = byCurrency[key]
				if key == "unspecified" or sameCurrencyName(key, budgetCurrency) then
					total = total + amount
				else
					local converted, conversion, why = convertWithRates(amount, key, budgetCurrency, rates)
					if converted == nil then
						comparable = false
						reason = why or ("no observed conversion rate from " .. tostring(key) .. " to " .. tostring(budgetCurrency))
						total = nil
						break
					end
					total = total + converted
					if conversion then
						local entry = copyPlain(conversion)
						entry.sourceCurrency = key
						t_insert(conversions, entry)
					end
				end
			end
		end
	else
		reason = unknownReasons[1] or "cost is unknown"
	end
	return {
		priced = priced,
		comparable = comparable,
		total = (priced and comparable) and total or nil,
		byCurrency = byCurrency,
		currencies = keys,
		conversions = conversions,
		reason = reason,
		unknownReasons = unknownReasons,
		unknownOperations = unknownOperations,
	}
end

local function affordabilityFields(costInfo, budget, budgetCurrency)
	local fields = {
		cost = costInfo.total,
		costKnown = costInfo.priced and true or false,
		costByCurrency = costInfo.byCurrency,
		currencies = jsonArray(copyPlain(costInfo.currencies or { })),
		budgetComparable = costInfo.comparable and true or false,
		costUnknown = (not costInfo.priced) and true or false,
		conversions = jsonArray(copyPlain(costInfo.conversions or { })),
		costUnknownReasons = jsonArray(copyPlain(costInfo.unknownReasons or { })),
		unknownCostOperations = jsonArray(copyPlain(costInfo.unknownOperations or { })),
	}
	if costInfo.reason then
		fields.costReason = costInfo.reason
	end
	local withinBudget = nil
	local affordability = nil
	local affordabilityKnown = nil
	local comparison = {
		status = "unknown",
		known = false,
		budget = { amount = budget, currency = budgetCurrency },
	}
	if budget ~= nil then
		if costInfo.priced and costInfo.comparable then
			withinBudget = costInfo.total <= budget
			affordability = withinBudget and "within" or "over"
			affordabilityKnown = true
			comparison.status = affordability
			comparison.known = true
			comparison.cost = { amount = costInfo.total, currency = budgetCurrency }
		else
			affordability = "unknown"
			affordabilityKnown = false
			comparison.reason = costInfo.reason
				or (costInfo.priced and "cost currency can't be compared with the budget currency" or "cost is unknown")
		end
	end
	fields.withinBudget = withinBudget
	fields.affordability = affordability
	fields.affordabilityKnown = affordabilityKnown
	fields.budgetComparison = comparison
	if costInfo.reason then
		fields.affordabilityReason = costInfo.reason
	end
	return fields
end

local function constraintCheckOutput(build, baseOutput, output, constraints)
	local reasons = { }
	if type(constraints) ~= "table" then
		return reasons
	end
	local okPlanner, Planner = pcall(LoadModule, "Ext/Engine/Planner")
	if okPlanner and type(Planner) == "table" and type(Planner.ConstraintCheck) == "function" then
		local ok, found = pcall(Planner.ConstraintCheck, baseOutput or { }, output or { }, constraints, nil)
		if ok and type(found) == "table" then
			for _, reason in ipairs(found) do
				t_insert(reasons, tostring(reason))
			end
		end
	end
	local outputTable = output or { }
	if constraints.satisfyRequirements or constraints.keepRequirements then
		for _, attr in ipairs({ "Str", "Dex", "Int" }) do
			local have = tonumber(outputTable[attr]) or 0
			local need = tonumber(outputTable["Req" .. attr]) or 0
			if have + 0.5 < need then
				t_insert(reasons, ("does not meet %s requirement (%d < %d)"):format(attr, m_floor(have + 0.5), m_floor(need + 0.5)))
			end
		end
	end
	for _, attr in ipairs({ "Str", "Dex", "Int" }) do
		local minimum = tonumber(constraints["min" .. attr])
		if minimum and (tonumber(outputTable[attr]) or 0) + 0.5 < minimum then
			t_insert(reasons, ("%s falls below %d"):format(attr, minimum))
		end
	end
	local handledMinKeys = {
		minStr = true, minDex = true, minInt = true, minLife = true, minLifeUnreserved = true, minBlock = true,
		minMana = true, minManaUnreserved = true, minEnergyShield = true, minTotalEHP = true,
		minSpirit = true, minSpiritUnreserved = true, minArmour = true, minEvasion = true, minWard = true,
		minFireResist = true, minColdResist = true, minLightningResist = true, minChaosResist = true,
	}
	for key, value in pairs(constraints) do
		if type(key) == "string" and key:match("^min%u") and not handledMinKeys[key] then
			local stat = key:sub(4)
			local minimum = tonumber(value)
			if minimum then
				local now = statValue(outputTable, stat)
				if now + 0.5 < minimum then
					t_insert(reasons, ("%s falls below %s"):format(stat, tostring(minimum)))
				end
			end
		end
	end
	local extraStats = {
		{ key = "minLifeUnreserved", stats = { "LifeUnreserved", "Life" } },
		{ key = "minMana", stats = { "Mana" } },
		{ key = "minManaUnreserved", stats = { "ManaUnreserved", "Mana" } },
		{ key = "minEnergyShield", stats = { "EnergyShield" } },
		{ key = "minTotalEHP", stats = { "TotalEHP" } },
		{ key = "minSpirit", stats = { "Spirit" } },
		{ key = "minSpiritUnreserved", stats = { "SpiritUnreserved", "Spirit" } },
		{ key = "minArmour", stats = { "Armour" } },
		{ key = "minEvasion", stats = { "Evasion" } },
		{ key = "minWard", stats = { "Ward" } },
		{ key = "minFireResist", stats = { "FireResist" } },
		{ key = "minColdResist", stats = { "ColdResist" } },
		{ key = "minLightningResist", stats = { "LightningResist" } },
		{ key = "minChaosResist", stats = { "ChaosResist" } },
	}
	for _, entry in ipairs(extraStats) do
		local minimum = tonumber(constraints[entry.key])
		if minimum then
			local now = 0
			for _, stat in ipairs(entry.stats) do
				if tonumber(outputTable[stat]) ~= nil then
					now = tonumber(outputTable[stat])
					break
				end
			end
			if now + 0.5 < minimum then
				t_insert(reasons, ("%s falls below %s"):format(entry.key:sub(4), tostring(minimum)))
			end
		end
	end
	for _, entry in ipairs({
		{ flag = "keepMana", stat = "Mana" },
		{ flag = "keepSpirit", stat = "Spirit" },
		{ flag = "keepEnergyShield", stat = "EnergyShield" },
	}) do
		if constraints[entry.flag] then
			local base = tonumber((baseOutput or { })[entry.stat]) or 0
			local now = tonumber(outputTable[entry.stat]) or 0
			if now + 0.5 < base then
				t_insert(reasons, ("loses %d %s"):format(m_floor(base - now + 0.5), entry.stat))
			end
		end
	end
	return reasons
end

local function constraintAggregationOf(request)
	local value = request and request.constraintAggregation
	if value == nil and request and type(request.constraints) == "table" then
		value = request.constraints.aggregation
	end
	if value == nil then return "all" end
	if value ~= "all" and value ~= "average" and value ~= "any" then
		error("constraintAggregation is 'all', 'average' or 'any', not '" .. tostring(value) .. "'", 0)
	end
	return value
end

local function constraintStateRows(build, baseOutputs, outputs, weights, constraints, extraNames)
	local Planner = loadOptionalModule("Ext/Engine/Planner")
	local rows = { }
	for index, output in ipairs(outputs or { }) do
		local base = baseOutputs and baseOutputs[index] or output
		local reasons = constraintCheckOutput(build, base, output, constraints)
		local values = { }
		if Planner and type(Planner.StateValues) == "function" then
			local ok, result = pcall(Planner.StateValues, output, extraNames)
			if ok and type(result) == "table" then values = result end
		end
		rows[index] = {
			index = index,
			weight = weights and weights[index] or 1,
			pass = #reasons == 0,
			reasons = jsonArray(reasons),
			values = values,
		}
	end
	return jsonArray(rows)
end

local function aggregateConstraintReasons(stateRows, aggregation, averageReasons)
	local Planner = loadOptionalModule("Ext/Engine/Planner")
	if Planner and type(Planner.AggregateConstraintReasons) == "function" then
		local ok, result = pcall(Planner.AggregateConstraintReasons, stateRows, aggregation, averageReasons)
		if ok and type(result) == "table" then return result end
	end
	if aggregation == "average" then return averageReasons or { } end
	local passCount = 0
	for _, state in ipairs(stateRows or { }) do
		if state.pass then passCount = passCount + 1 end
	end
	if aggregation == "any" and passCount > 0 then return { } end
	if aggregation == "all" and passCount == #(stateRows or { }) then return { } end
	local reasons = { }
	local multi = #(stateRows or { }) > 1
	for _, state in ipairs(stateRows or { }) do
		if not state.pass then
			for _, reason in ipairs(state.reasons or { }) do
				t_insert(reasons, multi and ("state %d: %s"):format(state.index, reason) or reason)
			end
		end
	end
	return reasons
end

local function explicitRequirementLines(raw)
	local req = { }
	if type(raw) ~= "string" then
		return req
	end
	for line in raw:gmatch("[^\n]+") do
		local levelReq = line:match("^Requires:? Level (%d+)")
		if levelReq then
			req.level = tonumber(levelReq)
			for value, attribute in line:gmatch("(%d+) ?%(?%a*%)? (%a%a%a)") do
				local key = attribute:lower()
				if key == "str" or key == "dex" or key == "int" then
					req[key] = tonumber(value)
				end
			end
		end
	end
	return req
end

local function analyzeLegalityRequirements(build, ops, resultOutput)
	local legalityIssues, legalityMissing = { }, { }
	local requirementIssues, requirementMissing = { }, { }
	local buildLevel = tonumber(build and build.characterLevel)
	local resultTable = type(resultOutput) == "table" and resultOutput or { }
	for _, op in ipairs(ops or { }) do
		local kind = op.kind or op.category
		local isItem = kind == "items" or kind == "item" or kind == "crafting"
			or (kind == nil and (op.raw ~= nil or op.item ~= nil))
		if isItem then
			local item = op.item
			if not (type(item) == "table" and type(item.BuildRaw) == "function" and item.base) then
				item = resolveItemRef(build, op.raw or op.item or op)
			end
			if item then
				local inspected = nil
				local Crafting = loadOptionalModule("Ext/Engine/Crafting")
				if Crafting and type(Crafting.InspectItem) == "function" then
					local ok, result = pcall(Crafting.InspectItem, item, { startingState = "owned" })
					if ok and type(result) == "table" then
						inspected = result
					end
				end
				if inspected then
					local status = inspected.status or { }
					local itemOut = inspected.item or { }
					local reasons = status.reasons or { }
					if status.pobCalculable == false then
						pushUnique(legalityIssues, "base type is not recognized by PoB")
					end
					if status.provenInvalid or status.validity == "invalid" then
						local any = false
						for _, message in ipairs(reasons.structurallyValid or { }) do
							pushUnique(legalityIssues, message)
							any = true
						end
						if not any then
							pushUnique(legalityIssues, "item is structurally invalid")
						end
					end
					if status.uncertain or status.validity == "uncertain" then
						local any = false
						for _, message in ipairs(reasons.uncertain or { }) do
							pushUnique(legalityMissing, message)
							any = true
						end
						if not any then
							pushUnique(legalityMissing, "item legality is uncertain")
						end
					end
					for _, issue in ipairs(itemOut.validationIssues or { }) do
						pushUnique(legalityIssues, issue)
					end
					local ilvl = tonumber(itemOut.itemLevel)
					local affixes = itemOut.affixes or { }
					if ilvl then
						for _, affix in ipairs(affixes) do
							local level = tonumber(affix.level)
							if level and level > ilvl then
								pushUnique(legalityIssues, ("affix %s requires item level %d, above item level %d"):format(
									tostring(affix.modId or affix.affix or "?"), level, ilvl))
							end
						end
					elseif #affixes > 0 then
						pushUnique(legalityMissing, "item level is missing; affix spawn-level eligibility cannot be confirmed")
					end
					local slot = op.slot
					if slot and build and build.itemsTab then
						local tab = build.itemsTab
						if type(tab.IsItemValidForSlot) == "function" then
							local okFit, fits = pcall(tab.IsItemValidForSlot, tab, item, slot)
							if not okFit then
								pushUnique(legalityMissing, "slot compatibility couldn't be checked for slot " .. tostring(slot))
							elseif fits ~= true then
								pushUnique(legalityIssues, ("base %s can't go in slot %s"):format(
									tostring(itemOut.base or item.baseName or "?"), tostring(slot)))
							end
						else
							pushUnique(legalityMissing, "slot compatibility check is unavailable")
						end
					elseif not slot then
						pushUnique(legalityMissing, "item slot is missing; slot compatibility cannot be confirmed")
					end
				else
					pushUnique(legalityMissing, "item structure couldn't be inspected; affix capacity and slot legality are unverified")
				end
				local req = type(item.requirements) == "table" and item.requirements or { }
				local baseReq = type(item.base) == "table" and type(item.base.req) == "table" and item.base.req or { }
				local explicitReq = explicitRequirementLines(op.raw or item.raw)
				local reqLevel = tonumber(req.level) or tonumber(req.naturalLevel) or tonumber(baseReq.level)
				if explicitReq.level and (not reqLevel or explicitReq.level > reqLevel) then
					reqLevel = explicitReq.level
				end
				if reqLevel and reqLevel > 0 then
					if buildLevel then
						if reqLevel > buildLevel then
							pushUnique(requirementIssues, ("requires character level %d, build is level %d"):format(reqLevel, buildLevel))
						end
					else
						pushUnique(requirementMissing, "character level is unavailable; item level requirement cannot be checked")
					end
				end
				for _, attr in ipairs({
					{ key = "str", stat = "Str", label = "Strength" },
					{ key = "dex", stat = "Dex", label = "Dexterity" },
					{ key = "int", stat = "Int", label = "Intelligence" },
				}) do
					local need = math.max(tonumber(req[attr.key]) or 0, tonumber(baseReq[attr.key]) or 0, tonumber(explicitReq[attr.key]) or 0)
					if need > 0 then
						local have = tonumber(resultTable[attr.stat])
						if have then
							if have + 0.5 < need then
								pushUnique(requirementIssues, ("requires %d %s, build has %d"):format(need, attr.label, m_floor(have + 0.5)))
							end
						else
							pushUnique(requirementMissing, attr.label .. " requirement couldn't be checked; build attribute output is unavailable")
						end
					end
				end
			end
		end
	end
	local manaUnreserved = tonumber(resultTable.ManaUnreserved)
	if manaUnreserved and manaUnreserved < -0.5 then
		pushUnique(requirementIssues, ("unreserved Mana is negative (%d)"):format(m_floor(manaUnreserved)))
	end
	local spiritUnreserved = tonumber(resultTable.SpiritUnreserved)
	if spiritUnreserved and spiritUnreserved < -0.5 then
		pushUnique(requirementIssues, ("unreserved Spirit is negative (%d)"):format(m_floor(spiritUnreserved)))
	end
	local function statusOf(issues, missing)
		if #issues > 0 then
			return "invalid"
		end
		if #missing > 0 then
			return "uncertain"
		end
		return "valid"
	end
	local legalityStatus = statusOf(legalityIssues, legalityMissing)
	local requirementStatus = statusOf(requirementIssues, requirementMissing)
	return {
		legality = {
			status = legalityStatus,
			valid = legalityStatus == "valid",
			invalid = legalityStatus == "invalid",
			uncertain = legalityStatus == "uncertain",
			issues = jsonArray(legalityIssues),
			missingEvidence = jsonArray(legalityMissing),
		},
		requirements = {
			status = requirementStatus,
			valid = requirementStatus == "valid",
			invalid = requirementStatus == "invalid",
			uncertain = requirementStatus == "uncertain",
			met = requirementStatus == "valid" and true or (requirementStatus == "invalid" and false or nil),
			issues = jsonArray(requirementIssues),
			missingEvidence = jsonArray(requirementMissing),
		},
	}
end

local STAT_CHANGE_METRICS = {
	"Life", "LifeUnreserved", "EnergyShield", "Mana", "ManaUnreserved", "ManaReserved",
	"Spirit", "SpiritUnreserved", "SpiritReserved", "Str", "Dex", "Int",
	"FireResist", "ColdResist", "LightningResist", "ChaosResist",
	"CombinedDPS", "TotalDPS", "FullDPS", "TotalEHP", "Armour", "Evasion", "Ward",
	"BlockChance", "SpellBlockChance", "LifeRegen", "ManaRegen",
	"LifeCost", "ManaCost", "SpiritCost",
}

local function outputStat(output, stat)
	if type(output) ~= "table" then
		return nil
	end
	local value = tonumber(output[stat])
	if isFinite(value) then
		return value
	end
	if (stat == "CombinedDPS" or stat == "TotalDPS" or stat == "FullDPS")
		and type(output.Minion) == "table" then
		value = tonumber(output.Minion[stat])
		if isFinite(value) then
			return value
		end
	end
	return nil
end

local function statChangesBetween(before, after)
	local lost, gained, all = { }, { }, { }
	for _, stat in ipairs(STAT_CHANGE_METRICS) do
		local beforeValue = outputStat(before, stat)
		local afterValue = outputStat(after, stat)
		if beforeValue ~= nil and afterValue ~= nil then
			local delta = afterValue - beforeValue
			local tolerance = 1e-9 * m_max(1, m_abs(beforeValue), m_abs(afterValue))
			if m_abs(delta) > tolerance then
				local entry = {
					metric = stat,
					before = beforeValue,
					after = afterValue,
					delta = delta,
				}
				t_insert(all, entry)
				if delta < 0 then
					t_insert(lost, entry)
				else
					t_insert(gained, entry)
				end
			end
		end
	end
	return lost, gained, all
end

local function analyzePackage(build, ops, baseOutput, resultOutput)
	local analysis = analyzeLegalityRequirements(build, ops, resultOutput)
	local lost, gained, all = statChangesBetween(baseOutput, resultOutput)
	analysis.lostStats = jsonArray(lost)
	analysis.lostCurrentStats = jsonArray(copyPlain(lost))
	analysis.gainedStats = jsonArray(gained)
	analysis.statChanges = jsonArray(all)
	return analysis
end

local function buildEngineOperations(ops)
	local out = { }
	local function decorate(command, op, includeCost)
		if includeCost ~= false then
			if op.cost ~= nil then command.cost = op.cost end
			if op.currency ~= nil then command.currency = op.currency end
		end
		if op.source ~= nil then command.source = op.source end
		local metadata = { }
		if op.id ~= nil then metadata.id = op.id end
		if op.inputKind ~= nil then metadata.inputKind = op.inputKind end
		if op.costKnown ~= nil then metadata.costKnown = op.costKnown end
		if op.priceKnown ~= nil then metadata.priceKnown = op.priceKnown end
		if op.conditional ~= nil then metadata.conditional = op.conditional end
		if op.availability ~= nil then metadata.availability = copyPlain(op.availability) end
		if op.provenance ~= nil then metadata.provenance = copyPlain(op.provenance) end
		if next(metadata) ~= nil then
			command.metadata = metadata
		end
		return command
	end
	for _, op in ipairs(ops or { }) do
		local kind = op.kind or op.category
		if kind == "items" or kind == "item" or kind == "crafting" then
			local raw = op.raw
			if (type(raw) ~= "string" or raw == "") and type(op.item) == "table" and type(op.item.BuildRaw) == "function" then
				local ok, built = pcall(op.item.BuildRaw, op.item)
				if ok then raw = built end
			end
			t_insert(out, decorate({
				cmd = "items.equip",
				raw = raw,
				slot = op.slot,
			}, op, true))
		elseif kind == "node" then
			t_insert(out, decorate({
				cmd = "tree.alloc",
				id = op.nodeId,
			}, op, true))
		elseif kind == "removeNode" then
			t_insert(out, decorate({
				cmd = "tree.dealloc",
				id = op.nodeId,
			}, op, true))
		elseif kind == "setting" or kind == "config" then
			t_insert(out, decorate({
				cmd = "config.set",
				var = op.var,
				value = op.value,
			}, op, true))
		elseif kind == "gem" or kind == "gems" then
			t_insert(out, decorate({
				cmd = "skills.setGem",
				group = op.group,
				slot = op.slot,
				gemId = op.gemId,
				level = op.level,
			}, op, true))
			if op.quality ~= nil or op.enabled ~= nil then
				local sub = {
					cmd = "skills.gem",
					group = op.group,
					slot = op.slot,
				}
				if op.quality ~= nil then sub.quality = op.quality end
				if op.enabled ~= nil then sub.enabled = op.enabled end
				t_insert(out, decorate(sub, op, false))
			end
		end
	end
	return out
end

function Analysis.Search(build, request)
	request = type(request) == "table" and request or { }
	if request.limit ~= nil then
		local n = tonumber(request.limit)
		if not isFinite(n) or n ~= m_floor(n) or n < 1 then
			error("search 'limit' must be a positive integer", 0)
		end
	end
	local requestSettings = resolveSettings(build, request.settings)
	local answer = withSettings(build, requestSettings, function(profile, scenario)
	local warnings = { }
	local objectives, labels = normalizeObjectives(request)
	local metricMetadata = { }
	for _, objective in ipairs(objectives) do
		metricMetadata[objective] = metricSemantics(build, objective)
		appendWarnings(warnings, metricMetadata[objective].warnings)
	end
	local locked = lockedCategories(request)
	local all, counts = prepareSearchCandidates(build, request, warnings)
	local filtered = { }
	for _, op in ipairs(all) do
		if not categoryLocked(locked, op.category) then
			t_insert(filtered, op)
		end
	end
	all = filtered
	local maxEvaluations = tonumber(request.maxEvaluations) or 50
	maxEvaluations = m_min(m_max(m_floor(maxEvaluations), 1), 500)
	local maxExamined = tonumber(request.maxExamined) or m_max(maxEvaluations * 5, 50)
	maxExamined = m_min(m_max(m_floor(maxExamined), 1), 5000)
	local maxOperations = tonumber(request.maxOperations) or m_min(#all, 4)
	maxOperations = m_min(m_max(m_floor(maxOperations), 0), #all)
	local budgetAmount, budgetCurrency, currencyRates = normalizeBudget(request)
	local budget = budgetAmount
	local pointLimit = tonumber(request.pointLimit)
	local evaluated = 0
	local examined = 0
	local overBudgetSkipped = 0
	local pointLimitSkipped = 0
	local constraintSkipped = 0
	local truncated = (maxOperations < #all and #all > 0) or false
	local baseResult
	local baseChanges = { settings = { }, items = { }, gems = { }, nodes = { }, removeNodes = { } }
	local okBase, baseErr = pcall(function()
		baseResult = evaluateChanges(build, baseChanges, objectives)
	end)
	if not okBase then
		error(baseErr or "PoB couldn't calculate the baseline package", 0)
	end
	evaluated = 1
	local baseMetrics = baseResult.metrics
	local packages = { }
	local constraintRequest = type(request.constraints) == "table" and request.constraints or nil
	local constraintAggregation = constraintAggregationOf(request)
	local baseStateConstraints = constraintRequest
		and constraintStateRows(build, baseResult.outputs, baseResult.outputs, baseResult.weights, constraintRequest, objectives)
		or nil
	local function packageFrom(selected, result, costInfo, conditional, evaluationError)
		local metrics = result.metrics
		local deltas = { }
		local tradeoffs = { }
		if not evaluationError then
			for _, objective in ipairs(objectives) do
				local delta = (metrics[objective] or 0) - (baseMetrics[objective] or 0)
				deltas[objective] = delta
				if delta < 0 and m_abs(delta) > 1e-9 * m_max(1, m_abs(baseMetrics[objective] or 0)) then
					t_insert(tradeoffs, { objective = objective, delta = delta, loss = true, label = labels[objective] })
				end
			end
		end
		local operations = { }
		for index, op in ipairs(selected) do
			operations[index] = operationSummary(op, build)
		end
		local engineOperations = buildEngineOperations(selected)
		local costFields = affordabilityFields(costInfo, budget, budgetCurrency)
		local budgetConditional = budget ~= nil and not (costInfo.priced and costInfo.comparable)
		local constraintReasons = { }
		local constraintSatisfied = nil
		local stateRows = nil
		local analysis
		if evaluationError then
			local checked = analyzeLegalityRequirements(build, selected, baseResult.output)
			analysis = {
				legality = checked.legality,
				requirements = checked.requirements,
				lostStats = jsonArray({ }),
				lostCurrentStats = jsonArray({ }),
				gainedStats = jsonArray({ }),
				statChanges = jsonArray({ }),
			}
		else
			if constraintRequest then
				local averageReasons = constraintCheckOutput(build, baseResult.output, result.output, constraintRequest)
				stateRows = constraintStateRows(build, baseResult.outputs, result.outputs, result.weights, constraintRequest, objectives)
				constraintReasons = aggregateConstraintReasons(stateRows, constraintAggregation, averageReasons)
				constraintSatisfied = #constraintReasons == 0
			end
			analysis = analyzePackage(build, selected, baseResult.output, result.output)
		end
		local package = {
			id = nil,
			operations = jsonArray(operations),
			engineOperations = jsonArray(engineOperations),
			metrics = metrics,
			deltas = deltas,
			cost = costFields.cost,
			costKnown = costFields.costKnown,
			costByCurrency = costFields.costByCurrency,
			currencies = costFields.currencies,
			budgetComparable = costFields.budgetComparable,
			costUnknown = costFields.costUnknown,
			costReason = costFields.costReason,
			affordability = costFields.affordability,
			affordabilityKnown = costFields.affordabilityKnown,
			budgetComparison = costFields.budgetComparison,
			conversions = costFields.conversions,
			costUnknownReasons = costFields.costUnknownReasons,
			unknownCostOperations = costFields.unknownCostOperations,
			conditional = (conditional or budgetConditional or evaluationError ~= nil) and true or nil,
			evaluationError = evaluationError,
			tradeoffs = jsonArray(tradeoffs),
			withinBudget = costFields.withinBudget,
			constraintReasons = jsonArray(constraintReasons),
			constraintSatisfied = constraintSatisfied,
			constraintAggregation = constraintRequest and constraintAggregation or nil,
			stateConstraints = stateRows,
			legality = analysis.legality,
			requirements = analysis.requirements,
			lostStats = analysis.lostStats,
			lostCurrentStats = analysis.lostCurrentStats,
			gainedStats = analysis.gainedStats,
			statChanges = analysis.statChanges,
			replay = {
				operations = jsonArray(copyPlain(operations)),
				engineOperations = jsonArray(copyPlain(engineOperations)),
				objectives = jsonArray(copyPlain(objectives)),
				budget = budget,
				budgetCurrency = budgetCurrency,
				currencyRates = #currencyRates > 0 and jsonArray(copyPlain(currencyRates)) or { },
				constraints = constraintRequest and copyPlain(constraintRequest) or nil,
				settings = request.settings ~= nil and copyPlain(request.settings) or nil,
			},
		}
		return package
	end
	local basePackage = packageFrom({ }, baseResult, {
		priced = true, comparable = true, total = 0, byCurrency = { }, currencies = { },
		conversions = { }, unknownReasons = { }, unknownOperations = { },
	}, false)
	basePackage.id = "base"
	basePackage.name = "No changes"
	t_insert(packages, basePackage)

	local stop = false
	local stopReason = nil
	local function evaluateSelection(selected)
		if stop then
			return
		end
		stopReason = Work.Poll()
		if stopReason then
			stop = true
			truncated = true
			return
		end
		if evaluated >= maxEvaluations then
			stop = true
			truncated = true
			return
		end
		if examined >= maxExamined then
			stop = true
			truncated = true
			return
		end
		examined = examined + 1
		local changes, conditional = buildPackageChanges(selected)
		if pointLimit then
			local points = 0
			for _, op in ipairs(selected) do
				if op.kind == "node" then
					points = points + (tonumber(op.points) or 1)
				elseif op.kind == "removeNode" then
					points = points - (tonumber(op.points) or 1)
				end
			end
			if points > pointLimit then
				pointLimitSkipped = pointLimitSkipped + 1
				return
			end
		end
		local costInfo = packageCostInfo(selected, budgetCurrency, currencyRates)
		if budget ~= nil and costInfo.priced and costInfo.comparable and costInfo.total > budget then
			overBudgetSkipped = overBudgetSkipped + 1
			return
		end
		local ok, result = pcall(evaluateChanges, build, changes, objectives)
		evaluated = evaluated + 1
		if ok and result then
			local package = packageFrom(selected, result, costInfo, conditional)
			if request.requireConstraints and constraintRequest and package.constraintSatisfied == false then
				constraintSkipped = constraintSkipped + 1
			else
				package.id = "p" .. tostring(#packages + 1)
				t_insert(packages, package)
			end
		else
			local checked = analyzeLegalityRequirements(build, selected, baseResult.output)
			if checked.legality.status == "invalid" or checked.requirements.status == "invalid" then
				local package = packageFrom(selected, { metrics = { }, output = baseResult.output }, costInfo, conditional, tostring(result))
				package.id = "p" .. tostring(#packages + 1)
				t_insert(packages, package)
				warnings[#warnings + 1] = "an illegal candidate package couldn't be calculated and is reported with legality/requirements issues: " .. tostring(result)
			else
				warnings[#warnings + 1] = "a candidate package could not be calculated: " .. tostring(result)
			end
		end
	end

	local selected = { }
	local function explore(startIndex, remaining)
		if stop then
			return
		end
		stopReason = stopReason or Work.Poll()
		if stopReason then
			stop = true
			truncated = true
			return
		end
		if remaining == 0 then
			evaluateSelection(selected)
			return
		end
		for index = startIndex, #all do
			if stop then
				break
			end
			stopReason = Work.Poll()
			if stopReason then
				stop = true
				truncated = true
				break
			end
			local op = all[index]
			if not operationConflicts(op, selected) then
				t_insert(selected, op)
				explore(index + 1, remaining - 1)
				t_remove(selected)
			end
		end
	end
	for size = 1, maxOperations do
		if stop then
			break
		end
		stopReason = Work.Poll()
		if stopReason then
			stop = true
			truncated = true
			break
		end
		explore(1, size)
	end

	t_sort(packages, function(a, b)
		for _, objective in ipairs(objectives) do
			local da = a.deltas[objective] or 0
			local db = b.deltas[objective] or 0
			if m_abs(da - db) > 1e-9 * m_max(1, m_abs(da), m_abs(db)) then
				return da > db
			end
		end
		if #a.operations ~= #b.operations then
			return #a.operations < #b.operations
		end
		return tostring(a.id) < tostring(b.id)
	end)
	local limit = 10
	if request.limit ~= nil then
		limit = tonumber(request.limit)
	end
	local resultsTruncated = false
	if #packages > limit then
		local kept = { }
		for index = 1, limit do
			kept[index] = packages[index]
		end
		packages = kept
		resultsTruncated = true
	end
	local scope = {
		pools = counts,
		candidateCount = #all,
		locked = locked,
		objectives = jsonArray(objectives),
		maxEvaluations = maxEvaluations,
		maxExamined = maxExamined,
		maxOperations = maxOperations,
		evaluated = evaluated,
		examined = examined,
		overBudgetSkipped = overBudgetSkipped,
		pointLimitSkipped = pointLimitSkipped,
		constraintSkipped = constraintSkipped,
		budget = budget,
		budgetCurrency = budgetCurrency,
		currencyRates = currencyRates,
		pointLimit = pointLimit,
		truncated = truncated or resultsTruncated or stopReason ~= nil,
		resultsTruncated = resultsTruncated,
		partial = stopReason ~= nil or nil,
		stopReason = stopReason,
		limitations = jsonArray({
			"Search covers only the caller-supplied candidate pools; it is not a global optimum.",
			"Packages are evaluated as exact PoB calculations from the restored baseline.",
			"Budget comparison converts other currencies only through caller-supplied currencyRates; otherwise it stays unknown.",
		}),
	}
	local searchResult = {
		packages = jsonArray(packages),
		scope = scope,
		evaluated = evaluated,
		examined = examined,
		truncated = truncated or resultsTruncated or stopReason ~= nil,
		metricMetadata = metricMetadata,
		constraintAggregation = constraintRequest and constraintAggregation or nil,
		stateConstraints = baseStateConstraints,
		notes = jsonArray({
			"Packages are complete evaluated combinations from the supplied pools, bounded by maxEvaluations/maxExamined/maxOperations.",
			"Truncated results do not establish that an unsampled package is worse.",
		}),
		assumptions = jsonArray(requestSettings.assumptions),
		scenario = scenario,
		warnings = jsonArray(warnings),
		coverage = {
			evaluated = evaluated,
			examined = examined,
			candidates = #all,
			packages = #packages,
			maxEvaluations = maxEvaluations,
			maxExamined = maxExamined,
			maxOperations = maxOperations,
			complete = stopReason == nil and not truncated and not resultsTruncated,
		},
	}
	if stopReason then
		Work.Mark(searchResult, stopReason, {
			evaluated = evaluated,
			examined = examined,
			candidates = #all,
			packages = #packages,
			maxEvaluations = maxEvaluations,
			maxExamined = maxExamined,
			maxOperations = maxOperations,
			complete = false,
		})
		searchResult.scope = scope
	end
	return searchResult
	end)
	appendWarnings(answer.warnings, requestSettings.warnings)
	return answer
end

-- --- encounter timeline ----------------------------------------------------------------------------

local function resolveSkillGroup(build, skill)
	local groups = build.skillsTab.socketGroupList or { }
	if skill == nil or skill == "" then
		return build.mainSocketGroup or 1
	end
	local number = tonumber(skill)
	if number and groups[number] then
		return number
	end
	if type(skill) == "string" then
		local wanted = skill:lower()
		for index, group in ipairs(groups) do
			local gem = group.gemList and group.gemList[1]
			local candidates = { }
			if gem then
				if gem.nameSpec and gem.nameSpec ~= "" then
					t_insert(candidates, gem.nameSpec)
				end
				if gem.gemData and gem.gemData.name then
					t_insert(candidates, gem.gemData.name)
				end
				if gem.gemData and gem.gemData.id then
					t_insert(candidates, gem.gemData.id)
				end
				if gem.gemId then
					t_insert(candidates, gem.gemId)
				end
			end
			if group.label and group.label ~= "" then
				t_insert(candidates, group.label)
			end
			for _, name in ipairs(candidates) do
				if tostring(name):lower() == wanted then
					return index
				end
			end
		end
		for index, group in ipairs(groups) do
			local gem = group.gemList and group.gemList[1]
			local names = {
				gem and gem.nameSpec or "",
				gem and gem.gemData and gem.gemData.name or "",
				group.label or "",
			}
			for _, name in ipairs(names) do
				if name ~= "" and tostring(name):lower():find(wanted, 1, true) then
					return index
				end
			end
		end
	end
	error("unknown encounter skill '" .. tostring(skill) .. "'", 0)
end

local MINION_OUTPUT_FIELDS = {
	"CombinedDPS", "TotalDPS", "AverageHit", "Speed", "Life", "EnergyShield", "Armour", "Evasion",
	"Str", "Dex", "Int", "FireResist", "ColdResist", "LightningResist", "ChaosResist",
}

local function summarizeMinionOutput(output)
	local tableValue = type(output) == "table" and type(output.Minion) == "table" and output.Minion or nil
	if not tableValue then
		return nil
	end
	local summary = { }
	for _, field in ipairs(MINION_OUTPUT_FIELDS) do
		local value = tonumber(tableValue[field])
		if isFinite(value) then
			summary[field] = value
		end
	end
	return next(summary) ~= nil and summary or nil
end

local function groupOutput(build, profile, groupIndex, cache)
	if cache[groupIndex] then
		return cache[groupIndex]
	end
	local Combat = LoadModule("Ext/Engine/Combat")
	local output = Combat.AverageOutput(build, profile, function()
		local calcFunc = getCalculator(build)
		local stateOutput = calcFunc({ mainSocketGroup = groupIndex })
		if not stateOutput then
			error("PoB couldn't calculate skill group " .. tostring(groupIndex), 0)
		end
		return stateOutput
	end)
	local dpsMetric = metricSemantics(build, "CombinedDPS", { group = groupIndex })
	local dps
	local dpsSource
	if dpsMetric.perSecond then
		dps = statValue(output, "CombinedDPS")
		if dps == 0 then
			dps = statValue(output, "TotalDPS")
		end
		dpsSource = "CombinedDPS"
	else
		dps = (tonumber(output.TotalDPS) or 0) + (tonumber(output.TotalDotDPS) or 0)
		dpsSource = "TotalDPS+TotalDotDPS (Average Damage mode per-second conversion)"
	end
	local info = {
		group = groupIndex,
		output = output,
		dps = dps,
		dpsSource = dpsSource,
		showAverageMode = dpsMetric.showAverageMode and true or false,
		hitDamage = tonumber(output.AverageDamage) or tonumber(output.AverageHit) or 0,
		speed = tonumber(output.Speed) or tonumber(output.HitSpeed) or 0,
		hitSpeed = tonumber(output.HitSpeed) or tonumber(output.Speed) or 0,
		cooldown = tonumber(output.Cooldown),
		manaCost = tonumber(output.ManaCost) or 0,
		lifeCost = tonumber(output.LifeCost) or 0,
		manaPerSecond = tonumber(output.ManaPerSecondCost) or ((tonumber(output.ManaCost) or 0) * (tonumber(output.Speed) or tonumber(output.HitSpeed) or 0)),
		lifePerSecond = tonumber(output.LifePerSecondCost) or ((tonumber(output.LifeCost) or 0) * (tonumber(output.Speed) or tonumber(output.HitSpeed) or 0)),
		heavyStunBuildupAvg = tonumber(output.HeavyStunBuildupAvg) or 0,
		enemyStunDuration = tonumber(output.EnemyStunDuration) or 0,
		minion = summarizeMinionOutput(output),
		minionRevivalSpeed = tonumber(output.MinionRevivalSpeed),
	}
	cache[groupIndex] = info
	return info
end

-- Mirrors Modules/CalcTools.lua buildSkillInstanceStats: qualityStats always apply at quality > 0, altQualityStats
-- only with GemlingQuality, each stat is math.modf(coefficient * quality) and repeated stats are summed.
local function qualityGloryChances(effect, quality, includeAltQualityStats)
	local retain40, notConsume = 0, 0
	if not effect or quality <= 0 then
		return retain40, notConsume
	end
	local function add(list)
		for _, stat in ipairs(list or { }) do
			if type(stat) == "table" and type(stat[1]) == "string" and tonumber(stat[2]) then
				local value = m_modf(tonumber(stat[2]) * quality)
				if stat[1] == "chance_to_retain_40%_of_glory_on_use_%" then
					retain40 = retain40 + value
				elseif stat[1] == "chance_to_not_consume_glory_%" then
					notConsume = notConsume + value
				end
			end
		end
	end
	add(effect.qualityStats)
	if includeAltQualityStats then
		add(effect.altQualityStats)
	end
	return retain40, notConsume
end

local function squireCompanionInfo(build, group)
	if not group then
		return nil
	end
	local gemIndex, squireGem
	for index, gem in ipairs(group.gemList or { }) do
		if gem.enabled ~= false then
			local gemData = gem.gemData or (build.data.gems and (build.data.gems[gem.gemId] or (gem.id and build.data.gems[gem.id])))
			local effectId = gem.grantedEffectId or (gemData and gemData.grantedEffectId) or gem.skillId
			local effect = (effectId and build.data.skills and build.data.skills[effectId]) or gem.grantedEffect or (gemData and gemData.grantedEffect)
			if effect and effect.id == "SquireCompanionPlayer" then
				gemIndex, squireGem = index, gem
				break
			end
		end
	end
	if not squireGem then
		return nil
	end
	local itemsTab = build.itemsTab or { }
	local setId = squireGem.skillMinionItemSet or squireGem.skillMinionItemSetCalcs
	local set = setId and itemsTab.itemSets and itemsTab.itemSets[setId]
	if not set and itemsTab.itemSets then
		for _, id in ipairs(itemsTab.itemSetOrderList or { }) do
			local candidate = itemsTab.itemSets[id]
			if candidate and candidate.title == "Squire" then
				set, setId = candidate, id
				break
			end
		end
	end
	local slotNames = { }
	for _, slot in ipairs(itemsTab.orderedSlots or { }) do
		t_insert(slotNames, slot.slotName)
	end
	if #slotNames == 0 then
		slotNames = { "Weapon 1", "Weapon 2", "Helmet", "Body Armour", "Gloves", "Boots" }
	end
	local equipment = { }
	if set then
		for _, slotName in ipairs(slotNames) do
			local entry = set[slotName]
			local item = entry and itemsTab.items and itemsTab.items[entry.selItemId]
			if item then
				t_insert(equipment, {
					slot = slotName,
					name = item.name or item.title or item.baseName,
					base = item.baseName or (item.base and item.base.name),
					rarity = item.rarity,
				})
			end
		end
	end
	local socketedSkills = { }
	for index, gem in ipairs(group.gemList or { }) do
		if index ~= gemIndex and gem.enabled ~= false then
			local gemData = gem.gemData or (build.data.gems and (build.data.gems[gem.gemId] or (gem.id and build.data.gems[gem.id])))
			local name = (gem.nameSpec ~= nil and gem.nameSpec ~= "" and gem.nameSpec)
				or (gemData and gemData.name)
				or (gem.grantedEffect and gem.grantedEffect.name)
			if name then
				t_insert(socketedSkills, name)
			end
		end
	end
	local gemName = (squireGem.nameSpec ~= nil and squireGem.nameSpec ~= "" and squireGem.nameSpec)
		or (squireGem.gemData and squireGem.gemData.name) or "Summon Squire"
	return {
		present = true,
		gem = {
			slot = gemIndex,
			name = gemName,
			level = tonumber(squireGem.level),
			quality = tonumber(squireGem.quality) or 0,
		},
		itemSetId = set and setId or nil,
		itemSetTitle = set and set.title or nil,
		equipment = jsonArray(equipment),
		socketedSkills = jsonArray(socketedSkills),
		level = m_max(1, m_min(100, (tonumber(build.characterLevel) or 1) - 1)),
		levelSource = "SquireCompanionPlayer mercenary_companion_level_equals_player_level_minus_1 and Ext/Fixes/Squire.lua Squire.MinionLevel (character level - 1)",
	}
end

-- Evidence-backed encounter mechanics. The rules below quote the generated game data and fork/upstream
-- source available in this checkout; anything not established there stays in missingEvidence instead of
-- being invented.
local ENCOUNTER_MECHANIC_EVIDENCE = {
	sunder = {
		id = "sunder",
		name = "Sunder",
		sources = {
			{ path = "src/Data/Skills/act_str.lua", role = "SunderPlayer generated skill data" },
			{ path = "src/Data/Gems.lua", role = "Sunder gem metadata" },
		},
		evidence = {
			"src/Data/Skills/act_str.lua: SunderPlayer description says the fissure damages enemies in a sequence of areas and enemies hit by the wave release a shockwave; Hitting an enemy with Fully Broken Armour applies Sundered Armour.",
			"src/Data/Skills/act_str.lua: SunderPlayer level entries have additionalAttackTime = 0.7; statSet Wave is marked base_skill_show_average_damage_instead_of_dps (Average Damage mode) and has sunder_wave_max_steps = 5 and sunder_shockwave_limit_per_cascade = 7.",
		},
		missingEvidence = {
			"Fissure wave travel/step timing and shockwave cascade geometry are not modeled from game data.",
			"Fully Broken Armour state and Sundered Armour duration/uptime on the enemy are not simulated.",
			"Per-area hit ordering and enemy positioning are not modeled; callers supply action windows/timings.",
		},
		notes = "Average Damage mode uses PoB's TotalDPS + TotalDotDPS for per-second encounter DPS; wave/shockwave damage multiplicity is not inferred.",
	},
	heavy_stun = {
		id = "heavy_stun",
		name = "Heavy Stun",
		sources = {
			{ path = "src/Modules/CalcOffence.lua", role = "stun/heavy stun threshold and duration outputs" },
			{ path = "src/Ext/Engine/Knowledge.lua", role = "mechanic support record: heavy stun is approximated" },
			{ path = "src/Data/Skills/act_str.lua", role = "skills that consume or trigger on Heavy Stun" },
		},
		evidence = {
			"src/Modules/CalcOffence.lua: calculates per-hit HeavyStunBuildupAvg as a percentage of the enemy poise threshold and outputs EnemyStunDuration (base stun duration modified by increased/reduced/more duration and double-duration chance).",
			"src/Data/Skills/act_str.lua: Anchor Drop description triggers after Heavy Stunning a Rare or Unique enemy; Hammer of the Gods generates Glory by Heavy Stunning enemies and generates 100% of Monster Power as Glory per Heavy Stun.",
			"src/Data/Skills/other.lua: Liberator's Chariot builds Glory by Attacking and causes significant Stun buildup.",
		},
		missingEvidence = {
			"Poise modifiers applied after the hit and exact hit-by-hit poise along action paths are not simulated beyond the supplied action windows.",
		},
		notes = "Per-hit PoB HeavyStunBuildupAvg accumulates per target to 100%, opens a heavy-stun window using EnemyStunDuration (or a caller override), resets buildup, and decays after src/Data/Misc.lua monsterConstants poise_decay_delay_ms at poise_decay_%_per_second; caller triggers stay explicit.",
	},
	anchor_drop = {
		id = "anchor_drop",
		name = "Anchor Drop",
		sources = {
			{ path = "src/Data/Skills/act_str.lua", role = "AnchorDropPlayer generated skill data" },
			{ path = "src/Data/Uniques/mace.lua", role = "item granting and triggering Anchor Drop" },
			{ path = "src/Data/Gems.lua", role = "Anchor Drop gem metadata" },
		},
		evidence = {
			"src/Data/Skills/act_str.lua: AnchorDropPlayer has cooldown = 2 seconds and storedUses = 1 at all levels, mana cost 0, statSet constant skill_unscalable_fall_time_ms = 1500, trigger_anchor_drop_% = 100 and chance_to_crush_on_hit_% = 100; description says it triggers after Heavy Stunning a Rare or Unique enemy.",
			"src/Data/Uniques/mace.lua: item lines include 'Grants Skill: Level (1-20) Anchor Drop' and 'Trigger Anchor Drop Skill when you Heavy Stun Rare and Unique Enemies'.",
		},
		missingEvidence = {
			"Crush application duration/effect and slam targeting are not simulated.",
		},
		notes = "Cooldown 2s, storedUses 1, 1500ms fall delay, skill trigger after Heavy Stun Rare/Unique and caller enemy rarity checks are validated from generated data; simultaneous triggers use caller triggerPriority then supplied action order, and the heavy-stun event itself is caller-supplied or accumulated from PoB buildup.",
	},
	glory = {
		id = "glory",
		name = "Glory",
		sources = {
			{ path = "src/Data/Skills/act_str.lua", role = "Hammer of the Gods Glory requirement/generation constants and Walking Calamity alt quality" },
			{ path = "src/Data/Skills/act_int.lua", role = "Eclipse quality retain-40% chance" },
			{ path = "src/Data/Skills/act_dex.lua", role = "Spear of Solaris quality retain-40% chance" },
			{ path = "src/Data/Skills/other.lua", role = "Liberator's Chariot Glory requirement/generation constants" },
			{ path = "src/Data/StatDescriptions/skill_stat_descriptions.lua", role = "Glory requirement/generation and retain-40% stat descriptions" },
			{ path = "src/Data/StatDescriptions/stat_descriptions.lua", role = "chance to not consume Glory stat description" },
			{ path = "src/Modules/CalcTools.lua", role = "gem quality/alt-quality stat application (buildSkillInstanceStats)" },
			{ path = "src/Modules/CalcSetup.lua", role = "GemlingQuality flag selects altQualityStats" },
		},
		evidence = {
			"src/Data/Skills/act_str.lua: HammerOfTheGodsPlayer statSet constant active_skill_requires_X_glory = 20 and active_skill_generates_mp_%_glory_per_heavy_stun = 100.",
			"src/Data/Skills/other.lua: MountedChargePlayer (Liberator's Chariot) statSets have active_skill_requires_X_glory = 100, active_skill_generates_mp_%_glory_per_attack_hit = 100 and glory_generated_from_unique_monsters_+%_final = -50.",
			"src/Data/StatDescriptions/skill_stat_descriptions.lua: skill stat descriptions say the skill generates {0}% of Monster Power as Glory when you Hit with an Attack or Heavy Stun a target; active_skill_requires_X_glory says Requires {0} Glory to use.",
			"src/Modules/ConfigOptions.lua: monsterPower defaultPlaceholderState = 20; src/Modules/CalcSetup.lua: Base MonsterPower = 20 for a Unique enemy.",
			"src/Data/Skills/act_int.lua EclipsePlayer and src/Data/Skills/act_dex.lua SpearOfSolarisPlayer qualityStats have chance_to_retain_40%_of_glory_on_use_% = 1.25 per quality; src/Data/StatDescriptions/skill_stat_descriptions.lua describes it as '{0}% chance to retain 40% of Glory on use'.",
			"src/Data/Skills/act_str.lua HammerOfTheGodsPlayer and WalkingCalamityPlayer altQualityStats have chance_to_not_consume_glory_% = 1 per quality; src/Data/StatDescriptions/stat_descriptions.lua describes it as 'Skills have a {0}% chance to not consume Glory'.",
			"src/Modules/CalcTools.lua buildSkillInstanceStats applies qualityStats at quality > 0 and altQualityStats only when includeAltQualityStats is true (env.useAltGemQualityStats from GemlingQuality in src/Modules/CalcSetup.lua), using math.modf(coefficient * quality) and summing repeated stats; these two stats have no calc consumer, so PoB output does not expose them and Analysis reads them from skill data with the same rule.",
		},
		missingEvidence = {
			"Full Game Glory pool/cap is not established by evaluated PoB data (no max-Glory constant in src/Data/Misc.lua or skill data); initialGlory/maxGlory stay caller-supplied assumptions.",
			"Glory retain/not-consume chances are applied as deterministic expected values from skill quality data (chance clamped to 0-100%); actual random roll outcomes are not sampled.",
			"Monster rarity-to-Power rules beyond the config tooltip and the unique -50% constant are not inferred.",
		},
		notes = "Glory requirements, all skill-data generation constants (per-hit/per-heavy-stun/per-ailment/per-resource/flat events) with caller-supplied event counts, cited Monster Power default/override, insufficient-Glory action failures, and quality-derived retain-40%/not-consume chances (deterministic expected cost, not sampled rolls) are validated; the game pool cap stays caller-supplied.",
	},
	hammer_of_the_gods = {
		id = "hammer_of_the_gods",
		name = "Hammer of the Gods",
		sources = {
			{ path = "src/Data/Skills/act_str.lua", role = "HammerOfTheGodsPlayer generated skill data" },
			{ path = "src/Data/Gems.lua", role = "Hammer of the Gods gem metadata" },
		},
		evidence = {
			"src/Data/Skills/act_str.lua: HammerOfTheGodsPlayer description builds Glory by Heavy Stunning enemies and requires maximum Glory to manifest a hammer that falls after a short delay; statSet constant skill_unscalable_fall_time_ms = 2500, active_skill_requires_X_glory = 20 and active_skill_generates_mp_%_glory_per_heavy_stun = 100; stats include can_perform_skill_while_moving and global_always_hit.",
			"src/Data/Skills/act_str.lua: HammerOfTheGodsPlayer levels have attackSpeedMultiplier = -50 and mana costs per level; shield/weapon restrictions are in src/Data/Gems.lua.",
			"src/Data/Skills/act_str.lua: RollingSlamPlayer statSet 3 (Second Slam) has active_skill_damage_+%_final_against_heavy_stunned_enemies = 50; src/Modules/ModParser.lua maps 'against heavy stunned enemies' to ActorCondition enemy HeavyStunned; src/Modules/ConfigOptions.lua conditionEnemyHeavyStunned sets enemy HeavyStunned/Stunned/Immobilised.",
		},
		missingEvidence = {
			"Moving-cast occupancy nuance and dual-wield/target positioning are not separately modeled beyond caller timing and PoB outputs.",
		},
		notes = "Fall delay, mana cost and Glory requirement/generation come from generated data; action start is caller-supplied, impact is delayed by the cited fall time, and conditional heavy-stun damage uses a separate PoB recalculation with conditionEnemyHeavyStunned=true.",
	},
	chariot = {
		id = "chariot",
		name = "Liberator's Chariot",
		sources = {
			{ path = "src/Data/Skills/other.lua", role = "MountedChargePlayer generated skill data" },
			{ path = "src/Data/Gems.lua", role = "Liberator's Chariot gem metadata" },
			{ path = "src/Data/StatDescriptions/Specific_Skill_Stat_Descriptions/mounted_charge_statset_2.lua", role = "banner radius metres conversion and aura grant descriptions" },
		},
		evidence = {
			"src/Data/Skills/other.lua: MountedChargePlayer description builds Glory by Attacking and channels at maximum Glory; speed is affected by movement speed instead of Attack speed; constantStats include base_minimum_channel_time_ms = 500, channel_skill_start_animation_duration_override_ms = 500, active_skill_requires_X_glory = 100, active_skill_generates_mp_%_glory_per_attack_hit = 100, active_skill_hit_damage_stun_multiplier_+%_final = 400 and mounted_charge_movement_speed_+% = 30.",
			"src/Data/Skills/other.lua: MountedChargePlayer levels have attackTime = 500 and cost ManaPerMinute = 432; skillTypes include Channel, Travel, Banner and CanGainGlory.",
			"src/Data/Skills/other.lua: MountedChargePlayer Explosion statSet has active_skill_base_area_of_effect_radius = 24 and shield_charge_extra_distance = 80; Banners statSet has base_skill_effect_duration = 10000, active_skill_base_area_of_effect_radius = 45, mounted_charge_banner_stun_threshold_+% = 50, mounted_charge_banner_base_movement_velocity_+% = 10 and mounted_charge_banner_hit_damage_stun_multiplier_+% = 50.",
			"src/Data/StatDescriptions/Specific_Skill_Stat_Descriptions/mounted_charge_statset_2.lua describes the banner aura radius with divide_by_ten_1dp_if_required ('Banner Aura radius is {0} metres', 45 -> 4.5m), duration after Charge, and aura grants: {0}% increased Movement Speed, {0}% increased Stun Threshold and {0}% increased Stun Buildup.",
			"src/Modules: no mounted_charge_banner_* stat is consumed by a calculation module, so banner aura effect recalculation is not available from PoB output.",
		},
		missingEvidence = {
			"Obstacle geometry/damage path is not encoded in MountedChargePlayer data beyond shield_charge_extra_distance = 80 and Explosion radius = 24; collision remains a caller flag and obstacle placements are not simulated.",
			"Banner aura effect recalculation is not performed because PoB calculation modules do not consume mounted_charge_banner_* stats; the cited aura grants, 4.5m radius and 10s duration are reported as banner_placed event/action metadata, not applied to player/minion output or timeline stats.",
			"Automatic Monster Power-to-Glory accrual from rarity is not inferred beyond the cited MonsterPower default/override and per-attack-hit constant.",
		},
		notes = "Minimum channel time, start animation, mana-per-minute channel cost, attackTime, movement-speed charge travel time from base_speed and PoB movement speed, collision/banner events with cited banner duration/radius/aura grants, per-attack-hit Glory constant and Glory requirement are cited; occupancy below the minimum channel or computed travel time is rejected. Banner aura effects are declared metadata, not applied calculations.",
	},
	squire = {
		id = "squire",
		name = "Summon Squire",
		sources = {
			{ path = "src/Data/Skills/other.lua", role = "SquireCompanionPlayer generated skill data" },
			{ path = "src/Data/Gems.lua", role = "Summon Squire gem and support metadata" },
			{ path = "src/Ext/Fixes/Squire.lua", role = "fork companion item set/socketed skill hooks" },
			{ path = "src/Data/Misc.lua", role = "global_companion_resummon_time_ms = 15000" },
			{ path = "src/Modules/CalcOffence.lua", role = "MinionRevivalSpeed output for RevivingMinion skills" },
			{ path = "src/Modules/Data.lua", role = "CompanionRevivalTimeBase from global_companion_resummon_time_ms" },
			{ path = "src/Modules/CalcPerform.lua", role = "minion calculation with Squire hooks/output" },
		},
		evidence = {
			"src/Data/Skills/other.lua: SquireCompanionPlayer description says Summon Squire summons a Reviving Companion whose equipment is set in the Skills Panel and which uses socketed Skills; statSet constants include mercenary_companion_attributes_per_socketed_gem_of_attribute = 25, dynamic_minion_skills_used_in_8_seconds_damage_+%_final = 20, active_skill_minion_damage_taken_+%_final = -80 and mercenary_companion_level_equals_player_level_minus_1.",
			"src/Data/Skills/other.lua: SquireCompanionSupport requires Melee/Warcry/Mark and excludes InbuiltTrigger/SummonsTotem; src/Ext/Fixes/Squire.lua hooks companion item sets, socketed skills, MinionLevel (character level - 1) and MinionModDB attribute/aura mods into PoB calculations.",
			"src/Ext/Fixes/Squire.lua: the Summon Squire gem selects the Squire item set (skillMinionItemSet/skillMinionItemSetCalcs), Squire.MinionSkills creates the minion active skills from non-support socketed gems, and Squire.MinionModDB applies +25 per attribute gem (doubled for single-attribute gems).",
			"src/Modules/CalcOffence.lua: RevivingMinion skills output MinionRevivalSpeed = base * (1 / MinionRevivalSpeed). src/Modules/Data.lua sets CompanionRevivalTimeBase from src/Data/Misc.lua global_companion_resummon_time_ms = 15000 -> 15s.",
			"src/Ext/Engine/Knowledge.lua reports the Squire companion as supported via fork fixes and dependent on character API importing companion items separately.",
		},
		missingEvidence = {
			"Companion AI decision timing, positioning and automatic action scheduling are not simulated; callers supply explicit actions or a squireSchedule interval/template.",
			"Revive events are not scheduled automatically; the deterministic PoB MinionRevivalSpeed duration is reported, but when a downed companion revives remains caller timing.",
			"Companion equipment/minion stats come from PoB's Squire item-set and minion calculation outputs rather than an independent stat re-derivation; without those outputs only selected set/items/socketed skills are reported.",
		},
		notes = "When a Squire skill/group is present its PoB minion output and revival speed can be referenced, and the selected Squire item set/equipment/socketed skills/companion level are reported alongside minion output stats; request.squireSchedule/autoSquire still auto-expands a caller-supplied interval/template into encounter actions.",
	},
}

local function groupMechanicInfo(build, groupIndex)
	local group = build.skillsTab.socketGroupList and build.skillsTab.socketGroupList[groupIndex]
	local info = {
		groupId = groupIndex,
		skillNames = { },
		mechanics = { },
		requiresGlory = nil,
		fallDelaySeconds = nil,
		minChannelSeconds = nil,
		channelStartAnimationSeconds = nil,
		cooldownSeconds = nil,
		manaPerMinute = nil,
		attackTimeSeconds = nil,
		additionalAttackTimeSeconds = nil,
		averageDamageMode = false,
		storedUses = nil,
		gloryPercentHeavyStun = 0,
		gloryPercentAttackHit = 0,
		gloryUniqueMonsterFinal = 0,
		gloryPercentEvents = { },
		gloryHundredTimesEvents = { },
		gloryFlatEvents = { },
		gloryResourcePercent = { },
		gloryRetain40ChancePercent = 0,
		gloryNotConsumeChancePercent = 0,
		chargeSpeedPercent = 0,
		chargeExtraDistance = nil,
		explosionRadius = nil,
		bannerDurationSeconds = nil,
		bannerRadius = nil,
		bannerMovementSpeedPercent = nil,
		bannerStunThresholdPercent = nil,
		bannerStunBuildupPercent = nil,
		bannerAura = nil,
		squireAttributesPerGem = nil,
		squireDynamicMinionDamageFinal = nil,
		squireMinionDamageTakenFinal = nil,
		squireCompanion = nil,
		evidence = { },
	}
	if not group then
		return info
	end
	local mainEnv = build.calcsTab and build.calcsTab.mainEnv
	local includeAltQualityStats = false
	if mainEnv then
		if mainEnv.useAltGemQualityStats ~= nil then
			includeAltQualityStats = mainEnv.useAltGemQualityStats and true or false
		elseif mainEnv.modDB and type(mainEnv.modDB.Flag) == "function" then
			includeAltQualityStats = mainEnv.modDB:Flag(nil, "GemlingQuality") and true or false
		end
	end
	local function addMechanic(id)
		if not info.mechanics[id] then
			info.mechanics[id] = true
			info.mechanicsList = info.mechanicsList or { }
			t_insert(info.mechanicsList, id)
		end
	end
	local function addEvidence(text)
		for _, existing in ipairs(info.evidence) do
			if existing == text then
				return
			end
		end
		t_insert(info.evidence, text)
	end
	for _, gem in ipairs(group.gemList or { }) do
		if gem.enabled ~= false then
			local gemData = gem.gemData or (build.data.gems and (build.data.gems[gem.gemId] or (gem.id and build.data.gems[gem.id]))) or nil
			local effectId = gem.grantedEffectId or (gemData and gemData.grantedEffectId) or gem.skillId
			local effect = (effectId and build.data.skills and build.data.skills[effectId]) or gem.grantedEffect or (gemData and gemData.grantedEffect)
			local name = gem.nameSpec or (gemData and gemData.name) or (effect and effect.name) or gem.gemId or ("gem " .. tostring(effectId))
			if name then
				t_insert(info.skillNames, name)
			end
			local lower = tostring(name):lower()
			local effectLower = tostring(effectId or ""):lower()
			if lower == "sunder" or effectLower == "sunderplayer" then
				addMechanic("sunder")
				addEvidence("SunderPlayer data: additionalAttackTime=0.7, Average Damage mode, wave max steps 5, shockwave limit 7 (src/Data/Skills/act_str.lua)")
			elseif lower:find("hammer of the gods", 1, true) or effectLower == "hammerofthegodsplayer" then
				addMechanic("hammer_of_the_gods")
				addMechanic("glory")
				addEvidence("HammerOfTheGodsPlayer data: fall 2500ms, requires 20 Glory (src/Data/Skills/act_str.lua)")
			elseif lower:find("anchor drop", 1, true) or effectLower == "anchordropplayer" then
				addMechanic("anchor_drop")
				addEvidence("AnchorDropPlayer data: cooldown 2s, storedUses 1, fall 1500ms, trigger after Heavy Stun Rare/Unique (src/Data/Skills/act_str.lua, src/Data/Uniques/mace.lua)")
			elseif lower:find("chariot", 1, true) or effectLower == "mountedchargeplayer" then
				addMechanic("chariot")
				addMechanic("glory")
				addEvidence("MountedChargePlayer data: requires 100 Glory, min channel 500ms, start animation 500ms, attackTime 500ms/ManaPerMinute 432, movement speed scaling (src/Data/Skills/other.lua)")
			elseif (lower:find("squire", 1, true) or effectLower:find("squire", 1, true)) and effectLower ~= "squirecompanionsupport" then
				addMechanic("squire")
				addEvidence("SquireCompanionPlayer data and Ext/Fixes/Squire.lua companion hooks")
			elseif effectLower == "squirecompanionsupport" then
				addMechanic("squire")
				addEvidence("SquireCompanionSupport data: requires Melee/Warcry/Mark, excludes InbuiltTrigger/SummonsTotem (src/Data/Skills/other.lua)")
			end
			if effect then
				local level = tonumber(gem.level) or 20
				local levelTable = effect.levels and (effect.levels[level] or effect.levels[#effect.levels]) or nil
				if not levelTable and effect.levels then
					local best = 0
					for key in pairs(effect.levels) do
						if tonumber(key) and tonumber(key) <= level and tonumber(key) > best then
							best = tonumber(key)
						end
					end
					levelTable = effect.levels[best]
				end
				if levelTable then
					if tonumber(levelTable.cooldown) then
						info.cooldownSeconds = m_max(info.cooldownSeconds or 0, tonumber(levelTable.cooldown))
					end
					if tonumber(levelTable.attackTime) then
						info.attackTimeSeconds = tonumber(levelTable.attackTime) / 1000
					end
					if tonumber(levelTable.additionalAttackTime) then
						info.additionalAttackTimeSeconds = tonumber(levelTable.additionalAttackTime)
					end
					if tonumber(levelTable.cost and levelTable.cost.ManaPerMinute) then
						info.manaPerMinute = tonumber(levelTable.cost.ManaPerMinute)
					end
					if tonumber(levelTable.storedUses) then
						info.storedUses = m_max(info.storedUses or 0, tonumber(levelTable.storedUses))
					end
				end
				if effect.castTime and tonumber(effect.castTime) then
					info.castTimeSeconds = tonumber(effect.castTime)
				end
				local quality = tonumber(gem.quality) or 0
				local retain40, notConsume = qualityGloryChances(effect, quality, includeAltQualityStats)
				if retain40 > 0 then
					info.gloryRetain40ChancePercent = m_max(info.gloryRetain40ChancePercent or 0, retain40)
					addMechanic("glory")
					addEvidence(("qualityStats chance_to_retain_40%%_of_glory_on_use_%%=%s at quality %s on %s (src/Modules/CalcTools.lua buildSkillInstanceStats floor(coef*quality))"):format(
						tostring(retain40), tostring(quality), tostring(effect.id or name)))
				end
				if notConsume > 0 then
					info.gloryNotConsumeChancePercent = m_max(info.gloryNotConsumeChancePercent or 0, notConsume)
					addMechanic("glory")
					addEvidence(("altQualityStats chance_to_not_consume_glory_%%=%s at quality %s on %s with includeAltQualityStats=%s (GemlingQuality; src/Modules/CalcTools.lua buildSkillInstanceStats)"):format(
						tostring(notConsume), tostring(quality), tostring(effect.id or name), tostring(includeAltQualityStats)))
				end
				for _, statSet in ipairs(effect.statSets or { }) do
					for _, constant in ipairs(statSet.constantStats or { }) do
						if type(constant) == "table" and type(constant[1]) == "string" then
							local key, value = constant[1], tonumber(constant[2])
							if key == "skill_unscalable_fall_time_ms" and value then
								info.fallDelaySeconds = m_max(info.fallDelaySeconds or 0, value / 1000)
								addEvidence("statSet constant skill_unscalable_fall_time_ms=" .. tostring(value))
							elseif key == "base_minimum_channel_time_ms" and value then
								info.minChannelSeconds = m_max(info.minChannelSeconds or 0, value / 1000)
								addEvidence("statSet constant base_minimum_channel_time_ms=" .. tostring(value))
							elseif key == "channel_skill_start_animation_duration_override_ms" and value then
								info.channelStartAnimationSeconds = value / 1000
							elseif key == "active_skill_requires_X_glory" and value then
								if not info.requiresGlory or value > info.requiresGlory then
									info.requiresGlory = value
								end
								addMechanic("glory")
								addEvidence("statSet constant active_skill_requires_X_glory=" .. tostring(value))
							elseif key == "active_skill_generates_mp_%_glory_per_heavy_stun" and value then
								info.gloryPercentHeavyStun = m_max(info.gloryPercentHeavyStun or 0, value)
								info.gloryPercentEvents.heavy_stun = m_max(info.gloryPercentEvents.heavy_stun or 0, value)
								addMechanic("glory")
								addEvidence("statSet constant active_skill_generates_mp_%_glory_per_heavy_stun=" .. tostring(value))
							elseif key == "active_skill_generates_mp_%_glory_per_attack_hit" and value then
								info.gloryPercentAttackHit = m_max(info.gloryPercentAttackHit or 0, value)
								info.gloryPercentEvents.attack_hit = m_max(info.gloryPercentEvents.attack_hit or 0, value)
								addMechanic("glory")
								addEvidence("statSet constant active_skill_generates_mp_%_glory_per_attack_hit=" .. tostring(value))
							elseif key == "glory_generated_from_unique_monsters_+%_final" and value then
								info.gloryUniqueMonsterFinal = value
								addMechanic("glory")
								addEvidence("statSet constant glory_generated_from_unique_monsters_+%_final=" .. tostring(value))
							elseif key:match("^active_skill_generates_mp_%%_glory_per_(.+)$") and value then
								local event = key:match("^active_skill_generates_mp_%%_glory_per_(.+)$")
								info.gloryPercentEvents[event] = m_max(info.gloryPercentEvents[event] or 0, value)
								addMechanic("glory")
								addEvidence("statSet constant " .. key .. "=" .. tostring(value))
							elseif key:match("^active_skill_hundred_times_generates_glory_per_(.+)$") and value then
								local event = key:match("^active_skill_hundred_times_generates_glory_per_(.+)$")
								info.gloryHundredTimesEvents[event] = m_max(info.gloryHundredTimesEvents[event] or 0, value)
								addMechanic("glory")
								addEvidence("statSet constant " .. key .. "=" .. tostring(value))
							elseif key:match("^active_skill_generates_%%_of_(.+)_as_glory$") and value then
								local resource = key:match("^active_skill_generates_%%_of_(.+)_as_glory$")
								info.gloryResourcePercent[resource] = m_max(info.gloryResourcePercent[resource] or 0, value)
								addMechanic("glory")
								addEvidence("statSet constant " .. key .. "=" .. tostring(value))
							elseif (key:match("^gain_X_glory_when_(.+)$") or key:match("^active_skill_generates_X_glory_per_(.+)$")) and value then
								local rawEvent = key:match("^gain_X_glory_when_(.+)$") or key:match("^active_skill_generates_X_glory_per_(.+)$")
								local event = rawEvent == "an_enemy_is_killed" and "kill"
									or rawEvent == "a_shade_is_created" and "shade"
									or rawEvent == "boosted_skill_use" and "boosted_skill"
									or rawEvent
								info.gloryFlatEvents[event] = m_max(info.gloryFlatEvents[event] or 0, value)
								info.gloryFlatSources = info.gloryFlatSources or { }
								info.gloryFlatSources[event] = key
								addMechanic("glory")
								addEvidence("statSet constant " .. key .. "=" .. tostring(value))
							elseif key == "mounted_charge_movement_speed_+%" and value then
								info.chargeSpeedPercent = value
								addEvidence("statSet constant mounted_charge_movement_speed_+%=" .. tostring(value))
							elseif key == "shield_charge_extra_distance" and value then
								info.chargeExtraDistance = value
								addEvidence("statSet constant shield_charge_extra_distance=" .. tostring(value))
							elseif key == "mounted_charge_banner_stun_threshold_+%" and value then
								info.bannerStunThresholdPercent = value
								addEvidence("statSet constant mounted_charge_banner_stun_threshold_+%=" .. tostring(value))
							elseif key == "mounted_charge_banner_base_movement_velocity_+%" and value then
								info.bannerMovementSpeedPercent = value
								addEvidence("statSet constant mounted_charge_banner_base_movement_velocity_+%=" .. tostring(value))
							elseif key == "mounted_charge_banner_hit_damage_stun_multiplier_+%" and value then
								info.bannerStunBuildupPercent = value
								addEvidence("statSet constant mounted_charge_banner_hit_damage_stun_multiplier_+%=" .. tostring(value))
							elseif key == "base_skill_effect_duration" and value and info.mechanics and info.mechanics.chariot then
								info.bannerDurationSeconds = value / 1000
								addEvidence("statSet constant base_skill_effect_duration=" .. tostring(value))
							elseif key == "active_skill_base_area_of_effect_radius" and value and info.mechanics and info.mechanics.chariot then
								if statSet.label == "Banners" then
									info.bannerRadius = value
									addEvidence("Banners statSet active_skill_base_area_of_effect_radius=" .. tostring(value) .. " (4.5m via divide_by_ten_1dp_if_required description)")
								elseif statSet.label == "Explosion" then
									info.explosionRadius = value
								end
							elseif key == "mercenary_companion_attributes_per_socketed_gem_of_attribute" and value then
								info.squireAttributesPerGem = value
								addEvidence("statSet constant mercenary_companion_attributes_per_socketed_gem_of_attribute=" .. tostring(value))
							elseif key == "dynamic_minion_skills_used_in_8_seconds_damage_+%_final" and value then
								info.squireDynamicMinionDamageFinal = value
								addEvidence("statSet constant dynamic_minion_skills_used_in_8_seconds_damage_+%_final=" .. tostring(value))
							elseif key == "active_skill_minion_damage_taken_+%_final" and value then
								info.squireMinionDamageTakenFinal = value
								addEvidence("statSet constant active_skill_minion_damage_taken_+%_final=" .. tostring(value))
							end
						end
					end
					for _, stat in ipairs(statSet.stats or { }) do
						if type(stat) == "string" then
							if stat == "base_skill_show_average_damage_instead_of_dps" then
								info.averageDamageMode = true
							end
						end
					end
				end
			end
		end
	end
	info.mechanicsList = info.mechanicsList or { }
	if info.bannerMovementSpeedPercent or info.bannerStunThresholdPercent or info.bannerStunBuildupPercent then
		info.bannerAura = {
			movementSpeedPercent = info.bannerMovementSpeedPercent,
			stunThresholdPercent = info.bannerStunThresholdPercent,
			stunBuildupPercent = info.bannerStunBuildupPercent,
			durationSeconds = info.bannerDurationSeconds,
			radius = info.bannerRadius,
			radiusMeters = info.bannerRadius and info.bannerRadius / 10 or nil,
			source = "MountedChargePlayer Banners statSet constants and mounted_charge_statset_2.lua stat descriptions; reported metadata only, not applied to PoB output",
		}
	end
	if info.mechanics.squire then
		info.squireCompanion = squireCompanionInfo(build, group)
		if info.squireCompanion then
			info.squireCompanion.constants = {
				attributesPerSocketedGem = info.squireAttributesPerGem,
				dynamicMinionSkillDamageFinalPercent = info.squireDynamicMinionDamageFinal,
				minionDamageTakenFinalPercent = info.squireMinionDamageTakenFinal,
			}
		end
	end
	return info
end

local function detectBuildMechanics(build, groupInfos)
	local present = { }
	for _, info in pairs(groupInfos or { }) do
		for _, id in ipairs(info.mechanicsList or { }) do
			present[id] = true
		end
	end
	local function scanText(text)
		local lower = tostring(text or ""):lower()
		if lower:find("anchor drop", 1, true) or lower:find("anchordropplayer", 1, true) then present.anchor_drop = true end
		if lower:find("hammer of the gods", 1, true) or lower:find("hammerofthegods", 1, true) then present.hammer_of_the_gods = true end
		if lower:find("liberator's chariot", 1, true) or lower:find("mountedcharge", 1, true) then present.chariot = true end
		if lower:find("summon squire", 1, true) or lower:find("squirecompanion", 1, true) then present.squire = true end
		if lower:find("sunder", 1, true) and not lower:find("elemental sundering", 1, true) then present.sunder = true end
		if lower:find("glory", 1, true) then present.glory = true end
		if lower:find("heavy stun", 1, true) or lower:find("heavystun", 1, true) then present.heavy_stun = true end
	end
	for _, entry in pairs(build.data and build.data.skills or { }) do
		if entry.name == "Sunder" or entry.name == "Anchor Drop" or entry.name == "Hammer of the Gods" or entry.name == "Liberator's Chariot" or entry.name == "Summon Squire" then
			-- Skill data alone is catalog presence, not build presence; only scan build equipment/gems below.
		end
	end
	for _, slot in pairs(build.itemsTab and build.itemsTab.slots or { }) do
		local item = slot and build.itemsTab.items[slot.selItemId]
		if item then
			local ok, raw = pcall(function() return item:BuildRaw() end)
			if ok and raw then
				scanText(raw)
			end
		end
	end
	for _, group in ipairs(build.skillsTab and build.skillsTab.socketGroupList or { }) do
		if group.enabled ~= false then
		scanText(tostring(group.label or "") .. " " .. tostring(group.source or ""))
		for _, gem in ipairs(group.gemList or { }) do
			if gem.enabled ~= false then
				local gemData = gem.gemData or (build.data.gems and (build.data.gems[gem.gemId] or (gem.id and build.data.gems[gem.id])))
				local effect = build.data and build.data.skills and build.data.skills[gem.skillId or gem.grantedEffectId or (gemData and gemData.grantedEffectId)]
				scanText(tostring(gem.nameSpec or "") .. " " .. tostring(gemData and gemData.name or "") .. " "
					.. tostring(gem.gemId or "") .. " " .. tostring(gem.skillId or gem.grantedEffectId or "") .. " "
					.. tostring(effect and effect.name or ""))
			end
		end
		end
	end
	for _, node in pairs(build.spec and build.spec.allocNodes or { }) do
		scanText(tostring(node.modKey or "") .. " " .. tostring(node.dn or "") .. " " .. tostring(node.name or ""))
		for _, granted in ipairs(node.grantedSkills or { }) do
			local effect = build.data and build.data.skills and build.data.skills[granted.skillId or granted.skillId]
			scanText(tostring(granted.skillId or "") .. " " .. tostring(granted.nameSpec or "") .. " " .. tostring(effect and effect.name or ""))
		end
	end
	return present
end

local INCOMING_ROLL_CHANCE_FIELDS = {
	"EvadeChance", "MeleeEvadeChance", "ProjectileEvadeChance", "SpellEvadeChance", "SpellProjectileEvadeChance",
	"ConfiguredEvadeChance", "DeflectChance", "DeflectEffect",
	"BlockChance", "ProjectileBlockChance", "SpellBlockChance", "SpellProjectileBlockChance",
	"EffectiveBlockChance", "EffectiveProjectileBlockChance", "EffectiveSpellBlockChance", "EffectiveSpellProjectileBlockChance",
	"BlockEffect", "SpellSuppressionChance", "EffectiveSpellSuppressionChance", "SpellSuppressionEffect",
	"AttackDodgeChance", "SpellDodgeChance", "EffectiveAttackDodgeChance", "EffectiveSpellDodgeChance",
	"AvoidAllDamageFromHitsChance", "AvoidProjectilesChance",
	"MeleeNotHitChance", "ProjectileNotHitChance", "SpellNotHitChance", "SpellProjectileNotHitChance", "UntypedNotHitChance",
}

local function incomingRollChances(actorOutput)
	if type(actorOutput) ~= "table" then
		return nil
	end
	local chances = { }
	for _, field in ipairs(INCOMING_ROLL_CHANCE_FIELDS) do
		local value = tonumber(actorOutput[field])
		if isFinite(value) then
			chances[field] = value
		end
	end
	if next(chances) == nil then
		return nil
	end
	return {
		sampled = false,
		applied = false,
		chances = chances,
		source = "PoB CalcDefence output probability fields (evasion/block/deflect/dodge/suppression/avoidance); not sampled or applied, each supplied hit is deducted as not evaded/blocked/deflected/suppressed unless PoB's 100% deterministic avoidance is part of takenHitFromDamage",
	}
end

function Analysis.Encounter(build, request)
	request = type(request) == "table" and request or { }
	local duration = tonumber(request.duration)
	if not isFinite(duration) or duration <= 0 then
		error("encounter needs 'duration', a positive number of seconds", 0)
	end
	local rawActions = request.actions
	if type(rawActions) ~= "table" then
		error("encounter needs 'actions', a list of { skill?, at?, duration?, ... }", 0)
	end
	local squireScheduleUsed = false
	local squireScheduleSpec = type(request.squireSchedule) == "table" and request.squireSchedule
		or (type(request.autoSquire) == "table" and request.autoSquire or nil)
	if squireScheduleSpec then
		local interval = tonumber(squireScheduleSpec.interval or squireScheduleSpec.every)
		if not interval or interval <= 0 then
			error("encounter squireSchedule.interval must be a positive number of seconds", 0)
		end
		local startAt = tonumber(squireScheduleSpec.start or squireScheduleSpec.at) or 0
		local actionDuration = tonumber(squireScheduleSpec.duration) or interval
		local occupancy = tonumber(squireScheduleSpec.occupancy) or 0
		local countLimit = tonumber(squireScheduleSpec.count)
		local copy = { }
		for index, raw in ipairs(rawActions) do copy[index] = raw end
		local skillRef = squireScheduleSpec.skill or squireScheduleSpec.group or "Summon Squire"
		local index = 0
		local at = startAt
		while at < duration - 1e-9 and (not countLimit or index < countLimit) and index < 1000 do
			index = index + 1
			local entry = {
				skill = skillRef,
				at = at,
				duration = actionDuration,
				occupancy = occupancy,
				name = squireScheduleSpec.name and (tostring(squireScheduleSpec.name) .. " " .. tostring(index))
					or ("Squire action " .. tostring(index)),
				source = "autoSquire",
			}
			for key, value in pairs(type(squireScheduleSpec.action) == "table" and squireScheduleSpec.action or { }) do
				if entry[key] == nil then entry[key] = value end
			end
			t_insert(copy, entry)
			at = at + interval
		end
		rawActions = copy
		squireScheduleUsed = true
	end
	local settings = resolveSettings(build, request.settings)
	local warnings = { }
	local enemy = request.enemy
	local enemyAssumptions = { }
	if type(enemy) == "table" then
		for var, value in pairs(enemy) do
			if var == "settings" and type(value) == "table" then
				local enemySettings = resolveSettings(build, value)
				for key, settingValue in pairs(enemySettings.config) do
					settings.config[key] = settingValue
				end
				if enemySettings.profile then
					settings.profile = enemySettings.profile
				end
				if enemySettings.uptimes ~= nil then
					settings.uptimes = enemySettings.uptimes
				end
				settings.hasOverrides = settings.hasOverrides or enemySettings.hasOverrides
				appendAssumptions(enemyAssumptions, enemySettings.assumptions)
				appendWarnings(warnings, enemySettings.warnings)
			elseif optionOf(var) then
				settings.config[var] = value
				settings.hasOverrides = true
			end
		end
	end
	local unsupported = {
		"enemy AI, movement and distance are not simulated; action timings are caller-supplied",
		"general stuns/crowd control, damage-over-time ramp on enemies, buff/debuff stacking across actions and boss phase changes are not simulated",
		"incoming hits without a damage type (or with mitigation disabled) are deducted unmitigated; PoB evasion/block/deflect rolls are reported as chances but not sampled",
	}
	local assumptions = {
		"Timeline is an approximation assembled from PoB's per-skill sustained outputs and caller-supplied action timings; action occupancy, cooldowns, resources and dependent mechanics are validated separately from these approximate totals.",
		"Overlapping sustained action intervals are summed in the approximate totals; occupancy/cooldown/resource/trigger violations are reported in timelineValidation and do not make the rotation executable.",
	}
	appendAssumptions(assumptions, enemyAssumptions)
	local hitList = request.incomingHits
	if type(hitList) ~= "table" and type(request.assumptions) == "table" then
		hitList = request.assumptions.incomingHits
	end

	local scenario
	local stopReason = nil
	local evaluatedTimes = 0
	local result = withSettings(build, settings, function(profile, effectiveScenario)
		scenario = effectiveScenario
		local outputCache = { }
		local resourceOutput = averageCalcOutput(build, profile, { })
		local movementSpeedMod = tonumber(resourceOutput.EffectiveMovementSpeedMod)
			or tonumber(resourceOutput.MovementSpeedMod) or 1
		local baseMovementSpeed = tonumber(data and data.characterConstants and data.characterConstants.base_speed) or 37
		local function normalizeDamageType(value)
			if value == nil then return nil end
			local text = tostring(value):lower()
			if text == "phys" or text == "physical" then return "Physical" end
			if text == "fire" then return "Fire" end
			if text == "cold" then return "Cold" end
			if text == "lightning" or text == "light" then return "Lightning" end
			if text == "chaos" then return "Chaos" end
			return nil
		end
		local resolvedHits = { }
		if type(hitList) == "table" then
			local calcs = build.calcsTab and build.calcsTab.calcs
			local actor = build.calcsTab and build.calcsTab.mainEnv and build.calcsTab.mainEnv.player
			for _, hit in ipairs(hitList) do
				if type(hit) == "table" and isFinite(tonumber(hit.amount)) then
					local rawAmount = tonumber(hit.amount)
					local at = tonumber(hit.at) or 0
					local damageType = normalizeDamageType(hit.type or hit.damageType or hit.element)
					local mitigated = false
					local effective = rawAmount
					local damages = nil
					local rollChances = incomingRollChances(actor and actor.output)
					if rawAmount > 0 and damageType and hit.mitigate ~= false then
						if calcs and type(calcs.takenHitFromDamage) == "function" and actor and actor.output then
							local ok, total, parts = pcall(calcs.takenHitFromDamage, rawAmount, damageType, actor)
							if ok and tonumber(total) then
								effective = tonumber(total)
								mitigated = true
								damages = parts
							else
								warnings[#warnings + 1] = "incoming hit at " .. tostring(at) .. " could not use PoB mitigation; kept unmitigated"
							end
						else
							warnings[#warnings + 1] = "incoming hit at " .. tostring(at) .. " has no PoB defence actor; kept unmitigated"
						end
					elseif rawAmount > 0 and (hit.type or hit.damageType or hit.element) ~= nil and damageType == nil then
						warnings[#warnings + 1] = "incoming hit at " .. tostring(at) .. " has an unknown damage type; kept unmitigated"
					end
					t_insert(resolvedHits, {
						at = at,
						amount = effective,
						rawAmount = rawAmount,
						damageType = damageType,
						mitigated = mitigated,
						mitigationSource = mitigated and "PoB CalcDefence.takenHitFromDamage" or "caller-supplied unmitigated amount",
						damages = damages,
						rollChances = rollChances,
					})
				end
			end
			t_sort(resolvedHits, function(a, b) return a.at < b.at end)
		end
		local callerResources = type(request.resources) == "table" and request.resources or { }
		local resourceOverride = { }
		local function overriddenResource(key, fallback)
			local value = tonumber(callerResources[key])
			if isFinite(value) and value >= 0 then
				resourceOverride[key] = value
				return value
			end
			return fallback
		end
		local resourcesStart = {
			life = overriddenResource("life", tonumber(resourceOutput.LifeUnreserved) or tonumber(resourceOutput.Life) or 0),
			energyShield = overriddenResource("energyShield", tonumber(resourceOutput.EnergyShield) or 0),
			mana = overriddenResource("mana", tonumber(resourceOutput.ManaUnreserved) or tonumber(resourceOutput.Mana) or 0),
		}
		local resourcesMax = {
			life = tonumber(resourceOutput.Life) or resourcesStart.life,
			energyShield = tonumber(resourceOutput.EnergyShield) or resourcesStart.energyShield,
			mana = tonumber(resourceOutput.Mana) or resourcesStart.mana,
		}
		for key, maxValue in pairs({ life = "life", energyShield = "energyShield", mana = "mana" }) do
			if resourcesStart[key] > resourcesMax[key] then
				resourcesMax[key] = resourcesStart[key]
			end
		end
		local resourceTotals = {
			life = tonumber(resourceOutput.Life) or resourcesStart.life,
			energyShield = tonumber(resourceOutput.EnergyShield) or resourcesStart.energyShield,
			mana = tonumber(resourceOutput.Mana) or resourcesStart.mana,
		}
		local regen = {
			life = tonumber(resourceOutput.NetLifeRegen) or tonumber(resourceOutput.LifeRegenRecovery) or 0,
			mana = tonumber(resourceOutput.NetManaRegen) or tonumber(resourceOutput.ManaRegenRecovery) or 0,
		}
		local esRechargeRate = tonumber(resourceOutput.EnergyShieldRecharge) or 0
		local esRechargeDelay = tonumber(resourceOutput.EnergyShieldRechargeDelay) or 0
		local esRechargeEnabled = esRechargeRate > 0 and resourceOutput.EnergyShieldRechargeAppliesToEnergyShield ~= false
		local totalEsRecharged = 0
		local actions = { }
		local averageGroups = { }
		local boundaries = { 0, duration }
		local groupMechanicCache = { }
		local startingGlory = tonumber(request.initialGlory or request.glory or callerResources.glory) or 0
		if not isFinite(startingGlory) or startingGlory < 0 then
			error("encounter initialGlory must be a non-negative number", 0)
		end
		local maxGlory = tonumber(request.maxGlory or callerResources.maxGlory)
		if maxGlory ~= nil and (not isFinite(maxGlory) or maxGlory < 0) then
			error("encounter maxGlory must be a non-negative number", 0)
		end
		local explicitMonsterPower = tonumber(request.monsterPower or callerResources.monsterPower
			or (type(enemy) == "table" and tonumber(enemy.monsterPower)))
		if explicitMonsterPower ~= nil and (not isFinite(explicitMonsterPower) or explicitMonsterPower < 0) then
			error("encounter monsterPower must be a non-negative number", 0)
		end
		local enemyRarity = nil
		if type(enemy) == "table" and enemy.rarity ~= nil then
			enemyRarity = tostring(enemy.rarity):lower()
		elseif request.enemyRarity ~= nil then
			enemyRarity = tostring(request.enemyRarity):lower()
		end
		local enemyStunOverride = tonumber(request.enemyStunDuration or request.stunDuration
			or (type(request.assumptions) == "table" and request.assumptions.enemyStunDuration))
		local targetList, targetById = { }, { }
		local function addTarget(id, entry)
			id = tostring(id)
			local rarity = entry and entry.rarity ~= nil and tostring(entry.rarity):lower() or enemyRarity
			local stun = entry and tonumber(entry.enemyStunDuration or entry.stunDuration) or nil
			local target = { id = id, rarity = rarity, enemyStunDuration = stun }
			targetList[#targetList + 1] = target
			targetById[id] = target
		end
		local rawTargets = request.enemies or request.targets
		if type(rawTargets) == "table" then
			if #rawTargets > 0 then
				for targetIndex, entry in ipairs(rawTargets) do
					if type(entry) == "table" then
						addTarget(entry.id or entry.name or ("enemy" .. tostring(targetIndex)), entry)
					else
						addTarget("enemy" .. tostring(targetIndex), { rarity = entry })
					end
				end
			else
				for id, entry in pairs(rawTargets) do
					if type(entry) == "table" then
						addTarget(entry.id or id, entry)
					else
						addTarget(id, { rarity = entry })
					end
				end
				t_sort(targetList, function(a, b) return a.id < b.id end)
			end
		end
		if #targetList == 0 then
			addTarget("enemy1", { rarity = enemyRarity, enemyStunDuration = enemyStunOverride })
		end
		local defaultTarget = targetList[1].id
		local function resolveTargetId(raw)
			local value = raw.target or raw.targetId
			if value == nil and type(raw.enemy) == "string" then value = raw.enemy end
			if value == nil or value == "" then return defaultTarget end
			value = tostring(value)
			if not targetById[value] then
				error(("unknown encounter target '%s'"):format(value), 0)
			end
			return value
		end
		local directGloryEventKeys = {
			freeze = "freeze", ignite = "ignite", shock = "shock",
			elementalHit = "elemental_hit", elemental_hit = "elemental_hit",
			chaosHit = "chaos_hit", chaos_hit = "chaos_hit",
			armourBreak = "armour_break", armour_break = "armour_break",
			bleed = "bleed", hit = "hit", kill = "kill", kills = "kill",
			shade = "shade", shades = "shade",
			boostedSkill = "boosted_skill", boostedSkills = "boosted_skill",
			wardSpent = "ward_spent", lifeSpent = "life_spent",
			darknessGained = "darkness_gained", excessRage = "excess_rage_gained",
		}
		for index, raw in ipairs(rawActions) do
			stopReason = Work.Poll()
			if stopReason then break end
			if type(raw) ~= "table" then
				error("each encounter action must be a table", 0)
			end
			local groupIndex = resolveSkillGroup(build, raw.skill or raw.group)
			local info = groupOutput(build, profile, groupIndex, outputCache)
			if info.showAverageMode then
				averageGroups[groupIndex] = true
			end
			local mechanics = groupMechanicCache[groupIndex]
			if not mechanics then
				mechanics = groupMechanicInfo(build, groupIndex)
				groupMechanicCache[groupIndex] = mechanics
			end
			local at = tonumber(raw.at) or 0
			if at < 0 then
				error("action 'at' cannot be negative", 0)
			end
			local stop
			if raw.duration ~= nil then
				stop = at + (tonumber(raw.duration) or 0)
			elseif raw["until"] ~= nil then
				stop = tonumber(raw["until"])
			else
				stop = duration
			end
			stop = m_min(duration, m_max(at, stop))
			local rampSeconds = tonumber(raw.rampSeconds or (type(raw.ramp) == "table" and raw.ramp.seconds))
			local rampFrom = tonumber(type(raw.ramp) == "table" and raw.ramp.from or raw.rampStart) or 0
			local rampTo = tonumber(type(raw.ramp) == "table" and raw.ramp.to or raw.rampEnd) or 1
			local impactDelay = 0
			local impactDelaySource
			if raw.atIsImpact == true then
				impactDelaySource = "caller marked action.at as impact time"
			elseif raw.impactDelay ~= nil then
				impactDelay = tonumber(raw.impactDelay) or 0
				impactDelaySource = "caller-supplied impactDelay"
			elseif mechanics.fallDelaySeconds then
				impactDelay = mechanics.fallDelaySeconds
				impactDelaySource = "skill data skill_unscalable_fall_time_ms"
			end
			local occupancy = tonumber(raw.occupancy or raw.occupancySeconds or raw.castTime or raw.actionTime)
			local occupancySource = occupancy and "caller-supplied occupancy" or nil
			if not occupancy then
				if mechanics.minChannelSeconds then
					occupancy = mechanics.minChannelSeconds
					occupancySource = "skill data base_minimum_channel_time_ms"
				elseif info.hitSpeed and info.hitSpeed > 0 then
					occupancy = 1 / info.hitSpeed
					occupancySource = mechanics.additionalAttackTimeSeconds
						and "PoB output speed (Sunder skill data includes additionalAttackTime)"
						or "PoB output speed"
				elseif info.speed and info.speed > 0 then
					occupancy = 1 / info.speed
					occupancySource = "PoB output speed"
				elseif mechanics.castTimeSeconds then
					occupancy = mechanics.castTimeSeconds
					occupancySource = "skill data castTime"
				else
					occupancy = 0
					occupancySource = "unknown (no caller timing or PoB speed)"
				end
			end
			local chargeDistance, chargeSpeed, travelSeconds
			if mechanics.mechanics and mechanics.mechanics.chariot then
				chargeDistance = tonumber(raw.distance or raw.chargeDistance) or mechanics.chargeExtraDistance
				if chargeDistance and chargeDistance > 0 then
					chargeSpeed = baseMovementSpeed * movementSpeedMod * (1 + (mechanics.chargeSpeedPercent or 0) / 100)
					if chargeSpeed > 0 then
						travelSeconds = chargeDistance / chargeSpeed
					end
				end
				if travelSeconds and travelSeconds > 0 and raw.occupancy == nil and raw.occupancySeconds == nil
					and raw.castTime == nil and raw.actionTime == nil then
					occupancy = m_max(occupancy or 0, travelSeconds)
					occupancySource = "skill data base_minimum_channel_time_ms and computed movement-speed charge travel time"
				end
			end
			local actionCooldown
			local cooldownSource
			if tonumber(raw.cooldown) then
				actionCooldown = tonumber(raw.cooldown)
				cooldownSource = "caller-supplied cooldown"
			elseif mechanics.cooldownSeconds and mechanics.cooldownSeconds > 0 then
				actionCooldown = mechanics.cooldownSeconds
				cooldownSource = "skill data cooldown"
			elseif info.cooldown and info.cooldown > 0 then
				actionCooldown = info.cooldown
				cooldownSource = "PoB output Cooldown"
			end
			local requiresGlory = mechanics.requiresGlory
			if raw.ignoreGloryRequirement == true then
				requiresGlory = nil
			end
			local triggerEvent, triggerSpec, triggerDelay = nil, nil, 0
			local rawTrigger = raw.trigger
			if rawTrigger ~= nil then
				if type(rawTrigger) == "table" then
					triggerSpec = copyPlain(rawTrigger)
					triggerEvent = rawTrigger.event or rawTrigger.kind or rawTrigger.on or rawTrigger.type or rawTrigger.triggeredBy
					triggerDelay = tonumber(rawTrigger.delay or rawTrigger.after or rawTrigger.offset) or 0
				elseif type(rawTrigger) == "string" then
					triggerEvent = rawTrigger
					triggerSpec = { event = rawTrigger }
				end
			end
			if raw.triggeredBy ~= nil then
				if triggerEvent == nil then
					if type(raw.triggeredBy) == "table" then
						triggerEvent = raw.triggeredBy.event or raw.triggeredBy.kind or raw.triggeredBy.on
					else
						triggerEvent = raw.triggeredBy
					end
				end
				if triggerSpec == nil then
					triggerSpec = type(raw.triggeredBy) == "table" and copyPlain(raw.triggeredBy) or { event = raw.triggeredBy }
				end
				if type(raw.triggeredBy) == "table" and triggerDelay == 0 then
					triggerDelay = tonumber(raw.triggeredBy.delay or raw.triggeredBy.after or raw.triggeredBy.offset) or 0
				end
			end
			local triggerKind
			if triggerEvent ~= nil then
				local text = tostring(type(triggerEvent) == "table" and (triggerEvent.event or triggerEvent.kind or triggerEvent.name)
					or triggerEvent):lower()
				if text:find("heavy", 1, true) or text:find("stun", 1, true) then
					triggerKind = "heavy_stun"
				end
			end
			local hasExplicitAt = raw.at ~= nil
			local isAnchorDrop = mechanics.mechanics and mechanics.mechanics.anchor_drop
			local autoTrigger = (not hasExplicitAt) and (triggerKind == "heavy_stun" or isAnchorDrop)
			if autoTrigger and triggerKind == nil then
				triggerKind = "heavy_stun"
				triggerSpec = { event = "heavy_stun", inferredFrom = "Anchor Drop skill trigger" }
			end
			local triggerUnsupported = triggerEvent ~= nil and triggerKind == nil
			local actionEnemyRarity = raw.enemyRarity ~= nil and tostring(raw.enemyRarity):lower()
				or (triggerSpec and triggerSpec.enemyRarity and tostring(triggerSpec.enemyRarity):lower())
				or enemyRarity
			local storedUsesOverride = tonumber(raw.storedUses or raw.charges)
			local gloryEvents = { }
			if type(raw.gloryEvents) == "table" then
				for key, value in pairs(raw.gloryEvents) do
					local count = tonumber(value)
					if count and count > 0 then
						local name = directGloryEventKeys[key] or tostring(key):lower()
						gloryEvents[name] = (gloryEvents[name] or 0) + count
					end
				end
			end
			for key, name in pairs(directGloryEventKeys) do
				local value = raw[key]
				if value == true then value = 1 elseif value == false or value == nil then value = nil else value = tonumber(value) end
				if value and value > 0 then
					gloryEvents[name] = (gloryEvents[name] or 0) + value
				end
			end
			local action = {
				index = index,
				group = groupIndex,
				info = info,
				mechanics = mechanics,
				name = raw.name or raw.skill or ("skill " .. tostring(groupIndex)),
				at = at,
				hasExplicitAt = hasExplicitAt,
				stop = stop,
				rawDuration = raw.duration ~= nil and tonumber(raw.duration) or nil,
				rawUntil = raw["until"] ~= nil and tonumber(raw["until"]) or nil,
				damageStart = at + impactDelay,
				impactDelay = impactDelay,
				impactDelaySource = impactDelaySource,
				occupancy = occupancy,
				occupancySource = occupancySource,
				multiplier = tonumber(raw.multiplier) or 1,
				rampSeconds = rampSeconds,
				rampFrom = rampFrom,
				rampTo = rampTo,
				explicitCooldown = tonumber(raw.cooldown),
				cooldownSeconds = actionCooldown,
				cooldownSource = cooldownSource,
				uses = tonumber(raw.uses or raw.casts or raw.attacks),
				hits = tonumber(raw.hits or raw.uses),
				hitMultiplier = tonumber(raw.hitMultiplier) or 1,
				durationForBurst = tonumber(raw.duration),
				requiresGlory = requiresGlory,
				gloryGained = tonumber(raw.gloryGained or raw.glory) or 0,
				heavyStun = raw.heavyStun == true,
				triggeredBy = raw.triggeredBy,
				triggerSpec = triggerSpec,
				triggerKind = triggerKind,
				triggerUnsupported = triggerUnsupported,
				triggerDelay = triggerDelay,
				autoTrigger = autoTrigger,
				enemyRarity = actionEnemyRarity,
				enemyStunDuration = tonumber(raw.enemyStunDuration),
				chargeDistance = chargeDistance,
				chargeSpeed = chargeSpeed,
				travelSeconds = travelSeconds,
				bannerDurationSeconds = mechanics.bannerDurationSeconds,
				bannerRadius = mechanics.bannerRadius,
				bannerAura = mechanics.bannerAura,
				collision = raw.collision == true or (tonumber(raw.collisions) or 0) > 0,
				target = resolveTargetId(raw),
				explicitTarget = raw.target ~= nil or raw.targetId ~= nil or type(raw.enemy) == "string",
				priority = tonumber(raw.triggerPriority or raw.priority) or 0,
				gloryEvents = gloryEvents,
				storedUses = storedUsesOverride or mechanics.storedUses,
				storedUsesSource = storedUsesOverride and "caller-supplied storedUses/charges"
					or (mechanics.storedUses and "skill data level storedUses" or nil),
				gloryPercentHeavyStun = mechanics.gloryPercentHeavyStun or 0,
				gloryPercentAttackHit = mechanics.gloryPercentAttackHit or 0,
				gloryUniqueMonsterFinal = mechanics.gloryUniqueMonsterFinal or 0,
				gloryRetain40ChancePercent = mechanics.gloryRetain40ChancePercent or 0,
				gloryNotConsumeChancePercent = mechanics.gloryNotConsumeChancePercent or 0,
				squireCompanion = mechanics.squireCompanion,
				allowOverlap = raw.allowOverlap == true,
			}
			if action.hits and (stop - at) <= 0 then
				warnings[#warnings + 1] = "action " .. tostring(index) .. " has hits but no positive time window; it was ignored"
				action.ignored = true
			end
			if stop <= at and not action.ignored then
				action.ignored = true
			end
			if action.damageStart > stop and not action.ignored then
				warnings[#warnings + 1] = "action " .. tostring(index) .. " impact time " .. tostring(action.damageStart) .. " is after its window ends at " .. tostring(stop)
			end
			t_insert(actions, action)
			t_insert(boundaries, at)
			t_insert(boundaries, stop)
			t_insert(boundaries, m_min(duration, m_max(0, action.damageStart)))
			t_insert(boundaries, m_min(duration, m_max(0, at + occupancy)))
		end
		local groupMaxCharges = { }
		for _, action in ipairs(actions) do
			local stored = action.storedUses and m_max(1, m_floor(action.storedUses)) or 1
			if (groupMaxCharges[action.group] or 0) < stored then
				groupMaxCharges[action.group] = stored
			end
		end
		if type(hitList) == "table" then
			for _, hit in ipairs(hitList) do
				if type(hit) == "table" then
					local at = tonumber(hit.at) or 0
					t_insert(boundaries, m_min(duration, m_max(0, at)))
				end
			end
		end
		local step = tonumber(request.step)
		if not step or step <= 0 then
			step = duration / 10
		end
		local maxSegments = tonumber(request.maxSegments) or 100
		if duration / step > maxSegments then
			step = duration / maxSegments
		end
		local grid = m_floor(duration / step)
		for i = 1, grid - 1 do
			stopReason = Work.Poll()
			if stopReason then break end
			t_insert(boundaries, i * step)
		end
		t_sort(boundaries, function(a, b)
			return a < b
		end)
		local times = { }
		for _, value in ipairs(boundaries) do
			if value >= 0 and value <= duration and (#times == 0 or value - times[#times] > 1e-9) then
				t_insert(times, value)
			end
		end
		if #times == 0 or times[1] > 1e-9 then
			t_insert(times, 1, 0)
		end
		if duration - times[#times] > 1e-9 then
			t_insert(times, duration)
		end
		local function rampFactorAt(action, activeStart, stop, t)
			if t < activeStart or t > stop or stop <= activeStart then
				return 0
			end
			if not action.rampSeconds or action.rampSeconds <= 0 then
				return 1
			end
			local progress = m_min(1, m_max(0, (t - activeStart) / action.rampSeconds))
			return action.rampFrom + (action.rampTo - action.rampFrom) * progress
		end
		local function rateFactorFor(action, info)
			local factor = 1
			local cooldown = action.explicitCooldown or action.cooldownSeconds
			if cooldown and cooldown > 0 then
				local rate = info and info.hitSpeed
				if rate and rate > 0 then
					factor = m_min(1, (1 / cooldown) / rate)
				end
			end
			return factor
		end
		local function dpsRateAt(info, action, activeStart, stop, t)
			if action.ignored or t < activeStart or t > stop then
				return 0
			end
			local factor = rampFactorAt(action, activeStart, stop, t)
			if factor <= 0 then
				return 0
			end
			local base
			if action.hits then
				local window = m_max(1e-9, stop - activeStart)
				base = (action.hits * info.hitDamage * action.hitMultiplier) / window
				return base * action.multiplier * factor
			end
			return info.dps * action.multiplier * factor * rateFactorFor(action, info)
		end
		local function costRateAt(info, action, activeStart, stop, t)
			if action.ignored or t < activeStart or t > stop then
				return 0, 0
			end
			local factor = rampFactorAt(action, activeStart, stop, t)
			if factor <= 0 then
				return 0, 0
			end
			local cooldownFactor = rateFactorFor(action, info)
			local manaRate, lifeRate
			if action.hits then
				-- Discrete hit/cast costs are charged and checked upfront in startRecord, not spread over the window.
				manaRate, lifeRate = 0, 0
			else
				manaRate = info.manaPerSecond
				if action.mechanics and action.mechanics.manaPerMinute and action.mechanics.manaPerMinute > 0
					and (not manaRate or manaRate <= 0) then
					manaRate = action.mechanics.manaPerMinute / 60
				end
				lifeRate = info.lifePerSecond
			end
			return manaRate * action.multiplier * factor * cooldownFactor,
				lifeRate * action.multiplier * factor * cooldownFactor
		end
		local function actionDpsAt(action, t)
			local activeStart = action.damageStart or action.at
			return dpsRateAt(action.info, action, activeStart, action.stop, t)
		end
		local function actionCostRate(action, t)
			local activeStart = action.damageStart or action.at
			return costRateAt(action.info, action, activeStart, action.stop, t)
		end
		-- Incoming hits, resolved through PoB mitigation when a damage type was supplied.
		local hits = { }
		for _, hit in ipairs(resolvedHits) do
			t_insert(hits, {
				at = hit.at,
				amount = hit.amount,
				rawAmount = hit.rawAmount,
				damageType = hit.damageType,
				mitigated = hit.mitigated,
			})
		end
		t_sort(hits, function(a, b)
			return a.at < b.at
		end)
		local resources = copyPlain(resourcesStart)
		local hitIndex = 1
		local lastDamageAt = -math.huge
		local function applyHitsUpTo(t)
			local applied = 0
			while hitIndex <= #hits and hits[hitIndex].at <= t + 1e-9 do
				local hit = hits[hitIndex]
				local remaining = hit.amount
				applied = applied + hit.amount
				if hit.amount > 0 then
					lastDamageAt = hit.at
				end
				if remaining > 0 and resources.energyShield > 0 then
					local absorb = m_min(resources.energyShield, remaining)
					resources.energyShield = m_max(0, resources.energyShield - absorb)
					remaining = remaining - absorb
				end
				if remaining > 0 then
					resources.life = m_max(0, resources.life - remaining)
				end
				hitIndex = hitIndex + 1
			end
			return applied
		end
		local timeline = { }
		local totalDamage = 0
		local totalManaSpent = 0
		local totalLifeSpent = 0
		local perSkill = { }
		local resourceShortfall = { mana = 0, life = 0 }
		for index, t in ipairs(times) do
			stopReason = Work.Poll()
			if stopReason then break end
			evaluatedTimes = index
			applyHitsUpTo(t)
			local activeList = { }
			local dpsNow = 0
			for _, action in ipairs(actions) do
				local value = actionDpsAt(action, t)
				if value > 0 then
					dpsNow = dpsNow + value
					t_insert(activeList, { action = action.index, name = action.name, group = action.group, dps = value })
				end
			end
			t_insert(timeline, {
				time = t,
				dps = dpsNow,
				actions = jsonArray(activeList),
				resources = {
					life = resources.life,
					energyShield = resources.energyShield,
					mana = resources.mana,
				},
				manaSpent = totalManaSpent,
				lifeSpent = totalLifeSpent,
				damage = totalDamage,
			})
			if index < #times then
				local nextTime = times[index + 1]
				local dt = nextTime - t
				if dt > 0 then
					local mid = (t + nextTime) / 2
					local intervalDps = 0
					local intervalMana, intervalLife = 0, 0
					for _, action in ipairs(actions) do
						stopReason = Work.Poll()
						if stopReason then break end
						local rate = actionDpsAt(action, mid)
						if rate > 0 then
							intervalDps = intervalDps + rate
							perSkill[action.name] = (perSkill[action.name] or 0) + rate * dt
						end
						local manaRate, lifeRate = actionCostRate(action, mid)
						intervalMana = intervalMana + manaRate
						intervalLife = intervalLife + lifeRate
					end
					local intervalDamage = intervalDps * dt
					totalDamage = totalDamage + intervalDamage
					totalManaSpent = totalManaSpent + intervalMana * dt
					totalLifeSpent = totalLifeSpent + intervalLife * dt
					local rawMana = resources.mana + (regen.mana - intervalMana) * dt
					local rawLife = resources.life + (regen.life - intervalLife) * dt
					if rawMana < 0 then
						resourceShortfall.mana = resourceShortfall.mana + (-rawMana)
					end
					if rawLife < 0 then
						resourceShortfall.life = resourceShortfall.life + (-rawLife)
					end
					resources.mana = m_min(resourcesMax.mana, m_max(0, rawMana))
					resources.life = m_min(resourcesMax.life, m_max(0, rawLife))
					local beforeEs = resources.energyShield
					if esRechargeEnabled and (mid - lastDamageAt) >= esRechargeDelay then
						resources.energyShield = m_min(resourcesMax.energyShield, resources.energyShield + esRechargeRate * dt)
					end
					resources.energyShield = m_min(resourcesMax.energyShield, m_max(0, resources.energyShield))
					totalEsRecharged = totalEsRecharged + m_max(0, resources.energyShield - beforeEs)
				end
			end
		end
		-- Validation of action occupancy, cooldowns, resources and dependent mechanics. Violations do
		-- not remove the approximate timeline; they mark which claims are executable and which are not.
		local violations = { }
		local assumed = { }
		local validated = { }
		local actionValidation = { }
		for _, action in ipairs(actions) do
			actionValidation[action.index] = {
				action = action.index,
				occupancy = "valid",
				cooldown = "valid",
				resources = "valid",
				glory = "valid",
				dependent = "valid",
				violations = jsonArray({ }),
			}
		end
		local function addViolation(action, kind, message, details)
			if action then
				for _, existing in ipairs(violations) do
					if existing.action == action.index and existing.kind == kind then
						return existing
					end
				end
			end
			local entry = {
				action = action and action.index or nil,
				kind = kind,
				message = message,
				details = details or { },
			}
			t_insert(violations, entry)
			if action and actionValidation[action.index] then
				t_insert(actionValidation[action.index].violations, entry)
				if actionValidation[action.index].failure == nil then
					actionValidation[action.index].failure = kind
				end
				if kind == "occupancy_overlap" or kind == "occupancy_below_minimum_channel"
					or kind == "occupancy_below_travel_time" or kind == "action_overlap" then
					actionValidation[action.index].occupancy = "violation"
				elseif kind == "cooldown_spacing" or kind == "cooldown_uses" or kind == "cooldown_charges" then
					actionValidation[action.index].cooldown = "violation"
				elseif kind == "insufficient_mana" or kind == "insufficient_life" or kind == "resource_shortfall" then
					actionValidation[action.index].resources = "violation"
				elseif kind == "insufficient_glory" then
					actionValidation[action.index].glory = "violation"
				elseif kind == "missing_heavy_stun_trigger" or kind == "missing_enemy_rarity"
					or kind == "enemy_rarity_not_rare_or_unique" or kind == "trigger_outside_duration"
					or kind == "unsupported_trigger" then
					actionValidation[action.index].dependent = "violation"
				end
			end
			return entry
		end
		local function addAssumed(text)
			for _, existing in ipairs(assumed) do
				if existing == text then return end
			end
			t_insert(assumed, text)
		end
		local orderedActions = { }
		for _, action in ipairs(actions) do
			if not action.ignored then
				t_insert(orderedActions, action)
			end
		end
		t_sort(orderedActions, function(a, b)
			if a.at ~= b.at then return a.at < b.at end
			return a.index < b.index
		end)
		-- Occupancy and minimum channel validation.
		for first = 1, #orderedActions do
			local a = orderedActions[first]
			if not a.autoTrigger then
				if a.mechanics and a.mechanics.minChannelSeconds and a.occupancy then
					if a.occupancy + 1e-9 < a.mechanics.minChannelSeconds then
						addViolation(a, "occupancy_below_minimum_channel",
							("action %d occupancy %.3fs is below the cited minimum channel time %.3fs"):format(
								a.index, a.occupancy, a.mechanics.minChannelSeconds),
							{ occupancy = a.occupancy, minimumChannelSeconds = a.mechanics.minChannelSeconds })
					end
				end
				if a.travelSeconds and a.occupancy and a.occupancy + 1e-9 < a.travelSeconds then
					addViolation(a, "occupancy_below_travel_time",
						("action %d occupancy %.3fs is below the computed charge travel time %.3fs"):format(
							a.index, a.occupancy, a.travelSeconds),
						{ occupancy = a.occupancy, travelSeconds = a.travelSeconds, distance = a.chargeDistance, speed = a.chargeSpeed })
				end
				if (a.occupancy or 0) > 1e-9 then
					for second = first + 1, #orderedActions do
						local b = orderedActions[second]
						if b.at >= a.at + a.occupancy - 1e-9 then
							break
						end
						if not b.autoTrigger and (b.occupancy or 0) > 1e-9 and not a.allowOverlap and not b.allowOverlap then
							addViolation(a, "occupancy_overlap",
								("action %d occupancy [%.3f, %.3f] overlaps action %d occupancy [%.3f, %.3f]"):format(
									a.index, a.at, a.at + a.occupancy, b.index, b.at, b.at + b.occupancy),
								{ otherAction = b.index, start = b.at, stop = b.at + b.occupancy })
							addViolation(b, "occupancy_overlap",
								("action %d occupancy overlaps action %d"):format(b.index, a.index),
								{ otherAction = a.index })
						end
					end
				end
			end
		end
		-- Active-window overlap validation: sustained/action windows cannot overlap unless explicitly allowed.
		for first = 1, #orderedActions do
			local a = orderedActions[first]
			local aStop = m_min(duration, a.stop or duration)
			if not a.autoTrigger and not a.allowOverlap and aStop > a.at + 1e-9 then
				for second = first + 1, #orderedActions do
					local b = orderedActions[second]
					if b.at >= aStop - 1e-9 then break end
					local bStop = m_min(duration, b.stop or duration)
					if not b.autoTrigger and not b.allowOverlap and bStop > b.at + 1e-9
						and b.at < aStop - 1e-9 and a.at < bStop - 1e-9 then
						addViolation(a, "action_overlap",
							("action %d active window [%.3f, %.3f] overlaps action %d active window [%.3f, %.3f]"):format(
								a.index, a.at, aStop, b.index, b.at, bStop),
							{ otherAction = b.index, start = b.at, stop = bStop })
						addViolation(b, "action_overlap",
							("action %d active window [%.3f, %.3f] overlaps action %d active window [%.3f, %.3f]"):format(
								b.index, b.at, bStop, a.index, a.at, aStop),
							{ otherAction = a.index, start = a.at, stop = aStop })
					end
				end
			end
		end
		-- Cooldown spacing and use count validation.
		local byGroupActions = { }
		for _, action in ipairs(orderedActions) do
			if not action.autoTrigger then
				byGroupActions[action.group] = byGroupActions[action.group] or { }
				t_insert(byGroupActions[action.group], action)
			end
		end
		for group, groupActions in pairs(byGroupActions) do
			local maxCharges = groupMaxCharges[group] or 1
			local charges = maxCharges
			local nextRechargeAt = nil
			local groupCooldown = 0
			for _, action in ipairs(groupActions) do
				local cooldown = action.explicitCooldown or action.cooldownSeconds
				if cooldown and cooldown > 0 then
					groupCooldown = m_max(groupCooldown, cooldown)
					while nextRechargeAt and charges < maxCharges and nextRechargeAt <= action.at + 1e-9 do
						charges = charges + 1
						nextRechargeAt = nextRechargeAt + groupCooldown
					end
					if charges >= maxCharges then nextRechargeAt = nil end
					if action.uses and action.uses > 0 then
						local window = m_max(0, action.stop - action.at)
						local allowed = maxCharges + m_floor(window / cooldown + 1e-9)
						if action.uses > allowed then
							addViolation(action, "cooldown_uses",
								("action %d requests %d uses in %.3fs but a %.3fs cooldown allows at most %d"):format(
									action.index, action.uses, window, cooldown, allowed),
								{ uses = action.uses, allowed = allowed, cooldown = cooldown, window = window, maxCharges = maxCharges })
						end
					end
					if charges <= 0 then
						local kind = maxCharges > 1 and "cooldown_charges" or "cooldown_spacing"
						addViolation(action, kind,
							("action %d has no cooldown charge at t=%.3f (cooldown %.3fs, storedUses %d)"):format(
								action.index, action.at, cooldown, maxCharges),
							{ cooldown = cooldown, maxCharges = maxCharges, nextRechargeAt = nextRechargeAt })
					else
						local uses = action.uses and m_max(1, m_floor(action.uses)) or 1
						charges = charges - m_min(uses, charges)
						if charges < maxCharges and not nextRechargeAt then
							nextRechargeAt = action.at + cooldown
						end
					end
				end
			end
		end
		-- Dependent mechanics: heavy-stun triggers, caller multipliers/ramp, companion presence.
		local heavyStunEvents = { }
		for _, action in ipairs(orderedActions) do
			if action.heavyStun then
				t_insert(heavyStunEvents, { action = action.index, at = action.at })
				addAssumed(("action %d heavyStun=true is a caller-supplied heavy-stun event, not a stun-threshold simulation"):format(action.index))
			end
		end
		for _, action in ipairs(orderedActions) do
			local mechanics = action.mechanics or { mechanics = { } }
			if action.occupancySource and action.occupancySource:find("caller", 1, true) then
				addAssumed(("action %d occupancy=%.3fs is caller-supplied timing, not a game-rule duration"):format(action.index, action.occupancy or 0))
			end
			if action.impactDelaySource and action.impactDelaySource:find("caller", 1, true) then
				addAssumed(("action %d impactDelay=%.3fs is caller-supplied timing"):format(action.index, action.impactDelay or 0))
			end
			if action.cooldownSource and action.cooldownSource:find("caller", 1, true) then
				addAssumed(("action %d cooldown=%.3fs is caller-supplied, not cited from skill data or PoB output"):format(action.index, action.cooldownSeconds or 0))
			end
			if mechanics.mechanics and mechanics.mechanics.anchor_drop and not action.autoTrigger then
				local triggered = action.triggeredBy ~= nil
				if not triggered then
					for _, event in ipairs(heavyStunEvents) do
						if event.at <= action.at + 1e-9 then
							triggered = true
							break
						end
					end
				end
				if not triggered then
					addViolation(action, "missing_heavy_stun_trigger",
						("action %d uses Anchor Drop without a cited trigger: a Heavy Stun on a Rare/Unique enemy must be supplied before it"):format(action.index),
						{ missingEvidence = "Item/skill trigger: 'Trigger Anchor Drop Skill when you Heavy Stun Rare and Unique Enemies' (src/Data/Uniques/mace.lua, src/Data/Skills/act_str.lua)" })
				else
					addAssumed(("action %d Anchor Drop trigger is caller-supplied via heavyStun/triggeredBy; enemy rarity and trigger ordering are assumed"):format(action.index))
				end
			end
			if math.abs((action.multiplier or 1) - 1) > 1e-9 then
				local text = ("action %d multiplier=%s is caller-supplied, not a validated combat claim"):format(action.index, tostring(action.multiplier))
				addAssumed(text)
				t_insert(unsupported, text)
			end
			if math.abs((action.hitMultiplier or 1) - 1) > 1e-9 then
				local text = ("action %d hitMultiplier=%s is caller-supplied, not a validated combat claim"):format(action.index, tostring(action.hitMultiplier))
				addAssumed(text)
				t_insert(unsupported, text)
			end
			if action.rampSeconds and action.rampSeconds > 0 then
				local text = ("action %d rampSeconds=%s is a caller-supplied linear ramp, not a validated mechanic"):format(action.index, tostring(action.rampSeconds))
				addAssumed(text)
				t_insert(unsupported, text)
			end
			if action.impactDelay and action.impactDelay > 0 then
				validated[#validated + 1] = ("action %d impact delayed %.3fs (%s)"):format(action.index, action.impactDelay, tostring(action.impactDelaySource))
			end
		end
		-- --- executable evaluation -------------------------------------------------------------------
		-- Supplied actions are resolved against cited timing/occupancy, cooldowns/charges, resource pools,
		-- Glory constants, accumulated heavy-stun buildup and trigger dependencies; actions that cannot be
		-- executed are excluded from executableTimeline/executableTotals while the approximate fields remain.
		local heavyCache = { }
		local heavyOutputsComputed = false
		local function ensureHeavyOutputs()
			if heavyOutputsComputed then return end
			heavyOutputsComputed = true
			local needed = false
			for _, action in ipairs(actions) do
				if action.heavyStun or (action.info.heavyStunBuildupAvg and action.info.heavyStunBuildupAvg > 0) then
					needed = true
					break
				end
			end
			if not needed then return end
			withSettings(build, resolveSettings(build, { config = { conditionEnemyHeavyStunned = true } }), function()
				for _, action in ipairs(actions) do
					if not heavyCache[action.group] then
						heavyCache[action.group] = groupOutput(build, profile, action.group, heavyCache)
					end
				end
			end)
		end
		local configInput = build.configTab.configSets[build.configTab.activeConfigSetId].input
		local monsterPower, monsterPowerSource, monsterPowerAssumed
		if explicitMonsterPower ~= nil then
			monsterPower = explicitMonsterPower
			monsterPowerSource = "caller-supplied monsterPower override"
			monsterPowerAssumed = true
		elseif settings.config and settings.config.monsterPower ~= nil then
			monsterPower = tonumber(settings.config.monsterPower)
			monsterPowerSource = "settings.config.monsterPower override"
			monsterPowerAssumed = true
		elseif tonumber(configInput.monsterPower) then
			monsterPower = tonumber(configInput.monsterPower)
			monsterPowerSource = "Configuration monsterPower option"
			monsterPowerAssumed = true
		else
			monsterPower = 20
			monsterPowerSource = "PoB default unique-enemy Monster Power 20 (src/Modules/ConfigOptions.lua monsterPower defaultPlaceholderState=20; src/Modules/CalcSetup.lua Base MonsterPower=20)"
			monsterPowerAssumed = false
		end
		if not isFinite(monsterPower) or monsterPower < 0 then
			error("encounter monsterPower must be a non-negative number", 0)
		end
		if enemyStunOverride ~= nil and (not isFinite(enemyStunOverride) or enemyStunOverride < 0) then
			error("encounter enemyStunDuration must be a non-negative number", 0)
		end
		local monsterConstants = data and data.monsterConstants or { }
		local poiseDecayDelayOverride = request.poiseDecayDelay or request.poiseDecayDelaySeconds
			or (request.poiseDecayDelayMs and tonumber(request.poiseDecayDelayMs) / 1000)
		local poiseDecayRateOverride = request.poiseDecayRate or request.poiseDecayRatePerSecond
			or request.poiseDecayPercentPerSecond
		local poiseDecayDelay = tonumber(poiseDecayDelayOverride)
			or (tonumber(monsterConstants.poise_decay_delay_ms) or 8000) / 1000
		local poiseDecayRate = tonumber(poiseDecayRateOverride)
			or tonumber(monsterConstants["poise_decay_%_per_second"]) or 5
		if not isFinite(poiseDecayDelay) or poiseDecayDelay < 0 then
			error("encounter poiseDecayDelay must be a non-negative number", 0)
		end
		if not isFinite(poiseDecayRate) or poiseDecayRate < 0 then
			error("encounter poiseDecayRate must be a non-negative number", 0)
		end
		local poiseDecaySource = (poiseDecayDelayOverride ~= nil or poiseDecayRateOverride ~= nil)
			and "caller-supplied poise decay override"
			or "src/Data/Misc.lua monsterConstants (poise_decay_delay_ms, poise_decay_%_per_second)"
		local simInputHits = { }
		for _, hit in ipairs(resolvedHits) do
			t_insert(simInputHits, {
				at = hit.at,
				amount = hit.amount,
				rawAmount = hit.rawAmount,
				damageType = hit.damageType,
				mitigated = hit.mitigated,
			})
		end
		t_sort(simInputHits, function(a, b) return a.at < b.at end)
		local recordsSorted = { }
		for _, action in ipairs(actions) do
			t_insert(recordsSorted, action.index)
		end

		local function simulate(failedInit, reasonsInit)
			local failed = { }
			for k, v in pairs(failedInit or { }) do failed[k] = v end
			local failureReasons = { }
			for k, v in pairs(reasonsInit or { }) do failureReasons[k] = v end
			local failureDescriptors = { }
			local localAssumptions = { }
			local function addLocalAssumption(text)
				for _, existing in ipairs(localAssumptions) do
					if existing == text then return end
				end
				t_insert(localAssumptions, text)
			end
			local resources = { life = resourcesStart.life, mana = resourcesStart.mana, energyShield = resourcesStart.energyShield }
			local resourcesStartSim = copyPlain(resources)
			local lastDamageAt = -math.huge
			local totalManaSpent, totalLifeSpent, totalEsRecharged = 0, 0, 0
			local resourceShortfallSim = { mana = 0, life = 0 }
			local totalDamage = 0
			local perSkill = { }
			local glory = startingGlory
			local glorySpent, gloryGained, gloryRetained = 0, 0, 0
			local glorySources = { }
			local gloryEvents = { }
			local gloryConsumption = { }
			local localHeavyEvents = { }
			local localHeavyWindows = { }
			local localTriggerEvents = { }
			local localTimeline = { }
			local active = { }
			local records = { }
			local groupStates = { }
			local targetStates = { }
			for _, target in ipairs(targetList) do
				targetStates[target.id] = {
					id = target.id,
					rarity = target.rarity,
					enemyStunDuration = target.enemyStunDuration,
					buildup = 0,
					lastBuildupAt = -math.huge,
					heavyUntil = nil,
					events = { },
					windows = { },
				}
			end
			local primaryTargetState = targetStates[defaultTarget]
			local hitIndex = 1
			local overloadedTimelinePoints = 0
			local execStep = tonumber(request.executionStep or request.step)
			if not execStep or execStep <= 0 then execStep = m_min(0.1, duration / 20) end
			local execMaxSegments = tonumber(request.maxSegments) or 100
			if execMaxSegments < 1 then execMaxSegments = 1 end
			if duration / execStep > execMaxSegments then execStep = duration / execMaxSegments end
			local nextGrid = execStep
			local continuousBuildupCauseByTarget = { }
			local function targetStateFor(rec)
				return targetStates[rec.target or rec.action.target or defaultTarget] or primaryTargetState
			end
			local function failRecord(rec, at, kind, message, details, silent)
				if rec.status == "failed" then return end
				rec.status = "failed"
				rec.failure = kind
				rec.failureMessage = message
				rec.failureAt = at
				failed[rec.index] = kind
				failureReasons[rec.index] = kind
				if not silent then
					t_insert(failureDescriptors, { action = rec.action, kind = kind, message = message, details = details or { } })
				end
			end
			local function actionStopAt(action, start)
				local stopVal
				if action.rawDuration ~= nil then
					stopVal = start + (tonumber(action.rawDuration) or 0)
				elseif action.rawUntil ~= nil then
					stopVal = tonumber(action.rawUntil)
				else
					stopVal = duration
				end
				return m_min(duration, m_max(start, stopVal))
			end
			local function updateCharges(t)
				for _, state in pairs(groupStates) do
					if state.nextRechargeAt and state.charges < state.maxCharges then
						while state.charges < state.maxCharges and state.nextRechargeAt <= t + 1e-9 do
							state.charges = state.charges + 1
							state.nextRechargeAt = state.nextRechargeAt + state.cooldown
						end
						if state.charges >= state.maxCharges then
							state.nextRechargeAt = nil
						end
					end
				end
			end
			local function rarityFilter(rec, targetState)
				local rarity = rec.action.enemyRarity
					or (targetState and targetState.rarity)
					or enemyRarity
				if rarity == nil then return nil end
				return tostring(rarity):lower()
			end
			local function gloryGenerationMultiplier(rec)
				local mult = 1
				local uniqueFinal = rec.action.gloryUniqueMonsterFinal or 0
				if uniqueFinal ~= 0 then
					local rarity = rarityFilter(rec, targetStateFor(rec))
					if rarity == "unique" then
						mult = mult * (1 + uniqueFinal / 100)
					elseif rarity == nil then
						addLocalAssumption("Glory generation for unique-monster final modifier is unapplied when enemy rarity is unspecified (action " .. tostring(rec.index) .. ").")
					end
				end
				return mult
			end
			local function addGlory(rec, amount, at, sourceName, percent, extra)
				if not amount or amount <= 0 then return 0 end
				local before = glory
				glory = glory + amount
				if maxGlory then glory = m_min(maxGlory, glory) end
				local gained = m_max(0, glory - before)
				if gained > 0 then
					gloryGained = gloryGained + gained
					rec.generatedGlory = (rec.generatedGlory or 0) + gained
					local key = tostring(rec.index) .. ":" .. tostring(sourceName)
					local row = glorySources[key]
					if not row then
						row = { action = rec.index, source = sourceName, percent = percent, monsterPower = monsterPower, monsterPowerSource = monsterPowerSource }
						glorySources[key] = row
						t_insert(gloryEvents, {
							at = at, kind = "glory", action = rec.index,
							source = sourceName, percent = percent, monsterPower = monsterPower,
							amount = gained, total = glory,
						})
					else
						row.amount = (row.amount or 0) + gained
						row.events = (row.events or 0) + 1
					end
					row.amount = (row.amount or 0) + gained
					row.events = (row.events or 0) + 1
					if extra then row.detail = extra end
				end
				return gained
			end
			local function applyGloryEvent(rec, eventName, at, count)
				if not rec or not eventName then return end
				count = tonumber(count) or 1
				if count <= 0 then return end
				local mechanics = rec.action.mechanics or { }
				local mult = gloryGenerationMultiplier(rec)
				local percent = (mechanics.gloryPercentEvents or { })[eventName]
				if not percent and eventName == "heavy_stun" then percent = rec.action.gloryPercentHeavyStun end
				if not percent and eventName == "attack_hit" then percent = rec.action.gloryPercentAttackHit end
				if percent and percent > 0 then
					local amount = (percent / 100) * monsterPower * mult * count
					addGlory(rec, amount, at, "active_skill_generates_mp_%_glory_per_" .. eventName, percent,
						"generates " .. tostring(percent) .. "% of Monster Power per " .. eventName)
				end
				local hundred = (mechanics.gloryHundredTimesEvents or { })[eventName]
				if hundred and hundred > 0 then
					local amount = (hundred / 100) * count
					addGlory(rec, amount, at, "active_skill_hundred_times_generates_glory_per_" .. eventName, nil,
						"generates " .. tostring(hundred / 100) .. " Glory per " .. eventName)
				end
				local flat = (mechanics.gloryFlatEvents or { })[eventName]
				if flat and flat > 0 then
					local sourceName = (mechanics.gloryFlatSources and mechanics.gloryFlatSources[eventName])
						or ("flat_glory_" .. eventName)
					addGlory(rec, flat * count, at, sourceName, nil, "generates " .. tostring(flat) .. " Glory per " .. eventName)
				end
				local resourcePercent = (mechanics.gloryResourcePercent or { })[eventName]
				if resourcePercent and resourcePercent > 0 then
					local amount = (resourcePercent / 100) * count
					addGlory(rec, amount, at, "active_skill_generates_%_of_" .. eventName .. "_as_glory", resourcePercent,
						"generates " .. tostring(resourcePercent) .. "% of " .. eventName .. " as Glory")
				end
			end
			local schedulePendingHeavyTriggers
			local function triggerHeavyStun(at, rec, source, buildupValue, targetState)
				targetState = targetState or (rec and targetStateFor(rec)) or primaryTargetState
				targetState.buildup = 0
				targetState.lastBuildupAt = at
				ensureHeavyOutputs()
				local durationValue, durationSource
				if enemyStunOverride ~= nil then
					durationValue = enemyStunOverride
					durationSource = "caller-supplied enemyStunDuration override"
				elseif targetState.enemyStunDuration ~= nil and targetState.enemyStunDuration >= 0 then
					durationValue = targetState.enemyStunDuration
					durationSource = "caller-supplied target.enemyStunDuration override"
				elseif rec and rec.action.enemyStunDuration ~= nil and rec.action.enemyStunDuration >= 0 then
					durationValue = rec.action.enemyStunDuration
					durationSource = "caller-supplied action.enemyStunDuration override"
				else
					durationValue = (rec and rec.action.info.enemyStunDuration) or 0
					durationSource = "PoB output EnemyStunDuration"
					if (not durationValue or durationValue <= 0) and rec and heavyCache[rec.action.group] then
						durationValue = heavyCache[rec.action.group].enemyStunDuration or 0
						durationSource = "PoB output EnemyStunDuration (heavy-stunned recalculation)"
					end
				end
				if durationSource:find("caller", 1, true) then
					addLocalAssumption(("Heavy-stun window duration %.3fs for action %s uses %s"):format(durationValue, tostring(rec and rec.index or "?"), durationSource))
				end
				local event = {
					at = at,
					kind = "heavy_stun",
					action = rec and rec.index or nil,
					actionName = rec and rec.action.name or nil,
					target = targetState.id,
					source = source,
					buildup = buildupValue or 100,
					duration = durationValue,
					durationSource = durationSource,
					stop = at + durationValue,
					enemyRarity = rarityFilter(rec or { action = { }, index = nil }, targetState),
				}
				t_insert(localHeavyEvents, event)
				t_insert(targetState.events, event)
				t_insert(localTriggerEvents, event)
				if durationValue > 0 then
					local untilAt = at + durationValue
					if not targetState.heavyUntil or untilAt > targetState.heavyUntil then targetState.heavyUntil = untilAt end
					local window = { start = at, stop = targetState.heavyUntil, action = event.action, target = targetState.id }
					t_insert(localHeavyWindows, window)
					t_insert(targetState.windows, window)
				end
				if rec then
					rec.heavyStunEvents = (rec.heavyStunEvents or 0) + 1
					applyGloryEvent(rec, "heavy_stun", at, 1)
				end
				schedulePendingHeavyTriggers(at, targetState)
			end
			schedulePendingHeavyTriggers = function(eventAt, eventTargetState)
				eventTargetState = eventTargetState or primaryTargetState
				for _, rec in ipairs(records) do
					if rec.status == "pending" and rec.action.autoTrigger and not rec.triggerConsumed
						and rec.action.triggerKind == "heavy_stun"
						and not (rec.action.explicitTarget and rec.target ~= eventTargetState.id) then
						rec.triggerConsumed = true
						if not rec.action.explicitTarget then
							rec.target = eventTargetState.id
						end
						local a = rec.action
						local requiresRareUnique = (a.mechanics and a.mechanics.mechanics and a.mechanics.mechanics.anchor_drop)
							or (a.triggerSpec and (a.triggerSpec.requiresRareOrUnique or a.triggerSpec.enemyRarity ~= nil)) or false
						local rarity = rarityFilter(rec, eventTargetState)
						local failedTrigger = false
						if requiresRareUnique then
							if rarity == nil then
								failRecord(rec, eventAt, "missing_enemy_rarity",
									("action %d requires a Rare or Unique heavy-stun target but enemy rarity was not supplied"):format(rec.index),
									{ required = { "rare", "unique" }, missing = "request.enemy.rarity / enemyRarity" })
								failedTrigger = true
							elseif rarity ~= "rare" and rarity ~= "unique" then
								failRecord(rec, eventAt, "enemy_rarity_not_rare_or_unique",
									("action %d triggers only on Rare or Unique enemies but enemy rarity is %s"):format(rec.index, tostring(rarity)),
									{ required = { "rare", "unique" }, actual = rarity })
								failedTrigger = true
							end
						end
						if not failedTrigger then
							local delay = a.triggerDelay or 0
							local scheduledStart = eventAt + delay
							if scheduledStart > duration + 1e-9 then
								failRecord(rec, eventAt, "trigger_outside_duration",
									("action %d trigger at %.3fs plus delay %.3fs falls outside duration %.3fs"):format(rec.index, eventAt, delay, duration),
									{ triggerAt = eventAt, delay = delay, duration = duration })
							else
								rec.queuedStart = scheduledStart
								rec.triggerEventAt = eventAt
								t_insert(localTriggerEvents, {
									at = eventAt, kind = "action_trigger", action = rec.index, actionName = a.name,
									triggeredBy = "heavy_stun", target = eventTargetState.id, scheduledStart = scheduledStart, enemyRarity = rarity,
									source = "request-supplied trigger scheduled on qualifying heavy-stun event",
								})
							end
						end
					end
				end
			end
			local function startRecord(rec, t)
				local action = rec.action
				rec.queuedStart = nil
				local start = t
				if action.triggerUnsupported and not action.hasExplicitAt then
					failRecord(rec, start, "unsupported_trigger",
						("action %d uses unsupported trigger '%s' without an explicit at time"):format(
							rec.index, tostring(action.triggeredBy or (action.triggerSpec and action.triggerSpec.event) or "")),
						{ supportedTriggers = { "heavy_stun" }, hint = "supply at to treat the trigger time as caller timing" })
					return
				end
				local stop = actionStopAt(action, start)
				if stop <= start + 1e-9 then
					failRecord(rec, start, "empty_window", ("action %d has no positive executable window at t=%.3f"):format(rec.index, start), { start = start, stop = stop }, true)
					return
				end
				local uses = action.uses or 1
				local multiplier = m_abs(action.multiplier or 1)
				local overlap = false
				if not action.autoTrigger then
					for _, other in ipairs(active) do
						if (action.occupancy or 0) > 1e-9 and other.occupancyStop and other.occupancyStop > start + 1e-9
							and (other.action.occupancy or 0) > 1e-9 and not action.allowOverlap and not other.action.allowOverlap then
							overlap = other
							break
						end
					end
				end
				if overlap then
					failRecord(rec, start, "occupancy_overlap",
						("action %d occupancy [%.3f, %.3f] overlaps action %d occupancy [%.3f, %.3f]"):format(
							rec.index, start, start + (action.occupancy or 0), overlap.index, overlap.start, overlap.start + (overlap.action.occupancy or 0)),
						{ otherAction = overlap.index, start = start, occupancy = action.occupancy or 0 })
					return
				end
				if not action.autoTrigger and not action.allowOverlap and stop > start + 1e-9 then
					for _, other in ipairs(active) do
						if not other.action.autoTrigger and not other.action.allowOverlap
							and other.stop and other.stop > start + 1e-9 and other.start < stop - 1e-9 then
							failRecord(rec, start, "action_overlap",
								("action %d active window [%.3f, %.3f] overlaps action %d active window [%.3f, %.3f]"):format(
									rec.index, start, stop, other.index, other.start, other.stop),
								{ otherAction = other.index, start = other.start, stop = other.stop })
							return
						end
					end
				end
				local upfrontMana, upfrontLife
				if action.hits then
					upfrontMana = (action.info.manaCost or 0) * action.hits * (action.hitMultiplier or 1) * multiplier
					upfrontLife = (action.info.lifeCost or 0) * action.hits * (action.hitMultiplier or 1) * multiplier
				else
					upfrontMana = (action.info.manaCost or 0) * uses * multiplier
					upfrontLife = (action.info.lifeCost or 0) * uses * multiplier
				end
				if upfrontMana > 0 and upfrontMana > resources.mana + 1e-6 then
					failRecord(rec, start, "insufficient_mana",
						("action %d needs %.2f mana at t=%.3f but only %.2f is available"):format(
							rec.index, upfrontMana, start, resources.mana),
						{ required = upfrontMana, available = resources.mana })
					return
				end
				if upfrontLife > 0 and upfrontLife > resources.life + 1e-6 then
					failRecord(rec, start, "insufficient_life",
						("action %d needs %.2f life at t=%.3f but only %.2f is available"):format(
							rec.index, upfrontLife, start, resources.life),
						{ required = upfrontLife, available = resources.life })
					return
				end
				local cooldown = action.explicitCooldown or action.cooldownSeconds
				if cooldown and cooldown > 0 then
					local gs = groupStates[action.group]
					if not gs then
						local maxCharges = groupMaxCharges[action.group]
							or (action.storedUses and m_max(1, m_floor(action.storedUses)) or 1)
						gs = { cooldown = cooldown, maxCharges = maxCharges, charges = maxCharges, nextRechargeAt = nil }
						groupStates[action.group] = gs
					else
						gs.cooldown = m_max(gs.cooldown or 0, cooldown)
					end
					if action.uses and action.uses > 0 then
						local window = m_max(0, stop - start)
						local allowed = gs.maxCharges + m_floor(window / cooldown + 1e-9)
						if action.uses > allowed then
							failRecord(rec, start, "cooldown_uses",
								("action %d requests %d uses in %.3fs but a %.3fs cooldown allows at most %d"):format(
									rec.index, action.uses, window, cooldown, allowed),
								{ uses = action.uses, allowed = allowed, cooldown = cooldown, window = window, maxCharges = gs.maxCharges })
							return
						end
					end
					updateCharges(start)
					if gs.charges <= 0 then
						local kind = gs.maxCharges > 1 and "cooldown_charges" or "cooldown_spacing"
						failRecord(rec, start, kind,
							("action %d has no cooldown charge at t=%.3f (cooldown %.3fs, storedUses %d)"):format(
								rec.index, start, cooldown, gs.maxCharges),
							{ cooldown = cooldown, maxCharges = gs.maxCharges, nextRechargeAt = gs.nextRechargeAt })
						return
					end
					local chargeUses = action.uses and m_max(1, m_floor(action.uses)) or 1
					gs.charges = gs.charges - m_min(chargeUses, gs.charges)
					if gs.charges < gs.maxCharges and not gs.nextRechargeAt then
						gs.nextRechargeAt = start + cooldown
					end
					rec.chargesRemaining = gs.charges
				end
				if action.mechanics and action.mechanics.minChannelSeconds and (action.occupancy or 0) + 1e-9 < action.mechanics.minChannelSeconds then
					failRecord(rec, start, "occupancy_below_minimum_channel",
						("action %d occupancy %.3fs is below the cited minimum channel time %.3fs"):format(
							rec.index, action.occupancy or 0, action.mechanics.minChannelSeconds),
						{ occupancy = action.occupancy or 0, minimumChannelSeconds = action.mechanics.minChannelSeconds })
					return
				end
				if action.travelSeconds and (action.occupancy or 0) + 1e-9 < action.travelSeconds then
					failRecord(rec, start, "occupancy_below_travel_time",
						("action %d occupancy %.3fs is below the computed charge travel time %.3fs"):format(
							rec.index, action.occupancy or 0, action.travelSeconds),
						{ occupancy = action.occupancy or 0, travelSeconds = action.travelSeconds, distance = action.chargeDistance, speed = action.chargeSpeed })
					return
				end
				if action.autoTrigger then
					addLocalAssumption(("triggered action %d starts on its trigger event; manual occupancy overlap is not blocking the triggered skill"):format(rec.index))
				end
				if action.mechanics and action.mechanics.anchor_drop and not action.autoTrigger and not action.triggerKind then
					local hasEvent = false
					for _, event in ipairs(localHeavyEvents) do
						if event.at <= start + 1e-9 then hasEvent = true break end
					end
					if not hasEvent then
						failRecord(rec, start, "missing_heavy_stun_trigger",
							("action %d uses Anchor Drop without a cited trigger: a Heavy Stun on a Rare/Unique enemy must be supplied before it"):format(rec.index),
							{ missingEvidence = "Item/skill trigger: 'Trigger Anchor Drop Skill when you Heavy Stun Rare and Unique Enemies' (src/Data/Uniques/mace.lua, src/Data/Skills/act_str.lua)" })
						return
					end
				end
				if action.requiresGlory and action.requiresGlory > 0 then
					local required = action.requiresGlory
					if glory + 1e-6 < required then
						failRecord(rec, start, "insufficient_glory",
							("action %d requires %.2f Glory at t=%.3f but only %.2f is available"):format(
								rec.index, required, start, glory),
							{ required = required, available = glory, source = "statSet constant active_skill_requires_X_glory" })
						return
					end
					local notConsumeChance = m_min(100, m_max(0, action.gloryNotConsumeChancePercent or 0))
					local retain40Chance = m_min(100, m_max(0, action.gloryRetain40ChancePercent or 0))
					local expectedSpent = required
					local basis = "full required cost"
					if notConsumeChance > 0 and retain40Chance > 0 then
						addLocalAssumption(("action %d has both not-consume and retain-40%% Glory chances; their interaction is not established, so full required Glory %.2f is charged"):format(
							rec.index, required))
						basis = "full required cost; combined chance interaction not established"
					elseif notConsumeChance > 0 then
						expectedSpent = required * (1 - notConsumeChance / 100)
						basis = "expected cost from chance_to_not_consume_glory_%"
					elseif retain40Chance > 0 then
						expectedSpent = required * (1 - 0.4 * retain40Chance / 100)
						basis = "expected cost from chance_to_retain_40%_of_glory_on_use_%"
					end
					local retained = m_max(0, required - expectedSpent)
					rec.gloryRequired = required
					rec.glorySpent = expectedSpent
					rec.gloryRetainedByChance = retained
					rec.gloryNotConsumeChancePercent = notConsumeChance
					rec.gloryRetain40ChancePercent = retain40Chance
					if retained > 1e-9 then
						addLocalAssumption(("action %d Glory cost is deterministic expected value %.2f of %.2f required (not-consume %.2f%%, retain-40%% %.2f%%; %s); random rolls are not sampled"):format(
							rec.index, expectedSpent, required, notConsumeChance, retain40Chance, basis))
						t_insert(gloryConsumption, {
							action = rec.index,
							name = action.name,
							required = required,
							expectedSpent = expectedSpent,
							retainedByChance = retained,
							notConsumeChancePercent = notConsumeChance,
							retain40ChancePercent = retain40Chance,
							basis = basis,
							sampled = false,
						})
					end
					glory = glory - expectedSpent
					glorySpent = glorySpent + expectedSpent
					gloryRetained = gloryRetained + retained
				end
				if action.gloryGained and action.gloryGained > 0 then
					addLocalAssumption(("action %d gloryGained=%.2f is caller-supplied"):format(rec.index, action.gloryGained))
					addGlory(rec, action.gloryGained, start, "caller-supplied gloryGained", nil)
				end
				if action.gloryEvents then
					local eventNames = { }
					for eventName, count in pairs(action.gloryEvents) do
						if count and count > 0 then t_insert(eventNames, eventName) end
					end
					t_sort(eventNames)
					for _, eventName in ipairs(eventNames) do
						addLocalAssumption(("action %d gloryEvents.%s=%s is caller-supplied event timing at action start"):format(
							rec.index, eventName, tostring(action.gloryEvents[eventName])))
						applyGloryEvent(rec, eventName, start, action.gloryEvents[eventName])
					end
				end
				rec.status = "active"
				rec.start = start
				rec.stop = stop
				rec.damageStart = start + (action.impactDelay or 0)
				rec.occupancyStop = start + (action.occupancy or 0)
				rec.damage = 0
				rec.manaSpent = 0
				rec.lifeSpent = 0
				if action.hits then
					if upfrontMana > 0 then
						resources.mana = m_max(0, resources.mana - upfrontMana)
						rec.manaSpent = upfrontMana
						totalManaSpent = totalManaSpent + upfrontMana
					end
					if upfrontLife > 0 then
						resources.life = m_max(0, resources.life - upfrontLife)
						rec.lifeSpent = upfrontLife
						totalLifeSpent = totalLifeSpent + upfrontLife
					end
				end
				rec.generatedGlory = rec.generatedGlory or 0
				rec.discreteHits = nil
				rec.nextHit = 1
				local hitCount = action.hits
				if hitCount and hitCount > 0 then
					local hitsList = { }
					local count = m_floor(hitCount)
					if count > 200 then
						addLocalAssumption(("action %d has %d discrete hits; executable timeline records hit-driven events with a capped detail list"):format(rec.index, count))
						count = 200
					end
					local window = m_max(0, rec.stop - rec.damageStart)
					for hitNumber = 1, count do
						local hitTime
						if count == 1 then
							hitTime = rec.damageStart
						else
							hitTime = rec.damageStart + (hitNumber - 1) / (count - 1) * window
						end
						hitTime = m_min(rec.stop, m_max(rec.damageStart, hitTime))
						t_insert(hitsList, hitTime)
					end
					rec.discreteHits = hitsList
				end
				if action.cooldownSource and action.cooldownSource:find("caller", 1, true) then
					addLocalAssumption(("action %d cooldown=%.3fs is caller-supplied timing"):format(rec.index, cooldown or 0))
				end
				if action.storedUsesSource and action.storedUsesSource:find("caller", 1, true) then
					addLocalAssumption(("action %d storedUses=%s is caller-supplied"):format(rec.index, tostring(action.storedUses)))
				end
				if action.triggeredBy ~= nil and action.hasExplicitAt and not action.autoTrigger then
					addLocalAssumption(("action %d trigger '%s' is caller-supplied at explicit start t=%.3f; enemy rarity and trigger event ordering are assumed"):format(
						rec.index, tostring(action.triggeredBy), start))
				end
				t_insert(active, rec)
				if action.travelSeconds and action.travelSeconds > 0 then
					t_insert(localTriggerEvents, {
						at = start + action.travelSeconds,
						kind = "charge_travel_end",
						action = rec.index,
						actionName = action.name,
						distance = action.chargeDistance,
						speed = action.chargeSpeed,
						travelSeconds = action.travelSeconds,
						source = "movement speed and charge distance computed from skill constants and PoB movement speed",
					})
				end
				if action.collision then
					t_insert(localTriggerEvents, {
						at = start + (action.travelSeconds or action.occupancy or 0),
						kind = "charge_collision",
						action = rec.index,
						actionName = action.name,
						source = "caller-supplied collision flag; obstacle damage geometry is not derived",
					})
				end
				if action.bannerDurationSeconds and action.bannerDurationSeconds > 0 then
					t_insert(localTriggerEvents, {
						at = stop,
						kind = "banner_placed",
						action = rec.index,
						actionName = action.name,
						radius = action.bannerRadius,
						radiusMeters = action.bannerAura and action.bannerAura.radiusMeters
							or (action.bannerRadius and action.bannerRadius / 10 or nil),
						durationSeconds = action.bannerDurationSeconds,
						stop = stop + action.bannerDurationSeconds,
						grants = action.bannerAura and {
							movementSpeedPercent = action.bannerAura.movementSpeedPercent,
							stunThresholdPercent = action.bannerAura.stunThresholdPercent,
							stunBuildupPercent = action.bannerAura.stunBuildupPercent,
						} or nil,
						applied = false,
						source = "MountedChargePlayer Banners statSet base_skill_effect_duration/active_skill_base_area_of_effect_radius and mounted_charge_statset_2.lua aura descriptions; aura effects reported as metadata, not applied to PoB output",
					})
				end
				if action.heavyStun then
					triggerHeavyStun(start, rec, "caller-supplied heavyStun=true", 100, targetStateFor(rec))
				end
			end
			local function processDiscreteHit(rec, hitTime, eventTime)
				local action = rec.action
				local targetState = targetStateFor(rec)
				local buildupPerHit = action.info.heavyStunBuildupAvg or 0
				if buildupPerHit > 0 then
					targetState.buildup = targetState.buildup + buildupPerHit * (action.hitMultiplier or 1)
					targetState.lastBuildupAt = hitTime
					if targetState.buildup >= 100 - 1e-6 then
						triggerHeavyStun(hitTime, rec, "PoB HeavyStunBuildupAvg per hit", targetState.buildup, targetState)
					end
				end
				if (action.mechanics and action.mechanics.gloryPercentEvents and action.mechanics.gloryPercentEvents.attack_hit)
					or (action.gloryPercentAttackHit or 0) > 0 then
					applyGloryEvent(rec, "attack_hit", hitTime, 1)
				end
			end
			-- initialize records
			for _, action in ipairs(actions) do
				local rec = { action = action, index = action.index, status = "pending", generatedGlory = 0, target = action.target }
				if failed[action.index] then
					rec.status = "failed"
					rec.failure = failureReasons[action.index] or failed[action.index]
				elseif action.ignored then
					rec.status = "failed"
					rec.failure = "empty_window"
				elseif action.autoTrigger then
					rec.status = "pending"
				else
					rec.queuedStart = action.hasExplicitAt and action.at or 0
				end
				records[action.index] = rec
			end
			local function enemySnapshot(atTime)
				local rows = { }
				for _, target in ipairs(targetList) do
					local ts = targetStates[target.id]
					t_insert(rows, {
						id = ts.id,
						rarity = ts.rarity,
						heavyStunned = ts.heavyUntil ~= nil and ts.heavyUntil > atTime + 1e-9,
						heavyStunUntil = ts.heavyUntil,
						heavyStunBuildup = ts.buildup,
					})
				end
				return jsonArray(rows)
			end
			local function pushPoint(t, intervalDps, activeRows)
				local heavyActive = primaryTargetState.heavyUntil ~= nil and primaryTargetState.heavyUntil > t + 1e-9
				t_insert(localTimeline, {
					time = t,
					dps = intervalDps,
					actions = jsonArray(activeRows),
					resources = { life = resources.life, energyShield = resources.energyShield, mana = resources.mana },
					manaSpent = totalManaSpent,
					lifeSpent = totalLifeSpent,
					damage = totalDamage,
					glory = glory,
					heavyStunned = heavyActive,
					heavyStunBuildup = primaryTargetState.buildup,
					enemies = enemySnapshot(t),
				})
			end
			local function finalizePending(at)
				for _, index in ipairs(recordsSorted) do
					local rec = records[index]
					if rec.status == "pending" then
						if rec.action.autoTrigger and not rec.triggerConsumed then
							failRecord(rec, at, "missing_heavy_stun_trigger",
								("action %d is scheduled on a Heavy Stun trigger but no qualifying heavy-stun event occurred"):format(rec.index),
								{ missingEvidence = "triggering heavy stun was not supplied and was not reached by accumulated HeavyStunBuildupAvg" })
						elseif rec.queuedStart and rec.queuedStart > duration + 1e-9 then
							failRecord(rec, at, "trigger_outside_duration",
								("action %d scheduled start %.3fs is outside duration %.3fs"):format(rec.index, rec.queuedStart, duration),
								{ scheduledStart = rec.queuedStart, duration = duration })
						end
					end
				end
				for i = #active, 1, -1 do
					local rec = active[i]
					if rec.status == "active" then rec.status = "executed" end
					t_remove(active, i)
				end
			end
			local t = 0
			local function processEventsAt(at)
				local changed = true
				local guard = 0
				while changed and guard < 500 do
					guard = guard + 1
					changed = false
					updateCharges(at)
					local due = { }
					for _, index in ipairs(recordsSorted) do
						local rec = records[index]
						if rec.status == "pending" and rec.queuedStart and rec.queuedStart <= at + 1e-9 then
							t_insert(due, rec)
						end
					end
					t_sort(due, function(a, b)
						local aq, bq = a.queuedStart or 0, b.queuedStart or 0
						if math.abs(aq - bq) > 1e-9 then return aq < bq end
						local ap, bp = a.action.priority or 0, b.action.priority or 0
						if ap ~= bp then return ap > bp end
						return a.index < b.index
					end)
					for _, rec in ipairs(due) do
						if rec.status == "pending" then
							startRecord(rec, at)
							changed = true
						end
					end
					for _, rec in ipairs(active) do
						if rec.discreteHits then
							while rec.nextHit <= #rec.discreteHits and rec.discreteHits[rec.nextHit] <= at + 1e-9 do
								local hitTime = rec.discreteHits[rec.nextHit]
								rec.nextHit = rec.nextHit + 1
								processDiscreteHit(rec, hitTime, at)
								changed = true
							end
						end
					end
					for _, target in ipairs(targetList) do
						local ts = targetStates[target.id]
						if ts.buildup >= 100 - 1e-6 then
							local cause = continuousBuildupCauseByTarget[target.id]
							if not cause and #active > 0 then
								for _, rec in ipairs(active) do
									if (rec.target or defaultTarget) == target.id
										and rec.action.info.heavyStunBuildupAvg and rec.action.info.heavyStunBuildupAvg > 0 then
										cause = rec
										break
									end
								end
							end
							if cause then
								triggerHeavyStun(at, cause, "PoB HeavyStunBuildupAvg accumulation", ts.buildup, ts)
								changed = true
							else
								ts.buildup = 0
							end
						end
					end
					for index = #active, 1, -1 do
						local rec = active[index]
						if rec.stop <= at + 1e-9 then
							if rec.status == "active" then rec.status = "executed" end
							t_remove(active, index)
							changed = true
						end
					end
					for _, target in ipairs(targetList) do
						local ts = targetStates[target.id]
						if ts.heavyUntil and ts.heavyUntil <= at + 1e-9 then
							ts.heavyUntil = nil
							t_insert(localTriggerEvents, {
								at = at, kind = "heavy_stun_end", target = ts.id,
								source = "heavy-stun window expiry",
							})
							changed = true
						end
					end
				end
			end
			local midFailure = nil
			while t < duration - 1e-9 and not stopReason do
				stopReason = Work.Poll()
				if stopReason then break end
				-- incoming hits at this time
				while hitIndex <= #simInputHits and simInputHits[hitIndex].at <= t + 1e-9 do
					local hit = simInputHits[hitIndex]
					local remaining = hit.amount
					if remaining > 0 and resources.energyShield > 0 then
						local absorb = m_min(resources.energyShield, remaining)
						resources.energyShield = m_max(0, resources.energyShield - absorb)
						remaining = remaining - absorb
					end
					if remaining > 0 then
						resources.life = m_max(0, resources.life - remaining)
					end
					if hit.amount > 0 then lastDamageAt = hit.at end
					hitIndex = hitIndex + 1
				end
				processEventsAt(t)
				if stopReason then break end
				-- Determine next boundary.
				local nextT = duration
				local function consider(value)
					if value and value > t + 1e-9 and value < nextT then nextT = value end
				end
				for _, rec in ipairs(active) do
					consider(rec.stop)
					if rec.damageStart and rec.damageStart > t + 1e-9 then consider(rec.damageStart) end
					if rec.discreteHits and rec.nextHit <= #rec.discreteHits then
						consider(rec.discreteHits[rec.nextHit])
					end
				end
				for _, index in ipairs(recordsSorted) do
					local rec = records[index]
					if rec.status == "pending" and rec.queuedStart then consider(rec.queuedStart) end
				end
				if hitIndex <= #simInputHits then consider(simInputHits[hitIndex].at) end
				for _, gs in pairs(groupStates) do
					if gs.charges and gs.charges < gs.maxCharges and gs.nextRechargeAt then consider(gs.nextRechargeAt) end
				end
				consider(nextGrid)
				consider(duration)
				local continuousRates = { }
				continuousBuildupCauseByTarget = { }
				for _, rec in ipairs(active) do
					local action = rec.action
					if not action.hits and rec.damageStart <= t + 1e-9 and rec.stop > t + 1e-9 then
						local info = action.info
						local hitRate = info.hitSpeed or info.speed or 0
						local buildAvg = info.heavyStunBuildupAvg or 0
						local rate = hitRate * buildAvg
						if rate > 0 then
							local targetId = rec.target or defaultTarget
							continuousRates[targetId] = (continuousRates[targetId] or 0) + rate
							local cause = continuousBuildupCauseByTarget[targetId]
							if not cause or rate > (cause.buildRate or 0) then
								cause = rec
								cause.buildRate = rate
								continuousBuildupCauseByTarget[targetId] = cause
							end
						end
					end
				end
				for _, target in ipairs(targetList) do
					local ts = targetStates[target.id]
					if ts.heavyUntil then consider(ts.heavyUntil) end
					local rate = continuousRates[ts.id] or 0
					if rate > 0 and ts.buildup < 100 - 1e-6 then
						consider(t + (100 - ts.buildup) / rate)
					end
					if rate <= 0 and ts.buildup > 0 then
						if ts.lastBuildupAt > -1e100 then
							consider(ts.lastBuildupAt + poiseDecayDelay)
							if poiseDecayRate > 0 then
								local decayStart = m_max(t, ts.lastBuildupAt + poiseDecayDelay)
								consider(decayStart + ts.buildup / poiseDecayRate)
							end
						end
					end
				end
				if nextT <= t + 1e-9 then nextT = duration end
				local dt = nextT - t
				if dt <= 1e-9 then break end
				local mid = (t + nextT) / 2
				local anyHeavyActive = false
				for _, target in ipairs(targetList) do
					local ts = targetStates[target.id]
					if ts.heavyUntil and ts.heavyUntil > mid + 1e-9 then anyHeavyActive = true break end
				end
				if anyHeavyActive then ensureHeavyOutputs() end
				local intervalDps = 0
				local totalManaRate, totalLifeRate = 0, 0
				local rateRows = { }
				for _, rec in ipairs(active) do
					local action = rec.action
					local info = action.info
					local targetState = targetStates[rec.target or defaultTarget] or primaryTargetState
					local heavyActive = targetState.heavyUntil ~= nil and targetState.heavyUntil > mid + 1e-9
					if heavyActive then
						info = heavyCache[action.group] or info
					end
					local recDps = dpsRateAt(info, action, rec.damageStart, rec.stop, mid)
					local manaRate, lifeRate = costRateAt(info, action, rec.damageStart, rec.stop, mid)
					local gloryRate = 0
					local pct = (action.mechanics and action.mechanics.gloryPercentEvents
						and action.mechanics.gloryPercentEvents.attack_hit) or action.gloryPercentAttackHit or 0
					if pct > 0 and rec.damageStart <= mid and mid <= rec.stop then
						local hitRate = info.hitSpeed or info.speed or 0
						gloryRate = hitRate * (pct / 100) * monsterPower * gloryGenerationMultiplier(rec)
					end
					if recDps > 0 or manaRate > 0 or lifeRate > 0 or gloryRate > 0 then
						intervalDps = intervalDps + recDps
						totalManaRate = totalManaRate + manaRate
						totalLifeRate = totalLifeRate + lifeRate
						t_insert(rateRows, {
							rec = rec, dps = recDps, manaRate = manaRate, lifeRate = lifeRate, gloryRate = gloryRate,
							state = heavyActive and "heavy_stunned" or "normal",
						})
					end
				end
				local activeRows = { }
				for _, row in ipairs(rateRows) do
					if row.dps > 0 then
						t_insert(activeRows, {
							action = row.rec.index, name = row.rec.action.name, group = row.rec.action.group,
							dps = row.dps, state = row.state,
						})
					end
				end
				pushPoint(t, intervalDps, activeRows)
				-- Resource integration; a shortfall identifies the active action to exclude and retry.
				local rawMana = resources.mana + (regen.mana - totalManaRate) * dt
				local rawLife = resources.life + (regen.life - totalLifeRate) * dt
				if rawMana < -1e-6 or rawLife < -1e-6 then
					local failingResource = rawMana < -1e-6 and "mana" or "life"
					local candidate = nil
					for _, row in ipairs(rateRows) do
						local rate = failingResource == "mana" and row.manaRate or row.lifeRate
						if rate and rate > 1e-9 then
							if not candidate or rate > candidate.rate or (rate == candidate.rate and row.rec.start > candidate.rec.start) then
								candidate = { rec = row.rec, rate = rate }
							end
						end
					end
					if candidate then
						midFailure = {
							action = candidate.rec.action,
							kind = failingResource == "mana" and "insufficient_mana" or "insufficient_life",
							message = ("action %d exhausts %s at t=%.3f (projected %.2f available, spend rate %.2f/s over %.3fs)"):format(
								candidate.rec.index, failingResource, t, resources[failingResource], candidate.rate, dt),
							details = { resource = failingResource, at = t, projected = rawMana < rawLife and rawMana or rawLife, spendRate = candidate.rate, available = resources[failingResource] },
						}
						return {
							midFailure = midFailure,
							records = records,
							failureDescriptors = failureDescriptors,
							assumptions = localAssumptions,
						}
					end
				end
				local anyShortfall = false
				if rawMana < 0 then resourceShortfallSim.mana = resourceShortfallSim.mana + (-rawMana); anyShortfall = true end
				if rawLife < 0 then resourceShortfallSim.life = resourceShortfallSim.life + (-rawLife); anyShortfall = true end
				resources.mana = m_min(resourcesMax.mana, m_max(0, rawMana))
				resources.life = m_min(resourcesMax.life, m_max(0, rawLife))
				if esRechargeEnabled then
					local delayEnd = lastDamageAt == -math.huge and -math.huge or (lastDamageAt + esRechargeDelay)
					local startAt = m_max(t, delayEnd)
					if startAt < nextT - 1e-9 then
						local beforeEs = resources.energyShield
						resources.energyShield = m_min(resourcesMax.energyShield, resources.energyShield + esRechargeRate * (nextT - startAt))
						totalEsRecharged = totalEsRecharged + m_max(0, resources.energyShield - beforeEs)
					end
				end
				totalManaSpent = totalManaSpent + totalManaRate * dt
				totalLifeSpent = totalLifeSpent + totalLifeRate * dt
				local intervalDamage = intervalDps * dt
				totalDamage = totalDamage + intervalDamage
				for _, row in ipairs(rateRows) do
					local rec = row.rec
					rec.damage = (rec.damage or 0) + row.dps * dt
					rec.manaSpent = (rec.manaSpent or 0) + row.manaRate * dt
					rec.lifeSpent = (rec.lifeSpent or 0) + row.lifeRate * dt
					if row.dps > 0 then
						perSkill[rec.action.name] = (perSkill[rec.action.name] or 0) + row.dps * dt
					end
					if row.gloryRate > 0 then
						addGlory(rec, row.gloryRate * dt, t, "active_skill_generates_mp_%_glory_per_attack_hit",
							rec.action.gloryPercentAttackHit)
					end
				end
				for _, target in ipairs(targetList) do
					local ts = targetStates[target.id]
					local rate = continuousRates[ts.id] or 0
					if rate > 0 then
						ts.buildup = m_min(100, ts.buildup + rate * dt)
						ts.lastBuildupAt = nextT
					elseif ts.buildup > 0 then
						local decayStart = ts.lastBuildupAt + poiseDecayDelay
						local from = m_max(t, decayStart)
						local elapsed = m_max(0, nextT - from)
						if elapsed > 0 and poiseDecayRate > 0 then
							ts.buildup = m_max(0, ts.buildup - poiseDecayRate * elapsed)
							if ts.buildup <= 1e-9 then ts.buildup = 0 end
						end
					end
				end
				while nextGrid <= t + 1e-9 do nextGrid = nextGrid + execStep end
				t = nextT
				if t >= duration - 1e-9 then break end
			end
			finalizePending(duration)
			-- Ensure a final timeline point at duration.
			local heavyActiveEnd = primaryTargetState.heavyUntil ~= nil and primaryTargetState.heavyUntil > duration + 1e-9
			t_insert(localTimeline, {
				time = duration,
				dps = 0,
				actions = jsonArray({ }),
				resources = { life = resources.life, energyShield = resources.energyShield, mana = resources.mana },
				manaSpent = totalManaSpent,
				lifeSpent = totalLifeSpent,
				damage = totalDamage,
				glory = glory,
				heavyStunned = heavyActiveEnd,
				heavyStunBuildup = primaryTargetState.buildup,
				enemies = enemySnapshot(duration),
			})
			return {
				records = records,
				failed = failed,
				failureReasons = failureReasons,
				failureDescriptors = failureDescriptors,
				assumptions = localAssumptions,
				timeline = localTimeline,
				totalDamage = totalDamage,
				totalManaSpent = totalManaSpent,
				totalLifeSpent = totalLifeSpent,
				totalEsRecharged = totalEsRecharged,
				perSkill = perSkill,
				resourcesStart = resourcesStartSim,
				resourcesEnd = resources,
				resourceShortfall = resourceShortfallSim,
				glory = glory,
				glorySpent = glorySpent,
				gloryGained = gloryGained,
				gloryRetained = gloryRetained,
				gloryConsumption = gloryConsumption,
				glorySources = glorySources,
				gloryEvents = gloryEvents,
				heavyEvents = localHeavyEvents,
				heavyWindows = localHeavyWindows,
				targetStates = targetStates,
				triggerEvents = localTriggerEvents,
				midFailure = nil,
			}
		end

		local execFailed = { }
		local execReasons = { }
		local execRetryFailures = { }
		local execResult = nil
		local attempt = 0
		while attempt < #actions + 3 do
			attempt = attempt + 1
			local run = simulate(execFailed, execReasons)
			if run.midFailure then
				local act = run.midFailure.action
				if execFailed[act.index] then
					execResult = run
					break
				end
				execFailed[act.index] = run.midFailure.kind
				execReasons[act.index] = run.midFailure.kind
				t_insert(execRetryFailures, {
					action = act, kind = run.midFailure.kind,
					message = run.midFailure.message, details = run.midFailure.details,
				})
			else
				execResult = run
				break
			end
		end
		execResult = execResult or simulate(execFailed, execReasons)
		for _, descriptor in ipairs(execRetryFailures) do
			addViolation(descriptor.action, descriptor.kind, descriptor.message, descriptor.details)
		end
		for _, descriptor in ipairs(execResult.failureDescriptors or { }) do
			addViolation(descriptor.action, descriptor.kind, descriptor.message, descriptor.details)
		end
		for _, text in ipairs(execResult.assumptions or { }) do
			addAssumed(text)
		end
		if next(resourceOverride) ~= nil then
			local parts = { }
			for key, value in pairs(resourceOverride) do
				t_insert(parts, key .. "=" .. tostring(value))
			end
			t_sort(parts)
			addAssumed("Caller-supplied starting resources override (" .. table.concat(parts, ", ") .. ") were used at the start of both approximation and executable timelines.")
		end
		if squireScheduleUsed then
			addAssumed("Squire actions were auto-scheduled from caller-supplied squireSchedule.interval/template; companion AI decisions, revive events and positioning remain caller-supplied timing.")
		end
		if monsterPowerAssumed then
			addAssumed("Caller-selected Monster Power " .. tostring(monsterPower) .. " (" .. monsterPowerSource .. ") was used for Glory generation.")
		end
		if maxGlory ~= nil then
			addAssumed("Caller-supplied maxGlory=" .. tostring(maxGlory) .. " caps Glory; the full game Glory cap is not established by PoB data.")
		end
		if startingGlory > 0 then
			addAssumed("Caller-supplied initialGlory=" .. tostring(startingGlory) .. " starts the Glory pool.")
		end
		if enemyStunOverride ~= nil then
			addAssumed("Caller-supplied enemyStunDuration=" .. tostring(enemyStunOverride) .. " overrides PoB EnemyStunDuration for heavy-stun windows.")
		end
		local anyHeavyBuildup = false
		for _, action in ipairs(actions) do
			if (action.info.heavyStunBuildupAvg and action.info.heavyStunBuildupAvg > 0) or action.heavyStun then
				anyHeavyBuildup = true
				break
			end
		end
		if anyHeavyBuildup then
			addAssumed(("Heavy-stun buildup accumulates per target from PoB HeavyStunBuildupAvg per hit until 100%%, then resets; poise decays after %.3fs at %s%%/s (%s); caller-supplied heavyStun=true events remain assumptions."):format(
				poiseDecayDelay, tostring(poiseDecayRate), poiseDecaySource))
		end
		local unsupportedExecution = { }
		local executableActions = { }
		local failedActions = { }
		local executableTotalsDamage = execResult.totalDamage
		for _, action in ipairs(actions) do
			local rec = execResult.records[action.index] or { status = "failed", failure = "missing" }
			local statusLabel = rec.status == "failed" and "failed" or "executed"
			local actionUnsupported = { }
			if math.abs((action.multiplier or 1) - 1) > 1e-9 then
				t_insert(actionUnsupported, "caller multiplier=" .. tostring(action.multiplier) .. " is unvalidated")
			end
			if math.abs((action.hitMultiplier or 1) - 1) > 1e-9 then
				t_insert(actionUnsupported, "caller hitMultiplier=" .. tostring(action.hitMultiplier) .. " is unvalidated")
			end
			if action.rampSeconds and action.rampSeconds > 0 then
				t_insert(actionUnsupported, "caller rampSeconds=" .. tostring(action.rampSeconds) .. " is a linear caller ramp, not a validated mechanic")
			end
			if statusLabel == "executed" and #actionUnsupported > 0 then
				for _, text in ipairs(actionUnsupported) do
					t_insert(unsupportedExecution, ("action %d: %s"):format(action.index, text))
				end
			end
			local heavyInfo = heavyCache[action.group]
			local function stateSummary(info)
				if not info then return nil end
				return {
					dps = info.dps,
					dpsSource = info.dpsSource,
					hitDamage = info.hitDamage,
					speed = info.speed,
					hitSpeed = info.hitSpeed,
					heavyStunBuildupAvg = info.heavyStunBuildupAvg,
					enemyStunDuration = info.enemyStunDuration,
					manaCost = info.manaCost,
					lifeCost = info.lifeCost,
					manaPerSecond = info.manaPerSecond,
					lifePerSecond = info.lifePerSecond,
					showAverageMode = info.showAverageMode,
					minion = info.minion,
					minionRevivalSpeed = info.minionRevivalSpeed,
				}
			end
			local row = {
				action = action.index,
				name = action.name,
				group = action.group,
				status = statusLabel,
				executed = statusLabel == "executed",
				validated = statusLabel == "executed" and #actionUnsupported == 0,
				failure = rec.failure,
				failureMessage = rec.failureMessage,
				start = rec.start,
				stop = rec.stop,
				damageStart = rec.damageStart,
				occupancy = action.occupancy,
				occupancyStop = rec.occupancyStop,
				occupancySource = action.occupancySource,
				minChannelSeconds = action.mechanics and action.mechanics.minChannelSeconds or nil,
				channelStartAnimationSeconds = action.mechanics and action.mechanics.channelStartAnimationSeconds or nil,
				manaPerMinute = action.mechanics and action.mechanics.manaPerMinute or nil,
				attackTimeSeconds = action.mechanics and action.mechanics.attackTimeSeconds or nil,
				additionalAttackTimeSeconds = action.mechanics and action.mechanics.additionalAttackTimeSeconds or nil,
				averageDamageMode = action.info.showAverageMode,
				dpsSource = action.info.dpsSource,
				impactDelay = action.impactDelay,
				impactDelaySource = action.impactDelaySource,
				cooldownSeconds = action.cooldownSeconds,
				cooldownSource = action.cooldownSource,
				storedUses = action.storedUses,
				storedUsesSource = action.storedUsesSource,
				uses = action.uses,
				hits = action.hits,
				damage = rec.damage or 0,
				manaSpent = rec.manaSpent or 0,
				lifeSpent = rec.lifeSpent or 0,
				target = action.target,
				requiresGlory = action.requiresGlory,
				glorySpent = rec.glorySpent,
				gloryRetainedByChance = rec.gloryRetainedByChance,
				gloryNotConsumeChancePercent = action.gloryNotConsumeChancePercent or 0,
				gloryRetain40ChancePercent = action.gloryRetain40ChancePercent or 0,
				gloryGained = rec.generatedGlory or 0,
				heavyStunEvents = rec.heavyStunEvents or 0,
				chargeDistance = action.chargeDistance,
				chargeSpeed = action.chargeSpeed,
				travelSeconds = action.travelSeconds,
				bannerDurationSeconds = action.bannerDurationSeconds,
				bannerRadius = action.bannerRadius,
				bannerAura = action.bannerAura,
				minion = action.info.minion,
				minionRevivalSpeed = action.info.minionRevivalSpeed,
				collision = action.collision,
				triggeredBy = action.triggeredBy,
				triggerKind = action.triggerKind,
				enemyRarity = action.enemyRarity,
				unsupported = jsonArray(actionUnsupported),
				states = {
					normal = stateSummary(action.info),
					heavyStunned = heavyInfo and stateSummary(heavyInfo) or nil,
					heavyStunnedCalculated = heavyInfo ~= nil,
				},
			}
			t_insert(executableActions, row)
			if statusLabel == "failed" then
				t_insert(failedActions, {
					action = action.index, name = action.name, group = action.group,
					start = rec.start, failureAt = rec.failureAt,
					kind = rec.failure, failure = rec.failure, message = rec.failureMessage,
				})
			end
		end
		if next(averageGroups) ~= nil then
			-- Already recorded in assumptions below for the approximate fields only.
		end
		local executableHeavyStunnedSeconds = 0
		for _, window in ipairs(execResult.heavyWindows or { }) do
			local startT = m_max(0, window.start)
			local stopT = m_min(duration, window.stop)
			if stopT > startT then executableHeavyStunnedSeconds = executableHeavyStunnedSeconds + (stopT - startT) end
		end
		local glorySourceRows = { }
		for _, row in pairs(execResult.glorySources or { }) do t_insert(glorySourceRows, row) end
		t_sort(glorySourceRows, function(a, b)
			if a.action ~= b.action then return (a.action or 0) < (b.action or 0) end
			return tostring(a.source) < tostring(b.source)
		end)
		local generationConstantsSet, generationConstants = { }, { }
		local function addGenerationConstant(text)
			if not generationConstantsSet[text] then
				generationConstantsSet[text] = true
				t_insert(generationConstants, text)
			end
		end
		for _, action in ipairs(actions) do
			local mechanics = action.mechanics or { }
			for event in pairs(mechanics.gloryPercentEvents or { }) do
				addGenerationConstant("active_skill_generates_mp_%_glory_per_" .. tostring(event) .. " (skill data)")
			end
			for event in pairs(mechanics.gloryHundredTimesEvents or { }) do
				addGenerationConstant("active_skill_hundred_times_generates_glory_per_" .. tostring(event) .. " (skill data)")
			end
			for event, sourceName in pairs(mechanics.gloryFlatSources or { }) do
				addGenerationConstant(tostring(sourceName) .. " (skill data, event " .. tostring(event) .. ")")
			end
			for resource in pairs(mechanics.gloryResourcePercent or { }) do
				addGenerationConstant("active_skill_generates_%_of_" .. tostring(resource) .. "_as_glory (skill data)")
			end
		end
		t_sort(generationConstants)
		local gloryConsumptionRows = copyPlain(execResult.gloryConsumption or { })
		local glorySummary = {
			start = startingGlory,
			ending = execResult.glory,
			spent = execResult.glorySpent,
			retainedByChance = execResult.gloryRetained or 0,
			expectedValueAccounting = #gloryConsumptionRows > 0,
			gained = execResult.gloryGained,
			max = maxGlory,
			monsterPower = monsterPower,
			monsterPowerSource = monsterPowerSource,
			generationConstants = jsonArray(generationConstants),
			consumption = jsonArray(gloryConsumptionRows),
			sources = jsonArray(glorySourceRows),
			events = jsonArray(execResult.gloryEvents or { }),
		}
		local targetSummary = { }
		for _, target in ipairs(targetList) do
			local ts = execResult.targetStates and execResult.targetStates[target.id] or { }
			t_insert(targetSummary, {
				id = target.id,
				rarity = target.rarity,
				enemyStunDuration = target.enemyStunDuration,
				endingBuildup = ts.buildup or 0,
				endingHeavyStunUntil = ts.heavyUntil,
				events = jsonArray(copyPlain(ts.events or { })),
				windows = jsonArray(copyPlain(ts.windows or { })),
			})
		end
		local heavyStunSummary = {
			thresholdPercent = 100,
			buildupSource = "PoB output HeavyStunBuildupAvg per hit",
			durationSource = enemyStunOverride ~= nil and "caller-supplied enemyStunDuration override" or "PoB output EnemyStunDuration",
			decayModeled = true,
			decayDelaySeconds = poiseDecayDelay,
			decayRatePerSecond = poiseDecayRate,
			decaySource = poiseDecaySource,
			targets = jsonArray(targetSummary),
			events = jsonArray(execResult.heavyEvents or { }),
			windows = jsonArray(execResult.heavyWindows or { }),
			assumptions = jsonArray({
				("Buildup accumulates per target across supplied actions per hit and resets at 100%%; after %.3fs without buildup it decays at %s%%/s (%s)."):format(poiseDecayDelay, tostring(poiseDecayRate), poiseDecaySource),
				"Conditional heavy-stunned damage/speed outputs are recalculated by PoB with conditionEnemyHeavyStunned=true; each action's state depends on its target's heavy-stun window.",
			}),
		}
		local executionValidated = (#violations == 0) and (#unsupportedExecution == 0)
		local executableTotals = {
			damage = execResult.totalDamage,
			duration = duration,
			averageDps = duration > 0 and execResult.totalDamage / duration or 0,
			manaSpent = execResult.totalManaSpent,
			lifeSpent = execResult.totalLifeSpent,
			energyShieldRecharged = execResult.totalEsRecharged,
			perSkill = execResult.perSkill or { },
			resourcesStart = execResult.resourcesStart,
			resourcesMax = resourcesMax,
			resourcesEnd = execResult.resourcesEnd,
			resourceTotals = resourceTotals,
			regenPerSecond = regen,
			glory = glorySummary,
			heavyStunnedSeconds = executableHeavyStunnedSeconds,
			failedActionCount = #failedActions,
			executedActionCount = #executableActions - #failedActions,
			validated = executionValidated,
			unsupported = jsonArray(unsupportedExecution),
			assumptions = jsonArray(execResult.assumptions or { }),
		}
		local executionSummary = {
			executable = #violations == 0,
			validated = executionValidated,
			executedActions = #executableActions - #failedActions,
			failedActions = #failedActions,
			unsupportedInteractions = jsonArray(unsupportedExecution),
			approximation = true,
		}
		local approximationLimits = {
			"Top-level timeline and totals are approximate sustained-output sums over supplied intervals; they include actions that fail occupancy, cooldown, resource, Glory or trigger checks.",
			"Executable timeline/totals exclude failed or unavailable actions, apply heavy-stun conditional PoB outputs during heavy-stun windows, and track per-target resources/Glory/buildup/decay on event boundaries.",
			"Enemy AI, movement, positioning, buff/debuff stacking, phase changes and general stuns/CC remain unmodeled; incoming hits use PoB mitigation only when the hit supplies a damage type.",
			"Caller multipliers/hitMultipliers/ramps affect computed values but are listed in assumed/unsupported and never make execution validated.",
		}
		for _, text in ipairs(unsupportedExecution) do
			t_insert(unsupported, text)
		end
		if executionValidated then
			validated[#validated + 1] = "Executable action schedule validates occupancy, cooldown/storedUses charges, resource availability/recovery, Glory requirements/generation and trigger ordering from cited sources; failed actions are excluded from executableTimeline/executableTotals."
			if #(execResult.heavyEvents or { }) > 0 then
				validated[#validated + 1] = "Heavy-stun events were generated by accumulating PoB HeavyStunBuildupAvg per hit at 100%, with windows from PoB EnemyStunDuration or caller override and conditional outputs recalculated under conditionEnemyHeavyStunned=true."
			end
			if execResult.gloryGained and execResult.gloryGained > 0 then
				validated[#validated + 1] = ("Glory generation %.2f was computed from cited skill constants and Monster Power (%s)."):format(execResult.gloryGained, monsterPowerSource)
			end
			if (execResult.gloryRetained or 0) > 1e-9 then
				validated[#validated + 1] = ("Glory consumption uses cited quality chance data as deterministic expected value (%.2f retained); actual rolls are not sampled."):format(execResult.gloryRetained)
			end
		else
			warnings[#warnings + 1] = "Executable evaluation is not fully validated: unresolved violations or unsupported caller multipliers/ramps remain (see violations, assumed and unsupported)."
		end

		local presentMechanics = detectBuildMechanics(build, groupMechanicCache)
		for _, info in pairs(groupMechanicCache) do
			for _, id in ipairs(info.mechanicsList or { }) do
				presentMechanics[id] = true
			end
		end
		-- Any action whose skill requires Glory adds the Glory mechanic record even if build scan missed it.
		for _, action in ipairs(actions) do
			if action.requiresGlory then
				presentMechanics.glory = true
			end
			if action.heavyStun or (action.info.heavyStunBuildupAvg and action.info.heavyStunBuildupAvg > 0)
				or (action.gloryPercentHeavyStun and action.gloryPercentHeavyStun > 0) then
				presentMechanics.heavy_stun = true
			end
			if action.gloryPercentAttackHit and action.gloryPercentAttackHit > 0 then
				presentMechanics.glory = true
			end
			if action.mechanics and action.mechanics.fallDelaySeconds then
				if action.mechanics.mechanics.chariot then
					presentMechanics.chariot = true
				end
			end
		end
		if presentMechanics.sunder or presentMechanics.anchor_drop or presentMechanics.hammer_of_the_gods or presentMechanics.chariot then
			presentMechanics.heavy_stun = true
		end
		local mechanicOrder = { "sunder", "heavy_stun", "anchor_drop", "glory", "hammer_of_the_gods", "chariot", "squire" }
		local mechanics = { }
		local evidence = { }
		for _, id in ipairs(mechanicOrder) do
			if presentMechanics[id] and ENCOUNTER_MECHANIC_EVIDENCE[id] then
				local record = ENCOUNTER_MECHANIC_EVIDENCE[id]
				local row = {
					id = record.id,
					name = record.name,
					present = true,
					status = "evidence_backed_partial",
					notes = record.notes,
					evidence = jsonArray(copyPlain(record.evidence)),
					sources = jsonArray(copyPlain(record.sources)),
					missingEvidence = jsonArray(copyPlain(record.missingEvidence)),
					missing = jsonArray(copyPlain(record.missingEvidence)),
				}
				t_insert(mechanics, row)
				for _, source in ipairs(record.sources or { }) do
					t_insert(evidence, { mechanic = id, kind = "source", path = source.path, role = source.role })
				end
				for _, text in ipairs(record.evidence or { }) do
					t_insert(evidence, { mechanic = id, kind = "rule", detail = text })
				end
				for _, missing in ipairs(record.missingEvidence or { }) do
					t_insert(unsupported, record.name .. ": " .. missing)
					t_insert(evidence, { mechanic = id, kind = "missing_evidence", detail = missing })
				end
			end
		end
		local companionSummary = nil
		if presentMechanics.squire then
			local squireIndex
			for index in pairs(groupMechanicCache) do
				if groupMechanicCache[index].squireCompanion then
					squireIndex = index
					break
				end
			end
			if not squireIndex then
				for index, group in ipairs(build.skillsTab.socketGroupList or { }) do
					if squireCompanionInfo(build, group) then
						squireIndex = index
						break
					end
				end
			end
			if squireIndex then
				local group = build.skillsTab.socketGroupList[squireIndex]
				local cached = groupMechanicCache[squireIndex] or groupMechanicInfo(build, squireIndex)
				local base = squireCompanionInfo(build, group) or cached.squireCompanion
				if base then
					local info = groupOutput(build, profile, squireIndex, outputCache)
					companionSummary = copyPlain(base)
					companionSummary.equipment = jsonArray(copyPlain(base.equipment or { }))
					companionSummary.socketedSkills = jsonArray(copyPlain(base.socketedSkills or { }))
					companionSummary.minion = info.minion and copyPlain(info.minion) or nil
					companionSummary.reviveSeconds = tonumber(info.minionRevivalSpeed)
						or tonumber(info.minion and info.minion.MinionRevivalSpeed)
					companionSummary.reviveSource = companionSummary.reviveSeconds ~= nil
						and "PoB output MinionRevivalSpeed (CompanionRevivalTimeBase 15s from src/Data/Misc.lua global_companion_resummon_time_ms and MinionRevivalSpeed modifiers; src/Modules/CalcOffence.lua)"
						or "PoB output did not expose MinionRevivalSpeed for this Squire group"
					if base.constants then
						companionSummary.constants = copyPlain(base.constants)
					end
				end
			end
			addAssumed("Summon Squire companion actions are not scheduled automatically; companion/Squire skill groups are only evaluated when referenced as actions. Selected equipment/socketed skills, minion output and MinionRevivalSpeed are read from PoB's Squire item set and minion calculation.")
			unsupported[#unsupported + 1] = "Summon Squire: automatic companion AI/action scheduling, revive event timing and positioning are not modeled; equipment/companion stats and revival duration are reported from PoB's Squire hooks and outputs."
		end
		if presentMechanics.glory then
			addAssumed("Glory starts from caller-supplied initialGlory/resources.glory (" .. tostring(startingGlory) .. "); generation uses cited skill constants and Monster Power " .. tostring(monsterPower) .. " (" .. tostring(monsterPowerSource) .. "); quality-derived retain/not-consume chances use deterministic expected cost.")
		end
		local function anyViolation(prefix, kinds)
			for _, entry in ipairs(violations) do
				if entry.kind == prefix then
					return true
				end
				for _, kind in ipairs(kinds or { }) do
					if entry.kind == kind then
						return true
					end
				end
			end
			return false
		end
		local occupancyValid = not anyViolation(nil, { "occupancy_overlap", "occupancy_below_minimum_channel" })
		local cooldownValid = not anyViolation(nil, { "cooldown_spacing", "cooldown_uses", "cooldown_charges" })
		local resourcesValid = not anyViolation(nil, { "insufficient_mana", "insufficient_life", "insufficient_glory", "resource_shortfall" })
		local dependentValid = not anyViolation(nil, { "missing_heavy_stun_trigger", "missing_enemy_rarity",
			"enemy_rarity_not_rare_or_unique", "trigger_outside_duration", "unsupported_trigger" })
		local timelineValidation = {
			executable = #violations == 0,
			validated = executionValidated,
			occupancyValid = occupancyValid,
			cooldownsValid = cooldownValid,
			resourcesValid = resourcesValid,
			dependentMechanicsValid = dependentValid,
			violations = jsonArray(violations),
			resourceShortfall = resourceShortfall,
			executableResourceShortfall = execResult.resourceShortfall or { mana = 0, life = 0 },
			occupancySources = { },
			glory = glorySummary,
			heavyStun = heavyStunSummary,
			failedActions = jsonArray(failedActions),
			unsupportedInteractions = jsonArray(unsupportedExecution),
		}
		for _, action in ipairs(actions) do
			local source = action.occupancySource or "unknown"
			timelineValidation.occupancySources[source] = (timelineValidation.occupancySources[source] or 0) + 1
		end
		if #violations > 0 then
			warnings[#warnings + 1] = ("Timeline validation found %d violation(s); approximate totals remain available but the rotation is not executable as supplied."):format(#violations)
		end
		if occupancyValid then
			validated[#validated + 1] = "action occupancy checked against cited skill data and caller timing"
		end
		if cooldownValid then
			validated[#validated + 1] = "cooldown spacing/use counts and storedUses charges checked against cited skill data, PoB outputs and caller timing"
		end
		if resourcesValid then
			validated[#validated + 1] = "resource availability and Glory requirements checked against cited skill data, PoB outputs and caller starting resources"
		end
		validated[#validated + 1] = "PoB per-skill DPS, hit damage, speed, mana/life costs and resource regeneration are calculation outputs, not game rotation validation"
		if #mechanics > 0 then
			for _, mechanic in ipairs(mechanics) do
				validated[#validated + 1] = mechanic.name .. " evidence cited; unmodeled details listed in missingEvidence"
			end
		end
		local skillSummaries = { }
		for _, action in ipairs(actions) do
			t_insert(skillSummaries, {
				action = action.index,
				name = action.name,
				group = action.group,
				skillNames = jsonArray(copyPlain(action.mechanics and action.mechanics.skillNames or { })),
				mechanics = jsonArray(copyPlain(action.mechanics and action.mechanics.mechanicsList or { })),
				dps = action.info.dps,
				dpsSource = action.info.dpsSource,
				showAverageMode = action.info.showAverageMode,
				speed = action.info.speed,
				hitSpeed = action.info.hitSpeed,
				cooldown = action.info.cooldown,
				cooldownSeconds = action.cooldownSeconds,
				cooldownSource = action.cooldownSource,
				manaPerSecond = action.info.manaPerSecond,
				lifePerSecond = action.info.lifePerSecond,
				start = action.at,
				stop = action.stop,
				damageStart = action.damageStart,
				impactDelay = action.impactDelay,
				impactDelaySource = action.impactDelaySource,
				occupancy = action.occupancy,
				occupancySource = action.occupancySource,
				minChannelSeconds = action.mechanics and action.mechanics.minChannelSeconds or nil,
				channelStartAnimationSeconds = action.mechanics and action.mechanics.channelStartAnimationSeconds or nil,
				manaPerMinute = action.mechanics and action.mechanics.manaPerMinute or nil,
				attackTimeSeconds = action.mechanics and action.mechanics.attackTimeSeconds or nil,
				additionalAttackTimeSeconds = action.mechanics and action.mechanics.additionalAttackTimeSeconds or nil,
				averageDamageMode = action.info.showAverageMode,
				speedNote = action.mechanics and action.mechanics.mechanics and action.mechanics.mechanics.chariot
					and "skill data: channel speed is affected by movement speed instead of attack speed; PoB Speed used" or nil,
				requiresGlory = action.requiresGlory,
				gloryNotConsumeChancePercent = action.gloryNotConsumeChancePercent or 0,
				gloryRetain40ChancePercent = action.gloryRetain40ChancePercent or 0,
				gloryGained = action.gloryGained,
				heavyStun = action.heavyStun,
				explicitCooldown = action.explicitCooldown,
				rampSeconds = action.rampSeconds,
				hits = action.hits,
				uses = action.uses,
				storedUses = action.storedUses,
				storedUsesSource = action.storedUsesSource,
				triggeredBy = action.triggeredBy,
				triggerKind = action.triggerKind,
				autoTrigger = action.autoTrigger,
				enemyRarity = action.enemyRarity,
				target = action.target,
				chargeDistance = action.chargeDistance,
				chargeSpeed = action.chargeSpeed,
				travelSeconds = action.travelSeconds,
				bannerDurationSeconds = action.bannerDurationSeconds,
				bannerRadius = action.bannerRadius,
				bannerAura = action.bannerAura,
				collision = action.collision,
				minion = action.info.minion,
				minionRevivalSpeed = action.info.minionRevivalSpeed,
				heavyStunBuildupAvg = action.info.heavyStunBuildupAvg,
				enemyStunDuration = action.info.enemyStunDuration,
				gloryPercentHeavyStun = action.gloryPercentHeavyStun,
				gloryPercentAttackHit = action.gloryPercentAttackHit,
				validation = actionValidation[action.index],
			})
		end
		local supported = {
			"per-skill DPS, hit damage, speed, cooldown, mana/life cost from PoB outputs",
			"action occupancy, cooldown, resource, Glory and trigger constraints checked against cited skill data, PoB outputs and caller timing inputs; per-action sources distinguish them",
			"resource spend and net life/mana regeneration from PoB outputs, clamped to maximum unreserved pools",
			"caller-supplied incoming hits mitigated through PoB CalcDefence.takenHitFromDamage when a damage type is supplied, then deducted from energy shield and life (untyped hits remain unmitigated approximations; PoB evade/block/deflect/dodge/suppression chances are reported as unsampled rollChances)",
		}
		if companionSummary then
			t_insert(supported, "Squire selected item set/equipment, socketed skills, companion level and PoB minion outputs including MinionRevivalSpeed are reported; AI scheduling and revive events remain caller timing")
		end
		if esRechargeEnabled then
			t_insert(supported, "linear energy shield recharge after PoB's EnergyShieldRechargeDelay using EnergyShieldRecharge output")
		end
		if next(averageGroups) ~= nil then
			assumptions[#assumptions + 1] = "One or more encounter skills use PoB Average Damage mode; per-second encounter DPS uses TotalDPS + TotalDotDPS instead of CombinedDPS (damage per use)."
			appendWarnings(warnings, (metricSemantics(build, "CombinedDPS", { group = build.mainSocketGroup })).warnings)
		end
		if not esRechargeEnabled then
			assumptions[#assumptions + 1] = "Energy shield recharge was not modeled because PoB exposed no active recharge output; energy shield only changes from supplied hits."
		else
			unsupported[#unsupported + 1] = "Energy shield recharge is a linear approximation from PoB recharge rate/delay; recharge interruptions and rate changes during the encounter are not simulated."
		end
		local extraUnsupported = { }
		if type(enemy) == "table" then
			for key in pairs(enemy) do
				if key ~= "settings" and key ~= "rarity" and key ~= "monsterPower" and not optionOf(key) then
					t_insert(extraUnsupported, "enemy field '" .. tostring(key) .. "' was not modeled")
				end
			end
		end
		if type(request.enemy) == "table" and next(request.enemy) ~= nil then
			assumptions[#assumptions + 1] = "Enemy state is represented only by supported Configuration settings; other enemy fields are not simulated."
		end
		if type(request.assumptions) == "table" then
			for key in pairs(request.assumptions) do
				if key ~= "incomingHits" and key ~= "enemyStunDuration" then
					t_insert(extraUnsupported, "caller assumption '" .. tostring(key) .. "' was recorded but not simulated")
				end
			end
		end
		if #hits > 0 then
			local mitigatedCount, unmitigatedCount = 0, 0
			for _, hit in ipairs(resolvedHits) do
				if hit.mitigated then mitigatedCount = mitigatedCount + 1 else unmitigatedCount = unmitigatedCount + 1 end
			end
			assumptions[#assumptions + 1] = ("Incoming hits: %d mitigated with PoB CalcDefence.takenHitFromDamage (damage type supplied) and %d deducted unmitigated against energy shield then life. PoB evade/block/deflect/dodge/suppression/avoidance probabilities are reported per hit as rollChances but are not sampled or applied (deterministic 100%% avoidance already embedded in takenHitFromDamage remains)."):format(
				mitigatedCount, unmitigatedCount)
		end
		for _, message in ipairs(extraUnsupported) do
			t_insert(unsupported, message)
		end
		if #actions == 0 then
			warnings[#warnings + 1] = "Encounter has no actions; the timeline is all zeros."
		end
		warnings[#warnings + 1] = "Top-level timeline/totals remain approximate; executableTimeline/executableTotals and timelineValidation.validated report the resolved execution separately."
		for _, text in ipairs(assumed) do
			t_insert(assumptions, text)
		end
		local encounterResult = {
			timeline = jsonArray(timeline),
			totals = {
				damage = totalDamage,
				duration = duration,
				averageDps = totalDamage / duration,
				manaSpent = totalManaSpent,
				lifeSpent = totalLifeSpent,
				energyShieldRecharged = totalEsRecharged,
				perSkill = perSkill,
				resourcesStart = resourcesStart,
				resourcesMax = resourcesMax,
				resourcesEnd = {
					life = resources.life,
					energyShield = resources.energyShield,
					mana = resources.mana,
				},
				resourceTotals = resourceTotals,
				regenPerSecond = regen,
				glory = timelineValidation.glory,
			},
			approximation = true,
			approximationLimits = jsonArray(approximationLimits),
			executableTimeline = jsonArray(execResult.timeline),
			executableTotals = executableTotals,
			executableActions = jsonArray(executableActions),
			failedActions = jsonArray(failedActions),
			triggerEvents = jsonArray(execResult.triggerEvents),
			incomingHits = jsonArray(copyPlain(resolvedHits)),
			heavyStun = heavyStunSummary,
			targets = jsonArray(targetSummary),
			glory = glorySummary,
			companion = companionSummary,
			execution = executionSummary,
			metricMetadata = metricSemantics(build, "TotalDPS", { group = build.mainSocketGroup }),
			supported = jsonArray(supported),
			unsupported = jsonArray(unsupported),
			validated = jsonArray(validated),
			assumed = jsonArray(assumed),
			violations = jsonArray(violations),
			timelineValidation = timelineValidation,
			mechanics = jsonArray(mechanics),
			evidence = jsonArray(evidence),
			assumptions = jsonArray(assumptions),
			warnings = jsonArray(warnings),
			actions = jsonArray(skillSummaries),
			scenario = scenario,
			coverage = {
				actionsRequested = #rawActions,
				actionsEvaluated = #actions,
				timeSamplesRequested = #times,
				timeSamplesEvaluated = evaluatedTimes,
				timelinePoints = #timeline,
				executableTimelinePoints = #(execResult.timeline or { }),
				executedActions = #executableActions - #failedActions,
				failedActions = #failedActions,
				complete = stopReason == nil,
			},
		}
		if stopReason then
			Work.Mark(encounterResult, stopReason, {
				actionsRequested = #rawActions,
				actionsEvaluated = #actions,
				timeSamplesRequested = #times,
				timeSamplesEvaluated = evaluatedTimes,
				timelinePoints = #timeline,
				complete = false,
			})
		end
		return encounterResult
	end)
	if settings.hasOverrides then
		t_insert(result.assumptions, "Request settings overrides were applied for the encounter calculation and restored afterwards.")
	end
	if scenario and scenario.active then
		t_insert(result.assumptions, "Resource outputs and per-skill DPS are weighted averages over the build's combat/uptime states (" .. tostring(scenario.states) .. " states).")
	end
	appendAssumptions(result.assumptions, settings.assumptions)
	appendWarnings(result.warnings, settings.warnings)
	return result
end

-- --- uncertainty -----------------------------------------------------------------------------------

local function normalizeUncertaintyInput(input, index)
	if type(input) ~= "table" then
		error("uncertainty input " .. tostring(index) .. " must be a table", 0)
	end
	local name = input.name or input.var or input.property
	if type(name) ~= "string" or name == "" then
		error("uncertainty input " .. tostring(index) .. " needs a name", 0)
	end
	local template = input.template or input.line
	if template ~= nil then
		assertValueTemplate(template, "uncertainty modifier template")
	end
	local desc = {
		name = name,
		raw = input,
		var = input.var,
		property = input.property or input.name,
		slot = input.slot,
		mod = input.mod,
		baseRaw = input.baseRaw,
		template = template,
	}
	local function normalizeDiscrete(values)
		local list, weights = { }, { }
		local weightSum = 0
		for i, entry in ipairs(values) do
			if type(entry) == "table" and (entry.value ~= nil) then
				list[i] = entry.value
				local weight = tonumber(entry.weight or entry.percent or entry.probability) or 1
				weights[i] = weight
				weightSum = weightSum + weight
			else
				list[i] = entry
				weights[i] = 1
				weightSum = weightSum + 1
			end
		end
		if #list == 0 then
			error("uncertainty input " .. name .. " has no values", 0)
		end
		if weightSum <= 0 then
			weightSum = #list
		end
		for i = 1, #weights do
			weights[i] = weights[i] / weightSum
		end
		desc.kind = "discrete"
		desc.values = list
		desc.weights = weights
		desc.count = #list
	end
	if type(input.values) == "table" then
		normalizeDiscrete(input.values)
	elseif type(input.range) == "table" then
		local min = tonumber(input.range.min or input.range[1])
		local max = tonumber(input.range.max or input.range[2])
		local step = tonumber(input.range.step or input.range[3])
		if not isFinite(min) or not isFinite(max) then
			error("uncertainty input " .. name .. " range needs numeric min and max", 0)
		end
		if min > max then
			min, max = max, min
		end
		if step and step > 0 then
			local list = { }
			local value = min
			while value <= max + 1e-9 and #list < 1000 do
				t_insert(list, value)
				value = value + step
			end
			normalizeDiscrete(list)
		else
			desc.kind = "uniform"
			desc.min, desc.max = min, max
		end
	elseif type(input.distribution) == "table" then
		local dist = input.distribution
		local kind = dist.type or "uniform"
		if kind == "uniform" then
			local min = tonumber(dist.min or dist.low or input.min)
			local max = tonumber(dist.max or dist.high or input.max)
			if not isFinite(min) or not isFinite(max) then
				error("uncertainty input " .. name .. " uniform distribution needs min and max", 0)
			end
			if min > max then
				min, max = max, min
			end
			desc.kind = "uniform"
			desc.min, desc.max = min, max
		elseif kind == "discrete" or type(dist.values) == "table" then
			normalizeDiscrete(dist.values or input.values)
		elseif kind == "constant" or kind == "fixed" then
			normalizeDiscrete({ dist.value })
		else
			error("unsupported uncertainty distribution '" .. tostring(kind) .. "' for " .. name, 0)
		end
	elseif type(input.distribution) == "string" then
		if input.distribution == "uniform" then
			local min = tonumber(input.min or (type(input.range) == "table" and input.range[1]))
			local max = tonumber(input.max or (type(input.range) == "table" and input.range[2]))
			if not isFinite(min) or not isFinite(max) then
				error("uncertainty input " .. name .. " uniform distribution needs min and max", 0)
			end
			desc.kind = "uniform"
			desc.min, desc.max = min, max
		else
			error("unsupported uncertainty distribution '" .. tostring(input.distribution) .. "' for " .. name, 0)
		end
	else
		error("uncertainty input " .. name .. " needs values, range or distribution", 0)
	end
	return desc
end

local function sampleDistributionAt(input, q)
	if input.kind == "uniform" then
		q = m_min(1, m_max(0, q))
		return input.min + (input.max - input.min) * q
	end
	local cumulative = 0
	for index, weight in ipairs(input.weights or { }) do
		cumulative = cumulative + weight
		if q <= cumulative + 1e-12 or index == #input.values then
			return input.values[index]
		end
	end
	return input.values[1]
end

local function uncertaintyScenarios(inputs, request)
	local allDiscrete = true
	local product = 1
	for _, input in ipairs(inputs) do
		if input.kind ~= "discrete" then
			allDiscrete = false
		else
			product = product * input.count
		end
	end
	if allDiscrete and product <= m_max(tonumber(request.samples) or 24, 32) and product <= 256 then
		local scenarios = { }
		local chosen = { }
		local function recurse(index, weight)
			if Work.Poll() then return end
			if index > #inputs then
				local values = { }
				for i, input in ipairs(inputs) do
					values[i] = chosen[i]
				end
				t_insert(scenarios, { values = values, weight = weight })
				return
			end
			local input = inputs[index]
			for valueIndex, value in ipairs(input.values) do
				if Work.Poll() then break end
				chosen[index] = value
				recurse(index + 1, weight * (input.weights[valueIndex] or (1 / input.count)))
			end
		end
		recurse(1, 1)
		return scenarios, "exact cartesian enumeration of supplied discrete values with caller weights"
	end

	local sampleCount = m_min(m_max(m_floor(tonumber(request.samples) or 24), 1), 128)
	local seed = tonumber(request.seed) or 1234567
	local function nextRandom()
		seed = (seed * 1103515245 + 12345) % 2147483648
		return seed / 2147483648
	end
	local scenarios = { }
	for sampleIndex = 1, sampleCount do
		if Work.Poll() then break end
		local values = { }
		for index, input in ipairs(inputs) do
			values[index] = sampleDistributionAt(input, nextRandom())
		end
		t_insert(scenarios, { values = values, weight = 1 / sampleCount })
	end
	return scenarios, "deterministic pseudo-random quantile sampling (LCG seed " .. tostring(tonumber(request.seed) or 1234567) .. ")"
end

local function scenarioChangesForInputs(build, inputs, values)
	local settings = { }
	local itemLines = { }
	for index, input in ipairs(inputs) do
		local value = values[index]
		if value == nil then
			error("uncertainty input '" .. tostring(input.name) .. "' has no value for this scenario", 0)
		end
		local var = input.var or (optionOf(input.name) and input.name or nil)
		if input.template then
			local slotName = input.slot
			if not slotName then
				local descOk, desc = pcall(describeProperty, build, {
					property = input.property or input.name,
					mod = input.mod,
					slot = input.slot,
					baseRaw = input.baseRaw,
					var = input.var,
				})
				if descOk and desc and desc.slot then
					slotName = desc.slot
				end
			end
			if not slotName then
				slotName = defaultSlotName(build, nil, nil)
			end
			itemLines[slotName] = itemLines[slotName] or { baseRaw = input.baseRaw, lines = { } }
			if input.baseRaw and not itemLines[slotName].baseRaw then
				itemLines[slotName].baseRaw = input.baseRaw
			end
			t_insert(itemLines[slotName].lines, renderTemplate(input.template, value))
		elseif var then
			local ok, checked = pcall(coerceSetting, var, value)
			if ok then
				settings[var] = checked
			else
				error(tostring(checked), 0)
			end
		else
			local desc
			local ok, described = pcall(describeProperty, build, {
				property = input.property or input.name,
				mod = input.mod,
				slot = input.slot,
				baseRaw = input.baseRaw,
				var = input.var,
			})
			if not ok or not described or described.kind ~= "item" then
				error("uncertainty input '" .. tostring(input.name) .. "' is not a supported configuration option or hypothetical item modifier", 0)
			end
			desc = described
			local slotName = input.slot or desc.slot
			if not slotName then
				slotName = defaultSlotName(build, nil, nil)
			end
			itemLines[slotName] = itemLines[slotName] or { baseRaw = input.baseRaw, lines = { } }
			if input.baseRaw and not itemLines[slotName].baseRaw then
				itemLines[slotName].baseRaw = input.baseRaw
			end
			local line = renderTemplate(desc.template, value)
			t_insert(itemLines[slotName].lines, line)
		end
	end
	local items = { }
	for slotName, entry in pairs(itemLines) do
		local base = entry.baseRaw
		if not base then
			local slot = build.itemsTab.slots[slotName]
			local current = slot and build.itemsTab.items[slot.selItemId]
			if current then
				base = current:BuildRaw()
			elseif isRingSlot(slotName) then
				base = syntheticRingRaw()
			else
				error("uncertainty item property for slot '" .. tostring(slotName) .. "' needs baseRaw or an equipped base item", 0)
			end
		end
		local raw = base .. "\n" .. table.concat(entry.lines, "\n")
		local item, why = parseItemRaw(raw)
		if not item then
			error("PoB can't read an uncertainty hypothetical item: " .. tostring(why), 0)
		end
		t_insert(items, { slot = slotName, raw = raw, item = item, lines = copyPlain(entry.lines) })
	end
	return { settings = settings, items = items, gems = { }, nodes = { }, removeNodes = { } }
end

local function mergeChanges(base, overlay)
	local merged = { settings = { }, items = { }, gems = { }, nodes = { }, removeNodes = { } }
	for var, value in pairs(base.settings or { }) do
		merged.settings[var] = value
	end
	for var, value in pairs(overlay.settings or { }) do
		merged.settings[var] = value
	end
	local itemList = { }
	for _, item in ipairs(base.items or { }) do
		t_insert(itemList, item)
	end
	for _, item in ipairs(overlay.items or { }) do
		t_insert(itemList, item)
	end
	merged.items = combineItemChanges(itemList)
	for _, gem in ipairs(base.gems or { }) do
		t_insert(merged.gems, gem)
	end
	for _, gem in ipairs(overlay.gems or { }) do
		t_insert(merged.gems, gem)
	end
	for id, value in pairs(base.nodes or { }) do
		merged.nodes[id] = value
	end
	for id, value in pairs(overlay.nodes or { }) do
		merged.nodes[id] = value
	end
	for id, value in pairs(base.removeNodes or { }) do
		merged.removeNodes[id] = value
	end
	for id, value in pairs(overlay.removeNodes or { }) do
		merged.removeNodes[id] = value
	end
	return merged
end

local function normalizeUncertaintyCandidate(build, entry, index, warnings)
	if type(entry) ~= "table" then
		error("uncertainty candidate " .. tostring(index) .. " must be a table", 0)
	end
	local changes = { settings = { }, items = { }, gems = { }, nodes = { }, removeNodes = { } }
	local function addOperation(op)
		if type(op) ~= "table" then
			return
		end
		local kind = op.kind or op.category
		if kind == "setting" or kind == "config" then
			if op.var and op.value ~= nil then
				changes.settings[op.var] = coerceSetting(op.var, op.value)
			end
		elseif kind == "item" or kind == "items" or kind == "crafting" then
			local item, why = resolveItemRef(build, op.item or op.raw or op)
			if item then
				local slot = op.slot or defaultSlotName(build, nil, item)
				t_insert(changes.items, { slot = slot, raw = op.raw or item:BuildRaw(), item = item })
			else
				warnings[#warnings + 1] = "candidate operation item skipped: " .. tostring(why)
			end
		elseif kind == "node" then
			local id = tonumber(op.nodeId or op.id)
			if id then
				changes.nodes[id] = true
			end
		elseif kind == "removeNode" then
			local id = tonumber(op.nodeId or op.id)
			if id then
				changes.removeNodes[id] = true
			end
		elseif kind == "gem" or kind == "gems" then
			local Gems = LoadModule("Ext/Engine/Gems")
			local gemId = type(op.gemId) == "string" and op.gemId or (type(op.id) == "string" and op.id) or nil
			local gemData = gemId and build.data.gems[gemId]
			if gemData then
				local ok, instance = pcall(Gems.Instance, build, gemData.id, op.level or "max")
				if ok and instance then
					t_insert(changes.gems, { group = tonumber(op.group) or build.mainSocketGroup or 1, slot = tonumber(op.slot) or 1, instance = instance })
				end
			end
		end
	end
	if type(entry.operations) == "table" then
		for _, op in ipairs(entry.operations) do
			addOperation(op)
		end
	end
	if type(entry.changes) == "table" then
		local raw = entry.changes
		if type(raw.settings) == "table" then
			for var, value in pairs(raw.settings) do
				changes.settings[var] = coerceSetting(var, value)
			end
		end
		for _, item in ipairs(raw.items or { }) do
			local resolved, why = resolveItemRef(build, item.item or item)
			if resolved then
				local slot = item.slot or defaultSlotName(build, nil, resolved)
				t_insert(changes.items, { slot = slot, raw = item.raw or resolved:BuildRaw(), item = resolved })
			else
				warnings[#warnings + 1] = "candidate change item skipped: " .. tostring(why)
			end
		end
		for _, gem in ipairs(raw.gems or { }) do
			addOperation({ kind = "gem", gemId = gem.gemId or gem.id, group = gem.group, slot = gem.slot, level = gem.level })
		end
		for _, id in ipairs(raw.nodes or { }) do
			local nodeId = tonumber(type(id) == "table" and (id.id or id.nodeId) or id)
			if nodeId then
				changes.nodes[nodeId] = true
			end
		end
	end
	if type(entry.settings) == "table" then
		for var, value in pairs(entry.settings) do
			changes.settings[var] = coerceSetting(var, value)
		end
	end
	if type(entry.items) == "table" then
		for _, item in ipairs(entry.items) do
			addOperation({ kind = "item", item = type(item) == "table" and (item.item or item.raw) or item, raw = type(item) == "table" and item.raw or nil, slot = type(item) == "table" and item.slot or nil })
		end
	end
	if entry.item ~= nil or entry.raw ~= nil then
		local item, why = resolveItemRef(build, entry.item or entry.raw)
		if item then
			local slot = entry.slot or defaultSlotName(build, nil, item)
			t_insert(changes.items, { slot = slot, raw = entry.raw or item:BuildRaw(), item = item })
		else
			warnings[#warnings + 1] = "candidate item skipped: " .. tostring(why)
		end
	end
	if type(entry.nodes) == "table" then
		for _, id in ipairs(entry.nodes) do
			local nodeId = tonumber(type(id) == "table" and (id.id or id.nodeId) or id)
			if nodeId then
				changes.nodes[nodeId] = true
			end
		end
	end
	if entry.property and entry.value ~= nil then
		local ok, desc = pcall(describeProperty, build, { property = entry.property, mod = entry.mod, slot = entry.slot, baseRaw = entry.baseRaw })
		if ok and desc and desc.kind == "item" then
			local slotName = entry.slot or defaultSlotName(build, nil, nil)
			local slot = build.itemsTab.slots[slotName]
			local current = slot and build.itemsTab.items[slot.selItemId]
			local base = entry.baseRaw or (current and current:BuildRaw()) or (isRingSlot(slotName) and syntheticRingRaw()) or nil
			if not base then
				warnings[#warnings + 1] = "candidate property item skipped: no base for slot '" .. tostring(slotName) .. "'"
			else
				local raw = base .. "\n" .. renderTemplate(desc.template, entry.value)
				local item, why = parseItemRaw(raw)
				if item then
					t_insert(changes.items, { slot = slotName, raw = raw, item = item })
				else
					warnings[#warnings + 1] = "candidate property item skipped: " .. tostring(why)
				end
			end
		end
	end
	return {
		id = tostring(entry.id or entry.name or ("candidate" .. index)),
		name = entry.name or entry.id or ("Candidate " .. index),
		changes = changes,
	}
end

local function operationsFromEngineOperations(commands)
	local ops = { }
	for index, command in ipairs(commands or { }) do
		if type(command) ~= "table" then
			error("engine operation " .. tostring(index) .. " must be a table", 0)
		end
		local cmd = command.cmd
		local meta = type(command.metadata) == "table" and command.metadata or { }
		local function common(kind)
			return {
				kind = kind,
				id = meta.id,
				inputKind = meta.inputKind,
				cost = command.cost,
				currency = command.currency,
				costKnown = meta.costKnown,
				priceKnown = meta.priceKnown,
				conditional = meta.conditional,
				source = command.source or meta.source,
				availability = meta.availability,
				provenance = meta.provenance,
			}
		end
		if cmd == "items.equip" then
			local op = common("items")
			op.raw = command.raw
			op.slot = command.slot
			t_insert(ops, op)
		elseif cmd == "tree.alloc" then
			local op = common("node")
			op.nodeId = tonumber(command.id)
			t_insert(ops, op)
		elseif cmd == "tree.dealloc" then
			local op = common("removeNode")
			op.nodeId = tonumber(command.id)
			t_insert(ops, op)
		elseif cmd == "config.set" then
			local op = common("setting")
			op.var = command.var
			op.value = command.value
			t_insert(ops, op)
		elseif cmd == "skills.setGem" then
			local op = common("gems")
			op.group = tonumber(command.group)
			op.slot = tonumber(command.slot)
			op.gemId = command.gemId
			op.level = command.level
			t_insert(ops, op)
		elseif cmd == "skills.gem" then
			local last = ops[#ops]
			if last and last.kind == "gems"
				and tonumber(last.group) == tonumber(command.group)
				and tonumber(last.slot) == tonumber(command.slot) then
				if command.quality ~= nil then last.quality = command.quality end
				if command.enabled ~= nil then last.enabled = command.enabled end
			else
				local op = common("gems")
				op.group = tonumber(command.group)
				op.slot = tonumber(command.slot)
				op.quality = command.quality
				op.enabled = command.enabled
				t_insert(ops, op)
			end
		else
			error("replay engine operation " .. tostring(index) .. " has unsupported cmd '" .. tostring(cmd) .. "'", 0)
		end
	end
	return ops
end

-- Replays a returned operation package without reconstructing item text or node paths. The
-- operations carry the exact item raw/ids, node ids and setting values used by the original search.
function Analysis.Replay(build, request)
	request = type(request) == "table" and request or { }
	local source = request
	if type(request.replay) == "table" then
		source = request.replay
	elseif type(request.package) == "table" then
		source = type(request.package.replay) == "table" and request.package.replay or request.package
	end
	local function execute()
		local operations = source.operations or request.operations
		if type(operations) ~= "table" then
			local engineCommands = source.engineOperations or request.engineOperations
			if type(engineCommands) == "table" then
				operations = operationsFromEngineOperations(engineCommands)
			end
		end
		if type(operations) ~= "table" then
			error("replay needs operations from a returned package (package.replay)", 0)
		end
		local changes = { settings = { }, items = { }, gems = { }, nodes = { }, removeNodes = { } }
		local costOps = { }
		local replayOps = { }
		local anyConditional = false
		local Gems = nil
		for index, op in ipairs(operations) do
			if type(op) ~= "table" then
				error("replay operation " .. tostring(index) .. " must be a table", 0)
			end
			local kind = op.kind or op.category
			if not kind then
				error("replay operation " .. tostring(index) .. " needs a kind", 0)
			end
			if kind == "setting" or kind == "config" then
				if not op.var then
					error("replay setting operation " .. tostring(index) .. " needs var", 0)
				end
				local coerced = coerceSetting(op.var, op.value)
				changes.settings[op.var] = coerced
				local replayOp = shallowCopy(op)
				replayOp.kind = kind
				replayOp.value = coerced
				t_insert(replayOps, replayOp)
				if isFinite(op.cost) or op.costKnown == false then
					t_insert(costOps, replayOp)
				end
			elseif kind == "items" or kind == "item" or kind == "crafting" then
				local item, why = resolveItemRef(build, op.raw or op.item or op)
				if not item then
					error("replay item operation " .. tostring(index) .. " cannot be read: " .. tostring(why), 0)
				end
				local slot = op.slot or defaultSlotName(build, nil, item)
				local raw = type(op.raw) == "string" and op.raw ~= "" and op.raw or item:BuildRaw()
				t_insert(changes.items, { slot = slot, raw = raw, item = item })
				local replayOp = shallowCopy(op)
				replayOp.kind = kind
				replayOp.slot = slot
				replayOp.raw = raw
				replayOp.item = item
				t_insert(replayOps, replayOp)
				t_insert(costOps, replayOp)
			elseif kind == "node" then
				local nodeId = tonumber(op.nodeId or op.id)
				if not nodeId or not build.spec.nodes[nodeId] then
					error("replay node operation " .. tostring(index) .. " has unknown nodeId " .. tostring(op.nodeId or op.id), 0)
				end
				changes.nodes[nodeId] = true
				local replayOp = shallowCopy(op)
				replayOp.kind = kind
				replayOp.nodeId = nodeId
				t_insert(replayOps, replayOp)
				if isFinite(op.cost) or op.costKnown == false then
					t_insert(costOps, replayOp)
				end
			elseif kind == "removeNode" then
				local nodeId = tonumber(op.nodeId or op.id)
				if not nodeId or not build.spec.nodes[nodeId] then
					error("replay removeNode operation " .. tostring(index) .. " has unknown nodeId " .. tostring(op.nodeId or op.id), 0)
				end
				changes.removeNodes[nodeId] = true
				local replayOp = shallowCopy(op)
				replayOp.kind = kind
				replayOp.nodeId = nodeId
				t_insert(replayOps, replayOp)
				if isFinite(op.cost) or op.costKnown == false then
					t_insert(costOps, replayOp)
				end
			elseif kind == "gem" or kind == "gems" then
				Gems = Gems or LoadModule("Ext/Engine/Gems")
				local gemData = op.gemId and build.data.gems[op.gemId]
				if not gemData then
					error("replay gem operation " .. tostring(index) .. " has unknown gemId " .. tostring(op.gemId), 0)
				end
				local ok, instance = pcall(Gems.Instance, build, gemData.id, op.level or "max")
				if not ok or not instance then
					error("replay gem operation " .. tostring(index) .. " failed: " .. tostring(instance), 0)
				end
				if op.quality ~= nil then
					instance.quality = tonumber(op.quality) or instance.quality
				end
				if op.enabled ~= nil then
					instance.enabled = op.enabled and true or false
				end
				local group = tonumber(op.group) or build.mainSocketGroup or 1
				local slot = tonumber(op.slot) or 1
				t_insert(changes.gems, { group = group, slot = slot, instance = instance })
				local replayOp = shallowCopy(op)
				replayOp.kind = kind
				replayOp.group = group
				replayOp.slot = slot
				replayOp.instance = instance
				if replayOp.level == nil then
					replayOp.level = instance.level
				end
				t_insert(replayOps, replayOp)
				t_insert(costOps, replayOp)
			elseif kind == "cost" then
				local replayOp = shallowCopy(op)
				replayOp.kind = kind
				t_insert(replayOps, replayOp)
				t_insert(costOps, replayOp)
			else
				error("replay operation " .. tostring(index) .. " has unsupported kind '" .. tostring(kind) .. "'", 0)
			end
			if op.conditional then
				anyConditional = true
			end
		end
		local objectives = source.objectives or request.objectives
		if type(objectives) == "string" then
			objectives = { objectives }
		end
		if type(objectives) ~= "table" or #objectives == 0 then
			objectives = { request.metric or request.stat or "CombinedDPS" }
		end
		local replayRequest = {
			budget = source.budget ~= nil and source.budget or request.budget,
			currency = source.budgetCurrency or source.currency or request.currency,
			currencyRates = source.currencyRates or request.currencyRates or request.conversionRates,
		}
		local budgetAmount, budgetCurrency, rates = normalizeBudget(replayRequest)
		local baseResult = evaluateChanges(build, { settings = { }, items = { }, gems = { }, nodes = { }, removeNodes = { } }, objectives)
		local okEval, result = pcall(evaluateChanges, build, changes, objectives)
		local evaluationError = nil
		if not okEval then
			local checked = analyzeLegalityRequirements(build, replayOps, baseResult.output)
			if checked.legality.status == "invalid" or checked.requirements.status == "invalid" then
				evaluationError = tostring(result)
				result = { metrics = { }, metricMetadata = { }, output = baseResult.output }
			else
				error(result, 0)
			end
		end
		local costInfo = packageCostInfo(costOps, budgetCurrency, rates)
		local costFields = affordabilityFields(costInfo, budgetAmount, budgetCurrency)
		local constraints = source.constraints or request.constraints
		local constraintReasons = { }
		local constraintSatisfied = nil
		local stateRows = nil
		local aggregation = constraintAggregationOf({ constraintAggregation = request.constraintAggregation, constraints = constraints })
		if not evaluationError and constraints then
			local averageReasons = constraintCheckOutput(build, baseResult.output, result.output, constraints)
			stateRows = constraintStateRows(build, baseResult.outputs, result.outputs, result.weights, constraints, objectives)
			constraintReasons = aggregateConstraintReasons(stateRows, aggregation, averageReasons)
			constraintSatisfied = #constraintReasons == 0
		end
		local analysis
		if evaluationError then
			local checked = analyzeLegalityRequirements(build, replayOps, baseResult.output)
			analysis = {
				legality = checked.legality,
				requirements = checked.requirements,
				lostStats = jsonArray({ }),
				lostCurrentStats = jsonArray({ }),
				gainedStats = jsonArray({ }),
				statChanges = jsonArray({ }),
			}
		else
			analysis = analyzePackage(build, replayOps, baseResult.output, result.output)
		end
		local engineOperations = buildEngineOperations(replayOps)
		local publicOps = { }
		for _, op in ipairs(replayOps) do
			local copy = shallowCopy(op)
			copy.item = nil
			copy.instance = nil
			t_insert(publicOps, copy)
		end
		return {
			metrics = result.metrics,
			metricMetadata = result.metricMetadata,
			cost = costFields.cost,
			costKnown = costFields.costKnown,
			costByCurrency = costFields.costByCurrency,
			currencies = costFields.currencies,
			budgetComparable = costFields.budgetComparable,
			costUnknown = costFields.costUnknown,
			costReason = costFields.costReason,
			affordability = costFields.affordability,
			affordabilityKnown = costFields.affordabilityKnown,
			budgetComparison = costFields.budgetComparison,
			conversions = costFields.conversions,
			costUnknownReasons = costFields.costUnknownReasons,
			unknownCostOperations = costFields.unknownCostOperations,
			budget = budgetAmount,
			budgetCurrency = budgetCurrency,
			withinBudget = costFields.withinBudget,
			conditional = (anyConditional or evaluationError ~= nil or (budgetAmount ~= nil and not (costInfo.priced and costInfo.comparable))) and true or nil,
			evaluationError = evaluationError,
			constraintReasons = jsonArray(constraintReasons),
			constraintSatisfied = constraintSatisfied,
			constraintAggregation = constraints and aggregation or nil,
			stateConstraints = stateRows,
			legality = analysis.legality,
			requirements = analysis.requirements,
			lostStats = analysis.lostStats,
			lostCurrentStats = analysis.lostCurrentStats,
			gainedStats = analysis.gainedStats,
			statChanges = analysis.statChanges,
			operations = jsonArray(copyPlain(publicOps)),
			engineOperations = jsonArray(copyPlain(engineOperations)),
			replayable = true,
		}
	end
	if source.settings ~= nil then
		local resolved = resolveSettings(build, source.settings)
		return withSettings(build, resolved, execute)
	end
	return execute()
end

local function summaryStats(values, weights)
	local entries = { }
	local count = 0
	for index, value in ipairs(values) do
		if isFinite(value) then
			count = count + 1
			entries[count] = {
				value = value,
				weight = (weights and tonumber(weights[index])) or 1,
			}
		end
	end
	t_sort(entries, function(a, b)
		if a.value ~= b.value then
			return a.value < b.value
		end
		return a.weight > b.weight
	end)
	if count == 0 then
		return { count = 0, weighted = weights ~= nil and true or false }
	end
	local totalWeight = 0
	for _, entry in ipairs(entries) do
		if entry.weight < 0 then
			entry.weight = 0
		end
		totalWeight = totalWeight + entry.weight
	end
	if totalWeight <= 0 then
		totalWeight = count
		for _, entry in ipairs(entries) do
			entry.weight = 1
		end
	end
	local sum = 0
	for _, entry in ipairs(entries) do
		sum = sum + entry.value * entry.weight
	end
	local function percentile(p)
		if count == 1 then
			return entries[1].value
		end
		local target = p * totalWeight
		if target <= 0 then
			return entries[1].value
		end
		local cumulative = 0
		for index, entry in ipairs(entries) do
			local nextCumulative = cumulative + entry.weight
			if nextCumulative >= target - 1e-12 or index == count then
				if index == 1 then
					return entry.value
				end
				local previous = entries[index - 1]
				local span = entry.weight
				local fraction = span > 0 and m_min(1, m_max(0, (target - cumulative) / span)) or 0
				return previous.value + (entry.value - previous.value) * fraction
			end
			cumulative = nextCumulative
		end
		return entries[count].value
	end
	return {
		count = count,
		weightSum = totalWeight,
		weighted = weights ~= nil and true or false,
		min = entries[1].value,
		max = entries[count].value,
		mean = sum / totalWeight,
		median = percentile(0.5),
		p10 = percentile(0.1),
		p90 = percentile(0.9),
	}
end

function Analysis.Uncertainty(build, request)
	request = type(request) == "table" and request or { }
	local warnings = { }
	if type(request.inputs) ~= "table" or #request.inputs == 0 then
		error("uncertainty needs 'inputs', a list of uncertain inputs", 0)
	end
	local inputs = { }
	for index, input in ipairs(request.inputs) do
		inputs[index] = normalizeUncertaintyInput(input, index)
	end
	local metric = request.metric or request.stat or "CombinedDPS"
	local metricInfo = metricSemantics(build, metric)
	appendWarnings(warnings, metricInfo.warnings)
	local candidatesRaw = request.candidates
	if (type(candidatesRaw) ~= "table" or #candidatesRaw == 0) and type(request.operations) == "table" then
		candidatesRaw = {
			{ id = "base", name = "Baseline", operations = { } },
			{ id = "candidate", name = "Candidate", operations = request.operations },
		}
	end
	local candidates = { }
	if type(candidatesRaw) == "table" and #candidatesRaw > 0 then
		for index, entry in ipairs(candidatesRaw) do
			candidates[index] = normalizeUncertaintyCandidate(build, entry, index, warnings)
		end
	else
		candidates[1] = { id = "base", name = "Baseline", changes = { settings = { }, items = { }, gems = { }, nodes = { }, removeNodes = { } } }
	end
	local requestSettings = resolveSettings(build, request.settings)
	local stopReason = nil
	return withSettings(build, requestSettings, function(profile, combatScenario)
		local scenarios, samplingMethod = uncertaintyScenarios(inputs, request)
		local rawScenarioWeights = { }
		local scenarioWeights = { }
		local totalScenarioWeight = 0
		for index, scenario in ipairs(scenarios) do
			local weight = tonumber(scenario.weight)
			if not isFinite(weight) or weight < 0 then
				weight = 1
			end
			rawScenarioWeights[index] = weight
			scenarioWeights[index] = weight
			totalScenarioWeight = totalScenarioWeight + weight
		end
		if totalScenarioWeight <= 0 then
			totalScenarioWeight = #scenarios
			for index = 1, #scenarios do
				scenarioWeights[index] = 1
			end
		end
		for index = 1, #scenarioWeights do
			scenarioWeights[index] = scenarioWeights[index] / totalScenarioWeight
		end
		local outcomes = { }
		local candidateValues = { }
		for index in ipairs(candidates) do
			candidateValues[index] = { }
		end
		for scenarioIndex, scenario in ipairs(scenarios) do
			stopReason = Work.Poll()
			if stopReason then break end
			local okScenario = true
			local scenarioChanges
			local inputMap = { }
			for index, input in ipairs(inputs) do
				inputMap[input.name] = scenario.values[index]
			end
			local row = {
				scenario = scenarioIndex,
				weight = scenarioWeights[scenarioIndex],
				suppliedWeight = rawScenarioWeights[scenarioIndex],
				inputs = inputMap,
				metric = metric,
				candidates = jsonArray({ }),
			}
			local ok, result = pcall(scenarioChangesForInputs, build, inputs, scenario.values)
			if ok then
				scenarioChanges = result
			else
				okScenario = false
				row.error = tostring(result)
			end
			if not okScenario then
				warnings[#warnings + 1] = "scenario " .. tostring(scenarioIndex) .. " failed: " .. tostring(row.error)
			else
				for candidateIndex, candidate in ipairs(candidates) do
					stopReason = Work.Poll()
					if stopReason then break end
					local merged = mergeChanges(candidate.changes, scenarioChanges)
					local okEval, evalResult = pcall(evaluateChanges, build, merged, { metric })
					if okEval and evalResult then
						local value = evalResult.metrics[metric] or 0
						candidateValues[candidateIndex][scenarioIndex] = value
						t_insert(row.candidates, {
							id = candidate.id,
							name = candidate.name,
							value = value,
						})
					else
						warnings[#warnings + 1] = "candidate " .. candidate.id .. " failed in scenario " .. tostring(scenarioIndex) .. ": " .. tostring(evalResult)
						t_insert(row.candidates, { id = candidate.id, name = candidate.name, error = tostring(evalResult) })
					end
				end
				if #candidates > 0 and #row.candidates > 0 then
					row.value = row.candidates[1].value
				end
			end
			t_insert(outcomes, row)
		end
		local distributions = { }
		for index, candidate in ipairs(candidates) do
			local values = { }
			for scenarioIndex = 1, #scenarios do
				values[scenarioIndex] = candidateValues[index][scenarioIndex]
			end
			local stats = summaryStats(values, scenarioWeights)
			t_insert(distributions, {
				id = candidate.id,
				name = candidate.name,
				metric = metric,
				weighted = true,
				count = stats.count,
				weightSum = stats.weightSum,
				min = stats.min,
				max = stats.max,
				mean = stats.mean,
				median = stats.median,
				p10 = stats.p10,
				p90 = stats.p90,
				values = jsonArray(values),
				scenarioWeights = jsonArray(scenarioWeights),
			})
		end
		local function describeValues(list)
			if #list == 0 then
				return nil
			end
			local allNumbers = true
			for _, value in ipairs(list) do
				if type(value) ~= "number" then
					allNumbers = false
					break
				end
			end
			if allNumbers then
				local low, high = list[1], list[1]
				for _, value in ipairs(list) do
					if value < low then low = value end
					if value > high then high = value end
				end
				return tostring(low) .. ".." .. tostring(high)
			end
			local counts, keys = { }, { }
			for _, value in ipairs(list) do
				local key = tostring(value)
				if counts[key] == nil then
					counts[key] = 0
					t_insert(keys, key)
				end
				counts[key] = counts[key] + 1
			end
			t_sort(keys)
			local parts = { }
			for _, key in ipairs(keys) do
				t_insert(parts, key .. " (" .. tostring(counts[key]) .. ")")
			end
			return table.concat(parts, ", ")
		end
		local function conditionText(aId, bId, aValues, bValues)
			local parts = { }
			for index, input in ipairs(inputs) do
				local winA, winB = { }, { }
				for scenarioIndex, scenario in ipairs(scenarios) do
					local av = aValues[scenarioIndex]
					local bv = bValues[scenarioIndex]
					if av and bv then
						if av > bv + 1e-9 then
							t_insert(winA, scenario.values[index])
						elseif bv > av + 1e-9 then
							t_insert(winB, scenario.values[index])
						end
					end
				end
				local aDesc = describeValues(winA)
				local bDesc = describeValues(winB)
				if aDesc and bDesc then
					t_insert(parts, ("%s: %s wins on %s, %s wins on %s"):format(
						input.name, tostring(aId), aDesc, tostring(bId), bDesc))
				end
			end
			return table.concat(parts, "; ")
		end
		local crossovers = { }
		if #scenarios <= 256 then
			for first = 1, #candidates do
				if stopReason then break end
				for second = first + 1, #candidates do
					stopReason = Work.Poll()
					if stopReason then break end
					local aValues, bValues = candidateValues[first], candidateValues[second]
					local aWins, bWins, ties = 0, 0, 0
					local aWeight, bWeight, tieWeight, comparableWeight = 0, 0, 0, 0
					for scenarioIndex = 1, #scenarios do
						local av, bv = aValues[scenarioIndex], bValues[scenarioIndex]
						if av and bv then
							local weight = scenarioWeights[scenarioIndex] or 1
							comparableWeight = comparableWeight + weight
							if av > bv + 1e-9 then
								aWins = aWins + 1
								aWeight = aWeight + weight
							elseif bv > av + 1e-9 then
								bWins = bWins + 1
								bWeight = bWeight + weight
							else
								ties = ties + 1
								tieWeight = tieWeight + weight
							end
						end
					end
					if aWins > 0 and bWins > 0 then
						local a, b = candidates[first].id, candidates[second].id
						local text = conditionText(a, b, aValues, bValues)
						local denominator = comparableWeight > 0 and comparableWeight or 1
						t_insert(crossovers, {
							kind = "candidate_crossover",
							between = jsonArray({ a, b }),
							condition = text ~= "" and text or ("observed " .. tostring(aWins) .. " scenarios where " .. a .. " wins and " .. tostring(bWins) .. " where " .. b .. " wins"),
							observed = { [a] = aWins, [b] = bWins, ties = ties },
							weightedObserved = { [a] = aWeight, [b] = bWeight, ties = tieWeight, total = comparableWeight },
							probability = { [a] = aWeight / denominator, [b] = bWeight / denominator, ties = tieWeight / denominator },
						})
					end
				end
			end
			local threshold = tonumber(request.threshold or request.metricThreshold)
			if threshold then
				for candidateIndex, candidate in ipairs(candidates) do
					local above, below = { }, { }
					local aboveWeight, belowWeight = 0, 0
					for scenarioIndex = 1, #scenarios do
						local value = candidateValues[candidateIndex][scenarioIndex]
						if value then
							local weight = scenarioWeights[scenarioIndex] or 1
							if value >= threshold then
								t_insert(above, scenarioIndex)
								aboveWeight = aboveWeight + weight
							else
								t_insert(below, scenarioIndex)
								belowWeight = belowWeight + weight
							end
						end
					end
					if #above > 0 and #below > 0 then
						local parts = { }
						for index, input in ipairs(inputs) do
							local aboveValues, belowValues = { }, { }
							for _, scenarioIndex in ipairs(above) do
								t_insert(aboveValues, scenarios[scenarioIndex].values[index])
							end
							for _, scenarioIndex in ipairs(below) do
								t_insert(belowValues, scenarios[scenarioIndex].values[index])
							end
							local aDesc = describeValues(aboveValues)
							local bDesc = describeValues(belowValues)
							if aDesc and bDesc then
								t_insert(parts, ("%s >= %s observed %s, opposite side observed %s"):format(
									input.name, tostring(threshold), aDesc, bDesc))
							end
						end
						local denominator = aboveWeight + belowWeight
						t_insert(crossovers, {
							kind = "metric_threshold",
							candidate = candidate.id,
							threshold = threshold,
							direction = "at_least",
							condition = table.concat(parts, "; "),
							observed = { above = #above, below = #below },
							weightedObserved = { above = aboveWeight, below = belowWeight, total = denominator },
							probability = { above = denominator > 0 and aboveWeight / denominator or nil, below = denominator > 0 and belowWeight / denominator or nil },
						})
					end
				end
			end
		end
		local assumptions = {
			"Each scenario is a separate PoB recalculation with the scenario's Configuration option values or hypothetical item modifier lines; no game-rule probabilities are invented.",
			"Outcome distributions and crossover statements describe only the supplied inputs.",
			"Independent numeric range/distribution inputs are sampled pseudo-randomly with a recorded seed.",
			"Scenario weights from caller-supplied discrete weights or uniform sampling are normalized over supplied scenarios for weighted means/percentiles and crossover probabilities.",
		}
		if type(request.candidates) ~= "table" or #request.candidates == 0 then
			assumptions[#assumptions + 1] = "No candidates were supplied; the baseline build is the only evaluated candidate."
		end
		if combatScenario and combatScenario.active then
			assumptions[#assumptions + 1] = "Each scenario value is a weighted average over the build's combat/uptime states (" .. tostring(combatScenario.states) .. " states)."
		end
		appendAssumptions(assumptions, requestSettings.assumptions)
		appendWarnings(warnings, requestSettings.warnings)
		local method = "exact PoB recalculation per scenario; " .. samplingMethod .. "; weighted statistics and crossover probabilities use scenario weights"
		local uncertaintyResult = {
			metric = metric,
			metricMetadata = metricInfo,
			outcomes = jsonArray(outcomes),
			distributions = jsonArray(distributions),
			crossoverConditions = jsonArray(crossovers),
			scenarioWeights = jsonArray(scenarioWeights),
			method = method,
			hypothetical = true,
			assumptions = jsonArray(assumptions),
			warnings = jsonArray(warnings),
			scenario = combatScenario,
		}
		if stopReason then
			Work.Mark(uncertaintyResult, stopReason, {
				scenariosRequested = #scenarios,
				scenariosEvaluated = #outcomes,
				candidates = #candidates,
			})
		end
		return uncertaintyResult
	end)
end

return Analysis
