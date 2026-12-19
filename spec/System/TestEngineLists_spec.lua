-- Fork feature: Ext/Engine. The window's list view draws PoB's Skills and Items tabs: their edits of whole skill
-- groups, the Gem Options box, the item slots and the tooltips of their dropdowns must do what PoB's own controls do,
-- and be undone in the order they came.
describe("Engine lists", function()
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

	local function recalculate()
		build.buildFlag = true
		runCallback("OnFrame")
	end

	local function load()
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
	end

	-- The plain text of a tooltip's lines
	local function plain(lines)
		local texts = { }
		for _, line in ipairs(lines) do
			if line then
				table.insert(texts, (line[1]:gsub("%^x%x%x%x%x%x%x", ""):gsub("%^%d", "")))
			end
		end
		return table.concat(texts, "\n")
	end

	-- A skill group the build put in itself, with gems
	local function ownGroup()
		for index, group in ipairs(build.skillsTab.socketGroupList) do
			if not group.source and group.gemList[1] then
				return index
			end
		end
		error("the fixture has no skill group of its own")
	end

	-- A ring that isn't worn, added to the build's items and saved with it, so that the engine's history starts there
	local function loadWithSpareRing()
		local item = new("Item"):Item("Rarity: RARE\nSpare Loop\nGold Ring\nItem Level: 60\nImplicits: 0\n+40 to maximum Life")
		item:NormaliseQuality()
		build.itemsTab:AddItem(item, true)
		build.itemsTab:PopulateSlots()
		recalculate()
		ok({ cmd = "load", xml = ok({ cmd = "save" }).xml, name = "Engine fixture" })
		for id, each in pairs(build.itemsTab.items) do
			if each.title == "Spare Loop" then
				return id
			end
		end
		error("the spare ring didn't come back with the build")
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		load()
	end)

	it("changes skill groups as PoB's Skills tab does, and undoes it", function()
		local group = ownGroup()
		local start = ok({ cmd = "save" }).xml
		local groups = #build.skillsTab.socketGroupList
		local edits = {
			{ { cmd = "skills.group", group = group, label = "Boss\1 killer" }, function(tab)
				tab.controls.groupLabel:SetText("Boss killer", true)
			end },
			{ { cmd = "skills.group", group = group, enabled = false }, function(tab)
				tab.controls.groupEnabled.state = false
				tab.controls.groupEnabled.changeFunc(false)
			end },
			{ { cmd = "skills.group", group = group, fullDPS = true }, function(tab)
				tab.controls.includeInFullDPS.state = true
				tab.controls.includeInFullDPS.changeFunc(true)
			end },
			{ { cmd = "skills.newGroup" }, function(tab)
				tab.controls.groupList.controls.new.onClick()
			end },
		}
		for _, edit in ipairs(edits) do
			load()
			local answer = ok(edit[1])
			assert.is_true(answer.state.canUndo, edit[1].cmd)
			local xml = ok({ cmd = "save" }).xml

			load()
			local tab = build.skillsTab
			tab:SetDisplayGroup(tab.socketGroupList[group])
			edit[2](tab)
			build.skillsTab:UpdateGlobalGemCountAssignments()
			recalculate()
			assert.are.same(ok({ cmd = "summary" }).summary, answer.summary, edit[1].cmd)
			assert.are.equal(ok({ cmd = "save" }).xml, xml, edit[1].cmd)

			load()
			ok(edit[1])
			ok({ cmd = "undo" })
			assert.are.equal(start, ok({ cmd = "save" }).xml, edit[1].cmd)
		end

		-- What the sheet says of them
		load()
		ok({ cmd = "skills.group", group = group, label = "Boss killer", fullDPS = true })
		local sheet = ok({ cmd = "sheet" }).sheet
		assert.are.equal("Boss killer", sheet.skills[group].ownLabel)
		assert.is_true(sheet.skills[group].inFullDPS)
		local answer = ok({ cmd = "skills.newGroup" })
		assert.is_true(answer.state.canUndo)
		sheet = ok({ cmd = "sheet" }).sheet
		assert.are.equal(groups + 1, #sheet.skills)
		assert.are.equal("", sheet.skills[groups + 1].ownLabel)
		assert.are.equal(0, #sheet.skills[groups + 1].gems)

		-- A group the build put in goes, before the main skill or after it: the main skill stays the same skill
		load()
		local mainGroup = build.skillsTab.socketGroupList[build.mainSocketGroup]
		local deleted = 0
		for index, each in ipairs(build.skillsTab.socketGroupList) do
			if not each.source and each ~= mainGroup then
				ok({ cmd = "skills.deleteGroup", group = index })
				assert.are.equal(groups - 1, #build.skillsTab.socketGroupList)
				assert.is_nil(isValueInArray(build.skillsTab.socketGroupList, each))
				assert.are.equal(mainGroup, build.skillsTab.socketGroupList[build.mainSocketGroup])
				ok({ cmd = "undo" })
				assert.are.equal(start, ok({ cmd = "save" }).xml)
				deleted = deleted + 1
			end
		end
		assert.is_true(deleted > 0, "the fixture has one skill group of its own only")
		-- One an item makes stays
		for index, each in ipairs(build.skillsTab.socketGroupList) do
			if each.source then
				assert.matches("doesn't let it be deleted", refused({ cmd = "skills.deleteGroup", group = index }))
			end
		end
		-- Delete All leaves only what the calculation makes again
		ok({ cmd = "skills.deleteAll" })
		for _, each in ipairs(build.skillsTab.socketGroupList) do
			assert.is_truthy(each.source)
		end
		ok({ cmd = "undo" })
		assert.are.equal(start, ok({ cmd = "save" }).xml)

		-- Refusals change nothing
		assert.matches("no skill group", refused({ cmd = "skills.group", group = groups + 1, enabled = false }))
		assert.matches("changes 'label'", refused({ cmd = "skills.group", group = group }))
		assert.matches("true or false", refused({ cmd = "skills.group", group = group, enabled = "no" }))
		-- PoB keeps a group in one weapon set at least
		local tab = build.skillsTab
		local both
		for index, each in ipairs(tab.socketGroupList) do
			tab:SetDisplayGroup(each)
			if each.set1 and each.set2 and tab.controls.set1Enabled:IsEnabled() and tab.controls.set2Enabled:IsEnabled() then
				both = both or index
			end
		end
		if both then
			assert.matches("one weapon set at least", refused({ cmd = "skills.group", group = both, set1 = false, set2 = false }))
			local unticked = ok({ cmd = "skills.group", group = both, set2 = false })
			assert.is_true(unticked.state.canUndo)
			assert.are.same({ 1 }, ok({ cmd = "sheet" }).sheet.skills[both].weaponSets)
			ok({ cmd = "undo" })
		end
		assert.are.equal(start, ok({ cmd = "save" }).xml)
	end)

	it("sets the Gem Options as PoB's box does, and saves them with the build", function()
		local options = ok({ cmd = "sheet" }).sheet.gemOptions
		local tab = build.skillsTab
		assert.are.equal(tab.sortGemsByDPS, options.sortByDPS)
		assert.are.equal(tab.sortGemsByDPSField, options.sortStat)
		assert.are.equal(tab.defaultGemLevel, options.defaultLevel)
		assert.are.equal(#tab.controls.sortGemsByDPSFieldControl.list, #options.stats)
		assert.are.equal(#tab.controls.defaultLevel.list, #options.levels)
		assert.are.equal(#tab.controls.showSupportGemTypes.list, #options.supports)

		ok({ cmd = "skills.options", sortByDPS = false, sortStat = "FullDPS", defaultLevel = "characterLevel", defaultQuality = 40, showSupports = "LINEAGE", showLegacy = true })
		assert.is_false(tab.sortGemsByDPS)
		assert.are.equal("FullDPS", tab.sortGemsByDPSField)
		assert.are.equal("characterLevel", tab.defaultGemLevel)
		-- PoB's box keeps at most 23
		assert.are.equal(23, tab.defaultGemQuality)
		assert.are.equal("LINEAGE", tab.showSupportGemTypes)
		assert.is_true(tab.showLegacyGems)
		options = ok({ cmd = "sheet" }).sheet.gemOptions
		assert.are.equal("FullDPS", options.sortStat)
		assert.are.equal(23, options.defaultQuality)

		-- Saved with the build, and loaded again
		ok({ cmd = "load", xml = ok({ cmd = "save" }).xml, name = "Engine fixture" })
		assert.are.same(options, ok({ cmd = "sheet" }).sheet.gemOptions)

		assert.matches("sortStat is", refused({ cmd = "skills.options", sortStat = "Nonsense" }))
		assert.matches("defaultQuality is", refused({ cmd = "skills.options", defaultQuality = -1 }))
		assert.matches("changes 'sortByDPS'", refused({ cmd = "skills.options" }))
	end)

	it("lists the Items tab's slots and the build's items as its dropdowns have them", function()
		local itemsTab = build.itemsTab
		local sheet = ok({ cmd = "sheet" }).sheet
		assert.are.equal(#itemsTab.orderedSlots, #sheet.slots)
		local stock = { }
		for _, entry in ipairs(sheet.stock) do
			stock[entry.id] = entry
			assert.are.equal(itemsTab.items[entry.id].name, entry.name)
		end
		local bySlot = { }
		for index, entry in ipairs(sheet.slots) do
			local slot = itemsTab.orderedSlots[index]
			bySlot[entry.slot] = entry
			assert.are.equal(slot.slotName, entry.slot)
			assert.are.equal(slot.selItemId or 0, entry.item)
			assert.are.equal(#slot.items - 1, #entry.choices)
			for at, id in ipairs(entry.choices) do
				assert.are.equal(slot.items[at + 1], id)
				assert.is_truthy(stock[id])
			end
		end
		-- Weapon set I is shown, so its weapons are and the second set's aren't
		assert.are.equal(1, sheet.inventory.shownSet)
		assert.is_true(bySlot["Weapon 1"].shown)
		assert.is_false(bySlot["Weapon 1 Swap"].shown)
		assert.are.equal(2, bySlot["Weapon 1 Swap"].weaponSet)
		assert.is_boolean(bySlot["Flask 1"].on)
		assert.is_nil(bySlot["Helmet"].on)
	end)

	it("equips items, ticks flasks and switches weapon sets as the Items tab's controls do, and undoes it", function()
		local ring = loadWithSpareRing()
		local start = ok({ cmd = "save" }).xml
		local startSummary = ok({ cmd = "summary" }).summary
		local startSlots = ok({ cmd = "sheet" }).sheet.slots
		local worn = build.itemsTab.slots["Ring 2"].selItemId
		local edits = {
			{ { cmd = "items.equip", slot = "Ring 2", id = ring }, function(itemsTab)
				local slot = itemsTab.slots["Ring 2"]
				local index = isValueInArray(slot.items, ring)
				slot.selIndex = index
				slot.selFunc(index, slot.list[index])
			end },
			{ { cmd = "items.equip", slot = "Ring 2", id = 0 }, function(itemsTab)
				itemsTab.slots["Ring 2"].selFunc(1, "None")
			end },
			{ { cmd = "items.activate", slot = "Flask 1", on = not build.itemsTab.slots["Flask 1"].active }, function(itemsTab)
				local box = itemsTab.slots["Flask 1"].controls.activate
				box.state = not itemsTab.slots["Flask 1"].active
				box.changeFunc(box.state)
			end },
			{ { cmd = "items.weaponSet", set = 2 }, function(itemsTab)
				itemsTab.controls.weaponSwap2.onClick()
			end },
		}
		for _, edit in ipairs(edits) do
			ok({ cmd = "load", xml = start, name = "Engine fixture" })
			local answer = ok(edit[1])
			assert.is_true(answer.state.canUndo, edit[1].cmd)
			local xml = ok({ cmd = "save" }).xml
			assert.are_not.equal(start, xml, edit[1].cmd)

			ok({ cmd = "load", xml = start, name = "Engine fixture" })
			edit[2](build.itemsTab)
			recalculate()
			assert.are.same(ok({ cmd = "summary" }).summary, answer.summary, edit[1].cmd)
			assert.are.equal(ok({ cmd = "save" }).xml, xml, edit[1].cmd)

			ok({ cmd = "load", xml = start, name = "Engine fixture" })
			ok(edit[1])
			local undone = ok({ cmd = "undo" })
			assert.is_true(undone.state.canRedo, edit[1].cmd)
			assert.are.equal(start, ok({ cmd = "save" }).xml, edit[1].cmd)
			-- Also what PoB's own undo leaves behind: the Activate boxes the calculation reads
			assert.are.same(startSlots, ok({ cmd = "sheet" }).sheet.slots, edit[1].cmd)
			assert.are.same(startSummary, undone.summary, edit[1].cmd)
		end

		-- The sheet follows
		ok({ cmd = "load", xml = start, name = "Engine fixture" })
		ok({ cmd = "items.equip", slot = "Ring 2", id = ring })
		ok({ cmd = "items.weaponSet", set = 2 })
		local sheet = ok({ cmd = "sheet" }).sheet
		assert.are.equal(2, sheet.inventory.shownSet)
		for _, entry in ipairs(sheet.slots) do
			if entry.slot == "Ring 2" then
				assert.are.equal(ring, entry.item)
			elseif entry.slot == "Weapon 1 Swap" then
				assert.is_true(entry.shown)
			elseif entry.slot == "Weapon 1" then
				assert.is_false(entry.shown)
			end
		end
		-- Undone one by one, with the tree, the skills and the configuration in the same history
		ok({ cmd = "skills.main", index = build.mainSocketGroup == 1 and 2 or 1 })
		ok({ cmd = "undo" })
		ok({ cmd = "undo" })
		assert.are.equal(1, ok({ cmd = "sheet" }).sheet.inventory.shownSet)
		ok({ cmd = "undo" })
		assert.are.equal(worn, build.itemsTab.slots["Ring 2"].selItemId)
		assert.are.equal(start, ok({ cmd = "save" }).xml)

		-- Refusals change nothing; what is so already isn't an edit
		assert.matches("can't go in", refused({ cmd = "items.equip", slot = "Helmet", id = ring }))
		assert.matches("no item", refused({ cmd = "items.equip", slot = "Ring 2", id = 9999 }))
		assert.matches("no item slot", refused({ cmd = "items.equip", slot = "Nowhere", id = 0 }))
		assert.matches("no Activate box", refused({ cmd = "items.activate", slot = "Helmet", on = true }))
		assert.matches("1 or 2", refused({ cmd = "items.weaponSet", set = 3 }))
		ok({ cmd = "items.weaponSet", set = 1 })
		ok({ cmd = "items.equip", slot = "Ring 2", id = worn })
		assert.is_false(ok({ cmd = "tree.state" }).state.canUndo)
		assert.are.equal(start, ok({ cmd = "save" }).xml)
	end)

	it("gives the tooltips of PoB's dropdowns, with what the item or gem would give, and changes nothing", function()
		local ring = loadWithSpareRing()
		local start = ok({ cmd = "save" }).xml
		local summary = ok({ cmd = "summary" }).summary
		local text = plain(ok({ cmd = "items.tooltip", id = ring, slot = "Ring 2" }).lines)
		assert.matches("Spare Loop", text)
		assert.matches("Equipping this item in Ring 2 will give you:", text, 1, true)
		assert.matches("no item", refused({ cmd = "items.tooltip", id = 9999, slot = "Ring 2" }))
		assert.matches("no item slot", refused({ cmd = "items.tooltip", id = ring, slot = "Nowhere" }))

		-- A support that supports the main skill: one that supports nothing changes nothing, and PoB says nothing then
		local group = build.mainSocketGroup
		local slot = #build.skillsTab.socketGroupList[group].gemList + 1
		local support = ok({ cmd = "gems.candidates", group = group, slot = slot }).canSupport[1]
		text = plain(ok({ cmd = "gems.compare", group = group, slot = slot, gemId = support }).lines)
		assert.matches(build.data.gems[support].name, text, 1, true)
		assert.matches("Selecting this gem will give you:", text, 1, true)
		assert.matches("there is no gem", refused({ cmd = "gems.compare", group = group, slot = slot, gemId = "nonsense" }))

		assert.are.equal(start, ok({ cmd = "save" }).xml)
		assert.are.same(summary, ok({ cmd = "summary" }).summary)
		assert.is_false(ok({ cmd = "tree.state" }).state.canUndo)
	end)
end)
