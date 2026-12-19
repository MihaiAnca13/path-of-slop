-- Path of Slop #83: the Knight's Squire training notables in the 1.0 tree. The game's 1.0.0 tree export does not
-- carry them, though their passive rows and granted skills are in the client data: Engagement Training (40226,
-- Rapid Reposition), Defensive Training (40002, Bolstered Bulwark) and Mastery Training (29718, Fervent Cry). Add
-- them next to Esteemed Mentor, which grants Summon Squire, as separate notables the Squire branch can take.
local NODES = {
	{
		id = 40226,
		name = "Engagement Training",
		stringId = "AscendancyDuelist2Notable2_",
		skill = "Rapid Reposition",
		x = 3020,
		y = 16120,
		group = 99991,
	},
	{
		id = 40002,
		name = "Defensive Training",
		stringId = "AscendancyDuelist2Notable3",
		skill = "Bolstered Bulwark",
		x = 3282,
		y = 16300,
		group = 99992,
	},
	{
		id = 29718,
		name = "Mastery Training",
		stringId = "AscendancyDuelist2Notable4_",
		skill = "Fervent Cry",
		x = 3544,
		y = 16120,
		group = 99993,
	},
}

return {
	PassiveTree = function(tree)
		if tree.treeVersion ~= "1_0" or not tree.nodes or not tree.nodes[52006] then
			return
		end
		local parent = 52006
		for _, info in ipairs(NODES) do
			if not tree.nodes[info.id] then
				tree.nodes[info.id] = {
					ascendancyName = "Knight",
					connections = { { id = parent, orbit = 0 } },
					group = info.group,
					icon = "Art/2DArt/SkillIcons/passives/Knight/KnightMasterNode.dds",
					isNotable = true,
					name = info.name,
					nodeOverlay = {
						alloc = "KnightFrameLargeAllocated",
						path = "KnightFrameLargeCanAllocate",
						unalloc = "KnightFrameLargeNormal",
					},
					orbit = 0,
					orbitIndex = 0,
					skill = info.id,
					stats = {
						"Grants Skill: " .. info.skill,
						"Squire has 15% increased Skill Speed with Command Skills",
					},
					stringId = info.stringId,
				}
				tree.groups[info.group] = {
					nodes = { [1] = info.id },
					orbits = { [1] = 0 },
					x = info.x,
					y = info.y,
				}
			end
		end
	end,
}
