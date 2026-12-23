-- Fork feature: Ext/Engine/Crafting. Structured item inspection, supported crafting simulation, plans, state graph
-- and observation reconciliation. The existing craft.help command stays compatible.
describe("Engine crafting model", function()
	local dkjson = require("dkjson")
	local Engine
	local Crafting
	local Craft
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"

	local HYBRID_RAW = table.concat({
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

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(tbl)
		local answer = request(tbl)
		assert.is_true(answer.ok, answer.error)
		return answer
	end

	local function rawItem(raw)
		local item = new("Item"):Item(raw)
		assert.is_truthy(item.base)
		return item
	end

	local function findAction(actions, id)
		for _, action in ipairs(actions) do
			if action.id == id then return action end
		end
	end

	local function copyMod(mod)
		local copy = { }
		for key, value in pairs(mod) do
			if type(value) == "table" then
				local inner = { }
				for k, v in pairs(value) do inner[k] = v end
				copy[key] = inner
			else
				copy[key] = value
			end
		end
		return copy
	end

	local function weightedPrefixItem(weightA, weightB)
		local item = rawItem("Rarity: RARE\nTest Plate\nFur Plate\nItem Level: 80\nQuality: 0\n--------")
		local ids, seenGroups = { }, { }
		for modId, mod in pairs(item.affixes) do
			if mod.type == "Prefix" and (tonumber(mod.level) or 0) <= 80
				and item:GetModSpawnWeight(mod) > 0
				and not tostring(modId):find("Essence", 1, true)
				and not tostring(modId):find("PerFrenzy", 1, true) then
				local lineCount = 0
				for _, line in ipairs(mod) do
					if type(line) == "string" then lineCount = lineCount + 1 end
				end
				if lineCount == 1 and not seenGroups[mod.group] then
					table.insert(ids, modId)
				end
			end
		end
		table.sort(ids)
		local chosen = { }
		for _, modId in ipairs(ids) do
			local mod = item.affixes[modId]
			if not seenGroups[mod.group] then
				seenGroups[mod.group] = true
				table.insert(chosen, { id = modId, mod = mod })
				if #chosen == 2 then break end
			end
		end
		assert.are.equal(2, #chosen)
		local modA = copyMod(chosen[1].mod)
		modA.weightKey = { "default" }
		modA.weightVal = { weightA }
		local modB = copyMod(chosen[2].mod)
		modB.weightKey = { "default" }
		modB.weightVal = { weightB }
		item.affixes = {
			[chosen[1].id] = modA,
			[chosen[2].id] = modB,
		}
		return item, chosen[1].id, modA.group, chosen[2].id, modB.group
	end

	local function assertNoProbabilityFields(value, path)
		path = path or "quote"
		if type(value) ~= "table" then return end
		for key, entry in pairs(value) do
			if type(key) == "string" then
				local lower = key:lower()
				assert.is_nil(lower:find("probab", 1, true), path .. "." .. key .. " must not expose probabilities")
				assert.is_nil(lower:find("expected", 1, true), path .. "." .. key .. " must not expose expected estimates")
				assert.is_nil(lower:find("percentile", 1, true), path .. "." .. key .. " must not expose percentiles")
				assert.is_nil(lower:find("spend", 1, true), path .. "." .. key .. " must not expose spend distributions")
				assert.is_nil(lower:find("eventual", 1, true), path .. "." .. key .. " must not expose eventual-success estimates")
				assert.is_true(lower ~= "success", path .. "." .. key .. " must not expose success fields")
			end
			assertNoProbabilityFields(entry, path .. "." .. tostring(key))
		end
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		Crafting = LoadModule("Ext/Engine/Crafting")
		Craft = LoadModule("Ext/Engine/Craft")
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
	end)

	it("counts hybrid modifiers as one affix and separates prefixes and suffixes", function()
		local result = Crafting.Inspect(build, { raw = HYBRID_RAW })
		assert.are.equal(2, #result.item.affixes)
		local hybrid
		for _, affix in ipairs(result.item.affixes) do
			if affix.modId == "LocalIncreasedArmourAndLife2" then
				hybrid = affix
			end
		end
		assert.is_truthy(hybrid, "the two-line hybrid prefix is identified as one affix")
		assert.are.equal("Prefix", hybrid.side)
		assert.are.equal(2, #hybrid.lines)
		assert.are.equal(2, #hybrid.rollRanges)
		assert.are.equal(1, result.item.occupied.prefixes)
		assert.are.equal(1, result.item.occupied.suffixes)
		assert.are.equal(3, result.item.capacity.prefixes)
		assert.are.equal(3, result.item.capacity.suffixes)
		assert.are.equal(3, result.item.modifierLines)
		assert.are.equal(80, result.item.itemLevel)
		assert.is_true(result.status.pobCalculable)
		assert.is_true(result.status.structurallyValid, "ambiguous cover is uncertainty, not proven illegality")
		assert.is_true(result.status.uncertain)
		assert.is_false(result.status.provenInvalid)
		assert.is_false(result.status.structurallyVerified)
		assert.is_nil(result.status.reachable)
		assert.is_false(result.status.reachability.known)
		assert.is_true(result.item.ambiguousOccupancy)
		assert.is_table(result.item.occupancyPossibilities)
		local coverAmbiguity
		for _, match in ipairs(result.item.ambiguousMatches) do
			if match.kind == "cover" then coverAmbiguity = match end
		end
		assert.is_truthy(coverAmbiguity)
		assert.is_true(#coverAmbiguity.hypotheses >= 2)
		local hybridInHypotheses = false
		for _, hypothesis in ipairs(coverAmbiguity.hypotheses) do
			for _, affix in ipairs(hypothesis.affixes or {}) do
				if affix.modId == "LocalIncreasedArmourAndLife2" then hybridInHypotheses = true end
			end
		end
		assert.is_true(hybridInHypotheses)
	end)

	it("checks mod.level against item level instead of character requirement", function()
		local ringRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 56",
			"--------",
			"+15 to Strength",
		}, "\n")
		local inspected = Crafting.Inspect(build, { raw = ringRaw })
		assert.is_true(inspected.status.reachable)
		local sim = Crafting.Simulate(build, {
			raw = ringRaw,
			action = { id = "add_affix", side = "Prefix" },
			maxOutcomes = 1,
		})
		assert.are.equal(0, #sim.unsupported)
		assert.are.equal("enumeration", sim.method)
		assert.is_true(#sim.outcomes > 0)
		local top = sim.outcomes[1]
		assert.is_true(top.level <= 56, "no level-65 affix is offered on item level 56")
		assert.are_not.equal("IncreasedMana10", top.modId)

		local illegalRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 56",
			"--------",
			"+135 to maximum Mana",
		}, "\n")
		local illegal = Crafting.Inspect(build, { raw = illegalRaw })
		assert.is_false(illegal.status.reachable)
		local reasons = table.concat(illegal.status.reasons.reachable, "; ")
		assert.matches("requires item level 65", reasons)
	end)

	it("returns ambiguous matches and missing information explicitly", function()
		local item = rawItem("Rarity: RARE\nTest Ring\nRuby Ring\nItem Level: 80\n--------\n+15 to Strength")
		item.affixes = {
			TestA = { type = "Prefix", affix = "A", "+(10-20) to Strength", statOrder = { 1 }, level = 1, group = "G1", weightKey = { "default" }, weightVal = { 1 } },
			TestB = { type = "Prefix", affix = "B", "+(10-20) to Strength", statOrder = { 2 }, level = 2, group = "G2", weightKey = { "default" }, weightVal = { 1 } },
		}
		local ambiguous = Crafting.Inspect(build, { item = item })
		assert.are.equal(1, #ambiguous.item.ambiguousMatches)
		assert.is_true(ambiguous.item.affixes[1].ambiguous)
		assert.are.equal(2, #ambiguous.item.ambiguousMatches[1].candidates)
		assert.is_true(ambiguous.status.structurallyValid)
		assert.is_true(ambiguous.status.uncertain)
		assert.is_false(ambiguous.status.provenInvalid)
		assert.is_false(ambiguous.status.structurallyVerified)
		assert.is_nil(ambiguous.status.reachable)
		assert.is_false(ambiguous.status.reachability.known)

		local missingRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"--------",
			"+15 to Strength",
			"Grants the wearer a small pony",
		}, "\n")
		local missing = Crafting.Inspect(build, { raw = missingRaw })
		assert.is_true(#missing.item.unreadLines >= 1)
		assert.is_true(missing.status.structurallyValid)
		assert.is_true(missing.status.uncertain)
		assert.is_false(missing.status.provenInvalid)
		assert.is_nil(missing.status.reachable)
		assert.is_false(missing.status.reachability.known)
		assert.is_true(#missing.warnings >= 2)
		local warningText = table.concat(missing.warnings, "; ")
		assert.matches("item level is missing", warningText)
	end)

	it("does not offer modifiers whose group is already on the item", function()
		local item = rawItem("Rarity: RARE\nTest Ring\nRuby Ring\nItem Level: 80\n--------\n+15 to Strength")
		item.affixes = {
			TestA = { type = "Prefix", affix = "A", "+(10-20) to Strength", statOrder = { 1 }, level = 1, group = "G", weightKey = { "default" }, weightVal = { 1 } },
			TestB = { type = "Prefix", affix = "B", "+(10-20) to Dexterity", statOrder = { 2 }, level = 2, group = "H", weightKey = { "default" }, weightVal = { 1 } },
		}
		local inspected = Crafting.Inspect(build, { item = item })
		assert.are.equal(1, #inspected.item.affixes)
		assert.are.equal("G", inspected.item.affixes[1].group)
		local sim = Crafting.Simulate(build, {
			item = item,
			action = { id = "add_affix", side = "Prefix" },
			maxOutcomes = 10,
		})
		assert.are.equal(1, #sim.outcomes)
		assert.are.equal("TestB", sim.outcomes[1].modId)
		assert.are.equal("H", sim.outcomes[1].group)
	end)

	it("simulates quality and rune socketing deterministically on isolated copies", function()
		local inspected = Crafting.Inspect(build, { raw = HYBRID_RAW })
		local discovered = Crafting.Actions(build, { raw = HYBRID_RAW })
		local qualityAction = findAction(discovered.actions, "quality")
		local runeAction = findAction(discovered.actions, "rune")
		assert.is_truthy(qualityAction)
		assert.is_true(qualityAction.eligible)
		assert.is_true(qualityAction.supported)
		assert.is_false(qualityAction.probabilityKnown)
		assert.is_true(qualityAction.materials[1].quantityKnown == false)
		assert.is_nil(qualityAction.materials[1].quantity)
		assert.is_truthy(runeAction)
		assert.is_true(runeAction.eligible)
		assert.is_true(#runeAction.choices.runes > 0)

		local qualitySim = Crafting.Simulate(build, { raw = HYBRID_RAW, action = "quality" })
		assert.is_true(qualitySim.deterministic)
		assert.are.equal("deterministic", qualitySim.method)
		assert.is_true(qualitySim.probabilitiesKnown)
		assert.are.equal(20, qualitySim.outcomes[1].item.quality)
		assert.are.equal(0, inspected.item.quality)

		local runeName = runeAction.choices.runes[1].name
		local runeSim = Crafting.Simulate(build, {
			raw = HYBRID_RAW,
			action = { id = "rune", rune = runeName, socket = 1 },
		})
		assert.is_true(runeSim.deterministic)
		assert.are.equal(runeName, runeSim.outcomes[1].item.runes[1])

		-- A build item passed to simulate is never changed.
		local buildItem = build.itemsTab.items[2]
		local rawBefore = buildItem:BuildRaw()
		local qualityBefore = buildItem.quality
		local buildSim = Crafting.Simulate(build, { id = 2, action = "quality" })
		assert.is_true(buildSim.deterministic)
		assert.are.equal(rawBefore, buildItem:BuildRaw())
		assert.are.equal(qualityBefore, buildItem.quality)
		assert.are_not.equal(qualityBefore, buildSim.outcomes[1].item.quality)
	end)

	it("models verified currency effects with spawn-weight odds and reports modeled add-affix probabilities", function()
		local discovered = Crafting.Actions(build, { raw = HYBRID_RAW })
		local currency = findAction(discovered.actions, "exalt")
		assert.is_truthy(currency)
		assert.is_true(currency.supported)
		assert.is_false(currency.probabilityKnown)
		assert.is_true(currency.modelProbabilitiesKnown)
		assert.are.equal("currency", currency.kind)
		assert.matches("odds", table.concat(currency.missingEvidence, "; "))
		assert.is_true(#discovered.unsupported > 0)

		local modeledSim = Crafting.Simulate(build, { raw = HYBRID_RAW, action = { id = "exalt" }, maxOutcomes = 3 })
		assert.are.equal(0, #modeledSim.unsupported)
		assert.is_true(#modeledSim.outcomes > 0)
		assert.is_true(#modeledSim.outcomes <= 3)
		assert.is_false(modeledSim.probabilitiesKnown)
		assert.is_true(modeledSim.modelProbabilitiesKnown)
		assert.are.equal("spawn_weight_model", modeledSim.probabilityBasis)

		local addAction = findAction(discovered.actions, "add_affix")
		assert.is_truthy(addAction)
		assert.is_false(addAction.probabilityKnown)
		assert.is_true(addAction.modelProbabilitiesKnown)
		assert.are.equal("spawn_weight_model", addAction.probabilityBasis)
		assert.is_false(addAction.outcomeRules.verified)
		assert.is_true(addAction.outcomeRules.modeledFromSpawnWeights)
		assert.matches("spawn weights are model inputs", table.concat(addAction.notes, "; "))

		local addSim = Crafting.Simulate(build, {
			raw = HYBRID_RAW,
			action = { id = "add_affix", side = "Suffix" },
			maxOutcomes = 5,
		})
		assert.is_false(addSim.deterministic)
		assert.are.equal("enumeration", addSim.method)
		assert.is_false(addSim.probabilitiesKnown)
		assert.is_true(addSim.modelProbabilitiesKnown)
		assert.are.equal("spawn_weight_model", addSim.probabilityBasis)
		assert.is_true(#addSim.warnings > 0)
		assert.matches("not verified game currency odds", table.concat(addSim.assumptions, "; "))
		assert.is_true(#addSim.outcomes > 0)
		local total = 0
		for _, outcome in ipairs(addSim.outcomes) do
			assert.is_true(outcome.probability > 0)
			assert.is_number(outcome.modelProbability)
			assert.is_false(outcome.probabilityKnown)
			assert.are.equal("spawn_weight_model", outcome.probabilityKind)
			total = total + outcome.probability
			assert.is_truthy(outcome.item)
			assert.is_truthy(outcome.properties)
		end
		assert.is_true(total <= 1.0001)
	end)

	it("evaluates plans with costs, target outcomes and repeat statistics", function()
		local discovered = Crafting.Actions(build, { raw = HYBRID_RAW })
		local runeAction = findAction(discovered.actions, "rune")
		local runeName = runeAction.choices.runes[1].name
		local plan = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = {
				{ action = "quality" },
				{ action = "rune", rune = runeName, socket = 1 },
			},
			target = { quality = 20, rune = runeName },
			prices = { ["Armourer's Scrap"] = 0.5, [runeName] = 2 },
			stat = "Armour",
		})
		assert.is_true(plan.successProbability > 0.9999)
		assert.are.equal(2.5, plan.expectedCost)
		assert.are.equal(2.5, plan.medianCost)
		assert.is_table(plan.percentiles)
		assert.are.equal(1, #plan.outcomes)
		assert.are.equal(0, #plan.partialOutcomes)
		assert.is_table(plan.buildEffect)
		assert.are.equal(1, plan.buildEffect.evaluated)
		assert.are.equal(1, plan.buildEffect.total)
		assert.is_false(plan.buildEffect.truncated)

		local ringRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 1",
			"--------",
			"+15 to Strength",
		}, "\n")
		local allSim = Crafting.Simulate(build, {
			raw = ringRaw,
			action = { id = "add_affix", side = "Prefix" },
			maxOutcomes = 50,
		})
		assert.is_false(allSim.truncated)
		local targetProbability = 0
		for _, outcome in ipairs(allSim.outcomes) do
			if outcome.group == "IncreasedMana" then
				targetProbability = targetProbability + outcome.probability
			end
		end
		assert.is_true(targetProbability > 0 and targetProbability < 1)

		local onePlan = Crafting.Plan(build, {
			raw = ringRaw,
			plan = { action = "add_affix", side = "Prefix" },
			options = { maxOutcomes = 50 },
			target = { group = "IncreasedMana" },
			prices = { add_affix = 1 },
		})
		assert.is_true(math.abs(onePlan.successProbability - targetProbability) < 1e-6)
		assert.are.equal(1, onePlan.expectedCost)
		assert.is_true(#onePlan.partialOutcomes > 0)
		assert.is_true(#onePlan.lossRisks > 0)

		local repeatPlan = Crafting.Plan(build, {
			raw = ringRaw,
			plan = { steps = { { action = "add_affix", side = "Prefix" } }, repeatUntilSuccess = true },
			options = { maxOutcomes = 50 },
			target = { group = "IncreasedMana" },
			prices = { add_affix = 1 },
			maxAttempts = 5,
		})
		local expectedSuccess = 1 - (1 - targetProbability) ^ 5
		assert.is_true(math.abs(repeatPlan.successProbability - expectedSuccess) < 1e-6)
		assert.is_true(repeatPlan.expectedCost > 0)
		assert.is_true(repeatPlan.medianCost > 0)
		assert.is_table(repeatPlan.percentiles)
		assert.is_true(repeatPlan.percentiles.p90 >= repeatPlan.percentiles.p50)
	end)

	it("builds a bounded transition graph and finds routes to a target", function()
		local transitions = Crafting.Transitions(build, {
			raw = HYBRID_RAW,
			maxStates = 8,
			maxDepth = 1,
			maxOutcomes = 2,
			maxRuneChoices = 2,
		})
		assert.is_table(transitions.states)
		assert.is_table(transitions.transitions)
		assert.is_table(transitions.coverage)
		assert.is_true(#transitions.states >= 1)
		assert.is_true(#transitions.unsupported > 0)

		local routes = Crafting.Routes(build, {
			raw = HYBRID_RAW,
			target = { quality = 20 },
			maxSteps = 1,
			prices = { ["Armourer's Scrap"] = 1 },
		})
		assert.is_true(#routes.routes > 0)
		local foundQualityRoute = false
		for _, route in ipairs(routes.routes) do
			if route.meetsTarget and route.costKnown and route.cost == 1 then
				foundQualityRoute = true
			end
		end
		assert.is_true(foundQualityRoute)
		assert.is_table(routes.coverage)
		assert.is_boolean(routes.truncated)
	end)

	it("reconciles an observed item with the previous item and marks limits", function()
		local previous = table.concat({
			"Rarity: RARE",
			"Test Plate",
			"Fur Plate",
			"Item Level: 80",
			"Quality: 0",
			"--------",
			"17% increased Armour",
			"+15 to maximum Life",
		}, "\n")
		local observed = table.concat({
			"Rarity: RARE",
			"Test Plate",
			"Fur Plate",
			"Item Level: 80",
			"Quality: 20",
			"--------",
			"17% increased Armour",
			"+15 to maximum Life",
			"+15 to Strength",
		}, "\n")
		local result = Crafting.Observe(build, { previous = previous, raw = observed })
		assert.is_true(result.updated.changed)
		assert.are.equal(20, result.updated.item.quality)
		local qualityChanged, affixAdded = false, false
		for _, change in ipairs(result.changes) do
			if change.field == "quality" and change.before == 0 and change.after == 20 then
				qualityChanged = true
			end
			if change.field == "affix" and change.change == "added" and change.modId == "Strength3" then
				affixAdded = true
			end
		end
		assert.is_true(qualityChanged)
		assert.is_true(affixAdded)

		local partial = Crafting.Observe(build, {
			previous = previous,
			listing = { name = "Test Plate", base = "Fur Plate", rarity = "RARE" },
		})
		assert.is_true(#partial.missingInformation > 0)
		assert.is_true(#partial.uncertainInterpretations > 0)
		for _, change in ipairs(partial.changes) do
			assert.are_not.equal("removed", change.change, "header-only listings must not assert removals")
			assert.are_not.equal("quality", change.field)
			assert.are_not.equal("itemLevel", change.field)
		end
	end)

	it("keeps craft.help compatible and uses corrected affix counting", function()
		local help = ok({ cmd = "craft.help", slot = "Weapon 1" })
		assert.are.equal("Weapon 1", help.slot)
		assert.is_table(help.steps)
		assert.is_table(help.outcomes.runes)
		assert.is_table(help.outcomes.affixes)
		assert.is_table(help.buyInstead.reasons)
		assert.is_true(#help.steps > 0)
		assert.is_table(help.status)
		assert.is_boolean(help.status.pobCalculable)

		local hybridHelp = Craft.Help(build, {
			raw = HYBRID_RAW,
			slot = "Body Armour",
			stat = "Armour",
			maxCandidates = 2,
			maxOutcomes = 2,
		})
		assert.are.equal(1, hybridHelp.analysis.prefixes)
		assert.are.equal(1, hybridHelp.analysis.suffixes)
		assert.is_true(hybridHelp.analysis.ambiguousOccupancy)
		assert.are.equal(1, hybridHelp.analysis.openPrefixes)
		assert.are.equal(2, hybridHelp.analysis.openSuffixes)
		assert.are.equal(6, hybridHelp.analysis.affixLimit)
		assert.is_table(hybridHelp.analysis.ambiguousMatches)
		local foundHypotheticalNote = false
		for _, step in ipairs(hybridHelp.steps) do
			if step.kind == "affix" and tostring(step.detail):find("not verified crafting operations", 1, true) then
				foundHypotheticalNote = true
			end
		end
		assert.is_true(foundHypotheticalNote)
	end)
	it("flags crafted custom lines and duplicate affix groups", function()
		local customRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 80",
			"Crafted: true",
			"Prefix: {range:0.5}IncreasedLife1",
			"Implicits: 0",
			"{custom}+10 to Strength",
		}, "\n")
		local customItem = rawItem(customRaw)
		local custom = Crafting.Inspect(build, { item = customItem })
		assert.is_true(#custom.item.customLines >= 1)
		assert.is_true(custom.item.capacityUncertain)
		assert.is_true(custom.status.structurallyValid)
		assert.is_true(custom.status.uncertain)
		assert.is_false(custom.status.provenInvalid)
		assert.is_nil(custom.status.reachable)
		assert.matches("custom modifier", table.concat(custom.warnings, "; "))
		local actions = Crafting.Actions(build, { item = customItem })
		local addAction = findAction(actions.actions, "add_affix")
		assert.is_false(addAction.eligible)

		local dupRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 80",
			"Crafted: true",
			"Prefix: {range:0.5}IncreasedLife1",
			"Prefix: {range:0.5}IncreasedLife2",
			"Implicits: 0",
		}, "\n")
		local dupItem = rawItem(dupRaw)
		local dup = Crafting.Inspect(build, { item = dupItem })
		assert.is_true(#dup.item.duplicateGroups >= 1)
		assert.are.equal("IncreasedLife", dup.item.duplicateGroups[1].group)
		assert.is_false(dup.status.structurallyValid)
		assert.is_false(dup.status.reachable)
	end)

	it("reports graph and route truncation explicitly", function()
		local ringRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 1",
			"--------",
			"+15 to Strength",
		}, "\n")
		local allSim = Crafting.Simulate(build, {
			raw = ringRaw,
			action = { id = "add_affix", side = "Prefix" },
			maxOutcomes = 50,
		})
		local topId = allSim.outcomes[1].modId
		local lowId
		for _, outcome in ipairs(allSim.outcomes) do
			if outcome.modId ~= topId then
				lowId = outcome.modId
				break
			end
		end
		assert.is_truthy(lowId)
		local transitions = Crafting.Transitions(build, { raw = ringRaw, maxDepth = 1, maxOutcomes = 1 })
		assert.is_true(transitions.coverage.truncated)
		assert.is_false(transitions.coverage.complete)
		assert.is_true(transitions.coverage.truncatedOutcomes)
		assert.is_true(transitions.coverage.remainingProbability > 0)
		local routes = Crafting.Routes(build, {
			raw = ringRaw,
			target = { modId = lowId },
			maxSteps = 1,
			maxOutcomes = 1,
		})
		assert.are.equal(0, #routes.routes)
		assert.is_true(routes.truncated)
		assert.is_false(routes.coverage.complete)
		assert.is_true(routes.coverage.remainingProbability > 0)
		local foundTruncationWarning = false
		for _, warning in ipairs(routes.warnings) do
			if warning:find("incomplete", 1, true) or warning:find("truncated", 1, true) then
				foundTruncationWarning = true
			end
		end
		assert.is_true(foundTruncationWarning)
	end)

	it("rejects unsupported plan operations, conditional plan keys and unknown plan keys", function()
		local plan = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { { action = "corrupt" } },
			target = { quality = 0 },
		})
		assert.is_nil(plan.successProbability)
		assert.is_false(plan.costKnown)
		assert.are.equal("unsupported", plan.method)
		assert.is_true(#plan.unsupported > 0)
		assert.is_true(#plan.partialOutcomes >= 1)
		assert.is_true(plan.partialOutcomes[1].unsupported)
		for _, badPlan in ipairs({
			{ plan = { branches = { { action = "quality" } } }, target = { quality = 20 } },
			{ plan = { steps = { { action = "quality" } }, branches = { } }, target = { quality = 20 } },
			{ plan = { steps = { { action = "quality" } }, stopWhen = { quality = 20 } }, target = { quality = 20 } },
			{ plan = { steps = { { action = "quality" } }, onFailure = { { action = "quality" } } }, target = { quality = 20 } },
			{ plan = { steps = { { action = "quality" } }, madeUpKey = true } },
		}) do
			badPlan.raw = HYBRID_RAW
			badPlan.prices = { ["Armourer's Scrap"] = 1 }
			local okPlan, planErr = pcall(Crafting.Plan, build, badPlan)
			assert.is_false(okPlan)
			assert.matches("unsupported plan key", tostring(planErr))
		end
		local okStep, step = pcall(Crafting.Plan, build, {
			raw = HYBRID_RAW,
			plan = { steps = { { action = "quality" } } },
			target = { quality = 20 },
			prices = { ["Armourer's Scrap"] = 1 },
		})
		assert.is_true(okStep, tostring(step))
		assert.is_true(step.successProbability > 0.9999)
	end)

	it("enumerates plan outcomes by default and distinguishes truncation from zero probability", function()
		local ringRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 1",
			"--------",
			"+15 to Strength",
		}, "\n")
		local allSim = Crafting.Simulate(build, {
			raw = ringRaw,
			action = { id = "add_affix", side = "Prefix" },
			maxOutcomes = 50,
		})
		local target = allSim.outcomes[2] or allSim.outcomes[1]
		local plan = Crafting.Plan(build, {
			raw = ringRaw,
			plan = { action = "add_affix", side = "Prefix" },
			target = { modId = target.modId },
			prices = { add_affix = 1 },
		})
		assert.is_true(plan.successProbability and plan.successProbability > 0)
		assert.is_true(math.abs(plan.successProbability - target.probability) < 1e-6)

		local topId = allSim.outcomes[1].modId
		local low
		for _, outcome in ipairs(allSim.outcomes) do
			if outcome.modId ~= topId then low = outcome; break end
		end
		local capped = Crafting.Plan(build, {
			raw = ringRaw,
			plan = { action = "add_affix", side = "Prefix" },
			options = { maxOutcomes = 1 },
			target = { modId = low.modId },
			prices = { add_affix = 1 },
		})
		assert.is_true(capped.truncated)
		assert.is_nil(capped.successProbability)
		assert.is_true(capped.uncertainty.targetProbabilityUnknown)
		assert.is_nil(table.concat(capped.lossRisks, "; "):find("not reached", 1, true))

		local allPlan = Crafting.Plan(build, {
			raw = ringRaw,
			plan = { action = "add_affix", side = "Prefix" },
			prices = { add_affix = 1 },
			stat = "Life",
		})
		assert.is_true(allPlan.buildEffect.truncated)
		assert.are.equal(5, allPlan.buildEffect.evaluated)
		assert.is_true(allPlan.buildEffect.total > 5)
	end)

	it("preserves sampling method and empirical probability uncertainty through plans", function()
		local ringRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 1",
			"--------",
			"+15 to Strength",
		}, "\n")
		local sim = Crafting.Simulate(build, {
			raw = ringRaw,
			action = { id = "add_affix", side = "Prefix" },
			options = { samples = 100, seed = 7 },
			maxOutcomes = 50,
		})
		assert.are.equal("sampling", sim.method)
		assert.is_false(sim.probabilitiesKnown)
		assert.is_true(sim.modelProbabilitiesKnown)
		assert.are.equal("empirical_sampling", sim.probabilityBasis)
		assert.are.equal(100, sim.samples)
		assert.is_true(#sim.outcomes > 0)
		for _, outcome in ipairs(sim.outcomes) do
			assert.is_true(outcome.modelProbability > 0)
			assert.is_false(outcome.probabilityKnown)
			assert.are.equal("spawn_weight_model", outcome.probabilityKind)
			assert.is_number(outcome.probabilityStandardError)
			assert.is_number(outcome.sampleCount)
		end
		local plan = Crafting.Plan(build, {
			raw = ringRaw,
			plan = { action = "add_affix", side = "Prefix" },
			options = { samples = 100, seed = 7 },
			target = { group = "IncreasedMana" },
			prices = { add_affix = 1 },
		})
		assert.are.equal("sampling", plan.method)
		assert.is_false(plan.probabilitiesKnown)
		assert.is_true(plan.modelProbabilitiesKnown)
		assert.are.equal("empirical_sampling", plan.probabilityBasis)
		assert.is_true(plan.sampling and plan.sampling.used)
		assert.is_true(plan.uncertainty.sampling)
	end)

	it("ignores false repeat flags and enforces sibling constraints after any", function()
		local ringRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 1",
			"--------",
			"+15 to Strength",
		}, "\n")
		local allSim = Crafting.Simulate(build, {
			raw = ringRaw,
			action = { id = "add_affix", side = "Prefix" },
			maxOutcomes = 50,
		})
		local targetProbability = 0
		for _, outcome in ipairs(allSim.outcomes) do
			if outcome.group == "IncreasedMana" then targetProbability = targetProbability + outcome.probability end
		end
		local plan = Crafting.Plan(build, {
			raw = ringRaw,
			plan = {
				steps = { { action = "add_affix", side = "Prefix" } },
				["repeat"] = false,
				["until"] = false,
			},
			target = { group = "IncreasedMana" },
			prices = { add_affix = 1 },
		})
		assert.is_false(plan.plan["repeat"])
		assert.is_nil(plan.attempts)
		assert.are.equal(1, plan.expectedCost)
		assert.is_true(math.abs(plan.successProbability - targetProbability) < 1e-6)

		local anyPlan = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { action = "quality" },
			target = { any = { { quality = 20 } }, flags = { corrupted = true } },
		})
		assert.are.equal(0, anyPlan.successProbability)
	end)

	it("warns on ambiguous occupancy, skips mirrored rune outcomes and accepts id selectors", function()
		local hybridHelp = Craft.Help(build, {
			raw = HYBRID_RAW,
			slot = "Body Armour",
			stat = "Armour",
			maxCandidates = 1,
			maxOutcomes = 1,
		})
		assert.is_true(hybridHelp.analysis.ambiguousOccupancy)
		assert.are.equal(1, hybridHelp.analysis.openPrefixes)
		assert.are.equal(2, hybridHelp.analysis.openSuffixes)
		local foundOccupancyWarning = false
		for _, step in ipairs(hybridHelp.steps) do
			if step.step == "Affix occupancy is uncertain" then foundOccupancyWarning = true end
		end
		assert.is_true(foundOccupancyWarning)

		local item = rawItem("Rarity: RARE\nTest Ring\nRuby Ring\nItem Level: 80\n--------\n+15 to Strength")
		item.affixes = {
			TestA = { type = "Prefix", affix = "A", "+(10-20) to Strength", statOrder = { 1 }, level = 1, group = "G1", weightKey = { "default" }, weightVal = { 1 } },
			TestB = { type = "Suffix", affix = "B", "+(10-20) to Strength", statOrder = { 2 }, level = 2, group = "G2", weightKey = { "default" }, weightVal = { 1 } },
		}
		local unknown = Crafting.Inspect(build, { item = item })
		assert.are.equal(1, unknown.item.occupied.unknown)
		assert.are.equal("Unknown", unknown.item.affixes[1].side)
		assert.is_true(unknown.status.structurallyValid)
		assert.is_true(unknown.status.uncertain)
		assert.is_false(unknown.status.provenInvalid)
		assert.is_nil(unknown.status.reachable)

		local mirroredRaw = table.concat({
			"Rarity: RARE",
			"Test Plate",
			"Fur Plate",
			"Item Level: 80",
			"Sockets: S",
			"Rune: None",
			"Implicits: 0",
			"17% increased Armour",
			"+15 to maximum Life",
			"Mirrored",
		}, "\n")
		local mirrored = Craft.Help(build, {
			raw = mirroredRaw,
			slot = "Body Armour",
			stat = "Armour",
			maxCandidates = 1,
			maxOutcomes = 1,
		})
		assert.are.equal(0, #mirrored.outcomes.runes)

		local byId = Craft.Help(build, { id = 2, slot = "Weapon 2", maxCandidates = 1, maxOutcomes = 1 })
		assert.are.equal("Weapon 2", byId.slot)
		assert.matches("Rune Veil", byId.item.name or byId.item.title)
	end)

	it("uses the corrupted Abyss jewel capacity rule", function()
		local jewel = rawItem("Rarity: RARE\nTest Jewel\nRuby\nItem Level: 80")
		local baseCopy = { }
		for key, value in pairs(jewel.base) do baseCopy[key] = value end
		jewel.base = baseCopy
		jewel.base.subType = "Abyss"
		jewel.corrupted = true
		local inspected = Crafting.Inspect(build, { item = jewel })
		assert.are.equal(6, inspected.item.capacity.prefixes + inspected.item.capacity.suffixes)
	end)

	it("reports deterministic, modeled, mixed and unsupported plan probability bases", function()
		local deterministic = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { action = "quality" },
			target = { quality = 20 },
		})
		assert.is_true(deterministic.probabilitiesKnown)
		assert.is_false(deterministic.modelProbabilitiesKnown)
		assert.are.equal("deterministic", deterministic.probabilityBasis)
		for _, outcome in ipairs(deterministic.outcomes) do
			assert.is_true(outcome.probabilityKnown)
			assert.are.equal("deterministic", outcome.probabilityKind)
		end

		local ringRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 1",
			"--------",
			"+15 to Strength",
		}, "\n")
		local modeled = Crafting.Plan(build, {
			raw = ringRaw,
			plan = { action = "add_affix", side = "Prefix" },
			options = { maxOutcomes = 50 },
			target = { group = "IncreasedMana" },
			prices = { add_affix = 1 },
		})
		assert.is_false(modeled.probabilitiesKnown)
		assert.is_true(modeled.modelProbabilitiesKnown)
		assert.are.equal("spawn_weight_model", modeled.probabilityBasis)
		assert.is_number(modeled.successProbability)
		assert.matches("modeled", table.concat(modeled.warnings, "; "))
		assert.matches("not verified game currency odds", table.concat(modeled.assumptions, "; "))
		for _, outcome in ipairs(modeled.outcomes) do
			assert.is_false(outcome.probabilityKnown)
			assert.are.equal("spawn_weight_model", outcome.probabilityKind)
		end

		local mixed = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = {
				{ action = "quality", cost = 0 },
				{ action = "add_affix", side = "Suffix", cost = 1 },
			},
			options = { maxOutcomes = 50 },
			target = { quality = 20 },
		})
		assert.is_false(mixed.probabilitiesKnown)
		assert.is_true(mixed.modelProbabilitiesKnown)
		assert.are.equal("mixed", mixed.probabilityBasis)

		local unsupported = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { { action = "corrupt" } },
			target = { quality = 20 },
		})
		assert.are.equal("unsupported", unsupported.method)
		assert.is_false(unsupported.probabilitiesKnown)
		assert.is_false(unsupported.modelProbabilitiesKnown)
		assert.are.equal("unsupported", unsupported.probabilityBasis)
		assert.is_nil(unsupported.successProbability)
	end)

	it("keeps unsupported and unknown-cost plans unknown instead of claiming zero or within budget", function()
		local chaos = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { action = "corrupt" },
			target = { quality = 0 },
			budget = 100,
		})
		assert.are.equal("unsupported", chaos.method)
		assert.are.equal("unsupported", chaos.probabilityBasis)
		assert.is_false(chaos.probabilitiesKnown)
		assert.is_false(chaos.costKnown)
		assert.is_nil(chaos.successProbability)
		assert.is_nil(chaos.withinBudget)
		assert.is_nil(chaos.expectedCost)
		assert.is_nil(chaos.medianCost)
		assert.is_nil(chaos.percentiles)
		assert.is_nil(table.concat(chaos.lossRisks, "; "):find("not reached", 1, true))
		assert.is_nil(table.concat(chaos.lossRisks, "; "):find("% of one attempt", 1, true))

		local chaosRepeat = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { steps = { { action = "corrupt" } }, repeatUntilSuccess = true },
			target = { quality = 0 },
			budget = 100,
			maxAttempts = 5,
		})
		assert.is_nil(chaosRepeat.successProbability)
		assert.is_nil(chaosRepeat.withinBudget)
		assert.is_nil(chaosRepeat.expectedCost)
		assert.is_nil(chaosRepeat.medianCost)
		assert.is_nil(chaosRepeat.percentiles)
		assert.is_false(chaosRepeat.costKnown)
		assert.is_true(chaosRepeat.attempts and chaosRepeat.attempts.unknown)
		assert.is_nil(table.concat(chaosRepeat.lossRisks, "; "):find("not reached", 1, true))

		local unknownCost = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { action = "quality" },
			target = { quality = 20 },
			budget = 100,
		})
		assert.is_nil(unknownCost.withinBudget)
		assert.is_false(unknownCost.costKnown)
		assert.is_nil(unknownCost.expectedCost)
	end)

	it("validates budgets and treats a zero budget as real in plans and routes", function()
		local ringRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 1",
			"--------",
			"+15 to Strength",
		}, "\n")
		for _, bad in ipairs({ -1, 0 / 0, math.huge }) do
			local okPlan, planErr = pcall(Crafting.Plan, build, {
				raw = HYBRID_RAW,
				plan = { action = "quality" },
				target = { quality = 20 },
				budget = bad,
			})
			assert.is_false(okPlan)
			assert.matches("budget", tostring(planErr))
			local okRoutes, routesErr = pcall(Crafting.Routes, build, {
				raw = HYBRID_RAW,
				target = { quality = 20 },
				maxSteps = 1,
				budget = bad,
			})
			assert.is_false(okRoutes)
			assert.matches("budget", tostring(routesErr))
		end

		local free = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { action = "quality", cost = 0 },
			target = { quality = 20 },
			budget = 0,
		})
		assert.are.equal(0, free.budget)
		assert.is_true(free.withinBudget)
		assert.are.equal(0, free.expectedCost)
		assert.is_true(free.probabilitiesKnown)

		local paid = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { action = "quality", cost = 1 },
			target = { quality = 20 },
			budget = 0,
		})
		assert.are.equal(0, paid.budget)
		assert.is_false(paid.withinBudget)
		assert.are.equal(1, paid.expectedCost)

		local capped = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { action = "quality", cost = 1 },
			target = { quality = 20 },
			budget = 0,
			maxAttempts = 5,
		})
		assert.are.equal(5, capped.attempts.maxAttempts)
		assert.are.equal(0, capped.successProbability)
		assert.are.equal(1, capped.attempts.eventualTargetProbability)
		assert.are.equal(0, capped.attempts.successWithinBudgetProbability)
		assert.is_false(capped.withinBudget)

		local freeRoutes = Crafting.Routes(build, {
			raw = HYBRID_RAW,
			target = { quality = 20 },
			maxSteps = 1,
			prices = { ["Armourer's Scrap"] = 0 },
			budget = 0,
		})
		assert.is_true(#freeRoutes.routes > 0)
		assert.is_true(freeRoutes.routes[1].withinBudget)
		local paidRoutes = Crafting.Routes(build, {
			raw = HYBRID_RAW,
			target = { quality = 20 },
			maxSteps = 1,
			prices = { ["Armourer's Scrap"] = 1 },
			budget = 0,
		})
		assert.are.equal(0, #paidRoutes.routes)
		assert.is_true(paidRoutes.scope.budget == 0)
		-- The modeled ring is still useful here: make sure a modeled route carries unknown probability.
		local ringRoutes = Crafting.Routes(build, {
			raw = ringRaw,
			target = { group = "IncreasedMana" },
			maxSteps = 1,
			maxOutcomes = 50,
			maxStates = 100,
			maxTransitions = 200,
			prices = { add_affix = 1 },
		})
		local foundModeledRoute = false
		for _, route in ipairs(ringRoutes.routes) do
			for _, step in ipairs(route.steps) do
				if step.id == "add_affix" then
					foundModeledRoute = true
					assert.is_false(route.probabilityKnown)
				end
			end
		end
		assert.is_true(foundModeledRoute)
	end)

	it("marks modeled transition probabilities as unknown", function()
		local ringRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 1",
			"--------",
			"+15 to Strength",
		}, "\n")
		local transitions = Crafting.Transitions(build, {
			raw = ringRaw,
			maxStates = 12,
			maxDepth = 1,
			maxOutcomes = 2,
		})
		local foundModeled = false
		for _, transition in ipairs(transitions.transitions) do
			if transition.action and transition.action.id == "add_affix" then
				foundModeled = true
				assert.is_false(transition.probabilityKnown)
			end
		end
		assert.is_true(foundModeled)
	end)

	it("averages craft.help and plan build effects across combat profile and uptimes", function()
		ok({ cmd = "uptime.set", uptimes = { } })
		local helpParams = {
			raw = HYBRID_RAW,
			slot = "Body Armour",
			stat = "CombinedDPS",
			maxCandidates = 2,
			maxOutcomes = 3,
		}
		local planParams = {
			raw = HYBRID_RAW,
			slot = "Body Armour",
			plan = { action = "quality" },
			target = { quality = 20 },
			stat = "CombinedDPS",
		}
		local offHelp = Craft.Help(build, helpParams)
		local offPlan = Crafting.Plan(build, planParams)
		assert.is_false(offHelp.scenario.active)
		assert.is_false(offPlan.scenario.active)
		ok({ cmd = "config.set", var = "buffOnslaught", value = true })
		local onHelp = Craft.Help(build, helpParams)
		local onPlan = Crafting.Plan(build, planParams)
		ok({ cmd = "undo" })

		ok({ cmd = "uptime.set", uptimes = { { var = "buffOnslaught", percent = 50 } } })
		local averagedHelp = Craft.Help(build, helpParams)
		local averagedPlan = Crafting.Plan(build, planParams)
		assert.is_true(averagedHelp.scenario.active)
		assert.are.equal(2, averagedHelp.scenario.states)
		assert.is_true(averagedPlan.scenario.active)
		assert.are.equal(2, averagedPlan.scenario.states)
		assert.is_true(averagedHelp.scenario.method:find("weighted average", 1, true) ~= nil)

		local function close(a, b)
			return math.abs(a - b) <= 1e-6 * math.max(math.abs(a), math.abs(b), 1)
		end
		assert.is_true(onHelp.value > offHelp.value)
		assert.is_true(close(averagedHelp.value, (offHelp.value + onHelp.value) / 2))
		local offBase, onBase = offPlan.buildEffect.base, onPlan.buildEffect.base
		assert.is_true(onBase > offBase)
		assert.is_true(close(averagedPlan.buildEffect.base, (offBase + onBase) / 2))

		local function outcomeMap(help)
			local map = { }
			for _, outcome in ipairs(help.outcomes.runes) do
				map["rune:" .. tostring(outcome.rune) .. ":" .. tostring(outcome.socket)] = outcome.value
			end
			for _, outcome in ipairs(help.outcomes.affixes) do
				map["affix:" .. tostring(outcome.modId) .. ":" .. tostring(outcome.side)] = outcome.value
			end
			return map
		end
		local offMap, onMap, averagedMap = outcomeMap(offHelp), outcomeMap(onHelp), outcomeMap(averagedHelp)
		local compared = 0
		for key, value in pairs(averagedMap) do
			if offMap[key] and onMap[key] then
				assert.is_true(close(value, (offMap[key] + onMap[key]) / 2), key)
				compared = compared + 1
			end
		end
		assert.is_true(compared > 0, "help outcomes were compared across states")
		local averageOutcome = averagedPlan.buildEffect.outcomes[1]
		assert.is_truthy(averageOutcome)
		assert.is_true(close(averageOutcome.value, (offPlan.buildEffect.outcomes[1].value + onPlan.buildEffect.outcomes[1].value) / 2))
	end)

	it("returns unknown route affordability distinctly from proven over-budget and validates costs, prices and budgets", function()
		local noPrices = Crafting.Routes(build, {
			raw = HYBRID_RAW,
			target = { quality = 20 },
			maxSteps = 1,
			budget = 10,
		})
		assert.is_true(#noPrices.routes > 0)
		local unknownRoute = noPrices.routes[1]
		assert.is_false(unknownRoute.costKnown)
		assert.is_nil(unknownRoute.cost)
		assert.is_nil(unknownRoute.withinBudget)
		assert.is_false(unknownRoute.budgetComparable)
		assert.matches("no price", tostring(unknownRoute.budgetUnknownReason))

		local unknownPlan = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { action = "quality" },
			target = { quality = 20 },
			budget = 10,
		})
		assert.is_false(unknownPlan.costKnown)
		assert.is_nil(unknownPlan.withinBudget)
		assert.is_nil(unknownPlan.expectedCost)

		local overBudgetPlan = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { action = "quality", cost = 20 },
			target = { quality = 20 },
			budget = 10,
		})
		assert.is_true(overBudgetPlan.costKnown)
		assert.is_false(overBudgetPlan.withinBudget)
		assert.are.equal(20, overBudgetPlan.expectedCost)

		local freeRoutes = Crafting.Routes(build, {
			raw = HYBRID_RAW,
			target = { quality = 20 },
			maxSteps = 1,
			prices = { ["Armourer's Scrap"] = 0 },
			budget = 0,
		})
		assert.is_true(freeRoutes.routes[1].costKnown)
		assert.is_true(freeRoutes.routes[1].withinBudget)
		assert.are.equal(0, freeRoutes.routes[1].cost)

		for _, badBudget in ipairs({ -1, 0 / 0, math.huge }) do
			local okPlan, planErr = pcall(Crafting.Plan, build, {
				raw = HYBRID_RAW,
				plan = { action = "quality" },
				target = { quality = 20 },
				budget = badBudget,
			})
			assert.is_false(okPlan)
			assert.matches("budget", tostring(planErr))
		end
		for _, badCost in ipairs({ -1, 0 / 0, math.huge }) do
			local okPlan, planErr = pcall(Crafting.Plan, build, {
				raw = HYBRID_RAW,
				plan = { action = "quality", cost = badCost },
				target = { quality = 20 },
			})
			assert.is_false(okPlan)
			assert.matches("action cost", tostring(planErr))
		end
		local okPrice, priceErr = pcall(Crafting.Plan, build, {
			raw = HYBRID_RAW,
			plan = { action = "quality" },
			target = { quality = 20 },
			prices = { ["Armourer's Scrap"] = -2 },
		})
		assert.is_false(okPrice)
		assert.matches("price", tostring(priceErr))
		local okRate, rateErr = pcall(Crafting.Routes, build, {
			raw = HYBRID_RAW,
			target = { quality = 20 },
			maxSteps = 1,
			currencyRates = { { from = "chaos", to = "divine", rate = -1 } },
		})
		assert.is_false(okRate)
		assert.matches("currency rate", tostring(rateErr))
	end)

	it("carries currency and observed conversion provenance through plans and routes", function()
		local typed = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { action = "quality", cost = { amount = 2, currency = "chaos" } },
			target = { quality = 20 },
			budget = { amount = 2, currency = "chaos" },
		})
		assert.is_true(typed.costKnown)
		assert.are.equal(2, typed.expectedCost)
		assert.are.equal("chaos", typed.costCurrency)
		assert.are.equal("chaos", typed.budgetCurrency)
		assert.is_true(typed.withinBudget)

		local mixed = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = {
				{ action = "quality", cost = { amount = 1, currency = "chaos" } },
				{ action = "quality", cost = { amount = 1, currency = "divine" } },
			},
			target = { quality = 20 },
			budget = { amount = 10, currency = "divine" },
		})
		assert.is_false(mixed.costKnown)
		assert.is_nil(mixed.expectedCost)
		assert.is_nil(mixed.withinBudget)
		assert.is_false(mixed.budgetComparable)
		assert.matches("no observed conversion rate", tostring(mixed.budgetUnknownReason))
		assert.is_true(#mixed.outcomes[1].costUnknownReasons > 0)

		local converted = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = {
				{ action = "quality", cost = { amount = 1, currency = "chaos" } },
				{ action = "quality", cost = { amount = 1, currency = "divine" } },
			},
			target = { quality = 20 },
			currencyRates = {
				{ from = "chaos", to = "divine", rate = 0.5, source = "fixture", observedAt = 1700000000, depth = 5 },
			},
			budget = { amount = 2, currency = "divine" },
		})
		assert.is_true(converted.costKnown)
		assert.is_true(math.abs(converted.expectedCost - 1.5) < 1e-9)
		assert.are.equal("divine", converted.costCurrency)
		assert.is_true(converted.withinBudget)
		assert.are.equal(1, #converted.conversionProvenance)
		local provenance = converted.conversionProvenance[1]
		assert.are.equal("chaos", provenance.from)
		assert.are.equal("divine", provenance.to)
		assert.are.equal(0.5, provenance.rate)
		assert.are.equal("fixture", provenance.source)
		assert.are.equal(1700000000, provenance.observedAt)
		assert.are.equal(5, provenance.depth)

		local scalarDefault = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { action = "quality" },
			target = { quality = 20 },
			currency = "divine",
			prices = { ["Armourer's Scrap"] = 2 },
			budget = 2,
		})
		assert.is_true(scalarDefault.costKnown)
		assert.are.equal("divine", scalarDefault.costCurrency)
		assert.is_true(scalarDefault.withinBudget)

		local incompatible = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { action = "quality" },
			target = { quality = 20 },
			prices = { ["Armourer's Scrap"] = 2 },
			budget = { amount = 2, currency = "chaos" },
		})
		assert.is_nil(incompatible.withinBudget)
		assert.is_false(incompatible.budgetComparable)
		assert.matches("unspecified", tostring(incompatible.budgetUnknownReason))

		local unknownPrice = Crafting.Routes(build, {
			raw = HYBRID_RAW,
			target = { quality = 20 },
			maxSteps = 1,
			prices = { ["Armourer's Scrap"] = { known = false, currency = "chaos" } },
			budget = { amount = 1, currency = "chaos" },
		})
		assert.is_true(#unknownPrice.routes > 0)
		assert.is_false(unknownPrice.routes[1].costKnown)
		assert.is_nil(unknownPrice.routes[1].withinBudget)

		local routeConverted = Crafting.Routes(build, {
			raw = HYBRID_RAW,
			target = { quality = 20 },
			maxSteps = 1,
			prices = { ["Armourer's Scrap"] = { amount = 2, currency = "chaos" } },
			currencyRates = { { from = "chaos", to = "divine", rate = 0.5, source = "observed-market" } },
			budget = { amount = 1, currency = "divine" },
		})
		assert.is_true(#routeConverted.routes > 0)
		assert.is_true(routeConverted.routes[1].costKnown)
		assert.are.equal(1, routeConverted.routes[1].cost)
		assert.are.equal("divine", routeConverted.routes[1].currency)
		assert.is_true(routeConverted.routes[1].withinBudget)
		assert.are.equal(1, #routeConverted.routes[1].conversions)
		assert.are.equal("observed-market", routeConverted.routes[1].conversions[1].source)

		local ownCurrencyRoute = Crafting.Routes(build, {
			raw = HYBRID_RAW,
			target = { quality = 20 },
			maxSteps = 1,
			prices = { ["Armourer's Scrap"] = { amount = 2, currency = "chaos" } },
			budget = { amount = 1, currency = "divine" },
		})
		assert.is_true(#ownCurrencyRoute.routes > 0)
		assert.is_true(ownCurrencyRoute.routes[1].costKnown)
		assert.are.equal(2, ownCurrencyRoute.routes[1].cost)
		assert.are.equal("chaos", ownCurrencyRoute.routes[1].currency)
		assert.is_nil(ownCurrencyRoute.routes[1].withinBudget)
		assert.is_false(ownCurrencyRoute.routes[1].budgetComparable)
		assert.matches("no observed conversion rate", tostring(ownCurrencyRoute.routes[1].budgetUnknownReason))
	end)

	it("scopes truncation mass to state/action distributions and exposes route and plan bounds", function()
		local graph = Crafting.Transitions(build, {
			raw = HYBRID_RAW,
			maxStates = 5,
			maxDepth = 1,
			maxOutcomes = 1,
			maxRuneChoices = 1,
		})
		assert.is_true(graph.coverage.truncated)
		assert.is_true(graph.coverage.truncatedOutcomes)
		assert.is_true(graph.coverage.remainingProbability <= 1, "omitted mass must be scoped, not summed across action distributions")
		assert.is_true(#graph.coverage.distributions > 0)
		local maxOmitted = 0
		local foundAffixDistribution = false
		for _, distribution in ipairs(graph.coverage.distributions) do
			assert.is_true(distribution.omittedProbability >= 0 and distribution.omittedProbability <= 1)
			assert.is_true(distribution.keptProbability >= 0 and distribution.keptProbability <= 1)
			assert.is_string(distribution.action)
			assert.is_string(distribution.state)
			if distribution.action == "add_affix" then
				foundAffixDistribution = true
				assert.is_true(distribution.omittedProbability > 0)
			end
			if distribution.omittedProbability > maxOmitted then maxOmitted = distribution.omittedProbability end
		end
		assert.is_true(foundAffixDistribution)
		assert.is_true(math.abs(graph.coverage.remainingProbability - maxOmitted) < 1e-6)

		local ringRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 1",
			"--------",
			"+15 to Strength",
		}, "\n")
		local allSim = Crafting.Simulate(build, {
			raw = ringRaw,
			action = { id = "add_affix", side = "Prefix" },
			maxOutcomes = 50,
		})
		local topId = allSim.outcomes[1].modId
		local lowId
		for _, outcome in ipairs(allSim.outcomes) do
			if outcome.modId ~= topId then lowId = outcome.modId; break end
		end
		local capped = Crafting.Plan(build, {
			raw = ringRaw,
			plan = { action = "add_affix", side = "Prefix" },
			options = { maxOutcomes = 1 },
			target = { modId = lowId },
			prices = { add_affix = 1 },
		})
		assert.is_nil(capped.successProbability)
		assert.is_true(capped.uncertainty.targetProbabilityUnknown)
		assert.is_table(capped.probabilityBounds)
		assert.are.equal(0, capped.probabilityBounds.lower)
		assert.is_nil(capped.probabilityBounds.upper)
		assert.are.equal("one_attempt_all_outcomes", capped.probabilityBounds.denominator)
		assert.is_false(capped.probabilityBounds.conditional)
		assert.is_true(capped.omittedOutcomes.probabilityMass > 0 and capped.omittedOutcomes.probabilityMass <= 1)
		assert.is_number(capped.costStatistics.percentileDenominator)
		assert.matches("conditional_on_kept", capped.costStatistics.percentilesBasis)
		assert.matches("unnormalized", capped.costStatistics.note)

		local bounded = Crafting.Plan(build, {
			raw = ringRaw,
			plan = { action = "add_affix", side = "Prefix" },
			options = { maxOutcomes = 1 },
			target = { modId = topId },
			prices = { add_affix = 1 },
		})
		assert.is_true(bounded.probabilityBounds.lower > 0)
		assert.is_true(bounded.probabilityBounds.upper >= bounded.probabilityBounds.lower)
		assert.is_true(bounded.probabilityBounds.upper <= 1)
		assert.is_true(bounded.probabilityBounds.truncated)

		local routes = Crafting.Routes(build, {
			raw = HYBRID_RAW,
			target = { quality = 20 },
			maxSteps = 1,
			maxOutcomes = 1,
			maxRuneChoices = 1,
			prices = { ["Armourer's Scrap"] = 1 },
		})
		assert.is_true(#routes.routes > 0)
		assert.is_true(routes.routes[1].probabilityBounds.lower == routes.routes[1].probability)
		assert.is_true(routes.routes[1].probabilityBounds.upper == routes.routes[1].probability)
		assert.is_true(routes.coverage.remainingProbability <= 1)
		assert.is_true(routes.omittedOutcomes.maxOmittedProbability <= 1)
		assert.is_true(#routes.coverage.distributions > 0)
	end)

	it("models variable attempt spend and budget success instead of floor(budget/mean)", function()
		local item, _, groupA = weightedPrefixItem(9, 1)
		local plan = Crafting.Plan(build, {
			item = item,
			plan = {
				steps = { { action = "add_affix", side = "Prefix" } },
				repeatUntilSuccess = true,
				maxAttempts = 3,
			},
			target = { group = groupA },
			prices = { add_affix = 1 },
			budget = 2,
		})
		assert.is_true(plan.costKnown)
		assert.is_true(plan.attempts.costKnown)
		assert.is_true(math.abs(plan.attempts.successPerAttempt - 0.9) < 1e-9)
		assert.is_true(math.abs(plan.eventualTargetProbability - (1 - 0.1 ^ 3)) < 1e-9)
		assert.is_true(math.abs(plan.successWithinBudgetProbability - 0.99) < 1e-9)
		assert.is_true(math.abs(plan.successProbability - 0.99) < 1e-9)
		-- Hand enumeration: 0.9 at cost 1, 0.09 at cost 2, 0.01 at cost 3 (success plus attempt-limit failure).
		assert.is_true(math.abs(plan.expectedCost - 1.11) < 1e-9)
		assert.is_true(math.abs(plan.medianCost - 1) < 1e-9)
		assert.is_true(math.abs(plan.percentiles.p75 - 1) < 1e-9)
		assert.is_true(math.abs(plan.percentiles.p95 - 2) < 1e-9)
		assert.is_table(plan.attempts.spendDistribution)
		assert.are.equal("exact_dp", plan.attempts.spendDistribution.method)
		assert.are.equal(3, plan.attempts.spendDistribution.maxAttempts)
		assert.is_true(math.abs(plan.attempts.spendDistribution.successProbabilityMass - 0.999) < 1e-9)
		assert.is_true(math.abs(plan.attempts.spendDistribution.terminalFailureProbabilityMass - 0.001) < 1e-9)

		local unknownCost = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = {
				steps = { { action = "quality" } },
				repeatUntilSuccess = true,
				maxAttempts = 5,
			},
			target = { quality = 20 },
			budget = 10,
		})
		assert.is_nil(unknownCost.successProbability)
		assert.is_nil(unknownCost.successWithinBudgetProbability)
		assert.are.equal(1, unknownCost.eventualTargetProbability)
		assert.is_false(unknownCost.attempts.costKnown)
		assert.matches("cost is unknown", table.concat(unknownCost.warnings, "; "))
	end)

	it("applies base and reset costs and keeps resale estimates separate", function()
		local item, _, groupA = weightedPrefixItem(1, 1)
		local withCosts = Crafting.Plan(build, {
			item = item,
			plan = {
				steps = { { action = "add_affix", side = "Prefix" } },
				repeatUntilSuccess = true,
				maxAttempts = 2,
				baseCost = 2,
				resetCost = 3,
			},
			target = { group = groupA },
			prices = { add_affix = 1 },
		})
		assert.is_true(withCosts.costKnown)
		assert.is_true(math.abs(withCosts.attempts.successPerAttempt - 0.5) < 1e-9)
		assert.is_true(math.abs(withCosts.expectedCost - 6) < 1e-9)
		assert.is_true(math.abs(withCosts.medianCost - 3) < 1e-9)
		assert.is_true(math.abs(withCosts.percentiles.p75 - 9) < 1e-9)
		assert.is_true(withCosts.attempts.baseCost)
		assert.is_true(withCosts.attempts.resetCost)

		local resale = Crafting.Plan(build, {
			raw = HYBRID_RAW,
			plan = { action = "quality", cost = 1 },
			target = { quality = 20 },
			resale = 5,
		})
		assert.are.equal(1, resale.expectedCost)
		assert.is_true(resale.resaleEstimates.provided)
		assert.are.equal(5, resale.resaleEstimates.value)
		assert.matches("not subtracted", resale.resaleEstimates.note)
	end)

	it("reports uncertainty separately and distinguishes owned corrupted or fractured items from modification", function()
		local ambiguousItem = rawItem("Rarity: RARE\nTest Ring\nRuby Ring\nItem Level: 80\n--------\n+15 to Strength")
		ambiguousItem.affixes = {
			TestA = { type = "Prefix", affix = "A", "+(10-20) to Strength", statOrder = { 1 }, level = 1, group = "G1", weightKey = { "default" }, weightVal = { 1 } },
			TestB = { type = "Prefix", affix = "B", "+(10-20) to Strength", statOrder = { 2 }, level = 2, group = "G2", weightKey = { "default" }, weightVal = { 1 } },
		}
		local ambiguous = Crafting.Inspect(build, { item = ambiguousItem })
		assert.is_true(ambiguous.status.structurallyValid)
		assert.is_false(ambiguous.status.provenInvalid)
		assert.is_true(ambiguous.status.uncertain)
		assert.is_false(ambiguous.status.structurallyVerified)
		assert.is_nil(ambiguous.status.reachable)
		assert.is_false(ambiguous.status.reachability.known)

		local corruptedRaw = "Rarity: RARE\nTest Ring\nRuby Ring\nItem Level: 80\n--------\n+15 to Strength\nCorrupted"
		local corruptedFresh = Crafting.Inspect(build, { raw = corruptedRaw })
		assert.is_false(corruptedFresh.status.reachable)
		assert.is_false(corruptedFresh.status.modifiable)
		assert.are.equal("fresh_base", corruptedFresh.status.reachability.from)
		local corruptedOwned = Crafting.Inspect(build, { raw = corruptedRaw, startingState = "owned" })
		assert.is_true(corruptedOwned.status.reachable)
		assert.is_true(corruptedOwned.status.reachability.known)
		assert.are.equal("owned", corruptedOwned.status.reachability.from)
		assert.are.equal(0, corruptedOwned.status.reachability.transitions)
		assert.is_false(corruptedOwned.status.modifiable)

		local fracturedRaw = "Rarity: RARE\nTest Ring\nRuby Ring\nItem Level: 80\n--------\n{fractured}+15 to Strength"
		local fracturedFresh = Crafting.Inspect(build, { raw = fracturedRaw })
		assert.is_false(fracturedFresh.status.reachable)
		assert.is_true(fracturedFresh.status.modifiable)
		local fracturedOwned = Crafting.Inspect(build, { raw = fracturedRaw, startingState = "owned" })
		assert.is_true(fracturedOwned.status.reachable)
		assert.is_true(fracturedOwned.status.modifiable)
		assert.are.equal("owned", fracturedOwned.status.reachability.from)
	end)

	it("exposes versioned evidence, hypothetical essence experiments and named unsupported entries", function()
		local discovered = Crafting.Actions(build, { raw = HYBRID_RAW })
		local quality = findAction(discovered.actions, "quality")
		assert.are.equal("partially_verified", quality.ruleStatus)
		assert.is_true(#quality.evidence > 0)
		assert.is_true(#quality.missingEvidence > 0)
		local rune = findAction(discovered.actions, "rune")
		assert.are.equal("verified", rune.ruleStatus)
		assert.is_true(#rune.evidence > 0)
		local affix = findAction(discovered.actions, "add_affix")
		assert.are.equal("modeled_not_verified_game_odds", affix.ruleStatus)
		assert.is_true(affix.hypothetical)
		assert.is_false(affix.ruleVerified)
		assert.is_true(#affix.missingEvidence > 0)
		local essence = findAction(discovered.actions, "essence")
		assert.is_truthy(essence)
		assert.is_true(essence.hypothetical)
		assert.is_false(essence.ruleVerified)
		assert.are.equal("hypothetical_experiment", essence.ruleStatus)
		assert.is_true(#essence.choices.essences > 0)
		assert.is_true(#essence.missingEvidence > 0)

		local exalt = findAction(discovered.actions, "exalt")
		assert.is_true(exalt.supported)
		assert.are.equal("modeled_not_verified_game_odds", exalt.ruleStatus)
		assert.is_true(#exalt.missingEvidence > 0)
		assert.matches("odds", table.concat(exalt.missingEvidence, "; "))
		local runeforge = findAction(discovered.actions, "runeforge")
		assert.is_truthy(runeforge)
		assert.is_true(runeforge.supported)
		assert.are.equal("partially_verified", runeforge.ruleStatus)
		assert.matches("Verisium", table.concat(runeforge.missingEvidence, "; "))
		local desecrate = findAction(discovered.actions, "desecrate")
		assert.is_true(desecrate.supported)
		assert.matches("ModVeiled", table.concat(desecrate.missingEvidence, "; "))

		assert.is_table(discovered.ruleCoverage)
		assert.are.equal("1_0", discovered.ruleCoverage.gameVersion)
		assert.is_true(#discovered.ruleCoverage.verified > 0)
		assert.is_true(#discovered.ruleCoverage.modeled > 0)
		assert.is_true(#discovered.ruleCoverage.hypothetical > 0)
		assert.is_true(#discovered.ruleCoverage.unsupported > 0)
		assert.is_true(#discovered.ruleCoverage.unverifiedAssumptions > 0)
		local foundCorrupt = false
		for _, entry in ipairs(discovered.ruleCoverage.unsupported) do
			if entry.id == "corrupt" then
				foundCorrupt = true
				assert.is_string(entry.missingEvidence)
				assert.is_true(#entry.evidence > 0)
			end
		end
		assert.is_true(foundCorrupt)

		local ringRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 80",
			"--------",
			"+15 to Strength",
		}, "\n")
		local ringActions = Crafting.Actions(build, { raw = ringRaw })
		local ringEssence = findAction(ringActions.actions, "essence")
		local essenceName = ringEssence.choices.essences[1].name
		local essenceModId = ringEssence.choices.essences[1].modId
		local sim = Crafting.Simulate(build, {
			raw = ringRaw,
			action = { id = "essence", essence = essenceName },
		})
		assert.are.equal("hypothetical_experiment", sim.method)
		assert.is_true(sim.hypothetical)
		assert.is_false(sim.ruleVerified)
		assert.is_false(sim.probabilitiesKnown)
		assert.are.equal(1, #sim.outcomes)
		assert.is_true(sim.outcomes[1].hypothetical)
		assert.is_false(sim.outcomes[1].ruleVerified)
		assert.are.equal(essenceModId, sim.outcomes[1].modId)
		assert.is_true(#sim.limits > 0)
		assert.matches("not verified", table.concat(sim.assumptions, "; "))

		local unsupported = Crafting.Simulate(build, { raw = HYBRID_RAW, action = "runeforge" })
		assert.are.equal("unsupported", unsupported.method)
		assert.matches("Verisium", table.concat(unsupported.unsupported, "; "))
		assert.are.equal("unsupported", unsupported.ruleStatus)
	end)

	it("enumerates small spaces exactly, samples reproducibly and reports omitted outcomes and sampling error", function()
		local ringRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 1",
			"--------",
			"+15 to Strength",
		}, "\n")
		local exact = Crafting.Simulate(build, {
			raw = ringRaw,
			action = { id = "add_affix", side = "Prefix" },
			maxOutcomes = 50,
		})
		assert.are.equal("enumeration", exact.method)
		assert.is_false(exact.truncated)
		local total = 0
		for _, outcome in ipairs(exact.outcomes) do total = total + outcome.probability end
		assert.is_true(math.abs(total - 1) < 1e-6)

		local first = Crafting.Simulate(build, {
			raw = ringRaw,
			action = { id = "add_affix", side = "Prefix" },
			options = { samples = 200, seed = 7 },
			maxOutcomes = 50,
		})
		local second = Crafting.Simulate(build, {
			raw = ringRaw,
			action = { id = "add_affix", side = "Prefix" },
			options = { samples = 200, seed = 7 },
			maxOutcomes = 50,
		})
		assert.are.equal("sampling", first.method)
		assert.is_true(first.samplingError and first.samplingError.used)
		assert.are.equal(200, first.samplingError.samples)
		assert.are.equal(7, first.samplingError.seed)
		assert.is_true(first.samplingError.maxStandardError > 0)
		assert.are.equal(#first.outcomes, #second.outcomes)
		for index, outcome in ipairs(first.outcomes) do
			assert.are.equal(outcome.modId, second.outcomes[index].modId)
			assert.are.equal(outcome.probability, second.outcomes[index].probability)
		end

		local capped = Crafting.Simulate(build, {
			raw = ringRaw,
			action = { id = "add_affix", side = "Prefix" },
			maxOutcomes = 2,
		})
		assert.is_true(capped.truncated)
		assert.is_true(capped.omittedOutcomes.truncated)
		assert.is_true(capped.omittedOutcomes.omittedProbability > 0)
		assert.is_true(capped.omittedOutcomes.omittedProbability <= 1)
		assert.is_true(capped.remainingProbability > 0 and capped.remainingProbability <= 1)
	end)

	it("observes an item, replans and evaluates it through routes", function()
		local previous = table.concat({
			"Rarity: RARE",
			"Test Plate",
			"Fur Plate",
			"Item Level: 80",
			"Quality: 0",
			"--------",
			"17% increased Armour",
		}, "\n")
		local observed = table.concat({
			"Rarity: RARE",
			"Test Plate",
			"Fur Plate",
			"Item Level: 80",
			"Quality: 20",
			"--------",
			"17% increased Armour",
			"+15 to Strength",
		}, "\n")
		local observation = Crafting.Observe(build, { previous = previous, raw = observed })
		assert.is_true(observation.updated.changed)
		assert.are.equal(20, observation.updated.item.quality)
		assert.is_true(observation.updated.status.reachable)
		local added = false
		for _, change in ipairs(observation.changes) do
			if change.field == "affix" and change.change == "added" then added = true end
		end
		assert.is_true(added)

		local sim = Crafting.Simulate(build, {
			raw = observed,
			action = { id = "add_affix", side = "Prefix" },
			maxOutcomes = 50,
		})
		assert.is_true(#sim.outcomes > 0)
		local target = { modId = sim.outcomes[1].modId }
		local plan = Crafting.Plan(build, {
			raw = observed,
			plan = { action = "add_affix", side = "Prefix" },
			options = { maxOutcomes = 50 },
			target = target,
			prices = { add_affix = 1 },
			budget = 1,
		})
		assert.is_true(plan.successProbability > 0)
		assert.is_true(plan.costKnown)
		assert.are.equal(1, plan.expectedCost)
		assert.is_true(plan.withinBudget)
		local routes = Crafting.Routes(build, {
			raw = observed,
			target = target,
			maxSteps = 1,
			maxOutcomes = 50,
			maxStates = 100,
			maxTransitions = 200,
			prices = { add_affix = 1 },
			budget = 1,
		})
		assert.is_true(#routes.routes > 0)
		local route = routes.routes[1]
		assert.is_true(route.meetsTarget)
		assert.is_true(route.costKnown)
		assert.are.equal(1, route.cost)
		assert.is_true(route.withinBudget)
		assert.is_false(route.probabilityKnown)
		assert.is_true(#route.materials > 0)
	end)

	it("keeps predicted changes separate from observed changes", function()
		local previous = table.concat({
			"Rarity: RARE",
			"Test Plate",
			"Fur Plate",
			"Item Level: 80",
			"Quality: 0",
			"Sockets: S",
			"--------",
			"17% increased Armour",
			"+15 to maximum Life",
		}, "\n")
		local observed = table.concat({
			"Rarity: RARE",
			"Test Plate",
			"Fur Plate",
			"Item Level: 80",
			"Quality: 20",
			"Sockets: S",
			"--------",
			"17% increased Armour",
			"+15 to maximum Life",
		}, "\n")
		local result = Crafting.Observe(build, {
			previous = previous,
			raw = observed,
			prediction = {
				changes = {
					{ field = "quality", before = 0, after = 20 },
					{ field = "affix", change = "added", modId = "Strength3" },
				},
			},
		})
		assert.are.equal(1, #result.observedChanges)
		assert.are.equal("quality", result.observedChanges[1].field)
		assert.are.equal(2, #result.predictedChanges)
		assert.are.equal("affix", result.predictedChanges[2].field)
		assert.is_truthy(result.predictionComparison)
		assert.is_false(result.predictionComparison.matches)
		assert.are.equal(1, result.predictionComparison.matchedCount)
		assert.are.equal(1, #result.predictionComparison.unmatchedPredicted)
		assert.are.equal(0, #result.predictionComparison.unexpectedObserved)
		for _, change in ipairs(result.observedChanges) do
			assert.are_not.equal("Strength3", change.modId, "predicted affixes are not reported as observed")
		end
	end)

	it("continues a crafting plan from a text observation", function()
		local observedRaw = table.concat({
			"Rarity: RARE",
			"Test Plate",
			"Fur Plate",
			"Item Level: 80",
			"Quality: 20",
			"--------",
			"17% increased Armour",
		}, "\n")
		local observation = Crafting.Observe(build, { raw = observedRaw })
		assert.are.equal(20, observation.updated.item.quality)
		assert.are.equal(observation.updated.raw, observation.observed.raw)
		local sim = Crafting.Simulate(build, {
			raw = observedRaw,
			action = { id = "add_affix", side = "Prefix" },
			maxOutcomes = 20,
		})
		local target = { modId = sim.outcomes[1].modId }
		local planFromObserved = Crafting.Plan(build, {
			observed = observation.observed,
			plan = { action = "add_affix", side = "Prefix" },
			options = { maxOutcomes = 20 },
			target = target,
			prices = { add_affix = 1 },
			budget = 1,
		})
		assert.is_true(planFromObserved.successProbability > 0)
		assert.are.equal(1, planFromObserved.expectedCost)
		local planFromInitial = Crafting.Plan(build, {
			initialState = observation,
			plan = { action = "add_affix", side = "Prefix" },
			options = { maxOutcomes = 20 },
			target = target,
			prices = { add_affix = 1 },
			budget = 1,
		})
		assert.are.equal(planFromObserved.expectedCost, planFromInitial.expectedCost)
		assert.is_true(planFromInitial.successProbability > 0)
		local okEmpty, emptyError = pcall(Crafting.Observe, build, { })
		assert.is_false(okEmpty)
		assert.is_truthy(tostring(emptyError):find("observe needs", 1, true))
	end)

	it("verifies anoint recipes, materials, deterministic effect and costs from TreeData 1_0", function()
		local amuletRaw = table.concat({
			"Rarity: RARE",
			"Test Amulet",
			"Amber Amulet",
			"Item Level: 80",
			"--------",
			"+15 to Strength",
		}, "\n")
		local discovered = Crafting.Actions(build, { raw = amuletRaw })
		local anoint = findAction(discovered.actions, "anoint")
		assert.is_truthy(anoint)
		assert.is_true(anoint.supported)
		assert.is_true(anoint.eligible)
		assert.is_true(anoint.ruleVerified)
		assert.are.equal("verified", anoint.ruleStatus)
		assert.is_true(#anoint.evidence > 0)
		assert.are.equal(1, anoint.choices.maxSlots)
		local distilledPower, unnaturalResilience
		for _, node in ipairs(anoint.choices.notables) do
			if node.name == "Distilled Power" then distilledPower = node end
			if node.name == "Unnatural Resilience" then unnaturalResilience = node end
		end
		assert.is_truthy(distilledPower)
		assert.are.equal(4544, distilledPower.id)
		assert.are.same({ "Greed", "Guilt", "Despair" }, distilledPower.recipe)
		assert.are.equal(3, #distilledPower.materials)
		assert.are.equal("Diluted Liquid Greed", distilledPower.materials[1].name)
		assert.are.equal("Diluted Liquid Guilt", distilledPower.materials[2].name)
		assert.are.equal("Liquid Despair", distilledPower.materials[3].name)
		assert.is_truthy(unnaturalResilience)
		assert.are.same({ "Isolation", "Isolation", "Isolation" }, unnaturalResilience.recipe)
		assert.are.equal(1, #unnaturalResilience.materials)
		assert.are.equal("Concentrated Liquid Isolation", unnaturalResilience.materials[1].name)
		assert.are.equal(3, unnaturalResilience.materials[1].quantity)

		local rawBefore = amuletRaw
		local sim = Crafting.Simulate(build, {
			raw = amuletRaw,
			action = { id = "anoint", node = "Distilled Power" },
			prices = {
				["Diluted Liquid Greed"] = 1,
				["Diluted Liquid Guilt"] = 2,
				["Liquid Despair"] = 3,
			},
		})
		assert.is_true(sim.deterministic)
		assert.are.equal("deterministic", sim.method)
		assert.is_true(sim.probabilitiesKnown)
		assert.are.equal(1, #sim.outcomes)
		assert.are.equal(1, sim.outcomes[1].probability)
		assert.are.equal("Distilled Power", sim.notable.name)
		assert.are.equal("Allocates Distilled Power", sim.enchantLine)
		assert.are.equal(1, #sim.outcomes[1].item.allocatedNotables)
		assert.are.equal("Distilled Power", sim.outcomes[1].item.allocatedNotables[1])
		assert.matches("Allocates Distilled Power", sim.outcomes[1].item.raw)
		assert.are.equal(3, #sim.materials)
		assert.is_true(sim.costKnown)
		assert.are.equal(6, sim.cost)
		assert.is_nil(sim.costCurrency)

		local repeated = Crafting.Simulate(build, {
			raw = amuletRaw,
			action = { id = "anoint", nodeId = 4547 },
			prices = { ["Concentrated Liquid Isolation"] = 1.5 },
		})
		assert.is_true(repeated.deterministic)
		assert.are.equal(1, #repeated.materials)
		assert.are.equal(3, repeated.materials[1].quantity)
		assert.is_true(repeated.costKnown)
		assert.are.equal(4.5, repeated.cost)

		local missingPrice = Crafting.Simulate(build, {
			raw = amuletRaw,
			action = { id = "anoint", node = "Distilled Power" },
			prices = { ["Diluted Liquid Greed"] = 1 },
		})
		assert.is_false(missingPrice.costKnown)
		assert.is_nil(missingPrice.cost)

		local corruptRaw = amuletRaw .. "\nCorrupted"
		local corruptSim = Crafting.Simulate(build, { raw = corruptRaw, action = { id = "anoint", node = "Distilled Power" } })
		assert.are.equal("unsupported", corruptSim.method)
		assert.matches("corrupted", table.concat(corruptSim.unsupported, "; "))
		local nonAmulet = Crafting.Simulate(build, { raw = HYBRID_RAW, action = { id = "anoint", node = "Distilled Power" } })
		assert.are.equal("unsupported", nonAmulet.method)
		assert.matches("amulets", table.concat(nonAmulet.unsupported, "; "))
		local unknownNode = Crafting.Simulate(build, { raw = amuletRaw, action = { id = "anoint", node = "Not A Real Notable" } })
		assert.are.equal("unsupported", unknownNode.method)
		assert.matches("no anoint recipe node", table.concat(unknownNode.unsupported, "; "))

		local extraSlotsRaw = table.concat({
			"Rarity: RARE",
			"Test Amulet",
			"Amber Amulet",
			"Item Level: 80",
			"Can have 1 additional Instilled Modifier",
			"--------",
			"{enchant}Allocates Distilled Power",
			"+15 to Strength",
		}, "\n")
		local extraSlots = Crafting.Actions(build, { raw = extraSlotsRaw })
		assert.are.equal(2, findAction(extraSlots.actions, "anoint").choices.maxSlots)
		local slot2 = Crafting.Simulate(build, {
			raw = extraSlotsRaw,
			action = { id = "anoint", node = "Distilled Power", enchantSlot = 2 },
		})
		assert.is_true(slot2.deterministic)
		assert.are.equal(2, slot2.enchantSlot)
		assert.are.equal(2, #slot2.outcomes[1].item.allocatedNotables)
		assert.are.equal("Distilled Power", slot2.outcomes[1].item.allocatedNotables[1])
		assert.are.equal("Distilled Power", slot2.outcomes[1].item.allocatedNotables[2])
		local slot3 = Crafting.Simulate(build, {
			raw = extraSlotsRaw,
			action = { id = "anoint", node = "Distilled Power", enchantSlot = 3 },
		})
		assert.are.equal("unsupported", slot3.method)
		assert.matches("enchant slot 3", table.concat(slot3.unsupported, "; "))
	end)

	it("evaluates supplied anoint plans, target routes and observation reconciliation", function()
		local amuletRaw = table.concat({
			"Rarity: RARE",
			"Test Amulet",
			"Amber Amulet",
			"Item Level: 80",
			"--------",
			"+15 to Strength",
		}, "\n")
		local prices = {
			["Diluted Liquid Greed"] = 1,
			["Diluted Liquid Guilt"] = 2,
			["Liquid Despair"] = 3,
		}
		local plan = Crafting.Plan(build, {
			raw = amuletRaw,
			plan = { action = "anoint", node = "Distilled Power" },
			target = { notable = "Distilled Power" },
			prices = prices,
			budget = 6,
		})
		assert.is_true(plan.probabilitiesKnown)
		assert.are.equal("deterministic", plan.probabilityBasis)
		assert.are.equal(1, plan.successProbability)
		assert.is_true(plan.costKnown)
		assert.are.equal(6, plan.expectedCost)
		assert.is_true(plan.withinBudget)
		local materialRows = { }
		for _, row in ipairs(plan.materialConsumption) do materialRows[row.name] = row.expectedQuantity end
		assert.are.equal(1, materialRows["Diluted Liquid Greed"])
		assert.are.equal(1, materialRows["Diluted Liquid Guilt"])
		assert.are.equal(1, materialRows["Liquid Despair"])

		local over = Crafting.Plan(build, {
			raw = amuletRaw,
			plan = { action = "anoint", node = "Distilled Power" },
			target = { notable = "Distilled Power" },
			prices = prices,
			budget = 5,
		})
		assert.is_true(over.costKnown)
		assert.is_false(over.withinBudget)

		local routes = Crafting.Routes(build, {
			raw = amuletRaw,
			target = { notable = "Distilled Power" },
			maxSteps = 1,
			prices = prices,
			budget = 6,
		})
		assert.is_true(#routes.routes >= 1)
		local route = routes.routes[1]
		assert.is_true(route.meetsTarget)
		assert.is_true(route.costKnown)
		assert.are.equal(6, route.cost)
		assert.are.equal(3, #route.materials)
		local routeMaterials = { }
		for _, row in ipairs(route.materials) do routeMaterials[row.name] = row.expectedQuantity or row.quantity end
		assert.are.equal(1, routeMaterials["Diluted Liquid Greed"])
		assert.are.equal(1, routeMaterials["Diluted Liquid Guilt"])
		assert.are.equal(1, routeMaterials["Liquid Despair"])

		local amuletSim = Crafting.Simulate(build, {
			raw = amuletRaw,
			action = { id = "anoint", node = "Distilled Power" },
		})
		local observedRaw = amuletSim.outcomes[1].item.raw
		local observation = Crafting.Observe(build, {
			previous = amuletRaw,
			raw = observedRaw,
			predictedChanges = {
				{ field = "enchant", change = "added", after = "Allocates Distilled Power", slot = 1 },
			},
		})
		local enchantChange
		for _, change in ipairs(observation.observedChanges) do
			if change.field == "enchant" then enchantChange = change end
		end
		assert.is_truthy(enchantChange)
		assert.are.equal("added", enchantChange.change)
		assert.are.equal("Allocates Distilled Power", enchantChange.after)
		assert.are.equal(1, enchantChange.slot)
		assert.is_true(observation.predictionComparison.matches)

		local continuedPlan = Crafting.Plan(build, {
			observed = observation.observed,
			plan = { action = "anoint", node = "Unnatural Resilience" },
			target = { notable = "Unnatural Resilience" },
			prices = { ["Concentrated Liquid Isolation"] = 2 },
		})
		assert.are.equal(1, continuedPlan.successProbability)
		assert.are.equal(6, continuedPlan.expectedCost)
		assert.is_true(continuedPlan.outcomes[1].item.raw:find("Allocates Unnatural Resilience", 1, true) ~= nil)
		assert.is_nil(continuedPlan.outcomes[1].item.raw:find("Allocates Distilled Power", 1, true))

		local coverage = Crafting.Actions(build, { raw = amuletRaw }).ruleCoverage
		local foundAnoint = false
		for _, entry in ipairs(coverage.verified) do
			if entry.id == "anoint" then foundAnoint = true end
		end
		assert.is_true(foundAnoint)
		for _, entry in ipairs(coverage.unsupported) do
			assert.are_not.equal("anoint", entry.id)
		end
		local discovered = Crafting.Actions(build, { raw = HYBRID_RAW })
		assert.is_truthy(findAction(discovered.actions, "catalyst"))
		assert.is_truthy(findAction(discovered.actions, "artificer"))
		local simulateRune = Crafting.Simulate(build, {
			raw = HYBRID_RAW,
			action = { id = "quality" },
			prices = { ["Armourer's Scrap"] = 0.5 },
		})
		assert.is_true(simulateRune.deterministic)
		assert.is_true(simulateRune.costKnown)
		assert.are.equal(0.5, simulateRune.cost)
		assert.are.equal("Armourer's Scrap", simulateRune.materials[1].name)
		assert.is_false(simulateRune.materials[1].quantityKnown)
	end)

	it("models basic currency rules with spawn-weight odds and verified effects", function()
		local normalRaw = "Rarity: NORMAL\nTest Ring\nRuby Ring\nItem Level: 80\n--------"
		local magicRaw = "Rarity: MAGIC\nTest Ring\nRuby Ring\nItem Level: 80\n--------\n+15 to Strength"
		local prices = {
			["Orb of Transmutation"] = 1,
			["Orb of Alteration"] = 1,
			["Orb of Augmentation"] = 1,
			["Regal Orb"] = 2,
			["Exalted Orb"] = 5,
			["Chaos Orb"] = 4,
			["Orb of Annulment"] = 3,
		}
		local function simulate(raw, action, maxOutcomes)
			return Crafting.Simulate(build, { raw = raw, action = action, prices = prices, maxOutcomes = maxOutcomes or 5 })
		end
		local transmute = simulate(normalRaw, { id = "transmute" })
		assert.are.equal(0, #transmute.unsupported)
		assert.is_true(#transmute.outcomes > 0)
		assert.are.equal("MAGIC", transmute.outcomes[1].item.rarity)
		assert.is_true(transmute.outcomes[1].item.occupied.prefixes + transmute.outcomes[1].item.occupied.suffixes == 1)
		assert.are.equal("Orb of Transmutation", transmute.materials[1].name)
		assert.is_true(transmute.costKnown)
		assert.are.equal(1, transmute.cost)
		assert.are.equal("modeled_not_verified_game_odds", transmute.ruleStatus)

		local augment = simulate(magicRaw, { id = "augment", side = "Prefix" })
		assert.is_true(#augment.outcomes > 0)
		assert.are.equal("MAGIC", augment.outcomes[1].item.rarity)
		assert.is_true(augment.outcomes[1].item.occupied.prefixes + augment.outcomes[1].item.occupied.suffixes == 2)

		local regal = simulate(magicRaw, { id = "regal", side = "Prefix" })
		assert.is_true(#regal.outcomes > 0)
		assert.are.equal("RARE", regal.outcomes[1].item.rarity)
		assert.is_true(regal.outcomes[1].item.occupied.prefixes + regal.outcomes[1].item.occupied.suffixes == 2)

		local alter = simulate(magicRaw, { id = "alter" })
		assert.is_true(#alter.outcomes > 0)
		assert.are.equal("MAGIC", alter.outcomes[1].item.rarity)
		assert.is_true(alter.outcomes[1].item.occupied.prefixes + alter.outcomes[1].item.occupied.suffixes == 1)

		local exalt = simulate(HYBRID_RAW, { id = "exalt" })
		assert.is_true(#exalt.outcomes > 0)
		assert.is_true(exalt.outcomes[1].item.occupied.prefixes + exalt.outcomes[1].item.occupied.suffixes == 3)

		local annul = simulate(HYBRID_RAW, { id = "annul" })
		assert.is_true(#annul.outcomes > 0)
		assert.is_true(annul.outcomes[1].item.occupied.prefixes + annul.outcomes[1].item.occupied.suffixes == 1)

		local chaos = simulate(HYBRID_RAW, { id = "chaos" })
		assert.is_true(#chaos.outcomes > 0)
		assert.is_true(chaos.outcomes[1].item.occupied.prefixes + chaos.outcomes[1].item.occupied.suffixes == 2)

		local wrongRarity = simulate(magicRaw, { id = "transmute" })
		assert.are.equal("unsupported", wrongRarity.method)
		assert.matches("Normal item", table.concat(wrongRarity.unsupported, "; "))
	end)

	it("models fracture, sanctify, desecrate, emotion, catalyst, artificer and runeforge from repo data", function()
		local fourModRaw = table.concat({
			"Rarity: RARE",
			"Fracture Ring",
			"Ruby Ring",
			"Item Level: 80",
			"--------",
			"+15 to Strength",
			"+20 to Dexterity",
			"+25 to Intelligence",
			"+30 to maximum Life",
		}, "\n")
		local fracture = Crafting.Simulate(build, { raw = fourModRaw, action = { id = "fracture" }, maxOutcomes = "all" })
		assert.are.equal(0, #fracture.unsupported)
		assert.is_true(#fracture.outcomes >= 1)
		local fractured = false
		for _, affix in ipairs(fracture.outcomes[1].item.affixes) do
			if affix.fractured then fractured = true end
		end
		assert.is_true(fractured)
		assert.are.equal("Fracturing Orb", fracture.materials[1].name)

		local sanctify = Crafting.Simulate(build, {
			raw = HYBRID_RAW,
			action = { id = "sanctify", multipliers = { 0.8, 1.2, 0.9 } },
			prices = { ["Omen of Sanctification"] = 2, ["Divine Orb"] = 5 },
		})
		assert.are.equal(0, #sanctify.unsupported)
		assert.is_true(sanctify.outcomes[1].item.flags.sanctified)
		assert.is_true(sanctify.outcomes[1].properties.raw:find("Sanctified", 1, true) ~= nil)
		assert.are.equal(2, #sanctify.materials)
		assert.is_true(sanctify.costKnown)
		assert.are.equal(7, sanctify.cost)

		local desecrate = Crafting.Simulate(build, {
			raw = "Rarity: RARE\nTest Ring\nRuby Ring\nItem Level: 80\n--------\n+15 to Strength",
			action = { id = "desecrate" },
			maxOutcomes = 3,
		})
		assert.are.equal(0, #desecrate.unsupported)
		assert.is_true(#desecrate.outcomes > 0)
		assert.is_true(desecrate.outcomes[1].desecrated)
		assert.is_true(desecrate.outcomes[1].item.flags.desecrated)

		local jewelRaw = "Rarity: RARE\nEmotion Jewel\nRuby\nItem Level: 80\n--------\n15% increased Armour"
		local emotion = Crafting.Simulate(build, {
			raw = jewelRaw,
			action = { id = "emotion", emotion = "Diluted Liquid Ire" },
			maxOutcomes = 4,
		})
		assert.are.equal(0, #emotion.unsupported)
		assert.is_true(#emotion.outcomes > 0)
		assert.are.equal("JewelArmour", emotion.outcomes[1].modId)
		assert.is_true(emotion.outcomes[1].crafted)
		assert.are.equal("Diluted Liquid Ire", emotion.materials[1].name)

		local catalyst = Crafting.Simulate(build, {
			raw = fourModRaw,
			action = { id = "catalyst", catalyst = "Flesh", quality = 20 },
		})
		assert.are.equal(0, #catalyst.unsupported)
		assert.is_true(catalyst.outcomes[1].properties.raw:find("Catalyst: Flesh", 1, true) ~= nil)
		assert.is_true(catalyst.outcomes[1].properties.raw:find("CatalystQuality: 20", 1, true) ~= nil)
		assert.are.equal("Flesh Catalyst", catalyst.materials[1].name)
		assert.is_false(catalyst.materials[1].quantityKnown)
		assert.are.equal("partially_verified", catalyst.ruleStatus)

		local artificer = Crafting.Simulate(build, { raw = HYBRID_RAW, action = { id = "artificer" } })
		assert.are.equal(0, #artificer.unsupported)
		assert.are.equal(2, artificer.outcomes[1].properties.sockets)
		assert.are.equal("Artificer's Orb", artificer.materials[1].name)
		assert.are.equal("partially_verified", artificer.ruleStatus)

		local uniqueRaw = table.concat({
			"Rarity: UNIQUE",
			"Tidebreaker",
			"Pointed Maul",
			"Implicits: 1",
			"Grants Skill: Level 20 Anchor Drop",
			"Trigger Anchor Drop Skill when you Heavy Stun Rare and Unique Enemies",
		}, "\n")
		local runeforge = Crafting.Simulate(build, {
			raw = uniqueRaw,
			action = { id = "runeforge", baseTypeId = "Metadata/Items/Weapons/TwoHandWeapons/TwoHandMaces/FourTwoHandMaceVerisium9" },
		})
		assert.are.equal(0, #runeforge.unsupported)
		assert.is_true(#runeforge.outcomes == 1)
		assert.are.equal("Runeforged Pointed Maul", runeforge.outcomes[1].properties.base)
		assert.are.equal("partially_verified", runeforge.ruleStatus)
	end)

	it("uses distinct catalyst currency names and enforces crafted and sanctified state rules", function()
		local ringRaw = table.concat({
			"Rarity: RARE",
			"Test Ring",
			"Ruby Ring",
			"Item Level: 80",
			"--------",
			"+15 to Strength",
		}, "\n")
		local jewelRaw = table.concat({
			"Rarity: RARE",
			"Emotion Jewel",
			"Ruby",
			"Item Level: 80",
			"--------",
			"15% increased Armour",
		}, "\n")
		local ringActions = Crafting.Actions(build, { raw = ringRaw })
		local ringCatalyst = findAction(ringActions.actions, "catalyst")
		assert.are.equal("Catalyst", ringCatalyst.materials[1].name)
		assert.is_false(ringCatalyst.materials[1].quantityKnown)
		local jewelActions = Crafting.Actions(build, { raw = jewelRaw })
		local jewelCatalyst = findAction(jewelActions.actions, "catalyst")
		assert.are.equal("Refined Catalyst", jewelCatalyst.materials[1].name)
		assert.is_false(jewelCatalyst.materials[1].quantityKnown)

		local ringSim = Crafting.Simulate(build, {
			raw = ringRaw,
			action = { id = "catalyst", catalyst = "Flesh", quality = 20 },
		})
		assert.are.equal("Flesh Catalyst", ringSim.materials[1].name)
		local jewelSim = Crafting.Simulate(build, {
			raw = jewelRaw,
			action = { id = "catalyst", catalyst = "Flesh", quality = 20 },
		})
		assert.are.equal(0, #jewelSim.unsupported)
		assert.are.equal("Refined Flesh Catalyst", jewelSim.materials[1].name)
		assert.is_true(jewelSim.outcomes[1].properties.raw:find("Catalyst: Flesh", 1, true) ~= nil)

		local craftedRingRaw = "Rarity: RARE\nTest Ring\nRuby Ring\nItem Level: 80\nCrafted: true\n--------\n+15 to Strength"
		local craftedCatalyst = Crafting.Simulate(build, {
			raw = craftedRingRaw,
			action = { id = "catalyst", catalyst = "Flesh", quality = 10 },
		})
		assert.are.equal("unsupported", craftedCatalyst.method)
		assert.matches("crafted", table.concat(craftedCatalyst.unsupported, "; "))

		local craftedBodyRaw = "Rarity: RARE\nTest Plate\nFur Plate\nItem Level: 80\nCrafted: true\nQuality: 0\nSockets: S\nRune: None\n--------\n17% increased Armour"
		local craftedArtificer = Crafting.Simulate(build, { raw = craftedBodyRaw, action = { id = "artificer" } })
		assert.are.equal("unsupported", craftedArtificer.method)
		assert.matches("crafted", table.concat(craftedArtificer.unsupported, "; "))

		local craftedUniqueRaw = table.concat({
			"Rarity: UNIQUE",
			"Tidebreaker",
			"Pointed Maul",
			"Crafted: true",
			"Implicits: 1",
			"Grants Skill: Level 20 Anchor Drop",
		}, "\n")
		-- Item.lua clears the crafted flag for non-MAGIC/RARE rarities while parsing,
		-- so set it on the parsed unique item to cover the defensive simulation guard.
		local craftedUnique = rawItem(craftedUniqueRaw)
		assert.is_false(craftedUnique.crafted)
		craftedUnique.crafted = true
		local craftedRuneforge = Crafting.Simulate(build, {
			item = craftedUnique,
			action = { id = "runeforge", baseTypeId = "Metadata/Items/Weapons/TwoHandWeapons/TwoHandMaces/FourTwoHandMaceVerisium9" },
		})
		assert.are.equal("unsupported", craftedRuneforge.method)
		assert.matches("crafted", table.concat(craftedRuneforge.unsupported, "; "))

		local sanctifiedQuality = Crafting.Simulate(build, {
			raw = HYBRID_RAW .. "\nSanctified",
			action = "quality",
		})
		assert.are.equal("unsupported", sanctifiedQuality.method)
		assert.matches("sanctified", table.concat(sanctifiedQuality.unsupported, "; "))
	end)

	it("quotes caller-supplied legal and illegal crafting routes without probabilities", function()
		local discovered = Crafting.Actions(build, { raw = HYBRID_RAW })
		local runeAction = findAction(discovered.actions, "rune")
		assert.is_truthy(runeAction)
		local runeName = runeAction.choices.runes[1].name

		local quote = Crafting.Quote(build, {
			raw = HYBRID_RAW,
			route = { { id = "rune", rune = runeName, socket = 1 } },
			prices = {
				["Fur Plate"] = { amount = 2, currency = "exalted" },
				[runeName] = { amount = 3, currency = "exalted" },
			},
			currency = "exalted",
			attempts = 3,
			buyPrice = { amount = 20, currency = "exalted" },
			slot = "Body Armour",
			stat = "Armour",
		})
		assert.is_true(quote.route.valid)
		assert.are.equal(1, quote.route.stepCount)
		assert.are.equal(1, #quote.steps)
		assert.is_true(quote.steps[1].legal)
		assert.is_true(quote.steps[1].supported)
		assert.are.equal("verified", quote.steps[1].ruleStatus)
		assert.is_true(#quote.steps[1].evidence > 0)
		assert.are.equal(0, #quote.steps[1].reasons)
		assert.is_true(quote.costKnown)
		assert.is_true(quote.costPerAttempt.known)
		assert.are.equal(5, quote.costPerAttempt.amount)
		assert.are.equal("exalted", quote.costPerAttempt.currency)
		assert.is_true(quote.totalCost.known)
		assert.are.equal(15, quote.totalCost.amount)
		assert.are.equal(3, quote.totalCost.attempts)
		assert.are.equal(3, quote.attempts)
		assert.are.equal(0, #quote.costUnknownReasons)
		assert.is_false(quote.outcomeGuaranteed)
		assert.is_string(quote.guaranteeNote)
		assert.matches("no outcome is guaranteed", quote.guaranteeNote)
		assert.matches("does not guarantee", quote.totalCost.note)
		assert.is_true(quote.buyComparison.supplied)
		assert.is_true(quote.buyComparison.comparable)
		assert.are.equal("craft", quote.buyComparison.cheaper)
		assert.is_true(quote.buyComparison.craftingCheaper)
		assert.is_false(quote.buyComparison.buyCheaper)
		assert.are.equal(-5, quote.buyComparison.difference)
		assert.are.equal("exalted", quote.buyComparison.currency)
		assertNoProbabilityFields(quote)

		local engineQuote = ok({ cmd = "craft.quote", raw = HYBRID_RAW, route = { { id = "rune", rune = runeName, socket = 1 } }, prices = { ["Fur Plate"] = 2, [runeName] = 3 }, attempts = 2 })
		assert.is_true(engineQuote.costKnown)
		assert.are.equal(10, engineQuote.totalCost.amount)

		local corruptRaw = HYBRID_RAW .. "\nCorrupted"
		local bad = Crafting.Quote(build, {
			raw = corruptRaw,
			route = { { id = "corrupt" }, { id = "quality", targetQuality = 20 } },
			prices = { ["Fur Plate"] = 1, ["Vaal Orb"] = 1, ["Armourer's Scrap"] = 1 },
		})
		assert.is_false(bad.route.valid)
		assert.is_false(bad.steps[1].legal)
		assert.is_false(bad.steps[1].supported)
		assert.are.equal("unsupported", bad.steps[1].ruleStatus)
		assert.is_true(#bad.steps[1].reasons > 0)
		assert.is_true(#bad.steps[1].missingEvidence > 0)
		assert.is_false(bad.steps[2].legal)
		assert.matches("corrupted", table.concat(bad.steps[2].reasons, "; "))
		assert.is_false(bad.costKnown)
		assert.is_false(bad.totalCost.known)
		assert.is_nil(bad.totalCost.amount)
		assert.matches("not legal or supported", table.concat(bad.costUnknownReasons, "; "))
		assertNoProbabilityFields(bad)

		local invalidRune = Crafting.Quote(build, {
			raw = HYBRID_RAW,
			route = { { id = "rune", rune = "Not A Real Rune", socket = 1 } },
			prices = { ["Fur Plate"] = 1, ["Not A Real Rune"] = 1 },
		})
		assert.is_false(invalidRune.steps[1].legal)
		assert.is_true(invalidRune.steps[1].supported)
		assert.matches("not valid", table.concat(invalidRune.steps[1].reasons, "; "))
		assert.is_false(invalidRune.costKnown)
		assertNoProbabilityFields(invalidRune)
	end)

	it("keeps unknown prices and unknown material quantities unknown in quotes", function()
		local discovered = Crafting.Actions(build, { raw = HYBRID_RAW })
		local runeName = findAction(discovered.actions, "rune").choices.runes[1].name

		local missingBase = Crafting.Quote(build, {
			raw = HYBRID_RAW,
			route = { { id = "rune", rune = runeName, socket = 1 } },
			prices = { [runeName] = { amount = 3, currency = "exalted" } },
			currency = "exalted",
		})
		assert.is_false(missingBase.costKnown)
		assert.is_false(missingBase.costPerAttempt.known)
		assert.is_nil(missingBase.costPerAttempt.amount)
		assert.is_false(missingBase.totalCost.known)
		assert.is_nil(missingBase.totalCost.amount)
		assert.matches("no price for base", table.concat(missingBase.costUnknownReasons, "; "))

		local unknownMaterialPrice = Crafting.Quote(build, {
			raw = HYBRID_RAW,
			route = { { id = "rune", rune = runeName, socket = 1 } },
			prices = {
				["Fur Plate"] = { amount = 2, currency = "exalted" },
				[runeName] = { known = false, currency = "exalted", reason = "no listing" },
			},
			currency = "exalted",
		})
		assert.is_false(unknownMaterialPrice.costKnown)
		assert.is_nil(unknownMaterialPrice.totalCost.amount)
		assert.matches("no listing", table.concat(unknownMaterialPrice.costUnknownReasons, "; "))

		local unknownQuantity = Crafting.Quote(build, {
			raw = HYBRID_RAW,
			route = { { id = "quality", targetQuality = 20 } },
			prices = {
				["Fur Plate"] = { amount = 2, currency = "exalted" },
				["Armourer's Scrap"] = { amount = 1, currency = "exalted" },
			},
			currency = "exalted",
		})
		assert.is_true(unknownQuantity.steps[1].legal)
		assert.is_false(unknownQuantity.steps[1].materials[1].quantityKnown)
		assert.is_nil(unknownQuantity.steps[1].materials[1].quantity)
		assert.is_false(unknownQuantity.steps[1].costKnown)
		assert.is_false(unknownQuantity.costKnown)
		assert.is_nil(unknownQuantity.totalCost.amount)
		assert.matches("quantity is unknown", table.concat(unknownQuantity.costUnknownReasons, "; "))
		assertNoProbabilityFields(unknownQuantity)

		local explicitZero = Crafting.Quote(build, {
			raw = HYBRID_RAW,
			route = { { id = "rune", rune = runeName, socket = 1 } },
			prices = { ["Fur Plate"] = 0, [runeName] = 0 },
		})
		assert.is_true(explicitZero.costKnown)
		assert.are.equal(0, explicitZero.totalCost.amount)
	end)

	it("compares buy prices only in the same currency or through observed conversion rates", function()
		local discovered = Crafting.Actions(build, { raw = HYBRID_RAW })
		local runeName = findAction(discovered.actions, "rune").choices.runes[1].name
		local baseRequest = {
			raw = HYBRID_RAW,
			route = { { id = "rune", rune = runeName, socket = 1 } },
			prices = {
				["Fur Plate"] = { amount = 2, currency = "exalted" },
				[runeName] = { amount = 3, currency = "exalted" },
			},
			currency = "exalted",
		}
		local function quote(extra)
			local request = { }
			for key, value in pairs(baseRequest) do request[key] = value end
			for key, value in pairs(extra or { }) do request[key] = value end
			return Crafting.Quote(build, request)
		end
		local one = quote()
		assert.are.equal(1, one.attempts)
		assert.are.equal(5, one.totalCost.amount)
		assert.is_false(one.buyComparison.comparable)
		assert.is_nil(one.buyComparison.cheaper)
		assert.matches("no buy price supplied", table.concat(one.buyComparison.reasons, "; "))

		local retried = quote({ retries = 4 })
		assert.are.equal(4, retried.attempts)
		assert.are.equal(5, retried.costPerAttempt.amount)
		assert.are.equal(20, retried.totalCost.amount)

		local buyCheaper = quote({ attempts = 1, buyPrice = { amount = 4, currency = "exalted" } })
		assert.is_true(buyCheaper.buyComparison.comparable)
		assert.are.equal("buy", buyCheaper.buyComparison.cheaper)
		assert.is_true(buyCheaper.buyComparison.buy)
		assert.is_false(buyCheaper.buyComparison.craft)
		assert.is_true(buyCheaper.buyComparison.buyCheaper)
		assert.is_false(buyCheaper.buyComparison.craftingCheaper)
		assert.are.equal(1, buyCheaper.buyComparison.difference)

		local mixed = quote({ buyPrice = { amount = 12, currency = "chaos" } })
		assert.is_true(mixed.costKnown)
		assert.is_false(mixed.buyComparison.comparable)
		assert.is_nil(mixed.buyComparison.cheaper)
		assert.is_nil(mixed.buyComparison.buyCheaper)
		assert.matches("no observed conversion rate", table.concat(mixed.buyComparison.reasons, "; "))

		local converted = quote({
			buyPrice = { amount = 12, currency = "chaos" },
			currencyRates = { { from = "exalted", to = "chaos", rate = 2, source = "fixture", observedAt = 1700000000 } },
		})
		assert.is_true(converted.buyComparison.comparable)
		assert.are.equal("craft", converted.buyComparison.cheaper)
		assert.are.equal("chaos", converted.buyComparison.currency)
		assert.are.equal(10, converted.buyComparison.costAmount)
		assert.are.equal(-2, converted.buyComparison.difference)
		assert.are.equal(1, #converted.buyComparison.conversions)
		assert.are.equal("fixture", converted.buyComparison.conversions[1].source)
		assert.are.equal(1, #converted.conversionProvenance)
		assert.are.equal("fixture", converted.conversionProvenance[1].source)

		local unknownBuy = quote({ buyPrice = { known = false, reason = "no market price" } })
		assert.is_false(unknownBuy.buyComparison.comparable)
		assert.is_nil(unknownBuy.buyComparison.cheaper)
		assert.matches("no market price", table.concat(unknownBuy.buyComparison.reasons, "; "))
		assertNoProbabilityFields(converted)
	end)

	it("evaluates caller-supplied outcome items through PoB and reports invalid outcomes per row", function()
		local RING_A = "Rarity: RARE\nDispatch Ring A\nGold Ring\nImplicits: 0\n+80 to maximum Life"
		local RING_B = "Rarity: RARE\nDispatch Ring B\nGold Ring\nImplicits: 0\n+150 to maximum Life\n+30% to Fire Resistance"
		local baseRing = "Rarity: RARE\nQuote Ring\nGold Ring\nItem Level: 80\n--------\n+50 to maximum Life"
		local quote = Crafting.Quote(build, {
			raw = baseRing,
			slot = "Ring 1",
			route = { { id = "quality", targetQuality = 20 } },
			prices = { ["Gold Ring"] = 1, ["Armourer's Scrap"] = 1 },
			outcomes = { RING_A, { raw = RING_B }, "this is not an item" },
			stat = "Life",
		})
		assert.are.equal(3, #quote.outcomes)
		local first, second, third = quote.outcomes[1], quote.outcomes[2], quote.outcomes[3]
		assert.is_true(first.valid)
		assert.is_true(first.evaluated)
		assert.are.equal("Ring 1", first.slot)
		assert.are.equal("Life", first.stat)
		assert.is_number(first.value)
		assert.is_number(first.delta)
		assert.is_true(math.abs(first.delta - (first.value - quote.outcomeEvaluation.base)) < 1e-6)
		assert.are.equal(first.value, first.metrics.Life)
		assert.are.equal(first.delta, first.deltas.Life)
		assert.is_table(first.status)
		assert.is_table(first.item)
		assert.is_true(second.valid)
		assert.is_true(second.evaluated)
		assert.is_true(second.value > first.value)
		assert.is_true(second.delta > first.delta)
		assert.is_false(third.valid)
		assert.is_false(third.evaluated)
		assert.is_string(third.error)
		assert.is_true(#third.error > 0)
		assert.are.equal("invalid", third.status.validity)
		assert.are.equal(2, quote.outcomeEvaluation.evaluated)
		assert.are.equal(1, quote.outcomeEvaluation.invalid)
		assert.are.equal(3, quote.outcomeEvaluation.total)
		assert.is_true(quote.outcomeEvaluation.hypothetical)
		assert.is_table(quote.outcomeEvaluation.scenario)
		assertNoProbabilityFields(quote)
	end)

	it("accepts a fresh base selector and prices currencies for the supplied route", function()
		local quote = Crafting.Quote(build, {
			base = "Gold Ring",
			itemLevel = 80,
			route = { { id = "transmute" } },
			prices = {
				["Gold Ring"] = { amount = 1.5, currency = "exalted" },
				["Orb of Transmutation"] = { amount = 0.5, currency = "exalted" },
			},
			currency = "exalted",
			attempts = 2,
			buyPrice = { amount = 3, currency = "exalted" },
		})
		assert.are.equal("Gold Ring", quote.item.base)
		assert.are.equal("NORMAL", quote.item.rarity)
		assert.are.equal(80, quote.item.itemLevel)
		assert.is_true(quote.steps[1].legal)
		assert.is_true(quote.steps[1].supported)
		assert.are.equal("Orb of Transmutation", quote.steps[1].materials[1].name)
		assert.is_true(quote.steps[1].materials[1].quantityKnown)
		assert.is_true(quote.costKnown)
		assert.are.equal(2, quote.costPerAttempt.amount)
		assert.are.equal(4, quote.totalCost.amount)
		assert.is_true(quote.buyComparison.comparable)
		assert.are.equal("buy", quote.buyComparison.cheaper)
		assert.is_true(quote.buyComparison.buyCheaper)
		assertNoProbabilityFields(quote)

		local sequential = Crafting.Quote(build, {
			base = "Gold Ring",
			itemLevel = 80,
			route = { { id = "transmute" }, { id = "regal" } },
			prices = {
				["Gold Ring"] = 1,
				["Orb of Transmutation"] = 1,
				["Regal Orb"] = 1,
			},
			currency = "exalted",
		})
		assert.is_true(sequential.steps[1].legal)
		assert.is_true(sequential.steps[2].legal)
		assert.is_true(sequential.costKnown)
		assert.are.equal(3, sequential.costPerAttempt.amount)
		assertNoProbabilityFields(sequential)
	end)

	it("prefers an explicit base over the comparison slot and validates transmute without item level", function()
		ok({ cmd = "items.equip", raw = "Rarity: RARE\nEquipped Ring\nSapphire Ring\nImplicits: 0", slot = "Ring 1" })
		local quote = Crafting.Quote(build, {
			base = "Gold Ring",
			itemLevel = 80,
			slot = "Ring 1",
			route = { { id = "transmute" } },
			prices = { ["Gold Ring"] = 1, ["Orb of Transmutation"] = 1 },
			currency = "exalted",
		})
		assert.are.equal("Gold Ring", quote.item.base)
		assert.are.equal("NORMAL", quote.item.rarity)
		assert.is_true(quote.route.valid)
		assert.is_true(quote.steps[1].legal)
		assert.is_true(quote.costKnown)
		assert.are.equal(2, quote.costPerAttempt.amount)
		assertNoProbabilityFields(quote)

		local noLevel = Crafting.Quote(build, {
			base = "Gold Ring",
			route = { { id = "transmute" } },
			prices = {
				["Gold Ring"] = { amount = 1.5, currency = "exalted" },
				["Orb of Transmutation"] = { amount = 0.5, currency = "exalted" },
			},
			currency = "exalted",
		})
		assert.is_nil(noLevel.item.itemLevel)
		assert.is_true(noLevel.route.valid)
		assert.is_true(noLevel.steps[1].legal)
		assert.is_true(noLevel.steps[1].supported)
		assert.are.equal(0, #noLevel.steps[1].reasons)
		assert.is_true(noLevel.costKnown)
		assert.are.equal(2, noLevel.costPerAttempt.amount)
		assertNoProbabilityFields(noLevel)

		local noLevelAffix = Crafting.Quote(build, {
			base = "Gold Ring",
			rarity = "RARE",
			route = { { id = "add_affix", side = "Prefix" } },
			prices = { ["Gold Ring"] = 1, add_affix = 2 },
			currency = "exalted",
		})
		assert.is_nil(noLevelAffix.item.itemLevel)
		assert.is_true(noLevelAffix.route.valid)
		assert.is_true(noLevelAffix.steps[1].legal)
		assert.is_true(noLevelAffix.steps[1].supported)
		assert.are.equal("modeled_not_verified_game_odds", noLevelAffix.steps[1].ruleStatus)
		assert.is_true(noLevelAffix.costKnown)
		assert.are.equal(3, noLevelAffix.costPerAttempt.amount)
		assertNoProbabilityFields(noLevelAffix)
	end)

	it("prices omen and currency materials in lightweight quotes", function()
		local quote = Crafting.Quote(build, {
			raw = HYBRID_RAW,
			route = { { id = "sanctify", multipliers = { 0.8 } } },
			prices = {
				["Fur Plate"] = { amount = 1, currency = "exalted" },
				["Omen of Sanctification"] = { amount = 2, currency = "exalted" },
				["Divine Orb"] = { amount = 5, currency = "exalted" },
			},
			currency = "exalted",
			attempts = 2,
		})
		assert.is_true(quote.route.valid)
		assert.is_true(quote.steps[1].legal)
		local names = { }
		for _, material in ipairs(quote.steps[1].materials) do names[material.name] = true end
		assert.is_true(names["Omen of Sanctification"])
		assert.is_true(names["Divine Orb"])
		assert.is_true(quote.costKnown)
		assert.are.equal(8, quote.costPerAttempt.amount)
		assert.are.equal(16, quote.totalCost.amount)
		assertNoProbabilityFields(quote)
	end)
end)
