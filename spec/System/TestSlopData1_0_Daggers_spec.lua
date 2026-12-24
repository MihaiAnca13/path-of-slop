-- Path of Slop #59: the Shadow's 1.0 dagger skills calculate as the game's 1.0.0 text says (poe2db.tw), with the
-- stats the 1.0 export left unmapped (Ext/Fixes/Skills1_0/Daggers.lua) and the Configuration options for Ambushing,
-- Darkness and Engulfed in Darkness (Ext/Fixes/Daggers1_0.lua). The owner's test build, an Assassin with poison
-- daggers (spec/System/fixtures/Slop1_0/assassin_poison_daggers.xml), keeps its Viper Strike numbers.
describe("1.0 dagger skills", function()
	local FIXTURE = "../spec/System/fixtures/Slop1_0/assassin_poison_daggers.xml"
	-- A Skinning Knife with "Adds 6 to 11 Physical Damage": 14 to 32 Physical Damage on its sheet
	local KNIFE = "Rarity: Magic\nSkinning Knife\nQuality: 0\nAdds 6 to 11 Physical Damage"

	local function near(expected, actual, what)
		assert.is_number(actual, what)
		assert.is_true(math.abs(expected - actual) <= 0.01 * math.max(1, math.abs(expected)) / 100, tostring(what) .. ": " .. tostring(actual) .. " is not " .. tostring(expected))
	end

	-- Calculates the build as a frame of PoB's window does, and fails on the error PoB caught, if any
	local function calculate()
		build.buildFlag = true
		runCallback("OnFrame")
		local err = launch.promptMsg
		launch.promptMsg = nil
		assert.is_nil(err)
		return build.calcsTab.mainEnv.player
	end

	-- A build with a Skinning Knife in each hand, against an enemy that doesn't reduce the damage
	local function dualKnives()
		newBuild()
		build.characterLevel = 65
		build.characterLevelAutoMode = false
		for _ = 1, 2 do
			build.itemsTab:CreateDisplayItemFromRaw(KNIFE)
			build.itemsTab:AddDisplayItem()
		end
		build.configTab.input.enemyIsBoss = "None"
		build.configTab.input.enemyArmour = 0
		build.configTab.input.enemyEvasion = 0
		build.configTab:BuildModList()
	end

	-- Makes the group pasted from text the build's only and main group, using stat set statSet of its skill
	local function useSkill(text, statSet)
		wipeTable(build.skillsTab.socketGroupList)
		build.skillsTab:PasteSocketGroup(text)
		build.mainSocketGroup = 1
		local gem = build.skillsTab.socketGroupList[1].gemList[1]
		if statSet then
			local id = gem.gemData.grantedEffect.id
			gem.statSet = { [id] = statSet }
			gem.statSetCalcs = { [id] = statSet }
		end
		build.skillsTab:ProcessSocketGroup(build.skillsTab.socketGroupList[1])
		return calculate()
	end

	local function setConfig(values)
		for var, value in pairs(values) do
			build.configTab.input[var] = value
		end
		build.configTab:BuildModList()
		return calculate()
	end

	local function more(player, stat, keywordFlags)
		local skill = player.mainSkill
		local cfg = copyTable(skill.skillCfg, true)
		cfg.keywordFlags = bit.bor(cfg.keywordFlags or 0, keywordFlags or 0)
		return skill.skillModList:More(cfg, stat)
	end

	before_each(function()
		if not data.gems["Metadata/Items/Gems/SkillGemViperStrike"] then
			pending("PoB has no 1.0 data")
		end
	end)

	-- The main hand's physical hit: before the enemy's defences (the base, unrounded) and after (rounded, as the sheet)
	local function physical(player, min, max, baseMin, baseMax, what)
		local hand = player.output.MainHand
		near(baseMin, hand.PhysicalMinBase, what .. ", base minimum")
		near(baseMax, hand.PhysicalMaxBase, what .. ", base maximum")
		assert.are.equals(min, hand.PhysicalMin, what .. ", minimum")
		assert.are.equals(max, hand.PhysicalMax, what .. ", maximum")
	end

	it("hits with both daggers and poisons for 4 seconds, two at a time, with Viper Strike", function()
		dualKnives()
		local item = build.itemsTab.items[build.itemsTab.slots["Weapon 1"].selItemId]
		assert.are.equals(14, item.weaponData[1].PhysicalMin)
		assert.are.equals(32, item.weaponData[1].PhysicalMax)
		local player = useSkill("Viper Strike 15/0  1")
		local skill = player.mainSkill
		assert.are.equals("ViperStrikePlayer", skill.activeEffect.grantedEffect.id)
		assert.is_true(skill.activeEffect.statSet.skillFlags.attack)
		assert.is_true(skill.activeEffect.statSet.skillFlags.melee)
		-- "Both weapons Hit separately while Dual Wielding"
		assert.is_truthy(skill.skillData.doubleHitsWhenDualWielding)
		local out = player.output
		assert.is_not_nil(out.OffHand)
		-- Level 15: "Attack Damage: 159% of base", "30% less Damage while Dual Wielding". 14 to 32 x 1.59 = 22.26 to
		-- 50.88, x 0.7 = 15.58 to 35.62 for each weapon
		near(0.7, more(player, "Damage"), "less damage while dual wielding")
		physical(player, 16, 36, 22.26, 50.88, "Viper Strike")
		assert.are.equals(16, out.OffHand.PhysicalMin)
		assert.are.equals(36, out.OffHand.PhysicalMax)
		-- "120% more Magnitude of Poison inflicted" at level 15
		near(2.2, more(player, "AilmentMagnitude", KeywordFlag.Poison), "poison magnitude")
		near(2.2, out.PoisonMagnitudeEffect, "poison magnitude")
		-- 1.0's Poison lasts 4 seconds; "Targets can be affected by +1 Poisons from this Skill at the same time while
		-- you are Dual Wielding": two, as a target can have one Poison from a skill
		near(4, out.PoisonDuration, "poison duration")
		assert.are.equals(2, out.PoisonStacksMax)
	end)

	it("fires 35% more Ethereal Knives while dual wielding", function()
		dualKnives()
		local player = useSkill("Ethereal Knives 1/0  1")
		near(1.35, more(player, "ProjectileCount"), "more projectiles")
		local dualWielding = player.output.ProjectileCount
		build.itemsTab.slots["Weapon 2"]:SetSelItemId(0)
		build.itemsTab:PopulateSlots()
		player = calculate()
		local oneKnife = player.output.ProjectileCount
		near(1.35 * oneKnife, dualWielding, "projectiles while dual wielding")
	end)

	it("throws a Whirling Blade more for each Darkness an Ambush expends", function()
		dualKnives()
		-- "Fires 20 Projectiles", "Fires 35% more Projectiles while Dual Wielding"
		local player = useSkill("Whirling Blades 20/0  1")
		near(20 * 1.35, player.output.ProjectileCount, "projectiles")
		-- Darkness counts only when Ambushing
		player = setConfig({ multiplierDarknessExpended = 10 })
		near(20 * 1.35, player.output.ProjectileCount, "projectiles, not Ambushing")
		-- "Fires 1 additional Projectiles per Darkness expended when Ambushing"
		player = setConfig({ conditionAmbushing = true })
		near((20 + 10) * 1.35, player.output.ProjectileCount, "projectiles, Ambushing with 10 Darkness")
	end)

	it("Ambushes with Blade of Night's second part, Darkness adding 2% more damage for each", function()
		dualKnives()
		-- "Attack Damage: 172% of base" at level 20
		local player = useSkill("Blade of Night 20/0  1", 1)
		physical(player, 24, 55, 24.08, 55.04, "Blade of Night")
		assert.is_falsy((player.mainSkill.skillModList:Flag(player.mainSkill.skillCfg, "Condition:Ambushing")))
		-- Darkness is only expended by Ambushing Attacks
		player = setConfig({ multiplierDarknessExpended = 30 })
		near(1, more(player, "Damage"), "no Darkness without Ambushing")
		setConfig({ multiplierDarknessExpended = 0 })

		-- The Ambush: "35% less Damage", "Both weapons Hit separately while Dual Wielding"
		player = useSkill("Blade of Night 20/0  1", 2)
		local skill = player.mainSkill
		assert.are.equals(2, skill.activeEffect.statSet.index)
		assert.is_true(skill.skillModList:Flag(skill.skillCfg, "Condition:Ambushing"))
		assert.is_truthy(skill.skillData.doubleHitsWhenDualWielding)
		near(0.65, more(player, "Damage"), "Ambush damage")
		physical(player, 16, 36, 24.08, 55.04, "Blade of Night's Ambush")
		-- 30 Darkness, the default maximum: 60% more
		player = setConfig({ multiplierDarknessExpended = 30 })
		near(0.65 * 1.6, more(player, "Damage"), "Ambush damage with 30 Darkness")
		assert.are.equals(25, player.output.MainHand.PhysicalMin)
		assert.are.equals(57, player.output.MainHand.PhysicalMax)
	end)

	it("blinds an enemy Engulfed in Darkness", function()
		dualKnives()
		useSkill("Blade of Night 20/0  1")
		assert.is_falsy((build.calcsTab.mainEnv.enemy.modDB:Flag(nil, "Condition:Blinded")))
		setConfig({ conditionEnemyEngulfedInDarkness = true })
		local enemy = build.calcsTab.mainEnv.enemy
		assert.is_true(enemy.modDB:Flag(nil, "Condition:EngulfedInDarkness"))
		assert.is_true(enemy.modDB:Flag(nil, "Condition:Blinded"))
	end)

	it("chains Cobra Lash 6 more times after Hitting a Poisoned target", function()
		dualKnives()
		local player = useSkill("Cobra Lash 20/0  1")
		local chains = player.output.ChainMax
		-- "Chains +(4-6) times after Hitting a Poisoned target": 6 at level 20 (1.0 had it when Ambushing)
		player = setConfig({ conditionEnemyPoisoned = true })
		assert.are.equals(chains + 6, player.output.ChainMax)
		player = setConfig({ conditionAmbushing = true, multiplierDarknessExpended = 10 })
		near(1.2, more(player, "Damage"), "10 Darkness")
	end)

	it("adds Jagged Edge's damage per shard to melee attacks", function()
		dualKnives()
		wipeTable(build.skillsTab.socketGroupList)
		build.skillsTab:PasteSocketGroup("Jagged Edge 20/0  1")
		build.skillsTab:PasteSocketGroup("Viper Strike 15/0  1")
		build.mainSocketGroup = 2
		-- Level 20: "3 to 4 added Physical Damage with Melee Attacks per Shard", "Maximum 21 shards".
		local player = calculate()
		assert.are.equals("ViperStrikePlayer", player.mainSkill.activeEffect.grantedEffect.id)
		physical(player, 16, 36, 22.26, 50.88, "no shards")
		player = setConfig({ jaggedEdgeShards = 21 })
		physical(player, 86, 129, (14 + 63) * 1.59, (32 + 84) * 1.59, "21 shards")
		player = setConfig({ jaggedEdgeShards = 5 })
		physical(player, 32, 58, (14 + 15) * 1.59, (32 + 20) * 1.59, "5 shards")
		player = setConfig({ jaggedEdgeShards = 0 })
		physical(player, 16, 36, 22.26, 50.88, "no shards")
		-- No more than the maximum
		player = setConfig({ jaggedEdgeShards = 50 })
		physical(player, 86, 129, (14 + 63) * 1.59, (32 + 84) * 1.59, "50 shards")
	end)

	it("adds Whispers of the Damned's chaos damage to Empowered attacks", function()
		dualKnives()
		wipeTable(build.skillsTab.socketGroupList)
		build.skillsTab:PasteSocketGroup("Whispers of the Damned 20/0  1")
		build.skillsTab:PasteSocketGroup("Viper Strike 15/0  1")
		build.mainSocketGroup = 2
		local player = calculate()
		local skill = player.mainSkill
		assert.are.equals(0, skill.skillModList:Sum("BASE", skill.skillCfg, "DamageGainAsChaos"))
		-- "Empowered Attacks Gain 49% of damage as extra Chaos damage" at level 20: 15.58 to 35.62 x 0.49
		player = setConfig({ conditionEmpowered = true })
		skill = player.mainSkill
		assert.are.equals(49, skill.skillModList:Sum("BASE", skill.skillCfg, "DamageGainAsChaos"))
		assert.are.equals(8, player.output.MainHand.ChaosMin)
		assert.are.equals(17, player.output.MainHand.ChaosMax)
	end)

	it("widens Pestilent Volley's explosion in a Poisoned target", function()
		dualKnives()
		-- "Explosion radius is 0.6 metres, +1 metre if lodged in a Poisoned target"
		local player = useSkill("Pestilent Volley 20/0  1")
		assert.are.equals(6, player.output.AreaOfEffectRadius)
		player = setConfig({ conditionEnemyPoisoned = true })
		assert.are.equals(16, player.output.AreaOfEffectRadius)
	end)

	it("shows each Configuration option for its skills", function()
		local configSettings = LoadModule("Modules/ConfigOptions")
		local count = 0
		for _, option in ipairs(configSettings) do
			if option.var == "conditionAmbushing" then
				count = count + 1
			end
		end
		-- #66's "Is the Attack Ambushing?", once
		assert.are.equals(1, count)
		local function shown(var)
			return build.configTab.varControls[var]:IsShown()
		end
		dualKnives()
		useSkill("Viper Strike 15/0  1")
		assert.is_true(shown("multiplierDarknessExpended"))
		assert.is_false(shown("jaggedEdgeShards"))
		assert.is_false(shown("conditionEnemyEngulfedInDarkness"))
		-- Nothing of Viper Strike's depends on Ambushing, until the Darkness does
		assert.is_false(shown("conditionAmbushing"))
		setConfig({ multiplierDarknessExpended = 30 })
		assert.is_true(shown("conditionAmbushing"))
		setConfig({ multiplierDarknessExpended = 0 })
		useSkill("Blade of Night 20/0  1")
		assert.is_true(shown("conditionEnemyEngulfedInDarkness"))
		useSkill("Cobra Lash 20/0  1")
		assert.is_true(shown("conditionAmbushing"))
		useSkill("Jagged Edge 20/0  1")
		assert.is_true(shown("jaggedEdgeShards"))
	end)

	-- The owner's test build: GuyThatDies' "[1.0] The ULTIMATE Shadow Leveling Build", the Act 5-6 variant, at character
	-- level 65 with level 15 gems. Its numbers are PoB's breakdown, worked out by hand below; they change only when a
	-- calculation of the build changes.
	it("keeps the Assassin poison daggers build's Viper Strike", function()
		local f = io.open(FIXTURE)
		local xml = f:read("*a")
		f:close()
		loadBuildFromXML(xml, "Assassin poison daggers")
		build.configTab.input.jaggedEdgeShards = 16
		build.configTab:BuildModList()
		local player = calculate()
		assert.are.equals("Assassin", build.spec.curAscendClassName)
		assert.are.equals("1_0", build.spec.treeVersion)
		local skill = player.mainSkill
		assert.are.equals("ViperStrikePlayer", skill.activeEffect.grantedEffect.id)
		assert.are.equals(15, skill.activeEffect.level)
		-- 14 to 32 from the knife; 36 to 59 added: gloves 2 to 5, two rings 1 to 3, Jagged Edge level 15 at its
		-- maximum 16 shards, 2 to 3 each. x 1.59 (Viper Strike level 15)
		near((14 + 36) * 1.59, player.output.MainHand.PhysicalMinBase, "base minimum")
		near((32 + 59) * 1.59, player.output.MainHand.PhysicalMaxBase, "base maximum")
		-- Poison: 4 seconds x 1.128 (41% increased duration, 20% less from Escalating Poison) / 1.25 (25% faster)
		near(4 * 1.41 * 0.8 / 1.25, player.output.PoisonDuration, "poison duration")
		-- One Poison, +1 from Escalating Poison, +1 from Viper Strike while dual wielding, +1 from Building Toxins
		assert.are.equals(4, player.output.PoisonStacksMax)
		-- 120% more from Viper Strike, 75% more from Deadly Poison I
		near(2.2 * 1.75, more(player, "AilmentMagnitude", KeywordFlag.Poison), "poison magnitude")
		-- 213% increased Magnitude of Poison from the tree
		near(3.13 * 2.2 * 1.75, player.output.PoisonMagnitudeEffect, "poison magnitude effect")
		-- The hit, against the build's enemy (a boss) with no armour: 79.5 to 144.7 x 3.51 (251% increased Damage from
		-- the tree) x 0.782 (Concentrated Area 30% more, Deadly Poison I 25% less, Viper Strike 30% less while dual
		-- wielding, the Assassin's 15% more against Unique enemies; PoB rounds each step to two decimals)
		player = setConfig({ enemyArmour = 0, enemyEvasion = 0 })
		assert.are.equals(218, player.output.MainHand.PhysicalMin)
		assert.are.equals(397, player.output.MainHand.PhysicalMax)
	end)
end)
