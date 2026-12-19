-- Path of Slop #65: Configuration tab options for 1.0 supports whose effect depends on something PoB had no option
-- for. Modules/ConfigOptions.lua calls this with its list of options. Each option shows only while a support in the
-- build uses it (ifCond, ifMult, ifEnemyMult), so builds without these supports see no change.

local configSettings = ...

-- Options for "When In Combat", before the "For Effective DPS" section
local combat = {
	{ var = "conditionHeavyStunnedEnemyRecently", type = "check", label = "Have you Heavy Stunned an enemy Recently?", ifCond = "HeavyStunnedEnemyRecently", tooltip = "Practical Magic and Overpowering Fury grant their Buff on Heavy Stunning an enemy.", apply = function(val, modList, enemyModList)
		modList:NewMod("Condition:HeavyStunnedEnemyRecently", "FLAG", true, "Config", { type = "Condition", var = "Combat" })
	end },
	{ var = "conditionCulledShockedEnemyRecently", type = "check", label = "Culled a ^xADAA47Shocked ^7or Electrocuted enemy Recently?", ifCond = "CulledShockedEnemyRecently", tooltip = "Thrill of the Kill grants its Buff on Culling a Shocked or Electrocuted enemy.", apply = function(val, modList, enemyModList)
		modList:NewMod("Condition:CulledShockedEnemyRecently", "FLAG", true, "Config", { type = "Condition", var = "Combat" })
	end },
	{ var = "conditionKilledIgnitedEnemyRecently", type = "check", label = "Have you killed an ^xB97123Ignited ^7enemy Recently?", ifCond = "KilledIgnitedEnemyRecently", tooltip = "Combustion grants its Buff on killing an Ignited enemy.", apply = function(val, modList, enemyModList)
		modList:NewMod("Condition:KilledIgnitedEnemyRecently", "FLAG", true, "Config", { type = "Condition", var = "Combat" })
	end },
	{ var = "conditionHaveFireInfusion", type = "check", label = "Do you have a ^xB97123Fire ^7Infusion?", ifCond = "HaveFireInfusion", apply = function(val, modList, enemyModList)
		modList:NewMod("Condition:HaveFireInfusion", "FLAG", true, "Config", { type = "Condition", var = "Combat" })
	end },
	{ var = "conditionHaveColdInfusion", type = "check", label = "Do you have a ^x3F6DB3Cold ^7Infusion?", ifCond = "HaveColdInfusion", apply = function(val, modList, enemyModList)
		modList:NewMod("Condition:HaveColdInfusion", "FLAG", true, "Config", { type = "Condition", var = "Combat" })
	end },
	{ var = "conditionHaveLightningInfusion", type = "check", label = "Do you have a ^xADAA47Lightning ^7Infusion?", ifCond = "HaveLightningInfusion", apply = function(val, modList, enemyModList)
		modList:NewMod("Condition:HaveLightningInfusion", "FLAG", true, "Config", { type = "Condition", var = "Combat" })
	end },
	{ var = "conditionHaveStunBuildup", type = "check", label = "Do you have Stun buildup?", ifCond = "HaveStunBuildup", tooltip = "Retaliate deals more damage while you have Stun buildup.", apply = function(val, modList, enemyModList)
		modList:NewMod("Condition:HaveStunBuildup", "FLAG", true, "Config", { type = "Condition", var = "Combat" })
	end },
	{ var = "conditionMinionsRevivedRecently", type = "check", label = "Have your Minions Revived Recently?", ifMinionCond = "RevivedRecently", apply = function(val, modList, enemyModList)
		modList:NewMod("MinionModifier", "LIST", { mod = modLib.createMod("Condition:RevivedRecently", "FLAG", true, "Config", { type = "Condition", var = "Combat" }) }, "Config")
	end },
	{ var = "multiplierVoltaicCharge", type = "count", label = "# of Voltaic Charge consumed:", ifMult = "VoltaicCharge", tooltip = "Volt: Supported Skills gain 4 Voltaic Charge per metre you travel, up to 40, and consume it all on use.", apply = function(val, modList, enemyModList)
		modList:NewMod("Multiplier:VoltaicCharge", "BASE", val, "Config", { type = "Condition", var = "Combat" })
	end },
	{ var = "multiplierHonedEdge", type = "count", label = "# of Honed Edge stacks:", ifMult = "HonedEdgeStack", tooltip = "Sharpened Blades grants a stack of Honed Edge when a supported skill Dismembers a target.", apply = function(val, modList, enemyModList)
		modList:NewMod("Multiplier:HonedEdgeStack", "BASE", val, "Config", { type = "Condition", var = "Combat" })
	end },
}

-- Options for "For Effective DPS", before the "Enemy Stats" section
local effective = {
	{ var = "multiplierBoltsReloadedPastFourSeconds", type = "count", label = "# of Bolts Reloaded in the past 4 seconds:", ifMult = "BoltsReloadedPastFourSeconds", apply = function(val, modList, enemyModList)
		modList:NewMod("Multiplier:BoltsReloadedPastFourSeconds", "OVERRIDE", val, "Config", { type = "Condition", var = "Effective" })
	end },
	{ var = "multiplierTrapsTriggeredInSequence", type = "count", label = "# of Traps Triggered before this one:", ifMult = "TrapsTriggeredInSequence", tooltip = "Chain Reaction: Traps Triggered in sequence when you leave Stealth.", apply = function(val, modList, enemyModList)
		modList:NewMod("Multiplier:TrapsTriggeredInSequence", "BASE", val, "Config", { type = "Condition", var = "Effective" })
	end },
	{ var = "conditionEnemyOnJaggedGround", type = "check", label = "Is the enemy on Jagged Ground?", ifEnemyCond = "OnJaggedGround", tooltip = "Unstable Ground: enemies in Jagged Ground take increased damage.", apply = function(val, modList, enemyModList)
		enemyModList:NewMod("Condition:OnJaggedGround", "FLAG", true, "Config", { type = "Condition", var = "Effective" })
	end },
	{ var = "multiplierEnemyJolt", type = "count", label = "# of Jolts on enemy:", ifEnemyMult = "JoltStack", tooltip = "Prolonged Electrocution: Electrocuted enemies gain a Jolt each second, up to 6.", apply = function(val, modList, enemyModList)
		enemyModList:NewMod("Multiplier:JoltStack", "BASE", val, "Config", { type = "Condition", var = "Effective" })
	end },
}

local function insertBefore(sectionName, options)
	for index, option in ipairs(configSettings) do
		if option.section == sectionName then
			for offset, newOption in ipairs(options) do
				table.insert(configSettings, index + offset - 1, newOption)
			end
			return
		end
	end
end

insertBefore("For Effective DPS", combat)
insertBefore("Enemy Stats", effective)
