-- Path of Slop #58: Path of Exile 2 1.0's skill gems, skills, stat descriptions and item bases, laid over PoB's own.
--
-- The data files in this folder are the exporter's output for the 1.0.0.1 client (upstream pull request #2724), kept
-- exactly as it wrote them so a fresh export can replace them. Don't edit them: hand-made changes go in Tune/.
-- Entries with the same key replace PoB's, new ones are added, and PoB's entries 1.0 doesn't have stay.
-- This folder and its hooks in Modules/Data.lua and Modules/StatDescriber.lua come out when upstream merges its own
-- 1.0 export.
--
-- Data.lua loads this module once, right after PoB's own skill files, and calls skills(), gems() and bases() as it
-- loads each kind of data: each runs before PoB works through that data (stat maps, gem lists, base lists).
-- gemNames() runs after PoB has set up the gems, to settle the names 1.0 gives to more than one gem.

local makeSkillMod, makeFlagMod, makeSkillDataMod = ...

local ROOT = "Ext/Data1_0/"

-- Hand-made changes, one file per 1.0 skill issue, applied in this order after the exported data (see Tune/README.md)
local TUNES = {
	"Export",
	"Daggers",
	"Traps",
	"Swords",
	"Maces",
	"Spears",
	"Quarterstaffs",
	"Bows",
	"Crossbows",
	"Occult",
	"Elemental",
	"Primal",
	"Supports",
}

-- Skill types 1.0's data names that PoB's Data/Global.lua doesn't have yet. They get new numbers after PoB's highest.
local NEW_SKILL_TYPES = {
	"AppliesDecay",
	"AppliesParried",
	"Bone",
	"CanGainGlory",
	"CannotHaveCooldown",
	"CannotHaveUsageCondition",
	"ChannelSkillCanRequeue",
	"ConsumesInfusion",
	"CreatesGasCloud",
	"CreatesPackCompanion",
	"CreatesShades",
	"DoesNotBreakStealth",
	"Fragment",
	"IceFragment",
	"IsTempestBell",
	"Merging",
	"NotUsedByDuplicants",
	"ReadiedSkill",
	"ShieldSkill",
	"SupportedByBrutusBrain",
	"TriggeredByTrap",
	"AffectedByMinionDuration",
	"AppliesCoating",
	"AppliesWindBlades",
	"BuriedBlade",
	"ConsumesCoating",
	"CreatesBuriedBlades",
	"CreatesSandDisk",
	"EntersReadiedStance",
	"GrantsStealth",
	"KillingBlowsSliceEnemies",
	"OnlyGrantedFromOffhand",
	"OverchannelSkill",
	"ReadiedStance",
	"RequiresBothHands",
	"SupportedByArmourImplosion",
	"SupportedByDeadRinger",
	"SupportedByDemonMagus",
	"SupportedByMeginordLineage",
	"SupportedBySoleraisSpite",
	"ThrowsTrap",
	"TicksCooldownInStealth",
	"UsedByDemonShade",
}

-- Skill types 1.0 renamed. The same skills carry them, and PoB's calculations look for the old names, so the new
-- names are aliases of the old ones.
local RENAMED_SKILL_TYPES = {
	Hit = "Damage",
	Strike = "MeleeSingleTarget",
	TriggersOtherSkill = "Triggers",
}

local function exists(path)
	local file = io.open(path .. ".lua", "rb")
	if file then
		file:close()
		return true
	end
	return false
end

local function addSkillTypes()
	local highest = 0
	for _, id in pairs(SkillType) do
		if type(id) == "number" and id > highest then
			highest = id
		end
	end
	for _, name in ipairs(NEW_SKILL_TYPES) do
		if not SkillType[name] then
			highest = highest + 1
			SkillType[name] = highest
			SkillTypeName[highest] = name
		end
	end
	for name, oldName in pairs(RENAMED_SKILL_TYPES) do
		SkillType[name] = SkillType[oldName]
	end
end

local tunes = { }
local function loadTunes()
	for _, name in ipairs(TUNES) do
		if exists(ROOT .. "Tune/" .. name) then
			table.insert(tunes, LoadModule(ROOT .. "Tune/" .. name))
		end
	end
end

