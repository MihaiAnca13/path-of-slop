-- Path of Slop #64: the Elemental skills (the Sorceress's spells). Only what 1.0 changed that the export's numbers
-- don't bring by themselves. The pull request for #64 lists the skills 1.0 changed and what was done for each.
return {
	skills = function(skills, mod, flag, skill)
		-- Flameblast: 1.0 took away its 10 second cooldown. PoB's speed for it was the cooldown, so without one it
		-- counted a release every cast time (0.25 seconds at level 20), whatever the number of stages. A release
		-- comes after channelling every stage, so the time between hits is the cast time for each stage, and at
		-- least the 0.49 seconds of minimum channel time, as PoB already does for Detonating Arrow and Bonestorm.
		local flameblast = skills["FlameblastPlayer"]
		local setChannelTime = flameblast.preDamageFunc
		flameblast.preDamageFunc = function(activeSkill, output, breakdown)
			if setChannelTime then
				setChannelTime(activeSkill, output, breakdown)
			end
			activeSkill.skillData.hitTimeMultiplier = activeSkill.skillData.channelTimeMultiplier
		end

		-- Firestorm: "Fire Infusion grants 100% more Damage" (0.x: increased, which PoB didn't count either), to
		-- the fire bolts and to the Ice and Lightning bolts it rains with the other Infusions. PoB has no condition
		-- for a consumed Fire Infusion, so it's a skill part. The Fire-Infused storm also drops bolts twice as often
		-- over a larger area; PoB counts every bolt as hitting the one enemy, so that part is left out: the bolts
		-- that hit one enemy stay about as many.
		local firestorm = skills["FirestormPlayer"]
		firestorm.parts = {
			{ name = "Not Fire-Infused" },
			{ name = "Fire-Infused" },
		}
		for _, statSet in ipairs(firestorm.statSets) do
			statSet.statMap = statSet.statMap or { }
			statSet.statMap["firestorm_damage_+%_final_if_consumed_fire_infusion"] = {
				mod("Damage", "MORE", nil, 0, 0, { type = "SkillPart", skillPart = 2 }),
			}
		end
	end,
}
