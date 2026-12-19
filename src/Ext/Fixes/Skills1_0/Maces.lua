-- Path of Slop #62: the 1.0 changes to Mace skills that the exported numbers don't bring by themselves.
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
		-- Supercharged Slam: quality gives "+1 to maximum stages" through a stat of its own in 1.0
		addStatMap(skills["SuperchargedSlamPlayer"], "channelled_slam_max_stages_from_quality", {
			mod("Multiplier:SuperchargedSlamMaxStages", "BASE", nil),
		})

		-- Molten Blast: "Ignite inflicted by this Skill also Breaks Armour equal to 50% of Ignite Damage" (1.0.0 patch
		-- notes). Like PoB's other "damage dealt as Armour Break" stats, it lets the skill Break Armour.
		addStatMap(skills["MoltenBlastPlayer"], "armour_break_for_%_of_ignite_damage_over_ignite_duration", {
			flag("Condition:CanArmourBreak", { type = "GlobalEffect", effectType = "Buff", effectName = "ArmourBreak" }),
		})
	end,
}
