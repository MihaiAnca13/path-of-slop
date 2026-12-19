-- Fork feature: Ext/Engine. A new build must be the one PoB's New button makes, and class, ascendancy and level must
-- change as PoB's own top bar changes them, go into the one undo history, and be saved as PoB saves them.
describe("Engine build info", function()
	local dkjson = require("dkjson")
	local Engine
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(tbl)
		local answer = request(tbl)
		assert.is_true(answer.ok, answer.error)
		return answer
	end

	local function refused(tbl)
		local answer = request(tbl)
		assert.is_false(answer.ok)
		return answer.error
	end

	local function loadFixture()
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
	end

	-- What PoB writes for the build and its tree: the <Build> and <Spec> tags of the saved XML, without the numbers
	-- the calculation adds under <Build>
	local function savedTags()
		local xml = ok({ cmd = "save" }).xml
		return { build = xml:match("<Build [^>]*>"), spec = xml:match("<Spec [^>]*>") }
	end

	local function sortedAlloc()
		local ids = { }
		for id in pairs(build.spec.allocNodes) do
			table.insert(ids, id)
		end
		table.sort(ids)
		return ids
	end

	-- The entry of PoB's class or ascendancy box with this label
	local function entry(drop, label)
		for index, value in ipairs(drop.list) do
			if value.label == label then
				return index, value
			end
		end
		error("PoB's box has no "..label)
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		loadFixture()
	end)

	it("makes the empty build PoB's New button makes", function()
		local xml = ok({ cmd = "build.new" }).xml
		assert.matches("<PathOfBuilding2", xml)
		local summary = ok({ cmd = "load", xml = xml, name = "Unnamed build" }).summary
		-- PoB's own New, for comparison
		main:SetMode("BUILD", false, "Unnamed build")
		runCallback("OnFrame")
		assert.are.equal(build.spec.curClassName, summary.className)
		assert.are.equal("None", summary.ascendancy)
		assert.are.equal(build.characterLevel, summary.level)
		assert.are.equal(build.characterLevelAutoMode, summary.levelAuto)
		-- Only the class start
		assert.are.equal(1, summary.allocatedNodes)
		local _, _, specTag = xml:find("(<Spec [^>]*>)")
		assert.matches('treeVersion="'..latestTreeVersion..'"', specTag)
		assert.is_false(ok({ cmd = "tree.state" }).state.canUndo)
	end)

	it("lists the classes and ascendancies PoB's boxes offer", function()
		local answer = ok({ cmd = "build.classes" })
		assert.are.equal("Witch", answer.className)
		assert.are.equal("Infernalist", answer.ascendancy)
		assert.are.equal(61, answer.level)
		local classDrop = build.controls.classDrop
		assert.are.equal(#classDrop.list, #answer.classes)
		for index, class in ipairs(answer.classes) do
			assert.are.equal(classDrop.list[index].label, class.name)
			local labels = { }
			for _, ascendancy in ipairs(classDrop.list[index].ascendancies) do
				table.insert(labels, ascendancy.label)
			end
			assert.are.same(labels, class.ascendancies)
			assert.are.equal(build.spec:IsClassConnected(classDrop.list[index].classId) or class.name == "Witch", class.connected)
		end
	end)

	it("changes class as PoB's class box does", function()
		ok({ cmd = "load", xml = ok({ cmd = "build.new" }).xml, name = "Unnamed build" })
		local answer = ok({ cmd = "build.class", name = "Witch" })
		assert.are.equal("Witch", answer.summary.className)
		assert.are.equal("Witch", answer.state.className)
		assert.is_true(answer.state.canUndo)
		local mine = savedTags()

		ok({ cmd = "load", xml = ok({ cmd = "build.new" }).xml, name = "Unnamed build" })
		local classDrop = build.controls.classDrop
		classDrop.selFunc(entry(classDrop, "Witch"))
		runCallback("OnFrame")
		assert.are.same(savedTags(), mine)
	end)

	it("asks before a class change that resets the tree, and resets or connects as PoB does", function()
		local warrior = ok({ cmd = "build.classes" }).classes
		for _, class in ipairs(warrior) do
			if class.name == "Warrior" then
				assert.is_false(class.connected)
			end
		end
		local before = sortedAlloc()
		assert.matches("resets the passive tree", refused({ cmd = "build.class", name = "Warrior" }))
		assert.are.same(before, sortedAlloc())
		assert.matches("reset", refused({ cmd = "build.class", name = "Warrior", tree = "maybe" }))

		for _, tree in ipairs({ "reset", "connect" }) do
			loadFixture()
			ok({ cmd = "build.class", name = "Warrior", tree = tree })
			local mine, mineAlloc = savedTags(), sortedAlloc()
			-- PoB's popup buttons: Continue selects the class, Connect Path connects first
			loadFixture()
			local classId = entry(build.controls.classDrop, "Warrior")
			classId = build.controls.classDrop.list[classId].classId
			if tree == "connect" then
				assert.is_true(build.spec:ConnectToClass(classId))
			end
			build.spec:SelectClass(classId)
			build.spec:AddUndoState()
			build.buildFlag = true
			runCallback("OnFrame")
			assert.are.same(sortedAlloc(), mineAlloc)
			assert.are.same(savedTags(), mine)
			assert.are.equal("Warrior", build.spec.curClassName)
		end

		-- Undo brings the tree and the ascendancy back
		loadFixture()
		ok({ cmd = "build.class", name = "Warrior", tree = "reset" })
		local undone = ok({ cmd = "undo" })
		assert.are.equal("Witch", undone.summary.className)
		assert.are.equal("Infernalist", undone.summary.ascendancy)
		assert.are.same(before, sortedAlloc())
	end)

	it("changes ascendancy as PoB's ascendancy box does, and undo takes it back", function()
		local original = savedTags()
		local answer = ok({ cmd = "build.ascendancy", name = "Blood Mage" })
		assert.are.equal("Blood Mage", answer.summary.ascendancy)
		assert.are.same({ "Blood Mage" }, answer.state.ownAscendancies)
		local mine = savedTags()
		assert.matches('ascendClassName="Blood Mage"', mine.build)

		loadFixture()
		local ascendDrop = build.controls.ascendDrop
		ascendDrop.selFunc(entry(ascendDrop, "Blood Mage"))
		runCallback("OnFrame")
		assert.are.same(savedTags(), mine)

		loadFixture()
		ok({ cmd = "build.ascendancy", name = "Blood Mage" })
		assert.are.equal("Infernalist", ok({ cmd = "undo" }).summary.ascendancy)
		assert.are.same(original, savedTags())
		assert.are.equal("Blood Mage", ok({ cmd = "redo" }).summary.ascendancy)
		assert.are.equal("None", ok({ cmd = "build.ascendancy", name = "None" }).summary.ascendancy)
		assert.matches("no ascendancy Titan", refused({ cmd = "build.ascendancy", name = "Titan" }))
		assert.matches("no class Templar of Nothing", refused({ cmd = "build.class", name = "Templar of Nothing" }))
	end)

	it("sets the level as PoB's level box does, and undo takes it back", function()
		local original = savedTags()
		local answer = ok({ cmd = "build.level", level = 40 })
		assert.are.equal(40, answer.summary.level)
		assert.is_false(answer.summary.levelAuto)
		local mine = savedTags()
		assert.matches('level="40"', mine.build)

		loadFixture()
		build.controls.characterLevel:SetText("40", true)
		runCallback("OnFrame")
		assert.are.same(savedTags(), mine)

		loadFixture()
		ok({ cmd = "build.level", level = 40 })
		local undone = ok({ cmd = "undo" })
		assert.are.equal(61, undone.summary.level)
		assert.are.same(original, savedTags())
		assert.are.equal(40, ok({ cmd = "redo" }).summary.level)
		-- Out of range is clamped, as PoB's box does; not a whole number is refused
		assert.are.equal(100, ok({ cmd = "build.level", level = 250 }).summary.level)
		assert.are.equal(1, ok({ cmd = "build.level", level = 0 }).summary.level)
		assert.matches("whole number", refused({ cmd = "build.level", level = 4.5 }))
		assert.matches("whole number", refused({ cmd = "build.level", level = "high" }))
		assert.matches("not both", refused({ cmd = "build.level", level = 3, auto = true }))
	end)

	it("switches the level to Auto as PoB's button does", function()
		local manual = ok({ cmd = "build.level", level = 40 })
		assert.is_false(manual.summary.levelAuto)
		local auto = ok({ cmd = "build.level", auto = true })
		assert.is_true(auto.summary.levelAuto)
		-- PoB works the level out from the points spent
		local mine = savedTags()
		-- Undo goes back to Manual 40
		local undone = ok({ cmd = "undo" })
		assert.is_false(undone.summary.levelAuto)
		assert.are.equal(40, undone.summary.level)

		loadFixture()
		build.controls.characterLevel:SetText("40", true)
		runCallback("OnFrame")
		build.controls.levelScalingButton.onClick()
		runCallback("OnFrame")
		assert.are.same(savedTags(), mine)
		assert.are.equal(build.characterLevel, auto.summary.level)
	end)

	it("keeps level, ascendancy and tree edits in one history, in order", function()
		local edits = {
			{ cmd = "build.level", level = 70 },
			{ cmd = "build.ascendancy", name = "Lich" },
			{ cmd = "build.level", level = 75 },
		}
		local summaries = { [0] = ok({ cmd = "summary" }).summary }
		for index, edit in ipairs(edits) do
			summaries[index] = ok(edit).summary
		end
		for index = #edits - 1, 0, -1 do
			local undone = ok({ cmd = "undo" }).summary
			assert.are.equal(summaries[index].level, undone.level)
			assert.are.equal(summaries[index].ascendancy, undone.ascendancy)
		end
		assert.matches("nothing to undo", refused({ cmd = "undo" }))
		for index = 1, #edits do
			local redone = ok({ cmd = "redo" }).summary
			assert.are.equal(summaries[index].level, redone.level)
			assert.are.equal(summaries[index].ascendancy, redone.ascendancy)
		end
		-- A level that doesn't change is no step
		ok({ cmd = "build.level", level = 75 })
		assert.are.equal(70, ok({ cmd = "undo" }).summary.level)
		-- A build loaded again starts a new history, also for the level
		loadFixture()
		assert.matches("nothing to undo", refused({ cmd = "undo" }))
		assert.are.equal(61, ok({ cmd = "summary" }).summary.level)
	end)
end)
