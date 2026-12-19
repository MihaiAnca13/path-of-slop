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
	if type(prices) ~= "table" then return nil end
	return tonumber(prices[key] or prices[item.name] or prices[item.title or ""] or prices[tostring(item.id or "")])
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

local function makeRow(kind, name, benefit, cost, costKnown, extra)
	local known = costKnown and cost ~= nil
	local row = {
		kind = kind,
		name = name,
		benefit = benefit,
		cost = known and cost or 0,
		costKnown = known,
	}
	if known and cost > 0 then
		row.ratio = benefit / cost
	elseif known then
		row.ratio = benefit
	end
	for key, value in pairs(extra or { }) do row[key] = value end
	return row
end

local function finishRows(rows, request)
	local budget = tonumber(request.budget)
	for _, row in ipairs(rows) do
		row.eligible = #(row.reasons or { }) == 0
		if budget and budget > 0 and row.costKnown then
			row.withinBudget = row.cost <= budget
			if not row.withinBudget then
				row.eligible = false
				row.reasons = row.reasons or { }
				t_insert(row.reasons, ("costs %s, over the %s budget"):format(tostring(row.cost), tostring(budget)))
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
--   stat (default CombinedDPS), budget?, constraints?, prices?, maxPoints?, limit?
--   includeNodes (default true), includeItems (default true), includeGems (default false)
--   items? = { itemRef... }, slot? for those items
--   candidates? = { { kind = "node", id, cost? } | { kind = "item", item = ref, slot?, cost? } | ... }
--   candidates are ranked together with the automatic ones unless candidatesOnly = true
function Planner.Upgrades(build, request)
	request = type(request) == "table" and request or { }
	local stat = request.stat or "CombinedDPS"
	local constraints = request.constraints or { }
	local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
	if not calcFunc then
		error("PoB has no calculation of the build yet", 0)
	end
	local baseOutput = calcBase or build.calcsTab.mainOutput
	local baseValue = statValue(baseOutput, stat)
	local rows = { }
	local NodePower = LoadModule("Ext/Engine/NodePower")

	local function nodeCandidate(id, cost, explicit)
		local node = build.spec.nodes[tonumber(id)]
		if not node or node.alloc then return end
		local path = node.path
		if not path or #path == 0 then return end
		local pathNodes = { }
		for _, pathNode in ipairs(path) do pathNodes[pathNode] = true end
		local points = #path
		if request.maxPoints and points > request.maxPoints then return end
		local output = calcFunc({ addNodes = pathNodes })
		local value = statValue(output, stat)
		local benefit = value - baseValue
		if benefit <= 0 then return end
		local reasons = constraintCheck(baseOutput, output, constraints, table.concat(node.sd or { }, "\n"))
		local row = makeRow("node", node.dn or ("Node " .. id), benefit, cost or 0, true, {
			id = node.id,
			points = points,
			value = value,
			baseValue = baseValue,
			reasons = jsonArray(reasons),
			detail = table.concat(node.sd or { }, "; "),
		})
		t_insert(rows, row)
	end

	local function itemCandidate(ref, slotName, cost, explicit)
		local item = cleanItem(build, ref)
		if not item then return end
		local text = itemText(item)
		local slots = explicit and slotName and { build.itemsTab.slots[slotName] } or slotsFor(build, item, slotName)
		local key = refKey(ref) or item.name or ""
		local baseCost = cost or (ref and tonumber(ref.cost)) or priceFor(request, item, key)
		local best
		for _, slot in ipairs(slots) do
			if slot then
				local ok, output = pcall(calcFunc, { repSlotName = slot.slotName, repItem = item })
				if ok and output then
					local value = statValue(output, stat)
					local benefit = value - baseValue
					if benefit > 0 then
						local reasons = constraintCheck(baseOutput, output, constraints, text)
						local eligible = #reasons == 0
						local row = makeRow("item", item.name or item.title or "item", benefit, baseCost or 0, baseCost ~= nil, {
							slot = slot.slotName,
							ref = ref,
							itemId = ref and ref.id,
							value = value,
							baseValue = baseValue,
							eligible = eligible,
							reasons = jsonArray(reasons),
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
			if type(candidate) == "table" then
				local kind = candidate.kind
				local cost = tonumber(candidate.cost)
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
				nodeCandidate(candidates[index].id, 0, false)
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
				local item = build.itemsTab.items[id]
				if item and not equipped[id] then
					local key = item:BuildRaw()
					if not seen[key] then
						seen[key] = true
						itemCandidate({ id = id }, nil, priceFor(request, item, "id:" .. tostring(id)), true)
					end
				end
			end
			for _, ref in ipairs(request.items or { }) do
				itemCandidate(ref, request.slot, nil, true)
			end
		end
		if request.includeGems then
			local Gems = LoadModule("Ext/Engine/Gems")
			for groupIndex, group in ipairs(build.skillsTab.socketGroupList) do
				if groupIndex == build.mainSocketGroup then
					for slot = 1, #group.gemList + 1 do
						local ok, candidates = pcall(Gems.Candidates, build, { group = groupIndex, slot = slot })
						if ok and candidates then
							local ok2, result = pcall(Gems.Run, build, { group = groupIndex, slot = slot, kind = candidates.kind, ids = candidates.ids, stat = stat })
							if ok2 and result then
								local shown = 0
								for _, gemRow in ipairs(result.rows) do
									if gemRow.usable and gemRow.value and gemRow.value > (result.base or 0) then
										local gemData = build.data.gems[gemRow.id]
										local benefit = gemRow.value - (result.base or 0)
										local price = type(request.prices) == "table" and tonumber(request.prices[gemRow.id] or request.prices[gemData.name]) or nil
										local reasons = constraintCheck(baseOutput, baseOutput, constraints, gemData.name)
										local warnings = { }
										if constraints.keepResistances or constraints.keepBlock or constraints.keepLife or constraints.keepEHP or constraints.cappedResistances then
											t_insert(warnings, "resistance/defence constraints are only checked for nodes and items")
										end
										t_insert(rows, makeRow("gem", gemData.name, benefit, price or 0, price ~= nil, {
											group = groupIndex,
											slot = slot,
											gemId = gemRow.id,
											value = gemRow.value,
											baseValue = result.base,
											reasons = jsonArray(reasons),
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

	return {
		stat = stat,
		base = baseValue,
		budget = tonumber(request.budget),
		rows = finishRows(rows, request),
	}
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
