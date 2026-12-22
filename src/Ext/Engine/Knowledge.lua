-- Path of Building (fork)
--
-- Module: Engine / Knowledge
-- Known mechanic support records and comparison of supplied engine/build/snapshot result records. Nothing here invents
-- a calculation or a version diff: when only the current engine is present, or when an alternate revision is not
-- supplied as a result, it says so.
--
local t_insert = table.insert
local t_sort = table.sort

local Sheet = LoadModule("Ext/Engine/Sheet")

local Work = LoadModule("Ext/Engine/Work")

local Knowledge = { }

local function jsonArray(list)
	return setmetatable(list or { }, { __jsontype = "array" })
end

local function trim(text)
	return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function splitLines(text)
	local lines = { }
	for line in tostring(text or ""):gmatch("[^\r\n]+") do
		line = trim(line)
		if line ~= "" and line ~= "--------" then
			t_insert(lines, line)
		end
	end
	return lines
end

local function copyPlain(value)
	if type(value) ~= "table" then
		return value
	end
	local out = { }
	for key, item in pairs(value) do
		out[key] = copyPlain(item)
	end
	return out
end

local function stable(value)
	if type(value) ~= "table" then
		if type(value) == "string" then
			return string.format("%q", value)
		end
		return tostring(value)
	end
	local keys = { }
	for key in pairs(value) do
		t_insert(keys, key)
	end
	t_sort(keys, function(a, b)
		return tostring(a) < tostring(b)
	end)
	local parts = { }
	for _, key in ipairs(keys) do
		t_insert(parts, tostring(key) .. "=" .. stable(value[key]))
	end
	return "{" .. table.concat(parts, ",") .. "}"
end

local function fileExists(relPath)
	local candidates = { relPath }
	if relPath:sub(1, 4) == "src/" then
		t_insert(candidates, relPath:sub(5))
	end
	t_insert(candidates, "../" .. relPath)
	for _, path in ipairs(candidates) do
		local file = io.open(path, "r")
		if file then
			file:close()
			return true
		end
	end
	return false
end

-- Executing engine/data provenance. Unknown is not clean: missing Git/checkout data or an unstated dirty flag keeps
-- dirtyStatus "unknown" instead of reporting a clean execution. Dirty files are names only unless a caller supplies a
-- content digest; two different dirty edits at the same commit therefore must not share one execution identity.
local capabilitiesCache, capabilitiesTried
local function currentCapabilities(build)
	if not capabilitiesTried then
		capabilitiesTried = true
		local ok, Inspect = pcall(LoadModule, "Ext/Engine/Inspect")
		if ok and type(Inspect) == "table" and type(Inspect.Capabilities) == "function" then
			local okCaps, caps = pcall(Inspect.Capabilities, build)
			if okCaps and type(caps) == "table" then
				capabilitiesCache = caps
			end
		end
	end
	return capabilitiesCache
end

local function provenanceRecord(fields, fallback)
	fields = type(fields) == "table" and fields or { }
	fallback = type(fallback) == "table" and fallback or { }
	local out = { }
	for _, key in ipairs({
		"engineVersion", "engineBranch", "platform", "gameVersion", "dataRevision", "treeVersion", "targetVersion",
		"luaRevision", "revision", "commit", "ref", "luaDirty", "dirty", "dirtyStatus", "clean", "unknown",
		"identityKnown", "dirtyContentsKnown", "contentDigest", "artifactDigest", "sourceDigest", "forkRevision",
	}) do
		if fields[key] ~= nil then
			out[key] = fields[key]
		elseif fallback[key] ~= nil then
			out[key] = fallback[key]
		end
	end
	local dirtyFiles = fields.dirtyFiles or fallback.dirtyFiles
	if type(dirtyFiles) == "table" then
		out.dirtyFiles = jsonArray(copyPlain(dirtyFiles))
	end
	local status = fields.dirtyStatus or fallback.dirtyStatus
	local boolDirty = fields.luaDirty
	if boolDirty == nil then boolDirty = fields.dirty end
	if boolDirty == nil then boolDirty = fallback.luaDirty end
	if boolDirty == nil then boolDirty = fallback.dirty end
	if status == nil then
		if boolDirty == true then
			status = "dirty"
		elseif boolDirty == false then
			status = "clean"
		elseif type(dirtyFiles) == "table" and #dirtyFiles > 0 then
			status = "dirty"
		else
			status = "unknown"
		end
	end
	if status ~= "dirty" and status ~= "clean" and status ~= "unknown" then
		status = tostring(status)
	end
	if status == "dirty" and boolDirty == nil then
		boolDirty = true
	elseif status == "clean" and boolDirty == nil then
		boolDirty = false
	end
	out.dirtyStatus = status
	out.luaDirty = boolDirty
	out.clean = status == "clean"
	out.unknown = status == "unknown"
	local revision = out.luaRevision or out.revision or out.commit or out.ref
	local digest = out.contentDigest or out.artifactDigest or out.sourceDigest
	out.identityKnown = out.identityKnown == true or (status ~= "unknown" and (revision ~= nil or out.engineVersion ~= nil) and true or false)
	if digest ~= nil then
		out.identityKnown = true
	end
	out.dirtyContentsKnown = out.dirtyContentsKnown == true or (status == "dirty" and digest ~= nil) or (status ~= "dirty" and status ~= "unknown")
	out.identity = {
		engineVersion = out.engineVersion,
		gameVersion = out.gameVersion,
		dataRevision = out.dataRevision,
		luaRevision = revision,
		dirtyStatus = status,
		dirtyFiles = out.dirtyFiles,
		contentDigest = digest,
		identityKnown = out.identityKnown,
		dirtyContentsKnown = out.dirtyContentsKnown,
	}
	out.revision = revision
	out.contentDigest = digest
	if status == "unknown" then
		out.unknownReason = fields.unknownReason or fallback.unknownReason
			or "dirty state/revision was not established; unknown provenance is not treated as clean"
	end
	return out
end

local function versionInfo(build)
	local version = launch and launch.versionNumber or "?"
	local caps = currentCapabilities(build)
	local checkout = caps and caps.luaCheckout
	local revision = caps and caps.luaRevision or (type(checkout) == "table" and checkout.revision) or nil
	local dirtyRaw = caps and caps.luaDirty
	if dirtyRaw == nil and type(checkout) == "table" then
		dirtyRaw = checkout.dirty
	end
	local gitUnavailable = type(checkout) == "table" and (checkout.root == nil or revision == nil)
	local dirtyStatus
	if gitUnavailable or revision == nil then
		dirtyStatus = "unknown"
	elseif dirtyRaw == true then
		dirtyStatus = "dirty"
	elseif dirtyRaw == false then
		dirtyStatus = "clean"
	else
		dirtyStatus = "unknown"
	end
	local dirtyFiles = type(checkout) == "table" and checkout.dirtyFiles or nil
	if gitUnavailable or dirtyStatus == "unknown" then
		dirtyRaw = nil
	end
	local provenance = provenanceRecord({
		engineVersion = version,
		engineBranch = launch and launch.versionBranch or nil,
		platform = launch and launch.versionPlatform or nil,
		gameVersion = caps and caps.gameVersion or nil,
		dataRevision = caps and caps.dataRevision or nil,
		treeVersion = build and build.spec and build.spec.treeVersion or (caps and caps.buildTreeVersion or caps and caps.treeVersion) or nil,
		targetVersion = build and build.targetVersion or nil,
		luaRevision = revision,
		revision = revision,
		luaDirty = dirtyRaw,
		dirtyStatus = dirtyStatus,
		dirtyFiles = dirtyFiles,
		unknownReason = dirtyStatus == "unknown" and "executing checkout revision/dirty state is unavailable (missing Git, packaged build or unreadable checkout); unknown is not clean" or nil,
	})
	return {
		engineVersion = version,
		engineBranch = provenance.engineBranch,
		platform = provenance.platform,
		gameVersion = provenance.gameVersion,
		dataRevision = provenance.dataRevision,
		targetVersion = build and build.targetVersion or nil,
		treeVersion = provenance.treeVersion,
		buildName = build and build.buildName or nil,
		luaRevision = provenance.luaRevision,
		luaDirty = provenance.luaDirty,
		dirtyStatus = provenance.dirtyStatus,
		clean = provenance.clean,
		dirtyFiles = provenance.dirtyFiles,
		identityKnown = provenance.identityKnown,
		dirtyContentsKnown = provenance.dirtyContentsKnown,
		unknown = provenance.unknown,
		provenance = provenance,
	}
end

