-- Path of Building (fork)
--
-- Module: Engine / Checks
-- "What's wrong?": missing attributes, uncapped resistances, supports that do nothing, unread item lines, disabled
-- skills and mechanics PoB cannot calculate reliably (triggered skills assumed self-cast, averaged uptimes, custom
-- modifiers). Read-only; PoB's own calculation and warnings are the source wherever it has them.
--
local jsonArray
local function arr(list)
	return setmetatable(list, { __jsontype = "array" })
end
jsonArray = arr

local Checks = { }

local function plain(text)
	text = tostring(text or "")
	text = text:gsub("%^x%x%x%x%x%x%x", ""):gsub("%^%d", "")
	return text
end

local function nameOfGem(gem)
	local data = gem and (gem.gemData or gem.grantedEffect)
	return gem and (gem.nameSpec ~= "" and gem.nameSpec or data and data.name) or "gem"
end

local function activeSkillsOf(build, group)
	local env = build.calcsTab.mainEnv
	local list = { }
	if group.displaySkillList then
		for _, skill in ipairs(group.displaySkillList) do
			table.insert(list, skill)
		end
	end
	if #list == 0 and env and env.player and env.player.activeSkillList then
		for _, skill in ipairs(env.player.activeSkillList) do
			if skill.socketGroup == group then
				table.insert(list, skill)
			end
		end
	end
	return list
end

local function add(rows, severity, key, title, detail, extra)
	table.insert(rows, {
		key = key,
		severity = severity,
		title = title,
		detail = detail or "",
		slot = extra and extra.slot or nil,
		item = extra and extra.item or nil,
		group = extra and extra.group or nil,
	})
end

