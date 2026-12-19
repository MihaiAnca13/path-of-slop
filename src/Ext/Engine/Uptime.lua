-- Path of Building (fork)
--
-- Module: Engine / Uptime
-- How much of the time an option of the Configuration tab holds, and the build's numbers averaged over that time.
--
-- PoB works a build out in one state of its Configuration tab: "Is the enemy Shocked?" is ticked or not, and a count
-- such as combo or charges is one number. An uptime says how much of the time each state holds:
--   { var = "conditionEnemyShocked", percent = 40 }                                  ticked 40% of the time
--   { var = "multiplierCombo", spread = { { value = 0, percent = 30 }, { value = 5, percent = 70 } } }
--                                                                                    0 for 30% of the time, 5 for 70%
-- The build is worked out in every combination of those states (Plan), each by PoB's own calculation, run as setting
-- the options in its Configuration tab runs it (Run). The numbers that are amounts per second (PER_SECOND: damage per
-- second, rates of use, costs and recovery per second) are then averaged, each state weighted by how much of the time
-- it holds (Combine). Everything else stays as the Configuration tab declares it.
--
-- Nothing here calculates a build: every number is PoB's own for one state, and the average is a weighted sum. The
-- options are taken to hold independently of each other, and an average of DPS is an approximation where effects
-- don't combine linearly; the window says both. spec/System/TestEngineUptime_spec.lua checks the states against
-- PoB's own numbers.
--
-- The uptimes are saved in the build file in a section of the fork's own, <SlopUptime>, which PoB's classic window
-- doesn't know and skips when it opens the build.
--
local m_abs = math.abs
local m_floor = math.floor
local m_huge = math.huge
local s_format = string.format
local t_insert = table.insert

local Sheet = LoadModule("Ext/Engine/Sheet")

local Uptime = { }

-- The section of the build file
Uptime.SECTION = "SlopUptime"

-- The most states one build's uptimes may make: each is a calculation of the whole build
Uptime.MAX_STATES = 64

-- The most values one spread may have
Uptime.MAX_PARTS = 12

-- The outputs that are amounts per second, by name: damage per second of every kind, the rates of use and of hits,
-- costs per second, and recovery and degeneration per second
local PER_SECOND = {
	"DPS$", "^TotalDot$",
	"^Speed$", "^HitSpeed$", "^FiringRate$", "ThrowingSpeed$", "LayingSpeed$", "PlacementSpeed$",
	"PerSecond",
	"Regen$", "RegenRecovery$", "Degen$", "LeechGainRate$", "LeechRate$",
}

-- How deep the per-second numbers are looked for in PoB's output: output.MainHand.Speed, output.Minion.MainHand.Speed
local MAX_DEPTH = 3

-- The kinds of option an uptime can be set on, by PoB's type of the option (as Ext/Engine/Sheet names them)
local KINDS = { check = "check", count = "number", integer = "number", countAllowZero = "number", float = "number" }

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

local function isFinite(value)
	return type(value) == "number" and value == value and value ~= m_huge and value ~= -m_huge
end

local function isPerSecond(name)
	for _, pattern in ipairs(PER_SECOND) do
		if name:match(pattern) then
			return true
		end
	end
	return false
end

-- A table of PoB's output that per-second numbers are looked for in: one with names, not a list, not an object
local function isNested(value, depth)
	return type(value) == "table" and depth < MAX_DEPTH and getmetatable(value) == nil and value[1] == nil and next(value) ~= nil
end

-- --- the uptimes of a build ---------------------------------------------------------------------------------------

-- The option of PoB's Configuration tab named `var`, and "check" or "number"
local function optionOf(var)
	if type(var) ~= "string" then
		error("an uptime needs 'var', the name of an option of the Configuration tab", 0)
	end
	for _, varData in ipairs(require("Modules.ConfigOptions")) do
		if varData.var == var then
			local kind = KINDS[varData.type]
			if not kind then
				error(var.." is picked from a list or typed as text: an uptime is for an option that is ticked or a number", 0)
			end
			return varData, kind
		end
	end
	error("there is no configuration option "..var, 0)