local function versionOfRecord(record, fallback)
	local out = { }
	if type(fallback) == "table" then
		for key, value in pairs(fallback) do
			if key ~= "provenance" and key ~= "identity" then
				out[key] = value
			end
		end
	end
	local provenanceInput = { }
	if type(record) == "table" then
		local version = record.version or record.versionInfo or record.engineVersion
		if type(version) == "table" then
			for key, value in pairs(version) do
				if type(value) ~= "table" then
					out[key] = value
					provenanceInput[key] = value
				elseif key == "provenance" or key == "identity" then
					provenanceInput[key] = value
				end
			end
			if version.engineVersion then
				out.engineVersion = version.engineVersion
			end
		elseif version ~= nil then
			out.engineVersion = tostring(version)
			provenanceInput.engineVersion = out.engineVersion
		end
		for _, key in ipairs({
			"engineVersion", "gameVersion", "dataRevision", "treeVersion", "targetVersion", "luaRevision", "revision",
			"commit", "ref", "luaDirty", "dirty", "dirtyStatus", "dirtyFiles", "contentDigest", "artifactDigest",
			"sourceDigest", "forkRevision",
		}) do
			if record[key] ~= nil then
				out[key] = record[key]
				if provenanceInput[key] == nil then
					provenanceInput[key] = record[key]
				end
			end
		end
		for _, key in ipairs({ "provenance", "identity", "executionIdentity" }) do
			if type(record[key]) == "table" then
				for pk, pv in pairs(record[key]) do
					if type(pv) ~= "table" and provenanceInput[pk] == nil then
						provenanceInput[pk] = pv
					end
				end
				if record[key].dirtyFiles and provenanceInput.dirtyFiles == nil then
					provenanceInput.dirtyFiles = record[key].dirtyFiles
				end
			end
		end
		if record.name and not out.buildName then
			out.buildName = record.name
		end
		if record.path then
			out.path = record.path
		end
	end
	-- A missing dirty flag stays unknown, never clean.
	if provenanceInput.dirtyStatus == nil and provenanceInput.dirty == nil and provenanceInput.luaDirty == nil then
		provenanceInput.dirtyStatus = "unknown"
	end
	out.provenance = provenanceRecord(provenanceInput, type(fallback) == "table" and fallback.provenance or nil)
	out.dirtyStatus = out.provenance.dirtyStatus
	out.clean = out.provenance.clean
	out.unknown = out.provenance.unknown
	out.luaDirty = out.provenance.luaDirty
	out.luaRevision = out.provenance.luaRevision
	out.dataRevision = out.dataRevision or out.provenance.dataRevision
	out.gameVersion = out.gameVersion or out.provenance.gameVersion
	return out
end

local function relevantChecks(build)
	if not build or not build.calcsTab or not build.calcsTab.mainOutput then
		return { }
	end
	local ok, result = pcall(function() return LoadModule("Ext/Engine/Checks").Run(build) end)
	if not ok or type(result) ~= "table" then
		return { }
	end
	return result.problems or { }
end

-- Known mechanics. Each record's notes and evidence summarize what the fork's own source and headers establish.
local MECHANIC_RECORDS = {
	{
		id = "traps",
		name = "Traps (1.0)",
		patterns = { "trap" },
		status = "supported",
		forkFix = true,
		notes = "1.0 trap throwing uses the trap weapon attack rate, capped by cooldown; trap limit is 5, traps trigger within 1.6 metres, rearm chance can trigger again, and damage per trap is the triggered skill's hit. Supplied by fork fix #60.",
		sources = {
			{ path = "src/Ext/Fixes/Traps.lua", role = "1.0 trap mechanics and overrides" },
			{ path = "src/Ext/Fixes/Fixes.lua", role = "hooks into ModParser and CalcOffence" },
			{ path = "spec/System/TestSlopData1_0_Traps_spec.lua", role = "regression spec" },
		},
		evidence = {
			{ kind = "fix_header", path = "src/Ext/Fixes/Traps.lua", detail = "file header cites poe2db.tw 1.0 trap gem and Traps item-class pages, checked against exported data (#2724)" },
		},
	},
	{
		id = "darkness",
		name = "Darkness and Shadowcloak (1.0 Shadow)",
		patterns = { "darkness", "shadowcloak" },
		status = "supported",
		forkFix = true,
		notes = "Darkness pool defaults to 30 maximum, Ambushing Attacks expend Darkness for more damage, and Darkness/Shadowcloak regeneration and remnants are supplied by fork fix #81; the Configuration's Darkness expended field overrides the default.",
		sources = {
			{ path = "src/Ext/Fixes/Darkness1_0.lua", role = "Darkness pool, expenditure and Shadowcloak" },
			{ path = "src/Ext/Fixes/ConfigOptions1_0.lua", role = "related 1.0 configuration options" },
		},
		evidence = {
			{ kind = "fix_header", path = "src/Ext/Fixes/Darkness1_0.lua", detail = "file header quotes poe2db.tw Darkness and Shadowcloak pages and documents the average/model assumptions" },
		},
	},
	{
		id = "necrotic_poison",
		name = "Lethal Venom and Necrotic Poison (Assassin 1.0)",
		patterns = { "lethal venom", "necrotic poison" },
		status = "approximated",
		forkFix = true,
		notes = "Regular Poison is limited to one and can return as Necrotic Poison on expiry. The engine models average active Necrotic stacks (expiry rate x chance x duration), not a per-hit random simulation.",
		sources = {
			{ path = "src/Ext/Fixes/LethalVenom1_0.lua", role = "Necrotic Poison stack model" },
			{ path = "src/Modules/CalcOffence.lua", role = "poison calculation hooks" },
		},
		evidence = {
			{ kind = "fix_header", path = "src/Ext/Fixes/LethalVenom1_0.lua", detail = "file header quotes the game text and describes the average Necrotic stack model" },
		},
	},
	{
		id = "squire",
		name = "Summon Squire companion (Knight)",
		patterns = { "squire", "companion" },
		status = "supported",
		forkFix = true,
		notes = "The Squire companion's item set and socketed skill gems are attached to Summon Squire by fork fixes; it depends on the character API importing companion items separately.",
		sources = {
			{ path = "src/Ext/Fixes/Squire.lua", role = "companion item set and minion hooks" },
			{ path = "src/Ext/Engine/Character.lua", role = "character import with companion data" },
		},
		evidence = {
			{ kind = "fix_header", path = "src/Ext/Fixes/Squire.lua", detail = "file header describes companion item set and socketed skill handling" },
		},
	},
	{
		id = "ascendancy_1_0_passives",
		name = "1.0 ascendancy passive patterns (Assassin, Infiltrator, Master at Arms)",
		patterns = { "ambushing", "killstreak", "stolen sight", "runic ward", "maraketh", "storm lord", "restraint", "1.0 ascendancy" },
		status = "supported",
		forkFix = true,
		notes = "Fork parser patterns supply 1.0 ascendancy passive lines with matching Configuration options; lines upstream fully parses keep upstream's result, and lines can be retired as upstream adds them.",
		sources = {
			{ path = "src/Ext/Fixes/ModParser1_0.lua", role = "parser patterns (#66)" },
			{ path = "src/Ext/Fixes/ConfigOptions1_0.lua", role = "configuration options (#66)" },
			{ path = "spec/System/TestSlopAscendancy1_0_spec.lua", role = "regression spec" },
		},
		evidence = {
			{ kind = "fix_header", path = "src/Ext/Fixes/ModParser1_0.lua", detail = "file header states the patterns cover lines upstream's parser does not read yet and names lines retired when upstream supplies them" },
			{ kind = "upstream_reference", path = "src/Ext/Fixes/ModParser1_0.lua", detail = "header mentions PathOfBuildingCommunity/PathOfBuilding-PoE2#1820 for the Impale Magnitude line" },
		},
	},
	{
		id = "skills_1_0",
		name = "Remaining 1.0 skill, support and base fixes",
		patterns = { "1.0 skill", "skills1_0", "support gem", "1.0 support" },
		status = "supported",
		forkFix = true,
		notes = "Remaining 1.0 skill/support/base tunes run after upstream data loads; each tune file states its source and is removed when upstream supplies the same behavior. Exported gems, skills and bases now come directly from upstream.",
		sources = {
			{ path = "src/Ext/Fixes/Skills1_0.lua", role = "tune runner" },
			{ path = "src/Ext/Fixes/Skills1_0/README.md", role = "rules and override format" },
		},
		evidence = {
			{ kind = "fix_header", path = "src/Ext/Fixes/Skills1_0/README.md", detail = "README says gems, skills, bases and stat descriptions come from upstream; tunes retain parent issues #58-#65" },
		},
	},
	{
		id = "tree_1_0_notables",
		name = "Knight Squire training notables",
		patterns = { "engagement training", "defensive training", "mastery training", "squire training" },
		status = "supported",
		forkFix = true,
		notes = "Engagement Training, Defensive Training and Mastery Training are added to the 1.0 tree by fork fix #83 because the game's 1.0.0 tree export did not carry them.",
		sources = {
			{ path = "src/Ext/Fixes/Tree1_0.lua", role = "tree notable additions" },
		},
		evidence = {
			{ kind = "fix_header", path = "src/Ext/Fixes/Tree1_0.lua", detail = "file header says the 1.0.0 tree export lacks these notables while client data carries their passive rows and granted skills" },
		},
	},
	{
		id = "mod_cache",
		name = "Fork mod cache additions and overrides",
		patterns = { "mod cache", "modcache" },
		status = "supported",
		forkFix = true,
		notes = "Ext/Fixes/ModCacheExtra.lua adds generated cache entries upstream's ModCache lacks (#74); Ext/Fixes/ModCacheLines.lua removes lines the fork's patterns read when upstream's cache only partially parsed them (#104).",
		sources = {
			{ path = "src/Ext/Fixes/ModCacheExtra.lua", role = "extra cache entries" },
			{ path = "src/Ext/Fixes/ModCacheLines.lua", role = "cache line override" },
			{ path = "src/Modules/Main.lua", role = "cache loading hooks" },
		},
		evidence = {
			{ kind = "fix_header", path = "src/Ext/Fixes/ModCacheLines.lua", detail = "header explains why fork patterns did not run when upstream's cache held partial results" },
		},
	},
	{
		id = "unread_item_lines",
		name = "Unread item modifier lines",
		patterns = { "unread", "cannot read", "item line" },
		status = "ignored",
		forkFix = false,
		notes = "Lines PoB's parser produces no modifiers for (or leaves text over) are shown by Checks and count for nothing in the calculation until parsed or overridden.",
		sources = {
			{ path = "src/Ext/Engine/Checks.lua", role = "item.unread checks" },
			{ path = "src/Classes/Item.lua", role = "CheckModLineVariant and ModLine extra/modList" },
			{ path = "src/Ext/Engine/Craft.lua", role = "unread line reporting" },
		},
		evidence = {
			{ kind = "engine_check", path = "src/Ext/Engine/Checks.lua", detail = "Checks marks lines with extra and CheckModLineVariant as unread; item lines say PoB cannot read them" },
		},
	},
	{
		id = "triggered_skills",
		name = "Triggered skills and trigger assumptions",
		patterns = { "trigger", "cast on", "meta gem", "invocation" },
		status = "approximated",
		forkFix = false,
		notes = "PoB computes many trigger rates in CalcTriggers, but unsupported or unconfigured triggers fall back to an explicit self-cast assumption and report it in skill infoMessage / Checks; averaged uptimes do not simulate a rotation.",
		sources = {
			{ path = "src/Modules/CalcTriggers.lua", role = "trigger rate calculations and assumeSelfCast messages" },
			{ path = "src/Ext/Engine/Checks.lua", role = "surfaces skill mechanics/disabled messages" },
		},
		evidence = {
			{ kind = "source", path = "src/Modules/CalcTriggers.lua", detail = "assumeSelfCast sets infoMessage with 'DPS reported assuming Self-Cast'" },
			{ kind = "source_header", path = "src/Ext/Engine/Checks.lua", detail = "module header says triggered skills are assumed self-cast where PoB cannot calculate reliably" },
		},
	},
	{
		id = "averaged_uptimes",
		name = "Averaged uptimes",
		patterns = { "uptime", "averaged uptime", "uptimes" },
		status = "approximated",
		forkFix = false,
		notes = "Uptimes are averaged over their states as if independent; effects that do not add linearly can differ from a real encounter.",
		sources = {
			{ path = "src/Ext/Engine/Uptime.lua", role = "uptime state planning and averaging" },
			{ path = "src/Ext/Engine/Checks.lua", role = "uptimes.approximation check" },
		},
		evidence = {
			{ kind = "engine_check", path = "src/Ext/Engine/Checks.lua", detail = "Checks reports that uptimes are averaged, not simulated" },
		},
	},
	{
		id = "custom_config",
		name = "Custom configuration modifiers",
		patterns = { "custom modifier", "custom config", "custom configuration" },
		status = "approximated",
		forkFix = false,
		notes = "Custom configuration text is typed in and passed through PoB's mod parser; it is not validated against game data and can be silently ignored if no pattern matches.",
		sources = {
			{ path = "src/Ext/Engine/Checks.lua", role = "config.custom check" },
			{ path = "src/Classes/ConfigTab.lua", role = "parses custom config lines" },
		},
		evidence = {
			{ kind = "engine_check", path = "src/Ext/Engine/Checks.lua", detail = "Checks says custom configuration modifiers are typed in, not parsed from the game" },
		},
	},
	{
		id = "heavy_stun",
		name = "Heavy stun buildup and duration",
		patterns = { "heavy stun", "stun" },
		status = "approximated",
		forkFix = false,
		notes = "PoB calculates stun/ailment thresholds and stun duration modifiers, but it does not simulate an encounter timeline or sustained heavy-stun frequency without additional modeling.",
		sources = {
			{ path = "src/Modules/CalcOffence.lua", role = "ailment thresholds and stun duration" },
		},
		evidence = {
			{ kind = "source", path = "src/Modules/CalcOffence.lua", detail = "calculates HeavyStun/Freeze/Electrocute/Pin thresholds and EnemyStunDuration" },
		},
	},
}

