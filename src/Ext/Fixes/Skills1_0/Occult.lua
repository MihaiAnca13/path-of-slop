-- Path of Slop #64: the Occult skills (the Witch's spells and minions). Only what 1.0 changed that the export's numbers
-- don't bring by themselves. The pull request for #64 lists the skills 1.0 changed and what was done for each.
return {
	skills = function(skills, mod, flag, skill)
		-- Hexblast: 1.0 made the explosion stronger from Curses for which at least half of the duration has expired.
		-- Stat text: "Deals 200% more damage if at least 50% of removed Curse duration had expired" (quality adds 2.5%
		-- per point) and "100% more explosion area of effect if at least 50% of removed Curse duration had expired".
		-- PoB has no condition for how far a Curse has expired, so the two cases are skill parts.
		local hexblast = skills["HexblastPlayer"]
		hexblast.parts = {
			{ name = "Curse less than half expired" },
			{ name = "Curse at least half expired" },
		}
		hexblast.statSets[1].statMap = hexblast.statSets[1].statMap or { }
		hexblast.statSets[1].statMap["hexblast_damage_+%_final_while_curse_is_50%_expired"] = {
			mod("Damage", "MORE", nil, 0, 0, { type = "SkillPart", skillPart = 2 }),
		}
		hexblast.statSets[1].statMap["hexblast_area_of_effect_+%_final_while_curse_is_50%_expired"] = {
			mod("AreaOfEffect", "MORE", nil, 0, 0, { type = "SkillPart", skillPart = 2 }),
		}

	end,
}
