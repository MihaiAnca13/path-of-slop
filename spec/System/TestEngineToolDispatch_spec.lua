-- Fork feature: every assistant engine command is reachable through Engine.Handle, with the documented names,
-- and read-only tools leave the open build as they found it.
describe("Engine assistant tool dispatch", function()
	local dkjson = require("dkjson")
	local Engine
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"
	local RING_A = "Rarity: RARE\nDispatch Ring A\nGold Ring\nImplicits: 0\n+80 to maximum Life"
	local RING_B = "Rarity: RARE\nDispatch Ring B\nGold Ring\nImplicits: 0\n+150 to maximum Life\n+30% to Fire Resistance"
	local PLATE = table.concat({
		"Rarity: RARE",
		"Dispatch Plate",
		"Fur Plate",
		"Item Level: 80",
		"Quality: 0",
		"Sockets: S",
		"Rune: None",
		"--------",
		"17% increased Armour",
		"+15 to maximum Life",
		"+15 to Strength",
	}, "\n")

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(tbl)
		local answer = request(tbl)
		assert.is_true(answer.ok, tostring(tbl.cmd) .. ": " .. tostring(answer.error))
		return answer
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		ok({ cmd = "load", file = FIXTURE, name = "Dispatch fixture" })
	end)

	it("answers every read-only inspection, crafting, trade, analysis and knowledge command", function()
		local before = ok({ cmd = "summary" }).summary.stats
		local commands = {
			{ cmd = "capabilities" },
			{ cmd = "build.inspect", sections = { "summary", "equipment" }, detail = "summary" },
			{ cmd = "data.search", query = "fire", categories = { "skills" }, limit = 3 },
			{ cmd = "metrics.list", scope = "offense" },
			{ cmd = "metrics.values", metrics = { "Life", "AverageHit", "MissingStat" } },
			{ cmd = "stat.explain", stat = "FireResist" },
			{ cmd = "checks.inspect" },
			{ cmd = "rank.candidates", kind = "item", metric = "Life", slot = "Ring 1", candidates = { { raw = RING_A }, { raw = RING_B } } },
			{ cmd = "item.inspect", raw = PLATE },
			{ cmd = "craft.actions", raw = PLATE },
			{ cmd = "craft.simulate", raw = PLATE, action = "quality" },
			{ cmd = "craft.plan", raw = PLATE, plan = { { action = "quality" } }, target = { quality = 20 }, prices = { ["Armourer's Scrap"] = 0.5 } },
			{ cmd = "craft.quote", raw = PLATE, route = { { action = "quality", targetQuality = 20 } }, prices = { ["Fur Plate"] = 1, ["Armourer's Scrap"] = 0.5 }, attempts = 2 },
			{ cmd = "craft.transitions", raw = PLATE, maxStates = 4, maxDepth = 1 },
			{ cmd = "craft.routes", raw = PLATE, target = { quality = 20 }, maxSteps = 1, prices = { ["Armourer's Scrap"] = 1 } },
			{ cmd = "item.observe", previous = PLATE, raw = PLATE:gsub("Quality: 0", "Quality: 20") },
			{ cmd = "trade.build", slot = "Weapon 1", league = "Standard" },
			{ cmd = "trade.listings", listings = { {
				id = "item1",
				listing = { price = { amount = 5, currency = "exalted" } },
				item = {
					rarity = "Rare", name = "Doom Loop", typeLine = "Gold Ring", baseType = "Gold Ring", ilvl = 80,
					explicitMods = { { description = "+100 to maximum Life" } },
				},
			} } },
			{ cmd = "resources.owned", currency = { exalted = 10 } },
			{ cmd = "analysis.sensitivity", property = "life", values = { 0, 100 }, stat = "Life", slot = "Ring 1" },
			{ cmd = "analysis.breakpoints", property = "fireResistance", values = { 0, 75, 120 }, stat = "TotalEHP", slot = "Ring 1" },
			{ cmd = "analysis.search", candidates = { items = { { raw = RING_A, slot = "Ring 1", cost = 1 } } }, objectives = { "Life" }, maxEvaluations = 2 },
			{ cmd = "analysis.encounter", duration = 10, actions = { { skill = 1, at = 0, duration = 10 } } },
			{ cmd = "analysis.uncertainty", metric = "Life", inputs = { { name = "buffOnslaught", values = { false, true } } } },
			{ cmd = "knowledge.mechanic_support", mechanic = "traps" },
			{ cmd = "knowledge.patch_impact" },
			{ cmd = "knowledge.compare_versions", revisions = { "a", "b" } },
		}
		for _, command in ipairs(commands) do
			local answer = ok(command)
			assert.is_nil(answer.error)
		end
		local after = ok({ cmd = "summary" }).summary.stats
		for key, value in pairs(before) do
			if type(value) == "number" then
				assert.is_true(math.abs(value - (after[key] or 0)) < 1e-6, "read-only tools changed " .. key)
			end
		end
	end)

	it("restores configuration and character level with one undo after parts.apply", function()
		local before = ok({ cmd = "summary" }).summary
		local parts = ok({ cmd = "parts.export" }).parts
		parts.level = { level = 62, auto = false }
		parts.config.input.buffOnslaught = true
		local applied = ok({ cmd = "parts.apply", data = parts, which = { "config", "level" } })
		assert.are.equal(62, applied.summary.level)
		assert.is_true(applied.summary.stats.CombinedDPS > before.stats.CombinedDPS)
		ok({ cmd = "undo" })
		local after = ok({ cmd = "summary" }).summary
		assert.are.equal(before.level, after.level)
		assert.is_true(math.abs(before.stats.CombinedDPS - after.stats.CombinedDPS) < 1e-6)
	end)

	it("reports journal edit identities and restores transaction snapshots including redo history", function()
		local before = ok({ cmd = "journal.state" }).state
		local xml_before = ok({ cmd = "save" }).xml
		ok({ cmd = "journal.snapshot" })
		ok({ cmd = "config.set", var = "conditionFullLife", value = true })
		local edited = ok({ cmd = "journal.state" }).state
		assert.are.equal(before.epoch, edited.epoch)
		assert.is_true(edited.sequence > before.sequence)
		assert.is_true(edited.entryId > 0)
		ok({ cmd = "journal.restore" })
		local restored = ok({ cmd = "journal.state" }).state
		assert.are.equal(before.cursor, restored.cursor)
		assert.are.equal(before.length, restored.length)
		assert.are.equal(before.sequence, restored.sequence)
		assert.are.equal(before.epoch, restored.epoch)
		assert.are.equal(xml_before, ok({ cmd = "save" }).xml)

		ok({ cmd = "config.set", var = "buffOnslaught", value = true })
		ok({ cmd = "config.set", var = "buffArcaneSurge", value = true })
		local xml_b = ok({ cmd = "save" }).xml
		ok({ cmd = "undo" })
		local xml_a = ok({ cmd = "save" }).xml
		ok({ cmd = "journal.snapshot" })
		ok({ cmd = "config.set", var = "buffOnslaught", value = false })
		ok({ cmd = "journal.restore" })
		assert.are.equal(xml_a, ok({ cmd = "save" }).xml)
		assert.is_true(ok({ cmd = "journal.state" }).state.canRedo)
		ok({ cmd = "redo" })
		assert.are.equal(xml_b, ok({ cmd = "save" }).xml)
		ok({ cmd = "journal.discard" })
	end)

	it("replays a returned analysis package and tolerates work/config request metadata", function()
		local search = ok({
			cmd = "analysis.search",
			candidates = { items = { { raw = RING_B, slot = "Ring 1", cost = 1, currency = "exalted" } } },
			objectives = { "Life" },
			budget = { amount = 5, currency = "exalted" },
			maxEvaluations = 2,
		})
		local package
		for _, row in ipairs(search.packages or { }) do
			if row.id ~= "base" and row.replay then
				package = row
				break
			end
		end
		assert.is_truthy(package, "search returned no replayable package")
		assert.is_table(package.replay.operations)
		local replayed = ok({
			cmd = "analysis.replay",
			package = package,
			_work = { cancelFile = "/tmp/opencode/no-such-cancel-file", ignoredField = true },
			config = { note = "ignored request metadata" },
		})
		assert.is_true(replayed.replayable)
		assert.is_true(replayed.costKnown)
		assert.are.equal(1, replayed.cost)
		assert.is_true(replayed.withinBudget)
		assert.are.equal(package.metrics.Life, replayed.metrics.Life)
		assert.is_table(replayed.operations)
		local replayBlock = ok({ cmd = "analysis.replay", replay = package.replay, _work = { extra = true } })
		assert.is_true(replayBlock.replayable)
		assert.are.equal(package.metrics.Life, replayBlock.metrics.Life)
		local metadata = ok({ cmd = "summary", _work = { cancelFile = "/tmp/opencode/missing", custom = "tolerated" }, config = { ignored = true } })
		assert.is_table(metadata.summary)
	end)

	it("refuses unknown commands with a clear error", function()
		local answer = request({ cmd = "no.such.command" })
		assert.is_false(answer.ok)
		assert.matches("unknown cmd", answer.error)
	end)
end)
