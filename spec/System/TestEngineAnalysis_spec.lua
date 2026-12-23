-- Fork features: Ext/Engine/Analysis. Exact PoB recalculation for hypothetical sensitivity, breakpoint
-- brackets, supplied-candidate search and replay, encounter timelines and basic uncertainty.
describe("Engine analysis", function()
	local dkjson = require("dkjson")
	local Engine, Analysis
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"
	local RING_A = "Rarity: RARE\nAnalysis Ring A\nGold Ring\nImplicits: 0\n+80 to maximum Life"
	local RING_B = "Rarity: RARE\nAnalysis Ring B\nGold Ring\nImplicits: 0\n+150 to maximum Life\n+30% to Fire Resistance"
	local LOW_LIFE_RING = "Rarity: RARE\nLow Life Ring\nGold Ring\nImplicits: 0\n+100 to maximum Life\n20% increased maximum Life while on Low Life"
	local FULL_RES_RING = "Rarity: RARE\nFull Resistance Ring\nGold Ring\nImplicits: 0\n+100 to maximum Life\n+80 to maximum Mana\n+30% to Fire Resistance\n+30% to Cold Resistance\n+30% to Lightning Resistance\n+40 to Strength"

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(tbl)
		local answer = request(tbl)
		assert.is_true(answer.ok, answer.error)
		return answer
	end

	local function summary()
		return ok({ cmd = "summary" }).summary.stats
	end

	local function close(a, b)
		return math.abs(a - b) <= 1e-6 * math.max(1, math.abs(a), math.abs(b))
	end

	local function findPassiveNodes()
		local allocatedId
		for id, node in pairs(build.spec.allocNodes or { }) do
			if not allocatedId and node.type ~= "ClassStart" and node.type ~= "AscendClassStart"
				and node.modKey and node.modKey ~= "" then
				allocatedId = tonumber(id)
			end
		end
		local unallocated = { }
		for id, node in pairs(build.spec.nodes) do
			if not node.alloc and node.type ~= "ClassStart" and node.type ~= "AscendClassStart"
				and not node.isAttribute and not node.ascendancyName
				and node.modKey and node.modKey ~= "" then
				table.insert(unallocated, tonumber(id))
				if #unallocated >= 2 then break end
			end
		end
		table.sort(unallocated)
		return allocatedId, unallocated
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		Analysis = LoadModule("Ext/Engine/Analysis")
		ok({ cmd = "load", file = FIXTURE, name = "Analysis fixture" })
	end)

	it("samples a hypothetical stat injection with exact PoB numbers and restores the build", function()
		local before = summary()
		local result = Analysis.Sensitivity(build, {
			property = "life",
			values = { 0, 100 },
			stat = "Life",
			slot = "Ring 1",
		})
		assert.are.equal("life", result.property)
		assert.are.equal("Life", result.stat)
		assert.is_true(result.hypothetical)
		assert.are.equal(2, #result.samples)
		assert.is_true(result.samples[1].hypothetical)
		assert.is_number(result.samples[1].metric)
		assert.is_true(result.samples[2].metric > result.samples[1].metric + 50)
		assert.is_true(#result.assumptions > 0)
		assert.is_truthy(result.method:find("hypothetical", 1, true))
		assert.is_true(close(before.Life, summary().Life))
	end)

	it("samples a configuration property and supports explicit settings overrides", function()
		local off = Analysis.Sensitivity(build, {
			property = "buffOnslaught",
			values = { 0, 1 },
			stat = "CombinedDPS",
		})
		assert.are.equal("config", off.propertyKind)
		assert.are.equal(2, #off.samples)
		assert.is_true(off.samples[2].metric > off.samples[1].metric)

		local forcedOff = Analysis.Sensitivity(build, {
			property = "life",
			values = { 0, 100 },
			stat = "Life",
			slot = "Ring 1",
			settings = { buffOnslaught = true },
		})
		local normal = Analysis.Sensitivity(build, {
			property = "life",
			values = { 0, 100 },
			stat = "Life",
			slot = "Ring 1",
			settings = { buffOnslaught = false },
		})
		assert.is_true(forcedOff.samples[2].metric > forcedOff.samples[1].metric)
		assert.is_true(normal.samples[2].metric > normal.samples[1].metric)
	end)

	it("samples gem level changes through the Skills tab path and restores skills", function()
		local before = summary()
		local result = Analysis.Sensitivity(build, {
			property = "skillLevel",
			values = { 10, 20 },
			stat = "CombinedDPS",
			group = build.mainSocketGroup,
			slot = 1,
		})
		assert.are.equal("gemLevel", result.propertyKind)
		assert.are.equal(2, #result.samples)
		assert.is_true(result.samples[2].metric >= result.samples[1].metric)
		assert.is_true(close(before.CombinedDPS, summary().CombinedDPS))
	end)

	it("finds sampled resistance saturation as a bracketed breakpoint, not an exact threshold", function()
		local values = { 0, 15, 30, 45, 60, 75, 90, 120, 150 }
		local result = Analysis.Breakpoints(build, {
			property = "fireResistance",
			values = values,
			stat = "TotalEHP",
			slot = "Ring 1",
		})
		assert.are.equal(#values, #result.samples)
		assert.is_true(#result.breakpoints > 0, "resistance cap should change the TotalEHP slope")
		local first = result.breakpoints[1]
		assert.is_false(first.exact)
		assert.is_table(first.between)
		assert.is_number(first.estimate)
		assert.is_number(first.precision)
		assert.is_true(first.precision > 0)
		assert.is_true(#result.warnings > 0)
		assert.is_truthy(result.method:find("bracket", 1, true))
	end)

	it("searches supplied candidate packages under budget/point locks and reports truncation", function()
		local before = summary()
		local candidates = {
			items = {
				{ raw = RING_A, slot = "Ring 1", cost = 5 },
				{ raw = RING_B, slot = "Ring 1", cost = 30 },
			},
			settings = {
				{ var = "buffOnslaught", value = true, cost = 2 },
			},
		}
		local result = Analysis.Search(build, {
			candidates = candidates,
			objectives = { "Life", "CombinedDPS" },
			budget = 20,
			maxEvaluations = 20,
			limit = 10,
		})
		assert.is_true(result.scope.evaluated >= 1)
		assert.is_true(#result.packages >= 1)
		assert.is_true(result.scope.pools.items == 2)
		assert.is_true(result.scope.pools.settings == 1)
		local foundBase, foundRingA, foundOnslaught, foundOverBudget = false, false, false, false
		for _, package in ipairs(result.packages) do
			if #package.operations == 0 then foundBase = true end
			for _, op in ipairs(package.operations) do
				local name = tostring(op.name or "")
				if op.kind == "items" and name:find("Analysis Ring A", 1, true) then foundRingA = true end
				if op.kind == "items" and name:find("Analysis Ring B", 1, true) then foundOverBudget = true end
				if op.kind == "setting" and op.var == "buffOnslaught" then foundOnslaught = true end
			end
			assert.is_number(package.metrics.Life)
			assert.is_number(package.metrics.CombinedDPS)
		end
		assert.is_true(foundBase)
		assert.is_true(foundRingA)
		assert.is_true(foundOnslaught)
		assert.is_false(foundOverBudget, "over-budget ring is excluded")
		assert.is_true(close(before.Life, summary().Life))

		local locked = Analysis.Search(build, {
			candidates = candidates,
			objectives = { "Life" },
			locked = { "settings" },
			maxEvaluations = 10,
		})
		for _, package in ipairs(locked.packages) do
			for _, op in ipairs(package.operations) do
				assert.are_not.equal("setting", op.kind)
			end
		end

		local truncated = Analysis.Search(build, {
			candidates = { items = {
				{ raw = RING_A, slot = "Ring 1", cost = 1 },
				{ raw = RING_B, slot = "Ring 1", cost = 1 },
			} },
			objectives = { "Life" },
			maxEvaluations = 2,
		})
		assert.is_true(truncated.truncated)
		assert.is_true(truncated.evaluated <= 2)
	end)



	it("builds an approximate encounter timeline from PoB skill outputs and caller assumptions", function()
		local before = summary()
		local result = Analysis.Encounter(build, {
			duration = 10,
			actions = {
				{ skill = 1, at = 0, duration = 10 },
				{ skill = 1, at = 5, duration = 5, rampSeconds = 2, cooldown = 0.5, name = "burst" },
			},
			incomingHits = { { at = 3, amount = 100 } },
			assumptions = { movement = "none" },
		})
		assert.is_true(result.approximation)
		assert.is_true(#result.timeline >= 2)
		assert.is_true(result.totals.damage > 0)
		assert.is_true(result.totals.averageDps > 0)
		assert.is_true(result.totals.manaSpent >= 0)
		assert.is_true(#result.supported > 0)
		assert.is_true(#result.unsupported > 0)
		assert.is_true(#result.assumptions > 0)
		assert.is_true(#result.warnings > 0)
		local sawRamp = false
		for _, action in ipairs(result.actions) do
			if action.name == "burst" and action.rampSeconds == 2 then sawRamp = true end
		end
		assert.is_true(sawRamp)
		assert.is_true(close(before.CombinedDPS, summary().CombinedDPS))
	end)

	it("evaluates uncertainty outcomes, distributions and crossover conditions", function()
		local before = summary()
		local result = Analysis.Uncertainty(build, {
			metric = "CombinedDPS",
			inputs = {
				{ name = "buffOnslaught", values = { false, true } },
			},
			candidates = {
				{ id = "base" },
				{ id = "lifeRing", raw = RING_B, slot = "Ring 1" },
			},
		})
		assert.are.equal(2, #result.outcomes)
		assert.are.equal(2, #result.distributions)
		assert.is_truthy(result.method:find("exact PoB recalculation", 1, true))
		assert.is_true(#result.assumptions > 0)
		local dist = { }
		for _, entry in ipairs(result.distributions) do
			dist[entry.id] = entry
			assert.are.equal(2, entry.count)
			assert.is_true(entry.max >= entry.min)
		end
		assert.is_truthy(dist.base)
		assert.is_truthy(dist.lifeRing)
		assert.is_true(dist.base.max > dist.base.min)

		local threshold = (dist.base.min + dist.base.max) / 2
		local crossed = Analysis.Uncertainty(build, {
			metric = "CombinedDPS",
			threshold = threshold,
			inputs = {
				{ name = "buffOnslaught", values = { false, true } },
			},
		})
		assert.is_truthy(#crossed.crossoverConditions > 0)
		assert.are.equal("metric_threshold", crossed.crossoverConditions[1].kind)

		assert.is_true(close(before.CombinedDPS, summary().CombinedDPS))
	end)

	it("evaluates node and remove-node changes in search and uncertainty without breaking CalcSetup", function()
		local allocatedId, unallocated = findPassiveNodes()
		assert.is_number(allocatedId)
		assert.is_true(#unallocated >= 2)
		local before = summary()
		local result = Analysis.Search(build, {
			candidates = {
				nodes = {
					{ id = allocatedId, remove = true, cost = 0 },
					{ id = unallocated[1], cost = 0 },
					{ id = unallocated[2], cost = 0 },
				},
			},
			objectives = { "Life" },
			pointLimit = 1,
			maxEvaluations = 10,
			maxOperations = 2,
		})
		assert.are.equal(0, #result.warnings)
		local foundRemove, foundNode, foundCombined = false, false, false
		for _, package in ipairs(result.packages) do
			local hasRemove, hasNode = false, false
			for _, op in ipairs(package.operations) do
				if op.kind == "removeNode" then
					hasRemove = true
					foundRemove = true
				elseif op.kind == "node" then
					hasNode = true
					foundNode = true
				end
			end
			if hasRemove and hasNode then
				foundCombined = true
			end
		end
		assert.is_true(foundRemove)
		assert.is_true(foundNode)
		assert.is_true(foundCombined, "removeNode frees a point toward pointLimit for a node package")

		local uncertainty = Analysis.Uncertainty(build, {
			metric = "Life",
			inputs = { { name = "buffOnslaught", values = { false } } },
			candidates = {
				{ id = "base" },
				{ id = "remove", operations = { { kind = "removeNode", nodeId = allocatedId } } },
				{ id = "add", operations = { { kind = "node", nodeId = unallocated[1] } } },
			},
		})
		assert.are.equal(3, #uncertainty.distributions)
		assert.are.equal(0, #uncertainty.warnings)
		for _, dist in ipairs(uncertainty.distributions) do
			assert.is_number(dist.mean)
		end
		assert.is_true(close(before.Life, summary().Life))
	end)

	it("merges overlapping item changes in one slot and restores the original slot selection", function()
		local before = summary()
		local slot = build.itemsTab.slots["Ring 1"]
		local originalId = slot.selItemId
		local originalRaw = build.itemsTab.items[originalId]:BuildRaw()
		local beforeCount = 0
		for _ in pairs(build.itemsTab.items) do beforeCount = beforeCount + 1 end
		local result = Analysis.Uncertainty(build, {
			metric = "Life",
			inputs = {
				{ name = "life", property = "life", slot = "Ring 1", values = { 0, 50 } },
			},
			candidates = {
				{ id = "ringA", raw = RING_A, slot = "Ring 1" },
			},
		})
		assert.are.equal(2, #result.outcomes)
		assert.are.equal(1, #result.distributions)
		assert.is_true(result.distributions[1].max > result.distributions[1].min + 40, "scenario item lines are merged onto the candidate item")
		assert.are.equal(originalId, build.itemsTab.slots["Ring 1"].selItemId)
		assert.are.equal(originalRaw, build.itemsTab.items[originalId]:BuildRaw())
		local afterCount = 0
		for _ in pairs(build.itemsTab.items) do afterCount = afterCount + 1 end
		assert.are.equal(beforeCount, afterCount)
		assert.is_true(close(before.Life, summary().Life))
	end)

	it("reports CombinedDPS average-mode semantics and uses per-second fields for encounters", function()
		local skill = build.calcsTab.mainEnv.player.mainSkill
		local savedShowAverage = skill.skillData.showAverage
		skill.skillData.showAverage = true
		local okMode, err = pcall(function()
			local sensitivity = Analysis.Sensitivity(build, {
				property = "life",
				values = { 0, 100 },
				stat = "CombinedDPS",
				slot = "Ring 1",
			})
			assert.is_true(sensitivity.metricMetadata.showAverageMode)
			assert.is_false(sensitivity.metricMetadata.perSecond)
			assert.is_true(sensitivity.metricMetadata.unit == "damage")
			local foundWarning = false
			for _, warning in ipairs(sensitivity.warnings) do
				if tostring(warning):find("damage per use", 1, true) then foundWarning = true end
			end
			assert.is_true(foundWarning)

			local search = Analysis.Search(build, {
				candidates = { },
				objectives = { "CombinedDPS" },
				maxEvaluations = 5,
			})
			assert.is_false(search.metricMetadata.CombinedDPS.perSecond)
			assert.is_true(search.metricMetadata.CombinedDPS.showAverageMode)

			local encounter = Analysis.Encounter(build, {
				duration = 3,
				actions = { { skill = 1, at = 0, duration = 3 } },
			})
			assert.is_true(encounter.metricMetadata.perSecond)
			assert.is_truthy(encounter.actions[1].dpsSource:find("TotalDPS", 1, true))
			assert.is_true(encounter.totals.averageDps > 0)

			local uncertainty = Analysis.Uncertainty(build, {
				metric = "CombinedDPS",
				inputs = { { name = "buffOnslaught", values = { false } } },
			})
			assert.is_false(uncertainty.metricMetadata.perSecond)
		end)
		skill.skillData.showAverage = savedShowAverage
		assert.is_true(okMode, err)
	end)

	it("handles two-candidate crossovers on boolean inputs with weighted probabilities", function()
		local result = Analysis.Uncertainty(build, {
			metric = "Life",
			inputs = {
				{ name = "conditionLowLife", values = {
					{ value = false, weight = 3 },
					{ value = true, weight = 1 },
				} },
			},
			candidates = {
				{ id = "lowLife", raw = LOW_LIFE_RING, slot = "Ring 1" },
				{ id = "plain", raw = RING_B, slot = "Ring 1" },
			},
		})
		assert.are.equal(1, #result.crossoverConditions)
		local crossover = result.crossoverConditions[1]
		assert.are.equal("candidate_crossover", crossover.kind)
		assert.is_truthy(crossover.condition:find("conditionLowLife", 1, true))
		assert.is_truthy(crossover.condition:find("false", 1, true))
		assert.is_truthy(crossover.condition:find("true", 1, true))
		assert.are.equal(1, crossover.observed.lowLife)
		assert.are.equal(1, crossover.observed.plain)
		assert.is_true(close(crossover.probability.lowLife, 0.25))
		assert.is_true(close(crossover.probability.plain, 0.75))
	end)

	it("accepts documented structured settings and rejects unsupported settings keys explicitly", function()
		local structured = Analysis.Sensitivity(build, {
			property = "buffOnslaught",
			values = { 0, 1 },
			stat = "CombinedDPS",
			settings = { config = { buffOnslaught = true } },
		})
		assert.are.equal(2, #structured.samples)
		assert.is_true(structured.samples[2].metric > structured.samples[1].metric)
		local assumptionText = table.concat(structured.assumptions, " ")
		assert.is_truthy(assumptionText:find("Structured settings", 1, true))

		local combat = Analysis.Sensitivity(build, {
			property = "life",
			values = { 0, 100 },
			stat = "Life",
			slot = "Ring 1",
			settings = { combat = { preset = "boss" } },
		})
		assert.is_true(combat.samples[2].metric > combat.samples[1].metric)
		assert.is_truthy(table.concat(combat.assumptions, " "):find("Combat.Overrides", 1, true))

		local castOff = Analysis.Sensitivity(build, {
			property = "castSpeed",
			values = { 20 },
			stat = "TotalDPS",
			slot = "Ring 1",
			settings = { config = { buffOnslaught = false } },
		})
		local castOn = Analysis.Sensitivity(build, {
			property = "castSpeed",
			values = { 20 },
			stat = "TotalDPS",
			slot = "Ring 1",
			settings = { config = { buffOnslaught = true } },
		})
		local uptimes = Analysis.Sensitivity(build, {
			property = "castSpeed",
			values = { 20 },
			stat = "TotalDPS",
			slot = "Ring 1",
			settings = { uptimes = { { var = "buffOnslaught", percent = 50 } } },
		})
		assert.is_true(uptimes.scenario and uptimes.scenario.active)
		assert.are.equal(2, uptimes.scenario.states)
		assert.are.equal("buffOnslaught", uptimes.scenario.uptimes[1].var)
		assert.is_true(close(uptimes.samples[1].metric,
			castOff.samples[1].metric * 0.5 + castOn.samples[1].metric * 0.5))

		local okOperations, errOperations = pcall(Analysis.Sensitivity, build, {
			property = "life",
			values = { 0, 100 },
			slot = "Ring 1",
			settings = { operations = { } },
		})
		assert.is_false(okOperations)
		assert.is_truthy(tostring(errOperations):find("settings.operations", 1, true))

		local encounter = Analysis.Encounter(build, {
			duration = 2,
			actions = { { skill = 1, at = 0, duration = 2 } },
			settings = { config = { buffOnslaught = true } },
		})
		assert.is_true(encounter.totals.damage >= 0)
		assert.is_truthy(table.concat(encounter.assumptions, " "):find("settings.config", 1, true))

		local structuredSearch = Analysis.Search(build, {
			candidates = { settings = { config = { buffOnslaught = true } } },
			objectives = { "CombinedDPS" },
			maxEvaluations = 5,
		})
		local sawSetting = false
		for _, package in ipairs(structuredSearch.packages) do
			for _, op in ipairs(package.operations) do
				if op.kind == "setting" and op.var == "buffOnslaught" then sawSetting = true end
			end
		end
		assert.is_true(sawSetting)
	end)

	it("bounds examined over-budget search packages, validates limits and tracks multiple currencies", function()
		local many = { }
		for index = 1, 30 do
			many[index] = { raw = RING_A, slot = "Ring 1", cost = 100, key = "overBudget" .. index }
		end
		local capped = Analysis.Search(build, {
			candidates = { items = many },
			objectives = { "Life" },
			budget = 10,
			maxEvaluations = 5,
			maxExamined = 7,
		})
		assert.is_true(capped.truncated)
		assert.are.equal(1, capped.scope.evaluated)
		assert.are.equal(7, capped.scope.examined)
		assert.are.equal(7, capped.scope.overBudgetSkipped)

		local currency = Analysis.Search(build, {
			candidates = { items = {
				{ raw = RING_A, slot = "Ring 1", cost = 10, currency = "exalted", key = "a" },
				{ raw = RING_B, slot = "Ring 1", cost = 2, currency = "divine", key = "b" },
			} },
			budget = { amount = 15, currency = "exalted" },
			currencyRates = { divine = 10 },
			objectives = { "Life" },
			maxEvaluations = 10,
		})
		local foundA, foundB = false, false
		for _, package in ipairs(currency.packages) do
			if #package.operations == 1 then
				local op = package.operations[1]
				if op.id == "a" then
					foundA = true
					assert.are.equal(10, package.cost)
					assert.are.equal(10, package.costByCurrency.exalted)
					assert.is_true(package.withinBudget)
				elseif op.id == "b" then
					foundB = true
				end
			end
		end
		assert.is_true(foundA)
		assert.is_false(foundB, "2 divine converts to 20 exalted and exceeds the budget")

		local uncomparable = Analysis.Search(build, {
			candidates = { items = {
				{ raw = RING_B, slot = "Ring 1", cost = 2, currency = "divine", key = "b" },
			} },
			budget = { amount = 15, currency = "exalted" },
			objectives = { "Life" },
			maxEvaluations = 10,
		})
		local listed
		for _, package in ipairs(uncomparable.packages) do
			if #package.operations == 1 then listed = package end
		end
		assert.is_truthy(listed)
		assert.is_false(listed.budgetComparable)
		assert.is_true(listed.cost == nil)
		assert.is_true(listed.conditional)
		assert.are.equal(2, listed.costByCurrency.divine)

		local okLimit, errLimit = pcall(Analysis.Search, build, { candidates = { }, limit = 0 })
		assert.is_false(okLimit)
		assert.is_truthy(tostring(errLimit):find("positive integer", 1, true))
	end)

	it("evaluates a supplied replacement and repair change together and replays the same budget", function()
		local before = summary()
		local replacementRaw = "Rarity: RARE\nSupplied Replacement\nGold Ring\nImplicits: 0\n+150 to maximum Life\n+30% to Fire Resistance"
		local result = Analysis.Search(build, {
			candidates = {
				items = { { raw = replacementRaw, slot = "Ring 1", cost = 12, currency = "exalted", key = "replacement" } },
				settings = { { var = "buffOnslaught", value = true, cost = 3, currency = "exalted", key = "repair" } },
			},
			objectives = { "Life", "CombinedDPS" },
			constraints = { minLife = 1300 },
			budget = { amount = 20, currency = "exalted" },
			maxOperations = 2,
			maxEvaluations = 10,
		})
		local package
		for _, entry in ipairs(result.packages) do
			local hasReplacement, hasRepair = false, false
			for _, op in ipairs(entry.operations) do
				if op.kind == "items" and op.id == "replacement" then hasReplacement = true end
				if op.kind == "setting" and op.var == "buffOnslaught" then hasRepair = true end
			end
			if hasReplacement and hasRepair then
				package = entry
				break
			end
		end
		assert.is_truthy(package, "supplied replacement and repair change should be evaluated together")
		assert.are.equal(15, package.cost)
		assert.is_true(package.costKnown)
		assert.is_true(package.withinBudget)
		assert.is_true(package.constraintSatisfied)
		assert.is_true(package.metrics.Life >= 1300)
		assert.is_number(package.metrics.CombinedDPS)

		local replay = Analysis.Replay(build, package.replay)
		assert.is_true(replay.replayable)
		assert.are.equal(package.cost, replay.cost)
		assert.is_true(replay.withinBudget)
		assert.is_true(replay.constraintSatisfied)
		assert.are.equal(20, replay.budget)
		assert.are.equal("exalted", replay.budgetCurrency)
		for stat, value in pairs(package.metrics) do
			assert.is_true(close(value, replay.metrics[stat]), "replay metric mismatch for " .. stat)
		end
		assert.are.equal(2, #replay.operations)
		assert.is_true(close(before.Life, summary().Life))
	end)


	it("honors unequal uncertainty weights in weighted means and threshold probabilities", function()
		local result = Analysis.Uncertainty(build, {
			metric = "CombinedDPS",
			inputs = {
				{ name = "buffOnslaught", values = {
					{ value = false, weight = 3 },
					{ value = true, weight = 1 },
				} },
			},
		})
		local low, high
		for _, outcome in ipairs(result.outcomes) do
			if outcome.inputs.buffOnslaught == false then
				low = outcome.candidates[1].value
			elseif outcome.inputs.buffOnslaught == true then
				high = outcome.candidates[1].value
			end
		end
		assert.is_number(low)
		assert.is_number(high)
		assert.is_true(high > low)
		local dist = result.distributions[1]
		assert.is_true(dist.weighted)
		assert.is_true(close(dist.mean, low * 0.75 + high * 0.25))
		local threshold = (low + high) / 2
		local crossed = Analysis.Uncertainty(build, {
			metric = "CombinedDPS",
			threshold = threshold,
			inputs = {
				{ name = "buffOnslaught", values = {
					{ value = false, weight = 3 },
					{ value = true, weight = 1 },
				} },
			},
		})
		assert.is_truthy(#crossed.crossoverConditions > 0)
		local crossing = crossed.crossoverConditions[1]
		assert.is_true(close(crossing.probability.below, 0.75))
		assert.is_true(close(crossing.probability.above, 0.25))
	end)

	it("clamps encounter resources to maximum pools and documents energy shield recharge", function()
		local result = Analysis.Encounter(build, {
			duration = 20,
			actions = { { skill = 1, at = 0, duration = 20 } },
			incomingHits = { { at = 1, amount = 100000 } },
		})
		local totals = result.totals
		assert.is_true(totals.resourcesEnd.life >= 0)
		assert.is_true(totals.resourcesEnd.life <= totals.resourcesMax.life)
		assert.is_true(totals.resourcesEnd.mana >= 0)
		assert.is_true(totals.resourcesEnd.mana <= totals.resourcesMax.mana)
		assert.is_true(totals.resourcesEnd.energyShield >= 0)
		assert.is_true(totals.resourcesEnd.energyShield <= totals.resourcesMax.energyShield)
		assert.is_true(totals.energyShieldRecharged >= 0)
		local text = (table.concat(result.assumptions, " ") .. " " .. table.concat(result.supported, " ") .. " " .. table.concat(result.unsupported, " ")):lower()
		assert.is_truthy(text:find("energy shield recharge", 1, true))
	end)

	it("injects and applies percentage mod templates for speed and damage sensitivities", function()
		local cast = Analysis.Sensitivity(build, {
			property = "castSpeed",
			values = { 0, 20 },
			stat = "TotalDPS",
			slot = "Ring 1",
		})
		assert.are.equal(2, #cast.samples)
		assert.is_truthy(cast.samples[2].itemRaw:find("20% increased Cast Speed", 1, true))
		assert.is_falsy(cast.samples[2].itemRaw:find("{value}", 1, true))
		assert.is_truthy(cast.samples[2].modLine:find("20% increased Cast Speed", 1, true))
		assert.is_true(cast.samples[2].metric > cast.samples[1].metric)
		local parsedCast = new("Item"):Item(cast.samples[2].itemRaw)
		assert.is_truthy(parsedCast.base)
		assert.is_truthy(#parsedCast.explicitModLines > 0)

		local damage = Analysis.Sensitivity(build, {
			property = "damage",
			values = { 0, 30 },
			stat = "CombinedDPS",
			slot = "Ring 1",
		})
		assert.is_truthy(damage.samples[2].itemRaw:find("30% increased Damage", 1, true))
		assert.is_true(damage.samples[2].metric > damage.samples[1].metric)

		local attack = Analysis.Sensitivity(build, {
			property = "attackSpeed",
			values = { 0, 15 },
			stat = "TotalDPS",
			slot = "Ring 1",
		})
		assert.is_truthy(attack.samples[2].itemRaw:find("15% increased Attack Speed", 1, true))
		assert.is_falsy(attack.samples[2].itemRaw:find("{value}", 1, true))
		local parsedAttack = new("Item"):Item(attack.samples[2].itemRaw)
		assert.is_truthy(parsedAttack.base)
		assert.is_truthy(#parsedAttack.explicitModLines > 0)

		local okTemplate, templateErr = pcall(Analysis.Sensitivity, build, {
			property = "customMod",
			mod = "% increased Cast Speed",
			values = { 10 },
			slot = "Ring 1",
		})
		assert.is_false(okTemplate)
		assert.is_truthy(tostring(templateErr):find("{value}", 1, true))
	end)


	it("treats a zero budget as a real budget and rejects invalid budgets", function()
		local free = Analysis.Search(build, {
			candidates = { items = { { raw = RING_A, slot = "Ring 1", cost = 0, currency = "exalted" } } },
			objectives = { "Life" },
			budget = 0,
			currency = "exalted",
			maxEvaluations = 5,
		})
		assert.are.equal(0, free.scope.overBudgetSkipped)
		local sawFree = false
		for _, package in ipairs(free.packages) do
			if #package.operations > 0 then
				sawFree = true
				assert.are.equal(0, package.cost)
				assert.is_true(package.withinBudget)
				assert.is_true(package.budgetComparable)
			end
		end
		assert.is_true(sawFree)

		local expensive = Analysis.Search(build, {
			candidates = { items = { { raw = RING_A, slot = "Ring 1", cost = 5, currency = "exalted" } } },
			objectives = { "Life" },
			budget = 0,
			currency = "exalted",
			maxEvaluations = 5,
		})
		assert.is_true(expensive.scope.overBudgetSkipped >= 1)
		assert.are.equal(1, #expensive.packages)

		for _, badBudget in ipairs({ -1, 0 / 0, "not a number" }) do
			local okBudget, budgetErr = pcall(Analysis.Search, build, {
				candidates = { },
				budget = badBudget,
			})
			assert.is_false(okBudget)
			assert.is_truthy(tostring(budgetErr):find("budget", 1, true))
		end
	end)

	it("applies the shared combat profile and uptimes to sensitivity and search baselines", function()
		local before = summary()
		ok({ cmd = "combat.set", profile = { preset = "uber", overrides = { } } })
		ok({ cmd = "uptime.set", uptimes = { { var = "buffOnslaught", percent = 50 } } })

		local function reference(buffOnslaught)
			local result = Analysis.Sensitivity(build, {
				property = "life",
				values = { 0 },
				stat = "TotalDPS",
				slot = "Ring 1",
				settings = {
					combat = { preset = "uber", overrides = { } },
					uptimes = { },
					config = { buffOnslaught = buffOnslaught },
				},
			})
			return result.samples[1].metric
		end
		local off = reference(false)
		local on = reference(true)
		assert.is_true(on > off)
		local expected = off * 0.5 + on * 0.5
		local override = Analysis.Sensitivity(build, {
			property = "life",
			values = { 0 },
			stat = "TotalDPS",
			slot = "Ring 1",
			settings = { combat = { preset = "boss" }, uptimes = { } },
		})
		assert.are.equal("boss", override.scenario.profile.preset)
		assert.are.equal(0, #override.scenario.uptimes)
		assert.are.equal("uber", ok({ cmd = "combat.get" }).profile.preset)

		local shared = Analysis.Sensitivity(build, {
			property = "life",
			values = { 0, 100 },
			stat = "TotalDPS",
			slot = "Ring 1",
		})
		assert.is_true(shared.scenario and shared.scenario.active)
		assert.are.equal(2, shared.scenario.states)
		assert.are.equal("uber", shared.scenario.profile.preset)
		assert.are.equal("buffOnslaught", shared.scenario.uptimes[1].var)
		assert.is_true(close(shared.samples[1].metric, expected))

		local search = Analysis.Search(build, {
			candidates = { },
			objectives = { "TotalDPS" },
			maxEvaluations = 5,
		})
		assert.is_true(search.scenario and search.scenario.active)
		assert.are.equal(2, search.scenario.states)
		assert.are.equal("uber", search.scenario.profile.preset)
		assert.is_true(close(search.packages[1].metrics.TotalDPS, expected))

		assert.are.equal("uber", ok({ cmd = "combat.get" }).profile.preset)
		local uptimes = ok({ cmd = "uptime.plan" })
		assert.are.equal("buffOnslaught", uptimes.uptimes[1].var)
		assert.is_true(close(before.TotalDPS, summary().TotalDPS))
	end)



	it("validates encounter occupancy, cooldowns and resource use while keeping approximate totals", function()
		local before = summary()
		local valid = Analysis.Encounter(build, {
			duration = 3,
			actions = { { skill = 1, at = 0, duration = 1, occupancy = 0.5, cooldown = 2, uses = 1 } },
		})
		assert.is_true(valid.timelineValidation.executable)
		assert.are.equal(0, #valid.violations)

		local invalid = Analysis.Encounter(build, {
			duration = 5,
			actions = {
				{ skill = 1, at = 0, duration = 2, occupancy = 1.5, cooldown = 2, uses = 20 },
				{ skill = 1, at = 1, duration = 2, occupancy = 1.5, cooldown = 2, uses = 1 },
			},
		})
		assert.is_true(invalid.approximation)
		assert.is_true(invalid.totals.damage > 0, "approximate totals stay available even when the rotation is invalid")
		assert.is_false(invalid.timelineValidation.executable)
		assert.is_false(invalid.timelineValidation.occupancyValid)
		assert.is_false(invalid.timelineValidation.cooldownsValid)
		assert.is_false(invalid.timelineValidation.resourcesValid)
		local kinds = { }
		for _, violation in ipairs(invalid.violations) do
			kinds[violation.kind] = true
		end
		assert.is_true(kinds.occupancy_overlap)
		assert.is_true(kinds.cooldown_spacing)
		assert.is_true(kinds.cooldown_uses)
		assert.is_true(kinds.insufficient_mana)

		local assumed = Analysis.Encounter(build, {
			duration = 2,
			actions = { { skill = 1, at = 0, duration = 2, multiplier = 2, hitMultiplier = 1.5, rampSeconds = 1 } },
		})
		local assumedText = table.concat(assumed.assumed, " ")
		assert.is_truthy(assumedText:find("multiplier=2", 1, true))
		assert.is_truthy(assumedText:find("hitMultiplier=1.5", 1, true))
		assert.is_truthy(assumedText:find("rampSeconds=1", 1, true))
		local unsupportedText = table.concat(assumed.unsupported, " ")
		assert.is_truthy(unsupportedText:find("not a validated combat claim", 1, true))
		assert.is_true(close(before.CombinedDPS, summary().CombinedDPS))
	end)

	it("uses evidenced mechanics for Hammer of the Gods, Sunder and dependent Glory timing", function()
		ok({ cmd = "items.equip", raw = "Rarity: RARE\nTest Club\nWooden Club\nImplicits: 0", slot = "Weapon 1" })
		ok({ cmd = "skills.setGem", group = "new", slot = 1, gemId = "Metadata/Items/Gems/SkillGemHammerOfTheGods", level = 20 })
		ok({ cmd = "skills.setGem", group = "new", slot = 1, gemId = "Metadata/Items/Gems/SkillGemSunder", level = 20 })
		local hammerGroup, sunderGroup
		for index, group in ipairs(build.skillsTab.socketGroupList) do
			local gem = group.gemList and group.gemList[1]
			local name = gem and ((gem.gemData and gem.gemData.name) or gem.nameSpec)
			if name == "Hammer of the Gods" then hammerGroup = index end
			if name == "Sunder" then sunderGroup = index end
		end
		assert.is_number(hammerGroup)
		assert.is_number(sunderGroup)

		local hammer = Analysis.Encounter(build, {
			duration = 6,
			initialGlory = 0,
			actions = {
				{ skill = hammerGroup, at = 0, duration = 3, occupancy = 1, uses = 1 },
				{ skill = sunderGroup, at = 3, duration = 2, occupancy = 0.7, uses = 1, heavyStun = true },
			},
		})
		local hammerAction = hammer.actions[1]
		assert.is_table(hammerAction)
		assert.is_truthy(hammerAction.skillNames[1]:find("Hammer of the Gods", 1, true))
		assert.is_equal(2.5, hammerAction.impactDelay)
		assert.is_truthy(hammerAction.impactDelaySource:find("skill_unscalable_fall_time_ms", 1, true))
		assert.is_equal(20, hammerAction.requiresGlory)
		local sawGloryViolation = false
		for _, violation in ipairs(hammer.violations) do
			if violation.kind == "insufficient_glory" then sawGloryViolation = true end
		end
		assert.is_true(sawGloryViolation)
		local sawHammer, sawGlory, sawSunder, sawHeavy = false, false, false, false
		for _, mechanic in ipairs(hammer.mechanics) do
			if mechanic.id == "hammer_of_the_gods" then sawHammer = true end
			if mechanic.id == "glory" then sawGlory = true end
			if mechanic.id == "sunder" then sawSunder = true end
			if mechanic.id == "heavy_stun" then sawHeavy = true end
			assert.is_true(#mechanic.evidence > 0)
			assert.is_true(#mechanic.missingEvidence > 0)
		end
		assert.is_true(sawHammer and sawGlory and sawSunder and sawHeavy)
		local sunderAction = hammer.actions[2]
		assert.is_true(sunderAction.showAverageMode)
		assert.is_truthy(sunderAction.dpsSource:find("TotalDPS", 1, true))
		local unsupportedText = table.concat(hammer.unsupported, " ")
		assert.is_truthy(unsupportedText:find("Hammer of the Gods:", 1, true))
		assert.is_truthy(unsupportedText:find("Sunder:", 1, true))
		assert.is_truthy(table.concat(hammer.assumed, " "):find("heavyStun=true", 1, true))

		local funded = Analysis.Encounter(build, {
			duration = 6,
			initialGlory = 20,
			actions = { { skill = hammerGroup, at = 0, duration = 3, occupancy = 1, uses = 1 } },
		})
		local fundedGlory = false
		for _, violation in ipairs(funded.violations) do
			if violation.kind == "insufficient_glory" then fundedGlory = true end
		end
		assert.is_false(fundedGlory)
		assert.is_equal(0, funded.totals.glory.ending)
		assert.is_true(funded.actions[1].damageStart == 2.5)
	end)

	it("validates Anchor Drop trigger, cooldown and fall timing from cited game data", function()
		ok({ cmd = "items.equip", raw = "Rarity: UNIQUE\nTidebreaker\nPointed Maul\nImplicits: 1\nGrants Skill: Level 20 Anchor Drop\nTrigger Anchor Drop Skill when you Heavy Stun Rare and Unique Enemies", slot = "Weapon 1" })
		local result = Analysis.Encounter(build, {
			duration = 5,
			actions = { { skill = "Anchor Drop", at = 0, duration = 2, occupancy = 0.5, uses = 1 } },
		})
		local action = result.actions[1]
		assert.is_equal(1.5, action.impactDelay)
		assert.is_truthy(action.impactDelaySource:find("skill_unscalable_fall_time_ms", 1, true))
		assert.is_equal(2, action.cooldownSeconds)
		assert.is_equal("skill data cooldown", action.cooldownSource)
		local sawTrigger = false
		for _, violation in ipairs(result.violations) do
			if violation.kind == "missing_heavy_stun_trigger" then sawTrigger = true end
		end
		assert.is_true(sawTrigger)
		local ids = { }
		for _, mechanic in ipairs(result.mechanics) do
			ids[mechanic.id] = mechanic
		end
		assert.is_truthy(ids.anchor_drop and ids.heavy_stun)
		assert.is_truthy(table.concat(ids.anchor_drop.evidence, " "):find("1500", 1, true))
		assert.is_truthy(table.concat(result.unsupported, " "):find("Anchor Drop:", 1, true))

		local twice = Analysis.Encounter(build, {
			duration = 5,
			actions = {
				{ skill = "Anchor Drop", at = 0, duration = 2, occupancy = 0.5, uses = 1, triggeredBy = "heavy stun" },
				{ skill = "Anchor Drop", at = 1, duration = 2, occupancy = 0.5, uses = 1, triggeredBy = "heavy stun" },
			},
		})
		local sawCooldown = false
		for _, violation in ipairs(twice.violations) do
			if violation.kind == "cooldown_spacing" then sawCooldown = true end
		end
		assert.is_true(sawCooldown)
		assert.is_true(table.concat(twice.assumed, " "):find("Anchor Drop trigger is caller-supplied", 1, true) ~= nil)
	end)

	it("resolves executable occupancy, charges, resources and failed actions separately from approximate totals", function()
		local before = summary()
		local result = Analysis.Encounter(build, {
			duration = 4,
			resources = { mana = 100 },
			actions = {
				{ skill = 1, at = 0, duration = 0.8, occupancy = 0.5, hits = 1, cooldown = 2, uses = 1, name = "first" },
				{ skill = 1, at = 0.3, duration = 0.8, occupancy = 0.5, hits = 1, cooldown = 2, uses = 1, name = "overlap" },
				{ skill = 1, at = 2.2, duration = 0.5, occupancy = 0.2, hits = 1, name = "recovered" },
			},
		})
		assert.is_true(result.approximation)
		assert.is_true(#result.approximationLimits > 0)
		assert.is_table(result.executableTimeline)
		assert.is_table(result.executableTotals)
		assert.is_true(result.totals.damage > result.executableTotals.damage,
			"approximate totals include the failed overlapping action")
		assert.is_true(result.totals.perSkill.overlap and result.totals.perSkill.overlap > 0)
		assert.is_nil(result.executableTotals.perSkill.overlap, "failed action is excluded from executable totals")
		assert.is_true(result.executableTotals.perSkill.first > 0)
		assert.is_true(result.executableTotals.perSkill.recovered > 0)
		local byAction = { }
		for _, row in ipairs(result.executableActions) do byAction[row.action] = row end
		assert.are.equal("executed", byAction[1].status)
		assert.are.equal("failed", byAction[2].status)
		assert.are.equal("occupancy_overlap", byAction[2].failure)
		assert.are.equal(0, byAction[2].damage)
		assert.are.equal("executed", byAction[3].status)
		assert.is_true(byAction[3].start >= 2.2 - 1e-6)
		assert.is_true(byAction[3].damage > 0)
		assert.are.equal(1, #result.failedActions)
		assert.are.equal(2, result.failedActions[1].action)
		local kinds = { }
		for _, violation in ipairs(result.violations) do kinds[violation.kind] = true end
		assert.is_true(kinds.occupancy_overlap)
		assert.is_true(kinds.cooldown_spacing)
		assert.is_false(result.timelineValidation.executable)
		assert.is_false(result.timelineValidation.validated)
		local sawStart, sawRecovered = false, false
		for _, point in ipairs(result.executableTimeline) do
			if math.abs(point.time - 0.3) < 1e-6 then sawStart = true end
			if math.abs(point.time - 2.2) < 1e-6 then sawRecovered = true end
		end
		assert.is_true(sawStart and sawRecovered)
		assert.is_true(close(before.CombinedDPS, summary().CombinedDPS))
	end)

	it("accumulates PoB HeavyStunBuildupAvg and uses heavy-stunned conditional PoB output during the window", function()
		ok({ cmd = "items.equip", raw = "Rarity: RARE\nConditional Ring\nGold Ring\nImplicits: 0\n40% more Damage against Heavy Stunned Enemies", slot = "Ring 1" })
		local result = Analysis.Encounter(build, {
			duration = 1.5,
			settings = { config = { enemyLevel = 1 } },
			actions = {
				{ skill = 1, at = 0, duration = 0.225, occupancy = 0.3, hits = 4, name = "builder" },
				{ skill = 1, at = 0.3, duration = 1.0, occupancy = 0.3, name = "payoff" },
			},
		})
		assert.is_true(result.timelineValidation.executable)
		assert.is_true(result.timelineValidation.validated)
		assert.are.equal(0, #result.violations)
		assert.are.equal(1, #result.heavyStun.events)
		local event = result.heavyStun.events[1]
		assert.are.equal("heavy_stun", event.kind)
		assert.are.equal(1, event.action)
		assert.is_true(close(event.at, 0.225))
		assert.is_true(close(event.duration, 0.35))
		assert.is_true(close(event.stop, 0.575))
		assert.is_truthy(event.source:find("HeavyStunBuildupAvg", 1, true))
		assert.is_truthy(event.durationSource:find("EnemyStunDuration", 1, true))
		assert.is_true(result.heavyStun.decayModeled)
		assert.is_true(result.heavyStun.decayDelaySeconds > 0)
		assert.is_true(result.heavyStun.decayRatePerSecond > 0)
		assert.is_truthy(result.heavyStun.decaySource:find("Misc.lua", 1, true))
		local byName = { }
		for _, row in ipairs(result.executableActions) do byName[row.name] = row end
		local builder, payoff = byName.builder, byName.payoff
		assert.are.equal("executed", builder.status)
		assert.are.equal("executed", payoff.status)
		assert.is_true(builder.states.normal.heavyStunBuildupAvg > 20)
		assert.is_true(close(builder.states.normal.heavyStunBuildupAvg * 4, event.buildup))
		assert.is_true(payoff.states.heavyStunnedCalculated)
		assert.is_true(payoff.states.heavyStunned.dps > payoff.states.normal.dps * 1.39)
		assert.is_true(payoff.states.heavyStunned.dps < payoff.states.normal.dps * 1.41)
		local overlap = math.max(0, math.min(payoff.stop, event.stop) - math.max(payoff.damageStart, event.at))
		local normalTime = (payoff.stop - payoff.damageStart) - overlap
		local expectedPayoff = overlap * payoff.states.heavyStunned.dps + normalTime * payoff.states.normal.dps
		assert.is_true(close(payoff.damage, expectedPayoff),
			("payoff damage %.4f should equal %.4f from %.3fs heavy + %.3fs normal PoB output"):format(
				payoff.damage, expectedPayoff, overlap, normalTime))
		local naiveDifference = overlap * (payoff.states.heavyStunned.dps - payoff.states.normal.dps)
		assert.is_true(naiveDifference > 100)
		assert.is_true(close(result.executableTotals.damage - result.totals.damage, naiveDifference, 1e-3),
			"executable damage differs from the naive normal-state sum by the heavy-stunned conditional delta")
		local sawHeavyPoint, sawNormalAgain = false, false
		for _, point in ipairs(result.executableTimeline) do
			if math.abs(point.time - event.at) < 1e-6 then
				sawHeavyPoint = point.heavyStunned == true
			end
			if point.time > event.stop + 1e-6 then
				sawNormalAgain = point.heavyStunned == false
			end
		end
		assert.is_true(sawHeavyPoint and sawNormalAgain)
		assert.is_truthy(table.concat(result.validated, " "):find("conditionEnemyHeavyStunned=true", 1, true))
		assert.is_truthy(table.concat(result.assumed, " "):find("decay", 1, true))
		local sawOffenceSource = false
		for _, row in ipairs(result.evidence) do
			if row.kind == "source" and row.path == "src/Modules/CalcOffence.lua" then sawOffenceSource = true end
		end
		assert.is_true(sawOffenceSource)
	end)

	it("tracks cited Glory generation and consumption and fails unfunded actions", function()
		ok({ cmd = "items.equip", raw = "Rarity: RARE\nTest Club\nWooden Club\nImplicits: 0", slot = "Weapon 1" })
		ok({ cmd = "skills.setGem", group = "new", slot = 1, gemId = "Metadata/Items/Gems/SkillGemHammerOfTheGods", level = 20 })
		local hammerGroup
		for index, group in ipairs(build.skillsTab.socketGroupList) do
			local gem = group.gemList and group.gemList[1]
			local name = gem and ((gem.gemData and gem.gemData.name) or gem.nameSpec)
			if name == "Hammer of the Gods" then hammerGroup = index end
		end
		assert.is_number(hammerGroup)
		local funded = Analysis.Encounter(build, {
			duration = 10,
			initialGlory = 20,
			maxGlory = 100,
			monsterPower = 40,
			actions = {
				{ skill = hammerGroup, at = 0, duration = 4, occupancy = 0.5, uses = 1, heavyStun = true, name = "h1" },
				{ skill = hammerGroup, at = 5, duration = 4, occupancy = 0.5, uses = 1, name = "h2" },
			},
		})
		assert.is_true(funded.timelineValidation.executable)
		assert.is_true(funded.timelineValidation.validated)
		assert.are.equal(0, #funded.violations)
		assert.are.equal(20, funded.glory.start)
		assert.are.equal(40, funded.glory.spent)
		assert.are.equal(40, funded.glory.gained)
		assert.are.equal(20, funded.glory.ending)
		assert.are.equal(100, funded.glory.max)
		assert.are.equal(40, funded.glory.monsterPower)
		assert.is_truthy(funded.glory.monsterPowerSource:find("caller-supplied monsterPower override", 1, true))
		assert.are.equal(1, #funded.glory.sources)
		local source = funded.glory.sources[1]
		assert.are.equal("active_skill_generates_mp_%_glory_per_heavy_stun", source.source)
		assert.are.equal(100, source.percent)
		assert.are.equal(40, source.amount)
		assert.are.equal(40, funded.glory.events[1].amount)
		assert.are.equal(1, funded.glory.events[1].action)
		local actionsByAction = { }
		for _, row in ipairs(funded.executableActions) do actionsByAction[row.action] = row end
		assert.are.equal("executed", actionsByAction[1].status)
		assert.are.equal("executed", actionsByAction[2].status)
		assert.are.equal(40, actionsByAction[1].gloryGained)
		assert.are.equal(0, actionsByAction[2].gloryGained)
		local pointZero
		for _, point in ipairs(funded.executableTimeline) do
			if math.abs(point.time) < 1e-9 then pointZero = point end
		end
		assert.is_truthy(pointZero)
		assert.are.equal(40, pointZero.glory)
		local assumedText = table.concat(funded.assumed, " ")
		assert.is_truthy(assumedText:find("Monster Power 40", 1, true))
		assert.is_truthy(assumedText:find("monsterPower override", 1, true))
		assert.is_truthy(assumedText:find("maxGlory=100", 1, true))

		local unfunded = Analysis.Encounter(build, {
			duration = 10,
			initialGlory = 0,
			actions = {
				{ skill = hammerGroup, at = 0, duration = 4, occupancy = 0.5, uses = 1, heavyStun = true, name = "unfunded" },
			},
		})
		assert.is_false(unfunded.timelineValidation.executable)
		assert.are.equal(1, #unfunded.failedActions)
		assert.are.equal("insufficient_glory", unfunded.failedActions[1].kind)
		assert.is_true(unfunded.totals.damage > 0, "approximate totals remain available")
		assert.are.equal(0, unfunded.executableTotals.damage)
		assert.is_nil(unfunded.executableTotals.perSkill.unfunded)
	end)

	it("applies quality-derived retain-40% Glory chance as deterministic expected consumption", function()
		ok({ cmd = "items.equip", raw = "Rarity: RARE\nTest Spear\nHardwood Spear\nImplicits: 0", slot = "Weapon 1" })
		ok({ cmd = "skills.setGem", group = "new", slot = 1, gemId = "Metadata/Items/Gems/SkillGemSpearOfSolaris", level = 20 })
		local spearGroup
		for index, group in ipairs(build.skillsTab.socketGroupList) do
			local gem = group.gemList and group.gemList[1]
			local name = gem and ((gem.gemData and gem.gemData.name) or gem.nameSpec)
			if name == "Spear of Solaris" then spearGroup = index end
		end
		assert.is_number(spearGroup)
		ok({ cmd = "skills.gem", group = spearGroup, slot = 1, quality = 20 })

		local result = Analysis.Encounter(build, {
			duration = 2,
			initialGlory = 20,
			maxGlory = 100,
			actions = { { skill = spearGroup, at = 0, duration = 1, occupancy = 0.5, uses = 1, name = "solaris" } },
		})
		assert.is_true(result.timelineValidation.executable)
		assert.are.equal(20, result.actions[1].requiresGlory)
		assert.are.equal(25, result.actions[1].gloryRetain40ChancePercent)
		assert.are.equal(0, result.actions[1].gloryNotConsumeChancePercent)
		local row = result.executableActions[1]
		assert.is_true(close(row.glorySpent, 18), "25% chance to retain 40% of 20 Glory is expected cost 18")
		assert.is_true(close(row.gloryRetainedByChance, 2))
		assert.is_true(close(result.glory.spent, 18))
		assert.is_true(close(result.glory.retainedByChance, 2))
		assert.is_true(close(result.glory.ending, 2))
		assert.is_true(close(result.glory.start - result.glory.spent, 2))
		assert.are.equal(1, #result.glory.consumption)
		assert.are.equal(false, result.glory.consumption[1].sampled)
		assert.is_truthy(table.concat(result.assumed, " "):find("deterministic expected value", 1, true))
		assert.is_truthy(table.concat(result.assumed, " "):find("random rolls are not sampled", 1, true))
		local gloryMechanic
		for _, mechanic in ipairs(result.mechanics) do
			if mechanic.id == "glory" then gloryMechanic = mechanic end
		end
		assert.is_truthy(gloryMechanic)
		local evidence = table.concat(gloryMechanic.evidence, " ")
		assert.is_truthy(evidence:find("chance_to_retain_40%_of_glory_on_use_%", 1, true))
		assert.is_truthy(evidence:find("buildSkillInstanceStats", 1, true))
		assert.is_truthy(table.concat(gloryMechanic.missingEvidence, " "):find("pool/cap", 1, true))
	end)

	it("applies alternate quality not-consume Glory chance only with GemlingQuality", function()
		ok({ cmd = "items.equip", raw = "Rarity: RARE\nTest Club\nWooden Club\nImplicits: 0", slot = "Weapon 1" })
		ok({ cmd = "skills.setGem", group = "new", slot = 1, gemId = "Metadata/Items/Gems/SkillGemHammerOfTheGods", level = 20 })
		local hammerGroup
		for index, group in ipairs(build.skillsTab.socketGroupList) do
			local gem = group.gemList and group.gemList[1]
			local name = gem and ((gem.gemData and gem.gemData.name) or gem.nameSpec)
			if name == "Hammer of the Gods" then hammerGroup = index end
		end
		assert.is_number(hammerGroup)
		ok({ cmd = "skills.gem", group = hammerGroup, slot = 1, quality = 20 })

		local withoutFlag = Analysis.Encounter(build, {
			duration = 2,
			initialGlory = 20,
			maxGlory = 100,
			actions = { { skill = hammerGroup, at = 0, duration = 1, occupancy = 0.5, uses = 1, name = "hammer" } },
		})
		assert.are.equal(0, withoutFlag.actions[1].gloryNotConsumeChancePercent)
		assert.is_true(close(withoutFlag.glory.spent, 20))
		assert.is_true(close(withoutFlag.glory.ending, 0))

		-- Advanced Thaumaturgy (Gemling Legionnaire) sets GemlingQuality, the flag PoB uses for altQualityStats.
		local node = build.spec.nodes[14429]
		assert.is_not_nil(node)
		node.alloc = true
		build.spec.allocNodes[node.id] = node
		build.buildFlag = true
		build.modFlag = true
		runCallback("OnFrame")
		assert.is_true(build.calcsTab.mainEnv.useAltGemQualityStats)

		local withFlag = Analysis.Encounter(build, {
			duration = 2,
			initialGlory = 20,
			maxGlory = 100,
			actions = { { skill = hammerGroup, at = 0, duration = 1, occupancy = 0.5, uses = 1, name = "hammer" } },
		})
		assert.are.equal(20, withFlag.actions[1].gloryNotConsumeChancePercent)
		assert.is_true(close(withFlag.executableActions[1].glorySpent, 16),
			"20% chance to not consume 20 Glory is expected cost 16")
		assert.is_true(close(withFlag.glory.spent, 16))
		assert.is_true(close(withFlag.glory.retainedByChance, 4))
		assert.is_true(close(withFlag.glory.ending, 4))
		assert.is_truthy(table.concat(withFlag.assumed, " "):find("chance_to_not_consume_glory_%", 1, true))
	end)

	it("reports Chariot banner aura metadata and cites unmodeled obstacle geometry", function()
		-- Liberator's Chariot is granted by the Knight tree node Glorious Entrance
		-- (TreeData/1_0 node 7040, AscendancyDuelist2Notable5) in a 1.0-tree build.
		ok({ cmd = "load", file = "../spec/System/fixtures/SlopData1_0/duelist_swords.xml", name = "Chariot" })
		ok({ cmd = "build.ascendancy", name = "Knight" })
		ok({ cmd = "tree.alloc", id = 7040 })
		local chariotGroup
		for index, group in ipairs(build.skillsTab.socketGroupList) do
			for _, gem in ipairs(group.gemList or { }) do
				local name = (gem.gemData and gem.gemData.name) or gem.nameSpec
				if name == "Liberator's Chariot" then chariotGroup = index end
			end
		end
		assert.is_number(chariotGroup)
		local result = Analysis.Encounter(build, {
			duration = 5,
			initialGlory = 100,
			maxGlory = 200,
			actions = { { skill = chariotGroup, at = 0, duration = 3, occupancy = 3, distance = 1, uses = 1, collision = true, name = "charge" } },
		})
		local banner
		for _, event in ipairs(result.triggerEvents) do
			if event.kind == "banner_placed" then banner = event end
		end
		assert.is_truthy(banner)
		assert.are.equal(45, banner.radius)
		assert.is_true(close(banner.radiusMeters, 4.5))
		assert.are.equal(10, banner.durationSeconds)
		assert.is_false(banner.applied)
		assert.is_table(banner.grants)
		assert.are.equal(10, banner.grants.movementSpeedPercent)
		assert.are.equal(50, banner.grants.stunThresholdPercent)
		assert.are.equal(50, banner.grants.stunBuildupPercent)
		assert.are.equal(4.5, result.actions[1].bannerAura.radiusMeters)
		local chariotMechanic
		for _, mechanic in ipairs(result.mechanics) do
			if mechanic.id == "chariot" then chariotMechanic = mechanic end
		end
		assert.is_truthy(chariotMechanic)
		local missing = table.concat(chariotMechanic.missingEvidence, " ")
		assert.is_truthy(missing:find("Obstacle geometry", 1, true))
		assert.is_truthy(missing:find("Banner aura effect recalculation", 1, true))
		assert.is_truthy(missing:find("mounted_charge_banner_", 1, true))
		local evidence = table.concat(chariotMechanic.evidence, " ")
		assert.is_truthy(evidence:find("mounted_charge_banner_stun_threshold_+%", 1, true))
	end)

	it("reports Squire companion equipment, minion output and revival duration from PoB", function()
		local file = assert(io.open("../spec/System/fixtures/LiveSync/char_base.json", "r"))
		local text = file:read("*a")
		file:close()
		local char = dkjson.decode(text)
		char.character.squire = {
			{
				inventoryId = "MercenaryCompanionWeapon", id = "squire-analysis-club", name = "",
				typeLine = "Wooden Club", baseType = "Wooden Club", frameType = 0, ilvl = 1, identified = true,
				explicitMods = { { description = "Adds 100 to 200 Physical Damage" } },
			},
			{
				inventoryId = "MercenaryCompanionHelm", id = "squire-analysis-helm", name = "Leer Cast",
				typeLine = "Hooded Mask", baseType = "Hooded Mask", frameType = 3, rarity = "Unique", ilvl = 1, identified = true,
				explicitMods = { { description = "+46 to maximum Life" }, { description = "25% reduced Damage" } },
			},
		}
		char.character.skills[#char.character.skills + 1] = {
			typeLine = "Summon Squire", baseType = "Summon Squire", support = false,
			socketedItems = { { typeLine = "Armour Breaker", baseType = "Armour Breaker", support = false, properties = { } } },
			properties = { { name = "Level", values = { { "17", 0 } } } },
		}
		ok({ cmd = "character.apply", character = char, preserve = false })
		local squireGroup
		for index, group in ipairs(build.skillsTab.socketGroupList) do
			for _, gem in ipairs(group.gemList or { }) do
				local name = gem.nameSpec or (gem.gemData and gem.gemData.name)
				if name == "Summon Squire" then squireGroup = index end
			end
		end
		assert.is_number(squireGroup)
		local result = Analysis.Encounter(build, {
			duration = 3,
			actions = { { skill = squireGroup, at = 0, duration = 1, occupancy = 0.5 } },
		})
		local companion = result.companion
		assert.is_truthy(companion)
		assert.is_true(companion.present)
		assert.is_number(companion.level)
		assert.is_truthy(companion.levelSource:find("character level - 1", 1, true))
		local equipmentNames = { }
		for _, row in ipairs(companion.equipment) do equipmentNames[row.name] = true end
		assert.is_true(equipmentNames["Wooden Club"])
		assert.is_true(equipmentNames["Leer Cast, Hooded Mask"])
		local hasArmourBreaker = false
		for _, name in ipairs(companion.socketedSkills) do
			if name == "Armour Breaker" then hasArmourBreaker = true end
		end
		assert.is_true(hasArmourBreaker)
		assert.is_table(companion.minion)
		assert.is_true(companion.minion.CombinedDPS > 0)
		assert.is_number(companion.reviveSeconds)
		-- char_base allocates the Witch node 17973 option "Minions Revive 15% faster", so PoB's
		-- MinionRevivalSpeed is CompanionRevivalTimeBase 15s / 1.15 = 13.04347826087s.
		assert.is_true(close(companion.reviveSeconds, 15 / 1.15),
			"PoB MinionRevivalSpeed includes the fixture's +15% MinionRevivalSpeed modifier")
		assert.is_truthy(companion.reviveSource:find("MinionRevivalSpeed", 1, true))
		local squireMechanic
		for _, mechanic in ipairs(result.mechanics) do
			if mechanic.id == "squire" then squireMechanic = mechanic end
		end
		assert.is_truthy(squireMechanic)
		local missing = table.concat(squireMechanic.missingEvidence, " ")
		assert.is_truthy(missing:find("AI decision timing", 1, true))
		assert.is_truthy(missing:find("Revive events", 1, true))
	end)

	it("auto-triggers Anchor Drop from a rare heavy-stun event and enforces cooldown and enemy rarity", function()
		ok({ cmd = "items.equip", raw = "Rarity: UNIQUE\nTidebreaker\nPointed Maul\nImplicits: 1\nGrants Skill: Level 20 Anchor Drop\nTrigger Anchor Drop Skill when you Heavy Stun Rare and Unique Enemies", slot = "Weapon 1" })
		local function encounter(enemy, actions)
			return Analysis.Encounter(build, {
				duration = 6,
				enemy = enemy,
				actions = actions,
			})
		end
		local stunAction = { skill = 1, at = 1, duration = 0.2, occupancy = 0.2, heavyStun = true, name = "stun" }
		local anchorAction = { skill = "Anchor Drop", duration = 2, occupancy = 0.5, triggeredBy = "heavy_stun", name = "anchor" }
		local triggered = encounter({ rarity = "rare" }, { stunAction, anchorAction })
		assert.is_true(triggered.timelineValidation.executable)
		assert.is_true(triggered.timelineValidation.validated)
		assert.are.equal(0, #triggered.violations)
		local row = triggered.executableActions[2]
		assert.are.equal("executed", row.status)
		assert.is_true(close(row.start, 1))
		assert.is_true(close(row.damageStart, 2.5))
		assert.is_true(close(row.impactDelay, 1.5))
		assert.is_truthy(row.impactDelaySource:find("skill_unscalable_fall_time_ms", 1, true))
		assert.is_true(close(row.cooldownSeconds, 2))
		assert.are.equal("skill data cooldown", row.cooldownSource)
		assert.are.equal(1, row.storedUses)
		assert.is_true(row.damage > 0)
		local sawActionTrigger, sawHeavy = false, false
		for _, event in ipairs(triggered.triggerEvents) do
			if event.kind == "action_trigger" and event.action == 2 then
				sawActionTrigger = event.triggeredBy == "heavy_stun" and event.enemyRarity == "rare"
					and math.abs(event.scheduledStart - 1) < 1e-6
			end
			if event.kind == "heavy_stun" and event.action == 1 then sawHeavy = true end
		end
		assert.is_true(sawActionTrigger and sawHeavy)

		local normalRarity = encounter({ rarity = "normal" }, { stunAction, anchorAction })
		assert.is_false(normalRarity.timelineValidation.executable)
		assert.are.equal(1, #normalRarity.failedActions)
		assert.are.equal(2, normalRarity.failedActions[1].action)
		assert.are.equal("enemy_rarity_not_rare_or_unique", normalRarity.failedActions[1].kind)
		assert.are.equal(0, normalRarity.executableActions[2].damage)

		local missingRarity = encounter(nil, { stunAction, anchorAction })
		assert.is_false(missingRarity.timelineValidation.executable)
		assert.are.equal("missing_enemy_rarity", missingRarity.failedActions[1].kind)

		local noTrigger = encounter({ rarity = "rare" }, { anchorAction })
		assert.are.equal(1, #noTrigger.failedActions)
		assert.are.equal("missing_heavy_stun_trigger", noTrigger.failedActions[1].kind)
		assert.is_true(noTrigger.totals.damage > 0)
		assert.are.equal(0, noTrigger.executableTotals.damage)

		local cooldown = encounter({ rarity = "rare" }, {
			stunAction,
			{ skill = "Anchor Drop", duration = 2, occupancy = 0.5, triggeredBy = "heavy_stun", name = "anchorA" },
			{ skill = "Anchor Drop", duration = 2, occupancy = 0.5, triggeredBy = "heavy_stun", name = "anchorB" },
		})
		assert.is_false(cooldown.timelineValidation.executable)
		assert.are.equal(1, #cooldown.failedActions)
		assert.are.equal(3, cooldown.failedActions[1].action)
		assert.are.equal("cooldown_spacing", cooldown.failedActions[1].kind)
		local cooldownRow = cooldown.executableActions[2]
		assert.are.equal("executed", cooldownRow.status)
	end)

	it("fails an underfunded action and allows later recovery of resources", function()
		local result = Analysis.Encounter(build, {
			duration = 8,
			resources = { mana = 164 },
			actions = {
				{ skill = 1, at = 0, duration = 2, occupancy = 0.2, hits = 2, name = "a1" },
				{ skill = 1, at = 2, duration = 1, occupancy = 0.2, name = "a2" },
				{ skill = 1, at = 6, duration = 1, occupancy = 0.2, name = "a3" },
			},
		})
		local byAction = { }
		for _, row in ipairs(result.executableActions) do byAction[row.action] = row end
		assert.are.equal("executed", byAction[1].status)
		assert.are.equal("failed", byAction[2].status)
		assert.are.equal("insufficient_mana", byAction[2].failure)
		assert.are.equal(0, byAction[2].damage)
		assert.are.equal("executed", byAction[3].status)
		assert.is_true(close(byAction[3].start, 6))
		assert.is_true(byAction[3].damage > 0)
		assert.is_true(result.totals.damage > result.executableTotals.damage)
		assert.is_true(result.totals.perSkill.a2 > 0)
		assert.is_nil(result.executableTotals.perSkill.a2)
		assert.is_true(result.executableTotals.perSkill.a1 > 0)
		assert.is_true(result.executableTotals.perSkill.a3 > 0)
		assert.is_false(result.timelineValidation.resourcesValid)
		local kindSeen = false
		for _, violation in ipairs(result.violations) do
			if violation.kind == "insufficient_mana" and violation.action == 2 then kindSeen = true end
		end
		assert.is_true(kindSeen)
		local atTwo, atSix
		for _, point in ipairs(result.executableTimeline) do
			if math.abs(point.time - 2) < 1e-6 then atTwo = point end
			if math.abs(point.time - 6) < 1e-6 then atSix = point end
		end
		assert.is_truthy(atTwo and atSix)
		assert.is_true(atTwo.resources.mana < 82)
		assert.is_true(atSix.resources.mana > atTwo.resources.mana + 100)
		assert.is_truthy(table.concat(result.assumed, " "):find("starting resources override", 1, true))
	end)

	it("keeps caller multipliers and ramps unvalidated in executable evaluation", function()
		local result = Analysis.Encounter(build, {
			duration = 2,
			actions = { { skill = 1, at = 0, duration = 2, multiplier = 2, rampSeconds = 1 } },
		})
		assert.is_true(result.timelineValidation.executable)
		assert.is_false(result.timelineValidation.validated)
		assert.is_false(result.executableTotals.validated)
		local row = result.executableActions[1]
		assert.are.equal("executed", row.status)
		assert.is_false(row.validated)
		assert.is_true(#row.unsupported >= 2)
		assert.is_true(#result.executableTotals.unsupported >= 2)
		assert.is_true(#result.execution.unsupportedInteractions >= 2)
		local assumedText = table.concat(result.assumed, " ")
		assert.is_truthy(assumedText:find("multiplier=2", 1, true))
		assert.is_truthy(assumedText:find("rampSeconds=1", 1, true))
		assert.is_truthy(table.concat(result.unsupported, " "):find("not a validated combat claim", 1, true))

		local plain = Analysis.Encounter(build, {
			duration = 2,
			actions = { { skill = 1, at = 0, duration = 2 } },
		})
		local ramped = Analysis.Encounter(build, {
			duration = 2,
			actions = { { skill = 1, at = 0, duration = 2, rampSeconds = 1 } },
		})
		assert.is_true(plain.timelineValidation.validated)
		assert.is_false(ramped.timelineValidation.validated)
		assert.is_true(ramped.executableTotals.damage < plain.executableTotals.damage,
			"linear ramp reduces executable damage over the window")
	end)

	it("checks replacement legality, requirements and lost current stats with replay agreement", function()
		local before = summary()
		local validRaw = table.concat({
			"Rarity: RARE",
			"Supplied Replacement",
			"Ruby Ring",
			"Item Level: 80",
			"Implicits: 0",
			"+15 to Strength",
		}, "\n")
		local result = Analysis.Search(build, {
			candidates = {
				items = { { raw = validRaw, slot = "Ring 1", cost = 5, currency = "exalted", key = "validReplacement" } },
				settings = { { var = "buffOnslaught", value = true, cost = 2, currency = "exalted", key = "repair" } },
			},
			objectives = { "Life", "CombinedDPS", "Int", "FireResist" },
			constraints = { minLife = 1, minInt = 1 },
			budget = { amount = 10, currency = "exalted" },
			maxOperations = 2,
			maxEvaluations = 10,
		})
		local package
		for _, entry in ipairs(result.packages) do
			local hasItem, hasRepair = false, false
			for _, op in ipairs(entry.operations) do
				if op.kind == "items" and op.id == "validReplacement" then hasItem = true end
				if op.kind == "setting" and op.var == "buffOnslaught" then hasRepair = true end
			end
			if hasItem and hasRepair then package = entry break end
		end
		assert.is_truthy(package)
		assert.are.equal("valid", package.legality.status, table.concat(package.legality.missingEvidence, "; ") .. " / " .. table.concat(package.legality.issues, "; "))
		assert.is_true(package.legality.valid)
		assert.are.equal(0, #package.legality.issues)
		assert.are.equal(0, #package.legality.missingEvidence)
		assert.are.equal("valid", package.requirements.status)
		assert.are.equal(0, #package.requirements.issues)
		assert.are.equal(0, #package.requirements.missingEvidence)
		assert.is_true(package.costKnown)
		assert.are.equal(7, package.cost)
		assert.is_true(package.withinBudget)
		assert.are.equal("within", package.affordability)
		assert.is_true(package.affordabilityKnown)
		local lostLife, lostResist, gainedStr = false, false, false
		for _, change in ipairs(package.lostStats) do
			assert.is_number(change.before)
			assert.is_number(change.after)
			assert.is_number(change.delta)
			assert.is_true(change.delta < 0)
			if change.metric == "Life" then lostLife = true end
			if change.metric == "FireResist" then lostResist = true end
		end
		for _, change in ipairs(package.lostCurrentStats) do
			if change.metric == "Life" then
				assert.is_true(close(change.before, before.Life))
				assert.is_true(close(change.after, package.metrics.Life))
			end
		end
		for _, change in ipairs(package.gainedStats) do
			if change.metric == "Str" then gainedStr = true end
		end
		assert.is_true(lostResist, "replacing the current ring should report lost resistance")
		assert.is_true(gainedStr, "the replacement's Strength should be reported as gained")
		assert.is_true(#package.lostStats > 0)
		assert.is_true(#package.statChanges >= 3)

		local replay = Analysis.Replay(build, package.replay)
		assert.is_true(replay.replayable)
		assert.are.equal(package.legality.status, replay.legality.status)
		assert.are.equal(package.requirements.status, replay.requirements.status)
		assert.are.equal(package.cost, replay.cost)
		assert.are.equal(package.costKnown, replay.costKnown)
		assert.are.equal(package.withinBudget, replay.withinBudget)
		assert.are.equal(package.affordability, replay.affordability)
		assert.are.equal(#package.lostStats, #replay.lostStats)
		assert.are.equal(#package.gainedStats, #replay.gainedStats)
		for stat, value in pairs(package.metrics) do
			assert.is_true(close(value, replay.metrics[stat]), "replay metric mismatch for " .. stat)
		end
		assert.are.equal(#package.engineOperations, #replay.engineOperations)
		assert.is_true(close(before.Life, summary().Life))

		local illegalLevel = Analysis.Search(build, {
			candidates = { items = { {
				raw = "Rarity: RARE\nIllegal Ring\nRuby Ring\nItem Level: 56\nImplicits: 0\n+135 to maximum Mana",
				slot = "Ring 1", cost = 1, currency = "exalted", key = "illegalLevel",
			} } },
			objectives = { "Life" },
			maxEvaluations = 5,
		})
		local illegalPackage
		for _, entry in ipairs(illegalLevel.packages) do
			if #entry.operations == 1 and entry.operations[1].id == "illegalLevel" then illegalPackage = entry end
		end
		assert.is_truthy(illegalPackage)
		assert.are.equal("invalid", illegalPackage.legality.status)
		assert.is_true(table.concat(illegalPackage.legality.issues, "; "):find("requires item level", 1, true) ~= nil)
		local illegalReplay = Analysis.Replay(build, illegalPackage.replay)
		assert.are.equal("invalid", illegalReplay.legality.status)

		local wrongSlot = Analysis.Search(build, {
			candidates = { items = { { raw = RING_A, slot = "Helmet", cost = 0, currency = "exalted", key = "wrongSlot" } } },
			objectives = { "Life" },
			maxEvaluations = 5,
		})
		local wrongSlotPackage
		for _, entry in ipairs(wrongSlot.packages) do
			if #entry.operations == 1 and entry.operations[1].id == "wrongSlot" then wrongSlotPackage = entry end
		end
		assert.is_truthy(wrongSlotPackage)
		assert.are.equal("invalid", wrongSlotPackage.legality.status)
		assert.is_true(table.concat(wrongSlotPackage.legality.issues, "; "):find("can't go in slot", 1, true) ~= nil)

		local duplicateRaw = table.concat({
			"Rarity: RARE",
			"Duplicate Ring",
			"Ruby Ring",
			"Item Level: 80",
			"Crafted: true",
			"Prefix: {range:0.5}IncreasedLife1",
			"Prefix: {range:0.5}IncreasedLife2",
			"Implicits: 0",
		}, "\n")
		local duplicate = Analysis.Search(build, {
			candidates = { items = { { raw = duplicateRaw, slot = "Ring 1", cost = 0, currency = "exalted", key = "duplicate" } } },
			objectives = { "Life" },
			maxEvaluations = 5,
		})
		local duplicatePackage
		for _, entry in ipairs(duplicate.packages) do
			if #entry.operations == 1 and entry.operations[1].id == "duplicate" then duplicatePackage = entry end
		end
		assert.is_truthy(duplicatePackage)
		assert.are.equal("invalid", duplicatePackage.legality.status)
		assert.is_true(table.concat(duplicatePackage.legality.issues, "; "):find("appears 2 times", 1, true) ~= nil)

		local heavyMace = Analysis.Search(build, {
			candidates = { items = { {
				raw = "Rarity: RARE\nTest Mace\nWarpick\nItem Level: 80\nImplicits: 0",
				slot = "Weapon 1", cost = 0, currency = "exalted", key = "heavyMace",
			} } },
			objectives = { "Life" },
			maxEvaluations = 5,
		})
		local macePackage
		for _, entry in ipairs(heavyMace.packages) do
			if #entry.operations == 1 and entry.operations[1].id == "heavyMace" then macePackage = entry end
		end
		assert.is_truthy(macePackage)
		assert.are.equal("invalid", macePackage.requirements.status)
		assert.is_true(table.concat(macePackage.requirements.issues, "; "):find("Strength", 1, true) ~= nil)
		assert.are.equal("invalid", Analysis.Replay(build, macePackage.replay).requirements.status)

		local uncertainRaw = table.concat({
			"Rarity: RARE",
			"Mystery Ring",
			"Gold Ring",
			"Implicits: 0",
			"+50 to maximum Life",
			"Grants the wearer a small pony",
		}, "\n")
		local uncertain = Analysis.Search(build, {
			candidates = { items = { { raw = uncertainRaw, slot = "Ring 1", cost = 0, currency = "exalted", key = "uncertain" } } },
			objectives = { "Life" },
			maxEvaluations = 5,
		})
		local uncertainPackage
		for _, entry in ipairs(uncertain.packages) do
			if #entry.operations == 1 and entry.operations[1].id == "uncertain" then uncertainPackage = entry end
		end
		assert.is_truthy(uncertainPackage)
		assert.are.equal("uncertain", uncertainPackage.legality.status)
		assert.is_true(#uncertainPackage.legality.missingEvidence > 0)
		assert.is_false(uncertainPackage.legality.invalid)
		assert.are.equal("uncertain", Analysis.Replay(build, uncertainPackage.replay).legality.status)
	end)

	it("normalizes listing, owned and crafting-output inputs with honest costs and conversions", function()
		local Crafting = LoadModule("Ext/Engine/Crafting")
		local Market = LoadModule("Ext/Engine/Market")
		local listingRaw = table.concat({
			"Rarity: RARE",
			"Listing Ring",
			"Gold Ring",
			"Item Level: 80",
			"Implicits: 0",
			"+150 to maximum Life",
			"+30% to Fire Resistance",
		}, "\n")
		local listingRow = {
			id = "listing1",
			raw = listingRaw,
			price = { amount = 2, currency = "divine", known = true },
			priceKnown = true,
			amount = 2,
			currency = "divine",
			availability = { account = "seller", indexed = "2026-12-22T10:00:00Z" },
			listingLink = "https://example.invalid/listing1",
		}
		local listed = Analysis.Search(build, {
			candidates = { items = { listingRow } },
			objectives = { "Life" },
			budget = { amount = 25, currency = "exalted" },
			currencyRates = { { from = "divine", to = "exalted", rate = 10, source = "observed-fixture" } },
			maxEvaluations = 5,
		})
		local listedPackage
		for _, entry in ipairs(listed.packages) do
			if #entry.operations == 1 and entry.operations[1].id == "listing1" then listedPackage = entry end
		end
		assert.is_truthy(listedPackage)
		assert.is_true(listedPackage.costKnown)
		assert.are.equal(20, listedPackage.cost)
		assert.is_true(listedPackage.withinBudget)
		assert.are.equal("within", listedPackage.affordability)
		assert.are.equal(2, listedPackage.costByCurrency.divine)
		assert.is_true(#listedPackage.conversions > 0)
		local listedOp = listedPackage.operations[1]
		assert.are.equal("listing", listedOp.source)
		assert.are.equal("listing", listedOp.inputKind)
		assert.are.equal("divine", listedOp.currency)
		assert.are.equal("seller", listedOp.availability.account)
		assert.are.equal("https://example.invalid/listing1", listedOp.listingLink)
		assert.are.equal(listingRaw, listedOp.raw)
		local listedReplay = Analysis.Replay(build, listedPackage.replay)
		assert.are.equal(listedPackage.cost, listedReplay.cost)
		assert.are.equal(listedPackage.withinBudget, listedReplay.withinBudget)
		assert.are.equal(listedPackage.affordability, listedReplay.affordability)
		assert.are.equal("listing", listedReplay.operations[1].source)

		local unknownListing = Analysis.Search(build, {
			candidates = { items = { {
				id = "unknownListing", raw = listingRaw, priceKnown = false, unpriced = true,
				availability = { account = "other" },
			} } },
			objectives = { "Life" },
			budget = { amount = 25, currency = "exalted" },
			maxEvaluations = 5,
		})
		local unknownPackage
		for _, entry in ipairs(unknownListing.packages) do
			if #entry.operations == 1 and entry.operations[1].id == "unknownListing" then unknownPackage = entry end
		end
		assert.is_truthy(unknownPackage)
		assert.is_false(unknownPackage.costKnown)
		assert.is_nil(unknownPackage.cost)
		assert.is_nil(unknownPackage.withinBudget)
		assert.are.equal("unknown", unknownPackage.affordability)
		assert.is_false(unknownPackage.affordabilityKnown)
		assert.is_true(unknownPackage.conditional)
		assert.is_true(unknownPackage.costUnknown)
		assert.is_false(unknownPackage.operations[1].priceKnown)
		assert.is_false(unknownPackage.operations[1].costKnown)
		assert.are.equal("unknown", Analysis.Replay(build, unknownPackage.replay).affordability)

		local incompatible = Analysis.Search(build, {
			candidates = { items = { {
				id = "divineListing", raw = listingRaw,
				price = { amount = 2, currency = "divine", known = true }, priceKnown = true,
			} } },
			objectives = { "Life" },
			budget = { amount = 25, currency = "exalted" },
			maxEvaluations = 5,
		})
		local incompatiblePackage
		for _, entry in ipairs(incompatible.packages) do
			if #entry.operations == 1 and entry.operations[1].id == "divineListing" then incompatiblePackage = entry end
		end
		assert.is_truthy(incompatiblePackage)
		assert.is_true(incompatiblePackage.costKnown)
		assert.is_false(incompatiblePackage.budgetComparable)
		assert.is_nil(incompatiblePackage.cost)
		assert.is_nil(incompatiblePackage.withinBudget)
		assert.are.equal("unknown", incompatiblePackage.affordability)
		assert.are.equal(2, incompatiblePackage.costByCurrency.divine)
		assert.is_true(incompatiblePackage.conditional)
		local incompatibleReplay = Analysis.Replay(build, incompatiblePackage.replay)
		assert.is_false(incompatibleReplay.budgetComparable)
		assert.is_nil(incompatibleReplay.withinBudget)

		local owned = Market.Owned(build, { })
		local ownedRow
		for _, row in ipairs(owned.items) do
			if row.raw and row.source == "build" then ownedRow = row break end
		end
		assert.is_truthy(ownedRow)
		local ownedSearch = Analysis.Search(build, {
			candidates = { items = { ownedRow } },
			objectives = { "Life" },
			budget = { amount = 0, currency = "exalted" },
			maxEvaluations = 5,
		})
		local ownedPackage
		for _, entry in ipairs(ownedSearch.packages) do
			if #entry.operations == 1 then ownedPackage = entry end
		end
		assert.is_truthy(ownedPackage)
		assert.are.equal("build", ownedPackage.operations[1].source)
		assert.are.equal("owned", ownedPackage.operations[1].inputKind)
		assert.is_true(ownedPackage.operations[1].availability.owned)
		assert.is_false(ownedPackage.costKnown)
		local ownedFree = Analysis.Search(build, {
			candidates = { items = { {
				raw = RING_A, slot = "Ring 1", source = "build", location = "Ring 1",
				equipped = true, spare = false, cost = 0, currency = "exalted", key = "ownedFree",
			} } },
			objectives = { "Life" },
			budget = { amount = 0, currency = "exalted" },
			maxEvaluations = 5,
		})
		local freePackage
		for _, entry in ipairs(ownedFree.packages) do
			if #entry.operations == 1 and entry.operations[1].id == "ownedFree" then freePackage = entry end
		end
		assert.is_truthy(freePackage)
		assert.is_true(freePackage.costKnown)
		assert.are.equal(0, freePackage.cost)
		assert.is_true(freePackage.withinBudget)
		assert.is_true(freePackage.operations[1].availability.owned)

		local hybridRaw = table.concat({
			"Rarity: RARE",
			"Test Plate",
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
		local plan = Crafting.Plan(build, {
			raw = hybridRaw,
			plan = { { action = "quality", cost = { amount = 3, currency = "exalted" } } },
		})
		assert.is_true(#plan.outcomes > 0)
		local planned = Analysis.Search(build, {
			candidates = { crafting = plan },
			objectives = { "Life" },
			budget = { amount = 5, currency = "exalted" },
			maxEvaluations = 5,
		})
		local plannedPackage
		for _, entry in ipairs(planned.packages) do
			if #entry.operations == 1 and entry.operations[1].kind == "crafting" then plannedPackage = entry end
		end
		assert.is_truthy(plannedPackage)
		assert.are.equal(3, plannedPackage.cost)
		assert.is_true(plannedPackage.costKnown)
		assert.is_true(plannedPackage.withinBudget)
		assert.are.equal("crafting", plannedPackage.operations[1].source)
		assert.are.equal(plan.outcomes[1].properties.raw, plannedPackage.operations[1].raw)
		assert.is_true(plannedPackage.operations[1].conditional)
		local plannedReplay = Analysis.Replay(build, plannedPackage.replay)
		assert.are.equal(plannedPackage.cost, plannedReplay.cost)
		assert.is_true(plannedReplay.withinBudget)

		local sim = Crafting.Simulate(build, {
			raw = hybridRaw,
			action = { id = "quality", cost = { amount = 2, currency = "exalted" } },
		})
		local simulated = Analysis.Search(build, {
			candidates = { items = { sim } },
			objectives = { "Life" },
			budget = { amount = 5, currency = "exalted" },
			maxEvaluations = 5,
		})
		local simulatedPackage
		for _, entry in ipairs(simulated.packages) do
			if #entry.operations == 1 then simulatedPackage = entry end
		end
		assert.is_truthy(simulatedPackage)
		assert.are.equal("crafting", simulatedPackage.operations[1].source)
		assert.are.equal(2, simulatedPackage.operations[1].cost)
		assert.is_true(simulatedPackage.withinBudget)
	end)

	it("returns engine operations matching the apply allowlist and replays them", function()
		local allocatedId, unallocated = findPassiveNodes()
		assert.is_number(allocatedId)
		local mainGroup = build.mainSocketGroup or 1
		local groupObj = build.skillsTab.socketGroupList[mainGroup]
		assert.is_truthy(groupObj and groupObj.gemList and groupObj.gemList[1])
		local gemId = groupObj.gemList[1].gemData.id
		local ringRaw = table.concat({
			"Rarity: RARE",
			"Engine Op Ring",
			"Gold Ring",
			"Item Level: 80",
			"Implicits: 0",
			"+150 to maximum Life",
			"+30% to Fire Resistance",
		}, "\n")
		local result = Analysis.Search(build, {
			candidates = {
				items = { { raw = ringRaw, slot = "Ring 1", cost = 5, currency = "exalted", key = "replacement" } },
				settings = { { var = "buffOnslaught", value = true, cost = 2, currency = "exalted", key = "repair" } },
				nodes = { { id = unallocated[1], cost = 0, key = "nodeRepair" } },
				gems = { { group = mainGroup, slot = 1, gemId = gemId, level = 20, cost = 1, currency = "exalted", key = "gemRepair" } },
			},
			objectives = { "Life", "CombinedDPS" },
			budget = { amount = 20, currency = "exalted" },
			maxOperations = 4,
			maxEvaluations = 30,
		})
		local package
		for _, entry in ipairs(result.packages) do
			if #entry.operations == 4 then package = entry break end
		end
		assert.is_truthy(package, "expected a four-operation package")
		assert.is_truthy(package.engineOperations)
		assert.is_true(#package.engineOperations >= 4)
		local byCmd = { }
		for _, command in ipairs(package.engineOperations) do
			byCmd[command.cmd] = byCmd[command.cmd] or { }
			table.insert(byCmd[command.cmd], command)
		end
		assert.is_truthy(byCmd["items.equip"])
		assert.are.equal(ringRaw, byCmd["items.equip"][1].raw)
		assert.are.equal("Ring 1", byCmd["items.equip"][1].slot)
		assert.are.equal(5, byCmd["items.equip"][1].cost)
		assert.are.equal("exalted", byCmd["items.equip"][1].currency)
		assert.is_truthy(byCmd["config.set"])
		assert.are.equal("buffOnslaught", byCmd["config.set"][1].var)
		assert.is_true(byCmd["config.set"][1].value)
		assert.are.equal(2, byCmd["config.set"][1].cost)
		assert.is_truthy(byCmd["tree.alloc"])
		assert.are.equal(unallocated[1], byCmd["tree.alloc"][1].id)
		assert.is_truthy(byCmd["skills.setGem"])
		assert.are.equal(gemId, byCmd["skills.setGem"][1].gemId)
		assert.are.equal(mainGroup, byCmd["skills.setGem"][1].group)
		assert.are.equal(1, byCmd["skills.setGem"][1].slot)
		assert.are.equal(20, byCmd["skills.setGem"][1].level)
		assert.are.equal(1, byCmd["skills.setGem"][1].cost)
		local allowed = {
			["items.equip"] = true, ["config.set"] = true, ["tree.alloc"] = true,
			["tree.dealloc"] = true, ["skills.setGem"] = true, ["skills.gem"] = true,
		}
		for _, command in ipairs(package.engineOperations) do
			assert.is_true(allowed[command.cmd], "unexpected engine command " .. tostring(command.cmd))
		end
		local replay = Analysis.Replay(build, {
			engineOperations = package.engineOperations,
			objectives = package.replay.objectives,
			budget = { amount = package.replay.budget, currency = package.replay.budgetCurrency },
			currencyRates = package.replay.currencyRates,
			constraints = package.replay.constraints,
		})
		assert.is_true(replay.replayable)
		assert.are.equal(package.cost, replay.cost)
		assert.are.equal(package.withinBudget, replay.withinBudget)
		assert.are.equal(package.legality.status, replay.legality.status)
		assert.are.equal(package.requirements.status, replay.requirements.status)
		for stat, value in pairs(package.metrics) do
			assert.is_true(close(value, replay.metrics[stat]), "engine replay metric mismatch for " .. stat)
		end
		assert.is_true(#replay.engineOperations >= 4)
		local replayCmds = { }
		for _, command in ipairs(replay.engineOperations) do replayCmds[command.cmd] = true end
		assert.is_true(replayCmds["items.equip"] and replayCmds["config.set"] and replayCmds["tree.alloc"] and replayCmds["skills.setGem"])
	end)


	it("models poise decay after the delay and tracks multiple enemy targets independently", function()
		ok({ cmd = "items.equip", raw = "Rarity: RARE\nConditional Ring\nGold Ring\nImplicits: 0\n40% more Damage against Heavy Stunned Enemies", slot = "Ring 1" })
		local decay = Analysis.Encounter(build, {
			duration = 2,
			settings = { config = { enemyLevel = 1 } },
			poiseDecayDelay = 0.2,
			poiseDecayRate = 100,
			actions = {
				{ skill = 1, at = 0, duration = 0.05, occupancy = 0.1, hits = 1, name = "partial1" },
				{ skill = 1, at = 1, duration = 0.05, occupancy = 0.1, hits = 1, name = "partial2" },
			},
		})
		assert.is_true(decay.timelineValidation.executable)
		assert.are.equal(0, #decay.heavyStun.events)
		assert.are.equal(0.2, decay.heavyStun.decayDelaySeconds)
		assert.are.equal(100, decay.heavyStun.decayRatePerSecond)
		local byName = { }
		for _, row in ipairs(decay.executableActions) do byName[row.name] = row end
		local perHit = byName.partial1.states.normal.heavyStunBuildupAvg
		local last = decay.executableTimeline[#decay.executableTimeline]
		assert.is_true(perHit > 0)
		assert.is_true(last.heavyStunBuildup < perHit * 1.5,
			"buildup decayed before the second hit instead of accumulating both hits")

		local multi = Analysis.Encounter(build, {
			duration = 2,
			enemies = {
				{ id = "rare", rarity = "rare", enemyStunDuration = 0.4 },
				{ id = "normal", rarity = "normal", enemyStunDuration = 0.2 },
			},
			actions = {
				{ skill = 1, at = 0, duration = 0.1, occupancy = 0.1, heavyStun = true, target = "rare", name = "hitRare" },
				{ skill = 1, at = 0.5, duration = 0.1, occupancy = 0.1, heavyStun = true, target = "normal", name = "hitNormal" },
			},
		})
		assert.is_true(multi.timelineValidation.executable)
		assert.are.equal(2, #multi.heavyStun.targets)
		assert.are.equal(2, #multi.heavyStun.events)
		local eventTargets = { }
		for _, event in ipairs(multi.heavyStun.events) do
			eventTargets[event.target] = event
		end
		assert.is_true(eventTargets.rare ~= nil and eventTargets.normal ~= nil)
		assert.are.equal(0.4, eventTargets.rare.duration)
		assert.are.equal(0.2, eventTargets.normal.duration)
		local rows = { }
		for _, row in ipairs(multi.executableActions) do rows[row.name] = row end
		assert.are.equal("rare", rows.hitRare.target)
		assert.are.equal("normal", rows.hitNormal.target)
		assert.is_true(rows.hitRare.heavyStunEvents == 1)
	end)

	it("mitigates typed incoming hits through PoB defences and leaves untyped hits unmitigated", function()
		ok({ cmd = "items.equip", raw = "Rarity: RARE\nArmour Test\nFur Plate\nImplicits: 0\n500% increased Armour\n+100 to maximum Life", slot = "Body Armour" })
		local unmitigated = Analysis.Encounter(build, {
			duration = 2,
			incomingHits = { { at = 0.5, amount = 1000 } },
			actions = { { skill = 1, at = 0, duration = 0.1, occupancy = 0.1 } },
		})
		local mitigated = Analysis.Encounter(build, {
			duration = 2,
			incomingHits = { { at = 0.5, amount = 1000, type = "physical" } },
			actions = { { skill = 1, at = 0, duration = 0.1, occupancy = 0.1 } },
		})
		local function minLife(result)
			local min = math.huge
			for _, point in ipairs(result.executableTimeline) do
				if point.resources.life < min then min = point.resources.life end
			end
			return min
		end
		assert.is_true(minLife(mitigated) > minLife(unmitigated),
			"PoB physical mitigation should reduce life lost compared with an untyped hit")
		assert.is_truthy(table.concat(mitigated.assumptions, " "):find("CalcDefence.takenHitFromDamage", 1, true))
		assert.is_truthy(table.concat(mitigated.assumptions, " "):find("1 mitigated", 1, true))
		assert.is_truthy(table.concat(unmitigated.assumptions, " "):find("1 deducted unmitigated", 1, true))
		assert.are.equal(1, #mitigated.incomingHits)
		local hit = mitigated.incomingHits[1]
		assert.are.equal(1000, hit.rawAmount)
		assert.is_true(hit.mitigated)
		assert.is_table(hit.rollChances)
		assert.is_false(hit.rollChances.sampled)
		assert.is_false(hit.rollChances.applied)
		assert.is_table(hit.rollChances.chances)
		assert.is_number(hit.rollChances.chances.EvadeChance)
		local assumptionText = table.concat(mitigated.assumptions, " ")
		assert.is_truthy(assumptionText:find("rollChances", 1, true))
		assert.is_truthy(assumptionText:find("not sampled", 1, true))
	end)

	it("rejects overlapping sustained action windows and charges discrete single-cast costs upfront", function()
		local overlapping = Analysis.Encounter(build, {
			duration = 4,
			actions = {
				{ skill = 1, at = 0, duration = 2, occupancy = 0.2, name = "first" },
				{ skill = 1, at = 0.5, duration = 2, occupancy = 0.2, name = "second" },
			},
		})
		assert.is_false(overlapping.timelineValidation.executable)
		local sawOverlap = false
		for _, violation in ipairs(overlapping.violations) do
			if violation.kind == "action_overlap" then sawOverlap = true end
		end
		assert.is_true(sawOverlap)
		local overlapRows = { }
		for _, row in ipairs(overlapping.executableActions) do overlapRows[row.name] = row end
		assert.are.equal("executed", overlapRows.first.status)
		assert.are.equal("failed", overlapRows.second.status)
		assert.are.equal("action_overlap", overlapRows.second.failure)
		assert.is_true(overlapping.totals.damage > overlapping.executableTotals.damage,
			"approximate totals include the overlapping window while executable totals exclude it")

		local probe = Analysis.Encounter(build, {
			duration = 1,
			actions = { { skill = 1, at = 0, duration = 0.1, occupancy = 0.1, hits = 1 } },
		})
		local cost = probe.executableActions[1].states.normal.manaCost
		assert.is_true(cost > 0, "fixture skill should have a mana cost")
		local mana = Analysis.Encounter(build, {
			duration = 6,
			resources = { mana = cost * 1.5 },
			actions = {
				{ skill = 1, at = 0, duration = 5, occupancy = 0.1, hits = 1, name = "cast1", allowOverlap = true },
				{ skill = 1, at = 1, duration = 1, occupancy = 0.1, hits = 1, name = "cast2", allowOverlap = true },
			},
		})
		local manaRows = { }
		for _, row in ipairs(mana.executableActions) do manaRows[row.name] = row end
		assert.are.equal("executed", manaRows.cast1.status)
		assert.are.equal("failed", manaRows.cast2.status)
		assert.are.equal("insufficient_mana", manaRows.cast2.failure)
		assert.is_true(mana.executableTotals.manaSpent >= cost)
		assert.is_true(mana.executableTotals.manaSpent < cost * 2)
	end)

	it("keeps explicit hit damage independent of cooldown and honors stored charges", function()
		local plain = Analysis.Encounter(build, {
			duration = 1,
			actions = { { skill = 1, at = 0, duration = 1, occupancy = 0.1, hits = 2, name = "hits" } },
		})
		local withCooldown = Analysis.Encounter(build, {
			duration = 1,
			actions = { { skill = 1, at = 0, duration = 1, occupancy = 0.1, hits = 2, cooldown = 2, name = "hits" } },
		})
		assert.is_true(plain.timelineValidation.validated)
		assert.is_true(withCooldown.timelineValidation.validated)
		assert.is_true(plain.executableTotals.damage > 0)
		assert.is_true(close(plain.executableTotals.damage, withCooldown.executableTotals.damage))

		local charged = Analysis.Encounter(build, {
			duration = 1,
			actions = {
				{ skill = 1, at = 0, duration = 0.1, occupancy = 0.05, hits = 1, cooldown = 2, storedUses = 2, name = "first" },
				{ skill = 1, at = 0.2, duration = 0.1, occupancy = 0.05, hits = 1, cooldown = 2, storedUses = 2, name = "second" },
			},
		})
		assert.is_true(charged.timelineValidation.executable)
		assert.is_true(charged.timelineValidation.cooldownsValid)
		assert.is_true(charged.timelineValidation.validated)
		assert.are.equal(0, #charged.failedActions)
		local rows = { }
		for _, row in ipairs(charged.executableActions) do rows[row.name] = row end
		assert.are.equal("executed", rows.first.status)
		assert.are.equal("executed", rows.second.status)

		local multiUse = Analysis.Encounter(build, {
			duration = 1,
			actions = {
				{ skill = 1, at = 0, duration = 0.5, occupancy = 0.05, uses = 2, cooldown = 2, storedUses = 2, name = "two" },
			},
		})
		assert.is_true(multiUse.timelineValidation.executable)
		assert.is_true(multiUse.timelineValidation.cooldownsValid)
		assert.is_true(multiUse.timelineValidation.validated)
		assert.are.equal(0, #multiUse.failedActions)
	end)

	it("enforces all/average/any per-state constraints in analysis search and replay", function()
		ok({ cmd = "uptime.set", uptimes = { { var = "conditionFullLife", percent = 50 } } })
		local raw = "Rarity: RARE\nState Upgrade\nGold Ring\nImplicits: 0\n+1000 to maximum Life while on Full Life"
		local function search(aggregation)
			return Analysis.Search(build, {
				candidates = { items = { { raw = raw, slot = "Ring 1", cost = 5, key = "stateUpgrade" } } },
				objectives = { "Life" },
				constraints = { minLife = 1500 },
				constraintAggregation = aggregation,
				maxEvaluations = 5,
				maxOperations = 1,
			})
		end
		local function candidatePackage(result)
			for _, entry in ipairs(result.packages) do
				if #entry.operations > 0 then return entry end
			end
		end
		local all = search("all")
		assert.are.equal("all", all.constraintAggregation)
		assert.is_table(all.stateConstraints)
		local pkg = candidatePackage(all)
		assert.is_truthy(pkg)
		assert.is_false(pkg.constraintSatisfied)
		assert.are.equal("all", pkg.constraintAggregation)
		assert.are.equal(2, #pkg.stateConstraints)
		local lives = { }
		for _, state in ipairs(pkg.stateConstraints) do
			lives[state.index] = state.values.Life
		end
		assert.is_true(math.max(lives[1], lives[2]) > 2000)
		assert.is_true(math.min(lives[1], lives[2]) < 1500)
		assert.is_true(table.concat(pkg.constraintReasons, " "):find("state ", 1, true) ~= nil)
		assert.is_true(table.concat(pkg.constraintReasons, " "):find("life falls below 1500", 1, true) ~= nil)
		local replay = Analysis.Replay(build, pkg.replay)
		assert.is_false(replay.constraintSatisfied)
		assert.are.equal("all", replay.constraintAggregation)
		assert.are.equal(2, #replay.stateConstraints)
		local average = search("average")
		assert.are.equal("average", average.constraintAggregation)
		local averagePackage = candidatePackage(average)
		assert.is_true(averagePackage.constraintSatisfied)
		assert.is_true(averagePackage.stateConstraints[2].pass == false)
		local any = search("any")
		assert.are.equal("any", any.constraintAggregation)
		assert.is_true(candidatePackage(any).constraintSatisfied)
		local bogus = request({
			cmd = "analysis.search",
			candidates = { items = { { raw = raw, slot = "Ring 1", key = "stateUpgrade" } } },
			objectives = { "Life" },
			constraints = { minLife = 1500 },
			constraintAggregation = "sometimes",
		})
		assert.is_false(bogus.ok)
		assert.is_truthy(tostring(bogus.error):find("constraintAggregation", 1, true))
	end)
end)
