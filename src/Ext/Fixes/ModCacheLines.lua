-- Path of Slop #104: the fork's patterns and PoB's mod cache
--
-- PoB doesn't parse a line it finds in Data/ModCache.lua, which upstream makes with its own parser. Since PoB 0.26.0
-- that file has the 1.0 tree's lines. So for a line the fork's patterns read (Ext/Fixes/ModParser1_0.lua), PoB took
-- upstream's result from the cache and the patterns never ran: "20% increased Damage with Ambushing Skills" gave
-- nothing again (PoB's tree uses none of a line it reads only part of), and "Is the Attack Ambushing?" was gone
-- from the Configuration.
--
-- Modules/Main.lua calls this when it has loaded the cache. It takes out the lines that upstream doesn't read fully
-- (text left over, or no mods) and that one of the fork's patterns matches. PoB then parses them when it meets
-- them, with the patterns. A line upstream reads fully keeps upstream's result: the fork's pattern for it is then
-- due to come out. The patterns come from running the pattern files against empty lists, so there is no second
-- list to keep in step with them.
--
-- Take this out, with its function in Fixes.lua and its line in Main.lua, when the last pattern file is gone.
--

-- The files with the fork's patterns. Modules/ModParser.lua calls each with its pattern lists.
local PATTERN_FILES = {
	"Ext/Fixes/ModParser1_0",
}

return function(cache)
	-- The patterns alone: the mods they make aren't needed here
	local function none()
		return { }
	end
	local lists = {
		mod = none, flag = none,
		modNameList = { }, modTagList = { }, preFlagList = { }, specialModList = { },
	}
	for _, file in ipairs(PATTERN_FILES) do
		LoadModule(file)(lists)
	end
	for pattern, mods in pairs(LoadModule("Ext/Fixes/Traps").modLines(none, none)) do
		lists.specialModList[pattern] = mods
	end
	for pattern, mods in pairs(LoadModule("Ext/Fixes/TotemIgnite1_0").modLines(none)) do
		lists.specialModList[pattern] = mods
	end
	-- The parser looks for names as plain text, and for the rest as Lua patterns
	local names, patterns = { }, { }
	for name in pairs(lists.modNameList) do
		table.insert(names, name)
	end
	for _, list in ipairs({ lists.modTagList, lists.preFlagList, lists.specialModList }) do
		for pattern in pairs(list) do
			-- A cached line can be several lines of a passive joined, so a pattern for the start of a line can match
			-- further in
			table.insert(patterns, (pattern:gsub("^%^", "")))
		end
	end

	local function matches(line)
		for _, name in ipairs(names) do
			if line:find(name, 1, true) then
				return true
			end
		end
		for _, pattern in ipairs(patterns) do
			if line:find(pattern) then
				return true
			end
		end
		return false
	end

	for line, parsed in pairs(cache) do
		local mods, left = parsed[1], parsed[2]
		if (left or not mods or not mods[1]) and matches(line:lower()) then
			cache[line] = nil
		end
	end
end
