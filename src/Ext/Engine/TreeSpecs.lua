-- Path of Building (fork)
-- Switches saved passive trees through PoB's own tree tab, including its jewels and linked loadouts.
local TreeSpecs = { }

function TreeSpecs.List(build)
	local list = { }
	for index, title in ipairs(build.treeTab:GetSpecList()) do
		list[index] = { index = index, title = title }
	end
	return list
end

function TreeSpecs.Select(build, index)
	if type(index) ~= "number" or index ~= math.floor(index) or not build.treeTab.specList[index] then
		error("tree.spec needs 'index', the number of a saved passive tree", 0)
	end
	if index == build.treeTab.activeSpec then
		return false
	end
	-- A tree saved as a PoB loadout brings the skill, item and config sets of the same name with it.
	local title = build.treeTab:GetSpecList()[index]
	build:SyncLoadouts()
	local loadout = isValueInArray(build.controls.buildLoadouts.list, title) and build:GetLoadoutByName(title)
	-- The last tree's result must not judge this tree's gear (a focus beside a staff needs Instruments of Power).
	-- Without one PoB lets the gear in, and checks it again after calculating.
	build.calcsTab.mainEnv = nil
	if loadout and loadout.specId == index then
		build:SetActiveLoadout(loadout)
	else
		build.treeTab:SetActiveSpec(index)
	end
	-- An automatic level follows the points spent. PoB updates it after calculating, which would leave this tree's
	-- gems and gear judged at the last tree's level.
	build:EstimatePlayerProgress()
	runCallback("OnFrame")
	return true
end

return TreeSpecs
