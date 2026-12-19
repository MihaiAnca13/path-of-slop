-- Path of Slop #64: the Primal skills (the Druid's spells and shapeshifting). Only what 1.0 changed that the export's
-- numbers don't bring by themselves. The pull request for #64 lists the skills 1.0 changed and what was done for
-- each.
return {
	skills = function(skills, mod, flag, skill)
		-- Furious Slam: 1.0's quality is "Gain 1% of Damage as Extra Physical Damage" per point (20% at quality 20).
		-- PoB maps the stat for the other damage types (non_skill_base_all_damage_%_to_gain_as_lightning and so on)
		-- but not for physical, so the quality did nothing.
		for _, statSet in ipairs(skills["FuriousSlamPlayer"].statSets) do
			statSet.statMap = statSet.statMap or { }
			statSet.statMap["non_skill_base_all_damage_%_to_gain_as_physical"] = {
				mod("DamageGainAsPhysical", "BASE", nil),
			}
		end
	end,
}
