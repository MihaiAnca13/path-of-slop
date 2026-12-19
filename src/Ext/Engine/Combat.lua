-- Path of Building (fork)
--
-- Module: Engine / Combat
-- One combat and enemy setting shared by the tree, gem and item rankings: a mapping or boss preset (and any
-- Configuration tab overrides), with the build's uptimes averaged into every ranking exactly as the Stats pane
-- averages the build's own numbers. Rankings run in each state through Combat.WithStates; without a profile or
-- uptimes that is simply one state and no extra work.
--
-- The profile is saved with the build in <SlopCombat preset="...">, a fork-owned section PoB's classic window skips.
--
local m_floor = math.floor
local t_insert = table.insert
local t_sort = table.sort

local Uptime = LoadModule("Ext/Engine/Uptime")

local Combat = { }

Combat.SECTION = "SlopCombat"
-- The most uptime states a ranking will work out. Kept in step with the uptimes the Config pane accepts, so a
-- build whose uptimes are valid for Stats and Calcs also gives rankings.
Combat.MAX_STATES = Uptime.MAX_STATES

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

Combat.PRESETS = {
	{ id = "current", label = "Current configuration", detail = "Use the Configuration tab exactly as it is set." },
	{ id = "mapping", label = "Mapping", detail = "No boss: enemy is a normal enemy (enemyIsBoss = None)." },
	{ id = "boss", label = "Pinnacle boss", detail = "Guardian/Pinnacle boss conditions (enemyIsBoss = Pinnacle)." },
	{ id = "uber", label = "Uber pinnacle boss", detail = "Uber Pinnacle boss conditions (enemyIsBoss = Uber)." },
	{ id = "custom", label = "Custom", detail = "Only the overrides given here." },
}

local PRESET_OVERRIDES = {
	current = { },
	mapping = { enemyIsBoss = "None" },
	boss = { enemyIsBoss = "Pinnacle" },
	uber = { enemyIsBoss = "Uber" },
	custom = { },
}

local PRESET_IDS = { }
for _, entry in ipairs(Combat.PRESETS) do
	PRESET_IDS[entry.id] = entry
end

local function optionOf(var)
	for _, varData in ipairs(require("Modules.ConfigOptions")) do
		if varData.var == var then
			return varData
		end
	end
end

-- A Configuration tab value in the form ConfigOptions uses: booleans for checks, numbers for counts, and for a list
-- the value of one of its choices (a label is accepted too and becomes its value)
local function checkValue(var, value, varData)
	local kind = varData and varData.type
	if kind == "check" then
		if type(value) ~= "boolean" then
			error(var.." is ticked or not: its value must be true or false", 0)
		end
		return value
	elseif kind == "list" then
		local list = varData.list or { }
		for _, choice in ipairs(list) do
			if choice.val == value then
				return choice.val
			end
		end
		if type(value) == "string" then
			for _, choice in ipairs(list) do
				if choice.label == value then
					return choice.val
				end
			end
		end
		local labels = { }
		for _, choice in ipairs(list) do
			t_insert(labels, tostring(choice.label))
		end
		error(var.." is one of "..table.concat(labels, ", ")..", not '"..tostring(value).."'", 0)
	elseif kind == "float" or kind == "count" or kind == "integer" or kind == "countAllowZero" then
		local number = tonumber(value)
		if not number or number ~= number or number == math.huge or number == -math.huge
			or (kind ~= "float" and number ~= m_floor(number)) or ((kind == "count" or kind == "countAllowZero") and number < 0) then
			error(tostring(value).." isn't a number "..var.." can take", 0)
		end
		return number
	end
	error("there is no configuration option "..tostring(var), 0)
end

