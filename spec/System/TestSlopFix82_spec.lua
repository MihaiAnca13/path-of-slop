-- Path of Slop #82: the Assassin's Lethal Venom and Necrotic Poison.
describe("Lethal Venom and Necrotic Poison", function()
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
		return build.calcsTab.mainEnv.player
	end

	before_each(function()
		loadBuildFromXML(fixtureXml, "Assassin poison daggers")
	end)

	it("reads the Lethal Venom lines", function()
		for _, line in ipairs({
			"Poisons you inflict deal Damage 30% faster",
			"Cannot inflict non-Necrotic Poison on targets already inflicted with non-Necrotic Poison",
			"Non-Necrotic Poison you inflict has 50% chance to be re-inflicted as Necrotic Poison after expiring, with an unscalable duration of 16 seconds",
		}) do
			local list, extra = modLib.parseMod(line)
			assert.is_not_nil(list, line)
			assert.is_nil(extra, line)
			assert.is_true(#list > 0, line)
		end
	end)

	it("limits regular Poison to one and adds Necrotic Poison after expiry", function()
		local player = calculate()
		local before = player.output.PoisonDPS
		local fasterBefore = player.mainSkill.skillModList:Sum("INC", player.mainSkill.skillCfg, "PoisonFaster")
		assert.is_true(before > 0, "Viper Strike poisons")
		assert.are.equal(0, player.output.NecroticPoisonDPS or 0)

		local node
		for _, candidate in pairs(build.spec.nodes) do
			if candidate.dn == "Lethal Venom" and candidate.ascendancyName == "Assassin" then
				node = candidate
			end
		end
		assert.is_not_nil(node, "Lethal Venom isn't on the tree")
		build.spec:AllocNode(node)
		assert.is_true(node.alloc, "Lethal Venom didn't allocate")
		build.spec:AddUndoState()
		player = calculate()
		local output = player.output
		assert.are.equal(1, output.PoisonStacksMax)
		assert.is_true(output.NecroticPoisonDPS > 0, "Necrotic Poison DPS")
		local regular = output.PoisonDPS - output.NecroticPoisonDPS
		assert.is_true(regular > 0)
		-- For each regular Poison that expires, 50% of the time one Necrotic Poison is applied for 16 seconds.
		assert.are.near(output.NecroticPoisonDPS / regular, 0.5 * 16 / output.PoisonDuration, 1e-3)
		-- Poisons deal Damage 30% faster.
		local faster = modLib.parseMod("Poisons you inflict deal Damage 30% faster")
		assert.is_not_nil(faster[1])
		assert.are.equal(fasterBefore + 30, player.mainSkill.skillModList:Sum("INC", player.mainSkill.skillCfg, "PoisonFaster"))
	end)
end)
