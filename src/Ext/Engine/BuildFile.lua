-- Path of Building (fork)
--
-- Module: Engine / BuildFile
-- Opens a .build file of the game's build planner (the format Modules/BuildExportPoE2.lua writes) as a build:
-- one file, one build. Makes a fresh build, fills in the class and ascendancy, the passives (and their weapon
-- sets), the skill groups with their supports and the items on their slots, and returns the build as PoB saves
-- it. What PoB can't take (unknown gems, ascendancies, passives, items) is returned as a list and written into the
-- build's notes: nothing is dropped silently.
--
-- The slots are data.buildFileInventorySlotMap read backwards; Mobalytics' "Charm1" with slot_x 0 to 2 is
-- accepted as well as PoB's own "Flask1" with slot_x 2 to 4. Items come from additional_text, which is all the
-- format has: the first lines are the name and base, the rest are mods (all read as explicit mods).
--
local dkjson = require("dkjson")
local t_insert = table.insert

local BuildFile = { }

-- Text of the planner's markup, "<rgb(1, 2, 3)>{text}", "<red>{text}", as plain lines
local function plain(text)
	text = tostring(text or ""):gsub("<[%w%(%), ]+>", ""):gsub("[{}]", "")
	return text
end

-- A field that is a string, or an object with the string in `key`
local function idOf(entry, key)
	if type(entry) == "string" then
		return entry
	elseif type(entry) == "table" then
		return entry[key or "id"]
	end
end

local function slotTable()
	local slots = { }
	for slotName, mapping in pairs(data.buildFileInventorySlotMap) do
		slots[mapping.id..":"..mapping.slot_x] = slotName
	end
	for index = 0, 2 do
		slots["Charm1:"..index] = "Charm "..(index + 1)
	end
	return slots
end

-- The class and ascendancy ids the file names. The ascendancy is matched by name, ignoring case, against the
-- tree's; without one, the class is the newest whose start node is among the passives.
local function findClass(tree, ascendancy, nodeIds)
	local wanted = ascendancy and ascendancy:lower()
	if wanted then
		for classId, class in pairs(tree.classes) do
			for ascendId, ascend in pairs(class.classes or { }) do
				if ascendId ~= 0 then
					for _, name in ipairs({ ascend.name or "", ascend.id or "", ascend.internalId or "" }) do
						if name:lower() == wanted then
							return classId, ascendId
						end
					end
				end
			end
		end
	end
	local best
	for classId, class in pairs(tree.classes) do
		if nodeIds[class.startNodeId] and (not best or classId > best) then
			best = classId
		end
	end
	return best, 0, wanted ~= nil
end

local function itemText(entry)
	local lines = { }
	for line in (plain(entry.additional_text)):gmatch("[^\r\n]+") do
		line = line:match("^%s*(.-)%s*$")
		if line ~= "" then
			t_insert(lines, line)
		end
	end
	return lines
end

local function makeItem(entry)
	local lines = itemText(entry)
	if #lines < 2 then
		return nil, "no name and base type"
	end
	local raw = { "Rarity: "..(entry.unique_name and "UNIQUE" or "RARE"), lines[1], lines[2], "Implicits: 0" }
	for index = 3, #lines do
		t_insert(raw, lines[index])
	end
	local ok, item = pcall(function() return new("Item"):Item(table.concat(raw, "\n")) end)
	if not ok or not item or not item.base then
		return nil, "PoB doesn't know the base type '"..lines[2].."'"
	end
	return item
end