local function mechanicRow(record, query, problems)
	local row = {
		id = record.id,
		name = record.name or record.id,
		status = record.status,
		supported = record.status == "supported",
		approximated = record.status == "approximated",
		ignored = record.status == "ignored",
		forkFix = record.forkFix and true or false,
		notes = record.notes or "",
		sources = jsonArray(copyPlain(record.sources or { })),
		evidence = jsonArray(copyPlain(record.evidence or { })),
	}
	-- Add live build-check evidence relevant to this mechanic when available
	local keywords = { record.id }
	for _, pattern in ipairs(record.patterns or { }) do
		t_insert(keywords, pattern:lower())
	end
	for _, problem in ipairs(problems or { }) do
		local haystack = (tostring(problem.key or "") .. " " .. tostring(problem.title or "") .. " " .. tostring(problem.detail or "")):lower()
		for _, keyword in ipairs(keywords) do
			if keyword ~= "" and haystack:find(keyword, 1, true) then
				t_insert(row.evidence, {
					kind = "build_check",
					key = problem.key,
					severity = problem.severity,
					title = problem.title,
					detail = problem.detail,
				})
				break
			end
		end
	end
	return row
end

-- MechanicSupport(build, request)
-- request: { mechanic? | text? }
-- Returns { mechanics = [ { id, name, status, supported, approximated, ignored, forkFix, notes, sources, evidence } ], warnings }.
function Knowledge.MechanicSupport(build, request)
	request = type(request) == "table" and request or { }
	local warnings = { }
	local query = request.mechanic or request.text
	if type(query) == "table" then
		query = query.name or query.text or query.mechanic
	end
	local problems = relevantChecks(build)
	local mechanics = { }
	if query == nil or trim(query) == "" then
		for _, record in ipairs(MECHANIC_RECORDS) do
			t_insert(mechanics, mechanicRow(record, "", problems))
		end
		t_insert(warnings, "No mechanic named; returned every established mechanic record in the knowledge base.")
	else
		local lower = tostring(query):lower()
		local matched = { }
		for _, record in ipairs(MECHANIC_RECORDS) do
			local hit = (record.name and record.name:lower():find(lower, 1, true)) or (record.id and record.id:lower():find(lower, 1, true))
			if not hit then
				for _, pattern in ipairs(record.patterns or { }) do
					if lower:find(pattern, 1, true) then
						hit = true
						break
					end
				end
			end
			if hit then
				t_insert(matched, record)
			end
		end
		if #matched == 0 then
			local row = {
				id = "unknown",
				name = tostring(query),
				status = "unknown",
				supported = false,
				approximated = false,
				ignored = false,
				forkFix = false,
				notes = "No established mechanic record in this knowledge base matches the query. This does not prove the mechanic is unsupported; inspect the parsed item/gem lines, calculator output and build checks before concluding.",
				sources = jsonArray({
					{ path = "src/Ext/Engine/Checks.lua", role = "build checks and warnings" },
					{ path = "src/Ext/Engine/Knowledge.lua", role = "mechanic support records (no match)" },
				}),
				evidence = jsonArray({ }),
			}
			for _, problem in ipairs(problems or { }) do
				local haystack = (tostring(problem.title or "") .. " " .. tostring(problem.detail or "")):lower()
				if haystack:find(lower, 1, true) then
					t_insert(row.evidence, {
						kind = "build_check",
						key = problem.key,
						severity = problem.severity,
						title = problem.title,
						detail = problem.detail,
					})
				end
			end
			t_insert(mechanics, row)
			t_insert(warnings, "No established mechanic record matched '" .. tostring(query) .. "'; reported as unknown, not unsupported.")
		else
			for _, record in ipairs(matched) do
				t_insert(mechanics, mechanicRow(record, query, problems))
				if record.status == "approximated" then
					t_insert(warnings, record.name .. " is approximated by the engine: " .. tostring(record.notes))
				elseif record.status == "ignored" then
					t_insert(warnings, record.name .. " is ignored by the engine: " .. tostring(record.notes))
				end
			end
		end
	end
	return {
		query = query ~= nil and tostring(query) or nil,
		mechanics = jsonArray(mechanics),
		warnings = jsonArray(warnings),
	}
end

-- Result helpers shared by patch impact and version comparison
local DEFAULT_METRICS = {
	"Life", "Mana", "EnergyShield", "TotalEHP", "Armour", "Evasion", "CombinedDPS", "FullDPS",
	"TotalDPS", "AverageHit", "Speed", "ManaCost", "ManaPerSecondCost", "FireResist", "ColdResist",
	"LightningResist", "ChaosResist", "Str", "Dex", "Int", "BlockChance", "SpellBlockChance",
	"EnemyStunDuration", "PowerCharges", "FrenzyCharges", "EnduranceCharges",
}

local function defaultMetrics(request)
	local metrics = { }
	local seen = { }
	local function add(metric)
		metric = tostring(metric)
		if metric ~= "" and not seen[metric] then
			seen[metric] = true
			t_insert(metrics, metric)
		end
	end
	if request.stat ~= nil and tostring(request.stat) ~= "" then
		add(request.stat)
	end
	if type(request.metrics) == "table" then
		for _, metric in ipairs(request.metrics) do
			add(metric)
		end
	end
	if #metrics > 0 then
		return metrics
	end
	for _, metric in ipairs(DEFAULT_METRICS) do
		add(metric)
	end
	return metrics
end

local function statsOf(record)
	if type(record) ~= "table" then
		return nil
	end
	if type(record.stats) == "table" then
		return record.stats
	end
	if type(record.summary) == "table" and type(record.summary.stats) == "table" then
		return record.summary.stats
	end
	if type(record.results) == "table" then
		local nested = statsOf(record.results)
		if nested then
			return nested
		end
	end
	-- A bare output table
	local found
	for _, value in pairs(record) do
		if type(value) == "number" then
			found = true
			break
		end
	end
	if found and (record.CombinedDPS ~= nil or record.Life ~= nil or record.TotalEHP ~= nil or record.Mana ~= nil) then
		return record
	end
	return nil
end

local function warningsOf(record)
	local list = { }
	local function add(warning)
		if type(warning) == "table" then
			warning = warning.title or warning.text or warning.detail or stable(warning)
		end
		if warning ~= nil then
			t_insert(list, tostring(warning))
		end
	end
	if type(record) ~= "table" then
		return list
	end
	local source = record.warnings or (type(record.summary) == "table" and record.summary.warnings) or (type(record.results) == "table" and record.results.warnings)
	if type(source) == "table" then
		for _, warning in ipairs(source) do
			add(warning)
		end
	elseif type(source) == "string" then
		add(source)
	end
	if type(record.checks) == "table" and type(record.checks.problems) == "table" then
		for _, problem in ipairs(record.checks.problems) do
			if problem.severity == "error" or problem.severity == "warning" then
				add(problem.title or problem.detail or problem.key)
			end
		end
	end
	return list
