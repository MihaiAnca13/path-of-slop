-- Path of Slop #65: 1.0's new and changed support gems change the numbers as their text says.
-- src/Ext/Fixes/Skills1_0/Supports.lua maps the stats 1.0 added or renamed; spec/System/TestSlopData1_0_spec.lua already
-- puts every 1.0 gem in a build and calculates it.
describe("1.0 supports", function()
	local supports = LoadModule("Ext/Fixes/Skills1_0/Supports")

	-- Weapons the skills below can use, with enough damage that rounding doesn't hide a change
	local DAGGER = "Glass Shank\nAdds 100 to 200 Physical Damage"
	local BOW = "Crude Bow\nAdds 100 to 200 Physical Damage"
	local STAFF = "Wrapped Quarterstaff\nAdds 100 to 200 Physical Damage"
	local MACE = "Wooden Club\nAdds 100 to 200 Physical Damage"
	local CROSSBOW = "Makeshift Crossbow\nAdds 100 to 200 Physical Damage"

	-- Calculates a build with the weapon, the socket groups (the first is the main one) and the Configuration tab's
	-- options. The enemy has no armour and no resistances: armour takes less of a bigger hit, and a resistance makes
	-- damage gained as another type count for less, which would hide the change the support's text gives.
	local function calc(weapon, groups, config)
		newBuild()
		if weapon then
			build.itemsTab:CreateDisplayItemFromRaw("Rarity: Rare\nSpec Weapon\n" .. weapon)
			build.itemsTab:AddDisplayItem()
		end
		for _, group in ipairs(groups) do
			build.skillsTab:PasteSocketGroup(group)
		end
		build.mainSocketGroup = 1
		for var, value in pairs(config or { }) do
			build.configTab.input[var] = value
		end
		build.configTab.input.enemyArmour = 0
		for _, resist in ipairs({ "enemyFireResist", "enemyColdResist", "enemyLightningResist", "enemyChaosResist" }) do
			build.configTab.input[resist] = 0
		end
		build.configTab:BuildModList()
		build.buildFlag = true
		runCallback("OnFrame")
		assert.is_nil(launch.promptMsg)
		return build.calcsTab.mainOutput, build.calcsTab.mainEnv
	end

	local function value(output, key)
		local v = output[key] or (output.MainHand and output.MainHand[key])
		assert.is_not_nil(v, key)
		return v
	end

	local function hasEffect(env, id)
		for _, effect in ipairs(env.player.mainSkill.effectList) do
			if effect.grantedEffect.id == id then
				return true
			end
		end
		return false
	end

	-- How much the support changes the output: the skill's group with the support over the group without it, or
	-- minus it for a case that gives the number the support adds
	local function ratio(case)
		local skill = case.skill .. " 20/0  1\n"
		local support = case.support .. " 1/0  1\n"
		local without, with
		if case.buff then
			-- The support goes on a buff skill in a second group; the main group is the skill alone
			without = { skill, case.buff .. " 20/0  1\n" }
			with = { skill, case.buff .. " 20/0  1\n" .. support }
		else
			without = { skill }
			with = { skill .. support }
		end
		local base = value(calc(case.weapon, without, case.config), case.output)
		local output, env = calc(case.weapon, with, case.config)
		if not case.buff then
			assert.is_true(hasEffect(env, case.id), case.support .. " isn't on " .. case.skill)
		end
		if case.add then
			return value(output, case.output) - base
		end
		return value(output, case.output) / base
	end

	it("maps only stats its supports still have", function()
		local function stub()
			return { }
		end
		local count = 0
		for id, maps in pairs(supports.statMaps(stub, stub, stub)) do
			local grantedEffect = data.skills[id]
			assert.is_not_nil(grantedEffect, id)
			for stat in pairs(maps) do
				local found = false
				for _, set in ipairs(grantedEffect.statSets) do
					if supports.setHasStat(set, stat) then
						found = true
						assert.is_not_nil(rawget(set.statMap, stat), id .. ": " .. stat .. " has no map")
					end
				end
				assert.is_true(found, id .. " has no stat " .. stat)
				count = count + 1
			end
		end
		assert.is_true(count > 50)
	end)

	-- Each case: the skill, the support (with its granted effect id), what to read, and the change the support's
	-- text gives. Without the condition a support asks for, it changes nothing.
	local cases = {
		-- The owner's test build (#59): Assassin, poison, two daggers
		{ skill = "Viper Strike", weapon = DAGGER, support = "Brutality II", id = "SupportBrutalityPlayerTwo", output = "AverageHit", expect = 1.3 },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Concentrated Area", id = "SupportConcentratedAreaPlayer", output = "AverageHit", expect = 1.3 },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Deadly Poison II", id = "SupportDeadlyPoisonPlayerTwo", output = "AverageHit", expect = 0.7 },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Deadly Poison II", id = "SupportDeadlyPoisonPlayerTwo", output = "PoisonMagnitudeEffect", expect = 2 },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Escalating Poison", id = "SupportEscalatingPoisonPlayer", output = "PoisonDuration", expect = 0.8 },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Magnified Area I", id = "SupportMagnifiedAreaPlayer", output = "AreaOfEffectMod", expect = 1.35 },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Innervate", id = "SupportInnervatePlayer", output = "AverageHit", expect = 1, },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Innervate", id = "SupportInnervatePlayer", output = "AverageHit", expect = 1.25, config = { conditionShockedEnemyRecently = true } },
		{ skill = "Ethereal Knives", weapon = DAGGER, support = "Retreat I", id = "SupportRetreatPlayer", output = "AverageHit", expect = 1.2, config = { conditionHitMeleeRecently = true } },
		{ skill = "Ethereal Knives", weapon = DAGGER, support = "Deliberation", id = "SupportDeliberationPlayer", output = "AverageHit", expect = 1.2 },
		{ skill = "Shroud", weapon = DAGGER, support = "Conceal", id = "SupportConcealPlayer", output = "AverageHit", expect = 1 },
		{ skill = "Shroud", weapon = DAGGER, support = "Second Wind I", id = "SupportSecondWindPlayer", output = "AverageHit", expect = 1 },

		-- Damage
		{ skill = "Spark", support = "Retreat III", id = "SupportRetreatPlayerThree", output = "AverageHit", expect = 1 },
		{ skill = "Spark", support = "Retreat III", id = "SupportRetreatPlayerThree", output = "AverageHit", expect = 1.35, config = { conditionHitMeleeRecently = true } },
		{ skill = "Spark", support = "Chain I", id = "SupportChainPlayer", output = "AverageHit", expect = 1 },
		{ skill = "Spark", support = "Chain I", id = "SupportChainPlayer", output = "AverageHit", expect = 0.7, config = { skillChainCount = 1 } },
		{ skill = "Spark", support = "Heavy Projectiles II", id = "SupportProjectileDecelerationPlayerTwo", output = "AverageHit", expect = 1.15 },
		{ skill = "Spark", support = "Prolonged Electrocution", id = "SupportProlongedElectrocutionPlayer", output = "AverageHit", expect = 1.3, config = { multiplierEnemyJolt = 10 } },
		{ skill = "Spark", support = "Practical Magic", id = "SupportPracticalMagicPlayer", output = "AverageHit", expect = 1.15, config = { conditionHeavyStunnedEnemyRecently = true } },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Charge Inhibitor", id = "SupportChargeInhibitionPlayer", output = "AverageHit", expect = 1 },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Charge Inhibitor", id = "SupportChargeInhibitionPlayer", output = "AverageHit", expect = 1.15, config = { usePowerCharges = true } },
		{ skill = "Fireball", support = "Cold Inhibitor", id = "SupportColdInhibitionPlayer", output = "AverageHit", expect = 1.15, config = { conditionHaveColdInfusion = true } },
		{ skill = "Fireball", support = "Fire Inhibitor", id = "SupportFireInhibitionPlayer", output = "AverageHit", expect = 1, config = { conditionHaveFireInfusion = true } },
		{ skill = "Fireball", support = "Infusion Inhibitor", id = "SupportInfusionInhibitionPlayer", output = "AverageHit", expect = 1.15, config = { conditionHaveLightningInfusion = true } },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Excoriate", id = "SupportExcoriatePlayer", output = "AverageHit", expect = 1.1, config = { conditionEnemyShocked = true } },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Combo Finisher I", id = "SupportComboFinisherPlayer", output = "AverageHit", expect = 1.4 },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Meginord's Pride", id = "SupportMeginordsPridePlayer", output = "AverageHit", expect = 1.2 },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Retaliate I", id = "SupportRetaliatePlayer", output = "AverageHit", expect = 1.35, config = { conditionHaveStunBuildup = true } },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Ahuana's Aid", id = "SupportAncestralCallPlayerThree", output = "AverageHit", expect = 0.5 },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Overpowering Fury", id = "SupportOverpoweringFuryPlayer", output = "AverageHit", expect = 1.25, config = { conditionHeavyStunnedEnemyRecently = true } },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Sharpened Blades", id = "SupportSharpenedBladesPlayer", output = "AverageHit", expect = 1.3, config = { multiplierHonedEdge = 5 } },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Sitting Duck", id = "SupportSittingDuckPlayer", output = "AverageHit", expect = 1.2, config = { conditionEnemyPinned = true } },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Open Wound", id = "SupportOpenWoundPlayer", output = "AverageHit", expect = 1.15, config = { conditionEnemyBleeding = true } },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Thrill of the Kill I", id = "SupportThrillOfTheKillPlayer", output = "AverageHit", expect = 1.25, config = { conditionCulledShockedEnemyRecently = true } },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Elemental Confluence", id = "SupportElementalArmamentPlayerThree", output = "AverageHit", expect = 1.1025, config = { conditionEnemyShocked = true, conditionEnemyIgnited = true } },
		{ skill = "Ethereal Knives", weapon = DAGGER, support = "Volt", id = "SupportVoltPlayer", output = "AverageHit", expect = 1 },
		{ skill = "Ethereal Knives", weapon = DAGGER, support = "Volt", id = "SupportVoltPlayer", output = "AverageHit", expect = 1.4, config = { multiplierVoltaicCharge = 100 } },
		{ skill = "Ethereal Knives", weapon = DAGGER, support = "Volt", id = "SupportVoltPlayer", output = "ChainMax", add = 1, config = { multiplierVoltaicCharge = 100 } },
		{ skill = "Rolling Slam", weapon = MACE, support = "Unstable Ground", id = "SupportJaggedGroundThreePlayer", output = "AverageHit", expect = 1.2, config = { conditionEnemyOnJaggedGround = true } },
		{ skill = "Armour Piercing Rounds", weapon = CROSSBOW, support = "Ratha's Assault", id = "SupportCombatReloadPlayer", output = "BoltCount", add = 3 },
		{ skill = "Spark", buff = "Archmage", support = "Mysticism I", output = "AverageHit", expect = 1.15, config = { conditionFullEnergyShield = true } },
		{ skill = "Spark", buff = "Archmage", support = "Mysticism II", output = "AverageHit", expect = 1.2025, config = { conditionFullEnergyShield = true } },

		-- Ailments, criticals, speed
		{ skill = "Fireball", support = "Searing Flame III", id = "SupportDeadlyIgnitesPlayerThree", output = "AverageHit", expect = 0.6 },
		{ skill = "Fireball", support = "Searing Flame III", id = "SupportDeadlyIgnitesPlayerThree", output = "IgniteMagnitudeEffect", expect = 2.5 },
		{ skill = "Fireball", support = "Swift Affliction I", id = "SupportSwiftAfflictionPlayer", output = "IgniteMagnitudeEffect", expect = 1.3 },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Potential", id = "SupportPotentialPlayer", output = "CritChance", expect = 1.4, config = { usePowerCharges = true } },
		{ skill = "Viper Strike", weapon = DAGGER, support = "Pin II", id = "SupportPinPlayerTwo", output = "CritChance", expect = 1.3, config = { conditionEnemyPinned = true } },
		{ skill = "Ice Strike", weapon = STAFF, support = "Crescendo II", id = "SupportCrescendoPlayerTwo", output = "Speed", expect = 1.25 },
		{ skill = "Lightning Arrow", weapon = BOW, support = "Hyrri's Draw", id = "SupportHyrrisDrawPlayer", output = "Speed", expect = 0.8 },
	}
	for _, case in ipairs(cases) do
		local conditions = { }
		for var in pairs(case.config or { }) do
			table.insert(conditions, var)
		end
		local change = case.add and ("+" .. case.add) or ("x" .. case.expect)
		local name = ("%s on %s: %s %s%s"):format(case.support, case.buff or case.skill, case.output, change,
			#conditions > 0 and " with " .. table.concat(conditions, ", ") or "")
		it(name, function()
			local actual = ratio(case)
			local expect = case.add or case.expect
			assert.is_true(math.abs(actual - expect) <= 0.005, ("%.4f, not %s"):format(actual, expect))
		end)
	end
end)
