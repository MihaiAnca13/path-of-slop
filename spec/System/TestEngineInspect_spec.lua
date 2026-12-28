-- Fork feature: Inspect.lua. Read-only inspection, data search, metrics, explanations, checks and rankings.
describe("Engine inspect", function()
	local dkjson = require("dkjson")
	local Engine, Inspect
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(tbl)
		local answer = request(tbl)
		assert.is_true(answer.ok, answer.error)
		return answer
	end

	local function hasKey(value, key)
		return type(value) == "table" and value[key] ~= nil
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		Inspect = LoadModule("Ext/Engine/Inspect")
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
	end)

	it("reports capabilities, versions, data sources and limits", function()
		local caps = Inspect.Capabilities(build)
		assert.is_nil(caps.commandSchemas, "capabilities is compact by default")
		assert.is_nil(caps.commandSchemaDefinitions, "capabilities omits schema definitions by default")
		local schemas = ok({ cmd = "schema.get", all = true }).schemas
		assert.is_table(schemas)
		assert.is_table(caps.commandSummaries)
		assert.is_table(caps.schemaAccess)
		assert.are.equal("schema.get", caps.schemaAccess.command)
		assert.are.equal(launch.versionNumber, caps.engineVersion)
		assert.is_string(caps.gameVersion)
		assert.is_string(caps.dataRevision)
		assert.are.equal(tostring(latestTreeVersion), caps.treeVersion)
		assert.is_true(caps.dataRevision ~= "1_0")
		assert.is_true(caps.dataRevision:find("tree=" .. caps.treeVersion, 1, true) ~= nil)
		assert.is_table(caps.luaCheckout)
		assert.is_boolean(caps.luaCheckout.dirtyKnown)
		if caps.luaCheckout.dirtyKnown then
			assert.is_boolean(caps.luaCheckout.dirty)
			assert.is_true(caps.luaCheckout.dirty == true or caps.luaCheckout.dirty == false)
		else
			assert.are.equal("unknown", caps.luaCheckout.dirty)
			assert.are.equal("unknown", caps.luaCheckout.status)
			assert.is_false(caps.luaCheckout.clean)
		end
		assert.is_number(caps.luaCheckout.dirtyCount)
		assert.is_table(caps.luaCheckout.dirtyFiles)
		assert.is_table(caps.luaCheckout.dirtyFileDigests)
		assert.are.equal(caps.luaCheckout.dirtyCount, #caps.luaCheckout.dirtyFiles)
		if caps.luaCheckout.dirtyKnown then
			assert.are.equal(caps.luaCheckout.dirty, caps.luaCheckout.dirtyCount > 0)
		end
		assert.are.equal(caps.luaCheckout.revision, caps.luaRevision)
		assert.are.equal(caps.luaCheckout.dirty, caps.luaDirty)
		assert.are.equal(caps.luaCheckout.dirtyKnown, caps.luaDirtyKnown)
		assert.are.equal(caps.luaCheckout.contentDigest, caps.luaContentDigest)
		assert.are.equal(caps.luaCheckout.dirtyDigest, caps.luaDirtyDigest)
		assert.are.equal(caps.luaCheckout.diffDigest, caps.luaDiffDigest)
		assert.are.equal(caps.luaCheckout.artifactDigest, caps.luaArtifactDigest)
		assert.are.equal(caps.luaCheckout.dirtyContentsKnown, caps.luaDirtyContentsKnown)
		assert.are.equal(caps.luaCheckout.artifactsKnown, caps.luaArtifactsKnown)
		assert.are.equal(caps.luaCheckout.dirtyFiles, caps.luaDirtyFiles)
		assert.are.equal(caps.luaCheckout.dirtyFileDigests, caps.luaDirtyFileDigests)
		assert.is_table(caps.luaCheckout.artifactManifest)
		assert.is_table(caps.provenance)
		assert.are.equal("executing", caps.provenance.kind)
		assert.are.equal(caps.luaContentDigest, caps.provenance.contentDigest)
		assert.are.equal(caps.luaDirtyDigest, caps.provenance.dirtyDigest)
		assert.are.equal(caps.luaDiffDigest, caps.provenance.diffDigest)
		assert.are.equal(caps.luaArtifactDigest, caps.provenance.artifactDigest)
		assert.is_string(caps.provenance.engineLifecycleId)
		assert.is_string(caps.provenance.executionId)
		assert.are.equal(caps.provenance.executionId, Inspect.Provenance().executionId)
		assert.are.equal(caps.provenance.executionId, Inspect.Capabilities(build).provenance.executionId)
		assert.is_table(caps.provenance.hostArtifacts)
		assert.is_false(caps.provenance.hostArtifacts.known)
		if caps.luaCheckout.revision then
			assert.is_string(caps.luaCheckout.root)
			assert.is_string(caps.luaCheckout.shortRevision)
			assert.is_true(caps.luaCheckout.revision:match("^%x+$") ~= nil)
			assert.is_true(#caps.luaCheckout.shortRevision >= 7)
			assert.is_true(caps.dataRevision:find("checkout=" .. caps.luaCheckout.shortRevision, 1, true) ~= nil)
			if caps.luaCheckout.dirty == true then
				assert.is_true(caps.dataRevision:find("+dirty", 1, true) ~= nil)
				assert.is_string(caps.luaCheckout.dirtyDigest)
				assert.is_string(caps.luaCheckout.contentDigest)
				assert.is_true(caps.dataRevision:find("content=" .. caps.luaCheckout.contentDigest, 1, true) ~= nil)
			end
		else
			assert.is_nil(caps.luaCheckout.root)
			assert.is_nil(caps.luaCheckout.shortRevision)
			assert.is_true(caps.dataRevision:find("checkout=unknown", 1, true) ~= nil)
		end
		if caps.luaCheckout.contentDigest then
			assert.is_string(caps.luaCheckout.contentDigest)
			assert.is_true(caps.dataRevision:find("content=" .. caps.luaCheckout.contentDigest, 1, true) ~= nil)
		end
		if caps.luaCheckout.dirty == true then
			assert.is_string(caps.luaCheckout.dirtyDigest)
			assert.are.equal(#caps.luaCheckout.dirtyFiles, #caps.luaCheckout.dirtyFileDigests)
		end
		assert.is_true(#caps.commands >= 7)
		assert.is_true(#caps.metrics > 50)
		assert.is_true(#caps.dataSources >= 6)
		local sources = { }
		for _, source in ipairs(caps.dataSources) do
			sources[source.id] = source
			assert.is_boolean(source.available)
			assert.is_string(source.revision)
			assert.is_table(source.categories)
		end
		assert.is_true(sources.gems.available)
		assert.is_true(sources.bases.available)
		assert.is_true(sources.modifiers.available)
		assert.are.equal(caps.dataRevision, sources.gems.revision)
		assert.is_number(caps.limits.searchDefaultLimit)
		assert.is_number(caps.limits.searchMaxLimit)
		assert.is_true(caps.buildLoaded)
		assert.are.equal("Combined DPS", caps.metricLabels.CombinedDPS.label)
		local commandNames = { }
		for _, name in ipairs(caps.commands) do
			commandNames[name] = true
			local summary = caps.commandSummaries[name]
			assert.is_table(summary)
			assert.is_string(summary.module)
			assert.is_boolean(summary.readOnly)
			assert.is_string(summary.request)
			local info = schemas[name]
			assert.is_table(info)
			assert.is_string(info.module)
			assert.is_boolean(info.readOnly)
			assert.is_boolean(info.mutates)
			assert.is_string(info.request)
			assert.is_nil(info.request:find("...", 1, true), name .. " request still contains an ellipsis")
			assert.is_table(info.schema)
			assert.are.equal("object", info.schema.type)
			assert.is_table(info.schema.properties)
			assert.is_table(info.schema.properties.cmd)
			assert.is_table(info.schema.properties._work, name .. " should accept cooperative cancellation metadata")
			assert.is_table(info.response, name .. " has no response contract")
			assert.are.equal("object", info.response.type)
			assert.is_table(info.response.properties)
			assert.is_table(info.response.properties.ok)
			assert.is_table(info.response.properties.error)
			assert.is_table(info.response.properties.partial)
			assert.is_table(info.response.properties.cancelled)
			assert.is_table(info.response.properties.stopReason)
			assert.is_table(info.response.properties.coverage)
			assert.is_table(info.arguments)
			local sawWork = false
			for _, argument in ipairs(info.arguments) do
				if argument.name == "_work" then
					sawWork = true
					assert.is_false(argument.required)
				end
			end
			assert.is_true(sawWork, name .. " arguments missing _work")
			assert.is_table(info.examples)
			assert.is_true(#info.examples >= 1, name .. " has no example")
			assert.is_table(info.unsupported)
			assert.is_string(info.description)
		end
		for _, expected in ipairs({
			"ping", "load", "tree", "planner.upgrades", "trade.build", "trade.simulate",
			"craft.simulate", "craft.actions", "item.inspect", "analysis.sensitivity",
			"analysis.breakpoints", "analysis.search", "analysis.replay",
			"knowledge.mechanic_support", "knowledge.patch_impact", "knowledge.compare_versions",
			"resources.owned", "trade.listings", "capabilities", "build.inspect",
			"data.search", "metrics.list", "metrics.values", "stat.explain", "checks.inspect", "rank.candidates",
			"journal.state",
		}) do
			assert.is_truthy(commandNames[expected], expected .. " is missing from capabilities.commands")
			assert.is_table(schemas[expected], expected .. " has no command metadata")
		end
		assert.are.equal("Crafting", schemas["craft.simulate"].module)
		assert.are.equal("Analysis", schemas["analysis.sensitivity"].module)
		assert.are.equal("Knowledge", schemas["knowledge.mechanic_support"].module)
		assert.are.equal("Inspect", schemas["rank.candidates"].module)
		assert.are.equal("Journal", schemas["journal.state"].module)
		assert.is_true(schemas["journal.state"].readOnly)
		assert.are.equal("Analysis", schemas["analysis.replay"].module)
		assert.is_true(schemas["analysis.replay"].readOnly)
		for _, removed in ipairs({
			"analysis.item_targets", "analysis.acquisition_routes",
			"knowledge.explain_interaction", "knowledge.search_builds",
			"knowledge.compare_collection", "knowledge.compare_observation",
		}) do
			assert.is_nil(commandNames[removed], removed .. " should not be advertised")
			assert.is_nil(schemas[removed], removed .. " should have no schema")
		end
		assert.is_true(#caps.commands > 70)
	end)

	it("inspects selected build sections at summary and full detail", function()
		local summary = Inspect.Build(build, { detail = "summary", sections = {
			"summary", "equipment", "skills", "trees", "sets", "configuration",
			"selectedSkill", "companion", "character", "stats", "parts",
		} })
		local b = summary.build
		assert.are.equal("summary", summary.detail)
		assert.are.equal("Witch", b.summary.className)
		assert.is_true(b.summary.allocatedNodes > 10)
		assert.is_table(b.equipment.items)
		assert.is_true(#b.equipment.items > 5)
		assert.is_nil(b.equipment.items[1].lines)
		assert.is_table(b.equipment.inventory)
		assert.is_table(b.skills.groups)
		assert.is_true(#b.skills.groups > 0)
		assert.are.equal(build.mainSocketGroup, b.skills.main)
		for _, group in ipairs(b.skills.groups) do
			for _, gem in ipairs(group.gems) do
				assert.is_nil(gem.lines)
			end
		end
		assert.is_table(b.trees.allocated)
		assert.is_true(#b.trees.allocated > 0)
		assert.is_nil(b.trees.tree)
		assert.is_table(b.trees.specs)
		assert.is_table(b.sets.itemSets)
		assert.is_true(#b.sets.itemSets >= 1)
		assert.are.equal(build.itemsTab.activeItemSet.weaponSet, b.sets.weaponSets.shownSet)
		assert.is_table(b.configuration.sections)
		assert.is_true(#b.configuration.sections > 0)
		assert.is_table(b.configuration.combat.profile)
		assert.is_table(b.configuration.uptimes)
		assert.are.equal("Fireball", b.selectedSkill.activeSkill.name)
		assert.is_table(b.companion)
		assert.is_boolean(b.companion.present)
		assert.is_false(b.character.linked)
		assert.is_table(b.stats.summary)
		assert.is_number(b.stats.pools.Life)
		assert.is_number(b.stats.attributes.Int)
		assert.is_number(b.stats.timing.Speed)
		assert.is_number(b.stats.resistances.Fire.value)
		assert.is_number(b.stats.resistances.Fire.cap)
		assert.is_number(b.stats.maxHit.FireMaximumHitTaken)
		assert.is_true(b.parts.summaryOnly)

		local full = Inspect.Build(build, { detail = "full", sections = { "equipment", "skills", "trees", "parts" } })
		local fb = full.build
		assert.is_nil(fb.summary)
		assert.is_table(fb.equipment.items[1].lines)
		assert.is_true(#fb.equipment.items[1].lines > 0)
		local foundGemLines = false
		for _, group in ipairs(fb.skills.groups) do
			for _, gem in ipairs(group.gems) do
				if gem.lines then foundGemLines = true end
			end
		end
		assert.is_true(foundGemLines)
		assert.is_table(fb.trees.tree.nodes)
		assert.is_true(#fb.trees.tree.nodes > 100)
		assert.is_table(fb.parts.tree)
		assert.is_table(fb.parts.items)
		assert.is_table(fb.parts.skills)
		assert.is_nil(fb.parts.summaryOnly)

		assert.has_error(function()
			Inspect.Build(build, { sections = { "nope" } })
		end)
		local one = Inspect.Build(build, { sections = { "summary" } })
		assert.is_table(one.build.summary)
		assert.is_nil(one.build.equipment)
	end)

	it("searches skills, supports, passives, uniques, bases, runes and modifiers", function()
		local function search(query, categories, limit)
			return Inspect.SearchData(build, { query = query, categories = categories, limit = limit })
		end
		local skills = search("Fireball", { "skills" })
		assert.is_true(skills.total > 0)
		assert.is_true(#skills.rows > 0)
		for _, row in ipairs(skills.rows) do
			assert.are.equal("skill", row.kind)
			assert.is_string(row.id)
			assert.is_table(row.properties)
			assert.is_boolean(row.applicable)
			assert.is_string(row.sourceVersion)
		end
		local supports = search("Controlled Destruction", { "supports" })
		assert.is_true(supports.total > 0)
		assert.are.equal("support", supports.rows[1].kind)
		local passives = search("Fire", { "passives" }, 20)
		assert.is_true(passives.total > 0)
		assert.are.equal("passive", passives.rows[1].kind)
		assert.is_table(passives.rows[1].properties.stats)
		local uniques = search("Headhunter", { "uniques" })
		assert.is_true(uniques.total > 0)
		assert.are.equal("unique", uniques.rows[1].kind)
		assert.is_string(uniques.rows[1].properties.raw)
		local bases = search("Sapphire Ring", { "bases" })
		assert.is_true(bases.total > 0)
		assert.are.equal("base", bases.rows[1].kind)
		assert.is_table(bases.rows[1].properties.tags)
		local runes = search("Desert Rune", { "runes" })
		assert.is_true(runes.total > 0)
		assert.are.equal("rune", runes.rows[1].kind)
		assert.is_table(runes.rows[1].properties.slots)
		local mods = search("maximum Life", { "modifiers" }, 5)
		assert.is_true(mods.total > 0)
		assert.are.equal("modifier", mods.rows[1].kind)
		assert.is_table(mods.rows[1].properties.lines)
		assert.is_true(mods.truncated)
		assert.are.equal(5, #mods.rows)

		local capped = search("e", nil, 9999)
		assert.are.equal(200, capped.limit)
		assert.is_true(#capped.rows <= 200)
		assert.is_true(capped.truncated)
		assert.is_table(capped.categories)
		assert.is_true(#capped.categories == 7)

		assert.has_error(function()
			Inspect.SearchData(build, { query = "x", categories = { "nope" } })
		end)
		assert.has_error(function()
			Inspect.SearchData(build, { query = "x", limit = 0 })
		end)
	end)

	it("finds what needs, produces and removes something, following named buffs and flagging unparsed lines", function()
		local function find(name, query, role, category, unparsed)
			local answer = Inspect.SearchData(build, { query = query, role = role, categories = { category }, unparsed = unparsed, limit = 200 })
			for _, row in ipairs(answer.rows) do
				if row.name:find(name, 1, true) then return row.matches[1] end
			end
		end
		assert.is_truthy(find("Engage", "Parried", "needs", "skills"))
		assert.is_truthy(find("Eviscerate", "Frenzy Charge", "needs", "skills"))
		assert.is_true(find("Greentusk", "Parried", "removes", "uniques", true).unparsed)
		assert.is_nil(find("Keelhaul", "charges per Second", "removes", "uniques"))
		-- Duality only says "Gain Finality"; the keyword popup says it skips to the Final Strike
		local duality = find("Duality", "Final Strike", "removes", "uniques")
		assert.are.equal("Finality", duality.buff)
		assert.is_truthy(duality.buffText:find("skip to their Final Strike", 1, true))
		-- The threshold line belongs to the version before 1.0; the current item grants Executioner
		assert.are.equal("Executioner", find("Myris Uxor", "Culling Strike", "produces", "uniques").buff)
		assert.is_nil(Inspect.SearchData(build, { query = "Fireball", categories = { "skills" } }).rows[1].matches)
		assert.has_error(function() Inspect.SearchData(build, { query = "x", role = "breaks" }) end)
		assert.has_error(function() Inspect.SearchData(build, { query = "x", unparsed = "yes" }) end)
	end)

	it("lists metrics with honest labels, units and kinds", function()
		local answer = Inspect.Metrics(build, {})
		assert.are.equal("Fireball", answer.skill.name)
		assert.is_table(answer.metrics)
		local byId = { }
		for _, metric in ipairs(answer.metrics) do
			byId[metric.id] = metric
			assert.is_string(metric.label)
			assert.is_string(metric.unit)
			assert.is_string(metric.kind)
			assert.is_string(metric.definition)
			assert.is_boolean(metric.available)
			if metric.available then
				assert.is_number(metric.value)
			end
		end
		local combined = byId.CombinedDPS
		assert.are.equal("Combined DPS", combined.label)
		assert.are.equal("damage/second", combined.unit)
		assert.are.equal("total_damage", combined.kind)
		assert.is_true(combined.available)
		assert.is_true(combined.definition:find("TotalDPS", 1, true) ~= nil)
		local hit = byId.TotalDPS
		assert.are.equal("Hit DPS", hit.label)
		assert.are.equal("damage/second", hit.unit)
		assert.are.equal("total_damage", hit.kind)
		local speed = byId.Speed
		assert.are.equal("Attack/Cast Speed", speed.label)
		assert.are.equal("rate", speed.kind)
		assert.are.equal("actions/second", speed.unit)
		local avg = byId.AverageHit
		assert.are.equal("Average Hit", avg.label)
		assert.are.equal("average_hit", avg.kind)
		assert.are.equal("damage", avg.unit)
		local res = byId.FireResist
		assert.are.equal("resistance", res.kind)
		assert.are.equal("%", res.unit)
		local attr = byId.Str
		assert.are.equal("attribute", attr.kind)
		local cost = byId.ManaCost
		assert.is_true(cost.available)
		assert.are.equal("cost", cost.kind)
		assert.are.equal("cost", byId.LifeCost.kind)
		assert.are.equal("cost", byId.SpiritCost.kind)
		assert.are.equal("recovery", byId.LifeRecovery.kind)
		assert.are.equal("recovery", byId.ManaRecovery.kind)
		assert.are.equal("recovery", byId.EnergyShieldRecovery.kind)
		assert.are.equal("other", byId.LifeReserved.kind)
		local maxHit = byId.FireMaximumHitTaken
		assert.is_true(maxHit.available)
		assert.are.equal("pool", maxHit.kind)
		local withIgnite = byId.WithIgniteDPS
		assert.are.equal("damage/second", withIgnite.unit)
		assert.are.equal("total_damage", withIgnite.kind)

		-- The fixture's Fireball is not in Average Damage mode; Sunder-like skills are. Verify labels/units
		-- follow PoB's showAverage flag instead of claiming DPS.
		local skill = build.calcsTab.mainEnv.player.mainSkill
		local old = skill.skillData.showAverage
		skill.skillData.showAverage = true
		local average = Inspect.Metrics(build, { scope = "offense" })
		skill.skillData.showAverage = old
		local avgCombined, avgIgnite, avgBleed, avgPoison
		for _, metric in ipairs(average.metrics) do
			if metric.id == "CombinedDPS" then avgCombined = metric end
			if metric.id == "WithIgniteDPS" then avgIgnite = metric end
			if metric.id == "WithBleedDPS" then avgBleed = metric end
			if metric.id == "WithPoisonDPS" then avgPoison = metric end
		end
		assert.is_truthy(avgCombined)
		assert.are.equal("damage", avgCombined.unit)
		assert.are.equal("total_damage", avgCombined.kind)
		assert.is_truthy(avgCombined.label:find("Combined Damage per Use", 1, true))
		assert.is_truthy(avgCombined.definition:find("per use", 1, true))
		assert.is_true(#average.warnings > 0)
		for _, metric in ipairs({ avgIgnite, avgBleed, avgPoison }) do
			assert.is_truthy(metric)
			assert.are.equal("damage", metric.unit, metric.id)
			assert.are.equal("total_damage", metric.kind, metric.id)
			assert.is_truthy(metric.label:find("Damage per Use", 1, true), metric.label)
			assert.is_truthy(metric.definition:find("per use", 1, true), metric.definition)
		end

		local resourceOnly = Inspect.Metrics(build, { scope = "resources" })
		for _, metric in ipairs(resourceOnly.metrics) do
			assert.is_true(metric.scope == "resources")
		end
		local unmatched = Inspect.Metrics(build, { skill = "Frostbolt" })
		assert.is_false(unmatched.skill.matched)
		assert.is_true(#unmatched.warnings > 0)
		assert.has_error(function()
			Inspect.Metrics(build, { scope = "bogus" })
		end)
	end)

	it("reads any discovered metric or nested output path and reports missing ones", function()
		local output = build.calcsTab.mainOutput
		local answer = ok({
			cmd = "metrics.values",
			metrics = { "AverageHit", "FireResist", "ManaCost", "DefinitelyNotAStat" },
		})
		assert.are.equal(output.AverageHit, answer.values.AverageHit)
		assert.are.equal(output.FireResist, answer.values.FireResist)
		assert.are.equal(output.ManaCost, answer.values.ManaCost)
		assert.is_nil(answer.values.DefinitelyNotAStat)
		assert.are.equal(1, #answer.missing)
		assert.are.equal("DefinitelyNotAStat", answer.missing[1])
		assert.are.equal("Average Hit", answer.metricInfo.AverageHit.label)
		assert.is_table(answer.metricInfo.DefinitelyNotAStat)
		assert.are.equal("unknown", answer.metricInfo.DefinitelyNotAStat.unit)

		local savedMinion = output.Minion
		output.Minion = { AverageHit = 1234.5, CombinedDPS = 4321.5 }
		local nested = Inspect.Values(build, {
			metrics = { "Minion.AverageHit", "MinionCombinedDPS", "Minion.CombinedDPS", "Minion.Missing" },
		})
		output.Minion = savedMinion
		assert.are.equal(1234.5, nested.values["Minion.AverageHit"])
		assert.are.equal(4321.5, nested.values["MinionCombinedDPS"])
		assert.are.equal(4321.5, nested.values["Minion.CombinedDPS"])
		assert.are.equal("Minion.Missing", nested.missing[1])

		assert.has_error(function()
			Inspect.Values(build, {})
		end)
	end)

	it("reports whether combat/uptimes are active without averaging metrics.list", function()
		local inactive = Inspect.Metrics(build, {})
		assert.is_table(inactive.scenario)
		assert.is_false(inactive.scenario.active)
		assert.is_false(inactive.scenario.averaged)
		assert.is_false(inactive.averaged)
		assert.is_truthy(inactive.note:find("not averaged", 1, true))

		ok({ cmd = "combat.set", profile = { preset = "boss" } })
		ok({ cmd = "uptime.set", uptimes = { { var = "buffOnslaught", percent = 50 } } })
		local active = Inspect.Metrics(build, {})
		assert.is_true(active.scenario.active)
		assert.is_true(active.scenario.states >= 2)
		assert.is_false(active.scenario.averaged)
		assert.is_truthy(active.scenario.note:find("not averaged", 1, true))
		local combined
		for _, metric in ipairs(active.metrics) do
			if metric.id == "CombinedDPS" then combined = metric end
		end
		assert.are.equal(build.calcsTab.mainOutput.CombinedDPS, combined.value)
	end)

	it("explains supported stats with breakdown and drill-down, and reports unsupported ones honestly", function()
		local fire = Inspect.ExplainStat(build, { stat = "FireResist" })
		assert.is_true(fire.supported)
		assert.is_number(fire.value)
		assert.are.equal("Fire Resistance", fire.label)
		assert.are.equal("resistance", fire.kind)
		assert.is_table(fire.breakdown)
		assert.is_true(#fire.breakdown.stages > 0)
		assert.is_table(fire.breakdown.conditions)
		assert.is_number(fire.breakdown.caps.max)
		assert.is_true(fire.breakdown.caps.max >= fire.value)
		assert.is_table(fire.breakdown.rounding)
		assert.are.equal(fire.value, fire.breakdown.rounding.raw)
		local hasItem = false
		for _, source in ipairs(fire.sources) do
			if source.source.kind == "item" then hasItem = true end
		end
		assert.is_true(hasItem)

		local storm = Inspect.ExplainStat(build, { stat = "FireResist", source = { item = "Storm Shroud" } })
		assert.is_true(storm.supported)
		assert.is_true(#storm.sources > 0)
		for _, row in ipairs(storm.sources) do
			assert.are.equal("item", row.source.kind)
			assert.is_truthy(tostring(row.source.name):find("Storm Shroud", 1, true))
		end

		local speed = Inspect.ExplainStat(build, { stat = "TotalDPS", source = { gem = "Controlled Destruction" } })
		assert.is_true(speed.supported)
		assert.is_true(#speed.sources > 0)
		for _, row in ipairs(speed.sources) do
			assert.are.equal("gem", row.source.kind)
			assert.are.equal(1, row.source.group)
		end

		local str = Inspect.ExplainStat(build, { stat = "Str", source = { passive = 57710 } })
		assert.is_false(str.supported)
		assert.is_truthy(str.reason)
		assert.is_true(#str.sources > 0)
		for _, row in ipairs(str.sources) do
			assert.are.equal("passive", row.source.kind)
			assert.are.equal(57710, row.source.id)
		end

		local combined = Inspect.ExplainStat(build, { stat = "CombinedDPS" })
		assert.is_false(combined.supported)
		assert.is_number(combined.value)
		assert.is_truthy(combined.reason:find("does not expose", 1, true))
		assert.are.equal(0, #combined.breakdown.stages)
		assert.is_true(#combined.notes > 0)
		local tableFull = Inspect.ExplainStat(build, { stat = "PhysicalMaximumHitTaken", detail = "full" })
		assert.is_true(tableFull.supported)
		assert.are.equal("full", tableFull.detail)
		assert.is_table(tableFull.breakdown.tables)
		assert.is_true(#tableFull.breakdown.tables > 0)
		local tableSummary = Inspect.ExplainStat(build, { stat = "PhysicalMaximumHitTaken", detail = "summary" })
		assert.is_true(tableSummary.supported)
		assert.are.equal("summary", tableSummary.detail)
		assert.is_nil(tableSummary.breakdown.tables)
		assert.is_true(#tableSummary.breakdown.stages > 0)
		assert.has_error(function()
			Inspect.ExplainStat(build, { stat = "Life", detail = "bogus" })
		end)
		assert.has_error(function()
			Inspect.ExplainStat(build, { stat = "" })
		end)
	end)

	it("reports checks with structured affected sources", function()
		local result = Inspect.Checks(build)
		assert.is_table(result.problems)
		assert.is_table(result.counts)
		assert.is_table(result.affected)
		local keys = { }
		for _, problem in ipairs(result.problems) do
			keys[problem.key] = problem
		end
		assert.is_truthy(keys["attribute.Int"])
		local affected = { }
		for _, entry in ipairs(result.affected) do
			assert.is_string(entry.key)
			assert.is_table(entry.source)
			assert.is_string(entry.source.kind)
			affected[entry.key] = affected[entry.key] or { }
			table.insert(affected[entry.key], entry)
		end
		for _, problem in ipairs(result.problems) do
			assert.is_true(#(affected[problem.key] or { }) > 0, problem.key .. " has no affected source")
		end
		local req = affected["attribute.Int"][1]
		assert.is_true(req.source.kind == "gem" or req.source.kind == "item" or req.source.kind == "requirement")
		assert.are.equal("Int", req.source.attribute or "Int")
	end)

	it("ranks item candidates with unsorted rows, sorted rows and truncation", function()
		local rawSmall = "Rarity: RARE\nTest Small Band\nGold Ring\nImplicits: 0\n+40 to maximum Life"
		local rawBig = "Rarity: RARE\nTest Big Band\nGold Ring\nImplicits: 0\n+120 to maximum Life"
		local answer = Inspect.Candidates(build, {
			kind = "item",
			metric = "Life",
			slot = "Ring 1",
			candidates = { { raw = rawSmall }, { raw = rawBig } },
		})
		assert.are.equal("item", answer.kind)
		assert.are.equal("Life", answer.metric)
		assert.are.equal("Life", answer.metricLabel)
		assert.is_number(answer.base)
		assert.is_true(answer.base > 0)
		assert.are.equal(2, answer.total)
		assert.is_false(answer.truncated)
		assert.is_true(#answer.rows == 2 and #answer.sorted == 2)
		-- Unsorted rows keep candidate order; sorted puts the larger benefit first.
		assert.is_truthy(answer.rows[1].name:find("Test Small Band", 1, true))
		assert.is_truthy(answer.rows[2].name:find("Test Big Band", 1, true))
		assert.is_truthy(answer.sorted[1].name:find("Test Big Band", 1, true))
		assert.is_true(answer.sorted[1].benefit > answer.sorted[2].benefit)

		local limited = Inspect.Candidates(build, {
			kind = "item",
			metric = "Life",
			slot = "Ring 1",
			candidates = { { raw = rawSmall }, { raw = rawBig } },
			limit = 1,
		})
		assert.are.equal(2, limited.total)
		assert.is_true(limited.truncated)
		assert.are.equal(1, #limited.rows)
		assert.are.equal(1, #limited.sorted)
		assert.is_truthy(limited.rows[1].name:find("Test Small Band", 1, true))
		assert.is_truthy(limited.sorted[1].name:find("Test Big Band", 1, true))

		local unsortedOnly = Inspect.Candidates(build, {
			kind = "item",
			metric = "Life",
			slot = "Ring 1",
			candidates = { { raw = rawSmall }, { raw = rawBig } },
			sort = false,
		})
		assert.is_nil(unsortedOnly.sorted)
		assert.is_true(#unsortedOnly.rows == 2)
		assert.are.equal(2, unsortedOnly.total)
		assert.is_false(unsortedOnly.truncated)

		local priced = Inspect.Candidates(build, {
			kind = "item",
			metric = "Life",
			slot = "Ring 1",
			candidates = { { raw = rawSmall, cost = 5 }, { raw = rawBig, cost = 50 } },
			budget = 10,
		})
		assert.are.equal(5, priced.rows[1].cost)
		assert.is_true(priced.rows[1].eligible)
		assert.are.equal(50, priced.rows[2].cost)
		assert.is_false(priced.rows[2].eligible)
		assert.is_false(priced.rows[2].withinBudget)
		assert.is_true(priced.sorted[1].cost == 5)
	end)

	it("passes constraint aggregation and per-state constraints through candidate ranking", function()
		local raw = "Rarity: RARE\nState Rank Band\nGold Ring\nImplicits: 0\n+100 to maximum Life"
		local answer = Inspect.Candidates(build, {
			kind = "item",
			metric = "Life",
			slot = "Ring 1",
			candidates = { { raw = raw } },
			constraints = { minLife = 1 },
			constraintAggregation = "average",
		})
		assert.are.equal("average", answer.constraintAggregation)
		assert.is_table(answer.stateConstraints)
		assert.is_true(#answer.stateConstraints >= 1)
		assert.are.equal(1, #answer.rows)
		assert.are.equal("average", answer.rows[1].constraintAggregation)
		assert.is_table(answer.rows[1].stateConstraints)
		assert.is_true(#answer.rows[1].stateConstraints >= 1)
		assert.is_true(answer.rows[1].stateConstraints[1].pass)
		assert.is_number(answer.rows[1].stateConstraints[1].values.Life)

		local fromConstraints = Inspect.Candidates(build, {
			kind = "node",
			metric = "Life",
			candidates = { (function()
				local treeInfo = Inspect.Build(build, { detail = "full", sections = { "trees" } }).build.trees
				return treeInfo.state.reach[1][1]
			end)() },
			constraints = { minLife = 1, aggregation = "any" },
		})
		assert.are.equal("any", fromConstraints.constraintAggregation)
		assert.is_table(fromConstraints.stateConstraints)

		assert.has_error(function()
			Inspect.Candidates(build, {
				kind = "item",
				metric = "Life",
				slot = "Ring 1",
				candidates = { { raw = raw } },
				constraints = { },
				constraintAggregation = "bogus",
			})
		end)
	end)

	it("ranks gem candidates and keeps the requested order alongside PoB's sorted order", function()
		local mainGroup = build.skillsTab.socketGroupList[build.mainSocketGroup]
		local slot = #mainGroup.gemList + 1
		local answer = Inspect.Candidates(build, {
			kind = "gem",
			group = build.mainSocketGroup,
			slot = slot,
			metric = build.skillsTab.sortGemsByDPSField,
		})
		assert.are.equal("gem", answer.kind)
		assert.is_number(answer.base)
		assert.is_true(answer.total > 0)
		assert.is_true(#answer.rows > 0)
		assert.are.equal(answer.total, #answer.rows)
		assert.is_false(answer.truncated)
		local seenInRows, seenInSorted = { }, { }
		for _, row in ipairs(answer.rows) do seenInRows[row.id] = true end
		for _, row in ipairs(answer.sorted) do seenInSorted[row.id] = true end
		for id in pairs(seenInRows) do assert.is_true(seenInSorted[id]) end
		local limited = Inspect.Candidates(build, {
			kind = "gem",
			group = build.mainSocketGroup,
			slot = slot,
			metric = build.skillsTab.sortGemsByDPSField,
			candidates = { answer.rows[1].id, answer.rows[2].id },
			limit = 1,
		})
		assert.are.equal(2, limited.total)
		assert.is_true(limited.truncated)
		assert.are.equal(1, #limited.rows)
		assert.are.equal(1, #limited.sorted)
		assert.are.equal(answer.rows[1].id, limited.rows[1].id)
		local noSort = Inspect.Candidates(build, {
			kind = "gem",
			group = build.mainSocketGroup,
			slot = slot,
			metric = build.skillsTab.sortGemsByDPSField,
			candidates = { answer.rows[1].id, answer.rows[2].id },
			sort = false,
		})
		assert.is_nil(noSort.sorted)
		assert.are.equal(2, #noSort.rows)
		local priced = Inspect.Candidates(build, {
			kind = "gem",
			group = build.mainSocketGroup,
			slot = slot,
			metric = build.skillsTab.sortGemsByDPSField,
			candidates = { answer.rows[1].id, answer.rows[2].id },
			prices = { [answer.rows[1].id] = 5, [answer.rows[2].id] = 50 },
			budget = 10,
		})
		assert.is_true(#priced.warnings == 0)
		local byId = { }
		for _, row in ipairs(priced.rows) do byId[row.id] = row end
		assert.are.equal(5, byId[answer.rows[1].id].cost)
		assert.is_true(byId[answer.rows[1].id].eligible)
		assert.are.equal(50, byId[answer.rows[2].id].cost)
		assert.is_false(byId[answer.rows[2].id].eligible)
		assert.is_true(#priced.sorted >= 1)
		assert.are.equal(5, priced.sorted[1].cost)
	end)

	it("ranks supplied node candidates by a selected stat", function()
		-- Two unallocated reachable nodes, in tree reach order.
		local treeInfo = Inspect.Build(build, { detail = "full", sections = { "trees" } }).build.trees
		local state = treeInfo.state
		local ids = { }
		for _, entry in ipairs(state.reach or { }) do
			ids[#ids + 1] = entry[1]
			if #ids == 2 then break end
		end
		assert.are.equal(2, #ids)
		local answer = Inspect.Candidates(build, {
			kind = "node",
			metric = "Life",
			candidates = { ids[2], ids[1] },
			maxDepth = 2,
		})
		assert.are.equal("node", answer.kind)
		assert.are.equal("Life", answer.metric)
		assert.is_number(answer.base)
		assert.are.equal(2, answer.total)
		assert.is_false(answer.truncated)
		assert.are.equal(ids[2], answer.rows[1].id)
		assert.are.equal(ids[1], answer.rows[2].id)
		assert.is_true(#answer.sorted == 2)
		local noSort = Inspect.Candidates(build, {
			kind = "node",
			metric = "Life",
			candidates = { ids[1], ids[2] },
			maxDepth = 2,
			sort = false,
		})
		assert.is_nil(noSort.sorted)
		assert.are.equal(ids[1], noSort.rows[1].id)
		local capped = Inspect.Candidates(build, {
			kind = "node",
			metric = "Life",
			candidates = { ids[1], ids[2] },
			maxDepth = 2,
			maxPoints = 0,
			prices = { [tostring(ids[1])] = 5, [tostring(ids[2])] = 50 },
			budget = 10,
		})
		for _, row in ipairs(capped.rows) do
			assert.is_false(row.eligible)
			assert.is_table(row.reasons)
			assert.is_true(#row.reasons > 0)
		end
		assert.has_error(function()
			Inspect.Candidates(build, { kind = "node", metric = "NoSuchStat" })
		end)
		assert.is_table(answer.scenario)
		assert.is_false(answer.scenario.active)
	end)

	it("treats a zero budget as a real budget in rank.candidates", function()
		local rawFree = "Rarity: RARE\nFree Band\nGold Ring\nImplicits: 0\n+100 to maximum Life"
		local rawPaid = "Rarity: RARE\nPaid Band\nGold Ring\nImplicits: 0\n+80 to maximum Life"
		local items = Inspect.Candidates(build, {
			kind = "item",
			metric = "Life",
			slot = "Ring 1",
			candidates = { { raw = rawFree, cost = 0 }, { raw = rawPaid, cost = 5 } },
			budget = 0,
		})
		local byName = { }
		for _, row in ipairs(items.rows) do byName[row.name] = row end
		local free, paid = byName["Free Band, Gold Ring"], byName["Paid Band, Gold Ring"]
		assert.is_truthy(free)
		assert.is_true(free.eligible)
		assert.is_true(free.withinBudget)
		assert.is_truthy(paid)
		assert.is_false(paid.eligible)
		assert.is_false(paid.withinBudget)
		assert.is_truthy(paid.reasons[1]:find("over the 0 budget", 1, true))

		local mainGroup = build.skillsTab.socketGroupList[build.mainSocketGroup]
		local slot = #mainGroup.gemList + 1
		local metric = build.skillsTab.sortGemsByDPSField
		local gems = Inspect.Candidates(build, {
			kind = "gem", group = build.mainSocketGroup, slot = slot, metric = metric,
		})
		local firstId, secondId = gems.rows[1].id, gems.rows[2].id
		assert.is_truthy(firstId and secondId)
		local priced = Inspect.Candidates(build, {
			kind = "gem", group = build.mainSocketGroup, slot = slot, metric = metric,
			candidates = { firstId, secondId },
			prices = { [firstId] = 0, [secondId] = 5 },
			budget = 0,
		})
		local gemsById = { }
		for _, row in ipairs(priced.rows) do gemsById[row.id] = row end
		assert.is_true(gemsById[firstId].eligible)
		assert.is_true(gemsById[firstId].withinBudget)
		assert.is_false(gemsById[secondId].eligible)
		assert.is_false(gemsById[secondId].withinBudget)
		assert.is_truthy(gemsById[secondId].reasons[1]:find("over the 0 budget", 1, true))

		assert.has_error(function()
			Inspect.Candidates(build, { kind = "item", metric = "Life", budget = -1 })
		end)
		assert.has_error(function()
			Inspect.Candidates(build, { kind = "item", metric = "Life", budget = 0 / 0 })
		end)
	end)

	it("advertises machine-readable schemas, examples and unsupported combinations for nested requests", function()
		local caps = Inspect.Capabilities(build)
		local schemas = ok({ cmd = "schema.get", all = true }).schemas
		local function properties(name)
			local info = schemas[name]
			assert.is_table(info, name)
			return info.schema.properties
		end
		local function hasUnsupported(name, needle)
			local info = schemas[name]
			assert.is_table(info, name)
			assert.is_true(#info.unsupported > 0, name .. " should describe unsupported combinations")
			local found = false
			for _, entry in ipairs(info.unsupported) do
				assert.is_string(entry.combination)
				assert.is_string(entry.reason)
				if not needle or (entry.combination .. " " .. entry.reason):lower():find(needle:lower(), 1, true) then
					found = true
				end
			end
			if needle then
				assert.is_true(found, name .. " has no unsupported entry mentioning " .. needle)
			end
		end

		local upgradeProps = properties("planner.upgrades")
		assert.is_table(upgradeProps.candidates.items.properties.kind)
		assert.is_table(upgradeProps.constraints.properties.minLife)
		assert.is_table(upgradeProps.constraints.properties.keepResistances)
		assert.is_table(upgradeProps.prices)
		assert.is_table(upgradeProps.budget.anyOf)
		assert.is_table(upgradeProps.currencyRates)
		assert.is_true(#schemas["planner.upgrades"].examples >= 1)
		hasUnsupported("planner.upgrades", "gem")

		local rankProps = properties("rank.candidates")
		assert.is_table(rankProps.candidates.anyOf)
		assert.is_table(rankProps.constraints.properties.minLife)
		assert.is_table(rankProps.prices)
		hasUnsupported("rank.candidates", "constraints")

		local craftPlan = schemas["craft.plan"]
		local planProps = craftPlan.schema.properties
		assert.is_table(planProps.plan.anyOf)
		assert.is_table(planProps.target.properties.any)
		assert.is_table(planProps.target.properties.all)
		assert.is_table(planProps.target.properties.affix)
		assert.is_table(planProps.target.properties.rune)
		assert.is_table(planProps.target.properties.flags)
		assert.is_table(planProps.target.properties["not"])
		assert.is_nil(planProps.target.properties.success)
		assert.is_nil(planProps.target.properties.failure)
		assert.is_table(planProps.prices.additionalProperties)
		assert.is_table(planProps.currencyRates)
		assert.is_table(planProps.baseCost)
		assert.is_table(planProps.salvage)
		assert.is_table(craftPlan.schema["$defs"].craftTarget)
		assert.is_table(craftPlan.schema["$defs"].craftPlanStep)
		assert.is_nil(craftPlan.schema["$defs"].craftBranchCase)
		local planObject
		for _, variant in ipairs(planProps.plan.anyOf) do
			if type(variant) == "table" and variant.properties and variant.properties.steps then
				planObject = variant
				break
			end
		end
		assert.is_table(planObject, "craft.plan must describe linear plans")
		assert.is_nil(planObject.properties.branches)
		assert.is_nil(planObject.properties.onFailure)
		assert.is_nil(planObject.properties.fallback)
		assert.is_nil(planObject.properties.stopWhen)
		assert.is_nil(planObject.properties.steps.items.properties.branches)
		assert.is_nil(planObject.properties.steps.items.properties.when)
		assert.is_nil(planObject.properties.steps.items.properties["then"])
		hasUnsupported("craft.plan", "unknown plan")
		hasUnsupported("craft.plan", "essence")

		local craftSim = properties("craft.simulate")
		assert.is_table(craftSim.action.anyOf)
		assert.is_table(craftSim.options.properties.targetQuality)
		assert.is_table(craftSim.maxOutcomes)
		hasUnsupported("craft.simulate", "transmute")
		hasUnsupported("craft.simulate", "essence")

		local craftQuote = schemas["craft.quote"]
		assert.is_table(craftQuote)
		local quoteProps = craftQuote.schema.properties
		for _, key in ipairs({ "base", "route", "steps", "prices", "basePrice", "attempts", "retries", "buy", "buyPrice", "outcomes", "stat", "currencyRates", "observedRates" }) do
			assert.is_table(quoteProps[key], "craft.quote request missing " .. key)
		end
		assert.is_table(craftQuote.response.properties.costPerAttempt)
		assert.is_table(craftQuote.response.properties.totalCost)
		assert.is_table(craftQuote.response.properties.buyComparison)
		assert.is_table(craftQuote.response.properties.outcomes)
		assert.is_table(craftQuote.response.properties.guaranteeNote)
		assert.is_nil(craftQuote.response.properties.successProbability)
		assert.is_nil(craftQuote.response.properties.expectedCost)
		assert.is_nil(craftQuote.response.properties.percentiles)
		hasUnsupported("craft.quote", "probabilities")
		hasUnsupported("craft.quote", "unknown price")
		hasUnsupported("craft.quote", "guarantee")

		local tradeSim = properties("trade.simulate")
		assert.is_table(tradeSim.listings.anyOf)
		assert.is_table(tradeSim.constraints.properties.minLife)
		assert.is_table(tradeSim.listings.anyOf[4].properties.result)
		assert.is_table(tradeSim.constraintAggregation)
		assert.is_table(tradeSim.currencyRates)
		hasUnsupported("trade.simulate", "conversion")

		local uncertaintyProps = properties("analysis.uncertainty")
		assert.is_table(uncertaintyProps.inputs.items.properties.values)
		assert.is_table(uncertaintyProps.inputs.items.properties.range.anyOf)
		assert.is_table(uncertaintyProps.inputs.items.properties.distribution.anyOf)
		assert.is_table(uncertaintyProps.candidates.items.properties.operations.items.properties.kind)
		assert.is_table(uncertaintyProps.operations.items.properties.kind)
		for _, cancelled in ipairs({ "scenarios", "jointScenarios", "coverage", "omittedWeight", "overrides" }) do
			assert.is_nil(uncertaintyProps[cancelled], "analysis.uncertainty still documents cancelled field " .. cancelled)
		end
		assert.is_nil(uncertaintyProps.inputs.items.properties.correlatedWith)
		hasUnsupported("analysis.uncertainty", "distribution")

		local searchProps = properties("analysis.search")
		assert.is_table(searchProps.candidates.properties.items)
		assert.is_table(searchProps.candidates.properties.gems)
		assert.is_table(searchProps.candidates.properties.nodes)
		assert.is_table(searchProps.candidates.properties.settings)
		assert.is_table(searchProps.candidates.properties.crafting)
		assert.is_table(searchProps.prices.additionalProperties)
		hasUnsupported("analysis.search", "currencies")

		assert.is_nil(schemas["analysis.item_targets"])
		assert.is_nil(schemas["analysis.acquisition_routes"])

		local ownedProps = properties("resources.owned")
		for _, key in ipairs({ "items", "stash", "inventory", "currency", "sharedItems", "sharedFile" }) do
			assert.is_table(ownedProps[key], key)
		end
		hasUnsupported("resources.owned", "stash")

		local versions = schemas["knowledge.compare_versions"]
		assert.is_table(versions.schema.properties.revisions.items.anyOf)
		assert.is_table(versions.schema.properties.snapshot.anyOf)
		hasUnsupported("knowledge.compare_versions", "snapshot")
		hasUnsupported("knowledge.compare_versions", "launch")
		local versionsResponse = versions.response.properties
		for _, key in ipairs({ "available", "current", "currentIdentity", "revisions", "diffs", "compatibilityFailures", "reason", "method", "snapshot", "warnings", "stat" }) do
			assert.is_table(versionsResponse[key], "knowledge.compare_versions response missing " .. key)
		end
		assert.is_nil(versionsResponse.executionRequests)
		assert.is_nil(versionsResponse.executionIdentities)
		assert.is_nil(versionsResponse.changedMeasurements)
		local revisionVariants = versions.schema.properties.revisions.items.anyOf
		local revisionObject
		for _, variant in ipairs(revisionVariants) do
			if type(variant) == "table" and variant.properties then revisionObject = variant break end
		end
		assert.is_table(revisionObject.properties.stats)
		assert.is_table(revisionObject.properties.version)
		assert.is_table(revisionObject.properties.identity)
		assert.is_table(revisionObject.properties.provenance)
		assert.is_table(revisionObject.properties.compatibilityFailures)
		assert.is_table(revisionObject.properties.contentDigest)
		assert.is_nil(revisionObject.properties.changedMeasurements)
		assert.is_nil(revisionObject.properties.executed)
		assert.is_nil(revisionObject.properties.executionIdentity)

		local impactProps = properties("knowledge.patch_impact")
		assert.is_table(impactProps.baseline.anyOf)
		assert.is_table(impactProps.changes.anyOf)
		assert.is_table(impactProps.snapshot.anyOf)
		hasUnsupported("knowledge.patch_impact", "snapshot")

		-- analysis.replay and recent analysis response/request fields
		local replay = schemas["analysis.replay"]
		local replayProps = replay.schema.properties
		assert.is_table(replayProps.operations)
		assert.is_table(replayProps.replay)
		assert.is_table(replayProps.package)
		assert.is_table(replayProps.budget.anyOf)
		assert.is_table(replayProps.currencyRates.anyOf)
		assert.is_table(replayProps.constraints.properties.minLife)
		assert.is_table(replay.response.properties.metrics)
		assert.is_table(replay.response.properties.costKnown)
		assert.is_table(replay.response.properties.withinBudget.anyOf)
		assert.is_table(replay.response.properties.constraintReasons)
		assert.is_table(replay.response.properties.replayable)
		assert.is_table(replay.response.properties.operations)
		assert.is_true(#replay.examples >= 2)
		hasUnsupported("analysis.replay", "operations")

		assert.is_table(searchProps.constraints.properties.minLife)
		assert.is_table(searchProps.requireConstraints)
		assert.is_table(searchProps.currencyRates.anyOf)
		local searchResponse = schemas["analysis.search"].response.properties
		assert.is_table(searchResponse.packages.items.properties.replay.properties.operations)
		assert.is_table(searchResponse.coverage)
		hasUnsupported("analysis.search", "requireConstraints")

		local encounter = schemas["analysis.encounter"]
		local encounterResponse = encounter.response.properties
		assert.is_table(encounterResponse.timelineValidation.properties.executable)
		assert.is_table(encounterResponse.timelineValidation.properties.violations)
		assert.is_table(encounterResponse.mechanics.items.properties.evidence)
		assert.is_table(encounterResponse.mechanics.items.properties.missingEvidence)
		assert.is_table(encounterResponse.evidence)
		assert.is_table(encounterResponse.assumed)
		assert.is_table(encounterResponse.validated)
		assert.is_table(encounterResponse.executableTimeline.items.properties.time)
		assert.is_table(encounterResponse.executableTimeline.items.properties.resources.properties.mana)
		assert.is_table(encounterResponse.executableTimeline.items.properties.heavyStunned)
		assert.is_table(encounterResponse.executableTimeline.items.properties.heavyStunBuildup)
		assert.is_table(encounterResponse.executableTotals.properties.damage)
		assert.is_table(encounterResponse.executableTotals.properties.glory)
		assert.is_table(encounterResponse.executableTotals.properties.validated)
		assert.is_table(encounterResponse.executableActions.items.properties.states)
		assert.is_table(encounterResponse.executableActions.items.properties.status)
		assert.is_table(encounterResponse.executableActions.items.properties.validated)
		assert.is_table(encounterResponse.failedActions.items.properties.kind)
		assert.is_table(encounterResponse.triggerEvents.items.properties.scheduledStart)
		assert.is_table(encounterResponse.heavyStun.properties.events)
		assert.is_table(encounterResponse.heavyStun.properties.decayModeled)
		assert.is_table(encounterResponse.glory.properties.sources)
		assert.is_table(encounterResponse.execution.properties.validated)
		assert.is_table(encounterResponse.execution.properties.unsupportedInteractions)
		assert.is_table(encounterResponse.approximationLimits)
		assert.is_table(encounterResponse.timelineValidation.properties.validated)
		assert.is_table(encounterResponse.timelineValidation.properties.failedActions)
		assert.is_table(encounterResponse.timelineValidation.properties.heavyStun)
		assert.is_table(encounterResponse.timelineValidation.properties.unsupportedInteractions)
		for _, key in ipairs({ "enemyRarity", "enemyStunDuration", "monsterPower", "executionStep", "resources" }) do
			assert.is_table(encounter.schema.properties[key], "analysis.encounter request missing " .. key)
		end
		assert.is_table(encounter.schema.properties.enemy.properties.rarity)
		assert.is_table(encounter.schema.properties.enemy.properties.monsterPower)
		local actionSchema = encounter.schema.properties.actions.items
		assert.is_table(actionSchema.properties.occupancy)
		assert.is_table(actionSchema.properties.impactDelay)
		assert.is_table(actionSchema.properties.triggeredBy)
		assert.is_table(actionSchema.properties.trigger)
		assert.is_table(actionSchema.properties.storedUses)
		assert.is_table(actionSchema.properties.enemyRarity)
		assert.is_table(actionSchema.properties.enemyStunDuration)
		assert.is_true(#encounter.examples >= 2)

		local uncertaintyInput = schemas["analysis.uncertainty"].schema.properties.inputs.items
		for _, key in ipairs({ "name", "template", "range", "distribution", "values", "slot", "mod", "baseRaw" }) do
			assert.is_table(uncertaintyInput.properties[key], "uncertainty input missing " .. key)
		end
		for _, key in ipairs({ "correlatedWith", "currency", "source", "price", "craft", "acquisition" }) do
			assert.is_nil(uncertaintyInput.properties[key], "uncertainty input still documents cancelled field " .. key)
		end
		local uncertaintyCandidate = schemas["analysis.uncertainty"].schema.properties.candidates.items
		assert.is_table(uncertaintyCandidate.properties.operations)
		assert.is_nil(uncertaintyCandidate.properties.cost)
		assert.is_nil(uncertaintyCandidate.properties.availableWhen)
		assert.is_nil(uncertaintyCandidate.properties.requires)
		local uncertaintyResponse = schemas["analysis.uncertainty"].response.properties
		assert.is_table(uncertaintyResponse.distributions)
		assert.is_table(uncertaintyResponse.crossoverConditions)
		assert.is_nil(uncertaintyResponse.coverage.properties)

		-- Crafting/item contracts and response fields
		local inspectSchemas = schemas["item.inspect"]
		local inspectStatus = inspectSchemas.response.properties.status.properties
		for _, key in ipairs({ "uncertain", "provenInvalid", "modifiable", "reachable", "reachability", "validity", "reasons" }) do
			assert.is_table(inspectStatus[key], "item.inspect response status missing " .. key)
		end
		assert.is_table(inspectStatus.reachability.properties.from)
		assert.is_table(inspectSchemas.schema.properties.startingState)

		local craftActions = schemas["craft.actions"]
		assert.is_table(craftActions.schema.properties.startingState)
		assert.is_table(craftActions.schema.properties.initialState)
		assert.is_table(craftActions.response.properties.ruleCoverage.properties.unsupported)
		local actionResponse = craftActions.response.properties.actions.items.properties
		for _, key in ipairs({ "ruleStatus", "evidence", "missingEvidence", "eligible", "materials" }) do
			assert.is_table(actionResponse[key], "craft.actions response action missing " .. key)
		end

		local craftSimResponse = schemas["craft.simulate"].response.properties
		for _, key in ipairs({ "ruleStatus", "ruleVerified", "hypothetical", "ruleCoverage", "omittedOutcomes", "samplingError", "remainingProbability" }) do
			assert.is_table(craftSimResponse[key], "craft.simulate response missing " .. key)
		end
		assert.is_table(craftSimResponse.omittedOutcomes.properties.omittedProbability)
		assert.is_table(craftSimResponse.samplingError.properties.maxStandardError)

		for _, key in ipairs({ "startingState", "initialState", "observed", "baseCost", "resetCost", "salvage", "resale", "currencyRates", "observedRates" }) do
			assert.is_table(planProps[key], "craft.plan request missing " .. key)
		end
		for _, key in ipairs({ "basePrice", "resetItemCost", "retryOnFailure", "repeatUntil", "maxAttempts" }) do
			assert.is_table(planObject.properties[key], "craft.plan plan object missing " .. key)
		end
		local planStep = schemas["craft.plan"].schema["$defs"].craftPlanStep.properties
		assert.is_table(planStep)
		assert.is_nil(planStep.branches)
		assert.is_nil(planStep["then"])
		assert.is_nil(planStep["else"])
		assert.is_nil(planStep.stopWhen)
		local craftPlanResponse = schemas["craft.plan"].response.properties
		for _, key in ipairs({
			"probabilityBounds", "costStatistics", "omittedOutcomes", "samplingError", "ruleCoverage",
			"resaleEstimates", "materialConsumption", "attempts", "truncated", "budgetComparable",
			"budgetUnknownReason", "successWithinBudgetProbability", "eventualTargetProbability",
		}) do
			assert.is_table(craftPlanResponse[key], "craft.plan response missing " .. key)
		end
		assert.is_table(craftPlanResponse.costKnown)
		assert.is_table(craftPlanResponse.withinBudget.anyOf)
		assert.is_table(craftPlanResponse.attempts.properties.spendDistribution.properties.method)
		assert.is_table(craftPlanResponse.costStatistics.properties.percentileDenominator)
		assert.is_table(craftPlanResponse.probabilityBounds.properties.lower)
		assert.is_table(craftPlanResponse.resaleEstimates.properties.note)

		local craftRoutesResponse = schemas["craft.routes"].response.properties
		for _, key in ipairs({ "probabilityBounds", "coverage", "omittedOutcomes", "ruleCoverage", "resaleEstimates", "conversionProvenance" }) do
			assert.is_table(craftRoutesResponse[key], "craft.routes response missing " .. key)
		end
		assert.is_nil(craftRoutesResponse.policies)
		assert.is_table(craftRoutesResponse.coverage.properties.distributions)
		assert.is_table(craftRoutesResponse.routes.items.properties.probabilityBounds)
		assert.is_table(craftRoutesResponse.routes.items.properties.withinBudget.anyOf)
		assert.is_table(craftRoutesResponse.routes.items.properties.materials)

		local craftTransitions = schemas["craft.transitions"]
		assert.is_table(craftTransitions.schema.properties.initialState)
		assert.is_table(craftTransitions.response.properties.coverage.properties.distributions)
		assert.is_table(craftTransitions.response.properties.states.items.properties.status)

		local observe = schemas["item.observe"]
		local observeProps = observe.schema.properties
		for _, key in ipairs({ "previous", "previousRaw", "slot", "raw", "text", "listing", "predictedChanges", "plan" }) do
			assert.is_table(observeProps[key], "item.observe request missing " .. key)
		end
		for _, key in ipairs({ "screenshot", "extraction", "confirmation", "confirmedReadings", "observed", "settings", "uncertainty" }) do
			assert.is_nil(observeProps[key], "item.observe request still documents cancelled field " .. key)
		end
		local observeResponse = observe.response.properties
		for _, key in ipairs({ "observedChanges", "predictedChanges", "predictionComparison", "changes", "uncertainInterpretations", "missingInformation" }) do
			assert.is_table(observeResponse[key], "item.observe response missing " .. key)
		end
		assert.is_nil(observeResponse.screenshotSupported)
		assert.is_nil(observeResponse.extractionContext)
		hasUnsupported("item.observe", "listing with header only")
		hasUnsupported("item.observe", "no fresh")

		-- Trade/planner per-state constraints, typed currency and provenance response fields
		local upgrades = schemas["planner.upgrades"]
		assert.is_table(upgrades.schema.properties.currencyRates.anyOf)
		assert.is_table(upgrades.schema.properties.prices.additionalProperties)
		assert.is_table(upgrades.schema.properties.observedAt)
		assert.is_table(upgrades.schema.properties.budget.anyOf)
		local upgradeResponse = upgrades.response.properties
		for _, key in ipairs({ "constraintAggregation", "stateConstraints", "valueAggregation", "rows", "coverage" }) do
			assert.is_table(upgradeResponse[key], "planner.upgrades response missing " .. key)
		end
		local upgradeRow = upgradeResponse.rows.items.properties
		for _, key in ipairs({ "affordability", "affordabilityKnown", "budgetComparison", "costConversion", "convertedCost", "stateConstraints", "withinBudget" }) do
			assert.is_table(upgradeRow[key], "planner.upgrades row missing " .. key)
		end
		assert.is_table(upgradeRow.budgetComparison.properties.convertedCost)
		assert.is_table(upgradeRow.budgetComparison.properties.reason)

		for _, key in ipairs({ "constraintAggregation", "stateConstraints", "valueAggregation" }) do
			assert.is_table(schemas["trade.simulate"].response.properties[key], "trade.simulate response missing " .. key)
		end
		local tradeRow = schemas["trade.simulate"].response.properties.rows.items.properties
		for _, key in ipairs({ "affordability", "affordabilityKnown", "budgetComparison", "priceConversion", "convertedPrice", "withinBudget", "stateConstraints", "constraintAggregation" }) do
			assert.is_table(tradeRow[key], "trade.simulate row missing " .. key)
		end
		local listingRow = schemas["trade.listings"].response.properties.rows.items.properties
		for _, key in ipairs({ "priceKnown", "price", "priceType", "currency", "availability", "account", "indexed", "listingLink", "properties", "requirements", "affixes", "sockets", "flags", "missing", "warnings" }) do
			assert.is_table(listingRow[key], "trade.listings row missing " .. key)
		end
		assert.is_table(listingRow.availability.properties.stash)
		assert.is_table(listingRow.availability.properties.whisper)

		-- Knowledge response and nested input contracts
		assert.is_nil(schemas["knowledge.explain_interaction"])
		assert.is_nil(schemas["knowledge.search_builds"])
		assert.is_nil(schemas["knowledge.compare_collection"])
		assert.is_nil(schemas["knowledge.compare_observation"])
		local mechanicProps = properties("knowledge.mechanic_support")
		assert.is_table(mechanicProps.mechanic)
		assert.is_table(mechanicProps.text)
		assert.is_nil(mechanicProps.conditions)
		assert.is_nil(mechanicProps.context)
		local mechanicResponse = schemas["knowledge.mechanic_support"].response.properties
		for _, key in ipairs({ "query", "mechanics", "warnings" }) do
			assert.is_table(mechanicResponse[key], "knowledge.mechanic_support response missing " .. key)
		end
		assert.is_nil(mechanicResponse.evidenceConflicts)
		assert.is_nil(mechanicResponse.uncertainty)
		assert.is_nil(mechanicResponse.gameVersions)
		local mechanicRow = mechanicResponse.mechanics.items.properties
		for _, key in ipairs({ "id", "name", "status", "supported", "approximated", "ignored", "forkFix", "notes", "sources", "evidence" }) do
			assert.is_table(mechanicRow[key], "knowledge.mechanic_support row missing " .. key)
		end
		for _, key in ipairs({ "claims", "conditions", "gameVersions", "upstreamReferences", "uncertainty", "conflicts" }) do
			assert.is_nil(mechanicRow[key], "knowledge.mechanic_support row still documents cancelled field " .. key)
		end

		-- Every example is a request body with the command name and keys declared by its schema.
		for _, name in ipairs(caps.commands) do
			local info = schemas[name]
			assert.is_table(info.schema.properties, name)
			for _, example in ipairs(info.examples) do
				assert.are.equal(name, example.cmd, name .. " example command mismatch")
				for key in pairs(example) do
					assert.is_table(info.schema.properties[key], name .. " example uses undeclared key " .. tostring(key))
				end
				local required = info.schema.required
				if type(required) == "table" then
					for _, key in ipairs(required) do
						if key == "cmd" then
							assert.is_truthy(example.cmd)
						else
							assert.is_truthy(example[key] ~= nil, name .. " example missing required key " .. tostring(key))
						end
					end
				end
			end
		end
	end)

	it("keeps command discovery aligned with Engine.lua handlers", function()
		local file = assert(io.open("Ext/Engine/Engine.lua", "r"))
		local source = file:read("*a")
		file:close()
		local handlers = { }
		for name in source:gmatch('handlers%["([^"]+)"%]%s*=') do
			handlers[name] = true
		end
		local caps = Inspect.Capabilities(build)
		local advertised = { }
		for _, name in ipairs(caps.commands) do
			advertised[name] = true
			assert.is_truthy(handlers[name], name .. " is advertised but has no Engine.lua handler")
		end
		for name in pairs(handlers) do
			assert.is_truthy(advertised[name], name .. " has an Engine.lua handler but is not advertised")
		end
		assert.is_true(#caps.commands >= 110)
	end)

	it("reports unknown git provenance explicitly and never as clean", function()
		local files = { ["/virtual/repo/src/Ext/Engine/A.lua"] = "engine body" }
		local function readFile(path)
			return files[path]
		end
		local unknown = Inspect.ProvenanceInfo({
			runGit = function() return nil end,
			sourceRoot = "/virtual/repo",
			artifactFiles = { "A.lua" },
			readFile = readFile,
		})
		assert.is_nil(unknown.revision)
		assert.is_nil(unknown.root)
		assert.is_false(unknown.dirtyKnown)
		assert.are.equal("unknown", unknown.dirty)
		assert.are.equal("unknown", unknown.status)
		assert.is_false(unknown.clean)
		assert.is_false(unknown.dirtyComplete)
		assert.is_nil(unknown.dirtyDigest)
		assert.is_string(unknown.contentDigest)
		assert.are.equal("engine-artifacts", unknown.contentSource)
		assert.is_true(unknown.artifactsKnown)
		assert.are.equal(1, #unknown.artifactManifest)
		assert.are.equal("src/Ext/Engine/A.lua", unknown.artifactManifest[1].path)
		assert.are.equal("sha256", unknown.artifactManifest[1].digestKind)
		assert.is_truthy(unknown.unknownReason:find("git unavailable", 1, true))
		assert.are.equal("tree=1_0;checkout=unknown;content=" .. unknown.contentDigest, Inspect.DataRevision("1_0", unknown))

		local missingFiles = Inspect.ProvenanceInfo({
			runGit = function() return nil end,
			sourceRoot = "/virtual/repo",
			artifactFiles = { "Missing.lua" },
			readFile = function() return nil end,
		})
		assert.is_false(missingFiles.dirtyKnown)
		assert.is_nil(missingFiles.contentDigest)
		assert.is_false(missingFiles.artifactsKnown)
		assert.is_nil(missingFiles.artifactDigest)
		assert.are.equal(0, #missingFiles.artifactManifest)
		assert.is_truthy(missingFiles.unknownReason:find("unavailable", 1, true))
	end)

	it("identifies dirty contents independently of the commit or filenames", function()
		local function fakeGit(statusText)
			return function(cwd, args)
				if #args == 2 and args[1] == "rev-parse" and args[2] == "--show-toplevel" then
					return "/virtual/repo"
				end
				if #args == 2 and args[1] == "rev-parse" and args[2] == "HEAD" then
					return "0123456789abcdef0123456789abcdef01234567"
				end
				if #args == 3 and args[1] == "rev-parse" and args[2] == "--short" and args[3] == "HEAD" then
					return "0123456"
				end
				if args[1] == "status" then return statusText end
				if args[1] == "diff" then return "same diff bytes" end
				if #args == 2 and args[1] == "rev-parse" and args[2] == "HEAD:src/Data" then
					return "data-tree-id"
				end
				if args[1] == "ls-tree" then
					return "100644 blob abcdef0123456789\tsrc/Ext/Engine/A.lua\n"
				end
				return nil
			end
		end
		local function dirtyCheckout(content)
			return Inspect.ProvenanceInfo({
				runGit = fakeGit(" M src/Ext/Engine/A.lua\n"),
				sourceRoot = "/virtual/repo",
				artifactFiles = { "A.lua" },
				readFile = function(path)
					if path == "/virtual/repo/src/Ext/Engine/A.lua" then return content end
				end,
			})
		end
		local first = dirtyCheckout("dirty one")
		local second = dirtyCheckout("dirty two")
		for _, checkout in ipairs({ first, second }) do
			assert.is_true(checkout.dirtyKnown)
			assert.is_true(checkout.dirty)
			assert.are.equal("dirty", checkout.status)
			assert.is_false(checkout.clean)
			assert.is_true(checkout.dirtyComplete)
			assert.are.equal(1, checkout.dirtyCount)
			assert.are.equal("src/Ext/Engine/A.lua", checkout.dirtyFiles[1])
			assert.is_string(checkout.dirtyDigest)
			assert.is_string(checkout.diffDigest)
			assert.is_string(checkout.contentDigest)
			assert.is_true(checkout.artifactManifest[1].dirty)
			assert.is_true(checkout.artifactManifest[1].digestKind == "sha256")
		end
		assert.are.equal(first.revision, second.revision)
		assert.are.equal(first.dirtyFiles[1], second.dirtyFiles[1])
		assert.are.equal(first.diffDigest, second.diffDigest)
		assert.are_not.equal(first.dirtyFileDigests[1].digest, second.dirtyFileDigests[1].digest)
		assert.are_not.equal(first.dirtyDigest, second.dirtyDigest)
		assert.are_not.equal(first.contentDigest, second.contentDigest)
		assert.are_not.equal(first.artifactDigest, second.artifactDigest)
		local revOne = Inspect.DataRevision("1_0", first)
		local revTwo = Inspect.DataRevision("1_0", second)
		assert.are_not.equal(revOne, revTwo)
		assert.is_truthy(revOne:find("checkout=0123456+dirty", 1, true))
		assert.is_truthy(revOne:find("content=" .. first.contentDigest, 1, true))

		local clean = Inspect.ProvenanceInfo({
			runGit = fakeGit(""),
			sourceRoot = "/virtual/repo",
			artifactFiles = { "A.lua" },
			readFile = function(path)
				if path == "/virtual/repo/src/Ext/Engine/A.lua" then return "dirty one" end
			end,
		})
		local cleanAgain = Inspect.ProvenanceInfo({
			runGit = fakeGit(""),
			sourceRoot = "/virtual/repo",
			artifactFiles = { "A.lua" },
			readFile = function(path)
				if path == "/virtual/repo/src/Ext/Engine/A.lua" then return "dirty one" end
			end,
		})
		assert.is_true(clean.dirtyKnown)
		assert.is_false(clean.dirty)
		assert.is_true(clean.clean)
		assert.are.equal("clean", clean.status)
		assert.is_nil(clean.dirtyDigest)
		assert.is_nil(clean.diffDigest)
		assert.are.equal(0, clean.dirtyCount)
		assert.is_string(clean.contentDigest)
		assert.are.equal(clean.contentDigest, cleanAgain.contentDigest)
		assert.are_not.equal(clean.contentDigest, first.contentDigest)
		local cleanRevision = Inspect.DataRevision("1_0", clean)
		assert.is_truthy(cleanRevision:find("checkout=0123456;", 1, true))
		assert.is_truthy(cleanRevision:find("content=" .. clean.contentDigest, 1, true))

		local unreadable = Inspect.ProvenanceInfo({
			runGit = fakeGit(" M src/Ext/Engine/A.lua\n"),
			sourceRoot = "/virtual/repo",
			artifactFiles = { "A.lua" },
			readFile = function() return nil end,
		})
		assert.is_true(unreadable.dirtyKnown)
		assert.is_true(unreadable.dirty)
		assert.is_false(unreadable.dirtyComplete)
		assert.is_false(unreadable.dirtyContentsKnown)
		assert.is_false(unreadable.dirtyFileDigests[1].known)
		assert.is_nil(unreadable.dirtyDigest)
		assert.is_nil(unreadable.contentDigest)
		assert.is_false(unreadable.artifactsKnown)
		assert.is_nil(unreadable.artifactDigest)
		assert.is_truthy(unreadable.unknownReason:find("content unavailable", 1, true))
		local sawUnknownManifest = false
		for _, entry in ipairs(unreadable.artifactManifest) do
			if entry.path == "src/Ext/Engine/A.lua" then
				sawUnknownManifest = true
				assert.is_true(entry.dirty)
				assert.is_false(entry.available)
				assert.are.equal("unknown", entry.digestKind)
				assert.is_nil(entry.digest)
			end
		end
		assert.is_true(sawUnknownManifest)

		local deleted = Inspect.ProvenanceInfo({
			runGit = fakeGit(" D src/Ext/Engine/A.lua\n"),
			sourceRoot = "/virtual/repo",
			artifactFiles = { "A.lua" },
			readFile = function() return nil end,
		})
		assert.is_true(deleted.dirtyKnown)
		assert.is_true(deleted.dirty)
		assert.is_true(deleted.dirtyComplete)
		assert.is_true(deleted.dirtyFileDigests[1].deleted)
		assert.is_string(deleted.dirtyDigest)
		assert.is_string(deleted.contentDigest)
		for _, entry in ipairs(deleted.artifactManifest) do
			if entry.path == "src/Ext/Engine/A.lua" then
				assert.is_true(entry.deleted)
				assert.are.equal("deleted", entry.digest)
				assert.are.equal("status", entry.digestKind)
			end
		end
	end)

	it("reports packaged or unavailable engine sources as unknown without a clean claim", function()
		local packaged = Inspect.ProvenanceInfo({
			runGit = function() return nil end,
			root = false,
			engineDir = false,
			readFile = function() return nil end,
		})
		assert.is_nil(packaged.revision)
		assert.is_nil(packaged.root)
		assert.is_false(packaged.dirtyKnown)
		assert.are.equal("unknown", packaged.dirty)
		assert.are.equal("unknown", packaged.status)
		assert.is_false(packaged.clean)
		assert.is_false(packaged.dirtyComplete)
		assert.is_false(packaged.dirtyContentsKnown)
		assert.is_false(packaged.artifactsKnown)
		assert.is_nil(packaged.artifactDigest)
		assert.are.equal(0, #packaged.artifactManifest)
		assert.is_nil(packaged.contentDigest)
		assert.is_truthy(packaged.unknownReason:find("git unavailable", 1, true))
		assert.is_truthy(packaged.unknownReason:find("content identity unavailable", 1, true))
		local revision = Inspect.DataRevision("1_0", packaged)
		assert.are.equal("tree=1_0;checkout=unknown", revision)
		assert.is_nil(revision:find("content=", 1, true))

		-- A failing git status command (missing Git mid-probe) is unknown and never uses HEAD tree contents as the
		-- executing artifacts; the actual engine files on disk identify what ran.
		local function failingStatusGit(content)
			return function(cwd, args)
				if args[1] == "rev-parse" and args[2] == "--show-toplevel" then return "/virtual/repo" end
				if args[1] == "rev-parse" and args[2] == "HEAD" then
					return "0123456789abcdef0123456789abcdef01234567"
				end
				if args[1] == "rev-parse" and args[2] == "--short" and args[3] == "HEAD" then return "0123456" end
				if args[1] == "status" then return nil end
				if args[1] == "ls-tree" then
					return "100644 blob aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\tsrc/Ext/Engine/A.lua\n"
				end
				return nil
			end
		end
		local firstStatusFailure = Inspect.ProvenanceInfo({
			runGit = failingStatusGit(),
			sourceRoot = "/virtual/repo",
			artifactFiles = { "A.lua" },
			readFile = function(path)
				if path == "/virtual/repo/src/Ext/Engine/A.lua" then return "working tree one" end
			end,
		})
		local secondStatusFailure = Inspect.ProvenanceInfo({
			runGit = failingStatusGit(),
			sourceRoot = "/virtual/repo",
			artifactFiles = { "A.lua" },
			readFile = function(path)
				if path == "/virtual/repo/src/Ext/Engine/A.lua" then return "working tree two" end
			end,
		})
		for _, checkout in ipairs({ firstStatusFailure, secondStatusFailure }) do
			assert.is_true(checkout.dirtyKnown == false)
			assert.are.equal("unknown", checkout.dirty)
			assert.are.equal("unknown", checkout.status)
			assert.is_false(checkout.clean)
			assert.is_true(checkout.artifactsKnown)
			assert.is_string(checkout.artifactDigest)
			assert.are.equal("engine-artifacts", checkout.contentSource)
			assert.are.equal(checkout.artifactDigest, checkout.contentDigest)
			assert.is_truthy(checkout.unknownReason:find("git status unavailable", 1, true))
			assert.are.equal("filesystem", checkout.artifactManifest[1].source)
		end
		assert.are_not.equal(firstStatusFailure.artifactManifest[1].digest, secondStatusFailure.artifactManifest[1].digest)
		assert.are_not.equal(firstStatusFailure.contentDigest, secondStatusFailure.contentDigest)

		-- A missing ls-tree listing falls back to hashing all engine files while keeping the dirty overlay.
		local lsTreeFailedGit = function(cwd, args)
			if args[1] == "rev-parse" and args[2] == "--show-toplevel" then return "/virtual/repo" end
			if args[1] == "rev-parse" and args[2] == "HEAD" then
				return "0123456789abcdef0123456789abcdef01234567"
			end
			if args[1] == "rev-parse" and args[2] == "--short" and args[3] == "HEAD" then return "0123456" end
			if args[1] == "status" then return " M src/Ext/Engine/A.lua\n" end
			if args[1] == "diff" then return "diff bytes" end
			if args[1] == "ls-tree" then return nil end
			return nil
		end
		local files = {
			["/virtual/repo/src/Ext/Engine/A.lua"] = "dirty A",
			["/virtual/repo/src/Ext/Engine/B.lua"] = "clean B",
		}
		local fallback = Inspect.ProvenanceInfo({
			runGit = lsTreeFailedGit,
			sourceRoot = "/virtual/repo",
			artifactFiles = { "A.lua", "B.lua" },
			readFile = function(path) return files[path] end,
		})
		assert.is_true(fallback.dirtyKnown)
		assert.is_true(fallback.artifactsKnown)
		assert.are.equal(2, #fallback.artifactManifest)
		local byPath = { }
		for _, entry in ipairs(fallback.artifactManifest) do byPath[entry.path] = entry end
		assert.are.equal("working-tree", byPath["src/Ext/Engine/A.lua"].source)
		assert.is_true(byPath["src/Ext/Engine/A.lua"].dirty)
		assert.are.equal("filesystem", byPath["src/Ext/Engine/B.lua"].source)
		assert.is_nil(byPath["src/Ext/Engine/B.lua"].dirty)
		assert.is_truthy(fallback.unknownReason:find("git tree listing unavailable", 1, true))

		-- The git helper itself reports a failed command as nil (unknown), not an empty successful result.
		assert.is_nil(Inspect.RunGit("/nonexistent/path-of-slop-provenance-test", { "rev-parse", "HEAD" }))
	end)

	it("retrieves individual command schemas without the full capabilities payload", function()
		local caps = Inspect.Capabilities(build)
		assert.is_nil(caps.commandSchemas)
		assert.is_nil(caps.commandSchemaDefinitions)
		local full = Inspect.Capabilities(build, { includeSchemas = true })
		assert.is_table(full.commandSchemas)
		assert.is_table(full.commandSchemaDefinitions)
		local single = ok({ cmd = "schema.get", name = "craft.simulate" })
		assert.is_table(single.schemas["craft.simulate"])
		assert.is_nil(single.schemas["analysis.search"])
		assert.is_table(single.schemas["craft.simulate"].schema.properties.cmd)
		local withoutResponse = ok({ cmd = "schema.get", names = { "capabilities", "analysis.search" }, includeResponse = false })
		assert.is_table(withoutResponse.schemas.capabilities)
		assert.is_nil(withoutResponse.schemas.capabilities.response)
		assert.are.equal(2, #withoutResponse.names)
		local missing = request({ cmd = "schema.get", name = "no.such.command" })
		assert.is_false(missing.ok)
		assert.is_truthy(tostring(missing.error):find("unknown engine command", 1, true))
		local noNames = request({ cmd = "schema.get" })
		assert.is_false(noNames.ok)
		assert.is_truthy(tostring(noNames.error):find("needs name", 1, true))
	end)
end)
