-- Path of Slop #66
--
-- Module: ConfigOptions1_0
-- Configuration options for conditions of the 1.0 ascendancies' passives that upstream's options don't cover
-- (upstream's 1.0 ones, "Are you in Stealth?" and the like, came with PoB 0.25.0). Modules/ConfigOptions.lua calls
-- this with its list of options; the new ones go into "When In Combat", after upstream's Stealth options.
-- The patterns that use them are in Ext/Fixes/ModParser1_0.lua. Take an option out when upstream adds its own for
-- the same condition, and change the pattern to upstream's name for it.
--
return function(configSettings)
	local options = {
		{ var = "conditionAmbushing", type = "check", label = "Is the Attack Ambushing?", ifCond = "Ambushing", tooltip = "An Attack is Ambushing if you use it while in Stealth and it breaks Stealth.", apply = function(val, modList, enemyModList)
			modList:NewMod("Condition:Ambushing", "FLAG", true, "Config", { type = "Condition", var = "Combat" })
		end },
		{ var = "multiplierKillstreak", type = "count", label = "Killstreak:", ifMult = "Killstreak", tooltip = "Killstreak grows with every enemy you kill in an area, and falls back to its highest milestone\nafter 8 seconds without a kill. The milestones PoB calculates:\n25: 15% more Evasion and Energy Shield\n100: Gain 5 Life on Opening Blow\n250: 8% increased Skill Speed\n400: Intimidate enemies in your Presence on kill (when you have Killed Recently)\n1000: Culling Strike against Unique Enemies, with 100% increased Culling Strike Threshold", apply = function(val, modList, enemyModList)
			modList:NewMod("Multiplier:Killstreak", "BASE", val, "Config", { type = "Condition", var = "Combat" })
		end },
	}

	-- After upstream's Stealth options if they are there, otherwise at the top of "When In Combat"
	local at
	for index, option in ipairs(configSettings) do
		if option.var == "conditionStealthBrokenRecently" then
			at = index + 1
			break
		elseif option.section == "When In Combat" and not at then
			at = index + 1
		end
	end
	at = at or #configSettings + 1
	for offset, option in ipairs(options) do
		table.insert(configSettings, at + offset - 1, option)
	end

	-- Skill Options: Orb of Storms (1.0). Its bolts fire on its own timer and when you cast a Spell near it.
	-- Coursing Current triggers a chaining projectile when the supported skill Shocks or Electrocutes; leave its rate
	-- at 0 to estimate it from the supported skill's hits and chance to Shock.
	local skillOptions = {
		{ label = "Orb of Storms:", ifSkill = "Orb of Storms" },
		{ var = "orbOfStormsCastsPerSecond", type = "float", label = "Spells cast per second near the Orb:", ifSkill = "Orb of Storms", tooltip = "Each Spell cast near an Orb of Storms fires one bolt from every active Orb.\nEnter the cast rate of the other Spells you cast beside the Orb; the Orb also fires every 4 seconds, stops after 6 bolts, and lasts 12 seconds (before modifiers).\nIts own cast time is counted when an expired Orb is replaced.", apply = function(val, modList, enemyModList)
			modList:NewMod("Multiplier:OrbOfStormsCastsPerSecond", "BASE", math.max(val or 0, 0), "Config")
		end },
		{ label = "Coursing Current:", ifGemFamily = "Coursing Current" },
		{ var = "coursingCurrentTriggerRate", type = "float", label = "Shock or Electrocute triggers per second (0 = estimate):", ifGemFamily = "Coursing Current", tooltip = "Coursing Current triggers when the supported skill Shocks or Electrocutes a target, and its projectiles only collide with Drenched targets.\nAt 0, its trigger rate is estimated from the supported skill's hit rate and chance to Shock; tick \"Is the enemy Drenched?\" under For Effective DPS to include Drenched's 50% more Shock chance.\nEnter a rate to include Electrocute triggers or your own observed uptime." },
	}
	for index, option in ipairs(configSettings) do
		if option.section == "When In Combat" then
			for offset, newOption in ipairs(skillOptions) do
				table.insert(configSettings, index + offset - 1, newOption)
			end
			break
		end
	end

	-- Drenched (1.0): hits against Drenched enemies have 50% more chance to Shock and 25% more Freeze buildup.
	local effectiveOptions = {
		{ var = "conditionEnemyDrenched", type = "check", label = "Is the enemy Drenched?", tooltip = "Drenched makes hits against the target have 50% more chance to Shock and 25% more Freeze buildup.\nThunderstorm Drenches enemies in its storm; Tasalio's Charge's explosion Drenches on hit.", apply = function(val, modList, enemyModList)
			modList:NewMod("EnemyShockChance", "MORE", 50, "Drenched")
			modList:NewMod("EnemyFreezeBuildup", "MORE", 25, "Drenched")
			enemyModList:NewMod("Condition:Drenched", "FLAG", true, "Config")
		end },
	}
	for index, option in ipairs(configSettings) do
		if option.section == "Enemy Stats" then
			for offset, newOption in ipairs(effectiveOptions) do
				table.insert(configSettings, index + offset - 1, newOption)
			end
			break
		end
	end
end
