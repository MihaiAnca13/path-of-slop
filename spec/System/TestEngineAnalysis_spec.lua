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

end)
