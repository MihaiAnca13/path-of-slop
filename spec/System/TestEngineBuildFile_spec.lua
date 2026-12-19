-- Fork feature: Ext/Engine/BuildFile. A game build planner file must open as one build, with what PoB can't take
-- listed and written into the notes.
describe("Engine build files", function()
	local dkjson = require("dkjson")
	local Engine
	local BuildExportPoE2 = require("Modules.BuildExportPoE2")

	local function readFixture()
		local file = assert(io.open("../spec/System/fixtures/Engine/monk.build", "r"))
		local text = file:read("*a")
		file:close()
		return text
	end

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function unknownsText(answer)
		return table.concat(answer.unknowns, "\n")
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
	end)

	it("makes a build of the file and lists what it could not take", function()
		local answer = request({ cmd = "buildfile", json = readFixture() })
		assert.is_true(answer.ok, answer.error)
		assert.are.equal("Test Monk Guide", answer.name)
		local text = unknownsText(answer)
		for _, what in ipairs({ "no_such_node99", "NotARealGem", "NoSuchSupport", "No Such Base", "Cape9", "dexterity102 (not connected" }) do
			assert.is_truthy(text:find(what, 1, true), what)
		end
		assert.is_nil(text:find("invoker", 1, true))
		-- the lowercase ascendancy was found, and the build opens
		local loaded = request({ cmd = "load", xml = answer.xml, name = answer.name })
		assert.is_true(loaded.ok, loaded.error)
		assert.are.equal("Monk", loaded.summary.className)
		assert.are.equal("Invoker", loaded.summary.ascendancy)
		-- passives: weapon set kept, the unknown one left out
		local spec = build.spec
		local sets = { }
		for _, node in pairs(spec.allocNodes) do
			if node.stringId == "evasion_and_energy_shield1" then sets.found = node.allocMode end
		end
		assert.are.equal(1, sets.found)
		-- skills: the group PoB knows is the main one, the unknown gem stays by name
		local groups = build.skillsTab.socketGroupList
		assert.are.equal(2, #groups)
		assert.are.equal(2, build.mainSocketGroup)
		assert.are.equal("Killing Palm", groups[2].gemList[1].nameSpec)
		assert.are.equal("Deadly Poison II", groups[2].gemList[2].nameSpec)
		-- items
		local ring = build.itemsTab.items[build.itemsTab.activeItemSet["Ring 1"].selItemId]
		assert.are.equal("Fixture Loop, Iron Ring", ring.name)
		assert.is_truthy(ring.rawLines and table.concat(ring.rawLines, "\n"):find("+10 to maximum Life", 1, true) or ring:BuildRaw():find("+10 to maximum Life", 1, true))
		assert.are.equal(0, build.itemsTab.activeItemSet["Helmet"].selItemId)
		-- notes carry the unknowns
		assert.is_truthy(build.notesTab.controls.edit.buf:find("Not imported", 1, true))
		assert.is_truthy(build.notesTab.controls.edit.buf:find("NoSuchSupport", 1, true))
	end)

	it("refuses text that is not a build file", function()
		local answer = request({ cmd = "buildfile", json = "[1, 2" })
		assert.is_false(answer.ok)
		answer = request({ cmd = "buildfile", json = "{}" })
		assert.is_false(answer.ok)
	end)

	it("reads back what PoB's exporter wrote", function()
		-- the fixture without what PoB can't take, so that the exporter has a build it can write
		local file = dkjson.decode(readFixture())
		file.skills[1] = nil
		file.skills = { file.skills[2] or select(2, next(file.skills)) }
		file.skills[1].support_skills[2] = nil
		file.inventory_slots = { file.inventory_slots[1] }
		local fixture = request({ cmd = "buildfile", json = dkjson.encode(file) })
		assert.is_true(fixture.ok, fixture.error)
		request({ cmd = "load", xml = fixture.xml })
		local before = BuildExportPoE2.BuildTable(build, { name = "Round trip" }, {
			specIndex = build.treeTab.activeSpec, skillSetId = build.skillsTab.activeSkillSetId, itemSetId = build.itemsTab.activeItemSetId })
		local json = dkjson.encode(before)
		local answer = request({ cmd = "buildfile", json = json })
		assert.is_true(answer.ok, answer.error)
		request({ cmd = "load", xml = answer.xml })
		local after = BuildExportPoE2.BuildTable(build, { name = "Round trip" }, {
			specIndex = build.treeTab.activeSpec, skillSetId = build.skillsTab.activeSkillSetId, itemSetId = build.itemsTab.activeItemSetId })
		local function ids(list)
			local out = { }
			for _, entry in ipairs(list) do out[#out + 1] = type(entry) == "table" and entry.id or entry end
			table.sort(out)
			return table.concat(out, ",")
		end
		assert.are.equal(before.ascendancy, after.ascendancy)
		assert.are.equal(ids(before.passives), ids(after.passives))
		assert.are.equal(#before.skills, #after.skills)
		assert.are.equal(before.skills[1].id, after.skills[1].id)
		assert.are.equal(#before.skills[1].support_skills, #after.skills[1].support_skills)
		local function slots(list)
			local out = { }
			for _, entry in ipairs(list) do out[#out + 1] = entry.inventory_id..entry.slot_x end
			table.sort(out)
			return table.concat(out, ",")
		end
		assert.are.equal(slots(before.inventory_slots), slots(after.inventory_slots))
		assert.is_true(#before.inventory_slots > 0)
	end)
end)
