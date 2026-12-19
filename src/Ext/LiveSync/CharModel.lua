-- Path of Building
--
-- Module: LiveSync CharModel
-- Turns a PoE2 API character (GET /character/poe2/<name>) into a normalized model that holds only what
-- defines the build, so that two fetches of an unchanged character hash the same.
-- Pure Lua: no PoB state is read, only common.sha1 for Hash().
--
local pairs = pairs
local next = next
local ipairs = ipairs
local type = type
local tostring = tostring
local tonumber = tonumber
local t_insert = table.insert
local t_sort = table.sort
local t_concat = table.concat
local s_format = string.format

local M = { }

-- Same names as ImportTab's slotMap, so a model slot is a PoB slot label.
M.SLOT_MAP = {
	["Weapon"] = "Weapon 1", ["Offhand"] = "Weapon 2", ["Weapon2"] = "Weapon 1 Swap", ["Offhand2"] = "Weapon 2 Swap",
	["Weapon3"] = "Weapon 1 Set 3", ["Offhand3"] = "Weapon 2 Set 3",
	["Helm"] = "Helmet", ["BodyArmour"] = "Body Armour", ["Gloves"] = "Gloves", ["Boots"] = "Boots",
	["Amulet"] = "Amulet", ["Ring"] = "Ring 1", ["Ring2"] = "Ring 2", ["Ring3"] = "Ring 3", ["Belt"] = "Belt",
	["IncursionArmLeft"] = "Arm 2", ["IncursionArmRight"] = "Arm 1", ["IncursionLegLeft"] = "Leg 2", ["IncursionLegRight"] = "Leg 1",
	["MercenaryCompanionWeapon"] = "Squire Weapon", ["MercenaryCompanionOffhand"] = "Squire Offhand",
	["MercenaryCompanionHelm"] = "Squire Helmet", ["MercenaryCompanionBodyArmour"] = "Squire Body Armour",
	["MercenaryCompanionGloves"] = "Squire Gloves", ["MercenaryCompanionBoots"] = "Squire Boots",
}

-- Display order of slots; anything not listed sorts after these, alphabetically.
M.SLOT_ORDER = {
	"Weapon 1", "Weapon 2", "Weapon 1 Swap", "Weapon 2 Swap", "Weapon 1 Set 3", "Weapon 2 Set 3", "Helmet", "Body Armour", "Gloves", "Boots",
	"Amulet", "Ring 1", "Ring 2", "Ring 3", "Belt", "Flask 1", "Flask 2", "Charm 1", "Charm 2", "Charm 3",
	"Arm 1", "Arm 2", "Leg 1", "Leg 2",
}

local rarityByFrameType = { [0] = "Normal", "Magic", "Rare", "Unique", [9] = "Relic", [10] = "Relic", [11] = "Normal", [12] = "Magic", [13] = "Rare", [14] = "Unique" }
local attributeNames = { Strength = true, Dexterity = true, Intelligence = true }
-- Item flags that change what an item does or can become; folded into the identity.
local itemFlags = { "sanctified", "desecrated", "mutated", "fractured", "mirrored", "doubleCorrupted", "split" }
-- ItemMod flags, folded into the mod line as a prefix ("fractured: +52 to maximum Life").
local modFlagOrder = { "crafted", "desecrated", "fractured", "mutated" }

-- Strip GGG markup: <<set:MS>>, <tag>{text}, [Tag|Text], [Text].
local function cleanText(text)
	if type(text) ~= "string" then
		return text ~= nil and tostring(text) or nil
	end
	text = text:gsub("<<[^>]*>>", "")
		:gsub("<[^>]+>{([^}]*)}", "%1")
		:gsub("%[([^|%]]+)%]", "%1")
		:gsub("%[[^|%]]+|([^|%]]+)%]", "%1")
	return text
end
M.CleanText = cleanText

local function sortedCopy(list)
	local out = { }
	for _, v in ipairs(list) do
		t_insert(out, v)
	end
	t_sort(out)
	return out
end

local function sortedUniqueInts(list)
	local seen, out = { }, { }
	if type(list) == "table" then
		for _, v in ipairs(list) do
			local n = tonumber(v)
			if n and not seen[n] then
				seen[n] = true
				t_insert(out, n)
			end
		end
	end
	t_sort(out)
	return out
end

-- Value of the first entry of an ItemProperty ({ name, values = {{ "text", type }} }).
local function propertyText(prop)
	return type(prop) == "table" and type(prop.values) == "table" and type(prop.values[1]) == "table" and prop.values[1][1] or nil
end

