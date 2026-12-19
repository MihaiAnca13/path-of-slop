-- Path of Slop
--
-- Module: Fixes
-- The fork's own fixes to PoB's calculations and data, one per issue (AGENTS.md rule 2). Each fix is a file in
-- this folder that says at its top which issue it is for and when to take it out; its spec is
-- spec/System/TestSlopFix<issue>_spec.lua.
--
-- Upstream files call in here, with one line marked "-- Path of Slop #<issue>" (the issue that added the line).
-- There is one function below for each place they call from, and it runs the fixes for that place. A new fix for a
-- place that has a function goes into it; upstream code isn't touched again.
--
local Fixes = { }

-- Fixes that upstream code calls many times are loaded once, here
local Traps = LoadModule("Ext/Fixes/Traps") -- #60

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
end

-- Modules/CalcOffence.lua, where PoB works out PoE1's trap throwing time: true leaves it out for the skill
function Fixes.SkipTrapThrowingTime(activeSkill, skillFlags)
	return Traps.isThrownByAttack(activeSkill, skillFlags) -- #60
end

-- Modules/CalcOffence.lua, once the skill's attack or cast rate and its cooldown are known. calcAreaMod,
-- calcRadius and calcRadiusBreakpoints are CalcOffence's own helpers.
function Fixes.OffenceSpeedKnown(activeSkill, skillFlags, output, breakdown, calcAreaMod, calcRadius, calcRadiusBreakpoints)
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

return Fixes
