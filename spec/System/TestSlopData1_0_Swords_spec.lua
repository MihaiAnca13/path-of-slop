-- Path of Slop #61: the Duelist's 1.0 sword skills calculate as the game's gem text says.
--
-- The build, fixtures/SlopData1_0/duelist_swords.xml, has every sword skill at gem level 20, quality 0, one group
-- each. Weapon set 1 is two plain Machetes (58 to 87 Physical damage, 1.35 attacks per second), weapon set 2 a plain
-- Claymore (67 to 91, 1.2) for Blade Plunge and Worldcutter, which need a two-handed sword. No passives, no supports,
-- no Critical Hits, an enemy without armour or evasion: a Hit is the weapon's damage times the skill's Attack
-- Damage, rounded. The Attack Damage and the other numbers are the gems' level 20 values on poe2db.tw.
describe("1.0 sword skills", function()
	local FIXTURE = "../spec/System/fixtures/SlopData1_0/duelist_swords.xml"
	local fixtureXml

	setup(function()
		local file = io.open(FIXTURE, "r")
		fixtureXml = file:read("*a")
		file:close()
	end)

	before_each(function()
		loadBuildFromXML(fixtureXml, "Duelist swords")
	end)

	local function calculateFrame()
		build.buildFlag = true
		runCallback("OnFrame")
		local err = launch.promptMsg
		launch.promptMsg = nil
		assert.is_nil(err)
	end

	-- Makes the group with this label the main skill, with its active skill and stat set chosen, and calculates. The
	-- build's buffs and Intimidate would change every skill's numbers, so the other skills' groups are disabled, except
	-- those named in options.with.
	local function calculate(label, options)
		options = options or { }
		local with = { }
		for _, other in ipairs(options.with or { }) do
			with[other] = true
		end
		local main
		for index, socketGroup in ipairs(build.skillsTab.socketGroupList) do
			if socketGroup.label == label then
				main = index
				socketGroup.enabled = true
			elseif socketGroup.label ~= "" then
				socketGroup.enabled = with[socketGroup.label] or false
			end
		end
		assert.is_not_nil(main, label)
		local socketGroup = build.skillsTab.socketGroupList[main]
		build.mainSocketGroup = main
		socketGroup.mainActiveSkill = options.skill or 1
		socketGroup.gemList[1].skillStageCount = options.stages
		calculateFrame()
		if options.set then
			local grantedEffect = socketGroup.displaySkillList[socketGroup.mainActiveSkill].activeEffect.grantedEffect
			socketGroup.gemList[1].statSet = { [grantedEffect.id] = options.set }
			calculateFrame()
		end
		local mainSkill = build.calcsTab.mainEnv.player.mainSkill
		return build.calcsTab.mainOutput, mainSkill.skillFlags or mainSkill.activeEffect.statSet.skillFlags
	end

	-- tolerance: 0.01 by default; 0.05 for a number the game shows with one decimal
	local function near(expected, actual, what, tolerance)
		assert.is_true(actual ~= nil and math.abs(expected - actual) < (tolerance or 0.01), ("%s: %s is not %s"):format(what, tostring(actual), tostring(expected)))
	end

	-- The main hand's damage of one type
	local function hit(output, damageType, min, max)
		near(min, output.MainHand[damageType .. "Min"], damageType .. " minimum")
		near(max, output.MainHand[damageType .. "Max"], damageType .. " maximum")
	end

	it("calculates every stat set of every sword skill", function()
		local labels = { }
		for _, socketGroup in ipairs(build.skillsTab.socketGroupList) do
			if socketGroup.label ~= "" then
				table.insert(labels, socketGroup.label)
			end
		end
		assert.are.equal(23, #labels)
		for _, label in ipairs(labels) do
			calculate(label)
			local socketGroup = build.skillsTab.socketGroupList[build.mainSocketGroup]
			for skillIndex, activeSkill in ipairs(socketGroup.displaySkillList) do
				for setIndex in ipairs(activeSkill.activeEffect.grantedEffect.statSets) do
					calculate(label, { skill = skillIndex, set = setIndex })
				end
			end
		end
	end)

	it("Bloodied Blade: two Strikes, three while dual wielding, and the explosion", function()
		-- Strikes: Attack Damage 187%, two Strikes per use, "an additional main hand Hit while Dual Wielding"
		local output, flags = calculate("Bloodied Blade", { set = 1 })
		hit(output, "Physical", 108, 163)
		assert.is_true(flags.melee)
		near(output.AverageDamage * output.Speed * 3, output.TotalDPS, "DPS")
		-- Explosion: Attack Damage 265%, inflicts Bleeding, once per Parried target
		output, flags = calculate("Bloodied Blade", { set = 2 })
		hit(output, "Physical", 154, 231)
		assert.is_true(flags.area)
		near(100, output.BleedChance, "bleed chance")
	end)

	it("Charged Slash: the Readied Spin's projectiles are lightning and not melee", function()
		-- Projectiles: Attack Damage 187%, all of it Lightning, 5 Projectiles that Chain 3 times, at the Readied Spin's
		-- 40% less Attack Speed
		local output, flags = calculate("Charged Slash", { set = 3 })
		hit(output, "Lightning", 108, 163)
		near(0, output.MainHand.PhysicalMax, "Physical maximum")
		assert.is_true(flags.projectile)
		assert.is_falsy(flags.melee)
		near(5, output.ProjectileCount, "projectiles")
		near(3, output.ChainMax, "chains")
		near(1.35 * 0.6, output.Speed, "attack speed")
	end)

	it("Engage: the stab while dual wielding, and the explosion on a Parried enemy", function()
		-- Stab: Attack Damage 187%, 35% less damage while dual wielding (active_skill_damage_+%_final_while_dual_wielding)
		local output = calculate("Engage", { set = 1 })
		hit(output, "Physical", 70, 106)
		-- Explosion: Attack Damage 367%, "Explosion radius is 2 metres"
		output = calculate("Engage", { set = 2 })
		hit(output, "Physical", 213, 319)
		near(2, output.AreaOfEffectRadiusMetres, "radius")
	end)

	it("Arcane Parry: Arcane Wave isn't based on the weapon's damage", function()
		-- "(12-94) to (18-141) base Physical Damage", Attack Damage 398% at level 20: 94 to 141 times 3.98
		local shield = new("Item"):Item("New Item\nSplintered Tower Shield")
		build.itemsTab:AddItem(shield, true)
		build.itemsTab.slots["Weapon 2"]:SetSelItemId(shield.id)
		local output = calculate("Arcane Parry", { skill = 2 })
		near(374, output.PhysicalMin, "Physical minimum")
		near(561, output.PhysicalMax, "Physical maximum")
	end)

	it("Blade Plunge: primed explosions and Blood Ground", function()
		-- Explosion: Attack Damage 120%; "Primed blade explosions deal 150% more damage" and "have +0.4 metres to radius"
		local output = calculate("Blade Plunge", { set = 2 })
		hit(output, "Physical", 201, 273)
		near(1.8, output.AreaOfEffectRadiusMetres, "radius")
		-- Blood Ground: "Deals (34.8-536.9) Physical damage per second"
		output = calculate("Blade Plunge", { set = 4 })
		near(536.9, output.TotalDot, "Blood Ground", 0.05)
	end)

	it("Worldcutter: its own attack time, stages and Blood Ground", function()
		-- Strike: Attack Damage 333%, "Maximum 3 Stages", "150% more Damage per additional Stage", "This Skill has its own
		-- Attack time", "Attack Time: 2.67 sec" (2.666 in the export), not the Claymore's
		local output, flags = calculate("Worldcutter", { set = 1 })
		assert.is_true(flags.multiStage)
		hit(output, "Physical", 223, 303)
		near(1 / 2.666, output.Speed, "attack speed")
		-- At 3 Stages: 300% more, 67 to 91 times 3.33 times 4
		output = calculate("Worldcutter", { set = 1, stages = 3 })
		hit(output, "Physical", 892, 1212)
		-- Blood-Enhanced: 1.0.1 export raises its Physical damage per second (1.0 was 126.3 at level 20)
		output = calculate("Worldcutter", { set = 2 })
		near(176.8667, output.TotalDot, "Blood Ground", 0.05)
	end)

	it("Cyclone and Skewer: both weapons Hit while dual wielding", function()
		-- Cyclone: Attack Damage 72%, "Attack Speed: 330% of base", "While Dual Wielding, both weapons hit with 35% less
		-- attack speed"
		local output = calculate("Cyclone")
		hit(output, "Physical", 42, 63)
		near(1.35 * 3.3 * 0.65, output.Speed, "attack speed")
		near(output.AverageDamage * output.Speed * 2, output.TotalDPS, "DPS")
		-- Skewer: Attack Damage 281%, 30% more damage while dual wielding (active_skill_damage_+%_final_while_dual_wielding)
		output = calculate("Skewer")
		hit(output, "Physical", 212, 318)
	end)

	it("Sand Disks hit every 0.15 seconds", function()
		-- Sand Scour's Sand Disks: Attack Damage 62%, "Disks Hit every 0.15 seconds"
		local output = calculate("Sand Scour", { set = 2 })
		hit(output, "Physical", 36, 54)
		near(output.AverageDamage / 0.15, output.TotalDPS, "DPS")
		-- Worldcutter's Sand-Enhanced sandstorm: Attack Damage 37%, one Hit every 0.15 seconds
		output = calculate("Worldcutter", { set = 3 })
		hit(output, "Physical", 25, 34)
		near(output.AverageDamage / 0.15, output.TotalDPS, "DPS")
	end)

	it("Shock and Awe, Slicing Winds and Intimidate change other skills' Hits", function()
		-- On Bloodied Blade's Strikes, Attack Damage 187%.
		-- Shock and Awe: "Buff grants (1-2) to (28-47) added Attack Lightning damage"
		local output = calculate("Bloodied Blade", { with = { "Shock and Awe" } })
		hit(output, "Physical", 108, 163)
		hit(output, "Lightning", 4, 88)
		-- Slicing Winds: "2 to 4 Added Sword Attack Physical damage per Frenzy Charge Consumed": two charges
		build.configTab.input.useFrenzyCharges = true
		build.configTab.input.overrideFrenzyCharges = 2
		build.configTab:BuildModList()
		output = calculate("Bloodied Blade", { with = { "Slicing Winds" } })
		hit(output, "Physical", 116, 178)
		-- Intimidate: Intimidated enemies take 10% increased damage
		build.configTab.input.useFrenzyCharges = false
		build.configTab:BuildModList()
		output = calculate("Bloodied Blade", { with = { "Intimidate" } })
		assert.is_true(build.calcsTab.mainEnv.enemy.modDB:Flag(nil, "Condition:Intimidated"))
		hit(output, "Physical", 108 * 1.1, 163 * 1.1)
	end)

	it("buffs that deal no damage show none", function()
		-- Seething Metal's buff with Shock and Awe's added damage on: still no Hit
		local output = calculate("Seething Metal", { with = { "Shock and Awe" } })
		near(0, output.AverageHit or 0, "average hit")
	end)
end)
