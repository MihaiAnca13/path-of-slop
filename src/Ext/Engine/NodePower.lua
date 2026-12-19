-- Path of Building (fork)
--
-- Module: Engine / NodePower
-- Splits PoB's node power calculation into slices, so that several engine instances (one per CPU core) can each
-- work out a share of the passive tree at the same time.
--
-- The calculation itself is upstream's CalcsTab:PowerBuilder, unchanged: a slice only hides the other nodes from
-- it. PowerBuilder only queues the whole-path calculations (upstream shows them lazily in the power report), so
-- each slice also runs upstream's CalcsTab:PathPowerBuilder to the end. The numbers are therefore PoB's own. spec/System/TestEngineNodePower_spec.lua checks that.
--
local m_max = math.max
local t_insert = table.insert
local t_sort = table.sort

local NodePower = { }

NodePower.MAX_FIELDS = { "singleStat", "offence", "offencePerPoint", "defence", "defencePerPoint" }

-- A whole-tree run makes about 560 MB of garbage in one engine, and LuaJIT's collector doesn't keep up with compiled
-- code that allocates this fast: the heap grows to about four times what is alive. An engine process never gives
-- that memory back to the system, so each engine would stay that big. Instead the run is driven from here: it
-- collects whenever the heap has grown by this much since the last collection. At 128 MB a run costs 4 collections
-- (about 0.1 s each) and an engine peaks 0.4 GB instead of 0.77 GB; smaller slices (more engines) rarely reach it.
NodePower.GARBAGE_LIMIT_MB = 128

-- Runs a PoB builder coroutine (PowerBuilder) to its end, collecting garbage between its steps as above.
-- PoB's builders yield when GetTime says 100 ms have gone by; headless, the clock doesn't move, so they would never
-- yield and there would be no step to collect between. A clock that moves on at every call makes them yield after
-- every node. The clock is only replaced for the length of the run.
local function runBuilder(builder, ...)
	local realGetTime, now = GetTime, 0
	GetTime = function()
		now = now + 101
		return now
	end
	local limit = NodePower.GARBAGE_LIMIT_MB * 1024
	local ceiling = collectgarbage("count") + limit
	local ok, err = true, nil
	while ok and coroutine.status(builder) ~= "dead" do
		ok, err = coroutine.resume(builder, ...)
		if collectgarbage("count") > ceiling then
			collectgarbage("collect")
			ceiling = collectgarbage("count") + limit
		end
	end
	GetTime = realGetTime
	return ok, err
end

-- Node ids are numbers, but sort mixed types anyway, numbers first
local function idLess(a, b)
	local typeA, typeB = type(a), type(b)
	if typeA ~= typeB then
		return typeA == "number"
	end
	return a < b
end

-- The entry of data.powerStatList for a stat name ("Life", "CombinedDPS", "FullDPS"...).
-- nil or "" is the combined offence/defence view, which has no entry of its own here.
function NodePower.FindStat(stat)
	if stat == nil or stat == "" then
		return nil
	end
	for _, entry in ipairs(data.powerStatList) do
		if entry.stat == stat and not entry.ignoreForNodes then
			return entry
		end
	end
	error("unknown power stat '"..tostring(stat).."'", 0)
end

