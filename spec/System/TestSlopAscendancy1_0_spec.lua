-- Path of Slop #66: the 1.0 ascendancies' passives that src/Ext/Fixes/ModParser1_0.lua makes PoB read, and #104:
-- they are read that way with PoB's mod cache loaded (src/Ext/Fixes/ModCacheLines.lua)
describe("TestSlopAscendancy1_0", function()
	before_each(function()
		newBuild()
		runCallback("OnFrame")
	end)

	local function recalc()
		build.configTab:BuildModList()
		build.buildFlag = true
		runCallback("OnFrame")
		return build.calcsTab.mainEnv
	end

	local function setConfig(var, value)
		build.configTab.input[var] = value
		return recalc()
	end

	local function selectAscendancy(className, ascendancyName)
		local tree = build.spec.tree
		build.spec:SelectClass(tree.classNameMap[className])
		for ascendClassId, ascendClass in pairs(build.spec.curClass.classes) do
			if ascendClass.name == ascendancyName then
				build.spec:SelectAscendClass(ascendClassId)
			end
		end
		assert.are.equal(ascendancyName, build.spec.curAscendClassName)
	end

	-- Allocates the ascendancy passive with this name and the path to it; for a passive with options, picks the
	-- option with this name
	local function allocate(ascendancyName, name, optionName)
		local found
		for _, node in pairs(build.spec.nodes) do
			if node.ascendancyName == ascendancyName and node.dn == name then
				found = node
			end
		end
		assert.is_not_nil(found, name .. " isn't on the tree")
		local allocMode = build.spec.allocMode
		if found.isOnlyWeaponSet then
			build.spec.allocMode = 1
		end
		build.spec:AllocNode(found)
		build.spec.allocMode = allocMode
		assert.is_true(found.alloc, name .. " didn't allocate")
		if optionName then
			for _, option in ipairs(build.spec.tree.nodes[found.id].options) do
				if option.name == optionName then
					build.spec:SwitchVariantNode(found.id, option.effectId)
				end
			end
			assert.are.equal(optionName, build.spec.nodes[found.id].dn)
			-- As PoB's tree tab does after a pick: the option decides which passives behind it can be reached
			build.spec:BuildAllDependsAndPaths()
		end
		build.spec:AddUndoState()
		return recalc()
	end

	local function shown(var)
		return build.configTab.varControls[var].shown()
	end

	-- As PoB reads the line when it runs: from its mod cache if the line is there. Data/ModCache.lua has upstream's
	-- result for most of these lines, and ModCacheLines.lua has taken them out of the loaded cache.
	local function parse(line)
		local list, extra = modLib.parseMod(line)
		assert.is_nil(extra, line .. " has text PoB doesn't read: " .. tostring(extra))
		assert.is_not_nil(list, line .. " isn't read at all")
		return list
	end

	local function names(list)
		local out = { }
		for _, mod in ipairs(list) do
			table.insert(out, mod.name .. ":" .. mod.type)
		end
		return table.concat(out, ",")
	end

	it("leaves a cached line alone when upstream reads all of it or no pattern matches it", function()
		local read = { { name = "Life", type = "BASE", value = 1 } }
		local cache = {
			-- upstream left text over, and no fork pattern matches it: leave it alone
			["20% increased Damage with Ambushing Skills"] = { { { name = "Damage", type = "INC", value = 20 } }, "  with Ambushing Skills " },
			["12% increased Impale Magnitude"] = { { }, " Impale Magnitude " },
			["Non-Instant Skills with Cooldowns have +1 Cooldown Use"] = { nil, "Non-Instant Skills with Cooldowns have +1 Cooldown Use " },
			-- two of a passive's lines joined
			["8% increased Damage with Ambushing Skills +2 to Maximum Darkness"] = { { { name = "Damage", type = "INC", value = 8 } }, "  with Ambushing Skills +2 to Maximum Darkness " },
			-- upstream reads all of it
			["30% increased Damage with Ambushing Skills"] = { read, nil },
			-- no pattern matches
			["+10 to maximum Life"] = { read, nil },
			["Some line nothing reads"] = { nil, "Some line nothing reads " },
		}
		LoadModule("Ext/Fixes/Fixes").ModCacheLoaded(cache)
		local left = { }
		for line in pairs(cache) do
			table.insert(left, line)
		end
		table.sort(left)
		assert.are.same({ "+10 to maximum Life", "20% increased Damage with Ambushing Skills", "30% increased Damage with Ambushing Skills", "Some line nothing reads" }, left)
	end)

	it("reads the lines it didn't read before", function()
		assert.are.equal("Damage:INC", names(parse("20% increased Damage with Ambushing Skills")))
		assert.are.equal("AdditionalCooldownUses:BASE", names(parse("Non-Instant Skills with Cooldowns have +1 Cooldown Use")))
		assert.are.equal("ImpaleEffect:INC", names(parse("15% increased Impale Magnitude")))
		assert.are.equal("RageEffect:MORE", names(parse("30% less effects of Rage")))
		assert.are.equal("Accuracy:MORE,Evasion:MORE,CritChance:INC", names(parse("You have Stolen Sight while a Blinded enemy is in your Presence")))
		assert.are.equal("Ward:BASE", names(parse("+1 to maximum Runic Ward per 5 Armour and Evasion on Equipped Body Armour")))
		assert.are.equal("Ward:BASE", names(parse("+2 to maximum Runic Ward per 5 Energy Shield on Equipped Body Armour")))
		assert.are.equal("ColdCanIgnite:FLAG", names(parse("Cold Damage from Hits also Contributes to Flammability and Ignite Magnitudes")))
		assert.are.equal("LightningCannotShock:FLAG", names(parse("Lightning damage from Hits does not Contribute to Shock Chance")))
		assert.are.equal("LifeLossPrevented:BASE", names(parse("Prevent 0.5% of Life Loss from Hits per Rage, up to a maximum of 50%, then lose that much Life over 4 seconds")))
		assert.are.equal("ChainChance:BASE", names(parse("Projectiles have 50% additional chance to Chain")))
		assert.are.equal("EnemyModifier:LIST", names(parse("Intimidate enemies in your Presence on kill")))
		assert.are.equal(9, #parse("Gain 1 Killstreak per Power of slain enemies"))
		-- Headings and choices: read, with nothing to calculate
		assert.are.equal(0, #parse("You discovered Maligaro's Workshop and stole the Black Venom, granting:"))
		assert.are.equal(0, #parse("Select a Warband to reveal new Passive Skills"))
	end)

	describe("Assassin", function()
		before_each(function()
			selectAscendancy("Shadow", "Assassin")
		end)

		it("Ambush Damage applies to Ambushing Attacks, set in the Configuration", function()
			assert.is_false(shown("conditionInStealth"))
			local env = allocate("Assassin", "Ambush Damage")
			assert.is_true(shown("conditionInStealth"))
			local attackCfg = { skillTypes = { [SkillType.Attack] = true } }
			assert.are.equal(0, env.player.modDB:Sum("INC", attackCfg, "Damage"))
			env = setConfig("conditionInStealth", true)
			assert.are.equal(20, env.player.modDB:Sum("INC", attackCfg, "Damage"))
		end)

		it("Soul Collector gives Killstreak's milestones for the Killstreak set in the Configuration", function()
			build.configTab.input.customMods = "+1000 to Evasion Rating\n+100 to maximum Energy Shield"
			assert.is_false(shown("multiplierKillstreak"))
			local env = allocate("Assassin", "Soul Collector")
			assert.is_true(shown("multiplierKillstreak"))
			local evasion, energyShield = env.player.output.Evasion, env.player.output.EnergyShield
			assert.are.equal(1, env.player.modDB:More(nil, "Evasion"))

			env = setConfig("multiplierKillstreak", 24)
			assert.are.equal(evasion, env.player.output.Evasion)
			env = setConfig("multiplierKillstreak", 25)
			assert.are.equal(1.15, env.player.modDB:More(nil, "Evasion"))
			assert.are.equal(1.15, env.player.modDB:More(nil, "EnergyShield"))
			assert.is_true(env.player.output.Evasion > evasion)
			assert.is_true(env.player.output.EnergyShield > energyShield)
			assert.are.equal(0, env.player.modDB:Sum("INC", nil, "Speed"))

			env = setConfig("multiplierKillstreak", 250)
			assert.are.equal(8, env.player.modDB:Sum("INC", nil, "Speed"))
			assert.is_false(env.player.modDB:Flag(nil, "CanCull") or false)

			-- 1000: Culling Strike against Unique enemies (the enemy is a boss by default)
			env = setConfig("multiplierKillstreak", 1000)
			assert.is_true(env.player.modDB:Flag(nil, "CanCull"))
			assert.are.equal(100, env.player.modDB:Sum("INC", nil, "CullPercent"))
		end)

		it("Soul Collector's 400 milestone Intimidates enemies when you have Killed Recently", function()
			allocate("Assassin", "Soul Collector")
			local env = setConfig("multiplierKillstreak", 400)
			assert.is_false(env.enemy.modDB:Flag(nil, "Condition:Intimidated") or false)
			env = setConfig("conditionKilledRecently", true)
			assert.is_true(env.enemy.modDB:Flag(nil, "Condition:Intimidated"))
		end)
	end)

	describe("Infiltrator", function()
		before_each(function()
			selectAscendancy("Shadow", "Infiltrator")
		end)

		it("Stolen Sight gives its buff while the enemy is Blinded", function()
			local env = allocate("Infiltrator", "Stolen Sight")
			assert.are.equal(1, env.player.modDB:More(nil, "Accuracy"))
			env = setConfig("conditionEnemyBlinded", true)
			assert.are.equal(1.2, env.player.modDB:More(nil, "Accuracy"))
			assert.are.equal(1.2, env.player.modDB:More(nil, "Evasion"))
			assert.are.equal(30, env.player.modDB:Sum("INC", nil, "CritChance"))
		end)

		it("Expert Planning gives Non-Instant Skills with Cooldowns a Cooldown Use", function()
			local env = allocate("Infiltrator", "Expert Planning")
			local modDB = env.player.modDB
			assert.are.equal(1, modDB:Sum("BASE", { skillTypes = { [SkillType.Cooldown] = true } }, "AdditionalCooldownUses"))
			assert.are.equal(0, modDB:Sum("BASE", { skillTypes = { [SkillType.Cooldown] = true, [SkillType.Instant] = true } }, "AdditionalCooldownUses"))
			assert.are.equal(0, modDB:Sum("BASE", { skillTypes = { } }, "AdditionalCooldownUses"))
		end)

		it("Impale Effect increases Impale Magnitude", function()
			local env = allocate("Infiltrator", "Impale Effect")
			assert.is_true(env.player.modDB:Sum("INC", nil, "ImpaleEffect") >= 15)
		end)

		it("Target: Cadigan's Forge gives Runic Ward for the Body Armour's defences", function()
			build.itemsTab:CreateDisplayItemFromRaw("Rarity: NORMAL\nChain Mail\nQuality: 0")
			build.itemsTab:AddDisplayItem()
			local env = allocate("Infiltrator", "Target: Cadigan's Forge")
			local output = env.player.output
			local fromArmourAndEvasion = math.floor((output["ArmourOnBody Armour"] + output["EvasionOnBody Armour"]) / 5)
			assert.is_true(fromArmourAndEvasion > 0)
			assert.are.equal(fromArmourAndEvasion, env.player.modDB:Sum("BASE", nil, "Ward"))
		end)
	end)

	describe("Master at Arms", function()
		before_each(function()
			selectAscendancy("Duelist", "Master at Arms")
		end)

		it("Restraint prevents Life Loss per Rage and lessens Rage's effects", function()
			local env = allocate("Master at Arms", "Defensive Styles", "Restraint")
			assert.are.equal(-30, env.player.modDB:Sum("MORE", nil, "RageEffect"))
			env.player.modDB.multipliers["Rage"] = 30
			assert.are.equal(15, env.player.modDB:Sum("BASE", nil, "LifeLossPrevented"))
			env.player.modDB.multipliers["Rage"] = 200
			assert.are.equal(50, env.player.modDB:Sum("BASE", nil, "LifeLossPrevented"))
		end)

		it("Weapon Mastery: Bombardment gives Projectiles a chance to Chain", function()
			local env = allocate("Master at Arms", "Weapon Mastery: Bombardment")
			assert.are.equal(50, env.player.modDB:Sum("BASE", { flags = ModFlag.Projectile }, "ChainChance"))
			assert.are.equal(0, env.player.modDB:Sum("BASE", { flags = 0 }, "ChainChance"))
		end)

		it("Weapon Mastery: Determination Intimidates enemies when you have Killed Recently", function()
			local env = allocate("Master at Arms", "Weapon Mastery: Determination")
			assert.is_false(env.enemy.modDB:Flag(nil, "Condition:Intimidated") or false)
			env = setConfig("conditionKilledRecently", true)
			assert.is_true(env.enemy.modDB:Flag(nil, "Condition:Intimidated"))
		end)

		it("The Storm Lord's Lightning damage doesn't Shock", function()
			-- Since PoB 0.26.0 the tree offers it only with the Brinerot option of Lessons in War
			allocate("Master at Arms", "Lessons in War", "Brinerot")
			local env = allocate("Master at Arms", "The Storm Lord")
			assert.is_true(env.player.modDB:Flag(nil, "LightningCannotShock"))
		end)
	end)
end)
