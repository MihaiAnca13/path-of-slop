-- Fork feature: Ext/Engine. What a user interface shows beside the tree must be what PoB itself shows: its sidebar,
-- its skill groups, the text of its item tooltips and its configuration options. A change must do what PoB's own
-- controls do.
describe("Engine sheet", function()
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

	-- The configuration options by name
	local function options()
		local byVar = { }
		for _, section in ipairs(ok({ cmd = "sheet" }).sheet.config) do
			for _, option in ipairs(section.options) do
				byVar[option.var] = option
			end
		end
		return byVar
	end

	-- The first option, in PoB's order, that `wanted` accepts
	local function firstOption(wanted)
		for _, section in ipairs(ok({ cmd = "sheet" }).sheet.config) do
			for _, option in ipairs(section.options) do
				if wanted(option) then
					return option
				end
			end
		end
		error("the fixture shows no such option")
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
	end)

	it("gives the sidebar as PoB lists it", function()
		local summary = ok({ cmd = "summary" }).summary
		local list = build.controls.statBox.list
		assert.is_true(#list > 10)
		assert.are.equal(#list, #summary.sidebar)
		for index, row in ipairs(summary.sidebar) do
			if list[index][1] then
				assert.are.equal(tostring(list[index][1]), row[1])
				assert.are.equal(list[index][2] and tostring(list[index][2]) or "", row[2])
			else
				assert.is_false(row)
			end
		end
		assert.is_table(summary.warnings)
		-- The Spirit left over, for the skills
		assert.is_number(summary.stats.SpiritUnreserved)
		assert.are.equal(build.calcsTab.mainOutput.SpiritUnreserved, summary.stats.SpiritUnreserved)
	end)

	it("lists the skill groups and makes another one the main skill", function()
		local skills = ok({ cmd = "sheet" }).sheet.skills
		assert.are.equal(#build.skillsTab.socketGroupList, #skills)
		local main, other
		for _, group in ipairs(skills) do
			local real = build.skillsTab.socketGroupList[group.index]
			assert.are.equal(#real.gemList, #group.gems)
			for index, gem in ipairs(group.gems) do
				assert.is_string(gem.name)
				assert.are.equal(real.gemList[index].level, gem.level)
			end
			if group.main then
				assert.is_nil(main)
				main = group.index
			elseif group.enabled and #group.gems > 0 then
				other = other or group.index
			end
		end
		assert.are.equal(build.mainSocketGroup, main)
		assert.is_truthy(other, "the fixture has one skill group only")

		local before = ok({ cmd = "summary" }).summary
		local answer = ok({ cmd = "skills.main", index = other })
		assert.are.equal(other, build.mainSocketGroup)
		assert.is_false(build.buildFlag)
		-- The numbers are those of the other skill
		assert.are_not.same(before.sidebar, answer.summary.sidebar)
		for _, group in ipairs(ok({ cmd = "sheet" }).sheet.skills) do
			assert.are.equal(group.index == other, group.main)
		end

		assert.matches("no skill group", refused({ cmd = "skills.main", index = #skills + 1 }))
		assert.are.equal(other, build.mainSocketGroup)
	end)

	it("lists the main skill's parts and chooses one as PoB's sidebar does, with undo", function()
		-- No skill of the 0.x data has parts. Give the fixture's main skill two, the second with twice the damage, in
		-- the way 1.0's Hexblast has them (Ext/Data1_0), and take them away again afterwards.
		local mainGroup = build.skillsTab.socketGroupList[build.mainSocketGroup]
		local effect = mainGroup.displaySkillList[mainGroup.mainActiveSkill or 1].activeEffect.grantedEffect
		local kept = { parts = effect.parts, baseMods = { } }
		finally(function()
			effect.parts = kept.parts
			for index, statSet in ipairs(effect.statSets) do
				statSet.baseMods = kept.baseMods[index]
			end
		end)
		effect.parts = { { name = "Curse less than half expired" }, { name = "Curse at least half expired" } }
		for index, statSet in ipairs(effect.statSets) do
			kept.baseMods[index] = statSet.baseMods
			local baseMods = copyTable(statSet.baseMods or { }, true)
			table.insert(baseMods, modLib.createMod("Damage", "MORE", 100, "Spec", 0, 0, { type = "SkillPart", skillPart = 2 }))
			statSet.baseMods = baseMods
		end
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
		mainGroup = build.skillsTab.socketGroupList[build.mainSocketGroup]
		local gem = mainGroup.displaySkillList[mainGroup.mainActiveSkill or 1].activeEffect.srcInstance

		local function mainOf(skills)
			for _, group in ipairs(skills) do
				if group.main then
					return group
				end
				assert.is_nil(group.parts)
				assert.is_nil(group.part)
			end
		end
		local main = mainOf(ok({ cmd = "sheet" }).sheet.skills)
		assert.are.same({ "Curse less than half expired", "Curse at least half expired" }, main.parts)
		assert.are.equal(1, main.part)

		local before = ok({ cmd = "summary" }).summary
		local after = ok({ cmd = "skills.part", part = 2 })
		assert.are.equal(2, gem.skillPart)
		assert.are.equal(2, gem.skillPartCalcs)
		assert.is_false(build.buildFlag)
		assert.is_true(after.state.canUndo)
		assert.are.equal(2, mainOf(ok({ cmd = "sheet" }).sheet.skills).part)
		-- PoB's own numbers for part 2: twice the hit damage
		assert.are.equal(build.calcsTab.mainOutput.TotalDPS, after.summary.stats.TotalDPS)
		assert.is_near(2 * before.stats.TotalDPS, after.summary.stats.TotalDPS, before.stats.TotalDPS * 0.01)
		assert.are_not.same(before.sidebar, after.summary.sidebar)
		-- The Calcs tab follows
		assert.are.equal(2, build.calcsTab.calcsEnv.player.mainSkill.skillPart)

		-- Choosing the part it has already is no edit
		local depth = #build.skillsTab.undo
		ok({ cmd = "skills.part", part = 2 })
		assert.are.equal(depth, #build.skillsTab.undo)

		-- Undo brings part 1 back, with its numbers; redo part 2. One undo goes back to the build as loaded.
		local undone = ok({ cmd = "undo" })
		assert.are.same(before.stats, undone.summary.stats)
		assert.are.equal(1, mainOf(ok({ cmd = "sheet" }).sheet.skills).part)
		assert.is_false(undone.state.canUndo)
		local redone = ok({ cmd = "redo" })
		assert.are.same(after.summary.stats, redone.summary.stats)
		assert.are.equal(2, mainOf(ok({ cmd = "sheet" }).sheet.skills).part)

		-- Refused: a part the skill doesn't have
		assert.matches("no part 3", refused({ cmd = "skills.part", part = 3 }))
		assert.matches("no part 0", refused({ cmd = "skills.part", part = 0 }))
		assert.matches("no part first", refused({ cmd = "skills.part", part = "first" }))
		assert.are.same(after.summary.stats, ok({ cmd = "summary" }).summary.stats)

		-- Saved as PoB saves it: on the gem, and loaded again with the same numbers
		local xml = ok({ cmd = "save" }).xml
		assert.matches('skillPart="2"', xml, 1, true)
		local again = ok({ cmd = "load", xml = xml, name = "Saved" })
		assert.are.same(after.summary.stats, again.summary.stats)
		assert.are.equal(2, mainOf(ok({ cmd = "sheet" }).sheet.skills).part)

		-- A main skill of one part has none to choose from
		local other
		for _, group in ipairs(ok({ cmd = "sheet" }).sheet.skills) do
			if not group.main and group.enabled and #group.gems > 0 and not group.source then
				other = other or group.index
			end
		end
		ok({ cmd = "skills.main", index = other })
		assert.is_nil(mainOf(ok({ cmd = "sheet" }).sheet.skills).parts)
		assert.matches("no parts", refused({ cmd = "skills.part", part = 1 }))
	end)

	it("gives every equipped item in the words of PoB's tooltip", function()
		local items = ok({ cmd = "sheet" }).sheet.items
		local equipped = 0
		for _, slot in ipairs(build.itemsTab.orderedSlots) do
			if build.itemsTab.items[slot.selItemId] then
				equipped = equipped + 1
			end
		end
		assert.is_true(equipped > 5)
		assert.are.equal(equipped, #items)
		for _, entry in ipairs(items) do
			local item = build.itemsTab.items[build.itemsTab.slots[entry.slot].selItemId]
			assert.are.equal(item.name, entry.name)
			assert.are.equal(item.rarity, entry.rarity)
			assert.is_true(#entry.lines > 2)
			local text = { }
			for _, line in ipairs(entry.lines) do
				if line then
					assert.is_number(line[2])
					text[#text + 1] = StripEscapes(line[1])
				end
			end
			assert.is_truthy(table.concat(text, "\n"):find(item.baseName, 1, true), entry.slot.." doesn't name its item")
		end
	end)

	-- The sheet's items by slot
	local function itemsBySlot()
		local bySlot = { }
		for _, entry in ipairs(ok({ cmd = "sheet" }).sheet.items) do
			bySlot[entry.slot] = entry
		end
		return bySlot
	end

	-- Puts a new item into a slot the way PoB's Items tab does, and recalculates
	local function equip(slotName, raw)
		local itemsTab = build.itemsTab
		local item = new("Item"):Item(raw)
		item:NormaliseQuality()
		itemsTab:AddItem(item, true)
		itemsTab.slots[slotName]:SetSelItemId(item.id)
		itemsTab:PopulateSlots()
		itemsTab:AddUndoState()
		build.buildFlag = true
		runCallback("OnFrame")
		return item
	end

	-- Ticks or unticks a flask's or charm's "Activate" box, as its checkbox does
	local function activate(slotName, state)
		local slot = build.itemsTab.slots[slotName]
		slot.active = state
		build.itemsTab.activeItemSet[slotName].active = state
		build.buildFlag = true
		runCallback("OnFrame")
	end

	it("describes every item the way PoB's own objects do", function()
		local itemsTab = build.itemsTab
		local items = ok({ cmd = "sheet" }).sheet.items
		local runes, flasks = 0, 0
		for _, entry in ipairs(items) do
			local slot = itemsTab.slots[entry.slot]
			local item = itemsTab.items[slot.selItemId]
			assert.are.equal(item.base.id, entry.baseId)
			assert.is_truthy(data.itemBases[entry.baseId])
			assert.are.equal(item.quality, entry.quality)
			assert.are.equal(item.corrupted and true or false, entry.corrupted)
			assert.are.equal(item.itemSocketCount, entry.sockets)
			assert.are.equal(item.itemSocketCount, #entry.runes)
			for index, rune in ipairs(entry.runes) do
				local name = item.runes[index]
				assert.are.equal(name ~= nil and name ~= "None" and name or false, rune)
				runes = runes + (rune and 1 or 0)
			end
			assert.are.equal(slot.weaponSet, entry.weaponSet)
			assert.are.equal(slot.parentSlot and slot.parentSlot.slotName, entry.parent)
			if entry.slot:match("^Flask") or entry.slot:match("^Charm") then
				flasks = flasks + 1
				assert.are.equal(slot.active and true or false, entry.on)
				-- A flask that isn't switched on does nothing
				assert.are.equal(entry.on, entry.active)
			else
				assert.is_nil(entry.on)
				-- PoB's calculation uses every piece of the fixture's equipment
				assert.is_true(entry.active, entry.slot.." isn't in use")
				assert.is_truthy(build.calcsTab.mainEnv.player.itemList[entry.slot])
			end
		end
		assert.is_true(runes > 0, "the fixture has no rune in a socket")
		assert.is_true(flasks > 0, "the fixture has no flask")

		local inventory = ok({ cmd = "sheet" }).sheet.inventory
		assert.are.equal(1, inventory.weaponSet)
		assert.are.equal(build.calcsTab.mainEnv.weaponSet, inventory.weaponSet)
		assert.is_false(inventory.ring3)
		assert.are.equal(build.calcsTab.mainEnv.modDB:Flag(nil, "AdditionalRingSlot") and true or false, inventory.ring3)

		-- The Activate box of a flask, as PoB's checkbox sets it
		local flask
		for _, entry in ipairs(items) do
			if entry.slot:match("^Flask") then
				flask = entry.slot
			end
		end
		activate(flask, true)
		assert.is_true(itemsBySlot()[flask].on)
		assert.is_true(itemsBySlot()[flask].active)
		assert.is_true(build.calcsTab.mainEnv.flasks[itemsTab.items[itemsTab.slots[flask].selItemId]])
		activate(flask, false)
		assert.is_false(itemsBySlot()[flask].on)
		assert.is_false(itemsBySlot()[flask].active)
	end)

	it("says which weapon set PoB uses, and that the other one isn't in use", function()
		local itemsTab = build.itemsTab
		local swap = equip("Weapon 1 Swap", [[
Rarity: UNIQUE
Sanguine Diviner
Bone Wand
Item Level: 60
LevelReq: 40
Implicits: 1
Grants Skill: Level 15 Bone Blast
90% increased Spell Damage
Gain 12 Life per enemy killed
]])
		local main = itemsTab.items[itemsTab.slots["Weapon 1"].selItemId]
		local items = itemsBySlot()
		assert.are.equal(1, ok({ cmd = "sheet" }).sheet.inventory.weaponSet)
		assert.are.equal(2, items["Weapon 1 Swap"].weaponSet)
		assert.are.equal(1, items["Weapon 1"].weaponSet)
		assert.is_false(items["Weapon 1 Swap"].active)
		assert.is_true(items["Weapon 1"].active)
		assert.are.equal(main, build.calcsTab.mainEnv.player.itemList["Weapon 1"])

		-- PoB's "II" button: the main skill works in both sets, so the second one is used now
		itemsTab.activeItemSet.weaponSet = 2
		build.buildFlag = true
		runCallback("OnFrame")
		items = itemsBySlot()
		assert.are.equal(2, ok({ cmd = "sheet" }).sheet.inventory.weaponSet)
		assert.is_true(items["Weapon 1 Swap"].active)
		assert.is_false(items["Weapon 1"].active)
		assert.is_false(items["Weapon 2"].active)
		-- The calculation has the swap wand where the first set's wand was
		assert.are.equal(swap, build.calcsTab.mainEnv.player.itemList["Weapon 1"])

		-- Back to "I", with the skill the swap wand grants as the main skill: that skill only works in the second
		-- set, so PoB uses the second set whatever the Items tab shows
		itemsTab.activeItemSet.weaponSet = 1
		build.buildFlag = true
		runCallback("OnFrame")
		local granted
		for _, group in ipairs(ok({ cmd = "sheet" }).sheet.skills) do
			if group.slot == "Weapon 1 Swap" then
				granted = group
			end
		end
		assert.is_truthy(granted, "the swap wand's skill has no group")
		assert.matches("^Item:"..swap.id..":", granted.source)
		assert.are.same({ 2 }, granted.weaponSets)
		ok({ cmd = "skills.main", index = granted.index })
		assert.are.equal(2, build.calcsTab.mainEnv.weaponSet)
		assert.are.equal(2, ok({ cmd = "sheet" }).sheet.inventory.weaponSet)
		assert.is_true(itemsBySlot()["Weapon 1 Swap"].active)
		assert.is_false(itemsBySlot()["Weapon 1"].active)
	end)

	it("knows the third weapon set", function()
		local itemsTab = build.itemsTab
		local third = equip("Weapon 1 Set 3", [[
Rarity: UNIQUE
Sanguine Diviner
Bone Wand
Item Level: 60
LevelReq: 40
Implicits: 1
Grants Skill: Level 15 Bone Blast
90% increased Spell Damage
Gain 12 Life per enemy killed
]])
		-- PoB's "III" button
		itemsTab.activeItemSet.weaponSet = 3
		build.buildFlag = true
		runCallback("OnFrame")
		local sheet = ok({ cmd = "sheet" }).sheet
		local items = itemsBySlot()
		assert.are.equal(3, sheet.inventory.weaponSet)
		assert.are.equal(3, sheet.inventory.shownSet)
		assert.are.equal(3, sheet.inventory.weaponSetCount)
		assert.are.equal(3, items["Weapon 1 Set 3"].weaponSet)
		assert.is_true(items["Weapon 1 Set 3"].active)
		assert.is_false(items["Weapon 1"].active)
		assert.are.equal(third, build.calcsTab.mainEnv.player.itemList["Weapon 1"])
		-- A skill the build put in itself works in all three sets
		local own = 0
		for _, group in ipairs(sheet.skills) do
			if not group.source then
				own = own + 1
				assert.are.same({ 1, 2, 3 }, group.weaponSets)
			end
		end
		assert.is_true(own > 0, "the fixture has no skill of its own")
	end)

	it("says which charms PoB applies: ticked ones, as many as the belt has slots for", function()
		local itemsTab = build.itemsTab
		local env = function()
			return build.calcsTab.mainEnv
		end
		local thawing = equip("Charm 1", "Rarity: MAGIC\nThawing Charm\nThawing Charm\nItem Level: 60\nImplicits: 0\n")
		activate("Charm 1", true)
		-- The fixture's belt has no charm slot: PoB applies no charm, ticked or not
		local inventory = ok({ cmd = "sheet" }).sheet.inventory
		assert.are.equal(0, inventory.charmSlots)
		local items = itemsBySlot()
		assert.is_true(items["Charm 1"].on)
		assert.is_false(items["Charm 1"].active)
		assert.is_true(env().charms[thawing])
		assert.is_nil(env().modDB.conditions.UsingCharm)

		-- A belt with two charm slots, and three ticked charms: the first two in slot order are applied
		equip("Belt", "Rarity: MAGIC\nRawhide Belt\nRawhide Belt\nItem Level: 60\nImplicits: 1\nHas 2 Charm Slots\n")
		equip("Charm 2", "Rarity: MAGIC\nStaunching Charm\nStaunching Charm\nItem Level: 60\nImplicits: 0\n")
		equip("Charm 3", "Rarity: MAGIC\nAntidote Charm\nAntidote Charm\nItem Level: 60\nImplicits: 0\n")
		activate("Charm 2", true)
		activate("Charm 3", true)
		assert.are.equal(2, ok({ cmd = "sheet" }).sheet.inventory.charmSlots)
		items = itemsBySlot()
		assert.is_true(items["Charm 1"].active)
		assert.is_true(items["Charm 2"].active)
		assert.is_true(items["Charm 3"].on)
		assert.is_false(items["Charm 3"].active)
		-- PoB's calculation agrees
		local conditions = env().modDB.conditions
		assert.is_true(conditions.UsingThawingCharm)
		assert.is_true(conditions.UsingStaunchingCharm)
		assert.is_nil(conditions.UsingAntidoteCharm)
		assert.are.equal(0, env().player.output.EmptyCharms)

		-- Unticking the first lets the third in
		activate("Charm 1", false)
		items = itemsBySlot()
		assert.is_false(items["Charm 1"].on)
		assert.is_false(items["Charm 1"].active)
		assert.is_true(items["Charm 2"].active)
		assert.is_true(items["Charm 3"].active)
		assert.is_true(env().modDB.conditions.UsingAntidoteCharm)
		assert.is_nil(env().modDB.conditions.UsingThawingCharm)
	end)

	it("says an item PoB's calculation leaves out isn't in use: a jewel in a socket left out, a ring without the slot", function()
		local itemsTab = build.itemsTab
		local env = function()
			return build.calcsTab.mainEnv
		end

		-- The fixture's jewel in the tree: in use while its socket is allocated, still listed but not in use without it
		local socket
		for _, slot in pairs(itemsTab.sockets) do
			if itemsTab.items[slot.selItemId] then
				socket = slot
			end
		end
		assert.is_truthy(socket, "the fixture has no jewel in the tree")
		assert.is_true(itemsBySlot()[socket.slotName].active)
		ok({ cmd = "tree.dealloc", id = socket.nodeId })
		local entry = itemsBySlot()[socket.slotName]
		assert.is_truthy(entry, "the jewel of a socket that isn't allocated isn't listed")
		assert.is_false(entry.active)
		assert.is_nil(env().player.itemList[socket.slotName])
		ok({ cmd = "tree.undo" })
		assert.is_true(itemsBySlot()[socket.slotName].active)
		assert.is_truthy(env().player.itemList[socket.slotName])

		-- The node that gives a third ring slot, and the ascendancy and class it belongs to
		local finger
		for _, node in pairs(build.spec.nodes) do
			if node.ascendancyName and node.modList and node.modList:Flag(nil, "AdditionalRingSlot") then
				finger = node
			end
		end
		assert.is_truthy(finger, "no ascendancy node gives a third ring slot")
		local classId, ascendClassId
		for id, class in pairs(build.spec.tree.classes) do
			for ascendId, ascendClass in pairs(class.classes) do
				if ascendId ~= 0 and ascendClass.id == finger.ascendancyName then
					classId, ascendClassId = id, ascendId
				end
			end
		end
		-- That ascendancy, as PoB's class and ascendancy drop-downs pick it
		build.spec:SelectClass(classId)
		build.spec:SelectAscendClass(ascendClassId)
		build.spec:AddUndoState()
		build.buildFlag = true
		runCallback("OnFrame")

		-- A ring in the third ring slot of a build without one: listed, not in use
		local ring = equip("Ring 3", "Rarity: MAGIC\nIron Ring\nIron Ring\nItem Level: 60\nImplicits: 0\n")
		assert.is_false(ok({ cmd = "sheet" }).sheet.inventory.ring3)
		assert.is_truthy(itemsBySlot()["Ring 3"], "a ring in the third slot isn't listed")
		assert.is_false(itemsBySlot()["Ring 3"].active)
		assert.is_nil(env().player.itemList["Ring 3"])

		-- With the node the slot shows and PoB uses the ring
		ok({ cmd = "tree.alloc", id = finger.id })
		assert.is_true(ok({ cmd = "sheet" }).sheet.inventory.ring3)
		assert.is_true(itemsTab.slots["Ring 3"]:IsShown())
		assert.is_true(itemsBySlot()["Ring 3"].active)
		assert.are.equal(ring, env().player.itemList["Ring 3"])

		ok({ cmd = "tree.dealloc", id = finger.id })
		assert.is_false(ok({ cmd = "sheet" }).sheet.inventory.ring3)
		assert.is_false(itemsBySlot()["Ring 3"].active)
	end)

	it("describes every gem and group the way PoB's own objects do", function()
		local skills = ok({ cmd = "sheet" }).sheet.skills
		local attributes = { [colorCodes.STRENGTH] = "Str", [colorCodes.DEXTERITY] = "Dex", [colorCodes.INTELLIGENCE] = "Int" }
		local fromItem, supports, icons = 0, 0, 0
		for _, group in ipairs(skills) do
			local real = build.skillsTab.socketGroupList[group.index]
			assert.are.equal(real.source, group.source)
			assert.are.equal(real.includeInFullDPS and real.enabled and true or false, group.fullDPS)
			-- The sets PoB's own label names
			local label = build.skillsTab:GetSocketGroupWeaponSetLabel(real)
			assert.are.same(({ Both = { 1, 2 }, ["Set 1"] = { 1 }, ["Set 2"] = { 2 } })[label], group.weaponSets)
			if real.source then
				fromItem = fromItem + 1
			end
			for index, gem in ipairs(group.gems) do
				local realGem = real.gemList[index]
				local gemData = realGem.gemData
				local effect = realGem.grantedEffect or gemData and gemData.grantedEffect
				assert.are.equal(index, gem.slot)
				assert.are.equal(realGem.gemId, gem.id)
				if gem.id then
					assert.are.equal(gemData, data.gems[gem.id])
				end
				assert.are.equal(gemData and gemData.gameId, gem.gameId)
				assert.are.equal(effect.id, gem.skillId)
				assert.are.equal(effect, data.skills[gem.skillId])
				assert.are.equal(effect.icon, gem.icon)
				assert.are.equal(attributes[realGem.color], gem.attr)
				assert.are.equal(gemData and gemData.Tier, gem.tier)
				assert.are.equal(gemData and gemData.naturalMaxLevel, gem.maxLevel)
				assert.are.equal(realGem.count or 1, gem.count)
				assert.are.equal(realGem.corrupted, gem.corrupted)
				if gem.support then
					supports = supports + 1
					assert.is_nil(gem.icon)
				elseif gem.icon then
					icons = icons + 1
				end
				-- PoB's own tooltip for the gem, line by line
				local tooltip = new("Tooltip"):Tooltip()
				LoadModule("Classes/GemTooltip").AddGemTooltip(tooltip, build, realGem, { includeBuildPlannerNote = true })
				local expected = { }
				for _, line in ipairs(tooltip.lines) do
					if line.text then
						table.insert(expected, tostring(line.text))
					end
				end
				local got = { }
				for _, line in ipairs(gem.lines) do
					if line then
						table.insert(got, line[1])
					end
				end
				assert.is_true(#got > 5)
				assert.are.same(expected, got)
			end
		end
		assert.is_true(fromItem > 0, "the fixture has no skill an item grants")
		assert.is_true(supports > 0 and icons > 0)
	end)

	it("gives the Calcs tab as PoB shows it", function()
		local tab = build.calcsTab
		local actor = tab.calcsEnv.player
		local calcs = ok({ cmd = "sheet" }).sheet.calcs
		assert.is_true(#calcs > 20)
		for _, section in ipairs(calcs) do
			assert.is_string(section.name)
			assert.is_true(#section.name > 0)
			assert.is_string(section.colour)
			assert.are.equal("^", section.colour:sub(1, 1))
			assert.is_boolean(section.collapsed)
			local labelled = false
			for _, row in ipairs(section.rows) do
				labelled = labelled or row.label ~= nil
				for _, cell in ipairs(row.cells) do
					assert.is_string(cell)
				end
			end
			assert.is_true(labelled, section.name.." has no row with a label")
		end

		-- The sections are PoB's, in PoB's order
		local shown, byLabel = { }, { }
		for _, section in ipairs(tab.sectionList) do
			if section.id ~= "SkillSelect" and tab:CheckFlag(section) then
				for _, subSection in ipairs(section.subSection) do
					shown[#shown + 1] = subSection.label
					byLabel[subSection.label] = subSection
				end
			end
		end
		local at = 1
		for _, section in ipairs(calcs) do
			assert.is_truthy(byLabel[section.name], section.name.." isn't a section of PoB")
			while shown[at] ~= section.name do
				at = at + 1
				assert.is_true(at <= #shown, section.name.." is out of PoB's order")
			end
			at = at + 1
		end

		-- A single value is written as PoB writes it
		local checked = 0
		for index = 1, 10 do
			local section = calcs[index]
			for _, row in ipairs(section.rows) do
				if row.label and #row.cells == 1 and row.cells[1] ~= "" then
					local colData
					for _, rowData in ipairs(byLabel[section.name].data) do
						if rowData.label == row.label and #rowData == 1 and rowData[1].format and tab:CheckFlag(rowData) then
							colData = rowData[1]
							break
						end
					end
					assert.is_truthy(colData, section.name..": "..row.label.." isn't a single value of PoB")
					assert.are.equal(formatCalcStr(colData.format, actor, colData), row.cells[1])
					checked = checked + 1
					break
				end
			end
		end
		assert.is_true(checked >= 5)

		-- After an edit that changes the numbers, the export follows
		local boss = options().enemyIsBoss
		ok({ cmd = "config.set", var = "enemyIsBoss", value = boss.selected == 1 and 2 or 1 })
		assert.are_not.same(calcs, ok({ cmd = "sheet" }).sheet.calcs)
	end)

	it("lists the configuration options PoB shows for the build", function()
		local tab = build.configTab
		local sections = ok({ cmd = "sheet" }).sheet.config
		assert.is_true(#sections >= 3)
		local seen, count = { }, 0
		for _, section in ipairs(sections) do
			assert.is_string(section.name)
			assert.is_true(#section.options > 0)
			for _, option in ipairs(section.options) do
				assert.is_nil(seen[option.var], option.var.." is listed twice")
				seen[option.var] = true
				count = count + 1
				local control = tab.varControls[option.var]
				assert.is_truthy(control, option.var.." isn't an option of PoB")
				assert.is_true(control.shown(control))
				assert.is_string(option.label)
				if option.kind == "check" then
					assert.are.equal(tab.input[option.var] and true or false, option.value)
				elseif option.kind == "number" then
					assert.are.equal(tab.input[option.var], option.value)
					assert.are.equal(tab.placeholder[option.var], option.placeholder)
				else
					assert.are.equal("list", option.kind)
					assert.are.equal(#control.list, #option.choices)
					local value = tab.input[option.var]
					if value == nil then
						value = tab:GetDefaultState(option.var)
					end
					assert.are.equal(value, control.list[option.selected].val)
				end
			end
		end
		assert.is_true(count > 30)
		-- PoB works out the enemy's level and stats when none are typed
		local level = options().enemyLevel
		assert.is_nil(level.value)
		assert.is_true(level.placeholder > 0)
	end)

	it("sets options the way PoB's Configuration tab does", function()
		local tab = build.configTab
		local before = ok({ cmd = "summary" }).summary

		-- A list is set by the number of the choice
		local boss = options().enemyIsBoss
		local choice = boss.selected == 1 and 2 or 1
		local answer = ok({ cmd = "config.set", var = "enemyIsBoss", value = choice })
		assert.are.equal(tab.varControls.enemyIsBoss.list[choice].val, tab.input.enemyIsBoss)
		assert.is_false(build.buildFlag)
		assert.are_not.same(before.stats, answer.summary.stats)
		assert.are.equal(choice, options().enemyIsBoss.selected)
		assert.is_true(options().enemyIsBoss.changed)

		-- A number is typed, or the field emptied again
		ok({ cmd = "config.set", var = "enemyLevel", value = 40 })
		assert.are.equal(40, tab.input.enemyLevel)
		assert.are.equal(40, tab.enemyLevel)
		assert.are.equal(40, options().enemyLevel.value)
		ok({ cmd = "config.set", var = "enemyLevel", value = "" })
		assert.is_nil(tab.input.enemyLevel)
		assert.is_nil(options().enemyLevel.value)

		-- A check is ticked or not
		local check = firstOption(function(option)
			return option.kind == "check" and option.value == false
		end)
		ok({ cmd = "config.set", var = check.var, value = true })
		assert.is_true(tab.input[check.var])
		assert.is_true(options()[check.var].value)
		ok({ cmd = "config.set", var = check.var, value = false })
		assert.is_false(tab.input[check.var])
	end)

	it("refuses values an option can't take, and changes nothing", function()
		local tab = build.configTab
		local before = ok({ cmd = "summary" }).summary
		local check = firstOption(function(option)
			return option.kind == "check"
		end)
		local checked = tab.input[check.var]

		assert.matches("no configuration option", refused({ cmd = "config.set", var = "noSuchOption", value = true }))
		assert.matches("true or false", refused({ cmd = "config.set", var = check.var, value = 1 }))
		assert.matches("isn't a number", refused({ cmd = "config.set", var = "enemyLevel", value = "high" }))
		assert.matches("isn't a number", refused({ cmd = "config.set", var = "enemyLevel", value = 40.5 }))
		assert.matches("no choice number", refused({ cmd = "config.set", var = "enemyIsBoss", value = 99 }))

		assert.are.equal(checked, tab.input[check.var])
		assert.is_nil(tab.input.enemyLevel)
		assert.are.same(before, ok({ cmd = "summary" }).summary)
	end)

	it("saves the configuration with the build", function()
		local boss = options().enemyIsBoss
		local choice = boss.selected == 1 and 2 or 1
		ok({ cmd = "config.set", var = "enemyIsBoss", value = choice })
		local edited = ok({ cmd = "config.set", var = "enemyLevel", value = 40 })

		local again = ok({ cmd = "load", xml = ok({ cmd = "save" }).xml, name = "Saved" })
		assert.are.same(edited.summary.stats, again.summary.stats)
		local saved = options()
		assert.are.equal(choice, saved.enemyIsBoss.selected)
		assert.are.equal(40, saved.enemyLevel.value)
	end)
end)
