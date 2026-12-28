-- Path of Slop: Levinstone's "Lightning Skills Chain +1 times" (Ext/Fixes/ModParser1_0.lua)
describe("Levinstone", function()
	local LINE = "Lightning Skills Chain +1 times"

	before_each(function()
		newBuild()
	end)

	local function chainOf(label)
		for index, group in ipairs(build.skillsTab.socketGroupList) do
			if group.displayLabel == label then
				build.mainSocketGroup = index
				build.buildFlag = true
				runCallback("OnFrame")
				return build.calcsTab.mainOutput.ChainMax
			end
		end
		error("no skill " .. label)
	end

	it("reads the line", function()
		local mods, extra = modLib.parseMod(LINE)
		assert.is_nil(extra)
		assert.are.equal(1, #mods)
		assert.are.equal("ChainCountMax", mods[1].name)
		assert.are.equal("BASE", mods[1].type)
		assert.are.equal(1, mods[1].value)
	end)

	it("gives Spark one extra chain and leaves Fireball alone", function()
		build.configTab.input.customMods = LINE
		build.configTab:BuildModList()
		build.skillsTab:PasteSocketGroup("Spark 20/0  1")
		build.skillsTab:PasteSocketGroup("Fireball 20/0  1")
		runCallback("OnFrame")
		assert.are.equal(1, chainOf("Spark"))
		assert.are.equal(0, chainOf("Fireball"))
	end)
end)