end

local function dataChangesOf(record)
	local list = { }
	if type(record) == "table" then
		local source = record.dataChanges or (type(record.results) == "table" and record.results.dataChanges)
		if type(source) == "table" then
			for _, entry in ipairs(source) do
				if type(entry) == "table" then
					t_insert(list, copyPlain(entry))
				else
					t_insert(list, { kind = "data", detail = tostring(entry) })
				end
			end
		end
	end
	return list
end

local function snapshotOf(record)
	if type(record) ~= "table" then
		return nil
	end
	if type(record.parts) == "table" then
		return record.parts
	end
	if type(record.snapshot) == "table" then
		return record.snapshot
	end
	local keys = { "tree", "items", "skills", "config", "level", "uptimes", "combat" }
	for _, key in ipairs(keys) do
		if record[key] ~= nil then
			return record
		end
	end
	return nil
end

local function isParts(value)
	if type(value) ~= "table" then
		return false
	end
	for _, key in ipairs({ "tree", "items", "skills", "config", "level", "uptimes", "combat" }) do
		if value[key] ~= nil then
			return true
		end
	end
	return false
end

local function mergeParts(base, overlay, conditions)
	local out = { }
	for key, value in pairs(base or { }) do
		out[key] = value
	end
	if type(overlay) == "table" then
		for key, value in pairs(overlay) do
			if key == "config" and type(value) == "table" and type(out.config) == "table" then
				local config = { }
				for ck, cv in pairs(out.config) do
					config[ck] = cv
				end
				local input = { }
				for ik, iv in pairs(out.config.input or { }) do
					input[ik] = iv
				end
				for ik, iv in pairs(value.input or { }) do
					input[ik] = iv
				end
				config.input = input
				if value.customModsList then
					config.customModsList = copyPlain(value.customModsList)
				end
				out.config = config
			else
				out[key] = value
			end
		end
	end
	if type(conditions) == "table" then
		if type(conditions.config) == "table" then
			local baseConfig = out.config or { input = { } }
			local config = { }
			for ck, cv in pairs(baseConfig) do
				config[ck] = cv
			end
			local input = { }
			for ik, iv in pairs(baseConfig.input or { }) do
				input[ik] = iv
			end
			for ik, iv in pairs(conditions.config) do
				input[ik] = iv
			end
			config.input = input
			out.config = config
		end
		if conditions.level ~= nil then
			local level = conditions.level
			if type(level) == "table" then
				out.level = { level = level.level or (out.level and out.level.level), auto = level.auto }
			else
				out.level = { level = tonumber(level) or (out.level and out.level.level), auto = false }
			end
		end
		if conditions.uptimes ~= nil then
			out.uptimes = copyPlain(conditions.uptimes)
		end
		if conditions.combat ~= nil then
			out.combat = copyPlain(conditions.combat)
		end
		if conditions.items ~= nil and type(conditions.items) == "table" then
			local existing = { }
			local list = { }
			for _, entry in ipairs(out.items or { }) do
				local copy = copyPlain(entry)
				existing[copy.slot] = copy
				t_insert(list, copy)
			end
			for slot, raw in pairs(conditions.items) do
				if existing[slot] then
					existing[slot].raw = raw
				else
					local entry = { slot = slot, raw = raw }
					existing[slot] = entry
					t_insert(list, entry)
				end
			end
			out.items = list
		end
	end
	return out
end

local function collectMetrics(output, metrics)
	local stats = { }
	for _, metric in ipairs(metrics or DEFAULT_METRICS) do
		local value = tonumber(output and output[metric])
		if value ~= nil then
			stats[metric] = value
		end
	end
	return stats
end

local function metricsDiff(baselineStats, changedStats, metrics)
	local rows = { }
	local keys = { }
	local seen = { }
	for _, metric in ipairs(metrics or { }) do
		if not seen[metric] then
			seen[metric] = true
			t_insert(keys, metric)
		end
	end
	for key in pairs(baselineStats or { }) do
		if not seen[key] then
			seen[key] = true
			t_insert(keys, key)
		end
	end
	for key in pairs(changedStats or { }) do
		if not seen[key] then
			seen[key] = true
			t_insert(keys, key)
		end
	end
	t_sort(keys)
	for _, metric in ipairs(keys) do
		local before = tonumber(baselineStats and baselineStats[metric])
		local after = tonumber(changedStats and changedStats[metric])
		if before ~= nil or after ~= nil then
			local delta = (before ~= nil and after ~= nil) and (after - before) or nil
			local changed = (before ~= nil) ~= (after ~= nil) or (delta ~= nil and math.abs(delta) > 1e-9)
			if changed then
				local percent
				if delta and before and math.abs(before) > 1e-12 then
					percent = delta / math.abs(before) * 100
				end
				t_insert(rows, {
					metric = metric,
					baseline = before,
					changed = after,
					delta = delta,
					percent = percent,
				})
			end
		end
	end
	return rows
end

local function warningDiff(before, after)
	local rows = { }
	local beforeSet, afterSet = { }, { }
	for _, warning in ipairs(before or { }) do
		beforeSet[warning] = true
	end
	for _, warning in ipairs(after or { }) do
		afterSet[warning] = true
	end
	for _, warning in ipairs(after or { }) do
		if not beforeSet[warning] then
			t_insert(rows, { kind = "added", warning = warning })
		end
	end
	for _, warning in ipairs(before or { }) do
		if not afterSet[warning] then
			t_insert(rows, { kind = "removed", warning = warning })
		end
	end
	return rows
end

local function itemLabelFromRaw(raw)
	local lines = splitLines(raw)
	local label = { }
	for _, line in ipairs(lines) do
		if not line:match("^Rarity:") and not line:match("^Item Class:") and not line:match("^[%w%s]+:")
			and not line:match("^%+") and not line:match("^%-") and not line:match("^%d") and not line:match("^Grants ") then
			t_insert(label, line)
			if #label >= 2 then
				break
			end
		end
	end
	return #label > 0 and table.concat(label, ", ") or (lines[1] or "item")
end

local function diffParts(before, after, maxNodes)
	local rows = { }
	before = before or { }
	after = after or { }
	maxNodes = maxNodes or 50
	-- Items by slot
	if before.items or after.items then
		local beforeItems, afterItems = { }, { }
		for _, entry in ipairs(before.items or { }) do
			beforeItems[entry.slot] = entry.raw
		end
		for _, entry in ipairs(after.items or { }) do
			afterItems[entry.slot] = entry.raw
		end
		local slots = { }
		local seen = { }
		for slot in pairs(beforeItems) do
			if not seen[slot] then seen[slot] = true; t_insert(slots, slot) end
		end
		for slot in pairs(afterItems) do
			if not seen[slot] then seen[slot] = true; t_insert(slots, slot) end
		end
		t_sort(slots)
		for _, slot in ipairs(slots) do
			if beforeItems[slot] ~= afterItems[slot] then
				t_insert(rows, {
					kind = "item",
					slot = slot,
					before = beforeItems[slot] and itemLabelFromRaw(beforeItems[slot]) or nil,
					after = afterItems[slot] and itemLabelFromRaw(afterItems[slot]) or nil,
				})
			end
		end
	end
	-- Skills
	if before.skills or after.skills then
		local function sig(groups)
			local out = { }
			for _, group in ipairs(groups or { }) do
				local gems = { }
				for _, gem in ipairs(group.gems or { }) do
					t_insert(gems, tostring(gem.id or "") .. ":" .. tostring(gem.level or "") .. ":" .. tostring(gem.quality or "") .. ":" .. tostring(gem.enabled))
				end
				t_insert(out, tostring(group.label or "") .. ":" .. tostring(group.enabled) .. ":" .. table.concat(gems, ","))
			end
			return out
		end
		local beforeSkills = sig(before.skills)
		local afterSkills = sig(after.skills)
		if stable(beforeSkills) ~= stable(afterSkills) then
			t_insert(rows, {
				kind = "skills",
				before = jsonArray(beforeSkills),
				after = jsonArray(afterSkills),
			})
		end
	end
	-- Tree
	if before.tree or after.tree then
		local beforeNodes, afterNodes = { }, { }
		for _, id in ipairs((before.tree and before.tree.hashList) or { }) do
			beforeNodes[tostring(id)] = true
		end
		for _, id in ipairs((after.tree and after.tree.hashList) or { }) do
			afterNodes[tostring(id)] = true
		end
		local added, removed = { }, { }
		for id in pairs(afterNodes) do
			if not beforeNodes[id] and #added < maxNodes then t_insert(added, tonumber(id) or id) end
		end
		for id in pairs(beforeNodes) do
			if not afterNodes[id] and #removed < maxNodes then t_insert(removed, tonumber(id) or id) end
		end
		t_sort(added); t_sort(removed)
		if #added > 0 or #removed > 0 then
			t_insert(rows, { kind = "tree", added = jsonArray(added), removed = jsonArray(removed) })
		end
		if before.tree and after.tree and (before.tree.classId ~= after.tree.classId or before.tree.ascendClassId ~= after.tree.ascendClassId
			or before.tree.secondaryAscendClassId ~= after.tree.secondaryAscendClassId or before.tree.treeVersion ~= after.tree.treeVersion) then
			t_insert(rows, {
				kind = "tree_identity",
				before = { classId = before.tree.classId, ascendClassId = before.tree.ascendClassId, secondaryAscendClassId = before.tree.secondaryAscendClassId, treeVersion = before.tree.treeVersion },
				after = { classId = after.tree.classId, ascendClassId = after.tree.ascendClassId, secondaryAscendClassId = after.tree.secondaryAscendClassId, treeVersion = after.tree.treeVersion },
			})
		end
	end
	-- Config
	if before.config or after.config then
		local beforeInput = before.config and before.config.input or { }
		local afterInput = after.config and after.config.input or { }
		local vars = { }
		local seen = { }
		for var in pairs(beforeInput) do if not seen[var] then seen[var] = true; t_insert(vars, var) end end
		for var in pairs(afterInput) do if not seen[var] then seen[var] = true; t_insert(vars, var) end end
		t_sort(vars)
		for _, var in ipairs(vars) do
			if stable(beforeInput[var]) ~= stable(afterInput[var]) then
				t_insert(rows, { kind = "config", var = var, before = beforeInput[var], after = afterInput[var] })
			end
		end
		if stable(before.config and before.config.customModsList or { }) ~= stable(after.config and after.config.customModsList or { }) then
			t_insert(rows, {
				kind = "config_custom_mods",
				before = jsonArray(copyPlain(before.config and before.config.customModsList or { })),
				after = jsonArray(copyPlain(after.config and after.config.customModsList or { })),
			})
		end
	end
	-- Level, uptimes, combat
	for _, key in ipairs({ "level", "uptimes", "combat" }) do
		if stable(before[key]) ~= stable(after[key]) then
			t_insert(rows, { kind = key, before = copyPlain(before[key]), after = copyPlain(after[key]) })
		end
	end
	return rows
