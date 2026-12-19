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
		}
		-- Incendiary Shot's ignites burn faster: a "more" multiplier, where 0.x's faster_burn_% was "increased"
		statMap["active_skill_faster_burn_%_final"] = {
			mod("IgniteFaster", "MORE", nil),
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

		-- Bone Shrapnel Explosion: 1.0's data has no stat for the share of the target's life it deals, so the
		-- calculation failed. 1.0.0's patch notes change only its description ("not a functional change"), so it keeps
		-- the 25% PoB's 0.x data has, until #65 finds 1.0's number.
		table.insert(skills["TriggeredBoneShrapnelPlayer"].statSets[1].constantStats, { "support_bone_shrapnel_physical_damage_equal_to_%_monster_life", 25 })
	end,
}
