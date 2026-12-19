-- Path of Slop: the Knight's Squire companion.
-- Imports the character API's separate `squire` items into a "Squire" item set and attaches it to Summon
-- Squire; runtime hooks make that minion use the set's items and the socketed skill gems in its meta group.
local Squire = { }

local SET_TITLE = "Squire"
local SLOT_MAP = {
	MercenaryCompanionWeapon = "Weapon 1",
	MercenaryCompanionOffhand = "Weapon 2",
	MercenaryCompanionHelm = "Helmet",
	MercenaryCompanionBodyArmour = "Body Armour",
	MercenaryCompanionGloves = "Gloves",
	MercenaryCompanionBoots = "Boots",
}
local SET_SLOTS = { "Weapon 1", "Weapon 2", "Helmet", "Body Armour", "Gloves", "Boots" }

local function isSquire(effect)
	return effect and effect.id == "SquireCompanionPlayer"
end

local function squireGemInGroup(group)
	for _, gem in ipairs(group and group.gemList or { }) do
		local effect = gem.gemData and gem.gemData.grantedEffect or gem.grantedEffect
		if isSquire(effect) then
			return gem
		end
	end
end

local function findSet(itemsTab)
	for _, id in ipairs(itemsTab.itemSetOrderList) do
		local set = itemsTab.itemSets[id]
		if set and set.title == SET_TITLE then
			return set
		end
	end
end

function Squire.Import(importTab, charData)
	local build = importTab.build
	local itemsTab = build.itemsTab
	local squireGem
	for _, group in ipairs(build.skillsTab.socketGroupList) do
		squireGem = squireGem or squireGemInGroup(group)
	end
	local list = type(charData.squire) == "table" and charData.squire or { }
	local set = findSet(itemsTab)
	if not set then
		if not squireGem and #list == 0 then
			return
		end
		set = itemsTab:NewItemSet(nil, SET_TITLE)
	end
	for _, slot in ipairs(SET_SLOTS) do
		if set[slot] then
			set[slot].selItemId = 0
		end
	end
	for _, itemData in ipairs(list) do
		local slot = SLOT_MAP[itemData.inventoryId]
		if slot and set[slot] then
			importTab:ImportItem(itemData, slot, set.id)
		end
	end
	-- The Summon Squire gem selects this item set for its minion.
	if squireGem then
		squireGem.skillMinionItemSet = set.id
		squireGem.skillMinionItemSetCalcs = set.id
	end
end

-- The active skills in a Summon Squire meta group belong to the Squire, not to the player.
function Squire.SocketGroupSkills(group, skills, env)
	local squireSkill
	for _, skill in ipairs(skills) do
		if isSquire(skill.activeEffect.grantedEffect) then
			squireSkill = skill
			break
		end
	end
	if not squireSkill then
		return
	end
	local minionSkills = { }
	for _, skill in ipairs(skills) do
		if skill ~= squireSkill then
			table.insert(minionSkills, skill)
		end
	end
	if #minionSkills == 0 then
		return
	end
	squireSkill.squireSocketedSkills = minionSkills
	local removed = { }
	for _, skill in ipairs(minionSkills) do
		removed[skill] = true
	end
	for index = #env.player.activeSkillList, 1, -1 do
		if removed[env.player.activeSkillList[index]] then
			table.remove(env.player.activeSkillList, index)
		end
	end
	for index = #skills, 1, -1 do
		skills[index] = nil
	end
	table.insert(skills, squireSkill)
end

-- A Squire is one level below the player.
function Squire.MinionLevel(env, grantedEffect, minion)
	if isSquire(grantedEffect) then
		minion.level = math.max(1, math.min(100, (env.build and env.build.characterLevel or 1) - 1))
	end
end

-- Creates the Squire's active skills from the non-support gems socketed into Summon Squire.
function Squire.MinionSkills(env, activeSkill, minion, calcs)
	if not isSquire(activeSkill.activeEffect.grantedEffect) then
		return false
	end
	local seeds = activeSkill.squireSocketedSkills
	if not seeds or #seeds == 0 then
		return false
	end
	-- If no Squire set was selected, don't let the fallback (the player's first item set) give the Squire the
	-- player's equipment.
	if minion.itemSet and minion.itemSet.title ~= SET_TITLE then
		minion.itemSet = nil
		minion.uses = nil
	end
	local list = { }
	for _, seed in ipairs(seeds) do
		local minionSkill = calcs.createActiveSkill(seed.activeEffect, seed.supportList, env, minion, activeSkill.socketGroup, activeSkill)
		calcs.buildActiveSkillModList(env, minionSkill)
		local skillFlags
		if env.mode == "CALCS" then
			skillFlags = minionSkill.activeEffect.statSetCalcs.skillFlags
		else
			skillFlags = minionSkill.activeEffect.statSet.skillFlags
		end
		skillFlags.minion = true
		skillFlags.minionSkill = true
		skillFlags.haveMinion = true
		minionSkill.skillData.damageEffectiveness = 1 + (activeSkill.skillData.minionDamageEffectiveness or 0) / 100
		table.insert(list, minionSkill)
	end
	minion.activeSkillList = list
	local index
	if env.mode == "CALCS" then
		index = math.max(math.min(activeSkill.activeEffect.srcInstance.skillMinionSkillCalcs or 1, #list), 1)
		activeSkill.activeEffect.srcInstance.skillMinionSkillCalcs = index
	else
		index = math.max(math.min(activeSkill.activeEffect.srcInstance.skillMinionSkill or 1, #list), 1)
		if env.mode == "MAIN" then
			activeSkill.activeEffect.srcInstance.skillMinionSkill = index
		end
	end
	minion.mainSkill = list[index]
	return true
end

-- Squire has +25 to each Attribute per socketed Gem which requires it, doubled for single-Attribute Gems.
function Squire.MinionModDB(env, activeSkill, minion)
	if not isSquire(activeSkill.activeEffect.grantedEffect) then
		return
	end
	local counts = { Str = 0, Dex = 0, Int = 0 }
	for _, gem in ipairs(activeSkill.socketGroup and activeSkill.socketGroup.gemList or { }) do
		local effect = gem.gemData and gem.gemData.grantedEffect or gem.grantedEffect
		local data = gem.gemData
		if data and not isSquire(effect) then
			local attributes = { }
			if (data.reqStr or 0) > 0 then table.insert(attributes, "Str") end
			if (data.reqDex or 0) > 0 then table.insert(attributes, "Dex") end
			if (data.reqInt or 0) > 0 then table.insert(attributes, "Int") end
			local multiplier = #attributes == 1 and 2 or 1
			for _, attribute in ipairs(attributes) do
				counts[attribute] = counts[attribute] + multiplier
			end
		end
	end
	for _, attribute in ipairs({ "Str", "Dex", "Int" }) do
		if counts[attribute] > 0 then
			minion.modDB:NewMod(attribute, "BASE", 25 * counts[attribute], "Squire: socketed gems")
		end
	end
	-- "Allies in your Presence" auras on the Squire's items (Leer Cast and others) reach the player and party;
	-- the Squire's own "reduced Damage" and other local mods stay on the Squire.
	if not env.squireAurasApplied then
		env.squireAurasApplied = true
		for _, value in ipairs(minion.modDB:List(nil, "ExtraAura")) do
			if value.mod then
				if not value.onlyAllies then
					minion.modDB:AddMod(copyTable(value.mod, true))
				end
				env.modDB:AddMod(copyTable(value.mod, true))
			end
		end
	end
end

return Squire
