-- Saved trees share a build's skills and equipment but keep their own allocations and jewels.
describe("Engine saved passive trees", function()
	local dkjson = require("dkjson")
	local Engine
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"
	local HOUND = 17754
	local SOCKET = 61419

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(tbl)
		local answer = request(tbl)
		assert.is_true(answer.ok, answer.error)
		return answer
	end

	local function switch(index)
		return ok({ cmd = "tree.spec", index = index })
	end

	local function addAlternative()
		build.treeTab:CopyTree(1, "Alternative")
		-- The app opens saved specs, whose per-tree undo stacks are initialised by PassiveSpec:Load.
		ok({ cmd = "load", xml = ok({ cmd = "save" }).xml, name = "Saved trees fixture" })
	end

	local function hasHound()
		for _, group in ipairs(ok({ cmd = "sheet" }).sheet.skills) do
			if group.source == "Tree:"..HOUND then
				return true
			end
		end
		return false
	end

	local function jewel()
		for _, item in ipairs(ok({ cmd = "sheet" }).sheet.items) do
			if item.socket == SOCKET then
				return item
			end
		end
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		ok({ cmd = "load", file = FIXTURE, name = "Saved trees fixture" })
	end)

	it("lists a single tree and refuses invalid choices without changing it", function()
		local before = ok({ cmd = "tree" })
		assert.are.equal(1, before.state.activeSpec)
		assert.are.equal(1, #before.state.specs)
		assert.are.equal(1, before.state.specs[1].index)
		assert.is_string(before.state.specs[1].title)
		for _, index in ipairs({ 0, -1, 2, 1.5, "1", false }) do
			local answer = request({ cmd = "tree.spec", index = index })
			assert.is_false(answer.ok)
			assert.matches("saved passive tree", answer.error)
		end
		assert.is_false(request({ cmd = "tree.spec" }).ok)
		assert.are.same(before.state, ok({ cmd = "tree.state" }).state)
	end)

	it("switches allocations, granted skills and socketed jewels without losing either tree", function()
		build.spec.title = "Current"
		addAlternative()
		local before = ok({ cmd = "summary" }).summary
		assert.is_true(jewel().active)
		local answer = switch(2)
		assert.are.equal(2, answer.state.activeSpec)
		assert.matches("Current", answer.state.specs[1].title)
		assert.matches("Alternative", answer.state.specs[2].title)
		ok({ cmd = "tree.alloc", id = HOUND })
		ok({ cmd = "tree.dealloc", id = SOCKET })
		assert.is_true(hasHound())
		assert.is_false(jewel().active)
		local alternative = ok({ cmd = "summary" }).summary
		assert.are_not.same(before.stats, alternative.stats)
		assert.are.same(before, switch(1).summary)
		assert.is_false(hasHound())
		assert.is_true(jewel().active)
		assert.are.same(alternative, switch(2).summary)
		assert.is_true(hasHound())
		assert.is_false(jewel().active)
	end)

	it("starts a new history on a switch and keeps history on a selection that changes nothing", function()
		addAlternative()
		assert.is_true(ok({ cmd = "tree.alloc", id = HOUND }).state.canUndo)
		assert.is_true(switch(1).state.canUndo)
		assert.is_false(switch(2).state.canUndo)
		assert.is_false(hasHound())
		assert.is_false(request({ cmd = "undo" }).ok)
		assert.is_true(ok({ cmd = "tree.alloc", id = HOUND }).state.canUndo)
		ok({ cmd = "undo" })
		assert.is_false(hasHound())
		assert.is_true(ok({ cmd = "tree.state" }).state.canRedo)
		local original = switch(1)
		assert.is_false(original.state.canUndo)
		assert.is_false(original.state.canRedo)
		assert.is_true(hasHound())
	end)

	it("saves and reloads the selection, allocations and jewels of every tree", function()
		addAlternative()
		switch(2)
		ok({ cmd = "tree.alloc", id = HOUND })
		ok({ cmd = "tree.dealloc", id = SOCKET })
		local expected = ok({ cmd = "summary" }).summary
		local xml = ok({ cmd = "save" }).xml
		ok({ cmd = "load", xml = xml, name = "Saved trees fixture" })
		assert.are.equal(2, ok({ cmd = "tree.state" }).state.activeSpec)
		assert.are.same(expected, ok({ cmd = "summary" }).summary)
		switch(1)
		assert.is_false(hasHound())
		assert.is_true(jewel().active)
		switch(2)
		assert.is_true(hasHound())
		assert.is_false(jewel().active)
	end)

	it("switches the skill, item and config sets saved under the tree's name, and only those", function()
		build.treeTab.specList[1].title = "Early"
		-- PoB puts the version of an older tree before its name, and the sets carry that name
		local early = build.treeTab:GetSpecList()[1]
		local late = early:gsub("Early$", "Late")
		build.itemsTab.itemSets[build.itemsTab.activeItemSetId].title = early
		build.skillsTab.skillSets[build.skillsTab.activeSkillSetId].title = early
		build.configTab.configSets[build.configTab.activeConfigSetId].title = early
		local _, items, skills, config = build:CopyLoadout(early, "Late")
		items.title, skills.title, config.title = late, late, late
		build.treeTab:CopyTree(1, "Tree only")
		ok({ cmd = "load", xml = ok({ cmd = "save" }).xml, name = "Loadouts fixture" })
		local function active()
			return {
				build.treeTab.specList[build.treeTab.activeSpec].title,
				build.itemsTab.itemSets[build.itemsTab.activeItemSetId].title,
				build.skillsTab.skillSets[build.skillsTab.activeSkillSetId].title,
				build.configTab.configSets[build.configTab.activeConfigSetId].title,
			}
		end
		switch(1)
		assert.are.same({ "Early", early, early, early }, active())
		switch(2)
		assert.are.same({ "Late", late, late, late }, active())
		switch(3)
		assert.are.same({ "Tree only", late, late, late }, active())
	end)

	it("calculates a tree at its own automatic level", function()
		build.characterLevelAutoMode = true
		build.treeTab:CopyTree(1, "Start")
		build.treeTab.specList[2]:ResetNodes()
		switch(2)
		switch(1)
		local first = ok({ cmd = "summary" }).summary
		build.buildFlag = true
		runCallback("OnFrame")
		assert.are.same(first, ok({ cmd = "summary" }).summary)
	end)

	it("keeps a focus beside a staff when only the new tree allows it", function()
		newBuild()
		build.spec:SelectClass(7)
		build.spec:SelectAscendClass(3)
		build.treeTab:CopyTree(1, "Focus")
		local spec = build.treeTab.specList[2]
		for _, id in ipairs({ 35880, 20701 }) do
			spec:AllocNode(spec.nodes[id])
		end
		build.treeTab.specList[1].title = "Staff"
		build.itemsTab.itemSets[1].title = "Staff"
		build.itemsTab:NewItemSet(2, "Focus")
		for _, base in ipairs({ "Chiming Staff", "Twig Focus" }) do
			build.itemsTab:CreateDisplayItemFromRaw("New Item\n"..base)
			build.itemsTab:AddDisplayItem(true)
		end
		local set = build.itemsTab.itemSets[2]
		for id, item in pairs(build.itemsTab.items) do
			set[item.type == "Staff" and "Weapon 1" or "Weapon 2"].selItemId = id
		end
		runCallback("OnFrame")
		local focus = set["Weapon 2"].selItemId
		assert.is_true(focus > 0)
		switch(2)
		assert.are.equal("Focus", build.itemsTab.activeItemSet.title)
		assert.are.equal(focus, build.itemsTab.slots["Weapon 2"].selItemId)
		switch(1)
		switch(2)
		assert.are.equal(focus, build.itemsTab.slots["Weapon 2"].selItemId)
	end)

	it("exports new node positions and ascendancy state when trees use different ascendancies", function()
		local original = ok({ cmd = "tree" })
		local second = build.treeTab:CopyTree(1, "No ascendancy")
		second:SelectAscendClass(0)
		switch(2)
		local other = ok({ cmd = "tree" })
		assert.are.same({ }, other.state.ownAscendancies)
		local originalNode, otherNode
		for _, node in ipairs(original.nodes) do
			if node.id == HOUND then originalNode = node end
		end
		for _, node in ipairs(other.nodes) do
			if node.id == HOUND then otherNode = node end
		end
		assert.is_true(originalNode.x ~= otherNode.x or originalNode.y ~= otherNode.y)
		switch(1)
		assert.are.same(original.state.ownAscendancies, ok({ cmd = "tree" }).state.ownAscendancies)
	end)
end)
