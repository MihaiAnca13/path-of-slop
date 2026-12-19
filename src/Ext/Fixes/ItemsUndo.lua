-- Path of Slop #48 (spec/System/TestSlopFix48_spec.lua)
--
-- Two Items undo bugs in PoB's classic window:
-- 1. ItemsTab:Load saves the first undo state before the tree has put its jewels in their sockets, so the first
--    undo after opening a build takes them out. The state is saved again once the whole build has loaded.
-- 2. An undo puts the item sets back but not the flask and charm Activate boxes (slot.active) that show them.
-- Take this out when upstream fixes both.
local M = { }

function M.BuildLoaded(build)
	build.itemsTab:ResetUndo()
end

function M.Restored(itemsTab)
	for slotName, slot in pairs(itemsTab.slots) do
		local saved = itemsTab.activeItemSet[slotName]
		if slot.controls.activate and saved then
			slot.active = saved.active
			slot.controls.activate.state = slot.active
		end
	end
end

return M
