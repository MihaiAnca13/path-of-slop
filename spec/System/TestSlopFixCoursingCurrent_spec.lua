-- Path of Slop: Coursing Current's trigger rate (Ext/Fixes/CoursingCurrent1_0.lua)
describe("Coursing Current", function()
	before_each(function()
		newBuild()
		build.skillsTab:PasteSocketGroup("Orb of Storms 20/0  1\nCoursing Current 1/0  1")
		build.skillsTab.socketGroupList[1].includeInFullDPS = true
		build.configTab.input.orbOfStormsCastsPerSecond = 0
	end)

	local function calculate(activeSkill, options)
		local group = build.skillsTab.socketGroupList[1]
		group.mainActiveSkill = activeSkill
		group.mainActiveSkillCalcs = activeSkill
		for key, value in pairs(options or { }) do
			build.configTab.input[key] = value
		end
		build.configTab:BuildModList()
		build.buildFlag = true
		runCallback("OnFrame")
		return build.calcsTab.mainOutput
	end

	it("triggers from the supported skill's hits and chance to Shock", function()
		local output = calculate(2, { customMods = "Your hits always shock" })
		-- The Orb fires 4 bolts over 12s and takes 0.8s to replace: 4 / 12.8 hits per second.
		assert.is_near(4 / 12.8, output.SkillTriggerRate, 0.005)
		assert.is_near(4 / 12.8, output.Speed, 0.005)
		assert.is_true(output.TotalDPS > 0)
	end)

	it("uses a configured trigger rate instead of estimating it", function()
		local output = calculate(2, { coursingCurrentTriggerRate = 3 })
		assert.is_near(3, output.SkillTriggerRate, 0.01)
		assert.is_near(3, output.Speed, 0.01)
		assert.is_true(output.TotalDPS > 0)
	end)

	it("includes the Drenched status when enabled", function()
		calculate(2, { conditionEnemyDrenched = true })
		assert.are.equal(1.5, build.calcsTab.mainEnv.player.modDB:More(nil, "EnemyShockChance"))
		assert.are.equal(1.25, build.calcsTab.mainEnv.player.modDB:More(nil, "EnemyFreezeBuildup"))
	end)

	it("is counted in Full DPS alongside the supported skill", function()
		local output = calculate(1, { customMods = "Your hits always shock" })
		assert.is_true(output.FullDPS > output.TotalDPS)
	end)
end)
