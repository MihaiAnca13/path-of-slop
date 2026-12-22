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

-- What a tool's numbers were calculated under: the shared combat profile and the build's uptimes. Tools report this
-- alongside their results so a caller can see whether a value is a single configured state or a weighted average.
function Combat.Scenario(build, profile)
	profile = profile or Combat.Get(build)
	local ok, states = pcall(Combat.States, build, profile)
	local active = ok and (#states > 1 or (states[1] and next(states[1].values or { }) ~= nil)) or false
	return {
		active = active,
		states = ok and #states or nil,
		profile = profile,
		uptimes = Uptime.List(build),
		method = active
			and "weighted average over Combat.States (shared combat profile and uptimes)"
			or "single state (no active combat profile or uptimes)",
	}
end

local AVERAGE_MAX_DEPTH = 6

-- Fields that identify a row or are categorical metadata: they are preserved, never averaged.
local IDENTITY_KEYS = { }
for _, key in ipairs({
	"name", "trigger", "skillPart", "source", "sourceName", "sourceSkill",
	"id", "gemId", "minionId", "skillId", "slot", "nameSpec", "type", "kind",
	"actor", "companion", "minion", "displayEffectId", "socketGroup",
}) do
	IDENTITY_KEYS[key:lower()] = true
end

local function isIdentityKey(key)
	if type(key) ~= "string" then return false end
	local lower = key:lower()
	if IDENTITY_KEYS[lower] then return true end
	return key:match("Id$") ~= nil or key:match("Name$") ~= nil
end

local function isFiniteNumber(value)
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function tableKind(value)
	if type(value) ~= "table" then return nil end
	local count, numeric = 0, true
	for key in pairs(value) do
		count = count + 1
		if type(key) ~= "number" or key < 1 or key ~= math.floor(key) then
			numeric = false
		end
	end
	if count == 0 then return "empty" end
	return numeric and "array" or "map"
end

local function rowIdentity(row)
	if type(row) ~= "table" then return nil end
	local parts, found = { }, false
	for _, key in ipairs({
		"name", "trigger", "skillPart", "source", "sourceName", "sourceSkill",
		"id", "gemId", "minionId", "skillId", "slot", "nameSpec", "type", "kind",
		"actor", "companion", "minion", "displayEffectId", "socketGroup",
	}) do
		local value = row[key]
		if value ~= nil and type(value) ~= "table" then
			t_insert(parts, key .. "=" .. tostring(value))
			found = true
		end
	end
	if not found then
		local keys = { }
		for key, value in pairs(row) do
			if type(key) == "string" and (type(value) == "string" or type(value) == "boolean") then
				t_insert(keys, key)
			end
		end
		t_sort(keys)
		for _, key in ipairs(keys) do
			t_insert(parts, key .. "=" .. tostring(row[key]))
			found = true
		end
	end
	if not found then return nil end
	return table.concat(parts, "\0")
end

local mergeValue

local function mergeLists(entries, depth, stack)
	local result = { }
	for _, entry in ipairs(entries) do
		local mt = getmetatable(entry.value)
		if mt and mt.__jsontype == "array" then
			setmetatable(result, mt)
			break
		end
	end
	local hasTableRows = false
	for _, entry in ipairs(entries) do
		for _, item in ipairs(entry.value) do
			if type(item) == "table" then
				hasTableRows = true
				break
			end
		end
		if hasTableRows then break end
	end
	if not hasTableRows then
		local maxCount = 0
		for _, entry in ipairs(entries) do
			if #entry.value > maxCount then maxCount = #entry.value end
		end
		for index = 1, maxCount do
			local values = { }
			for _, entry in ipairs(entries) do
				local value = entry.value[index]
				if value ~= nil then t_insert(values, { value = value, weight = entry.weight }) end
			end
			if #values > 0 then result[index] = mergeValue(values, depth + 1, stack) end
		end
		return result
	end
	local order, byKey = { }, { }
	for _, entry in ipairs(entries) do
		local seen = { }
		for rowIndex, row in ipairs(entry.value) do
			local base = type(row) == "table" and rowIdentity(row) or nil
			local key
			if base then
				seen[base] = (seen[base] or 0) + 1
				key = base .. "\0#" .. seen[base]
			else
				key = "__row:" .. rowIndex
			end
			local bucket = byKey[key]
			if not bucket then
				bucket = { values = { } }
				byKey[key] = bucket
				t_insert(order, key)
			end
			t_insert(bucket.values, { value = row, weight = entry.weight })
		end
	end
	for _, key in ipairs(order) do
		local merged = mergeValue(byKey[key].values, depth + 1, stack)
		if merged ~= nil then t_insert(result, merged) end
	end
	return result
end

local function mergeMaps(entries, depth, stack)
	local keys, present = { }, { }
	for _, entry in ipairs(entries) do
		for key, value in pairs(entry.value) do
			if type(value) ~= "function" and type(value) ~= "userdata" and type(value) ~= "thread" then
				local list = present[key]
				if not list then
					list = { }
					present[key] = list
					t_insert(keys, key)
				end
				t_insert(list, { value = value, weight = entry.weight })
			end
		end
	end
	local result = { }
	for _, key in ipairs(keys) do
		local values = present[key]
		if isIdentityKey(key) and type(values[1].value) ~= "table" then
			result[key] = values[1].value
		else
			local merged = mergeValue(values, depth + 1, stack)
			if merged ~= nil then result[key] = merged end
		end
	end
	return result
end

local function mergeTables(entries, depth, stack)
	local usable = { }
	for _, entry in ipairs(entries) do
		if not stack[entry.value] then t_insert(usable, entry) end
	end
	if #usable == 0 then return nil end
	if depth > AVERAGE_MAX_DEPTH then return usable[1].value end
	for _, entry in ipairs(usable) do
		stack[entry.value] = (stack[entry.value] or 0) + 1
	end
	local anyArray, anyMap = false, false
	for _, entry in ipairs(usable) do
		local kind = tableKind(entry.value)
		if kind == "array" then anyArray = true
		elseif kind == "map" then anyMap = true end
	end
	local result
	if anyArray and not anyMap then
		result = mergeLists(usable, depth, stack)
	else
		result = mergeMaps(usable, depth, stack)
	end
	for _, entry in ipairs(usable) do
		local count = (stack[entry.value] or 1) - 1
		if count <= 0 then stack[entry.value] = nil else stack[entry.value] = count end
	end
	return result
end

mergeValue = function(entries, depth, stack)
	if #entries == 0 then return nil end
	local allNumbers, allTables = true, true
	for _, entry in ipairs(entries) do
		if isFiniteNumber(entry.value) then
			allTables = false
		elseif type(entry.value) == "table" then
			allNumbers = false
		else
			allNumbers = false
			allTables = false
		end
	end
	if allNumbers then
		local sum = 0
		for _, entry in ipairs(entries) do
			sum = sum + entry.weight * entry.value
		end
		return sum
	end
	if allTables then
		return mergeTables(entries, depth, stack)
	end
	-- Strings, booleans, mixed types and non-finite/nonnumeric changes stay as the first state gave them.
	return entries[1].value
end

local function normalizeWeights(weights, count)
	local total = 0
	for index = 1, count do
		local weight = tonumber(weights[index]) or 0
		if weight < 0 then
			weight = 0
		end
		weights[index] = weight
		total = total + weight
	end
	if total <= 0 then
		for index = 1, count do
			weights[index] = 1
		end
		total = count
	end
	for index = 1, count do
		weights[index] = weights[index] / total
	end
	return weights
end

-- Runs `work()` in each state of the shared combat profile and uptimes and returns the per-state output tables,
-- normalized state weights, and the scenario. With no active profile or uptimes `work()` runs once with weight 1.
function Combat.OutputStates(build, profile, work)
	if type(profile) == "function" and work == nil then
		profile, work = nil, profile
	end
	profile = profile or Combat.Get(build)
	if type(work) ~= "function" then
		error("Combat.OutputStates needs a function to calculate each state", 0)
	end
	local states = Combat.States(build, profile)
	local active = #states > 1 or (states[1] and next(states[1].values or { }) ~= nil)
	local scenario = Combat.Scenario(build, profile)
	if not active then
		return { work() }, { 1 }, scenario
	end
	local weights = { }
	local outputs = Combat.WithStates(build, profile, function(_, weight, index)
		weights[index] = weight
		return work()
	end)
	weights = normalizeWeights(weights, #outputs)
	return outputs, weights, scenario
end

-- A weighted average of PoB output tables. Numeric measurements are averaged; identifiers and categorical metadata
-- (strings, booleans and identity fields such as name/source/trigger/skillPart) are preserved from the first state,
-- and table rows (skills, companions) are matched by identity instead of position. A row missing from a state still
-- exists in the average with that state contributing no numeric weight; a field that changes to a nonnumeric type
-- keeps the first state's value rather than being mixed into an average.
function Combat.AverageOutputs(outputs, weights)
	local merged = { }
	local count = #(outputs or { })
	if count == 0 then
		return merged
	end
	local normalized = { }
	for index = 1, count do
		normalized[index] = weights and weights[index] or 0
	end
	normalizeWeights(normalized, count)
	local entries = { }
	for index = 1, count do
		local output = outputs[index]
		if type(output) == "table" then
			t_insert(entries, { value = output, weight = normalized[index] })
		end
	end
	if #entries == 0 then
		return merged
	end
	return mergeTables(entries, 0, { }) or merged
end

-- Runs `work()` in each state of the shared combat profile and uptimes, averages the numeric output tables PoB's
-- calculator returns, and returns `output, scenario`. With no active profile or uptimes `work()` runs once.
function Combat.AverageOutput(build, profile, work)
	local outputs, weights, scenario = Combat.OutputStates(build, profile, work)
	if not scenario.active then
		return outputs[1] or { }, scenario
	end
	return Combat.AverageOutputs(outputs, weights), scenario
end

return Combat