local function cleanProfile(profile)
	if type(profile) ~= "table" then
		error("a combat profile is { preset, overrides? }", 0)
	end
	local preset = profile.preset or "current"
	if not PRESET_IDS[preset] then
		local ids = { }
		for _, entry in ipairs(Combat.PRESETS) do
			t_insert(ids, entry.id)
		end
		error("combat preset is "..table.concat(ids, ", ")..", not '"..tostring(preset).."'", 0)
	end
	local overrides = { }
	for var, value in pairs(profile.overrides or { }) do
		local varData = optionOf(var)
		if not varData then
			error("there is no configuration option "..tostring(var), 0)
		end
		overrides[var] = checkValue(var, value, varData)
	end
	return { preset = preset, overrides = overrides }
end

local function sortedProfile(profile)
	local keys = { }
	for var in pairs(profile.overrides or { }) do
		t_insert(keys, var)
	end
	t_sort(keys)
	local overrides = { }
	for _, var in ipairs(keys) do
		overrides[var] = profile.overrides[var]
	end
	return { preset = profile.preset, overrides = overrides }
end

local function attachSaver(build)
	if not build.savers then
		return
	end
	build.savers[Combat.SECTION] = {
		Save = function(_, xml)
			local profile = build.slopCombat or { preset = "current", overrides = { } }
			xml.attrib = { preset = profile.preset }
			local keys = { }
			for var in pairs(profile.overrides or { }) do
				t_insert(keys, var)
			end
			t_sort(keys)
			for _, var in ipairs(keys) do
				local value = profile.overrides[var]
				t_insert(xml, {
					elem = "Override",
					attrib = {
						var = var,
						type = type(value),
						value = type(value) == "boolean" and (value and "true" or "false") or tostring(value),
					},
				})
			end
		end,
	}
end

-- Reads <SlopCombat> from a build that was just loaded. An option this PoB no longer has is left out, as Uptime does.
function Combat.Attach(build)
	local profile = { preset = "current", overrides = { } }
	for _, node in ipairs(build.xmlSectionList or { }) do
		if node.elem == Combat.SECTION then
			if node.attrib and PRESET_IDS[node.attrib.preset or ""] then
				profile.preset = node.attrib.preset
			end
			for _, child in ipairs(node) do
				if type(child) == "table" and child.elem == "Override" and child.attrib then
					local var, kind, raw = child.attrib.var, child.attrib.type, child.attrib.value
					local value = raw
					if kind == "boolean" then
						value = raw == "true"
					elseif kind == "number" then
						value = tonumber(raw)
					end
					local varData = var and optionOf(var)
					if varData then
						local ok, checked = pcall(checkValue, var, value, varData)
						if ok then
							profile.overrides[var] = checked
						end
					end
				end
			end
		end
	end
	build.slopCombat = profile
	attachSaver(build)
end

function Combat.Get(build)
	return sortedProfile(build.slopCombat or { preset = "current", overrides = { } })
end

function Combat.Set(build, profile)
	build.slopCombat = cleanProfile(profile)
	attachSaver(build)
	return Combat.Get(build)
end

function Combat.Overrides(profile)
	profile = profile or { preset = "current", overrides = { } }
	local out = { }
	local preset = PRESET_OVERRIDES[profile.preset] or { }
	for var, value in pairs(preset) do
		out[var] = value
	end
	for var, value in pairs(profile.overrides or { }) do
		local varData = optionOf(var)
		if varData then
			out[var] = checkValue(var, value, varData)
		end
	end
	return out
end

