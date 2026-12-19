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

end)