local function runTunes(stage, ...)
	for _, tune in ipairs(tunes) do
		if tune[stage] then
			tune[stage](...)
		end
	end
end

addSkillTypes()
loadTunes()

local overlay = { }

-- After PoB's skill files: the tunes' changes to the stat map every skill shares, 1.0's skills, then the tunes' skill
-- changes
function overlay.skills(skills, skillFiles)
	runTunes("statMap", data.skillStatMap, makeSkillMod, makeFlagMod, makeSkillDataMod)
	for _, name in ipairs(skillFiles) do
		if exists(ROOT .. "Skills/" .. name) then
			LoadModule(ROOT .. "Skills/" .. name)(skills, makeSkillMod, makeFlagMod, makeSkillDataMod)
		end
	end
	runTunes("skills", skills, makeSkillMod, makeFlagMod, makeSkillDataMod)
end

-- After PoB's gem list: 1.0's gems, then the tunes' gem changes
function overlay.gems(gems)
	for gemId, gem in pairs(LoadModule(ROOT .. "Gems")) do
		gems[gemId] = gem
	end
	runTunes("gems", gems)
end

-- 1.0's gem list has unique items' and ascendancies' own versions of gems, under the gem's name: Herald of Ash, Ice and
-- Thunder, Withering Presence (The Barrow Dweller, Apron of Emiran), Leylines, Conductive Runes, Fragments of the Past,
-- Remnants of Kalguur. Their ids start like this.
local OWN_VERSION = { "Metadata/Items/Gems/SkillGemUnique", "Metadata/Items/Gems/SkillGemAscendancy" }

local function isOwnVersion(gemId)
	for _, prefix in ipairs(OWN_VERSION) do
		if gemId:sub(1, #prefix) == prefix then
			return true
		end
	end
	return false
end

-- Gem names PoB looks gems up by (as Data.lua's setupGem makes them)
local function lookupNames(gem)
	local baseName = gem.name
	if gem.grantedEffect.support and gem.grantedEffectId ~= "SupportBarrage" then
		baseName = baseName .. " Support"
	end
	local names = { [baseName:lower()] = true }
	if gem.baseTypeName then
		names[gem.baseTypeName:lower()] = true
	end
	return names
end

-- After PoB has set up the gems. A name that several gems have gave whichever PoB set up last, which changes from one
-- start to the next (pairs() order). Now it gives the gem itself rather than an item's or an ascendancy's version of
-- it, and otherwise the first by id (Parry, Sword Slash and the other weapon variants). Those versions are marked as
-- PoB marks unique items' triggered versions (uniqueTriggered), so pasting the name and parsing an item's "Grants
-- Skill" line find the gem too. They stay in data.gems and data.skills under their own ids, for what grants them.
function overlay.gemNames(gems, gemForBaseName)
	local byName = { }
	for gemId, gem in pairs(gems) do
		if not gem.uniqueTriggered then
			for name in pairs(lookupNames(gem)) do
				byName[name] = byName[name] or { }
				table.insert(byName[name], gemId)
			end
		end
	end
	for name, ids in pairs(byName) do
		if #ids > 1 then
			table.sort(ids, function(a, b)
				local ownA, ownB = isOwnVersion(a), isOwnVersion(b)
				if ownA ~= ownB then
					return ownB
				end
				return a < b
			end)
			gemForBaseName[name] = ids[1]
			if not isOwnVersion(ids[1]) then
				for _, gemId in ipairs(ids) do
					if isOwnVersion(gemId) then
						gems[gemId].uniqueTriggered = true
					end
				end
			end
		end
	end
end

-- After PoB's base files: 1.0's bases, then the tunes' base changes
function overlay.bases(itemBases, baseFiles)
	-- The 1.0 export has no quality for some bases (91 shields) because the exporter didn't find their item files;
	-- those keep the quality PoB's base of the same id has
	local quality = { }
	for id, base in pairs(itemBases) do
		quality[id] = base.quality
	end
	for _, name in ipairs(baseFiles) do
		if exists(ROOT .. "Bases/" .. name) then
			LoadModule(ROOT .. "Bases/" .. name)(itemBases)
		end
	end
	for id, base in pairs(itemBases) do
		if base.quality == nil then
			base.quality = quality[id]
		end
	end
	runTunes("bases", itemBases)
end

return overlay