-- The states a ranking is worked out in: the configured overrides, crossed with the build's uptimes.
-- { { values = { var = value }, weight = share }, ... }
function Combat.States(build, profile)
	profile = profile or Combat.Get(build)
	local base = Combat.Overrides(profile)
	local planned = Uptime.Plan(build)
	local states = { }
	if #planned == 0 then
		t_insert(states, { values = base, weight = 1 })
	else
		for _, state in ipairs(planned) do
			local values = { }
			for var, value in pairs(base) do
				values[var] = value
			end
			for var, value in pairs(state.values or { }) do
				values[var] = value
			end
			t_insert(states, { values = values, weight = state.weight })
		end
	end
	if #states > Combat.MAX_STATES then
		error(("the build has %d uptime states, more than the %d a ranking uses: set fewer uptimes, or fewer values per uptime"):format(#states, Combat.MAX_STATES), 0)
	end
	for _, state in ipairs(states) do
		for var, value in pairs(state.values) do
			local varData = optionOf(var)
			if varData then
				state.values[var] = checkValue(var, value, varData)
			end
		end
	end
	return states
end

function Combat.Active(build, profile)
	local states = Combat.States(build, profile)
	if #states > 1 then
		return true
	end
	return states[1] and next(states[1].values) ~= nil
end

local function keepHistory(build)
	local stacks = { }
	for _, object in ipairs({ build.spec, build.skillsTab, build.configTab }) do
		t_insert(stacks, { object = object, undo = { unpack(object.undo) }, redo = { unpack(object.redo) } })
	end
	local groups = { }
	for _, group in ipairs(build.skillsTab.socketGroupList) do
		t_insert(groups, { group = group, set1 = group.set1, set2 = group.set2, set3 = group.set3 })
	end
	return function()
		for _, stack in ipairs(stacks) do
			for _, field in ipairs({ "undo", "redo" }) do
				local list = stack.object[field]
				wipeTable(list)
				for index, state in ipairs(stack[field]) do
					list[index] = state
				end
			end
		end
		for _, kept in ipairs(groups) do
			kept.group.set1, kept.group.set2, kept.group.set3 = kept.set1, kept.set2, kept.set3
		end
	end
end

local function recalculate(build)
	local tab = build.configTab
	tab:UpdateControls()
	tab:BuildModList()
	build.buildFlag = true
	runCallback("OnFrame")
end

-- Runs `work(state, weight, index)` in each state of the profile and uptimes, with the build calculated again in
-- each, and puts the Configuration tab and the build back afterwards. Returns the results in state order.
function Combat.WithStates(build, profile, work)
	profile = profile or Combat.Get(build)
	local states = Combat.States(build, profile)
	local input = build.configTab.configSets[build.configTab.activeConfigSetId].input
	local saved = { }
	for _, state in ipairs(states) do
		for var in pairs(state.values) do
			if not saved[var] then
				saved[var] = { input[var] }
			end
		end
	end
	local any = false
	for _ in pairs(saved) do
		any = true
		break
	end
	if not any then
		local result = { }
		for index, state in ipairs(states) do
			result[index] = work(state, state.weight or 1, index)
		end
		return result
	end
	local putBack = keepHistory(build)
	local results = { }
	local ok, err = pcall(function()
		for index, state in ipairs(states) do
			for var, kept in pairs(saved) do
				input[var] = kept[1]
			end
			for var, value in pairs(state.values) do
				input[var] = value
			end
			recalculate(build)
			results[index] = work(state, state.weight or 1, index)
		end
	end)
	for var, kept in pairs(saved) do
		input[var] = kept[1]
	end
	putBack()
	recalculate(build)
	if not ok then
		error(err, 0)
	end
	return results
end

-- What the window shows for the combat profile
function Combat.Info(build)
	local profile = Combat.Get(build)
	local presets = { }
	for _, entry in ipairs(Combat.PRESETS) do
		t_insert(presets, { id = entry.id, label = entry.label, detail = entry.detail, overrides = sortedProfile({ preset = entry.id, overrides = PRESET_OVERRIDES[entry.id] }).overrides })
	end
	local states = 1
	local ok, list = pcall(Combat.States, build, profile)
	if ok then
		states = #list
	end
	local active = ok and list[1] ~= nil and next(list[1].values) ~= nil or next(Combat.Overrides(profile)) ~= nil
	return {
		profile = profile,
		presets = jsonArray(presets),
		active = active,
		states = states,
		maxStates = Combat.MAX_STATES,
		uptimes = Uptime.List(build),
	}
end

return Combat
