-- Path of Slop #58: 1.0's stat description file for a scope, if the 1.0 export has one; nil otherwise, and PoB loads
-- its own. Called with the scope name as Modules/StatDescriber.lua uses it, e.g. "skill_stat_descriptions" or
-- "vipers_bite" (a file in Specific_Skill_Stat_Descriptions).
local scopeName = ...

for _, path in ipairs({
	"Ext/Data1_0/StatDescriptions/Specific_Skill_Stat_Descriptions/" .. scopeName,
	"Ext/Data1_0/StatDescriptions/" .. scopeName,
}) do
	local file = io.open(path .. ".lua", "rb")
	if file then
		file:close()
		return LoadModule(path)
	end
end