function Checks.Run(build)
	local rows = { }
	local output = build.calcsTab.mainOutput or { }

	-- Attribute requirements of equipped items and gems
	for _, attr in ipairs({ "Str", "Dex", "Int" }) do
		local need = tonumber(output["Req" .. attr]) or 0
		local have = tonumber(output[attr]) or 0
		if need > have then
			local source = output["Req" .. attr .. "Item"]
			local what
			if type(source) == "table" then
				if source.source == "Item" and source.sourceItem then
					what = source.sourceItem.name
				elseif source.source == "Gem" and source.sourceGem then
					what = source.sourceGem.nameSpec or (source.sourceGem.gemData and source.sourceGem.gemData.name)
				elseif source.source == "Support Gems" then
					what = "support gems"
				end
			end
			local label = ({ Str = "Strength", Dex = "Dexterity", Int = "Intelligence" })[attr]
			add(rows, "error", "attribute." .. attr,
				("Missing %d %s (have %d)"):format(need - have, label, have),
				what and ("Required by " .. tostring(what) .. ".") or "An equipped item or gem needs more of this attribute.")
		end
	end

	-- Uncapped resistances
	for _, element in ipairs({ "Fire", "Cold", "Lightning", "Chaos" }) do
		if not (element == "Chaos" and output.ChaosInoculation) then
			local missing = tonumber(output["Missing" .. element .. "Resist"]) or 0
			if missing > 0.5 then
				local have = tonumber(output[element .. "Resist"]) or 0
				local max = have + missing
				add(rows, "warning", "resist." .. element,
					("%s resistance is %d%% below its %d%% cap"):format(element, math.floor(missing + 0.5), math.floor(max + 0.5)),
					("Currently %d%%."):format(math.floor(have + 0.5)))
			end
		end
	end

	-- Supports that cannot apply to the active skills of their group
	local skillsTab = build.skillsTab
	for groupIndex, group in ipairs(skillsTab.socketGroupList) do
		local activeSkills = activeSkillsOf(build, group)
		local label = group.displayLabel or group.label or ("Group " .. groupIndex)
		for slot, gem in ipairs(group.gemList or { }) do
			-- A skill an item grants can have no gem: PoB knows it by its granted effect
			if not gem.gemData and not gem.grantedEffect then
				add(rows, "warning", "gem.unknown." .. groupIndex .. "." .. slot,
					"PoB doesn't know " .. nameOfGem(gem),
					("In %s. It counts for nothing until PoB has its data."):format(label),
					{ group = groupIndex })
			elseif gem.gemData and gem.gemData.grantedEffect and gem.gemData.grantedEffect.support then
				if gem.enabled and #activeSkills > 0 then
					local supports = false
					for _, active in ipairs(activeSkills) do
						if calcLib.canGrantedEffectSupportActiveSkill(gem.gemData.grantedEffect, active) then
							supports = true
							break
						end
					end
					if not supports then
						add(rows, "warning", "support.unusable." .. groupIndex .. "." .. slot,
							nameOfGem(gem) .. " cannot apply to any active skill in " .. label,
							"It is enabled in the socket group but supports nothing there.",
							{ group = groupIndex })
					end
				end
				local effect = gem.supportEffect or gem.displayEffect
				if effect and effect.superseded then
					add(rows, "info", "support.superseded." .. groupIndex .. "." .. slot,
						nameOfGem(gem) .. " is superseded in " .. label,
						"Another support in the group gives the same effect more strongly, so this one does nothing.",
						{ group = groupIndex })
				end
			end
		end
	end

	-- Unread item lines on equipped items
	local env = build.calcsTab.mainEnv
	for _, slot in ipairs(build.itemsTab.orderedSlots) do
		local item = build.itemsTab.items[slot.selItemId]
		if item then
			local unread = { }
			for _, listName in ipairs({ "implicitModLines", "explicitModLines", "runeModLines", "enchantModLines" }) do
				for _, line in ipairs(item[listName] or { }) do
					if line.extra and item:CheckModLineVariant(line) and not line.disabled then
						table.insert(unread, plain(line.line))
					end
				end
			end
			if #unread > 0 then
				add(rows, "warning", "item.unread." .. slot.slotName,
					("%d line%s of %s PoB cannot read"):format(#unread, #unread == 1 and "" or "s", item.name or slot.slotName),
					table.concat(unread, "; "),
					{ slot = slot.slotName, item = item.name })
			end
		end
	end

	-- Unsupported or disabled skills, and assumptions PoB makes
	local mainSkill = env and env.player and env.player.mainSkill
	if mainSkill then
		if mainSkill.disableReason then
			add(rows, "error", "skill.main.disabled", "The main skill is disabled",
				plain(mainSkill.disableReason))
		end
		if mainSkill.infoMessage or mainSkill.infoMessage2 then
			local text = plain(((mainSkill.infoMessage or "") .. " " .. (mainSkill.infoMessage2 or "")):gsub("%s+$", ""))
			add(rows, "warning", "skill.mechanics", "PoB assumes a mechanic for the main skill",
				text)
		end
	end
	if env and env.player and env.player.activeSkillList then
		for index, skill in ipairs(env.player.activeSkillList) do
			if skill ~= mainSkill and skill.disableReason and skill.socketGroup and skill.socketGroup.enabled then
				local effect = skill.activeEffect and skill.activeEffect.grantedEffect
				add(rows, "warning", "skill.disabled." .. index,
					"Skill " .. (effect and effect.name or index) .. " is disabled",
					plain(skill.disableReason))
			end
		end
	end

	-- PoB's own warnings under the sidebar
	local warnings = build.controls and build.controls.warnings
	for index, line in ipairs(warnings and warnings.lines or { }) do
		add(rows, "warning", "pob.warning." .. index, plain(line), "")
	end

	-- Configuration and calculation limits
	local configSet = build.configTab.configSets[build.configTab.activeConfigSetId]
	if configSet then
		local custom = { }
		for _, entry in ipairs(configSet.customModsList or { }) do
			if entry.enabled and type(entry.text) == "string" and entry.text:match("%S") then
				table.insert(custom, entry.text)
			end
		end
		if #custom > 0 then
			add(rows, "info", "config.custom",
				"Custom configuration modifiers are typed in, not parsed from the game",
				table.concat(custom, " | "))
		end
	end
	if #(build.slopUptimes or { }) > 0 then
		add(rows, "info", "uptimes.approximation", "Uptimes are averaged, not simulated",
			"The build's numbers are averaged over the uptime states as if they were independent; effects that do not add linearly can differ.")
	end

	table.sort(rows, function(a, b)
		local rank = { error = 1, warning = 2, info = 3 }
		if rank[a.severity] ~= rank[b.severity] then
			return rank[a.severity] < rank[b.severity]
		end
		return a.key < b.key
	end)
	local counts = { error = 0, warning = 0, info = 0 }
	for _, row in ipairs(rows) do
		counts[row.severity] = counts[row.severity] + 1
	end
	return { problems = jsonArray(rows), counts = counts }
end

return Checks
