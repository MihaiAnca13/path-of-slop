-- Path of Building (fork)
--
-- Module: Engine / Crafting
-- Structured item inspection and a deliberately small, honest crafting model. Affixes are separated from modifier
-- lines (hybrid modifiers count once), item level is checked against mod.level, and unsupported operations are
-- reported with reasons instead of guessed. Deterministic quality/rune socketing and a spawn-weight based
-- add-affix model are supported; game currency rules that are not established in repo data are marked unsupported.
--
local t_insert = table.insert
local t_remove = table.remove
local t_sort = table.sort
local m_floor = math.floor
local m_max = math.max
local m_min = math.min

local Sheet = LoadModule("Ext/Engine/Sheet")
local Combat = LoadModule("Ext/Engine/Combat")

local Work = LoadModule("Ext/Engine/Work")

local Crafting = { }

if type(data) == "table" and not data.runeforgingCrafts then
	local ok, crafts = pcall(LoadModule, "Data/VerisiumCrafts")
	if ok then data.runeforgingCrafts = crafts end
end

local materialsForAction, stepCost, stepMaterialEntries

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

local catalystNames = { "Flesh", "Neural", "Carapace", "Uul-Netol's", "Xoph's", "Tul's", "Esh's", "Chayula's", "Reaver", "Sibilant", "Skittering", "Adaptive", "Necrotic" }
local catalystDescriptors = { "Life", "Mana", "Defence", "Physical", "Fire", "Cold", "Lightning", "Chaos", "Attack", "Caster", "Speed", "Attribute", "Minion" }

local function round(value, places)
	local mult = 10 ^ (places or 0)
	if value >= 0 then
		return m_floor(value * mult + 0.5) / mult
	end
	return -m_floor(-value * mult + 0.5) / mult
end

local function copyTableShallow(tbl)
	local copy = { }
	for key, value in pairs(tbl or { }) do
		copy[key] = value
	end
	return copy
end

-- Versioned rule evidence for the supported game data version -------------------------------------------------
local GAME_VERSION = tostring(latestTreeVersion or "1_0")
local GAME_VERSION_DISPLAY = treeVersions and treeVersions[GAME_VERSION] and treeVersions[GAME_VERSION].display or GAME_VERSION:gsub("_", ".")
local EVIDENCE = {
	version = {
		source = "src/GameVersions.lua",
		version = GAME_VERSION_DISPLAY,
		what = "latestTreeVersion is the supported game data version for this repository",
	},
	quality = {
		source = "src/Classes/Item.lua (NormaliseQuality, SetBase); src/Data/Bases/*.lua (quality)",
		version = GAME_VERSION_DISPLAY,
		what = "Quality is a local item property with per-base maximum from src/Data/Bases/*.lua (20% for bases that define quality); charms and corrupted/mirrored items are not quality-modified, and sanctified items are blocked under sanctified crafting limits",
	},
	rune = {
		source = "src/Data/ModRunes.lua; src/Classes/ItemsTab.lua (GetValidRunesForItem); src/Classes/Item.lua (UpdateRunes)",
		version = GAME_VERSION_DISPLAY,
		what = "Rune definitions, per-base/unique/jewellery eligibility and deterministic socketed effects",
	},
	affix_model = {
		source = "src/Data/ModItem.lua; src/Data/ModVeiled.lua; src/Data/ModBloodmarked.lua; src/Classes/Item.lua (GetModSpawnWeight)",
		version = GAME_VERSION_DISPLAY,
		what = "Affix pools, groups, levels and spawn weights; does not establish in-game currency odds or roll distributions",
	},
	essence = {
		source = "src/Data/Essence.lua; src/Classes/ItemsTab.lua (ESSENCE source)",
		version = GAME_VERSION_DISPLAY,
		what = "Essence names, tier levels and item-type to modifier mappings; does not contain rarity transition, replacement, crafted-modifier limit or consumption rules",
	},
	special_states = {
		source = "src/Classes/Item.lua; src/Classes/ItemsTab.lua",
		version = GAME_VERSION_DISPLAY,
		what = "Corrupted, mirrored, sanctified, fractured, desecrated, bloodmarked and crafted flags and their modification checks",
	},
	currency_existence = {
		source = "src/Data/CurrencyNames.lua; src/Data/ModScalability.lua",
		version = GAME_VERSION_DISPLAY,
		what = "Named currency base types exist in the 1.0 data tables; the tables do not encode crafting outcome rules or odds",
	},
	runeforging_existence = {
		source = "src/Data/VerisiumCrafts.lua; src/Data/Bases/*.lua (Verisium bases); src/Modules/ItemTools.lua (addRuneforgingBaseVariants); src/Data/CurrencyNames.lua (Verisium and Alloy names)",
		version = GAME_VERSION_DISPLAY,
		what = "Source-to-runeforged/runemastered base mappings and transformed base definitions exist for unique base types (ItemTools applies them only to UNIQUE items); named Verisium/Alloy currencies exist in CurrencyNames.lua, but the exact cost table, non-unique transformation rules and some state eligibility rules are not in repo data",
	},
	emotions = {
		source = "src/Data/LiquidEmotions.lua; src/Classes/ItemsTab.lua (EMOTION source)",
		version = GAME_VERSION_DISPLAY,
		what = "Liquid emotion names, radiusJewel flag and jewel colour/type modifier mappings; jewel-enchant eligibility, application/replacement rules, consumption and roll distributions are not in repo data",
	},
	anoint = {
		source = "src/TreeData/1_0/tree.lua (node recipe); src/Export/Scripts/passivetree_ggg.lua (recipe emotion export); src/Data/LiquidEmotions.lua (emotion item names); src/Classes/ItemsTab.lua (isAnointable, anointItem, AnointDisplayItem); src/Classes/Item.lua (canBeAnointed, enchant slot flags); src/Modules/ModParser.lua (allocates)",
		version = GAME_VERSION_DISPLAY,
		what = "Each recipe node lists three emotion types; every emotion type maps to one non-Ancient distilled emotion currency item; anointing consumes those emotion items, sets an Allocates <notable> enchant line in the enchant slot, and is eligible for amulets or canBeAnointed items that are not corrupted/mirrored/sanctified",
	},
	catalyst = {
		source = "src/Classes/Item.lua (catalystList, catalystTags, getCatalystScalar); src/Classes/ItemsTab.lua (catalyst source and default quality 50 for Breach Ring, otherwise 20); src/Data/CurrencyNames.lua (JewelleryQuality <Type> Catalyst and JewelQuality Refined <Type> Catalyst names)",
		version = GAME_VERSION_DISPLAY,
		what = "Catalyst types, modifier-tag scaling and the distinct jewellery (<Type> Catalyst) versus jewel (Refined <Type> Catalyst) currency names exist; currency increments, quantity consumed, caps beyond item viewer defaults, replacement and eligibility rules are not in repo data",
	},
	artificer = {
		source = "src/Classes/ItemsTab.lua (socket count controls capped at 6); src/Data/Bases/*.lua (socketLimit 3 or 4); src/Data/CurrencyNames.lua (Artificer's Orb/Shard)",
		version = GAME_VERSION_DISPLAY,
		what = "Base socket limits (socketLimit 3 or 4) and direct socket-count editing (up to 6) exist; Artificer's Orb item-text eligibility/increment and one-orb cost are modeled, while special base exceptions and any consumption rules beyond one orb are not in repo data",
	},
	currency_rules = {
		source = "PoE2DB item text (https://poe2db.tw/us/Orb_of_Transmutation, Orb_of_Alteration, Orb_of_Augmentation, Regal_Orb, Exalted_Orb, Chaos_Orb, Orb_of_Annulment, Fracturing_Orb; retrieved 2026-12-22); src/Data/ModItem.lua spawn weights",
		version = GAME_VERSION_DISPLAY,
		what = "Item eligibility, consumption and effects for the basic currency orbs come from the game item text; random modifier selection uses PoB spawn weights as a model, not verified in-game odds, and roll values remain caller-selected or midpoint",
	},
	sanctify_rules = {
		source = "PoE2DB Sanctified Items and Omen of Sanctification (https://poe2db.tw/us/Sanctified_Items, https://poe2db.tw/us/Omen_of_Sanctification; retrieved 2026-12-22); src/Classes/Item.lua (Sanctified flag, corruptedRange)",
		version = GAME_VERSION_DISPLAY,
		what = "Omen of Sanctification makes the next Divine Orb used on a Rare item Sanctify it; Sanctifying multiplies each modifier value by a random 78%-122% value and marks the item Sanctified, preventing most further crafting",
	},
	desecrate_rules = {
		source = "PoE2DB Desecrated Modifiers (https://poe2db.tw/us/Desecrated_Modifiers; retrieved 2026-12-22); src/Data/ModVeiled.lua; src/Modules/Data.lua (Desecrated = ModVeiled); src/Classes/ItemsTab.lua (DESECRATED source); src/Data/CurrencyNames.lua (AbyssalBenchTicket* material names)",
		version = GAME_VERSION_DISPLAY,
		what = "Desecrating adds an Unrevealed Desecrated modifier, removing a random modifier when full; items with Desecrated modifiers cannot be Desecrated again and Desecrated modifiers cannot be Fractured; AbyssalBenchTicket* currency names (Preserved Rib, Ancient Collarbone, etc.) exist in CurrencyNames.lua, but the mapping to desecration material, exact cost/quantity and odds are not in repo data",
	},
	runeforge_rules = {
		source = "PoE2DB Runeforging and Verisium (https://poe2db.tw/us/Runeforging, https://poe2db.tw/us/Verisium; retrieved 2026-12-22); src/Data/VerisiumCrafts.lua; src/Modules/ItemTools.lua; src/Data/CurrencyNames.lua (Verisium and Alloy currencies)",
		version = GAME_VERSION_DISPLAY,
		what = "Verisium Runeforging transforms matching bases to runeforged/runemastered base variants and unique runeforging upgrades lower-level unique bases; base mappings are in repo data, while the exact Verisium/Alloy cost table, non-unique transformation rules and some eligibility/state rules are not",
	},
	emotion_rules = {
		source = "PoE2DB Liquid Emotions (https://poe2db.tw/us/Liquid_Emotions; retrieved 2026-12-22); src/Data/LiquidEmotions.lua; src/Classes/ItemsTab.lua (EMOTION source)",
		version = GAME_VERSION_DISPLAY,
		what = "A distilled emotion removes a random modifier and augments a Rare Basic Jewel (or Time-Lost Jewel for Ancient emotions) with a guaranteed Crafted modifier mapped by jewel colour; the mapped modifiers are in LiquidEmotions.lua",
	},
	catalyst_rules = {
		source = "PoE2DB Flesh Catalyst / Refined Flesh Catalyst (https://poe2db.tw/us/Flesh_Catalyst; retrieved 2026-12-22); src/Classes/Item.lua (catalystList, catalystTags, getCatalystScalar); src/Classes/ItemsTab.lua (default catalyst quality 50 for Breach Ring, otherwise 20); src/Data/CurrencyNames.lua (JewelleryQuality <Type> Catalyst, JewelQuality Refined <Type> Catalyst)",
		version = GAME_VERSION_DISPLAY,
		what = "Catalysts add quality enhancing matching modifiers on rings/amulets or jewels and replace other quality types; jewellery uses <Type> Catalyst and jewels use Refined <Type> Catalyst in repo data; the item model scales matching modifier values, while exact currency increment/quantity and caps beyond the item viewer defaults are not in repo data",
	},
	artificer_rules = {
		source = "PoE2DB Artificer's Orb (https://poe2db.tw/us/Artificers_Orb; retrieved 2026-12-22); src/Classes/ItemsTab.lua (socket count controls capped at 6); src/Data/Bases/*.lua (socketLimit 3 or 4)",
		version = GAME_VERSION_DISPLAY,
		what = "Artificer's Orb adds one Augment Socket to a Martial Weapon, wand, staff or Armour; base socketLimit 3 or 4 and the item viewer socket count edit (up to 6) are in repo data; special base exceptions and consumption rules beyond one orb are not",
	},
	corruption = {
		source = "src/Data/ModCorrupted.lua; src/Export/Scripts/ScriptResources/CorruptedModWeights.lua; src/Classes/ItemsTab.lua (CorruptDisplayItem, corruptible); src/Classes/Item.lua (corrupted, doubleCorrupted, corruptible, corruptedRange)",
		version = GAME_VERSION_DISPLAY,
		what = "Corrupted/SpecialCorrupted pools, corrupted/doubleCorrupted flags, a corruptible UI flag and a PoE 1 placeholder editor exist; CorruptDisplayItem is explicitly marked as a PoE 1 placeholder with manual enchant/range controls, and CorruptedModWeights.lua is an export-script whitelist/blacklist resource, so 1.0 corruption eligibility, material/cost, consumption and outcome distribution are not encoded in repo data",
	},
}

local function copyEvidence(keys)
	local list = { }
	for _, key in ipairs(keys or { }) do
		if EVIDENCE[key] then
			t_insert(list, copyTableShallow(EVIDENCE[key]))
		end
	end
	return jsonArray(list)
end

local function ruleCoverage(unsupportedList)
	local coverage = {
		gameVersion = GAME_VERSION_DISPLAY,
		treeVersion = GAME_VERSION,
		versionEvidence = copyEvidence({ "version" }),
		verified = jsonArray({
			{
				id = "rune",
				status = "verified",
				evidence = copyEvidence({ "rune", "special_states" }),
				what = "Deterministic socketing of a valid rune into an empty socket; material quantity 1 rune; effect from data/ModRunes.lua.",
			},
			{
				id = "anoint",
				status = "verified",
				evidence = copyEvidence({ "anoint", "special_states", "emotions" }),
				what = "Deterministic anointment of an amulet or canBeAnointed item from a TreeData/1_0 recipe; consumes the three mapped distilled emotion items and sets an Allocates <notable> enchant line in the chosen enchant slot.",
			},
			{
				id = "quality",
				status = "partially_verified",
				evidence = copyEvidence({ "quality", "special_states" }),
				what = "Deterministic direct quality target edit is verified; currency increment outcomes and number of currency items consumed are not modeled.",
			},
			{
				id = "catalyst",
				status = "partially_verified",
				evidence = copyEvidence({ "catalyst_rules", "catalyst", "special_states" }),
				what = "Direct catalyst type/quality property edit and matching-modifier scaling are verified from item data; exact currency increment/quantity and caps beyond viewer defaults are not modeled.",
			},
			{
				id = "artificer",
				status = "partially_verified",
				evidence = copyEvidence({ "artificer_rules", "artificer", "special_states" }),
				what = "Adding one Augment Socket to eligible martial weapons/wands/staves/sceptres/armour with base socketLimit is verified from game item text and repo data; special base exceptions and consumption rules beyond one Artificer's Orb are not in repo data.",
			},
			{
				id = "runeforge",
				status = "partially_verified",
				evidence = copyEvidence({ "runeforge_rules", "runeforging_existence", "special_states" }),
				what = "Unique runeforging base-variant transformation is deterministic from VerisiumCrafts/base data; exact Verisium/Alloy cost, non-unique transformation and some state eligibility rules are not in repo data.",
			},
		}),
		modeled = jsonArray({
			{
				id = "add_affix",
				status = "modeled_not_verified_game_odds",
				evidence = copyEvidence({ "affix_model", "special_states" }),
				what = "Spawn-weight add-affix model using PoB data and mod.level <= itemLevel; probabilities are model inputs, not in-game currency odds, and roll values default to the caller/midpoint.",
				unverifiedAssumptions = jsonArray({
					"PoB spawn weights equal in-game affix selection weights.",
					"Roll values are uniformly or caller chosen; the game's actual roll distribution is not modeled.",
					"Side selection when both sides are open is caller supplied rather than modeled.",
				}),
			},
			{
				id = "currency",
				status = "modeled_not_verified_game_odds",
				evidence = copyEvidence({ "currency_rules", "special_states" }),
				what = "Transmute, alter, augment, regal, exalt, chaos and annul eligibility/consumption/effects come from game item text; random affix selection uses PoB spawn weights and roll values are caller/midpoint.",
				unverifiedAssumptions = jsonArray({
					"PoB spawn weights are model inputs, not verified in-game currency odds.",
					"Roll values and side-selection/multi-modifier count distributions are modeled, not verified.",
				}),
			},
			{
				id = "fracture",
				status = "modeled_not_verified_game_odds",
				evidence = copyEvidence({ "currency_rules", "special_states", "affix_model" }),
				what = "Fracturing Orb eligibility/effect are from game item text; random selection among at least four Fracturable non-desecrated modifiers is modeled uniformly.",
				unverifiedAssumptions = jsonArray({ "Random fracture selection odds are modeled as uniform, not verified in-game odds." }),
			},
			{
				id = "sanctify",
				status = "modeled_not_verified_game_odds",
				evidence = copyEvidence({ "sanctify_rules", "special_states" }),
				what = "Omen of Sanctification + Divine Orb effect/consumption and 78%-122% per-modifier scaling are from game text; per-modifier multipliers are caller-supplied or midpoint.",
				unverifiedAssumptions = jsonArray({ "Exact 78%-122% roll distribution is not modeled." }),
			},
			{
				id = "desecrate",
				status = "modeled_not_verified_game_odds",
				evidence = copyEvidence({ "desecrate_rules", "affix_model", "special_states" }),
				what = "Desecrated modifier pools come from ModVeiled/PoB data and effect/limit text from game text; CurrencyNames.lua has AbyssalBenchTicket* material names but their mapping to desecration material/cost and selection odds are not verified.",
				unverifiedAssumptions = jsonArray({ "Desecration material identity/cost and selection odds are not verified from repo data." }),
			},
			{
				id = "emotion",
				status = "modeled_not_verified_game_odds",
				evidence = copyEvidence({ "emotion_rules", "emotions", "special_states" }),
				what = "Distilled emotion removal/crafted-modifier effect and colour mappings come from game text/LiquidEmotions.lua; removal/multi-modType selection and roll values are modeled.",
				unverifiedAssumptions = jsonArray({ "Random removal odds, multi-modType selection and roll distributions are modeled, not verified." }),
			},
		}),
		hypothetical = jsonArray({
			{
				id = "essence",
				status = "hypothetical_experiment",
				evidence = copyEvidence({ "essence", "special_states" }),
				what = "Adds the mapped essence modifier for the item type from data/Essence.lua to an open slot as an independently callable experiment.",
				limits = jsonArray({
					"Rarity transition (magic to rare), replacement/removal behaviour, crafted-modifier limit and actual consumption rules are not verified from repo data.",
					"Roll distribution is caller-selected or midpoint, not a verified game distribution.",
				}),
			},
		}),
		unsupported = jsonArray({ }),
		unverifiedAssumptions = jsonArray({
			"PoB spawn weights are model inputs and do not prove in-game odds.",
			"Game currency outcome rules are not encoded in repo data and are not inferred from Path of Exile 1.",
		}),
	}
	for _, entry in ipairs(unsupportedList or { }) do
		t_insert(coverage.unsupported, {
			id = entry.id,
			name = entry.name,
			status = "unsupported",
			evidence = entry.evidence or copyEvidence({ "currency_existence" }),
			missingEvidence = entry.missingEvidence or entry.reason,
			reason = entry.reason,
		})
	end
	return coverage
end

local function isFiniteNumber(value)
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function normalizeCurrency(value)
	if value == nil or value == "" then
		return nil
	end
	return tostring(value)
end

local function parseBudget(value, defaultCurrency)
	if value == nil then
		return nil
	end
	local amount, currency
	if type(value) == "table" then
		amount = tonumber(value.amount ~= nil and value.amount or value.value)
		currency = normalizeCurrency(value.currency or value.currencyName or defaultCurrency)
		if value.known == false then
			error("budget is marked unknown; supply a finite non-negative amount", 0)
		end
	else
		amount = tonumber(value)
		currency = normalizeCurrency(defaultCurrency)
	end
	if not isFiniteNumber(amount) or amount < 0 then
		error("budget must be a non-negative finite number (or { amount, currency })", 0)
	end
	return { amount = amount, currency = currency, known = true }
end

-- Price, currency and observed conversion handling ----------------------------------------------------------

local PRICE_META_KEYS = {
	currency = true, defaultCurrency = true, priceCurrency = true, budgetCurrency = true,
	rates = true, currencyRates = true, conversions = true, conversionRates = true,
	observedRates = true, baseCurrency = true, targetCurrency = true, source = true,
	observedAt = true, timestamp = true, depth = true, league = true,
}

local function parsePriceValue(raw, defaultCurrency, label)
	label = label or "price"
	if raw == nil then
		return { known = false, currency = normalizeCurrency(defaultCurrency), reason = "price not supplied" }
	end
	if type(raw) == "table" then
		if raw.known == false then
			return {
				known = false,
				currency = normalizeCurrency(raw.currency or raw.currencyName or defaultCurrency),
				reason = raw.reason or "price marked unknown",
			}
		end
		local amount = tonumber(raw.amount ~= nil and raw.amount or raw.value)
		if not isFiniteNumber(amount) or amount < 0 then
			error(label .. " must be a finite non-negative number", 0)
		end
		return {
			amount = amount,
			currency = normalizeCurrency(raw.currency or raw.currencyName or defaultCurrency),
			known = true,
			typed = true,
		}
	end
	local amount = tonumber(raw)
	if not isFiniteNumber(amount) or amount < 0 then
		error(label .. " must be a finite non-negative number", 0)
	end
	return {
		amount = amount,
		currency = normalizeCurrency(defaultCurrency),
		known = true,
		typed = false,
	}
end

local function newCostRecord()
	return {
		byCurrency = { },
		conversions = { },
		unknownReasons = { },
		known = true,
	}
end

local function addUniqueEntry(list, seen, entry, key)
	key = key or tostring(entry)
	if not seen[key] then
		seen[key] = true
		t_insert(list, entry)
	end
end

local function addCostAmount(cost, amount, currency)
	if not isFiniteNumber(amount) or amount < 0 then
		error("cost must be a finite non-negative number", 0)
	end
	local key = currency or "unspecified"
	cost.byCurrency[key] = (cost.byCurrency[key] or 0) + amount
end

local function mergeCostRecords(a, b)
	local out = newCostRecord()
	out.known = (a.known ~= false) and (b.known ~= false)
	for key, amount in pairs(a.byCurrency or { }) do
		out.byCurrency[key] = (out.byCurrency[key] or 0) + amount
	end
	for key, amount in pairs(b.byCurrency or { }) do
		out.byCurrency[key] = (out.byCurrency[key] or 0) + amount
	end
	local seenConversions = { }
	for _, entry in ipairs(a.conversions or { }) do
		addUniqueEntry(out.conversions, seenConversions, copyTableShallow(entry),
			table.concat({ tostring(entry.from), tostring(entry.to), tostring(entry.rate), tostring(entry.source), tostring(entry.observedAt), tostring(entry.depth) }, "|"))
	end
	for _, entry in ipairs(b.conversions or { }) do
		addUniqueEntry(out.conversions, seenConversions, copyTableShallow(entry),
			table.concat({ tostring(entry.from), tostring(entry.to), tostring(entry.rate), tostring(entry.source), tostring(entry.observedAt), tostring(entry.depth) }, "|"))
	end
	local seenReasons = { }
	for _, list in ipairs({ a.unknownReasons or { }, b.unknownReasons or { } }) do
		for _, reason in ipairs(list) do
			addUniqueEntry(out.unknownReasons, seenReasons, reason, tostring(reason))
		end
	end
	return out
end

local function costFromPrice(price)
	local cost = newCostRecord()
	if price.known == false then
		cost.known = false
		t_insert(cost.unknownReasons, price.reason or "price unknown")
	else
		addCostAmount(cost, price.amount, price.currency)
	end
	return cost
end

local function collectObservedRates(request, prices, defaultTarget)
	local rates = { }
	local seen = { }
	local function addRateEntry(from, to, rate, meta)
		from = normalizeCurrency(from)
		to = normalizeCurrency(to)
		if not from or not to or from == to then
			return
		end
		local numeric = tonumber(rate)
		if not isFiniteNumber(numeric) or numeric <= 0 then
			error("currency rate must be a positive finite number", 0)
		end
		local entry = {
			from = from,
			to = to,
			rate = numeric,
			source = meta and meta.source or nil,
			observedAt = meta and meta.observedAt or nil,
			observedText = meta and meta.observedText or nil,
			depth = meta and meta.depth or nil,
			league = meta and meta.league or nil,
		}
		local key = table.concat({ from, to, tostring(numeric), tostring(entry.source), tostring(entry.observedAt), tostring(entry.depth) }, "|")
		if not seen[key] then
			seen[key] = true
			t_insert(rates, entry)
		end
	end
	local function parseEntry(entry, fromHint, sourceDefault)
		if type(entry) ~= "table" then
			return
		end
		local from = entry.from or entry.fromCurrency or fromHint
		local to = entry.to or entry.toCurrency or entry.currency or entry.currencyName
		if type(entry.pair) == "string" then
			local a, b = entry.pair:match("^%s*([^:/]+)%s*[:/]%s*([^:/]+)%s*$")
			if a and b then
				from = from or a
				to = to or b
			end
		end
		local observed = entry.observedAt or entry.timestamp or entry.updatedAt
		local observedAt, observedText = observed, nil
		if type(observed) == "string" then
			observedText = observed
		end
		local meta = {
			source = entry.source or sourceDefault,
			observedAt = observedAt,
			observedText = observedText,
			depth = entry.depth,
			league = entry.league,
		}
		local rate = entry.rate or entry.amount or entry.value
		if from and to and rate ~= nil then
			addRateEntry(from, to, rate, meta)
		elseif from and rate ~= nil and defaultTarget then
			addRateEntry(from, defaultTarget, rate, meta)
		end
	end
	local function parseSource(source, sourceDefault, baseHint)
		if type(source) ~= "table" then
			return
		end
		if type(source.rates) == "table" then
			parseSource(source.rates, source.source or sourceDefault, source.base or baseHint)
			return
		end
		if type(source.conversions) == "table" then
			parseSource(source.conversions, source.source or sourceDefault, source.base or baseHint)
			return
		end
		local sourceMeta = source.source or sourceDefault
		local observed = source.observedAt or source.timestamp or source.updatedAt
		local meta = {
			source = sourceMeta,
			observedAt = observed,
			observedText = type(observed) == "string" and observed or nil,
			depth = source.depth,
			league = source.league,
		}
		if #source > 0 then
			for _, entry in ipairs(source) do
				if type(entry) == "table" then
					local merged = copyTableShallow(entry)
					merged.source = entry.source or meta.source
					merged.observedAt = entry.observedAt or entry.timestamp or entry.updatedAt or meta.observedAt
					merged.depth = entry.depth or meta.depth
					merged.league = entry.league or meta.league
					parseEntry(merged, nil, meta.source)
				end
			end
			return
		end
		for key, entry in pairs(source) do
			if not PRICE_META_KEYS[key] then
				local from, to
				if type(key) == "string" then
					local a, b = key:match("^([^:/]+)[:/](.+)$")
					if a and b then
						from, to = a, b
					else
						from = key
					end
				end
				if type(entry) == "table" then
					local merged = copyTableShallow(entry)
					merged.from = merged.from or merged.fromCurrency or from
					merged.to = merged.to or merged.toCurrency or merged.currency or to or baseHint or defaultTarget
					merged.source = merged.source or meta.source
					merged.observedAt = merged.observedAt or merged.timestamp or merged.updatedAt or meta.observedAt
					merged.depth = merged.depth or meta.depth
					merged.league = merged.league or meta.league
					parseEntry(merged, from, meta.source)
				elseif tonumber(entry) then
					local target = to or baseHint or defaultTarget
					if from and target then
						addRateEntry(from, target, entry, meta)
					end
				end
			end
		end
	end
	for _, key in ipairs({ "currencyRates", "conversionRates", "observedRates", "rates" }) do
		if request and request[key] ~= nil then
			parseSource(request[key], normalizeCurrency(request.source), normalizeCurrency(request.baseCurrency))
		end
	end
	if type(prices) == "table" then
		for _, key in ipairs({ "currencyRates", "conversionRates", "observedRates", "rates", "conversions" }) do
			if prices[key] ~= nil then
				parseSource(prices[key], normalizeCurrency(prices.source), normalizeCurrency(prices.baseCurrency))
			end
		end
	end
	return rates
end

local function findObservedRate(rates, from, to)
	local fromLower, toLower = tostring(from):lower(), tostring(to):lower()
	for _, entry in ipairs(rates or { }) do
		if tostring(entry.from):lower() == fromLower and tostring(entry.to):lower() == toLower then
			return entry
		end
	end
	return nil
end

local function resolveCostRecord(cost, targetCurrency, rates)
	local result = {
		known = cost.known ~= false,
		currency = normalizeCurrency(targetCurrency),
		byCurrency = copyTableShallow(cost.byCurrency or { }),
		conversions = { },
		unknownReasons = { },
		amount = nil,
	}
	local seenConversions, seenReasons = { }, { }
	for _, reason in ipairs(cost.unknownReasons or { }) do
		addUniqueEntry(result.unknownReasons, seenReasons, reason, tostring(reason))
	end
	if not result.known then
		return result
	end
	local keys = { }
	for key in pairs(result.byCurrency) do
		t_insert(keys, key)
	end
	t_sort(keys)
	if not targetCurrency then
		if #keys == 0 then
			result.amount = 0
			return result
		elseif #keys == 1 then
			local key = keys[1]
			result.amount = result.byCurrency[key]
			result.currency = key ~= "unspecified" and key or nil
			return result
		end
		result.known = false
		result.currency = nil
		addUniqueEntry(result.unknownReasons, seenReasons,
			"multiple currencies without a conversion target: " .. table.concat(keys, ", "),
			table.concat(keys, ","))
		return result
	end
	local targetKey = normalizeCurrency(targetCurrency) or "unspecified"
	local total = 0
	for _, key in ipairs(keys) do
		local amount = result.byCurrency[key]
		if key == targetKey then
			total = total + amount
		elseif key == "unspecified" or targetKey == "unspecified" then
			result.known = false
			addUniqueEntry(result.unknownReasons, seenReasons,
				("cannot compare unspecified currency with '%s'"):format(targetKey),
				"unspecified:" .. targetKey)
		else
			local rate = findObservedRate(rates, key, targetKey)
			if not rate then
				result.known = false
				addUniqueEntry(result.unknownReasons, seenReasons,
					("no observed conversion rate from %s to %s"):format(key, targetKey),
					key .. "->" .. targetKey)
			else
				total = total + amount * rate.rate
				addUniqueEntry(result.conversions, seenConversions, copyTableShallow(rate),
					table.concat({ rate.from, rate.to, tostring(rate.rate), tostring(rate.source), tostring(rate.observedAt), tostring(rate.depth) }, "|"))
			end
		end
	end
	if result.known then
		result.amount = total
		result.currency = targetKey ~= "unspecified" and targetKey or nil
	end
	return result
end

local function resolveCostWithFallback(cost, targetCurrency, rates)
	local resolved = resolveCostRecord(cost, targetCurrency, rates)
	if not resolved.known and targetCurrency then
		local own = resolveCostRecord(cost, nil, rates)
		if own.known then
			own.targetCurrencyUnavailable = true
			own.targetUnknownReasons = resolved.unknownReasons
			return own
		end
	end
	return resolved
end

local function compareCostRecordToBudget(costRecord, resolved, budget, rates)
	if budget == nil then
		return nil, nil, nil, { }, nil
	end
	if not resolved.known then
		return nil, false, (resolved.unknownReasons or { })[1] or "cost is unknown", { }, nil
	end
	local budgetCurrency = budget.currency
	local costCurrency = resolved.currency
	if budgetCurrency == nil then
		if costCurrency ~= nil then
			return nil, false, ("cost currency '%s' cannot be compared with an unspecified budget currency"):format(tostring(costCurrency)), { }, nil
		end
		return resolved.amount <= budget.amount, true, nil, { }, costCurrency
	end
	if costCurrency == nil then
		return nil, false, ("budget currency '%s' cannot be compared with an unspecified cost currency"):format(tostring(budgetCurrency)), { }, nil
	end
	if tostring(budgetCurrency):lower() == tostring(costCurrency):lower() then
		return resolved.amount <= budget.amount, true, nil, { }, costCurrency
	end
	local converted = resolveCostRecord(costRecord, budgetCurrency, rates)
	if not converted.known then
		return nil, false, (converted.unknownReasons or { })[1] or "currency conversion is unknown", converted.conversions or { }, converted.currency
	end
	return converted.amount <= budget.amount, true, nil, converted.conversions or { }, converted.currency
end

local function costContext(request, planMeta)
	request = request or { }
	local prices = request.prices or (planMeta and planMeta.prices)
	local budgetTableCurrency = type(request.budget) == "table"
		and normalizeCurrency(request.budget.currency or request.budget.currencyName) or nil
	local defaultCurrency = normalizeCurrency(
		request.priceCurrency or request.currency or request.defaultCurrency
		or (type(prices) == "table" and (prices.defaultCurrency or prices.currency)))
	local budgetDefault = normalizeCurrency(
		request.budgetCurrency or request.currency or request.defaultCurrency
		or budgetTableCurrency
		or (type(prices) == "table" and (prices.currency or prices.defaultCurrency)))
	local targetCurrency = normalizeCurrency(request.targetCurrency) or budgetDefault or defaultCurrency
	local rates = collectObservedRates(request, prices, targetCurrency)
	if type(prices) == "table" then
		for key, value in pairs(prices) do
			if not PRICE_META_KEYS[key] then
				parsePriceValue(value, defaultCurrency, "price '" .. tostring(key) .. "'")
			end
		end
	end
	return {
		request = request,
		prices = prices,
		defaultCurrency = defaultCurrency,
		budgetDefault = budgetDefault,
		targetCurrency = targetCurrency,
		rates = rates,
	}
end

local function addBudgetCompareFields(result, budget, costResolved, ctx)
	if budget == nil then
		result.budget = nil
		result.withinBudget = nil
		result.budgetCurrency = nil
		result.budgetComparable = nil
		return
	end
	result.budget = budget.amount
	result.budgetCurrency = budget.currency
	if not costResolved.known then
		result.withinBudget = nil
		result.budgetComparable = nil
		result.budgetUnknownReason = (costResolved.unknownReasons or { })[1] or "cost is unknown"
		return
	end
	local costCurrency = costResolved.currency
	if budget.currency == nil and costCurrency ~= nil then
		result.withinBudget = nil
		result.budgetComparable = false
		result.budgetUnknownReason = ("cost currency '%s' cannot be compared with an unspecified budget currency"):format(tostring(costCurrency))
		return
	elseif budget.currency ~= nil and costCurrency == nil then
		result.withinBudget = nil
		result.budgetComparable = false
		result.budgetUnknownReason = ("budget currency '%s' cannot be compared with an unspecified cost currency"):format(tostring(budget.currency))
		return
	elseif budget.currency ~= nil and costCurrency ~= nil and tostring(budget.currency):lower() ~= tostring(costCurrency):lower() then
		result.withinBudget = nil
		result.budgetComparable = false
		result.budgetUnknownReason = ("cost currency '%s' cannot be compared with budget currency '%s'"):format(tostring(costCurrency), tostring(budget.currency))
		return
	end
	result.budgetComparable = true
	result.withinBudget = costResolved.amount <= budget.amount
end

local function parseItem(raw)
	if type(raw) ~= "string" or raw == "" then
		return nil, "item text is empty"
	end
	local ok, item = pcall(function()
		return new("Item"):Item(raw)
	end)
	if not ok or not item or not item.base then
		return nil, "PoB can't read this item"
	end
	return item
end

local function cloneItem(item)
	local ok, copy = pcall(function()
		return new("Item"):Item(item:BuildRaw())
	end)
	if not ok or not copy or not copy.base then
		return nil
	end
	return copy
end

local function rawStateText(state, seen)
	seen = seen or { }
	if type(state) == "string" then
		return state ~= "" and state or nil
	end
	if type(state) ~= "table" or seen[state] then
		return nil
	end
	seen[state] = true
	if type(state.BuildRaw) == "function" and state.base then
		return state
	end
	for _, key in ipairs({ "raw", "text", "itemRaw", "itemText", "modText" }) do
		if type(state[key]) == "string" and state[key] ~= "" then
			return state[key]
		end
	end
	for _, key in ipairs({ "observed", "updated", "state", "item", "observation" }) do
		local found = rawStateText(state[key], seen)
		if found ~= nil then
			return found
		end
	end
	return nil
end

local function itemFromState(state, label)
	if type(state) == "string" then
		return parseItem(state)
	end
	if type(state) ~= "table" then
		return nil, label .. " is not item text or an observation/state table"
	end
	if type(state.BuildRaw) == "function" and state.base then
		return state
	end
	local raw = rawStateText(state, { })
	if raw == nil then
		return nil, label .. " has no item text"
	end
	if type(raw) == "table" and type(raw.BuildRaw) == "function" and raw.base then
		return raw
	end
	return parseItem(raw)
end

local function itemFromRequest(build, request)
	request = type(request) == "table" and request or { }
	if request.observed ~= nil and request.observed ~= false then
		return itemFromState(request.observed, "observed state")
	end
	if request.initialState ~= nil and request.initialState ~= false then
		return itemFromState(request.initialState, "initial state")
	end
	if type(request.raw) == "string" then
		return parseItem(request.raw)
	elseif type(request.text) == "string" then
		return parseItem(request.text)
	elseif request.id ~= nil then
		local item = build and build.itemsTab and build.itemsTab.items[tonumber(request.id)]
		if not item then return nil, "the build has no item " .. tostring(request.id) end
		return item
	elseif request.item ~= nil then
		local ref = request.item
		if type(ref) == "string" then
			return parseItem(ref)
		elseif type(ref) == "table" and type(ref.BuildRaw) == "function" and ref.base then
			return ref
		elseif type(ref) == "table" then
			if type(ref.raw) == "string" then
				return parseItem(ref.raw)
			elseif type(ref.text) == "string" then
				return parseItem(ref.text)
			elseif ref.id ~= nil then
				local item = build and build.itemsTab and build.itemsTab.items[tonumber(ref.id)]
				if not item then return nil, "the build has no item " .. tostring(ref.id) end
				return item
			elseif ref.db and ref.name then
				pcall(function() LoadModule("Ext/Engine/Items").Catalog(build, ref.db) end)
				local db = ref.db == "unique" and main.uniqueDB or main.rareDB
				local item = db and db.list and db.list[ref.name]
				if not item then return nil, "PoB has no " .. tostring(ref.db) .. " named " .. tostring(ref.name) end
				return item
			end
		end
	elseif request.slot then
		local slot = build and build.itemsTab and build.itemsTab.slots[request.slot]
		local item = slot and build.itemsTab.items[slot.selItemId]
		if not item then return nil, "there is no item in " .. tostring(request.slot) end
		return item
	end
	return nil, "name the item: { slot } for the item there, { id } for one of the build's, or { raw } for its text"
end

local function flagsOf(item)
	local flags = {
		fractured = item.fractured and true or false,
		desecrated = item.desecrated and true or false,
		corrupted = item.corrupted and true or false,
		mirrored = item.mirrored and true or false,
		crafted = item.crafted and true or false,
		sanctified = item.sanctified and true or false,
		mutated = item.mutated and true or false,
		doubleCorrupted = item.doubleCorrupted and true or false,
	}
	return flags
end

local function capacityOf(item)
	local total = 0
	if item.rarity == "MAGIC" then
		total = 2
	elseif item.rarity == "RARE" then
		if item.type == "Jewel" then
			local abyss = item.base and item.base.subType == "Abyss"
			total = (abyss and item.corrupted) and 6 or 4
		else
			total = 6
		end
	end
	if item.crafted and tonumber(item.affixLimit) and item.affixLimit > 0 then
		total = item.affixLimit
	end
	local prefixLimit = item.prefixes and tonumber(item.prefixes.limit) or nil
	local suffixLimit = item.suffixes and tonumber(item.suffixes.limit) or nil
	local prefixes, suffixes
	if total == 0 then
		prefixes = prefixLimit or 0
		suffixes = suffixLimit or 0
	else
		prefixes = prefixLimit or m_floor(total / 2)
		suffixes = suffixLimit or m_floor(total / 2)
	end
	return {
		prefixes = m_max(0, m_floor(prefixes)),
		suffixes = m_max(0, m_floor(suffixes)),
	}
end

local function socketInfo(item)
	local count = tonumber(item.itemSocketCount) or 0
	local runes = { }
	local empty = { }
	for index = 1, count do
		local rune = item.runes and item.runes[index]
		if rune and rune ~= "None" then
			runes[index] = rune
		else
			runes[index] = false
			t_insert(empty, index)
		end
	end
	return count, runes, empty
end

local function spawnWeight(item, mod, includeTags)
	if type(mod) ~= "table" or not mod.weightKey then
		return 0
	end
	local ok, weight = pcall(function()
		return item:GetModSpawnWeight(mod, includeTags)
	end)
	if not ok then
		return 0
	end
	return tonumber(weight) or 0
end

-- Mod templates and line matching -----------------------------------------------------------------------------

local function escapePattern(text)
	return (tostring(text):gsub("([^%w])", "%%%1"))
end

local function shapeKey(text)
	local value = tostring(text):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
	value = value:gsub("%(%s*[%+%-]?%d+%.?%d*%s*%-%s*[%+%-]?%d+%.?%d*%s*%)", "#")
	value = value:gsub("[%+%-]?%d+%.?%d*", "#")
	value = value:gsub("%+", "")
	return value
end

local templateCache = setmetatable({ }, { __mode = "k" })

local function parseModTemplate(template)
	local cache = templateCache[template]
	if cache then
		return cache
	end
	local norm = tostring(template):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
	local parts = { }
	local pos = 1
	local length = #norm
	while pos <= length do
		local rangeStart, rangeEnd, minValue, maxValue = norm:find("%((%-?%d+%.?%d*)%-(%-?%d+%.?%d*)%)", pos)
		local numStart, numEnd = norm:find("%-?%d+%.?%d*", pos)
		if rangeStart and (not numStart or rangeStart <= numStart) then
			if rangeStart > pos then
				t_insert(parts, { literal = norm:sub(pos, rangeStart - 1) })
			end
			t_insert(parts, { kind = "range", min = tonumber(minValue), max = tonumber(maxValue) })
			pos = rangeEnd + 1
		elseif numStart then
			if numStart > pos then
				t_insert(parts, { literal = norm:sub(pos, numStart - 1) })
			end
			t_insert(parts, { kind = "fixed", value = tonumber(norm:sub(numStart, numEnd)) })
			pos = numEnd + 1
		else
			t_insert(parts, { literal = norm:sub(pos) })
			break
		end
	end
	local pattern = { "^" }
	local specs = { }
	for _, part in ipairs(parts) do
		if part.literal then
			t_insert(pattern, escapePattern(part.literal))
		else
			t_insert(pattern, "([%+%-]?%d+%.?%d*)")
			t_insert(specs, part)
		end
	end
	t_insert(pattern, "$")
	local parsed = {
		template = norm,
		shape = shapeKey(norm),
		pattern = table.concat(pattern),
		specs = specs,
	}
	templateCache[template] = parsed
	return parsed
end

local function matchTemplate(parsed, line)
	local norm = tostring(line):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
	if #parsed.specs == 0 then
		if norm:match(parsed.pattern) then
			return true, { }
		end
		return false, nil
	end
	local captures = { norm:match(parsed.pattern) }
	if not captures[1] then
		return false, nil
	end
	for index, spec in ipairs(parsed.specs) do
		local value = tonumber(captures[index])
		if not value then
			return false, nil
		end
		if spec.kind == "range" then
			if value < spec.min - 0.0001 or value > spec.max + 0.0001 then
				return false, nil
			end
		else
			if math.abs(value - spec.value) > 0.001 then
				return false, nil
			end
		end
	end
	return true, captures
end

local poolIndexCache = setmetatable({ }, { __mode = "k" })

local function poolIndex(pool)
	if type(pool) ~= "table" then
		return { }
	end
	local index = poolIndexCache[pool]
	if index then
		return index
	end
	index = { }
	for modId, mod in pairs(pool) do
		if type(mod) == "table" and (mod.type == "Prefix" or mod.type == "Suffix") then
			for position = 1, #mod do
				if type(mod[position]) == "string" then
					local parsed = parseModTemplate(mod[position])
					local list = index[parsed.shape]
					if not list then
						list = { }
						index[parsed.shape] = list
					end
					t_insert(list, {
						modId = modId,
						mod = mod,
						pool = pool,
						templateIndex = position,
						parsed = parsed,
					})
				end
			end
		end
	end
	poolIndexCache[pool] = index
	return index
end

local tierCache = setmetatable({ }, { __mode = "k" })

local function tierMap(pool)
	if type(pool) ~= "table" then
		return { }
	end
	local map = tierCache[pool]
	if map then
		return map
	end
	map = { }
	local series = { }
	for modId, mod in pairs(pool) do
		if type(mod) == "table" and (mod.type == "Prefix" or mod.type == "Suffix") then
			local statOrder = mod.statOrder or { }
			local key = tostring(mod.type) .. "|" .. tostring(mod.group) .. "|" .. table.concat(statOrder, ",")
			local list = series[key]
			if not list then
				list = { }
				series[key] = list
			end
			t_insert(list, { modId = modId, mod = mod })
		end
	end
	for _, list in pairs(series) do
		t_sort(list, function(a, b)
			local la = tonumber(a.mod.level) or 0
			local lb = tonumber(b.mod.level) or 0
			if la ~= lb then
				return la < lb
			end
			return tostring(a.modId) < tostring(b.modId)
		end)
		local count = #list
		for index, entry in ipairs(list) do
			map[entry.modId] = { tier = count - index + 1, count = count }
		end
	end
	tierCache[pool] = map
	return map
end

local function tierOf(pool, modId)
	local info = tierMap(pool)[modId]
	return info and info.tier or 1
end

local function modLinesWithRange(mod, range)
	local lines = { }
	local lineRanges = type(range) == "table" and itemLib.getModLineRanges(mod, range) or nil
	for index = 1, #mod do
		if type(mod[index]) == "string" then
			local lineRange = lineRanges and lineRanges[index] or range or 0.5
			t_insert(lines, itemLib.applyRange(mod[index], lineRange))
		end
	end
	return lines
end

local function rollRangesFor(mod, lines)
	local rolls = { }
	for index = 1, #mod do
		local template = mod[index]
		if type(template) == "string" then
			local parsed = parseModTemplate(template)
			local line = lines[index]
			if line then
				local matched, captures = matchTemplate(parsed, line)
				if matched and captures then
					local captureIndex = 1
					for _, spec in ipairs(parsed.specs) do
						local value = tonumber(captures[captureIndex])
						captureIndex = captureIndex + 1
						if spec.kind == "range" and value then
							t_insert(rolls, {
								line = line,
								min = spec.min,
								max = spec.max,
								value = value,
								roll = spec.max > spec.min and round((value - spec.min) / (spec.max - spec.min), 6) or 0.5,
							})
						end
					end
				end
			end
		end
	end
	return rolls
end

local function candidateSummary(modId, mod, pool)
	return {
		modId = modId,
		side = mod.type,
		group = mod.group,
		affix = mod.affix,
		level = mod.level,
		tier = tierOf(pool, modId),
	}
end

local function candidatePools(item)
	local pools = { }
	local owner = { }
	local function add(name, pool)
		if type(pool) ~= "table" then
			return
		end
		for modId, mod in pairs(pool) do
			if type(mod) == "table" and not owner[modId] then
				owner[modId] = name
			end
		end
		t_insert(pools, { name = name, pool = pool })
	end
	add("base", item.affixes)
	add("desecrated", data.itemMods and data.itemMods.Desecrated)
	add("bloodmarked", data.itemMods and data.itemMods.Bloodmarked)
	return pools, owner
end

local function explicitUnreadLines(item)
	local unread = { }
	for _, listName in ipairs({ "implicitModLines", "explicitModLines", "runeModLines", "enchantModLines" }) do
		for _, line in ipairs(item[listName] or { }) do
			if line.extra and item:CheckModLineVariant(line) and not line.disabled then
				t_insert(unread, tostring(line.line))
			end
		end
	end
	return unread
end

local function findAffixMod(item, modId)
	local pools = {
		{ name = "base", pool = item.affixes },
		{ name = "desecrated", pool = data.itemMods and data.itemMods.Desecrated },
		{ name = "bloodmarked", pool = data.itemMods and data.itemMods.Bloodmarked },
		{ name = "exclusive", pool = data.itemMods and data.itemMods.Exclusive },
		{ name = "jewel", pool = data.itemMods and data.itemMods.Jewel },
		{ name = "flask", pool = data.itemMods and data.itemMods.Flask },
		{ name = "charm", pool = data.itemMods and data.itemMods.Charm },
		{ name = "corruption", pool = data.itemMods and data.itemMods.Corruption },
		{ name = "item", pool = data.itemMods and data.itemMods.Item },
	}
	for _, entry in ipairs(pools) do
		local mod = type(entry.pool) == "table" and entry.pool[modId] or nil
		if type(mod) == "table" then
			return mod, entry.name, entry.pool
		end
	end
	return nil
end

local function craftedAffixes(item)
	local affixes = { }
	local unmatched = { }
	local validationIssues = { }
	local unread = explicitUnreadLines(item)
	local groupsSeen = { }
	local customLines = { }
	for _, line in ipairs(item.explicitModLines or { }) do
		if line.custom then
			t_insert(customLines, tostring(line.line))
		elseif line.extra then
			if not item.crafted then
				t_insert(unread, tostring(line.line))
			end
		end
	end
	for _, sideEntry in ipairs({ { side = "Prefix", list = item.prefixes or { } }, { side = "Suffix", list = item.suffixes or { } } }) do
		local list = sideEntry.list
		local count = m_max(#list, tonumber(list.limit) or 0)
		for index = 1, count do
			local entry = list[index]
			if entry and entry.modId and entry.modId ~= "None" then
				local mod, poolName, pool = findAffixMod(item, entry.modId)
				if mod and (mod.type == "Prefix" or mod.type == "Suffix") then
					local lines = modLinesWithRange(mod, entry.range or 0.5)
					local matches = { candidateSummary(entry.modId, mod, pool) }
					local group = mod.group
					if group then
						groupsSeen[group] = true
					end
					local valid = true
					local fractured = entry.fractured and true or false
					local desecrated = entry.desecrated and true or false
					if poolName == "base" and not fractured and not desecrated then
						local weight = spawnWeight(item, mod)
						if weight <= 0 then
							valid = false
							t_insert(validationIssues, ("crafted affix %s cannot spawn on this base (spawn weight 0)"):format(tostring(entry.modId)))
						end
					end
					t_insert(affixes, {
						side = mod.type or sideEntry.side,
						modId = entry.modId,
						group = group,
						tier = tierOf(pool, entry.modId),
						affix = mod.affix,
						level = mod.level,
						lines = jsonArray(lines),
						rollRanges = jsonArray(rollRangesFor(mod, lines)),
						matches = jsonArray(matches),
						fractured = fractured,
						desecrated = desecrated,
						crafted = entry.crafted and true or false,
						valid = valid,
						pool = poolName,
						disabled = false,
						slotIndex = index,
					})
				else
					t_insert(unmatched, tostring(sideEntry.side) .. " " .. tostring(entry.modId) .. " is not a recognized affix in PoB's mod pools")
				end
			end
		end
	end
	local groupsArray = { }
	for group in pairs(groupsSeen) do
		t_insert(groupsArray, group)
	end
	t_sort(groupsArray)
	return {
		affixes = affixes,
		ambiguousMatches = { },
		unmatchedLines = unmatched,
		unreadLines = unread,
		groups = groupsArray,
		customLines = customLines,
		validationIssues = validationIssues,
		fixedLines = { },
	}
end

local function lineMatchingAffixes(item)
	local unread = explicitUnreadLines(item)
	local unmatched = { }
	local lines = { }
	local disabledLines = { }
	for _, line in ipairs(item.explicitModLines or { }) do
		if not line.extra then
			if line.disabled then
				t_insert(disabledLines, tostring(line.line))
			else
				t_insert(lines, { text = tostring(line.line), source = line })
			end
		end
	end
	local result = {
		affixes = { },
		ambiguousMatches = { },
		unmatchedLines = unmatched,
		unreadLines = unread,
		groups = { },
		customLines = { },
		fixedLines = { },
		disabledLines = disabledLines,
	}
	if #lines == 0 then
		return result
	end
	local pools, owner = candidatePools(item)
	-- modKey -> { modId, mod, poolName, pool, templates = { [j] = { lineIndices } } }
	local modCandidates = { }
	local modOrder = { }
	for lineIndex = 1, #lines do
		local shape = shapeKey(lines[lineIndex].text)
		for _, poolEntry in ipairs(pools) do
			local entries = poolIndex(poolEntry.pool)[shape]
			if entries then
				for _, entry in ipairs(entries) do
					if owner[entry.modId] == poolEntry.name then
						local allowed = true
						if poolEntry.name == "base" then
							local handWraps = item.baseName == "Fists of Stone" and tostring(entry.modId):match("^HandWraps") ~= nil
							if not handWraps and spawnWeight(item, entry.mod) <= 0 then
								allowed = false
							end
						end
						local matched = allowed and matchTemplate(entry.parsed, lines[lineIndex].text)
						if matched then
							local key = poolEntry.name .. ":" .. entry.modId
							local candidate = modCandidates[key]
							if not candidate then
								candidate = {
									key = key,
									modId = entry.modId,
									mod = entry.mod,
									poolName = poolEntry.name,
									pool = poolEntry.pool,
									templates = { },
									templateCount = 0,
								}
								modCandidates[key] = candidate
								t_insert(modOrder, key)
							end
							for position = 1, #entry.mod do
								if type(entry.mod[position]) == "string" then
									candidate.templateCount = m_max(candidate.templateCount, position)
								end
							end
							local list = candidate.templates[entry.templateIndex]
							if not list then
								list = { }
								candidate.templates[entry.templateIndex] = list
							end
							t_insert(list, lineIndex)
						end
					end
				end
			end
		end
	end
	-- A mod matches only when every one of its template lines can be assigned a distinct item line.
	local function assignLines(candidate, templateIndices, position, used, assignment)
		if position > #templateIndices then
			return true
		end
		local templateIndex = templateIndices[position]
		for _, lineIndex in ipairs(candidate.templates[templateIndex]) do
			if not used[lineIndex] then
				used[lineIndex] = true
				assignment[templateIndex] = lineIndex
				if assignLines(candidate, templateIndices, position + 1, used, assignment) then
					return true
				end
				assignment[templateIndex] = nil
				used[lineIndex] = nil
			end
		end
		return false
	end
	local sets = { }
	local setByKey = { }
	for _, key in ipairs(modOrder) do
		local candidate = modCandidates[key]
		local templateIndices = { }
		local complete = candidate.templateCount > 0
		for templateIndex = 1, candidate.templateCount do
			if type(candidate.mod[templateIndex]) == "string" then
				if not candidate.templates[templateIndex] or #candidate.templates[templateIndex] == 0 then
					complete = false
					break
				end
				t_insert(templateIndices, templateIndex)
			end
		end
		if complete and #templateIndices > 0 then
			t_sort(templateIndices, function(a, b)
				return #candidate.templates[a] < #candidate.templates[b]
			end)
			local assignment = { }
			if assignLines(candidate, templateIndices, 1, { }, assignment) then
				local usedIndices = { }
				for _, lineIndex in ipairs(assignment) do
					if lineIndex then
						t_insert(usedIndices, lineIndex)
					end
				end
				t_sort(usedIndices, function(a, b) return a < b end)
				local key2 = table.concat(usedIndices, ",")
				local set = setByKey[key2]
				if not set then
					set = { key = key2, lines = usedIndices, mods = { } }
					setByKey[key2] = set
					t_insert(sets, set)
				end
				local orderedLines = { }
				for templateIndex = 1, candidate.templateCount do
					if type(candidate.mod[templateIndex]) == "string" then
						local lineIndex = assignment[templateIndex]
						orderedLines[templateIndex] = lineIndex and lines[lineIndex].text or ""
					end
				end
				t_insert(set.mods, {
					modId = candidate.modId,
					mod = candidate.mod,
					poolName = candidate.poolName,
					pool = candidate.pool,
					assignment = assignment,
					orderedLines = orderedLines,
				})
			end
		end
	end
	t_sort(sets, function(a, b)
		if #a.lines ~= #b.lines then
			return #a.lines > #b.lines
		end
		if #a.mods ~= #b.mods then
			return #a.mods < #b.mods
		end
		return a.key < b.key
	end)
	local byLine = { }
	for _, set in ipairs(sets) do
		for _, lineIndex in ipairs(set.lines) do
			local list = byLine[lineIndex]
			if not list then
				list = { }
				byLine[lineIndex] = list
			end
			t_insert(list, set)
		end
	end
	local matchedLineSet = { }
	local matchedLinesList = { }
	for _, set in ipairs(sets) do
		for _, lineIndex in ipairs(set.lines) do
			if not matchedLineSet[lineIndex] then
				matchedLineSet[lineIndex] = true
				t_insert(matchedLinesList, lineIndex)
			end
		end
	end
	t_sort(matchedLinesList)
	local maxCovers = 16
	local covers = { }
	local coversTruncated = false
	local function searchCover(covered, chosen)
		if #covers > maxCovers then
			coversTruncated = true
			return
		end
		local nextLine
		for _, lineIndex in ipairs(matchedLinesList) do
			if not covered[lineIndex] then
				nextLine = lineIndex
				break
			end
		end
		if not nextLine then
			local copy = { }
			for _, set in ipairs(chosen) do t_insert(copy, set) end
			t_insert(covers, copy)
			if #covers > maxCovers then coversTruncated = true end
			return
		end
		for _, set in ipairs(byLine[nextLine] or { }) do
			local overlaps = false
			for _, lineIndex in ipairs(set.lines) do
				if covered[lineIndex] then overlaps = true; break end
			end
			if not overlaps then
				for _, lineIndex in ipairs(set.lines) do covered[lineIndex] = true end
				t_insert(chosen, set)
				searchCover(covered, chosen)
				t_remove(chosen)
				for _, lineIndex in ipairs(set.lines) do covered[lineIndex] = nil end
				if coversTruncated and #covers > maxCovers then break end
			end
		end
	end
	searchCover({ }, { })
	if #covers > maxCovers then
		for index = #covers, maxCovers + 1, -1 do covers[index] = nil end
	end
	if #covers == 0 then
		-- Fallback if the matches do not admit an exact partition.
		local used = { }
		local chosen = { }
		for _, set in ipairs(sets) do
			local overlaps = false
			for _, lineIndex in ipairs(set.lines) do if used[lineIndex] then overlaps = true; break end end
			if not overlaps then
				for _, lineIndex in ipairs(set.lines) do used[lineIndex] = true end
				t_insert(chosen, set)
			end
		end
		t_insert(covers, chosen)
	end
	t_sort(covers, function(a, b)
		if #a ~= #b then return #a < #b end
		local aKeys, bKeys = { }, { }
		for _, set in ipairs(a) do t_insert(aKeys, set.key) end
		for _, set in ipairs(b) do t_insert(bKeys, set.key) end
		return table.concat(aKeys, "|") < table.concat(bKeys, "|")
	end)
	local coverAmbiguous = #covers > 1
	local function dedupeMods(set)
		local modsById, mods = { }, { }
		for _, entry in ipairs(set.mods) do
			if not modsById[entry.modId] then
				modsById[entry.modId] = entry
				t_insert(mods, entry)
			end
		end
		return mods
	end
	local function summarizeCover(cover)
		local hypotheses = { }
		local occupied = { prefixes = 0, suffixes = 0, unknown = 0 }
		local candidateSummaries = { }
		for _, set in ipairs(cover) do
			local mods = dedupeMods(set)
			local plainLines = { }
			for _, lineIndex in ipairs(set.lines) do t_insert(plainLines, lines[lineIndex].text) end
			if #mods == 1 then
				local entry = mods[1]
				local summary = candidateSummary(entry.modId, entry.mod, entry.pool)
				summary.lines = jsonArray(plainLines)
				t_insert(hypotheses, summary)
				t_insert(candidateSummaries, summary)
				if summary.side == "Prefix" then occupied.prefixes = occupied.prefixes + 1
				elseif summary.side == "Suffix" then occupied.suffixes = occupied.suffixes + 1
				else occupied.unknown = occupied.unknown + 1 end
			else
				local matches = { }
				local commonSide, sideAgrees = nil, true
				local commonGroup, groupAgrees = nil, true
				for _, entry in ipairs(mods) do
					local summary = candidateSummary(entry.modId, entry.mod, entry.pool)
					summary.lines = jsonArray(plainLines)
					t_insert(matches, summary)
					t_insert(candidateSummaries, summary)
					if not commonSide then commonSide = entry.mod.type elseif commonSide ~= entry.mod.type then sideAgrees = false end
					if not commonGroup then commonGroup = entry.mod.group elseif commonGroup ~= entry.mod.group then groupAgrees = false end
				end
				local side = sideAgrees and commonSide or "Unknown"
				local group = groupAgrees and commonGroup or nil
				t_insert(hypotheses, {
					ambiguous = true,
					side = side,
					group = group,
					lines = jsonArray(plainLines),
					candidates = jsonArray(matches),
				})
				if side == "Prefix" then occupied.prefixes = occupied.prefixes + 1
				elseif side == "Suffix" then occupied.suffixes = occupied.suffixes + 1
				else occupied.unknown = occupied.unknown + 1 end
			end
		end
		return hypotheses, occupied, candidateSummaries
	end
	local primaryCover = covers[1] or { }
	local usedLines = { }
	local groupsSeen = { }
	local function addSetToResult(set)
		local mods = dedupeMods(set)
		local flags = { fractured = false, desecrated = false, crafted = false, mutated = false }
		for _, lineIndex in ipairs(set.lines) do
			local source = lines[lineIndex].source or { }
			if source.fractured then flags.fractured = true end
			if source.desecrated then flags.desecrated = true end
			if source.crafted then flags.crafted = true end
			if source.mutated then flags.mutated = true end
		end
		local plainLines = { }
		for _, lineIndex in ipairs(set.lines) do
			t_insert(plainLines, lines[lineIndex].text)
		end
		if #mods == 1 then
			local entry = mods[1]
			local mod = entry.mod
			local matches = { candidateSummary(entry.modId, mod, entry.pool) }
			if mod.group then groupsSeen[mod.group] = true end
			local orderedLines = { }
			for templateIndex = 1, #mod do
				if type(mod[templateIndex]) == "string" then
					t_insert(orderedLines, entry.orderedLines[templateIndex] or "")
				end
			end
			t_insert(result.affixes, {
				side = mod.type,
				modId = entry.modId,
				group = mod.group,
				tier = tierOf(entry.pool, entry.modId),
				affix = mod.affix,
				level = mod.level,
				lines = jsonArray(orderedLines),
				rollRanges = jsonArray(rollRangesFor(mod, orderedLines)),
				matches = jsonArray(matches),
				fractured = flags.fractured,
				desecrated = flags.desecrated,
				crafted = flags.crafted,
				mutated = flags.mutated,
				source = entry.poolName,
				lineIndices = jsonArray(set.lines),
				coverAmbiguous = coverAmbiguous and true or nil,
			})
		else
			local matches = { }
			local commonSide, sideAgrees = nil, true
			local commonGroup, groupAgrees = nil, true
			for _, entry in ipairs(mods) do
				t_insert(matches, candidateSummary(entry.modId, entry.mod, entry.pool))
				if not commonSide then commonSide = entry.mod.type elseif commonSide ~= entry.mod.type then sideAgrees = false end
				if not commonGroup then commonGroup = entry.mod.group elseif commonGroup ~= entry.mod.group then groupAgrees = false end
			end
			local side = sideAgrees and commonSide or "Unknown"
			local group = groupAgrees and commonGroup or nil
			if group then groupsSeen[group] = true end
			local ambiguous = {
				lines = jsonArray(plainLines),
				side = side,
				group = group,
				candidates = jsonArray(matches),
			}
			t_insert(result.ambiguousMatches, ambiguous)
			t_insert(result.affixes, {
				side = side,
				modId = nil,
				group = group,
				tier = nil,
				affix = nil,
				level = nil,
				lines = jsonArray(plainLines),
				rollRanges = jsonArray({ }),
				matches = jsonArray(matches),
				ambiguous = true,
				fractured = flags.fractured,
				desecrated = flags.desecrated,
				crafted = flags.crafted,
				mutated = flags.mutated,
				lineIndices = jsonArray(set.lines),
				coverAmbiguous = coverAmbiguous and true or nil,
			})
		end
	end
	t_sort(primaryCover, function(a, b)
		return (a.lines[1] or 0) < (b.lines[1] or 0)
	end)
	for _, set in ipairs(primaryCover) do
		for _, lineIndex in ipairs(set.lines) do usedLines[lineIndex] = true end
		addSetToResult(set)
	end
	if coverAmbiguous then
		local hypothesesAll = { }
		local uniqueCandidates = { }
		local seenCandidate = { }
		local minPrefixes, maxPrefixes = math.huge, 0
		local minSuffixes, maxSuffixes = math.huge, 0
		for _, cover in ipairs(covers) do
			local hyps, occupied, cands = summarizeCover(cover)
			t_insert(hypothesesAll, { affixes = jsonArray(hyps), occupied = occupied })
			for _, cand in ipairs(cands) do
				local key = tostring(cand.modId) .. "|" .. tostring(cand.side) .. "|" .. tostring(cand.group)
				if not seenCandidate[key] then
					seenCandidate[key] = true
					t_insert(uniqueCandidates, cand)
				end
			end
			minPrefixes = m_min(minPrefixes, occupied.prefixes)
			maxPrefixes = m_max(maxPrefixes, occupied.prefixes)
			minSuffixes = m_min(minSuffixes, occupied.suffixes)
			maxSuffixes = m_max(maxSuffixes, occupied.suffixes)
		end
		local allLines = { }
		for _, lineIndex in ipairs(matchedLinesList) do t_insert(allLines, lines[lineIndex].text) end
		t_insert(result.ambiguousMatches, {
			kind = "cover",
			lines = jsonArray(allLines),
			candidates = jsonArray(uniqueCandidates),
			hypotheses = jsonArray(hypothesesAll),
			truncated = coversTruncated and true or nil,
		})
		result.coverAmbiguous = true
		result.coverHypothesesTruncated = coversTruncated and true or nil
		result.occupancyPossibilities = {
			prefixes = { min = minPrefixes == math.huge and 0 or minPrefixes, max = maxPrefixes },
			suffixes = { min = minSuffixes == math.huge and 0 or minSuffixes, max = maxSuffixes },
		}
	end
	for lineIndex = 1, #lines do
		if not usedLines[lineIndex] then
			t_insert(unmatched, lines[lineIndex].text)
		end
	end
	local groups = { }
	for group in pairs(groupsSeen) do
		t_insert(groups, group)
	end
	t_sort(groups)
	result.groups = groups
	return result
end

local function identifyAffixes(item)
	if item.crafted and item.prefixes and item.suffixes then
		local hasEntries = false
		for _, list in ipairs({ item.prefixes, item.suffixes }) do
			for _, entry in ipairs(list) do
				if entry and entry.modId and entry.modId ~= "None" then
					hasEntries = true
					break
				end
			end
			if hasEntries then break end
		end
		if hasEntries then
			return craftedAffixes(item)
		end
	end
	local result = {
		affixes = { },
		ambiguousMatches = { },
		unmatchedLines = { },
		unreadLines = explicitUnreadLines(item),
		groups = { },
		customLines = { },
		fixedLines = { },
	}
	if item.rarity == "UNIQUE" or item.rarity == "RELIC" then
		for _, line in ipairs(item.explicitModLines or { }) do
			if not line.extra and not line.disabled then
				t_insert(result.fixedLines, tostring(line.line))
			end
		end
		return result
	end
	if item.rarity ~= "MAGIC" and item.rarity ~= "RARE" then
		return result
	end
	local matched = lineMatchingAffixes(item)
	return matched
end

local function inspectItem(item, options)
	if type(options) == "string" then
		options = { startingState = options }
	end
	options = type(options) == "table" and options or { }
	local affixData = identifyAffixes(item)
	local flags = flagsOf(item)
	local capacity = capacityOf(item)
	local occupied = { prefixes = 0, suffixes = 0, unknown = 0 }
	for _, affix in ipairs(affixData.affixes) do
		if affix.side == "Prefix" then
			occupied.prefixes = occupied.prefixes + 1
		elseif affix.side == "Suffix" then
			occupied.suffixes = occupied.suffixes + 1
		else
			occupied.unknown = occupied.unknown + 1
		end
	end
	local socketCount, runes, emptySockets = socketInfo(item)
	local modifierLines = #(item.explicitModLines or { })
	local groups = affixData.groups or { }
	local unreadLines = affixData.unreadLines or { }
	local unmatchedLines = affixData.unmatchedLines or { }
	local ambiguousMatches = affixData.ambiguousMatches or { }
	local customLines = affixData.customLines or { }
	local validationIssues = affixData.validationIssues or { }
	local duplicateGroups = { }
	local groupCounts = { }
	local groupUncertain = { }
	for _, affix in ipairs(affixData.affixes or { }) do
		if affix.group then
			groupCounts[affix.group] = (groupCounts[affix.group] or 0) + 1
			if affix.ambiguous then
				groupUncertain[affix.group] = true
			end
		end
	end
	for group, count in pairs(groupCounts) do
		if count > 1 then
			t_insert(duplicateGroups, {
				group = group,
				count = count,
				uncertain = groupUncertain[group] and true or false,
			})
		end
	end
	t_sort(duplicateGroups, function(a, b) return tostring(a.group) < tostring(b.group) end)
	local warnings = { }
	if #unreadLines > 0 then
		t_insert(warnings, ("%d modifier line%s cannot be read by PoB"):format(#unreadLines, #unreadLines == 1 and "" or "s"))
	end
	if #unmatchedLines > 0 then
		t_insert(warnings, ("%d modifier line%s were not matched to an affix"):format(#unmatchedLines, #unmatchedLines == 1 and "" or "s"))
	end
	if #ambiguousMatches > 0 then
		t_insert(warnings, ("%d affix group%s matched multiple modifiers; exact identity is uncertain"):format(#ambiguousMatches, #ambiguousMatches == 1 and "" or "s"))
	end
	if #customLines > 0 then
		t_insert(warnings, ("%d custom modifier line%s are not verified game affixes; affix capacity is uncertain"):format(#customLines, #customLines == 1 and "" or "s"))
	end
	for _, issue in ipairs(validationIssues) do
		t_insert(warnings, issue)
	end
	for _, duplicate in ipairs(duplicateGroups) do
		t_insert(warnings, ("affix group %s appears %d times on the item"):format(tostring(duplicate.group), duplicate.count))
	end
	if affixData.coverHypothesesTruncated then
		t_insert(warnings, "alternative affix cover hypotheses were truncated; some interpretations may be missing")
	end
	if not item.itemLevel then
		t_insert(warnings, "item level is missing; spawn-level eligibility cannot be confirmed")
	end
	local enchantLines, allocatedNotables = { }, { }
	for _, modLine in ipairs(item.enchantModLines or { }) do
		if modLine.line and not modLine.disabled then
			local text = tostring(modLine.line)
			t_insert(enchantLines, text)
			local allocated = text:match("^Allocates%s+(.+)$")
			if allocated then t_insert(allocatedNotables, allocated) end
		end
	end
	local itemOut = {
		name = item.name,
		title = item.title,
		base = item.baseName,
		baseId = item.base and item.base.id,
		type = item.type,
		rarity = item.rarity,
		itemLevel = tonumber(item.itemLevel),
		quality = tonumber(item.quality) or 0,
		flags = flags,
		sockets = socketCount,
		runes = jsonArray(runes),
		emptySockets = jsonArray(emptySockets),
		enchantLines = jsonArray(enchantLines),
		allocatedNotables = jsonArray(allocatedNotables),
		capacity = capacity,
		capacityUncertain = (#customLines > 0) and true or false,
		occupied = occupied,
		ambiguousOccupancy = affixData.coverAmbiguous and true or false,
		occupancyPossibilities = affixData.occupancyPossibilities,
		duplicateGroups = jsonArray(duplicateGroups),
		validationIssues = jsonArray(validationIssues),
		affixes = jsonArray(affixData.affixes or { }),
		modifierLines = modifierLines,
		groups = jsonArray(groups),
		ambiguousMatches = jsonArray(ambiguousMatches),
		unreadLines = jsonArray(unreadLines),
		unmatchedLines = jsonArray(unmatchedLines),
		fixedLines = jsonArray(affixData.fixedLines or { }),
		customLines = jsonArray(customLines),
		disabledLines = jsonArray(affixData.disabledLines or { }),
		raw = item:BuildRaw(),
	}
	local reasons = { pobCalculable = { }, structurallyValid = { }, uncertain = { }, reachable = { }, modifiable = { } }
	local pobCalculable = item.base ~= nil
	if not pobCalculable then
		t_insert(reasons.pobCalculable, "base type is not recognized by PoB")
	end
	local provenInvalid = not pobCalculable
	local uncertain = false
	if #unreadLines > 0 then
		uncertain = true
		t_insert(reasons.uncertain, ("%d modifier line(s) could not be parsed by PoB"):format(#unreadLines))
	end
	if #unmatchedLines > 0 then
		uncertain = true
		t_insert(reasons.uncertain, ("%d modifier line(s) were not matched to an affix"):format(#unmatchedLines))
	end
	if #ambiguousMatches > 0 then
		uncertain = true
		t_insert(reasons.uncertain, ("%d affix group(s) matched multiple modifiers; exact state is uncertain"):format(#ambiguousMatches))
	end
	if #customLines > 0 then
		uncertain = true
		t_insert(reasons.uncertain, ("%d custom modifier line(s) are not verified game affixes; affix capacity is uncertain"):format(#customLines))
	end
	if affixData.coverHypothesesTruncated then
		uncertain = true
		t_insert(reasons.uncertain, "alternative affix cover hypotheses were truncated; some interpretations may be missing")
	end
	for _, issue in ipairs(validationIssues) do
		provenInvalid = true
		t_insert(reasons.structurallyValid, issue)
	end
	for _, duplicate in ipairs(duplicateGroups) do
		if duplicate.uncertain then
			uncertain = true
			t_insert(reasons.uncertain, ("affix group %s appears %d times under an ambiguous identity"):format(tostring(duplicate.group), duplicate.count))
		else
			provenInvalid = true
			t_insert(reasons.structurallyValid, ("affix group %s appears %d times; mutually exclusive modifiers cannot share a group"):format(tostring(duplicate.group), duplicate.count))
		end
	end
	if occupied.prefixes > capacity.prefixes then
		provenInvalid = true
		t_insert(reasons.structurallyValid, "occupied prefixes exceed the item's prefix capacity")
	end
	if occupied.suffixes > capacity.suffixes then
		provenInvalid = true
		t_insert(reasons.structurallyValid, "occupied suffixes exceed the item's suffix capacity")
	end
	if occupied.unknown > 0 then
		uncertain = true
		t_insert(reasons.uncertain, "one or more affixes have an unknown side; exact occupancy is uncertain")
	end
	local itemLevel = tonumber(item.itemLevel)
	if not itemLevel and #itemOut.affixes > 0 then
		uncertain = true
		t_insert(reasons.uncertain, "item level is missing; spawn-level eligibility cannot be confirmed")
	end
	local structurallyValid = pobCalculable and not provenInvalid
	local structurallyVerified = structurallyValid and not uncertain
	local startingState = options.startingState or options.initialState or options.from
	if startingState == "current" or startingState == "owned" or startingState == "item" or startingState == "as_is" then
		startingState = "owned"
	else
		startingState = "fresh_base"
	end
	local reachable = true
	local reachableKnown = true
	local reachableProvenFalse = false
	local reachabilityTransitions = nil
	if startingState == "owned" then
		reachabilityTransitions = 0
		t_insert(reasons.reachable, "item is the stated initial state; zero supported transitions are required")
	else
		if not structurallyValid then
			reachableProvenFalse = true
			t_insert(reasons.reachable, "item state is not structurally valid")
		end
		if item.corrupted then
			reachableProvenFalse = true
			t_insert(reasons.reachable, "corrupted items are not produced by supported crafting operations")
		end
		if item.mirrored then
			reachableProvenFalse = true
			t_insert(reasons.reachable, "mirrored items are not produced by supported crafting operations")
		end
		if item.sanctified then
			reachableProvenFalse = true
			t_insert(reasons.reachable, "sanctified items are not produced by supported crafting operations")
		end
		if item.desecrated or flags.desecrated then
			reachableProvenFalse = true
			t_insert(reasons.reachable, "desecrated modifiers are not produced by supported crafting operations")
		end
		if item.fractured or flags.fractured then
			reachableProvenFalse = true
			t_insert(reasons.reachable, "fractured modifiers are not produced by supported crafting operations")
		end
		if itemLevel then
			for _, affix in ipairs(itemOut.affixes) do
				if affix.level and tonumber(affix.level) and tonumber(affix.level) > itemLevel then
					reachableProvenFalse = true
					t_insert(reasons.reachable, ("affix %s requires item level %d, above item level %d"):format(
						tostring(affix.modId or affix.affix or "?"), tonumber(affix.level), itemLevel))
				end
			end
		end
		if reachableProvenFalse then
			reachable = false
		elseif uncertain then
			reachable = nil
			reachableKnown = false
			t_insert(reasons.reachable, "reachability cannot be confirmed while affix identity, capacity or spawn legality is uncertain")
		else
			reachable = true
		end
	end
	local modifiable = pobCalculable
	if item.corrupted then
		modifiable = false
		t_insert(reasons.modifiable, "item is corrupted and cannot be modified by supported crafting operations")
	end
	if item.mirrored then
		modifiable = false
		t_insert(reasons.modifiable, "item is mirrored and cannot be modified by supported crafting operations")
	end
	if item.sanctified then
		modifiable = false
		t_insert(reasons.modifiable, "item is sanctified and cannot be modified by supported crafting operations")
	end
	local validity = provenInvalid and "invalid" or (uncertain and "uncertain" or "valid")
	local status = {
		pobCalculable = pobCalculable and true or false,
		structurallyValid = structurallyValid and true or false,
		structurallyVerified = structurallyVerified and true or false,
		provenInvalid = provenInvalid and true or false,
		uncertain = uncertain and true or false,
		validity = validity,
		modifiable = modifiable and true or false,
		reachable = reachable,
		reachableKnown = reachableKnown and true or false,
		reachability = {
			from = startingState,
			reachable = reachable,
			known = reachableKnown and true or false,
			transitions = reachabilityTransitions,
			reasons = jsonArray(reasons.reachable),
			note = startingState == "owned"
				and "The item itself is the stated initial state; reachability does not imply it can be modified further."
				or "Reachability is checked from a fresh base of the same base type, rarity and item level using supported transitions.",
		},
		reasons = reasons,
	}
	return {
		item = itemOut,
		status = status,
		warnings = jsonArray(warnings),
	}
end

function Crafting.InspectItem(item, options)
	return inspectItem(item, options)
end

function Crafting.Inspect(build, request)
	request = type(request) == "table" and request or { }
	local item, why = itemFromRequest(build, request)
	if not item then
		error(why or "no item to inspect", 0)
	end
	local inspected = inspectItem(item, {
		startingState = request.startingState or request.initialState or request.from,
	})
	return {
		item = inspected.item,
		status = inspected.status,
		warnings = inspected.warnings,
	}
end

-- Action discovery and simulation -----------------------------------------------------------------------------

local CURRENCY_ACTIONS = {
	{
		id = "transmute", name = "Orb of Transmutation",
		evidenceKeys = { "currency_rules", "special_states" },
		missingEvidence = "Exact affix-selection odds and roll distributions are modeled from PoB spawn weights, not verified in-game odds",
	},
	{
		id = "alter", name = "Orb of Alteration",
		evidenceKeys = { "currency_rules", "special_states" },
		missingEvidence = "Exact affix-selection odds, modifier-count distribution and roll distributions are modeled, not verified in-game odds",
	},
	{
		id = "augment", name = "Orb of Augmentation",
		evidenceKeys = { "currency_rules", "special_states" },
		missingEvidence = "Exact affix-selection odds and roll distributions are modeled from PoB spawn weights, not verified in-game odds",
	},
	{
		id = "regal", name = "Regal Orb",
		evidenceKeys = { "currency_rules", "special_states" },
		missingEvidence = "Exact added-modifier odds and roll distributions are modeled from PoB spawn weights, not verified in-game odds",
	},
	{
		id = "exalt", name = "Exalted Orb",
		evidenceKeys = { "currency_rules", "special_states" },
		missingEvidence = "Exact added-modifier odds, side-selection odds and roll distributions are modeled from PoB spawn weights, not verified in-game odds",
	},
	{
		id = "chaos", name = "Chaos Orb",
		evidenceKeys = { "currency_rules", "special_states" },
		missingEvidence = "Exact removal/addition odds and roll distributions are modeled from PoB spawn weights, not verified in-game odds",
	},
	{
		id = "annul", name = "Orb of Annulment",
		evidenceKeys = { "currency_rules", "special_states" },
		missingEvidence = "Exact modifier-removal odds are modeled as uniform, not verified in-game odds",
	},
}

local SPECIAL_MODELED_ACTIONS = {
	{
		id = "fracture", name = "Fracturing Orb", kind = "special",
		ruleStatus = "modeled_not_verified_game_odds",
		evidenceKeys = { "currency_rules", "special_states", "affix_model" },
		missingEvidence = "Exact random fracture selection odds are modeled as uniform; Fracturing Orb eligibility and effect come from game item text",
	},
	{
		id = "sanctify", name = "Sanctification (Omen of Sanctification + Divine Orb)", kind = "special",
		ruleStatus = "modeled_not_verified_game_odds",
		evidenceKeys = { "sanctify_rules", "special_states" },
		missingEvidence = "Exact per-modifier 78%-122% roll distribution is modeled from caller values or the midpoint",
	},
	{
		id = "desecrate", name = "Desecration (Abyssal material)", kind = "special",
		ruleStatus = "modeled_not_verified_game_odds",
		evidenceKeys = { "desecrate_rules", "affix_model", "special_states" },
		missingEvidence = "AbyssalBenchTicket* material names exist in src/Data/CurrencyNames.lua, but their mapping to desecration material/cost and selection odds are not in repo data; pools and spawn weights come from src/Data/ModVeiled.lua and PoB spawn-weight data",
	},
	{
		id = "runeforge", name = "Verisium Runeforging", kind = "special",
		ruleStatus = "partially_verified",
		evidenceKeys = { "runeforge_rules", "runeforging_existence", "special_states" },
		missingEvidence = "Exact Verisium/Alloy cost table, non-unique base transformation rules and some state eligibility rules are not in repo data; unique base mappings are deterministic from repo data",
	},
	{
		id = "emotion", name = "Distilled Emotion Jewel Enchanting", kind = "special",
		ruleStatus = "modeled_not_verified_game_odds",
		evidenceKeys = { "emotion_rules", "emotions", "special_states" },
		missingEvidence = "Exact random removal odds, multi-modType selection and roll distributions are modeled; mapping and effect come from game text and repo data",
	},
	{
		id = "catalyst", name = "Catalyst Quality", kind = "special",
		ruleStatus = "partially_verified",
		evidenceKeys = { "catalyst_rules", "catalyst", "special_states" },
		missingEvidence = "src/Data/CurrencyNames.lua distinguishes jewellery (<Type> Catalyst) and jewel (Refined <Type> Catalyst) currencies, but exact catalyst currency increment/quantity and caps beyond item viewer defaults are not in repo data; direct catalyst quality property edit is verified from item data",
	},
	{
		id = "artificer", name = "Artificer's Orb Socket", kind = "special",
		ruleStatus = "partially_verified",
		evidenceKeys = { "artificer_rules", "artificer", "special_states" },
		missingEvidence = "Base socketLimit 3 or 4 and item viewer cap 6 are in repo data; special base eligibility beyond socketLimit/martial tags and consumption rules beyond one Artificer's Orb are not; adding one augment socket is verified from game text and repo data",
	},
}

local SPECIAL_UNSUPPORTED_ACTIONS = {
	{
		id = "corrupt", name = "Vaal Orb / Corruption",
		evidenceKeys = { "corruption", "special_states", "currency_existence" },
		missingEvidence = "The corrupted flag, ModCorrupted pools and a PoE 1 placeholder ItemsTab:CorruptDisplayItem exist, and CorruptedModWeights.lua lists whitelist/blacklist resources, but the 1.0 corruption eligibility, material/cost, outcome distribution, item-state interactions and consumption rules are not encoded in repo data",
	},
}

local function findEssence(spec)
	if type(spec) ~= "table" then
		return nil
	end
	local wanted = spec.essence or spec.essenceName or spec.currency
	if type(wanted) ~= "string" and type(spec.id) == "string" and spec.id ~= "essence" and spec.id ~= "apply_essence" then
		wanted = spec.id
	end
	if type(wanted) ~= "string" or wanted == "" then
		return nil
	end
	local lower = wanted:lower()
	for metadataId, essence in pairs(data.essences or { }) do
		if tostring(essence.name):lower() == lower or tostring(metadataId):lower() == lower then
			return essence, metadataId
		end
	end
	return nil
end

local function essenceModFor(item, essence)
	if not item or not essence or type(essence.mods) ~= "table" then
		return nil
	end
	local itemType = (item.type == "Staff" and item.base and item.base.subType) or item.type
	local modId = essence.mods[itemType]
	if not modId then
		return nil
	end
	local mod, poolName, pool = findAffixMod(item, modId)
	if not mod then
		mod = data.itemMods and data.itemMods.Exclusive and data.itemMods.Exclusive[modId]
		poolName, pool = "exclusive", data.itemMods and data.itemMods.Exclusive
	end
	if type(mod) ~= "table" then
		return nil
	end
	return modId, mod, poolName, pool
end

local function qualityMaterial(item)
	if item.base and item.base.armour then
		return "Armourer's Scrap"
	elseif item.base and item.base.weapon then
		return "Blacksmith's Whetstone"
	end
	return "quality currency"
end

-- Anointment rules from the supported passive tree and liquid emotion data. ---------------------------------
local anointCache = nil

local function normaliseEmotionShortName(name)
	return (tostring(name)
		:gsub("^Diluted ", "")
		:gsub("^Concentrated ", "")
		:gsub("^Potent ", "")
		:gsub("^Liquid ", ""))
end

local function loadAnointData()
	if anointCache and anointCache.version == GAME_VERSION then
		return anointCache
	end
	if not data or type(data.emotions) ~= "table" then
		return nil, "liquid emotion data is unavailable"
	end
	local emotionByShort = { }
	for metadataId, emotion in pairs(data.emotions) do
		if type(emotion) == "table" and emotion.radiusJewel == false and type(emotion.name) == "string" then
			local short = normaliseEmotionShortName(emotion.name)
			if short ~= "" and short ~= emotion.name and not emotionByShort[short] then
				emotionByShort[short] = {
					name = emotion.name,
					metadataId = metadataId,
					tierLevel = emotion.tierLevel,
				}
			end
		end
	end
	local tree = main and main.tree and main.tree[GAME_VERSION]
	if not (tree and type(tree.nodes) == "table") then
		local loaded, treeData = pcall(LoadModule, "TreeData/" .. GAME_VERSION .. "/tree.lua")
		if loaded and type(treeData) == "table" and type(treeData.nodes) == "table" then
			tree = treeData
		end
	end
	if not (tree and type(tree.nodes) == "table") then
		return nil, ("passive tree data %s is unavailable"):format(GAME_VERSION)
	end
	local nodes, byId, byName = { }, { }, { }
	for nodeKey, node in pairs(tree.nodes) do
		if type(node) == "table" and type(node.recipe) == "table" and #node.recipe > 0 then
			local id = node.id or node.skill or tonumber(nodeKey) or nodeKey
			local name = node.dn or node.name
			if name and id ~= nil then
				local recipe, counts, order = { }, { }, { }
				local valid = true
				for _, emotionShort in ipairs(node.recipe) do
					local short = tostring(emotionShort)
					t_insert(recipe, short)
					local mapped = emotionByShort[short]
					if not mapped then
						valid = false
						break
					end
					local key = mapped.name
					if not counts[key] then
						counts[key] = {
							name = mapped.name,
							quantity = 0,
							quantityKnown = true,
							emotion = short,
							metadataId = mapped.metadataId,
							tierLevel = mapped.tierLevel,
						}
						t_insert(order, key)
					end
					counts[key].quantity = counts[key].quantity + 1
				end
				if valid then
					local materials = { }
					for _, key in ipairs(order) do
						t_insert(materials, counts[key])
					end
					local lines = { }
					for _, line in ipairs(node.sd or node.stats or { }) do
						t_insert(lines, tostring(line))
					end
					local info = { id = id, name = tostring(name), recipe = recipe, materials = materials, lines = lines }
					t_insert(nodes, info)
					byId[tostring(id)] = info
					byName[tostring(name):lower()] = info
				end
			end
		end
	end
	t_sort(nodes, function(a, b)
		local an, bn = a.name:lower(), b.name:lower()
		if an ~= bn then return an < bn end
		return tostring(a.id) < tostring(b.id)
	end)
	anointCache = {
		version = GAME_VERSION,
		nodes = nodes,
		byId = byId,
		byName = byName,
		emotionByShort = emotionByShort,
	}
	return anointCache
end

local function anointNodeSelector(spec, options)
	local keys = { "node", "nodeId", "notable", "notableId", "notableName", "allocates", "nodeName" }
	for _, source in ipairs({ spec or { }, options or { } }) do
		for _, key in ipairs(keys) do
			local value = source[key]
			if value ~= nil and value ~= false and value ~= "" then
				if type(value) == "table" then
					local nested = value.id or value.nodeId or value.name or value.notable
					if nested ~= nil and nested ~= "" then return nested end
				else
					return value
				end
			end
		end
	end
	return nil
end

local function resolveAnointNode(spec, options)
	local cache, why = loadAnointData()
	if not cache then
		return nil, why
	end
	local selector = anointNodeSelector(spec, options)
	if selector == nil then
		return nil, "anoint action requires action.node, action.nodeId or action.notable naming a notable with a recipe in the 1_0 passive tree"
	end
	local key = tostring(selector):gsub("^Allocates%s+", "")
	local node = cache.byId[key] or cache.byName[key:lower()]
	if not node then
		return nil, ("no anoint recipe node matches '%s' in the %s passive tree"):format(key, GAME_VERSION)
	end
	return node, nil, cache
end

local function enchantSlotCount(item)
	local count = 1
	if item.canHaveTwoEnchants then count = count + 1 end
	if item.canHaveThreeEnchants then count = count + 1 end
	if item.canHaveFourEnchants then count = count + 1 end
	return count
end

local function isAnointableItem(item)
	return item ~= nil and (item.canBeAnointed == true or (item.base and item.base.type == "Amulet"))
end

local function anointMaterialEntries(build, spec, options)
	local node, why = resolveAnointNode(spec, options)
	if not node then
		return nil, why
	end
	local materials = { }
	for _, entry in ipairs(node.materials) do
		t_insert(materials, copyTableShallow(entry))
	end
	return materials, nil, node
end

local function validRunesFor(build, item)
	local tab = build and build.itemsTab
	if not tab or not tab.GetValidRunesForItem then
		return { }, "the build has no items tab to list valid runes"
	end
	local ok, runes = pcall(tab.GetValidRunesForItem, tab, item)
	if not ok or type(runes) ~= "table" then
		return { }, "PoB couldn't list valid runes for this item"
	end
	local list = { }
	for _, rune in ipairs(runes) do
		if rune.name and rune.name ~= "None" then
			t_insert(list, rune)
		end
	end
	return list
end

local function existingGroups(inspected)
	local groups = { }
	local function addMatches(list)
		for _, match in ipairs(list or { }) do
			if match.group then groups[match.group] = true end
		end
	end
	for _, affix in ipairs(inspected.item.affixes or { }) do
		if affix.group then
			groups[affix.group] = true
		end
		addMatches(affix.matches)
	end
	for _, ambiguous in ipairs(inspected.item.ambiguousMatches or { }) do
		addMatches(ambiguous.candidates)
		for _, hypothesis in ipairs(ambiguous.hypotheses or { }) do
			for _, hypAffix in ipairs(hypothesis.affixes or { }) do
				if hypAffix.group then groups[hypAffix.group] = true end
				addMatches(hypAffix.candidates)
			end
		end
	end
	return groups
end

local function eligibleAffixMods(item, side, inspected)
	local list = { }
	local itemLevel = tonumber(item.itemLevel)
	if not itemLevel or not item.affixes then
		return list
	end
	local groups = existingGroups(inspected)
	for modId, mod in pairs(item.affixes) do
		if type(mod) == "table" and mod.type == side and not groups[mod.group] then
			local level = tonumber(mod.level) or 0
			local weight = spawnWeight(item, mod)
			if weight > 0 and level <= itemLevel then
				t_insert(list, {
					modId = modId,
					mod = mod,
					weight = weight,
					level = level,
					group = mod.group,
					affix = mod.affix,
				})
			end
		end
	end
	t_sort(list, function(a, b)
		if a.weight ~= b.weight then
			return a.weight > b.weight
		end
		if a.level ~= b.level then
			return a.level > b.level
		end
		return tostring(a.modId) < tostring(b.modId)
	end)
	return list
end

local function actionSpec(action)
	if type(action) == "string" then
		return { id = action }
	elseif type(action) == "table" then
		local spec = copyTableShallow(action)
		spec.id = action.id or action.action or action.kind or action.name
		return spec
	end
	return { }
end

local function openSides(inspected)
	local capacity = inspected.item.capacity
	local occupied = inspected.item.occupied
	if inspected.item.capacityUncertain then
		return 0, 0
	end
	local prefixes = occupied.prefixes or 0
	local suffixes = occupied.suffixes or 0
	local unknown = occupied.unknown or 0
	if inspected.item.ambiguousOccupancy and inspected.item.occupancyPossibilities then
		prefixes = m_max(prefixes, inspected.item.occupancyPossibilities.prefixes.max or prefixes)
		suffixes = m_max(suffixes, inspected.item.occupancyPossibilities.suffixes.max or suffixes)
	end
	return m_max(0, capacity.prefixes - prefixes - unknown), m_max(0, capacity.suffixes - suffixes - unknown)
end

local function discoverActions(build, item, inspected, includeChoices)
	local actions = { }
	local unsupported = { }
	local openPrefixes, openSuffixes = openSides(inspected)
	local quality = tonumber(item.quality) or 0
	local maxQuality = item.base and tonumber(item.base.quality) or nil
	if maxQuality and maxQuality > 0 then
		local reasons = { }
		if item.corrupted then t_insert(reasons, "item is corrupted") end
		if item.mirrored then t_insert(reasons, "item is mirrored") end
		if item.sanctified then t_insert(reasons, "item is sanctified") end
		if item.type == "Charm" then t_insert(reasons, "charms cannot be modified by quality currency") end
		if quality >= maxQuality then t_insert(reasons, ("quality is already at the base maximum (%d)"):format(maxQuality)) end
		t_insert(actions, {
			id = "quality",
			name = "Set item quality",
			kind = "quality",
			ruleStatus = "partially_verified",
			evidence = copyEvidence({ "quality", "special_states" }),
			missingEvidence = jsonArray({ "Quality currency increment outcomes and the number of quality currency items consumed are not modeled from repo data." }),
			eligible = #reasons == 0,
			reasons = jsonArray(reasons),
			materials = jsonArray({ {
				name = qualityMaterial(item),
				quantity = nil,
				quantityKnown = false,
				note = "the number of quality currency items consumed is not modeled",
			} }),
			outcomeRules = {
				deterministic = true,
				targetQuality = maxQuality,
				currencyIncrementModeled = false,
				note = "Simulation sets quality directly to a requested target; currency increments and quantity are not modeled.",
			},
			supported = true,
			probabilityKnown = false,
			notes = jsonArray({
				"Quality currency increases the base's local defences or weapon stats; the item viewer also edits quality directly.",
				"The currency increment outcome distribution and material quantity are not modeled; only a direct deterministic quality target is simulated.",
			}),
		})
	end
	local socketCount, runes, emptySockets = socketInfo(item)
	if socketCount > 0 then
		local validRunes, runeError = validRunesFor(build, item)
		local reasons = { }
		if item.corrupted then t_insert(reasons, "item is corrupted") end
		if item.mirrored then t_insert(reasons, "item is mirrored") end
		if #emptySockets == 0 then t_insert(reasons, "there are no empty rune sockets") end
		if runeError then t_insert(reasons, runeError) end
		if #validRunes == 0 and not runeError then t_insert(reasons, "no valid runes for this item base") end
		local runeChoices = { }
		for _, rune in ipairs(validRunes) do
			t_insert(runeChoices, {
				name = rune.name,
				label = rune.label or rune.name,
				lines = jsonArray(rune.lines or { }),
			})
		end
		t_insert(actions, {
			id = "rune",
			name = "Socket a rune",
			kind = "rune",
			ruleStatus = "verified",
			evidence = copyEvidence({ "rune", "special_states" }),
			missingEvidence = jsonArray({ }),
			eligible = #reasons == 0,
			reasons = jsonArray(reasons),
			materials = jsonArray({ { name = "rune", quantity = 1, choice = "any valid rune" } }),
			choices = { runes = jsonArray(runeChoices), sockets = jsonArray(emptySockets) },
			outcomeRules = {
				deterministic = true,
				requiresChoice = { rune = true, socket = true },
				note = "Socketing a chosen valid rune into an empty socket is deterministic.",
			},
			supported = true,
			probabilityKnown = true,
			notes = jsonArray({ "Use action.rune and action.socket with craft.simulate." }),
		})
	end
	do
		local reasons = { }
		if not isAnointableItem(item) then
			t_insert(reasons, "only amulets or items with 'This item can be anointed by Cassia' / 'Raven-touched' can be anointed")
		end
		if item.corrupted then t_insert(reasons, "item is corrupted") end
		if item.mirrored then t_insert(reasons, "item is mirrored") end
		if item.sanctified then t_insert(reasons, "item is sanctified") end
		local anointData, anointError = loadAnointData()
		if not anointData then
			t_insert(reasons, anointError or "passive tree anoint recipes are unavailable")
		elseif #anointData.nodes == 0 then
			t_insert(reasons, "no anoint recipe nodes exist in the supported passive tree")
		end
		local maxSlots = enchantSlotCount(item)
		local slots = { }
		for index = 1, maxSlots do t_insert(slots, index) end
		local notableChoices = { }
		if includeChoices and anointData and isAnointableItem(item) then
			for _, node in ipairs(anointData.nodes) do
				local materials = { }
				for _, entry in ipairs(node.materials) do
					t_insert(materials, copyTableShallow(entry))
				end
				local recipeCopy = { }
				for _, emotion in ipairs(node.recipe) do t_insert(recipeCopy, emotion) end
				local linesCopy = { }
				for _, line in ipairs(node.lines) do t_insert(linesCopy, line) end
				t_insert(notableChoices, {
					id = node.id,
					name = node.name,
					recipe = jsonArray(recipeCopy),
					materials = jsonArray(materials),
					lines = jsonArray(linesCopy),
				})
			end
		end
		t_insert(actions, {
			id = "anoint",
			name = "Anoint an item with distilled emotions",
			kind = "anoint",
			ruleStatus = "verified",
			evidence = copyEvidence({ "anoint", "special_states", "emotions" }),
			missingEvidence = jsonArray({ }),
			eligible = #reasons == 0,
			reasons = jsonArray(reasons),
			materials = jsonArray({ {
				name = "distilled emotions",
				quantity = 3,
				quantityKnown = true,
				choice = "three emotion items matching the notable recipe from choices.notables",
			} }),
			choices = {
				notables = jsonArray(notableChoices),
				slots = jsonArray(slots),
				maxSlots = maxSlots,
			},
			outcomeRules = {
				deterministic = true,
				requiresChoice = { notable = true },
				verified = true,
				consumesRecipeEmotions = true,
				setsEnchant = "Allocates <notable>",
				note = "Anointing is deterministic; it consumes the three mapped emotion items and replaces the chosen enchant slot with an Allocates <notable> line.",
			},
			supported = true,
			probabilityKnown = true,
			ruleVerified = true,
			hypothetical = false,
			notes = jsonArray({
				"Pass action.node, action.nodeId or action.notable with a node from choices.notables; pass action.enchantSlot to choose an available enchant slot (default 1).",
				"Recipes come from TreeData/1_0/tree.lua and emotion item names from Data/LiquidEmotions.lua; material prices use those exact item names.",
			}),
		})
	end
	do
		local reasons = { }
		local modelReasons = { }
		if item.rarity ~= "MAGIC" and item.rarity ~= "RARE" then
			t_insert(reasons, "only magic and rare items have random affixes")
		end
		if item.corrupted then t_insert(reasons, "item is corrupted") end
		if item.mirrored then t_insert(reasons, "item is mirrored") end
		if item.sanctified then t_insert(reasons, "item is sanctified") end
		if openPrefixes <= 0 and openSuffixes <= 0 then
			t_insert(reasons, "there is no open affix slot")
		end
		if inspected.item.capacityUncertain then
			t_insert(reasons, "custom modifier lines are not verified game affixes; affix capacity is uncertain")
		end
		if not item.itemLevel then
			local reason = "item level is missing, so affix spawn eligibility and probabilities are unknown"
			t_insert(reasons, reason)
			t_insert(modelReasons, reason)
		end
		local sideChoices = { }
		if openPrefixes > 0 then t_insert(sideChoices, "Prefix") end
		if openSuffixes > 0 then t_insert(sideChoices, "Suffix") end
		local hasEligible = false
		if #reasons == 0 then
			for _, side in ipairs(sideChoices) do
				if #eligibleAffixMods(item, side, inspected) > 0 then
					hasEligible = true
					break
				end
			end
			if not hasEligible then
				local reason = "no eligible affixes at this item level and base"
				t_insert(reasons, reason)
				t_insert(modelReasons, reason)
			end
		end
		t_insert(actions, {
			id = "add_affix",
			name = "Add a random affix (modeled)",
			kind = "affix",
			ruleStatus = "modeled_not_verified_game_odds",
			evidence = copyEvidence({ "affix_model", "special_states" }),
			missingEvidence = jsonArray({
				"In-game currency outcome odds are not encoded in repo data; PoB spawn weights are model inputs.",
				"The game's actual roll distribution is not modeled; roll values default to the midpoint or caller values.",
			}),
			hypothetical = true,
			ruleVerified = false,
			eligible = #reasons == 0,
			reasons = jsonArray(reasons),
			modelReasons = #modelReasons > 0 and jsonArray(modelReasons) or nil,
			materials = jsonArray({ { name = "add_affix", quantity = 1 } }),
			sideChoices = jsonArray(sideChoices),
			outcomeRules = {
				random = true,
				usesSpawnWeights = true,
				verified = false,
				modeledFromSpawnWeights = true,
				itemLevelRule = "mod.level <= itemLevel",
				excludesExistingGroups = true,
				rollDistribution = "not_modeled",
				note = "Modeled from PoB affix spawn weights; this is not a verified game currency rule or roll distribution.",
			},
			supported = true,
			probabilityKnown = false,
			modelProbabilitiesKnown = true,
			probabilityBasis = "spawn_weight_model",
			notes = jsonArray({
				"Probabilities use PoB spawn weights filtered by base tags and item level; spawn weights are model inputs, not the full game currency distribution or verified odds.",
				"Mutually exclusive modifiers (same affix group) already on the item are excluded.",
				"Side-selection probability is not modeled; pass options.side when both sides are open.",
				"Roll values default to the midpoint unless options.rolls sets them; the game's roll distribution is not modeled.",
			}),
		})
	end
	do
		local reasons = { }
		local modelReasons = { }
		if item.rarity ~= "MAGIC" and item.rarity ~= "RARE" then
			t_insert(reasons, "only magic and rare items can receive random/essence modifiers in this experiment")
		end
		if item.corrupted then t_insert(reasons, "item is corrupted") end
		if item.mirrored then t_insert(reasons, "item is mirrored") end
		if item.sanctified then t_insert(reasons, "item is sanctified") end
		if openPrefixes <= 0 and openSuffixes <= 0 then
			t_insert(reasons, "there is no open affix slot")
		end
		if inspected.item.capacityUncertain then
			t_insert(reasons, "custom modifier lines are not verified game affixes; affix capacity is uncertain")
		end
		if not item.itemLevel then
			local reason = "item level is missing, so modifier eligibility cannot be checked"
			t_insert(reasons, reason)
			t_insert(modelReasons, reason)
		end
		local essenceChoices = { }
		local seenEssence = { }
		if data.essences then
			local itemType = (item.type == "Staff" and item.base and item.base.subType) or item.type
			for metadataId, essence in pairs(data.essences) do
				local modId = essence.mods and essence.mods[itemType]
				if modId then
					local mod, poolName, pool = findAffixMod(item, modId)
					if not mod then
						mod = data.itemMods and data.itemMods.Exclusive and data.itemMods.Exclusive[modId]
						poolName, pool = "exclusive", data.itemMods and data.itemMods.Exclusive
					end
					if type(mod) == "table" then
						local side = mod.type
						local open = side == "Prefix" and openPrefixes or side == "Suffix" and openSuffixes or 0
						local levelOk = not tonumber(mod.level) or (tonumber(item.itemLevel) and tonumber(mod.level) <= tonumber(item.itemLevel))
						local key = tostring(essence.name) .. "|" .. tostring(modId)
						if open > 0 and levelOk and not seenEssence[key] then
							seenEssence[key] = true
							t_insert(essenceChoices, {
								name = essence.name,
								metadataId = metadataId,
								type = essence.type,
								tierLevel = essence.tierLevel,
								modId = modId,
								side = side,
								modLevel = mod.level,
								group = mod.group,
								affix = mod.affix,
								lines = jsonArray(modLinesWithRange(mod, 0.5)),
							})
						end
					end
				end
			end
		end
		t_sort(essenceChoices, function(a, b)
			if a.name ~= b.name then return tostring(a.name) < tostring(b.name) end
			return tostring(a.modId) < tostring(b.modId)
		end)
		if #essenceChoices == 0 and #reasons == 0 then
			t_insert(reasons, "no essence modifier mapping is available for this item type and open side")
		end
		t_insert(actions, {
			id = "essence",
			name = "Apply an Essence modifier (hypothetical experiment)",
			kind = "essence",
			ruleStatus = "hypothetical_experiment",
			evidence = copyEvidence({ "essence", "special_states" }),
			missingEvidence = jsonArray({
				"Rarity transition (magic to rare), replacement/removal behaviour, crafted-modifier limit and consumption rules are not verified from repo data.",
				"Actual in-game roll distribution is not modeled; roll values use caller values or the range midpoint.",
			}),
			hypothetical = true,
			ruleVerified = false,
			eligible = #reasons == 0 and #essenceChoices > 0,
			reasons = jsonArray(reasons),
			modelReasons = #modelReasons > 0 and jsonArray(modelReasons) or nil,
			materials = jsonArray({ { name = "essence", quantity = 1, choice = "a matching essence" } }),
			choices = { essences = jsonArray(essenceChoices) },
			outcomeRules = {
				deterministicExperiment = true,
				verified = false,
				hypothetical = true,
				usesDataMapping = true,
				rollDistribution = "caller_selected_or_midpoint_not_modeled",
				note = "Adds the mapped essence modifier to an open slot from data/Essence.lua as an experiment; game rarity/replacement/consumption rules are not verified.",
			},
			supported = true,
			probabilityKnown = false,
			modelProbabilitiesKnown = true,
			probabilityBasis = "unverified_experiment",
			notes = jsonArray({
				"Independently callable hypothetical operation; pass action.essence with a name from choices.essences.",
				"Essence mappings and item-type restrictions come from src/Data/Essence.lua; the full crafting rule is not encoded in repo data.",
			}),
		})
	end
	for _, currency in ipairs(CURRENCY_ACTIONS) do
		local reasons = { }
		local modelReasons = { }
		if item.corrupted then t_insert(reasons, "item is corrupted") end
		if item.mirrored then t_insert(reasons, "item is mirrored") end
		if item.sanctified then t_insert(reasons, "item is sanctified") end
		if item.crafted then t_insert(reasons, "crafted item editor items are not supported by currency simulation") end
		if inspected.item.capacityUncertain then
			t_insert(reasons, "custom modifier lines are not verified game affixes; affix capacity is uncertain")
		end
		local function needRarity(list, message)
			local ok = false
			for _, rarity in ipairs(list) do if item.rarity == rarity then ok = true break end end
			if not ok then t_insert(reasons, message) end
		end
		if currency.id == "transmute" then
			needRarity({ "NORMAL" }, "Orb of Transmutation can only be used on a Normal item")
		elseif currency.id == "alter" then
			needRarity({ "MAGIC" }, "Orb of Alteration can only be used on a Magic item")
			if item.fractured then t_insert(reasons, "fractured modifiers cannot be reforged") end
		elseif currency.id == "augment" then
			needRarity({ "MAGIC" }, "Orb of Augmentation can only be used on a Magic item")
			if openPrefixes <= 0 and openSuffixes <= 0 then t_insert(reasons, "there is no open affix slot") end
		elseif currency.id == "regal" then
			needRarity({ "MAGIC" }, "Regal Orb can only be used on a Magic item")
		elseif currency.id == "exalt" then
			needRarity({ "RARE" }, "Exalted Orb can only be used on a Rare item")
			if openPrefixes <= 0 and openSuffixes <= 0 then t_insert(reasons, "there is no open affix slot") end
		elseif currency.id == "chaos" then
			needRarity({ "RARE" }, "Chaos Orb can only be used on a Rare item")
			local removable = 0
			for _, affix in ipairs(inspected.item.affixes or { }) do if not affix.fractured then removable = removable + 1 end end
			if removable == 0 then t_insert(reasons, "item has no removable modifier") end
		elseif currency.id == "annul" then
			needRarity({ "MAGIC", "RARE" }, "Orb of Annulment can only be used on a Magic or Rare item")
			local removable = 0
			for _, affix in ipairs(inspected.item.affixes or { }) do if not affix.fractured then removable = removable + 1 end end
			if removable == 0 then t_insert(reasons, "item has no removable modifier") end
		end
		if not item.itemLevel then
			local reason = "item level is missing, so affix spawn eligibility and probabilities are unknown"
			t_insert(reasons, reason)
			t_insert(modelReasons, reason)
		end
		t_insert(actions, {
			id = currency.id,
			name = currency.name,
			kind = "currency",
			ruleStatus = currency.ruleStatus or "modeled_not_verified_game_odds",
			evidence = copyEvidence(currency.evidenceKeys),
			missingEvidence = jsonArray({ currency.missingEvidence }),
			eligible = #reasons == 0,
			reasons = jsonArray(reasons),
			modelReasons = #modelReasons > 0 and jsonArray(modelReasons) or nil,
			materials = jsonArray({ { name = currency.name, quantity = 1, quantityKnown = true } }),
			outcomeRules = {
				verified = true,
				modeledOdds = true,
				usesSpawnWeights = true,
				rollDistribution = "caller_selected_or_midpoint_not_modeled",
				note = "Eligibility, consumption and effect text are from game item text; random modifier selection uses PoB spawn weights as a model, not verified in-game odds.",
			},
			supported = true,
			hypothetical = false,
			ruleVerified = false,
			probabilityKnown = false,
			modelProbabilitiesKnown = true,
			probabilityBasis = "spawn_weight_model",
			notes = jsonArray({
				"Modifier odds are modeled from PoB spawn weights; roll values default to the midpoint or caller values.",
				"Use action.side to restrict the side when both prefix and suffix slots are open; otherwise side selection is modeled equally.",
			}),
		})
	end
	for _, entry in ipairs(SPECIAL_MODELED_ACTIONS) do
		local reasons = { }
		local modelReasons = { }
		if item.corrupted then t_insert(reasons, "item is corrupted") end
		if item.mirrored then t_insert(reasons, "item is mirrored") end
		if item.sanctified then t_insert(reasons, "item is sanctified") end
		if item.crafted then t_insert(reasons, "crafted item editor items are not supported by this operation") end
		local choices = { }
		if entry.id == "fracture" then
			if item.rarity ~= "RARE" then t_insert(reasons, "Fracturing Orb can only be used on a Rare item") end
			if item.fractured then t_insert(reasons, "Fracturing Orb cannot be used on an item that already has a Fractured modifier") end
			if inspected.item.capacityUncertain then t_insert(reasons, "custom modifier lines are not verified game affixes; fracture eligibility is uncertain") end
			local fracturable = 0
			for _, affix in ipairs(inspected.item.affixes or { }) do
				if not affix.fractured and not affix.desecrated then fracturable = fracturable + 1 end
			end
			if fracturable < 4 then t_insert(reasons, ("needs at least 4 Fracturable modifiers; found %d"):format(fracturable)) end
		elseif entry.id == "sanctify" then
			if item.rarity ~= "RARE" then t_insert(reasons, "Omen of Sanctification + Divine Orb can only be used on a Rare item") end
		elseif entry.id == "desecrate" then
			if item.rarity ~= "RARE" then t_insert(reasons, "desecration requires a Rare item") end
			if item.desecrated then t_insert(reasons, "items with Desecrated modifiers cannot be Desecrated again") end
			if inspected.item.capacityUncertain then t_insert(reasons, "custom modifier lines are not verified game affixes; desecration eligibility is uncertain") end
			if not item.itemLevel then
				local reason = "item level is missing, so desecrated modifier eligibility is unknown"
				t_insert(reasons, reason)
				t_insert(modelReasons, reason)
			end
		elseif entry.id == "runeforge" then
			local crafts = data.runeforgingCrafts and data.runeforgingCrafts[item.baseName]
			if not crafts or #crafts == 0 then t_insert(reasons, "no runeforging base mapping for this base in src/Data/VerisiumCrafts.lua") end
			if item.rarity ~= "UNIQUE" then t_insert(reasons, "only unique runeforging base variants are verified from repo data") end
			if includeChoices and crafts then
				for _, craft in ipairs(crafts) do
					t_insert(choices, { baseTypeId = craft.baseTypeId, name = craft.name })
				end
			end
		elseif entry.id == "emotion" then
			if item.type ~= "Jewel" then t_insert(reasons, "distilled emotion jewel enchanting can only be used on a jewel") end
			if item.rarity ~= "RARE" then t_insert(reasons, "distilled emotions can only be used on a Rare jewel") end
			local radiusJewel = not not (item.base and item.base.subType and tostring(item.base.subType):match("Radius"))
			local baseColour
			for _, colour in ipairs({ "Ruby", "Emerald", "Sapphire", "Diamond" }) do
				if tostring(item.baseName):match(colour) then baseColour = colour break end
			end
			if not baseColour then t_insert(reasons, "jewel base colour could not be determined from its base name") end
			local emotionChoices = { }
			if baseColour and item.type == "Jewel" and item.rarity == "RARE" then
				for metadataId, emotion in pairs(data.emotions or { }) do
					if emotion.radiusJewel == radiusJewel and emotion.mods and emotion.mods[baseColour] and next(emotion.mods[baseColour]) then
						t_insert(emotionChoices, { name = emotion.name, metadataId = metadataId, tierLevel = emotion.tierLevel, radiusJewel = radiusJewel, colour = baseColour })
					end
				end
				t_sort(emotionChoices, function(a, b)
					if a.tierLevel ~= b.tierLevel then return a.tierLevel > b.tierLevel end
					return tostring(a.name) < tostring(b.name)
				end)
			end
			if #emotionChoices == 0 then t_insert(reasons, "no emotion mapping is available for this jewel colour and type") end
			choices = emotionChoices
		elseif entry.id == "catalyst" then
			local itemType = item.base and item.base.type
			if not (item.canHaveCatalyst or itemType == "Amulet" or itemType == "Ring" or itemType == "Jewel") then
				t_insert(reasons, "catalysts can only be applied to rings, amulets, jewels or items with 'Catalysts can be applied to this item'")
			end
			if includeChoices then
				for index, name in ipairs(catalystNames) do
					t_insert(choices, { name = name, descriptor = catalystDescriptors[index] })
				end
			end
		elseif entry.id == "artificer" then
			local base = item.base
			local tags = base and base.tags or { }
			local allowedBase = base and base.socketLimit and base.socketLimit > 0
				and (base.weapon or base.armour or tags.wand or tags.staff or tags.sceptre)
			if not allowedBase then
				t_insert(reasons, "Artificer's Orb requires a Martial Weapon, wand, staff or Armour with a base socket limit")
			else
				local current = tonumber(item.itemSocketCount) or 0
				local maxSockets = m_min(6, tonumber(base.socketLimit) or 0)
				if current >= maxSockets then
					t_insert(reasons, ("item already has the maximum %d augment socket(s) for this base"):format(maxSockets))
				end
			end
		end
		t_insert(actions, {
			id = entry.id,
			name = entry.name,
			kind = entry.kind or "special",
			ruleStatus = entry.ruleStatus or "modeled_not_verified_game_odds",
			evidence = copyEvidence(entry.evidenceKeys),
			missingEvidence = jsonArray({ entry.missingEvidence }),
			eligible = #reasons == 0,
			reasons = jsonArray(reasons),
			modelReasons = #modelReasons > 0 and jsonArray(modelReasons) or nil,
			choices = #choices > 0 and { variants = jsonArray(choices) } or nil,
			materials = jsonArray(materialsForAction(build, item, { id = entry.id }, { })),
			outcomeRules = {
				verified = entry.id ~= "emotion" and entry.id ~= "desecrate" and entry.id ~= "fracture",
				modeledOdds = entry.id == "emotion" or entry.id == "desecrate" or entry.id == "fracture",
				note = entry.missingEvidence,
			},
			supported = true,
			hypothetical = false,
			ruleVerified = entry.ruleStatus == "verified",
			probabilityKnown = entry.id == "catalyst" or entry.id == "artificer" or entry.id == "runeforge",
			modelProbabilitiesKnown = true,
			probabilityBasis = (entry.id == "catalyst" or entry.id == "artificer" or entry.id == "runeforge") and "deterministic" or "spawn_weight_model",
			notes = jsonArray({ entry.missingEvidence }),
		})
	end
	for _, entry in ipairs(SPECIAL_UNSUPPORTED_ACTIONS) do
		local reason = ("%s is not supported: %s"):format(entry.name, entry.missingEvidence)
		t_insert(actions, {
			id = entry.id,
			name = entry.name,
			kind = "special",
			ruleStatus = "unsupported",
			evidence = copyEvidence(entry.evidenceKeys),
			missingEvidence = entry.missingEvidence,
			eligible = false,
			reasons = jsonArray({ reason }),
			materials = jsonArray({ { name = entry.name, quantity = 1 } }),
			outcomeRules = { verified = false },
			supported = false,
			probabilityKnown = false,
			notes = jsonArray({ "Unsupported: named with exact missing evidence; not offered as a legal crafting outcome." }),
		})
		t_insert(unsupported, {
			id = entry.id, name = entry.name, reason = reason,
			evidence = copyEvidence(entry.evidenceKeys),
			missingEvidence = entry.missingEvidence,
		})
	end
	return actions, unsupported
end

local function unsupportedSimulation(id, reason)
	return {
		action = id,
		deterministic = false,
		method = "unsupported",
		outcomes = jsonArray({ }),
		probabilitiesKnown = false,
		modelProbabilitiesKnown = false,
		probabilityBasis = "unsupported",
		samples = 0,
		truncated = false,
		omittedOutcomes = { truncated = false, omittedProbability = 0, note = "No outcomes were enumerated for an unsupported operation." },
		warnings = jsonArray({ reason }),
		unsupported = jsonArray({ reason }),
		assumptions = jsonArray({ }),
		unverifiedAssumptions = jsonArray({ }),
	}
end

local function addLinesToRaw(item, lines)
	local raw = item:BuildRaw()
	local output = { }
	for line in (raw .. "\n"):gmatch("(.-)\n") do
		t_insert(output, line)
	end
	local insertAt = #output + 1
	while insertAt > 1 and output[insertAt - 1] and output[insertAt - 1]:match("^(Mirrored|Corrupted|Twice Corrupted|Sanctified)$") do
		insertAt = insertAt - 1
	end
	for index = #lines, 1, -1 do
		t_insert(output, insertAt, lines[index])
	end
	return table.concat(output, "\n")
end

local function applyModToItem(item, modId, mod, side, range, flags)
	local copy = cloneItem(item)
	if not copy then
		return nil
	end
	if copy.crafted and copy.prefixes and copy.suffixes and tonumber(copy.affixLimit) and copy.affixLimit > 0 then
		local list = side == "Prefix" and copy.prefixes or copy.suffixes
		local limit = tonumber(list.limit) or m_floor(copy.affixLimit / 2)
		local placed = false
		for index = 1, m_max(#list, limit) do
			if not list[index] or list[index].modId == "None" then
				list[index] = { modId = modId, range = range or 0.5, crafted = flags and flags:find("crafted", 1, true) and true or nil }
				placed = true
				break
			end
		end
		if not placed then
			if #list >= limit then
				return nil
			end
			t_insert(list, { modId = modId, range = range or 0.5, crafted = flags and flags:find("crafted", 1, true) and true or nil })
		end
		copy:Craft()
		return copy
	end
	local lines = modLinesWithRange(mod, range or 0.5)
	if flags and flags ~= "" then
		for index, line in ipairs(lines) do
			lines[index] = flags .. line
		end
	end
	local parsed = parseItem(addLinesToRaw(item, lines))
	return parsed
end

local function filteredExplicitLines(item)
	local list = { }
	for _, line in ipairs(item.explicitModLines or { }) do
		if not line.extra and not line.disabled then
			t_insert(list, line)
		end
	end
	return list
end

local function removeAffixFromItem(item, affix)
	local copy = cloneItem(item)
	if not copy then return nil, "could not copy the item" end
	if affix.lineIndices and #affix.lineIndices > 0 then
		local filtered = filteredExplicitLines(copy)
		local removeSet = { }
		for _, index in ipairs(affix.lineIndices) do
			local line = filtered[index]
			if line then removeSet[line] = true end
		end
		if next(removeSet) then
			local kept = { }
			for _, line in ipairs(copy.explicitModLines or { }) do
				if not removeSet[line] then t_insert(kept, line) end
			end
			copy.explicitModLines = kept
			copy:BuildAndParseRaw()
			if copy.base then return copy end
		end
	end
	-- Fallback: remove explicit lines matching the affix's rendered lines.
	local removeLines = { }
	for _, line in ipairs(affix.lines or { }) do removeLines[tostring(line)] = true end
	local kept = { }
	local removed = false
	for _, line in ipairs(copy.explicitModLines or { }) do
		if removeLines[tostring(line.line)] then removed = true else t_insert(kept, line) end
	end
	if not removed then
		return nil, "could not locate the affix's explicit lines"
	end
	copy.explicitModLines = kept
	copy:BuildAndParseRaw()
	if copy.base then return copy end
	return nil, "could not parse the item after removing the affix"
end

local function setAffixFractured(item, affix)
	local copy = cloneItem(item)
	if not copy then return nil, "could not copy the item" end
	local filtered = filteredExplicitLines(copy)
	local marked = false
	if affix.lineIndices and #affix.lineIndices > 0 then
		for _, index in ipairs(affix.lineIndices) do
			local line = filtered[index]
			if line then
				line.fractured = true
				marked = true
			end
		end
	else
		local targets = { }
		for _, line in ipairs(affix.lines or { }) do targets[tostring(line)] = true end
		for _, line in ipairs(copy.explicitModLines or { }) do
			if targets[tostring(line.line)] then
				line.fractured = true
				marked = true
			end
		end
	end
	if not marked then return nil, "could not locate the affix's explicit lines" end
	copy:BuildAndParseRaw()
	if copy.base then return copy end
	return nil, "could not parse the item after fracturing the affix"
end

local function clearAllExplicitAffixes(item)
	local copy = cloneItem(item)
	if not copy then return nil, "could not copy the item" end
	copy.explicitModLines = { }
	copy.prefixes = nil
	copy.suffixes = nil
	copy.crafted = false
	copy:BuildAndParseRaw()
	if copy.base then return copy end
	return nil, "could not parse the item after clearing affixes"
end

local function outcomeFor(itemObj, probability, weight, assumptions, extra)
	local inspected = inspectItem(itemObj)
	local properties = {
		raw = itemObj:BuildRaw(),
		name = itemObj.name,
		title = itemObj.title,
		base = itemObj.baseName,
		rarity = itemObj.rarity,
		quality = tonumber(itemObj.quality) or 0,
		itemLevel = tonumber(itemObj.itemLevel),
		flags = flagsOf(itemObj),
		sockets = itemObj.itemSocketCount or 0,
		runes = jsonArray(inspected.item.runes),
		capacity = inspected.item.capacity,
		occupied = inspected.item.occupied,
	}
	local outcome = {
		item = inspected.item,
		status = inspected.status,
		properties = properties,
		probability = probability,
		weight = weight,
		assumptions = jsonArray(assumptions or { }),
		_item = itemObj,
	}
	if extra then
		for key, value in pairs(extra) do
			outcome[key] = value
		end
	end
	return outcome
end

local function rollFor(options, modId, group)
	local rolls = options.rolls
	if type(rolls) == "number" then
		return rolls
	elseif type(rolls) == "table" then
		local value = rolls[modId] or (group and rolls[group])
		if type(value) == "number" then
			return value
		elseif type(value) == "table" then
			return tonumber(value[1]) or 0.5
		end
	end
	return 0.5
end

local function computeAddAffix(build, item, spec, options, maxOutcomes)
	if item.rarity ~= "MAGIC" and item.rarity ~= "RARE" then
		return nil, "only magic and rare items have random affixes"
	end
	if item.corrupted then return nil, "item is corrupted" end
	if item.mirrored then return nil, "item is mirrored" end
	local itemLevel = tonumber(item.itemLevel)
	if not itemLevel then
		return nil, "item level is missing, so affix spawn eligibility and probabilities are unknown"
	end
	local inspected = inspectItem(item)
	if inspected.item.capacityUncertain then
		return nil, "custom modifier lines are not verified game affixes; affix capacity is uncertain"
	end
	local openPrefixes, openSuffixes = openSides(inspected)
	local side = spec.side or options.side
	if type(side) == "string" then
		local lower = side:lower()
		if lower == "prefix" then side = "Prefix"
		elseif lower == "suffix" then side = "Suffix"
		else side = nil end
	else
		side = nil
	end
	if not side then
		if openPrefixes > 0 and openSuffixes == 0 then
			side = "Prefix"
		elseif openSuffixes > 0 and openPrefixes == 0 then
			side = "Suffix"
		elseif openPrefixes > 0 and openSuffixes > 0 then
			return nil, "both prefix and suffix slots are open; choose options.side ('Prefix' or 'Suffix'), because side-selection probability is not modeled"
		else
			return nil, "there is no open affix slot"
		end
	end
	if side == "Prefix" and openPrefixes <= 0 then
		return nil, "there is no open prefix slot"
	elseif side == "Suffix" and openSuffixes <= 0 then
		return nil, "there is no open suffix slot"
	end
	local eligible = eligibleAffixMods(item, side, inspected)
	if #eligible == 0 then
		return nil, ("no eligible %s affixes at item level %d for this base"):format(side:lower(), itemLevel)
	end
	local totalWeight = 0
	for _, entry in ipairs(eligible) do
		totalWeight = totalWeight + entry.weight
	end
	if totalWeight <= 0 then
		return nil, "eligible affix weights sum to zero"
	end
	local assumptions = { }
	t_insert(assumptions, "Probabilities use PoB affix spawn weights (weight / sum of eligible weights) filtered by base tags and mod.level <= itemLevel.")
	t_insert(assumptions, "Existing affix groups are excluded so mutually exclusive modifiers are not offered together.")
	t_insert(assumptions, "Affix probabilities are modeled from PoB spawn weights; spawn weights are model inputs, not verified game currency odds or the full game currency distribution.")
	t_insert(assumptions, "Roll values are set by options.rolls or default to 0.5 of the range; the game's roll distribution is not modeled.")
	local limit = maxOutcomes == "all" and nil or (tonumber(maxOutcomes) or 10)
	local samplesRequested = tonumber(options.samples)
	local entries = { }
	local method = "enumeration"
	local sampleCount = 0
	local truncated = false
	local remainingProbability = 0
	local keptMods = { }
	if samplesRequested and samplesRequested > 0 then
		method = "sampling"
		sampleCount = m_floor(samplesRequested)
		local seed = tonumber(options.seed) or 1
		local state = m_floor(seed) % 2147483647
		if state <= 0 then
			state = state + 2147483646
		end
		local function nextRandom()
			state = (state * 48271) % 2147483647
			return state / 2147483647
		end
		local counts = { }
		local byId = { }
		for _ = 1, sampleCount do
			if Work.Poll() then break end
			local roll = nextRandom() * totalWeight
			local cumulative = 0
			local chosen
			for _, entry in ipairs(eligible) do
				cumulative = cumulative + entry.weight
				if roll <= cumulative then
					chosen = entry
					break
				end
			end
			chosen = chosen or eligible[#eligible]
			if not counts[chosen.modId] then
				counts[chosen.modId] = 0
				byId[chosen.modId] = chosen
			end
			counts[chosen.modId] = counts[chosen.modId] + 1
		end
		for modId, count in pairs(counts) do
			local entry = byId[modId]
			local probability = count / sampleCount
			t_insert(keptMods, {
				entry = entry,
				count = count,
				probability = probability,
				modelProbability = entry.weight / totalWeight,
				probabilityStandardError = math.sqrt((probability * (1 - probability)) / sampleCount),
			})
		end
		t_sort(keptMods, function(a, b)
			if a.count ~= b.count then
				return a.count > b.count
			end
			if a.entry.weight ~= b.entry.weight then
				return a.entry.weight > b.entry.weight
			end
			return tostring(a.entry.modId) < tostring(b.entry.modId)
		end)
		if limit and #keptMods > limit then
			truncated = true
			for index = #keptMods, limit + 1, -1 do
				remainingProbability = remainingProbability + (keptMods[index].modelProbability or keptMods[index].probability)
				keptMods[index] = nil
			end
		end
		t_insert(assumptions, ("Empirical probabilities come from %d seeded samples (seed %s); they are estimates, not exact game probabilities."):format(sampleCount, tostring(options.seed or 1)))
	else
		for _, entry in ipairs(eligible) do
			local probability = entry.weight / totalWeight
			t_insert(keptMods, {
				entry = entry,
				probability = probability,
				modelProbability = probability,
			})
		end
		if limit and #keptMods > limit then
			truncated = true
			for index = limit + 1, #keptMods do
				remainingProbability = remainingProbability + (keptMods[index].modelProbability or keptMods[index].probability)
			end
			for index = #keptMods, limit + 1, -1 do
				keptMods[index] = nil
			end
		end
	end
	return {
		side = side,
		eligible = eligible,
		totalWeight = totalWeight,
		entries = keptMods,
		method = method,
		samples = sampleCount,
		truncated = truncated,
		remainingProbability = truncated and remainingProbability or 0,
		assumptions = assumptions,
		probabilitiesKnown = false,
		modelProbabilitiesKnown = true,
		probabilityBasis = method == "sampling" and "empirical_sampling" or "spawn_weight_model",
	}
end

local function computeEssence(build, item, spec, options)
	local essence, metadataId = findEssence(spec)
	if not essence then
		return nil, "essence action requires action.essence naming a known essence from data/Essence.lua"
	end
	if item.rarity ~= "MAGIC" and item.rarity ~= "RARE" then
		return nil, "only magic and rare items can receive essence modifiers in this experiment"
	end
	if item.corrupted then return nil, "item is corrupted" end
	if item.mirrored then return nil, "item is mirrored" end
	if item.sanctified then return nil, "item is sanctified" end
	local inspected = inspectItem(item)
	if inspected.item.capacityUncertain then
		return nil, "custom modifier lines are not verified game affixes; affix capacity is uncertain"
	end
	local openPrefixes, openSuffixes = openSides(inspected)
	local modId, mod, poolName, pool = essenceModFor(item, essence)
	if not modId then
		local itemType = (item.type == "Staff" and item.base and item.base.subType) or item.type
		return nil, ("%s has no mapped modifier for item type %s in data/Essence.lua"):format(tostring(essence.name), tostring(itemType))
	end
	local side = mod.type
	if side ~= "Prefix" and side ~= "Suffix" then
		return nil, ("%s maps to %s which has no prefix/suffix side"):format(tostring(essence.name), tostring(modId))
	end
	if side == "Prefix" and openPrefixes <= 0 then
		return nil, "there is no open prefix slot"
	elseif side == "Suffix" and openSuffixes <= 0 then
		return nil, "there is no open suffix slot"
	end
	local itemLevel = tonumber(item.itemLevel)
	if not itemLevel then
		return nil, "item level is missing, so modifier eligibility cannot be checked"
	end
	if tonumber(mod.level) and tonumber(mod.level) > itemLevel then
		return nil, ("essence modifier %s requires item level %d, above item level %d"):format(tostring(modId), tonumber(mod.level), itemLevel)
	end
	if mod.group and existingGroups(inspected)[mod.group] then
		return nil, ("affix group %s is already present on the item"):format(tostring(mod.group))
	end
	local range = rollFor(options, modId, mod.group)
	local copy = applyModToItem(item, modId, mod, side, range)
	if not copy then
		return nil, "could not apply the essence modifier to a copy of the item"
	end
	local assumptions = {
		("Modifier mapping and item-type eligibility come from src/Data/Essence.lua (%s, %s)."):format(tostring(essence.name), tostring(metadataId or "")),
		"This is an independently callable hypothetical experiment: magic-to-rare transition, replacement/removal, crafted-modifier limit and actual consumption rules are not verified from repo data.",
		"Roll value is caller supplied or the range midpoint; the actual game roll distribution is not modeled.",
	}
	local rollRanges = rollRangesFor(mod, modLinesWithRange(mod, range))
	local outcome = outcomeFor(copy, 1, nil, assumptions, {
		modId = modId,
		side = side,
		group = mod.group,
		affix = mod.affix,
		level = mod.level,
		tier = tierOf(pool, modId),
		hypothetical = true,
		ruleVerified = false,
		probabilityKnown = false,
		probabilityKind = "unverified_experiment",
		probabilityBasis = "unverified_experiment",
		roll = range,
		rollRanges = jsonArray(rollRanges),
	})
	return {
		action = "essence",
		deterministic = true,
		method = "hypothetical_experiment",
		outcomes = jsonArray({ outcome }),
		probabilitiesKnown = false,
		modelProbabilitiesKnown = true,
		probabilityBasis = "unverified_experiment",
		hypothetical = true,
		ruleVerified = false,
		samples = 1,
		truncated = false,
		warnings = jsonArray({
			"Essence operation is a hypothetical experiment: game rarity/replacement/consumption rules are not verified from repo data.",
		}),
		unsupported = jsonArray({ }),
		assumptions = jsonArray(assumptions),
		limits = jsonArray({
			"Rarity transition (magic to rare), replacement/removal behaviour, crafted-modifier limit and actual consumption rules are unverified.",
			"Roll distribution is caller-selected or midpoint, not verified.",
		}),
		essence = { name = essence.name, metadataId = metadataId, type = essence.type, tierLevel = essence.tierLevel, modId = modId },
	}
end

local function computeAnoint(build, item, spec, options)
	local slotValue = spec.enchantSlot or spec.anointSlot or options.enchantSlot or options.anointSlot
	local enchantSlot = 1
	if slotValue ~= nil then
		enchantSlot = tonumber(slotValue)
		if not enchantSlot or enchantSlot ~= m_floor(enchantSlot) or enchantSlot < 1 then
			return nil, "enchantSlot must be a positive integer"
		end
	end
	if not isAnointableItem(item) then
		return nil, "only amulets or items with 'This item can be anointed by Cassia' / 'Raven-touched' can be anointed"
	end
	if item.corrupted then return nil, "item is corrupted" end
	if item.mirrored then return nil, "item is mirrored" end
	if item.sanctified then return nil, "item is sanctified" end
	local maxSlots = enchantSlotCount(item)
	if enchantSlot > maxSlots then
		return nil, ("item has %d enchant slot(s); enchant slot %d is not available"):format(maxSlots, enchantSlot)
	end
	if enchantSlot > #(item.enchantModLines or { }) + 1 then
		return nil, ("enchant slot %d requires existing enchant slots 1..%d"):format(enchantSlot, enchantSlot - 1)
	end
	local materials, materialError, node = anointMaterialEntries(build, spec, options)
	if not materials then
		return nil, materialError
	end
	local copy = cloneItem(item)
	if not copy then
		return nil, "could not copy the item"
	end
	copy.enchantModLines = copy.enchantModLines or { }
	if #copy.enchantModLines >= enchantSlot then
		t_remove(copy.enchantModLines, enchantSlot)
	end
	local enchantLine = "Allocates " .. node.name
	t_insert(copy.enchantModLines, enchantSlot, { enchant = true, line = enchantLine })
	copy:BuildAndParseRaw()
	if not copy.base then
		return nil, "could not apply the anoint enchant to a copy of the item"
	end
	local assumptions = {
		("Anoint recipes come from src/TreeData/%s/tree.lua; each recipe ingredient maps to one non-Ancient distilled emotion currency item from src/Data/LiquidEmotions.lua."):format(GAME_VERSION),
		"The effect sets an 'Allocates <notable>' enchant line in the chosen enchant slot, replacing that slot's enchant, as in src/Classes/ItemsTab.lua:anointItem.",
		"Anointing is deterministic; material prices and costs come only from supplied prices.",
	}
	local recipeCopy = { }
	for _, emotion in ipairs(node.recipe) do t_insert(recipeCopy, emotion) end
	local linesCopy = { }
	for _, line in ipairs(node.lines) do t_insert(linesCopy, line) end
	local outcome = outcomeFor(copy, 1, nil, assumptions, {
		notableId = node.id,
		notableName = node.name,
		enchantSlot = enchantSlot,
		enchantLine = enchantLine,
		recipe = jsonArray(recipeCopy),
		materials = jsonArray(materials),
		probabilityKnown = true,
		probabilityKind = "deterministic",
	})
	return {
		action = "anoint",
		deterministic = true,
		method = "deterministic",
		outcomes = jsonArray({ outcome }),
		probabilitiesKnown = true,
		modelProbabilitiesKnown = false,
		probabilityBasis = "deterministic",
		samples = 1,
		truncated = false,
		warnings = jsonArray({ }),
		unsupported = jsonArray({ }),
		assumptions = jsonArray(assumptions),
		materials = jsonArray(materials),
		notable = {
			id = node.id,
			name = node.name,
			recipe = jsonArray(recipeCopy),
			lines = jsonArray(linesCopy),
		},
		enchantSlot = enchantSlot,
		enchantLine = enchantLine,
	}
end


local function normalizeSide(value)
	if type(value) ~= "string" then return nil end
	local lower = value:lower()
	if lower == "prefix" then return "Prefix" end
	if lower == "suffix" then return "Suffix" end
	return nil
end

local function affixChoicesFor(itemState, sideFilter, options)
	local inspected = inspectItem(itemState)
	if inspected.item.capacityUncertain then
		return nil, "custom modifier lines are not verified game affixes; affix capacity is uncertain"
	end
	local itemLevel = tonumber(itemState.itemLevel)
	if not itemLevel then
		return nil, "item level is missing, so affix spawn eligibility and probabilities are unknown"
	end
	local openPrefixes, openSuffixes = openSides(inspected)
	local sides = { }
	if sideFilter then
		if sideFilter == "Prefix" and openPrefixes > 0 then t_insert(sides, "Prefix")
		elseif sideFilter == "Suffix" and openSuffixes > 0 then t_insert(sides, "Suffix") end
	else
		if openPrefixes > 0 then t_insert(sides, "Prefix") end
		if openSuffixes > 0 then t_insert(sides, "Suffix") end
	end
	if #sides == 0 then
		return nil, "there is no open affix slot"
	end
	local sideInfo = { }
	local validSides = 0
	for _, side in ipairs(sides) do
		local list = eligibleAffixMods(itemState, side, inspected)
		if #list > 0 then
			local total = 0
			for _, entry in ipairs(list) do total = total + entry.weight end
			if total > 0 then
				validSides = validSides + 1
				sideInfo[side] = { list = list, total = total }
			end
		end
	end
	if validSides == 0 then
		return nil, "no eligible affixes at this item level and base"
	end
	local choices = { }
	for _, side in ipairs(sides) do
		local info = sideInfo[side]
		if info then
			for _, entry in ipairs(info.list) do
				t_insert(choices, {
					side = side,
					entry = entry,
					probability = (1 / validSides) * (entry.weight / info.total),
					weight = entry.weight,
				})
			end
		end
	end
	t_sort(choices, function(a, b)
		if a.probability ~= b.probability then return a.probability > b.probability end
		return tostring(a.entry.modId) < tostring(b.entry.modId)
	end)
	return choices, nil, validSides > 1
end

local function applyChoice(baseItem, choice, options, flags)
	local range = rollFor(options, choice.entry.modId, choice.entry.group)
	local copy = applyModToItem(baseItem, choice.entry.modId, choice.entry.mod, choice.side, range, flags)
	return copy, range
end

local function buildModeledResult(id, descriptors, options, maxOutcomes, assumptions, warnings, extraMeta)
	local totalMass = 0
	for _, descriptor in ipairs(descriptors) do
		totalMass = totalMass + (descriptor.probability or 0)
	end
	t_sort(descriptors, function(a, b)
		if a.probability ~= b.probability then return a.probability > b.probability end
		return tostring(a.key or "") < tostring(b.key or "")
	end)
	local limit = maxOutcomes == "all" and nil or (tonumber(maxOutcomes) or 10)
	local kept = { }
	local truncated = false
	local remaining = 0
	if limit and #descriptors > limit then
		truncated = true
		for index = 1, limit do kept[index] = descriptors[index] end
		for index = limit + 1, #descriptors do
			remaining = remaining + (descriptors[index].probability or 0)
		end
	else
		kept = descriptors
	end
	local outcomes = { }
	for _, descriptor in ipairs(kept) do
		if Work.Poll() then break end
		local itemCopy, extra = descriptor.apply()
		if itemCopy then
			local outcome = outcomeFor(itemCopy, descriptor.probability, descriptor.weight, assumptions, extra)
			if descriptor.extra then
				for key, value in pairs(descriptor.extra) do outcome[key] = value end
			end
			outcome.probabilityKnown = false
			outcome.probabilityKind = "spawn_weight_model"
			outcome.probabilityBasis = "spawn_weight_model"
			t_insert(outcomes, outcome)
		else
			remaining = remaining + (descriptor.probability or 0)
		end
	end
	if #outcomes == 0 then
		return nil, "could not apply any modeled outcome"
	end
	if extraMeta then
		-- reserved for future per-action metadata
	end
	return {
		action = id,
		deterministic = false,
		method = "enumeration",
		outcomes = jsonArray(outcomes),
		probabilitiesKnown = false,
		modelProbabilitiesKnown = true,
		probabilityBasis = "spawn_weight_model",
		samples = 0,
		truncated = truncated,
		remainingProbability = truncated and round(remaining, 6) or nil,
		omittedOutcomes = {
			truncated = truncated and true or false,
			omittedProbability = truncated and round(remaining, 6) or 0,
			note = "Omitted probability is scoped to this action distribution and is not renormalized.",
		},
		warnings = jsonArray(warnings or { }),
		unsupported = jsonArray({ }),
		assumptions = jsonArray(assumptions),
		unverifiedAssumptions = jsonArray({
			"Random modifier selection uses PoB spawn weights as a model, not verified in-game currency odds.",
			"Roll values are caller-selected or the range midpoint; the game's roll distribution is not modeled.",
		}),
	}
end

local function removableAffixes(item)
	local inspected = inspectItem(item)
	if inspected.item.capacityUncertain then
		return nil, "custom modifier lines are not verified game affixes; affix capacity is uncertain"
	end
	local list = { }
	for _, affix in ipairs(inspected.item.affixes or { }) do
		if not affix.fractured then
			t_insert(list, affix)
		end
	end
	if #list == 0 then
		return nil, "item has no removable modifier"
	end
	return list, nil, inspected
end

local function computeCurrency(build, item, spec, options, maxOutcomes)
	local id = spec.id
	if item.corrupted then return nil, "item is corrupted" end
	if item.mirrored then return nil, "item is mirrored" end
	if item.sanctified then return nil, "item is sanctified" end
	if item.crafted then return nil, "crafted item editor items are not supported by currency simulation" end
	local sideFilter = normalizeSide(spec.side or options.side)
	local assumptions = {
		"Item eligibility, consumption and effect text come from the cited PoE2DB item pages for this game version.",
		"Random modifier selection uses PoB spawn weights filtered by base tags and item level as a model; spawn weights are not verified in-game currency odds.",
		"Roll values are caller-selected or the range midpoint; the actual roll distribution is not modeled.",
	}
	local warnings = { }
	local function addSideAssumption(bothSides)
		if bothSides then
			t_insert(assumptions, "Side selection when both prefix and suffix slots are open is modeled as equally likely between the open sides.")
		end
	end
	if id == "transmute" then
		if item.rarity ~= "NORMAL" then return nil, "Orb of Transmutation can only be used on a Normal item" end
		local baseCopy = cloneItem(item)
		if not baseCopy then return nil, "could not copy the item" end
		baseCopy.rarity = "MAGIC"
		local choices, err, both = affixChoicesFor(baseCopy, sideFilter, options)
		if not choices then return nil, err end
		addSideAssumption(both)
		local descriptors = { }
		for _, choice in ipairs(choices) do
			t_insert(descriptors, {
				probability = choice.probability,
				weight = choice.weight,
				key = choice.entry.modId,
				apply = function()
					local copy, range = applyChoice(baseCopy, choice, options)
					if not copy then return nil end
					return copy, { modId = choice.entry.modId, side = choice.side, group = choice.entry.group, affix = choice.entry.affix, level = choice.entry.level, roll = range }
				end,
			})
		end
		return buildModeledResult(id, descriptors, options, maxOutcomes, assumptions, warnings)
	elseif id == "augment" then
		if item.rarity ~= "MAGIC" then return nil, "Orb of Augmentation can only be used on a Magic item" end
		local choices, err, both = affixChoicesFor(item, sideFilter, options)
		if not choices then return nil, err end
		addSideAssumption(both)
		local descriptors = { }
		for _, choice in ipairs(choices) do
			t_insert(descriptors, {
				probability = choice.probability,
				weight = choice.weight,
				key = choice.entry.modId,
				apply = function()
					local copy, range = applyChoice(item, choice, options)
					if not copy then return nil end
					return copy, { modId = choice.entry.modId, side = choice.side, group = choice.entry.group, affix = choice.entry.affix, level = choice.entry.level, roll = range }
				end,
			})
		end
		return buildModeledResult(id, descriptors, options, maxOutcomes, assumptions, warnings)
	elseif id == "regal" then
		if item.rarity ~= "MAGIC" then return nil, "Regal Orb can only be used on a Magic item" end
		local baseCopy = cloneItem(item)
		if not baseCopy then return nil, "could not copy the item" end
		baseCopy.rarity = "RARE"
		baseCopy.title = baseCopy.title or baseCopy.name or baseCopy.baseName
		local choices, err, both = affixChoicesFor(baseCopy, sideFilter, options)
		if not choices then return nil, err end
		addSideAssumption(both)
		local descriptors = { }
		for _, choice in ipairs(choices) do
			t_insert(descriptors, {
				probability = choice.probability,
				weight = choice.weight,
				key = choice.entry.modId,
				apply = function()
					local copy, range = applyChoice(baseCopy, choice, options)
					if not copy then return nil end
					return copy, { modId = choice.entry.modId, side = choice.side, group = choice.entry.group, affix = choice.entry.affix, level = choice.entry.level, roll = range }
				end,
			})
		end
		return buildModeledResult(id, descriptors, options, maxOutcomes, assumptions, warnings)
	elseif id == "exalt" then
		if item.rarity ~= "RARE" then return nil, "Exalted Orb can only be used on a Rare item" end
		local choices, err, both = affixChoicesFor(item, sideFilter, options)
		if not choices then return nil, err end
		addSideAssumption(both)
		local descriptors = { }
		for _, choice in ipairs(choices) do
			t_insert(descriptors, {
				probability = choice.probability,
				weight = choice.weight,
				key = choice.entry.modId,
				apply = function()
					local copy, range = applyChoice(item, choice, options)
					if not copy then return nil end
					return copy, { modId = choice.entry.modId, side = choice.side, group = choice.entry.group, affix = choice.entry.affix, level = choice.entry.level, roll = range }
				end,
			})
		end
		return buildModeledResult(id, descriptors, options, maxOutcomes, assumptions, warnings)
	elseif id == "annul" then
		if item.rarity ~= "MAGIC" and item.rarity ~= "RARE" then
			return nil, "Orb of Annulment can only be used on a Magic or Rare item"
		end
		local affixes, err = removableAffixes(item)
		if not affixes then return nil, err end
		t_insert(assumptions, "Removal selection is modeled as uniformly random across removable modifiers.")
		local descriptors = { }
		for _, affix in ipairs(affixes) do
			t_insert(descriptors, {
				probability = 1 / #affixes,
				weight = 1,
				key = tostring(affix.modId or affix.affix or ""),
				apply = function()
					local copy = removeAffixFromItem(item, affix)
					if not copy then return nil end
					return copy, {
						removedModId = affix.modId,
						removedSide = affix.side,
						removedAffix = affix.affix,
					}
				end,
			})
		end
		return buildModeledResult(id, descriptors, options, maxOutcomes, assumptions, warnings)
	elseif id == "chaos" then
		if item.rarity ~= "RARE" then return nil, "Chaos Orb can only be used on a Rare item" end
		local affixes, err = removableAffixes(item)
		if not affixes then return nil, err end
		t_insert(assumptions, "Removal selection is modeled as uniformly random across removable modifiers.")
		local descriptors = { }
		for _, affix in ipairs(affixes) do
			local intermediate = removeAffixFromItem(item, affix)
			if intermediate then
				local choices, choicesErr, both = affixChoicesFor(intermediate, sideFilter, options)
				if choices then
					addSideAssumption(both)
					for _, choice in ipairs(choices) do
						t_insert(descriptors, {
							probability = (1 / #affixes) * choice.probability,
							weight = choice.weight,
							key = tostring(affix.modId or "") .. ":" .. tostring(choice.entry.modId),
							apply = function()
								local copy, range = applyChoice(intermediate, choice, options)
								if not copy then return nil end
								return copy, {
									removedModId = affix.modId,
									removedSide = affix.side,
									removedAffix = affix.affix,
									modId = choice.entry.modId,
									side = choice.side,
									group = choice.entry.group,
									affix = choice.entry.affix,
									level = choice.entry.level,
									roll = range,
								}
							end,
						})
					end
				end
			end
		end
		if #descriptors == 0 then return nil, "no modeled chaos outcomes were available" end
		return buildModeledResult(id, descriptors, options, maxOutcomes, assumptions, warnings)
	elseif id == "alter" then
		if item.rarity ~= "MAGIC" then return nil, "Orb of Alteration can only be used on a Magic item" end
		if item.fractured then return nil, "fractured modifiers cannot be reforged" end
		local modCount = tonumber(spec.modCount or options.modCount) or 1
		if modCount ~= 1 and modCount ~= 2 then
			return nil, "Orb of Alteration modCount must be 1 or 2 in this model"
		end
		if modCount == 2 and sideFilter then
			return nil, "Orb of Alteration with modCount 2 needs both sides open; omit side"
		end
		t_insert(assumptions, ("Reforge modifier count is caller-selected (modCount=%d) because the game's count distribution is not in repo data."):format(modCount))
		local baseCopy, clearErr = clearAllExplicitAffixes(item)
		if not baseCopy then return nil, clearErr end
		baseCopy.rarity = "MAGIC"
		local choices1, err1, both1 = affixChoicesFor(baseCopy, sideFilter, options)
		if not choices1 then return nil, err1 end
		addSideAssumption(both1)
		local descriptors = { }
		if modCount == 1 then
			for _, choice in ipairs(choices1) do
				t_insert(descriptors, {
					probability = choice.probability,
					weight = choice.weight,
					key = choice.entry.modId,
					apply = function()
						local copy, range = applyChoice(baseCopy, choice, options)
						if not copy then return nil end
						return copy, { modId = choice.entry.modId, side = choice.side, group = choice.entry.group, affix = choice.entry.affix, level = choice.entry.level, roll = range }
					end,
				})
			end
		else
			local maxChoices = 50
			local first = { }
			for index = 1, m_min(#choices1, maxChoices) do first[index] = choices1[index] end
			for _, choice1 in ipairs(first) do
				local intermediate, range1 = applyChoice(baseCopy, choice1, options)
				if intermediate then
					local choices2 = affixChoicesFor(intermediate, nil, options)
					if choices2 then
						for index = 1, m_min(#choices2, maxChoices) do
							local choice2 = choices2[index]
							t_insert(descriptors, {
								probability = choice1.probability * choice2.probability,
								weight = choice1.weight * choice2.weight,
								key = tostring(choice1.entry.modId) .. ":" .. tostring(choice2.entry.modId),
								apply = function()
									local copy, range2 = applyChoice(intermediate, choice2, options)
									if not copy then return nil end
									return copy, {
										modId = choice2.entry.modId,
										side = choice2.side,
										group = choice2.entry.group,
										affix = choice2.entry.affix,
										level = choice2.entry.level,
										roll = range2,
										firstModId = choice1.entry.modId,
										firstRoll = range1,
									}
								end,
							})
						end
					end
				end
			end
			if #choices1 > maxChoices or #choices1 * maxChoices > #descriptors then
				warnings[#warnings + 1] = "Orb of Alteration two-modifier model keeps the highest-weight choices per step; omitted probability is reported separately."
			end
		end
		if #descriptors == 0 then return nil, "no modeled alteration outcomes were available" end
		return buildModeledResult(id, descriptors, options, maxOutcomes, assumptions, warnings)
	end
	return nil, "unknown currency action"
end

local function computeFracture(build, item, spec, options, maxOutcomes)
	if item.rarity ~= "RARE" then return nil, "Fracturing Orb can only be used on a Rare item" end
	if item.corrupted then return nil, "item is corrupted" end
	if item.mirrored then return nil, "item is mirrored" end
	if item.sanctified then return nil, "item is sanctified" end
	if item.fractured then return nil, "Fracturing Orb cannot be used on an item that already has a Fractured modifier" end
	if item.crafted then return nil, "crafted item editor items are not supported by fracture simulation" end
	local inspected = inspectItem(item)
	if inspected.item.capacityUncertain then
		return nil, "custom modifier lines are not verified game affixes; fracture eligibility is uncertain"
	end
	local fracturable = { }
	for _, affix in ipairs(inspected.item.affixes or { }) do
		if not affix.fractured and not affix.desecrated then
			t_insert(fracturable, affix)
		end
	end
	if #fracturable < 4 then
		return nil, ("Fracturing Orb needs at least 4 Fracturable modifiers; this item has %d"):format(#fracturable)
	end
	local assumptions = {
		"PoE2DB Fracturing Orb item text: Fracture a random modifier on a rare item with at least 4 Fracturable modifiers, locking it in place; cannot be used on Fractured items.",
		"Desecrated modifiers are ineligible (PoE2DB Desecrated Modifiers / crafting guide).",
		"Random fracture selection is modeled as uniformly random across the item's Fracturable modifiers; in-game odds are not in repo data.",
	}
	local descriptors = { }
	for _, affix in ipairs(fracturable) do
		t_insert(descriptors, {
			probability = 1 / #fracturable,
			weight = 1,
			key = tostring(affix.modId or affix.affix or ""),
			apply = function()
				local copy, err = setAffixFractured(item, affix)
				if not copy then return nil end
				return copy, { fracturedModId = affix.modId, fracturedSide = affix.side, fracturedAffix = affix.affix }
			end,
		})
	end
	return buildModeledResult("fracture", descriptors, options, maxOutcomes, assumptions, { "Fracture selection odds are modeled uniformly; the game's selection rule is not in repo data." })
end

local function computeSanctify(build, item, spec, options)
	if item.rarity ~= "RARE" then return nil, "Omen of Sanctification + Divine Orb can only be used on a Rare item" end
	if item.corrupted then return nil, "item is corrupted" end
	if item.mirrored then return nil, "item is mirrored" end
	if item.sanctified then return nil, "item is already sanctified" end
	if item.crafted then return nil, "crafted item editor items are not supported by sanctify simulation" end
	local copy = cloneItem(item)
	if not copy then return nil, "could not copy the item" end
	local multiplierSpec = spec.multipliers or options.multipliers or spec.multiplier or options.multiplier
	local function multiplierAt(index)
		if type(multiplierSpec) == "number" then return multiplierSpec end
		if type(multiplierSpec) == "table" then
			local value = multiplierSpec[index] or multiplierSpec[tostring(index)]
			if type(value) == "number" then return value end
			if type(value) == "table" then return tonumber(value[1]) or 1 end
		end
		return 1
	end
	local appliedMultipliers = { }
	local function applyLines(lines)
		for index, line in ipairs(lines or { }) do
			local multiplier = multiplierAt(index)
			if not isFiniteNumber(multiplier) or multiplier <= 0 then
				return nil, "sanctify multipliers must be positive finite numbers"
			end
			line.corruptedRange = multiplier
			t_insert(appliedMultipliers, multiplier)
		end
		return true
	end
	local ok, err = applyLines(copy.explicitModLines)
	if not ok then return nil, err end
	ok, err = applyLines(copy.implicitModLines)
	if not ok then return nil, err end
	copy.sanctified = true
	copy:BuildAndParseRaw()
	if not copy.base then return nil, "could not parse the sanctified item" end
	local assumptions = {
		"PoE2DB Sanctified Items: Sanctifying multiplies the values of an item's modifiers by a random value ranging from 78% to 122% for each modifier; the resulting item is Sanctified and most crafting cannot be used on it.",
		"PoE2DB Omen of Sanctification: while active, the next Divine Orb used on a Rare item will Sanctify it; consumption is one Omen of Sanctification and one Divine Orb.",
		"Per-modifier multipliers are caller-supplied or default to the 1.0 midpoint; the exact random roll distribution is not modeled.",
	}
	local outcome = outcomeFor(copy, 1, nil, assumptions, {
		sanctified = true,
		multipliers = jsonArray(appliedMultipliers),
		probabilityKnown = false,
		probabilityKind = "modeled_roll",
		probabilityBasis = "caller_roll_or_midpoint_model",
	})
	return {
		action = "sanctify",
		deterministic = false,
		method = "modeled",
		outcomes = jsonArray({ outcome }),
		probabilitiesKnown = false,
		modelProbabilitiesKnown = true,
		probabilityBasis = "caller_roll_or_midpoint_model",
		samples = 1,
		truncated = false,
		warnings = jsonArray({ "Sanctify effect and consumption are verified from game item text; the 78%-122% per-modifier roll distribution is modeled from caller values or the midpoint." }),
		unsupported = jsonArray({ }),
		assumptions = jsonArray(assumptions),
		unverifiedAssumptions = jsonArray({ "Exact 78%-122% roll distribution is not modeled." }),
	}
end

local function computeEmotion(build, item, spec, options, maxOutcomes)
	if item.type ~= "Jewel" then return nil, "distilled emotion jewel enchanting can only be used on a jewel" end
	if item.rarity ~= "RARE" then return nil, "distilled emotions can only be used on a Rare jewel" end
	if item.corrupted then return nil, "item is corrupted" end
	if item.mirrored then return nil, "item is mirrored" end
	if item.sanctified then return nil, "item is sanctified" end
	if item.crafted then return nil, "crafted item editor items are not supported by emotion simulation" end
	local wanted = spec.emotion or spec.emotionName or options.emotion or options.emotionName
	if type(wanted) ~= "string" or wanted == "" then
		return nil, "emotion action requires action.emotion naming an emotion from data/LiquidEmotions.lua"
	end
	local chosenId, chosen
	local lower = wanted:lower()
	for metadataId, emotion in pairs(data.emotions or { }) do
		if metadataId:lower() == lower or tostring(emotion.name):lower() == lower then
			chosenId, chosen = metadataId, emotion
			break
		end
	end
	if not chosen then
		for metadataId, emotion in pairs(data.emotions or { }) do
			if tostring(emotion.name):lower():find(lower, 1, true) then
				chosenId, chosen = metadataId, emotion
				break
			end
		end
	end
	if not chosen then
		return nil, ("unknown emotion '%s' in data/LiquidEmotions.lua"):format(wanted)
	end
	local radiusJewel = not not (item.base and item.base.subType and tostring(item.base.subType):match("Radius"))
	if chosen.radiusJewel ~= radiusJewel then
		return nil, ("%s is for %s jewels, not this jewel base"):format(tostring(chosen.name), chosen.radiusJewel and "Time-Lost/radius" or "Basic")
	end
	local baseColour
	for _, colour in ipairs({ "Ruby", "Emerald", "Sapphire", "Diamond" }) do
		if tostring(item.baseName):match(colour) then
			baseColour = colour
			break
		end
	end
	if not baseColour then
		return nil, "jewel base colour could not be determined from its base name"
	end
	local mappings = chosen.mods and chosen.mods[baseColour] or { }
	local mapped = { }
	for modType, modId in pairs(mappings) do
		local mod = data.itemMods and data.itemMods.Jewel and data.itemMods.Jewel[modId]
		if type(mod) == "table" then
			t_insert(mapped, { modType = modType, modId = modId, mod = mod })
		end
	end
	if #mapped == 0 then
		return nil, ("%s has no mapped %s modifier in data/LiquidEmotions.lua"):format(tostring(chosen.name), baseColour)
	end
	t_sort(mapped, function(a, b) return tostring(a.modId) < tostring(b.modId) end)
	local affixes, err = removableAffixes(item)
	if not affixes then return nil, err end
	local itemLevel = tonumber(item.itemLevel)
	local assumptions = {
		("PoE2DB Liquid Emotions: %s removes a random modifier and augments a Rare %s Jewel with a new guaranteed Crafted modifier."):format(
			tostring(chosen.name), chosen.radiusJewel and "Time-Lost" or "Basic"),
		("Jewel colour mapping and modifier IDs come from src/Data/LiquidEmotions.lua (%s, %s)."):format(tostring(chosen.name), tostring(chosenId)),
		"Random modifier removal and selection among multiple mapped modTypes are modeled as uniformly random; the game's exact selection rules are not in repo data.",
		"Roll values are caller-selected or the range midpoint; the actual roll distribution is not modeled.",
	}
	local descriptors = { }
	for _, affix in ipairs(affixes) do
		local intermediate = removeAffixFromItem(item, affix)
		if intermediate then
			for _, mapping in ipairs(mapped) do
				if not itemLevel or not tonumber(mapping.mod.level) or tonumber(mapping.mod.level) <= itemLevel then
					t_insert(descriptors, {
						probability = (1 / #affixes) * (1 / #mapped),
						weight = 1,
						key = tostring(affix.modId or "") .. ":" .. tostring(mapping.modId),
						apply = function()
							local range = rollFor(options, mapping.modId, mapping.mod.group)
							local copy = applyModToItem(intermediate, mapping.modId, mapping.mod, mapping.mod.type, range, "{crafted}")
							if not copy then return nil end
							return copy, {
								emotion = chosen.name,
								emotionMetadataId = chosenId,
								removedModId = affix.modId,
								removedSide = affix.side,
								modId = mapping.modId,
								side = mapping.mod.type,
								group = mapping.mod.group,
								affix = mapping.mod.affix,
								roll = range,
								crafted = true,
							}
						end,
					})
				end
			end
		end
	end
	if #descriptors == 0 then
		return nil, ("%s has no eligible mapped modifier for this jewel"):format(tostring(chosen.name))
	end
	local result, buildErr = buildModeledResult("emotion", descriptors, options, maxOutcomes, assumptions, { "Emotion modifier mapping and removal effect are verified from game text; selection odds and roll distribution are modeled." })
	if not result then return nil, buildErr end
	result.emotion = { name = chosen.name, metadataId = chosenId, colour = baseColour, radiusJewel = radiusJewel, tierLevel = chosen.tierLevel }
	result.materials = jsonArray({ { name = chosen.name, quantity = 1, quantityKnown = true } })
	return result
end

local function computeDesecrate(build, item, spec, options, maxOutcomes)
	if item.rarity ~= "RARE" then return nil, "desecration requires a Rare item" end
	if item.corrupted then return nil, "item is corrupted" end
	if item.mirrored then return nil, "item is mirrored" end
	if item.sanctified then return nil, "item is sanctified" end
	if item.desecrated then return nil, "items with Desecrated modifiers cannot be Desecrated again" end
	if item.crafted then return nil, "crafted item editor items are not supported by desecration simulation" end
	local inspected = inspectItem(item)
	if inspected.item.capacityUncertain then
		return nil, "custom modifier lines are not verified game affixes; desecration eligibility is uncertain"
	end
	local itemLevel = tonumber(item.itemLevel)
	if not itemLevel then return nil, "item level is missing, so desecrated modifier eligibility is unknown" end
	local occupiedGroups = existingGroups(inspected)
	local choices = { }
	for modId, mod in pairs(data.itemMods and data.itemMods.Desecrated or { }) do
		if type(mod) == "table" and (mod.type == "Prefix" or mod.type == "Suffix") then
			local level = tonumber(mod.level) or 0
			local weight = spawnWeight(item, mod)
			if weight > 0 and level <= itemLevel and not occupiedGroups[mod.group] then
				t_insert(choices, { modId = modId, mod = mod, weight = weight })
			end
		end
	end
	if #choices == 0 then return nil, "no eligible Desecrated modifiers at this item level and base" end
	t_sort(choices, function(a, b)
		if a.weight ~= b.weight then return a.weight > b.weight end
		return tostring(a.modId) < tostring(b.modId)
	end)
	local totalWeight = 0
	for _, choice in ipairs(choices) do totalWeight = totalWeight + choice.weight end
	local openPrefixes, openSuffixes = openSides(inspected)
	local full = openPrefixes <= 0 and openSuffixes <= 0
	local affixes = nil
	if full then
		affixes, _ = removableAffixes(item)
		if not affixes then return nil, "item is full and has no removable modifier for desecration" end
	end
	local assumptions = {
		"PoE2DB Desecrated Modifiers: desecrating adds an Unrevealed Desecrated modifier; if modifiers are full a random modifier is also removed; items with Desecrated modifiers cannot be desecrated again; Desecrated modifiers cannot be Fractured.",
		"Desecrated modifier pool and spawn weights come from src/Data/ModVeiled.lua and PoB spawn weight data; selection odds are modeled from spawn weights, not verified game odds.",
		"The desecration material/bone identity and exact cost are not in repo data; supply action.material or treat cost as unknown.",
	}
	local descriptors = { }
	local function addForBase(baseItem, removalAffix, baseProbability)
		local choicesForBase = { }
		local inspectedBase = inspectItem(baseItem)
		local groups = existingGroups(inspectedBase)
		local openP, openS = openSides(inspectedBase)
		for _, choice in ipairs(choices) do
			local side = choice.mod.type
			if (side == "Prefix" and openP > 0) or (side == "Suffix" and openS > 0) then
				if not groups[choice.mod.group] then
					t_insert(choicesForBase, choice)
				end
			end
		end
		local total = 0
		for _, choice in ipairs(choicesForBase) do total = total + choice.weight end
		if total <= 0 then return end
		for _, choice in ipairs(choicesForBase) do
			local probability = baseProbability * (choice.weight / total)
			t_insert(descriptors, {
				probability = probability,
				weight = choice.weight,
				key = tostring(removalAffix and removalAffix.modId or "") .. ":" .. tostring(choice.modId),
				apply = function()
					local range = rollFor(options, choice.modId, choice.mod.group)
					local copy = applyModToItem(baseItem, choice.modId, choice.mod, choice.mod.type, range, "{desecrated}")
					if not copy then return nil end
					return copy, {
						modId = choice.modId,
						side = choice.mod.type,
						group = choice.mod.group,
						affix = choice.mod.affix,
						roll = range,
						desecrated = true,
						removedModId = removalAffix and removalAffix.modId or nil,
					}
				end,
			})
		end
	end
	if full then
		for _, affix in ipairs(affixes) do
			local intermediate = removeAffixFromItem(item, affix)
			if intermediate then
				addForBase(intermediate, affix, 1 / #affixes)
			end
		end
	else
		addForBase(item, nil, 1)
	end
	if #descriptors == 0 then return nil, "no modeled desecration outcomes were available" end
	local result, buildErr = buildModeledResult("desecrate", descriptors, options, maxOutcomes, assumptions, { "Desecrated modifier effects are from repo data; source material identity and exact odds are not verified." })
	if not result then return nil, buildErr end
	result.materials = jsonArray({ { name = spec.material and (type(spec.material) == "table" and spec.material.name or tostring(spec.material)) or "desecration material", quantity = 1, quantityKnown = spec.material ~= nil } })
	return result
end

local function computeRuneforge(build, item, spec, options)
	if item.corrupted then return nil, "item is corrupted" end
	if item.mirrored then return nil, "item is mirrored" end
	if item.sanctified then return nil, "item is sanctified" end
	if item.crafted then return nil, "crafted item editor items are not supported by runeforge simulation" end
	if item.rarity ~= "UNIQUE" then
		return nil, "this runeforging model supports unique base variants from src/Data/VerisiumCrafts.lua; non-unique base transformation rules are not verified"
	end
	local crafts = data.runeforgingCrafts and data.runeforgingCrafts[item.baseName]
	if not crafts or #crafts == 0 then
		return nil, ("no runeforging base mapping for %s in src/Data/VerisiumCrafts.lua"):format(tostring(item.baseName))
	end
	local chosen, chosenIndex
	local wantedId = spec.baseTypeId or spec.variantId or options.baseTypeId or options.variantId
	local wantedName = spec.variant or spec.variantName or spec.baseName or options.variant or options.variantName or options.baseName
	for index, craft in ipairs(crafts) do
		if wantedId and craft.baseTypeId == wantedId then chosen, chosenIndex = craft, index break end
		if wantedName and (craft.name == wantedName or tostring(craft.name):lower() == tostring(wantedName):lower()) then chosen, chosenIndex = craft, index break end
	end
	if not chosen and #crafts == 1 then chosen, chosenIndex = crafts[1], 1 end
	if not chosen then
		return nil, "multiple runeforging variants exist; choose action.variant or action.baseTypeId"
	end
	local copy = cloneItem(item)
	if not copy then return nil, "could not copy the item" end
	if not itemLib or type(itemLib.addRuneforgingBaseVariants) ~= "function" then
		return nil, "itemLib.addRuneforgingBaseVariants is unavailable"
	end
	itemLib.addRuneforgingBaseVariants(copy)
	if not copy.baseList then
		return nil, ("PoB did not build a runeforging variant list for %s"):format(tostring(item.baseName))
	end
	local selected
	if copy.baseTypeIds then
		for index = 1, #copy.baseList do
			if copy.baseTypeIds[index] == chosen.baseTypeId then selected = index break end
		end
	end
	if not selected then
		-- addRuneforgingBaseVariants builds baseList as the original base followed by distinct mapped bases in crafts order.
		local seen = { [item.base.id] = true }
		local index = 1
		for _, craft in ipairs(crafts) do
			local base = data.itemBases and data.itemBases[craft.baseTypeId]
			if base and not seen[base.id] then
				seen[base.id] = true
				index = index + 1
				if craft.baseTypeId == chosen.baseTypeId then selected = index break end
			end
		end
	end
	if not selected then
		return nil, ("runeforging variant %s was not present in PoB's variant list"):format(tostring(chosen.baseTypeId))
	end
	copy.selectedBase = selected
	copy:BuildAndParseRaw()
	if not copy.base then return nil, "could not parse the runeforged item" end
	local assumptions = {
		"Base transformation mapping and transformed base data come from src/Data/VerisiumCrafts.lua and src/Data/Bases/*.lua; variant selection uses src/Modules/ItemTools.lua addRuneforgingBaseVariants.",
		"PoE2DB Runeforging text describes Verisium/Alloy costs and level-dependent Runic Ward rules; the exact cost table and non-unique/state eligibility rules are not in repo data and remain caller-supplied/unknown.",
		"Existing modifiers and quality are preserved through PoB's base-variant parser.",
	}
	local outcome = outcomeFor(copy, 1, nil, assumptions, {
		runeforgeBaseTypeId = chosen.baseTypeId,
		runeforgeName = chosen.name,
		variant = chosen.name,
		probabilityKnown = true,
		probabilityKind = "deterministic",
	})
	return {
		action = "runeforge",
		deterministic = true,
		method = "deterministic",
		outcomes = jsonArray({ outcome }),
		probabilitiesKnown = true,
		modelProbabilitiesKnown = false,
		probabilityBasis = "deterministic",
		samples = 1,
		truncated = false,
		warnings = jsonArray({ "Runeforging base transformation is deterministic from repo base mappings; exact Verisium/Alloy cost and non-unique eligibility rules are not in repo data." }),
		unsupported = jsonArray({ }),
		assumptions = jsonArray(assumptions),
		materials = jsonArray({ { name = "Verisium", quantity = nil, quantityKnown = false, note = "exact runeforging cost is not in repo data" } }),
	}
end

local function findCatalyst(value)
	if type(value) ~= "string" or value == "" then return nil end
	local lower = value:lower()
	for index, name in ipairs(catalystNames) do
		local short = name:lower()
		local descriptor = catalystDescriptors[index]:lower()
		if lower == short or lower == descriptor or lower:find(short, 1, true) or lower:find(descriptor, 1, true) then
			return index, name, catalystDescriptors[index]
		end
	end
	return nil
end

local function catalystCurrencyName(item, name)
	local base = name and (name .. " Catalyst") or "Catalyst"
	local isJewel = item and (item.type == "Jewel" or (item.base and item.base.type == "Jewel"))
	return isJewel and ("Refined " .. base) or base
end

local function computeCatalyst(build, item, spec, options)
	if item.corrupted then return nil, "item is corrupted" end
	if item.mirrored then return nil, "item is mirrored" end
	if item.sanctified then return nil, "item is sanctified" end
	if item.crafted then return nil, "crafted item editor items are not supported by catalyst simulation" end
	local catalystValue = spec.catalyst or spec.catalystType or options.catalyst or options.catalystType
	local index, name, descriptor = findCatalyst(catalystValue)
	if not index then
		return nil, "catalyst action requires action.catalyst naming a catalyst type (Flesh, Neural, Carapace, Uul-Netol's, Xoph's, Tul's, Esh's, Chayula's, Reaver, Sibilant, Skittering, Adaptive or Necrotic)"
	end
	local itemType = item.base and item.base.type
	local allowed = item.canHaveCatalyst or itemType == "Amulet" or itemType == "Ring" or itemType == "Jewel"
	if not allowed then
		return nil, "catalysts can only be applied to rings, amulets, jewels or items with 'Catalysts can be applied to this item'"
	end
	local maxCap = tonumber(spec.maxQuality or options.maxQuality) or (tostring(item.baseName or ""):find("Breach Ring", 1, true) and 50 or 20)
	local target = tonumber(spec.quality or spec.targetQuality or options.quality or options.targetQuality)
		or tonumber(item.catalystQuality) or maxCap
	if target < 0 or target > maxCap then
		return nil, ("catalyst quality target %s is outside 0..%d"):format(tostring(target), maxCap)
	end
	local copy = cloneItem(item)
	if not copy then return nil, "could not copy the item" end
	copy.catalyst = index
	copy.catalystQuality = target
	copy:BuildAndParseRaw()
	if not copy.base then return nil, "could not parse the catalyst item" end
	local materialName = catalystCurrencyName(item, name)
	local assumptions = {
		"Catalyst type and modifier-tag scaling come from src/Classes/Item.lua (catalystList, catalystTags, getCatalystScalar) and src/Classes/ItemsTab.lua.",
		("PoE2DB item text confirms catalysts add matching-modifier quality on rings/amulets or jewels and replace other quality types; src/Data/CurrencyNames.lua names this material %s."):format(materialName),
		"The exact per-currency quality increment/quantity and caps beyond the item viewer default are not in repo data; simulation sets the requested catalyst quality directly.",
	}
	local outcome = outcomeFor(copy, 1, nil, assumptions, {
		catalyst = name,
		catalystIndex = index,
		catalystDescriptor = descriptor,
		catalystQuality = target,
		probabilityKnown = true,
		probabilityKind = "deterministic",
	})
	return {
		action = "catalyst",
		deterministic = true,
		method = "deterministic",
		outcomes = jsonArray({ outcome }),
		probabilitiesKnown = true,
		modelProbabilitiesKnown = false,
		probabilityBasis = "deterministic",
		samples = 1,
		truncated = false,
		warnings = jsonArray({ "Catalyst effect is from item data; exact currency increment/quantity is not modeled, so quality is set directly." }),
		unsupported = jsonArray({ }),
		assumptions = jsonArray(assumptions),
		materials = jsonArray({ { name = materialName, quantity = nil, quantityKnown = false, note = "exact catalyst quantity/cap rules are not in repo data" } }),
	}
end

local function computeArtificer(build, item, spec, options)
	if item.corrupted then return nil, "item is corrupted" end
	if item.mirrored then return nil, "item is mirrored" end
	if item.sanctified then return nil, "item is sanctified" end
	if item.crafted then return nil, "crafted item editor items are not supported by artificer simulation" end
	local base = item.base
	if not base then return nil, "item base is missing" end
	local tags = base.tags or { }
	local allowedBase = base.socketLimit and base.socketLimit > 0
		and (base.weapon or base.armour or tags.wand or tags.staff or tags.sceptre)
	if not allowedBase then
		return nil, "Artificer's Orb adds an Augment Socket to a Martial Weapon, wand, staff or Armour with a base socket limit"
	end
	local current = tonumber(item.itemSocketCount) or 0
	local maxSockets = m_min(6, tonumber(base.socketLimit) or 0)
	if current >= maxSockets then
		return nil, ("item already has the maximum %d augment socket(s) for this base"):format(maxSockets)
	end
	local requested = tonumber(spec.sockets or spec.socketCount or spec.targetSockets or options.sockets or options.socketCount or options.targetSockets)
	local target = requested or (current + 1)
	if target ~= current + 1 then
		return nil, ("Artificer's Orb adds one Augment Socket; target must be %d (current %d + 1)"):format(current + 1, current)
	end
	if target > maxSockets then
		return nil, ("target socket count %d exceeds the base socket limit %d"):format(target, maxSockets)
	end
	local copy = cloneItem(item)
	if not copy then return nil, "could not copy the item" end
	copy.itemSocketCount = target
	copy.runes = copy.runes or { }
	copy:UpdateRunes()
	copy:BuildAndParseRaw()
	if not copy.base then return nil, "could not parse the item with the added socket" end
	local assumptions = {
		"PoE2DB Artificer's Orb item text: Adds an Augment Socket to a Martial Weapon, wand, staff or Armour.",
		"Base socketLimit comes from src/Data/Bases/*.lua; the item viewer also exposes direct socket count editing in src/Classes/ItemsTab.lua.",
		"One Artificer's Orb is consumed per added socket; the item viewer caps the editable count at 6.",
	}
	local outcome = outcomeFor(copy, 1, nil, assumptions, {
		sockets = target,
		addedSockets = 1,
		probabilityKnown = true,
		probabilityKind = "deterministic",
	})
	return {
		action = "artificer",
		deterministic = true,
		method = "deterministic",
		outcomes = jsonArray({ outcome }),
		probabilitiesKnown = true,
		modelProbabilitiesKnown = false,
		probabilityBasis = "deterministic",
		samples = 1,
		truncated = false,
		warnings = jsonArray({ }),
		unsupported = jsonArray({ }),
		assumptions = jsonArray(assumptions),
		materials = jsonArray({ { name = "Artificer's Orb", quantity = 1, quantityKnown = true } }),
	}
end

local function simulateItem(build, item, spec, options, maxOutcomes)
	options = type(options) == "table" and options or { }
	local id = spec.id
	local assumptions = { }
	if id == "quality" or id == "set_quality" or id == "quality_currency" then
		local maxQuality = item.base and tonumber(item.base.quality) or nil
		if not maxQuality or maxQuality <= 0 then
			return unsupportedSimulation(id, "this item base has no quality")
		end
		if item.corrupted then return unsupportedSimulation(id, "item is corrupted") end
		if item.mirrored then return unsupportedSimulation(id, "item is mirrored") end
		if item.sanctified then return unsupportedSimulation(id, "item is sanctified") end
		if item.type == "Charm" then return unsupportedSimulation(id, "charms cannot be modified by quality currency") end
		local current = tonumber(item.quality) or 0
		local target = tonumber(spec.quality or spec.targetQuality or options.quality or options.targetQuality) or maxQuality
		if target < 0 or target > maxQuality then
			return unsupportedSimulation(id, ("quality target %s is outside 0..%d"):format(tostring(target), maxQuality))
		end
		if target < current then
			return unsupportedSimulation(id, "quality currency cannot lower quality")
		end
		local copy = cloneItem(item)
		if not copy then return unsupportedSimulation(id, "could not copy the item") end
		copy.quality = target
		local reparsed = parseItem(copy:BuildRaw()) or copy
		t_insert(assumptions, "Simulation sets quality directly to the requested value; the number of quality currency items consumed is not modeled.")
		local outcome = outcomeFor(reparsed, 1, nil, assumptions)
		return {
			action = id,
			deterministic = true,
			method = "deterministic",
			outcomes = jsonArray({ outcome }),
			probabilitiesKnown = true,
			modelProbabilitiesKnown = false,
			probabilityBasis = "deterministic",
			samples = 1,
			truncated = false,
			warnings = jsonArray({ }),
			unsupported = jsonArray({ }),
			assumptions = jsonArray(assumptions),
		}
	elseif id == "rune" or id == "socket_rune" then
		if item.corrupted then return unsupportedSimulation(id, "item is corrupted") end
		if item.mirrored then return unsupportedSimulation(id, "item is mirrored") end
		local socketCount, _, emptySockets = socketInfo(item)
		if socketCount == 0 then return unsupportedSimulation(id, "this item has no rune sockets") end
		local runeName = spec.rune or spec.runeName or options.rune or options.runeName
		if not runeName then
			return unsupportedSimulation(id, "rune action requires a rune name (action.rune or options.rune)")
		end
		local validRunes, runeError = validRunesFor(build, item)
		if runeError then return unsupportedSimulation(id, runeError) end
		local chosen
		for _, rune in ipairs(validRunes) do
			if rune.name == runeName or (type(runeName) == "string" and rune.name:lower() == runeName:lower()) then
				chosen = rune
				break
			end
		end
		if not chosen then
			return unsupportedSimulation(id, ("rune '%s' is not valid for this item"):format(tostring(runeName)))
		end
		local socketIndex = tonumber(spec.socket or spec.socketIndex or options.socket or options.socketIndex)
		if not socketIndex then
			socketIndex = emptySockets[1]
		end
		if not socketIndex or socketIndex < 1 or socketIndex > socketCount or socketIndex ~= m_floor(socketIndex) then
			return unsupportedSimulation(id, "socket index is outside the item's rune sockets")
		end
		local existing = item.runes and item.runes[socketIndex]
		if existing and existing ~= "None" then
			return unsupportedSimulation(id, ("socket %d is already occupied by %s"):format(socketIndex, tostring(existing)))
		end
		local copy = cloneItem(item)
		if not copy then return unsupportedSimulation(id, "could not copy the item") end
		copy.runes = copy.runes or { }
		copy.runes[socketIndex] = chosen.name
		copy:UpdateRunes()
		copy:BuildAndParseRaw()
		t_insert(assumptions, "Socketing a chosen valid rune into an empty socket is deterministic.")
		local outcome = outcomeFor(copy, 1, nil, assumptions, { rune = chosen.name, socket = socketIndex })
		return {
			action = id,
			deterministic = true,
			method = "deterministic",
			outcomes = jsonArray({ outcome }),
			probabilitiesKnown = true,
			modelProbabilitiesKnown = false,
			probabilityBasis = "deterministic",
			samples = 1,
			truncated = false,
			warnings = jsonArray({ }),
			unsupported = jsonArray({ }),
			assumptions = jsonArray(assumptions),
		}
	elseif id == "essence" or id == "apply_essence" then
		local result, essenceError = computeEssence(build, item, spec, options)
		if not result then
			return unsupportedSimulation(id, essenceError)
		end
		result.action = id
		return result
	elseif id == "anoint" then
		local result, anointError = computeAnoint(build, item, spec, options)
		if not result then
			return unsupportedSimulation(id, anointError)
		end
		result.action = id
		return result
	elseif id == "add_affix" or id == "add_random_affix" then
		local plan, planError = computeAddAffix(build, item, spec, options, maxOutcomes)
		if not plan then
			return unsupportedSimulation(id, planError)
		end
		local outcomes = { }
		for _, kept in ipairs(plan.entries) do
			if Work.Poll() then break end
			local entry = kept.entry
			local range = rollFor(options, entry.modId, entry.group)
			local copy = applyModToItem(item, entry.modId, entry.mod, plan.side, range)
			if copy then
				local outcome = outcomeFor(copy, kept.probability, entry.weight, plan.assumptions, {
					modId = entry.modId,
					side = plan.side,
					group = entry.group,
					affix = entry.affix,
					level = entry.level,
					tier = tierOf(item.affixes, entry.modId),
					modelProbability = kept.modelProbability,
					probabilityKnown = false,
					probabilityKind = "spawn_weight_model",
					probabilityBasis = plan.probabilityBasis,
					sampleCount = kept.count,
					probabilityStandardError = kept.probabilityStandardError,
				})
				t_insert(outcomes, outcome)
			end
		end
		if #outcomes == 0 then
			return unsupportedSimulation(id, "could not apply any eligible affix outcome")
		end
		local truncated = plan.truncated
		local remainingProbability = plan.remainingProbability
		local samplingError = nil
		if plan.method == "sampling" then
			local maxStandardError, rows = 0, { }
			for _, kept in ipairs(plan.entries) do
				local se = kept.probabilityStandardError or 0
				if se > maxStandardError then maxStandardError = se end
				t_insert(rows, {
					modId = kept.entry.modId,
					probability = kept.probability,
					modelProbability = kept.modelProbability,
					sampleCount = kept.count,
					standardError = se,
				})
			end
			samplingError = {
				used = true,
				method = "seeded_sampling",
				samples = plan.samples,
				seed = tonumber(options.seed) or 1,
				maxStandardError = maxStandardError,
				standardErrors = jsonArray(rows),
				note = "Sampling error is separate from unverified rule/model assumptions.",
			}
		end
		return {
			action = id,
			deterministic = false,
			method = plan.method,
			outcomes = jsonArray(outcomes),
			probabilitiesKnown = plan.probabilitiesKnown,
			modelProbabilitiesKnown = plan.modelProbabilitiesKnown,
			probabilityBasis = plan.probabilityBasis,
			samples = plan.samples,
			seed = plan.method == "sampling" and (tonumber(options.seed) or 1) or nil,
			truncated = truncated,
			remainingProbability = truncated and round(remainingProbability, 6) or nil,
			omittedOutcomes = {
				truncated = truncated and true or false,
				omittedProbability = truncated and round(remainingProbability, 6) or 0,
				note = "Omitted probability is scoped to this single action distribution and is not renormalized.",
			},
			samplingError = samplingError,
			warnings = jsonArray({
				plan.method == "sampling"
					and "Outcome probabilities are empirical estimates from a spawn-weight sampling model, not verified game currency odds."
					or "Outcome probabilities are modeled from PoB spawn weights, not verified game currency odds or drop rates.",
			}),
			unsupported = jsonArray({ }),
			assumptions = jsonArray(plan.assumptions),
			unverifiedAssumptions = jsonArray({
				"PoB spawn weights are model inputs, not proof of in-game odds.",
				"Roll distribution is not modeled.",
			}),
		}
	elseif id == "transmute" or id == "alter" or id == "augment" or id == "regal"
		or id == "exalt" or id == "chaos" or id == "annul" then
		local result, err = computeCurrency(build, item, spec, options, maxOutcomes)
		if not result then return unsupportedSimulation(id, err) end
		result.action = id
		return result
	elseif id == "fracture" then
		local result, err = computeFracture(build, item, spec, options, maxOutcomes)
		if not result then return unsupportedSimulation(id, err) end
		result.action = id
		return result
	elseif id == "sanctify" then
		local result, err = computeSanctify(build, item, spec, options)
		if not result then return unsupportedSimulation(id, err) end
		result.action = id
		return result
	elseif id == "emotion" then
		local result, err = computeEmotion(build, item, spec, options, maxOutcomes)
		if not result then return unsupportedSimulation(id, err) end
		result.action = id
		return result
	elseif id == "desecrate" then
		local result, err = computeDesecrate(build, item, spec, options, maxOutcomes)
		if not result then return unsupportedSimulation(id, err) end
		result.action = id
		return result
	elseif id == "runeforge" then
		local result, err = computeRuneforge(build, item, spec, options)
		if not result then return unsupportedSimulation(id, err) end
		result.action = id
		return result
	elseif id == "catalyst" then
		local result, err = computeCatalyst(build, item, spec, options)
		if not result then return unsupportedSimulation(id, err) end
		result.action = id
		return result
	elseif id == "artificer" then
		local result, err = computeArtificer(build, item, spec, options)
		if not result then return unsupportedSimulation(id, err) end
		result.action = id
		return result
	else
		for _, currency in ipairs(CURRENCY_ACTIONS) do
			if currency.id == id then
				return unsupportedSimulation(id, ("%s outcome rules are not verified for this game version: %s"):format(currency.name, tostring(currency.missingEvidence or "missing evidence")))
			end
		end
		for _, entry in ipairs(SPECIAL_UNSUPPORTED_ACTIONS) do
			if entry.id == id then
				return unsupportedSimulation(id, ("%s is not supported: %s"):format(entry.name, entry.missingEvidence))
			end
		end
		return unsupportedSimulation(id, ("unknown or unsupported action '%s'"):format(tostring(id)))
	end
end

local function publicSimulation(result)
	local outcomes = { }
	for _, outcome in ipairs(result.outcomes or { }) do
		local public = copyTableShallow(outcome)
		public._item = nil
		t_insert(outcomes, public)
	end
	result.outcomes = jsonArray(outcomes)
	return result
end

function Crafting.Actions(build, request)
	local item, why = itemFromRequest(build, request)
	if not item then
		error(why or "no item to discover actions for", 0)
	end
	local inspected = inspectItem(item)
	local actions, unsupported = discoverActions(build, item, inspected, true)
	return {
		item = inspected.item,
		status = inspected.status,
		actions = jsonArray(actions),
		unsupported = jsonArray(unsupported),
		ruleCoverage = ruleCoverage(unsupported),
		warnings = inspected.warnings,
	}
end

function Crafting.Simulate(build, request)
	request = type(request) == "table" and request or { }
	local item, why = itemFromRequest(build, request)
	if not item then
		error(why or "no item to simulate on", 0)
	end
	local spec = actionSpec(request.action)
	local options = copyTableShallow(type(request.options) == "table" and request.options or { })
	for _, key in ipairs({ "rune", "runeName", "socket", "socketIndex", "side", "quality", "targetQuality", "rolls", "samples", "seed", "essence", "essenceName", "node", "nodeId", "notable", "notableId", "notableName", "enchantSlot", "anointSlot", "multipliers", "multiplier", "modCount", "emotion", "emotionName", "catalyst", "catalystType", "maxQuality", "baseTypeId", "variantId", "variant", "variantName", "baseName", "sockets", "socketCount", "targetSockets", "material" }) do
		if request[key] ~= nil and options[key] == nil then
			options[key] = request[key]
		end
	end
	local maxOutcomes = tonumber(request.maxOutcomes) or tonumber(options.maxOutcomes) or 10
	local result = simulateItem(build, item, spec, options, maxOutcomes)
	result.action = spec.id or result.action
	local inspected = inspectItem(item)
	local actions, unsupported = discoverActions(build, item, inspected, false)
	result.ruleCoverage = ruleCoverage(unsupported)
	local actionEntry
	for _, entry in ipairs(actions) do
		if entry.id == result.action or entry.id == spec.id then
			actionEntry = entry
			break
		end
	end
	if actionEntry then
		result.evidence = actionEntry.evidence
		result.missingEvidence = actionEntry.missingEvidence
	end
	local isQuality = spec.id == "quality" or spec.id == "set_quality" or spec.id == "quality_currency"
	local isPartial = isQuality or spec.id == "catalyst" or spec.id == "artificer" or spec.id == "runeforge"
	result.ruleStatus = result.method == "unsupported" and "unsupported"
		or result.method == "hypothetical_experiment" and "hypothetical_experiment"
		or isPartial and "partially_verified"
		or result.method == "deterministic" and "verified"
		or "modeled_not_verified_game_odds"
	result.ruleVerified = (result.method == "deterministic" and not isPartial) and true or false
	if result.hypothetical == nil then
		result.hypothetical = result.method == "hypothetical_experiment" and true or result.method == "unsupported" and false or (spec.id == "add_affix" or spec.id == "add_random_affix") and true or false
	end
	if result.ruleVerified == nil then result.ruleVerified = false end
	if result.method ~= "unsupported" then
		local ctx = costContext(request)
		local costRecord = stepCost(build, item, spec, options, ctx)
		local targetCurrency = ctx.budgetDefault or ctx.targetCurrency
		local resolved = resolveCostWithFallback(costRecord, targetCurrency, ctx.rates)
		result.materials = jsonArray(stepMaterialEntries(build, item, spec, options))
		result.costKnown = resolved.known and true or false
		result.cost = resolved.known and resolved.amount or nil
		result.costCurrency = resolved.currency
		result.costByCurrency = resolved.byCurrency
		result.costUnknownReasons = jsonArray(resolved.unknownReasons)
		result.conversions = jsonArray(resolved.conversions)
		result.conversionProvenance = jsonArray(resolved.conversions)
	end
	result = publicSimulation(result)
	local stopReason = Work.Reason()
	if stopReason then
		result.truncated = true
		Work.Mark(result, stopReason, {
			outcomes = type(result.outcomes) == "table" and #result.outcomes or 0,
			complete = false,
		})
	end
	return result
end

-- Plan evaluation ---------------------------------------------------------------------------------------------

local function statValue(output, stat)
	if type(output) ~= "table" then return 0 end
	if stat == "CombinedDPS" or stat == "TotalDPS" or stat == "FullDPS" then
		local value = tonumber(output[stat]) or 0
		if value == 0 and type(output.Minion) == "table" and tonumber(output.Minion.CombinedDPS) then
			value = tonumber(output.Minion.CombinedDPS) or 0
		end
		return value
	elseif stat == "TotalEHP" then
		local value = tonumber(output.TotalEHP)
		if value and value ~= 0 then return value end
		return (tonumber(output.Life) or 0) + (tonumber(output.EnergyShield) or 0)
	end
	return tonumber(output[stat]) or 0
end

local function averagedOutput(build, request)
	if not build or not build.calcsTab then return nil end
	local got = false
	local ok, output = pcall(Combat.AverageOutput, build, nil, function()
		local calcFunc, calcBase
		if type(build.calcsTab.GetMiscCalculator) == "function" then
			calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
		end
		if request == nil then
			if type(calcBase) == "table" then
				got = true
				return calcBase
			end
			if type(build.calcsTab.mainOutput) == "table" then
				got = true
				return build.calcsTab.mainOutput
			end
			return nil
		end
		if type(calcFunc) ~= "function" then return nil end
		local calcOk, result = pcall(calcFunc, request)
		if calcOk and type(result) == "table" then
			got = true
			return result
		end
		return nil
	end)
	if not ok or not got or type(output) ~= "table" then return nil end
	return output
end

local function buildStatFor(build, item, stat, slotName)
	if not build or not build.calcsTab then return nil end
	slotName = slotName or (build.itemsTab and build.itemsTab:GetComparisonSlotNameForItem(item))
	if not slotName then return nil end
	local output = averagedOutput(build, { repSlotName = slotName, repItem = item })
	if not output then return nil end
	return statValue(output, stat)
end

materialsForAction = function(build, item, spec, options)
	options = options or { }
	if spec.material ~= nil then
		if type(spec.material) == "table" then
			return { {
				name = spec.material.name or spec.material.id or "material",
				quantity = tonumber(spec.material.quantity) or 1,
				quantityKnown = spec.material.quantityKnown ~= false,
			} }
		end
		return { { name = tostring(spec.material), quantity = 1, quantityKnown = true } }
	end
	local id = spec.id
	if id == "quality" or id == "set_quality" or id == "quality_currency" then
		return { { name = qualityMaterial(item), quantity = nil, quantityKnown = false } }
	elseif id == "rune" or id == "socket_rune" then
		local rune = spec.rune or spec.runeName or options.rune or options.runeName or "rune"
		return { { name = rune, quantity = 1, quantityKnown = true } }
	elseif id == "anoint" then
		local entries, why = anointMaterialEntries(build, spec, options)
		if entries then
			return entries
		end
		return { { name = "distilled emotions", quantity = nil, quantityKnown = false, reason = why } }
	elseif id == "add_affix" or id == "add_random_affix" then
		return { { name = "add_affix", quantity = 1, quantityKnown = true } }
	elseif id == "essence" or id == "apply_essence" then
		local essence = findEssence(spec)
		return { { name = essence and essence.name or "essence", quantity = 1, quantityKnown = true } }
	elseif id == "sanctify" then
		return {
			{ name = "Omen of Sanctification", quantity = 1, quantityKnown = true },
			{ name = "Divine Orb", quantity = 1, quantityKnown = true },
		}
	elseif id == "fracture" then
		return { { name = "Fracturing Orb", quantity = 1, quantityKnown = true } }
	elseif id == "catalyst" then
		local catalystValue = spec.catalyst or spec.catalystType or options.catalyst or options.catalystType
		local _, name = findCatalyst(catalystValue)
		return { { name = catalystCurrencyName(item, name), quantity = nil, quantityKnown = false } }
	elseif id == "artificer" then
		return { { name = "Artificer's Orb", quantity = 1, quantityKnown = true } }
	elseif id == "runeforge" then
		return { { name = "Verisium", quantity = nil, quantityKnown = false } }
	elseif id == "desecrate" then
		local materialName = spec.material and (type(spec.material) == "table" and spec.material.name or tostring(spec.material)) or "desecration material"
		return { { name = materialName, quantity = 1, quantityKnown = spec.material ~= nil } }
	elseif id == "emotion" then
		local wanted = spec.emotion or spec.emotionName or options.emotion or options.emotionName
		local name = "distilled emotion"
		if type(wanted) == "string" and wanted ~= "" then
			local lower = wanted:lower()
			for _, emotion in pairs(data.emotions or { }) do
				if tostring(emotion.name):lower() == lower then name = emotion.name break end
			end
		end
		return { { name = name, quantity = 1, quantityKnown = true } }
	end
	for _, currency in ipairs(CURRENCY_ACTIONS) do
		if currency.id == id then
			return { { name = currency.name, quantity = 1, quantityKnown = true } }
		end
	end
	for _, entry in ipairs(SPECIAL_MODELED_ACTIONS) do
		if entry.id == id then
			return { { name = entry.name, quantity = 1, quantityKnown = true } }
		end
	end
	for _, entry in ipairs(SPECIAL_UNSUPPORTED_ACTIONS) do
		if entry.id == id then
			return { { name = entry.name, quantity = 1, quantityKnown = true } }
		end
	end
	return { { name = spec.name or tostring(id or "action"), quantity = 1, quantityKnown = true } }
end

local function priceFor(prices, spec, materialName, ctx, allowSpecFallback)
	if spec.cost ~= nil then
		local defaultCurrency = normalizeCurrency(spec.currency or (ctx and ctx.defaultCurrency))
		local price = parsePriceValue(spec.cost, defaultCurrency, "action cost")
		price.sourceKey = "action.cost"
		return price
	end
	if type(prices) ~= "table" then
		return { known = false, currency = ctx and ctx.defaultCurrency, reason = "no prices supplied" }
	end
	local defaultCurrency = ctx and ctx.defaultCurrency or nil
	local keys
	if allowSpecFallback == false then
		keys = { materialName }
	else
		keys = { spec.id, materialName, spec.name }
	end
	for _, key in ipairs(keys) do
		if key and prices[key] ~= nil then
			local price = parsePriceValue(prices[key], defaultCurrency, "price for '" .. tostring(key) .. "'")
			price.sourceKey = tostring(key)
			return price
		end
	end
	return {
		known = false,
		currency = defaultCurrency,
		reason = ("no price for %s"):format(tostring(materialName or spec.id or "action")),
	}
end

stepCost = function(build, item, spec, options, ctxOrPrices)
	local ctx
	if type(ctxOrPrices) == "table" and ctxOrPrices.prices ~= nil or (type(ctxOrPrices) == "table" and ctxOrPrices.rates ~= nil) then
		ctx = ctxOrPrices
	else
		ctx = { prices = ctxOrPrices, defaultCurrency = nil, rates = { }, targetCurrency = nil }
	end
	local materials = materialsForAction(build, item, spec, options)
	local cost = newCostRecord()
	if spec.cost ~= nil then
		local price = priceFor(ctx.prices, spec, nil, ctx)
		local priceCost = costFromPrice(price)
		cost = mergeCostRecords(cost, priceCost)
		return cost, materials
	end
	local allowSpecFallback = not (spec.id == "anoint" or #materials > 1)
	for _, entry in ipairs(materials) do
		local quantity = entry.quantity
		if entry.quantityKnown == false or type(quantity) ~= "number" or quantity <= 0 then
			quantity = 1
		end
		local price = priceFor(ctx.prices, spec, entry.name, ctx, allowSpecFallback)
		if price.known ~= false and quantity ~= 1 then
			local scaled = copyTableShallow(price)
			scaled.amount = price.amount * quantity
			price = scaled
		end
		local priceCost = costFromPrice(price)
		cost = mergeCostRecords(cost, priceCost)
	end
	return cost, materials
end

local function affixMatchesTarget(affix, target)
	if target.modId and affix.modId ~= target.modId then
		return false
	end
	if target.affix and tostring(affix.affix or ""):lower() ~= tostring(target.affix):lower() then
		return false
	end
	if target.group and affix.group ~= target.group then
		return false
	end
	if target.side and affix.side ~= target.side then
		return false
	end
	if target.level and tonumber(affix.level) ~= tonumber(target.level) then
		return false
	end
	if target.tier and tonumber(affix.tier) ~= tonumber(target.tier) then
		return false
	end
	if target.minRoll then
		local ok = false
		for _, roll in ipairs(affix.rollRanges or { }) do
			if roll.roll and roll.roll >= tonumber(target.minRoll) then
				ok = true
				break
			end
		end
		if not ok then return false end
	end
	return true
end

local function matchesTarget(build, item, inspected, target, slotName, stat)
	if target == nil then
		return true
	end
	inspected = inspected or inspectItem(item)
	if type(target) == "string" then
		local want = target:lower()
		for _, affix in ipairs(inspected.item.affixes) do
			if affix.modId and affix.modId:lower() == want then return true end
			if affix.affix and affix.affix:lower() == want then return true end
			if affix.group and affix.group:lower() == want then return true end
			for _, match in ipairs(affix.matches or { }) do
				if match.modId and match.modId:lower() == want then return true end
			end
		end
		for _, rune in ipairs(inspected.item.runes or { }) do
			if rune and tostring(rune):lower() == want then return true end
		end
		if inspected.item.flags[want] == true then return true end
		return false
	end
	if type(target) ~= "table" then
		return false
	end
	if target.any then
		local anyMatched = false
		for _, sub in ipairs(target.any) do
			if matchesTarget(build, item, inspected, sub, slotName, stat) then
				anyMatched = true
				break
			end
		end
		if not anyMatched then
			return false
		end
	end
	if target.all then
		for _, sub in ipairs(target.all) do
			if not matchesTarget(build, item, inspected, sub, slotName, stat) then
				return false
			end
		end
	end
	if target.affixes then
		for _, sub in ipairs(target.affixes) do
			if not matchesTarget(build, item, inspected, sub, slotName, stat) then
				return false
			end
		end
	end
	if target.mods then
		for _, sub in ipairs(target.mods) do
			if not matchesTarget(build, item, inspected, sub, slotName, stat) then
				return false
			end
		end
	end
	if target.modId or target.affix or target.group or target.side or target.tier or target.minRoll then
		local found = false
		for _, affix in ipairs(inspected.item.affixes) do
			if affixMatchesTarget(affix, target) then
				found = true
				break
			end
		end
		if not found then
			return false
		end
	end
	if target.rune then
		local found = false
		for _, rune in ipairs(inspected.item.runes or { }) do
			if rune and (rune == target.rune or tostring(rune):lower() == tostring(target.rune):lower()) then
				found = true
				break
			end
		end
		if not found then return false end
	end
	if target.runes then
		for _, wanted in ipairs(target.runes) do
			local found = false
			for _, rune in ipairs(inspected.item.runes or { }) do
				if rune and rune == wanted then found = true; break end
			end
			if not found then return false end
		end
	end
	local wantedNotable = target.notable or target.notableName or target.allocates or target.enchant
	if wantedNotable == nil and target.nodeId ~= nil then
		local cache = loadAnointData()
		local node = cache and (cache.byId[tostring(target.nodeId)] or cache.byId[tostring(tonumber(target.nodeId))])
		if node then
			wantedNotable = node.name
		else
			return false
		end
	end
	if wantedNotable ~= nil then
		local wanted = tostring(wantedNotable):gsub("^Allocates%s+", ""):lower()
		local found = false
		for _, allocated in ipairs(inspected.item.allocatedNotables or { }) do
			if tostring(allocated):lower() == wanted then
				found = true
				break
			end
		end
		if not found and #(inspected.item.allocatedNotables or { }) == 0 then
			for _, line in ipairs(item.enchantModLines or { }) do
				local allocated = tostring(line.line or ""):match("^Allocates%s+(.+)$")
				if allocated and allocated:lower() == wanted then
					found = true
					break
				end
			end
		end
		if not found then return false end
	end
	if target.quality and (tonumber(inspected.item.quality) or 0) < tonumber(target.quality) then
		return false
	end
	if target.minQuality and (tonumber(inspected.item.quality) or 0) < tonumber(target.minQuality) then
		return false
	end
	if target.flags then
		for flag, value in pairs(target.flags) do
			if (inspected.item.flags[flag] and true or false) ~= (value and true or false) then
				return false
			end
		end
	end
	if target.occupied then
		for side, value in pairs(target.occupied) do
			if (inspected.item.occupied[side] or 0) < tonumber(value) then
				return false
			end
		end
	end
	if target.itemLevel and (tonumber(inspected.item.itemLevel) or 0) < tonumber(target.itemLevel) then
		return false
	end
	if target.stat then
		local statName = target.stat or stat
		local minimum = tonumber(target.minValue or target.min or target.value)
		if minimum then
			local value = buildStatFor(build, item, statName, slotName)
			if not value or value < minimum then
				return false
			end
		end
	end
	return true
end

local function weightedPercentile(entries, quantile)
	local total = 0
	for _, entry in ipairs(entries) do
		total = total + entry.prob
	end
	if total <= 0 then
		return nil
	end
	t_sort(entries, function(a, b)
		return a.cost < b.cost
	end)
	local target = quantile * total
	local cumulative = 0
	for _, entry in ipairs(entries) do
		cumulative = cumulative + entry.prob
		if cumulative >= target then
			return entry.cost
		end
	end
	return entries[#entries] and entries[#entries].cost or nil
end

local function buildEffectFor(build, request, originalItem, branchItems, slotName)
	local stat = request.stat
	if not stat or not build or not build.calcsTab then
		return nil
	end
	if type(build.calcsTab.GetMiscCalculator) ~= "function" then
		return { stat = stat, supported = false, reason = "PoB has no calculation of the build yet" }
	end
	local calcFunc = build.calcsTab:GetMiscCalculator()
	if type(calcFunc) ~= "function" then
		return { stat = stat, supported = false, reason = "PoB has no calculation of the build yet" }
	end
	slotName = slotName or request.slot or (build.itemsTab and build.itemsTab:GetComparisonSlotNameForItem(originalItem))
	local slot = slotName and build.itemsTab and build.itemsTab.slots[slotName]
	if not slot then
		return { stat = stat, supported = false, reason = "there is no item slot to compare this item in" }
	end
	local baseOutput = averagedOutput(build, nil) or build.calcsTab.mainOutput
	local baseValue = statValue(baseOutput, stat)
	local rows = { }
	local maxEvaluated = 5
	local evaluated = 0
	for index = 1, m_min(#branchItems, maxEvaluated) do
		if Work.Poll() then break end
		local itemObj = branchItems[index].item
		if itemObj then
			evaluated = evaluated + 1
			local output = averagedOutput(build, { repSlotName = slot.slotName, repItem = itemObj })
			if output then
				local value = statValue(output, stat)
				t_insert(rows, {
					probability = branchItems[index].prob,
					value = value,
					delta = value - baseValue,
				})
			end
		end
	end
	return {
		stat = stat,
		slot = slot.slotName,
		base = baseValue,
		outcomes = jsonArray(rows),
		method = "pob_calculator",
		hypothetical = true,
		evaluated = #rows,
		total = #branchItems,
		maxEvaluated = maxEvaluated,
		truncated = #branchItems > maxEvaluated and true or false,
		scenario = Combat.Scenario(build),
		note = "Outcomes are calculated in the item slot without changing the build, averaged over the shared combat profile and uptimes.",
	}
end

local PLAN_KEYS = {
	steps = true, action = true, id = true, kind = true, name = true, side = true,
	rune = true, runeName = true, socket = true, socketIndex = true, quality = true,
	targetQuality = true, material = true, cost = true, options = true, prices = true,
	target = true, successCondition = true, ["until"] = true, repeatUntil = true,
	repeatUntilSuccess = true, ["repeat"] = true, maxAttempts = true, maxBranches = true,
	rolls = true, samples = true, seed = true, maxOutcomes = true,
	salvage = true, resale = true,
	baseCost = true, resetCost = true, basePrice = true, resetPrice = true,
	baseItemCost = true, resetItemCost = true,
	costCurrency = true, budgetCurrency = true,
	currency = true, defaultCurrency = true, priceCurrency = true, rates = true,
	currencyRates = true, conversions = true, conversionRates = true, observedRates = true,
	baseCurrency = true, targetCurrency = true, source = true, attempt = true,
	retry = true, retries = true, essence = true, essenceName = true,
	node = true, nodeId = true, notable = true, notableId = true, notableName = true,
	allocates = true, nodeName = true, enchantSlot = true, anointSlot = true,
	salvagePrice = true, resalePrice = true, maxSpendStates = true,
}

local function validatePlanKeys(tbl, where)
	for key in pairs(tbl) do
		if type(key) == "string" and not PLAN_KEYS[key] then
			error(("unsupported %s key '%s'"):format(where or "plan", tostring(key)), 0)
		end
	end
end

local function positiveNumber(value)
	local number = tonumber(value)
	if number and isFiniteNumber(number) and number > 0 then
		return number
	end
	return nil
end

local function truthyFlag(value)
	if value == true then return true end
	if type(value) == "number" and value > 0 then return true end
	if type(value) == "string" and value ~= "" and value ~= "false" then return true end
	return false
end

local function planSteps(plan)
	if type(plan) == "table" and plan[1] ~= nil then
		local steps = { }
		for _, step in ipairs(plan) do
			if type(step) == "table" then
				validatePlanKeys(step, "plan step")
			end
			t_insert(steps, actionSpec(step))
		end
		local hasMeta = false
		for key in pairs(plan) do
			if type(key) == "string" then
				if not PLAN_KEYS[key] then
					error(("unsupported plan key '%s'"):format(tostring(key)), 0)
				end
				hasMeta = true
			end
		end
		return steps, hasMeta and plan or nil
	elseif type(plan) == "table" and type(plan.steps) == "table" then
		validatePlanKeys(plan, "plan")
		local steps = { }
		for _, step in ipairs(plan.steps) do
			if type(step) == "table" then
				validatePlanKeys(step, "plan step")
			end
			t_insert(steps, actionSpec(step))
		end
		return steps, plan
	elseif type(plan) == "table" and (plan.action or plan.id) then
		validatePlanKeys(plan, "plan")
		return { actionSpec(plan) }, plan
	elseif type(plan) == "table" then
		validatePlanKeys(plan, "plan")
		return { }, plan
	elseif type(plan) == "string" then
		return { actionSpec(plan) }, nil
	end
	return { }, nil
end

stepMaterialEntries = function(build, item, spec, options)
	return materialsForAction(build, item, spec, options)
end

local function addBranchMaterials(branch, entries)
	branch.materials = branch.materials or { }
	for _, entry in ipairs(entries or { }) do
		local existing = branch.materials[entry.name]
		if not existing then
			existing = { name = entry.name, quantity = 0, quantityKnown = true }
			branch.materials[entry.name] = existing
		end
		if entry.quantityKnown == false then
			existing.quantityKnown = false
			existing.quantity = nil
		elseif existing.quantityKnown ~= false then
			existing.quantity = existing.quantity + (entry.quantity or 1)
		end
	end
end

local function summarizeBranchMaterials(branches, totalProbability)
	local byName = { }
	local order = { }
	for _, branch in ipairs(branches or { }) do
		for name, entry in pairs(branch.materials or { }) do
			local row = byName[name]
			if not row then
				row = { name = name, expectedQuantity = 0, quantityKnown = true, probabilityMass = 0 }
				byName[name] = row
				t_insert(order, name)
			end
			local weight = branch.prob or 0
			row.probabilityMass = row.probabilityMass + weight
			if entry.quantityKnown == false or weight == 0 then
				row.quantityKnown = false
				row.expectedQuantity = nil
			elseif row.quantityKnown then
				row.expectedQuantity = row.expectedQuantity + weight * (entry.quantity or 0)
			end
		end
	end
	t_sort(order)
	local list = { }
	for _, name in ipairs(order) do
		local row = byName[name]
		if row.expectedQuantity and totalProbability and totalProbability > 0 then
			row.expectedQuantity = row.expectedQuantity / totalProbability
		end
		t_insert(list, row)
	end
	return jsonArray(list)
end

local function computeRepeatSpend(attemptOutcomes, maxAttempts, budgetAmount, overheadForAttempt, ctx, targetCurrency, maxSpendStates)
	local successOutcomes, failureOutcomes = { }, { }
	for _, entry in ipairs(attemptOutcomes) do
		if entry.success then
			t_insert(successOutcomes, entry)
		else
			t_insert(failureOutcomes, entry)
		end
	end
	local function outcomeCost(entry, attemptIndex)
		local costRecord = entry.costRecord
		local overhead = overheadForAttempt(attemptIndex)
		if overhead then
			costRecord = mergeCostRecords(costRecord, overhead)
		end
		local resolved = resolveCostRecord(costRecord, targetCurrency, ctx.rates)
		if not resolved.known then
			return nil, resolved
		end
		return resolved.amount, resolved
	end
	local function advance(states, attemptIndex, budgetOnly)
		local nextStates = { }
		local successMass, successSpend = 0, { }
		local terminalFailure = { }
		local outcomeEntries = { }
		for _, entry in ipairs(attemptOutcomes) do
			if Work.Poll() then break end
			local cost = outcomeCost(entry, attemptIndex)
			if cost then
				t_insert(outcomeEntries, { entry = entry, cost = cost })
			end
		end
		for key, state in pairs(states) do
			if Work.Poll() then break end
			for _, item in ipairs(outcomeEntries) do
				local total = state.cost + item.cost
				local mass = state.prob * item.entry.prob
				if budgetOnly and budgetAmount ~= nil and total > budgetAmount then
					-- nonnegative costs cannot return under budget later
				elseif item.entry.success then
					successMass = successMass + mass
					local k = tostring(total)
					local row = successSpend[k]
					if not row then
						row = { cost = total, prob = 0 }
						successSpend[k] = row
					end
					row.prob = row.prob + mass
				else
					local k = tostring(total)
					local row = nextStates[k]
					if not row then
						row = { cost = total, prob = 0 }
						nextStates[k] = row
					end
					row.prob = row.prob + mass
				end
			end
		end
		return nextStates, successMass, successSpend
	end
	local function mapFromList(list)
		local map = { }
		for _, entry in ipairs(list) do
			map[tostring(entry.cost)] = { cost = entry.cost, prob = entry.prob }
		end
		return map
	end
	local function mapMass(map)
		local total = 0
		for _, row in pairs(map) do total = total + row.prob end
		return total
	end
	-- Budget-limited success probability DP
	local withinBudgetProbability = nil
	local budgetIterations = 0
	local budgetTruncated = false
	if budgetAmount ~= nil then
		local states = { ["0"] = { cost = 0, prob = 1 } }
		local successTotal = 0
		local limit = maxAttempts or 10000
		for attempt = 1, limit do
			if Work.Poll() then break end
			budgetIterations = attempt
			if mapMass(states) <= 1e-12 then
				break
			end
			local nextStates, successMass = advance(states, attempt, true)
			successTotal = successTotal + successMass
			states = nextStates
			if maxAttempts and attempt >= maxAttempts then
				break
			end
			if not maxAttempts and attempt >= 10000 then
				budgetTruncated = true
				break
			end
		end
		withinBudgetProbability = successTotal
		if budgetTruncated then
			withinBudgetProbability = nil
		end
	end
	-- Spend-until-success-or-stop DP (unconditional on budget)
	local maxStates = maxSpendStates or 5000
	local states = { ["0"] = { cost = 0, prob = 1 } }
	local successSpendMap = { }
	local terminalFailureMap = { }
	local iterations = 0
	local truncated = false
	local remainingFailureMass = 0
	local limit = maxAttempts or 10000
	for attempt = 1, limit do
		if Work.Poll() then break end
		iterations = attempt
		if mapMass(states) <= 1e-12 then
			break
		end
		local nextStates, successMass, successSpend = advance(states, attempt, false)
		for k, row in pairs(successSpend) do
			local existing = successSpendMap[k]
			if not existing then
				existing = { cost = row.cost, prob = 0 }
				successSpendMap[k] = existing
			end
			existing.prob = existing.prob + row.prob
		end
		local count = 0
		for _ in pairs(nextStates) do count = count + 1 end
		if count > maxStates then
			truncated = true
			remainingFailureMass = mapMass(nextStates)
			-- keep the most probable states up to the limit and account omitted mass
			local list = { }
			for _, row in pairs(nextStates) do t_insert(list, row) end
			t_sort(list, function(a, b) return a.prob > b.prob end)
			local kept = { }
			local keptMass = 0
			for index = 1, m_min(#list, maxStates) do
				kept[tostring(list[index].cost)] = list[index]
				keptMass = keptMass + list[index].prob
			end
			remainingFailureMass = remainingFailureMass - keptMass
			nextStates = kept
		end
		if maxAttempts and attempt >= maxAttempts then
			for _, row in pairs(nextStates) do
				terminalFailureMap[tostring(row.cost)] = row
			end
			break
		end
		states = nextStates
		if truncated then
			break
		end
		if not maxAttempts and attempt >= 10000 then
			truncated = true
			remainingFailureMass = mapMass(states)
			break
		end
	end
	if not maxAttempts and not truncated then
		-- after loop, states is empty or negligible; remaining mass is failure tail
		remainingFailureMass = mapMass(states)
	end
	local spendEntries = { }
	local expectedSpend = 0
	local totalMass = 0
	for _, row in pairs(successSpendMap) do
		t_insert(spendEntries, { cost = row.cost, prob = row.prob })
		expectedSpend = expectedSpend + row.cost * row.prob
		totalMass = totalMass + row.prob
	end
	for _, row in pairs(terminalFailureMap) do
		t_insert(spendEntries, { cost = row.cost, prob = row.prob })
		expectedSpend = expectedSpend + row.cost * row.prob
		totalMass = totalMass + row.prob
	end
	local percentiles, median
	if totalMass > 0 then
		local function copyEntries()
			local copy = { }
			for _, entry in ipairs(spendEntries) do t_insert(copy, entry) end
			return copy
		end
		median = weightedPercentile(copyEntries(), 0.5)
		percentiles = {
			p50 = weightedPercentile(copyEntries(), 0.50),
			p75 = weightedPercentile(copyEntries(), 0.75),
			p90 = weightedPercentile(copyEntries(), 0.90),
			p95 = weightedPercentile(copyEntries(), 0.95),
			p99 = weightedPercentile(copyEntries(), 0.99),
		}
	else
		expectedSpend = nil
	end
	return {
		withinBudgetProbability = withinBudgetProbability,
		budgetIterations = budgetIterations,
		budgetTruncated = budgetTruncated,
		expectedSpend = expectedSpend,
		medianSpend = median,
		percentiles = percentiles,
		spendDistribution = {
			method = truncated and "truncated_dp" or "exact_dp",
			iterations = iterations,
			maxAttempts = maxAttempts,
			successProbabilityMass = mapMass(successSpendMap),
			terminalFailureProbabilityMass = mapMass(terminalFailureMap),
			remainingFailureProbabilityMass = remainingFailureMass,
			truncated = truncated and true or false,
			conditionalOn = "total_spend_until_success_or_attempt_limit",
			note = truncated and "Spend states exceeded maxSpendStates or attempt cap; tail probability is reported separately and percentiles are conditional on processed outcomes."
				or "Exact dynamic-programming spend distribution for independent attempts.",
		},
	}
end

function Crafting.Plan(build, request)
	request = type(request) == "table" and request or { }
	local item, why = itemFromRequest(build, request)
	if not item then
		error(why or "no item to plan on", 0)
	end
	local planObj = request.plan
	if planObj == nil then
		planObj = request.steps or request.action
	end
	local steps, planMeta = planSteps(planObj)
	if #steps == 0 then
		error("plan needs at least one action", 0)
	end
	local options = copyTableShallow(type(request.options) == "table" and request.options or { })
	for _, key in ipairs({ "rune", "runeName", "socket", "socketIndex", "side", "quality", "targetQuality", "rolls", "samples", "seed", "maxOutcomes", "essence", "essenceName", "node", "nodeId", "notable", "notableId", "notableName", "enchantSlot", "anointSlot" }) do
		if request[key] ~= nil and options[key] == nil then
			options[key] = request[key]
		end
	end
	if type(planObj) == "table" and type(planObj.options) == "table" then
		for key, value in pairs(planObj.options) do
			if options[key] == nil then options[key] = value end
		end
	end
	local prices = request.prices or (planMeta and planMeta.prices)
	local ctx = costContext(request, planMeta)
	local target = request.target
	if target == nil and planMeta then
		local candidate = planMeta.target or planMeta.successCondition
		if candidate == nil then
			local untilValue = planMeta["until"]
			if untilValue ~= nil and untilValue ~= false and untilValue ~= true then candidate = untilValue end
		end
		if candidate == nil then
			local repeatUntil = planMeta.repeatUntil
			if repeatUntil ~= nil and repeatUntil ~= false and repeatUntil ~= true then candidate = repeatUntil end
		end
		target = candidate
	end
	if type(target) == "boolean" then target = nil end
	local repeatMode = false
	if planMeta then
		local repeatUntil = planMeta.repeatUntil
		local untilValue = planMeta["until"]
		if planMeta.repeatUntilSuccess == true then repeatMode = true end
		if repeatUntil ~= nil and repeatUntil ~= false and repeatUntil ~= true then repeatMode = true end
		if untilValue ~= nil and untilValue ~= false and untilValue ~= true then repeatMode = true end
		if truthyFlag(planMeta["repeat"]) then repeatMode = true end
		if positiveNumber(planMeta.maxAttempts) then repeatMode = true end
		if positiveNumber(planMeta.retries) or positiveNumber(planMeta.retry) then repeatMode = true end
	end
	if truthyFlag(request["repeat"]) then repeatMode = true end
	if positiveNumber(request.maxAttempts) or positiveNumber(request.runs) or positiveNumber(request.retries) then repeatMode = true end
	local maxAttempts = positiveNumber(request.maxAttempts)
		or positiveNumber(planMeta and planMeta.maxAttempts)
		or positiveNumber(request.runs)
		or positiveNumber(planMeta and planMeta.retries)
		or positiveNumber(planMeta and planMeta.retry)
		or (planMeta and type(planMeta["repeat"]) == "number" and positiveNumber(planMeta["repeat"]) or nil)
	local budget = parseBudget(request.budget, ctx.budgetDefault)
	local maxBranches = tonumber(request.maxBranches) or tonumber(planMeta and planMeta.maxBranches) or 200
	local maxSpendStates = tonumber(request.maxSpendStates) or tonumber(planMeta and planMeta.maxSpendStates) or 5000
	local slotName = request.slot or (build.itemsTab and build.itemsTab:GetComparisonSlotNameForItem(item))
	local assumptions = { }
	local unverifiedAssumptions = { }
	local warnings = { }
	local lossRisks = { }
	local unsupportedReasons = { }
	local method = "deterministic"
	local truncated = false
	local function addAssumption(text)
		for _, existing in ipairs(assumptions) do
			if existing == text then return end
		end
		t_insert(assumptions, text)
	end
	local function addUnverified(text)
		for _, existing in ipairs(unverifiedAssumptions) do
			if existing == text then return end
		end
		t_insert(unverifiedAssumptions, text)
	end
	local function addUnsupportedReason(reason)
		for _, existing in ipairs(unsupportedReasons) do
			if existing == reason then return end
		end
		t_insert(unsupportedReasons, reason)
	end
	if type(prices) ~= "table" then
		t_insert(warnings, "no prices supplied; costs are unknown")
	else
		addAssumption("Costs use the prices supplied in the request; missing prices leave cost unknown.")
	end
	local hasSampling = false
	local samplingSamples = 0
	local truncatedProbabilityMass = 0
	local truncatedUnknown = false
	local supportedBranchCount = 0
	local usedDeterministic = false
	local usedModel = false
	local usedSampling = false
	local usedHypothetical = false
	local usedEssence = false
	local maxStandardError = 0

	local function inspectedFor(branch)
		return branch.inspected or inspectItem(branch.item)
	end
	local function copyBranch(branch)
		local copy = {
			item = branch.item,
			prob = branch.prob,
			cost = branch.cost and mergeCostRecords(newCostRecord(), branch.cost) or newCostRecord(),
			path = { },
			materials = { },
			unsupported = branch.unsupported,
			inspected = branch.inspected,
		}
		for _, entry in ipairs(branch.path or { }) do
			t_insert(copy.path, copyTableShallow(entry))
		end
		for name, entry in pairs(branch.materials or { }) do
			copy.materials[name] = copyTableShallow(entry)
		end
		return copy
	end
	local function trimBranches(branchList)
		if #branchList <= maxBranches then return branchList end
		t_sort(branchList, function(a, b)
			if a.prob ~= b.prob then return a.prob > b.prob end
			return tostring(a.path[#a.path] and a.path[#a.path].id or "") < tostring(b.path[#b.path] and b.path[#b.path].id or "")
		end)
		local droppedMass = 0
		for index = #branchList, maxBranches + 1, -1 do
			droppedMass = droppedMass + (branchList[index].prob or 0)
			branchList[index] = nil
		end
		truncated = true
		truncatedProbabilityMass = truncatedProbabilityMass + droppedMass
		t_insert(warnings, "plan outcome states exceeded the limit and were truncated")
		return branchList
	end
	local function executeActionStep(branch, spec)
		local nextBranches = { }
		if branch.unsupported then
			t_insert(nextBranches, branch)
			return nextBranches
		end
		local costRecord, materials = stepCost(build, branch.item, spec, options, ctx)
		local stepMaxOutcomes = options.maxOutcomes ~= nil and options.maxOutcomes or "all"
		local sim = simulateItem(build, branch.item, spec, options, stepMaxOutcomes)
		if sim.unsupported and #sim.unsupported > 0 then
			for _, reason in ipairs(sim.unsupported) do
				addUnsupportedReason(reason)
			end
			local failed = copyBranch(branch)
			failed.unsupported = true
			failed.cost = mergeCostRecords(failed.cost or newCostRecord(), costRecord)
			t_insert(failed.path, { id = spec.id, unsupported = true })
			t_insert(nextBranches, failed)
			return nextBranches
		end
		supportedBranchCount = supportedBranchCount + 1
		if sim.method == "sampling" then
			hasSampling = true
			usedSampling = true
			samplingSamples = m_max(samplingSamples, tonumber(sim.samples) or 0)
			method = "sampling"
		elseif sim.method == "hypothetical_experiment" then
			usedHypothetical = true
			if spec.id == "essence" or spec.id == "apply_essence" then usedEssence = true end
			if method == "deterministic" then method = "hypothetical_experiment" end
		elseif not sim.deterministic then
			usedModel = true
			if method == "deterministic" then method = "enumeration" end
		else
			usedDeterministic = true
		end
		if sim.assumptions then
			for _, assumption in ipairs(sim.assumptions) do
				addAssumption(assumption)
			end
		end
		if sim.limits then
			for _, limit in ipairs(sim.limits) do
				addUnverified(limit)
			end
		end
		if sim.unverifiedAssumptions then
			for _, assumption in ipairs(sim.unverifiedAssumptions) do
				addUnverified(assumption)
			end
		end
		if sim.truncated then
			truncated = true
			local remaining = tonumber(sim.remainingProbability)
			if remaining then
				truncatedProbabilityMass = truncatedProbabilityMass + branch.prob * remaining
			else
				truncatedUnknown = true
			end
			t_insert(warnings, "some outcome branches were truncated; missing probability mass is reported separately")
		end
		local mergedCost = mergeCostRecords(branch.cost or newCostRecord(), costRecord)
		local materialEntries = stepMaterialEntries(build, branch.item, spec, options)
		for _, outcome in ipairs(sim.outcomes) do
			if Work.Poll() then break end
			local newBranch = copyBranch(branch)
			newBranch.item = outcome._item
			newBranch.inspected = nil
			newBranch.prob = branch.prob * (outcome.probability or 1)
			newBranch.cost = mergeCostRecords(newCostRecord(), mergedCost)
			addBranchMaterials(newBranch, materialEntries)
			t_insert(newBranch.path, {
				id = spec.id,
				modId = outcome.modId,
				side = outcome.side,
				group = outcome.group,
				affix = outcome.affix,
				rune = outcome.rune or spec.rune,
				socket = outcome.socket or spec.socket,
				quality = outcome.item and outcome.item.quality,
				probability = outcome.probability,
				probabilityStandardError = outcome.probabilityStandardError,
				sampleCount = outcome.sampleCount,
			})
			if outcome.probabilityStandardError and outcome.probabilityStandardError > maxStandardError then
				maxStandardError = outcome.probabilityStandardError
			end
			t_insert(nextBranches, newBranch)
		end
		if #nextBranches == 0 then
			t_insert(nextBranches, branch)
		end
		return nextBranches
	end
	local branches = { {
		item = item, prob = 1, cost = newCostRecord(), path = { },
		materials = { }, unsupported = false,
	} }
	for _, rawSpec in ipairs(steps) do
		if Work.Poll() then break end
		local spec = actionSpec(rawSpec)
		local nextBranches = { }
		for _, branch in ipairs(branches) do
			if Work.Poll() then break end
			if branch.unsupported then
				t_insert(nextBranches, branch)
			else
				for _, outcome in ipairs(executeActionStep(branch, spec)) do
					t_insert(nextBranches, outcome)
				end
			end
		end
		branches = trimBranches(nextBranches)
	end

	local targetCurrencyForResolve = budget and budget.currency or ctx.targetCurrency
	local outcomes = { }
	local partialOutcomes = { }
	local successProbability = nil
	local allCostKnown = true
	local costMass = 0
	local expectedCostUnconditional = 0
	local costEntries = { }
	local successBranches = { }
	local totalProbability = 0
	local conversionProvenance = { }
	local seenConversions = { }
	local branchResolved = { }
	local function recordConversions(list)
		for _, entry in ipairs(list or { }) do
			addUniqueEntry(conversionProvenance, seenConversions, copyTableShallow(entry),
				table.concat({ tostring(entry.from), tostring(entry.to), tostring(entry.rate), tostring(entry.source), tostring(entry.observedAt), tostring(entry.depth) }, "|"))
		end
	end
	for _, branch in ipairs(branches) do
		if Work.Poll() then break end
		local inspected = inspectedFor(branch)
		local resolved = resolveCostWithFallback(branch.cost or newCostRecord(), targetCurrencyForResolve, ctx.rates)
		branch.costResolved = resolved
		recordConversions(resolved.conversions)
		local success = (not branch.unsupported) and target ~= nil and matchesTarget(build, branch.item, inspected, target, slotName, request.stat) or false
		if branch.unsupported then
			allCostKnown = false
		else
			totalProbability = totalProbability + branch.prob
			if resolved.known then
				costMass = costMass + branch.prob
				expectedCostUnconditional = expectedCostUnconditional + branch.prob * (resolved.amount or 0)
				t_insert(costEntries, { cost = resolved.amount or 0, prob = branch.prob })
			else
				allCostKnown = false
			end
			if target ~= nil then
				if success then
					successProbability = (successProbability or 0) + branch.prob
					t_insert(successBranches, branch)
				end
			else
				t_insert(successBranches, branch)
			end
		end
		local materialsList = { }
		for _, entry in pairs(branch.materials or { }) do t_insert(materialsList, copyTableShallow(entry)) end
		t_sort(materialsList, function(a, b) return tostring(a.name) < tostring(b.name) end)
		local outcome = {
			probability = branch.prob,
			cost = resolved.known and resolved.amount or nil,
			costKnown = resolved.known and true or false,
			currency = resolved.currency,
			costByCurrency = resolved.byCurrency,
			costUnknownReasons = jsonArray(resolved.unknownReasons),
			conversions = jsonArray(resolved.conversions),
			success = success,
			path = jsonArray(branch.path),
			item = inspected.item,
			properties = {
				raw = branch.item:BuildRaw(),
				quality = tonumber(branch.item.quality) or 0,
				occupied = inspected.item.occupied,
				capacity = inspected.item.capacity,
				flags = inspected.item.flags,
			},
			materials = jsonArray(materialsList),
			unsupported = branch.unsupported or nil,
		}
		if branch.unsupported then
			t_insert(partialOutcomes, outcome)
		elseif target == nil then
			t_insert(outcomes, outcome)
		elseif success then
			t_insert(outcomes, outcome)
		else
			t_insert(partialOutcomes, outcome)
		end
	end
	local planUnsupported = #unsupportedReasons > 0
	local targetProbabilityUnknown = false
	if target ~= nil and not planUnsupported then
		if (successProbability or 0) == 0 and (truncatedProbabilityMass > 0 or truncatedUnknown) then
			targetProbabilityUnknown = true
			successProbability = nil
			t_insert(warnings, "target probability is unknown because outcomes were truncated; not reporting zero")
			t_insert(lossRisks, "the target was not observed among kept outcomes, but truncated outcomes may still reach it")
		elseif successProbability and successProbability > 0 and (truncatedProbabilityMass > 0 or truncatedUnknown) then
			t_insert(warnings, ("successProbability is a lower bound; truncated outcomes account for about %.4f probability mass"):format(truncatedProbabilityMass))
		end
		if successProbability == nil and not targetProbabilityUnknown then
			successProbability = 0
		end
	end
	if truncated and totalProbability > 0 and totalProbability < 1 then
		t_insert(warnings, ("kept outcomes cover %.4f of total probability; probabilities are not renormalized"):format(totalProbability))
	end
	if planUnsupported then
		allCostKnown = false
	end
	local percentiles = nil
	local medianCost = nil
	local expectedCost = nil
	if allCostKnown and costMass > 0 then
		local sortedEntries = { }
		for _, entry in ipairs(costEntries) do t_insert(sortedEntries, entry) end
		medianCost = weightedPercentile(sortedEntries, 0.5)
		local copyEntries = function()
			local copy = { }
			for _, entry in ipairs(costEntries) do t_insert(copy, entry) end
			return copy
		end
		percentiles = {
			p50 = weightedPercentile(copyEntries(), 0.5),
			p75 = weightedPercentile(copyEntries(), 0.75),
			p90 = weightedPercentile(copyEntries(), 0.90),
			p95 = weightedPercentile(copyEntries(), 0.95),
			p99 = weightedPercentile(copyEntries(), 0.99),
		}
		expectedCost = costMass > 0 and (expectedCostUnconditional / costMass) or nil
	end
	local probabilityBounds = nil
	if target ~= nil and not planUnsupported then
		local lower = successProbability or 0
		local upper = nil
		if not truncatedUnknown and not targetProbabilityUnknown then
			upper = m_min(1, lower + truncatedProbabilityMass)
		end
		probabilityBounds = {
			lower = lower,
			upper = upper,
			denominator = "one_attempt_all_outcomes",
			conditional = false,
			truncated = (truncated or truncatedUnknown) and true or false,
		}
	end
	local attemptsInfo = nil
	local eventualTargetProbability = nil
	local successWithinBudgetProbability = nil
	local spendDistribution = nil
	if repeatMode then
		if planUnsupported then
			successProbability = nil
			expectedCost = nil
			medianCost = nil
			percentiles = nil
			t_insert(warnings, "repeat statistics are unavailable because the plan contains unsupported operations")
			attemptsInfo = { unknown = true, reason = "unsupported operations" }
		elseif targetProbabilityUnknown then
			successProbability = nil
			expectedCost = nil
			medianCost = nil
			percentiles = nil
			t_insert(warnings, "repeat statistics are unavailable because target probability is unknown due to truncated outcomes")
			attemptsInfo = { unknown = true, reason = "truncated outcomes" }
		else
			local perAttemptSuccess = target ~= nil and (successProbability or 0) or 0
			local p = perAttemptSuccess
			if maxAttempts and p < 1 then
				eventualTargetProbability = 1 - (1 - p) ^ maxAttempts
			elseif p <= 0 then
				eventualTargetProbability = 0
			else
				eventualTargetProbability = 1
			end
			if p <= 0 then
				eventualTargetProbability = 0
				if budget ~= nil then
					successWithinBudgetProbability = allCostKnown and 0 or nil
					successProbability = successWithinBudgetProbability
				else
					successProbability = 0
				end
				expectedCost = nil
				medianCost = nil
				percentiles = nil
				t_insert(lossRisks, "the target is not reached by one attempt of this plan")
				attemptsInfo = {
					successPerAttempt = 0,
					costKnown = allCostKnown and true or false,
					maxAttempts = maxAttempts,
					budget = budget and budget.amount or nil,
					budgetCurrency = budget and budget.currency or nil,
					budgetLimited = budget ~= nil,
					eventualTargetProbability = 0,
					successWithinBudgetProbability = successWithinBudgetProbability,
					successWithinBudget = successWithinBudgetProbability,
					baseCost = (request.baseCost or request.basePrice or request.baseItemCost or (planMeta and (planMeta.baseCost or planMeta.basePrice or planMeta.baseItemCost))) ~= nil,
					resetCost = (request.resetCost or request.resetPrice or request.resetItemCost or (planMeta and (planMeta.resetCost or planMeta.resetPrice or planMeta.resetItemCost))) ~= nil,
				}
				addAssumption("Repeated attempts are modeled as independent restarts from the original item; base/reset costs are applied only when supplied.")
			end
			if p > 0 then
			local attemptOutcomes = { }
			local attemptProbabilityTotal = 0
			for _, branch in ipairs(branches) do
				if Work.Poll() then break end
				if not branch.unsupported then
					local inspected = inspectedFor(branch)
					local success = target ~= nil and matchesTarget(build, branch.item, inspected, target, slotName, request.stat) or false
					t_insert(attemptOutcomes, {
						prob = branch.prob,
						success = success,
						costRecord = branch.cost or newCostRecord(),
						resolved = branch.costResolved,
					})
					attemptProbabilityTotal = attemptProbabilityTotal + branch.prob
				end
			end
			if attemptProbabilityTotal > 0 and math.abs(attemptProbabilityTotal - 1) > 1e-9 then
				for _, entry in ipairs(attemptOutcomes) do
					entry.prob = entry.prob / attemptProbabilityTotal
				end
				perAttemptSuccess = 0
				for _, entry in ipairs(attemptOutcomes) do
					if entry.success then perAttemptSuccess = perAttemptSuccess + entry.prob end
				end
				p = perAttemptSuccess
				if maxAttempts and p < 1 then
					eventualTargetProbability = 1 - (1 - p) ^ maxAttempts
				elseif p <= 0 then
					eventualTargetProbability = 0
				else
					eventualTargetProbability = 1
				end
			end
			local overheadBase, overheadReset = nil, nil
			local baseCostSpec = request.baseCost or request.basePrice or request.baseItemCost
				or (planMeta and (planMeta.baseCost or planMeta.basePrice or planMeta.baseItemCost))
			local resetCostSpec = request.resetCost or request.resetPrice or request.resetItemCost
				or (planMeta and (planMeta.resetCost or planMeta.resetPrice or planMeta.resetItemCost))
			if baseCostSpec ~= nil then
				local price = parsePriceValue(baseCostSpec, normalizeCurrency(request.baseCostCurrency or ctx.defaultCurrency), "baseCost")
				if price.known then
					overheadBase = costFromPrice(price)
				else
					overheadBase = newCostRecord()
					overheadBase.known = false
					t_insert(overheadBase.unknownReasons, price.reason or "baseCost unknown")
				end
			end
			if resetCostSpec ~= nil then
				local price = parsePriceValue(resetCostSpec, normalizeCurrency(request.resetCostCurrency or ctx.defaultCurrency), "resetCost")
				if price.known then
					overheadReset = costFromPrice(price)
				else
					overheadReset = newCostRecord()
					overheadReset.known = false
					t_insert(overheadReset.unknownReasons, price.reason or "resetCost unknown")
				end
			end
			local function overheadForAttempt(attemptIndex)
				local overhead = nil
				if overheadBase then
					overhead = mergeCostRecords(newCostRecord(), overheadBase)
				end
				if overheadReset and attemptIndex and attemptIndex > 1 then
					if overhead then
						overhead = mergeCostRecords(overhead, overheadReset)
					else
						overhead = mergeCostRecords(newCostRecord(), overheadReset)
					end
				end
				return overhead
			end
			local overheadKnown = true
			if overheadBase and not overheadBase.known then overheadKnown = false end
			if overheadReset and not overheadReset.known then overheadKnown = false end
			local repeatCostKnown = allCostKnown and overheadKnown
			if repeatCostKnown then
				local spend = computeRepeatSpend(attemptOutcomes, maxAttempts, budget and budget.amount or nil, overheadForAttempt, ctx, targetCurrencyForResolve, maxSpendStates)
				spendDistribution = spend.spendDistribution
				expectedCost = spend.expectedSpend
				medianCost = spend.medianSpend
				percentiles = spend.percentiles
				if budget ~= nil then
					if spend.withinBudgetProbability ~= nil then
						successWithinBudgetProbability = spend.withinBudgetProbability
						successProbability = successWithinBudgetProbability
					else
						successWithinBudgetProbability = nil
						successProbability = nil
						t_insert(warnings, "success within budget is unknown because the spend distribution was truncated or the budget is not comparable")
					end
				else
					successProbability = eventualTargetProbability
				end
				attemptsInfo = {
					successPerAttempt = p,
					costKnown = true,
					maxAttempts = maxAttempts,
					budget = budget and budget.amount or nil,
					budgetCurrency = budget and budget.currency or nil,
					budgetLimited = budget ~= nil,
					eventualTargetProbability = eventualTargetProbability,
					successWithinBudgetProbability = successWithinBudgetProbability,
					successWithinBudget = successWithinBudgetProbability,
					baseCost = baseCostSpec ~= nil,
					resetCost = resetCostSpec ~= nil,
					spendDistribution = spendDistribution,
				}
				if budget ~= nil and successWithinBudgetProbability ~= nil then
					t_insert(lossRisks, ("about %.1f%% chance of not reaching the target within the %s budget"):format((1 - successWithinBudgetProbability) * 100, tostring(budget.amount)))
				end
				if maxAttempts and eventualTargetProbability < 1 then
					t_insert(lossRisks, ("about %.1f%% chance of reaching the %d-attempt limit without reaching the target"):format((1 - eventualTargetProbability) * 100, maxAttempts))
				elseif not maxAttempts then
					t_insert(lossRisks, "each failed attempt consumes materials and the base item unless baseCost/resetCost prices are supplied; progress is not kept")
				end
			else
				expectedCost = nil
				medianCost = nil
				percentiles = nil
				if budget ~= nil then
					successWithinBudgetProbability = nil
					successProbability = nil
					t_insert(warnings, "cost is unknown, so success within budget is unknown; eventualTargetProbability is reported separately")
				else
					successProbability = eventualTargetProbability
				end
				t_insert(warnings, "cost is unknown, so expected and percentile spend cannot be computed")
				attemptsInfo = {
					successPerAttempt = p,
					costKnown = false,
					maxAttempts = maxAttempts,
					budget = budget and budget.amount or nil,
					budgetCurrency = budget and budget.currency or nil,
					budgetLimited = budget ~= nil,
					eventualTargetProbability = eventualTargetProbability,
					successWithinBudgetProbability = nil,
					successWithinBudget = nil,
					budgetUnknownReason = "cost is unknown",
					baseCost = baseCostSpec ~= nil,
					resetCost = resetCostSpec ~= nil,
				}
			end
			if method == "deterministic" then
				method = p >= 1 and "deterministic" or "enumeration"
			end
			addAssumption("Repeated attempts are modeled as independent restarts from the original item; base/reset costs are applied only when supplied.")
			end
		end
	end
	if #unsupportedReasons > 0 then
		method = "unsupported"
	elseif hasSampling and supportedBranchCount > 0 then
		method = "sampling"
		t_insert(warnings, "success and cost probabilities are empirical estimates from sampling; rule and sampling uncertainty are not merged")
	elseif usedHypothetical and method ~= "sampling" then
		method = "hypothetical_experiment"
	end
	if #unsupportedReasons > 0 then
		t_insert(lossRisks, "the plan contains unsupported operations and cannot be evaluated completely")
	end
	if target ~= nil and not repeatMode and not targetProbabilityUnknown and successProbability ~= nil and successProbability < 1 then
		t_insert(lossRisks, ("about %.1f%% of one attempt's outcomes do not meet the target"):format((1 - successProbability) * 100))
		if #partialOutcomes > 0 then
			t_insert(lossRisks, "failed outcomes may consume the base item, open affix slots or materials")
		end
	end
	local branchItemsForEffect = { }
	for _, branch in ipairs(successBranches) do
		if Work.Poll() then break end
		t_insert(branchItemsForEffect, branch)
	end
	local probabilityBasis
	if #unsupportedReasons > 0 then
		probabilityBasis = "unsupported"
	elseif usedHypothetical then
		probabilityBasis = "unverified_experiment"
	elseif (usedSampling and (usedModel or usedDeterministic)) or (usedModel and usedDeterministic) then
		probabilityBasis = "mixed"
	elseif usedSampling then
		probabilityBasis = "empirical_sampling"
	elseif usedModel then
		probabilityBasis = "spawn_weight_model"
	else
		probabilityBasis = "deterministic"
	end
	local modelProbabilitiesKnown = (usedModel or usedSampling or usedHypothetical) and true or false
	local probabilitiesKnown = (not usedModel and not usedSampling and not usedHypothetical and #unsupportedReasons == 0 and not targetProbabilityUnknown) and true or false
	if usedModel or usedSampling then
		addAssumption("Plan successProbability and expected cost are modeled estimates from PoB affix spawn weights and/or finite sampling, not verified game currency odds or drop rates.")
		addUnverified("PoB spawn weights are model inputs, not proof of in-game odds.")
		if usedModel then
			t_insert(warnings, "plan probabilities are modeled from PoB spawn weights, not verified game currency odds; probabilitiesKnown is false")
		end
	end
	if usedHypothetical then
		addUnverified("Hypothetical experiment rules (such as essence rarity/replacement/consumption rules) are not verified from repo data.")
		t_insert(warnings, "plan includes hypothetical experiments whose game rules are unverified")
	end
	local withinBudget = nil
	local budgetComparable = nil
	local budgetUnknownReason = nil
	if budget ~= nil and not planUnsupported then
		local anyOver = false
		local anyUnknown = false
		local firstUnknown = nil
		for _, branch in ipairs(branches) do
			local resolved = branch.costResolved
			if branch.unsupported or not resolved then
				anyUnknown = true
				firstUnknown = firstUnknown or "cost is unknown"
			else
				local within, comparable, reason, conversions = compareCostRecordToBudget(branch.cost or newCostRecord(), resolved, budget, ctx.rates)
				recordConversions(conversions)
				if not comparable then
					anyUnknown = true
					firstUnknown = firstUnknown or reason
				elseif within == false then
					anyOver = true
				end
			end
		end
		if anyOver then
			withinBudget = false
			budgetComparable = true
		elseif not anyUnknown then
			withinBudget = true
			budgetComparable = true
		else
			withinBudget = nil
			budgetComparable = false
			budgetUnknownReason = firstUnknown
		end
	end
	local planOutcomeProbabilityKind = method == "unsupported" and "unsupported"
		or probabilityBasis == "empirical_sampling" and "empirical_sampling"
		or probabilityBasis == "mixed" and "mixed"
		or probabilityBasis == "unverified_experiment" and "unverified_experiment"
		or probabilityBasis == "spawn_weight_model" and "spawn_weight_model"
		or "deterministic"
	for _, outcome in ipairs(outcomes) do
		outcome.probabilityKnown = probabilitiesKnown
		outcome.probabilityKind = planOutcomeProbabilityKind
	end
	for _, outcome in ipairs(partialOutcomes) do
		outcome.probabilityKnown = probabilitiesKnown
		outcome.probabilityKind = planOutcomeProbabilityKind
	end
	local scenario = Combat.Scenario(build)
	local buildEffect = buildEffectFor(build, request, item, branchItemsForEffect, slotName)
	local publicSteps = { }
	for _, spec in ipairs(steps) do
		local public = copyTableShallow(spec)
		t_insert(publicSteps, public)
	end
	local resaleSpec = request.resale or request.salvage or (planMeta and (planMeta.resale or planMeta.salvage))
	local resaleEstimates = nil
	if resaleSpec ~= nil then
		local price = parsePriceValue(resaleSpec, ctx.defaultCurrency, "resale/salvage")
		local resolvedResale = resolveCostRecord(costFromPrice(price), targetCurrencyForResolve, ctx.rates)
		resaleEstimates = {
			provided = true,
			value = resolvedResale.known and resolvedResale.amount or nil,
			currency = resolvedResale.currency,
			known = resolvedResale.known and true or false,
			unknownReasons = jsonArray(resolvedResale.unknownReasons),
			conversions = jsonArray(resolvedResale.conversions),
			note = "Resale/salvage estimate is reported separately and is not subtracted from material costs.",
		}
		recordConversions(resolvedResale.conversions)
	end
	local initialInspected = inspectItem(item)
	local _, initialUnsupported = discoverActions(build, item, initialInspected, false)
	local costCurrency = nil
	local planCostByCurrency = { }
	for _, branch in ipairs(branches) do
		if branch.costResolved and branch.costResolved.currency then
			costCurrency = branch.costResolved.currency
		end
		if not branch.unsupported and branch.costResolved and branch.costResolved.known then
			for currency, amount in pairs(branch.costResolved.byCurrency or { }) do
				planCostByCurrency[currency] = (planCostByCurrency[currency] or 0) + (branch.prob or 0) * amount
			end
		end
	end
	if totalProbability > 0 then
		for currency, amount in pairs(planCostByCurrency) do
			planCostByCurrency[currency] = amount / totalProbability
		end
	end
	local result = {
		plan = {
			steps = jsonArray(publicSteps),
			target = target,
			["repeat"] = repeatMode,
			maxAttempts = maxAttempts,
		},
		method = method,
		successProbability = successProbability,
		eventualTargetProbability = eventualTargetProbability,
		successWithinBudgetProbability = successWithinBudgetProbability,
		withinBudgetProbability = successWithinBudgetProbability,
		probabilityBounds = probabilityBounds,
		expectedCost = expectedCost,
		expectedCostUnconditional = allCostKnown and costMass > 0 and expectedCostUnconditional or nil,
		medianCost = medianCost,
		percentiles = percentiles,
		costStatistics = {
			conditional = true,
			expectedCostBasis = "conditional_on_kept_cost_known_outcomes",
			percentilesBasis = "conditional_on_kept_cost_known_outcomes",
			denominator = costMass > 0 and costMass or nil,
			percentileDenominator = costMass > 0 and costMass or nil,
			keptProbabilityMass = totalProbability,
			costKnownProbabilityMass = costMass,
			unconditionalExpectedCost = allCostKnown and costMass > 0 and expectedCostUnconditional or nil,
			truncated = (truncated or truncatedUnknown) and true or false,
			note = "Percentile denominators use the kept cost-known outcome probability mass; expectedCostUnconditional is unnormalized kept mass.",
		},
		costKnown = allCostKnown and true or false,
		costCurrency = costCurrency,
		costByCurrency = planCostByCurrency,
		budget = budget and budget.amount or nil,
		budgetCurrency = budget and budget.currency or nil,
		withinBudget = withinBudget,
		budgetComparable = budgetComparable,
		budgetUnknownReason = budgetUnknownReason,
		probabilitiesKnown = probabilitiesKnown,
		modelProbabilitiesKnown = modelProbabilitiesKnown,
		probabilityBasis = probabilityBasis,
		sampling = hasSampling and {
			used = true,
			samples = samplingSamples,
			seed = options.seed,
			maxStandardError = maxStandardError,
		} or nil,
		samplingError = hasSampling and {
			used = true,
			samples = samplingSamples,
			seed = options.seed,
			maxStandardError = maxStandardError,
			note = "Sampling error is separate from unverified rule assumptions.",
		} or nil,
		omittedOutcomes = {
			truncated = (truncated or truncatedUnknown) and true or false,
			probabilityMass = truncatedProbabilityMass > 0 and round(truncatedProbabilityMass, 6) or 0,
			omittedProbability = truncatedProbabilityMass > 0 and round(truncatedProbabilityMass, 6) or 0,
			unknown = truncatedUnknown and true or false,
			note = "Omitted mass is the kept-out probability across plan steps; it is not renormalized into kept outcomes.",
		},
		uncertainty = {
			sampling = hasSampling and true or false,
			targetProbabilityUnknown = targetProbabilityUnknown and true or false,
			truncatedProbabilityMass = truncatedProbabilityMass > 0 and round(truncatedProbabilityMass, 6) or nil,
			truncatedUnknown = truncatedUnknown and true or nil,
		},
		conversionProvenance = jsonArray(conversionProvenance),
		ruleCoverage = ruleCoverage(initialUnsupported),
		materialConsumption = summarizeBranchMaterials(branches, totalProbability),
		resaleEstimates = resaleEstimates,
		outcomes = jsonArray(outcomes),
		partialOutcomes = jsonArray(partialOutcomes),
		lossRisks = jsonArray(lossRisks),
		buildEffect = buildEffect,
		attempts = attemptsInfo,
		scenario = scenario,
		assumptions = jsonArray(assumptions),
		unverifiedAssumptions = jsonArray(unverifiedAssumptions),
		warnings = jsonArray(warnings),
		unsupported = jsonArray(unsupportedReasons),
		truncated = truncated and true or false,
	}
	local stopReason = Work.Reason()
	if stopReason then
		result.partial = true
		result.truncated = true
		Work.Mark(result, stopReason, {
			branches = #branches,
			outcomes = #outcomes,
			partialOutcomes = #partialOutcomes,
			complete = false,
		})
	end
	return result
end

-- State graph, transitions and routes -------------------------------------------------------------------------

local function buildGraph(build, item, options)
	options = type(options) == "table" and options or { }
	local maxStates = tonumber(options.maxStates) or 12
	local maxDepth = tonumber(options.maxDepth) or 2
	local maxOutcomes = tonumber(options.maxOutcomes)
	local maxTransitions = tonumber(options.maxTransitions) or 64
	local maxRuneChoices = tonumber(options.maxRuneChoices) or 8
	local maxNotableChoices = tonumber(options.maxNotableChoices) or 8
	local wantedAnointNames = { }
	local function collectTargetAnoint(target)
		if type(target) ~= "table" then return end
		for _, key in ipairs({ "notable", "notableName", "allocates", "enchant" }) do
			if type(target[key]) == "string" then
				wantedAnointNames[target[key]:gsub("^Allocates%s+", ""):lower()] = true
			end
		end
		if target.nodeId ~= nil then
			local cache = loadAnointData()
			local node = cache and (cache.byId[tostring(target.nodeId)] or cache.byId[tostring(tonumber(target.nodeId))])
			if node then wantedAnointNames[node.name:lower()] = true end
		end
		for _, key in ipairs({ "any", "all" }) do
			if type(target[key]) == "table" then
				for _, sub in ipairs(target[key]) do collectTargetAnoint(sub) end
			end
		end
	end
	collectTargetAnoint(options.target)
	local states = { }
	local stateOrder = { }
	local stateBySignature = { }
	local transitions = { }
	local queue = { }
	local truncated = false
	local truncatedOutcomes = false
	local truncationReasons = { }
	local unsupported = { }
	local distributions = { }
	local distributionByKey = { }
	local omittedActions = 0
	local maxOmittedProbability = 0
	local function markTruncated(reason)
		truncated = true
		for _, existing in ipairs(truncationReasons) do
			if existing == reason then return end
		end
		t_insert(truncationReasons, reason)
	end
	local function distributionFor(stateId, actionId, side)
		local key = tostring(stateId) .. "|" .. tostring(actionId) .. "|" .. tostring(side or "")
		local d = distributionByKey[key]
		if not d then
			d = {
				state = stateId,
				action = actionId,
				side = side,
				keptOutcomes = 0,
				totalOutcomes = 0,
				keptProbability = 0,
				omittedProbability = 0,
				truncated = false,
				reasons = { },
			}
			distributionByKey[key] = d
			t_insert(distributions, d)
		end
		return d
	end
	local function addDistributionReason(d, reason)
		if not reason then return end
		d.truncated = true
		for _, existing in ipairs(d.reasons) do
			if existing == reason then return end
		end
		t_insert(d.reasons, reason)
	end
	local function addOmitted(d, amount, reason)
		if reason then addDistributionReason(d, reason) end
		if amount and amount > 0 then
			d.omittedProbability = d.omittedProbability + amount
		end
	end
	local function addState(itemObj, depth)
		local inspected = inspectItem(itemObj)
		local signature = itemObj:BuildRaw()
		local existing = stateBySignature[signature]
		if existing then
			return existing.id, false, inspected
		end
		if #stateOrder >= maxStates then
			markTruncated("maxStates")
			return nil, true, inspected
		end
		local id = "s" .. (#stateOrder + 1)
		local state = {
			id = id,
			depth = depth,
			item = inspected.item,
			status = inspected.status,
			inspected = inspected,
			_item = itemObj,
		}
		stateBySignature[signature] = state
		states[id] = state
		t_insert(stateOrder, state)
		t_insert(queue, state)
		return id, false, inspected
	end
	local initialId, _, initialInspected = addState(item, 0)
	local initialActions, initialUnsupported = discoverActions(build, item, initialInspected, false)
	for _, entry in ipairs(initialUnsupported) do
		t_insert(unsupported, entry)
	end
	while #queue > 0 do
		if Work.Poll() then break end
		local state = t_remove(queue, 1)
		if state.depth < maxDepth then
			local actions = discoverActions(build, state._item, state.inspected, false)
			local actionById = { }
			for _, action in ipairs(actions) do
				actionById[action.id] = action
			end
			local function addTransition(spec, simOptions, actionPublic, distribution)
				if #transitions >= maxTransitions then
					markTruncated("maxTransitions")
					if distribution then
						addOmitted(distribution, 1, "maxTransitions")
					else
						omittedActions = omittedActions + 1
					end
					return false
				end
				local sim = simulateItem(build, state._item, spec, simOptions or { }, maxOutcomes or "all")
				if sim.unsupported and #sim.unsupported > 0 then
					return true
				end
				if sim.truncated then
					truncatedOutcomes = true
					markTruncated("affixOutcomeCap")
					if distribution then
						addOmitted(distribution, sim.remainingProbability or 0, "affixOutcomeCap")
					end
				end
				for _, outcome in ipairs(sim.outcomes) do
					if Work.Poll() then break end
					if #transitions >= maxTransitions then
						markTruncated("maxTransitions")
						truncatedOutcomes = true
						if distribution then
							addOmitted(distribution, outcome.probability or 0, "maxTransitions")
						else
							omittedActions = omittedActions + 1
						end
						return false
					end
					local toId = addState(outcome._item, state.depth + 1)
					if not toId then
						truncatedOutcomes = true
						if distribution then
							addOmitted(distribution, outcome.probability or 0, "maxStates")
						else
							omittedActions = omittedActions + 1
						end
						return false
					end
					if distribution then
						distribution.keptOutcomes = distribution.keptOutcomes + 1
						distribution.keptProbability = distribution.keptProbability + (outcome.probability or 0)
					end
					local publicAction = copyTableShallow(actionPublic or { id = spec.id })
					publicAction.id = spec.id
					t_insert(transitions, {
						from = state.id,
						action = publicAction,
						to = toId,
						probability = outcome.probability,
						modelProbability = outcome.modelProbability,
						probabilityKnown = sim.probabilitiesKnown,
						deterministic = sim.deterministic,
						modId = outcome.modId,
						side = outcome.side,
						group = outcome.group,
						affix = outcome.affix,
						rune = outcome.rune or spec.rune,
						socket = outcome.socket or spec.socket,
						quality = outcome.item and outcome.item.quality,
						notable = outcome.notableName or spec.node or spec.notable,
						enchantSlot = outcome.enchantSlot or spec.enchantSlot,
					})
				end
				return true
			end
			local function addAffixTransitions(side)
				local spec = { id = "add_affix", side = side }
				local simOptions = { side = side, rolls = options.rolls }
				local distribution = distributionFor(state.id, "add_affix", side)
				local plan = computeAddAffix(build, state._item, spec, simOptions, maxOutcomes or "all")
				if not plan then
					distribution.complete = true
					return true
				end
				distribution.totalOutcomes = #plan.eligible
				if plan.truncated then
					truncatedOutcomes = true
					markTruncated("affixOutcomeCap")
					addOmitted(distribution, plan.remainingProbability or 0, "affixOutcomeCap")
				end
				local entries = plan.entries
				local function addRemaining(fromIndex, reason)
					for index = fromIndex, #entries do
						local kept = entries[index]
						addOmitted(distribution, kept.modelProbability or kept.probability or 0, reason)
					end
				end
				for index, kept in ipairs(entries) do
					if Work.Poll() then break end
					if #transitions >= maxTransitions then
						markTruncated("maxTransitions")
						truncatedOutcomes = true
						addOmitted(distribution, kept.modelProbability or kept.probability or 0, "maxTransitions")
						addRemaining(index + 1, "maxTransitions")
						return false
					end
					local entry = kept.entry
					local copy = applyModToItem(state._item, entry.modId, entry.mod, side, rollFor(simOptions, entry.modId, entry.group))
					if copy then
						local toId = addState(copy, state.depth + 1)
						if not toId then
							truncatedOutcomes = true
							addOmitted(distribution, kept.modelProbability or kept.probability or 0, "maxStates")
							addRemaining(index + 1, "maxStates")
							return false
						end
						distribution.keptOutcomes = distribution.keptOutcomes + 1
						distribution.keptProbability = distribution.keptProbability + (kept.probability or 0)
						t_insert(transitions, {
							from = state.id,
							action = { id = "add_affix", side = side },
							to = toId,
							probability = kept.probability,
							modelProbability = kept.modelProbability,
							probabilityKnown = plan.probabilitiesKnown,
							deterministic = false,
							modId = entry.modId,
							side = side,
							group = entry.group,
							affix = entry.affix,
						})
					else
						addOmitted(distribution, kept.modelProbability or kept.probability or 0, "apply_failed")
					end
				end
				return true
			end
			local qualityAction = actionById.quality
			if qualityAction and qualityAction.eligible then
				local maxQuality = state._item.base and tonumber(state._item.base.quality) or nil
				addTransition({ id = "quality", quality = maxQuality }, { }, { id = "quality", quality = maxQuality })
			end
			local runeAction = actionById.rune
			if runeAction and runeAction.eligible then
				local _, _, emptySockets = socketInfo(state._item)
				local validRunes, _ = validRunesFor(build, state._item)
				local added = 0
				for _, socketIndex in ipairs(emptySockets) do
					if Work.Poll() then break end
					for _, rune in ipairs(validRunes) do
						if Work.Poll() then break end
						if added >= maxRuneChoices then
							markTruncated("maxRuneChoices")
							omittedActions = omittedActions + 1
							break
						end
						if #transitions >= maxTransitions then
							markTruncated("maxTransitions")
							omittedActions = omittedActions + 1
							break
						end
						local spec = { id = "rune", rune = rune.name, socket = socketIndex }
						if addTransition(spec, { }, { id = "rune", rune = rune.name, socket = socketIndex }) then
							added = added + 1
						else
							break
						end
					end
					if added >= maxRuneChoices or #transitions >= maxTransitions then
						break
					end
				end
			end
			local anointAction = actionById.anoint
			if anointAction and anointAction.eligible then
				local anointData = loadAnointData()
				if anointData then
					local ordered = { }
					for _, node in ipairs(anointData.nodes) do
						if wantedAnointNames[node.name:lower()] then t_insert(ordered, node) end
					end
					for _, node in ipairs(anointData.nodes) do
						if not wantedAnointNames[node.name:lower()] then t_insert(ordered, node) end
					end
					local added = 0
					for _, node in ipairs(ordered) do
						if Work.Poll() then break end
						if added >= maxNotableChoices then
							markTruncated("maxNotableChoices")
							omittedActions = omittedActions + 1
							break
						end
						if #transitions >= maxTransitions then
							markTruncated("maxTransitions")
							omittedActions = omittedActions + 1
							break
						end
						local spec = { id = "anoint", node = node.name }
						if addTransition(spec, { }, { id = "anoint", node = node.name, notable = node.name, nodeId = node.id }) then
							added = added + 1
						else
							break
						end
					end
				end
			end
			local affixAction = actionById.add_affix
			if affixAction and affixAction.eligible then
				for _, side in ipairs(affixAction.sideChoices or { }) do
					if Work.Poll() then break end
					if #transitions >= maxTransitions then
						markTruncated("maxTransitions")
						break
					end
					if not addAffixTransitions(side) then
						break
					end
				end
			end
			local essenceAction = actionById.essence
			if essenceAction and essenceAction.eligible then
				local choices = essenceAction.choices and essenceAction.choices.essences or { }
				local added = 0
				for _, choice in ipairs(choices) do
					if Work.Poll() then break end
					if added >= maxRuneChoices then
						markTruncated("maxEssenceChoices")
						omittedActions = omittedActions + 1
						break
					end
					if #transitions >= maxTransitions then
						markTruncated("maxTransitions")
						omittedActions = omittedActions + 1
						break
					end
					local spec = { id = "essence", essence = choice.name }
					if addTransition(spec, { }, { id = "essence", essence = choice.name, hypothetical = true }) then
						added = added + 1
					else
						break
					end
				end
			end
		end
	end
	for _, d in ipairs(distributions) do
		d.keptProbability = round(d.keptProbability, 6)
		d.omittedProbability = round(m_min(1, d.omittedProbability), 6)
		d.remainingProbability = d.omittedProbability
		if d.omittedProbability > maxOmittedProbability then
			maxOmittedProbability = d.omittedProbability
		end
		d.complete = (not d.truncated) and true or false
		d.reasons = jsonArray(d.reasons)
	end
	local publicStates = { }
	for _, state in ipairs(stateOrder) do
		local publicState = {
			id = state.id,
			depth = state.depth,
			item = state.item,
			status = state.status,
			summary = {
				quality = state.item.quality,
				occupied = state.item.occupied,
				capacity = state.item.capacity,
				runes = state.item.runes,
				flags = state.item.flags,
			},
		}
		t_insert(publicStates, publicState)
	end
	local notes = {
		"Graph covers only supported operations: deterministic quality, deterministic rune socketing, deterministic anointment from TreeData recipes, modeled add-affix outcomes and hypothetical essence experiments.",
		"Game currency operations are not included because their rules are not verified.",
	}
	if truncated then
		t_insert(notes, "graph coverage is truncated; see truncationReasons and per-distribution omittedProbability")
	end
	local stopReason = Work.Reason()
	local coverage = {
		states = #stateOrder,
		transitions = #transitions,
		complete = (not truncated and not truncatedOutcomes and stopReason == nil) and true or false,
		truncated = (truncated or truncatedOutcomes) and true or false,
		partial = stopReason ~= nil or nil,
		stopReason = stopReason,
		truncatedOutcomes = truncatedOutcomes and true or false,
		remainingProbability = round(maxOmittedProbability, 6),
		remainingProbabilitySemantics = "max omitted probability across state/action distributions (not a sum across distributions)",
		maxOmittedProbability = round(maxOmittedProbability, 6),
		distributions = jsonArray(distributions),
		omittedActions = omittedActions,
		limits = {
			maxStates = maxStates,
			maxDepth = maxDepth,
			maxOutcomes = maxOutcomes or "all",
			maxTransitions = maxTransitions,
			maxRuneChoices = maxRuneChoices,
			maxNotableChoices = maxNotableChoices,
		},
		truncationReasons = jsonArray(truncationReasons),
		notes = jsonArray(notes),
	}
	return {
		states = publicStates,
		statesById = states,
		transitions = transitions,
		coverage = coverage,
		unsupported = unsupported,
		initialId = initialId,
	}
end

function Crafting.Transitions(build, request)
	request = type(request) == "table" and request or { }
	local item, why = itemFromRequest(build, request)
	if not item then
		error(why or "no item to build transitions for", 0)
	end
	local options = {
		maxStates = request.maxStates,
		maxDepth = request.maxDepth or request.maxSteps,
		maxOutcomes = request.maxOutcomes,
		maxTransitions = request.maxTransitions,
		maxRuneChoices = request.maxRuneChoices,
		maxNotableChoices = request.maxNotableChoices,
	}
	local graph = buildGraph(build, item, options)
	local unsupportedList = { }
	for _, entry in ipairs(graph.unsupported or { }) do
		t_insert(unsupportedList, entry.reason or entry.id or tostring(entry))
	end
	local result = {
		states = jsonArray(graph.states),
		transitions = jsonArray(graph.transitions),
		coverage = graph.coverage,
		ruleCoverage = ruleCoverage(graph.unsupported),
		unsupported = jsonArray(unsupportedList),
		warnings = jsonArray(graph.coverage.notes),
	}
	local stopReason = Work.Reason()
	if stopReason then
		Work.Mark(result, stopReason, {
			states = graph.coverage.states,
			transitions = graph.coverage.transitions,
			complete = false,
		})
	end
	return result
end

function Crafting.Routes(build, request)
	request = type(request) == "table" and request or { }
	local item, why = itemFromRequest(build, request)
	if not item then
		error(why or "no item to search routes for", 0)
	end
	local maxSteps = tonumber(request.maxSteps) or 3
	local target = request.target
	local graph = buildGraph(build, item, {
		maxStates = request.maxStates,
		maxDepth = maxSteps,
		maxOutcomes = request.maxOutcomes,
		maxTransitions = request.maxTransitions,
		maxRuneChoices = request.maxRuneChoices,
		maxNotableChoices = request.maxNotableChoices,
		target = target,
	})
	local prices = request.prices
	local ctx = costContext(request)
	local budget = parseBudget(request.budget, ctx.budgetDefault)
	local maxRoutes = tonumber(request.maxRoutes) or 20
	local slotName = request.slot or (build.itemsTab and build.itemsTab:GetComparisonSlotNameForItem(item))
	local targetCurrencyForResolve = budget and budget.currency or ctx.targetCurrency
	local transitionsByFrom = { }
	for _, transition in ipairs(graph.transitions) do
		local list = transitionsByFrom[transition.from]
		if not list then
			list = { }
			transitionsByFrom[transition.from] = list
		end
		t_insert(list, transition)
	end
	local routes = { }
	local pathsExplored = 0
	local truncatedRoutes = false
	local warnings = { }
	local conversionProvenance = { }
	local seenConversions = { }
	local function recordConversions(list)
		for _, entry in ipairs(list or { }) do
			addUniqueEntry(conversionProvenance, seenConversions, copyTableShallow(entry),
				table.concat({ tostring(entry.from), tostring(entry.to), tostring(entry.rate), tostring(entry.source), tostring(entry.observedAt), tostring(entry.depth) }, "|"))
		end
	end
	local function transitionCost(transition, fromState)
		local spec = transition.action or { }
		if transition.id then spec = copyTableShallow(spec); spec.id = transition.id end
		if not spec.id then
			spec.id = spec.action or "unknown"
		end
		local costRecord = stepCost(build, fromState._item, spec, { }, ctx)
		return costRecord, stepMaterialEntries(build, fromState._item, spec, { })
	end
	local function materialsList(materials)
		local list = { }
		for _, entry in pairs(materials or { }) do
			t_insert(list, copyTableShallow(entry))
		end
		t_sort(list, function(a, b) return tostring(a.name) < tostring(b.name) end)
		return jsonArray(list)
	end
	local stopReason = nil
	local function visit(stateId, visited, path, probability, costRecord, probabilityKnown, materials)
		if stopReason then return end
		stopReason = Work.Poll()
		if stopReason then return end
		local state = graph.statesById[stateId]
		if not state then return end
		if #path > 0 then
			pathsExplored = pathsExplored + 1
			local success = target == nil or matchesTarget(build, state._item, state.inspected, target, slotName, request.stat)
			local resolved = resolveCostWithFallback(costRecord, targetCurrencyForResolve, ctx.rates)
			recordConversions(resolved.conversions)
			local withinBudget, budgetComparable, budgetUnknownReason, budgetConversions, budgetCostCurrency =
				compareCostRecordToBudget(costRecord, resolved, budget, ctx.rates)
			recordConversions(budgetConversions)
			local routeCostCurrency = resolved.currency
			if resolved.known and budget and budget.currency and budgetComparable and budgetCostCurrency then
				routeCostCurrency = budgetCostCurrency
			end
			if success and withinBudget ~= false then
				if #routes < maxRoutes then
					local steps = { }
					for _, entry in ipairs(path) do
						t_insert(steps, copyTableShallow(entry))
					end
					local routeMaterials = materialsList(materials)
					local routeCost = resolved.known and resolved.amount or nil
					local routePercentiles = nil
					if resolved.known then
						routePercentiles = { p50 = routeCost, p75 = routeCost, p90 = routeCost, p95 = routeCost, p99 = routeCost }
					end
					t_insert(routes, {
						steps = jsonArray(steps),
						cost = routeCost,
						costKnown = resolved.known and true or false,
						currency = resolved.currency,
						costByCurrency = resolved.byCurrency,
						costUnknownReasons = jsonArray(resolved.unknownReasons),
						conversions = jsonArray(resolved.conversions),
						expectedCost = routeCost,
						medianCost = routeCost,
						percentiles = routePercentiles,
						probability = probability,
						probabilityKnown = probabilityKnown and true or false,
						probabilityBounds = {
							lower = probability,
							upper = probability,
							semantics = "exact_path_probability_product_of_transition_probabilities",
						},
						successWithinBudgetProbability = withinBudget == true and probability or (withinBudget == false and 0 or nil),
						finalState = {
							id = state.id,
							item = state.item,
							status = state.status,
						},
						meetsTarget = success,
						withinBudget = withinBudget,
						budgetComparable = budgetComparable,
						budgetUnknownReason = budgetUnknownReason,
						materials = routeMaterials,
						materialConsumption = routeMaterials,
						baseConsumed = #path > 0 and true or false,
						baseConsumptionNote = "The route modifies one base item through its steps; failed outcomes outside this path are not included.",
						losses = {
							otherOutcomeProbability = 1 - probability,
							note = "This route describes one outcome path; other outcomes are separate routes or omitted distributions.",
						},
					})
				else
					truncatedRoutes = true
				end
			end
		end
		if #path >= maxSteps then
			return
		end
		local outgoing = transitionsByFrom[stateId] or { }
		for _, transition in ipairs(outgoing) do
			stopReason = Work.Poll()
			if stopReason then break end
			if not visited[transition.to] then
				local stepCostRecord, materialEntries = transitionCost(transition, state)
				local newCostRecord = mergeCostRecords(costRecord, stepCostRecord)
				local newProbabilityKnown = probabilityKnown and transition.probabilityKnown == true
				local resolved = resolveCostRecord(newCostRecord, targetCurrencyForResolve, ctx.rates)
				local prune = false
				if budget ~= nil and resolved.known then
					local comparable = true
					if budget.currency == nil and resolved.currency ~= nil then comparable = false
					elseif budget.currency ~= nil and resolved.currency == nil then comparable = false
					elseif budget.currency ~= nil and resolved.currency ~= nil and tostring(budget.currency):lower() ~= tostring(resolved.currency):lower() then comparable = false end
					if comparable and (resolved.amount or 0) > budget.amount then
						prune = true
					end
				end
				if not prune then
					visited[transition.to] = true
					local step = copyTableShallow(transition.action or { })
					step.id = step.id or transition.id
					step.modId = transition.modId
					step.side = transition.side
					step.group = transition.group
					step.affix = transition.affix
					step.rune = transition.rune
					step.socket = transition.socket
					step.quality = transition.quality
					step.probability = transition.probability
					local newMaterials = { }
					for name, entry in pairs(materials or { }) do
						newMaterials[name] = copyTableShallow(entry)
					end
					for _, entry in ipairs(materialEntries or { }) do
						local existing = newMaterials[entry.name]
						if not existing then
							existing = { name = entry.name, quantity = 0, quantityKnown = true }
							newMaterials[entry.name] = existing
						end
						if entry.quantityKnown == false then
							existing.quantityKnown = false
							existing.quantity = nil
						elseif existing.quantityKnown ~= false then
							existing.quantity = existing.quantity + (entry.quantity or 1)
						end
					end
					t_insert(path, step)
					visit(transition.to, visited, path, probability * (transition.probability or 1), newCostRecord, newProbabilityKnown, newMaterials)
					t_remove(path)
					visited[transition.to] = nil
				end
			end
		end
	end
	local initialVisited = { }
	if graph.initialId then
		initialVisited[graph.initialId] = true
		if target ~= nil then
			local initial = graph.statesById[graph.initialId]
			if initial and matchesTarget(build, initial._item, initial.inspected, target, slotName, request.stat) then
				t_insert(routes, {
					steps = jsonArray({ }),
					cost = 0,
					costKnown = true,
					currency = budget and budget.currency or nil,
					costByCurrency = { },
					costUnknownReasons = jsonArray({ }),
					conversions = jsonArray({ }),
					probability = 1,
					probabilityKnown = true,
					probabilityBounds = {
						lower = 1,
						upper = 1,
						semantics = "exact_path_probability_product_of_transition_probabilities",
					},
					finalState = { id = initial.id, item = initial.item, status = initial.status },
					meetsTarget = true,
					withinBudget = budget ~= nil and true or nil,
					budgetComparable = budget ~= nil and true or nil,
					materials = jsonArray({ }),
					baseConsumed = false,
				})
			end
		end
		visit(graph.initialId, initialVisited, { }, 1, newCostRecord(), true, { })
	end
	t_sort(routes, function(a, b)
		if a.probability ~= b.probability then
			return a.probability > b.probability
		end
		local ac = a.costKnown and a.cost or math.huge
		local bc = b.costKnown and b.cost or math.huge
		if ac ~= bc then
			return ac < bc
		end
		return #a.steps < #b.steps
	end)
	if target ~= nil and #routes == 0 then
		t_insert(warnings, "no supported route within maxSteps reached the target; supported operations are quality, rune, modeled add_affix, hypothetical essence and verified anoint")
	end
	if graph.coverage.truncated then
		t_insert(warnings, "state graph coverage is incomplete; some outcomes or routes may be missing")
		if graph.coverage.remainingProbability and graph.coverage.remainingProbability > 0 then
			t_insert(warnings, ("maximum per-distribution omitted probability is %.4f; omitted mass is scoped to each state/action distribution"):format(graph.coverage.remainingProbability))
		end
	end
	if type(prices) ~= "table" then
		t_insert(warnings, "no prices supplied; route costs are unknown")
	end
	for _, entry in ipairs(graph.unsupported or { }) do
		t_insert(warnings, "unsupported operation not in graph: " .. tostring(entry.name or entry.id) .. " (" .. tostring(entry.reason) .. ")")
	end
	local unsupportedList = { }
	for _, entry in ipairs(graph.unsupported or { }) do
		t_insert(unsupportedList, entry.reason or entry.id or tostring(entry))
	end
	local resaleSpec = request.resale or request.salvage
	local resaleEstimates = nil
	if resaleSpec ~= nil then
		local price = parsePriceValue(resaleSpec, ctx.defaultCurrency, "resale/salvage")
		local resolvedResale = resolveCostRecord(costFromPrice(price), targetCurrencyForResolve, ctx.rates)
		resaleEstimates = {
			provided = true,
			value = resolvedResale.known and resolvedResale.amount or nil,
			currency = resolvedResale.currency,
			known = resolvedResale.known and true or false,
			unknownReasons = jsonArray(resolvedResale.unknownReasons),
			conversions = jsonArray(resolvedResale.conversions),
			note = "Resale/salvage estimate is reported separately and is not subtracted from material costs.",
		}
		recordConversions(resolvedResale.conversions)
	end
	local routesResult = {
		routes = jsonArray(routes),
		scope = {
			target = target,
			maxSteps = maxSteps,
			maxStates = graph.coverage.limits.maxStates,
			maxOutcomes = graph.coverage.limits.maxOutcomes,
			budget = budget and budget.amount or nil,
			budgetCurrency = budget and budget.currency or nil,
			pricesProvided = type(prices) == "table" and true or false,
		},
		truncated = (graph.coverage.truncated or truncatedRoutes) and true or false,
		probabilityBounds = {
			semantics = "Each route reports exact path probability bounds; graph truncation is bounded per state/action distribution in coverage.distributions.",
			complete = graph.coverage.complete and not truncatedRoutes and true or false,
		},
		coverage = {
			states = graph.coverage.states,
			transitions = graph.coverage.transitions,
			complete = graph.coverage.complete and not truncatedRoutes and true or false,
			truncatedOutcomes = graph.coverage.truncatedOutcomes,
			remainingProbability = graph.coverage.remainingProbability,
			remainingProbabilitySemantics = graph.coverage.remainingProbabilitySemantics,
			distributions = graph.coverage.distributions,
			omittedActions = graph.coverage.omittedActions,
			pathsExplored = pathsExplored,
			routesFound = #routes,
			maxRoutes = maxRoutes,
			graph = graph.coverage,
		},
		omittedOutcomes = {
			distributions = graph.coverage.distributions,
			maxOmittedProbability = graph.coverage.remainingProbability,
			omittedActions = graph.coverage.omittedActions,
			note = "Omitted probability is scoped per state/action distribution; omitted actions are deterministic choices not represented as edges.",
		},
		conversionProvenance = jsonArray(conversionProvenance),
		ruleCoverage = ruleCoverage(graph.unsupported),
		unverifiedAssumptions = jsonArray({
			"PoB spawn weights are model inputs and do not prove in-game odds.",
			"Essence operations are hypothetical experiments with unverified game rules.",
		}),
		resaleEstimates = resaleEstimates,
		warnings = jsonArray(warnings),
		unsupported = jsonArray(unsupportedList),
	}
	if stopReason then
		routesResult.truncated = true
		routesResult.probabilityBounds.complete = false
		routesResult.coverage.complete = false
		Work.Mark(routesResult, stopReason, {
			pathsExplored = pathsExplored,
			routesFound = #routes,
			maxRoutes = maxRoutes,
			states = graph.coverage.states,
			transitions = graph.coverage.transitions,
			complete = false,
		})
	end
	return routesResult
end

-- Lightweight caller-driven route quote -----------------------------------------------------------------------

local function canonicalCraftActionId(id)
	if id == "set_quality" or id == "quality_currency" then
		return "quality"
	elseif id == "socket_rune" then
		return "rune"
	elseif id == "apply_essence" then
		return "essence"
	elseif id == "add_random_affix" then
		return "add_affix"
	end
	return id
end

local function quoteItemFromRequest(build, request)
	local selector = request.base or request.baseName or request.baseType
	if selector == nil then
		return itemFromRequest(build, request)
	end
	local baseName, rarity, itemLevel, quality
	if type(selector) == "table" then
		baseName = selector.name or selector.base or selector.baseName or selector.type or selector.baseType
		rarity = selector.rarity or request.rarity
		itemLevel = selector.itemLevel or request.itemLevel
		quality = selector.quality or request.baseQuality
	elseif type(selector) == "string" then
		baseName = selector
		rarity = request.rarity
		itemLevel = request.itemLevel
		quality = request.baseQuality
	else
		return nil, "fresh base selector must be a base name or an object with name/base/baseName"
	end
	if type(baseName) ~= "string" or baseName == "" then
		return nil, "fresh base selector needs a base name"
	end
	rarity = tostring(rarity or "NORMAL"):upper()
	if rarity ~= "NORMAL" and rarity ~= "MAGIC" and rarity ~= "RARE" then
		return nil, "fresh base rarity must be NORMAL, MAGIC or RARE"
	end
	local lines = { "Rarity: " .. rarity, baseName }
	if rarity ~= "NORMAL" then
		t_insert(lines, baseName)
	end
	if itemLevel ~= nil then
		t_insert(lines, "Item Level: " .. tostring(itemLevel))
	end
	if quality ~= nil then
		t_insert(lines, "Quality: " .. tostring(quality))
	end
	t_insert(lines, "--------")
	local parsed, parseWhy = parseItem(table.concat(lines, "\n"))
	if not parsed then
		return nil, parseWhy or ("PoB can't read fresh base '" .. baseName .. "'")
	end
	return parsed
end

local function quoteBasePrice(item, request, routeMeta, ctx)
	local explicit = request.basePrice or request.baseCost or request.baseItemCost
		or (routeMeta and (routeMeta.basePrice or routeMeta.baseCost or routeMeta.baseItemCost))
	if explicit ~= nil then
		local price = parsePriceValue(explicit, ctx.defaultCurrency, "base price")
		price.sourceKey = "basePrice"
		return price, item.baseName or item.name or "base"
	end
	local prices = ctx.prices
	if type(prices) == "table" then
		local keys = { }
		local function add(key)
			if type(key) == "string" and key ~= "" then
				t_insert(keys, key)
			end
		end
		add(item.name)
		add(item.title)
		add(item.baseName)
		if type(request.base) == "string" then
			add(request.base)
		elseif type(request.base) == "table" then
			add(request.base.name or request.base.base or request.base.baseName or request.base.type or request.base.baseType)
		end
		add(request.baseName)
		add(request.baseType)
		add("base")
		add("baseItem")
		local seen = { }
		for _, key in ipairs(keys) do
			if not seen[key] and prices[key] ~= nil then
				seen[key] = true
				local price = parsePriceValue(prices[key], ctx.defaultCurrency, "price for '" .. tostring(key) .. "'")
				price.sourceKey = tostring(key)
				return price, item.baseName or key
			end
		end
	end
	return {
		known = false,
		currency = ctx.defaultCurrency,
		reason = ("no price for base %s"):format(tostring(item.baseName or item.name or "base")),
	}, item.baseName or item.name or "base"
end

local function publicPrice(price)
	if not price then
		return nil
	end
	return {
		known = price.known ~= false,
		amount = price.known ~= false and price.amount or nil,
		currency = price.currency,
		sourceKey = price.sourceKey,
		reason = price.reason,
	}
end

local function quoteStepCost(build, item, spec, options, ctx)
	local materials = materialsForAction(build, item, spec, options)
	local cost = newCostRecord()
	local pricedMaterials = { }
	if spec.cost ~= nil then
		local price = priceFor(ctx.prices, spec, nil, ctx)
		cost = mergeCostRecords(cost, costFromPrice(price))
		for _, entry in ipairs(materials) do
			local priced = copyTableShallow(entry)
			priced.price = nil
			t_insert(pricedMaterials, priced)
		end
		return cost, materials, pricedMaterials, publicPrice(price)
	end
	local seenReasons = { }
	local allowSpecFallback = not (spec.id == "anoint" or #materials > 1)
	for _, entry in ipairs(materials) do
		local priced = copyTableShallow(entry)
		local quantity = entry.quantity
		local quantityKnown = entry.quantityKnown ~= false and type(quantity) == "number" and quantity > 0
		if not quantityKnown then
			cost.known = false
			local reason = entry.reason or ("material '%s' quantity is unknown; cost cannot be determined"):format(tostring(entry.name or "material"))
			addUniqueEntry(cost.unknownReasons, seenReasons, reason, tostring(reason))
			priced.price = {
				known = false,
				currency = ctx.defaultCurrency,
				reason = reason,
			}
		else
			local price = priceFor(ctx.prices, spec, entry.name, ctx, allowSpecFallback)
			local priceCost = costFromPrice(price)
			if price.known ~= false and quantity ~= 1 then
				local scaled = newCostRecord()
				addCostAmount(scaled, price.amount * quantity, price.currency)
				priceCost = scaled
			end
			cost = mergeCostRecords(cost, priceCost)
			priced.price = publicPrice(price)
			if priced.price and priced.price.amount ~= nil and quantity ~= 1 then
				priced.lineAmount = price.amount * quantity
				priced.lineCurrency = price.currency
			end
		end
		t_insert(pricedMaterials, priced)
	end
	return cost, materials, pricedMaterials, nil
end

local function quoteSimulationModelLimited(simulation)
	local simReasons = simulation.unsupported or { }
	if #simReasons == 0 then
		return false
	end
	for _, reason in ipairs(simReasons) do
		if type(reason) ~= "string" then return false end
		local limited = reason:find("item level is missing", 1, true) ~= nil
			or reason:find("probabilities are unknown", 1, true) ~= nil
			or reason:find("side-selection probability is not modeled", 1, true) ~= nil
			or reason:find("eligible affix weights sum to zero", 1, true) ~= nil
			or reason:find("no modeled chaos outcomes", 1, true) ~= nil
			or reason:find("no modeled desecration outcomes", 1, true) ~= nil
			or reason:find("could not apply any eligible affix outcome", 1, true) ~= nil
			or (reason:find("no eligible", 1, true) ~= nil
				and (reason:find("affix", 1, true) ~= nil or reason:find("Desecrated modifier", 1, true) ~= nil))
		if not limited then
			return false
		end
	end
	return true
end

local function quoteValidateStep(build, item, spec, options)
	local canonical = canonicalCraftActionId(spec.id)
	local inspected = inspectItem(item)
	local actions = discoverActions(build, item, inspected, false)
	local action
	for _, entry in ipairs(actions) do
		if entry.id == canonical or entry.id == spec.id then
			action = entry
			break
		end
	end
	local reasons = { }
	local function addReason(reason)
		if type(reason) == "string" and reason ~= "" then
			t_insert(reasons, reason)
		end
	end
	local missingEvidence = jsonArray({ })
	if action and action.missingEvidence ~= nil then
		if type(action.missingEvidence) == "table" then
			missingEvidence = action.missingEvidence
		else
			missingEvidence = jsonArray({ tostring(action.missingEvidence) })
		end
	end
	local public = {
		id = spec.id,
		canonicalId = canonical,
		name = action and action.name or nil,
		kind = action and action.kind or nil,
		legal = false,
		supported = false,
		ruleStatus = action and action.ruleStatus or "unsupported",
		evidence = action and action.evidence or jsonArray({ }),
		missingEvidence = missingEvidence,
		reasons = jsonArray(reasons),
		materials = jsonArray({ }),
		deterministic = false,
		stateAdvanced = false,
	}
	local simulation = nil
	local nextItem = nil
	if not action then
		addReason(("unknown or unsupported crafting action '%s'"):format(tostring(spec.id or "?")))
		public.supported = false
		public.ruleStatus = "unsupported"
	else
		public.supported = action.supported ~= false and action.ruleStatus ~= "unsupported"
		if not public.supported then
			public.ruleStatus = action.ruleStatus or "unsupported"
			if action.reasons and #action.reasons > 0 then
				for _, reason in ipairs(action.reasons) do addReason(reason) end
			else
				addReason(("action '%s' is unsupported"):format(tostring(action.id)))
			end
			for _, reason in ipairs(missingEvidence) do
				if type(reason) == "string" then addReason(reason) end
			end
		else
			local modelReasonSet = { }
			for _, reason in ipairs(action.modelReasons or { }) do modelReasonSet[reason] = true end
			local ruleReasons = { }
			for _, reason in ipairs(action.reasons or { }) do
				if not modelReasonSet[reason] then t_insert(ruleReasons, reason) end
			end
			if #ruleReasons > 0 then
				for _, reason in ipairs(ruleReasons) do addReason(reason) end
			else
				simulation = simulateItem(build, item, spec, options, 1)
				if simulation.method == "unsupported" and not quoteSimulationModelLimited(simulation) then
					local simReasons = simulation.unsupported or { }
					if #simReasons > 0 then
						for _, reason in ipairs(simReasons) do addReason(reason) end
					else
						addReason(("action '%s' is not supported on this item"):format(tostring(action.id)))
					end
				else
					public.legal = true
					public.supported = true
					public.ruleStatus = action.ruleStatus or public.ruleStatus
					public.ruleVerified = action.ruleVerified
					public.hypothetical = action.hypothetical
					public.deterministic = simulation.deterministic and true or false
					if simulation.method ~= "unsupported" and simulation.outcomes
						and #simulation.outcomes >= 1 and simulation.outcomes[1]._item then
						nextItem = simulation.outcomes[1]._item
						public.stateAdvanced = true
						public.stateBasis = public.deterministic and "deterministic_result" or "first_simulated_outcome"
					end
				end
			end
		end
	end
	public.reasons = jsonArray(reasons)
	return public, nextItem, simulation
end

local function quoteParseOutcome(build, outcome)
	if type(outcome) == "string" then
		return parseItem(outcome)
	end
	if type(outcome) ~= "table" then
		return nil, "outcome must be item text or an item reference"
	end
	if type(outcome.BuildRaw) == "function" and outcome.base then
		return outcome
	end
	if outcome.raw ~= nil or outcome.text ~= nil or outcome.item ~= nil or outcome.id ~= nil or outcome.slot ~= nil then
		return itemFromRequest(build, outcome)
	end
	return nil, "outcome needs raw/text item text or an item reference"
end

local function scaleQuoteMaterials(list, attempts)
	local out = { }
	for _, entry in ipairs(list or { }) do
		local copy = copyTableShallow(entry)
		if copy.quantityKnown == false or type(copy.quantity) ~= "number" then
			copy.quantityKnown = false
			copy.quantity = nil
		else
			copy.quantity = copy.quantity * attempts
		end
		if copy.price then
			copy.price = copyTableShallow(copy.price)
		end
		t_insert(out, copy)
	end
	return jsonArray(out)
end

local function quoteCostObject(resolved, attemptsCount, materials, note)
	return {
		known = resolved.known and true or false,
		amount = resolved.known and resolved.amount or nil,
		currency = resolved.currency,
		byCurrency = copyTableShallow(resolved.byCurrency or { }),
		unknownReasons = jsonArray(resolved.unknownReasons or { }),
		conversions = jsonArray(resolved.conversions or { }),
		attempts = attemptsCount,
		materials = materials or jsonArray({ }),
		note = note,
	}
end

function Crafting.Quote(build, request)
	request = type(request) == "table" and request or { }
	local item, why = quoteItemFromRequest(build, request)
	if not item then
		error(why or "no item or fresh base to quote", 0)
	end
	local routeSource = request.route
	if routeSource == nil then routeSource = request.steps end
	if routeSource == nil then routeSource = request.plan end
	local routeMeta = nil
	local rawSteps = nil
	if type(routeSource) == "string" then
		rawSteps = { routeSource }
	elseif type(routeSource) == "table" then
		if type(routeSource.steps) == "table" then
			routeMeta = routeSource
			rawSteps = routeSource.steps
		elseif routeSource[1] ~= nil then
			rawSteps = routeSource
		elseif routeSource.action ~= nil or routeSource.id ~= nil then
			routeMeta = routeSource
			rawSteps = { routeSource }
		else
			rawSteps = { }
		end
	end
	if not rawSteps or #rawSteps == 0 then
		error("quote needs at least one route step (route/steps)", 0)
	end
	local specs = { }
	for index, step in ipairs(rawSteps) do
		if type(step) ~= "table" and type(step) ~= "string" then
			error(("route step %d must be an action id or object"):format(index), 0)
		end
		t_insert(specs, actionSpec(step))
	end
	local attemptsRaw = request.attempts
	if attemptsRaw == nil then attemptsRaw = request.retries end
	if attemptsRaw == nil and routeMeta then
		attemptsRaw = routeMeta.attempts or routeMeta.retries
	end
	if attemptsRaw == nil then attemptsRaw = 1 end
	local attempts = tonumber(attemptsRaw)
	if not isFiniteNumber(attempts) or attempts < 1 or attempts ~= m_floor(attempts) then
		error("attempts/retries must be a positive integer", 0)
	end
	attempts = m_floor(attempts)
	local ctx = costContext(request, routeMeta)
	local options = copyTableShallow(type(request.options) == "table" and request.options or { })
	if routeMeta and type(routeMeta.options) == "table" then
		for key, value in pairs(routeMeta.options) do
			if options[key] == nil then options[key] = value end
		end
	end
	for _, key in ipairs({ "rune", "runeName", "socket", "socketIndex", "side", "quality", "targetQuality", "rolls", "samples", "seed", "essence", "essenceName", "node", "nodeId", "notable", "notableId", "notableName", "allocates", "enchantSlot", "anointSlot", "modCount", "emotion", "emotionName", "catalyst", "catalystType", "maxQuality", "baseTypeId", "variantId", "variant", "variantName", "baseName", "material" }) do
		if request[key] ~= nil and options[key] == nil then
			options[key] = request[key]
		end
	end
	local basePrice, baseName = quoteBasePrice(item, request, routeMeta, ctx)
	local attemptCostRecord = costFromPrice(basePrice)
	local baseMaterial = {
		name = baseName,
		quantity = 1,
		quantityKnown = true,
		role = "base",
		price = publicPrice(basePrice),
	}
	local attemptMaterials = { baseMaterial }
	local steps = { }
	local currentItem = item
	local routeValid = true
	local warnings = { }
	local multiOutcomeStep = nil
	local seenRouteReasons = { }
	for index, spec in ipairs(specs) do
		if Work.Poll() then break end
		local stepOptions = copyTableShallow(options)
		if type(spec.options) == "table" then
			for key, value in pairs(spec.options) do
				if stepOptions[key] == nil then stepOptions[key] = value end
			end
		end
		local step, nextItem = quoteValidateStep(build, currentItem, spec, stepOptions)
		step.index = index
		local stepCostRecord, _, pricedMaterials, actionCost = quoteStepCost(build, currentItem, spec, stepOptions, ctx)
		step.materials = jsonArray(pricedMaterials)
		if actionCost ~= nil then
			step.actionCost = actionCost
		end
		if not step.legal then
			routeValid = false
			stepCostRecord.known = false
			local reason = ("step %d (%s) is not legal or supported"):format(index, tostring(spec.id or "?"))
			addUniqueEntry(stepCostRecord.unknownReasons, seenRouteReasons, reason, tostring(reason))
		end
		local stepResolved = resolveCostWithFallback(stepCostRecord, ctx.targetCurrency, ctx.rates)
		step.costKnown = stepResolved.known and true or false
		step.cost = stepResolved.known and stepResolved.amount or nil
		step.currency = stepResolved.currency
		step.costByCurrency = copyTableShallow(stepResolved.byCurrency or { })
		step.costUnknownReasons = jsonArray(stepCostRecord.unknownReasons or { })
		step.conversions = jsonArray(stepResolved.conversions or { })
		if not step.legal and nextItem == nil then
			step.stateAdvanced = false
		end
		if step.legal and not step.deterministic and index < #specs then
			multiOutcomeStep = multiOutcomeStep or index
		end
		for _, entry in ipairs(pricedMaterials) do
			local copy = copyTableShallow(entry)
			copy.step = index
			if copy.price then copy.price = copyTableShallow(copy.price) end
			t_insert(attemptMaterials, copy)
		end
		attemptCostRecord = mergeCostRecords(attemptCostRecord, stepCostRecord)
		if nextItem then
			currentItem = nextItem
		end
		t_insert(steps, step)
	end
	if not routeValid then
		t_insert(warnings, "the route contains illegal or unsupported steps; total cost is unknown")
	end
	if multiOutcomeStep then
		t_insert(warnings, ("step %d has multiple possible outcomes; later steps were validated against a representative simulated outcome"):format(multiOutcomeStep))
	end
	if type(ctx.prices) ~= "table" then
		t_insert(warnings, "no prices supplied; base and material costs are unknown")
	end
	local targetCurrency = ctx.targetCurrency
	local resolvedAttempt = resolveCostWithFallback(attemptCostRecord, targetCurrency, ctx.rates)
	local totalCostRecord = newCostRecord()
	totalCostRecord.known = attemptCostRecord.known
	for currency, amount in pairs(attemptCostRecord.byCurrency or { }) do
		totalCostRecord.byCurrency[currency] = amount * attempts
	end
	local seenUnknown = { }
	for _, reason in ipairs(attemptCostRecord.unknownReasons or { }) do
		addUniqueEntry(totalCostRecord.unknownReasons, seenUnknown, reason, tostring(reason))
	end
	for _, conversion in ipairs(attemptCostRecord.conversions or { }) do
		t_insert(totalCostRecord.conversions, copyTableShallow(conversion))
	end
	local resolvedTotal = resolveCostWithFallback(totalCostRecord, targetCurrency, ctx.rates)
	local attemptNote = "Cost of one attempt: one base plus the supplied route's step materials. Unknown prices or quantities stay unknown."
	local totalNote = ("Cost of %d attempt%s: %d repetition%s of the supplied route (base plus step materials each attempt). Paying for %d attempt%s does not guarantee any outcome."):format(
		attempts, attempts == 1 and "" or "s", attempts, attempts == 1 and "" or "s", attempts, attempts == 1 and "" or "s")
	local costPerAttempt = quoteCostObject(resolvedAttempt, 1, jsonArray(attemptMaterials), attemptNote)
	local totalCost = quoteCostObject(resolvedTotal, attempts, scaleQuoteMaterials(attemptMaterials, attempts), totalNote)
	local guaranteeNote = ("%d attempt%s only cost%s %d attempt%s; no outcome is guaranteed."):format(
		attempts, attempts == 1 and "" or "s", attempts == 1 and "s" or "", attempts, attempts == 1 and "" or "s")

	local buyRaw = request.buy
	if buyRaw == nil then buyRaw = request.buyPrice end
	if buyRaw == nil then buyRaw = request.buyCost end
	if buyRaw == nil and routeMeta then
		buyRaw = routeMeta.buy or routeMeta.buyPrice or routeMeta.buyCost
	end
	local buyComparison = {
		supplied = buyRaw ~= nil,
		costBasis = "total_attempt_cost",
		attempts = attempts,
		comparable = false,
		cheaper = nil,
		buy = nil,
		craft = nil,
		buyCheaper = nil,
		craftingCheaper = nil,
		equal = nil,
		reasons = jsonArray({ }),
		note = "Compares the total cost of the specified attempts with the supplied buy price; it does not estimate success or guarantee an outcome.",
	}
	local buyReasons = { }
	if buyRaw == nil then
		t_insert(buyReasons, "no buy price supplied")
	else
		local buyPrice = parsePriceValue(buyRaw, ctx.defaultCurrency, "buy price")
		if buyPrice.known == false then
			buyComparison.buyPrice = {
				known = false,
				currency = buyPrice.currency,
				amount = nil,
				reason = buyPrice.reason,
			}
			t_insert(buyReasons, buyPrice.reason or "buy price is unknown")
		else
			buyComparison.buyPrice = {
				known = true,
				amount = buyPrice.amount,
				currency = buyPrice.currency,
				typed = buyPrice.typed,
			}
			if not resolvedTotal.known then
				t_insert(buyReasons, (resolvedTotal.unknownReasons or { })[1] or "crafting cost is unknown")
			else
				local costAmount, comparable, reason, conversions, comparisonCurrency
				if buyPrice.currency == nil then
					if resolvedTotal.currency ~= nil then
						comparable = false
						reason = ("cost currency '%s' cannot be compared with an unspecified buy price currency"):format(tostring(resolvedTotal.currency))
					else
						comparable = true
						costAmount = resolvedTotal.amount
					end
				elseif resolvedTotal.currency ~= nil and tostring(buyPrice.currency):lower() == tostring(resolvedTotal.currency):lower() then
					comparable = true
					costAmount = resolvedTotal.amount
					comparisonCurrency = resolvedTotal.currency
				else
					local converted = resolveCostRecord(totalCostRecord, buyPrice.currency, ctx.rates)
					if converted.known then
						comparable = true
						costAmount = converted.amount
						comparisonCurrency = converted.currency
						conversions = converted.conversions
					else
						comparable = false
						reason = (converted.unknownReasons or { })[1] or "currency conversion is unknown"
						conversions = converted.conversions
					end
				end
				if comparable then
					buyComparison.comparable = true
					buyComparison.currency = comparisonCurrency
					buyComparison.costAmount = costAmount
					buyComparison.buyAmount = buyPrice.amount
					buyComparison.difference = costAmount - buyPrice.amount
					buyComparison.conversions = jsonArray(conversions or { })
					if costAmount < buyPrice.amount then
						buyComparison.cheaper = "craft"
						buyComparison.craft = true
						buyComparison.buy = false
						buyComparison.craftingCheaper = true
						buyComparison.buyCheaper = false
						buyComparison.equal = false
					elseif buyPrice.amount < costAmount then
						buyComparison.cheaper = "buy"
						buyComparison.buy = true
						buyComparison.craft = false
						buyComparison.buyCheaper = true
						buyComparison.craftingCheaper = false
						buyComparison.equal = false
					else
						buyComparison.cheaper = "equal"
						buyComparison.buy = false
						buyComparison.craft = false
						buyComparison.craftingCheaper = false
						buyComparison.buyCheaper = false
						buyComparison.equal = true
					end
				else
					buyComparison.comparable = false
					buyComparison.cheaper = nil
					buyComparison.buy = nil
					buyComparison.craft = nil
					buyComparison.buyCheaper = nil
					buyComparison.craftingCheaper = nil
					buyComparison.equal = nil
					if conversions then buyComparison.conversions = jsonArray(conversions) end
					if reason then t_insert(buyReasons, reason) end
				end
			end
		end
	end
	buyComparison.reasons = jsonArray(buyReasons)

	local stat = request.stat or request.metric or "CombinedDPS"
	local slotName = request.slot
	if not slotName and build.itemsTab and build.itemsTab.GetComparisonSlotNameForItem then
		local okSlot, resolvedSlot = pcall(function()
			return build.itemsTab:GetComparisonSlotNameForItem(item)
		end)
		if okSlot then slotName = resolvedSlot end
	end
	local baseOutput = averagedOutput(build, nil) or (build.calcsTab and build.calcsTab.mainOutput)
	local baseValue = statValue(baseOutput, stat)
	local outcomeRows = { }
	local outcomeItems = type(request.outcomes) == "table" and request.outcomes or { }
	for index, outcome in ipairs(outcomeItems) do
		if Work.Poll() then break end
		local row = {
			index = index,
			valid = false,
			evaluated = false,
		}
		if type(outcome) == "string" then
			row.raw = outcome
		elseif type(outcome) == "table" and type(outcome.raw) == "string" then
			row.raw = outcome.raw
		end
		local itemObj, outcomeWhy = quoteParseOutcome(build, outcome)
		if not itemObj then
			row.error = outcomeWhy or "PoB can't read this item"
			row.reason = row.error
			row.status = {
				pobCalculable = false,
				structurallyValid = false,
				structurallyVerified = false,
				provenInvalid = true,
				uncertain = false,
				validity = "invalid",
				modifiable = false,
				reachable = false,
				reachableKnown = false,
				reasons = {
					pobCalculable = jsonArray({ row.error }),
					structurallyValid = jsonArray({ }),
					uncertain = jsonArray({ }),
					reachable = jsonArray({ }),
					modifiable = jsonArray({ }),
				},
			}
		else
			row.valid = true
			local inspected = inspectItem(itemObj)
			row.status = inspected.status
			row.item = inspected.item
			row.warnings = inspected.warnings
			if not inspected.status.pobCalculable then
				row.error = "PoB can't read this item's base"
				row.reason = row.error
			elseif not slotName then
				row.error = "there is no item slot to compare this outcome in"
				row.reason = row.error
			else
				local output = averagedOutput(build, { repSlotName = slotName, repItem = itemObj })
				if output then
					local value = statValue(output, stat)
					local delta = value - baseValue
					row.evaluated = true
					row.slot = slotName
					row.stat = stat
					row.value = value
					row.delta = delta
					row.metrics = { [stat] = value }
					row.deltas = { [stat] = delta }
				else
					row.error = ("PoB returned no calculation for this item in slot '%s'"):format(tostring(slotName))
					row.reason = row.error
				end
			end
		end
		t_insert(outcomeRows, row)
	end
	local evaluatedOutcomes = 0
	local invalidOutcomes = 0
	for _, row in ipairs(outcomeRows) do
		if row.evaluated then evaluatedOutcomes = evaluatedOutcomes + 1 end
		if not row.valid then invalidOutcomes = invalidOutcomes + 1 end
	end
	if invalidOutcomes > 0 then
		t_insert(warnings, ("%d supplied outcome item%s could not be read; see the per-outcome errors"):format(invalidOutcomes, invalidOutcomes == 1 and "" or "s"))
	end
	local scenario = Combat.Scenario(build)
	local conversionProvenance = { }
	local seenProvenance = { }
	local function recordQuoteConversions(list)
		for _, entry in ipairs(list or { }) do
			addUniqueEntry(conversionProvenance, seenProvenance, copyTableShallow(entry),
				table.concat({ tostring(entry.from), tostring(entry.to), tostring(entry.rate), tostring(entry.source), tostring(entry.observedAt), tostring(entry.depth) }, "|"))
		end
	end
	recordQuoteConversions(resolvedTotal.conversions)
	recordQuoteConversions(buyComparison.conversions)
	local initialInspected = inspectItem(item)
	local result = {
		method = "caller_supplied_route_quote",
		item = initialInspected.item,
		status = initialInspected.status,
		route = {
			valid = routeValid and true or false,
			stepCount = #steps,
			steps = jsonArray(steps),
			note = "Steps are caller-supplied; no automatic route search, policy search or prescribed workflow is performed.",
		},
		steps = jsonArray(steps),
		attempts = attempts,
		costPerAttempt = costPerAttempt,
		totalCost = totalCost,
		costKnown = resolvedTotal.known and true or false,
		costCurrency = resolvedTotal.currency,
		costByCurrency = copyTableShallow(resolvedTotal.byCurrency or { }),
		costUnknownReasons = jsonArray(resolvedTotal.unknownReasons or { }),
		unknownReasons = jsonArray(resolvedTotal.unknownReasons or { }),
		conversions = jsonArray(resolvedTotal.conversions or { }),
		conversionProvenance = jsonArray(conversionProvenance),
		outcomeGuaranteed = false,
		guaranteeNote = guaranteeNote,
		buyComparison = buyComparison,
		outcomes = jsonArray(outcomeRows),
		outcomeEvaluation = {
			slot = slotName,
			stat = stat,
			base = baseValue,
			evaluated = evaluatedOutcomes,
			invalid = invalidOutcomes,
			total = #outcomeRows,
			method = "pob_calculator",
			hypothetical = true,
			scenario = scenario,
			note = "Caller-supplied outcome items are calculated in the target slot without changing the build; invalid outcome text is reported per outcome.",
		},
		scenario = scenario,
		warnings = jsonArray(warnings),
		limits = jsonArray({
			"Lightweight caller-supplied quote only: no success probabilities, expected cost per success, percentiles, spend distributions or expected-success estimates are reported.",
			"Unknown prices and unknown material quantities remain unknown (costKnown=false with unknownReasons), never zero.",
			"Specified attempts are priced as repetitions of the route and do not guarantee any outcome.",
			"No automatic route search, policy search or workflow is prescribed.",
		}),
	}
	local stopReason = Work.Reason()
	if stopReason then
		result.partial = true
		Work.Mark(result, stopReason, {
			steps = #steps,
			outcomes = #outcomeRows,
			complete = false,
		})
	end
	return result
end

-- Observe fresh item text or listing against a previous item ---------------------------------------------------

local function copyDeep(value)
	if type(value) ~= "table" then
		return value
	end
	local copy = { }
	for key, item in pairs(value) do
		copy[key] = copyDeep(item)
	end
	return setmetatable(copy, getmetatable(value))
end

local function copyList(value)
	if type(value) ~= "table" then
		return jsonArray({ })
	end
	return jsonArray(copyDeep(value))
end

local function listingRaw(listing)
	if type(listing) == "string" then
		return listing, nil
	end
	if type(listing) ~= "table" then
		return nil, "listing is not text or a table"
	end
	local raw = listing.raw or listing.text or listing.itemRaw or listing.itemText or listing.modText
	if type(raw) == "string" and raw ~= "" then
		return raw, nil
	end
	if type(listing.item) == "string" and listing.item ~= "" then
		return listing.item, nil
	end
	if type(listing.item) == "table" then
		local nested = listing.item.raw or listing.item.text
		if type(nested) == "string" and nested ~= "" then
			return nested, nil
		end
	end
	-- A listing table may carry only header fields.
	local rarity = listing.rarity
	local name = listing.name or listing.title
	local base = listing.base or listing.baseName or listing.type
	if rarity or name or base then
		local lines = { }
		if rarity then t_insert(lines, "Rarity: " .. tostring(rarity):upper()) end
		if name then t_insert(lines, tostring(name)) end
		if base and base ~= name then t_insert(lines, tostring(base)) end
		return table.concat(lines, "\n"), "listing has no modifier text; only header fields were provided"
	end
	return nil, "listing has no item text"
end

local function affixKey(affix)
	if affix.modId then
		return "mod:" .. tostring(affix.modId)
	end
	return "lines:" .. table.concat(affix.lines or { }, "|")
end

local function describeAffix(affix)
	return {
		modId = affix.modId,
		group = affix.group,
		affix = affix.affix,
		side = affix.side,
		tier = affix.tier,
		lines = jsonArray(affix.lines or { }),
		rollRanges = jsonArray(affix.rollRanges or { }),
		ambiguous = affix.ambiguous and true or false,
	}
end

local function normalisePredictionChanges(raw)
	if type(raw) == "string" then
		return jsonArray({ { detail = raw } })
	end
	if type(raw) ~= "table" then
		return jsonArray({ })
	end
	local list = raw.changes or raw.predictedChanges or raw.expectedChanges or raw.observedChanges
	if type(list) == "table" then
		return copyList(list)
	end
	if #raw > 0 then
		return copyList(raw)
	end
	if raw.field ~= nil or raw.kind ~= nil or raw.modId ~= nil or raw.change ~= nil
		or raw.detail ~= nil or raw.after ~= nil or raw.before ~= nil then
		return jsonArray({ copyDeep(raw) })
	end
	local keys = { }
	for key in pairs(raw) do
		t_insert(keys, key)
	end
	t_sort(keys, function(a, b) return tostring(a) < tostring(b) end)
	local converted = { }
	for _, key in ipairs(keys) do
		local value = raw[key]
		if type(value) == "table" then
			local entry = copyDeep(value)
			entry.field = entry.field or tostring(key)
			t_insert(converted, entry)
		elseif value ~= nil then
			t_insert(converted, { field = tostring(key), after = value })
		end
	end
	return jsonArray(converted)
end

local function predictionChangesMatch(predicted, observed)
	if type(predicted) ~= "table" or type(observed) ~= "table" then
		return tostring(predicted) == tostring(observed)
	end
	local compared = false
	for _, key in ipairs({ "field", "change", "modId", "group", "side", "after", "before", "socket", "slot" }) do
		if predicted[key] ~= nil and observed[key] ~= nil then
			compared = true
			if predicted[key] ~= observed[key] then
				return false
			end
		end
	end
	if compared then
		return true
	end
	local predictedText = predicted.detail or predicted.text or predicted.message
	local observedText = observed.detail or observed.text or observed.message
	if predictedText ~= nil and observedText ~= nil then
		return tostring(predictedText) == tostring(observedText)
	end
	return false
end

function Crafting.Observe(build, request)
	request = type(request) == "table" and request or { }
	local newRaw, listingNote = nil, nil
	if type(request.raw) == "string" and request.raw ~= "" then
		newRaw = request.raw
	elseif type(request.text) == "string" and request.text ~= "" then
		newRaw = request.text
	elseif request.listing ~= nil then
		newRaw, listingNote = listingRaw(request.listing)
	end
	local function attachPrediction(result)
		local rawPrediction = request.predictedChanges or request.predicted or request.prediction
			or request.expectedChanges or request.expected or request.planPrediction
		if rawPrediction == nil and type(request.plan) == "table" then
			rawPrediction = request.plan.predictedChanges or request.plan.prediction
				or request.plan.expectedChanges or request.plan.expected
		end
		if rawPrediction == nil or rawPrediction == false then
			return result
		end
		local predictedList = normalisePredictionChanges(rawPrediction)
		local rows = { }
		local unmatchedPredicted = { }
		local used = { }
		local matchedCount = 0
		for predictedIndex, predicted in ipairs(predictedList) do
			local matchIndex, matchObserved
			for observedIndex, observedChange in ipairs(result.observedChanges) do
				if not used[observedIndex] and predictionChangesMatch(predicted, observedChange) then
					matchIndex = observedIndex
					matchObserved = observedChange
					break
				end
			end
			if matchIndex ~= nil then
				used[matchIndex] = true
				matchedCount = matchedCount + 1
			else
				t_insert(unmatchedPredicted, copyDeep(predicted))
			end
			t_insert(rows, {
				index = predictedIndex,
				predicted = copyDeep(predicted),
				matched = matchIndex ~= nil,
				observedIndex = matchIndex,
				observed = matchIndex ~= nil and copyDeep(matchObserved) or nil,
			})
		end
		local unexpectedObserved = { }
		for observedIndex, observedChange in ipairs(result.observedChanges) do
			if not used[observedIndex] then
				t_insert(unexpectedObserved, copyDeep(observedChange))
			end
		end
		result.predictedChanges = predictedList
		result.predictionComparison = {
			supplied = true,
			matches = #unmatchedPredicted == 0 and #unexpectedObserved == 0,
			matchedCount = matchedCount,
			predictedCount = #predictedList,
			observedCount = #result.observedChanges,
			rows = jsonArray(rows),
			unmatchedPredicted = jsonArray(unmatchedPredicted),
			unexpectedObserved = jsonArray(unexpectedObserved),
			note = "Predicted changes are caller-supplied expectations; observed changes are reconciled from the observed item and are kept separate.",
		}
		return result
	end
	if not newRaw or newRaw == "" then
		error("observe needs fresh item text (raw, text or listing item text)", 0)
	end
	local newItem, why = parseItem(newRaw)
	if not newItem then
		error(why or "PoB can't read the observed item", 0)
	end
	local newInspect = inspectItem(newItem)
	local previous = nil
	if request.previous ~= nil then
		local prevItem, prevWhy
		if type(request.previous) == "string" then
			prevItem, prevWhy = parseItem(request.previous)
		elseif type(request.previous) == "table" and type(request.previous.BuildRaw) == "function" and request.previous.base then
			prevItem = request.previous
		elseif type(request.previous) == "table" then
			local selector = copyTableShallow(request.previous)
			if selector.raw or selector.text or selector.id ~= nil or selector.item or selector.slot then
				prevItem, prevWhy = itemFromRequest(build, selector)
			end
		end
		if not prevItem then
			error(prevWhy or "PoB can't read the previous item", 0)
		end
		previous = prevItem
	elseif request.previousRaw or request.previousText then
		local prevItem, prevWhy = parseItem(request.previousRaw or request.previousText)
		if not prevItem then
			error(prevWhy or "PoB can't read the previous item", 0)
		end
		previous = prevItem
	elseif request.slot and build and build.itemsTab then
		local slot = build.itemsTab.slots[request.slot]
		previous = slot and build.itemsTab.items[slot.selItemId]
	end
	local changes = { }
	local uncertain = { }
	local missing = { }
	if listingNote then
		t_insert(missing, listingNote)
		t_insert(uncertain, "listing fields are incomplete; modifier state may be missing")
	end
	if not newInspect.item.itemLevel then
		t_insert(missing, "item level is missing from the observed item")
	end
	if #newInspect.item.unreadLines > 0 then
		t_insert(uncertain, ("%d observed modifier line(s) cannot be read by PoB"):format(#newInspect.item.unreadLines))
	end
	if #newInspect.item.unmatchedLines > 0 then
		t_insert(uncertain, ("%d observed modifier line(s) were not matched to an affix"):format(#newInspect.item.unmatchedLines))
	end
	if #newInspect.item.ambiguousMatches > 0 then
		t_insert(uncertain, ("%d observed affix group(s) matched multiple modifiers"):format(#newInspect.item.ambiguousMatches))
	end
	local headerOnly = listingNote ~= nil
	local uncertainModifierState = listingNote ~= nil
		or #newInspect.item.unreadLines > 0
		or #newInspect.item.unmatchedLines > 0
		or #newInspect.item.ambiguousMatches > 0
	if uncertainModifierState then
		t_insert(uncertain, "modifier text is missing or uncertain; affix and modifier-line removals are not asserted")
	end
	if previous then
		local prevInspect = inspectItem(previous)
		local function addChange(field, before, after, detail, extra)
			local change = {
				field = field,
				before = before,
				after = after,
				detail = detail,
			}
			if extra then
				for key, value in pairs(extra) do change[key] = value end
			end
			t_insert(changes, change)
		end
		if previous:BuildRaw() ~= newItem:BuildRaw() then
			local function fieldChange(name, before, after)
				if before ~= after then
					addChange(name, before, after, ("%s: %s -> %s"):format(name, tostring(before), tostring(after)))
				end
			end
			fieldChange("name", previous.name or previous.title, newItem.name or newItem.title)
			fieldChange("base", previous.baseName, newItem.baseName)
			fieldChange("rarity", previous.rarity, newItem.rarity)
			if not headerOnly then
				if tonumber(newItem.itemLevel) ~= nil then
					fieldChange("itemLevel", tonumber(previous.itemLevel), tonumber(newItem.itemLevel))
				end
				fieldChange("quality", tonumber(previous.quality) or 0, tonumber(newItem.quality) or 0)
				fieldChange("sockets", previous.itemSocketCount or 0, newItem.itemSocketCount or 0)
				for flag, value in pairs(newInspect.item.flags) do
					local before = prevInspect.item.flags[flag] and true or false
					if before ~= value then
						addChange("flag." .. flag, before, value, ("%s: %s -> %s"):format(flag, tostring(before), tostring(value)))
					end
				end
				local prevRunes = prevInspect.item.runes or { }
				local newRunes = newInspect.item.runes or { }
				local maxSockets = m_max(#prevRunes, #newRunes)
				for index = 1, maxSockets do
					local before = prevRunes[index] or false
					local after = newRunes[index] or false
					if before ~= after then
						addChange("rune", before, after, ("socket %d: %s -> %s"):format(index, tostring(before or "empty"), tostring(after or "empty")), { socket = index })
					end
				end
				local prevEnchants = prevInspect.item.enchantLines or { }
				local newEnchants = newInspect.item.enchantLines or { }
				local maxEnchants = m_max(#prevEnchants, #newEnchants)
				for index = 1, maxEnchants do
					local before = prevEnchants[index]
					local after = newEnchants[index]
					if before ~= after then
						if not (before and not after and uncertainModifierState) then
							local kind = not before and "added" or not after and "removed" or "changed"
							addChange("enchant", before, after, ("enchant slot %d: %s -> %s"):format(index, tostring(before or "empty"), tostring(after or "empty")), {
								change = kind,
								slot = index,
							})
						end
					end
				end
			end
			local prevByKey = { }
			for _, affix in ipairs(prevInspect.item.affixes) do
				prevByKey[affixKey(affix)] = affix
			end
			local newByKey = { }
			for _, affix in ipairs(newInspect.item.affixes) do
				local key = affixKey(affix)
				newByKey[key] = affix
				local before = prevByKey[key]
				if not before then
					addChange("affix", nil, describeAffix(affix), "affix added: " .. tostring(affix.modId or affix.affix or table.concat(affix.lines or { }, "; ")), {
						change = "added",
						modId = affix.modId,
						group = affix.group,
						side = affix.side,
					})
				else
					local beforeText = table.concat(before.lines or { }, "\n")
					local afterText = table.concat(affix.lines or { }, "\n")
					if beforeText ~= afterText then
						addChange("affix", describeAffix(before), describeAffix(affix), "affix changed: " .. tostring(affix.modId or affix.affix or ""), {
							change = "changed",
							modId = affix.modId,
							group = affix.group,
							side = affix.side,
						})
					end
				end
			end
			if not uncertainModifierState then
				for key, before in pairs(prevByKey) do
					if not newByKey[key] then
						addChange("affix", describeAffix(before), nil, "affix removed: " .. tostring(before.modId or before.affix or table.concat(before.lines or { }, "; ")), {
							change = "removed",
							modId = before.modId,
							group = before.group,
							side = before.side,
						})
					end
				end
			end
			local prevLines = previous.explicitModLines or { }
			local newLines = newItem.explicitModLines or { }
			local prevLineSet = { }
			for _, line in ipairs(prevLines) do
				prevLineSet[tostring(line.line)] = (prevLineSet[tostring(line.line)] or 0) + 1
			end
			local newLineSet = { }
			for _, line in ipairs(newLines) do
				local text = tostring(line.line)
				newLineSet[text] = (newLineSet[text] or 0) + 1
				if not prevLineSet[text] then
					addChange("modifierLine", nil, text, "modifier line added: " .. text, { change = "added" })
				end
			end
			if not uncertainModifierState then
				for text, count in pairs(prevLineSet) do
					if not newLineSet[text] then
						addChange("modifierLine", text, nil, "modifier line removed: " .. text, { change = "removed" })
					end
				end
			end
			if #changes == 0 then
				addChange("raw", "changed", "changed", "item text changed without a recognized field difference")
			end
		end
	else
		t_insert(missing, "previous item was not supplied; only the observed item was inspected")
	end
	local updated = {
		changed = #changes > 0,
		item = newInspect.item,
		status = newInspect.status,
		warnings = newInspect.warnings,
		raw = newItem:BuildRaw(),
	}
	local observed = {
		raw = newItem:BuildRaw(),
		sourceRaw = newRaw,
		item = newInspect.item,
		status = newInspect.status,
		warnings = newInspect.warnings,
	}
	local result = {
		updated = updated,
		status = newInspect.status,
		changes = jsonArray(changes),
		observedChanges = jsonArray(copyDeep(changes)),
		uncertainInterpretations = jsonArray(uncertain),
		missingInformation = jsonArray(missing),
		observed = observed,
	}
	return attachPrediction(result)
end

return Crafting
