-- Path of Slop #76: the build planner export names the 1.0 ascendancies as the game's files do.
describe("build planner ascendancy names", function()
	local BuildExportPoE2 = require("Modules.BuildExportPoE2")

	before_each(function()
		newBuild()
	end)

	local function exportedAscendancy(className, ascendancyName)
		local spec = build.spec
		spec:SelectClass(spec.tree.classNameMap[className])
		for ascendClassId, ascendClass in pairs(spec.curClass.classes) do
			if ascendClass.name == ascendancyName then
				spec:SelectAscendClass(ascendClassId)
			end
		end
		local exported = BuildExportPoE2.BuildTable(build, { }, {
			specIndex = build.treeTab.activeSpec,
			skillSetId = build.skillsTab.activeSkillSetId,
			itemSetId = build.itemsTab.activeItemSetId,
		})
		return exported.ascendancy
	end

	it("uses the names of the four new 1.0 ascendancies", function()
		assert.are.equal("assassin", exportedAscendancy("Shadow", "Assassin"))
		newBuild()
		assert.are.equal("infiltrator", exportedAscendancy("Shadow", "Infiltrator"))
		newBuild()
		assert.are.equal("master at arms", exportedAscendancy("Duelist", "Master at Arms"))
		newBuild()
		assert.are.equal("knight", exportedAscendancy("Duelist", "Knight"))
	end)

	it("keeps the internal ids of the older ascendancies", function()
		assert.are.equal("Sorceress1", exportedAscendancy("Sorceress", "Stormweaver"))
	end)
end)
