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
local function powerOnce(build, request)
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

-- With a combat profile or uptimes, sorts the uniques in every state and averages each unique's value by share of
-- time.
function Items.Power(build, request)
	local Combat = LoadModule("Ext/Engine/Combat")
	local profile = Combat.Get(build)
	local states = Combat.States(build, profile)
	if #states == 1 and next(states[1].values) == nil then
		return powerOnce(build, request)
	end
	local weights = { }
	local results = Combat.WithStates(build, profile, function(_, weight, index)
		weights[index] = weight
		return powerOnce(build, request)
	end)
	local merged = { stat = results[1].stat, rows = { } }
	local byName, order = { }, { }
	for index, result in ipairs(results) do
		local weight = weights[index] or 1
		for _, row in ipairs(result.rows) do
			local target = byName[row.name]
			if not target then
				target = { name = row.name }
				byName[row.name] = target
				t_insert(order, target)
			end
			if row.value ~= nil then
				target.value = (target.value or 0) + weight * row.value
			end
		end
	end
	merged.rows = jsonArray(order)
	return merged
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

-- --- the item viewer: crafting an item, making one from its text, changing one ---
--
-- PoB's Items tab shows one item at a time in its viewer (ItemsTab.displayItem), with the controls to change it: its
-- variants, rune and jewel sockets, Anoint..., Corrupt..., quality, catalyst, runes, a crafted item's affixes with their
-- rolls, custom modifiers ("Add modifier...") and the rolls of its other lines; a click on one of its lines in the
-- tooltip switches that line off. An item gets there from "Craft item...", "Create custom...", Ctrl+V, a double-click in
-- one of the lists, or "Edit..." on its text; "Add to build" ("Save" for one of the build's items) puts it in the build.
--
-- items.bench runs those controls and PoB's windows for them (its popups), and keeps nothing between requests: the
-- host holds the item as its text (Item:BuildRaw, which keeps a crafted item's affixes and their rolls) and its id when
-- it is one of the build's, sends both with each request, and gets the text back as it is afterwards. items.keep is
-- "Add to build" and "Save", an edit of the build. The viewer's tooltip is worked out once per request, at the end.

-- The viewer's controls in the order the Items tab shows them: the part of the viewer each belongs to, the label
-- control beside it, and the popup a button opens
local BENCH = { }
local function benchControl(section, name, label, popup, slot)
	t_insert(BENCH, { section = section, name = name, label = label, popup = popup, slot = slot })
end
benchControl("variant", "displayItemVersion")
benchControl("variant", "displayItemBaseVariant")
benchControl("variant", "displayItemVariant")
benchControl("variant", "displayItemAltVariant")
for index = 2, 5 do
	benchControl("variant", "displayItemAltVariant"..index)
end
benchControl("sockets", "displayItemSocketRuneEdit", "displayItemSocketRune")
benchControl("sockets", "displayItemSocketJewelEdit", "displayItemSocketJewel")
benchControl("enchant", "displayItemAnoint", nil, "anoint", 1)
for index = 2, 4 do
	benchControl("enchant", "displayItemAnoint"..index, nil, "anoint", index)
end
benchControl("enchant", "displayItemCorrupt", nil, "corrupt")
benchControl("quality", "displayItemQualityEdit", "displayItemQuality")
benchControl("catalyst", "displayItemCatalyst")
benchControl("catalyst", "displayItemCatalystQualityEdit")
benchControl("cluster", "displayItemClusterJewelSkill")
benchControl("cluster", "displayItemClusterJewelNodeCount", "displayItemClusterJewelNodeCountLabel")
for index = 1, 6 do
	benchControl("runes", "displayItemRune"..index, "displayItemRuneLabel"..index)
end
benchControl("sorting", "craftingSorting", "craftingSortingLabel")
for index = 1, 12 do
	benchControl("affixes", "displayItemAffix"..index, "displayItemAffixLabel"..index)
	benchControl("affixes", "displayItemAffixRange"..index, "displayItemAffixRangeLabel"..index)
end
benchControl("custom", "displayItemAddCustom", nil, "modifier")
benchControl("range", "displayItemRangeLine")
benchControl("range", "displayItemRangeSlider")
for index = 1, 20 do
	benchControl("range", "displayItemStackedRangeSlider"..index, "displayItemStackedRangeLine"..index)
end
local BENCH_NAMES = { }
for _, entry in ipairs(BENCH) do
	BENCH_NAMES[entry.name] = entry
end

-- The windows PoB opens over the Items tab for the viewer, by the name a request gives them: what opens each, its
-- controls in their order with the label beside each, and the buttons a request may press
local function corruptControls(popup)
	local order = { { "enchants" }, { "rolls" }, { "source", "sourceLabel" }, { "sort", "sortLabel" } }
	for index = 1, 8 do
		t_insert(order, { "enchant"..index, "enchant"..index.."Label" })
	end
	local rolls = { }
	for name in pairs(popup.controls) do
		local index = tonumber(name:match("^rollRangeSlider(%d+)$"))
		if index then
			t_insert(rolls, index)
		end
	end
	table.sort(rolls)
	for _, index in ipairs(rolls) do
		t_insert(order, { "rollRangeSlider"..index, "rollRangeLabel"..index, "rollRangeValue"..index })
	end
	return order
end
local POPUPS = {
	-- "Craft item...": rarity, name, type and base
	craft = { open = function(tab) tab:CraftItem() end, order = { { "rarity", "rarityLabel" }, { "title" }, { "type", "typeLabel" }, { "base", "baseLabel" } }, press = { save = true } },
	-- "Create custom..." without an item in the viewer, "Edit..." with one
	text = { open = function(tab) tab:EditDisplayItemText() end, order = { { "rarity" }, { "edit" } }, press = { save = true } },
	-- "Add modifier..."
	modifier = { item = true, open = function(tab) tab:AddCustomModifierToDisplayItem() end, order = { { "source", "sourceLabel" }, { "sort", "sortLabel" }, { "modSelect", "modSelectLabel" }, { "custom" } }, press = { save = true } },
	-- "Anoint...", "Anoint 2..." and so on: `slot` is which
	anoint = { item = true, open = function(tab, request) tab:AnointDisplayItem(tonumber(request.slot) or 1) end, order = { { "notableDB" } }, press = { save = true } },
	-- "Corrupt...": its enchantments, and for a unique the rolls of its lines ("Roll Ranges")
	corrupt = { item = true, open = function(tab) tab:CorruptDisplayItem() end, order = corruptControls, press = { save = true, enchants = true, rolls = true } },
}

local function labelOf(control)
	if not control then
		return nil
	end
	local label = control:GetProperty("label")
	return label ~= nil and tostring(label) or nil
end

-- One choice of a drop-down list: its words, and what names it where PoB keeps more (a rune's or a base's name, a
-- base's id, how many tiers an affix has)
local function choiceOf(entry)
	if type(entry) ~= "table" then
		return { label = tostring(entry) }
	end
	local row = { label = tostring(entry.label or entry.name or "") }
	if type(entry.name) == "string" then
		row.name = entry.name
	end
	if type(entry.id) == "string" then
		row.id = entry.id
	end
	if entry.modList then
		row.tiers = #entry.modList
	end
	return row
end

-- What a tooltip of PoB's says: { text, size } per line, false for a separator; with a line of an item, which one
-- (`key`, counted in the order the lines first appear) and whether it is switched off
local function tooltipOf(write)
	local lines, modLines, keys = { }, { }, { }
	local tooltip = new("Tooltip"):Tooltip()
	write(tooltip)
	for _, line in ipairs(tooltip.lines) do
		if line.text then
			local row = { tostring(line.text), line.size or 16 }
			if line.modLine then
				local key = keys[line.modLine]
				if not key then
					t_insert(modLines, line.modLine)
					key = #modLines
					keys[line.modLine] = key
				end
				row[3] = key
				row[4] = line.modLine.disabled and true or false
			end
			t_insert(lines, jsonArray(row))
		elseif lines[#lines] then
			t_insert(lines, false)
		end
	end
	while lines[#lines] == false do
		lines[#lines] = nil
	end
	return jsonArray(lines), modLines
end

-- An affix's tiers, lowest first, as its list in the viewer has them: { affix, level, lines }
local function tiersOf(item, modList)
	local tiers = { }
	for index, modId in ipairs(modList) do
		local mod = item.affixes[modId]
		local lines = { }
		for position, line in ipairs(mod or { }) do
			lines[position] = line
		end
		tiers[index] = { id = modId, affix = mod and mod.affix, level = mod and mod.level, lines = jsonArray(lines) }
	end
	return jsonArray(tiers)
end

-- A control as the window draws it:
--   list    { choices = { { label, name?, id?, tiers? } }, selected, tips } (tips: PoB has a tooltip for each choice)
--   slider  { value (0 to 1), steps? (the tiers it spans), tip? (PoB's tooltip at that value) }
--   text    { value, numeric, prompt? }
--   button  { caption }
--   check   { value }
--   nodes   PoB's list of notables to anoint, see describeNotables
-- each with name, kind, label? (the words beside it) and enabled
local function describeControl(control, name, label, item)
	local class = control._className
	local row = { name = name, label = label, enabled = control:IsEnabled() and true or false }
	if class == "DropDownControl" then
		row.kind = "list"
		local choices = { }
		for index, entry in ipairs(control.list or { }) do
			choices[index] = choiceOf(entry)
		end
		row.choices = jsonArray(choices)
		row.selected = control.selIndex
		row.tips = control.tooltipFunc ~= nil
		local chosen = control.list and control.list[control.selIndex]
		if item and type(chosen) == "table" and chosen.modList and item.affixes then
			row.tierList = tiersOf(item, chosen.modList)
		end
	elseif class == "SliderControl" then
		row.kind = "slider"
		row.value = control.val
		row.steps = control.divCount
		if control.tooltipFunc then
			local ok, lines = pcall(tooltipOf, function(tooltip)
				control.tooltipFunc(tooltip, control.val)
			end)
			row.tip = ok and lines or nil
		end
	elseif class == "EditControl" then
		row.kind = "text"
		row.value = control.buf
		row.numeric = control.isNumeric and true or false
		row.prompt = control.prompt
	elseif class == "ButtonControl" then
		row.kind = "button"
		row.caption = labelOf(control)
	elseif class == "CheckBoxControl" then
		row.kind = "check"
		row.value = control.state and true or false
	else
		row.kind = "label"
		row.caption = labelOf(control)
	end
	return row
end

-- Does to a control what the window asks, as a click or typing in PoB's window does: `select` a choice of a list (from
-- 1; for the notables to anoint, a node's id), set a slider's `value` (0 to 1), type `text` into a field, `click` a
-- button, `check` a box
local function operate(control, name, act)
	if not control:IsShown() then
		error(name.." isn't shown now", 0)
	elseif not control:IsEnabled() then
		error(name.." can't be changed now", 0)
	end
	local class = control._className
	if act.select ~= nil and class == "NotableDBControl" then
		local node = control.db[tonumber(act.select)]
		if not node or not control:DoesNotableMatchFilters(node) then
			error("there is no notable "..tostring(act.select).." to anoint", 0)
		end
		control.selValue = node
		control.selIndex = nil
	elseif act.select ~= nil and class == "DropDownControl" then
		local index = tonumber(act.select)
		if not index or not control.list[index] then
			error(name.." has choices 1 to "..#control.list..", not "..tostring(act.select), 0)
		end
		if index ~= control.selIndex then
			control.selIndex = index
			if control.selFunc then
				control.selFunc(index, control.list[index])
			end
		end
	elseif act.value ~= nil and class == "SliderControl" then
		local value = tonumber(act.value)
		if not value then
			error(name.." takes a number from 0 to 1", 0)
		end
		control:SetVal(value)
	elseif act.text ~= nil and class == "EditControl" then
		local text = tostring(act.text):gsub("\r", "")
		if control.pasteFilter then
			text = control.pasteFilter(text) or text
		end
		text = text:gsub(control.filterPattern, "")
		if control.limit and #text > control.limit then
			text = text:sub(1, control.limit)
		end
		control:SetText(text, true)
	elseif act.click and class == "ButtonControl" then
		control:Click()
	elseif act.check ~= nil and class == "CheckBoxControl" then
		control.state = act.check and true or false
		if control.changeFunc then
			control.changeFunc(control.state)
		end
	else
		error(name.." can't take that: lists take 'select', sliders 'value', fields 'text', buttons 'click'", 0)
	end
end

-- A control of a popup, by its name there; "notableDB.search" is a control of that control
local function popupControl(popup, name)
	local control = popup.controls
	for part in tostring(name):gmatch("[^%.]+") do
		control = control and (control.controls or control)[part]
	end
	if type(control) ~= "table" or not control._className then
		error("PoB's '"..tostring(popup.title).."' window has no control '"..tostring(name).."'", 0)
	end
	return control
end

-- PoB's list of the notables an item can be anointed with, as its Anoint window shows it for its search box and sort:
-- { name, kind = "nodes", rows = { { id, name, lines, recipe } }, selected?, search, sorts, sort }
local function describeNotables(control)
	runToEnd(control.ListBuilder, control)
	local rows = { }
	for index, node in ipairs(control.list) do
		local lines = { }
		for position, line in ipairs(node.sd or { }) do
			lines[position] = line
		end
		rows[index] = { id = node.id, name = node.dn, lines = jsonArray(lines), recipe = jsonArray(copyTable(node.recipe or { })) }
	end
	local sorts = { }
	for index, entry in ipairs(control.controls.sort.list) do
		sorts[index] = tostring(entry.label)
	end
	return {
		name = "notableDB",
		kind = "nodes",
		enabled = true,
		rows = jsonArray(rows),
		selected = control.selValue and control.selValue.id,
		search = control.controls.search.buf,
		sorts = jsonArray(sorts),
		sort = control.controls.sort.selIndex,
	}
end

local function describePopup(popup, name, spec, item)
	local rows = { }
	local order = type(spec.order) == "function" and spec.order(popup) or spec.order
	for _, entry in ipairs(order) do
		local control = popup.controls[entry[1]]
		if control and control:IsShown() then
			if control._className == "NotableDBControl" then
				t_insert(rows, describeNotables(control))
			else
				local row = describeControl(control, entry[1], entry[2] and labelOf(popup.controls[entry[2]]), item)
				-- A corrupted line's roll, as PoB writes it beside the slider ("1.00")
				if entry[3] then
					row.caption = labelOf(popup.controls[entry[3]])
				end
				t_insert(rows, row)
			end
		end
	end
	local buttons = { }
	for press in pairs(spec.press) do
		local button = popup.controls[press]
		if button and button:IsShown() then
			t_insert(buttons, { name = press, caption = labelOf(button), enabled = button:IsEnabled() and true or false })
		end
	end
	table.sort(buttons, function(a, b)
		return a.name < b.name
	end)
	return { name = name, title = popup.title, controls = jsonArray(rows), buttons = jsonArray(buttons) }
end

-- The lines of an item PoB can't read: those it shows in its "unsupported" colour
local function unreadLines(item)
	local unread = { }
	for _, list in ipairs({ item.enchantModLines, item.runeModLines, item.classRequirementModLines, item.implicitModLines, item.explicitModLines, item.buffModLines }) do
		for _, modLine in ipairs(list or { }) do
			if modLine.extra and item:CheckModLineVariant(modLine) then
				t_insert(unread, modLine.line)
			end
		end
	end
	return jsonArray(unread)
end

-- The item in the viewer and its controls, as the window draws them:
--   raw       its text, what the next request sends
--   id?       the build's item it is, when it is one ("Save" then puts it back in its place)
--   keep      the words of PoB's button that puts it in the build: "Add to build" or "Save"
--   controls  the viewer's controls that are shown, in order, each describeControl's with `section` and, for a button
--             that opens a window, `popup` (and `slot`, which anoint)
--   lines     PoB's tooltip for it with what equipping it would change; a line of the item has its key, which a
--             request's `toggle` takes to switch it off or on, and whether it is off
--   slots     the slots it can go in now
--   item      describe()'s
--   unread    its lines PoB can't read
--   ui        the choices of the viewer that aren't the item's: the modifier sorting, the line the roll slider is for
local function benchState(tab)
	local item = tab.displayItem
	local controls = { }
	for _, entry in ipairs(BENCH) do
		local control = tab.controls[entry.name]
		if control and control:IsShown() then
			local row = describeControl(control, entry.name, entry.label and labelOf(tab.controls[entry.label]), item)
			row.section = entry.section
			row.popup = entry.popup
			row.slot = entry.slot
			t_insert(controls, row)
		end
		-- The custom modifiers, each with its Remove button, follow "Add modifier...". PoB's label beside each is cut
		-- to the width it has; the window gets the whole line, as UpdateCustomControls writes it.
		if entry.name == "displayItemAddCustom" then
			local customLines = { }
			for _, modLine in ipairs(item.explicitModLines) do
				if modLine.custom then
					local line = itemLib.formatModLine(modLine)
					if line then
						t_insert(customLines, line)
					end
				end
			end
			local index = 1
			while tab.controls["displayItemCustomModifierRemove"..index] do
				local remove = tab.controls["displayItemCustomModifierRemove"..index]
				if remove:IsShown() then
					t_insert(controls, { section = "custom", name = "displayItemCustomModifierRemove"..index, kind = "button", caption = labelOf(remove), label = customLines[index] or labelOf(tab.controls["displayItemCustomModifier"..index]), enabled = true })
				end
				index = index + 1
			end
		end
	end
	local lines = tooltipOf(function(tooltip)
		tab:AddItemTooltip(tooltip, item)
	end)
	return {
		raw = item:BuildRaw(),
		id = item.id and tab.items[item.id] and item.id or nil,
		keep = labelOf(tab.controls.addDisplayItem),
		controls = jsonArray(controls),
		lines = lines,
		slots = slotsFor(tab, item),
		item = describe(item),
		unread = unreadLines(item),
		ui = { craftingSorting = tab.controls.craftingSorting.selIndex, displayItemRangeLine = tab.controls.displayItemRangeLine.selIndex },
	}
end

-- Puts an item into the viewer as the Items tab does: one of the build's (`id`) as a double-click in its list does, a
-- unique or template (`db`, `name`) or a shared item (`raw`) as a double-click in theirs, an item's text as Ctrl+V
-- does (`paste`)
local function openOnBench(build, open)
	local tab = build.itemsTab
	if open.paste ~= nil then
		tab:CreateDisplayItemFromRaw(tostring(open.paste), true)
		if not tab.displayItem then
			local item = parse(tostring(open.paste))
			error("PoB can't read "..tostring(item.name ~= "?" and item.name or "this item")..": its base isn't one PoB knows", 0)
		end
		return
	end
	local item, owned = itemOf(build, open)
	if owned then
		local copy = new("Item"):Item(item:BuildRaw())
		copy.id = item.id
		tab:SetDisplayItem(copy)
	else
		tab:CreateDisplayItemFromRaw(item.raw, true)
	end
	if not tab.displayItem then
		error("PoB can't show "..tostring(item.name).." in its viewer", 0)
	end
end

-- The item the window holds, back in the viewer: `raw` is its text, `id` the build's item it is
local function onBench(tab, raw, id)
	local item = parse(tostring(raw))
	if not item.base then
		error("PoB can't read "..tostring(item.name or "this item")..": its base isn't one PoB knows", 0)
	end
	id = tonumber(id)
	if id and tab.items[id] then
		item.id = id
	end
	tab:SetDisplayItem(item)
	return item
end

-- Opens one of the viewer's windows, does what the request sets in it, in order, and presses the button it names.
-- Answers { popup?, tip?, next? }: the window as it is then (absent once it closed), the tooltip asked for, and "text"
-- when PoB went on to its text window ("Craft item..." for a unique does).
local function runPopup(tab, request)
	local spec = POPUPS[request.name]
	if not spec then
		error("the viewer's windows are craft, text, modifier, anoint and corrupt, not '"..tostring(request.name).."'", 0)
	end
	if spec.item and not tab.displayItem then
		error("the "..request.name.." window needs an item in the viewer", 0)
	end
	local before = #main.popups
	spec.open(tab, request)
	local popup = main.popups[1]
	if #main.popups == before or not popup then
		error("PoB opened no "..request.name.." window", 0)
	end
	for _, act in ipairs(type(request.set) == "table" and request.set or { }) do
		operate(popupControl(popup, act.control), act.control, act)
	end
	local answer = { }
	if type(request.tip) == "table" then
		local control = popupControl(popup, request.tip.control)
		local captured
		local addItemTooltip = tab.AddItemTooltip
		-- The tooltip of PoB's "Save" button shows the item as it would be: kept, to say which lines PoB can't read
		tab.AddItemTooltip = function(self, tooltip, item, ...)
			captured = item
			return addItemTooltip(self, tooltip, item, ...)
		end
		local ok, lines = pcall(tooltipOf, function(tooltip)
			if control._className == "NotableDBControl" then
				local node = control.db[tonumber(request.tip.index)]
				if node then
					control:AddValueTooltip(tooltip, nil, node)
				end
			elseif control._className == "DropDownControl" then
				local index = tonumber(request.tip.index) or control.selIndex
				if control.tooltipFunc and control.list[index] then
					control.tooltipFunc(tooltip, "HOVER", index, control.list[index])
				end
			elseif control.tooltipFunc then
				control.tooltipFunc(tooltip)
			end
		end)
		tab.AddItemTooltip = nil
		if not ok then
			error(lines, 0)
		end
		answer.tip = lines
		if captured and captured.base then
			answer.unread = unreadLines(captured)
		end
	end
	if request.press ~= nil then
		local button = spec.press[request.press] and popup.controls[request.press]
		if not button then
			error("the "..request.name.." window's buttons are not '"..tostring(request.press).."'", 0)
		elseif not button:IsShown() or not button:IsEnabled() then
			error(tostring(labelOf(button)).." can't be pressed now"..(request.name == "text" and ": PoB can't read the item. For a rare or unique, its first two lines are its name and its base; for a normal or magic item, its base is in its first line." or ""), 0)
		end
		button:Click()
	end
	if main.popups[1] == popup then
		answer.popup = describePopup(popup, request.name, spec, tab.displayItem)
	elseif #main.popups > before then
		answer.next = "text"
	end
	return answer
end

-- The viewer: puts an item in it (`open`, or the item the window holds: `raw` and `id`), does one thing in it, and
-- answers with it as it is then. Changes nothing in the build. The request:
--   raw?, id?       the item the window holds
--   open?           { id } | { db, name } | { raw } | { paste }: an item put in the viewer as the Items tab does
--   ui?             { craftingSorting?, displayItemRangeLine? }: the viewer's own choices, as benchState answered them
--   act?            { control, select | value | text | click }: one of the viewer's controls, as `operate` says; or
--                   { toggle = key }: a click on that line of the tooltip
--   popup?          { name, slot?, set? = { act... }, tip? = { control, index? }, press? }: one of its windows (POPUPS)
--   tip?            { control, index }: PoB's tooltip for a choice of one of the viewer's lists
-- Answers { bench?, popup?, tip?, unread?, next? }: bench is benchState's, absent while the viewer is empty.
function Items.Bench(build, request)
	local tab = build.itemsTab
	local popups = #main.popups
	local saved = { item = tab.displayItem, sorting = tab.controls.craftingSorting.selIndex, buildFlag = build.buildFlag }
	-- PoB works out the viewer's tooltip after every change; here it is worked out once, at the end
	tab.UpdateDisplayItemTooltip = function() end
	local ok, answer = pcall(function()
		local ui = type(request.ui) == "table" and request.ui or { }
		local sorting = tonumber(ui.craftingSorting)
		if sorting and tab.controls.craftingSorting.list[sorting] then
			tab.controls.craftingSorting.selIndex = sorting
		end
		tab.displayItem = nil
		if type(request.open) == "table" then
			openOnBench(build, request.open)
		elseif request.raw ~= nil then
			onBench(tab, request.raw, request.id)
		end
		local rangeLine = tonumber(ui.displayItemRangeLine)
		local rangeControl = tab.controls.displayItemRangeLine
		if tab.displayItem and rangeLine and rangeControl:IsShown() and rangeControl.list[rangeLine] then
			operate(rangeControl, "displayItemRangeLine", { select = rangeLine })
		end
		local answer = { }
		if type(request.popup) == "table" then
			answer = runPopup(tab, request.popup)
		elseif type(request.act) == "table" then
			if not tab.displayItem then
				error("there is no item in the viewer", 0)
			end
			local act = request.act
			if act.toggle ~= nil then
				local _, modLines = tooltipOf(function(tooltip)
					tab:AddItemTooltip(tooltip, tab.displayItem)
				end)
				local modLine = modLines[tonumber(act.toggle)]
				if not modLine then
					error("the item's tooltip has no line "..tostring(act.toggle), 0)
				end
				tab:ToggleDisplayItemModLine(modLine)
			else
				local entry = BENCH_NAMES[act.control]
				local control = tab.controls[act.control]
				if tostring(act.control):match("^displayItemCustomModifierRemove%d+$") then
					entry = { }
				end
				if not entry or not control then
					error("the viewer has no control '"..tostring(act.control).."'", 0)
				elseif entry.popup then
					error(act.control.." opens a window: ask for popup '"..entry.popup.."'", 0)
				end
				operate(control, act.control, act)
			end
		elseif type(request.tip) == "table" then
			local control = BENCH_NAMES[request.tip.control] and tab.controls[request.tip.control]
			if not control or control._className ~= "DropDownControl" or not control.tooltipFunc or not control:IsShown() then
				error("the viewer has no list '"..tostring(request.tip.control).."' with tooltips", 0)
			end
			local index = tonumber(request.tip.index)
			if not index or not control.list[index] then
				error(request.tip.control.." has choices 1 to "..#control.list..", not "..tostring(request.tip.index), 0)
			end
			answer.tip = tooltipOf(function(tooltip)
				control.tooltipFunc(tooltip, "HOVER", index, control.list[index])
			end)
		end
		if tab.displayItem then
			answer.bench = benchState(tab)
		end
		return answer
	end)
	while #main.popups > popups do
		main:ClosePopup()
	end
	tab.controls.craftingSorting.selIndex = saved.sorting
	-- The viewer as it was: empty in an engine, which has no window
	if saved.item then
		pcall(tab.SetDisplayItem, tab, saved.item)
	end
	tab.displayItem = saved.item
	tab.UpdateDisplayItemTooltip = nil
	tab.AddItemTooltip = nil
	build.buildFlag = saved.buildFlag
	if not ok then
		error(answer, 0)
	end
	return answer
end

-- Puts the item the window holds into the build, as the viewer's "Add to build" does, or "Save" for one of the build's
-- items (`id`): it takes that item's place. With `slot`, it then goes into that slot, as a drop there does; without,
-- "Add to build" puts a new item in the first empty slot it fits, as PoB does.
function Items.Keep(build, request)
	local tab = build.itemsTab
	local item = parse(tostring(request.raw))
	if not item.base then
		error("PoB can't read "..tostring(item.name or "this item")..": its base isn't one PoB knows", 0)
	end
	local id = tonumber(request.id)
	if id and tab.items[id] then
		item.id = id
	end
	tab:UpdateSockets()
	local slot
	if request.slot ~= nil then
		slot = tab.slots[request.slot]
		if not slot then
			error("PoB has no item slot '"..tostring(request.slot).."'", 0)
		elseif slot.inactive then
			error(tostring(slot.label).." can't take an item now", 0)
		elseif not slot:CanReceiveDrag("Item", item) then
			error(item.name.." can't go in "..tostring(slot.label), 0)
		end
	end
	local shown = tab.displayItem
	tab.displayItem = item
	local ok, err = pcall(function()
		tab:AddDisplayItem(slot ~= nil)
		if slot then
			slot:ReceiveDrag("Item", tab.items[item.id])
		end
	end)
	if not ok then
		tab.displayItem = shown
		error(err, 0)
	end
	rebuild(build)
end

return Items
