-- Path of Slop #83: the Knight's Squire training notables are on the 1.0 tree and grant their skills.
describe("Knight Squire training notables", function()
	local cases = {
		{ id = 40226, name = "Engagement Training", skill = "Rapid Reposition", skillId = "CommandSquireLeapSlamPlayer" },
		{ id = 40002, name = "Defensive Training", skill = "Bolstered Bulwark", skillId = "CommandSquireShieldWallPlayer" },
		{ id = 29718, name = "Mastery Training", skill = "Fervent Cry", skillId = "CommandSquireWarcryPlayer" },
	}

	local function hasSkill(skillId)
		for _, granted in ipairs(build.calcsTab.mainEnv.grantedSkills or { }) do
			if granted.skillId == skillId then
				return true
			end
		end
		return false
	end

	before_each(function()
		newBuild()
		runCallback("OnFrame")
		local spec = build.spec
		local tree = spec.tree
		spec:SelectClass(tree.classNameMap["Duelist"])
		for ascendClassId, ascendClass in pairs(spec.curClass.classes) do
			if ascendClass.name == "Knight" then
				spec:SelectAscendClass(ascendClassId)
			end
		end
		assert.are.equal("Knight", spec.curAscendClassName)
		spec:AllocNode(spec.nodes[52006])
		assert.is_true(spec.nodes[52006].alloc, "Esteemed Mentor didn't allocate")
	end)

	for _, case in ipairs(cases) do
		it(case.name .. " grants " .. case.skill, function()
			local spec = build.spec
			local node = spec.nodes[case.id]
			assert.is_not_nil(node, case.name .. " isn't on the tree")
			assert.are.equal(case.name, node.dn)
			assert.are.equal("Knight", node.ascendancyName)
			spec:BuildAllDependsAndPaths()
			spec:AllocNode(node)
			assert.is_true(node.alloc, case.name .. " didn't allocate")
			spec:AddUndoState()
			build.buildFlag = true
			runCallback("OnFrame")
			assert.is_true(hasSkill(case.skillId), case.name .. " didn't grant " .. case.skillId)
		end)
	end
end)
