-- Path of Slop #59: what the Shadow's 1.0 dagger skills need from the player, as Configuration options
--
-- Modules/ConfigOptions.lua calls ConfigOptions() once, through Fixes.ConfigOptions, with its list of options, before
-- it returns the list. Each option goes in after an option of PoB's that it belongs next to, so it shows in the same
-- section.
-- The skills' own data is in Ext/Data1_0/Tune/Daggers.lua.
--
-- Take an option out when upstream adds one for the same thing; take this file out with Ext/Data1_0 when upstream
-- has the 1.0 data.

local Daggers = { }

-- Skills used from Stealth: what Ambushing applies to
local AMBUSHING_SKILLS = { "Shroud", "Viper Strike", "Blade of Night", "Cobra Lash", "Ethereal Knives", "Shadow Assault", "Duplicity", "Viper's Bite", "Whirling Blades", "Shadow Extraction" }

-- Default maximum Darkness. poe2db.tw, Darkness: "The default maximum is 30 Darkness."
local BASE_MAXIMUM_DARKNESS = 30

-- PoB shows an option only when all of its if... rules hold, so each option has one: the skills it is for.
-- "Is the Attack Ambushing?" (conditionAmbushing) is #66's, in Ext/Fixes/ConfigOptions1_0.lua. It shows when a mod
-- of the build depends on Ambushing, as the Darkness below does once it is set.
local OPTIONS = {
	-- When In Combat, after the Ambushing option (or PoB's Stealth options)
	{ after = { "conditionAmbushing", "conditionStealthBrokenRecently" }, options = {
		{ var = "multiplierDarknessExpended", type = "count", label = "Darkness expended when Ambushing:", ifSkill = AMBUSHING_SKILLS, tooltip = "Ambushing Attacks expend all of your Darkness to deal 2% more damage per Darkness expended.\nThe default maximum is "..BASE_MAXIMUM_DARKNESS.." Darkness. Darkness comes from Remnants and from Impaling targets Engulfed in Darkness.\nCounts when the Attack is Ambushing: tick \"Is the Attack Ambushing?\" too.", apply = function(val, modList, enemyModList)
			modList:NewMod("Multiplier:DarknessExpended", "BASE", val, "Config")
			modList:NewMod("Damage", "MORE", 2, "Darkness", ModFlag.Attack, 0, { type = "Multiplier", var = "DarknessExpended" }, { type = "Condition", var = "Ambushing" }, { type = "Condition", var = "Combat" })
		end },
	} },
	-- Skill Options, after PoB's Empowered option
	{ after = { "conditionEmpowered" }, options = {
		{ label = "Jagged Edge:", ifSkill = "Jagged Edge" },
		{ var = "multiplierJaggedEdgeShards", type = "countAllowZero", label = "# of Jagged Edge shards (if not maximum):", ifSkill = "Jagged Edge", tooltip = "Extracting Impales while Jagged Edge is active coats your Melee Weapons in shards.\nEach shard grants added Physical Damage to Melee Attacks.", apply = function(val, modList, enemyModList)
			modList:NewMod("Multiplier:JaggedEdgeShard", "BASE", val, "Config")
			modList:NewMod("Condition:JaggedEdgeShardsSet", "FLAG", true, "Config")
		end },
	} },
	-- For Effective DPS, after PoB's Blind options
	{ after = { "overrideBuffBlinded" }, options = {
		{ var = "conditionEnemyEngulfedInDarkness", type = "check", label = "Is the enemy Engulfed in Darkness?", ifSkill = { "Blade of Night", "Duplicity" }, tooltip = "Engulfed targets are Blinded for as long as they are Engulfed, and explode when they are killed or Immobilised,\nor when the Debuff is Consumed. Impaling an Engulfed target grants 1 Darkness.", apply = function(val, modList, enemyModList)
			enemyModList:NewMod("Condition:EngulfedInDarkness", "FLAG", true, "Config", { type = "Condition", var = "Effective" })
			enemyModList:NewMod("Condition:Blinded", "FLAG", true, "Config", { type = "Condition", var = "Effective" })
		end },
	} },
}

-- Puts the options into PoB's list, after the first of group.after that the list has (at the end if none)
function Daggers.ConfigOptions(configSettings)
	for _, group in ipairs(OPTIONS) do
		local at
		for _, var in ipairs(group.after) do
			for index, option in ipairs(configSettings) do
				if option.var == var then
					at = index + 1
					break
				end
			end
			if at then
				break
			end
		end
		at = at or #configSettings + 1
		for offset, option in ipairs(group.options) do
			table.insert(configSettings, at + offset - 1, option)
		end
	end
end

return Daggers