-- Divides every node of the tree that has modifiers over `sliceCount` lists of node ids.
-- * Nodes with the same modifiers go to the same slice: PowerBuilder calculates each distinct set once.
-- * A single stat also calculates the path to every node, so there a slice's load grows with its node count.
-- The result depends only on node ids, never on table order. Still, make the plan in one engine and hand its
-- lists to the others, so that every engine works from the same plan.
function NodePower.Plan(build, sliceCount, stat)
	local perNode = NodePower.FindStat(stat) ~= nil
	local groups, groupByKey = { }, { }
	for nodeId, node in pairs(build.spec.nodes) do
		if node.modKey ~= "" then
			local group = groupByKey[node.modKey]
			if not group then
				group = { ids = { }, first = nodeId, adds = 0, removes = 0, paths = 0 }
				groupByKey[node.modKey] = group
				t_insert(groups, group)
			end
			t_insert(group.ids, nodeId)
			if idLess(nodeId, group.first) then
				group.first = nodeId
			end
			if node.alloc then
				group.removes = 1
			else
				group.adds = 1
			end
			if not node.ascendancyName then
				group.paths = group.paths + 1
			end
		end
	end
	for _, group in ipairs(groups) do
		t_sort(group.ids, idLess)
		group.cost = group.adds + (perNode and (group.removes + group.paths) or 0)
	end
	-- Largest first, each to the slice with the least work so far
	t_sort(groups, function(a, b)
		if a.cost ~= b.cost then
			return a.cost > b.cost
		end
		return idLess(a.first, b.first)
	end)
	local slices, load = { }, { }
	for i = 1, sliceCount do
		slices[i], load[i] = { }, 0
	end
	for _, group in ipairs(groups) do
		local best = 1
		for i = 2, sliceCount do
			if load[i] < load[best] then
				best = i
			end
		end
		for _, nodeId in ipairs(group.ids) do
			t_insert(slices[best], nodeId)
		end
		load[best] = load[best] + group.cost
	end
	return slices
end

