-- Path of Slop
--
-- Module: Fixes
-- The fork's own fixes to PoB's calculations and data (see AGENTS.md, Project rules). Each fix identifies
-- its purpose, supporting evidence and when to take it out, with a matching spec/System/TestSlopFix*_spec.lua.
--
-- Upstream files call in here, with one line marked "-- Path of Slop #<issue>" (the issue that added the line).
-- There is one function below for each place they call from, and it runs the fixes for that place. A new fix for a
-- place that has a function goes into it; upstream code isn't touched again.
--
local Fixes = { }

-- Fixes that upstream code calls many times are loaded once, here
local Traps = LoadModule("Ext/Fixes/Traps") -- #60
local Squire = LoadModule("Ext/Fixes/Squire")
local TotemIgnite = LoadModule("Ext/Fixes/TotemIgnite1_0")

-- Lines upstream's generated cache doesn't carry yet (most from the 1.0 unique and tree data): parsed once and kept
-- here so engines don't spend seconds parsing them on every start.
function Fixes.ModCacheExtra(cache)
	for line, parsed in pairs(LoadModule("Ext/Fixes/ModCacheExtra")) do
		if cache[line] == nil then
			cache[line] = parsed
		end
	end
end

-- Modules/Main.lua, when it has loaded Data/ModCache.lua into the mod parser's cache. cache has, for every line
-- upstream's parser has met, { the mods it made, the text it left over }.
function Fixes.ModCacheLoaded(cache)
	LoadModule("Ext/Fixes/ModCacheLines")(cache) -- #104
end

-- Modules/ConfigOptions.lua, with its list of Configuration options, before it returns the list
function Fixes.ConfigOptions(configSettings)
	LoadModule("Ext/Fixes/Daggers1_0").ConfigOptions(configSettings) -- #59
end

-- Modules/ModParser.lua, once, before it sorts specialModList: modifier lines PoB doesn't read yet. mod and flag
-- are ModParser's own helpers for making modifiers.
function Fixes.SpecialMods(specialModList, mod, flag)
	for line, mods in pairs(Traps.modLines(mod, flag)) do -- #60
		specialModList[line] = mods
	end
	for line, mods in pairs(TotemIgnite.modLines(mod)) do
		specialModList[line] = mods
	end
end

-- Modules/CalcOffence.lua, where PoB works out PoE1's trap throwing time: true leaves it out for the skill
function Fixes.SkipTrapThrowingTime(activeSkill, skillFlags)
	return Traps.isThrownByAttack(activeSkill, skillFlags) -- #60
end

-- Modules/CalcTriggers.lua, after its table of triggers by granted effect id
function Fixes.TriggerConfigs(configTable)
	for id, config in pairs(LoadModule("Ext/Fixes/CoursingCurrent1_0").configs()) do
		configTable[id] = config
	end
end

-- Modules/CalcOffence.lua, once the skill's attack or cast rate and its cooldown are known. calcAreaMod,
-- calcRadius and calcRadiusBreakpoints are CalcOffence's own helpers.
function Fixes.OffenceSpeedKnown(activeSkill, skillFlags, output, breakdown, calcAreaMod, calcRadius, calcRadiusBreakpoints)
	TotemIgnite.setBaseDamage(activeSkill)
	if Traps.isThrownByAttack(activeSkill, skillFlags) then -- #60
		Traps.throwing(activeSkill, output, breakdown, calcAreaMod, calcRadius, calcRadiusBreakpoints)
	end
end

-- Modules/Build.lua, when a build has loaded (the tree's jewels are in their sockets by now).
function Fixes.BuildLoaded(build)
	LoadModule("Ext/Fixes/ItemsUndo").BuildLoaded(build) -- #48
end

-- Classes/ItemsTab.lua, at the end of RestoreUndoState.
function Fixes.ItemsUndone(itemsTab)
	LoadModule("Ext/Fixes/ItemsUndo").Restored(itemsTab) -- #48
end

-- Modules/BuildExportPoE2.lua, for the game's build planner ascendancy name.
function Fixes.BuildExportAscendancy(asc)
	return LoadModule("Ext/Fixes/BuildExport1_0").ascendancy(asc) -- #76
end

-- Classes/ImportTab.lua, after ImportItemsAndSkills has imported the character's player gear and skills.
function Fixes.ItemsAndSkillsImported(importTab, charData)
	Squire.Import(importTab, charData)
end

-- Modules/CalcSetup.lua, after a socket group's active skills are created.
function Fixes.SocketGroupSkills(group, skills, env)
	Squire.SocketGroupSkills(group, skills, env)
end

-- Modules/CalcActiveSkill.lua: the Squire's level and the skills socketed into Summon Squire.
function Fixes.MinionLevel(env, grantedEffect, minion)
	Squire.MinionLevel(env, grantedEffect, minion)
end

function Fixes.MinionSkills(env, activeSkill, minion, calcs)
	return Squire.MinionSkills(env, activeSkill, minion, calcs)
end

-- Modules/CalcPerform.lua, in initMinionModDB.
function Fixes.MinionModDB(env, activeSkill, minion)
	Squire.MinionModDB(env, activeSkill, minion)
end

-- Classes/PassiveTree.lua, after the tree file is loaded.
function Fixes.PassiveTreeLoaded(tree)
	LoadModule("Ext/Fixes/Tree1_0").PassiveTree(tree) -- #83
end

-- Modules/CalcSetup.lua, when the actor's modifier database has its base values.
function Fixes.InitModDB(env, modDB)
	LoadModule("Ext/Fixes/Darkness1_0").InitModDB(env, modDB) -- #81
end

-- Modules/CalcPerform.lua, at the start of perform, before defence and offence.
function Fixes.PerformStart(env, modDB)
	LoadModule("Ext/Fixes/Darkness1_0").PerformStart(env, modDB) -- #81
end

-- Modules/CalcOffence.lua, for Poison stacks and damage after a damaging ailment is worked out.
function Fixes.PoisonMaxStacks(skillModList, cfg, ailment, maxStacks, skillFlags)
	return LoadModule("Ext/Fixes/LethalVenom1_0").PoisonMaxStacks(skillModList, cfg, ailment, maxStacks, skillFlags) -- #82
end

function Fixes.PoisonExtraDPS(skillModList, cfg, output, globalOutput, baseVal, effectMod, rateMod, effMult, activeAilments, skillFlags)
	return LoadModule("Ext/Fixes/LethalVenom1_0").PoisonExtraDPS(skillModList, cfg, output, globalOutput, baseVal, effectMod, rateMod, effMult, activeAilments, skillFlags) -- #82
end

return Fixes
