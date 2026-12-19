-- Path of Slop #63: Path of Exile 2 1.0's Bow and Crossbow skills. The expected numbers are the skills' 1.0 values at
-- gem level 20 as vaal.tools shows them (1.0.0 client data), on white bases: a Crude Bow (6-9 Physical, 1.2 attacks per
-- second) and a Makeshift Crossbow (6-11 Physical, 1.6 attacks per second, 0.8 seconds to reload).
describe("1.0 Bow and Crossbow skills", function()
	before_each(function()
		newBuild()
	end)

	local function near(expected, actual, tolerance)
		assert.is_not_nil(actual)
		assert.True(math.abs(expected - actual) <= (tolerance or 0.001), string.format("expected %s, got %s", expected, actual))
	end

	-- Equip the weapon, add the gem at level 20 and calculate the given stat set of the group's first skill
	local function calc(weapon, gem, statSetLabel, configure)
		build.itemsTab:CreateDisplayItemFromRaw("New Item\n" .. weapon)
		build.itemsTab:AddDisplayItem()
		-- An enemy that takes the damage unmitigated, so outputs read as the hit's damage
		build.configTab.input.enemyIsBoss = "None"
		build.configTab.input.enemyArmour = 0
		build.configTab.input.enemyFireResist = 0
		build.configTab.input.enemyColdResist = 0
		build.configTab.input.enemyLightningResist = 0
		build.configTab.input.enemyChaosResist = 0
		if configure then
			configure(build.configTab.input)
		end
		build.configTab:BuildModList()
		build.skillsTab:PasteSocketGroup(gem .. " 20/0  1\n")
		build.mainSocketGroup = 1
		build.buildFlag = true
		runCallback("OnFrame")
		if statSetLabel then
			local activeSkill = build.skillsTab.socketGroupList[1].displaySkillList[1]
			local grantedEffect = activeSkill.activeEffect.grantedEffect
			for index, statSet in ipairs(grantedEffect.statSets) do
				if statSet.label == statSetLabel then
					local gemInstance = activeSkill.activeEffect.srcInstance
					gemInstance.statSet = gemInstance.statSet or { }
					gemInstance.statSet[grantedEffect.id] = index
				end
			end
			build.buildFlag = true
			runCallback("OnFrame")
		end
		return build.calcsTab.mainOutput, build.calcsTab.mainEnv.player.mainSkill
	end

	describe("Bow", function()
		it("Spiral Volley has +0.4 seconds of Added Attack Time, which attack speed scales", function()
			-- "Now has +0.4 seconds Added Attack Time instead of +0.4 seconds Total Attack Time"; Attack Damage 206%
			local output, mainSkill = calc("Crude Bow", "Spiral Volley")
			assert.are.equals("SpiralVolleyPlayer", mainSkill.activeEffect.grantedEffect.id)
			near(1 / (1 / 1.2 + 0.4), output.Speed)
			assert.are.equals(12, output.MainHand.PhysicalMin) -- 6 x 206%
			assert.are.equals(19, output.MainHand.PhysicalMax) -- 9 x 206%

			build.configTab.input.customMods = "100% increased Attack Speed"
			build.configTab:BuildModList()
			runCallback("OnFrame")
			near(2 / (1 / 1.2 + 0.4), build.calcsTab.mainOutput.Speed)
		end)

		it("Snipe releases at 133% of its use time", function()
			-- 1.0 renamed channel_end_duration_as_%_of_attack_time to channel_end_duration_as_%_of_use_time
			local output, mainSkill = calc("Crude Bow", "Snipe", "Icy Blast")
			assert.are.equals("SnipePlayer", mainSkill.activeEffect.grantedEffect.id)
			near(1 / (1.2 * 0.45), output.Time) -- Attack Speed: 45% of base
			near(output.Time * 1.33, output.HitTime)
			assert.are.equals(140, output.MainHand.ColdMin) -- 6 x 2337%
			assert.are.equals(210, output.MainHand.ColdMax) -- 9 x 2337%
		end)

		it("Gas Arrow's cloud poisons", function()
			-- "Inflicts Necrotic Poison on targets within the cloud as though Hitting them"; Gas Cloud Attack Damage 779%
			local output = calc("Crude Bow", "Gas Arrow", "Gas Cloud")
			assert.are.equals(47, output.MainHand.PhysicalMin) -- 6 x 779%
			assert.are.equals(70, output.MainHand.PhysicalMax) -- 9 x 779%
			assert.True(output.PoisonDPS > 0)
			assert.are.equals(1, output.PoisonStacksMax)
		end)
	end)

	describe("Crossbow", function()
		it("Rapid Shot pays its mana cost on each shot", function()
			-- "Crossbow Ammo Skills now pay their costs on skill use (previously on reload)": Cost 10 Mana, 100 bolts,
			-- Attack Speed 550% of base, Attack Damage 94%
			local output, mainSkill = calc("Makeshift Crossbow", "Rapid Shot")
			assert.are.equals("RapidShotPlayer", mainSkill.activeEffect.grantedEffect.id)
			local speed = 100 / (100 / (1.6 * 5.5) + 0.8)
			near(speed, output.Speed)
			assert.are.equals(10, output.ManaCost)
			near(10 * speed, output.ManaPerSecondCost)
			-- 60% of the 6-11 x 94% converts to Fire
			assert.are.equals(2, output.MainHand.PhysicalMin)
			assert.are.equals(4, output.MainHand.PhysicalMax)
			assert.are.equals(3, output.MainHand.FireMin)
			assert.are.equals(6, output.MainHand.FireMax)
		end)

		it("Plasma Blast has +2 seconds of Added Attack Time", function()
			-- vaal.tools: "[Added Attack Time]: +2.00s"; Attack Damage 3389%, 1 bolt per clip
			local output = calc("Makeshift Crossbow", "Plasma Blast", "Projectile")
			near(1 / (1 / 1.6 + 2 + 0.8), output.Speed)
			assert.are.equals(122, output.ManaCost)
		end)

		it("Incendiary Shot's Ignites deal damage 200% more rapidly", function()
			local output = calc("Makeshift Crossbow\nAdds 300 to 500 Fire damage", "Incendiary Shot")
			assert.True(output.IgniteDPS > 0)
			near(data.misc.IgniteDurationBase / 3, output.IgniteDuration)
		end)

		it("Galvanic Rounds, new in 1.0, hits without area damage and costs 18 mana a shot", function()
			-- Attack Damage 109%, 19 bolts per clip, "20% less Reload speed", Attack Speed 400% of base
			local output, mainSkill = calc("Makeshift Crossbow", "Galvanic Rounds", "Projectile")
			assert.are.equals("GalvanicRoundsPlayer", mainSkill.activeEffect.grantedEffect.id)
			assert.is_falsy(mainSkill.activeEffect.statSet.skillFlags.area)
			near(19 / (19 / (1.6 * 4) + 0.8 / 0.8), output.Speed)
			assert.are.equals(18, output.ManaCost)
		end)
	end)
end)