-- Runs upstream's PowerBuilder over the nodes in `ids` only.
-- opts.stat: stat name, or nil for combined offence/defence.
-- opts.maxDepth: only nodes at most this many points away (nil = all).
-- opts.cluster: also work out the cluster notables; set it for one slice only.
-- Returns { nodes = { { id, name, type, ascendancy, alloc, distance, singleStat, pathPower, offence, defence }, ... }, powerMax = { ... } }.
function NodePower.RunSlice(build, ids, opts)
	local Combat = LoadModule("Ext/Engine/Combat")
	local profile = Combat.Get(build)
	local states = Combat.States(build, profile)
	local function runOnce()
		local calcsTab, spec = build.calcsTab, build.spec
		local allNodes = spec.nodes
		-- PowerBuilder walks the tree with pairs(), which sees only the slice; lookups by id still reach every node
		local slice = setmetatable({ }, { __index = allNodes })
		for _, nodeId in ipairs(ids) do
			if not allNodes[nodeId] then
				error("node "..tostring(nodeId).." is not in this tree: the engines hold different builds", 0)
			end
			slice[nodeId] = allNodes[nodeId]
		end

		local savedStat, savedDepth, savedMax = calcsTab.powerStat, calcsTab.nodePowerMaxDepth, calcsTab.powerMax
		local savedInit, savedCluster = calcsTab.powerBuilderInitialized, spec.tree.clusterNodeMap
		local savedQueue = calcsTab.pathPowerQueue
		calcsTab.pathPowerQueue = nil
		calcsTab.powerStat = NodePower.FindStat(opts.stat)
		calcsTab.nodePowerMaxDepth = opts.maxDepth
		calcsTab.powerMax = nil
		spec.nodes = slice
		if not opts.cluster then
			spec.tree.clusterNodeMap = { }
		end

		-- PowerBuilder yields when it runs inside a coroutine, so give it one and run it to the end
		local builder = coroutine.create(calcsTab.PowerBuilder)
		local ok, err = runBuilder(builder, calcsTab)
		-- The queued path calculations only read the queue, not the tree, so they can run after PowerBuilder
		if ok and calcsTab.pathPowerQueue then
			ok, err = runBuilder(coroutine.create(calcsTab.PathPowerBuilder), calcsTab)
		end
		local powerMax = calcsTab.powerMax

		spec.nodes = allNodes
		spec.tree.clusterNodeMap = savedCluster
		calcsTab.powerStat, calcsTab.nodePowerMaxDepth, calcsTab.powerMax = savedStat, savedDepth, savedMax
		calcsTab.powerBuilderInitialized = savedInit
		calcsTab.pathPowerQueue = savedQueue
		if not ok then
			error(err, 0)
		end

		local result = { nodes = { }, powerMax = { } }
		for _, field in ipairs(NodePower.MAX_FIELDS) do
			result.powerMax[field] = powerMax[field]
		end
		for _, nodeId in ipairs(ids) do
			local node = allNodes[nodeId]
			local power = node.power
			if next(power) ~= nil then
				t_insert(result.nodes, {
					id = nodeId,
					name = node.dn,
					type = node.type,
					ascendancy = node.ascendancyName,
					alloc = node.alloc and true or false,
					distance = power.distance,
					singleStat = power.singleStat,
					pathPower = power.pathPower,
					offence = power.offence,
					defence = power.defence,
				})
			end
		end
		if opts.cluster then
			for name, node in pairs(savedCluster) do
				if node.power and next(node.power) ~= nil then
					result.cluster = result.cluster or { }
					t_insert(result.cluster, { name = name, singleStat = node.power.singleStat })
				end
			end
		end
		return result
	end

	if #states == 1 and next(states[1].values) == nil then
		return runOnce()
	end
	local weights = { }
	local results = Combat.WithStates(build, profile, function(_, weight, index)
		weights[index] = weight
		return runOnce()
	end)
	local merged = { nodes = { }, powerMax = { } }
	for _, field in ipairs(NodePower.MAX_FIELDS) do
		merged.powerMax[field] = 0
	end
	local byId, order, clusterOrder, clusterByName = { }, { }, { }, { }
	for index, result in ipairs(results) do
		local weight = weights[index] or 1
		for _, entry in ipairs(result.nodes) do
			local target = byId[entry.id]
			if not target then
				target = {
					id = entry.id, name = entry.name, type = entry.type, ascendancy = entry.ascendancy,
					alloc = entry.alloc, distance = entry.distance,
				}
				byId[entry.id] = target
				t_insert(order, target)
			end
			for _, field in ipairs({ "singleStat", "pathPower", "offence", "defence" }) do
				if entry[field] ~= nil then
					target[field] = (target[field] or 0) + weight * entry[field]
				end
			end
		end
		for _, field in ipairs(NodePower.MAX_FIELDS) do
			merged.powerMax[field] = merged.powerMax[field] + weight * (result.powerMax[field] or 0)
		end
		for _, entry in ipairs(result.cluster or { }) do
			local target = clusterByName[entry.name]
			if not target then
				target = { name = entry.name }
				clusterByName[entry.name] = target
				t_insert(clusterOrder, target)
			end
			if entry.singleStat ~= nil then
				target.singleStat = (target.singleStat or 0) + weight * entry.singleStat
			end
		end
	end
	merged.nodes = order
	if #clusterOrder > 0 then
		merged.cluster = clusterOrder
	end
	return merged
end

-- The whole tree in this one engine
function NodePower.RunAll(build, opts)
	local runOpts = { cluster = true }
	for key, value in pairs(opts or { }) do
		runOpts[key] = value
	end
	return NodePower.RunSlice(build, NodePower.Plan(build, 1, runOpts.stat)[1], runOpts)
end

-- Joins the results of all slices into one. A node that turns up twice means the slices overlapped.
function NodePower.Merge(results)
	local merged = { nodes = { }, powerMax = { } }
	for _, field in ipairs(NodePower.MAX_FIELDS) do
		merged.powerMax[field] = 0
	end
	local seen = { }
	for _, result in ipairs(results) do
		for _, entry in ipairs(result.nodes) do
			if seen[entry.id] then
				error("node "..tostring(entry.id).." is in more than one slice", 0)
			end
			seen[entry.id] = true
			t_insert(merged.nodes, entry)
		end
		for _, field in ipairs(NodePower.MAX_FIELDS) do
			merged.powerMax[field] = m_max(merged.powerMax[field], result.powerMax[field] or 0)
		end
		if result.cluster then
			merged.cluster = result.cluster
		end
	end
	t_sort(merged.nodes, function(a, b)
		return idLess(a.id, b.id)
	end)
	return merged
end

return NodePower
