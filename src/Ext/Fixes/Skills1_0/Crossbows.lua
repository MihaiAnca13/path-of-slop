-- Path of Slop #63: what Path of Exile 2 1.0 changed in Crossbow skills that the exported numbers don't carry.
-- Sources: the skills' 1.0 text and patch notes on vaal.tools and poe2db.tw. Every other Crossbow skill calculates
-- from the exported data as it is; the pull request for #63 lists them. 1.0 also moved the mana cost from the ammunition
-- skill to the bolt skill ("Crossbow Ammo Skills now pay their costs on skill use"): that is two lines in
-- Modules/CalcOffence.lua, marked with #63.

-- The stat set of a skill with the given label, or nil if a later export renamed it
local function statSet(skills, skillId, label)
	local skill = skills[skillId]
	for _, set in ipairs(skill and skill.statSets or { }) do
		if set.label == label then
			return set
		end
	end
end

local function addStatMap(set, stat, map)
	if set then
		set.statMap = set.statMap or { }
		set.statMap[stat] = map
	end
end

return {
	skills = function(skills, mod, flag, skill)
		-- Incendiary Shot: "Ignites you inflict with this skill deal Damage 200% more rapidly". 0.x had faster_burn_%,
		-- an increase; 1.0's stat is a final (more) multiplier.
		addStatMap(statSet(skills, "IncendiaryShotPlayer", "Projectile"), "active_skill_faster_burn_%_final", {
			mod("IgniteFaster", "MORE", nil),
		})

		-- Emergency Reload: 1.0 renamed the buff's base_skill_effect_duration to base_osm_duration
		addStatMap(statSet(skills, "EmergencyReloadPlayer", "Emergency Reload"), "base_osm_duration", {
			skill("duration", nil),
			div = 1000,
		})

		-- Skills new in 1.0 got flags guessed from their skill types. Correct them as the other crossbow skills have
		-- them: ammunition skills have none, and only stat sets with is_area_damage deal area damage.
		for _, skillId in ipairs({ "GalvanicRoundsAmmoPlayer", "ShockburstShardsAmmoPlayer", "GravenStakesAmmoPlayer" }) do
			local set = statSet(skills, skillId, "Ammunition")
			if set then
				set.baseFlags = { }
			end
		end
		for _, label in ipairs({ "Projectile", "Beam" }) do
			local set = statSet(skills, "GalvanicRoundsPlayer", label)
			if set then
				set.baseFlags.area = nil
			end
		end
		local pulse = statSet(skills, "ShockburstShardsPlayer", "Pulse")
		if pulse then
			pulse.baseFlags.area = true
		end
		local stake = statSet(skills, "GravenStakesPlayer", "Projectile")
		if stake then
			stake.baseFlags.area = nil
		end
	end,
}
