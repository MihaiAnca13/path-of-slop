-- Path of Building (fork)
--
-- Module: Engine / Setups
-- Named whole-build setups: gear, gems, passive tree, configuration, uptimes and combat profile together, saved in
-- the build file's own <SlopSetups> section (PoB's classic window skips it). Switching a setup applies every part
-- through Parts.Apply, so one undo step takes it back and the engines stay in step.
--
local dkjson = require("dkjson")
local Parts = LoadModule("Ext/Engine/Parts")

local Setups = { }

Setups.SECTION = "SlopSetups"

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

local function statsOf(build)
	local output = build.calcsTab.mainOutput or { }
	local stats = { }
	for _, name in ipairs({ "Life", "EnergyShield", "Mana", "Spirit", "Armour", "Evasion", "TotalEHP", "CombinedDPS", "FullDPS", "TotalDPS" }) do
		if type(output[name]) == "number" and output[name] == output[name] then
			stats[name] = output[name]
		end
	end
	return stats
end

local function attachSaver(build)
	if not build.savers then
		return
	end
	local state = build.slopSetups
	if not state or #state.order == 0 then
		build.savers[Setups.SECTION] = nil
		return
	end
	build.savers[Setups.SECTION] = {
		Save = function(_, xml)
			xml.attrib = { active = state.active or "" }
			for _, name in ipairs(state.order) do
				local setup = state.setups[name]
				if setup then
					local ok, data = pcall(dkjson.encode, setup.parts)
					table.insert(xml, {
						elem = "Setup",
						attrib = {
							name = name,
							stats = dkjson.encode(setup.stats or { }),
							data = ok and data or "",
						},
					})
				end
			end
		end,
	}
end

-- Reads the setups of a build that was just loaded.
function Setups.Attach(build)
	local state = { active = nil, order = { }, setups = { } }
	for _, node in ipairs(build.xmlSectionList or { }) do
		if node.elem == Setups.SECTION then
			state.active = node.attrib and node.attrib.active ~= "" and node.attrib.active or nil
			for _, child in ipairs(node) do
				if type(child) == "table" and child.elem == "Setup" and child.attrib and child.attrib.name then
					local ok, parts = pcall(dkjson.decode, child.attrib.data or "")
					if ok and type(parts) == "table" then
						local stats = { }
						local okStats, decoded = pcall(dkjson.decode, child.attrib.stats or "{}")
						if okStats and type(decoded) == "table" then
							stats = decoded
						end
						local name = tostring(child.attrib.name)
						if not state.setups[name] then
							table.insert(state.order, name)
						end
						state.setups[name] = { parts = parts, stats = stats }
					end
				end
			end
		end
	end
	build.slopSetups = state
	attachSaver(build)
end

local function checkedName(name)
	if type(name) ~= "string" then
		error("a setup needs a name", 0)
	end
	name = name:gsub("^%s+", ""):gsub("%s+$", "")
	if name == "" or #name > 60 then
		error("a setup name is 1 to 60 characters", 0)
	end
	return name
end

function Setups.List(build)
	local state = build.slopSetups or { order = { }, setups = { } }
	local rows = { }
	for _, name in ipairs(state.order) do
		local setup = state.setups[name]
		if setup then
			table.insert(rows, {
				name = name,
				active = name == state.active,
				stats = setup.stats or { },
			})
		end
	end
	return { setups = jsonArray(rows), active = state.active }
end

-- Saves the open build as `name`, or copies an existing setup named `from`.
function Setups.Save(build, name, from)
	name = checkedName(name)
	local state = build.slopSetups or { active = nil, order = { }, setups = { } }
	build.slopSetups = state
	local parts
	if from ~= nil and from ~= "" then
		local source = state.setups[from]
		if not source then
			error("there is no setup named " .. tostring(from), 0)
		end
		local ok, copy = pcall(dkjson.decode, dkjson.encode(source.parts))
		if not ok or type(copy) ~= "table" then
			error("couldn't copy setup " .. tostring(from), 0)
		end
		parts = copy
	else
		parts = Parts.Snapshot(build)
	end
	if not state.setups[name] then
		table.insert(state.order, name)
	end
	state.setups[name] = { parts = parts, stats = from and state.setups[from] and state.setups[from].stats or statsOf(build) }
	if from == nil then
		state.active = name
	end
	attachSaver(build)
	return Setups.List(build)
end

function Setups.Apply(build, name)
	local state = build.slopSetups
	local setup = state and state.setups[name]
	if not setup then
		error("there is no setup named " .. tostring(name), 0)
	end
	local errors = Parts.Apply(build, setup.parts)
	state.active = name
	attachSaver(build)
	return errors
end

function Setups.Delete(build, name)
	local state = build.slopSetups
	if not state or not state.setups[name] then
		error("there is no setup named " .. tostring(name), 0)
	end
	for index, entry in ipairs(state.order) do
		if entry == name then
			table.remove(state.order, index)
			break
		end
	end
	state.setups[name] = nil
	if state.active == name then
		state.active = nil
	end
	attachSaver(build)
	return Setups.List(build)
end

-- The saved parts of a setup, or nil
function Setups.Parts(build, name)
	local state = build.slopSetups
	return state and state.setups[name] and state.setups[name].parts or nil
end

return Setups
