-- Path of Slop #66
--
-- Module: ModParser1_0
-- Patterns for lines of the 1.0 ascendancies' passives (the Shadow's Assassin and Infiltrator, the Duelist's
-- Master at Arms) that PoB's mod parser doesn't read yet. Modules/ModParser.lua calls this once, with its pattern
-- lists, while it builds them (before it anchors specialModList with ^ and $). Every pattern makes mods that PoB's
-- calculation already uses; the conditions they need are in Ext/Fixes/ConfigOptions1_0.lua.
--
-- PoB takes a line from its mod cache (Data/ModCache.lua, made by upstream's parser) before it parses it.
-- Ext/Fixes/ModCacheLines.lua takes the lines these patterns match out of the loaded cache, and runs this file
-- against empty lists to learn the patterns: keep everything here inside the function, working on its lists.
--
-- Take a pattern out when a nightly merge brings upstream's own pattern for the same line: the line then parses
-- without it, and spec/System/TestSlopAscendancy1_0_spec.lua still passes. The Knight's "while a single Rare or
-- Unique enemy is in your Presence" and the Master at Arms' "Martial Weapons have 20% reduced Attribute
-- Requirements" went that way with PoB 0.26.0. When the file is empty, take it out with its hook in ModParser.lua
-- (the line marked "-- Path of Slop #66").
--
return function(lists)
	local mod, flag = lists.mod, lists.flag
	local modNameList, modTagList, preFlagList, specialModList = lists.modNameList, lists.modTagList, lists.preFlagList, lists.specialModList

	local function firstToUpper(str)
		return (str:gsub("^%l", string.upper))
	end

	-- Names
	-- Infiltrator "Impale Effect": "15% increased Impale Magnitude". Upstream has the same line in its open pull
	-- request PathOfBuildingCommunity/PathOfBuilding-PoE2#1820, which also turns Impale back on.
	modNameList["impale magnitude"] = "ImpaleEffect"
	-- Master at Arms "Restraint": "30% less effects of Rage".
	modNameList["effects of rage"] = "RageEffect"
	-- The Shadow's 1.0 Darkness pool: "+2 to Maximum Darkness" and the like.
	modNameList["maximum darkness"] = "Darkness"

	-- Conditions
	-- Assassin "Ambush Damage": "20% increased Damage with Ambushing Skills", and the Shadow's tree nodes like it.
	-- An Attack is Ambushing if it is used while in Stealth and breaks Stealth.
	modTagList["with ambushing skills"] = { tag = { type = "Condition", var = "Ambushing" } }
	-- Infiltrator "Expert Planning": "Non-Instant Skills with Cooldowns have +1 Cooldown Use".
	preFlagList["^non%-instant skills with cooldowns have "] = { tagList = {
		{ type = "SkillType", skillType = SkillType.Cooldown },
		{ type = "SkillType", skillType = SkillType.Instant, neg = true },
	} }

	-- Whole lines
	local function killstreak(threshold)
		return { type = "MultiplierThreshold", var = "Killstreak", threshold = threshold }
	end
	local enemyUnique = { type = "ActorCondition", actor = "enemy", var = "Unique" }
	local lines = {
		-- Assassin "Soul Collector". Killstreak's milestones, as the game's Killstreak keyword gives them, that
		-- PoB can calculate; the Configuration's "Killstreak:" sets the count. Not here: 60 (Reaper's Touch, used
		-- on Normal and Magic enemies), 150 (Haunted), 600 (Critical Hit Chance that grows until you Critically
		-- Hit) and 800 (Opening Blow Threshold).
		["gain 1 killstreak per power of slain enemies"] = {
			mod("Evasion", "MORE", 15, killstreak(25)),
			mod("EnergyShield", "MORE", 15, killstreak(25)),
			mod("LifeOnHit", "BASE", 5, nil, ModFlag.Hit, { type = "Condition", var = "OpeningBlow" }, killstreak(100)),
			mod("Speed", "INC", 8, killstreak(250)),
			mod("WarcrySpeed", "INC", 8, killstreak(250)),
			mod("TotemPlacementSpeed", "INC", 8, killstreak(250)),
			mod("EnemyModifier", "LIST", { mod = flag("Condition:Intimidated") }, { type = "Condition", var = "KilledRecently" }, killstreak(400)),
			flag("CanCull", enemyUnique, killstreak(1000)),
			mod("CullPercent", "INC", 100, enemyUnique, killstreak(1000)),
		},
		-- Infiltrator "Stolen Sight". The buff gives 20% more Accuracy Rating, 20% more Evasion Rating and 30%
		-- increased Critical Hit Chance (the game's Stolen Sight keyword). The enemy being Blinded stands for a
		-- Blinded enemy in your Presence. Blind Magnitude modifiers also apply to the buff in the game; not here.
		["you have stolen sight while a blinded enemy is in your presence"] = {
			mod("Accuracy", "MORE", 20, { type = "ActorCondition", actor = "enemy", var = "Blinded" }),
			mod("Evasion", "MORE", 20, { type = "ActorCondition", actor = "enemy", var = "Blinded" }),
			mod("CritChance", "INC", 30, { type = "ActorCondition", actor = "enemy", var = "Blinded" }),
		},
		-- Infiltrator "Target: Cadigan's Forge".
		["%+(%d+) to maximum runic ward per (%d+) armour and evasion on equipped body armour"] = function(num, _, div) return {
			mod("Ward", "BASE", num, { type = "PerStat", statList = { "ArmourOnBody Armour", "EvasionOnBody Armour" }, div = tonumber(div) }),
		} end,
		["%+(%d+) to maximum runic ward per (%d+) energy shield on equipped body armour"] = function(num, _, div) return {
			mod("Ward", "BASE", num, { type = "PerStat", stat = "EnergyShieldOnBody Armour", div = tonumber(div) }),
		} end,
		-- Master at Arms "Maraketh Artefacts": "Cold Damage from Hits also Contributes to Flammability and Ignite
		-- Magnitudes".
		["(%a+) damage from hits also contributes to flammability and ignite magnitudes"] = function(_, damageType) return {
			flag(firstToUpper(damageType) .. "CanIgnite"),
		} end,
		-- Master at Arms "The Storm Lord".
		["(%a+) damage from hits does not contribute to shock chance"] = function(_, damageType) return {
			flag(firstToUpper(damageType) .. "CannotShock"),
		} end,
		-- Master at Arms "Restraint". The tree splits the line in two; PoB joins them again.
		["prevent ([%d%.]+)%% of life loss from hits per rage, up to a maximum of (%d+)%%, then lose that much life over 4 seconds"] = function(num, _, limit) return {
			mod("LifeLossPrevented", "BASE", num, { type = "Multiplier", var = "Rage", limit = tonumber(limit), limitTotal = true }),
		} end,
		-- Master at Arms "Weapon Mastery: Bombardment".
		["projectiles have (%d+)%% additional chance to chain"] = function(num) return {
			mod("ChainChance", "BASE", num, nil, ModFlag.Projectile),
		} end,
		-- Levinstone (1.0.1): the game's lightning_skill_additional_chains. PoB's cache has no result for it.
		["lightning skills chain %+(%d+) times"] = function(num) return {
			mod("ChainCountMax", "BASE", num, nil, 0, KeywordFlag.Lightning),
		} end,
		-- Master at Arms "Weapon Mastery: Determination", and Killstreak's 400 milestone. Like upstream's "intimidate
		-- enemies on block" lines, the enemy is Intimidated when you have Killed Recently.
		["intimidate enemies in your presence on kill"] = {
			mod("EnemyModifier", "LIST", { mod = flag("Condition:Intimidated") }, { type = "Condition", var = "KilledRecently" }),
		},
		-- Headings and choices. The choice itself is the node's option, which PoB's tree already lets you pick.
		["you infiltrated the forges of kalguur, and returned with the secrets of runeforging:"] = { },
		["you discovered maligaro's workshop and stole the black venom, granting:"] = { },
		["you secretly entered the lord's labyrinth, taking its defences for your own:"] = { },
		["select a clever trick learned in your youth"] = { },
		["select a skill learned from your time with a warband"] = { },
		["enables a set of passives associated with the selected skill"] = { },
		["choose a culture from which to learn and unlock passive benefits"] = { },
		["select a warband to reveal new passive skills"] = { },
		-- Assassin "Darkness Effect" and the Shadow's other 1.0 Darkness passives.
		["skills that consume darkness count as consuming (%d+)%% increased amount of darkness"] = function(num) return {
			mod("DarknessConsumed", "INC", num),
		} end,
		["skills that consume darkness count as consuming (%d+)%% reduced amount of darkness"] = function(num) return {
			mod("DarknessConsumed", "INC", -num),
		} end,
		["ambushing skills that consume darkness count as consuming (%d+)%% increased amount of darkness"] = function(num) return {
			mod("DarknessConsumedAmbushing", "INC", num),
		} end,
		["ambushing skills that consume darkness count as consuming (%d+)%% reduced amount of darkness"] = function(num) return {
			mod("DarknessConsumedAmbushing", "INC", -num),
		} end,
		["regenerate (%d+) darkness per second"] = function(num) return {
			mod("DarknessRegen", "BASE", num),
		} end,
		["darkness remnants you create also grant (%d+) shadowcloak"] = function(num) return {
			mod("ShadowcloakPerRemnant", "BASE", num),
		} end,
		-- Assassin "Lethal Venom": regular Poison is limited to one, and can return as Necrotic Poison on expiry.
		["cannot inflict non%-necrotic poison on targets already inflicted with non%-necrotic poison"] = {
			flag("LethalVenom"),
		},
		["non%-necrotic poison you inflict has (%d+)%% chance to be re%-inflicted as necrotic poison after expiring, with an unscalable duration of (%d+) seconds"] = function(num, _, duration) return {
			mod("NonNecroticPoisonReapplyChance", "BASE", num),
			mod("NecroticPoisonDuration", "BASE", duration),
		} end,
	}
	for pattern, value in pairs(lines) do
		specialModList[pattern] = value
	end
end
