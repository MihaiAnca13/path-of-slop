-- Path of Building (fork)
--
-- Module: Engine / Items
-- The lists of items PoB's Items tab keeps, as plain data, and the edits it makes with them: the build's items, the
-- uniques and rare templates PoB comes with, and the shared items kept between builds; the tooltip of any of them with
-- PoB's comparison ("Equipping this item in Ring 1 will give you:"); adding an item to the build, equipping it,
-- deleting items and sorting the build's list.
--
-- Nothing is decided here. The lists are the Items tab's own controls (ItemListControl, ItemDBControl), run with the
-- filters a request names and put back afterwards. The edits go through what a click or a drag in PoB's window goes
-- through: ItemSlotControl:ReceiveDrag for a drop on a slot, the lists' Ctrl+click (OnSelClick, with Ctrl and Shift
-- held for it), the build list's ReceiveDrag, Delete, Del Unused, Del All and Sort, with their confirmations answered
-- yes. Each adds one undo state to the Items tab, which the journal (Ext/Engine/Journal.lua) picks up.
--
-- Shared items live in PoB's Settings.xml, as PoB keeps them, so that PoB's own window sees the same ones: the host
-- names the file, and only its <SharedItems> element is read and written (main:LoadSharedItems, main:SaveSettings).
--
-- An item is named in a request by one of:
--   id          one of the build's items
--   db, name    a unique ("unique") or rare template ("rare") of PoB's, by its name ("Aerisvane's Wings, ...")
--   raw         an item's text, as PoB keeps it (a shared item, or an item copied in the game)
--
local t_insert = table.insert
local t_remove = table.remove

local Sheet = LoadModule("Ext/Engine/Sheet")

local Items = { }

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

-- PoB's two lists of items to pick from, and the Items tab's control for each
local DATABASES = {
	unique = { data = "uniqueDB", control = "uniqueDB", what = "unique" },
	rare = { data = "rareDB", control = "rareDB", what = "rare template" },
}

-- The drop-down boxes above each list in PoB's Items tab, in their order there (ItemDBControl). The rare templates
-- have no league, requirement or source box, and no sorting but by name.
local FILTERS = {
	unique = { "slot", "type", "league", "requirement", "obtainable", "searchMode" },
	rare = { "slot", "type", "searchMode" },
}

-- PoB loads its uniques and templates over its first frames (main.onFrameFuncs.LoadItems, a coroutine that yields every
-- 20 ms); an engine has frames only when it calculates. Finishes the loading.
local function loaded()
	local step = main.onFrameFuncs and main.onFrameFuncs["LoadItems"]
	while step do
		step()
		step = main.onFrameFuncs["LoadItems"]
	end
end

local function database(build, name)
	local entry = DATABASES[name]
	if not entry then
		error("the item lists to pick from are 'unique' and 'rare', not '"..tostring(name).."'", 0)
	end
	loaded()
	local control = build.itemsTab.controls[entry.control]
	-- The Items tab fills its type and league boxes the first time it draws the list
	if not control.leaguesAndTypesLoaded then
		control:LoadLeaguesAndTypes()
	end
	return main[entry.data], control, entry
end

-- What a pane needs to draw an item without its tooltip: the item's own fields, as the sheet gives an equipped one's
-- (Sheet.ItemFields: name, title?, base?, baseId?, type?, rarity, quality?, corrupted, sockets, runes)
local describe = Sheet.ItemFields

local function parse(raw)
	local ok, item = pcall(function()
		return new("Item"):Item(raw)
	end)
	if not ok or not item then
		error("PoB can't read this item: "..tostring(item), 0)
	end
	return item
end

-- The item a request names (see the top of this file): the item, whether it is the build's, and the database it
-- comes from
local function itemOf(build, request)
	local tab = build.itemsTab
	if request.id ~= nil then
		local item = tab.items[tonumber(request.id)]
		if not item then
			error("the build has no item "..tostring(request.id), 0)
		end
		return item, true
	elseif request.db ~= nil then
		local db, _, entry = database(build, request.db)
		local item = type(request.name) == "string" and db.list[request.name]
		if not item then
			error("PoB has no "..entry.what.." named "..tostring(request.name), 0)
		end
		return item, false, request.db
	elseif type(request.raw) == "string" then
		local item = parse(request.raw)
		if not item.base then
			error("PoB can't read "..tostring(item.name or "this item")..": its base isn't one PoB knows", 0)
		end
		return item, false
	end
	error("name the item: 'id' for one of the build's, 'db' and 'name' for a unique or rare template, or 'raw' for an item's text", 0)
