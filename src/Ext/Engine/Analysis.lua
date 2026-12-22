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

local function resolveItemRef(build, ref)
	if type(ref) == "string" then
		return parseItemRaw(ref)
	end
	if type(ref) ~= "table" then
		return nil, "item reference is missing"
	end
	if type(ref.raw) == "string" then
		return parseItemRaw(ref.raw)
	end
	if ref.id ~= nil then
		local item = build.itemsTab.items[tonumber(ref.id)]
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
	return nil, "name an item with raw, id or db/name"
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
			local output = averageCalcOutput(build, profile, override)
			if not output then
				error("PoB couldn't calculate this change package", 0)
			end
			local metrics = { }
			local metricMetadata = { }
			for _, objective in ipairs(objectives) do
				metrics[objective] = statValue(output, objective)
				metricMetadata[objective] = metricSemantics(build, objective, { group = override.mainSocketGroup })
			end
			return { metrics = metrics, output = output, metricMetadata = metricMetadata, scenario = scenario }
		end)
	end)
end

-- --- bounded search --------------------------------------------------------------------------------

local function priceInfo(request, keys)
	local prices = request and request.prices
	if type(prices) ~= "table" then
		return nil, nil
	end
	for _, key in ipairs(keys or { }) do
		if key ~= nil then
			local value = prices[key]
			if value == nil then
				value = prices[tostring(key)]
			end
			if type(value) == "table" then
				local amount = tonumber(value.amount or value.price or value.value)
				if amount then
					return amount, value.currency
				end
			elseif tonumber(value) then
				return tonumber(value), nil
			end
		end
	end
	return nil, nil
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

	-- items
	if type(candidates.items) == "table" then
		for index, rawEntry in ipairs(candidates.items) do
			local entry = rawEntry
			if type(entry) == "string" then
				entry = { raw = entry }
			end
			if type(entry) == "table" then
				local item, why = resolveItemRef(build, entry.item and entry.item or entry)
				if item then
					local slot = entry.slot
					if not slot then
						local ok, primary = pcall(function()
							return item:GetPrimarySlot()
						end)
						slot = (ok and primary and build.itemsTab.slots[primary]) and primary or defaultSlotName(build, nil, item)
					end
					local raw = entry.raw or item:BuildRaw()
					local key = entry.key or entry.id or entry.name or item.name or ("item " .. index)
					local cost, currency = tonumber(entry.cost), entry.currency
					if cost == nil then
						cost, currency = priceInfo(pricesRequest, { key, entry.name, item.name, item.baseName, entry.id and ("id:" .. tostring(entry.id)) or nil, slot })
					end
					add("items", {
						kind = "items",
						id = tostring(key),
						name = item.name or entry.name or ("item " .. index),
						slot = slot,
						raw = raw,
						item = item,
						cost = cost,
						currency = currency,
						conditional = entry.conditional,
						notes = entry.notes,
					})
				else
					warnings[#warnings + 1] = "items candidate " .. tostring(index) .. " skipped: " .. tostring(why)
				end
			end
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
	if type(candidates.crafting) == "table" then
		local list = type(candidates.crafting.outcomes) == "table" and candidates.crafting.outcomes or candidates.crafting
		for index, rawEntry in ipairs(list) do
			local entry = rawEntry
			if type(entry) == "string" then
				entry = { raw = entry }
			end
			if type(entry) == "table" then
				local item, why = resolveItemRef(build, entry.item or entry.result or entry.outcome or entry)
				if item then
					local slot = entry.slot
					if not slot then
						local ok, primary = pcall(function()
							return item:GetPrimarySlot()
						end)
						slot = (ok and primary and build.itemsTab.slots[primary]) and primary or defaultSlotName(build, nil, item)
					end
					local key = entry.key or entry.id or entry.name or ("crafting " .. index)
					local cost, currency = tonumber(entry.cost), entry.currency
					if cost == nil then
						cost, currency = priceInfo(pricesRequest, { key, entry.name, item.name, slot })
					end
					add("crafting", {
						kind = "crafting",
						id = tostring(key),
						name = entry.name or item.name or ("crafting outcome " .. index),
						slot = slot,
						raw = entry.raw or item:BuildRaw(),
						item = item,
						cost = cost,
						currency = currency,
						conditional = true,
						probability = entry.probability,
						notes = entry.notes,
					})
				else
					warnings[#warnings + 1] = "crafting candidate " .. tostring(index) .. " skipped: " .. tostring(why)
				end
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
	local raw = request.budget
	local amount, currency
	if raw ~= nil then
		if type(raw) == "table" then
			amount = tonumber(raw.amount ~= nil and raw.amount or raw.value)
			currency = raw.currency or request.currency
		else
			amount = tonumber(raw)
			currency = request.currency
		end
		if not isFinite(amount) or amount < 0 then
			error("search 'budget' must be a non-negative number (or { amount, currency })", 0)
		end
	else
		currency = request.currency
	end
	local rates = { }
	local source = request.currencyRates or request.conversionRates
	if type(source) == "table" then
		for from, entry in pairs(source) do
			if type(entry) == "table" then
				rates[tostring(from)] = {
					rate = tonumber(entry.rate or entry.value),
					to = entry.currency or entry.to or currency,
				}
			elseif tonumber(entry) then
				rates[tostring(from)] = { rate = tonumber(entry), to = currency }
			end
		end
	end
	-- Allow explicit pair keys like ["chaos:exalted"] = 0.5 as well.
	if type(source) == "table" then
		for key, entry in pairs(source) do
			local from, to = tostring(key):match("^([^:]+):(.+)$")
			if from and to and tonumber(entry) then
				rates[from] = rates[from] or { rate = tonumber(entry), to = to }
			end
		end
	end
	return amount, currency and tostring(currency) or nil, rates
end

local function packageCostInfo(selected, budgetCurrency, rates)
	local byCurrency = { }
	local priced = true
	for _, op in ipairs(selected) do
		if isFinite(op.cost) then
			local key = op.currency ~= nil and tostring(op.currency) or "unspecified"
			byCurrency[key] = (byCurrency[key] or 0) + op.cost
		elseif op.kind ~= "node" and op.kind ~= "removeNode" and op.kind ~= "setting" then
			priced = false
		end
	end
	local keys = { }
	for key in pairs(byCurrency) do
		t_insert(keys, key)
	end
	t_sort(keys)
	local comparable = false
	local total
	if priced then
		if #keys == 0 then
			comparable = true
			total = 0
		elseif #keys == 1 and (keys[1] == "unspecified" or budgetCurrency == nil or keys[1] == budgetCurrency) then
			comparable = true
			total = byCurrency[keys[1]]
		elseif budgetCurrency then
			comparable = true
			total = 0
			for _, key in ipairs(keys) do
				local amount = byCurrency[key]
				if key == "unspecified" or key == budgetCurrency then
					total = total + amount
				else
					local rate = rates[key]
					if rate and isFinite(rate.rate) and (rate.to == nil or rate.to == budgetCurrency) then
						total = total + amount * rate.rate
					else
						comparable = false
						break
					end
				end
			end
		elseif #keys == 1 then
			local rate = rates[keys[1]]
			if rate and isFinite(rate.rate) and rate.to == nil then
				comparable = true
				total = byCurrency[keys[1]] * rate.rate
			end
		end
	end
	return {
		priced = priced,
		comparable = comparable,
		total = comparable and priced and total or nil,
		byCurrency = byCurrency,
		currencies = keys,
	}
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
		minStr = true, minDex = true, minInt = true, minLife = true, minBlock = true,
		minMana = true, minManaUnreserved = true, minEnergyShield = true, minTotalEHP = true,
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
		{ key = "minMana", stats = { "Mana" } },
		{ key = "minManaUnreserved", stats = { "ManaUnreserved", "Mana" } },
		{ key = "minEnergyShield", stats = { "EnergyShield" } },
		{ key = "minTotalEHP", stats = { "TotalEHP" } },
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
	return reasons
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
	local function packageFrom(selected, result, costInfo, conditional)
		local metrics = result.metrics
		local deltas = { }
		local tradeoffs = { }
		for _, objective in ipairs(objectives) do
			local delta = (metrics[objective] or 0) - (baseMetrics[objective] or 0)
			deltas[objective] = delta
			if delta < 0 and m_abs(delta) > 1e-9 * m_max(1, m_abs(baseMetrics[objective] or 0)) then
				t_insert(tradeoffs, { objective = objective, delta = delta, loss = true, label = labels[objective] })
			end
		end
		local operations = { }
		for index, op in ipairs(selected) do
			operations[index] = operationSummary(op, build)
		end
		local withinBudget = nil
		if budget ~= nil and costInfo.priced and costInfo.comparable then
			withinBudget = costInfo.total <= budget
		end
		local budgetConditional = budget ~= nil and not (costInfo.priced and costInfo.comparable)
		local constraintReasons = constraintRequest and constraintCheckOutput(build, baseResult.output, result.output, constraintRequest) or { }
		local constraintSatisfied = nil
		if constraintRequest then
			constraintSatisfied = #constraintReasons == 0
		end
		local package = {
			id = nil,
			operations = jsonArray(operations),
			metrics = metrics,
			deltas = deltas,
			cost = costInfo.total,
			costKnown = costInfo.priced,
			costByCurrency = costInfo.byCurrency,
			currencies = jsonArray(costInfo.currencies),
			budgetComparable = costInfo.comparable,
			conditional = (conditional or budgetConditional) and true or nil,
			tradeoffs = jsonArray(tradeoffs),
			withinBudget = withinBudget,
			constraintReasons = jsonArray(constraintReasons),
			constraintSatisfied = constraintSatisfied,
			replay = {
				operations = jsonArray(copyPlain(operations)),
				objectives = jsonArray(copyPlain(objectives)),
				budget = budget,
				budgetCurrency = budgetCurrency,
				currencyRates = copyPlain(currencyRates),
				constraints = constraintRequest and copyPlain(constraintRequest) or nil,
			},
		}
		return package
	end
	local basePackage = packageFrom({ }, baseResult, { priced = true, comparable = true, total = 0, byCurrency = { }, currencies = { } }, false)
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
			warnings[#warnings + 1] = "a candidate package could not be calculated: " .. tostring(result)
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
	}
	cache[groupIndex] = info
	return info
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
			"src/Ext/Engine/Knowledge.lua records heavy stun as approximated: PoB calculates stun/ailment thresholds and EnemyStunDuration but does not simulate sustained heavy-stun frequency in an encounter.",
			"src/Data/Skills/act_str.lua: Anchor Drop description triggers after Heavy Stunning a Rare or Unique enemy; Hammer of the Gods generates Glory by Heavy Stunning enemies and generates 100% of Monster Power as Glory per Heavy Stun.",
			"src/Data/Skills/other.lua: Liberator's Chariot builds Glory by Attacking and causes significant Stun buildup.",
		},
		missingEvidence = {
			"Heavy stun buildup accumulation/decay per enemy and the actual timing of heavy stun events are not simulated; caller-supplied heavyStun/trigger events are assumptions.",
			"Monster Power to Glory conversion is not exposed in the evaluated PoB output, so automatic Glory generation from heavy stun is not validated.",
		},
		notes = "Caller-supplied heavyStun=true events can gate dependent mechanics, but they are marked assumed rather than proven from combat simulation.",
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
			"Presence of a Rare or Unique heavy-stun target and trigger ordering are not simulated; caller must supply the triggering heavy-stun event.",
			"Crush application duration/effect and slam targeting are not simulated.",
		},
		notes = "Cooldown, fall delay and trigger dependency are validated from generated data; the triggering heavy stun is caller-supplied.",
	},
	glory = {
		id = "glory",
		name = "Glory",
		sources = {
			{ path = "src/Data/Skills/act_str.lua", role = "Hammer of the Gods Glory requirement/generation constants" },
			{ path = "src/Data/Skills/other.lua", role = "Liberator's Chariot Glory requirement/generation constants" },
			{ path = "src/Data/StatDescriptions/skill_stat_descriptions.lua", role = "Glory requirement and generation stat descriptions" },
		},
		evidence = {
			"src/Data/Skills/act_str.lua: HammerOfTheGodsPlayer statSet constant active_skill_requires_X_glory = 20 and active_skill_generates_mp_%_glory_per_heavy_stun = 100.",
			"src/Data/Skills/other.lua: MountedChargePlayer (Liberator's Chariot) statSets have active_skill_requires_X_glory = 100 and active_skill_generates_mp_%_glory_per_attack_hit = 100.",
			"src/Data/StatDescriptions/skill_stat_descriptions.lua includes 'Requires {0} Glory to use' and skill Glory generation descriptions.",
		},
		missingEvidence = {
			"Monster Power-based Glory accrual and the full Game Glory pool/cap are not established by the evaluated PoB output; initial Glory and any explicit gloryGained values are caller-supplied assumptions.",
		},
		notes = "Glory requirements from skill data are validated against caller-supplied starting Glory and explicit gains; automatic accrual is not invented.",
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
		},
		missingEvidence = {
			"Monster Power-to-Glory accrual and a complete timed heavy-stun rotation are not simulated.",
			"Moving-cast occupancy nuance and dual-wield/target positioning are not separately modeled beyond caller timing and PoB outputs.",
		},
		notes = "Fall delay and Glory requirement come from generated data; action start is caller-supplied and impact is delayed by the cited fall time.",
	},
	chariot = {
		id = "chariot",
		name = "Liberator's Chariot",
		sources = {
			{ path = "src/Data/Skills/other.lua", role = "MountedChargePlayer generated skill data" },
			{ path = "src/Data/Gems.lua", role = "Liberator's Chariot gem metadata" },
		},
		evidence = {
			"src/Data/Skills/other.lua: MountedChargePlayer description builds Glory by Attacking and channels at maximum Glory; speed is affected by movement speed instead of Attack speed; constantStats include base_minimum_channel_time_ms = 500, channel_skill_start_animation_duration_override_ms = 500, active_skill_requires_X_glory = 100, active_skill_generates_mp_%_glory_per_attack_hit = 100, active_skill_hit_damage_stun_multiplier_+%_final = 400 and mounted_charge_movement_speed_+% = 30.",
			"src/Data/Skills/other.lua: MountedChargePlayer levels have attackTime = 500 and cost ManaPerMinute = 432; skillTypes include Channel, Travel, Banner and CanGainGlory.",
		},
		missingEvidence = {
			"Charge distance/collision, obstacle explosion, banner aura placement and travel time from movement speed are not simulated; callers supply action timings.",
			"Monster Power-to-Glory accrual is not validated from PoB output; caller supplies starting Glory or explicit gains.",
		},
		notes = "Minimum channel time, start animation, mana-per-minute cost and Glory requirement are cited; caller occupancy below the minimum channel time is rejected.",
	},
	squire = {
		id = "squire",
		name = "Summon Squire",
		sources = {
			{ path = "src/Data/Skills/other.lua", role = "SquireCompanionPlayer generated skill data" },
			{ path = "src/Data/Gems.lua", role = "Summon Squire gem and support metadata" },
			{ path = "src/Ext/Fixes/Squire.lua", role = "fork companion item set/socketed skill hooks" },
		},
		evidence = {
			"src/Data/Skills/other.lua: SquireCompanionPlayer description says Summon Squire summons a Reviving Companion whose equipment is set in the Skills Panel and which uses socketed Skills; statSet constants include mercenary_companion_attributes_per_socketed_gem_of_attribute = 25 and dynamic_minion_skills_used_in_8_seconds_damage_+%_final = 20.",
			"src/Data/Skills/other.lua: SquireCompanionSupport requires Melee/Warcry/Mark and excludes InbuiltTrigger/SummonsTotem; src/Ext/Fixes/Squire.lua hooks companion item sets and socketed skills into PoB calculations.",
			"src/Ext/Engine/Knowledge.lua reports the Squire companion as supported via fork fixes and dependent on character API importing companion items separately.",
		},
		missingEvidence = {
			"Companion AI action timing, revive events, companion equipment stat derivation and automatic scheduling of socketed Squire skills are not simulated in the encounter timeline.",
		},
		notes = "When a Squire skill/group is present its PoB minion output can be referenced like any skill group, but companion actions are not invented automatically.",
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
		evidence = { },
	}
	if not group then
		return info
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
					if levelTable.cost and tonumber(levelTable.cost.ManaPerMinute) then
						info.manaPerMinute = tonumber(levelTable.cost.ManaPerMinute)
					end
				end
				if effect.castTime and tonumber(effect.castTime) then
					info.castTimeSeconds = tonumber(effect.castTime)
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
							elseif (key == "active_skill_generates_mp_%_glory_per_heavy_stun" or key == "active_skill_generates_mp_%_glory_per_attack_hit") and value then
								addMechanic("glory")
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
		"stun, crowd control, damage-over-time ramp on enemies, buff/debuff stacking across actions and boss phase changes are not simulated",
		"incoming hit mitigation is not derived from PoB defences; supplied hit amounts are deducted as approximations",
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
		local resourcesStart = {
			life = tonumber(resourceOutput.LifeUnreserved) or tonumber(resourceOutput.Life) or 0,
			energyShield = tonumber(resourceOutput.EnergyShield) or 0,
			mana = tonumber(resourceOutput.ManaUnreserved) or tonumber(resourceOutput.Mana) or 0,
		}
		local resourcesMax = {
			life = resourcesStart.life,
			energyShield = resourcesStart.energyShield,
			mana = resourcesStart.mana,
		}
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
		local callerResources = type(request.resources) == "table" and request.resources or { }
		local startingGlory = tonumber(request.initialGlory or request.glory or callerResources.glory) or 0
		local maxGlory = tonumber(request.maxGlory or callerResources.maxGlory)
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
			local action = {
				index = index,
				group = groupIndex,
				info = info,
				mechanics = mechanics,
				name = raw.name or raw.skill or ("skill " .. tostring(groupIndex)),
				at = at,
				stop = stop,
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
		local function rampFactor(action, t)
			local activeStart = action.damageStart or action.at
			if t < activeStart or t > action.stop or action.stop <= activeStart then
				return 0
			end
			if not action.rampSeconds or action.rampSeconds <= 0 then
				return 1
			end
			local progress = m_min(1, m_max(0, (t - activeStart) / action.rampSeconds))
			return action.rampFrom + (action.rampTo - action.rampFrom) * progress
		end
		local function rateFactor(action)
			local factor = 1
			local cooldown = action.explicitCooldown or action.cooldownSeconds
			if cooldown and cooldown > 0 then
				local rate = action.info.hitSpeed
				if rate and rate > 0 then
					factor = m_min(1, (1 / cooldown) / rate)
				end
			end
			return factor
		end
		local function actionDpsAt(action, t)
			local activeStart = action.damageStart or action.at
			if action.ignored or t < activeStart or t > action.stop then
				return 0
			end
			local factor = rampFactor(action, t)
			if factor <= 0 then
				return 0
			end
			local base
			if action.hits then
				local window = m_max(1e-9, action.stop - activeStart)
				base = (action.hits * action.info.hitDamage * action.hitMultiplier) / window
			else
				base = action.info.dps
			end
			return base * action.multiplier * factor * rateFactor(action)
		end
		local function actionCostRate(action, t)
			local activeStart = action.damageStart or action.at
			if action.ignored or t < activeStart or t > action.stop then
				return 0, 0
			end
			local factor = rampFactor(action, t)
			if factor <= 0 then
				return 0, 0
			end
			local cooldownFactor = rateFactor(action)
			local manaRate, lifeRate
			if action.hits then
				local window = m_max(1e-9, action.stop - activeStart)
				manaRate = action.hits * action.info.manaCost * action.hitMultiplier / window
				lifeRate = action.hits * action.info.lifeCost * action.hitMultiplier / window
			else
				manaRate = action.info.manaPerSecond
				lifeRate = action.info.lifePerSecond
			end
			return manaRate * action.multiplier * factor * cooldownFactor,
				lifeRate * action.multiplier * factor * cooldownFactor
		end
		-- Merge incoming hits at their times (sorted)
		local hits = { }
		if type(hitList) == "table" then
			for _, hit in ipairs(hitList) do
				if type(hit) == "table" and isFinite(tonumber(hit.amount)) then
					t_insert(hits, { at = tonumber(hit.at) or 0, amount = tonumber(hit.amount) })
				end
			end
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
			local entry = {
				action = action and action.index or nil,
				kind = kind,
				message = message,
				details = details or { },
			}
			t_insert(violations, entry)
			if action and actionValidation[action.index] then
				t_insert(actionValidation[action.index].violations, entry)
				if kind == "occupancy_overlap" or kind == "occupancy_below_minimum_channel" then
					actionValidation[action.index].occupancy = "violation"
				elseif kind == "cooldown_spacing" or kind == "cooldown_uses" then
					actionValidation[action.index].cooldown = "violation"
				elseif kind == "insufficient_mana" or kind == "insufficient_life" or kind == "resource_shortfall" then
					actionValidation[action.index].resources = "violation"
				elseif kind == "insufficient_glory" then
					actionValidation[action.index].glory = "violation"
				elseif kind == "missing_heavy_stun_trigger" then
					actionValidation[action.index].dependent = "violation"
				end
			end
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
			if a.mechanics and a.mechanics.minChannelSeconds and a.occupancy then
				if a.occupancy + 1e-9 < a.mechanics.minChannelSeconds then
					addViolation(a, "occupancy_below_minimum_channel",
						("action %d occupancy %.3fs is below the cited minimum channel time %.3fs"):format(
							a.index, a.occupancy, a.mechanics.minChannelSeconds),
						{ occupancy = a.occupancy, minimumChannelSeconds = a.mechanics.minChannelSeconds })
				end
			end
			if (a.occupancy or 0) > 1e-9 then
				for second = first + 1, #orderedActions do
					local b = orderedActions[second]
					if b.at >= a.at + a.occupancy - 1e-9 then
						break
					end
					if (b.occupancy or 0) > 1e-9 and not a.allowOverlap and not b.allowOverlap then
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
		-- Cooldown spacing and use count validation.
		local byGroupActions = { }
		for _, action in ipairs(orderedActions) do
			byGroupActions[action.group] = byGroupActions[action.group] or { }
			t_insert(byGroupActions[action.group], action)
		end
		for _, groupActions in pairs(byGroupActions) do
			for index, action in ipairs(groupActions) do
				local cooldown = action.explicitCooldown or action.cooldownSeconds
				if cooldown and cooldown > 0 then
					for previousIndex = 1, index - 1 do
						local previous = groupActions[previousIndex]
						local previousCooldown = previous.explicitCooldown or previous.cooldownSeconds or 0
						local gap = action.at - previous.at
						if gap + 1e-9 < previousCooldown then
							addViolation(action, "cooldown_spacing",
								("action %d starts %.3fs after action %d but cooldown is %.3fs"):format(
									action.index, gap, previous.index, previousCooldown),
								{ previousAction = previous.index, gap = gap, cooldown = previousCooldown })
						end
					end
					if action.uses and action.uses > 0 then
						local window = m_max(0, action.stop - action.at)
						local allowed = m_floor(window / cooldown + 1e-9) + 1
						if action.uses > allowed then
							addViolation(action, "cooldown_uses",
								("action %d requests %d uses in %.3fs but a %.3fs cooldown allows at most %d"):format(
									action.index, action.uses, window, cooldown, allowed),
								{ uses = action.uses, allowed = allowed, cooldown = cooldown, window = window })
						end
					end
				end
			end
		end
		local function resourceAtTime(t)
			local best = nil
			for _, point in ipairs(timeline) do
				if point.time <= t + 1e-9 then
					best = point
				else
					break
				end
			end
			return best and best.resources or resourcesStart
		end
		-- Resource and Glory validation.
		local gloryCurrent = startingGlory
		local glorySpent = 0
		local gloryGained = 0
		for _, action in ipairs(orderedActions) do
			local atResources = resourceAtTime(action.at)
			local uses = action.uses or 1
			local multiplier = math.abs(action.multiplier or 1)
			local upfrontMana = (action.info.manaCost or 0) * uses * multiplier
			local upfrontLife = (action.info.lifeCost or 0) * uses * multiplier
			if upfrontMana > 0 and upfrontMana > (atResources.mana or 0) + 1e-6 then
				addViolation(action, "insufficient_mana",
					("action %d needs %.2f mana at t=%.3f but only %.2f is available"):format(
						action.index, upfrontMana, action.at, atResources.mana or 0),
					{ required = upfrontMana, available = atResources.mana or 0 })
			end
			if upfrontLife > 0 and upfrontLife > (atResources.life or 0) + 1e-6 then
				addViolation(action, "insufficient_life",
					("action %d needs %.2f life at t=%.3f but only %.2f is available"):format(
						action.index, upfrontLife, action.at, atResources.life or 0),
					{ required = upfrontLife, available = atResources.life or 0 })
			end
			if action.requiresGlory and action.requiresGlory > 0 then
				if gloryCurrent + 1e-6 < action.requiresGlory then
					addViolation(action, "insufficient_glory",
						("action %d requires %.2f Glory at t=%.3f but only %.2f is available"):format(
							action.index, action.requiresGlory, action.at, gloryCurrent),
						{ required = action.requiresGlory, available = gloryCurrent, source = "statSet constant active_skill_requires_X_glory" })
				else
					gloryCurrent = gloryCurrent - action.requiresGlory
					glorySpent = glorySpent + action.requiresGlory
				end
			end
			if action.gloryGained and action.gloryGained > 0 then
				addAssumed(("action %d gloryGained=%.2f is caller-supplied; automatic Monster Power/Glory accrual is not verified"):format(action.index, action.gloryGained))
				gloryCurrent = gloryCurrent + action.gloryGained
				gloryGained = gloryGained + action.gloryGained
				if maxGlory then
					gloryCurrent = m_min(maxGlory, gloryCurrent)
				end
			end
		end
		if resourceShortfall.mana > 1e-6 or resourceShortfall.life > 1e-6 then
			addViolation(nil, "resource_shortfall",
				("timeline resource spend exceeded available pools: mana shortfall %.2f, life shortfall %.2f"):format(
					resourceShortfall.mana, resourceShortfall.life),
				{ manaShortfall = resourceShortfall.mana, lifeShortfall = resourceShortfall.life })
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
			if mechanics.mechanics and mechanics.mechanics.anchor_drop then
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
			if action.heavyStun then
				presentMechanics.heavy_stun = true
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
		if presentMechanics.squire then
			addAssumed("Summon Squire companion actions are not scheduled automatically; companion/Squire skill groups are only evaluated when referenced as actions.")
			unsupported[#unsupported + 1] = "Summon Squire: automatic companion AI/action scheduling, revive timing and companion equipment derivation are not modeled in the encounter timeline."
		end
		if presentMechanics.glory then
			addAssumed("Glory starts from caller-supplied initialGlory/resources.glory (" .. tostring(startingGlory) .. "); automatic Glory accrual is not derived.")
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
		local cooldownValid = not anyViolation(nil, { "cooldown_spacing", "cooldown_uses" })
		local resourcesValid = not anyViolation(nil, { "insufficient_mana", "insufficient_life", "insufficient_glory", "resource_shortfall" })
		local dependentValid = not anyViolation(nil, { "missing_heavy_stun_trigger" })
		local timelineValidation = {
			executable = #violations == 0,
			occupancyValid = occupancyValid,
			cooldownsValid = cooldownValid,
			resourcesValid = resourcesValid,
			dependentMechanicsValid = dependentValid,
			violations = jsonArray(violations),
			resourceShortfall = resourceShortfall,
			occupancySources = { },
			glory = {
				start = startingGlory,
				ending = gloryCurrent,
				spent = glorySpent,
				gained = gloryGained,
				max = maxGlory,
			},
		}
		for _, action in ipairs(actions) do
			local source = action.occupancySource or "unknown"
			timelineValidation.occupancySources[source] = (timelineValidation.occupancySources[source] or 0) + 1
		end
		if #violations > 0 then
			warnings[#warnings + 1] = ("Timeline validation found %d violation(s); approximate totals remain available but the rotation is not executable as supplied."):format(#violations)
		end
		validated[#validated + 1] = "action occupancy, cooldown spacing/use counts, resource availability and Glory requirements checked against cited skill data and PoB outputs"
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
				requiresGlory = action.requiresGlory,
				gloryGained = action.gloryGained,
				heavyStun = action.heavyStun,
				explicitCooldown = action.explicitCooldown,
				rampSeconds = action.rampSeconds,
				hits = action.hits,
				uses = action.uses,
				validation = actionValidation[action.index],
			})
		end
		local supported = {
			"per-skill DPS, hit damage, speed, cooldown, mana/life cost from PoB outputs",
			"action occupancy, cooldown, resource, Glory and trigger constraints checked against cited skill data, PoB outputs and caller timing inputs; per-action sources distinguish them",
			"resource spend and net life/mana regeneration from PoB outputs, clamped to maximum unreserved pools",
			"caller-supplied incoming hit deduction from energy shield then life (unmitigated approximation)",
		}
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
				if key ~= "settings" and not optionOf(key) then
					t_insert(extraUnsupported, "enemy field '" .. tostring(key) .. "' was not modeled")
				end
			end
		end
		if type(request.enemy) == "table" and next(request.enemy) ~= nil then
			assumptions[#assumptions + 1] = "Enemy state is represented only by supported Configuration settings; other enemy fields are not simulated."
		end
		if type(request.assumptions) == "table" then
			for key in pairs(request.assumptions) do
				if key ~= "incomingHits" then
					t_insert(extraUnsupported, "caller assumption '" .. tostring(key) .. "' was recorded but not simulated")
				end
			end
		end
		if #hits > 0 then
			assumptions[#assumptions + 1] = "Incoming hit amounts are treated as unmitigated drops against energy shield then life; PoB defensive mitigation is not applied."
		end
		for _, message in ipairs(extraUnsupported) do
			t_insert(unsupported, message)
		end
		if #actions == 0 then
			warnings[#warnings + 1] = "Encounter has no actions; the timeline is all zeros."
		end
		warnings[#warnings + 1] = "This is an approximate timeline, not a validated game-mechanic rotation simulation."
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
	local operations = source.operations or request.operations
	if type(operations) ~= "table" then
		error("replay needs operations from a returned package (package.replay)", 0)
	end
	local changes = { settings = { }, items = { }, gems = { }, nodes = { }, removeNodes = { } }
	local costOps = { }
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
			changes.settings[op.var] = coerceSetting(op.var, op.value)
		elseif kind == "items" or kind == "item" or kind == "crafting" then
			local item, why = resolveItemRef(build, op.raw or op.item or op)
			if not item then
				error("replay item operation " .. tostring(index) .. " cannot be read: " .. tostring(why), 0)
			end
			local slot = op.slot or defaultSlotName(build, nil, item)
			t_insert(changes.items, { slot = slot, raw = op.raw or item:BuildRaw(), item = item })
			t_insert(costOps, { kind = "items", cost = op.cost, currency = op.currency })
		elseif kind == "node" then
			local nodeId = tonumber(op.nodeId or op.id)
			if not nodeId or not build.spec.nodes[nodeId] then
				error("replay node operation " .. tostring(index) .. " has unknown nodeId " .. tostring(op.nodeId or op.id), 0)
			end
			changes.nodes[nodeId] = true
		elseif kind == "removeNode" then
			local nodeId = tonumber(op.nodeId or op.id)
			if not nodeId or not build.spec.nodes[nodeId] then
				error("replay removeNode operation " .. tostring(index) .. " has unknown nodeId " .. tostring(op.nodeId or op.id), 0)
			end
			changes.removeNodes[nodeId] = true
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
			t_insert(changes.gems, {
				group = tonumber(op.group) or build.mainSocketGroup or 1,
				slot = tonumber(op.slot) or 1,
				instance = instance,
			})
			t_insert(costOps, { kind = "gems", cost = op.cost, currency = op.currency })
		elseif kind == "cost" then
			t_insert(costOps, { kind = "cost", cost = op.cost, currency = op.currency })
		else
			error("replay operation " .. tostring(index) .. " has unsupported kind '" .. tostring(kind) .. "'", 0)
		end
		if (kind == "setting" or kind == "config" or kind == "node" or kind == "removeNode") and isFinite(op.cost) then
			t_insert(costOps, { kind = kind, cost = op.cost, currency = op.currency })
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
	local result = evaluateChanges(build, changes, objectives)
	local costInfo = packageCostInfo(costOps, budgetCurrency, rates)
	local withinBudget = nil
	if budgetAmount ~= nil and costInfo.priced and costInfo.comparable then
		withinBudget = costInfo.total <= budgetAmount
	end
	local constraints = source.constraints or request.constraints
	local constraintReasons = constraints and constraintCheckOutput(build, baseResult.output, result.output, constraints) or { }
	local constraintSatisfied = nil
	if constraints then
		constraintSatisfied = #constraintReasons == 0
	end
	return {
		metrics = result.metrics,
		metricMetadata = result.metricMetadata,
		cost = costInfo.total,
		costKnown = costInfo.priced,
		costByCurrency = costInfo.byCurrency,
		currencies = jsonArray(costInfo.currencies),
		budgetComparable = costInfo.comparable,
		budget = budgetAmount,
		budgetCurrency = budgetCurrency,
		withinBudget = withinBudget,
		conditional = (anyConditional or (budgetAmount ~= nil and not (costInfo.priced and costInfo.comparable))) and true or nil,
		constraintReasons = jsonArray(constraintReasons),
		constraintSatisfied = constraintSatisfied,
		operations = jsonArray(copyPlain(operations)),
		replayable = true,
	}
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
