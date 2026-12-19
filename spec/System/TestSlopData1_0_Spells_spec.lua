-- Path of Slop #64: what 1.0 changed in the Occult, Elemental and Primal skills beyond their numbers, from
-- src/Ext/Fixes/Skills1_0/Occult.lua, Elemental.lua and Primal.lua. The numbers are poe2db.tw's for 1.0.0 at gem level 20
-- (checked on 11 December 2026).
describe("1.0 Occult, Elemental and Primal skills", function()
	-- Calculates the build as a frame of PoB's window does, and returns the error PoB caught, if any
	local function calculate()
		build.buildFlag = true
		runCallback("OnFrame")
		local err = launch.promptMsg
		launch.promptMsg = nil
		return err
	end

	-- Puts a gem in the build as its main skill and returns the gem
	local function useGem(text)
		build.skillsTab:PasteSocketGroup(text)
		build.mainSocketGroup = 1
		return build.skillsTab.socketGroupList[1].gemList[1]
	end

	-- Calculates and returns the main skill and the main output
	local function result()
		assert.is_nil(calculate())
		return build.calcsTab.mainEnv.player.mainSkill, build.calcsTab.mainOutput
	end

	before_each(function()
		newBuild()
	end)

	describe("Occult", function()
		it("Hexblast deals 200% more damage in 100% more area from a Curse at least half expired", function()
			local gem = useGem("Hexblast 20/0  1")
			local hexblast, output = result()
			-- "Deals 256 to 475 Chaos Damage"
			assert.are.same({ 256, 475 }, { hexblast.skillData.ChaosMin, hexblast.skillData.ChaosMax })
			assert.are.equals("Curse less than half expired", hexblast.skillPartName)
			local hit, area = output.AverageHit, output.AreaOfEffectMod

			gem.skillPart = 2
			hexblast, output = result()
			assert.are.equals("Curse at least half expired", hexblast.skillPartName)
			assert.are.near(3 * hit, output.AverageHit, 1e-6 * hit)
			assert.are.near(2 * area, output.AreaOfEffectMod, 1e-9)
		end)

		it("Hexblast's quality adds 2.5% more damage per point from a Curse at least half expired", function()
			local gem = useGem("Hexblast 20/20  1")
			local hexblast, output = result()
			local more, hit = hexblast.skillModList:More(hexblast.skillCfg, "Damage"), output.AverageHit
			gem.skillPart = 2
			hexblast, output = result()
			assert.are.near(3.5 * more, hexblast.skillModList:More(hexblast.skillCfg, "Damage"), 1e-9)
			-- PoB rounds the damage after the multipliers
			assert.are.near(3.5 * hit, output.AverageHit, 1e-3 * hit)
		end)

		it("Soul Extraction deals +1516 Chaos damage per second to a target that has Decay", function()
			local gem = useGem("Soul Extraction 20/0  1")
			local soulExtraction, output = result()
			-- "Deals 151.6 Chaos damage per second"
			assert.are.equals("Target without Decay", soulExtraction.skillPartName)
			assert.are.near(9096 / 60, soulExtraction.skillData.ChaosDot, 1e-9)
			local dot = output.TotalDot
			assert.is_true(dot > 0)

			-- "Deals +1516 Chaos damage per second if target has Decay": 1667.6 in all
			gem.skillPart = 2
			soulExtraction, output = result()
			assert.are.equals("Target has Decay", soulExtraction.skillPartName)
			assert.are.near((9096 + 90958) / 60, soulExtraction.skillData.ChaosDot, 1e-9)
			assert.are.near(dot * (9096 + 90958) / 9096, output.TotalDot, 1e-6 * dot)

			-- Calculating again doesn't add the bonus twice
			soulExtraction, output = result()
			assert.are.near((9096 + 90958) / 60, soulExtraction.skillData.ChaosDot, 1e-9)
		end)
	end)

	describe("Elemental", function()
		it("Flameblast releases once it has channelled its stages, now that it has no cooldown", function()
			local gem = useGem("Flameblast 20/0  1")
			local flameblast, output = result()
			-- "Deals 244 to 367 Fire Damage", "Cast Time: 0.25 sec", no cooldown in 1.0
			assert.are.same({ 244, 367 }, { flameblast.skillData.FireMin, flameblast.skillData.FireMax })
			assert.is_nil(output.Cooldown)
			-- One stage: the 0.49 seconds of minimum channel time
			assert.are.near(1 / 0.49, output.HitSpeed, 1e-9)
			assert.are.near(output.AverageDamage / 0.49, output.TotalDPS, 1e-6 * output.TotalDPS)

			-- Ten stages: 0.25 seconds each
			gem.skillStageCount = 10
			flameblast, output = result()
			assert.are.near(1 / 2.5, output.HitSpeed, 1e-9)
			assert.are.near(2.5, output.ChannelTime, 1e-9)
			assert.are.near(output.AverageDamage / 2.5, output.TotalDPS, 1e-6 * output.TotalDPS)
		end)

		it("Firestorm deals 100% more damage when Fire-Infused, with each kind of bolt", function()
			local gem = useGem("Firestorm 20/0  1")
			for statSet, label in ipairs({ "Firestorm", "Ice Bolts", "Lightning Bolts" }) do
				gem.statSet = { FirestormPlayer = statSet }
				gem.skillPart = 1
				local firestorm, output = result()
				assert.are.equals(label, firestorm.activeEffect.statSet.statSet.label)
				assert.are.equals("Not Fire-Infused", firestorm.skillPartName)
				local hit = output.AverageHit
				assert.is_true(hit > 0)

				gem.skillPart = 2
				firestorm, output = result()
				assert.are.equals("Fire-Infused", firestorm.skillPartName)
				assert.are.near(2 * hit, output.AverageHit, 1e-6 * hit)
			end
		end)
	end)

	describe("Primal", function()
		it("Furious Slam's quality gains damage as extra Physical damage", function()
			build.itemsTab:CreateDisplayItemFromRaw("New Item\nChangeling Talisman")
			build.itemsTab:AddDisplayItem()
			-- "Attack Damage: 254% of base" at level 20
			assert.are.equals(2.54, data.skills.FuriousSlamPlayer.levels[20].baseMultiplier)

			useGem("Furious Slam 20/0  1")
			local _, output = result()
			local min, max = output.MainHand.PhysicalSummedMinBase, output.MainHand.PhysicalSummedMaxBase
			assert.is_true(min > 0)

			-- Quality 20: "Gain 20% of Damage as Extra Physical Damage"
			newBuild()
			build.itemsTab:CreateDisplayItemFromRaw("New Item\nChangeling Talisman")
			build.itemsTab:AddDisplayItem()
			useGem("Furious Slam 20/20  1")
			local furiousSlam
			furiousSlam, output = result()
			assert.are.equals(20, furiousSlam.skillModList:Sum("BASE", furiousSlam.skillCfg, "DamageGainAsPhysical"))
			assert.are.near(1.2 * min, output.MainHand.PhysicalSummedMinBase, 1e-9 * min)
			assert.are.near(1.2 * max, output.MainHand.PhysicalSummedMaxBase, 1e-9 * max)
		end)
	end)
end)
