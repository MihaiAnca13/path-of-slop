-- Path of Building (fork)
--
-- Module: Engine / BuildInfo
-- A new, empty build, and the class, ascendancy and character level of the loaded build, set the way PoB's top bar
-- sets them (buildMode:Init: classDrop, ascendDrop, characterLevel and levelScalingButton).
--
-- Class and ascendancy belong to the passive tree, so a change to them goes into the tree's undo stack, as in PoB.
-- PoB keeps no undo for the character level. Here the level has a stack of its own (LevelHistory, a PoB UndoHandler),
-- which the journal (Ext/Engine/Journal) walks with the others, so that undo takes a level change back too.
--
local m_floor = math.floor
local m_max = math.max
local m_min = math.min
local t_insert = table.insert
local t_sort = table.sort

local BuildInfo = { }

-- PoB's name for a build that has none yet (main:SetMode("BUILD", false, "Unnamed build") under its New button)
BuildInfo.NEW_NAME = "Unnamed build"

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

-- The XML of the build PoB's New button makes. Making it replaces the loaded build of this engine: load the XML
-- afterwards, into every engine.
function BuildInfo.NewXML()
	main:SetMode("BUILD", false, BuildInfo.NEW_NAME)
	runCallback("OnFrame")
	if not build or not build.spec or not build.calcsTab or not build.calcsTab.mainOutput then
		error("PoB didn't make a new build", 0)
	end
	launch.promptMsg = nil
	local xml = build:SaveDB("Engine")
	if type(xml) ~= "string" then
		local message = launch.promptMsg
		launch.promptMsg = nil
		error("PoB couldn't write the new build: "..tostring(message), 0)
	end
	return xml
end

-- The level history of each loaded build. PoB keeps one `build` object and gives it new tabs for every build it
-- loads, so a history is kept per configuration tab: a new build has a new one.
local histories = setmetatable({ }, { __mode = "k" })

-- The undo stack of the character level and its Auto/Manual mode: what buildMode:Save writes as `level` and
-- `characterLevelAutoMode`.
function BuildInfo.LevelHistory(build)
	local tab = build.configTab
	local history = histories[tab]
	if not history then
		history = new("UndoHandler")
		history:UndoHandler()
		function history:CreateUndoState()
			return { level = build.characterLevel, auto = build.characterLevelAutoMode }
		end
		function history:RestoreUndoState(state)
			BuildInfo.ApplyLevel(build, state.level, state.auto)
		end
		history:ResetUndo()
		histories[tab] = history
	end
	return history
end

-- What the level box and the Auto/Manual button do to the build, without an undo state. In Auto, PoB works the level
-- out from the points spent the next time it calculates (buildMode:EstimatePlayerProgress).
function BuildInfo.ApplyLevel(build, level, auto)
	build.characterLevel = level
	build.characterLevelAutoMode = auto and true or false
	build.controls.characterLevel:SetText(level)
	build.controls.levelScalingButton.label = auto and "Auto" or "Manual"
	build.configTab:BuildModList()
	build.modFlag = true
	build.buildFlag = true
end

-- Sets the character level (1 to 100) as typing it into PoB's level box does, which switches the level to Manual; or
-- with `auto` true, switches it to Auto, as PoB's Auto/Manual button does.
function BuildInfo.SetLevel(build, level, auto)
	local wanted, wantAuto
	if auto == true then
		if level ~= nil then
			error("give a level or auto, not both", 0)
		end
		wanted, wantAuto = build.characterLevel, true
	elseif auto == nil or auto == false then
		local number = tonumber(level)
		if not number or number ~= number or number ~= m_floor(number) then
			error("the level is a whole number from 1 to 100, not "..tostring(level), 0)
		end
		wanted, wantAuto = m_min(m_max(number, 1), 100), false
	else
		error("auto is true or left out", 0)
	end
	if wanted == build.characterLevel and wantAuto == build.characterLevelAutoMode then
		return
	end
	BuildInfo.ApplyLevel(build, wanted, wantAuto)
	BuildInfo.LevelHistory(build):AddUndoState()
	runCallback("OnFrame")
end

local function classByName(spec, name)
	for classId, class in pairs(spec.tree.classes) do
		if class.name == name then
			return classId, class
		end
	end
	error("PoB has no class "..tostring(name), 0)
end

-- What the class and ascendancy boxes offer, as buildMode:UpdateClassDropdowns fills them: every class of the build's
-- tree by name, each with its ascendancies ("None" first, then in the tree's order). `connected` is false for a class
-- that changing to would reset the tree, which PoB asks about first (see SetClass).
function BuildInfo.Classes(build)
	local spec = build.spec
	local empty = spec:CountAllocNodes() == 0
	local classes = { }
	for classId, class in pairs(spec.tree.classes) do
		local ascendancies = { }
		for index = 0, #class.classes do
			local ascendClass = class.classes[index]
			if ascendClass then
				t_insert(ascendancies, ascendClass.name)
			end
		end
		t_insert(classes, {
			name = class.name,
			ascendancies = jsonArray(ascendancies),
			connected = classId == spec.curClassId or empty or spec:IsClassConnected(classId),
		})
	end
	t_sort(classes, function(a, b)
		return a.name < b.name
	end)
	return {
		classes = jsonArray(classes),
		className = spec.curClassName,
		ascendancy = spec.curAscendClassName,
		level = build.characterLevel,
		levelAuto = build.characterLevelAutoMode,
	}
end

local function classChanged(build)
	build.spec:AddUndoState()
	build.spec:SetWindowTitleWithBuildClass()
	build.buildFlag = true
	build.treeTab.viewer.searchStrCached = ""
	runCallback("OnFrame")
end

-- Changes the class as PoB's class box does. When nodes are allocated and none of them connects to the new class's
-- start, PoB asks first: `tree` is the answer, "reset" (its Continue: the tree is reset) or "connect" (its Connect
-- Path: the shortest path to the new class's start is allocated first). Without it such a change is refused.
function BuildInfo.SetClass(build, name, tree)
	local spec = build.spec
	local classId, class = classByName(spec, name)
	if classId == spec.curClassId then
		return
	end
	if spec:CountAllocNodes() == 0 or spec:IsClassConnected(classId) then
		spec:SelectClass(classId)
	elseif tree == "reset" then
		spec:SelectClass(classId)
	elseif tree == "connect" then
		if not spec:ConnectToClass(classId) then
			error("PoB found no path from the tree to the "..class.name.." start", 0)
		end
		spec:SelectClass(classId)
	elseif tree == nil then
		error("changing class to "..class.name.." resets the passive tree: say tree = \"reset\" or \"connect\"", 0)
	else
		error("tree is \"reset\" or \"connect\", not "..tostring(tree), 0)
	end
	classChanged(build)
end

-- Changes the ascendancy as PoB's ascendancy box does: one of the class's, or "None".
function BuildInfo.SetAscendancy(build, name)
	local spec = build.spec
	local class = spec.curClass
	for index = 0, #class.classes do
		local ascendClass = class.classes[index]
		if ascendClass and ascendClass.name == name then
			if index ~= spec.curAscendClassId then
				spec:SelectAscendClass(index)
				classChanged(build)
			end
			return
		end
	end
	error(tostring(class.name).." has no ascendancy "..tostring(name), 0)
end

return BuildInfo
