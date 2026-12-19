-- Path of Slop #60: trap skills, and the trap weapons they need.
--
-- How 1.0's trap skills are built: the gem grants a "Throw" skill (ThrowsTrap, an attack that deals no damage and
-- has the cooldown and its uses) and a hidden skill the trap triggers (TriggeredByTrap), which deals the damage
-- with the trap weapon's base damage. PoB calculates the hidden skill; Ext/Fixes/Traps.lua works out how often
-- traps are thrown. Sources for the numbers below: poe2db.tw's 1.0 pages for each gem and for the item class
-- "Traps", checked against the exported data (#2724).
--
-- Comes out when upstream exports 1.0 trap data with the same changes (AGENTS.md rule 2).

-- Each trap gem: its Throw skill and the skills its trap triggers
local TRAPS = {
	{ throw = "ShrapnelTrapThrowPlayer", triggered = { "ShrapnelTrapPlayer" } },
	{ throw = "FreezingTrapThrowPlayer", triggered = { "FreezingTrapPlayer" } },
	{ throw = "ConcussiveTrapThrowPlayer", triggered = { "ConcussiveTrapPlayer" } },
	{ throw = "FireTrapThrowPlayer", triggered = { "FireTrapPlayer" } },
	{ throw = "PoisonTrapThrowPlayer", triggered = { "PoisonTrapPlayer" } },
	{ throw = "ElectrocutionTrapThrowPlayer", triggered = { "ElectrocutionTrapPlayer" } },
	{ throw = "NullTrapThrowPlayer", triggered = { "NullTrapPlayer" } },
	{ throw = "ClusterTrapThrowPlayer", triggered = { "ClusterTrapPlayer" } },
}

-- The trap weapons (item class "Traps"): two-handed, Dexterity and Intelligence. poe2db.tw, page "Traps" and each
-- base's page. Bases whose base damage is partly elemental ("local weapon implicit hidden % base damage is fire
-- [35]") are split as PoB's exporter splits them (Export/Scripts/bases.lua: each part rounded down): Brazier Trap's
-- 22-37 becomes 14-24 physical and 7-12 fire.
local TRAP_BASES = {
	{ id = "FourTrap1", name = "Basket Trap", phys = { 6, 9 }, crit = 10, speed = 1.8, req = { } },
	{ id = "FourTrap2", name = "Clay Trap", phys = { 8, 14 }, crit = 10, speed = 1.75, req = { level = 5, dex = 9, int = 9 } },
	{ id = "FourTrap3", name = "Clamping Trap", phys = { 11, 20 }, crit = 10, speed = 1.7, req = { level = 11, dex = 14, int = 14 },
		implicit = "Physical Damage is Pinning" },
	{ id = "FourTrap4", name = "Urn Trap", phys = { 13, 20 }, crit = 10, speed = 1.75, req = { level = 16, dex = 19, int = 19 },
		implicit = "Grants Skill: Release Toxins" },
	{ id = "FourTrap5", name = "Brazier Trap", phys = { 14, 24 }, fire = { 7, 12 }, crit = 10, speed = 1.65, req = { level = 21, dex = 23, int = 23 },
		implicit = "Ignites you inflict spread to other Enemies that stay within 1.5 metres for 0.5 seconds" },
	{ id = "FourTrap6", name = "Bladed Trap", phys = { 18, 33 }, crit = 14, speed = 1.75, req = { level = 26, dex = 28, int = 28 } },
	{ id = "FourTrap7", name = "Spike Trap", phys = { 21, 43 }, crit = 10, speed = 1.7, req = { level = 33, dex = 34, int = 34 },
		implicit = "Impaling Hits with this Weapon Impale +1 times" },
	{ id = "FourTrap8", name = "Conduit Trap", phys = { 15, 44 }, lightning = { 5, 14 }, crit = 10, speed = 1.75, req = { level = 38, dex = 39, int = 39 },
		implicit = "Grants Skill: Conduit" },
	{ id = "FourTrap9", name = "Snare Trap", phys = { 28, 47 }, crit = 10, speed = 1.7, req = { level = 45, dex = 45, int = 45 },
		implicit = "Snares targets Hit" },
	{ id = "FourTrap10", name = "Lead Trap", phys = { 40, 61 }, crit = 10, speed = 1.5, req = { level = 48, dex = 48, int = 48 },
		implicit = "Trap Rearm time is 4 seconds\nTraps have 100% Surpassing Chance to Rearm" },
	{ id = "FourTrap11", name = "Medallion Trap", phys = { 34, 56 }, crit = 12, speed = 1.7, req = { level = 54, dex = 53, int = 53 } },
	{ id = "FourTrap12", name = "Clockwork Trap", phys = { 31, 58 }, crit = 10, speed = 1.8, req = { level = 57, dex = 56, int = 56 },
		implicit = "Skills which Throw Traps have +1 Cooldown Uses" },
	{ id = "FourTrap13", name = "Refined Trap", phys = { 36, 59 }, crit = 10, speed = 1.7, req = { level = 61, dex = 54, int = 64 },
		implicit = "+1 to Trap Limit" },
	{ id = "FourTrap3Endgame", name = "Jaw Trap", phys = { 39, 73 }, crit = 10, speed = 1.7, req = { level = 67, dex = 67, int = 67 },
		implicit = "Physical Damage is Pinning" },
	{ id = "FourTrap4Endgame", name = "Amphora Trap", phys = { 46, 69 }, crit = 10, speed = 1.75, req = { level = 72, dex = 79, int = 79 },
		implicit = "Grants Skill: Release Toxins" },
	{ id = "FourTrap5Endgame", name = "Arsonist's Trap", phys = { 38, 63 }, fire = { 20, 34 }, crit = 10, speed = 1.65, req = { level = 75, dex = 85, int = 85 },
		implicit = "Ignites you inflict spread to other Enemies that stay within 1.5 metres for 0.5 seconds" },
	{ id = "FourTrap6Endgame", name = "Lethal Trap", phys = { 36, 67 }, crit = 14, speed = 1.75, req = { level = 74, dex = 83, int = 83 } },
	{ id = "FourTrap8Endgame", name = "Voltaic Trap", phys = { 25, 76 }, lightning = { 8, 25 }, crit = 10, speed = 1.75, req = { level = 78, dex = 91, int = 91 },
		implicit = "Grants Skill: Conduit" },
	{ id = "FourTrap9Endgame", name = "Hook Trap", phys = { 40, 67 }, crit = 10, speed = 1.7, req = { level = 76, dex = 87, int = 87 },
		implicit = "Snares targets Hit" },
	{ id = "FourTrap10Endgame", name = "Heavy Trap", phys = { 59, 88 }, crit = 10, speed = 1.5, req = { level = 77, dex = 89, int = 89 },
		implicit = "Trap Rearm time is 4 seconds\nTraps have 100% Surpassing Chance to Rearm" },
	{ id = "FourTrap12Endgame", name = "Mechanised Trap", phys = { 41, 75 }, crit = 10, speed = 1.75, req = { level = 79, dex = 93, int = 93 },
		implicit = "Skills which Throw Traps have +1 Cooldown Uses" },
	{ id = "FourTrap13Endgame", name = "Masterwork Trap", phys = { 43, 71 }, crit = 10, speed = 1.7, req = { level = 78, dex = 86, int = 100 },
		implicit = "+1 to Trap Limit" },
}

-- The weapon type PoB knows trap weapons by; the 0.x export called their item type "TrapTool"
local TRAP_TOOL = "TrapTool"
-- A free bit above PoB's other weapon flags (the low word's top bit breaks PoB's 64-bit helpers)
local TRAP_TOOL_FLAG = 0x0000001000000000

-- One (empty) tag list per implicit line
local function implicitModTypes(implicit)
	local types = { }
	for _ in (implicit or ""):gmatch("[^\n]+") do
		table.insert(types, { })
	end
	return types
end

local function trapSkills(skills)
	for _, trap in ipairs(TRAPS) do
		local throw = skills[trap.throw]
		-- "Requires: Traps": both the throw and the triggered skills need a trap weapon
		throw.weaponTypes = { [TRAP_TOOL] = true }
		for _, id in ipairs(trap.triggered) do
			local skill = skills[id]
			skill.weaponTypes = { [TRAP_TOOL] = true }
			-- The trap is a Hazard: rearm and Hazard modifiers apply to what it triggers
			skill.skillTypes[SkillType.Hazard] = true
			-- The cooldown, its uses and the mana cost are the throw's: copy them, so PoB limits how often the trap's
			-- skill is used and shows what throwing it costs. With the cooldown goes the Cooldown type, so modifiers
			-- to "Skills with Cooldowns" reach it as they reach the throw.
			skill.skillTypes[SkillType.Cooldown] = true
			for level, throwLevel in pairs(throw.levels) do
				local levelData = skill.levels[level]
				if levelData then
					levelData.cooldown = throwLevel.cooldown
					levelData.storedUses = throwLevel.storedUses
					levelData.cost = throwLevel.cost
				end
			end
			for _, statSet in ipairs(skill.statSets) do
				statSet.baseFlags.trap = true
				statSet.constantStats = statSet.constantStats or { }
				table.insert(statSet.constantStats, { "is_hazard", 1 })
			end
		end
	end
end

return {
	skills = function(skills, mod, flag, skill)
		-- 1.0's trap limit is 5 ("Your Trap Limit is 5", poe2db.tw "Traps"); PoB's constant is PoE1's 15
		data.characterConstants["base_number_of_traps_allowed"] = 5
		-- "Armed Traps Trigger if there is an enemy within 1.6 metres of them"
		data.misc.TrapTriggerRadiusBase = 16

		trapSkills(skills)

		-- Freezing Trap: "Creates (6-8) small explosions" is a stat of the primary explosion; the small explosions'
		-- own stat set carries 0. Give them the same count, and use it as hits per trap.
		local freezing = skills["FreezingTrapPlayer"]
		for level, levelData in pairs(freezing.statSets[1].levels) do
			freezing.statSets[2].levels[level][1] = levelData[1]
		end
		freezing.statSets[2].statMap = freezing.statSets[2].statMap or { }
		freezing.statSets[2].statMap["freezing_trap_number_of_secondary_explosions"] = {
			skill("dpsMultiplier", nil),
		}
		-- Poison Trap's gas cloud poisons through Export.lua's mapping of display_fake_attack_hit_gas_poison
	end,

	bases = function(itemBases)
		data.weaponTypeInfo[TRAP_TOOL] = { oneHand = false, melee = false, flag = TRAP_TOOL, label = "Trap" }
		ModFlag[TRAP_TOOL] = ModFlag[TRAP_TOOL] or TRAP_TOOL_FLAG
		ModFlag.WeaponMask = OR64(ModFlag.WeaponMask, ModFlag[TRAP_TOOL])
		for _, base in ipairs(TRAP_BASES) do
			local weapon = { PhysicalMin = base.phys[1], PhysicalMax = base.phys[2], CritChanceBase = base.crit, AttackRateBase = base.speed, Range = 120 }
			if base.fire then
				weapon.FireMin, weapon.FireMax = base.fire[1], base.fire[2]
			end
			if base.lightning then
				weapon.LightningMin, weapon.LightningMax = base.lightning[1], base.lightning[2]
			end
			itemBases["Metadata/Items/Weapons/TwoHandWeapons/Traps/" .. base.id] = {
				name = base.name,
				type = TRAP_TOOL,
				quality = 20,
				socketLimit = 4,
				tags = { default = true, ranged = true, trap = true, two_hand_weapon = true, twohand = true, weapon = true, },
				implicit = base.implicit,
				implicitModTypes = implicitModTypes(base.implicit),
				weapon = weapon,
				req = base.req,
			}
		end
		-- Shrapnel Trap is the trap weapons' own attack, as Spear Throw is the spears' (vaal.tools lists it under
		-- "Base Attacks" for "Trap"): PoB adds it to the build whenever a trap weapon is equipped
		local shrapnel = data.gems["Metadata/Items/Gems/SkillGemShrapnelTrap"]
		if shrapnel and data.characterMeleeSkills then
			data.characterMeleeSkills[TRAP_TOOL] = { Unarmed = { shrapnel } }
		end
	end,
}