local function propertyNumber(prop)
	local text = propertyText(prop)
	return text and tonumber(tostring(text):match("%-?%d+")) or nil
end

local function findProperty(properties, wanted)
	if type(properties) ~= "table" then
		return nil
	end
	for index, prop in ipairs(properties) do
		if type(prop) == "table" and cleanText(prop.name) == wanted then
			return prop, index
		end
	end
end

-- Adds every line of a mod (string, or ItemMod { description, flags }) to out, with a prefix for its kind.
local function addModLines(out, mods, prefix)
	if type(mods) ~= "table" then
		return
	end
	for _, entry in ipairs(mods) do
		local text, flags
		if type(entry) == "table" then
			text, flags = entry.description, entry.flags
		else
			text = entry
		end
		if type(text) == "string" then
			local linePrefix = prefix or ""
			if type(flags) == "table" then
				for _, flag in ipairs(modFlagOrder) do
					if flags[flag] then
						linePrefix = linePrefix .. flag .. ": "
					end
				end
			end
			for line in text:gmatch("[^\r\n]+") do
				line = cleanText(line):gsub("^%s+", ""):gsub("%s+$", "")
				if line ~= "" then
					t_insert(out, linePrefix .. line)
				end
			end
		end
	end
end

local function grantedSkillLines(out, grantedSkills)
	if type(grantedSkills) ~= "table" then
		return
	end
	for _, prop in ipairs(grantedSkills) do
		if type(prop) == "table" then
			local name = cleanText(prop.name) or ""
			local value = cleanText(propertyText(prop))
			t_insert(out, "granted: " .. name .. (value and (": " .. value) or ""))
		end
	end
end

local function itemLabel(name, baseType, typeLine)
	if name and name ~= "" then
		return name .. ", " .. (baseType or typeLine or "?")
	end
	return typeLine or baseType or "?"
end

local normalizeItem

-- A socketed rune or soul core is identified by its base type; a socketed jewel by its label and mods.
local function socketedLine(socketed)
	local baseType = cleanText(socketed.baseType or socketed.typeLine) or "?"
	local name = cleanText(socketed.name)
	if (name and name ~= "") or socketed.frameType == 1 or socketed.frameType == 2 or socketed.frameType == 3 then
		local jewel = normalizeItem(socketed, "socket")
		return jewel.label .. " {" .. t_concat(jewel.mods, "; ") .. "}"
	end
	return baseType
end

normalizeItem = function(data, slot)
	local name = cleanText(data.name)
	if name == "" then
		name = nil
	end
	local typeLine = cleanText(data.typeLine)
	local baseType = cleanText(data.baseType) or typeLine
	local rarity = cleanText(data.rarity) or rarityByFrameType[tonumber(data.frameType) or -1]
	local mods = { }
	addModLines(mods, data.implicitMods, "implicit: ")
	addModLines(mods, data.explicitMods, nil)
	addModLines(mods, data.craftedMods, "crafted: ")
	addModLines(mods, data.fracturedMods, "fractured: ")
	addModLines(mods, data.desecratedMods, "desecrated: ")
	addModLines(mods, data.enchantMods, "enchant: ")
	addModLines(mods, data.runeMods, "rune: ")
	addModLines(mods, data.bondedMods, "bonded: ")
	addModLines(mods, data.veiledMods, "veiled: ")
	grantedSkillLines(mods, data.grantedSkills)
	t_sort(mods)
	local runes = { }
	if type(data.socketedItems) == "table" then
		for _, socketed in ipairs(data.socketedItems) do
			if type(socketed) == "table" then
				t_insert(runes, socketedLine(socketed))
			end
		end
	end
	t_sort(runes)
	local flags = { }
	for _, flag in ipairs(itemFlags) do
		if data[flag] == true or (flag == "mirrored" and data.duplicated == true) then
			t_insert(flags, flag)
		end
	end
	t_sort(flags)
	local qualityProp = findProperty(data.properties, "Quality")
	return {
		slot = slot,
		name = name,
		baseType = baseType,
		typeLine = typeLine,
		rarity = rarity,
		quality = qualityProp and propertyNumber(qualityProp) or 0,
		corrupted = data.corrupted == true,
		flags = flags,
		mods = mods,
		runes = runes,
		label = itemLabel(name, baseType, typeLine),
	}
end

