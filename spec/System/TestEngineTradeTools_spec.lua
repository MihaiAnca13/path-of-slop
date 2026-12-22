-- Fork feature: Ext/Engine trade query building, listing conversion and owned resources.
describe("Engine trade tools and owned resources", function()
	local dkjson = require("dkjson")
	local Engine, Trade, Market
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(tbl)
		local answer = request(tbl)
		assert.is_true(answer.ok, answer.error)
		return answer
	end

	local RARE_RING = "Rarity: RARE\nTest Band\nGold Ring\nImplicits: 0\n+100 to maximum Life\n+30% to Fire Resistance"

	local function findFilterId(list, predicate)
		for _, row in ipairs(list or { }) do
			if (#(row.ids or { }) > 0 and (not predicate or predicate(row))) then
				return row
			end
		end
	end

	local function findStatFilter(query, id)
		for _, group in ipairs(query.stats or { }) do
			for _, filter in ipairs(group.filters or { }) do
				if filter.id == id then return filter, group end
			end
		end
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		Trade = LoadModule("Ext/Engine/Trade")
		Market = LoadModule("Ext/Engine/Market")
		ok({ cmd = "load", file = FIXTURE, name = "Trade fixture" })
	end)

	it("keeps the existing trade.build search shape", function()
		local search = ok({ cmd = "trade.build", slot = "Weapon 1", league = "Standard" })
		assert.are.equal("Weapon 1", search.slot)
		assert.is_truthy(search.url:find("trade2/search/poe2/Standard/", 1, true))
		assert.is_true(#search.filters > 0)
		assert.is_table(search.query)
		assert.is_table(search.warnings)
		assert.is_table(search.criteria)
		assert.are.equal("Standard", search.criteria.league)
	end)

	it("builds a query from explicit criteria alone", function()
		local search = Trade.Build(nil, {
			criteria = {
				league = "Standard",
				category = "accessory.ring",
				rarity = "nonunique",
				ilvl = { min = 80, max = 84 },
				price = { currency = "exalted", max = 5 },
				stats = {
					{ id = "explicit.stat_life", min = 50, text = "+50 to maximum Life" },
					{ id = "explicit.stat_fire_res", min = 30, max = 40 },
				},
			},
		})
		local q = search.query
		assert.are.equal("accessory.ring", q.filters.type_filters.filters.category.option)
		assert.are.equal("nonunique", q.filters.type_filters.filters.rarity.option)
		assert.are.equal(80, q.filters.misc_filters.filters.ilvl.min)
		assert.are.equal(84, q.filters.misc_filters.filters.ilvl.max)
		assert.are.equal("exalted", q.filters.trade_filters.filters.price.option)
		assert.are.equal(5, q.filters.trade_filters.filters.price.max)
		local life, group = findStatFilter(q, "explicit.stat_life")
		assert.are.equal(50, life.value.min)
		assert.are.equal("and", group.type)
		local res = findStatFilter(q, "explicit.stat_fire_res")
		assert.are.equal(30, res.value.min)
		assert.are.equal(40, res.value.max)
		assert.are.equal(2, #search.filters)
		assert.are.equal("criteria", search.filters[1].source)
		assert.is_truthy(search.url:find("trade2/search/poe2/Standard/", 1, true))
		assert.are.equal("accessory.ring", search.criteria.category)
	end)

	it("builds similar searches with any-mod counts and editable filters", function()
		local any = Trade.Build(build, {
			slot = "Ring 1",
			raw = RARE_RING,
			league = "Standard",
			similar = { match = "any", minMatches = 2 },
		})
		local countGroup
		for _, group in ipairs(any.query.stats) do
			if group.type == "count" and group.value and group.value.min == 2 then countGroup = group end
		end
		assert.is_truthy(countGroup, "an any-mod query uses a count group with minMatches")
		assert.is_true(#countGroup.filters >= 1)

		local base = Trade.Build(build, { slot = "Ring 1", raw = RARE_RING, league = "Standard" })
		local editable = assert(findFilterId(base.filters))
		local edited = Trade.Build(build, {
			slot = "Ring 1",
			raw = RARE_RING,
			league = "Standard",
			filterEdits = { { index = editable.index, min = 77 } },
		})
		local row = edited.filters[editable.index]
		assert.are.equal(77, row.min)
		assert.are.equal(77, row.value.min)
		local filter = findStatFilter(edited.query, row.ids[1])
		assert.are.equal(77, filter.value.min)

		local removed = Trade.Build(build, {
			slot = "Ring 1",
			raw = RARE_RING,
			league = "Standard",
			filterEdits = { { id = editable.ids[1], remove = true } },
		})
		local removedRow
		for _, entry in ipairs(removed.filters) do
			if entry.index == editable.index then removedRow = entry end
		end
		assert.is_false(removedRow.enabled)
		assert.is_true(removedRow.removed)
		assert.is_nil(findStatFilter(removed.query, editable.ids[1]))
	end)

	it("derives weighted similar filters from the build calculation", function()
		local weighted = Trade.Build(build, {
			slot = "Ring 1",
			raw = RARE_RING,
			league = "Standard",
			stat = "Life",
			similar = { match = "weighted", minWeight = 1 },
		})
		assert.are.equal("weight", weighted.query.stats[1].type)
		assert.are.equal(1, weighted.query.stats[1].value.min)
		assert.is_true(#weighted.query.stats[1].filters >= 1)
		assert.is_table(weighted.statWeights)
		assert.are.equal("Life", weighted.statWeights[1].stat)
		local weightedRow
		for _, row in ipairs(weighted.filters) do
			if row.weight ~= nil then weightedRow = row; break end
		end
		assert.is_truthy(weightedRow)
		assert.is_number(weightedRow.weight)
		assert.is_true(weightedRow.weight > 0)
		-- An explicit stat weight list changes the weights and keeps minWeight from the request
		local custom = Trade.Build(build, {
			slot = "Ring 1",
			raw = RARE_RING,
			league = "Standard",
			similar = { match = "weighted", minWeight = 5 },
			statWeights = { { stat = "Life", weightMult = 2 } },
		})
		assert.are.equal(5, custom.query.stats[1].value.min)
		assert.are.equal(2, custom.statWeights[1].weightMult)
	end)

	it("converts trade API listings to inspectable item text with prices and availability", function()
		local result = Trade.Listings(nil, {
			league = "Standard",
			queryId = "qid123",
			listings = {
				{
					id = "item1",
					listing = {
						indexed = "2026-12-22T10:00:00Z",
						account = { name = "seller" },
						price = { amount = 5, currency = "exalted", type = "~price" },
						whisper = "hi",
					},
					item = {
						rarity = "Rare",
						name = "Doom Loop",
						typeLine = "Gold Ring",
						baseType = "Gold Ring",
						ilvl = 80,
						properties = { { name = "Quality", values = { { "+20%", 0 } } } },
						implicitMods = { { description = "+10 to all Attributes" } },
						explicitMods = {
							{ description = "+100 to maximum Life" },
							{ description = "+30% to Fire Resistance" },
						},
						corrupted = false,
					},
				},
				{
					id = "item2",
					listing = { account = { name = "other" } },
					item = {
						rarity = "Rare",
						name = "Plain Loop",
						typeLine = "Gold Ring",
						baseType = "Gold Ring",
						ilvl = 75,
						explicitMods = { { description = "+50 to maximum Life" } },
					},
				},
				{
					id = "item3",
					listing = { price = { amount = 1, currency = "exalted" } },
					item = { name = "Broken" },
				},
			},
		})
		assert.is_table(result.rows)
		assert.are.equal(3, #result.rows)
		assert.is_table(result.warnings)
		local priced = result.rows[1]
		assert.is_true(priced.parsed)
		assert.are.equal("Doom Loop", priced.name)
		assert.are.equal("Gold Ring", priced.base)
		assert.are.equal("RARE", priced.rarity)
		assert.is_true(priced.priceKnown)
		assert.is_false(priced.unpriced)
		assert.are.equal(5, priced.price.amount)
		assert.are.equal("exalted", priced.price.currency)
		assert.are.equal("exalted", priced.currency)
		assert.are.equal("seller", priced.availability.account)
		assert.are.equal("2026-12-22T10:00:00Z", priced.availability.indexed)
		assert.is_truthy(priced.listingLink:find("/qid123/item1", 1, true))
		assert.is_truthy(priced.text:find("Rarity: RARE", 1, true))
		assert.is_truthy(priced.text:find("Doom Loop", 1, true))
		assert.is_truthy(priced.text:find("+100 to maximum Life", 1, true))
		assert.is_truthy(priced.text:find("Quality: 20", 1, true))
		assert.is_truthy(priced.text:find("Implicits: 1", 1, true))
		assert.are.equal("+100 to maximum Life", priced.affixes.explicit[1])
		local parsed = new("Item"):Item(priced.text)
		assert.is_truthy(parsed.base)
		assert.are.equal("Gold Ring", parsed.baseName)
		assert.is_true(#parsed.explicitModLines >= 2)

		local unpriced = result.rows[2]
		assert.is_true(unpriced.unpriced)
		assert.is_false(unpriced.priceKnown)
		assert.is_nil(unpriced.price)
		assert.is_truthy(unpriced.listingLink:find("/qid123/item2", 1, true))

		local broken = result.rows[3]
		assert.is_false(broken.parsed)
		assert.is_truthy(broken.error:find("no typeLine", 1, true))
		assert.is_table(broken.missing)
		local missingType, missingRarity
		for _, name in ipairs(broken.missing) do
			if name == "typeLine" then missingType = true end
			if name == "rarity" then missingRarity = true end
		end
		assert.is_true(missingType)
		assert.is_true(missingRarity)
		local warned = false
		for _, warning in ipairs(result.warnings) do
			if warning:find("no typeLine", 1, true) then warned = true end
		end
		assert.is_true(warned)
	end)

	it("reports owned resources from supplied stash, currency, shared items and the build", function()
		local file = os.tmpname()
		local settings = io.open(file, "w")
		settings:write('<?xml version="1.0" encoding="UTF-8"?>\n<PathOfBuilding2><SharedItems><Item>Rarity: RARE\nShared Band\nGold Ring\nImplicits: 0\n+50 to maximum Life</Item></SharedItems></PathOfBuilding2>\n')
		settings:close()
		local owned = Market.Owned(build, {
			stash = {
				{
					name = "Main",
					items = {
						{ raw = "Rarity: RARE\nStash Band\nGold Ring\nImplicits: 0\n+40 to maximum Life" },
						{ name = "Exalted Orb", typeLine = "Exalted Orb", frameType = 5, stackSize = 4 },
					},
				},
			},
			items = { "Rarity: RARE\nImported Band\nGold Ring\nImplicits: 0\n+20 to maximum Life" },
			currency = { { name = "Exalted Orb", amount = 12 }, { name = "Divine Orb" } },
			sharedFile = file,
		})
		os.remove(file)
		assert.is_table(owned.items)
		assert.is_table(owned.spareItems)
		assert.is_table(owned.currency)
		assert.is_table(owned.sources)
		assert.is_table(owned.limits)

		local foundBuild, foundStash, foundImport, foundShared
		for _, row in ipairs(owned.items) do
			if row.source == "build" then foundBuild = true end
			if row.source == "stash" and row.name:find("Stash Band", 1, true) then foundStash = row end
			if row.source == "import" and row.name:find("Imported Band", 1, true) then foundImport = row end
			if row.source == "shared" and row.name:find("Shared Band", 1, true) then foundShared = row end
			if row.source == "build" and row.equipped then
				assert.is_true(row.equipped)
			end
		end
		assert.is_true(foundBuild)
		assert.is_truthy(foundStash)
		assert.is_truthy(foundImport)
		assert.is_truthy(foundShared)
		assert.is_true(foundStash.spare)
		assert.is_true(foundImport.spare)
		assert.is_true(foundShared.spare)

		local spareExcludesEquipped = true
		for _, row in ipairs(owned.spareItems) do
			if row.source == "build" and row.equipped then spareExcludesEquipped = false end
		end
		assert.is_true(spareExcludesEquipped)

		local explicitExalted, stashExalted, unknownDivine
		for _, row in ipairs(owned.unknownCurrency) do
			if row.name == "Divine Orb" then unknownDivine = row end
		end
		for _, row in ipairs(owned.currency) do
			if row.name == "Exalted Orb" and row.source == "currency" then explicitExalted = row end
			if row.name == "Exalted Orb" and row.source == "stash" then stashExalted = row end
		end
		assert.is_truthy(explicitExalted)
		assert.are.equal(12, explicitExalted.amount)
		assert.is_true(explicitExalted.known)
		assert.is_truthy(stashExalted)
		assert.are.equal(4, stashExalted.amount)
		assert.is_truthy(unknownDivine)
		assert.is_false(unknownDivine.known)
		assert.is_nil(unknownDivine.amount)

		local sourceKinds = { }
		for _, src in ipairs(owned.sources) do
			if src.kind then sourceKinds[src.kind] = (sourceKinds[src.kind] or 0) + src.count end
		end
		assert.is_true((sourceKinds.build or 0) > 0)
		assert.is_true((sourceKinds.stash or 0) >= 1)
		assert.is_true((sourceKinds.import or 0) >= 1)
		assert.is_true((sourceKinds.shared or 0) >= 1)
		local mentionedApis, mentionedUnknown
		for _, limit in ipairs(owned.limits) do
			if limit:find("Connected stash", 1, true) then mentionedApis = true end
			if limit:find("unknown amounts", 1, true) then mentionedUnknown = true end
		end
		assert.is_true(mentionedApis)
		assert.is_true(mentionedUnknown)
	end)

	it("works without a build and keeps map currency amounts and unknowns explicit", function()
		local owned = Market.Owned(nil, {
			currency = { exalted = 3, divine = "unknown", chaos = nil },
		})
		assert.are.equal(0, #owned.items)
		assert.are.equal(0, #owned.spareItems)
		local noBuild = false
		for _, limit in ipairs(owned.limits) do
			if limit:find("No build is open", 1, true) then noBuild = true end
		end
		assert.is_true(noBuild)
		local exalted, divine, chaos
		for _, row in ipairs(owned.currency) do
			if row.name == "exalted" then exalted = row end
			if row.name == "divine" then divine = row end
			if row.name == "chaos" then chaos = row end
		end
		assert.are.equal(3, exalted.amount)
		assert.is_true(exalted.known)
		assert.is_false(divine.known)
		assert.is_nil(divine.amount)
		assert.is_nil(chaos)
		assert.are.equal(1, #owned.unknownCurrency)
		assert.are.equal("divine", owned.unknownCurrency[1].name)
	end)
	it("validates similar.match and keeps caller weight edits in weighted searches", function()
		local okCall, err = pcall(function()
			Trade.Build(build, { slot = "Ring 1", raw = RARE_RING, league = "Standard", similar = { match = "bogus" } })
		end)
		assert.is_false(okCall)
		assert.is_truthy(tostring(err):find("similar.match", 1, true))

		local base = Trade.Build(build, {
			slot = "Ring 1",
			raw = RARE_RING,
			league = "Standard",
			stat = "Life",
			similar = { match = "weighted", minWeight = 1 },
		})
		local editable = assert(findFilterId(base.filters))
		local edited = Trade.Build(build, {
			slot = "Ring 1",
			raw = RARE_RING,
			league = "Standard",
			stat = "Life",
			similar = { match = "weighted", minWeight = 1 },
			filterEdits = { { index = editable.index, weight = 123 } },
		})
		assert.are.equal(123, edited.filters[editable.index].weight)
		assert.is_number(edited.filters[editable.index].derivedWeight)
		local weightFilter
		for _, filter in ipairs(edited.query.stats[1].filters) do
			if filter.id == editable.ids[1] then weightFilter = filter end
		end
		assert.is_truthy(weightFilter)
		assert.are.equal(123, weightFilter.value.weight)
	end)

	it("evaluates all lines of an aggregated mod filter in weighted searches", function()
		local single = Trade.Build(build, {
			slot = "Ring 1",
			raw = "Rarity: RARE\nTest Band\nGold Ring\nImplicits: 0\n+25 to maximum Life",
			league = "Standard",
			stat = "Life",
			similar = { match = "weighted", minWeight = 1 },
		})
		local split = Trade.Build(build, {
			slot = "Ring 1",
			raw = "Rarity: RARE\nTest Band\nGold Ring\nImplicits: 0\n+10 to maximum Life\n+15 to maximum Life",
			league = "Standard",
			stat = "Life",
			similar = { match = "weighted", minWeight = 1 },
		})
		local singleRow, splitRow
		for _, row in ipairs(single.filters) do
			if row.weight ~= nil then singleRow = row; break end
		end
		for _, row in ipairs(split.filters) do
			if row.weight ~= nil then splitRow = row; break end
		end
		assert.is_truthy(singleRow)
		assert.is_truthy(splitRow)
		assert.is_true(math.abs(singleRow.weight - splitRow.weight) < 1e-6, tostring(singleRow.weight) .. " vs " .. tostring(splitRow.weight))
	end)

	it("handles listing edge cases: malformed prices, JSON string ids and missing property values", function()
		local result = Trade.Listings(nil, {
			league = "Standard",
			listings = {
				{
					id = "malformed",
					listing = { price = { currency = "exalted" } },
					item = {
						rarity = "Rare",
						name = "Bad Price Ring",
						typeLine = "Gold Ring",
						baseType = "Gold Ring",
						ilvl = 80,
						properties = { { name = "Armour", values = {} }, { name = "Quality" }, { name = "Evasion Rating" } },
						explicitMods = { { description = "+50 to maximum Life" } },
					},
				},
			},
		})
		local row = result.rows[1]
		assert.is_truthy(row.parsed)
		assert.is_true(row.unpriced)
		assert.is_false(row.priceKnown)
		assert.is_nil(row.price)
		local missingPrice, warnedPrice
		for _, name in ipairs(row.missing) do
			if name == "price" then missingPrice = true end
		end
		for _, warning in ipairs(row.warnings) do
			if warning:find("missing amount or currency", 1, true) then warnedPrice = true end
		end
		assert.is_true(missingPrice)
		assert.is_true(warnedPrice)

		local encoded = dkjson.encode({
			id = "qidString",
			result = {
				{
					id = "jsonItem",
					listing = { price = { amount = 4, currency = "exalted" } },
					item = { rarity = "Rare", name = "String Ring", typeLine = "Gold Ring", baseType = "Gold Ring", ilvl = 80, explicitMods = { { description = "+40 to maximum Life" } } },
				},
			},
		})
		local decodedResult = Trade.Listings(nil, { listings = encoded, league = "Standard" })
		assert.is_truthy(decodedResult.rows[1].listingLink:find("qidString", 1, true))
		assert.are.equal("qidString", decodedResult.queryId)
	end)

	it("simulates listings with price objects, rows wrappers and fetch result wrappers", function()
		local objectRows = Trade.Simulate(build, {
			slot = "Ring 1",
			rows = {
				{ text = RARE_RING, price = { amount = 12.5, currency = "exalted", known = true } },
			},
		})
		assert.are.equal(1, #objectRows.rows)
		assert.are.equal(12.5, objectRows.rows[1].price)
		assert.are.equal("exalted", objectRows.rows[1].currency)
		assert.is_true(objectRows.rows[1].priceKnown)

		local unknownRows = Trade.Simulate(build, {
			slot = "Ring 1",
			rows = {
				{ text = RARE_RING, price = { amount = 5, currency = "exalted", known = false } },
			},
		})
		assert.is_nil(unknownRows.rows[1].price)
		assert.is_false(unknownRows.rows[1].priceKnown)
		assert.is_true(unknownRows.rows[1].unpriced)

		local wrappedRows = Trade.Simulate(build, {
			slot = "Ring 1",
			listings = { rows = { { text = RARE_RING, price = { amount = 7, currency = "divine" } } } },
		})
		assert.are.equal(7, wrappedRows.rows[1].price)
		assert.are.equal("divine", wrappedRows.rows[1].currency)

		local fetchResult = Trade.Simulate(build, {
			slot = "Ring 1",
			listings = {
				result = {
					{
						id = "simItem",
						listing = { price = { amount = 9, currency = "exalted" } },
						item = {
							rarity = "Rare",
							name = "Sim Band",
							typeLine = "Gold Ring",
							baseType = "Gold Ring",
							ilvl = 80,
							explicitMods = { { description = "+100 to maximum Life" } },
						},
					},
				},
			},
		})
		assert.are.equal(1, #fetchResult.rows)
		assert.are.equal(9, fetchResult.rows[1].price)
		assert.are.equal("exalted", fetchResult.rows[1].currency)
		assert.are.equal("Sim Band, Gold Ring", fetchResult.rows[1].item.name)
		assert.is_number(fetchResult.rows[1].delta)
	end)

	it("uses the shared combat profile and uptimes for trade simulations and weighted searches", function()
		local SPELL_RING = "Rarity: RARE\nTest Band\nGold Ring\nImplicits: 0\n12% increased Spell Damage"
		local function simulate()
			return Trade.Simulate(build, {
				slot = "Ring 1",
				stat = "CombinedDPS",
				rows = {
					{ text = SPELL_RING, price = { amount = 1, currency = "exalted", known = true } },
				},
			})
		end
		local function weightedSearch()
			local search = Trade.Build(build, {
				slot = "Ring 1",
				raw = SPELL_RING,
				league = "Standard",
				stat = "CombinedDPS",
				similar = { match = "weighted", minWeight = 0 },
			})
			for _, row in ipairs(search.filters) do
				if row.weight ~= nil and row.weight ~= 0 then return search, row.weight end
			end
		end

		local offSim = simulate()
		local offSearch, offWeight = weightedSearch()
		assert.is_table(offSim.scenario)
		assert.is_false(offSim.scenario.active)
		assert.is_false(offSearch.scenario.active)

		ok({ cmd = "config.set", var = "buffOnslaught", value = true })
		local onSim = simulate()
		local onSearch, onWeight = weightedSearch()
		ok({ cmd = "config.set", var = "buffOnslaught", value = false })

		ok({ cmd = "uptime.set", uptimes = { { var = "buffOnslaught", percent = 50 } } })
		local avgSim = simulate()
		local avgSearch, avgWeight = weightedSearch()
		for _, result in ipairs({ avgSim, avgSearch }) do
			assert.is_table(result.scenario)
			assert.is_true(result.scenario.active)
			assert.are.equal(2, result.scenario.states)
			assert.are.equal("current", result.scenario.profile.preset)
			assert.are.equal(1, #result.scenario.uptimes)
			assert.are.equal("buffOnslaught", result.scenario.uptimes[1].var)
		end
		assert.are.equal(50, avgSearch.scenario.uptimes[1].percent)
		assert.is_true(math.abs(avgSim.base - (offSim.base + onSim.base) / 2) < 1e-4)
		assert.is_true(math.abs(avgSim.rows[1].value - (offSim.rows[1].value + onSim.rows[1].value) / 2) < 1e-4)
		assert.is_true(math.abs(avgSim.rows[1].delta - (offSim.rows[1].delta + onSim.rows[1].delta) / 2) < 1e-4)
		assert.is_true(math.abs(avgWeight - (offWeight + onWeight) / 2) < 1e-4)
	end)

	it("treats zero budget as a real budget and rejects invalid budgets", function()
		local result = Trade.Simulate(build, {
			slot = "Ring 1",
			budget = 0,
			rows = {
				{ text = RARE_RING, price = { amount = 0, currency = "exalted", known = true } },
				{ text = RARE_RING, price = { amount = 1, currency = "exalted", known = true } },
			},
		})
		assert.are.equal(2, #result.rows)
		local free, costly
		for _, row in ipairs(result.rows) do
			if row.price == 0 then free = row elseif row.price == 1 then costly = row end
		end
		assert.is_truthy(free)
		assert.is_truthy(costly)
		assert.is_true(free.withinBudget)
		assert.is_false(costly.withinBudget)

		for _, bad in ipairs({ -1, 0 / 0, math.huge }) do
			local okCall, err = pcall(Trade.Simulate, build, {
				slot = "Ring 1",
				budget = bad,
				rows = { { text = RARE_RING, price = { amount = 0, currency = "exalted", known = true } } },
			})
			assert.is_false(okCall)
			assert.is_truthy(tostring(err):find("budget", 1, true))
		end
	end)

	it("keeps JSON null currency counts unknown through Engine.Handle", function()
		local answer = dkjson.decode(Engine.Handle('{"cmd":"resources.owned","currency":{"divine":null,"exalted":4}}'))
		assert.is_true(answer.ok, answer.error)
		local divine, exalted
		for _, row in ipairs(answer.currency) do
			if row.name == "divine" then divine = row end
			if row.name == "exalted" then exalted = row end
		end
		assert.is_truthy(divine)
		assert.is_false(divine.known)
		assert.is_nil(divine.amount)
		assert.is_truthy(exalted)
		assert.is_true(exalted.known)
		assert.are.equal(4, exalted.amount)
		assert.are.equal(1, #answer.unknownCurrency)
		assert.are.equal("divine", answer.unknownCurrency[1].name)

		local explicit = Market.Owned(nil, {
			currency = {
				{ name = "Mirror of Kalandra", amount = 5, known = false },
				{ name = "Chaos Orb", known = true, amount = 7 },
			},
		})
		local mirror, chaos
		for _, row in ipairs(explicit.currency) do
			if row.name == "Mirror of Kalandra" then mirror = row end
			if row.name == "Chaos Orb" then chaos = row end
		end
		assert.is_false(mirror.known)
		assert.is_nil(mirror.amount)
		assert.is_true(chaos.known)
		assert.are.equal(7, chaos.amount)
	end)

	it("evaluates listing constraints per combat state with selectable aggregation", function()
		ok({ cmd = "uptime.set", uptimes = { { var = "conditionFullLife", percent = 50 } } })
		local RING = "Rarity: RARE\nTest Band\nGold Ring\nImplicits: 0\n+1000 to maximum Life while on Full Life"
		local function simulate(aggregation)
			return Trade.Simulate(build, {
				slot = "Ring 1",
				stat = "Life",
				constraintAggregation = aggregation,
				constraints = { minLife = 1500 },
				rows = { { text = RING, price = { amount = 5, currency = "exalted", known = true } } },
			})
		end
		local all = simulate("all")
		assert.are.equal("all", all.constraintAggregation)
		assert.are.equal("weighted_average", all.valueAggregation)
		assert.are.equal(2, #all.stateConstraints)
		local row = all.rows[1]
		assert.is_false(row.ok)
		assert.are.equal("all", row.constraintAggregation)
		assert.are.equal("weighted_average", row.valueAggregation)
		assert.are.equal(1672, row.value)
		assert.are.equal(2, #row.stateConstraints)
		local lives = { }
		for _, state in ipairs(row.stateConstraints) do
			assert.is_number(state.weight)
			assert.is_number(state.values.Life)
			lives[state.index] = state.values.Life
			if not state.pass then
				assert.is_truthy(table.concat(state.reasons, " "):find("life falls below 1500", 1, true))
			end
		end
		assert.are.same({ 2172, 1172 }, { lives[1], lives[2] })
		assert.is_truthy(table.concat(row.reasons, " "):find("state 2:", 1, true))
		assert.is_true(row.stateConstraints[1].pass)
		assert.is_false(row.stateConstraints[2].pass)

		local average = simulate("average")
		assert.are.equal("average", average.constraintAggregation)
		local avgRow = average.rows[1]
		assert.is_true(avgRow.ok)
		assert.are.equal(0, #avgRow.reasons)
		assert.are.equal(1672, avgRow.value)
		assert.are.equal(2, #avgRow.stateConstraints)
		assert.is_false(avgRow.stateConstraints[2].pass)
		assert.is_truthy(table.concat(avgRow.stateConstraints[2].reasons, " "):find("life falls below 1500", 1, true))

		-- constraints.aggregation is an alias, and an invalid mode is refused
		local fromConstraints = Trade.Simulate(build, {
			slot = "Ring 1",
			stat = "Life",
			constraints = { minLife = 1500, aggregation = "average" },
			rows = { { text = RING } },
		})
		assert.are.equal("average", fromConstraints.constraintAggregation)
		assert.is_true(fromConstraints.rows[1].ok)
		local okCall, err = pcall(Trade.Simulate, build, {
			slot = "Ring 1",
			constraints = { },
			constraintAggregation = "sometimes",
			rows = { { text = RING } },
		})
		assert.is_false(okCall)
		assert.is_truthy(tostring(err):find("constraintAggregation", 1, true))
	end)

	it("carries currencies and observed conversion provenance through listing budgets", function()
		local RING = "Rarity: RARE\nTest Band\nGold Ring\nImplicits: 0\n+100 to maximum Life"
		local function rowsWith(rate)
			local request = {
				slot = "Ring 1",
				budget = { amount = 10, currency = "divine" },
				rows = {
					{ text = RING, price = { amount = 5, currency = "divine", known = true } },
					{ text = RING, price = { amount = 15, currency = "exalted", known = true } },
					{ text = RING, price = { amount = 60, currency = "exalted", known = true } },
				},
			}
			if rate then request.currencyRates = { rate } end
			return Trade.Simulate(build, request)
		end
		local withoutRate = rowsWith(nil)
		assert.are.equal("divine", withoutRate.budgetCurrency)
		local same, unknown, overUnknown = withoutRate.rows[1], withoutRate.rows[2], withoutRate.rows[3]
		assert.is_true(same.withinBudget)
		assert.are.equal("within", same.affordability)
		assert.is_true(same.affordabilityKnown)
		for _, row in ipairs({ unknown, overUnknown }) do
			assert.is_nil(row.withinBudget)
			assert.are.equal("unknown", row.affordability)
			assert.is_false(row.affordabilityKnown)
			assert.are.equal("unknown", row.budgetComparison.status)
			assert.is_truthy(row.affordabilityReason:find("no observed conversion rate from exalted to divine", 1, true))
		end

		local withRate = rowsWith({
			from = "exalted", to = "divine", rate = 0.2,
			observedAt = 1700000000, source = "fixture-market", depth = 12,
		})
		for _, row in ipairs(withRate.rows) do
			if row.price == 15 then
				assert.is_true(row.withinBudget)
				assert.are.equal("within", row.affordability)
				assert.are.equal(3, row.convertedPrice.amount)
				assert.are.equal("divine", row.convertedPrice.currency)
				assert.are.equal(0.2, row.priceConversion.rate)
				assert.are.equal("exalted", row.priceConversion.from)
				assert.are.equal("divine", row.priceConversion.to)
				assert.are.equal("fixture-market", row.priceConversion.observedRate.source)
				assert.are.equal(12, row.priceConversion.observedRate.depth)
				assert.are.equal(1700000000, row.priceConversion.observedRate.observedAt)
			elseif row.price == 60 then
				assert.is_false(row.withinBudget)
				assert.are.equal("over", row.affordability)
				assert.are.equal(12, row.convertedPrice.amount)
			end
		end

		-- A reverse observed rate is recorded as inverted and still carries provenance.
		local reversed = Trade.Simulate(build, {
			slot = "Ring 1",
			budget = { amount = 5, currency = "exalted" },
			rates = { { from = "exalted", to = "divine", rate = 0.2, source = "reverse-test" } },
			rows = { { text = RING, price = { amount = 2, currency = "divine", known = true } } },
		})
		local revRow = reversed.rows[1]
		assert.is_false(revRow.withinBudget)
		assert.are.equal(10, revRow.convertedPrice.amount)
		assert.is_true(revRow.priceConversion.inverted)
		assert.are.equal(5, revRow.priceConversion.rate)
		assert.are.equal("reverse-test", revRow.priceConversion.observedRate.source)
	end)

	it("keeps unknown, zero and invalid listing prices explicit", function()
		local RING = "Rarity: RARE\nTest Band\nGold Ring\nImplicits: 0\n+100 to maximum Life"
		local result = Trade.Simulate(build, {
			slot = "Ring 1",
			budget = { amount = 5, currency = "exalted" },
			rows = {
				{ text = RING, price = { amount = 4, currency = "exalted", known = false } },
				{ text = RING, price = { amount = 0, currency = "exalted", known = true } },
				{ text = RING, price = { amount = 6, currency = "exalted", known = true } },
				{ text = RING },
			},
		})
		assert.are.equal(4, #result.rows)
		local unknownKnownFalse, free, costly, missing
		for _, row in ipairs(result.rows) do
			if row.price == 0 then free = row
			elseif row.price == 6 then costly = row
			elseif row.priceKnown == false then unknownKnownFalse = row
			elseif row.price == nil then missing = row end
		end
		assert.is_truthy(unknownKnownFalse)
		assert.is_nil(unknownKnownFalse.withinBudget)
		assert.are.equal("unknown", unknownKnownFalse.affordability)
		assert.is_false(unknownKnownFalse.affordabilityKnown)
		assert.is_true(unknownKnownFalse.unpriced)
		assert.is_truthy(missing)
		assert.is_nil(missing.withinBudget)
		assert.are.equal("unknown", missing.affordability)
		assert.are.equal("listing price is unknown", missing.affordabilityReason)
		assert.is_truthy(free)
		assert.is_true(free.withinBudget)
		assert.are.equal("within", free.affordability)
		assert.is_truthy(costly)
		assert.is_false(costly.withinBudget)
		assert.are.equal("over", costly.affordability)

		for _, bad in ipairs({ -1, 0 / 0, math.huge }) do
			local okCall, err = pcall(Trade.Simulate, build, {
				slot = "Ring 1",
				rows = { { text = RING, price = { amount = bad, currency = "exalted", known = true } } },
			})
			assert.is_false(okCall)
			assert.is_truthy(tostring(err):find("listing price", 1, true), tostring(err))
		end
		local okBudget, budgetErr = pcall(Trade.Simulate, build, {
			slot = "Ring 1",
			budget = { amount = -2, currency = "exalted" },
			rows = { { text = RING, price = { amount = 1, currency = "exalted", known = true } } },
		})
		assert.is_false(okBudget)
		assert.is_truthy(tostring(budgetErr):find("budget", 1, true))

		local listed = Trade.Listings(nil, {
			league = "Standard",
			listings = {
				{
					id = "negative",
					listing = { price = { amount = -3, currency = "exalted" } },
					item = { rarity = "Rare", name = "Bad Price Ring", typeLine = "Gold Ring", baseType = "Gold Ring", ilvl = 80, explicitMods = { { description = "+10 to maximum Life" } } },
				},
			},
		})
		local listingRow = listed.rows[1]
		assert.is_false(listingRow.priceKnown)
		assert.is_true(listingRow.unpriced)
		assert.is_nil(listingRow.price)
		local warned
		for _, warning in ipairs(listed.warnings) do
			if warning:find("finite non-negative", 1, true) then warned = true end
		end
		assert.is_true(warned)

		local okBuild, buildErr = pcall(Trade.Build, nil, { criteria = { price = { max = -1 } } })
		assert.is_false(okBuild)
		assert.is_truthy(tostring(buildErr):find("price", 1, true))
	end)

end)
