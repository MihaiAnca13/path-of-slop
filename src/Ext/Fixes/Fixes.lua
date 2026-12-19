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

-- Classes/PassiveTree.lua, when it has read a tree file and before it builds the tree's nodes. tree.treeVersion
-- is the tree's version ("1_0"), tree.nodes the nodes as the file has them.
function Fixes.TreeRead(tree)
	LoadModule("Ext/Fixes/PassiveIds")(tree) -- #68
end

-- Modules/ConfigOptions.lua, with its list of Configuration options, before it returns the list
function Fixes.ConfigOptions(configSettings)
	LoadModule("Ext/Fixes/Daggers1_0").ConfigOptions(configSettings) -- #59
end

return Fixes
