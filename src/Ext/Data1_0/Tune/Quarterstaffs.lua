-- Path of Slop #62: the 1.0 changes to Quarterstaff skills that the exported numbers don't bring by themselves.
--
-- Added Attack Time: see Maces.lua. 1.0 turned these skills' Total Attack Time into Added Attack Time, which attack
-- speed modifiers now scale. Seconds, from the last column of GrantedEffectsPerLevel in the 1.0.0.1 client.
local ADDED_ATTACK_TIME = {
	GatheringStormPlayer = 0.8,
	HandOfChayulaPlayer = 0.5,
	VaultingImpactPlayer = 1,
	WhirlingAssaultPlayer = 1.5,
}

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
		for skillId, seconds in pairs(ADDED_ATTACK_TIME) do
			eachStatSet(skills[skillId], function(statSet)
				statSet.baseMods = statSet.baseMods or { }
				table.insert(statSet.baseMods, mod("Speed", "BASE", seconds, ModFlag.Attack))
			end)
		end

		-- Glacial Cascade's final burst: 1.0 replaced the two stats for the damage against Frozen enemies (non-unique
		-- and unique) with one, "Consumes Freeze on enemies to deal (250-345)% more Damage" (gem levels 1-20).
		addStatMap(skills["GlacialCascadePlayer"], "active_skill_consume_enemy_freeze_to_gain_damage_+%_final", {
			mod("Damage", "MORE", nil, 0, 0, { type = "ActorCondition", actor = "enemy", var = "Frozen" }),
		})

		-- Flicker Strike: "Fixed a bug where Flicker Strike described its additional strikes as having 285% more
		-- attack speed, when they actually had 185%" (1.0.0 patch notes). PoB wrote the 285% in by hand; 1.0's data has
		-- the stat with 185, so the hand-written mod goes and the stat sets the number.
		local flicker = skills["FlickerStrikePlayer"].statSets[1]
		for i = #flicker.baseMods, 1, -1 do
			local baseMod = flicker.baseMods[i]
			if baseMod.name == "Speed" and baseMod.type == "MORE" then
				table.remove(flicker.baseMods, i)
			end
		end
		flicker.statMap["flicker_strike_repeat_attack_speed_+%_final"] = {
			mod("Speed", "MORE", nil, ModFlag.Attack),
		}
	end,
}
