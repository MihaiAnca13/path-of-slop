-- Path of Slop #65: 1.0's new and changed support gems.
--
-- The 1.0 export (../Skills/sup_*.lua) brings the supports' numbers, but its stat maps are the ones PoB had for 0.x:
-- a stat 1.0 added or renamed has no map, so the support shows its text and changes nothing. This file maps them.
-- Each entry quotes the support's text from 1.0's stat descriptions (../StatDescriptions/gem_stat_descriptions.lua);
-- the numbers stay in the export. Conditions that PoB had no option for are in SupportsConfig.lua, on the
-- Configuration tab.
--
-- Supports whose new stats PoB can't calculate are listed in the pull request for #65, with the reason.

-- The elemental ailments, for "for each Elemental Ailment on the target" (as PoB's own map for minions has them)
local ELEMENTAL_AILMENTS = { "Ignited", "Chilled", "Frozen", "Shocked", "Electrocuted" }

-- statMaps(mod, flag, skill) gives, per granted effect id, the stat maps to add. A map replaces the export's map for
-- the same stat. It goes into every stat set of the skill that has the stat, so a stat the skill no longer has is
-- skipped; spec/System/TestSlopData1_0_Supports_spec.lua checks that every stat here is still on its skill.
local function statMaps(mod, flag, skill)
	local maps = { }
	local function add(ids, stats)
		for _, id in ipairs(type(ids) == "table" and ids or { ids }) do
			maps[id] = maps[id] or { }
			for stat, map in pairs(stats) do
				maps[id][stat] = map
			end
		end
	end
	-- One mod per elemental ailment on the enemy, so the value counts once for each
	local function perElementalAilment(modName, modType, flags)
		local list = { }
		for _, ailment in ipairs(ELEMENTAL_AILMENTS) do
			table.insert(list, mod(modName, modType, nil, flags or 0, 0, { type = "ActorCondition", actor = "enemy", var = ailment }))
		end
		return list
	end
	local function buff(name)
		return { type = "GlobalEffect", effectType = "Buff", effectName = name }
	end
	local function debuff(name)
		return { type = "GlobalEffect", effectType = "Debuff", effectName = name }
	end
	local function minion(...)
		return mod("MinionModifier", "LIST", { mod = mod(...) })
	end

	---------------------------------------------------------------------------------------------------------------
	-- Damage
	---------------------------------------------------------------------------------------------------------------

	-- Brutality I, II: "Supported Skills Gain 25% (30%) of Damage as Extra Physical Damage", "Supported Skills deal
	-- 50% less Elemental Damage". 0.x's "deal no Elemental or Chaos damage" is gone.
	add({ "SupportBrutalityPlayer", "SupportBrutalityPlayerTwo" }, {
		["non_skill_base_all_damage_%_to_gain_as_physical"] = {
			mod("DamageGainAsPhysical", "BASE", nil),
		},
		["support_steel_infusion_elemental_damage_+%_final"] = {
			mod("ElementalDamage", "MORE", nil),
		},
	})

	-- Retreat III: "Supported Skills deal 35% more Projectile Damage if you have Damaged an Enemy with a Melee Hit
	-- Recently" (0.x: in the past two seconds)
	add("SupportRetreatPlayerThree", {
		["support_retreating_assault_projectile_damage_+%_final_if_melee_hit_in_past_4_seconds"] = {
			mod("Damage", "MORE", nil, ModFlag.Projectile, 0, { type = "Condition", var = "HitMeleeRecently" }),
		},
	})

	-- Pursuit III: "Supported Skills deal 35% more Melee Damage if you have Damaged an Enemy with a Projectile Attack
	-- Hit Recently" (0.x: in the past two seconds)
	add("SupportPursuitPlayerThree", {
		["support_advancing_assault_melee_damage_+%_final_if_projectile_attack_damage_hit_in_past_4_seconds"] = {
			mod("Damage", "MORE", nil, ModFlag.Melee, 0, { type = "Condition", var = "HitProjectileRecently" }),
		},
	})

	-- Chain I, II, III: "Supported Skills deal 30% (50%, 40%) less Hit damage after Chaining" (0.x: on every Hit)
	add({ "SupportChainPlayer", "SupportChainPlayerTwo", "SupportChainPlayerThree" }, {
		["support_chain_hit_damage_+%_final_after_chaining"] = {
			mod("Damage", "MORE", nil, ModFlag.Hit, 0, { type = "StatThreshold", stat = "Chain", threshold = 1 }),
		},
	})

	-- Acrimony: "Supported Skills deal 20% more non-Ailment Damage over Time"
	add("SupportAcrimonyPlayer", {
		["support_acrimony_damage_over_time_+%_final"] = {
			mod("Damage", "MORE", nil, ModFlag.Dot),
		},
	})

	-- Derange: "Supported Skills deal 30% more non-Ailment Damage over time" (0.x: per 100 Intelligence)
	add("SupportDerangePlayer", {
		["support_derange_damage_over_time_+%_final"] = {
			mod("Damage", "MORE", nil, ModFlag.Dot),
		},
	})

	-- Arakaali's Lust: "Supported Skills deal 8% more Damage with Hits for each Poison on the Enemy, up to 40%"
	-- (0.x: up to 40 Poisons). The per-Poison stat keeps the export's map, which reads this limit.
	add("SupportArakaalisLustPlayer", {
		["support_debilitate_hit_damage_+%_final_max"] = {
			mod("Multiplier:ArakaaliMaxHitDamage", "BASE", nil),
		},
	})

	-- Charge Inhibitor: "Supported Skills deal 15% more damage if you have a Charge" (0.x: per type of Charge)
	add("SupportChargeInhibitionPlayer", {
		["support_charge_inhibitor_damage_+%_final_if_you_have_charge"] = {
			mod("Damage", "MORE", nil, 0, 0, { type = "MultiplierThreshold", varList = { "FrenzyCharge", "PowerCharge", "EnduranceCharge" }, threshold = 1 }),
		},
	})

	-- Infusion Inhibitors: "Supported Skills deal 15% more Fire and Lightning (Cold and Lightning, Fire and Cold)
	-- Damage if you have a Cold (Fire, Lightning) Infusion", "Supported Skills deal 15% more damage if you have an
	-- Infusion"
	add("SupportColdInhibitionPlayer", {
		["support_cold_inhibitor_fire_and_lightning_damage_+%_final_if_you_have_a_cold_infusion"] = {
			mod("FireDamage", "MORE", nil, 0, 0, { type = "Condition", var = "HaveColdInfusion" }),
			mod("LightningDamage", "MORE", nil, 0, 0, { type = "Condition", var = "HaveColdInfusion" }),
		},
	})
	add("SupportFireInhibitionPlayer", {
		["support_fire_inhibitor_cold_and_lightning_damage_+%_final_if_you_have_a_fire_infusion"] = {
			mod("ColdDamage", "MORE", nil, 0, 0, { type = "Condition", var = "HaveFireInfusion" }),
			mod("LightningDamage", "MORE", nil, 0, 0, { type = "Condition", var = "HaveFireInfusion" }),
		},
	})
	add("SupportLightningInhibitionPlayer", {
		["support_lightning_inhibitor_fire_and_cold_damage_+%_final_if_you_have_a_lightning_infusion"] = {
			mod("FireDamage", "MORE", nil, 0, 0, { type = "Condition", var = "HaveLightningInfusion" }),
			mod("ColdDamage", "MORE", nil, 0, 0, { type = "Condition", var = "HaveLightningInfusion" }),
		},
	})
	add("SupportInfusionInhibitionPlayer", {
		["support_infusion_inhibitor_damage_+%_final_if_you_have_infusion"] = {
			mod("Damage", "MORE", nil, 0, 0, { type = "Condition", varList = { "HaveFireInfusion", "HaveColdInfusion", "HaveLightningInfusion", "InfusionActive" } }),
		},
	})

	-- Combo Finisher I, II: "Supported Skills deal 40% (50%) more Damage". Their Combo requirement isn't calculated.
	add({ "SupportComboFinisherPlayer", "SupportComboFinisherPlayerTwo" }, {
		["support_combo_finisher_damage_+%_final"] = {
			mod("Damage", "MORE", nil),
		},
	})

	-- Elemental Confluence: "Supported Skills deal 20% more Elemental Attack damage", "Supported Skills deal 5% more
	-- Attack Damage for each Elemental Ailment on Enemies they Hit"
	add("SupportElementalArmamentPlayerThree", {
		["support_attack_skills_elemental_damage_+%_final"] = {
			mod("ElementalDamage", "MORE", nil, ModFlag.Attack),
		},
		["support_elemental_armament_attack_damage_+%_final_per_elemental_ailment_on_target"] = perElementalAilment("Damage", "MORE", ModFlag.Attack),
	})

	-- Excoriate: "Supported Skills deal 10% more Melee Damage for each Elemental Ailment on Enemies they Hit"
	add("SupportExcoriatePlayer", {
		["support_elemental_assault_melee_damage_+%_final_per_elemental_ailment_on_target"] = perElementalAilment("Damage", "MORE", ModFlag.Melee),
	})

	-- Fresh Clip: "Supported Crossbow Skills deal 1% more Damage for each bolt Reloaded by that Skill in the past 8
	-- seconds" (0.x: 6 seconds). Rapid Clip: "2% more Damage for each bolt Reloaded ... in the past 4 seconds"
	-- (0.x: 8 seconds).
	add("SupportFreshClipPlayer", {
		["support_damage_+%_final_per_crossbow_bolt_reloaded_in_past_8_seconds"] = {
			mod("Damage", "MORE", nil, 0, 0, { type = "Multiplier", var = "BoltsReloadedPastEightSeconds" }),
		},
	})
	add("SupportFreshClipPlayerTwo", {
		["support_damage_+%_final_per_crossbow_bolt_reloaded_in_past_4_seconds"] = {
			mod("Damage", "MORE", nil, 0, 0, { type = "Multiplier", var = "BoltsReloadedPastFourSeconds" }),
		},
	})

	-- Heavy Projectiles I, II: "Projectiles from Supported Skills deal 10% (15%) more Damage"
	add({ "SupportProjectileDecelerationPlayer", "SupportProjectileDecelerationPlayerTwo" }, {
		["support_deceleration_projectile_damage_+%_final"] = {
			mod("Damage", "MORE", nil, ModFlag.Projectile),
		},
	})

	-- Innocence's Ambition: "Projectiles from Supported Skills deal 20 to 30 added Fire Damage if they Pierce an
	-- Ignited enemy": counted when the Projectile has Pierced (Configuration tab) and the enemy is Ignited
	add("SupportFlamepiercePlayer", {
		["flamepierce_minimum_added_fire_damage_if_pierced_ignited_enemy"] = {
			mod("FireMin", "BASE", nil, ModFlag.Projectile, 0, { type = "StatThreshold", stat = "PiercedCount", threshold = 1 }, { type = "ActorCondition", actor = "enemy", var = "Ignited" }),
		},
		["flamepierce_maximum_added_fire_damage_if_pierced_ignited_enemy"] = {
			mod("FireMax", "BASE", nil, ModFlag.Projectile, 0, { type = "StatThreshold", stat = "PiercedCount", threshold = 1 }, { type = "ActorCondition", actor = "enemy", var = "Ignited" }),
		},
	})

	-- Sin's Lament: "Projectiles from Supported Skills deal 40 to 60 added Cold Damage after Forking"
	add("SupportFreezeforkPlayer", {
		["freezefork_minimum_added_cold_damage_if_forked_from_frozen_enemy"] = {
			mod("ColdMin", "BASE", nil, ModFlag.Projectile, 0, { type = "StatThreshold", stat = "ForkedCount", threshold = 1 }),
		},
		["freezefork_maximum_added_cold_damage_if_forked_from_frozen_enemy"] = {
			mod("ColdMax", "BASE", nil, ModFlag.Projectile, 0, { type = "StatThreshold", stat = "ForkedCount", threshold = 1 }),
		},
	})

	-- Long Fuse I, II, Planned Fuse: "Detonations from supported Skills deal 30% (35%, 40%) more Damage"
	add({ "SupportLongFusePlayer", "SupportLongFusePlayerTwo", "SupportPlannedFusePlayer" }, {
		["support_long_fuse_detonation_damage_+%_final"] = {
			mod("Damage", "MORE", nil),
		},
	})

	-- Meginord's Pride: "Supported Skills deal 20% more Damage". Its Glory and Sundered Armour aren't calculated.
	add("SupportMeginordsPridePlayer", {
		["support_meginord_damage_+%_final"] = {
			mod("Damage", "MORE", nil),
		},
	})

	-- Multitrap: "Supported Skills throw an additional Trap", "Supported Skills deal 30% less Damage"
	add("SupportMultiTrapPlayer", {
		["base_number_of_additional_traps_to_attempt_to_throw"] = {
			mod("TrapThrowCount", "BASE", nil),
		},
		["support_clustertrap_damage_+%_final"] = {
			mod("Damage", "MORE", nil),
		},
	})

	-- Chain Reaction: "Supported Skills deal 25% less Trap Damage", "Supported Skills deal 10% more Damage for each
	-- previous Trap Triggered when leaving Stealth" (number of Traps on the Configuration tab)
	add("SupportChainReactionPlayer", {
		["support_chain_reaction_damage_+%_final"] = {
			mod("Damage", "MORE", nil),
		},
		["support_chain_reaction_damage_+%_final_per_trap_in_stealth_trigger_sequence"] = {
			mod("Damage", "MORE", nil, 0, 0, { type = "Multiplier", var = "TrapsTriggeredInSequence" }),
		},
	})

	-- Searing Flame III: "Supported Skills deal 40% less Damage with Hits", "150% more Magnitude of Ignite inflicted
	-- with Supported Skills", as Searing Flame I and II have them
	add("SupportDeadlyIgnitesPlayerThree", {
		["support_stronger_ignites_hit_damage_+%_final"] = {
			mod("Damage", "MORE", nil, ModFlag.Hit),
		},
		["support_stronger_ignites_ignite_effect_+%_final"] = {
			mod("AilmentMagnitude", "MORE", nil, 0, KeywordFlag.Ignite),
		},
	})

	-- Swift Affliction I, II: "30% more Magnitude of Damaging Ailments inflicted with Supported Skills"
	add({ "SupportSwiftAfflictionPlayer", "SupportSwiftAfflictionPlayerTwo" }, {
		["support_swift_affliction_damaging_ailment_effect_+%_final"] = {
			mod("AilmentMagnitude", "MORE", nil, 0, bit.bor(KeywordFlag.Bleed, KeywordFlag.Poison, KeywordFlag.Ignite)),
		},
	})

	-- Frostfire: "25% more Magnitude of Ignite inflicted on enemies with Supported Skills per Freeze consumption",
	-- counted once, against a Frozen enemy (the other stat, 25% more against Frozen enemies, keeps the export's map)
	add("SupportFrostfirePlayer", {
		["support_frostfire_ignite_effect_+%_final_per_freeze_consumption"] = {
			mod("AilmentMagnitude", "MORE", nil, 0, KeywordFlag.Ignite, { type = "ActorCondition", actor = "enemy", var = "Frozen" }),
		},
	})

	-- Rising Tempest: "Supported Skills deal 12% more Elemental Damage for each Elemental Type of Skills used in the
	-- past 8 seconds" (0.x: Recently)
	add("SupportTempestuousTempoPlayer", {
		["support_elemental_damage_+%_final_per_different_elemental_skill_used_in_the_past_8_seconds"] = {
			mod("ElementalDamage", "MORE", nil, 0, 0, { type = "Multiplier", var = "DifferentElementalSkillUsedRecently" }),
		},
	})

	-- Retaliate I, II: "Supported Skills deal 35% (40%) more Attack Damage while you have Stun Buildup" (0.x: scaled
	-- with the Stun bar). Whether you have Stun buildup is on the Configuration tab.
	add({ "SupportRetaliatePlayer", "SupportRetaliatePlayerTwo" }, {
		["support_max_attack_damage_+%_final_if_current_poise_is_nonzero"] = {
			mod("Damage", "MORE", nil, ModFlag.Attack, 0, { type = "Condition", var = "HaveStunBuildup" }),
		},
	})

	-- Overchannel: "Gain Overchannel after Channelling Supported Skills for 1.5 seconds", "Overchannel grants Skills
	-- 15% more damage": counted for the Channelling skill once it has channelled 1.5 seconds (Configuration tab).
	-- The Empowered skill used after it isn't calculated.
	add("SupportOverchannelPlayer", {
		["support_overflowing_channel_damage_+%_final"] = {
			mod("Damage", "MORE", nil, 0, 0, { type = "Condition", var = "Channelling" }, { type = "MultiplierThreshold", var = "ChannellingTime", threshold = 1.5 }),
		},
	})

	-- Quench: "Supported Skills Gain 20% of Damage as Extra Cold Damage if a Frenzy Charge was Consumed": counted
	-- while you have a Frenzy Charge to consume
	add("SupportQuenchPlayer", {
		["support_buried_blade_%_damage_to_gain_as_cold_when_consuming_frenzy_charges_for_chilled_ground"] = {
			mod("DamageGainAsCold", "BASE", nil, 0, 0, { type = "MultiplierThreshold", var = "FrenzyCharge", threshold = 1 }),
		},
	})

	-- Sandstorm: "Sand Disks created by Supported Skills Gain 30% of damage as extra Lightning damage" (Physical
	-- damage, as the stat's name says)
	add("SupportSandstormPlayer", {
		["sand_disk_non_skill_physical_damage_%_to_gain_as_lightning"] = {
			mod("PhysicalDamageGainAsLightning", "BASE", nil),
		},
	})

	-- Ahuana's Aid: "Supported Skills deal 50% less Damage", "Supported Strikes are Ancestrally Boosted": every use,
	-- as PoB maps the Final Strike that is always boosted
	add("SupportAncestralCallPlayerThree", {
		["support_ancestral_call_damage_+%_final"] = {
			mod("Damage", "MORE", nil),
		},
		["strikes_are_ancestrally_boosted"] = {
			flag("Condition:AncestrallyBoosted"),
			flag("MaxBoostedUptimeRatio"),
		},
	})

	-- Galvanising Blades I, II: "You and Allies deal 3% (4%) more Melee damage with Melee Weapons per Supported Buried
	-- Blade within 20 metres, up to a maximum of 5 Blades" (number of Blades on the Configuration tab)
	add({ "SupportGalvanisingBladesPlayer", "SupportGalvanisingBladesPlayerTwo" }, {
		["support_buried_blade_fountain_melee_weapon_damage_+%_final"] = {
			mod("Damage", "MORE", nil, bit.bor(ModFlag.Melee, ModFlag.Weapon), 0, { type = "Multiplier", var = "BuriedBladesInPresence", limit = 5 }, buff("Galvanising Blades")),
		},
	})

	-- Sharpened Blades: "Gain Honed Edge for 8 seconds when a Supported Skill Dismembers a target", "Honed Edge grants
	-- 10% of damage Gained as Physical damage", "Maximum 3 Honed Edge" (stacks on the Configuration tab)
	add("SupportSharpenedBladesPlayer", {
		["sharpened_blades_gain_%_of_damage_as_physical_on_slicing"] = {
			mod("DamageGainAsPhysical", "BASE", nil, 0, 0, { type = "Multiplier", var = "HonedEdgeStack", limitVar = "HonedEdgeMaxStacks" }, buff("Honed Edge")),
		},
		["sharpened_blades_max_stacks"] = {
			mod("Multiplier:HonedEdgeMaxStacks", "BASE", nil, 0, 0, buff("Honed Edge")),
		},
	})

	-- Font of Anger: "Allies in Anger Fonts Gain 15% of Damage as extra Fire Damage with Attacks": a Buff while the
	-- Totem skill is in use
	add("SupportFontofAngerPlayer", {
		["allies_in_font_of_anger_radius_non_skill_base_all_damage_%_to_gain_as_fire_with_attacks"] = {
			mod("DamageGainAsFire", "BASE", nil, ModFlag.Attack, 0, buff("Font of Anger")),
		},
	})

	-- Premeditation: "Skills Empowered by Supported Skills deal 15% more Damage"
	add("SupportEmpoweredDamagePlayer", {
		["support_empowered_damage_+%_final"] = {
			mod("Damage", "MORE", nil, 0, 0, { type = "Condition", var = "Empowered" }, buff("Premeditation")),
		},
	})

	-- Volt: "Supported Skills gain 1% of Damage as extra Lightning Damage per Voltaic Charge consumed", "Supported
	-- Skills Chain 1 time per 40 Voltaic Charge consumed", "Supported Skills have 40 maximum Voltaic Charge" (Voltaic
	-- Charge consumed on the Configuration tab). PoB 0.x didn't calculate it.
	add("SupportVoltPlayer", {
		["support_static_charge_%_damage_gained_as_lightning_per_10_charge"] = {
			mod("DamageGainAsLightning", "BASE", nil, 0, 0, { type = "Multiplier", var = "VoltaicCharge", limitVar = "VoltaicChargeMax" }),
			div = 10,
		},
		-- The 40 maximum Voltaic Charge allows one Chain
		["support_static_charge_X_chains_per_40_charge"] = {
			mod("ChainCountMax", "BASE", nil, 0, 0, { type = "Multiplier", var = "VoltaicCharge", div = 40, limit = 1 }),
		},
		["support_static_charge_maximum_charge"] = {
			mod("Multiplier:VoltaicChargeMax", "BASE", nil),
		},
	})

	-- Ratha's Assault: "Supported Skills load 3 additional bolts", as PoB maps Streamlined Rounds. Its reload on Dodge
	-- Roll isn't calculated: PoB still counts a normal reload.
	add("SupportCombatReloadPlayer", {
		["support_double_barrel_number_of_crossbow_bolts_+"] = {
			mod("CrossbowBoltCount", "BASE", nil),
		},
	})

	-- Unstable Ground: "Enemies in Jagged Ground created by Supported Skills take 20% increased Damage" (enemy on Jagged
	-- Ground on the Configuration tab)
	add("SupportJaggedGroundThreePlayer", {
		["jagged_ground_enemy_damage_taken_+%"] = {
			mod("DamageTaken", "INC", nil, 0, 0, { type = "Condition", var = "OnJaggedGround" }, debuff("Unstable Ground")),
		},
	})

	-- Rakiata's Flow: "Hits with Supported Skills treat Enemy Monster Elemental Resistance values as inverted if
	-- Empowered" (0.x: always)
	add("SupportRakiatasFlowPlayer", {
		["empowered_skills_treat_enemy_resistances_as_negated_on_elemental_damage_hit_%_chance"] = {
			mod("HitsInvertEleResChance", "CHANCE", nil, 0, 0, { type = "Condition", var = "Empowered" }),
			div = 100,
		},
	})

	---------------------------------------------------------------------------------------------------------------
	-- Buffs from what the supported skill does
	---------------------------------------------------------------------------------------------------------------

	-- Innervate: "Gain 25% of Damage as Lightning Damage for 5 seconds on Shocking or Electrocuting targets with
	-- Supported Skills" (0.x: on killing a Shocked enemy), "Supported Skills have 50% less chance to Shock"
	add("SupportInnervatePlayer", {
		["support_innervate_buff_grant_%_added_lightning_attack_damage"] = {
			mod("DamageGainAsLightning", "BASE", nil, 0, 0, { type = "Condition", var = "ShockedEnemyRecently" }, buff("Innervate")),
		},
		["support_innervate_chance_to_shock_+%_final"] = {
			mod("EnemyShockChance", "MORE", nil),
		},
	})

	-- Thrill of the Kill I, II: "Thrill of the Kill Buff grants 25% of Damage Gained as extra Lightning Damage",
	-- gained "on Culling a Shocked or Electrocuted target with Supported Skills"; II: "Thrill of the Kill Buff grants
	-- 40% increased Shock chance"
	add({ "SupportThrillOfTheKillPlayer", "SupportThrillOfTheKillPlayerTwo" }, {
		["support_thrill_of_the_kill_buff_grant_%_added_lightning_damage"] = {
			mod("DamageGainAsLightning", "BASE", nil, 0, 0, { type = "Condition", var = "CulledShockedEnemyRecently" }, buff("Thrill of the Kill")),
		},
	})
	add("SupportThrillOfTheKillPlayerTwo", {
		["support_thrill_of_the_kill_buff_shock_chance_+%"] = {
			mod("EnemyShockChance", "INC", nil, 0, 0, { type = "Condition", var = "CulledShockedEnemyRecently" }, buff("Thrill of the Kill")),
		},
	})

	-- Practical Magic, Practical Magic II: "Gain 15% (40%) more Spell damage for 8 seconds on Heavy Stunning an enemy
	-- with Supported Skills" (0.x: increased)
	add({ "SupportPracticalMagicPlayer", "SupportPracticalMagicPlayerTwo" }, {
		["support_stunning_magic_grant_spell_damage_+%_final_buff_on_heavy_stunning"] = {
			mod("Damage", "MORE", nil, ModFlag.Spell, 0, { type = "Condition", var = "HeavyStunnedEnemyRecently" }, buff("Practical Magic")),
		},
	})

	-- Overpowering Fury: "Gain 25% of Damage as Physical Damage for 5 seconds on Heavy Stunning an enemy with
	-- Supported Skills", "Supported Skills have 50% less Stun buildup"
	add("SupportOverpoweringFuryPlayer", {
		["support_fury_buff_grant_%_added_physical_damage"] = {
			mod("DamageGainAsPhysical", "BASE", nil, 0, 0, { type = "Condition", var = "HeavyStunnedEnemyRecently" }, buff("Overpowering Fury")),
		},
		["support_fury_hit_damage_stun_multiplier_+%_final"] = {
			mod("EnemyHeavyStunBuildup", "MORE", nil),
		},
	})

	-- Combustion: "Adds 3 to 5 Fire damage to Attacks for 8 seconds on Killing Enemies Ignited by Supported Skills"
	add("SupportCombustionPlayer", {
		["support_fiery_demise_buff_grant_minimum_added_fire_damage"] = {
			mod("FireMin", "BASE", nil, ModFlag.Attack, 0, { type = "Condition", var = "KilledIgnitedEnemyRecently" }, buff("Combustion")),
		},
		["support_fiery_demise_buff_grant_maximum_added_fire_damage"] = {
			mod("FireMax", "BASE", nil, ModFlag.Attack, 0, { type = "Condition", var = "KilledIgnitedEnemyRecently" }, buff("Combustion")),
		},
	})

	-- Mysticism I, II: "You have Mysticism while on full Energy Shield while a Supported Skill is active". Mysticism
	-- is "15% more Spell Damage" (poe2db.tw); the value is set from Mysticism II's "35% increased effect of
	-- Mysticism" below, in the skills function.
	add({ "SupportMysticismPlayer", "SupportMysticismPlayerTwo" }, {
		["you_have_mysticism_while_on_full_energy_shield"] = {
			mod("Damage", "MORE", nil, ModFlag.Spell, 0, { type = "Condition", var = "FullEnergyShield" }, buff("Mysticism")),
			value = 15,
		},
	})

	---------------------------------------------------------------------------------------------------------------
	-- Speed, area, duration, criticals, ailments
	---------------------------------------------------------------------------------------------------------------

	-- Crescendo II: "Attacks with Supported Skills that are not Final Strikes have 25% increased Attack Speed"
	-- (0.x: more)
	add("SupportCrescendoPlayerTwo", {
		["support_crescendo_non_final_strike_attack_speed_+%"] = {
			mod("Speed", "INC", nil, ModFlag.Attack, 0, { type = "Condition", var = "FinalStrike", neg = true }),
		},
	})

	-- Hyrri's Draw: "Supported Skills have 20% less Skill Speed", "Supported Skills have 20% less Projectile speed"
	add("SupportHyrrisDrawPlayer", {
		["support_scattershot_skill_speed_+%_final"] = {
			mod("Speed", "MORE", nil),
		},
		["support_multiple_arrows_projectile_speed_+%_final"] = {
			mod("ProjectileSpeed", "MORE", nil),
		},
	})

	-- Shifting Rapid Casting: "Supported Skills have 10% increased Cast Speed for each different Spell you've Cast in
	-- the last eight seconds", as PoB maps the 0.x stat
	add("SupportRapidCastingPlayerThree", {
		["support_cast_speed_+%_per_num_unique_spells_cast_in_last_8_seconds"] = {
			mod("Speed", "INC", nil, ModFlag.Cast, 0, { type = "Multiplier", var = "NonInstantSpellCastRecently" }),
		},
	})

	-- Prolonged Duration III: "Supported Skills have 60% more Skill Effect Duration"
	add("ProlongedDurationSupportPlayerThree", {
		["support_more_duration_skill_effect_duration_+%_final"] = {
			mod("Duration", "MORE", nil),
		},
	})

	-- Potential: "Supported Skills will consume a Power Charge on use if possible", "Supported Skills have 40% more
	-- chance to Critically Hit when consuming Power Charges": counted while you have a Power Charge
	add("SupportPotentialPlayer", {
		["skill_consume_power_charge_to_gain_critical_strike_chance_+%_final"] = {
			mod("CritChance", "MORE", nil, 0, 0, { type = "MultiplierThreshold", var = "PowerCharge", threshold = 1 }),
		},
	})

	-- Pin II: "Hits against Enemies Pinned by Supported Skills have 30% increased Critical Hit Chance" (0.x: against
	-- Immobilised enemies)
	add("SupportPinPlayerTwo", {
		["pinned_enemies_have_enemy_critical_strike_chance_+%_against_self"] = {
			mod("SelfCritChance", "INC", nil, 0, 0, { type = "Condition", var = "Pinned" }, debuff("Pin II")),
		},
	})

	-- Sitting Duck: "Enemies Pinned by Supported Skills take 20% increased Physical damage while Pinned"
	add("SupportSittingDuckPlayer", {
		["pinned_enemies_have_physical_damage_taken_+%"] = {
			mod("PhysicalDamageTaken", "INC", nil, 0, 0, { type = "Condition", var = "Pinned" }, debuff("Sitting Duck")),
		},
	})

	-- Open Wound I, II: "Targets take 15% increased Physical Damage while they are Bleeding from Supported Skills"
	add({ "SupportOpenWoundPlayer", "SupportOpenWoundPlayerTwo" }, {
		["support_physical_damage_taken_while_bleeding_+%"] = {
			mod("PhysicalDamageTaken", "INC", nil, 0, 0, { type = "Condition", var = "Bleeding" }, debuff("Open Wound")),
		},
	})

	-- Prolonged Electrocution: "Targets Electrocuted by Supported Skills gain 1 Jolt each second, up to a maximum of
	-- 6": each Jolt makes the target take 5% increased Lightning Damage (Jolts on the Configuration tab). PoB doesn't
	-- calculate Electrocution's duration, so "25% more Electrocution Duration" changes nothing.
	add("SupportProlongedElectrocutionPlayer", {
		["jolt_lightning_damage_taken_+%_per_stack"] = {
			mod("LightningDamageTaken", "INC", nil, 0, 0, { type = "Multiplier", var = "JoltStack", limit = 6 }, debuff("Jolt")),
		},
	})

	-- Cold Exposure: "Supported Skills inflict Exposure for 8 seconds on inflicting Freeze" (0.x: on Critical Hits
	-- with Cold damage), as PoB maps the other Exposure supports
	add("SupportColdExposurePlayer", {
		["support_apply_exposure_for_X_ms_on_freeze"] = {
			mod("ExposureDuration", "BASE", nil, 0, 0, { type = "ActorCondition", actor = "enemy", var = "Frozen" }),
			flag("InflictExposure", { type = "ActorCondition", actor = "enemy", var = "Frozen" }),
		},
	})

	-- Rime: "30% less effect of Chill inflicted by Supported Skills"
	add("SupportRimePlayer", {
		["support_winterblast_chill_effect_+%_final"] = {
			mod("EnemyChillMagnitude", "MORE", nil),
		},
	})

	-- Dazzle: "Dazed Enemies cannot Evade Hits from Supported Skills"
	add("SupportDazzlePlayer", {
		["consume_enemy_daze_to_always_hit"] = {
			flag("CannotBeEvaded", { type = "ActorCondition", actor = "enemy", var = "Dazed" }),
		},
	})

	-- Culling Strike I, II: "Supported Skills have Culling Strike against Rare or Unique Enemies" (the stat's 0.x name
	-- had a support_ prefix)
	add({ "SupportCullingStrikePlayer", "SupportCullingStrikePlayerTwo" }, {
		["culling_strike_vs_rare_or_unique_enemy"] = {
			mod("CanCull", "FLAG", nil, 0, 0, { type = "ActorCondition", actor = "enemy", var = "RareOrUnique" }),
		},
	})

	---------------------------------------------------------------------------------------------------------------
	-- Minions
	---------------------------------------------------------------------------------------------------------------

	-- Muster: "Supported Undead Minions deal 7% more damage for each different type of Reviving Undead Minion you have
	-- summoned", as PoB maps the 0.x stat
	add("SupportMusterPlayer", {
		["support_undead_minion_damage_+%_final_per_different_persistent_undead_minion"] = {
			minion("Damage", "MORE", nil, 0, 0, { type = "Multiplier", actor = "parent", var = "PersistentMinionTypes" }),
		},
	})

	-- Crazed Minions: "Supported Minions deal 40% more Damage if they have Revived Recently"; From the Icy Brink:
	-- "Supported Minions Gain 40% of Damage as Extra Cold Damage if they have Revived Recently", "cause 200% more
	-- Freeze Buildup", "Convert 100% of Physical Damage to Cold Damage" (Revived Recently on the Configuration tab)
	add("SupportCrazedMinionsPlayer", {
		["support_crazed_minions_minion_damage_+%_final_if_revived_recently"] = {
			minion("Damage", "MORE", nil, 0, 0, { type = "Condition", var = "RevivedRecently" }),
		},
	})
	add("SupportCrazedMinionsTwoPlayer", {
		["support_crazed_minions_non_skill_base_all_damage_%_to_gain_as_cold_if_revived_recently"] = {
			minion("DamageGainAsCold", "BASE", nil, 0, 0, { type = "Condition", var = "RevivedRecently" }),
		},
		["support_crazed_minions_minion_hit_damage_freeze_multiplier_+%_final_if_revived_recently"] = {
			minion("EnemyFreezeBuildup", "MORE", nil, 0, 0, { type = "Condition", var = "RevivedRecently" }),
		},
		["support_crazed_minions_minion_non_skill_base_physical_damage_%_to_convert_to_cold_if_revived_recently"] = {
			minion("PhysicalDamageConvertToCold", "BASE", nil, 0, 0, { type = "Condition", var = "RevivedRecently" }),
		},
	})

	return maps
end

-- Whether a stat set has the stat, as a constant or a per-level stat
local function setHasStat(set, stat)
	for _, constant in ipairs(set.constantStats or { }) do
		if constant[1] == stat then
			return true, constant[2]
		end
	end
	for _, name in ipairs(set.stats or { }) do
		if name == stat then
			return true
		end
	end
	return false
end

return {
	statMaps = statMaps,
	setHasStat = setHasStat,
	skills = function(skills, mod, flag, skill)
		for id, maps in pairs(statMaps(mod, flag, skill)) do
			local grantedEffect = skills[id]
			if grantedEffect then
				for _, set in ipairs(grantedEffect.statSets or { }) do
					for stat, map in pairs(maps) do
						if setHasStat(set, stat) then
							set.statMap = set.statMap or { }
							set.statMap[stat] = copyTable(map)
						end
					end
				end
			end
		end

		-- Mysticism II: "35% increased effect of Mysticism while a Supported Skill is active"
		local mysticism = skills["SupportMysticismPlayerTwo"]
		for _, set in ipairs(mysticism and mysticism.statSets or { }) do
			local has, effect = setHasStat(set, "skill_mysticism_effect_+%")
			local map = set.statMap and set.statMap["you_have_mysticism_while_on_full_energy_shield"]
			if has and effect and map then
				map.value = map.value * (1 + effect / 100)
			end
		end
	end,
}
