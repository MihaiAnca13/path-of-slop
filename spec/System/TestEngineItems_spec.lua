-- Fork feature: Ext/Engine. The Stash must list the items PoB's Items tab lists, with its filters, show PoB's tooltips,
-- and add, equip and delete items as PoB's lists and slots do, with undo; shared items live in PoB's Settings.xml.
describe("Engine items", function()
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

	local function tab()
		return build.itemsTab
	end

	-- PoB's own tooltip for an item, as the lines the engine gives
	local function pobTooltip(item, dbMode)
		local tooltip = new("Tooltip"):Tooltip()
		tab():AddItemTooltip(tooltip, item, nil, dbMode)
		local texts = { }
		for _, line in ipairs(tooltip.lines) do
			if line.text then
				table.insert(texts, tostring(line.text))
			end
		end
		return texts
	end

	local function texts(lines)
		local list = { }
		for _, line in ipairs(lines) do
			if line then
				table.insert(list, line[1])
			end
		end
		return list
	end

	-- A unique (or template) of PoB's of this item type, the first by name
	local function first(db, itemType)
		local names = { }
		for name, item in pairs(main[db].list) do
			if item.type == itemType then
				table.insert(names, name)
			end
		end
		table.sort(names)
		assert.is_truthy(names[1], "PoB has no "..db.." of type "..itemType)
		return names[1]
	end

	local function equippedIn(slotName)
		return tab().items[tab().slots[slotName].selItemId]
	end

	local function count(list)
		local total = 0
		for _ in pairs(list) do
			total = total + 1
		end
		return total
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
	end)

	it("lists the build's items as PoB's list of them does, for each loadout filter", function()
		local answer = ok({ cmd = "items.list" })
		local control = tab().controls.itemList
		assert.are.equal(1, answer.loadout)
		assert.are.same(control.controls.loadoutFilter.list, answer.loadouts)
		assert.are.equal(#tab().itemOrderList, #answer.items)
		for index, row in ipairs(answer.items) do
			local item = tab().items[row.id]
			assert.are.equal(tab().itemOrderList[index], row.id)
			assert.are.equal(item.name, row.name)
			assert.are.equal(control:GetRowValue(1, index, row.id), row.label)
			local slot = tab():GetEquippedSlotForItem(item)
			assert.are.equal(slot and slot.slotName, row.equipped)
		end
		-- An item that isn't equipped is "Unused", and the "Unused Items" filter shows only those
		local spare = new("Item"):Item("Rarity: RARE\nSpare Band\nRuby Ring\nItem Level: 60\nImplicits: 0\n+20 to maximum Life")
		tab():AddItem(spare, true)
		local unused = ok({ cmd = "items.list", loadout = 3 })
		assert.are.equal(3, unused.loadout)
		assert.are.equal(1, #unused.items)
		assert.are.equal(spare.id, unused.items[1].id)
		assert.is_true(unused.items[1].unused)
		assert.matches("Unused", unused.items[1].label)
		-- The list itself is left as it was
		assert.are.equal(1, control.controls.loadoutFilter.selIndex)
		assert.matches("loadout filters 1 to", refused({ cmd = "items.list", loadout = 99 }))
	end)

	it("lists PoB's uniques and templates with the filters of its Items tab", function()
		for _, db in ipairs({ "unique", "rare" }) do
			local catalog = ok({ cmd = "items.catalog", db = db })
			local data = main[db == "unique" and "uniqueDB" or "rareDB"]
			assert.are.equal(count(data.list), #catalog.items)
			for _, row in ipairs(catalog.items) do
				assert.are.equal(data.list[row.name].baseName, row.base)
			end
		end

		-- Every filter at its first choice: PoB's list as the Items tab first shows it
		local control = tab().controls.uniqueDB
		local answer = ok({ cmd = "items.db", db = "unique" })
		local names = { }
		for _, box in ipairs(answer.filters) do
			names[box.name] = box
			assert.are.same(control.controls[box.name].list, box.choices)
			assert.are.equal(1, box.selected)
		end
		assert.is_truthy(names.slot and names.type and names.league and names.requirement and names.obtainable and names.searchMode)
		assert.is_truthy(answer.sorts and answer.sorts[1].stat == nil)
		local expected = { }
		for name, item in pairs(main.uniqueDB.list) do
			if control:DoesItemMatchFilters(item) then
				table.insert(expected, name)
			end
		end
		assert.are.equal(#expected, #answer.names)

		-- A slot, a search by name, and a search anywhere, as PoB's own control filters them
		local ring = isValueInArray(control.slotList, "Ring")
		local cases = {
			{ slot = ring },
			{ search = "life", searchMode = 2 },
			{ search = "life", searchMode = 1, obtainable = 2 },
		}
		for _, case in ipairs(cases) do
			local got = ok({ cmd = "items.db", db = "unique", slot = case.slot, search = case.search, searchMode = case.searchMode, obtainable = case.obtainable })
			control.controls.slot.selIndex = case.slot or 1
			control.controls.searchMode.selIndex = case.searchMode or 1
			control.controls.obtainable.selIndex = case.obtainable or 1
			control.controls.search.buf = case.search or ""
			local want = { }
			for name, item in pairs(main.uniqueDB.list) do
				if control:DoesItemMatchFilters(item) then
					table.insert(want, name)
				end
			end
			control.controls.slot.selIndex, control.controls.searchMode.selIndex, control.controls.obtainable.selIndex, control.controls.search.buf = 1, 1, 1, ""
			assert.are.equal(#want, #got.names)
			assert.is_true(#got.names > 0)
			local seen = { }
			for _, name in ipairs(got.names) do
				seen[name] = true
			end
			for _, name in ipairs(want) do
				assert.is_true(seen[name], name)
			end
		end
		-- In PoB's order by name, which leaves out a leading "The"
		local sorted = ok({ cmd = "items.db", db = "unique", slot = ring }).names
		for index = 2, #sorted do
			assert.is_true(sorted[index - 1]:gsub("^The ", "") <= sorted[index]:gsub("^The ", ""))
		end
		-- The templates have only the slot, type and search boxes
		local rare = ok({ cmd = "items.db", db = "rare" })
		assert.are.equal(3, #rare.filters)
		assert.is_nil(rare.sorts)
		assert.matches("choices 1 to", refused({ cmd = "items.db", db = "rare", slot = 99 }))
	end)

	it("sorts uniques by a stat as PoB's unique list does", function()
		local control = tab().controls.uniqueDB
		local ring = isValueInArray(control.slotList, "Ring")
		local names = ok({ cmd = "items.db", db = "unique", slot = ring }).names
		local answer = ok({ cmd = "items.power", db = "unique", names = names, stat = "Life" })
		assert.are.equal(#names, #answer.rows)

		-- PoB's control, with its slot box on rings and its sort box on Life
		control.controls.slot.selIndex = ring
		control.controls.obtainable.selIndex = 1
		control:SetSortMode("Life")
		control.list = { }
		local builder = coroutine.create(control.ListBuilder)
		while coroutine.status(builder) ~= "dead" do
			local resumed, err = coroutine.resume(builder, control)
			assert.is_true(resumed, err)
		end
		local byName = { }
		for _, row in ipairs(answer.rows) do
			byName[row.name] = row.value
		end
		for _, item in ipairs(control.list) do
			local value = item.measuredPower ~= -math.huge and item.measuredPower or nil
			assert.are.equal(value, byName[item.name], item.name)
		end
		assert.matches("not 'Nonsense'", refused({ cmd = "items.power", db = "unique", names = names, stat = "Nonsense" }))
	end)

	it("gives PoB's tooltip of an item of any list, with the slots it fits", function()
		local name = first("uniqueDB", "Ring")
		local answer = ok({ cmd = "items.tooltip", db = "unique", name = name })
		assert.are.same(pobTooltip(main.uniqueDB.list[name], true), texts(answer.lines))
		assert.are.same({ "Ring 1", "Ring 2" }, answer.slots)
		local joined = table.concat(texts(answer.lines), "\n")
		assert.matches("Equipping this item in Ring 1 will give you", joined)
		assert.matches("Equipping this item in Ring 2 will give you", joined)

		local id = tab().slots["Weapon 1"].selItemId
		local own = ok({ cmd = "items.tooltip", id = id })
		assert.are.same(pobTooltip(tab().items[id]), texts(own.lines))
		assert.matches("Removing this item from", table.concat(texts(own.lines), "\n"))

		local raw = ok({ cmd = "items.tooltip", raw = "Rarity: RARE\nSpare Band\nRuby Ring\nItem Level: 60\nImplicits: 0\n+20 to maximum Life" })
		assert.are.equal("Spare Band, Ruby Ring", raw.item.name)
		assert.are.same({ "Ring 1", "Ring 2" }, raw.slots)
		assert.matches("no unique named", refused({ cmd = "items.tooltip", db = "unique", name = "Nothing at all" }))
		assert.matches("no item 999", refused({ cmd = "items.tooltip", id = 999 }))
	end)

	it("adds, equips and deletes items as PoB's lists and slots do, and undoes it all in order", function()
		local items = #tab().itemOrderList
		local summaries = { ok({ cmd = "summary" }).summary }
		local xmls = { ok({ cmd = "save" }).xml }
		local ring = first("uniqueDB", "Ring")
		local template = first("rareDB", "Ring")
		local edits = {
			-- A copy into the build's items, not equipped
			{ cmd = "items.add", db = "unique", name = ring },
			-- Dropped on a slot
			{ cmd = "items.equip", db = "unique", name = ring, slot = "Ring 2" },
			-- Ctrl+click with Shift: the second ring slot
			{ cmd = "items.equip", db = "rare", name = template, second = true },
			{ cmd = "items.delete", unused = true },
			{ cmd = "items.sort" },
		}
		for _, edit in ipairs(edits) do
			local answer = ok(edit)
			assert.is_true(answer.state.canUndo)
			table.insert(summaries, answer.summary)
			table.insert(xmls, ok({ cmd = "save" }).xml)
		end
		-- The template is in Ring 2, the unique that was there is unused and was deleted
		assert.are.equal(main.rareDB.list[template].name, equippedIn("Ring 2").name)
		for _, id in ipairs(tab().itemOrderList) do
			assert.are_not.equal(ring, tab().items[id].name)
		end
		for index = #edits, 1, -1 do
			local answer = ok({ cmd = "undo" })
			assert.are.same(summaries[index], answer.summary, index)
			assert.are.equal(xmls[index], ok({ cmd = "save" }).xml, index)
		end
		assert.are.equal(items, #tab().itemOrderList)
		for index = 1, #edits do
			local answer = ok({ cmd = "redo" })
			assert.are.same(summaries[index + 1], answer.summary, index)
			assert.are.equal(xmls[index + 1], ok({ cmd = "save" }).xml, index)
		end
	end)

	it("equips an item into a slot it fits and nowhere else", function()
		local ring = first("uniqueDB", "Ring")
		local before = equippedIn("Ring 1")
		ok({ cmd = "items.equip", db = "unique", name = ring, slot = "Ring 1" })
		assert.are.equal(ring, equippedIn("Ring 1").name)
		-- The ring that was there stays in the build's items
		assert.is_truthy(tab().items[before.id])
		assert.is_false(ok({ cmd = "undo" }).state.canUndo)
		assert.are.equal(before.id, equippedIn("Ring 1").id)
		assert.matches("can't go in Helmet", refused({ cmd = "items.equip", db = "unique", name = ring, slot = "Helmet" }))
		assert.matches("no item slot 'Nowhere'", refused({ cmd = "items.equip", db = "unique", name = ring, slot = "Nowhere" }))
		-- The same item where it is already changes nothing and adds no step
		assert.is_false(ok({ cmd = "items.equip", id = before.id, slot = "Ring 1" }).state.canUndo)
	end)

	it("Ctrl+click on an equipped item of the build takes it out, as in PoB", function()
		local id = tab().slots["Ring 1"].selItemId
		ok({ cmd = "items.equip", id = id })
		assert.are.equal(0, tab().slots["Ring 1"].selItemId)
		ok({ cmd = "undo" })
		assert.are.equal(id, tab().slots["Ring 1"].selItemId)
	end)

	it("deletes one item, the unused ones, or all, and undo brings them back", function()
		local count = #tab().itemOrderList
		local id = tab().slots["Ring 1"].selItemId
		ok({ cmd = "items.delete", id = id })
		assert.are.equal(count - 1, #tab().itemOrderList)
		assert.are.equal(0, tab().slots["Ring 1"].selItemId)
		ok({ cmd = "undo" })
		assert.are.equal(id, tab().slots["Ring 1"].selItemId)
		ok({ cmd = "items.delete", all = true })
		assert.are.equal(0, #tab().itemOrderList)
		assert.matches("has no items", refused({ cmd = "items.delete", all = true }))
		ok({ cmd = "undo" })
		assert.are.equal(count, #tab().itemOrderList)
		-- Del Unused takes out the items the list calls unused, and only those
		local unused = 0
		for _, row in ipairs(ok({ cmd = "items.list" }).items) do
			unused = unused + (row.unused and 1 or 0)
		end
		tab():AddItem(new("Item"):Item("Rarity: RARE\nSpare Band\nRuby Ring\nItem Level: 60\nImplicits: 0\n+20 to maximum Life"), true)
		ok({ cmd = "items.delete", unused = true })
		assert.are.equal(count - unused, #tab().itemOrderList)
		for _, row in ipairs(ok({ cmd = "items.list" }).items) do
			assert.is_false(row.unused)
		end
		assert.matches("no unused items", refused({ cmd = "items.delete", unused = true }))
	end)

	it("keeps added and equipped items in the saved build", function()
		local ring = first("uniqueDB", "Ring")
		ok({ cmd = "items.equip", db = "unique", name = ring, slot = "Ring 2" })
		local xml = ok({ cmd = "save" }).xml
		ok({ cmd = "load", xml = xml, name = "Engine fixture" })
		assert.are.equal(ring, equippedIn("Ring 2").name)
	end)

	it("keeps shared items in PoB's Settings.xml, leaving the rest of the file as it is", function()
		local file = os.tmpname()
		local settings = io.open(file, "w")
		settings:write('<?xml version="1.0" encoding="UTF-8"?>\n<PathOfBuilding2>\n\t<Accounts lastAccountName="someone" lastToken="secret"/>\n\t<SharedItems>\n\t\t<ItemSet title="Kept">\n\t\t</ItemSet>\n\t</SharedItems>\n\t<Misc buildSortMode="NAME"/>\n</PathOfBuilding2>\n')
		settings:close()
		assert.are.equal(0, #ok({ cmd = "items.shared", file = file }).items)

		local ring = first("uniqueDB", "Ring")
		local shared = ok({ cmd = "items.share", file = file, db = "unique", name = ring })
		assert.are.equal(1, #shared.items)
		assert.are.equal(ring, shared.items[1].name)
		local id = tab().slots["Weapon 1"].selItemId
		shared = ok({ cmd = "items.share", file = file, id = id })
		assert.are.equal(2, #shared.items)

		-- PoB reads it as its own shared list
		local before = main.sharedItemList
		local userPath = main.userPath
		main.sharedItemList, main.sharedItemSetList = { }, { }
		main.userPath = file:gsub("[^/\\]+$", "")
		local name = file:match("[^/\\]+$")
		local load = common.xml.LoadXMLFile
		common.xml.LoadXMLFile = function(path)
			return load(path:gsub("Settings%.xml$", name))
		end
		main:LoadSharedItems()
		common.xml.LoadXMLFile = load
		assert.are.equal(2, #main.sharedItemList)
		assert.are.equal(ring, main.sharedItemList[1].name)
		assert.are.equal(tab().items[id].name, main.sharedItemList[2].name)
		assert.are.equal(1, #main.sharedItemSetList)
		main.sharedItemList, main.userPath = before, userPath

		-- The rest of the file is kept
		local root = common.xml.LoadXMLFile(file)
		local elems = { }
		for _, node in ipairs(root[1]) do
			if type(node) == "table" then
				elems[node.elem] = node
			end
		end
		assert.are.equal("secret", elems.Accounts.attrib.lastToken)
		assert.are.equal("NAME", elems.Misc.attrib.buildSortMode)

		-- A shared item goes into the build and on a slot from its text
		local raw = shared.items[1].raw
		ok({ cmd = "items.equip", raw = raw, slot = "Ring 2" })
		assert.are.equal(ring, equippedIn("Ring 2").name)

		assert.matches("have changed", refused({ cmd = "items.unshare", file = file, index = 1, raw = "something else" }))
		shared = ok({ cmd = "items.unshare", file = file, index = 1, raw = raw })
		assert.are.equal(1, #shared.items)
		assert.are.equal(tab().items[id].name, shared.items[1].name)
		os.remove(file)

		-- No file yet: an empty list, and sharing makes one
		assert.are.equal(0, #ok({ cmd = "items.shared", file = file }).items)
		assert.are.equal(1, #ok({ cmd = "items.share", file = file, db = "unique", name = ring }).items)
		os.remove(file)
	end)
end)
