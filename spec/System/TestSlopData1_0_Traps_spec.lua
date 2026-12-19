-- Path of Slop #60: 1.0's trap skills, the trap weapons they need, and how often traps are thrown.
--
-- A trap's hit is the gem's "Attack Damage" times the trap weapon's base damage. The gem numbers are poe2db.tw's 1.0.0
-- pages at gem level 20 (checked on 11 December 2026): Shrapnel Trap 127%, cooldown 3 s (4 uses); Concussive Trap
-- Shockwave 254%, Icy Blast 1217%, cooldown 6 s (3 uses), 57 mana; Null Trap 453%, all converted to Chaos, cooldown
-- 5 s, 53 mana. The weapon is a Basket Trap: 6-9 Physical Damage, 1.80 attacks per second, 10% critical hit chance
-- (poe2db.tw, "Basket Trap"). PoB rounds each hit's lowest and highest damage to whole numbers.
describe("1.0 traps", function()
	-- Equips a normal item of the base, with the base's implicit modifiers
	local function equip(baseName)
		local base = data.getItemBase(baseName)
		local raw = "New Item\n" .. baseName
		if base.implicit then
			raw = raw .. "\nImplicits: " .. #base.implicitLines .. "\n" .. base.implicit
		end
		build.itemsTab:CreateDisplayItemFromRaw(raw)
		build.itemsTab:AddDisplayItem()
		runCallback("OnFrame")
	end

	-- PoB keeps a skill's flags with its stat set
	local function flags(mainSkill)
		return mainSkill.activeEffect.statSet.skillFlags
	end

	-- Adds a socket group from PoB's own text, makes it the main one, and calculates. statSet picks the triggered
	-- skill's stat set (the trap's part: Shockwave, Icy Blast, ...).
	local function useGem(text, statSet)
		build.skillsTab:PasteSocketGroup(text)
		build.mainSocketGroup = #build.skillsTab.socketGroupList
		build.buildFlag = true
		runCallback("OnFrame")
		if statSet then
			local group = build.skillsTab.socketGroupList[build.mainSocketGroup]
			local skillId = build.calcsTab.mainEnv.player.mainSkill.activeEffect.grantedEffect.id
			group.gemList[1].statSet = { [skillId] = statSet }
			build.buildFlag = true
			runCallback("OnFrame")
		end
		return build.calcsTab.mainEnv.player.mainSkill, build.calcsTab.mainOutput
	end

	local function firstBase(itemType)
		local names = { }
		for _, base in pairs(data.itemBases) do
			if base.type == itemType and not base.hidden then
				table.insert(names, base.name)
			end
		end
		table.sort(names)
		return names[1]
	end

	before_each(function()
		newBuild()
		-- An enemy that takes each hit as it is (no boss resistances, armour or evasion), so the numbers are the skill's
		build.configTab.input.enemyIsBoss = "None"
		build.configTab.input.enemyArmour = 0
		build.configTab.input.enemyEvasion = 0
		build.configTab:BuildModList()
	end)

	it("has the trap weapons", function()
		local basket = data.getItemBase("Basket Trap")
		assert.are.equals("TrapTool", basket.type)
		assert.are.same({ 6, 9, 1.8, 10 }, { basket.weapon.PhysicalMin, basket.weapon.PhysicalMax, basket.weapon.AttackRateBase, basket.weapon.CritChanceBase })
		-- Brazier Trap: 22-37 base damage, 35% of it Fire, split as PoB's exporter splits it
		local brazier = data.getItemBase("Brazier Trap").weapon
		assert.are.same({ 14, 24, 7, 12 }, { brazier.PhysicalMin, brazier.PhysicalMax, brazier.FireMin, brazier.FireMax })
		assert.is_not_nil(data.getItemBase("Masterwork Trap"))
		assert.is_false(data.weaponTypeInfo["TrapTool"].oneHand)
	end)

	it("gives a trap weapon its own attack, Shrapnel Trap", function()
		equip("Basket Trap")
		build.buildFlag = true
		runCallback("OnFrame")
		local mainSkill = build.calcsTab.mainEnv.player.mainSkill
		assert.are.equals("ShrapnelTrapPlayer", mainSkill.activeEffect.grantedEffect.id)
		assert.is_nil(mainSkill.disableReason)
	end)

	it("calculates Shrapnel Trap, thrown at the lower of the attack rate and the cooldown", function()
		equip("Basket Trap")
		local mainSkill, output = useGem("Shrapnel Trap 20/0  1")
		assert.are.equals("ShrapnelTrapPlayer", mainSkill.activeEffect.grantedEffect.id)
		assert.is_nil(mainSkill.disableReason)
		assert.is_true(flags(mainSkill).trap)
		assert.is_true(flags(mainSkill).attack)
		-- Shrapnel Trap is now granted by the weapon at level 1: 6-9 x 35%.
		assert.are.equals(2, output.MainHand.PhysicalMin)
		assert.are.equals(3, output.MainHand.PhysicalMax)
		-- One trap every 3 seconds: the weapon throws 1.8 a second, the cooldown lets one through every 3
		assert.are.equals(3, output.Cooldown)
		assert.are.equals(4, output.StoredUses)
		assert.is_near(1 / 3, output.Speed, 0.0001)
		assert.is_near(1 / 3, output.TrapThrowingSpeed, 0.0001)
		assert.is_near(1 / 1.8, output.TrapThrowingTime, 0.0001)
		assert.is_near(output.AverageDamage / 3, output.TotalDPS, 0.0001)
		assert.are.equals(5, output.ActiveTrapLimit)
		assert.is_near(1.6, output.TrapTriggerRadiusMetre, 0.0001)
	end)

	it("calculates Concussive Trap's Shockwave and Icy Blast", function()
		equip("Basket Trap")
		local _, output = useGem("Concussive Trap 20/0  1")
		-- 6-9 x 254%: 15.24-22.86
		assert.are.equals(15, output.MainHand.PhysicalMin)
		assert.are.equals(23, output.MainHand.PhysicalMax)
		assert.are.equals(6, output.Cooldown)
		assert.are.equals(3, output.StoredUses)
		assert.is_near(1 / 6, output.Speed, 0.0001)
		assert.are.equals(57, output.ManaCost)

		_, output = useGem("Concussive Trap 20/0  1", 2)
		-- 6-9 x 1217%, converted to Cold: 73.02-109.53
		assert.are.equals(0, output.MainHand.PhysicalMin)
		assert.are.equals(73, output.MainHand.ColdMin)
		assert.are.equals(110, output.MainHand.ColdMax)
	end)

	it("calculates Null Trap", function()
		equip("Basket Trap")
		local mainSkill, output = useGem("Null Trap 20/0  1")
		assert.are.equals("NullTrapPlayer", mainSkill.activeEffect.grantedEffect.id)
		-- 6-9 x 453%, converted to Chaos: 27.18-40.77
		assert.are.equals(27, output.MainHand.ChaosMin)
		assert.are.equals(41, output.MainHand.ChaosMax)
		assert.are.equals(53, output.ManaCost)
		-- One use: PoB rounds a 5 second cooldown up to the server tick
		assert.is_true(output.Cooldown >= 5 and output.Cooldown < 5.05)
	end)

	it("calculates every trap's every part without an error", function()
		equip("Basket Trap")
		for _, name in ipairs({ "Shrapnel Trap", "Freezing Trap", "Concussive Trap", "Fire Trap", "Poison Trap", "Electrocution Trap", "Null Trap", "Cluster Trap" }) do
			local mainSkill = useGem(name .. " 20/0  1")
			local grantedEffect = mainSkill.activeEffect.grantedEffect
			assert.is_true(grantedEffect.skillTypes[SkillType.TriggeredByTrap], name)
			for statSet = 1, #grantedEffect.statSets do
				local skill, output = useGem(name .. " 20/0  1", statSet)
				assert.is_nil(launch.promptMsg, name .. " stat set " .. statSet)
				assert.is_nil(skill.disableReason, name .. " stat set " .. statSet)
				assert.is_true(flags(skill).trap, name .. " stat set " .. statSet)
				assert.is_true(output.CombinedDPS > 0, name .. " stat set " .. statSet .. " deals no damage")
			end
		end
	end)

	it("needs a trap weapon", function()
		local dagger = firstBase("Dagger")
		equip(dagger)
		local mainSkill = useGem("Null Trap 20/0  1")
		assert.is_not_nil(mainSkill.disableReason)
	end)

	it("reads the trap weapons' and the tree's trap modifiers", function()
		equip("Masterwork Trap")
		local _, output = useGem("Shrapnel Trap 20/0  1")
		-- "+1 to Trap Limit"
		assert.are.equals(6, output.ActiveTrapLimit)

		newBuild()
		equip("Clockwork Trap")
		_, output = useGem("Shrapnel Trap 20/0  1")
		-- "Skills which Throw Traps have +1 Cooldown Uses"
		assert.are.equals(5, output.StoredUses)

		newBuild()
		equip("Lead Trap")
		_, output = useGem("Shrapnel Trap 20/0  1")
		-- "Traps have 100% Surpassing Chance to Rearm"
		assert.are.equals(100, output.HazardRearmChance)

		newBuild()
		equip("Basket Trap")
		-- Infiltrator's "Expert Planning" (#66): a trap's skill has the throw's cooldown, so it gets the use too
		build.configTab.input.customMods = "Non-Instant Skills with Cooldowns have +1 Cooldown Use"
		build.configTab:BuildModList()
		_, output = useGem("Shrapnel Trap 20/0  1")
		assert.are.equals(5, output.StoredUses)
	end)
end)
