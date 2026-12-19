-- Path of Slop #62: the 1.0 changes to Mace skills that the exported numbers don't bring by themselves.
--
-- Added Attack Time. 1.0 replaced most Mace skills' attack speed penalty, and every skill's Total Attack Time, with
-- Added Attack Time: seconds added to the weapon's attack time before attack speed modifiers apply ("Added Attack Time
-- that scales with Attack Speed", 1.0.0 patch notes). The game keeps it in the last column of GrantedEffectsPerLevel,
-- which the exporter (upstream #2724) doesn't read, so the 1.0 data has neither the old Total Attack Time nor the new
-- Added Attack Time. The values below are that column, read from the 1.0.0.1 client; they match the patch notes where
-- the notes give one (Boneshatter 0.45s, Sunder 0.7s, Forge Hammer 0.3s, ...). PoB adds a BASE Speed mod on attacks to
-- the base attack time, before increased and more attack speed, which is the same thing.
local ADDED_ATTACK_TIME = {
	ArmourBreakerPlayer = 0.15,
	BoneshatterPlayer = 0.45,
	EarthquakePlayer = 0.2,
	EarthshatterPlayer = 0.1,
	ForgeHammerPlayer = 0.3,
	LeapSlamPlayer = 0.65,
	MoltenBlastPlayer = 0.2,
	RollingSlamPlayer = 1,
	StarbornOnslaughtPlayer = 1.5,
	SunderPlayer = 0.7,
	VolcanicFissurePlayer = 0.15,
}

local function eachStatSet(skill, fn)
	for _, statSet in ipairs(skill.statSets) do
		fn(statSet)
	end
end

local function addStatMap(skill, stat, entry)
	eachStatSet(skill, function(statSet)
		statSet.statMap = statSet.statMap or { }
		statSet.statMap[stat] = entry
	end)
end

return {
	skills = function(skills, mod, flag, skill)
		for skillId, seconds in pairs(ADDED_ATTACK_TIME) do
			eachStatSet(skills[skillId], function(statSet)
				statSet.baseMods = statSet.baseMods or { }
				table.insert(statSet.baseMods, mod("Speed", "BASE", seconds, ModFlag.Attack))
			end)
		end

		-- Supercharged Slam: quality gives "+1 to maximum stages" through a stat of its own in 1.0
		addStatMap(skills["SuperchargedSlamPlayer"], "channelled_slam_max_stages_from_quality", {
			mod("Multiplier:SuperchargedSlamMaxStages", "BASE", nil),
		})

		-- Molten Blast: "Ignite inflicted by this Skill also Breaks Armour equal to 50% of Ignite Damage" (1.0.0 patch
		-- notes). Like PoB's other "damage dealt as Armour Break" stats, it lets the skill Break Armour.
		addStatMap(skills["MoltenBlastPlayer"], "armour_break_for_%_of_ignite_damage_over_ignite_duration", {
			flag("Condition:CanArmourBreak", { type = "GlobalEffect", effectType = "Buff", effectName = "ArmourBreak" }),
		})
	end,
}
