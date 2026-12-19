-- Remaining skill fixes from parent issues #58–65, applied after upstream 1.0 data.
-- Exported gems, skills, bases and descriptions now come directly from upstream.

local makeSkillMod, makeFlagMod, makeSkillDataMod = ...

local ROOT = "Ext/Fixes/Skills1_0/"

-- Hand-made changes, one file per 1.0 skill issue, applied in this order after the exported data (see Skills1_0/README.md)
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
	"Squire",
}

local tunes = { }
local function loadTunes()
	for _, name in ipairs(TUNES) do
		table.insert(tunes, LoadModule(ROOT .. name))
	end
end

local function runTunes(stage, ...)
	for _, tune in ipairs(tunes) do
		if tune[stage] then
			tune[stage](...)
		end
	end
end

loadTunes()

local fixes = { }

-- After upstream skill files: shared stat mappings, then the remaining skill-specific changes.
function fixes.skills(skills)
	runTunes("statMap", data.skillStatMap, makeSkillMod, makeFlagMod, makeSkillDataMod)
	runTunes("skills", skills, makeSkillMod, makeFlagMod, makeSkillDataMod)
end

function fixes.gems(gems)
	runTunes("gems", gems)
end

function fixes.minions(minions)
	runTunes("minions", minions, makeSkillMod, makeFlagMod, makeSkillDataMod)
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
function fixes.gemNames(gems, gemForBaseName)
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

-- After upstream base files: the remaining trap base changes.
function fixes.bases(itemBases)
	runTunes("bases", itemBases)
end

return fixes
