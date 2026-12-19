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
	build.treeTab:SetActiveSpec(index)
	runCallback("OnFrame")
	return true
end

return TreeSpecs