-- Slot label for an API inventoryId (+ x for the multi-slot inventories), or nil to skip the item.
function M.SlotKey(inventoryId, x)
	if type(inventoryId) ~= "string" then
		return nil
	end
	x = tonumber(x) or 0
	if inventoryId == "Flask" then
		if x > 1 then
			return "Charm " .. (x - 1)
		end
		return "Flask " .. (x + 1)
	elseif inventoryId == "PassiveJewels" then
		return "Jewel " .. x
	elseif inventoryId == "Chakra" then
		return "Chakra " .. (x + 1)
	elseif M.SLOT_MAP[inventoryId] then
		return M.SLOT_MAP[inventoryId]
	elseif inventoryId == "MainInventory" or inventoryId == "ExpandedMainInventory" or inventoryId == "Cursor" then
		return nil
	end
	return inventoryId
end

local function addItems(target, list)
	if type(list) ~= "table" then
		return
	end
	for _, data in ipairs(list) do
		if type(data) == "table" then
			local slot = M.SlotKey(data.inventoryId, data.x)
			if slot then
				local key = slot
				local n = 1
				while target[key] do
					n = n + 1
					key = slot .. " #" .. n
				end
				target[key] = normalizeItem(data, key)
			end
		end
	end
end

-- Level, quality and corruption levels of a gem item, read the way ImportTab does: the gem's own level
-- ("N Levels from Gem") wins over the displayed total, and "N Levels from Corruption" is kept apart.
local function gemLevels(data)
	local level, quality, corruptLevel
	if type(data.properties) == "table" then
		for index, prop in ipairs(data.properties) do
			if type(prop) == "table" then
				local name = cleanText(prop.name)
				if name == "Level" then
					local fromGem
					for offset = 1, 2 do
						local text = propertyText(data.properties[index + offset])
						if text then
							text = tostring(text)
							fromGem = fromGem or (offset == 1 and text:match("(%d+) Levels? from Gem"))
							corruptLevel = corruptLevel or tonumber(text:match("(%-?%d+) Levels? from Corruption"))
						end
					end
					level = tonumber(fromGem) or propertyNumber(prop)
				elseif name == "Quality" then
					quality = propertyNumber(prop)
				end
			end
		end
	end
	return level, quality or 0, corruptLevel or 0
end

local function gemName(data)
	return cleanText(data.typeLine) or cleanText(data.baseType) or "?"
end

local function supportSortKey(s)
	return s_format("%s\31%05d\31%05d\31%05d\31%s", s.name, s.level or 0, s.quality or 0, (s.corruptLevel or 0) + 1000, s.corrupted and "1" or "0")
end

local serialize

local function normalizeSkill(data)
	local level, quality, corruptLevel = gemLevels(data)
	local supports = { }
	if type(data.socketedItems) == "table" then
		for _, socketed in ipairs(data.socketedItems) do
			if type(socketed) == "table" then
				local sLevel, sQuality, sCorruptLevel = gemLevels(socketed)
				t_insert(supports, { name = gemName(socketed), level = sLevel, quality = sQuality,
					corruptLevel = sCorruptLevel, corrupted = socketed.corrupted == true })
			end
		end
	end
	t_sort(supports, function(a, b) return supportSortKey(a) < supportSortKey(b) end)
	return {
		name = gemName(data),
		support = data.support == true,
		level = level,
		quality = quality,
		corruptLevel = corruptLevel,
		corrupted = data.corrupted == true,
		supports = supports,
	}
end

local function normalizeSkills(list)
	local byName, names = { }, { }
	if type(list) == "table" then
		for _, data in ipairs(list) do
			if type(data) == "table" then
				local skill = normalizeSkill(data)
				if not byName[skill.name] then
					byName[skill.name] = { }
					t_insert(names, skill.name)
				end
				t_insert(byName[skill.name], skill)
			end
		end
	end
	local skills = { }
	for _, name in ipairs(names) do
		local group = byName[name]
		if #group == 1 then
			group[1].key = name
		else
			-- Duplicates of one gem: order them by content so the API's array order does not matter.
			for _, skill in ipairs(group) do
				skill.sortKey = serialize(skill)
			end
			t_sort(group, function(a, b) return a.sortKey < b.sortKey end)
			for index, skill in ipairs(group) do
				skill.sortKey = nil
				skill.key = index == 1 and name or (name .. " #" .. index)
			end
		end
		for _, skill in ipairs(group) do
			t_insert(skills, skill)
		end
	end
	t_sort(skills, function(a, b) return a.key < b.key end)
	return skills
end