end

-- A value the option can take, as the Configuration tab takes it (Ext/Engine/Sheet's SetConfig)
local function checkNumber(varData, value)
	local number = tonumber(value)
	if not isFinite(number) or (varData.type ~= "float" and number ~= m_floor(number)) or ((varData.type == "count" or varData.type == "countAllowZero") and number < 0) then
		error(tostring(value).." isn't a number "..varData.var.." can take", 0)
	end
	return number
end

local function checkPercent(var, value, what)
	local percent = tonumber(value)
	if not isFinite(percent) or percent < 0 or percent > 100 then
		error(s_format("%s of %s is a percent from 0 to 100, not %s", what, var, tostring(value)), 0)
	end
	return percent
end

-- One uptime as the request or the build file gives it, checked, in the shape the module keeps
local function normalise(entry)
	if type(entry) ~= "table" then
		error("an uptime is { var, percent } for an option that is ticked, or { var, spread } for a number", 0)
	end
	local varData, kind = optionOf(entry.var)
	local var = varData.var
	if kind == "check" then
		if entry.spread ~= nil then
			error(var.." is ticked or not: its uptime is a percent, not a spread", 0)
		end
		return { var = var, percent = checkPercent(var, entry.percent, "the uptime") }
	end
	if entry.percent ~= nil or type(entry.spread) ~= "table" or #entry.spread == 0 then
		error(var.." is a number: its uptime is a spread of values, each with a percent of the time", 0)
	end
	if #entry.spread > Uptime.MAX_PARTS then
		error(s_format("the spread of %s has %d values: at most %d", var, #entry.spread, Uptime.MAX_PARTS), 0)
	end
	local spread, seen, total = { }, { }, 0
	for _, part in ipairs(entry.spread) do
		if type(part) ~= "table" then
			error("a part of a spread is { value, percent }", 0)
		end
		local value = checkNumber(varData, part.value)
		if seen[value] then
			error(s_format("the spread of %s has the value %s twice", var, tostring(value)), 0)
		end
		seen[value] = true
		local percent = checkPercent(var, part.percent, "each part of the spread")
		total = total + percent
		t_insert(spread, { value = value, percent = percent })
	end
	if m_abs(total - 100) > 0.01 then
		error(s_format("the percents of the spread of %s add up to %s, not 100", var, tostring(total)), 0)
	end
	return { var = var, spread = spread }
end

-- How each uptime splits the time: { { value, share of the time }, ... }, without values that hold none of it
local function choicesOf(entry)
	local choices = { }
	if entry.percent then
		choices = { { true, entry.percent / 100 }, { false, (100 - entry.percent) / 100 } }
	else
		local total = 0
		for _, part in ipairs(entry.spread) do
			total = total + part.percent
		end
		for _, part in ipairs(entry.spread) do
			t_insert(choices, { part.value, part.percent / total })
		end
	end
	local held = { }
	for _, choice in ipairs(choices) do
		if choice[2] > 0 then
			t_insert(held, choice)
		end
	end
	return held
end

local function stateCount(list)
	local count = #list > 0 and 1 or 0
	for _, entry in ipairs(list) do
		count = count * #choicesOf(entry)
	end
	return count
end

local function check(list)
	if type(list) ~= "table" then
		error("uptime.set needs 'uptimes', a list (empty for none)", 0)
	end
	local checked, seen = { }, { }
	for _, entry in ipairs(list) do
		local one = normalise(entry)
		if seen[one.var] then
			error(one.var.." has two uptimes", 0)
		end
		seen[one.var] = true
		t_insert(checked, one)
	end
	local count = stateCount(checked)
	if count > Uptime.MAX_STATES then
		error(s_format("these uptimes make %d states of the build to work out: at most %d. Set fewer, or spread over fewer values", count, Uptime.MAX_STATES), 0)
	end
	return checked
end

-- Writes the uptimes into the build file, when PoB saves it (buildMode:SaveDB calls every saver):
--   <SlopUptime>
--     <Check var="conditionEnemyShocked" percent="40"/>
--     <Spread var="multiplierCombo"><Part value="0" percent="30"/><Part value="5" percent="70"/></Spread>
--   </SlopUptime>
-- A build without uptimes gets no section.
local function attachSaver(build)
	if not build.savers then
		return
	end
	if #build.slopUptimes == 0 then
		build.savers[Uptime.SECTION] = nil
		return
	end
	build.savers[Uptime.SECTION] = {
		Save = function(_, xml)
			for _, entry in ipairs(build.slopUptimes) do
				if entry.percent then
					t_insert(xml, { elem = "Check", attrib = { var = entry.var, percent = tostring(entry.percent) } })
				else
					local node = { elem = "Spread", attrib = { var = entry.var } }
					for _, part in ipairs(entry.spread) do
						t_insert(node, { elem = "Part", attrib = { value = tostring(part.value), percent = tostring(part.percent) } })
					end
					t_insert(xml, node)
				end
			end
		end,
	}
end

-- Reads the uptimes of a build that was just loaded from its <SlopUptime> section (PoB keeps every section of the file
-- in build.xmlSectionList). An uptime this version of PoB can't take, such as one for an option it no longer has, is
-- left out rather than refusing the build.
function Uptime.Attach(build)
	local list = { }
	for _, node in ipairs(build.xmlSectionList or { }) do
		if node.elem == Uptime.SECTION then
			for _, child in ipairs(node) do
				if type(child) == "table" and child.attrib then
					if child.elem == "Check" then
						t_insert(list, { var = child.attrib.var, percent = tonumber(child.attrib.percent) })
					elseif child.elem == "Spread" then
						local spread = { }
						for _, part in ipairs(child) do
							if type(part) == "table" and part.elem == "Part" and part.attrib then
								t_insert(spread, { value = tonumber(part.attrib.value), percent = tonumber(part.attrib.percent) })
							end
						end
						t_insert(list, { var = child.attrib.var, spread = spread })
					end
				end
			end
		end
	end
	local kept, seen = { }, { }
	for _, entry in ipairs(list) do
		local ok, one = pcall(normalise, entry)
		if ok and not seen[one.var] then
			seen[one.var] = true
			t_insert(kept, one)
		end
	end
	if stateCount(kept) > Uptime.MAX_STATES then
		kept = { }
	end
	build.slopUptimes = kept
	attachSaver(build)
end

-- Replaces the build's uptimes with `list` (empty for none). A list with any uptime that isn't right changes nothing.
function Uptime.Set(build, list)
	build.slopUptimes = check(list)
	attachSaver(build)
end

-- The build's uptimes, as Set takes them, each with the label of its option in the Configuration tab
function Uptime.List(build)
	local list = { }
	for _, entry in ipairs(build.slopUptimes or { }) do
		local label = optionOf(entry.var).label
		if entry.percent then
			t_insert(list, { var = entry.var, label = label, percent = entry.percent })
		else
			local spread = { }
			for index, part in ipairs(entry.spread) do
				spread[index] = { value = part.value, percent = part.percent }
			end
			t_insert(list, { var = entry.var, label = label, spread = jsonArray(spread) })
		end
	end
	return jsonArray(list)
end

-- --- the states -----------------------------------------------------------------------------------------------------

local function inputOf(build)
	local tab = build.configTab
	return tab.configSets[tab.activeConfigSetId].input
end

-- Whether the Configuration tab holds `value` for `var` now. A check counts as ticked as PoB's BuildModList counts it.
local function holds(input, var, value)
	if type(value) == "boolean" then
		return (input[var] and true or false) == value
	end
	return input[var] == value
end

-- Every combination of one value per uptime, in the order of the uptimes and of their values: { { values, weight,
-- declared } }, `values` the option of each uptime and its value in that state, `weight` the share of the time it
-- holds, `declared` whether it is the state the Configuration tab is in (its numbers are the build's own). A state
-- that holds none of the time is left out. Empty without uptimes.
function Uptime.Plan(build)
	local list = build.slopUptimes or { }
	if #list == 0 then
		return { }
	end
	local states = { { values = { }, weight = 1 } }
	for _, entry in ipairs(list) do
		local next = { }
		for _, state in ipairs(states) do
			for _, choice in ipairs(choicesOf(entry)) do
				local values = copyTable(state.values, true)
				values[entry.var] = choice[1]
				t_insert(next, { values = values, weight = state.weight * choice[2] })
			end
		end
		states = next
	end
	local input = inputOf(build)
	for _, state in ipairs(states) do
		local declared = true
		for var, value in pairs(state.values) do
			declared = declared and holds(input, var, value)
		end
		state.declared = declared
	end
	return states
end

-- The per-second numbers of one of PoB's output tables, with the tables in it that hold any: output.MainHand,
-- output.Minion. The skills of Full DPS (output.SkillDPS) are kept as rows.
local function pick(output, depth)
	local picked = { }
	for key, value in pairs(output) do
		if type(key) == "string" then
			if type(value) == "number" then
				if isFinite(value) and isPerSecond(key) then
					picked[key] = value
				end
			elseif key == "SkillDPS" and type(value) == "table" then
				local rows = { }
				for _, row in ipairs(value) do
					if isFinite(row.dps) then
						t_insert(rows, { name = row.name, trigger = row.trigger, skillPart = row.skillPart, source = row.source, dps = row.dps, count = isFinite(row.count) and row.count or 1 })
					end
				end
				picked.SkillDPS = jsonArray(rows)
			elseif isNested(value, depth) then
				local inner = pick(value, depth + 1)
				if next(inner) ~= nil then
					picked[key] = inner
				end
			end
		end
	end
	return picked
end

-- The per-second numbers of the build as it is calculated now: of the main skill, as the sidebar shows them, and of
-- the skill the Calcs tab shows
local function capture(build)
	local tab = build.calcsTab
	return { main = pick(tab.mainEnv.player.output, 1), calcs = pick(tab.calcsEnv.player.output, 1) }
end

-- JSON as dkjson writes it keeps 14 digits of a number. A state's numbers go from one engine to another in text
-- that keeps all of them, so that the average of one state is that state's number exactly.
local function packed(numbers)
	local out = { }
	for key, value in pairs(numbers) do
		if type(value) == "number" then
			out[key] = s_format("%.17g", value)
		elseif key == "SkillDPS" then
			local rows = { }
			for index, row in ipairs(value) do
				local copy = copyTable(row, true)
				copy.dps, copy.count = s_format("%.17g", row.dps), s_format("%.17g", row.count)
				rows[index] = copy
			end
			out[key] = jsonArray(rows)
		else
			out[key] = packed(value)
		end
	end
	return out
end

local function unpacked(numbers)
	local out = { }
	for key, value in pairs(type(numbers) == "table" and numbers or { }) do
		if key == "SkillDPS" and type(value) == "table" then
			local rows = { }
			for index, row in ipairs(value) do
				local copy = copyTable(row, true)
				copy.dps, copy.count = tonumber(row.dps), tonumber(row.count)
				rows[index] = copy
			end
			out[key] = rows
		elseif type(value) == "table" then
			out[key] = unpacked(value)
		elseif type(key) == "string" then
			out[key] = tonumber(value)
		end
	end
	return out
end

-- Recalculates the build as the Configuration tab does when an option changes (Ext/Engine/Sheet's SetConfig), without
-- an undo step: PoB's whole calculation, the sidebar and the Calcs tab included
local function recalculate(build)
	local tab = build.configTab
	tab:UpdateControls()
	tab:BuildModList()
	build.buildFlag = true
	runCallback("OnFrame")
end

-- What must be the same after the states as before them: PoB's sidebar and the main numbers
local function fingerprint(build)
	local parts = { }
	for _, row in ipairs(Sheet.Sidebar(build)) do
		t_insert(parts, row and (row[1].."="..row[2]) or "-")
	end
	local output = build.calcsTab.mainOutput
	for _, name in ipairs({ "CombinedDPS", "FullDPS", "TotalDPS", "Life", "EnergyShield", "Mana", "TotalEHP" }) do
		t_insert(parts, tostring(output[name]))
	end
	t_insert(parts, tostring(build.calcsTab.calcsOutput and build.calcsTab.calcsOutput.CombinedDPS))
	return table.concat(parts, "\n")
end

-- PoB's calculation can add undo states of its own and move skill groups between weapon sets
-- (SkillsTab:ReconcileSocketGroupWeaponSets). Returns what puts the undo history and the weapon sets back.
local function keepHistory(build)
	local stacks = { }
	for _, object in ipairs({ build.spec, build.skillsTab, build.configTab }) do
		t_insert(stacks, { object = object, undo = { unpack(object.undo) }, redo = { unpack(object.redo) } })
	end
	local groups = { }
	for _, group in ipairs(build.skillsTab.socketGroupList) do
		t_insert(groups, { group = group, set1 = group.set1, set2 = group.set2 })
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
			kept.group.set1, kept.group.set2 = kept.set1, kept.set2
		end
	end
end

-- Works the build out in each of `states` (each the values of options, as Plan's `values`) and returns the
-- per-second numbers of each, in their order. Afterwards the Configuration tab and the build are as they were, and
-- calculated again: an error says so when they aren't.
function Uptime.Run(build, states)
	if type(states) ~= "table" or #states == 0 then
		error("uptime.run needs 'states', a list of the values of options to work the build out with", 0)
	end
	-- Every value is checked before anything changes
	local vars = { }
	for _, values in ipairs(states) do
		if type(values) ~= "table" then
			error("a state is the values of options of the Configuration tab, by name", 0)
		end
		for var, value in pairs(values) do
			local varData, kind = optionOf(var)
			if kind == "check" then
				if type(value) ~= "boolean" then
					error(var.." is ticked or not: its value in a state is true or false", 0)
				end
			else
				values[var] = checkNumber(varData, value)
			end
			vars[var] = true
		end
	end
	local input = inputOf(build)
	local saved = { }
	for var in pairs(vars) do
		saved[var] = { input[var] }
	end
	local before = fingerprint(build)
	local putBack = keepHistory(build)
	local outputs = { }
	local ok, err = pcall(function()
		for index, values in ipairs(states) do
			for var, kept in pairs(saved) do
				input[var] = kept[1]
			end
			for var, value in pairs(values) do
				input[var] = value
			end
			recalculate(build)
			outputs[index] = capture(build)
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
	if fingerprint(build) ~= before then
		error("the build didn't come back as it was after working out the uptimes: load the build again", 0)
	end
	return outputs
end

-- Run, with each state's numbers in the text that keeps all their digits, for the answer of uptime.run
function Uptime.RunPacked(build, states)
	local outputs = Uptime.Run(build, states)
	for index, numbers in ipairs(outputs) do
		outputs[index] = { main = packed(numbers.main), calcs = packed(numbers.calcs) }
	end
	return jsonArray(outputs)
end

-- --- the average ----------------------------------------------------------------------------------------------------

-- Full DPS's skills, each with the weighted average of its DPS. A skill is known by its name, trigger, part and
-- source, and the how-many-th such skill it is; one that a state hasn't counts as 0 DPS there.
local function weighSkills(parts)
	local rows, byKey = { }, { }
	for _, part in ipairs(parts) do
		local seen = { }
		for _, row in ipairs(part.numbers and part.numbers.SkillDPS or { }) do
			local key = table.concat({ tostring(row.name), tostring(row.trigger), tostring(row.skillPart), tostring(row.source) }, "\0")
			seen[key] = (seen[key] or 0) + 1
			key = key.."\0"..seen[key]
			local entry = byKey[key]
			if not entry then
				entry = { name = row.name, trigger = row.trigger, skillPart = row.skillPart, source = row.source, count = row.count, dps = 0, total = 0 }
				byKey[key] = entry
				t_insert(rows, entry)
			end
			entry.dps = entry.dps + part.weight * row.dps
			entry.total = entry.total + part.weight * row.dps * row.count
			entry.mixed = entry.mixed or row.count ~= entry.count
		end
	end
	for _, entry in ipairs(rows) do
		-- The sidebar shows DPS times count: when the count isn't the same in every state, the average is of that
		if entry.mixed and entry.count ~= 0 then
			entry.dps = entry.total / entry.count
		end
		entry.total, entry.mixed = nil, nil
	end
	return rows
end

-- A copy of `declared`, one of PoB's output tables for the state the build is in, with every per-second number the
-- weighted average of that number in each state. `parts` holds { weight, numbers } per state, `numbers` what `pick`
-- found in the same table in that state (nil when it found nothing). A number that no state has is left out, as
-- PoB leaves it out.
local function weigh(declared, parts, depth)
	local result = { }
	for key, value in pairs(declared) do
		result[key] = value
	end
	local numbers, tables, skills = { }, { }, declared.SkillDPS ~= nil
	for key, value in pairs(declared) do
		if type(key) == "string" then
			if type(value) == "number" and isPerSecond(key) then
				numbers[key] = true
			elseif key ~= "SkillDPS" and isNested(value, depth) then
				tables[key] = true
			end
		end
	end
	for _, part in ipairs(parts) do
		for key, value in pairs(part.numbers or { }) do
			if key == "SkillDPS" then
				skills = true
			elseif type(value) == "number" then
				numbers[key] = true
			end
		end
	end
	for key in pairs(numbers) do
		local sum, any = 0, false
		for _, part in ipairs(parts) do
			local value = part.numbers and part.numbers[key]
			if type(value) == "number" then
				sum, any = sum + part.weight * value, true
			end
		end
		result[key] = any and sum or nil
	end
	for key in pairs(tables) do
		local inner = { }
		for index, part in ipairs(parts) do
			local numbersThere = part.numbers and part.numbers[key]
			inner[index] = { weight = part.weight, numbers = type(numbersThere) == "table" and numbersThere or nil }
		end
		result[key] = weigh(declared[key], inner, depth + 1)
	end
	if skills then
		result.SkillDPS = weighSkills(parts)
	end
	return result
end

-- The Calcs tab's Skill Hit Damage heading is DisplayDamage, text PoB writes from TotalDPS (CalcOffence). In the
-- averaged copy it is written again the same way from the averaged TotalDPS. The "average damage" form is left: it
-- comes from AverageDamage, which isn't per second.
local function rewriteDisplayDamage(output)
	if type(output.DisplayDamage) == "string" and output.DisplayDamage:match(" DPS$") and type(output.TotalDPS) == "number" then
		output.DisplayDamage = formatNumSep(s_format("%.1f", output.TotalDPS)) .. " DPS"
	end
end

-- Runs `work` with `output` (and the minion's part of it) as the output of the calculation `env`, then puts PoB's own
-- back
local function withOutput(env, output, work)
	local player, minion = env.player.output, env.minion and env.minion.output
	env.player.output = output
	if env.minion and output.Minion then
		env.minion.output = output.Minion
	end
	local ok, result = pcall(work)
	env.player.output = player
	if env.minion then
		env.minion.output = minion
	end
	if not ok then
		error(result, 0)
	end
	return result
end

-- For each row of the averaged sidebar, whether its number differs from the one PoB shows for the build as it is.
-- Rows are matched by their label, and the how-many-th row with that label they are.
local function changedRows(plain, averaged)
	local known, seen = { }, { }
	for _, row in ipairs(plain) do
		if row then
			seen[row[1]] = (seen[row[1]] or 0) + 1
			known[row[1].."\0"..seen[row[1]]] = row[2]
		end
	end
	seen = { }
	local marks = { }
	for index, row in ipairs(averaged) do
		local changed = false
		if row and row[2] ~= "" then
			seen[row[1]] = (seen[row[1]] or 0) + 1
			changed = known[row[1].."\0"..seen[row[1]]] ~= row[2]
		end
		marks[index] = changed
	end
	return jsonArray(marks)
end

-- The averaged sections of the Calcs tab, a row with `weighted` = true where a cell differs from PoB's own, and a
-- section with `weightedExtra` where its headline figure does
local function markCalcs(plain, averaged)
	local sections, seenSections = { }, { }
	for _, section in ipairs(plain) do
		seenSections[section.name] = (seenSections[section.name] or 0) + 1
		local rows, seenRows = { }, { }
		for _, row in ipairs(section.rows) do
			if row.label then
				seenRows[row.label] = (seenRows[row.label] or 0) + 1
				rows[row.label.."\0"..seenRows[row.label]] = row
			end
		end
		sections[section.name.."\0"..seenSections[section.name]] = { section = section, rows = rows }
	end
	seenSections = { }
	for _, section in ipairs(averaged) do
		seenSections[section.name] = (seenSections[section.name] or 0) + 1
		local match = sections[section.name.."\0"..seenSections[section.name]]
		if not match or match.section.extra ~= section.extra then
			section.weightedExtra = section.extra ~= nil or nil
		end
		local seenRows = { }
		for _, row in ipairs(section.rows) do
			if row.label then
				seenRows[row.label] = (seenRows[row.label] or 0) + 1
				local other = match and match.rows[row.label.."\0"..seenRows[row.label]]
				local differs = not other or #other.cells ~= #row.cells
				for index, cell in ipairs(row.cells) do
					differs = differs or other.cells[index] ~= cell
				end
				row.weighted = differs or nil
			end
		end
	end
	return averaged
end

-- The build's numbers averaged over the states of Plan. `outputs` has one entry per state, in Plan's order: the
-- numbers uptime.run answered for it, or false for the state the build is in, which this engine reads itself.
-- `statNames` are the stats of the build's summary. Returns
--   { states, uptimes, stats, sidebar, changed, calcs }
-- `stats` the summary's stats, averaged where they are per second; `sidebar` PoB's sidebar with the averaged numbers,
-- and `changed` which of its rows differ from PoB's own; `calcs` the Calcs tab with them (Ext/Engine/Sheet.Calcs), its
-- rows marked as markCalcs says.
function Uptime.Combine(build, outputs, statNames)
	local states = Uptime.Plan(build)
	if #states == 0 then
		error("the build has no uptimes", 0)
	end
	if type(outputs) ~= "table" or #outputs ~= #states then
		error(s_format("uptime.combine needs 'outputs', one for each of the %d states of uptime.plan", #states), 0)
	end
	local own = capture(build)
	local main, calcs = { }, { }
	for index, state in ipairs(states) do
		local numbers = outputs[index]
		if numbers == false then
			if not state.declared then
				error("state "..index.." isn't the one the build is in: it needs the numbers uptime.run gave for it", 0)
			end
			numbers = own
		else
			numbers = { main = unpacked(numbers.main), calcs = unpacked(numbers.calcs) }
		end
		t_insert(main, { weight = state.weight, numbers = numbers.main })
		t_insert(calcs, { weight = state.weight, numbers = numbers.calcs })
	end
	local tab = build.calcsTab
	local averagedMain = weigh(tab.mainEnv.player.output, main, 1)
	local averagedCalcs = weigh(tab.calcsEnv.player.output, calcs, 1)
	rewriteDisplayDamage(averagedCalcs)

	local plainSidebar, plainCalcs = Sheet.Sidebar(build), Sheet.Calcs(build)
	local ok, sidebar = pcall(withOutput, tab.mainEnv, averagedMain, function()
		build:RefreshStatList()
		return Sheet.Sidebar(build)
	end)
	-- PoB's own sidebar again
	build:RefreshStatList()
	if not ok then
		error(sidebar, 0)
	end
	local sections = withOutput(tab.calcsEnv, averagedCalcs, function()
		return Sheet.Calcs(build)
	end)

	local stats = { }
	for _, name in ipairs(statNames or { }) do
		stats[name] = averagedMain[name]
	end
	stats.MinionCombinedDPS = averagedMain.Minion and averagedMain.Minion.CombinedDPS
	return {
		states = #states,
		uptimes = Uptime.List(build),
		stats = stats,
		sidebar = sidebar,
		changed = changedRows(plainSidebar, sidebar),
		calcs = markCalcs(plainCalcs, sections),
	}
end

return Uptime
