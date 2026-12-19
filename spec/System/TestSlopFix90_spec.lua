-- Path of Slop #90: 1.0 skills with their own attack time use it in the main hand too.
describe("1.0 main-hand skills with their own attack time", function()
	local function near(expected, actual, what)
		assert.is_number(actual, what)
		assert.is_true(math.abs(expected - actual) <= 1e-4 * math.max(1, math.abs(expected)), tostring(what) .. ": " .. tostring(actual) .. " is not " .. tostring(expected))
	end

	local function setup(gem, weapons, mods)
		newBuild()
		build.configTab.input.enemyIsBoss = "None"
		build.configTab.input.enemyArmour = 0
		build.configTab.input.enemyEvasion = 0
		if mods then
			build.configTab.input.customMods = mods
		end
		build.configTab:BuildModList()
		for _, weapon in ipairs(weapons) do
			build.itemsTab:CreateDisplayItemFromRaw("New Item\n" .. weapon)
			build.itemsTab:AddDisplayItem()
		end
		build.skillsTab:PasteSocketGroup(gem)
		build.mainSocketGroup = 1
		runCallback("OnFrame")
		return build.calcsTab.mainOutput
	end

	it("Supercharged Slam's attack time is 0.85 s and cannot be modified", function()
		-- "This Skill has its own Attack time, which is not affected by your weapon's attack speed and cannot be modified."
		local output = setup("Supercharged Slam 20/0  1", { "Temple Maul\n25% increased Attack Speed" }, "20% increased Attack Speed\n30% more Attack Speed")
		near(0.85, output.Time, "attack time")
		near(1 / 0.85, output.Speed, "attack rate")
	end)

	it("Perfect Draw uses its 1.5 s attack time", function()
		local output = setup("skillId:PerfectDrawPlayer Perfect Draw 20/0  1", { "Shortsword", "Shortsword\n25% increased Attack Speed" }, "20% increased Attack Speed\n30% more Attack Speed")
		near(1 / 1.5, output.MainHand.CastRate, "main hand rate")
		near(1 / 1.5, output.OffHand.CastRate, "off hand rate")
	end)

	it("Worldcutter's attack time is 2.666 s", function()
		-- "This Skill has its own Attack time", "Attack Time: 2.67 sec"
		local output = setup("Worldcutter 20/0  1", { "Claymore" })
		near(1 / 2.666, output.Speed, "attack rate")
	end)

	it("a shield skill keeps its own attack time", function()
		local output = setup("Shield Wall 20/0  1", { "Shortsword", "Splintered Tower Shield" })
		near(1, output.OffHand.CastRate, "shield attack rate")
	end)
end)
