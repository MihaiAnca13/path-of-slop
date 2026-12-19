-- Path of Slop #48 (src/Ext/Fixes/ItemsUndo.lua): Items undo in PoB's classic window.
describe("Path of Slop #48: Items undo", function()
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"
	local SOCKET = "Jewel 61419"

	before_each(function()
		local answer = require("dkjson").decode(LoadModule("Ext/Engine/Engine").Handle(
			require("dkjson").encode({ cmd = "load", file = FIXTURE, name = "Fixture" })))
		assert.is_true(answer.ok, answer.error)
	end)

	it("keeps the tree's jewels in their sockets when the first undo after loading is made", function()
		local itemsTab = build.itemsTab
		local jewelId = itemsTab.slots[SOCKET].selItemId
		assert.is_true(jewelId > 0)
		itemsTab.slots["Ring 1"]:SetSelItemId(0)
		itemsTab:AddUndoState()
		itemsTab:Undo()
		assert.are.equal(jewelId, itemsTab.slots[SOCKET].selItemId)
	end)

	it("puts a flask's Activate box back when its undo is made", function()
		local itemsTab = build.itemsTab
		local flaskId
		for id, item in pairs(itemsTab.items) do
			if item.type == "Flask" then flaskId = id end
		end
		assert.is_truthy(flaskId)
		local slot = itemsTab.slots["Flask 1"]
		slot:SetSelItemId(flaskId)
		itemsTab:AddUndoState()
		slot.controls.activate.state = true
		slot.controls.activate.changeFunc(true)
		itemsTab:Undo()
		assert.is_false(slot.active == true)
		assert.is_false(slot.controls.activate.state == true)
		itemsTab:Redo()
		assert.is_true(slot.active)
		assert.is_true(slot.controls.activate.state)
	end)
end)
