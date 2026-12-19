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

		-- Soul Extraction (new in 1.0): its damage over time is much higher on an enemy that has Decay, which
		-- Contagion, Essence Drain and Profane Ritual inflict. Stat text at level 20 (poe2db.tw): "Deals 151.6 Chaos
		-- damage per second" and "Deals +1516 Chaos damage per second if target has Decay". PoB doesn't track Decay on
		-- the enemy, so the two cases are skill parts. The bonus is added to the base damage over time, as the "+"
		-- says. How long the Decay lasts while Soul Extraction removes it isn't calculated.
		local soulExtraction = skills["SoulExtractionPlayer"]
		soulExtraction.parts = {
			{ name = "Target without Decay" },
			{ name = "Target has Decay" },
		}
		soulExtraction.statSets[1].statMap = soulExtraction.statSets[1].statMap or { }
		soulExtraction.statSets[1].statMap["base_chaos_damage_to_deal_per_minute_if_target_has_decay"] = {
			skill("ChaosDotIfDecay", nil, { type = "SkillPart", skillPart = 2 }),
			div = 60,
		}
		-- PoB keeps one value per skill data key, so the bonus can't be a second ChaosDot: add it here, before the
		-- damage over time is calculated. The base is kept, so calculating the skill again gives the same result.
		soulExtraction.preDotFunc = function(activeSkill, output, breakdown)
			local skillData = activeSkill.skillData
			skillData.ChaosDotWithoutDecay = skillData.ChaosDotWithoutDecay or skillData.ChaosDot or 0
			skillData.ChaosDot = skillData.ChaosDotWithoutDecay + (skillData.ChaosDotIfDecay or 0)
		end
	end,
}