end

local function currentResult(build, metrics)
	local output = build and build.calcsTab and build.calcsTab.mainOutput or { }
	local warnings = { }
	if build then
		local ok, list = pcall(Sheet.Warnings, build)
		if ok and type(list) == "table" then
			for _, warning in ipairs(list) do
				t_insert(warnings, tostring(warning))
			end
		end
	end
	local checks = relevantChecks(build)
	local checkRows = { }
	for _, problem in ipairs(checks) do
		if problem.severity == "error" or problem.severity == "warning" then
			t_insert(checkRows, { key = problem.key, severity = problem.severity, title = problem.title, detail = problem.detail })
		end
	end
	return {
		stats = collectMetrics(output, metrics),
		warnings = warnings,
		checks = checkRows,
		version = versionInfo(build),
	}
end

local function buildUndoParts(build)
	local BuildInfo = LoadModule("Ext/Engine/BuildInfo")
	return {
		{ name = "tree", part = build.spec },
		{ name = "items", part = build.itemsTab },
		{ name = "skills", part = build.skillsTab },
		{ name = "config", part = build.configTab },
		{ name = "level", part = BuildInfo.LevelHistory(build) },
	}
end

-- Complete state before a temporary evaluation: build parts (for comparing), every part's undo state and Pending
-- undo/redo histories, the fork-owned saved sections, display selection, and the build XML for verification.
local function captureBuildState(build)
	local Parts = LoadModule("Ext/Engine/Parts")
	local saved = {
		parts = Parts.Snapshot(build),
		undoParts = { },
		slopUptimes = copyPlain(build.slopUptimes or { }),
		slopCombat = copyPlain(build.slopCombat),
		mainSocketGroup = build.mainSocketGroup,
		skillNumber = build.calcsTab and build.calcsTab.input and build.calcsTab.input.skill_number,
		hadDisplayGroup = false,
	}
	local skillsTab = build.skillsTab
	if skillsTab and skillsTab.displayGroup then
		saved.hadDisplayGroup = true
		for index, group in ipairs(skillsTab.socketGroupList or { }) do
			if group == skillsTab.displayGroup then
				saved.displayGroupIndex = index
				break
			end
		end
	end
	local okXml, xml = pcall(function() return build:SaveDB("Engine") end)
	if okXml and type(xml) == "string" then
		saved.xml = xml
	end
	for _, entry in ipairs(buildUndoParts(build)) do
		local part = entry.part
		if part and part.CreateUndoState then
			local undo, redo = { }, { }
			for index, state in ipairs(part.undo or { }) do
				undo[index] = state
			end
			for index, state in ipairs(part.redo or { }) do
				redo[index] = state
			end
			local okState, state = pcall(part.CreateUndoState, part)
			if okState and state then
				t_insert(saved.undoParts, { name = entry.name, part = part, state = state, undo = undo, redo = redo })
			end
		end
	end
	return saved
end

