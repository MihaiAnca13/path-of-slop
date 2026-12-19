-- Path of Slop #61: the Duelist's 1.0 sword skills
--
-- The 1.0 export guessed each new skill's flags from its skill types, the same flags for every stat set. Here each
-- stat set gets the flags its own stats give it, as the game decides them, and the stats PoB doesn't know yet get
-- stat maps where they change damage, ailments, area, duration or speed. Every change says where it comes from: the
-- skill's own stat text (as the 1.0 stat descriptions word it), or its description.
--
-- What a stat set shows:
-- - a strike or other repeatable attack: hit damage, and DPS from attack speed;
-- - a payoff that happens once per use or per target (explosions on Parried or Bleeding targets, a Buried Blade's
--   eruption, Arcane Wave): the average hit;
-- - something that hits at an interval of its own (Sand Disks, charged Buried Blades, Perforate's drill, sandstorms):
--   the hit, and DPS against one target from that interval;
-- - a staged skill (Worldcutter): at the stage count chosen in the skill's options, up to its 3 Stages; 1 until
--   chosen;
-- - a channelled skill: hits while channelling at full speed (Cyclone) or the hit it releases (Blade Plunge).
-- Damage over time from Blood Ground uses the skill's own damage per second.

local function hasStat(statSet, name)
	for _, stat in ipairs(statSet.stats or { }) do
		if stat == name then
			return true
		end
	end
	for _, stat in ipairs(statSet.constantStats or { }) do
		if stat[1] == name then
			return true
		end
	end
	return false
end

local function constant(statSet, name)
	for _, stat in ipairs(statSet.constantStats or { }) do
		if stat[1] == name then
			return stat[2]
		end
	end
end

-- The flags a stat set's own stats give it. An attack is melee when its skill is, unless the set overrides that;
-- only sets with is_area_damage deal area damage, only sets with base_is_projectile fire projectiles, and only sets
-- with a skill effect duration have one.
local function flagsFromStats(grantedEffect, statSet)
	local types = grantedEffect.skillTypes
	local flags = { }
	if types[SkillType.Attack] then
		-- An attack that isn't based on the weapon's damage is flagged as PoB's own such skills are: without "attack",
		-- which would add the weapon's damage
		if types[SkillType.NonWeaponAttack] then
			flags.nonWeaponAttack = true
		else
			flags.attack = true
		end
		if (types[SkillType.Melee] and not hasStat(statSet, "attack_is_not_melee_override")) or hasStat(statSet, "attack_is_melee_override") then
			flags.melee = true
		end
	elseif types[SkillType.Spell] then
		flags.spell = true
	end
	if hasStat(statSet, "is_area_damage") then
		flags.area = true
	end
	if hasStat(statSet, "base_is_projectile") then
		flags.projectile = true
		if (constant(statSet, "number_of_chains") or 0) > 0 then
			flags.chaining = true
		end
	end
	if hasStat(statSet, "base_skill_effect_duration") then
		flags.duration = true
	end
	if types[SkillType.Buff] then
		flags.buff = true
	end
	if types[SkillType.Warcry] then
		flags.warcry = true
	end
	if types[SkillType.Triggerable] then
		flags.triggerable = true
	end
	return flags
end

local function statMap(statSet)
	statSet.statMap = statSet.statMap or { }
	return statSet.statMap
end

local function addBaseMods(statSet, mods)
	statSet.baseMods = statSet.baseMods or { }
	for _, m in ipairs(mods) do
		table.insert(statSet.baseMods, m)
	end
end

return {
	skills = function(skills, mod, flag, skill)
		-- Stats several sword skills share. Each stat set gets its own copy: PoB writes the skill's name into each mod as
		-- it loads them.
		local shared = {
			-- "Disks Hit every 0.15 seconds", "Zaps every 0.8 seconds", "Sandstorm hits every 0.15 seconds": one disk,
			-- blade or sandstorm hits one enemy at this interval, so DPS is the hit divided by it
			["sand_disk_hit_frequency_ms"] = { skill("hitTimeOverride", nil), div = 1000 },
			["blade_pillar_beam_frequency_ms"] = { skill("hitTimeOverride", nil), div = 1000 },
			["world_cutter_sand_hit_frequency_ms"] = { skill("hitTimeOverride", nil), div = 1000 },
			["perforate_drill_hit_frequency_ms"] = { skill("hitTimeOverride", nil), div = 1000 },
			-- "Both weapons Hit separately while Dual Wielding"
			["display_skill_hits_with_both_weapons_when_dual_wielding"] = { skill("doubleHitsWhenDualWielding", true) },
			-- "Inflicts Bleeding on Hit": the same as attacks_inflict_bleeding_on_hit
			["base_chance_to_inflict_bleeding_%"] = { mod("BleedChance", "BASE", nil) },
			-- "Converts 100% of Physical Damage to Lightning Damage" in sets that convert
			["active_skill_base_physical_damage_%_to_convert_to_lightning"] = { mod("SkillPhysicalDamageConvertToLightning", "BASE", nil) },
			-- Buffs and stances that deal no damage themselves (Ready Stance, Arcane Parry, Seething Metal's buff, Echoing
			-- Strikes, Sandblast's use, Shock and Awe): without this they showed a Hit of the added damage other buffs grant
			["base_deal_no_damage"] = { flag("DealNoDamage") },
		}

		local function tune(id, fn)
			local grantedEffect = skills[id]
			if not grantedEffect then
				return
			end
			for _, statSet in ipairs(grantedEffect.statSets or { }) do
				statSet.baseFlags = flagsFromStats(grantedEffect, statSet)
				local map = statMap(statSet)
				for stat, entry in pairs(shared) do
					if hasStat(statSet, stat) and not map[stat] then
						map[stat] = copyTable(entry)
					end
				end
			end
			if fn then
				fn(grantedEffect.statSets)
			end
		end

		-- "Performs X additional Hits while Dual Wielding": more DPS while dual wielding, for the Hits PoB doesn't count
		-- yet. morePercent is the Hits per use while dual wielding over the Hits PoB already counts, minus one.
		local function extraHitsWhileDualWielding(statSet, morePercent)
			statMap(statSet)["display_hits_X_additional_times_while_dual_wielding"] = {
				mod("DPS", "MORE", nil, 0, 0, { type = "Condition", var = "DualWielding" }),
				value = morePercent,
			}
		end

		-- Bloodied Blade: "Whirl forward and perform two slashing Strikes. Hitting a Parried target Consumes the Debuff to
		-- cause an explosion of gore that inflicts Bleeding"
		tune("ChannelledBloodiedBladePlayer", function(sets)
			-- Two Strikes per use
			addBaseMods(sets[1], { skill("dpsMultiplier", 2) })
			-- "Performs an additional main hand Hit while Dual Wielding": three Hits instead of two
			extraHitsWhileDualWielding(sets[1], 50)
			-- The explosion happens once per Parried target hit
			addBaseMods(sets[2], { skill("showAverage", true) })
		end)
		tune("ReadiedStancePlayer")

		-- Charged Slash: "Slash in front of you, dealing Shocking Hits. If used from Ready Stance, instead perform a
		-- spinning slash that creates Chaining Projectiles of electricity."
		tune("ChargedSlashPlayer", function(sets)
			-- Readied Spin: one Hit, and "Performs 2 additional Hits while Dual Wielding": three Hits, where PoB counts
			-- one with each weapon
			extraHitsWhileDualWielding(sets[2], 50)
			-- The Projectiles come from the Readied Spin, once per spin, so they come at its "40% less Attack Speed"
			table.insert(sets[3].constantStats, { "supplementary_stat_container_attack_speed_+%_final", -40 })
		end)

		-- Engage: "Stab forward with your weapon ... Hitting an enemy that has been Parried Consumes the Debuff to cause
		-- an explosion around them"
		tune("EngagePlayer")

		-- Sand Scour: the slash, and Sand Disks when it Consumes a Frenzy Charge
		tune("ChannelledSandScourPlayer")

		-- Earthrend: "creating a damaging fissure that causes a blade to erupt at its terminus. If used from Ready Stance,
		-- instead create a series of blades along the length of the fissure."
		tune("EarthrendPlayer", function(sets)
			-- The Ready Stance fissure is the same damaging fissure, 6 metres long
			sets[2].baseFlags.area = true
		end)

		-- Buried Blade, created by Earthrend, Blade Plunge and Rain of Steel: "A blade erupts from the ground, damaging
		-- nearby enemies and persisting for a duration. Blades can be charged by Chaining Lightning beams, causing them to
		-- fire their own Chain Lightning at nearby targets."
		local function buriedBlade(sets)
			-- The eruption hits once per blade
			addBaseMods(sets[1], { skill("showAverage", true) })
		end
		tune("TriggeredBladePillarPlayer", buriedBlade)
		tune("TriggeredBladePillarPlayerHighLimit", buriedBlade)

		-- Haemorrhage: two Normal Strikes and a Final Strike; "Hitting a Bleeding target causes its blood to erupt in an
		-- explosion of gore"
		tune("HaemorrhagePlayer", function(sets)
			addBaseMods(sets[3], { skill("showAverage", true) })
		end)

		-- Intimidate: the Warcry, and the Shockwave Empowered Attacks Trigger on Hit
		tune("IntimidatePlayer", function(sets)
			-- "Intimidates enemies for 8 seconds": PoB's Intimidated, 10% increased damage taken
			statMap(sets[1])["warcry_intimidate_for_ms"] = {
				flag("Condition:Intimidated", { type = "GlobalEffect", effectType = "Debuff", effectName = "Intimidate" }),
			}
		end)
		tune("TriggeredIntimidateShockwavePlayer", function(sets)
			addBaseMods(sets[1], { skill("showAverage", true) })
		end)

		-- Arcane Parry: the buff, and Arcane Wave, a Physical Attack that isn't based on the weapon: "3 to 5 base
		-- Physical Damage" at level 1, times its Attack Damage
		tune("ArcaneParryPlayer")
		tune("ArcaneParryExplosionPlayer")

		-- Seething Metal: the buff deals no damage itself; the floating swords it fires do
		tune("SeethingMetalReservationPlayer", function(sets)
			sets[1].baseFlags = { buff = true }
		end)
		tune("SeethingMetalProjectilePlayer", function(sets)
			-- "Using a Skill from Ready Stance fires the accumulated swords": a volley of up to 6 to 9 swords, each a Hit
			addBaseMods(sets[1], { skill("showAverage", true) })
		end)

		-- Blade Plunge: the plunge, the Buried Blade explosions when the channel ends, the Charged Blades' lightning
		-- bolts, Blood Ground and Sand Disks
		tune("BladePlungePlayer", function(sets)
			-- "Channelling for an additional attack time primes the Buried Blades": a full channel primes them.
			-- "Primed blade explosions deal 150% more damage", "Primed blade explosions have +0.4 metres to radius"
			statMap(sets[2])["plunging_blade_damage_+%_final_at_max_charge"] = { mod("Damage", "MORE", nil) }
			statMap(sets[2])["plunging_blade_explosion_base_radius_+_at_max_charge"] = { skill("radiusExtra", nil) }
			addBaseMods(sets[2], { skill("showAverage", true) })
			-- "Zaps 5 targets" once per charged blade explosion
			addBaseMods(sets[3], { skill("showAverage", true) })
			-- Blood Ground deals its damage over time; it isn't a Hit
			sets[4].baseFlags = { area = true, duration = true }
		end)

		-- Perforate: three stabs; the third (the Final Strike) drills forward with rapid Hits that inflict Bleeding
		tune("PerforatePlayer", function(sets)
			-- Blood Waves: "the drill's first Hit against each enemy ... release[s] a Blood Nova" of 5 waves
			addBaseMods(sets[3], { skill("showAverage", true) })
		end)

		-- Rending Dash: one Hit per use, on a cooldown
		tune("RendingDashPlayer")

		-- Cyclone: channelled; while Dual Wielding, "35% less attack speed and both weapons Hit separately"
		tune("CyclonePlayer", function(sets)
			-- Blood-Enhanced: "Sends out 1 wave every 0.62 seconds in a spiral"
			statMap(sets[3])["cyclone_blood_coating_wave_frequency_ms"] = { skill("hitTimeOverride", nil), div = 1000 }
		end)

		-- Skewer: "Dash to your target and gut them"; "While Dual Wielding, both weapons Hit separately with 30% more
		-- damage"
		tune("SkewerPlayer")

		-- Slicing Winds: "Consume all Frenzy Charges to envelop your Sword with wind, adding Physical damage ... and adding
		-- a Physical wind wave to your Sword Attacks"
		tune("SlicingWindsPlayer", function(sets)
			-- "Buff grants 2 to 4 Added Sword Attack Physical damage per Frenzy Charge Consumed, up to your maximum Frenzy
			-- Charges"
			local function buffMod(name)
				return mod(name, "BASE", nil, ModFlag.Sword, KeywordFlag.Attack,
					{ type = "GlobalEffect", effectType = "Buff", effectName = "Slicing Winds" },
					{ type = "Multiplier", var = "RemovableFrenzyCharge" })
			end
			statMap(sets[1])["skill_charged_sword_buff_minimum_physical_damage"] = { buffMod("PhysicalMin") }
			statMap(sets[1])["skill_charged_sword_buff_maximum_physical_damage"] = { buffMod("PhysicalMax") }
		end)
		tune("SlicingWindsShockwavePlayer")

		-- Blade Conduit: a Lightning nova that leaves Shocked Ground; "Both weapons Hit separately while Dual Wielding"
		tune("BladeConduitPlayer")

		-- Echoing Strikes: a buff for the next Strike; deals no damage itself
		tune("EchoingStrikesPlayer")

		-- Gladiator's Prowess: needs two swords; "Whirl around you, Striking with both of your Swords"
		tune("GladiatorsProwessPlayer", function(sets)
			addBaseMods(sets[2], { skill("showAverage", true) })
		end)

		-- Eviscerate: "Consumes your Frenzy Charges to teleport to enemies around you and Strike them"
		tune("EvisceratePlayer", function(sets)
			-- "Strikes 3 times per Frenzy Charge Consumed, with 480% more Attack Speed": every Strike is made at that speed
			statMap(sets[1])["eviscerate_attack_speed_+%_final_while_flickering"] = { mod("Speed", "MORE", nil, ModFlag.Attack) }
		end)

		-- Worldcutter: "Each Stage increases the area and damage of Strike"; "3 maximum Stages"; "150% more Damage per
		-- additional Stage"
		tune("WorldcutterPlayer", function(sets)
			for _, statSet in ipairs(sets) do
				statMap(statSet)["world_cutter_damage_+%_final_per_additional_stage"] = {
					mod("Damage", "MORE", nil, 0, 0, { type = "Multiplier", var = "WorldcutterStageAfterFirst" }),
				}
			end
			statMap(sets[1])["sword_slam_maximum_number_of_stages"] = { mod("Multiplier:WorldcutterMaxStages", "BASE", nil) }
			-- "This Skill has its own Attack time", "Attack Time: 2.67 sec": the export has it as each level's attackTime,
			-- which PoB only reads for off-hand attacks. PoB's skills with their own attack time use their cast time.
			local worldcutter = skills["WorldcutterPlayer"]
			worldcutter.castTime = worldcutter.levels[1].attackTime / 1000
			addBaseMods(sets[1], { skill("castTimeOverridesAttackTime", true) })
			-- Blood Ground deals its damage over time; it isn't a Hit
			sets[2].baseFlags = { area = true, duration = true }
		end)

		-- Rain of Steel: 15 swords fall, each a Hit in a small area that leaves a Buried Blade
		tune("RainOfSteelPlayer")

		-- Sandblast: the Sand Disk that stays centred on you and Hits every 0.15 seconds
		tune("SandblastPlayer", function(sets)
			-- The use itself deals no damage ("base_deal_no_damage"); the Sand Disk does
			sets[1].baseFlags = { }
		end)

		-- Shock and Awe: a buff of added Lightning damage for Attacks, and Charged Bolts Triggered on Melee Hit
		tune("ShockAndAwePlayer", function(sets)
			-- The export lines the per-level values up with the wrong stats: at level 20 it has "0, 2, 47" for four stats,
			-- so the buff reads "47 to 1". The game's text is "Buff grants (1-2) to (28-47) added Attack Lightning damage"
			-- (levels 13 to 20, poe2db.tw): the last two values of each level are the buff's minimum and maximum. The skill's
			-- own added Lightning damage is 0, since it deals no damage.
			local set = sets[1]
			local stats = { "skill_buff_minimum_added_attack_lightning_damage_to_grant", "skill_buff_maximum_added_attack_lightning_damage_to_grant" }
			for _, stat in ipairs(set.stats) do
				if stat ~= "attack_minimum_added_lightning_damage" and stat ~= "attack_maximum_added_lightning_damage"
					and stat ~= stats[1] and stat ~= stats[2] then
					table.insert(stats, stat)
				end
			end
			set.stats = stats
			for _, level in pairs(set.levels) do
				local n = #level
				local min, max = level[n - 1], level[n]
				for i = n, 1, -1 do
					level[i] = nil
				end
				level[1], level[2] = min, max
				level.statInterpolation = { 1, 1 }
			end
			local function buffMod(name)
				return mod(name, "BASE", nil, 0, KeywordFlag.Attack, { type = "GlobalEffect", effectType = "Buff", effectName = "Shock and Awe" })
			end
			statMap(set)["skill_buff_minimum_added_attack_lightning_damage_to_grant"] = { buffMod("LightningMin") }
			statMap(set)["skill_buff_maximum_added_attack_lightning_damage_to_grant"] = { buffMod("LightningMax") }
		end)
		tune("ChargedArcBoltsPlayer")
	end,
}
