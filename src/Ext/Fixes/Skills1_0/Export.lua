-- Path of Slop #58: what the 1.0 export needs so that every gem calculates without an error, and the stats 1.0 renamed
-- in many skills at once. Only that: numbers and mechanics of single skills belong to the per-weapon files after this
-- one.
return {
	-- Stats 1.0 renamed that PoB's own stat map knows by their 0.x names. Mapped here once, for every skill that has
	-- them; the mappings are #63's, checked against vaal.tools there.
	statMap = function(statMap, mod, flag, skill)
		-- 0.x channel_end_duration_as_%_of_attack_time: Snipe, Perfect Strike and the other channelled skills
		statMap["channel_end_duration_as_%_of_use_time"] = {
			skill("channelPercentOfAttackTime", nil),
			div = 100,
		}
		-- 0.x base_skill_effect_duration, for the buffs of Barrage, Ice-Tipped Arrows, Emergency Reload, Echoing
		-- Strikes, Mantra of Destruction, Triskelion Cascade, Unleash and Viper Strike
		statMap["base_osm_duration"] = {
			skill("duration", nil),
			div = 1000,
		}
		-- 0.x display_fake_attack_hit_poison: the gas clouds of Gas Arrow, Gas Grenade and the others poison what is in
		-- them, and "a target cannot be affected by multiple Poisons from Gas Clouds at once"
		statMap["display_fake_attack_hit_gas_poison"] = {
			{ mod("PoisonChance", "BASE", nil, ModFlag.Attack), value = 100 },
			{ mod("PoisonStacks", "OVERRIDE", nil), value = 1 },
			flag("NecroticPoison"),
		}
		-- Incendiary Shot's ignites burn faster: a "more" multiplier, where 0.x's faster_burn_% was "increased"
		statMap["active_skill_faster_burn_%_final"] = {
			mod("IgniteFaster", "MORE", nil),
		}
		-- Supercharged Slam and Perfect Draw: "Attack Time ... cannot be modified"
		statMap["attack_speed_cannot_be_modified"] = {
			skill("attackSpeedCannotBeModified", true),
		}
	end,

	skills = function(skills, mod, flag, skill)
		-- Frozen Spite's Ice Fragments: 1.0 renamed the stat that sets the damage (10% of the enemy's maximum life, in
		-- the export). PoB's stat map knows the 0.x name only, so the explosion had no damage multiplier and the
		-- calculation failed.
		local iceFragments = skills["TriggeredSupportFrozenSpiteIceFragmentPlayer"]
		iceFragments.statSets[1].statMap["ice_fragments_%_enemy_maximum_life_dealt_as_secondary_cold_damage"] = {
			skill("corpseExplosionLifeMultiplier", nil),
			div = 100,
		}

		-- A main-hand attack with its own Attack Time (Worldcutter, Supercharged Slam, Perfect Draw, the parries and
		-- Voltaic Barrier): the export stores it as each level's attackTime, which PoB only read for off-hand and
		-- shield attacks, so the main hand used the weapon's speed. Use PoB's castTimeOverridesAttackTime, as its own
		-- skills with a fixed attack time do. Off-hand and shield skills keep their existing path.
		for id, grantedEffect in pairs(skills) do
			local attackTime
			if not grantedEffect.support then
				for _, level in pairs(grantedEffect.levels or { }) do
					attackTime = level.attackTime or attackTime
				end
			end
			local mainHand = false
			for _, set in ipairs(grantedEffect.statSets or { }) do
				local flags = set.baseFlags or { }
				if flags.attack and not flags.shieldAttack and not flags.nonWeaponAttack then
					mainHand = true
				end
			end
			if attackTime and attackTime > 1 and mainHand then
				grantedEffect.castTime = attackTime / 1000
				for _, set in ipairs(grantedEffect.statSets) do
					set.baseMods = set.baseMods or { }
					table.insert(set.baseMods, skill("castTimeOverridesAttackTime", true))
				end
			end
		end
	end,
}
