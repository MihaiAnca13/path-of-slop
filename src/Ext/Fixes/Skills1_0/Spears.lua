-- Path of Slop #62: the 1.0 changes to Spear skills that the exported numbers don't bring by themselves.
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
		-- "Deals up to X% more Damage, based on the distance travelled": Rake (100%, and quality now "up to an
		-- additional 40% more" at 20% quality, was 30%) and the new Tasalio's Charge (100%). The quality stat is the
		-- same stat, so the two add up into one multiplier, as the game's "additional" says. Rake's own stat map
		-- names base_dash_additional_damage_from_distance_+%_final, which neither 0.x nor 1.0 data has; this maps the
		-- stat the data does have, with Rake's ramp: nothing at 0 distance, all of it at the 5 metre dash range.
		-- The distance is "Distance to enemy" on the Configuration tab: 2 metres when left empty, so 40% of the bonus.
		for _, skillId in ipairs({ "RakePlayer", "TasaliosChargePlayer" }) do
			addStatMap(skills[skillId], "base_additional_damage_from_distance_+%_final", {
				mod("Damage", "MORE", nil, 0, 0, { type = "DistanceRamp", ramp = { { 0, 0 }, { 50, 1 } } }),
			})
		end

		-- Whirlwind Lance: "Whirlwind now deals Projectile Damage instead of Melee Damage" (1.0.0 patch notes); 1.0's
		-- data gives the Whirlwind base_is_projectile
		local whirlwind = skills["WhirlwindLancePlayer"].statSets[2]
		whirlwind.baseFlags.melee = nil
		whirlwind.baseFlags.projectile = true

		-- Twister: a Twister hits the same enemy once per twister_hit_interval_ms, 1000 in 1.0 (0.66s before, patch
		-- notes). PoB never read the stat, so Twister's damage per second followed attack speed. As upstream's open pull
		-- request #2717 does, the interval sets the time between hits, like Tornado's.
		addStatMap(skills["TwisterPlayer"], "twister_hit_interval_ms", {
			skill("hitTimeOverride", nil),
			div = 1000,
		})
	end,
}