end

-- Recalculates after an edit of the items, as the Items tab's buildFlag does on PoB's next frame; the gem counts
-- PoB's warnings come from first, as an edit of the gems does (Ext/Engine/Gems.lua)
local function rebuild(build)
	build.skillsTab:UpdateGlobalGemCountAssignments()
	build.buildFlag = true
	runCallback("OnFrame")
end

-- Runs `work` with these keys held, for the code of a click that asks IsKeyDown (Ctrl+click, Shift for the second slot)
local function withKeys(keys, work)
	local isKeyDown = IsKeyDown
	IsKeyDown = function(key)
		return keys[key] or false
	end
	local ok, err = pcall(work)
	IsKeyDown = isKeyDown
	if not ok then
		error(err, 0)
	end
end

-- Runs `work` with PoB's "Are you sure?" popups answered yes: the request was the user's answer
local function confirmed(work)
	local open = main.OpenConfirmPopup
	main.OpenConfirmPopup = function(_, _, _, _, onConfirm)
		onConfirm()
	end
	local ok, err = pcall(work)
	main.OpenConfirmPopup = open
	if not ok then
		error(err, 0)
	end
end

-- Runs a list builder of PoB's to its end. It yields to PoB's window every 50 ms.
local function runToEnd(builder, control)
	local routine = coroutine.create(builder)
	local ok, err = coroutine.resume(routine, control)
	while ok and coroutine.status(routine) ~= "dead" do
		ok, err = coroutine.resume(routine)
	end
	if not ok then
		error(err, 0)
	end
end

-- The slots PoB would take the item in now (ItemSlotControl:CanReceiveDrag), of those its comparisons are for: not a
-- jewel socket that isn't allocated or that the item it is on hasn't got, not a third ring slot nothing grants. The
-- weapon slots of both sets.
local function slotsFor(tab, item)
	local names = { }
	if not item.base then
		return jsonArray(names)
	end
	tab:UpdateSockets()
	for _, slot in ipairs(tab.orderedSlots) do
		if not slot.inactive and (slot.weaponSet or slot:shown()) and slot:CanReceiveDrag("Item", item) then
			t_insert(names, slot.slotName)
		end
	end
	return jsonArray(names)
end

-- Whether PoB's "Del Unused" would delete the item: equipped in no item set and socketed in no tree
local function unused(tab, control, item)
	return not tab:GetEquippedSlotForItem(item) and not control:FindEquippedItemSocket(item.id, false) and not control:FindSocketedJewel(item.id, false)
end

