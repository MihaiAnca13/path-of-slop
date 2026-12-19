-- Fork feature: Ext/Engine. A gem picker must rank gems as PoB's own gem list does, put in what it promises, change
-- gems as PoB's gem boxes do, and undo edits to the tree, the skills and the configuration in the order they came.
describe("Engine gems", function()
	local dkjson = require("dkjson")
	local Engine
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"
	-- A node of the fixture's ascendancy that grants a skill: Loyal Hellhound, Summon Infernal Hound
	local HOUND = 17754

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(tbl)
		local answer = request(tbl)
		assert.is_true(answer.ok, answer.error)
		return answer
	end

	local function refused(tbl)
		local answer = request(tbl)
		assert.is_false(answer.ok)
		return answer.error
	end

	-- Numbers come through JSON with 14 significant digits
	local function near(expected, actual, what)
		assert.is_true(math.abs(expected - actual) <= 1e-12 * math.max(1, math.abs(expected)), tostring(what or "")..": "..tostring(actual).." is not "..tostring(expected))
	end

	-- The main skill group and the new socket after its gems
	local function newSocket()
		local index = build.mainSocketGroup
		return index, #build.skillsTab.socketGroupList[index].gemList + 1
	end

	local function rank(group, slot, options)
		options = options or { }
		local candidates = ok({ cmd = "gems.candidates", group = group, slot = slot, kind = options.kind, stat = options.stat, level = options.level, measure = options.measure })
		local run = ok({ cmd = "gems.run", group = group, slot = slot, kind = candidates.kind, ids = options.ids or candidates.ids, stat = options.stat, level = options.level, measure = options.measure })
		return candidates, run
	end

	local function rowsById(rows)
		local byId = { }
		for _, row in ipairs(rows) do
			byId[row.id] = row
		end
		return byId
	end

	-- What upstream's gem box at the socket works out when its list drops down: the values of every gem it calculated,
	-- and the supports that can support the group in the order its list shows them
	local function upstream(group, slot, stat)
		local tab = build.skillsTab
		tab:SetDisplayGroup(tab.socketGroupList[group])
		tab.sortGemsByDPS = true
		tab.sortGemsByDPSField = stat or tab.sortGemsByDPSField
		local box = tab.gemSlots[slot].nameSpec
		box.searchStr = ""
		box.sortCache = nil
		box:UpdateSortCache()
		local builder = coroutine.create(box.DPSBuilder)
		while coroutine.status(builder) ~= "dead" do
			local resumed, err = coroutine.resume(builder, box)
			assert.is_true(resumed, err)
		end
		local list = { }
		for key, gemData in pairs(box.gems) do
			if gemData.grantedEffect.support and box.sortCache.canSupport[key] and box:FilterSupport(key, gemData) then
				table.insert(list, key)
			end
		end
		box:SortGemList(list)
		return box.sortCache, list
	end

	-- The gem a user picks in the gem box of a slot of the shown group, as PoB's list hands it over
	local function pick(slot, gemId)
		local box = build.skillsTab.gemSlots[slot].nameSpec
		box:PopulateGemList()
		box.initialBuf = box.buf
		wipeTable(box.list)
		box.list[1] = "Default:"..gemId
		box.selIndex = 1
		box:SetText(build.data.gems[gemId].name)
		box:UpdateGem(false, true)
	end

	local function recalculate()
		build.buildFlag = true
		runCallback("OnFrame")
	end

	-- An unallocated notable of the main tree that is `points` or more away
	local function farNotable(points)
		local tree = ok({ cmd = "tree" })
		local typeOf = { }
		for _, node in ipairs(tree.nodes) do
			typeOf[node.id] = node
		end
		for _, entry in ipairs(tree.state.reach) do
			local node = typeOf[entry[1]]
			if entry[2] >= points and node.type == "Notable" and not node.ascendancy then
				return entry[1]
			end
		end
		error("the fixture has no notable "..points.." points away")
	end

	-- The fixture with a focus of 200% increased Spell Damage in the second weapon set and skill group 2 used in that set
	-- only, saved and loaded so that the engine's history starts there: group 2's skill is worked out with other items
	-- than the main skill's (group 1, in both sets)
	local function loadWithSwapFocus()
		local item = new("Item"):Item("Rarity: RARE\nSwap Focus\nTwig Focus\nItem Level: 60\nImplicits: 0\n200% increased Spell Damage")
		item:NormaliseQuality()
		build.itemsTab:AddItem(item, true)
		build.itemsTab.slots["Weapon 2 Swap"]:SetSelItemId(item.id)
		build.itemsTab:PopulateSlots()
		local group = build.skillsTab.socketGroupList[2]
		group.set1, group.set2 = false, true
		recalculate()
		ok({ cmd = "load", xml = ok({ cmd = "save" }).xml, name = "Engine fixture" })
		local tab = build.skillsTab
		assert.are.equal(1, build.mainSocketGroup)
		assert.are.equal(1, tab:GetSocketGroupWeaponSet(tab.socketGroupList[1]))
		assert.are.equal(2, tab:GetSocketGroupWeaponSet(tab.socketGroupList[2]))
	end

	-- A lineage support PoB's gem boxes offer: PoB warns when a build has more than one of it
	local function lineageSupport()
		local ids = { }
		for id, gemData in pairs(build.data.gems) do
			local effect = gemData.grantedEffect
			if effect.support and effect.isLineage and not effect.fromItem and not effect.fromTree then
				table.insert(ids, id)
			end
		end
		table.sort(ids)
		assert.is_truthy(ids[1])
		return ids[1]
	end

	-- The same lineage support at the end of skill groups 1 and 2
	local function twoLineageSupports()
		local support = lineageSupport()
		local list = build.skillsTab.socketGroupList
		ok({ cmd = "skills.setGem", group = 1, slot = #list[1].gemList + 1, gemId = support })
		return ok({ cmd = "skills.setGem", group = 2, slot = #list[2].gemList + 1, gemId = support })
	end

	local function gemNamed(name)
		for id, gemData in pairs(build.data.gems) do
			if gemData.name == name and not gemData.grantedEffect.fromItem and not gemData.grantedEffect.fromTree then
				return id
			end
		end
		error("PoB has no gem "..name)
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
	end)

	it("lists every gem PoB knows and the stats a ranking can be by", function()
		local catalog = ok({ cmd = "gems.catalog" })
		local count = 0
		for _ in pairs(build.data.gems) do
			count = count + 1
		end
		assert.are.equal(count, #catalog.gems)
		local kinds = { }
		for _, gem in ipairs(catalog.gems) do
			local real = build.data.gems[gem.id]
			assert.are.equal(real.name, gem.name)
			assert.are.equal(real.gameId, gem.gameId)
			assert.are.equal(real.grantedEffect.support and true or false, gem.kind == "support")
			assert.is_table(gem.tags)
			kinds[gem.kind] = (kinds[gem.kind] or 0) + 1
		end
		assert.is_true(kinds.active > 0 and kinds.support > 0 and kinds.spirit > 0)
		assert.are.equal(#build.skillsTab.controls.sortGemsByDPSFieldControl.list, #catalog.stats)
		assert.are.equal(build.skillsTab.sortGemsByDPSField, catalog.stat)
	end)

	it("ranks supports as PoB's gem list does, for a new socket and in place of a support", function()
		local group, slot = newSocket()
		for _, socket in ipairs({ slot, 2 }) do
			for _, stat in ipairs({ build.skillsTab.sortGemsByDPSField, "AverageDamage" }) do
				ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
				local candidates, run = rank(group, socket, { stat = stat })
				assert.are.equal("support", candidates.kind)
				assert.are.equal(stat, run.stat)
				assert.are.equal("main", run.measure)

				local sortCache, list = upstream(group, socket, stat)
				near(sortCache.baseDPS, candidates.base)
				near(sortCache.baseDPS, run.base)
				assert.are.equal(#list, #candidates.canSupport)
				-- Every support upstream calculates has its value, and the usable rows come in the order of its list
				local byId = rowsById(run.rows)
				for index, key in ipairs(list) do
					local row = byId[key:gsub("^Default:", "")]
					assert.is_truthy(row, key.." is missing")
					assert.is_true(row.usable)
					near(sortCache.dps[key], row.value, key)
					near(sortCache.dps[key], run.rows[index].value, index)
				end
				assert.is_true(run.rows[1].value > run.base)
			end
		end
	end)

	it("ranks active gems as PoB's gem list does where it works them out", function()
		local group = build.mainSocketGroup
		local stat = build.skillsTab.sortGemsByDPSField
		local candidates, run = rank(group, 1)
		assert.are.equal("active", candidates.kind)
		local sortCache = upstream(group, 1, stat)
		near(sortCache.baseDPS, run.base)
		-- Upstream's list works out the active gems with an effect on other skills (auras, buffs...); every other active
		-- gem there shows the base, so the rest are checked by putting them in (below)
		local byId = rowsById(run.rows)
		local compared = 0
		for key, gemData in pairs(build.skillsTab.gemSlots[1].nameSpec.gems) do
			if not gemData.grantedEffect.support and gemData.grantedEffect.hasGlobalEffect and byId[gemData.id] then
				near(sortCache.dps[key], byId[gemData.id].value, key)
				compared = compared + 1
			end
		end
		assert.is_true(compared > 0)
	end)

	it("gives the build the value it promised when the best gem goes in", function()
		local group, slot = newSocket()
		local stat = build.skillsTab.sortGemsByDPSField
		local _, run = rank(group, slot)
		local best = run.rows[1]
		assert.is_true(best.usable)
		local answer = ok({ cmd = "skills.setGem", group = group, slot = slot, gemId = best.id })
		assert.are.equal(best.id, build.skillsTab.socketGroupList[group].gemList[slot].gemData.id)
		near(build.calcsTab.mainOutput[stat], best.value)
		near(build.calcsTab.mainOutput.CombinedDPS, answer.summary.stats.CombinedDPS)
	end)

	it("gives the build the value it promised for each of the best three, in any socket, at any level, either measure", function()
		local group, slot = newSocket()
		local stat = build.skillsTab.sortGemsByDPSField
		-- A group that isn't the main skill, and the new socket after its gems
		local other = group == 1 and 2 or 1
		local otherSlot = #build.skillsTab.socketGroupList[other].gemList + 1
		local cases = {
			{ group = group, slot = 2 },
			{ group = group, slot = 1 },
			{ group = "new" },
			{ group = group, slot = 1, level = "character" },
			{ group = group, slot = 1, level = 5, current = true },
			{ group = other, slot = otherSlot, measure = "group" },
			{ group = other, slot = 1, measure = "group", level = "max" },
			{ group = "new", measure = "group" },
		}
		local xml = ok({ cmd = "save" }).xml
		for _, case in ipairs(cases) do
			local what = tostring(case.group).."/"..tostring(case.slot).."/"..tostring(case.level).."/"..tostring(case.measure)
			local candidates, run = rank(case.group, case.slot, case)
			assert.are.equal(case.measure or "main", run.measure)
			local rows = { run.rows[1], run.rows[2], run.rows[3] }
			if case.current then
				-- The gem in the socket at another level goes in through the level box
				for _, row in ipairs(run.rows) do
					if row.id == candidates.current then
						table.insert(rows, row)
					end
				end
				assert.are.equal(4, #rows)
			end
			for _, row in ipairs(rows) do
				assert.is_true(row.usable, what)
				local edits = 1
				local answer = ok({ cmd = "skills.setGem", group = case.group, slot = case.slot, gemId = row.id, level = case.level })
				if case.measure == "group" then
					answer = ok({ cmd = "skills.main", index = case.group == "new" and #build.skillsTab.socketGroupList or case.group })
					edits = 2
				end
				near(row.value, answer.summary.stats[stat], what.." "..row.id)
				for _ = 1, edits do
					ok({ cmd = "undo" })
				end
				assert.are.equal(xml, ok({ cmd = "save" }).xml, what)
			end
		end
		-- A group that isn't the main skill gets its own numbers only when measured as a group
		local _, asMain = rank(other, otherSlot)
		local _, asGroup = rank(other, otherSlot, { measure = "group" })
		near(build.calcsTab.mainOutput[stat], asMain.base)
		assert.are_not.equal(asMain.base, asGroup.base)
		assert.is_true(asGroup.rows[1].value > asGroup.base)
	end)

	it("gives the build the value it promised when PoB's gem level setting corrupts the gems it puts in", function()
		-- PoB's gem box makes a gem it puts in corrupted (+1 level) with this setting, also in place of another gem
		build.skillsTab.defaultGemLevel = "corruptedMaximum"
		local group, slot = newSocket()
		local stat = build.skillsTab.sortGemsByDPSField
		local base = build.calcsTab.mainOutput[stat]
		local tab = build.skillsTab
		for _, socket in ipairs({ { slot = 1 }, { slot = 2 }, { slot = slot }, { slot = 1, level = "current" } }) do
			local what = socket.slot.."/"..tostring(socket.level)
			local candidates, run = rank(group, socket.slot, socket)
			for index = 1, 3 do
				local row = run.rows[index]
				assert.is_true(row.usable, what)
				local answer = ok({ cmd = "skills.setGem", group = group, slot = socket.slot, gemId = row.id, level = socket.level })
				local gem = tab.socketGroupList[group].gemList[socket.slot]
				assert.are.equal(row.id, gem.gemData.id)
				if not gem.gemData.grantedEffect.plusVersionOf then
					assert.is_true(gem.corrupted and gem.corruptLevel == 1, what.." "..row.id)
				end
				near(row.value, answer.summary.stats[stat], what.." "..row.id)
				ok({ cmd = "undo" })
			end
			-- The gem in the socket, at its own level, stays as it is
			if socket.level == "current" then
				near(base, rowsById(run.rows)[candidates.current].value, what)
			end
		end
		-- The tooltip of a gem shows it as it goes in
		local said = false
		for _, line in pairs(ok({ cmd = "gems.tooltip", gemId = gemNamed("Spark") }).lines) do
			said = said or type(line) == "table" and line[1]:find("+1 Level from Corruption", 1, true) ~= nil
		end
		assert.is_true(said)
	end)

	it("works each ranking out with the items of its own weapon set, whatever was ranked before", function()
		loadWithSwapFocus()
		local stat = build.skillsTab.sortGemsByDPSField
		-- Each ranking right after a rebuild: on a calculator no ranking has used yet
		local function first(group, slot, options)
			ok({ cmd = "skills.main", index = build.mainSocketGroup })
			local _, run = rank(group, slot, options)
			return rowsById(run.rows)
		end
		local cases = {
			{ group = 1, slot = 1 },
			{ group = 2, slot = 1, measure = "group" },
			{ group = 1, slot = 3 },
			{ group = 2, slot = #build.skillsTab.socketGroupList[2].gemList + 1, measure = "group" },
		}
		for _, case in ipairs(cases) do
			case.rows = first(case.group, case.slot, case)
		end
		-- One after another without a rebuild, both ways round
		ok({ cmd = "skills.main", index = build.mainSocketGroup })
		for _, order in ipairs({ { 2, 1, 4, 3 }, { 1, 2, 3, 4 } }) do
			for _, index in ipairs(order) do
				local case = cases[index]
				local _, run = rank(case.group, case.slot, case)
				for _, row in ipairs(run.rows) do
					assert.are.same(case.rows[row.id], row, case.group.."/"..case.slot)
				end
			end
		end
		-- And the build gets what they promised
		local xml = ok({ cmd = "save" }).xml
		for index = 1, 2 do
			local case = cases[index]
			local _, run = rank(case.group, case.slot, case)
			local best = run.rows[1]
			local answer = ok({ cmd = "skills.setGem", group = case.group, slot = case.slot, gemId = best.id })
			local edits = 1
			if case.measure == "group" then
				answer = ok({ cmd = "skills.main", index = case.group })
				edits = 2
			end
			near(best.value, answer.summary.stats[stat], case.group.."/"..case.slot.." "..best.id)
			for _ = 1, edits do
				ok({ cmd = "undo" })
			end
			assert.are.equal(xml, ok({ cmd = "save" }).xml)
		end
	end)

	it("says so loudly when upstream's gem list no longer works gems out as this engine expects", function()
		local GemSelect = common.classes.GemSelectControl
		local original = GemSelect.CalcOutputWithThisGem
		local summary = ok({ cmd = "summary" }).summary
		local xml = ok({ cmd = "save" }).xml
		local group = build.mainSocketGroup
		local candidates = ok({ cmd = "gems.candidates", group = group, slot = 1 })
		-- A gem list that works its numbers out some other way, without a calculation the engine can see
		GemSelect.CalcOutputWithThisGem = function()
			return { }, { }
		end
		local answer = request({ cmd = "gems.run", group = group, slot = 1, kind = candidates.kind, ids = { candidates.ids[1] } })
		GemSelect.CalcOutputWithThisGem = original
		assert.is_false(answer.ok)
		assert.matches("without a calculation this engine can see: upstream's gem list has changed", answer.error)
		assert.are.same(summary, ok({ cmd = "summary" }).summary)
		assert.are.equal(xml, ok({ cmd = "save" }).xml)
		assert.is_truthy(ok({ cmd = "gems.run", group = group, slot = 1, kind = candidates.kind, ids = { candidates.ids[1] } }).rows[1])
	end)

	it("puts a gem whose number isn't finite after those with one, as the engine pool does", function()
		local GemSelect = common.classes.GemSelectControl
		local original = GemSelect.CalcOutputWithThisGem
		local group, slot = newSocket()
		local stat = build.skillsTab.sortGemsByDPSField
		local candidates = ok({ cmd = "gems.candidates", group = group, slot = slot })
		local endless = candidates.canSupport[1]
		GemSelect.CalcOutputWithThisGem = function(self, calcFunc, gemData, ...)
			local output, gemInstance = original(self, calcFunc, gemData, ...)
			if gemData.id == endless then
				output = setmetatable({ [stat] = math.huge }, { __index = output })
			end
			return output, gemInstance
		end
		local answer = request({ cmd = "gems.run", group = group, slot = slot, kind = candidates.kind, ids = candidates.ids })
		GemSelect.CalcOutputWithThisGem = original
		assert.is_true(answer.ok, answer.error)
		local seen = false
		for _, row in ipairs(answer.rows) do
			if row.id == endless then
				assert.is_true(row.usable)
				assert.is_nil(row.value)
				seen = true
			elseif row.usable then
				-- Every usable row with a value comes before it
				assert.is_false(seen, row.id)
			else
				assert.is_true(seen, row.id)
			end
		end
		assert.is_true(seen)
	end)

	it("gives the same rows for any slice of the candidates, in any order", function()
		loadWithSwapFocus()
		local group, slot = newSocket()
		-- The main skill's new socket, and group 2's measured as a group, with other items: each whole ranking on a
		-- calculator no ranking has used yet
		local sockets = {
			{ group = group, slot = slot },
			{ group = 2, slot = #build.skillsTab.socketGroupList[2].gemList + 1, measure = "group" },
		}
		for _, socket in ipairs(sockets) do
			ok({ cmd = "skills.main", index = build.mainSocketGroup })
			local candidates, whole = rank(socket.group, socket.slot, socket)
			socket.ids, socket.byId, socket.seen = candidates.ids, rowsById(whole.rows), 0
		end
		-- Slices of both in turn, group 2's first, each backwards
		for start = 3, 1, -1 do
			for index = #sockets, 1, -1 do
				local socket = sockets[index]
				local ids = { }
				for at = #socket.ids - start + 1, 1, -3 do
					table.insert(ids, socket.ids[at])
				end
				local _, part = rank(socket.group, socket.slot, { ids = ids, measure = socket.measure })
				assert.are.equal(#ids, #part.rows)
				for _, row in ipairs(part.rows) do
					assert.are.same(socket.byId[row.id], row, socket.group.."/"..socket.slot)
					socket.seen = socket.seen + 1
				end
			end
		end
		for _, socket in ipairs(sockets) do
			assert.are.equal(#socket.ids, socket.seen)
		end
	end)

	it("gives a gem PoB makes no skill of the same value whatever was worked out before it", function()
		-- PoB's fast pass would leave it the skill, and so the number, of the gem before it (Ext/Engine/Gems.lua)
		local group = build.mainSocketGroup
		local options = { stat = "AverageDamage" }
		local _, whole = rank(group, 1, options)
		local best, none = whole.rows[1], nil
		for _, row in ipairs(whole.rows) do
			if row.reason == "PoB makes no skill of it in this group" then
				none = row
				break
			end
		end
		assert.is_true(best.usable)
		assert.is_truthy(none, "PoB makes a skill of every active gem now: this needs another case")
		assert.are_not.equal(best.value, none.value)
		options.ids = { none.id }
		local _, alone = rank(group, 1, options)
		assert.are.same(none, alone.rows[1])
		options.ids = { best.id, none.id }
		local _, after = rank(group, 1, options)
		assert.are.same(none, rowsById(after.rows)[none.id])
	end)

	it("never mixes active gems and supports, and says why a gem can't be used", function()
		local group, slot = newSocket()
		local supports, supportRun = rank(group, slot)
		local actives, activeRun = rank(group, 1)
		assert.are.equal("support", supports.kind)
		assert.are.equal("active", actives.kind)
		assert.are.equal(build.skillsTab.socketGroupList[group].gemList[1].gemData.id, actives.current)
		for _, id in ipairs(supports.ids) do
			assert.is_truthy(build.data.gems[id].grantedEffect.support)
		end
		for _, id in ipairs(actives.ids) do
			assert.is_falsy(build.data.gems[id].grantedEffect.support)
		end
		for _, run in ipairs({ supportRun, activeRun }) do
			local usable = true
			for _, row in ipairs(run.rows) do
				-- Usable rows come first
				assert.is_true(usable or not row.usable)
				usable = row.usable
				if not row.usable then
					assert.is_string(row.reason)
				end
			end
		end
		-- A support that supports nothing in the group changes nothing
		local canSupport = { }
		for _, id in ipairs(supports.canSupport) do
			canSupport[id] = true
		end
		for _, row in ipairs(supportRun.rows) do
			if not canSupport[row.id] then
				assert.is_false(row.usable)
				assert.are.equal(supportRun.base, row.value)
			end
		end
		-- Fireball's group is a spell with a wand: some active skills need other weapons
		local disabled = 0
		for _, row in ipairs(activeRun.rows) do
			disabled = disabled + (row.usable and 0 or 1)
		end
		assert.is_true(disabled > 0)

		assert.matches("support gem: this socket ranks active gems", refused({ cmd = "gems.run", group = group, slot = 1, kind = "active", ids = { supports.ids[1] } }))
		assert.matches("active gem: this socket ranks supports", refused({ cmd = "gems.run", group = group, slot = slot, kind = "support", ids = { actives.ids[1] } }))
		assert.matches("is in 'ids' twice", refused({ cmd = "gems.run", group = group, slot = slot, kind = "support", ids = { supports.ids[1], supports.ids[1] } }))
		assert.matches("there is no gem", refused({ cmd = "gems.run", group = group, slot = slot, kind = "support", ids = { "nonsense" } }))
		assert.matches("kind 'active' or 'support'", refused({ cmd = "gems.candidates", group = group, slot = slot, kind = "spirit" }))
		-- A socket holding a gem ranks gems of its kind; a new socket may rank either
		assert.matches("holds .*, an active gem: it is ranked with kind 'active', not 'support'", refused({ cmd = "gems.candidates", group = group, slot = 1, kind = "support" }))
		assert.matches("holds .*, a support gem: it is ranked with kind 'support', not 'active'", refused({ cmd = "gems.run", group = group, slot = 2, kind = "active", ids = { actives.ids[1] } }))
		assert.are.equal("active", ok({ cmd = "gems.candidates", group = group, slot = slot, kind = "active" }).kind)
		assert.matches("measures 'main'", refused({ cmd = "gems.candidates", group = group, slot = slot, measure = "everything" }))
		assert.matches("there is no skill group", refused({ cmd = "gems.candidates", group = 99, slot = 1 }))
		assert.matches("has slots 1 to", refused({ cmd = "gems.candidates", group = group, slot = slot + 1 }))
		assert.matches("gems are ranked by", refused({ cmd = "gems.candidates", group = group, slot = slot, stat = "Life" }))
	end)

	it("works the gems out at the gem level asked for", function()
		local group = build.mainSocketGroup
		local gem = build.skillsTab.socketGroupList[group].gemList[1]
		local gemData = gem.gemData
		local characterLevel
		for level = gemData.naturalMaxLevel, 1, -1 do
			if gemData.grantedEffect.levels[level].levelRequirement <= build.characterLevel then
				characterLevel = level
				break
			end
		end
		local defaultLevel = build.skillsTab.defaultGemLevel
		local stat = build.skillsTab.sortGemsByDPSField
		local cases = { { "max", gemData.naturalMaxLevel }, { "character", characterLevel }, { "current", gem.level }, { 5, 5 } }
		local promised = { }
		for _, case in ipairs(cases) do
			local _, run = rank(group, 1, { level = case[1], ids = { gemData.id } })
			promised[case[1]] = run.rows[1].value
			assert.are.equal(defaultLevel, build.skillsTab.defaultGemLevel)
		end
		assert.are.equal(ok({ cmd = "summary" }).summary.stats[stat], promised.current)
		for _, case in ipairs(cases) do
			ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
			if case[2] ~= gem.level then
				ok({ cmd = "skills.gem", group = group, slot = 1, level = case[2] })
			end
			near(build.calcsTab.mainOutput[stat], promised[case[1]], case[1])
		end
		assert.matches("level is", refused({ cmd = "gems.candidates", group = group, slot = 1, level = "highest" }))
	end)

	it("leaves the build as it was", function()
		-- After gem edits, and with group 2 in the other weapon set
		loadWithSwapFocus()
		twoLineageSupports()
		local summary = ok({ cmd = "summary" }).summary
		local xml = ok({ cmd = "save" }).xml
		local tab = build.skillsTab
		local settings = { tab.defaultGemLevel, tab.defaultGemQuality, tab.defaultCorruptionLevel, tab.defaultCorruptionState, tab.sortGemsByDPSField, tab.displayGroup }
		local depths = { #build.spec.undo, #tab.undo, #build.configTab.undo }
		local history = ok({ cmd = "tree.state" }).state
		local group, slot = newSocket()
		rank(2, 1, { measure = "group" })
		rank(group, slot, { stat = "TotalEHP" })
		rank(group, 1, { level = 3 })
		rank("new", 1)
		rank(2, 1, { measure = "group", level = "character" })
		rank("new", 1, { measure = "group" })
		assert.matches("one socket", refused({ cmd = "gems.candidates", group = "new", slot = 2 }))
		assert.are.same(summary, ok({ cmd = "summary" }).summary)
		assert.are.equal(xml, ok({ cmd = "save" }).xml)
		assert.are.same(settings, { tab.defaultGemLevel, tab.defaultGemQuality, tab.defaultCorruptionLevel, tab.defaultCorruptionState, tab.sortGemsByDPSField, tab.displayGroup })
		assert.are.same(depths, { #build.spec.undo, #tab.undo, #build.configTab.undo })
		local state = ok({ cmd = "tree.state" }).state
		assert.are.same({ history.canUndo, history.canRedo }, { state.canUndo, state.canRedo })
		-- What comes next is what it is on an engine that ranked nothing: the next ranking, and the warnings after the
		-- next calculation
		local _, ranked = rank(group, 1)
		local warnings = ok({ cmd = "skills.main", index = build.mainSocketGroup }).summary.warnings
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
		loadWithSwapFocus()
		twoLineageSupports()
		assert.are.same(ok({ cmd = "skills.main", index = build.mainSocketGroup }).summary.warnings, warnings)
		local _, unranked = rank(group, 1)
		assert.are.same(unranked.rows, ranked.rows)
	end)

	it("counts the gems for PoB's warnings as soon as an edit changes them, as PoB's window does", function()
		local before = ok({ cmd = "summary" }).summary.warnings
		local warnings = twoLineageSupports().summary.warnings
		assert.are.equal(#before + 1, #warnings)
		-- PoB's window counts the gems of every group each frame (SkillsTab:UpdateGemSlots), then calculates
		build.skillsTab:UpdateGemSlots()
		recalculate()
		assert.are.same(ok({ cmd = "summary" }).summary.warnings, warnings)
		-- Undone and redone, and taken out
		assert.are.same(before, ok({ cmd = "undo" }).summary.warnings)
		assert.are.same(warnings, ok({ cmd = "redo" }).summary.warnings)
		local list = build.skillsTab.socketGroupList
		assert.are.same(before, ok({ cmd = "skills.removeGem", group = 1, slot = #list[1].gemList }).summary.warnings)
		-- A new group counts as one
		local groups = ok({ cmd = "skills.setGem", group = "new", gemId = gemNamed("Spark") }).summary.warnings
		build.skillsTab:UpdateGemSlots()
		recalculate()
		assert.are.same(ok({ cmd = "summary" }).summary.warnings, groups)
	end)

	it("gives PoB's tooltip for a gem that isn't in a socket, at the level asked for", function()
		local summary = ok({ cmd = "summary" }).summary
		local xml = ok({ cmd = "save" }).xml
		local tab = build.skillsTab
		local settings = { tab.defaultGemLevel, tab.defaultGemQuality, tab.defaultCorruptionLevel, tab.defaultCorruptionState, rawget(tab, "ProcessGemLevel") }
		local function text(lines)
			local parts = { }
			for _, line in ipairs(lines) do
				if line then
					table.insert(parts, (line[1]:gsub("%^x%x%x%x%x%x%x", ""):gsub("%^%d", "")))
				end
			end
			return table.concat(parts, "\n")
		end
		-- An active gem the build doesn't have, and a support
		local active, support
		for id, gem in pairs(build.data.gems) do
			local effect = gem.grantedEffect
			if not effect.fromItem and not effect.fromTree and not effect.hidden and gem.naturalMaxLevel and gem.naturalMaxLevel >= 20 then
				if not effect.support and gem.name == "Spark" then
					active = id
				end
			elseif effect.support and gem.name == "Controlled Destruction" then
				support = id
			end
		end
		assert.is_truthy(active and support)
		-- What upstream's own tooltip module writes for the gem its gem list would make
		local function upstream(id, level)
			local gemData = build.data.gems[id]
			local tooltip = new("Tooltip"):Tooltip()
			LoadModule("Classes/GemTooltip").AddGemTooltip(tooltip, build, {
				level = level, quality = tab.defaultGemQuality or 0, count = 1, enabled = true, enableGlobal1 = true, enableGlobal2 = true,
				gemId = gemData.id, nameSpec = gemData.name, skillId = gemData.grantedEffectId, gemData = gemData, corruptLevel = 0, corrupted = false,
			}, { includeBuildPlannerNote = true })
			local parts = { }
			for _, line in ipairs(tooltip.lines) do
				if line.text then
					table.insert(parts, (tostring(line.text):gsub("%^x%x%x%x%x%x%x", ""):gsub("%^%d", "")))
				end
			end
			return table.concat(parts, "\n")
		end
		local at7 = text(ok({ cmd = "gems.tooltip", gemId = active, level = 7 }).lines)
		assert.matches("Spark", at7, 1, true)
		assert.matches("Level: 7", at7, 1, true)
		assert.are.equal(upstream(active, 7), at7)
		local atMax = text(ok({ cmd = "gems.tooltip", gemId = active, level = "max" }).lines)
		assert.matches("Level: 20 (Max)", atMax, 1, true)
		assert.are.equal(upstream(active, 20), atMax)
		assert.are_not.equal(at7, atMax)
		local supportText = text(ok({ cmd = "gems.tooltip", gemId = support }).lines)
		assert.matches("Controlled Destruction", supportText, 1, true)
		assert.are.equal(upstream(support, 1), supportText)
		assert.matches("there is no gem", refused({ cmd = "gems.tooltip", gemId = "Metadata/Items/Gems/NoSuchGem" }))
		assert.matches("no current level", refused({ cmd = "gems.tooltip", gemId = active, level = "current" }))
		assert.matches("level is", refused({ cmd = "gems.tooltip", gemId = active, level = "highest" }))
		-- Asking changed nothing
		assert.are.same(summary, ok({ cmd = "summary" }).summary)
		assert.are.equal(xml, ok({ cmd = "save" }).xml)
		assert.are.same(settings, { tab.defaultGemLevel, tab.defaultGemQuality, tab.defaultCorruptionLevel, tab.defaultCorruptionState, rawget(tab, "ProcessGemLevel") })
		assert.is_false(ok({ cmd = "tree.state" }).state.canUndo)
	end)

	it("changes gems as PoB's gem boxes do", function()
		local group, slot = newSocket()
		local support = rank(group, slot).canSupport[1]
		local active = rank(group, 1).ids[2]
		local edits = {
			{ { cmd = "skills.setGem", group = group, slot = slot, gemId = support }, function()
				pick(slot, support)
			end },
			{ { cmd = "skills.setGem", group = group, slot = 1, gemId = active }, function()
				pick(1, active)
			end },
			{ { cmd = "skills.setGem", group = "new", gemId = active }, function(tab)
				tab.controls.groupList.controls.new.onClick()
				pick(1, active)
			end },
			{ { cmd = "skills.gem", group = group, slot = 1, level = 7, quality = 13 }, function(tab)
				tab.gemSlots[1].level:SetText("7", true)
				tab.gemSlots[1].quality:SetText("13", true)
			end },
			{ { cmd = "skills.gem", group = group, slot = 2, enabled = false }, function(tab)
				tab.gemSlots[2].enabled.state = false
				tab.gemSlots[2].enabled.changeFunc(false)
			end },
			{ { cmd = "skills.removeGem", group = group, slot = 2 }, function(tab)
				tab.gemSlots[2].delete.onClick()
			end },
		}
		for _, edit in ipairs(edits) do
			ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
			local answer = ok(edit[1])
			local xml = ok({ cmd = "save" }).xml
			assert.is_true(answer.state.canUndo)

			ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
			local tab = build.skillsTab
			tab:SetDisplayGroup(tab.socketGroupList[group])
			edit[2](tab)
			recalculate()
			assert.are.same(ok({ cmd = "summary" }).summary, answer.summary, edit[1].cmd)
			assert.are.equal(ok({ cmd = "save" }).xml, xml, edit[1].cmd)
		end

		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
		assert.matches("there is no gem", refused({ cmd = "skills.setGem", group = group, slot = 1, gemId = "nonsense" }))
		assert.matches("comes from", refused({ cmd = "skills.setGem", group = group, slot = 1, gemId = (function()
			for id, gemData in pairs(build.data.gems) do
				if gemData.grantedEffect.fromItem then
					return id
				end
			end
		end)() }))
		assert.matches("level is a whole number", refused({ cmd = "skills.gem", group = group, slot = 1, level = 0 }))
		assert.matches("changes 'level', 'quality' or 'enabled'", refused({ cmd = "skills.gem", group = group, slot = 1 }))
		assert.matches("has slots 1 to", refused({ cmd = "skills.removeGem", group = group, slot = slot }))
		-- Gems an item puts into a group stay
		for index, socketGroup in ipairs(build.skillsTab.socketGroupList) do
			if socketGroup.source and socketGroup.gemList[1] then
				assert.matches("doesn't let it be changed", refused({ cmd = "skills.removeGem", group = index, slot = 1 }))
			end
		end
		-- Refusals and edits that change nothing go nowhere
		local gem = build.skillsTab.socketGroupList[group].gemList[1]
		ok({ cmd = "skills.gem", group = group, slot = 1, level = gem.level })
		ok({ cmd = "skills.setGem", group = group, slot = 1, gemId = gem.gemData.id })
		assert.is_false(ok({ cmd = "tree.state" }).state.canUndo)
	end)

	it("undoes and redoes edits to the tree, the gems and the configuration in order", function()
		local group, slot = newSocket()
		local support = rank(group, slot).canSupport[1]
		local summaries = { ok({ cmd = "summary" }).summary }
		local xmls = { ok({ cmd = "save" }).xml }
		local boss = build.configTab.input.enemyIsBoss == "Boss" and 1 or 2
		local groups = #build.skillsTab.socketGroupList
		local edits = {
			{ cmd = "tree.alloc", id = farNotable(2) },
			{ cmd = "skills.setGem", group = group, slot = slot, gemId = support },
			{ cmd = "config.set", var = "enemyIsBoss", value = boss },
			{ cmd = "skills.gem", group = group, slot = 1, level = 9 },
			{ cmd = "skills.main", index = group == 1 and 2 or 1 },
			-- A node that grants a skill: PoB's calculation adds its group after the others, and takes it away with the
			-- node, moving the groups after it up and the main skill with them
			{ cmd = "tree.alloc", id = HOUND },
			{ cmd = "skills.setGem", group = "new", gemId = gemNamed("Frostbolt") },
			{ cmd = "skills.main", index = groups + 1 },
			{ cmd = "tree.dealloc", id = HOUND },
		}
		for _, edit in ipairs(edits) do
			local answer = ok(edit)
			assert.is_true(answer.state.canUndo)
			assert.is_false(answer.state.canRedo)
			table.insert(summaries, answer.summary)
			table.insert(xmls, ok({ cmd = "save" }).xml)
		end
		assert.are.equal(groups + 1, #build.skillsTab.socketGroupList)
		-- Back to the start, one edit at a time
		for index = #edits, 1, -1 do
			local answer = ok({ cmd = "undo" })
			assert.are.same(summaries[index], answer.summary, index)
			assert.are.equal(xmls[index], ok({ cmd = "save" }).xml, index)
			assert.are.equal(index > 1, answer.state.canUndo)
			assert.is_true(answer.state.canRedo)
		end
		assert.matches("nothing to undo", refused({ cmd = "undo" }))
		-- And forward again; tree.redo is the same request
		for index = 1, #edits do
			local answer = ok({ cmd = index % 2 == 0 and "tree.redo" or "redo" })
			assert.are.same(summaries[index + 1], answer.summary, index)
			assert.are.equal(xmls[index + 1], ok({ cmd = "save" }).xml, index)
			assert.are.equal(index < #edits, answer.state.canRedo)
		end
		assert.matches("nothing to redo", refused({ cmd = "tree.redo" }))
		assert.are.same(summaries[#edits], ok({ cmd = "tree.undo" }).summary)

		-- A new edit drops what could have been redone
		ok({ cmd = "undo" })
		local answer = ok({ cmd = "config.set", var = "enemyIsBoss", value = boss == 1 and 2 or 1 })
		assert.is_false(answer.state.canRedo)
		assert.matches("nothing to redo", refused({ cmd = "redo" }))
		assert.is_nil(build.skillsTab.redo[1])
		assert.is_nil(build.spec.redo[1])
		assert.are.same(summaries[#edits - 1], ok({ cmd = "undo" }).summary)

		-- Loading a build starts its history again
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
		local state = ok({ cmd = "tree.state" }).state
		assert.is_false(state.canUndo)
		assert.is_false(state.canRedo)
		assert.matches("nothing to undo", refused({ cmd = "undo" }))
	end)

	it("keeps the last 100 edits, or as many as PoB's own history still holds", function()
		local boss = build.configTab.input.enemyIsBoss == "Boss" and 1 or 2
		local first = ok({ cmd = "config.set", var = "enemyIsBoss", value = boss }).summary
		-- 101 edits: the first one drops out
		for index = 1, 100 do
			ok({ cmd = "config.set", var = "enemyIsBoss", value = index % 2 == 1 and 3 - boss or boss })
		end
		local undone = 0
		while request({ cmd = "undo" }).ok do
			undone = undone + 1
		end
		assert.are.equal(100, undone)
		-- The oldest one is the one left
		assert.are.same(first, ok({ cmd = "summary" }).summary)

		-- PoB keeps 100 steps of the skills; an edit that adds two of them to a full history (the level box, then the
		-- quality box) pushes two old ones out
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
		local group = build.mainSocketGroup
		local gem = build.skillsTab.socketGroupList[group].gemList[1]
		local quality, level = gem.quality, gem.level
		local xmls = { }
		for index = 1, 100 do
			ok({ cmd = "skills.gem", group = group, slot = 1, quality = index % 2 == 1 and quality + 1 or quality })
			xmls[index] = ok({ cmd = "save" }).xml
		end
		ok({ cmd = "skills.gem", group = group, slot = 1, level = level - 1, quality = quality + 2 })
		local last = ok({ cmd = "save" }).xml
		undone = 0
		local answer = request({ cmd = "undo" })
		while answer.ok do
			undone = undone + 1
			answer = request({ cmd = "undo" })
		end
		-- Back as far as PoB's history goes, and no further: the history is still whole
		assert.are.equal(99, undone)
		assert.matches("nothing to undo", answer.error)
		assert.are.equal(xmls[2], ok({ cmd = "save" }).xml)
		for _ = 1, 99 do
			ok({ cmd = "redo" })
		end
		assert.are.equal(last, ok({ cmd = "save" }).xml)
		assert.matches("nothing to redo", refused({ cmd = "redo" }))
	end)
end)
