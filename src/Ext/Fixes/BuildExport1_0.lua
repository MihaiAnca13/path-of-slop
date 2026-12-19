-- Path of Slop #76: the game's build planner files name the 1.0 ascendancies by name (e.g. "assassin"), not by
-- the tree's internal id (Shadow1). Keep the old ascendancies on their internal ids, which game files still use.
local NEW_1_0 = {
	Shadow1 = true, -- Assassin
	Shadow2 = true, -- Infiltrator
	Duelist1 = true, -- Master at Arms
	Duelist2 = true, -- Knight
}

return {
	ascendancy = function(asc)
		local id = asc.internalId
		if id and NEW_1_0[id] and asc.name and asc.name ~= "" then
			return asc.name:lower()
		end
		return id
	end,
}