local function normalizePassives(passives)
	passives = type(passives) == "table" and passives or { }
	local sets = type(passives.specialisations) == "table" and passives.specialisations or { }
	local attributes = { }
	if type(passives.skill_overrides) == "table" then
		for nodeId, node in pairs(passives.skill_overrides) do
			local name = type(node) == "table" and cleanText(node.name)
			if name and attributeNames[name] and tonumber(nodeId) then
				attributes[tostring(tonumber(nodeId))] = name
			end
		end
	end
	local questStats = { }
	if type(passives.quest_stats) == "table" then
		for _, stat in ipairs(passives.quest_stats) do
			if type(stat) == "string" then
				t_insert(questStats, cleanText(stat))
			end
		end
	end
	t_sort(questStats)
	local alternate = passives.alternate_ascendancy
	if alternate ~= nil and type(alternate) ~= "string" and type(alternate) ~= "number" then
		alternate = nil
	end
	return {
		hashes = sortedUniqueInts(passives.hashes),
		weaponSet1 = sortedUniqueInts(sets.set1),
		weaponSet2 = sortedUniqueInts(sets.set2),
		weaponSet3 = sortedUniqueInts(sets.set3),
		attributes = attributes,
		alternateAscendancy = alternate,
		questStats = questStats,
	}
end

--- Normalizes an API character (or the { character = ... } response wrapper). Missing sections are empty.
function M.Normalize(char)
	if type(char) ~= "table" then
		char = { }
	end
	if type(char.character) == "table" then
		char = char.character
	end
	local model = {
		name = char.name,
		realm = char.realm,
		league = char.league,
		class = char.class,
		level = tonumber(char.level),
		passives = normalizePassives(char.passives),
		items = { },
		jewels = { },
		skills = normalizeSkills(char.skills),
	}
	addItems(model.items, char.equipment)
	addItems(model.jewels, char.jewels)
	addItems(model.items, char.squire)
	return model
end

-- Deterministic serialization: tables with keys 1..n are arrays, everything else is a map with sorted keys.
local function isArray(t)
	local n = #t
	local count = 0
	for _ in pairs(t) do
		count = count + 1
	end
	return count == n
end

local function serializeValue(value, out)
	local kind = type(value)
	if kind == "table" then
		if next(value) == nil then
			t_insert(out, "{}")
		elseif isArray(value) then
			t_insert(out, "[")
			for index, v in ipairs(value) do
				if index > 1 then
					t_insert(out, ",")
				end
				serializeValue(v, out)
			end
			t_insert(out, "]")
		else
			local keys = { }
			for k in pairs(value) do
				t_insert(keys, tostring(k))
			end
			t_sort(keys)
			t_insert(out, "{")
			for index, k in ipairs(keys) do
				if index > 1 then
					t_insert(out, ",")
				end
				local v = value[k]
				if v == nil then
					v = value[tonumber(k)]
				end
				t_insert(out, s_format("%q", k))
				t_insert(out, ":")
				serializeValue(v, out)
			end
			t_insert(out, "}")
		end
	elseif kind == "string" then
		t_insert(out, s_format("%q", value))
	elseif kind == "number" then
		if value == math.floor(value) and value > -1e15 and value < 1e15 then
			t_insert(out, s_format("%d", value))
		else
			t_insert(out, s_format("%.10g", value))
		end
	elseif kind == "boolean" then
		t_insert(out, value and "true" or "false")
	else
		t_insert(out, "null")
	end
end

serialize = function(value)
	local out = { }
	serializeValue(value, out)
	return t_concat(out)
end

--- Deterministic string of the identity fields (no character name, league or realm).
function M.Serialize(model)
	model = model or { }
	return serialize({
		class = model.class,
		level = model.level,
		passives = model.passives,
		items = model.items,
		jewels = model.jewels,
		skills = model.skills,
	})
end

--- Hex sha1 of Serialize(model).
function M.Hash(model)
	return common.sha1(M.Serialize(model))
end

--- Sort helper: index of a slot label in SLOT_ORDER (jewels and unknown slots after).
function M.SlotRank(slot)
	for index, name in ipairs(M.SLOT_ORDER) do
		if name == slot then
			return index
		end
	end
	if type(slot) == "string" and slot:match("^Jewel") then
		return #M.SLOT_ORDER + 1
	end
	return #M.SLOT_ORDER + 2
end

function M.CompareSlots(a, b)
	local ra, rb = M.SlotRank(a), M.SlotRank(b)
	if ra ~= rb then
		return ra < rb
	end
	local na, nb = tonumber(tostring(a):match("(%d+)$")), tonumber(tostring(b):match("(%d+)$"))
	if na and nb and na ~= nb and tostring(a):gsub("%d+$", "") == tostring(b):gsub("%d+$", "") then
		return na < nb
	end
	return tostring(a) < tostring(b)
end

return M