-- Returns { xml, name, unknowns } for the file's JSON text
function BuildFile.Import(text, fallbackName)
	local file, _, err = dkjson.decode(text)
	if type(file) ~= "table" then
		error("that isn't a build file: "..tostring(err), 0)
	end
	local unknowns = { }
	local function unknown(kind, what)
		t_insert(unknowns, kind..": "..what)
	end

	newBuild()
	local spec = build.spec
	local tree = spec.tree

	-- Passives: ids are the tree's string ids; numbers are tried as node ids
	local byString = { }
	for id, node in pairs(spec.nodes) do
		if node.stringId then
			byString[node.stringId] = id
		end
	end
	local hashList, weaponSets, nodeIds, asked = { }, { }, { }, { }
	for _, entry in ipairs(file.passives or { }) do
		local ref = idOf(entry)
		local id = byString[tostring(ref)] or (spec.nodes[tonumber(ref)] and tonumber(ref))
		if id then
			t_insert(hashList, id)
			nodeIds[id] = true
			asked[id] = tostring(ref)
			if type(entry) == "table" and tonumber(entry.weapon_set) and tonumber(entry.weapon_set) > 0 then
				weaponSets[id] = tonumber(entry.weapon_set)
			end
		else
			unknown("passive", tostring(ref))
		end
	end
	local classId, ascendId, ascendMissing = findClass(tree, type(file.ascendancy) == "string" and file.ascendancy ~= "" and file.ascendancy or nil, nodeIds)
	if not classId then
		error("can't tell the class: the file names no ascendancy and its passives don't start at a class", 0)
	end
	if ascendMissing then
		unknown("ascendancy", tostring(file.ascendancy))
	end
	spec:ImportFromNodeList(nil, classId, ascendId, 0, hashList, weaponSets, { }, { })
	for id, ref in pairs(asked) do
		if not spec.allocNodes[id] then
			unknown("passive", ref.." (not connected to the class, PoB leaves it out)")
		end
	end

	-- Skills
	local skillsTab = build.skillsTab
	local firstKnown
	local function gem(entry, isSupport)
		local gameId = idOf(entry)
		local variants = gameId and data.gemsByGameId[gameId]
		local gemData = variants and (variants[next(variants)])
		if variants then
			for _, candidate in pairs(variants) do
				if not gemData or candidate.variantId == "Default" then gemData = candidate end
			end
		end
		local instance = { enabled = true, count = 1, level = 1, quality = 0, enableGlobal1 = true, enableGlobal2 = true }
		if gemData then
			instance.gemId, instance.nameSpec, instance.skillId, instance.gemData = gemData.id, gemData.name, gemData.grantedEffectId, gemData
			instance.level = skillsTab:ProcessGemLevel(gemData)
		else
			unknown(isSupport and "support gem" or "gem", tostring(gameId))
			instance.nameSpec = tostring(gameId):gsub("^.*/", ""):gsub("^SkillGem", "")
		end
		return instance, gemData
	end
	for _, skill in ipairs(file.skills or { }) do
		local group = { label = "", enabled = true, gemList = { } }
		local active, activeData = gem(skill, false)
		t_insert(group.gemList, active)
		if type(skill) == "table" then
			for _, support in ipairs(skill.support_skills or { }) do
				t_insert(group.gemList, (gem(support, true)))
			end
		end
		t_insert(skillsTab.socketGroupList, group)
		if activeData and not firstKnown then
			firstKnown = #skillsTab.socketGroupList
		end
	end
	if firstKnown then
		build.mainSocketGroup = firstKnown
	end

	-- Items
	local slots = slotTable()
	local itemsTab = build.itemsTab
	for _, entry in ipairs(file.inventory_slots or { }) do
		local slotName = type(entry) == "table" and slots[tostring(entry.inventory_id)..":"..tostring(entry.slot_x or 0)]
		if not slotName then
			unknown("item slot", type(entry) == "table" and tostring(entry.inventory_id)..":"..tostring(entry.slot_x or 0) or "?")
		elseif entry.additional_text and entry.additional_text ~= "" then
			local item, why = makeItem(entry)
			if item then
				itemsTab:AddItem(item, true)
				itemsTab.activeItemSet[slotName].selItemId = item.id
			else
				unknown("item in "..slotName, why.." ("..(itemText(entry)[1] or "empty")..")")
			end
		end
	end

	-- Notes
	local notes = { }
	for _, key in ipairs({ "name", "author", "description" }) do
		if type(file[key]) == "string" and file[key] ~= "" then
			t_insert(notes, plain(file[key]))
		end
	end
	if #unknowns > 0 then
		t_insert(notes, "")
		t_insert(notes, "Not imported from the build file:")
		for _, line in ipairs(unknowns) do
			t_insert(notes, "- "..line)
		end
	end
	build.notesTab.controls.edit:SetText(table.concat(notes, "\n"))

	local xml = build:SaveDB("BuildFile")
	if type(xml) ~= "string" then
		error("PoB couldn't write the build", 0)
	end
	return { xml = xml, name = type(file.name) == "string" and file.name ~= "" and file.name or fallbackName, unknowns = unknowns }
end

return BuildFile
