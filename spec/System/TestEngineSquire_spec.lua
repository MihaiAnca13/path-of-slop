-- Fork feature: the Knight's Squire companion's own equipment and socketed skills (Ext/Fixes/Squire).
describe("Squire companion", function()
	local dkjson = require("dkjson")
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"
	local LIVE = "../spec/System/fixtures/LiveSync/"

	local function readFile(path)
		local file = assert(io.open(path, "r"))
		local text = file:read("*a")
		file:close()
		return text
	end

	local function request(Engine, tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(Engine, tbl)
		local answer = request(Engine, tbl)
		assert.is_true(answer.ok, answer.error)
		return answer
	end

	it("imports the squire items into a Squire item set and attaches it to Summon Squire", function()
		local Engine = LoadModule("Ext/Engine/Engine")
		local char = dkjson.decode(readFile(LIVE .. "char_base.json"))
		char.character.squire = {
			{
				inventoryId = "MercenaryCompanionWeapon", id = "squire-test-club", name = "",
				typeLine = "Wooden Club", baseType = "Wooden Club", frameType = 0, ilvl = 1, identified = true,
				explicitMods = { { description = "Adds 100 to 200 Physical Damage" } },
			},
			{
				inventoryId = "MercenaryCompanionHelm", id = "squire-test-helm", name = "Leer Cast",
				typeLine = "Hooded Mask", baseType = "Hooded Mask", frameType = 3, rarity = "Unique", ilvl = 1, identified = true,
				explicitMods = { { description = "+46 to maximum Life" }, { description = "25% reduced Damage" } },
			},
		}
		char.character.skills[#char.character.skills + 1] = {
			typeLine = "Summon Squire", baseType = "Summon Squire", support = false,
			socketedItems = { { typeLine = "Armour Breaker", baseType = "Armour Breaker", support = false, properties = { } } },
			properties = { { name = "Level", values = { { "17", 0 } } } },
		}
		ok(Engine, { cmd = "load", file = FIXTURE, name = "Squire" })
		ok(Engine, { cmd = "character.apply", character = char, preserve = false })

		local list = ok(Engine, { cmd = "items.list", loadout = 1 })
		local loadout
		for index, label in ipairs(list.loadouts) do
			if label == "Squire" then loadout = index end
		end
		assert.is_not_nil(loadout, "the Squire item set is a loadout")
		local squire = ok(Engine, { cmd = "items.list", loadout = loadout })
		assert.are.equal(2, #squire.items)
		local names = { }
		for _, item in ipairs(squire.items) do names[item.name] = true end
		assert.is_true(names["Wooden Club"])
		assert.is_true(names["Leer Cast, Hooded Mask"])

		local xml = ok(Engine, { cmd = "save" }).xml
		assert.is_truthy(xml:find('title="Squire"', 1, true))
		assert.is_truthy(xml:find('skillMinionItemSet="', 1, true))

		local CharModel = LoadModule("Ext/LiveSync/CharModel")
		local base = dkjson.decode(readFile(LIVE .. "char_base.json"))
		local withSquire = CharModel.Normalize(char)
		assert.are_not.equal(CharModel.Hash(CharModel.Normalize(base)), CharModel.Hash(withSquire))
		assert.are.equal("Squire Weapon", withSquire.items["Squire Weapon"].slot)
		assert.are.equal("Squire Helmet", withSquire.items["Squire Helmet"].slot)
	end)

	it("uses the Squire's weapon and socketed skill on its minion", function()
		local Engine = LoadModule("Ext/Engine/Engine")
		local char = dkjson.decode(readFile(LIVE .. "char_base.json"))
		char.character.squire = {
			{
				inventoryId = "MercenaryCompanionWeapon", id = "squire-test-club", name = "",
				typeLine = "Wooden Club", baseType = "Wooden Club", frameType = 0, ilvl = 1, identified = true,
				explicitMods = { { description = "Adds 100 to 200 Physical Damage" } },
			},
		}
		char.character.skills[#char.character.skills + 1] = {
			typeLine = "Summon Squire", baseType = "Summon Squire", support = false,
			socketedItems = { { typeLine = "Armour Breaker", baseType = "Armour Breaker", support = false, properties = { } } },
			properties = { { name = "Level", values = { { "17", 0 } } } },
		}
		local function applyAndSummary(withSquire)
			local copy = dkjson.decode(dkjson.encode(char))
			if not withSquire then copy.character.squire = nil end
			ok(Engine, { cmd = "load", file = FIXTURE, name = "Squire" })
			ok(Engine, { cmd = "character.apply", character = copy, preserve = false })
			local sheet = ok(Engine, { cmd = "sheet" }).sheet
			for index, group in ipairs(sheet.skills) do
				for _, gem in ipairs(group.gems) do
					if gem.name == "Summon Squire" then ok(Engine, { cmd = "skills.main", index = index }) end
				end
			end
			return ok(Engine, { cmd = "summary" }).summary.stats
		end
		local withSquire = applyAndSummary(true)
		local without = applyAndSummary(false)
		assert.is_true(withSquire.MinionCombinedDPS > 0)
		assert.are_not.equal(withSquire.MinionCombinedDPS, without.MinionCombinedDPS)
	end)
end)
