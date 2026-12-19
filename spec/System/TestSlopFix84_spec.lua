-- Path of Slop #84: the six skills granted by the Master at Arms' training passives are in the 1.0 tree and granted.
describe("Master at Arms training skills", function()
	local function setup(ascendancyName)
		newBuild()
		runCallback("OnFrame")
		local tree = build.spec.tree
		build.spec:SelectClass(tree.classNameMap["Duelist"])
		for ascendClassId, ascendClass in pairs(build.spec.curClass.classes) do
			if ascendClass.name == ascendancyName then
				build.spec:SelectAscendClass(ascendClassId)
			end
		end
		assert.are.equal(ascendancyName, build.spec.curAscendClassName)
	end

	local function allocate(name, optionName)
		local found
		for _, node in pairs(build.spec.nodes) do
			if node.ascendancyName == "Master at Arms" and node.dn == name then
				found = node
			end
		end
		assert.is_not_nil(found, name .. " isn't on the tree")
		build.spec:AllocNode(found)
		assert.is_true(found.alloc, name .. " didn't allocate")
		for _, option in ipairs(build.spec.tree.nodes[found.id].options) do
			if option.name == optionName then
				build.spec:SwitchVariantNode(found.id, option.effectId)
			end
		end
		assert.are.equal(optionName, build.spec.nodes[found.id].dn)
		build.spec:BuildAllDependsAndPaths()
		build.spec:AddUndoState()
		build.buildFlag = true
		runCallback("OnFrame")
		return build.calcsTab.mainEnv.player
	end

	local function grantedSkill(player, skillId)
		for _, activeSkill in pairs(player.activeSkillList) do
			if activeSkill.activeEffect and activeSkill.activeEffect.grantedEffect.id == skillId then
				return true
			end
		end
		for _, group in ipairs(build.skillsTab.socketGroupList) do
			local first = group.gemList and group.gemList[1]
			if first and first.skillId == skillId then
				return true
			end
		end
		return false
	end

	it("grants each of the six skills from its training option", function()
		setup("Master at Arms")
		local cases = {
			{ "Lessons in War", "Redblade", "RedbladeForgePlayer" },
			{ "Lessons in War", "Mutewind", "MutewindTempestPlayer" },
			{ "Lessons in War", "Brinerot", "BrinerotConduitPlayer" },
			{ "Formative Years", "Blackguard Training", "WeaponmasterTriggeredBladePillarPlayer" },
			{ "Formative Years", "Pit Fighter", "WeaponmasterBloodLossReservationPlayer" },
			{ "Formative Years", "Slumborn Cunning", "SandDiskPlayer" },
		}
		for _, case in ipairs(cases) do
			setup("Master at Arms")
			local player = allocate(case[1], case[2])
			assert.is_true(grantedSkill(player, case[3]), case[2] .. " did not grant " .. case[3])
		end
	end)
end)
