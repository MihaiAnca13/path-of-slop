-- Path of Slop #81: Darkness, Ambush and Shadowcloak for the 1.0 Shadow.
describe("1.0 Darkness and Ambush", function()
	local FIXTURE = "../spec/System/fixtures/Slop1_0/assassin_poison_daggers.xml"
	local fixtureXml

	setup(function()
		local file = assert(io.open(FIXTURE, "r"))
		fixtureXml = file:read("*a")
		file:close()
	end)

	local function calculate()
		build.buildFlag = true
		runCallback("OnFrame")
		local err = launch.promptMsg
		launch.promptMsg = nil
		assert.is_nil(err)
		return build.calcsTab.mainEnv
	end

	local function configure(values)
		for var, value in pairs(values) do
			build.configTab.input[var] = value
		end
		build.configTab:BuildModList()
		return calculate()
	end

	local function allocated(name)
		local found
		for _, node in pairs(build.spec.nodes) do
			if node.dn == name and node.ascendancyName == "Assassin" then
				found = node
			end
		end
		assert.is_not_nil(found, name .. " isn't on the tree")
		build.spec:AllocNode(found)
		assert.is_true(found.alloc, name .. " didn't allocate")
		build.spec:AddUndoState()
		return found
	end

	local function damageMore(player)
		return player.mainSkill.skillModList:More(player.mainSkill.skillCfg, "Damage")
	end

	before_each(function()
		loadBuildFromXML(fixtureXml, "Assassin poison daggers")
	end)

	it("reads its lines from the passive tree", function()
		local lines = {
			"+2 to Maximum Darkness",
			"Skills that consume Darkness count as consuming 8% increased amount of Darkness",
			"Regenerate 3 Darkness per second",
			"Darkness Remnants you create also grant 5 Shadowcloak",
		}
		for _, line in ipairs(lines) do
			local list, extra = modLib.parseMod(line)
			assert.is_not_nil(list, line)
			assert.is_nil(extra, line)
			assert.is_true(#list > 0, line)
		end
	end)

	it("uses the build's maximum Darkness by default, and Dark Fortune and Darkness Effect change it", function()
		local env = calculate()
		-- The fixture has Ambush Damage and Maximum Darkness (+2) and A Debt to Darkness (+5).
		assert.are.equal(37, env.player.modDB:Sum("BASE", nil, "Darkness"))
		assert.are.equal(37, env.player.modDB:Sum("BASE", nil, "Multiplier:DarknessExpended"))

		allocated("Dark Fortune")
		env = configure({ conditionAmbushing = true, multiplierDarknessExpended = 0 })
		assert.are.equal(3, env.player.modDB:Sum("BASE", nil, "DarknessRegen"))
		assert.are.equal(5, env.player.modDB:Sum("BASE", nil, "ShadowcloakPerRemnant"))
		local noDarkness = damageMore(env.player)
		build.configTab.input.multiplierDarknessExpended = nil
		build.configTab:BuildModList()
		env = calculate()
		-- Dark Fortune's path also has Darkness Effect: 37 x 1.08 = 39.96 Darkness, 39.96 x 2% more damage.
		assert.are.equal(8, env.player.modDB:Sum("INC", nil, "DarknessConsumed"))
		assert.are.near(37 * 1.08, env.player.modDB:Sum("BASE", nil, "Multiplier:DarknessExpended"), 1e-4)
		assert.are.near(noDarkness * (1 + 0.02 * 37 * 1.08), damageMore(env.player), 0.02)

		-- An explicit count overrides the maximum; 0 means none.
		env = configure({ conditionAmbushing = true, multiplierDarknessExpended = 30 })
		assert.are.equal(30 * 1.08, env.player.modDB:Sum("BASE", nil, "Multiplier:DarknessExpended"))
		env = configure({ conditionAmbushing = true, multiplierDarknessExpended = 0 })
		assert.are.equal(0, env.player.modDB:Sum("BASE", nil, "Multiplier:DarknessExpended"))
		assert.are.near(noDarkness, damageMore(env.player), 1e-4)
	end)

	it("shows the Shadowcloak option with Dark Fortune and reduces Physical hits taken", function()
		local env = configure({ conditionAmbushing = true })
		assert.is_false(build.configTab.varControls.multiplierShadowcloakStacks.shown())
		allocated("Dark Fortune")
		env = calculate()
		assert.is_true(build.configTab.varControls.multiplierShadowcloakStacks.shown())
		local before = env.player.output.PhysicalTakenHit
		env = configure({ conditionAmbushing = true, multiplierShadowcloakStacks = 10 })
		assert.is_true(env.player.output.PhysicalTakenHit <= before)
	end)
end)
