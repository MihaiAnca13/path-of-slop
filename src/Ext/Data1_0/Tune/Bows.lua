-- Path of Slop #63: what Path of Exile 2 1.0 changed in Bow skills that the exported numbers don't carry.
-- Sources: the skills' 1.0 text and patch notes on vaal.tools and poe2db.tw. Every other Bow skill calculates from
-- the exported data as it is; the pull request for #63 lists them.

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

local function addBaseMod(set, mod)
	if set then
		set.baseMods = set.baseMods or { }
		table.insert(set.baseMods, mod)
	end
end

return {
	skills = function(skills, mod, flag, skill)
		-- "Added Attack Time" is a skill field the 1.0 export doesn't read. It is added to the weapon's base attack
		-- time, so attack speed modifiers apply to it ("Now has +0.4 seconds Added Attack Time instead of +0.4 seconds
		-- Total Attack Time", Spiral Volley and Escape Shot, 1.0 patch notes). Escape Shot's Ice Fragments come from
		-- Escape Shot's own uses, so they get its attack time too.
		addBaseMod(statSet(skills, "SpiralVolleyPlayer", "Spiral Volley"), mod("Speed", "BASE", 0.4, ModFlag.Attack))
		addBaseMod(statSet(skills, "EscapeShotPlayer", "Escape Shot"), mod("Speed", "BASE", 0.4, ModFlag.Attack))
		addBaseMod(statSet(skills, "EscapeShotIceFragmentPlayer", "Ice Fragments"), mod("Speed", "BASE", 0.4, ModFlag.Attack))

		-- 1.0 renamed channel_end_duration_as_%_of_attack_time to ..._of_use_time. Snipe's own code reads it to time
		-- the release, so without it Snipe has no channel or hit time.
		for _, label in ipairs({ "Arrow", "Explosion", "Icy Blast" }) do
			addStatMap(statSet(skills, "SnipePlayer", label), "channel_end_duration_as_%_of_use_time", {
				skill("channelPercentOfAttackTime", nil),
				div = 100,
			})
		end

		-- Gas Arrow's cloud: "Inflicts Necrotic Poison on targets within the cloud as though Hitting them" and "A target
		-- cannot be affected by multiple Poisons from Gas Clouds at once". 1.0 renamed display_fake_attack_hit_poison,
		-- which gave the cloud its poison, to display_fake_attack_hit_gas_poison.
		local gasCloud = statSet(skills, "GasArrowPlayer", "Gas Cloud")
		addStatMap(gasCloud, "display_fake_attack_hit_gas_poison", {
			mod("PoisonChance", "BASE", nil, ModFlag.Attack),
			value = 100,
		})
		addBaseMod(gasCloud, mod("PoisonStacks", "OVERRIDE", 1))

		-- 1.0 renamed the empowering buffs' base_skill_effect_duration to base_osm_duration ("Maximum Buff duration is
		-- 20 seconds", Ice-Tipped Arrows). Both skills also take Spears.
		for skillId, label in pairs({ BarragePlayer = "Barrage", IceTippedArrowsPlayer = "Ice-Tipped Arrows" }) do
			addStatMap(statSet(skills, skillId, label), "base_osm_duration", {
				skill("duration", nil),
				div = 1000,
			})
		end

		-- Perfect Squall is new in 1.0, and its flags were guessed from its skill types. The arrow itself has no area
		-- damage (no is_area_damage stat) and no duration; the squalls have both.
		local squallArrow = statSet(skills, "PerfectSquallPlayer", "Arrow")
		if squallArrow then
			squallArrow.baseFlags.area = nil
			squallArrow.baseFlags.duration = nil
		end
	end,
}
