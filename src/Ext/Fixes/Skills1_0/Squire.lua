-- Path of Slop: the Knight's Squire companion (Summon Squire, 1.0).
-- The exported skill has the companion flags but no minion or item set, so PoB neither put it on the
-- battlefield nor let its own equipment and socketed skills affect it. The Squire uses a minion item set
-- (its six equipment slots) and its socketed skill gems; see Ext/Fixes/Squire.lua for the runtime side.
local function addStatMap(skill, stat, entries)
	for _, set in ipairs(skill.statSets or { }) do
		set.statMap = set.statMap or { }
		set.statMap[stat] = entries
	end
end

return {
	skills = function(skills, mod, flag, skill)
		local squire = skills["SquireCompanionPlayer"]
		if not squire then
			return
		end
		squire.minionList = { "SquireCompanion" }
		squire.minionHasItemSet = true
		squire.minionUses = {
			["Weapon 1"] = true,
			["Weapon 2"] = true,
			["Helmet"] = true,
			["Body Armour"] = true,
			["Gloves"] = true,
			["Boots"] = true,
		}
		-- "Squire has {0} to all Attributes" (6 per gem level, 102 at level 17).
		addStatMap(squire, "additional_all_attributes", {
			mod("MinionModifier", "LIST", { mod = mod("Str", "BASE", nil) }),
			mod("MinionModifier", "LIST", { mod = mod("Dex", "BASE", nil) }),
			mod("MinionModifier", "LIST", { mod = mod("Int", "BASE", nil) }),
		})
	end,
	minions = function(minions, mod)
		minions["SquireCompanion"] = {
			name = "Squire",
			monsterTags = { "humanoid", "mercenary_companion" },
			life = 1,
			baseDamageIgnoresAttackSpeed = true,
			fireResist = 30,
			coldResist = 30,
			lightningResist = 30,
			chaosResist = 0,
			companionFireResist = 30,
			companionColdResist = 30,
			companionLightningResist = 30,
			companionChaosResist = 0,
			damage = 0,
			damageSpread = 0,
			attackTime = 1,
			attackRange = 10,
			accuracy = 1,
			critChance = 5,
			weaponType1 = "One Hand Mace",
			baseMovementSpeed = 40,
			spectreReservation = 50,
			companionReservation = 36.6,
			monsterCategory = "Humanoid",
			skillList = { "MeleeAtAnimationSpeed" },
			modList = {
				mod("DamageTaken", "MORE", -80), -- Squire takes 80% less Damage
			},
		}
	end,
}