-- The build's items, as PoB's list of them shows them for one choice of its loadout filter ("Any Loadout", "Current
-- Loadout", "Unused Items", then the loadouts and item sets): { items, loadouts, loadout }, where `loadouts` are the
-- filter's choices and `loadout` the one used (counted from 1; the first when none is asked for). Each item is
-- describe()'s, with:
--   id        the item's id in the build
--   label     PoB's line for it, in its rarity colour and with "(Unused)" or "(Used in '...')" after it
--   equipped? the slot it is in, in the item set in use
--   unused    whether "Del Unused" would delete it
function Items.List(build, loadout)
	local tab = build.itemsTab
	local control = tab.controls.itemList
	local filter = control.controls.loadoutFilter
	control:UpdateLoadoutList()
	local choices = { }
	for index, label in ipairs(filter.list) do
		choices[index] = tostring(label)
	end
	local selected = loadout == nil and 1 or tonumber(loadout)
	if not selected or not filter.list[selected] then
		error("the build's item list has loadout filters 1 to "..#filter.list..", not "..tostring(loadout), 0)
	end
	local saved = filter.selIndex
	filter.selIndex = selected
	local ok, err = pcall(control.UpdateList, control)
	local ids = { }
	for index, id in ipairs(ok and control.list or { }) do
		ids[index] = id
	end
	filter.selIndex = saved
	control:UpdateList()
	if not ok then
		error(err, 0)
	end
	local rows = { }
	for index, id in ipairs(ids) do
		local item = tab.items[id]
		local row = describe(item)
		row.id = id
		row.label = control:GetRowValue(1, index, id)
		local slot, itemSet = tab:GetEquippedSlotForItem(item)
		row.equipped = slot and not itemSet and slot.slotName or nil
		row.unused = unused(tab, control, item)
		rows[index] = row
	end
	return { items = jsonArray(rows), loadouts = jsonArray(choices), loadout = selected }
end

-- Every item of one of PoB's lists to pick from ("unique" or "rare"), by name: { items }, each describe()'s. The same
-- for every build; the name is what the other requests take.
function Items.Catalog(build, dbName)
	local db = database(build, dbName)
	local rows = { }
	for _, item in pairs(db.list) do
		t_insert(rows, describe(item))
	end
	table.sort(rows, function(a, b)
		return a.name < b.name
	end)
	return { items = jsonArray(rows) }
end

-- The names of the items of a list to pick from that PoB's filters let through, in PoB's order by name, with the
-- filters' choices: { db, names, filters = { { name, choices, selected } }, search, sorts? }.
-- The request's filters are the 1-based index of a choice in each box (FILTERS), 1 when left out, and `search` the
-- text of its search box; the unique list also gives the stats it can be sorted by, `sorts` ({ label, stat? }, the
-- first being by name), which items.power works out. ItemDBControl:ListBuilder and DoesItemMatchFilters do the work.
function Items.Db(build, request)
	local db, control = database(build, request.db)
	local saved = { search = control.controls.search.buf, sortDetail = control.sortDetail, sortOrder = control.sortOrder, list = control.list, defaultText = control.defaultText }
	local filters = { }
	local ok, err = pcall(function()
		for _, name in ipairs(FILTERS[request.db]) do
			local box = control.controls[name]
			local value = request[name]
			local index = (value == nil or value == "") and 1 or tonumber(value)
			if not index or not box.list[index] then
				error("the "..name.." box has choices 1 to "..#box.list..", not "..tostring(value), 0)
			end
			saved[name] = box.selIndex
			box.selIndex = index
			local choices = { }
			for position, choice in ipairs(box.list) do
				choices[position] = tostring(choice)
			end
			t_insert(filters, { name = name, choices = jsonArray(choices), selected = index })
		end
		control.controls.search.buf = type(request.search) == "string" and request.search or ""
		control.sortDetail = nil
		control.sortOrder = { control.sortControl.NAME }
		control.list = { }
		runToEnd(control.ListBuilder, control)
	end)
	local names = { }
	for index, item in ipairs(ok and control.list or { }) do
		names[index] = item.name
	end
	for _, name in ipairs(FILTERS[request.db]) do
		if saved[name] then
			control.controls[name].selIndex = saved[name]
		end
	end
	control.controls.search.buf = saved.search
	control.sortDetail, control.sortOrder, control.list, control.defaultText = saved.sortDetail, saved.sortOrder, saved.list, saved.defaultText
	if not ok then
		error(err, 0)
	end
	local answer = { db = request.db, names = jsonArray(names), filters = jsonArray(filters), search = type(request.search) == "string" and request.search or "" }
	if control.sortDropList and control.controls.sort then
		local sorts = { }
		for index, entry in ipairs(control.sortDropList) do
			sorts[index] = { label = entry.label, stat = entry.stat }
		end
		answer.sorts = jsonArray(sorts)
	end
	return answer
end

-- What the build's `stat` would be with each of these uniques, as the unique list's "Sort by" box works it out
-- (ItemDBControl:ListBuilder): the best of the item in each slot it fits, in the weapon set in use, a flask or charm
-- switched on. { stat, rows = { { name, value? } } } in the order asked; `value` is absent where PoB has none. Any
-- slice of the list can be asked for, so that several engines can share one sort. Changes nothing.
function Items.Power(build, request)
	local db, control = database(build, request.db)
	if request.db ~= "unique" then
		error("PoB sorts only its uniques by a stat", 0)
	end
	if type(request.names) ~= "table" then
		error("items.power needs 'names', the uniques to work out", 0)
	end
	local entry
	for _, candidate in ipairs(control.sortDropList) do
		if candidate.stat and candidate.stat == request.stat then
			entry = candidate
		end
	end
	if not entry then
		local stats = { }
		for _, candidate in ipairs(control.sortDropList) do
			t_insert(stats, candidate.stat)
		end
		error("uniques are sorted by "..table.concat(stats, ", ")..", not '"..tostring(request.stat).."'", 0)
	end
	local subset, items = { }, { }
	for index, name in ipairs(request.names) do
		local item = type(name) == "string" and db.list[name]
		if not item then
			error("PoB has no unique named "..tostring(name), 0)
		end
		subset[name] = item
		items[index] = item
	end
	-- The list's own builder over these items alone, sorted by the stat, with every filter open
	local open = { slot = 1, type = 1, league = 1, requirement = 1, obtainable = 2, searchMode = 1 }
	local saved = { db = control.db, search = control.controls.search.buf, sortDetail = control.sortDetail, sortOrder = control.sortOrder, list = control.list, defaultText = control.defaultText, boxes = { } }
	local ok, err = pcall(function()
		for name, index in pairs(open) do
			saved.boxes[name] = control.controls[name].selIndex
			control.controls[name].selIndex = index
		end
		control.controls.search.buf = ""
		control.db = { list = subset }
		control.sortDetail = entry
		control.sortOrder = { control.sortControl.STAT, control.sortControl.NAME }
		control.list = { }
		runToEnd(control.ListBuilder, control)
	end)
	for name, index in pairs(saved.boxes) do
		control.controls[name].selIndex = index
	end
	control.db, control.controls.search.buf = saved.db, saved.search
	control.sortDetail, control.sortOrder, control.list, control.defaultText = saved.sortDetail, saved.sortOrder, saved.list, saved.defaultText
	if not ok then
		error(err, 0)
	end
	local rows = { }
	for index, item in ipairs(items) do
		rows[index] = { name = item.name, value = item.measuredPower }
	end
	return { stat = entry.stat, rows = jsonArray(rows) }
end

-- PoB's tooltip for an item, as its lists show it when the pointer is on the item, ending with what equipping it would
-- change in each slot it fits ("Equipping this item in Ring 1 will give you:", or "Removing this item from ..." where
-- it is): { lines, slots, item }. With `slot` (PoB's name), as that slot's dropdown shows the item under the pointer
-- (ItemSlotControl's tooltip), which compares with that slot alone. `lines` are in the shape of the sheet's item
-- tooltips (Ext/Engine/Sheet.lua), `slots` are the slots it can be put in now (a drop there is taken), `item` is
-- describe()'s. Changes nothing.
function Items.Tooltip(build, request)
	local tab = build.itemsTab
	local item, _, fromDb = itemOf(build, request)
	local slot
	if request.slot ~= nil then
		slot = tab.slots[request.slot]
		if not slot then
			error("PoB has no item slot '"..tostring(request.slot).."'", 0)
		end
	end
	return { lines = Sheet.ItemTooltip(tab, item, slot, fromDb ~= nil), slots = slotsFor(tab, item), item = describe(item) }
end

-- Puts a copy of an item into the build's items, as dropping it on PoB's list of them does (ItemListControl:ReceiveDrag):
-- made from its text, with PoB's default quality, not equipped.
function Items.Add(build, request)
	local tab = build.itemsTab
	local item, owned = itemOf(build, request)
	if owned then
		error(item.name.." is one of the build's items already", 0)
	end
	tab.controls.itemList:ReceiveDrag("Item", item)
end

-- Equips an item. With `slot` (PoB's name, "Ring 2", "Weapon 1 Swap", "Jewel 26725"), as dropping it there does
-- (ItemSlotControl:ReceiveDrag), which is what picking it in the slot's dropdown does too: an item that isn't the
-- build's goes in as a copy. `id` 0 with a slot empties it, as "None" in its dropdown. Without a slot, as Ctrl+click
-- in the list it is in does, with Shift held for `second`: the item's first slot (or the second, "Ring 2"), in the
-- weapon set in use; an item of the build that is there already comes out again, and an item of a list to pick from
-- is added to the build whether or not it has a slot to go in.
function Items.Equip(build, request)
	local tab = build.itemsTab
	if request.slot ~= nil and tonumber(request.id) == 0 then
		local slot = tab.slots[request.slot]
		if not slot then
			error("PoB has no item slot '"..tostring(request.slot).."'", 0)
		end
		if slot.selItemId ~= 0 then
			slot.selIndex = 1
			slot.selFunc(1, slot.list[1])
			rebuild(build)
		end
		return
	end
	local item, owned = itemOf(build, request)
	tab:UpdateSockets()
	if request.slot ~= nil then
		local slot = tab.slots[request.slot]
		if not slot then
			error("PoB has no item slot '"..tostring(request.slot).."'", 0)
		elseif slot.inactive then
			error(tostring(slot.label).." can't take an item now: "..(slot.nodeId and "the socket isn't allocated" or "the item it belongs to has no such socket"), 0)
		elseif not slot:CanReceiveDrag("Item", item) then
			error(item.name.." can't go in "..tostring(slot.label), 0)
		end
		if owned and slot.selItemId == item.id then
			return
		end
		slot:ReceiveDrag("Item", item)
	elseif owned then
		local primary = item:GetPrimarySlot()
		if not primary or not tab.slots[primary] then
			error("PoB's Ctrl+click has no slot for "..item.name..": put it on a slot", 0)
		end
		local control = tab.controls.itemList
		withKeys({ CTRL = true, SHIFT = request.second and true or false }, function()
			control:OnSelClick(isValueInArray(tab.itemOrderList, item.id), item.id, false)
		end)
	else
		-- The unique list's Ctrl+click needs only the item's text, which a shared item has too
		withKeys({ CTRL = true, SHIFT = request.second and true or false }, function()
			common.classes.ItemDBControl.OnSelClick(tab.controls.uniqueDB, nil, item, false)
		end)
	end
	rebuild(build)
end

-- Deletes items of the build with the buttons of PoB's list of them: one (`id`, its Delete), every one "Del Unused"
-- deletes (`unused`), or all (`all`, "Del All"). PoB's question when the item is in use is answered yes.
function Items.Delete(build, request)
	local tab = build.itemsTab
	local control = tab.controls.itemList
	confirmed(function()
		if request.all then
			if #tab.itemOrderList == 0 then
				error("the build has no items", 0)
			end
			control.controls.deleteAll.onClick()
		elseif request.unused then
			local any = false
			for _, id in ipairs(tab.itemOrderList) do
				any = any or unused(tab, control, tab.items[id])
			end
			if not any then
				error("the build has no unused items", 0)
			end
			control.controls.deleteUnused.onClick()
		else
			local item, owned = itemOf(build, { id = request.id })
			if not owned then
				error("only the build's items can be deleted", 0)
			end
			control:OnSelDelete(isValueInArray(tab.itemOrderList, item.id), item.id)
		end
	end)
	control.selIndex, control.selValue = nil, nil
	rebuild(build)
end

-- Sorts the build's items with the "Sort" button of PoB's list of them (ItemsTab:SortItemList): by slot, the equipped
-- first, then by name. When that is their order already, nothing changes and no step is added to undo.
function Items.Sort(build)
	local tab = build.itemsTab
	local before = { unpack(tab.itemOrderList) }
	tab.AddUndoState = function() end
	local ok, err = pcall(tab.SortItemList, tab)
	tab.AddUndoState = nil
	if not ok then
		error(err, 0)
	end
	for index, id in ipairs(tab.itemOrderList) do
		if before[index] ~= id then
			tab:AddUndoState()
			break
		end
	end
	tab.controls.itemList:UpdateList()
end

-- --- shared items ---

-- PoB's Settings.xml, parsed; one with nothing in it when there is no file yet. A file PoB couldn't read either is an
-- error, and is never written over.
local function readSettings(file)
	if type(file) ~= "string" or file == "" then
		error("name PoB's Settings.xml in 'file'", 0)
	end
	local root, err = common.xml.LoadXMLFile(file)
	if not root then
		if tostring(err):match("No such file or directory") then
			return { { elem = "PathOfBuilding2" } }
		end
		error("can't read "..file..": "..tostring(err), 0)
	end
	if type(root[1]) ~= "table" or root[1].elem ~= "PathOfBuilding2" then
		error(file.." isn't PoB's settings: its root element is not PathOfBuilding2", 0)
	end
	return root
end

-- The text of each shared item, in order, as main:LoadSharedItems reads them: the <Item>s of <SharedItems>. Item sets
-- kept between builds (<ItemSet>) are left as they are.
local function sharedTexts(root)
	local texts = { }
	for _, node in ipairs(root[1]) do
		if type(node) == "table" and node.elem == "SharedItems" then
			for _, child in ipairs(node) do
				if type(child) == "table" and child.elem == "Item" then
					local raw = ""
					for _, part in ipairs(child) do
						if type(part) == "string" then
							raw = part
						end
					end
					t_insert(texts, raw)
				end
			end
		end
	end
	return texts
end

-- Writes the shared items back, in the place and form main:SaveSettings gives them: items first, then the item sets
local function writeShared(root, file, texts)
	local node
	for _, child in ipairs(root[1]) do
		if type(child) == "table" and child.elem == "SharedItems" then
			node = child
		end
	end
	if not node then
		node = { elem = "SharedItems" }
		t_insert(root[1], node)
	end
	local sets = { }
	for _, child in ipairs(node) do
		if type(child) == "table" and child.elem ~= "Item" then
			t_insert(sets, child)
		end
	end
	for index = #node, 1, -1 do
		node[index] = nil
	end
	node.empty = nil
	for _, raw in ipairs(texts) do
		t_insert(node, { elem = "Item", [1] = raw })
	end
	for _, set in ipairs(sets) do
		t_insert(node, set)
	end
	local ok, err = common.xml.SaveXMLFile(root[1], file)
	if not ok then
		error("can't write "..file..": "..tostring(err), 0)
	end
end

local function sharedList(file, texts)
	local rows = { }
	for index, raw in ipairs(texts) do
		local ok, item = pcall(parse, raw)
		local row = ok and describe(item) or { name = raw:match("[^\r\n]+") or "?", rarity = "NORMAL", corrupted = false, sockets = 0, runes = jsonArray({ }) }
		row.index = index
		row.raw = raw
		-- PoB keeps shared items whose base no longer exists, so that they can be deleted
		row.known = ok and item.base ~= nil
		rows[index] = row
	end
	return { file = file, items = jsonArray(rows) }
end

-- The items shared between all builds, from PoB's Settings.xml at `file`: { file, items }, each describe()'s with its
-- place in the list (`index`, from 1), its text (`raw`, what the other requests take) and whether PoB knows its base
-- (`known`). Needs no build.
function Items.Shared(file)
	return sharedList(file, sharedTexts(readSettings(file)))
end

-- Adds an item to the shared items, as dropping it on PoB's shared list does (SharedItemListControl:ReceiveDrag): a
-- copy made from its text, with PoB's default quality unless it is one of the build's. Answers as items.shared.
function Items.Share(build, request)
	local item, owned = itemOf(build, request)
	local copy = parse(item:BuildRaw())
	if not owned then
		copy:NormaliseQuality()
	end
	local root = readSettings(request.file)
	local texts = sharedTexts(root)
	t_insert(texts, copy.raw)
	writeShared(root, request.file, texts)
	return sharedList(request.file, texts)
end

-- Takes the shared item at `index` out of the list, as its Delete button does. `raw` must be its text: the file may
-- have changed since the list was read. Answers as items.shared.
function Items.Unshare(request)
	local root = readSettings(request.file)
	local texts = sharedTexts(root)
	local index = tonumber(request.index)
	if not index or not texts[index] then
		error("there is no shared item "..tostring(request.index), 0)
	end
	if request.raw ~= nil and request.raw ~= texts[index] then
		error("the shared items have changed since they were listed: list them again", 0)
	end
	t_remove(texts, index)
	writeShared(root, request.file, texts)
	return sharedList(request.file, texts)
end

return Items