-- Puts the complete captured state back, recalculates once, checks undo stacks and build XML, and reports every
-- failure instead of silently claiming success.
local function restoreBuildState(build, saved)
	local errors = { }
	local function attempt(label, work, ...)
		local ok, result = pcall(work, ...)
		if not ok then
			t_insert(errors, label .. ": " .. tostring(result))
		end
		return ok, result
	end
	for _, entry in ipairs(saved.undoParts or { }) do
		attempt("restore " .. entry.name, entry.part.RestoreUndoState, entry.part, entry.state)
	end
	if build.itemsTab then
		attempt("update item sockets", build.itemsTab.UpdateSockets, build.itemsTab)
		attempt("populate item slots", build.itemsTab.PopulateSlots, build.itemsTab)
	end
	if build.skillsTab then
		attempt("update global gem counts", build.skillsTab.UpdateGlobalGemCountAssignments, build.skillsTab)
	end
	local Uptime = LoadModule("Ext/Engine/Uptime")
	attempt("restore uptimes", Uptime.Set, build, copyPlain(saved.slopUptimes or { }))
	local Combat = LoadModule("Ext/Engine/Combat")
	attempt("restore combat profile", Combat.Set, build, copyPlain(saved.slopCombat or { preset = "current", overrides = { } }))
	if build.skillsTab then
		if saved.hadDisplayGroup and saved.displayGroupIndex then
			local group = build.skillsTab.socketGroupList and build.skillsTab.socketGroupList[saved.displayGroupIndex]
			if group then
				attempt("restore display skill group", build.skillsTab.SetDisplayGroup, build.skillsTab, group)
			end
		elseif not saved.hadDisplayGroup then
			attempt("restore display skill group", build.skillsTab.SetDisplayGroup, build.skillsTab, nil)
		end
	end
	if saved.mainSocketGroup then
		build.mainSocketGroup = saved.mainSocketGroup
	end
	if saved.skillNumber ~= nil and build.calcsTab and build.calcsTab.input then
		build.calcsTab.input.skill_number = saved.skillNumber
	end
	attempt("recalculate", function()
		build.buildFlag = true
		runCallback("OnFrame")
	end)
	-- Put back the exact undo/redo states (the calculation may have added states of its own).
	for _, entry in ipairs(saved.undoParts or { }) do
		local part = entry.part
		local undo = part.undo or { }
		local redo = part.redo or { }
		for index = #undo, 1, -1 do undo[index] = nil end
		for index, state in ipairs(entry.undo) do undo[index] = state end
		for index = #redo, 1, -1 do redo[index] = nil end
		for index, state in ipairs(entry.redo) do redo[index] = state end
		if #undo ~= #entry.undo then
			t_insert(errors, "undo history length mismatch on " .. entry.name)
		else
			for index, state in ipairs(entry.undo) do
				if undo[index] ~= state then
					t_insert(errors, "undo history state mismatch on " .. entry.name)
					break
				end
			end
		end
		if #redo ~= #entry.redo then
			t_insert(errors, "redo history length mismatch on " .. entry.name)
		else
			for index, state in ipairs(entry.redo) do
				if redo[index] ~= state then
					t_insert(errors, "redo history state mismatch on " .. entry.name)
					break
				end
			end
		end
	end
	if saved.xml then
		local okXml, xml = pcall(function() return build:SaveDB("Engine") end)
		if not okXml then
			t_insert(errors, "verify build XML: " .. tostring(xml))
		elseif type(xml) == "string" and xml ~= saved.xml then
			t_insert(errors, "build XML differs after restore")
		end
	end
	if build.slopUptimes ~= nil and stable(build.slopUptimes) ~= stable(saved.slopUptimes or { }) then
		t_insert(errors, "saved uptimes differ after restore")
	end
	if stable(build.slopCombat) ~= stable(saved.slopCombat) then
		t_insert(errors, "saved combat profile differs after restore")
	end
	return { ok = #errors == 0, errors = jsonArray(errors) }
end

local function changedSections(beforeSnapshot, afterSnapshot)
	local diff = diffParts(beforeSnapshot, afterSnapshot, 1)
	local wanted = { }
	for _, row in ipairs(diff) do
		if row.kind == "item" then
			wanted.items = true
		elseif row.kind == "skills" then
			wanted.skills = true
		elseif row.kind == "tree" or row.kind == "tree_identity" then
			wanted.tree = true
		elseif row.kind == "config" or row.kind == "config_custom_mods" then
			wanted.config = true
		elseif wanted[row.kind] == nil then
			wanted[row.kind] = true
		end
	end
	local which = { }
	for _, key in ipairs({ "tree", "items", "skills", "config", "level", "uptimes", "combat" }) do
		if wanted[key] then
			t_insert(which, key)
		end
	end
	return which
end

local function applyPartsSections(build, baseline, effective)
	local which = changedSections(baseline, effective)
	if #which == 0 then
		return true, nil, { }
	end
	local Parts = LoadModule("Ext/Engine/Parts")
	local ok, result = pcall(Parts.Apply, build, effective, which)
	if not ok then
		return false, tostring(result), { }
	end
	local applyErrors = { }
	if type(result) == "table" then
		for _, errorText in ipairs(result) do
			t_insert(applyErrors, tostring(errorText))
		end
	end
	return true, nil, applyErrors
end

local function evaluateSnapshot(build, snapshot, metrics, conditions)
	local saved = captureBuildState(build)
	local baseline = saved.parts
	local merged = mergeParts(baseline, snapshot, conditions)
	local ok, err, applyErrors = applyPartsSections(build, baseline, merged)
	local result, failure
	if ok and #applyErrors == 0 then
		result = currentResult(build, metrics)
	elseif not ok then
		failure = "snapshot apply failed: " .. tostring(err)
	else
		failure = "snapshot apply reported errors: " .. table.concat(applyErrors, "; ")
	end
	local restore = restoreBuildState(build, saved)
	if not restore.ok then
		local message = "build restore failed: " .. table.concat(restore.errors, "; ")
		return nil, failure and (failure .. "; " .. message) or message, { applyErrors = applyErrors, restore = restore }
	end
	if failure then
		return nil, failure, { applyErrors = applyErrors, restore = restore }
	end
	return result, nil, { applyErrors = applyErrors, restore = restore }
end

-- PatchImpact(build, request)
-- request: { baseline?, changes?, snapshot?, metrics? }
-- Returns { results, changed, warnings, dataChanges, version, method, limitations }.
function Knowledge.PatchImpact(build, request)
	request = type(request) == "table" and request or { }
	local metrics = defaultMetrics(request)
	local baseline = request.baseline
	local changes = request.changes
	local snapshotInput = request.snapshot
	local method, limitations = { }, { }
	local warnings = { }
	local dataChanges = { }
	local baselineResult, changesResult
	local baselineSnapshot, changesSnapshot, snapshotParts
	local baselineStats, changesStats

	-- Unwrap result/snapshot records
	baselineStats = statsOf(baseline)
	changesStats = statsOf(changes)
	baselineSnapshot = snapshotOf(baseline)
	changesSnapshot = snapshotOf(changes)
	snapshotParts = snapshotOf(snapshotInput) or (isParts(snapshotInput) and snapshotInput or nil)
	local snapshotStats = statsOf(snapshotInput)
	local snapshotReport
	if snapshotInput ~= nil then
		if type(snapshotInput) == "string" then
			local reason = "Snapshot '" .. snapshotInput .. "' is a workspace snapshot id; Lua cannot resolve stored snapshots. The host must load it and pass baseline/changes or an inline record/parts snapshot."
			snapshotReport = { supplied = true, kind = "id", id = snapshotInput, resolved = false, reason = reason }
			t_insert(warnings, reason)
			t_insert(limitations, reason)
		elseif type(snapshotInput) == "table" then
			local kind
			if snapshotStats and snapshotParts then
				kind = "record_with_parts"
			elseif snapshotStats then
				kind = "record"
			elseif snapshotParts then
				kind = "parts"
			else
				kind = "unknown"
			end
			snapshotReport = {
				supplied = true,
				kind = kind,
				id = snapshotInput.id or snapshotInput.name,
				resolved = kind ~= "unknown",
				hasStats = snapshotStats ~= nil,
				hasParts = snapshotParts ~= nil,
			}
			if kind == "unknown" then
				snapshotReport.reason = "Snapshot table has neither result stats nor build parts"
				t_insert(warnings, snapshotReport.reason)
				t_insert(limitations, snapshotReport.reason)
			end
		else
			local reason = "Snapshot must be an inline result/parts record or a workspace snapshot id string, not " .. type(snapshotInput)
			snapshotReport = { supplied = true, kind = type(snapshotInput), resolved = false, reason = reason }
			t_insert(warnings, reason)
			t_insert(limitations, reason)
		end
	end

	if baselineStats and changesStats then
		baselineResult = { stats = copyPlain(baselineStats), warnings = jsonArray(warningsOf(baseline)), version = versionOfRecord(baseline, nil) }
		changesResult = { stats = copyPlain(changesStats), warnings = jsonArray(warningsOf(changes)), version = versionOfRecord(changes, nil) }
		t_insert(method, "compared supplied baseline and changed result records (no engine recalculation)")
		if baselineSnapshot and changesSnapshot then
			for _, row in ipairs(diffParts(baselineSnapshot, changesSnapshot)) do
				t_insert(dataChanges, row)
			end
		end
	elseif baselineSnapshot and changesSnapshot and build then
		-- Evaluate both snapshots on the current engine; each evaluation restores and verifies the build state.
		local b, bErr, bMeta = evaluateSnapshot(build, baselineSnapshot, metrics)
		local c, cErr, cMeta
		if b then
			c, cErr, cMeta = evaluateSnapshot(build, changesSnapshot, metrics)
		end
		for _, meta in ipairs({ bMeta, cMeta }) do
			if meta and meta.restore and not meta.restore.ok then
				t_insert(limitations, "Build restore failed after snapshot evaluation: " .. table.concat(meta.restore.errors, "; "))
			end
		end
		if b and c then
			baselineResult = b
			changesResult = c
			t_insert(method, "applied baseline and changes build snapshots temporarily through Ext/Engine/Parts and recalculated on the current engine revision")
			t_insert(limitations, "Both snapshots ran on the current engine/data revision only; this does not show what a different engine revision would calculate.")
		elseif b then
			baselineResult = b
			t_insert(warnings, "Could not evaluate the changes snapshot: " .. tostring(cErr))
			t_insert(method, "evaluated only the baseline snapshot; the changes snapshot failed")
			t_insert(limitations, "Only the baseline snapshot side was evaluated; the changes side is unavailable.")
		else
			t_insert(warnings, "Could not evaluate the baseline snapshot: " .. tostring(bErr or cErr))
			t_insert(method, "could not evaluate supplied snapshots on the current engine")
			t_insert(limitations, "Neither supplied snapshot was evaluated; only the current build baseline is available.")
		end
		for _, row in ipairs(diffParts(baselineSnapshot, changesSnapshot)) do
			t_insert(dataChanges, row)
		end
	elseif snapshotInput ~= nil then
		-- One supplied snapshot: compare its supplied results with current build, or evaluate it against current.
		if type(snapshotInput) == "string" then
			t_insert(method, "received workspace snapshot id '" .. snapshotInput .. "' but could not resolve stored snapshots inside Lua")
		elseif snapshotStats and build then
			local current = currentResult(build, metrics)
			baselineResult = { stats = copyPlain(snapshotStats), warnings = jsonArray(warningsOf(snapshotInput)), version = versionOfRecord(snapshotInput, nil) }
			changesResult = current
			if snapshotReport then
				snapshotReport.includedAsBaseline = true
			end
			t_insert(method, "compared supplied inline snapshot result with the current build on the current engine")
			t_insert(limitations, "The changed side is the current open build, not a separately evaluated patch revision.")
			if snapshotParts then
				for _, row in ipairs(diffParts(snapshotParts, LoadModule("Ext/Engine/Parts").Snapshot(build))) do
					t_insert(dataChanges, row)
				end
			end
		elseif snapshotParts and build then
			local baselineNow = currentResult(build, metrics)
			local baselineParts = LoadModule("Ext/Engine/Parts").Snapshot(build)
			local evaluated, err, meta = evaluateSnapshot(build, snapshotParts, metrics)
			if meta and meta.restore and not meta.restore.ok then
				t_insert(limitations, "Build restore failed after snapshot evaluation: " .. table.concat(meta.restore.errors, "; "))
			end
			if evaluated and meta and #(meta.applyErrors or { }) == 0 and meta.restore and meta.restore.ok then
				baselineResult = baselineNow
				changesResult = evaluated
				if snapshotReport then
					snapshotReport.includedAsChanges = true
				end
				t_insert(method, "compared the current build with the supplied inline build snapshot evaluated temporarily through Ext/Engine/Parts")
				t_insert(limitations, "Both sides ran on the current engine/data revision only.")
				for _, row in ipairs(diffParts(baselineParts, snapshotParts)) do
					t_insert(dataChanges, row)
				end
			else
				t_insert(warnings, "Could not evaluate supplied snapshot: " .. tostring(err))
				t_insert(method, "could not evaluate the supplied snapshot")
				t_insert(limitations, "Only the current build side is available; the supplied snapshot could not be evaluated.")
			end
		elseif snapshotParts and not build then
			t_insert(warnings, "Snapshot parts were supplied but no build is loaded to evaluate them.")
			t_insert(method, "reported that snapshot parts could not be evaluated without a loaded build")
			t_insert(limitations, "Only inline snapshot parts were supplied and no current build was available for recalculation.")
		elseif snapshotStats then
			baselineResult = { stats = copyPlain(snapshotStats), warnings = jsonArray(warningsOf(snapshotInput)), version = versionOfRecord(snapshotInput, nil) }
			changesResult = nil
			if snapshotReport then
				snapshotReport.includedAsBaseline = true
			end
			t_insert(method, "reported the supplied snapshot result without a second result to compare")
			t_insert(limitations, "Only one side (the supplied snapshot result) is available; no baseline/changes pair or build was available for recalculation.")
		end
	elseif baseline ~= nil or changes ~= nil then
		-- One result supplied: compare it with the current build when a build is available
		if baselineStats or changesStats then
			if build and baselineStats and not changesStats then
				baselineResult = { stats = copyPlain(baselineStats), warnings = jsonArray(warningsOf(baseline)), version = versionOfRecord(baseline, nil) }
				changesResult = currentResult(build, metrics)
				t_insert(method, "compared the supplied baseline result with the current build on the current engine")
				t_insert(limitations, "The changed side is the current open build, not a separately evaluated patch revision.")
			elseif build and changesStats and not baselineStats then
				baselineResult = currentResult(build, metrics)
				changesResult = { stats = copyPlain(changesStats), warnings = jsonArray(warningsOf(changes)), version = versionOfRecord(changes, nil) }
				t_insert(method, "compared the current build on the current engine with the supplied changed result")
				t_insert(limitations, "The baseline side is the current open build, not a separately evaluated patch revision.")
			else
				baselineResult = baselineStats and { stats = copyPlain(baselineStats), warnings = jsonArray(warningsOf(baseline)), version = versionOfRecord(baseline, nil) } or nil
				changesResult = changesStats and { stats = copyPlain(changesStats), warnings = jsonArray(warningsOf(changes)), version = versionOfRecord(changes, nil) } or nil
				t_insert(method, "reported supplied result side(s) without recalculation")
				t_insert(limitations, "Both 'baseline' and 'changes' result records are needed for a numerical diff.")
			end
		end
	end

	if not baselineResult and not changesResult then
		-- Honest current-engine-only report
		local current = build and currentResult(build, metrics) or { stats = { }, warnings = { }, version = versionInfo(build) }
		baselineResult = current
		changesResult = current
		t_insert(method, "reported the current open build on the current engine revision only")
		t_insert(limitations, "Only the current engine and data revision is available; supply baseline and changes result records or build snapshots to compare.")
	end

	-- Ensure both result tables exist for results output
	baselineResult = baselineResult or changesResult
	changesResult = changesResult or baselineResult
	if baselineResult == changesResult and (request.snapshot == nil and request.baseline == nil and request.changes == nil) then
		-- single current result: no changed metrics
	end
	local baseStats = baselineResult.stats or { }
	local changeStats = changesResult.stats or { }
	local changedRows = metricsDiff(baseStats, changeStats, metrics)
	local warningChanges = warningDiff(warningsOf(baselineResult), warningsOf(changesResult))
	for _, warning in ipairs(warnings) do
		t_insert(warningChanges, { kind = "warning", warning = warning })
	end

	-- Collect explicit data changes from inputs, plus structural diff if not already included
	local haveSignature = { }
	for _, row in ipairs(dataChanges) do
		haveSignature[stable(row)] = true
	end
	local function addDataChanges(record)
		for _, row in ipairs(dataChangesOf(record)) do
			local sig = stable(row)
			if not haveSignature[sig] then
				haveSignature[sig] = true
				t_insert(dataChanges, row)
			end
		end
	end
	addDataChanges(baseline)
	addDataChanges(changes)
	addDataChanges(snapshotInput)
	if #dataChanges == 0 and baselineSnapshot and changesSnapshot then
		for _, row in ipairs(diffParts(baselineSnapshot, changesSnapshot)) do
			t_insert(dataChanges, row)
		end
	end
	-- Version changes are relevant data
	local version = {
		current = versionInfo(build),
		baseline = baselineResult.version or versionOfRecord(baseline, nil),
		changes = changesResult.version or versionOfRecord(changes, nil),
	}
	local baseVersion, changeVersion = stable(version.baseline), stable(version.changes)
	if (version.baseline and version.changes) and baseVersion ~= changeVersion then
		t_insert(dataChanges, { kind = "version", before = version.baseline, after = version.changes })
	end
	if #limitations == 0 then
		t_insert(limitations, "Mapping numerical changes to individual data or mechanic causes is not attempted; reported changes are only the observed differences.")
	end
	return {
		results = {
			baseline = {
				stats = baseStats,
				warnings = jsonArray(warningsOf(baselineResult)),
				version = baselineResult.version,
			},
			changes = {
				stats = changeStats,
				warnings = jsonArray(warningsOf(changesResult)),
				version = changesResult.version,
			},
		},
		changed = jsonArray(changedRows),
		warnings = jsonArray(warningChanges),
		dataChanges = jsonArray(dataChanges),
		version = version,
		snapshot = snapshotReport,
		method = table.concat(method, "; "),
		limitations = jsonArray(limitations),
	}
end

-- Completeness/debug helpers for version execution identities. Supplied results keep their supplied identity; a result
-- with no stated dirty state stays unknown and is never reported as clean.
local function identityForEntry(entry, version, revisionRef)
	local fields = { }
	if type(version) == "table" then
		for key, value in pairs(version) do
			if type(value) ~= "table" and key ~= "provenance" and key ~= "identity" then
				fields[key] = value
			end
		end
		if type(version.provenance) == "table" then
			for key, value in pairs(version.provenance) do
				if type(value) ~= "table" and fields[key] == nil then
					fields[key] = value
				end
			end
		end
	end
	if revisionRef ~= nil then
		fields.revision = revisionRef
		fields.luaRevision = fields.luaRevision or revisionRef
	end
	if type(entry) == "table" then
		for _, key in ipairs({
			"engineVersion", "gameVersion", "dataRevision", "treeVersion", "luaRevision", "revision", "commit", "ref",
			"luaDirty", "dirty", "dirtyStatus", "dirtyFiles", "contentDigest", "artifactDigest", "sourceDigest",
		}) do
			if entry[key] ~= nil and type(entry[key]) ~= "table" then
				fields[key] = entry[key]
				if key == "luaDirty" or key == "dirty" then
					fields.dirtyStatus = nil
				end
			end
		end
		for _, key in ipairs({ "executionIdentity", "identity", "provenance" }) do
			local raw = entry[key]
			if type(raw) == "table" then
				for field, value in pairs(raw) do
					if type(value) ~= "table" then
						fields[field] = value
						if field == "luaDirty" or field == "dirty" then
							fields.dirtyStatus = nil
						elseif field == "dirtyStatus" then
							fields.luaDirty = value == "dirty" and true or (value == "clean" and false or nil)
							fields.dirty = nil
						end
					end
				end
				if raw.dirtyFiles ~= nil then
					fields.dirtyFiles = raw.dirtyFiles
				end
			end
		end
		for _, result in ipairs({ entry.result, entry.executionResult, entry.results }) do
			if type(result) == "table" then
				for _, key in ipairs({ "executionIdentity", "identity", "provenance", "version" }) do
					if result[key] ~= nil then
						local raw = result[key]
						if type(raw) == "table" then
							for field, value in pairs(raw) do
								if type(value) ~= "table" then
									if fields[field] == nil then
										fields[field] = value
									end
									if field == "luaDirty" or field == "dirty" then
										fields.dirtyStatus = nil
									end
								end
							end
							if raw.dirtyFiles ~= nil and fields.dirtyFiles == nil then
								fields.dirtyFiles = raw.dirtyFiles
							end
						end
					end
				end
			end
		end
	end
	if fields.dirtyStatus == nil and fields.dirty == nil and fields.luaDirty == nil then
		fields.dirtyStatus = "unknown"
	end
	local provenance = provenanceRecord(fields)
	if fields.engineVersion == nil and version and version.engineVersion ~= nil then
		provenance.engineVersion = version.engineVersion
		provenance.identity.engineVersion = version.engineVersion
	end
	return provenance
end

local function compatibilityFailuresOf(record)
	local out = { }
	local function add(value)
		if type(value) == "table" then
			value = value.failure or value.detail or value.message or value.reason or stable(value)
		end
		if value ~= nil and tostring(value) ~= "" then
			t_insert(out, tostring(value))
		end
	end
	if type(record) ~= "table" then
		return out
	end
	local function collect(source)
		if type(source) == "string" then
			add(source)
		elseif type(source) == "table" then
			if source.failures ~= nil then
				collect(source.failures)
			end
			if source.errors ~= nil then
				collect(source.errors)
			end
			if source.failure ~= nil then
				add(source.failure)
			end
			if source.detail ~= nil and source.failures == nil and source.errors == nil then
				add(source.detail)
			end
			if #source > 0 then
				for _, item in ipairs(source) do
					add(item)
				end
			end
		end
	end
	collect(record.compatibilityFailures)
	collect(record.compatibility)
	if type(record.results) == "table" then
		collect(record.results.compatibilityFailures)
		collect(record.results.compatibility)
	end
	if type(record.result) == "table" then
		collect(record.result.compatibilityFailures)
		collect(record.result.compatibility)
	end
	if type(record.executionResult) == "table" then
		collect(record.executionResult.compatibilityFailures)
		collect(record.executionResult.compatibility)
	end
	return out
end

-- CompareVersions(build, request)
-- request: { snapshot?, revisions?, engines?, stat?, metrics? }
-- Returns { available, current, currentIdentity, revisions, diffs, compatibilityFailures, reason?, method, snapshot,
--           warnings, stat }.
-- Lua cannot launch or check out engines. Supplied result records are compared by version and keep their supplied
-- provenance; missing dirty state/revision stays unknown and is never reported as clean.
function Knowledge.CompareVersions(build, request)
	request = type(request) == "table" and request or { }
	local current = versionInfo(build)
	local warnings = { }
	local list = request.revisions or request.engines
	if type(list) ~= "table" then
		list = { }
	end
	local metrics = defaultMetrics(request)
	local revisions = { }
	local resultRecords = { }
	local missingPaths = { }
	local compatibilityFailures = { }
	local index = 0
	local function addEntry(entry, role)
		index = index + 1
		local row = {
			index = index,
			id = "revision " .. index,
			version = nil,
			path = nil,
			revision = nil,
			exists = nil,
			suppliedResult = false,
		}
		local stats, record, resultSource
		local entryWarnings = { }
		if type(entry) == "string" then
			row.id = entry
			if entry:find("[/\\]") then
				row.path = entry
				row.exists = fileExists(entry)
				if not row.exists then
					t_insert(missingPaths, entry)
					t_insert(warnings, "Engine path not found: " .. entry)
				end
			elseif not entry:match("^%d") then
				row.revision = entry
			end
			row.version = { engineVersion = entry:match("^%d") and entry or nil, name = entry, path = row.path }
			row.provenance = identityForEntry(nil, row.version, row.revision)
		elseif type(entry) == "table" then
			record = entry
			row.id = tostring(entry.id or entry.name or entry.revision or entry.commit or entry.ref
				or (entry.version and tostring(entry.version)) or entry.path or ("revision " .. index))
			row.path = entry.path or entry.executable or entry.enginePath or entry.binary
			if row.path then
				row.exists = fileExists(row.path)
				if not row.exists then
					t_insert(missingPaths, row.path)
					t_insert(warnings, "Engine path not found: " .. row.path)
				end
			end
			row.revision = entry.revision or entry.commit or entry.ref or entry.pin or entry.gitRevision
			row.version = versionOfRecord(entry, nil)
			resultSource = entry.result or entry.executionResult
			stats = statsOf(entry)
			if not stats and type(entry.metrics) == "table" and #entry.metrics == 0 then
				stats = entry.metrics
			end
			if not stats and type(entry.measurements) == "table" and #entry.measurements == 0 then
				stats = entry.measurements
			end
			if not stats and type(resultSource) == "table" then
				stats = statsOf(resultSource)
				if not row.version.engineVersion and type(resultSource) == "table" then
					row.version = versionOfRecord(resultSource, row.version)
				end
			end
			if not stats and entry.results then
				stats = statsOf(entry.results)
				if not row.version.engineVersion and type(entry.results) == "table" then
					row.version = versionOfRecord(entry.results, row.version)
				end
			end
			if row.revision and row.version.engineVersion == nil and row.version.version == nil then
				row.version.revision = row.revision
			end
			row.provenance = identityForEntry(entry, row.version, row.revision)
			for _, warning in ipairs(warningsOf(entry)) do
				t_insert(entryWarnings, warning)
			end
			if type(resultSource) == "table" then
				for _, warning in ipairs(warningsOf(resultSource)) do
					t_insert(entryWarnings, warning)
				end
			elseif type(entry.results) == "table" then
				for _, warning in ipairs(warningsOf(entry.results)) do
					t_insert(entryWarnings, warning)
				end
			end
		end
		if role then
			row.role = role
		end
		local compat = compatibilityFailuresOf(resultSource or entry)
		if type(entry) == "table" and resultSource and resultSource ~= entry then
			for _, failure in ipairs(compatibilityFailuresOf(entry)) do
				t_insert(compat, failure)
			end
		end
		if #compat > 0 then
			row.compatibilityFailures = jsonArray(compat)
			for _, failure in ipairs(compat) do
				t_insert(compatibilityFailures, { revision = row.id, failure = failure })
				t_insert(warnings, "Revision '" .. row.id .. "' compatibility failure: " .. failure)
			end
		end
		if stats then
			row.suppliedResult = true
			row.status = "supplied_result"
			local copyStats = { }
			for key, value in pairs(stats) do
				if type(value) == "number" then
					copyStats[key] = value
				end
			end
			row.metrics = copyStats
			row.warnings = jsonArray(entryWarnings)
			if type(row.version) == "table" and row.version.provenance then
				row.provenance = row.version.provenance
			end
			if row.provenance and row.provenance.unknown then
				t_insert(warnings, "Revision '" .. row.id .. "' result provenance is unknown (dirty status/revision not established); unknown is not treated as clean.")
			elseif row.provenance and row.provenance.dirtyStatus == "dirty" and not row.provenance.dirtyContentsKnown then
				t_insert(warnings, "Revision '" .. row.id .. "' reports a dirty checkout without a content digest; dirty filename lists do not uniquely identify the modified contents that ran.")
			end
			t_insert(resultRecords, {
				row = row,
				stats = copyStats,
				record = record,
				identity = row.provenance,
				warnings = entryWarnings,
				compatibilityFailures = compat,
			})
		elseif role ~= "snapshot" then
			if row.path and not row.exists then
				row.status = "missing_path"
				row.error = "engine path not found: " .. tostring(row.path)
			else
				row.status = "missing_result"
				row.error = "no supplied result stats; Lua does not check out, launch or execute alternate engines"
			end
		end
		t_insert(revisions, row)
		return row
	end

	local snapshotInfo
	if request.snapshot ~= nil then
		local snapshotInput = request.snapshot
		if type(snapshotInput) == "string" then
			if snapshotInput:find("<PathOfBuilding", 1, true) or snapshotInput:find("<Build", 1, true) then
				local reason = "Snapshot XML was supplied; Lua compare_versions only compares supplied result records and does not evaluate alternate engines."
				snapshotInfo = { supplied = true, kind = "xml", resolved = false, reason = reason }
			else
				local reason = "Snapshot '" .. snapshotInput .. "' is a workspace snapshot id; this module only compares supplied result records."
				snapshotInfo = { supplied = true, kind = "id", id = snapshotInput, resolved = false, reason = reason }
			end
			t_insert(warnings, snapshotInfo.reason)
		elseif type(snapshotInput) == "table" then
			local snapshotStats = statsOf(snapshotInput)
			if snapshotStats then
				local row = addEntry(snapshotInput, "snapshot")
				row.id = tostring(snapshotInput.id or snapshotInput.name or row.id)
				snapshotInfo = { supplied = true, kind = "record", resolved = true, includedAsBaseline = true, revision = row.id }
			else
				local parts = snapshotOf(snapshotInput)
				local reason = parts
					and "Snapshot parts were supplied; Lua compare_versions only compares supplied result records, not alternate engine evaluations."
					or "Snapshot table has neither result stats nor build parts; it was not included."
				snapshotInfo = { supplied = true, kind = parts and "parts" or "unknown", resolved = false, hasParts = parts ~= nil, reason = reason }
				t_insert(warnings, reason)
			end
		else
			local reason = "Snapshot must be an inline result/parts record or a workspace snapshot id string."
			snapshotInfo = { supplied = true, kind = type(snapshotInput), resolved = false, reason = reason }
			t_insert(warnings, reason)
		end
	end

	for _, entry in ipairs(list) do
		addEntry(entry, nil)
	end
	if request.engines and #list > 0 then
		local engineResultCount = 0
		for _, row in ipairs(revisions) do
			if row.role ~= "snapshot" and row.suppliedResult then
				engineResultCount = engineResultCount + 1
			end
		end
		if engineResultCount < #list then
			t_insert(warnings, "Alternate engine paths/entries were supplied; Lua cannot launch or evaluate other engine binaries. Supply saved result records with versions to compare.")
		end
	end

	local wantedMetrics, metricFilter = nil, false
	if request.stat ~= nil and tostring(request.stat) ~= "" then
		metricFilter = true
		wantedMetrics = { [tostring(request.stat)] = true }
	end
	if type(request.metrics) == "table" and #request.metrics > 0 then
		if not wantedMetrics then
			wantedMetrics = { }
			metricFilter = true
		end
		for _, metric in ipairs(request.metrics) do
			wantedMetrics[tostring(metric)] = true
		end
	end

	-- Dirty content identities at the same revision without digests cannot distinguish different execution contents.
	for first = 1, #resultRecords do
		for second = first + 1, #resultRecords do
			local a, b = resultRecords[first], resultRecords[second]
			local ia, ib = a.identity or { }, b.identity or { }
			if ia.dirtyStatus == "dirty" and ib.dirtyStatus == "dirty"
				and not ia.dirtyContentsKnown and not ib.dirtyContentsKnown
				and (ia.luaRevision == nil or ib.luaRevision == nil or ia.luaRevision == ib.luaRevision) then
				t_insert(warnings, "Revisions '" .. a.row.id .. "' and '" .. b.row.id .. "' have dirty checkouts without content digests; their executing contents cannot be distinguished.")
			end
		end
	end

	local method = "compared supplied result records by version, preserving supplied execution identities; Lua did not launch, check out or execute alternate engines."
	local available = false
	local diffs = { }
	local reason
	if #resultRecords >= 2 then
		available = true
		local base = resultRecords[1]
		local allMetrics = { }
		local seen = { }
		for _, record in ipairs(resultRecords) do
			for key in pairs(record.stats) do
				if (not metricFilter or wantedMetrics[key]) and not seen[key] then
					seen[key] = true
					t_insert(allMetrics, key)
				end
			end
		end
		t_sort(allMetrics)
		for indexRecord = 2, #resultRecords do
			local other = resultRecords[indexRecord]
			for _, metric in ipairs(allMetrics) do
				local before = tonumber(base.stats[metric])
				local after = tonumber(other.stats[metric])
				if before ~= nil or after ~= nil then
					local delta = (before ~= nil and after ~= nil) and (after - before) or nil
					if (before ~= nil) ~= (after ~= nil) or (delta ~= nil and math.abs(delta) > 1e-9) then
						local percent
						if delta and before and math.abs(before) > 1e-12 then
							percent = delta / math.abs(before) * 100
						end
						t_insert(diffs, {
							from = base.row.id,
							to = other.row.id,
							metric = metric,
							measurement = metric,
							fromValue = before,
							toValue = after,
							delta = delta,
							percent = percent,
							fromIdentity = base.identity,
							toIdentity = other.identity,
							fromWarnings = jsonArray(base.warnings or { }),
							toWarnings = jsonArray(other.warnings or { }),
						})
					end
				end
			end
		end
	else
		local parts = { }
		if #list == 0 and #resultRecords == 0 then
			t_insert(parts, "No alternate engine revisions or saved results were supplied; only the current engine is available")
		elseif #resultRecords == 1 then
			t_insert(parts, "Only one revision with saved results was supplied; at least two are needed to compare")
		else
			t_insert(parts, "No supplied revision included saved results; this module cannot run alternate engine binaries")
		end
		if #missingPaths > 0 then
			t_insert(parts, "engine path(s) not found: " .. table.concat(missingPaths, ", "))
		end
		if #missingPaths == 0 and request.engines and #list > 0 then
			t_insert(parts, "engine paths were supplied but alternate engine binaries cannot be launched and evaluated from this Lua module; supply saved results with versions")
		end
		reason = table.concat(parts, "; ")
	end

	return {
		available = available,
		current = current,
		currentIdentity = current.provenance,
		revisions = jsonArray(revisions),
		diffs = available and jsonArray(diffs) or jsonArray({ }),
		compatibilityFailures = jsonArray(compatibilityFailures),
		reason = reason,
		method = method,
		snapshot = snapshotInfo,
		warnings = jsonArray(warnings),
		stat = request.stat ~= nil and tostring(request.stat) or nil,
	}
end

return Knowledge
