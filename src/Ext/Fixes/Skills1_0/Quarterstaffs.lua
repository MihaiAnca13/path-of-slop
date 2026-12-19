-- Path of Slop #62: the 1.0 changes to Quarterstaff skills that the exported numbers don't bring by themselves.
local function eachStatSet(skill, fn)
	for _, statSet in ipairs(skill.statSets) do
		fn(statSet)
	end
end

local function addStatMap(skill, stat, entry)
	eachStatSet(skill, function(statSet)
		statSet.statMap = statSet.statMap or { }
		statSet.statMap[stat] = entry
	end)
end

return {
	skills = function(skills, mod, flag, skill)
		-- Glacial Cascade's final burst: 1.0 replaced the two stats for the damage against Frozen enemies (non-unique
		-- and unique) with one, "Consumes Freeze on enemies to deal (250-345)% more Damage" (gem levels 1-20).
		addStatMap(skills["GlacialCascadePlayer"], "active_skill_consume_enemy_freeze_to_gain_damage_+%_final", {
			mod("Damage", "MORE", nil, 0, 0, { type = "ActorCondition", actor = "enemy", var = "Frozen" }),
		})

	end,
}
