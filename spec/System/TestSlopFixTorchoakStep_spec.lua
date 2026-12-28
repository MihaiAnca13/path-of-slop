-- Path of Slop: Torchoak Step's totem ignite (Ext/Fixes/TotemIgnite1_0.lua)
describe("Torchoak Step", function()
	local LINE = "Your Totems Ignite Enemies within a radius of 2 metres as though dealing Base Fire Damage equal to 180% of their maximum Life"

	before_each(function()
		newBuild()
	end)

	local function calculate(customMods)
		build.configTab.input.customMods = customMods or ""
		build.configTab:BuildModList()
		build.buildFlag = true
		runCallback("OnFrame")
		assert.is_nil(launch.promptMsg)
	end

	local function equip(raw)
		build.itemsTab:CreateDisplayItemFromRaw(raw)
		build.itemsTab:AddDisplayItem()
		runCallback("OnFrame")
	end

	-- Outputs of the totem, and of the ignite that the boots grant
	local function outputs()
		local totem, ignite
		for index, group in ipairs(build.skillsTab.socketGroupList) do
			build.mainSocketGroup = index
			build.buildFlag = true
			runCallback("OnFrame")
			local player = build.calcsTab.mainEnv.player
			local id = player.mainSkill.activeEffect.grantedEffect.id
			if id == "TorchoakStepIgnitePlayer" then
				ignite = player.output
			elseif player.output.TotemLife then
				totem = player.output
			end
		end
		return totem, ignite
	end

	local function wear()
		equip("Rarity: NORMAL\nWooden Club")
		equip("Rarity: UNIQUE\nTorchoak Step\nReefsteel Greaves\nImplicits: 0\n" .. LINE)
		build.skillsTab:PasteSocketGroup("Shockwave Totem 10/0  1\n")
		runCallback("OnFrame")
	end

	it("reads the line", function()
		local mods, extra = modLib.parseMod(LINE)
		assert.is_nil(extra)
		assert.are.equal(2, #mods)
	end)

	it("ignites for 20% of 180% of the totem's life", function()
		wear()
		calculate("Enemies have -50% to Fire Resistance")
		local totem, ignite = outputs()
		assert.is_true(totem.TotemLife > 0)
		assert.is_not_nil(ignite)
		assert.is_near(totem.TotemLife * 1.8 * 0.2 * ignite.IgniteEffMult, ignite.IgniteDPS, 1)
	end)

	it("scales with totem life, fire damage, ignite magnitude and faster ignites", function()
		wear()
		calculate()
		local _, before = outputs()
		for _, line in ipairs({ "100% increased Totem Life", "100% increased Fire Damage", "100% increased Ignite Magnitude", "Ignites you inflict deal Damage 100% faster" }) do
			calculate(line)
			local _, after = outputs()
			assert.is_near(2, after.IgniteDPS / before.IgniteDPS, 0.01, line)
		end
	end)

	it("isn't reported as a gem PoB doesn't know", function()
		wear()
		calculate()
		local rows = LoadModule("Ext/Engine/Checks").Run(build)
		for _, row in ipairs(rows.problems or rows) do
			assert.is_nil(tostring(row.id):match("^gem%.unknown"), row.title)
		end
	end)

	it("deals nothing without a totem", function()
		equip("Rarity: UNIQUE\nTorchoak Step\nReefsteel Greaves\nImplicits: 0\n" .. LINE)
		calculate()
		local _, ignite = outputs()
		assert.are.equal(0, ignite and ignite.IgniteDPS or 0)
	end)
end)
