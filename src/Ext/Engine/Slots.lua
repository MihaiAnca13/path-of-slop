-- Path of Building (fork)
--
-- Module: Engine / Slots
-- PoB's Items tab as its list of slots shows it: every slot, the item in it and the items its dropdown offers, the
-- flask and charm "Activate" boxes and the weapon set switch, and the edits the boxes and the switch make
-- (ItemSlotControl, ItemsTab:ItemsTab). The edits go through the controls' own callbacks, so the rules and the undo
-- steps are PoB's. Picking an item in a slot's dropdown, and its tooltip there, go through Ext/Engine/Items.lua
-- (items.equip, items.tooltip), which the Stash uses too.
-- spec/System/TestEngineLists_spec.lua checks them against those controls.
--
local t_insert = table.insert

local Slots = { }

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

local function recalculate(build)
	build.buildFlag = true
	runCallback("OnFrame")
end

local function slotAt(itemsTab, slotName)
	local slot = type(slotName) == "string" and itemsTab.slots[slotName]
	if not slot then
		error("there is no item slot '"..tostring(slotName).."'", 0)
	end
	return slot
end

-- Whether PoB's Items tab shows the slot now: its own rule (the weapon set in use for weapons and their jewel sockets,
-- the third ring slot only with a ring slot more, a jewel socket of an item only when the item has it, a socket in the
-- tree only when it is allocated)
local function shown(slot)
	local rule = slot.shown
	if type(rule) == "function" then
		local ok, result = pcall(rule, slot)
		return ok and result and true or false
	end
	return rule ~= false and not slot.inactive
end

-- PoB's Items tab, slot by slot in its order, and the build's items:
--   slots: { slot, label, shown, item, choices, on?, weaponSet?, parent?, socket? }
--          item      the id of the item in it, 0 for none
--          choices   the ids of the items its dropdown offers besides "None", in the dropdown's order
--          on        a flask's or charm's "Activate" box; absent for other slots
--          weaponSet 1 or 2 for the weapon slots, their swap slots ("Weapon 1 Swap", labelled "Weapon 1" as well) and
--                    the jewel sockets of both
--          parent    for a jewel socket of an item ("Jewel #1"): the item's slot
--          socket    for a jewel socket in the passive tree: its node
--   stock: { id, name, rarity, type } for every item of the build, in the order of PoB's list of them
function Slots.Export(build)
	local itemsTab = build.itemsTab
	-- The tree's sockets are numbered and shown as the tab's Draw does it
	itemsTab:UpdateSockets()
	local slots = { }
	for _, slot in ipairs(itemsTab.orderedSlots) do
		local choices = { }
		-- The first entry is "None"
		for index = 2, #slot.items do
			t_insert(choices, slot.items[index])
		end
		local on
		if slot.controls.activate then
			on = slot.active and true or false
		end
		t_insert(slots, {
			slot = slot.slotName,
			label = slot.label or slot.slotName,
			shown = shown(slot),
			item = itemsTab.items[slot.selItemId] and slot.selItemId or 0,
			choices = jsonArray(choices),
			on = on,
			weaponSet = slot.weaponSet,
			parent = slot.parentSlot and slot.parentSlot.slotName,
			socket = slot.nodeId,
		})
	end
	local stock = { }
	for _, id in ipairs(itemsTab.itemOrderList) do
		local item = itemsTab.items[id]
		if item then
			t_insert(stock, { id = id, name = item.name, rarity = item.rarity, type = item.type })
		end
	end
	return jsonArray(slots), jsonArray(stock)
end

-- Ticks or unticks a flask's or charm's "Activate" box
function Slots.Activate(build, slotName, on)
	local slot = slotAt(build.itemsTab, slotName)
	local box = slot.controls.activate
	if not box then
		error((slot.label or slotName).." has no Activate box: only flasks and charms have", 0)
	end
	if type(on) ~= "boolean" then
		error("on is true or false, not '"..tostring(on).."'", 0)
	end
	if not box:IsEnabled() then
		error("there is nothing in "..(slot.label or slotName).." to activate", 0)
	end
	if on == (slot.active and true or false) then
		return
	end
	box.state = on
	box.changeFunc(on)
	recalculate(build)
end

-- The weapon set the Items tab shows and PoB uses where the main skill works in both: its "I" and "II" buttons
function Slots.WeaponSet(build, set)
	if type(set) ~= "number" or set % 1 ~= 0 or set < 1 or set > build.itemsTab:GetWeaponSetCount() then
		error("the weapon set is 1 or 2 (or 3 when available), not '"..tostring(set).."'", 0)
	end
	build.itemsTab.controls["weaponSwap"..set].onClick()
	recalculate(build)
end

return Slots
