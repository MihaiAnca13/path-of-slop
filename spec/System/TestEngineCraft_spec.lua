-- Fork feature: Ext/Engine. PoB's item viewer from the window: crafting an item, making one from its text or a paste,
-- opening one of the build's to change it, and the viewer's windows (Add modifier, Anoint, Corrupt), each the same as
-- PoB's own controls make it; then putting it into the build with undo.
describe("Engine item viewer", function()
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

	local function bench(tbl)
		tbl.cmd = "items.bench"
		return ok(tbl)
	end

	-- A control the answer describes, by name
	local function control(answer, name)
		for _, row in ipairs(answer.controls) do
			if row.name == name then
				return row
			end
		end
	end

	-- The first choice of a list whose words match
	local function choice(row, pattern)
		assert.is_truthy(row, "no such list")
		for index, entry in ipairs(row.choices) do
			if entry.label:match(pattern) then
				return index
			end
		end
		error("no choice of "..row.name.." matches "..pattern)
	end

	local function texts(lines)
		local list = { }
		for _, line in ipairs(lines) do
			if line then
				table.insert(list, line[1])
			end
		end
		return table.concat(list, "\n")
	end

	local function equippedIn(slotName)
		return tab().items[tab().slots[slotName].selItemId]
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
	end)

	it("crafts an item as PoB's Craft item window and the viewer's affix lists make it, and puts it in a slot with undo", function()
		-- The Craft item window as PoB opens it
		local window = bench({ popup = { name = "craft" } }).popup
		assert.are.equal("Craft Item", window.title)
		local rarity = choice(control(window, "rarity"), "Rare")
		local ring = choice(control(window, "type"), "^Ring$")
		window = bench({ popup = { name = "craft", set = { { control = "rarity", select = rarity }, { control = "type", select = ring } } } }).popup
		local ruby = choice(control(window, "base"), "^Ruby Ring")
		assert.are.equal("Ruby Ring", control(window, "base").choices[ruby].name)
		local made = { { control = "rarity", select = rarity }, { control = "title", text = "Test Band" }, { control = "type", select = ring }, { control = "base", select = ruby } }
		-- The base's tooltip, as PoB's base list shows it
		local tip = bench({ popup = { name = "craft", set = made, tip = { control = "base", index = ruby } } }).tip
		assert.matches("Ruby Ring", texts(tip))
		local answer = bench({ popup = { name = "craft", set = made, press = "save" } })
		assert.is_nil(answer.popup)
		local item = answer.bench
		assert.are.equal("Add to build", item.keep)
		assert.is_nil(item.id)
		local crafted = item.raw

		-- Two prefixes and two suffixes, each at a roll, as the viewer's lists and sliders choose them
		local picks = {
			{ "displayItemAffix1", "maximum Life", 1 },
			{ "displayItemAffix2", "maximum Mana", 0.5 },
			{ "displayItemAffix4", "Fire Resistance", 0.9 },
			{ "displayItemAffix5", "Cold Resistance", 0.25 },
		}
		for _, pick in ipairs(picks) do
			local list = control(item, pick[1])
			assert.is_truthy(list, pick[1].." isn't shown")
			pick[4] = choice(list, pick[2])
			item = bench({ raw = item.raw, act = { control = pick[1], select = pick[4] } }).bench
			assert.are.equal(pick[4], control(item, pick[1]).selected)
			assert.is_truthy(control(item, pick[1]).tierList[1].affix)
			local slider = pick[1]:gsub("Affix", "AffixRange")
			item = bench({ raw = item.raw, act = { control = slider, value = pick[3] } }).bench
			assert.is_truthy(control(item, slider).tip)
		end
		assert.matches("Prefix: {range:1}", item.raw)
		assert.matches("Suffix: ", item.raw)
		-- What equipping it would change, in each ring slot
		assert.matches("Equipping this item in Ring 1 will give you", texts(item.lines))
		assert.are.same({ "Ring 1", "Ring 2" }, item.slots)
		-- A choice's tooltip says what adding that modifier would give
		local lightning = choice(control(item, "displayItemAffix6"), "Lightning Resistance")
		assert.matches("Adding this mod will give", texts(bench({ raw = item.raw, tip = { control = "displayItemAffix6", index = lightning } }).tip))

		-- PoB's own window and viewer, clicked the same way, make the same item
		tab():CraftItem()
		local popup = main.popups[1]
		popup.controls.rarity.selIndex = rarity
		popup.controls.title:SetText("Test Band", true)
		popup.controls.type:SetSel(ring)
		popup.controls.base:SetSel(ruby)
		popup.controls.save.onClick()
		assert.are.equal(crafted, tab().displayItem:BuildRaw())
		for _, pick in ipairs(picks) do
			tab().controls[pick[1]]:SetSel(pick[4])
			tab().controls[pick[1]:gsub("Affix", "AffixRange")]:SetVal(pick[3])
		end
		assert.are.equal(tab().displayItem:BuildRaw(), item.raw)
		tab():SetDisplayItem()

		-- Into Ring 1, in place of Woe Loop
		local before = ok({ cmd = "summary" }).summary
		local xml = ok({ cmd = "save" }).xml
		local items = #tab().itemOrderList
		local kept = ok({ cmd = "items.keep", raw = item.raw, slot = "Ring 1" })
		assert.is_true(kept.state.canUndo)
		assert.are.equal(items + 1, #tab().itemOrderList)
		assert.are.equal("Test Band", equippedIn("Ring 1").title)
		assert.are.equal(item.raw, equippedIn("Ring 1"):BuildRaw())
		assert.are_not.same(before, kept.summary)
		local saved = ok({ cmd = "save" }).xml
		assert.matches("Crafted: true", saved)
		ok({ cmd = "undo" })
		assert.are.same(before, ok({ cmd = "summary" }).summary)
		assert.are.equal(xml, ok({ cmd = "save" }).xml)
		ok({ cmd = "redo" })
		assert.are.same(kept.summary, ok({ cmd = "summary" }).summary)

		-- The saved build, opened again, has the same item where it was
		ok({ cmd = "load", xml = saved, name = "Saved" })
		assert.are.equal(item.raw, equippedIn("Ring 1"):BuildRaw())
		assert.are.same(kept.summary.stats, ok({ cmd = "summary" }).summary.stats)
	end)

	it("opens one of the build's items, changes it and saves it in its place", function()
		local ring = tab().slots["Ring 2"].selItemId
		local answer = bench({ open = { id = ring } }).bench
		assert.are.equal(ring, answer.id)
		assert.are.equal("Save", answer.keep)
		-- PoB's double-click on it in the build's list
		tab().controls.itemList:OnSelClick(1, ring, true)
		assert.are.equal(tab().displayItem:BuildRaw(), answer.raw)
		tab():SetDisplayItem()

		-- Add modifier...: a custom line of more life
		local window = bench({ raw = answer.raw, id = answer.id, popup = { name = "modifier" } }).popup
		local custom = choice(control(window, "source"), "Custom")
		answer = bench({ raw = answer.raw, id = answer.id, popup = { name = "modifier", set = { { control = "source", select = custom }, { control = "custom", text = "+30 to maximum Life" } }, press = "save" } }).bench
		assert.are.equal(ring, answer.id)
		assert.matches("{custom}%+30 to maximum Life", answer.raw)

		local before = ok({ cmd = "summary" }).summary
		local items = #tab().itemOrderList
		local kept = ok({ cmd = "items.keep", raw = answer.raw, id = answer.id })
		assert.are.equal(items, #tab().itemOrderList)
		assert.are.equal(ring, tab().slots["Ring 2"].selItemId)
		assert.are.equal(answer.raw, tab().items[ring]:BuildRaw())
		assert.is_true(kept.summary.stats.Life > before.stats.Life)
		ok({ cmd = "undo" })
		assert.are.same(before, ok({ cmd = "summary" }).summary)

		-- A click on a line of its tooltip switches the line off, as in PoB's viewer
		local key
		for _, row in ipairs(answer.lines) do
			if row and row[3] and not key then
				key = row[3]
			end
		end
		assert.is_truthy(key)
		local off = bench({ raw = answer.raw, id = answer.id, act = { toggle = key } }).bench
		assert.matches("{disabled}", off.raw)
	end)

	it("rolls an item's lines with the viewer's sliders", function()
		-- A rare with ranges: one slider, for the line chosen beside it
		local answer = bench({ open = { paste = "Rarity: RARE\nPony Loop\nRuby Ring\nImplicits: 0\n+(40-60) to maximum Life\n+(10-20)% to Cold Resistance" } }).bench
		assert.is_truthy(control(answer, "displayItemRangeLine"), "the line to roll isn't shown")
		answer = bench({ raw = answer.raw, act = { control = "displayItemRangeSlider", value = 1 } }).bench
		assert.matches("{range:1}%+%(40%-60%) to maximum Life", answer.raw)
		answer = bench({ raw = answer.raw, ui = { displayItemRangeLine = 2 }, act = { control = "displayItemRangeSlider", value = 0 } }).bench
		assert.are.equal(2, answer.ui.displayItemRangeLine)
		assert.matches("{range:0}%+%(10%-20%)%% to Cold Resistance", answer.raw)

		-- A unique: a slider for each line, as PoB shows them all
		local name
		for each, item in pairs(main.uniqueDB.list) do
			if item.type == "Ring" and item.rangeLineList[2] and (not name or each < name) then
				name = each
			end
		end
		assert.is_truthy(name)
		local unique = bench({ open = { db = "unique", name = name } }).bench
		assert.is_truthy(control(unique, "displayItemStackedRangeSlider2"))
		local moved = bench({ raw = unique.raw, act = { control = "displayItemStackedRangeSlider2", value = 1 } }).bench
		assert.are_not.equal(unique.raw, moved.raw)
	end)

	it("reads an item's text as Ctrl+V and Create custom do, and says which lines it can't read", function()
		local text = table.concat({
			"Item Class: Rings",
			"Rarity: Rare",
			"Pony Loop",
			"Ruby Ring",
			"--------",
			"Requires: Level 30",
			"--------",
			"Item Level: 70",
			"--------",
			"+25% to Fire Resistance (implicit)",
			"--------",
			"+40 to maximum Life",
			"Grants the wearer a small pony",
		}, "\r\n")
		local answer = bench({ open = { paste = text } }).bench
		assert.are.equal("Pony Loop", answer.item.title)
		assert.are.same({ "Grants the wearer a small pony" }, answer.unread)
		-- PoB's Ctrl+V
		tab():CreateDisplayItemFromRaw(text, true)
		assert.are.equal(tab().displayItem:BuildRaw(), answer.raw)
		tab():SetDisplayItem()
		assert.matches("isn't one PoB knows", refused({ cmd = "items.bench", open = { paste = "Rarity: Rare\nPony Loop\nPony Ring\n+40 to maximum Life" } }))

		-- Create custom..., with the rarity chosen beside the text
		local window = bench({ popup = { name = "text" } }).popup
		local rare = choice(control(window, "rarity"), "Rare")
		local typed = { { control = "rarity", select = rare }, { control = "edit", text = "Pony Loop\nRuby Ring\n+40 to maximum Life\nGrants the wearer a small pony" } }
		local preview = bench({ popup = { name = "text", set = typed, tip = { control = "save" } } })
		assert.matches("Pony Loop", texts(preview.tip))
		assert.are.same({ "Grants the wearer a small pony" }, preview.unread)
		answer = bench({ popup = { name = "text", set = typed, press = "save" } }).bench
		assert.are.equal("Pony Loop", answer.item.title)
		-- Text PoB can't read can't be made into an item
		local bad = { { control = "edit", text = "Pony Loop\nPony Ring" } }
		assert.is_false(bench({ popup = { name = "text", set = bad } }).popup.buttons[1].enabled)
		assert.matches("can't be pressed now: PoB can't read the item", refused({ cmd = "items.bench", popup = { name = "text", set = bad, press = "save" } }))

		-- Edit... on the item in the viewer: its text, saved back with the same id
		local ring = tab().slots["Ring 1"].selItemId
		local opened = bench({ open = { id = ring } }).bench
		window = bench({ raw = opened.raw, id = opened.id, popup = { name = "text" } }).popup
		local edit = control(window, "edit").value
		assert.matches("Woe Loop", edit)
		answer = bench({ raw = opened.raw, id = opened.id, popup = { name = "text", set = { { control = "edit", text = edit.."\n+10 to Strength" } }, press = "save" } }).bench
		assert.are.equal(ring, answer.id)
		assert.matches("%+10 to Strength", answer.raw)
	end)

	it("adds modifiers, anoints and corrupts as the viewer's windows do", function()
		-- A rare amulet, crafted
		local window = bench({ popup = { name = "craft" } }).popup
		local made = { { control = "rarity", select = choice(control(window, "rarity"), "Rare") }, { control = "type", select = choice(control(window, "type"), "^Amulet$") } }
		local item = bench({ popup = { name = "craft", set = made, press = "save" } }).bench

		-- Add modifier...: a custom line, then its Remove button
		window = bench({ raw = item.raw, popup = { name = "modifier" } }).popup
		local custom = choice(control(window, "source"), "Custom")
		item = bench({ raw = item.raw, popup = { name = "modifier", set = { { control = "source", select = custom }, { control = "custom", text = "+7 to Dexterity" } }, press = "save" } }).bench
		assert.matches("{custom}%+7 to Dexterity", item.raw)
		local remove = control(item, "displayItemCustomModifierRemove1")
		assert.is_truthy(remove)
		assert.matches("Dexterity", remove.label)
		local without = bench({ raw = item.raw, act = { control = "displayItemCustomModifierRemove1", click = true } }).bench
		assert.is_nil(without.raw:match("Dexterity"))

		-- Anoint...: PoB's list of notables, one chosen
		window = bench({ raw = item.raw, popup = { name = "anoint", slot = 1 } }).popup
		local notables = control(window, "notableDB")
		assert.is_truthy(notables.rows[1], "no notable to anoint")
		local node = notables.rows[1]
		local tip = bench({ raw = item.raw, popup = { name = "anoint", slot = 1, tip = { control = "notableDB", index = node.id } } }).tip
		assert.matches(node.name, texts(tip), 1, true)
		item = bench({ raw = item.raw, popup = { name = "anoint", slot = 1, set = { { control = "notableDB", select = node.id } }, press = "save" } }).bench
		assert.matches("Allocates "..node.name, item.raw, 1, true)

		-- Corrupt...: one enchantment
		window = bench({ raw = item.raw, popup = { name = "corrupt" } }).popup
		local first = control(window, "enchant1")
		assert.is_truthy(first.choices[2])
		item = bench({ raw = item.raw, popup = { name = "corrupt", set = { { control = "enchant1", select = 2 } }, press = "save" } }).bench
		assert.is_true(item.item.corrupted)
		assert.matches("{enchant}", item.raw)
	end)

	it("refuses what the viewer can't do, and leaves PoB's Items tab as it was", function()
		local popups = #main.popups
		assert.matches("no item in the viewer", refused({ cmd = "items.bench", act = { control = "displayItemQualityEdit", text = "20" } }))
		assert.matches("needs an item", refused({ cmd = "items.bench", popup = { name = "corrupt" } }))
		assert.matches("windows are", refused({ cmd = "items.bench", popup = { name = "vendor" } }))
		local undos = #tab().undo
		local ring = tab().slots["Ring 1"].selItemId
		local item = bench({ open = { id = ring } }).bench
		assert.matches("no control", refused({ cmd = "items.bench", raw = item.raw, act = { control = "setSelect", select = 1 } }))
		assert.matches("isn't shown", refused({ cmd = "items.bench", raw = item.raw, act = { control = "displayItemAffix1", select = 2 } }))
		assert.matches("opens a window", refused({ cmd = "items.bench", raw = item.raw, act = { control = "displayItemCorrupt", click = true } }))
		assert.matches("can't go in", refused({ cmd = "items.keep", raw = item.raw, slot = "Helmet" }))
		-- Nothing was left open or changed
		assert.is_nil(tab().displayItem)
		assert.are.equal(popups, #main.popups)
		assert.are.equal(undos, #tab().undo)
	end)
end)
