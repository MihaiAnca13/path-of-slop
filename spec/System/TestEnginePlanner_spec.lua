-- Fork features: Engine/Checks, Combat, Parts, Setups, Planner, Trade, Craft and Character.
describe("Engine planner features", function()
	local dkjson = require("dkjson")
	local Engine
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"
	local LIVE = "../spec/System/fixtures/LiveSync/"

	local function readFile(path)
		local file = assert(io.open(path, "r"))
		local text = file:read("*a")
		file:close()
		return text
	end

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(tbl)
		local answer = request(tbl)
		assert.is_true(answer.ok, answer.error)
		return answer
	end

	local function loadFixture()
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
	end

	local function findOption(sheet, var)
		for _, section in ipairs(sheet.config) do
			for _, option in ipairs(section.options) do
				if option.var == var then return option end
			end
		end
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		loadFixture()
	end)

	it("finds missing attributes and writes checks", function()
		local checks = ok({ cmd = "planner.checks" })
		assert.is_table(checks.problems)
		local keys = { }
		for _, problem in ipairs(checks.problems) do keys[problem.key] = problem end
		assert.is_truthy(keys["attribute.Int"], "Int requirement of the fixture is over the character's Int")
		assert.are.equal("error", keys["attribute.Int"].severity)
		assert.is_true(checks.counts.error >= 1)
	end)

	it("saves, switches and restores whole setups with gear, gems, tree and settings", function()
		local before = ok({ cmd = "summary" }).summary.stats
		local saved = ok({ cmd = "setups.save", name = "current" })
		assert.are.equal(1, #saved.setups.setups)
		assert.is_true(saved.setups.setups[1].active)

		local on = ok({ cmd = "config.set", var = "buffOnslaught", value = true })
		assert.is_true(on.summary.stats.CombinedDPS > before.CombinedDPS * 1.02)
		ok({ cmd = "setups.save", name = "cheap" })

		ok({ cmd = "setups.apply", name = "current" })
		local restored = ok({ cmd = "summary" }).summary.stats
		assert.is_true(math.abs(restored.CombinedDPS - before.CombinedDPS) < 1e-6)
		local sheet = ok({ cmd = "sheet" }).sheet
		assert.are.equal(false, findOption(sheet, "buffOnslaught").value)

		local xml = ok({ cmd = "save" }).xml
		assert.is_truthy(xml:find("<SlopSetups", 1, true))
		ok({ cmd = "load", xml = xml, name = "Round trip" })
		local list = ok({ cmd = "setups.list" }).setups
		assert.are.equal(2, #list)
		ok({ cmd = "setups.apply", name = "cheap" })
		local cheap = ok({ cmd = "summary" }).summary.stats
		assert.is_true(cheap.CombinedDPS > before.CombinedDPS * 1.02)
		assert.is_true(findOption(ok({ cmd = "sheet" }).sheet, "buffOnslaught").value)
		ok({ cmd = "setups.delete", name = "cheap" })
		assert.are.equal(1, #ok({ cmd = "setups.list" }).setups)
	end)

	it("plans an ordered route to a setup with configuration changes", function()
		ok({ cmd = "setups.save", name = "current" })
		ok({ cmd = "config.set", var = "buffOnslaught", value = true })
		ok({ cmd = "setups.save", name = "goal" })
		ok({ cmd = "setups.apply", name = "current" })
		local plan = ok({ cmd = "planner.transition", target = "goal" })
		assert.are.equal("goal", plan.target)
		assert.is_true(#plan.steps >= 2)
		local foundConfig
		for _, step in ipairs(plan.steps) do
			if step.kind == "config" and step.var == "buffOnslaught" then foundConfig = step end
		end
		assert.is_truthy(foundConfig)
		assert.is_true(foundConfig.detail:find("true", 1, true) ~= nil)
	end)

	it("saves the combat profile and uses uptimes in its states", function()
		local info = ok({ cmd = "combat.set", profile = { preset = "boss" } })
		assert.are.equal("boss", info.profile.preset)
		assert.are.equal("boss", ok({ cmd = "combat.get" }).profile.preset)
		local xml = ok({ cmd = "save" }).xml
		assert.is_truthy(xml:find('preset="boss"', 1, true))
		ok({ cmd = "load", xml = xml, name = "Combat round trip" })
		assert.are.equal("boss", ok({ cmd = "combat.get" }).profile.preset)
		ok({ cmd = "uptime.set", uptimes = { { var = "buffOnslaught", percent = 50 } } })
		local withUptime = ok({ cmd = "combat.get" })
		assert.is_truthy(withUptime.active)
		assert.are.equal(2, withUptime.states)
	end)

	it("builds a trade search and simulates pasted listings", function()
		local search = ok({ cmd = "trade.build", slot = "Weapon 1", league = "Standard" })
		assert.are.equal("Weapon 1", search.slot)
		assert.is_truthy(search.url:find("trade2/search/poe2/Standard/", 1, true))
		assert.is_true(#search.filters > 0)
		assert.is_table(search.query)

		local raw = "Rarity: RARE\nTest Band\nGold Ring\nImplicits: 0\n+100 to maximum Life"
		local sim = ok({ cmd = "trade.simulate", slot = "Ring 1", listings = raw, stat = "Life" })
		assert.are.equal("Ring 1", sim.slot)
		assert.are.equal(1, #sim.rows)
		assert.are.equal("Test Band, Gold Ring", sim.rows[1].item.name)
		assert.is_true(sim.rows[1].value > 0)
		assert.is_number(sim.rows[1].delta)
	end)

	it("explains crafting steps and outcomes for an item", function()
		local help = ok({ cmd = "craft.help", slot = "Weapon 1" })
		assert.are.equal("Weapon 1", help.slot)
		assert.is_table(help.steps)
		assert.is_table(help.outcomes.runes)
		assert.is_table(help.outcomes.affixes)
		assert.is_table(help.buyInstead.reasons)
		assert.is_true(#help.steps > 0)
	end)

	it("ranks an item upgrade by benefit and cost under a budget and constraints", function()
		local raw = "Rarity: RARE\nTest Band\nGold Ring\nImplicits: 0\n+100 to maximum Life\n+30% to Fire Resistance"
		local result = ok({
			cmd = "planner.upgrades",
			stat = "Life",
			budget = 20,
			includeNodes = false,
			includeItems = false,
			candidates = { { kind = "item", item = { raw = raw }, slot = "Ring 1", cost = 10 } },
			constraints = { },
		})
		assert.are.equal("Life", result.stat)
		assert.are.equal(1, #result.rows)
		local row = result.rows[1]
		assert.are.equal("item", row.kind)
		assert.is_true(row.benefit > 0)
		assert.are.equal(10, row.cost)
		assert.is_true(row.eligible)
		assert.is_true(row.withinBudget)
		assert.is_true(row.ratio > 0)
		assert.are.equal("all", result.constraintAggregation)
		assert.are.equal("all", row.constraintAggregation)
		assert.is_table(result.stateConstraints)
		assert.are.equal(1, #result.stateConstraints)
		assert.is_table(row.stateConstraints)
		assert.are.equal(1, #row.stateConstraints)
		assert.is_true(row.stateConstraints[1].pass)
		assert.is_number(row.stateConstraints[1].values.Life)
	end)

	it("ranks explicit candidates together with automatic ones unless candidatesOnly", function()
		local raw = "Rarity: RARE\nPlanned Band\nGold Ring\nImplicits: 0\n+100 to maximum Life\n+30% to Fire Resistance"
		local candidate = { kind = "item", item = { raw = raw }, slot = "Ring 1", cost = 10 }
		local result = ok({
			cmd = "planner.upgrades",
			stat = "Life",
			nodeLimit = 2,
			candidates = { candidate },
			constraints = { },
		})
		local foundExplicit, foundAuto
		for _, row in ipairs(result.rows) do
			if row.kind == "item" and row.name == "Planned Band, Gold Ring" and row.cost == 10 and row.slot == "Ring 1" then
				foundExplicit = true
			elseif row.kind == "node" then
				foundAuto = true
			end
		end
		assert.is_true(foundExplicit, "the explicit item candidate is ranked")
		assert.is_true(foundAuto, "automatic node candidates are still ranked")

		local only = ok({
			cmd = "planner.upgrades",
			stat = "Life",
			nodeLimit = 2,
			candidatesOnly = true,
			candidates = { candidate },
			constraints = { },
		})
		assert.are.equal(1, #only.rows)
		assert.are.equal("item", only.rows[1].kind)
		assert.are.equal("Planned Band, Gold Ring", only.rows[1].name)
	end)

	it("imports a character into a fresh build", function()
		local empty = ok({ cmd = "build.new" })
		ok({ cmd = "load", xml = empty.xml, name = "Character only" })
		local base = dkjson.decode(readFile(LIVE .. "char_base.json"))
		local applied = ok({ cmd = "character.apply", character = base, preserve = false })
		assert.is_true(applied.character.first)
		assert.are.equal(60, ok({ cmd = "summary" }).summary.level)
	end)

	it("refreshes from a character and keeps planned differences from the previous base", function()
		local base = dkjson.decode(readFile(LIVE .. "char_base.json"))
		local gear = dkjson.decode(readFile(LIVE .. "char_gear.json"))
		local first = ok({ cmd = "character.apply", character = base, preserve = true })
		assert.is_true(first.character.first)
		assert.are.equal(60, ok({ cmd = "summary" }).summary.level)
		ok({ cmd = "config.set", var = "buffOnslaught", value = true })
		local tree = ok({ cmd = "tree" })
		local target
		for _, entry in ipairs(tree.state.reach) do
			if entry[2] <= 2 then target = entry[1]; break end
		end
		assert.is_truthy(target)
		ok({ cmd = "tree.alloc", id = target })
		local raw = "Rarity: RARE\nPlanned Ring\nGold Ring\nImplicits: 0\n+100 to maximum Life"
		ok({ cmd = "items.equip", raw = raw, slot = "Ring 1" })
		ok({ cmd = "skills.gem", group = 1, slot = 1, level = 15 })
		local second = ok({ cmd = "character.apply", character = gear, preserve = true })
		assert.is_false(second.character.first)
		assert.are.equal(61, ok({ cmd = "summary" }).summary.level)
		local sheet = ok({ cmd = "sheet" }).sheet
		assert.is_true(findOption(sheet, "buffOnslaught").value, "the planned Onslaught setting was kept")
		assert.is_true(second.character.kept.config >= 1)
		local alloc = { }
		for _, id in ipairs(ok({ cmd = "tree.state" }).state.alloc) do alloc[id] = true end
		assert.is_true(alloc[target], "the planned passive node was kept")
		local ring
		for _, item in ipairs(sheet.items) do if item.slot == "Ring 1" then ring = item end end
		assert.are.equal("Planned Ring, Gold Ring", ring and ring.name)
		assert.are.equal(15, sheet.skills[1].gems[1].level)
		local xml = ok({ cmd = "save" }).xml
		assert.is_truthy(xml:find("<SlopCharacter", 1, true))
	end)

	it("keeps the chosen main skill group when another group shares its main gem", function()
		local base = dkjson.decode(readFile(LIVE .. "char_base.json"))
		ok({ cmd = "character.apply", character = base, preserve = true })
		local sheet = ok({ cmd = "sheet" }).sheet
		local main
		for _, group in ipairs(sheet.skills) do if group.main then main = group end end
		assert.is_truthy(main and main.gems[1])
		local gemId = main.gems[1].id
		local supportId = ok({ cmd = "gems.candidates", group = main.index, slot = 2 }).ids[1]
		assert.is_truthy(supportId)
		ok({ cmd = "skills.newGroup" })
		local added = #ok({ cmd = "sheet" }).sheet.skills
		ok({ cmd = "skills.setGem", group = added, slot = 1, gemId = gemId })
		ok({ cmd = "skills.setGem", group = added, slot = 2, gemId = supportId })
		ok({ cmd = "skills.main", index = added })
		ok({ cmd = "character.apply", character = base, preserve = true })
		local final = ok({ cmd = "sheet" }).sheet
		local chosen
		for _, group in ipairs(final.skills) do if group.main then chosen = group end end
		assert.is_truthy(chosen)
		assert.are.equal(gemId, chosen.gems[1].id)
		assert.are.equal(supportId, chosen.gems[2] and chosen.gems[2].id)
	end)

	it("restores a setup's passive tree, items and gems together", function()
		ok({ cmd = "setups.save", name = "current" })
		local tree = ok({ cmd = "tree" })
		local target
		for _, entry in ipairs(tree.state.reach) do
			local id, points = entry[1], entry[2]
			if points <= 2 then target = id; break end
		end
		assert.is_truthy(target)
		ok({ cmd = "tree.alloc", id = target })
		local raw = "Rarity: RARE\nPlanned Band\nGold Ring\nImplicits: 0\n+100 to maximum Life\n+30% to Fire Resistance"
		ok({ cmd = "items.equip", raw = raw, slot = "Ring 1" })
		ok({ cmd = "skills.gem", group = 1, slot = 1, level = 15 })
		ok({ cmd = "config.set", var = "buffOnslaught", value = true })
		local goal = { }
		for _, entry in ipairs(ok({ cmd = "tree.state" }).state.alloc) do goal[entry] = true end
		assert.is_true(goal[target])
		ok({ cmd = "setups.save", name = "goal" })

		ok({ cmd = "setups.apply", name = "current" })
		local back = ok({ cmd = "tree.state" }).state
		local backAlloc = { }
		for _, id in ipairs(back.alloc) do backAlloc[id] = true end
		assert.is_false(backAlloc[target] == true)
		local sheet = ok({ cmd = "sheet" }).sheet
		local r1
		for _, item in ipairs(sheet.items) do if item.slot == "Ring 1" then r1 = item end end
		assert.is_not_nil(r1)
		assert.is_truthy(r1.name ~= "Planned Band, Gold Ring", r1.name)
		assert.are.equal(14, sheet.skills[1].gems[1].level)

		ok({ cmd = "setups.apply", name = "goal" })
		local got = ok({ cmd = "tree.state" }).state
		local gotAlloc = { }
		for _, id in ipairs(got.alloc) do gotAlloc[id] = true end
		assert.is_true(gotAlloc[target])
		local sheet2 = ok({ cmd = "sheet" }).sheet
		local r12
		for _, item in ipairs(sheet2.items) do if item.slot == "Ring 1" then r12 = item end end
		assert.are.equal("Planned Band, Gold Ring", r12.name)
		assert.are.equal(15, sheet2.skills[1].gems[1].level)
		assert.is_true(findOption(sheet2, "buffOnslaught").value)
	end)

	it("uses the combat profile and uptimes in tree, gem and item rankings", function()
		ok({ cmd = "combat.set", profile = { preset = "boss" } })
		ok({ cmd = "uptime.set", uptimes = { { var = "buffOnslaught", percent = 50 } } })
		local plan = ok({ cmd = "power.plan", slices = 1, stat = "Life" })
		local ids = { }
		for index = 1, math.min(3, #plan.slices[1]) do ids[index] = plan.slices[1][index] end
		local run = ok({ cmd = "power.run", ids = ids, stat = "Life" })
		assert.is_table(run.nodes)
		local candidates = ok({ cmd = "gems.candidates", group = 1, slot = 2 })
		local gemIds = { }
		for index = 1, math.min(2, #candidates.ids) do gemIds[index] = candidates.ids[index] end
		local gems = ok({ cmd = "gems.run", group = 1, slot = 2, kind = candidates.kind, ids = gemIds, stat = "CombinedDPS" })
		assert.are.equal(#gemIds, #gems.rows)
		local catalog = ok({ cmd = "items.catalog", db = "unique" })
		local names = { }
		for index = 1, math.min(2, #catalog.items) do names[index] = catalog.items[index].name end
		local items = ok({ cmd = "items.power", db = "unique", names = names, stat = "CombinedDPS" })
		assert.are.equal(#names, #items.rows)
	end)

	it("treats a zero budget as a real budget in Planner.Upgrades", function()
		local rawFree = "Rarity: RARE\nFree Band\nGold Ring\nImplicits: 0\n+100 to maximum Life"
		local rawPaid = "Rarity: RARE\nPaid Band\nGold Ring\nImplicits: 0\n+80 to maximum Life"
		local result = ok({
			cmd = "planner.upgrades",
			stat = "Life",
			budget = 0,
			includeNodes = false,
			includeItems = false,
			candidatesOnly = true,
			candidates = {
				{ kind = "item", item = { raw = rawFree }, slot = "Ring 1", cost = 0 },
				{ kind = "item", item = { raw = rawPaid }, slot = "Ring 1", cost = 5 },
			},
			constraints = { },
		})
		assert.are.equal(0, result.budget)
		local byName = { }
		for _, row in ipairs(result.rows) do byName[row.name] = row end
		local free, paid = byName["Free Band, Gold Ring"], byName["Paid Band, Gold Ring"]
		assert.is_truthy(free)
		assert.is_true(free.eligible)
		assert.is_true(free.withinBudget)
		assert.is_truthy(paid)
		assert.is_false(paid.eligible)
		assert.is_false(paid.withinBudget)
		assert.is_truthy(paid.reasons[1]:find("over the 0 budget", 1, true))

		local Planner = LoadModule("Ext/Engine/Planner")
		assert.has_error(function()
			Planner.Upgrades(build, { stat = "Life", budget = -1 })
		end)
		assert.has_error(function()
			Planner.Upgrades(build, { stat = "Life", budget = 0 / 0 })
		end)
		local bad = request({ cmd = "planner.upgrades", stat = "Life", budget = -5 })
		assert.is_false(bad.ok)
	end)

	it("averages direct Planner node and item candidates over the shared combat profile and uptimes", function()
		ok({ cmd = "combat.set", profile = { preset = "boss" } })
		ok({ cmd = "uptime.set", uptimes = { { var = "buffOnslaught", percent = 50 } } })
		local Combat = LoadModule("Ext/Engine/Combat")
		local profile = Combat.Get(build)
		local stat = "CombinedDPS"
		local function averaged(changes)
			local output = Combat.AverageOutput(build, profile, function()
				local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
				assert.is_truthy(calcFunc)
				if changes == nil then
					return calcBase or build.calcsTab.mainOutput
				end
				return calcFunc(changes)
			end)
			return output
		end
		local expectedBase = averaged(nil).CombinedDPS

		local raw = "Rarity: RARE\nAveraged Band\nGold Ring\nImplicits: 0\n+100 to maximum Life\n50% increased Fire Damage"
		local item = new("Item"):Item(raw)
		assert.is_truthy(item and item.base, "candidate item parses")
		local itemResult = ok({
			cmd = "planner.upgrades",
			stat = stat,
			includeNodes = false,
			includeItems = false,
			candidatesOnly = true,
			candidates = { { kind = "item", item = { raw = raw }, slot = "Ring 1", cost = 10 } },
			constraints = { },
		})
		assert.is_true(itemResult.scenario.active)
		assert.is_true(itemResult.scenario.states >= 2)
		assert.is_true(math.abs(itemResult.base - expectedBase) < 1e-4)
		assert.are.equal(1, #itemResult.rows)
		local expectedItem = averaged({ repSlotName = "Ring 1", repItem = item }).CombinedDPS
		assert.is_true(math.abs(itemResult.rows[1].value - expectedItem) < 1e-4)
		local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
		assert.is_truthy(calcFunc)
		assert.is_true(math.abs((calcBase or build.calcsTab.mainOutput).CombinedDPS - expectedBase) > 1e-6,
			"the averaged base differs from the single configured state")

		local nodeResult = ok({
			cmd = "planner.upgrades",
			stat = stat,
			includeNodes = true,
			includeItems = false,
			nodeLimit = 5,
			constraints = { },
		})
		assert.is_true(nodeResult.scenario.active)
		assert.is_true(math.abs(nodeResult.base - expectedBase) < 1e-4)
		local nodeRow
		for _, row in ipairs(nodeResult.rows) do
			if row.kind == "node" then nodeRow = row; break end
		end
		assert.is_truthy(nodeRow)
		local node = build.spec.nodes[nodeRow.id]
		assert.is_truthy(node and node.path)
		local addNodes = { }
		for _, id in ipairs(node.path) do addNodes[id] = true end
		local expectedNode = averaged({ addNodes = addNodes }).CombinedDPS
		assert.is_true(math.abs(nodeRow.value - expectedNode) < 1e-4)
		assert.are.equal(2, #itemResult.rows[1].stateConstraints)
		assert.are.equal(2, #nodeRow.stateConstraints)
		assert.are.equal("all", itemResult.constraintAggregation)
		assert.are.equal("all", nodeRow.constraintAggregation)
	end)

	it("evaluates constraints per combat state instead of hiding a failed state in the average", function()
		local conditional = "Rarity: RARE\nState Band\nGold Ring\nImplicits: 0\n+50 to maximum Life\n100% increased maximum Life if you've Killed Recently"
		ok({ cmd = "items.equip", raw = conditional, slot = "Ring 2" })
		ok({ cmd = "uptime.set", uptimes = { { var = "conditionKilledRecently", percent = 50 } } })
		local raw = "Rarity: RARE\nState Upgrade\nGold Ring\nImplicits: 0\n+100 to maximum Life"
		local baseRequest = {
			cmd = "planner.upgrades",
			stat = "Life",
			includeNodes = false,
			includeItems = false,
			candidatesOnly = true,
			candidates = { { kind = "item", item = { raw = raw }, slot = "Ring 1", cost = 10 } },
			constraints = { },
		}
		local probe = ok(baseRequest)
		assert.is_true(probe.scenario.active)
		assert.are.equal(2, probe.scenario.states)
		assert.are.equal("all", probe.constraintAggregation)
		assert.are.equal(2, #probe.stateConstraints)
		local row = probe.rows[1]
		assert.is_truthy(row)
		assert.are.equal(2, #row.stateConstraints)
		local values, total = { }, 0
		for index, state in ipairs(row.stateConstraints) do
			assert.are.equal(index, state.index)
			assert.is_true(state.weight > 0)
			assert.is_true(state.pass)
			assert.is_table(state.reasons)
			assert.is_number(state.values.Life)
			values[#values + 1] = state.values.Life
			total = total + state.weight
		end
		local low = math.min(values[1], values[2])
		local high = math.max(values[1], values[2])
		assert.is_true(high > low + 10, "the uptime states have different Life")
		local average = 0
		for _, state in ipairs(row.stateConstraints) do
			average = average + state.values.Life * (state.weight / total)
		end
		local minLife = math.floor((low + average) / 2)
		assert.is_true(minLife > low)
		assert.is_true(minLife <= average)

		-- Default aggregation is "all": the low state fails even though the average would pass.
		local allRequest = {
			cmd = "planner.upgrades",
			stat = "Life",
			includeNodes = false,
			includeItems = false,
			candidatesOnly = true,
			candidates = { { kind = "item", item = { raw = raw }, slot = "Ring 1", cost = 10 } },
			constraints = { minLife = minLife },
		}
		local all = ok(allRequest)
		assert.are.equal("all", all.constraintAggregation)
		local allRow = all.rows[1]
		assert.is_truthy(allRow)
		assert.is_false(allRow.eligible)
		assert.is_true(#allRow.reasons > 0)
		local reasonText = table.concat(allRow.reasons, " | ")
		assert.is_truthy(reasonText:find("state ", 1, true))
		assert.is_truthy(reasonText:find("life falls below", 1, true))
		local failedStates, passedStates = 0, 0
		for _, state in ipairs(allRow.stateConstraints) do
			if state.pass then passedStates = passedStates + 1 else failedStates = failedStates + 1 end
			if not state.pass then
				assert.is_true(#state.reasons > 0)
				assert.is_truthy(table.concat(state.reasons, " "):find("life falls below", 1, true))
			end
		end
		assert.is_true(failedStates >= 1)
		assert.is_true(passedStates >= 1)

		local averageRequest = {
			cmd = "planner.upgrades",
			stat = "Life",
			includeNodes = false,
			includeItems = false,
			candidatesOnly = true,
			candidates = { { kind = "item", item = { raw = raw }, slot = "Ring 1", cost = 10 } },
			constraintAggregation = "average",
			constraints = { minLife = minLife },
		}
		local avg = ok(averageRequest)
		assert.are.equal("average", avg.constraintAggregation)
		assert.are.equal("average", avg.rows[1].constraintAggregation)
		assert.is_true(avg.rows[1].eligible)
		assert.are.equal(0, #avg.rows[1].reasons)
		assert.are.equal(2, #avg.rows[1].stateConstraints)

		local anyPass = ok({
			cmd = "planner.upgrades",
			stat = "Life",
			includeNodes = false,
			includeItems = false,
			candidatesOnly = true,
			candidates = { { kind = "item", item = { raw = raw }, slot = "Ring 1", cost = 10 } },
			constraintAggregation = "any",
			constraints = { minLife = minLife },
		})
		assert.are.equal("any", anyPass.constraintAggregation)
		assert.is_true(anyPass.rows[1].eligible)
		assert.are.equal(0, #anyPass.rows[1].reasons)

		local anyFail = ok({
			cmd = "planner.upgrades",
			stat = "Life",
			includeNodes = false,
			includeItems = false,
			candidatesOnly = true,
			candidates = { { kind = "item", item = { raw = raw }, slot = "Ring 1", cost = 10 } },
			constraints = { minLife = math.ceil(high) + 100, aggregation = "any" },
		})
		assert.are.equal("any", anyFail.constraintAggregation)
		assert.is_false(anyFail.rows[1].eligible)
		assert.is_true(#anyFail.rows[1].reasons >= 2)

		local fromConstraints = ok({
			cmd = "planner.upgrades",
			stat = "Life",
			includeNodes = false,
			includeItems = false,
			candidatesOnly = true,
			candidates = { { kind = "item", item = { raw = raw }, slot = "Ring 1", cost = 10 } },
			constraints = { minLife = minLife, aggregation = "average" },
		})
		assert.are.equal("average", fromConstraints.constraintAggregation)
		assert.is_true(fromConstraints.rows[1].eligible)

		local bad = request({
			cmd = "planner.upgrades",
			stat = "Life",
			includeNodes = false,
			includeItems = false,
			candidatesOnly = true,
			candidates = { { kind = "item", item = { raw = raw }, slot = "Ring 1", cost = 10 } },
			constraints = { },
			constraintAggregation = "sometimes",
		})
		assert.is_false(bad.ok)
	end)

	it("averages structured outputs by row identity and preserves identifiers and metadata", function()
		local Combat = LoadModule("Ext/Engine/Combat")
		local stateA = {
			Name = "Fireball",
			Source = "Player",
			Mode = "mapping",
			ChaosInoculation = true,
			Life = 100,
			NonNumeric = 10,
			Minion = { Name = "Skeletal Brute", CombinedDPS = 40, Active = true },
			SkillDPS = {
				{ name = "Fireball", trigger = "Cast", skillPart = "Projectile", source = "Player", dps = 100, count = 1 },
				{ name = "Skeletal Brute", trigger = "Minion", skillPart = "Slam", source = "Companion", dps = 40, count = 1 },
			},
		}
		local stateB = {
			Name = "Ice Nova",
			Source = "Enemy",
			Mode = "boss",
			ChaosInoculation = false,
			Life = 300,
			NonNumeric = "changed",
			Minion = { Name = "Raised Zombie", CombinedDPS = 80, Active = false },
			SkillDPS = {
				{ name = "Skeletal Brute", trigger = "Minion", skillPart = "Slam", source = "Companion", dps = 80, count = 1 },
				{ name = "Fireball", trigger = "Cast", skillPart = "Projectile", source = "Player", dps = 200, count = 1 },
			},
		}
		local averaged = Combat.AverageOutputs({ stateA, stateB }, { 0.25, 0.75 })
		assert.are.equal(250, averaged.Life)
		assert.are.equal("Fireball", averaged.Name)
		assert.are.equal("Player", averaged.Source)
		assert.are.equal("mapping", averaged.Mode)
		assert.is_true(averaged.ChaosInoculation)
		assert.are.equal(10, averaged.NonNumeric)
		assert.are.equal("Skeletal Brute", averaged.Minion.Name)
		assert.are.equal(70, averaged.Minion.CombinedDPS)
		assert.is_true(averaged.Minion.Active)
		assert.are.equal(2, #averaged.SkillDPS)
		local byName = { }
		for _, row in ipairs(averaged.SkillDPS) do byName[row.name] = row end
		assert.are.equal("Fireball", averaged.SkillDPS[1].name)
		assert.are.equal(175, byName.Fireball.dps)
		assert.are.equal("Cast", byName.Fireball.trigger)
		assert.are.equal("Projectile", byName.Fireball.skillPart)
		assert.are.equal("Player", byName.Fireball.source)
		assert.are.equal(70, byName["Skeletal Brute"].dps)
		assert.are.equal("Companion", byName["Skeletal Brute"].source)
		assert.are.equal(100, stateA.SkillDPS[1].dps)
		assert.are.equal(300, stateB.Life)

		-- A row absent from one state is matched by identity, not by its position.
		local sparseA = {
			SkillDPS = {
				{ name = "Fireball", trigger = "Cast", skillPart = "Projectile", source = "Player", dps = 100, count = 1 },
				{ name = "Skeletal Brute", trigger = "Minion", skillPart = "Slam", source = "Companion", dps = 40, count = 1 },
			},
		}
		local sparseB = {
			SkillDPS = {
				{ name = "Skeletal Brute", trigger = "Minion", skillPart = "Slam", source = "Companion", dps = 80, count = 1 },
			},
		}
		local sparse = Combat.AverageOutputs({ sparseA, sparseB }, { 0.5, 0.5 })
		assert.are.equal(2, #sparse.SkillDPS)
		local sparseByName = { }
		for _, row in ipairs(sparse.SkillDPS) do sparseByName[row.name] = row end
		assert.are.equal(50, sparseByName.Fireball.dps)
		assert.are.equal(60, sparseByName["Skeletal Brute"].dps)
		assert.are.equal("Companion", sparseByName["Skeletal Brute"].source)

		-- Mixed numeric/non-numeric state changes keep the first state's value and don't poison measurements.
		local mixed = Combat.AverageOutputs({
			{ Value = 10, Shape = { n = 1 }, Other = 100 },
			{ Value = "ten", Shape = 5, Other = 200 },
		}, { 0.5, 0.5 })
		assert.are.equal(10, mixed.Value)
		assert.are.equal("table", type(mixed.Shape))
		assert.are.equal(1, mixed.Shape.n)
		assert.are.equal(150, mixed.Other)
	end)

	it("carries currencies and observed conversions through upgrade ranking costs", function()
		local rawDivine = "Rarity: RARE\nDivine Priced\nGold Ring\nImplicits: 0\n+100 to maximum Life"
		local rawExalted = "Rarity: RARE\nExalted Priced\nGold Ring\nImplicits: 0\n+90 to maximum Life"
		local rawOver = "Rarity: RARE\nOver Priced\nGold Ring\nImplicits: 0\n+80 to maximum Life"
		local function rank(extra)
			local request = {
				cmd = "planner.upgrades",
				stat = "Life",
				includeNodes = false,
				includeItems = false,
				candidatesOnly = true,
				budget = { amount = 10, currency = "divine" },
				candidates = {
					{ kind = "item", item = { raw = rawDivine }, slot = "Ring 1", cost = { amount = 5, currency = "divine" } },
					{ kind = "item", item = { raw = rawExalted }, slot = "Ring 1", cost = { amount = 15, currency = "exalted" } },
					{ kind = "item", item = { raw = rawOver }, slot = "Ring 1", cost = { amount = 20, currency = "divine" } },
				},
				constraints = { },
			}
			for key, value in pairs(extra or { }) do request[key] = value end
			return ok(request)
		end
		local function byName(result)
			local map = { }
			for _, row in ipairs(result.rows) do map[row.name] = row end
			return map
		end
		local withoutRate = rank()
		assert.are.equal("divine", withoutRate.budgetCurrency)
		assert.are.equal(10, withoutRate.budget)
		local noRate = byName(withoutRate)
		local divine = noRate["Divine Priced, Gold Ring"]
		local unknown = noRate["Exalted Priced, Gold Ring"]
		local over = noRate["Over Priced, Gold Ring"]
		assert.is_true(divine.withinBudget)
		assert.are.equal("within", divine.affordability)
		assert.are.equal("divine", divine.costCurrency)
		assert.is_nil(unknown.withinBudget)
		assert.are.equal("unknown", unknown.affordability)
		assert.is_false(unknown.affordabilityKnown)
		assert.are.equal("unknown", unknown.budgetComparison.status)
		assert.is_true(unknown.eligible)
		assert.is_false(over.withinBudget)
		assert.are.equal("over", over.affordability)
		assert.is_false(over.eligible)
		assert.is_truthy(table.concat(over.reasons, " "):find("over the 10 divine budget", 1, true))

		local withRate = byName(rank({
			currencyRates = {
				{ from = "exalted", to = "divine", rate = 0.2, observedAt = 1700000000, source = "fixture-market", depth = 7 },
			},
		}))
		local converted = withRate["Exalted Priced, Gold Ring"]
		assert.is_true(converted.withinBudget)
		assert.are.equal("within", converted.affordability)
		assert.is_true(converted.affordabilityKnown)
		assert.are.equal(3, converted.convertedCost.amount)
		assert.are.equal("divine", converted.convertedCost.currency)
		assert.are.equal(0.2, converted.costConversion.rate)
		assert.are.equal("exalted", converted.costConversion.from)
		assert.are.equal("divine", converted.costConversion.to)
		assert.are.equal("fixture-market", converted.costConversion.observedRate.source)
		assert.are.equal(1700000000, converted.costConversion.observedRate.observedAt)
		assert.are.equal(7, converted.costConversion.observedRate.depth)
		assert.are.equal(3, converted.comparableCost)

		-- Numeric costs remain unspecified and compatible with a numbered budget, but invalid costs are refused.
		local numeric = ok({
			cmd = "planner.upgrades",
			stat = "Life",
			budget = 10,
			includeNodes = false,
			includeItems = false,
			candidatesOnly = true,
			candidates = { { kind = "item", item = { raw = rawDivine }, slot = "Ring 1", cost = 5 } },
			constraints = { },
		})
		assert.is_true(numeric.rows[1].withinBudget)
		assert.are.equal("number", type(numeric.rows[1].cost))
		local Planner = LoadModule("Ext/Engine/Planner")
		for _, bad in ipairs({ -1, 0 / 0, math.huge }) do
			assert.has_error(function()
				Planner.Upgrades(build, {
					stat = "Life",
					includeNodes = false,
					includeItems = false,
					candidatesOnly = true,
					candidates = { { kind = "item", item = { raw = rawDivine }, slot = "Ring 1", cost = bad } },
					constraints = { },
				})
			end)
		end
		assert.has_error(function()
			Planner.Upgrades(build, {
				stat = "Life",
				includeNodes = false,
				includeItems = false,
				candidatesOnly = true,
				candidates = { { kind = "item", item = { raw = rawDivine }, slot = "Ring 1" } },
				prices = { ["Divine Priced, Gold Ring"] = -3 },
				constraints = { },
			})
		end)
	end)

end)
