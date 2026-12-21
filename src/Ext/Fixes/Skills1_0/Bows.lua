-- Path of Slop #63: what Path of Exile 2 1.0 changed in Bow skills that the exported numbers don't carry.
-- Sources: the skills' 1.0 text and patch notes on vaal.tools and poe2db.tw. Every other Bow skill calculates from
-- the exported data as it is; the pull request for #63 lists them.

-- The stat set of a skill with the given label, or nil if a later export renamed it
local function statSet(skills, skillId, label)
	local skill = skills[skillId]
	for _, set in ipairs(skill and skill.statSets or { }) do
		if set.label == label then
			return set
		end
	end
end

local function addStatMap(set, stat, map)
	if set then
		set.statMap = set.statMap or { }
		set.statMap[stat] = map
	end
end

local function addBaseMod(set, mod)
	if set then
		set.baseMods = set.baseMods or { }
		table.insert(set.baseMods, mod)
	end
end

return {
	skills = function(skills, mod, flag, skill)
		-- Ice Fragments use Escape Shot's attack time; upstream gives the triggered skill no added time.
		addBaseMod(statSet(skills, "EscapeShotIceFragmentPlayer", "Ice Fragments"), mod("Speed", "BASE", 0.4, ModFlag.Attack))

		-- 1.0 renamed the empowering buffs' base_skill_effect_duration to base_osm_duration ("Maximum Buff duration is
		-- 20 seconds", Ice-Tipped Arrows). Both skills also take Spears.
		for skillId, label in pairs({ BarragePlayer = "Barrage", IceTippedArrowsPlayer = "Ice-Tipped Arrows" }) do
			addStatMap(statSet(skills, skillId, label), "base_osm_duration", {
				skill("duration", nil),
				div = 1000,
			})
		end

		-- Perfect Squall is new in 1.0, and its flags were guessed from its skill types. The arrow itself has no area
		-- damage (no is_area_damage stat) and no duration; the squalls have both.
		local squallArrow = statSet(skills, "PerfectSquallPlayer", "Arrow")
		if squallArrow then
			squallArrow.baseFlags.area = nil
			squallArrow.baseFlags.duration = nil
		end
	end,
}
