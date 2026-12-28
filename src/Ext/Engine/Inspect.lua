-- Path of Building (fork)
--
-- Module: Engine / Inspect
-- Read-only inspection of the open build: capabilities, build sections, game data search, metric
-- discovery, PoB stat breakdowns, checks with affected sources, and candidate ranking.
--
-- Everything here reads PoB's own data, calculation output and controls. Nothing is changed on the build.

local Sheet = LoadModule("Ext/Engine/Sheet")
local Tree = LoadModule("Ext/Engine/Tree")
local TreeSpecs = LoadModule("Ext/Engine/TreeSpecs")
local Gems = LoadModule("Ext/Engine/Gems")
local Items = LoadModule("Ext/Engine/Items")
local Checks = LoadModule("Ext/Engine/Checks")
local Combat = LoadModule("Ext/Engine/Combat")
local Parts = LoadModule("Ext/Engine/Parts")
local Planner = LoadModule("Ext/Engine/Planner")
local Character = LoadModule("Ext/Engine/Character")
local NodePower = LoadModule("Ext/Engine/NodePower")
local Uptime = LoadModule("Ext/Engine/Uptime")
local Setups = LoadModule("Ext/Engine/Setups")

local Work = LoadModule("Ext/Engine/Work")

local Inspect = { }

local function jsonArray(list)
	return setmetatable(list, { __jsontype = "array" })
end

local function copyList(list)
	local out = { }
	for index, value in ipairs(list or { }) do
		out[index] = value
	end
	return jsonArray(out)
end

local function sortedKeys(map)
	local keys = { }
	for key in pairs(map or { }) do
		keys[#keys + 1] = key
	end
	table.sort(keys, function(a, b)
		return tostring(a) < tostring(b)
	end)
	return keys
end

local function finiteNumber(value)
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function getBuild()
	return rawget(_G, "build")
end

local function hasBuild()
	local current = getBuild()
	return current and current.spec and current.calcsTab and current.calcsTab.mainOutput
end

local function requireBuild()
	local current = getBuild()
	if not (current and current.spec and current.calcsTab and current.calcsTab.mainOutput) then
		error("no build is loaded", 0)
	end
	return current
end

local function trimText(value)
	return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- ----------------------------------------------------------------------------------------------------------------
-- Executing artifact provenance
-- ----------------------------------------------------------------------------------------------------------------

local sha2Lib
do
	local ok, lib = pcall(require, "sha2")
	if ok and type(lib) == "table" and type(lib.sha256) == "function" then
		sha2Lib = lib
	end
end

-- Deterministic fallback when sha2 is unavailable (for example a host that stripped runtime/lua). It is not
-- cryptographic, but still identifies different dirty contents instead of reporting a clean or shared identity.
local function fallbackHash(text)
	local h1, h2, h3 = 5381, 2166136261 % 4294967296, 3735928559
	for index = 1, #text do
		local byte = text:byte(index)
		h1 = (h1 * 33 + byte) % 4294967296
		h2 = (h2 * 131 + byte + index) % 4294967296
		h3 = (h3 * 65599 + byte) % 4294967293
	end
	return string.format("%08x%08x%08x%08x", h1, h2, h3, #text % 4294967296)
end

local CONTENT_HASH_KIND = sha2Lib and "sha256" or "fallback-fnv"

local function contentHash(text)
	if text == nil then
		return nil
	end
	if sha2Lib then
		local ok, digest = pcall(sha2Lib.sha256, text)
		if ok and type(digest) == "string" then
			return digest
		end
	end
	return fallbackHash(text)
end

local function readFileBytes(path)
	if type(path) ~= "string" or path == "" then
		return nil
	end
	local file = io.open(path, "rb")
	if not file then
		return nil
	end
	local data = file:read("*a")
	file:close()
	return data
end

local function pathJoin(base, relative)
	base = tostring(base or "")
	relative = tostring(relative or "")
	if base == "" or base == "." then
		return relative
	end
	local sep = base:find("\\", 1, true) and "\\" or "/"
	relative = relative:gsub("^[\\/]+", ""):gsub("/", sep):gsub("\\", sep)
	if base:sub(-1) == "/" or base:sub(-1) == "\\" then
		return base .. relative
	end
	return base .. sep .. relative
end

local ENGINE_ARTIFACT_FILES = {
	"Analysis.lua", "Boot.lua", "BuildFile.lua", "BuildInfo.lua", "Character.lua", "Checks.lua",
	"Combat.lua", "Craft.lua", "Crafting.lua", "Engine.lua", "GameArt.lua", "Gems.lua", "Groups.lua",
	"Inspect.lua", "Items.lua", "Journal.lua", "Knowledge.lua", "Links.lua", "Market.lua",
	"NodePower.lua", "Parts.lua", "Planner.lua", "Screen.lua", "ScreenFonts.lua", "Setups.lua",
	"Sheet.lua", "Slots.lua", "Stdio.lua", "Trade.lua", "Tree.lua", "TreeSpecs.lua", "Uptime.lua",
}

local function detectedEngineLocation()
	local info = debug and debug.getinfo(1, "S")
	local source = info and info.source
	if type(source) ~= "string" or source:sub(1, 1) ~= "@" then
		return nil, nil
	end
	local path = source:sub(2):gsub("\\", "/")
	local root = path:match("^(.*)/src/Ext/Engine/Inspect%.lua$")
	if root then
		return root, root .. "/src/Ext/Engine"
	end
	if path:match("^src/Ext/Engine/Inspect%.lua$") then
		return ".", "src/Ext/Engine"
	end
	if path:match("^Ext/Engine/Inspect%.lua$") then
		return "..", "Ext/Engine"
	end
	local engineDir = path:match("^(.*)/Inspect%.lua$")
	if engineDir then
		return engineDir, engineDir
	end
	return nil, nil
end

local GIT_MARKER = "__POB_GIT_OK__"
local WINDOWS = package.config:sub(1, 1) == "\\"

local function quoteArg(value)
	value = tostring(value)
	if WINDOWS then
		return '"' .. value:gsub('"', '""') .. '"'
	end
	return "'" .. value:gsub("'", "'\\''") .. "'"
end

-- Runs git through io.popen with platform-specific quoting/redirection. A marker on stdout distinguishes a
-- successful command from a missing git binary or a failed git command; nil means the answer is unknown, not
-- "clean". The final marker line is matched from the end so a path containing the marker cannot be mistaken for
-- the success marker.
local function runGit(cwd, args)
	if type(args) == "string" then
		args = { args }
	end
	local parts = { "git", "-c", quoteArg("safe.directory=*") }
	if cwd and cwd ~= "" then
		parts[#parts + 1] = "-C"
		parts[#parts + 1] = quoteArg(cwd)
	end
	for _, arg in ipairs(args or { }) do
		parts[#parts + 1] = quoteArg(arg)
	end
	local redirect = WINDOWS and " 2>NUL" or " 2>/dev/null"
	local command = table.concat(parts, " ") .. redirect .. " && echo " .. GIT_MARKER
	local ok, pipe = pcall(io.popen, command, "r")
	if not ok or not pipe then
		return nil
	end
	local readOk, output = pcall(pipe.read, pipe, "*a")
	pcall(pipe.close, pipe)
	if not readOk then
		return nil
	end
	output = output or ""
	local markerAt = output:match("()" .. GIT_MARKER .. "%s*$")
	if not markerAt then
		return nil
	end
	local result = output:sub(1, markerAt - 1)
	result = result:gsub("\r\n$", ""):gsub("\n$", "")
	return result
end

local function unquoteGitPath(path)
	if type(path) ~= "string" or path:sub(1, 1) ~= '"' or path:sub(-1) ~= '"' then
		return path
	end
	local inner = path:sub(2, -2)
	inner = inner:gsub("\\n", "\n"):gsub("\\t", "\t"):gsub('\\"', '"'):gsub("\\\\", "\\")
	return inner
end

local function parseStatus(statusText)
	local entries = { }
	for line in tostring(statusText or ""):gmatch("[^\r\n]+") do
		if #line >= 4 then
			local code = line:sub(1, 2)
			local path = unquoteGitPath(line:sub(4))
			local oldPath, newPath = path:match("^(.-) %-> (.*)$")
			if newPath then
				path = newPath
			end
			if path ~= "" then
				entries[#entries + 1] = {
					path = path,
					originalPath = oldPath,
					status = code,
					deleted = code:find("D", 1, true) ~= nil,
				}
			end
		end
	end
	return entries
end

local function parseLsTree(text)
	local entries = { }
	for line in tostring(text or ""):gmatch("[^\r\n]+") do
		local mode, kind, digest, path = line:match("^(%d+) (%a+) (%x+)\t(.+)$")
		if path then
			entries[#entries + 1] = {
				path = unquoteGitPath(path),
				kind = kind == "tree" and "tree" or "lua",
				digest = digest,
				digestKind = "git-blob",
				gitMode = mode,
			}
		end
	end
	return entries
end

local function manifestDigest(entries)
	local lines = { }
	for _, entry in ipairs(entries) do
		lines[#lines + 1] = table.concat({
			tostring(entry.path or ""),
			tostring(entry.kind or ""),
			tostring(entry.digestKind or ""),
			tostring(entry.digest or ""),
			entry.dirty and "dirty" or "clean",
		}, "\0")
	end
	table.sort(lines)
	return #lines > 0 and contentHash(table.concat(lines, "\n")) or nil
end

local function collectProvenance(options)
	options = type(options) == "table" and options or { }
	local runGitFn = options.runGit or runGit
	local readFileFn = options.readFile or readFileBytes
	local detectedRoot, detectedEngineDir = detectedEngineLocation()
	local vcsRoot
	if options.root ~= nil then
		if options.root ~= false then
			vcsRoot = tostring(options.root)
		end
	else
		local output = runGitFn(nil, { "rev-parse", "--show-toplevel" })
		if output then
			local root = trimText(output)
			if root ~= "" then
				vcsRoot = root
			end
		end
	end
	local sourceRoot = options.sourceRoot or vcsRoot or detectedRoot
	local engineDir
	if options.engineDir ~= nil then
		engineDir = options.engineDir
	elseif options.sourceRoot ~= nil then
		engineDir = pathJoin(options.sourceRoot, "src/Ext/Engine")
	elseif vcsRoot then
		engineDir = pathJoin(vcsRoot, "src/Ext/Engine")
	else
		engineDir = detectedEngineDir
	end
	local unknownReasons = { }
	local function noteUnknown(reason)
		if reason and reason ~= "" then
			unknownReasons[#unknownReasons + 1] = tostring(reason)
		end
	end

	local revision, shortRevision, dirtyKnown, isDirty
	local dirtyEntries, dirtyDetails = { }, { }
	local dirtyComplete = true
	local diffDigest
	local dataTreeId
	local revisionFromGit = false
	if vcsRoot and options.vcs ~= false then
		local rev = runGitFn(vcsRoot, { "rev-parse", "HEAD" })
		if rev then
			local trimmed = trimText(rev)
			if trimmed ~= "" then
				revision = trimmed
				revisionFromGit = true
			end
		end
		if revision then
			local short = runGitFn(vcsRoot, { "rev-parse", "--short", "HEAD" })
			if short then
				local trimmed = trimText(short)
				if trimmed ~= "" then
					shortRevision = trimmed
				end
			end
			if not shortRevision then
				shortRevision = revision:sub(1, 7)
			end
			local statusText = runGitFn(vcsRoot, { "status", "--porcelain", "--untracked-files=all", "--", "src" })
			if statusText then
				dirtyKnown = true
				dirtyEntries = parseStatus(statusText)
				isDirty = #dirtyEntries > 0
				if isDirty then
					local diffText = runGitFn(vcsRoot, { "diff", "--binary", "HEAD", "--", "src" })
					if diffText ~= nil then
						diffDigest = contentHash(diffText)
					end
				end
			else
				dirtyKnown = false
				noteUnknown("git status unavailable")
			end
			local dataTree = runGitFn(vcsRoot, { "rev-parse", "HEAD:src/Data" })
			if dataTree then
				local trimmed = trimText(dataTree)
				if trimmed ~= "" then
					dataTreeId = trimmed
				end
			end
		else
			dirtyKnown = false
			noteUnknown("git revision unavailable")
		end
	elseif options.vcs == false then
		dirtyKnown = false
		noteUnknown("git provenance disabled")
	else
		noteUnknown("git unavailable or not a git checkout (missing Git, packaged build or unavailable checkout)")
		dirtyKnown = false
	end

	-- Hash dirty files from disk (or the injected reader). Deleted files are known by status + revision; an
	-- unreadable modified/untracked file makes the dirty identity unknown rather than silently clean.
	if vcsRoot and dirtyEntries and #dirtyEntries > 0 then
		for _, entry in ipairs(dirtyEntries) do
			local detail = {
				path = entry.path,
				status = entry.status,
				available = false,
				bytes = nil,
				digest = nil,
			}
			if entry.deleted then
				detail.deleted = true
				detail.known = true
			else
				local fullPath = pathJoin(vcsRoot, entry.path)
				local data = readFileFn(fullPath)
				if data ~= nil then
					detail.available = true
					detail.known = true
					detail.bytes = #data
					detail.digest = contentHash(data)
				else
					detail.known = false
					detail.error = "file content unavailable"
					dirtyComplete = false
					noteUnknown("dirty file content unavailable: " .. tostring(entry.path))
				end
			end
			dirtyDetails[#dirtyDetails + 1] = detail
		end
	end
	local dirtyByPath = { }
	for _, detail in ipairs(dirtyDetails) do
		dirtyByPath[detail.path] = detail
	end
	local dirtyDigest
	if dirtyKnown and isDirty and dirtyComplete then
		local lines = { }
		for _, detail in ipairs(dirtyDetails) do
			lines[#lines + 1] = table.concat({
				tostring(detail.path),
				tostring(detail.status),
				detail.deleted and "deleted" or tostring(detail.digest or ""),
			}, "\0")
		end
		table.sort(lines)
		dirtyDigest = contentHash(table.concat(lines, "\n") .. (diffDigest and ("\ndiff:" .. diffDigest) or ""))
	end

	-- Artifact manifest: engine Lua files from git tree metadata when the working tree status is known, overlaid
	-- with hashed dirty contents; otherwise hash the executing engine files on disk. When git status is unavailable
	-- the git tree is never used as the executing identity because the working tree may differ from HEAD.
	local manifestByPath = { }
	local manifestKnown = true
	local function addManifest(entry)
		manifestByPath[entry.path] = entry
	end
	local function manifestKind(path)
		if path:find("^src/Data/") then
			return "data"
		elseif path:find("^src/Ext/Engine/") then
			return "lua"
		end
		return "other"
	end
	local function dirtyManifestEntry(detail)
		if detail.deleted then
			return {
				path = detail.path,
				kind = manifestKind(detail.path),
				digest = "deleted",
				digestKind = "status",
				available = true,
				dirty = true,
				deleted = true,
				status = detail.status,
				source = "git-status",
			}
		elseif detail.available then
			return {
				path = detail.path,
				kind = manifestKind(detail.path),
				digest = detail.digest,
				digestKind = CONTENT_HASH_KIND,
				bytes = detail.bytes,
				available = true,
				dirty = true,
				status = detail.status,
				source = "working-tree",
			}
		end
		manifestKnown = false
		return {
			path = detail.path,
			kind = manifestKind(detail.path),
			digest = nil,
			digestKind = "unknown",
			available = false,
			dirty = true,
			status = detail.status,
			source = "git-status",
			error = detail.error,
		}
	end
	local treeManifestLoaded = false
	if revisionFromGit and dirtyKnown then
		local lsTree = runGitFn(vcsRoot, { "ls-tree", "-r", "HEAD", "--", "src/Ext/Engine" })
		if lsTree then
			for _, entry in ipairs(parseLsTree(lsTree)) do
				entry.kind = "lua"
				entry.available = true
				entry.source = "git-tree"
				addManifest(entry)
			end
			treeManifestLoaded = true
		else
			noteUnknown("git tree listing unavailable")
		end
	elseif revisionFromGit then
		noteUnknown("git tree listing unavailable while dirty state is unknown")
	end
	if treeManifestLoaded then
		for _, detail in ipairs(dirtyDetails) do
			addManifest(dirtyManifestEntry(detail))
		end
	else
		if engineDir then
			local list = options.artifactFiles or ENGINE_ARTIFACT_FILES
			local readable, missing = 0, 0
			for _, name in ipairs(list) do
				local rel = name:find("/", 1, true) and name or ("src/Ext/Engine/" .. name)
				local detail = dirtyByPath[rel]
				if detail then
					addManifest(dirtyManifestEntry(detail))
					if detail.deleted or detail.available then
						readable = readable + 1
					else
						missing = missing + 1
					end
				else
					local fileName = rel:match("([^/\\]+)$") or rel
					local fullPath = pathJoin(engineDir, fileName)
					local data = readFileFn(fullPath)
					if data ~= nil then
						readable = readable + 1
						addManifest({
							path = rel,
							kind = "lua",
							digest = contentHash(data),
							digestKind = CONTENT_HASH_KIND,
							bytes = #data,
							available = true,
							source = "filesystem",
						})
					else
						missing = missing + 1
					end
				end
			end
			if missing > 0 then
				manifestKnown = false
				noteUnknown("engine source files unavailable (" .. tostring(missing) .. " missing)")
			end
			if readable == 0 then
				manifestKnown = false
				noteUnknown("engine source files unavailable")
			end
		else
			manifestKnown = false
			noteUnknown("engine source files unavailable")
		end
		if dirtyKnown then
			for _, detail in ipairs(dirtyDetails) do
				if not manifestByPath[detail.path] then
					addManifest(dirtyManifestEntry(detail))
				end
			end
		end
	end
	local hasEngineEntries = false
	for path in pairs(manifestByPath) do
		if path:find("^src/Ext/Engine/") then
			hasEngineEntries = true
			break
		end
	end
	if not hasEngineEntries then
		manifestKnown = false
		noteUnknown("engine source files unavailable")
	end
	local manifest = { }
	for _, entry in pairs(manifestByPath) do
		manifest[#manifest + 1] = entry
	end
	table.sort(manifest, function(a, b)
		return tostring(a.path) < tostring(b.path)
	end)
	local artifactDigest = (manifestKnown and hasEngineEntries and manifestDigest(manifest)) or nil
	local artifactsKnown = artifactDigest ~= nil

	local contentDigest, contentSource
	if revision and dirtyKnown and artifactDigest then
		if isDirty then
			if dirtyComplete and dirtyDigest then
				contentDigest = contentHash("git\0" .. revision .. "\0dirty\0" .. tostring(dirtyDigest) .. "\0"
					.. tostring(artifactDigest))
				contentSource = "git-dirty-content"
			end
		else
			contentDigest = contentHash("git\0" .. revision .. "\0clean\0" .. tostring(artifactDigest))
			contentSource = "git-clean"
		end
	elseif artifactsKnown then
		contentDigest = artifactDigest
		contentSource = "engine-artifacts"
	end
	if not contentDigest then
		noteUnknown("content identity unavailable")
	end

	local dirtyPublic = { }
	for _, detail in ipairs(dirtyDetails) do
		dirtyPublic[#dirtyPublic + 1] = {
			path = detail.path,
			status = detail.status,
			available = detail.available and true or false,
			known = detail.known and true or false,
			bytes = detail.bytes,
			digest = detail.digest,
			deleted = detail.deleted and true or nil,
			error = detail.error,
		}
	end
	local dirtyPaths = { }
	for _, detail in ipairs(dirtyDetails) do
		dirtyPaths[#dirtyPaths + 1] = detail.path
	end

	local dirtyValue
	if dirtyKnown then
		dirtyValue = isDirty and true or false
	else
		dirtyValue = "unknown"
	end
	local dirtyContentsKnown = dirtyKnown and (not isDirty or (dirtyComplete and dirtyDigest ~= nil and contentDigest ~= nil)) and true or false
	local checkout = {
		root = vcsRoot,
		sourceRoot = sourceRoot,
		revision = revision,
		shortRevision = shortRevision,
		dirtyKnown = dirtyKnown and true or false,
		dirty = dirtyValue,
		status = dirtyKnown and (isDirty and "dirty" or "clean") or "unknown",
		clean = (dirtyKnown and not isDirty) and true or false,
		dirtyCount = #dirtyPaths,
		dirtyFiles = jsonArray(dirtyPaths),
		dirtyFileDigests = jsonArray(dirtyPublic),
		diffDigest = diffDigest,
		dirtyDigest = dirtyDigest,
		dirtyComplete = (dirtyKnown and dirtyComplete) and true or false,
		dirtyContentsKnown = dirtyContentsKnown,
		contentDigest = contentDigest,
		contentDigestKind = CONTENT_HASH_KIND,
		contentSource = contentSource,
		artifactDigest = artifactDigest,
		artifactManifest = jsonArray(manifest),
		artifactsKnown = artifactsKnown and true or false,
		dataTreeId = dataTreeId,
		dataContentKnown = (revision ~= nil and dirtyKnown and not isDirty) and true or false,
		unknownReason = #unknownReasons > 0 and table.concat(unknownReasons, "; ") or nil,
		provenanceVersion = 1,
	}
	return checkout
end

Inspect.ProvenanceInfo = collectProvenance
Inspect.RunGit = runGit
Inspect.ContentDigest = contentHash
Inspect.RuntimeArtifactFiles = jsonArray({ unpack(ENGINE_ARTIFACT_FILES) })

local checkoutCache
local function luaCheckout()
	if not checkoutCache then
		checkoutCache = collectProvenance()
	end
	return checkoutCache
end

local function treeVersion()
	return tostring(latestTreeVersion or "unknown")
end

local function sourceRevisionVersion(tree, checkout)
	checkout = checkout or luaCheckout()
	local checkoutLabel
	if checkout.revision then
		local suffix = ""
		if checkout.dirtyKnown then
			if checkout.dirty == true then
				suffix = "+dirty"
			end
		else
			suffix = "+unknown"
		end
		checkoutLabel = (checkout.shortRevision or tostring(checkout.revision):sub(1, 7)) .. suffix
	else
		checkoutLabel = "unknown"
	end
	local content = checkout.contentDigest or checkout.dirtyDigest
	if content and content ~= "" then
		return ("tree=%s;checkout=%s;content=%s"):format(tostring(tree or "unknown"), checkoutLabel, tostring(content))
	end
	return ("tree=%s;checkout=%s"):format(tostring(tree or "unknown"), checkoutLabel)
end

local function dataRevision(checkout)
	return sourceRevisionVersion(treeVersion(), checkout)
end

Inspect.DataRevision = function(tree, checkout)
	if tree == nil then
		tree = treeVersion()
	end
	if checkout == nil then
		checkout = luaCheckout()
	end
	return sourceRevisionVersion(tree, checkout)
end

local LIFECYCLE = {
	token = nil,
}
LIFECYCLE.token = contentHash("lifecycle\0" .. tostring(LIFECYCLE) .. "\0" .. tostring(os.time()) .. "\0"
	.. tostring(os.clock()))

local function lifecycleProvenance(checkout)
	checkout = checkout or luaCheckout()
	local executionId = contentHash(table.concat({
		"execution",
		tostring(LIFECYCLE.token),
		tostring(launch and launch.versionNumber or "unknown"),
		tostring(latestTreeVersion or "unknown"),
		tostring(checkout.contentDigest or "unknown"),
		tostring(checkout.dirtyDigest or ""),
		tostring(checkout.diffDigest or ""),
		tostring(checkout.artifactDigest or ""),
	}, "\0"))
	return {
		schemaVersion = 1,
		provenanceVersion = checkout.provenanceVersion,
		kind = "executing",
		engineLifecycleId = LIFECYCLE.token,
		executionId = executionId,
		revision = checkout.revision,
		shortRevision = checkout.shortRevision,
		dirtyKnown = checkout.dirtyKnown,
		dirty = checkout.dirty,
		status = checkout.status,
		clean = checkout.clean,
		dirtyComplete = checkout.dirtyComplete,
		dirtyContentsKnown = checkout.dirtyContentsKnown,
		dirtyFiles = checkout.dirtyFiles,
		dirtyFileDigests = checkout.dirtyFileDigests,
		contentDigest = checkout.contentDigest,
		contentSource = checkout.contentSource,
		dirtyDigest = checkout.dirtyDigest,
		diffDigest = checkout.diffDigest,
		artifactDigest = checkout.artifactDigest,
		artifactsKnown = checkout.artifactsKnown,
		artifactManifest = checkout.artifactManifest,
		dataTreeId = checkout.dataTreeId,
		unknownReason = checkout.unknownReason,
		hostArtifacts = {
			known = false,
			note = "Host binary and frontend artifact identities are supplied by the host process; Lua reports only its executing engine artifacts and leaves baseline provenance to the host.",
		},
	}
end

Inspect.Provenance = lifecycleProvenance

local function gameVersion()
	local version = treeVersions and latestTreeVersion and treeVersions[latestTreeVersion]
	if version and version.display then
		return tostring(version.display):gsub("_", ".")
	end
	return treeVersion():gsub("_", ".")
end

local function stripColour(text)
	return tostring(text or ""):gsub("%^x%x%x%x%x%x%x", ""):gsub("%^%d", "")
end

-- Copy plain data with a depth bound, skipping cycles and non-data values.
local function safeCopy(value, depth, seen)
	depth = depth or 0
	if type(value) ~= "table" then
		if type(value) == "string" or type(value) == "number" or type(value) == "boolean" then
			return value
		end
		return nil
	end
	if depth >= 4 then
		return nil
	end
	seen = seen or { }
	if seen[value] then
		return nil
	end
	seen[value] = true
	local out = { }
	for key, item in pairs(value) do
		if type(key) == "string" or type(key) == "number" then
			local copied = safeCopy(item, depth + 1, seen)
			if copied ~= nil then
				out[key] = copied
			end
		end
	end
	seen[value] = nil
	-- Make array-like tables arrays for JSON, when keys are 1..n
	local n = #out
	if n > 0 and next(out) ~= nil then
		local count = 0
		for _ in pairs(out) do count = count + 1 end
		if count == n then
			return jsonArray(out)
		end
	end
	return out
end

-- Values of one actor output, including the Minion sub-table and dotted output paths.
local function readOutputValue(output, stat)
	if not output or type(stat) ~= "string" then
		return nil
	end
	if stat:match("^Minion%u") then
		local field = stat:sub(7)
		return output.Minion and output.Minion[field]
	end
	local direct = output[stat]
	if direct ~= nil then
		return direct
	end
	if not stat:find(".", 1, true) then
		return nil
	end
	local value = output
	for part in stat:gmatch("[^%.]+") do
		if type(value) ~= "table" then
			return nil
		end
		value = value[part]
		if value == nil then
			return nil
		end
	end
	return value
end

local function mainOutputOf(build)
	return build and build.calcsTab and build.calcsTab.mainOutput or { }
end

-- ----------------------------------------------------------------------------------------------------------------
-- Metric definitions
-- ----------------------------------------------------------------------------------------------------------------

local METRIC_ORDER = {
	-- Offence
	"CombinedDPS", "CombinedAvg", "TotalDPS", "FullDPS", "AverageHit", "AverageDamage",
	"Speed", "CastRate", "HitSpeed",
	"WithIgniteDPS", "WithBleedDPS", "WithPoisonDPS", "IgniteDPS", "BleedDPS", "PoisonDPS",
	"TotalDot", "TotalDotDPS", "CritChance", "CritMultiplier", "Accuracy", "HitChance",
	"MinionCombinedDPS", "MinionAverageHit", "MinionSpeed",
	-- Defence and attributes
	"Life", "Mana", "EnergyShield", "Spirit", "SpiritUnreserved", "Ward",
	"TotalEHP", "SecondMinimalMaximumHitTaken",
	"PhysicalMaximumHitTaken", "FireMaximumHitTaken", "ColdMaximumHitTaken",
	"LightningMaximumHitTaken", "ChaosMaximumHitTaken",
	"Armour", "Evasion", "BlockChance", "SpellBlockChance", "SpellSuppressionChance",
	"FireResist", "ColdResist", "LightningResist", "ChaosResist",
	"MissingFireResist", "MissingColdResist", "MissingLightningResist", "MissingChaosResist",
	"Str", "Dex", "Int", "TotalAttr",
	-- Resources, costs and recovery
	"LifeCost", "ManaCost", "SpiritCost", "LifePerSecondCost", "ManaPerSecondCost", "EnergyShieldPerSecondCost",
	"LifeRegen", "ManaRegen", "EnergyShieldRegen", "EnergyShieldRecharge",
	"LifeRecovery", "ManaRecovery", "EnergyShieldRecovery",
	"LifeReserved", "ManaReserved", "SpiritReserved",
	"LifeLeechRateTotal", "ManaLeechRateTotal", "EnergyShieldLeechRateTotal",
	"RageRegen", "RageRecovery",
	-- Timing
	"Time", "HitTime", "Cooldown",
}

local METRIC_SPECS = {
	-- Offence
	TotalDPS = {
		label = "Hit DPS", unit = "damage/second", kind = "total_damage", scope = "offense",
		definition = "PoB's TotalDPS output: AverageDamage (AverageHit x chance to hit) x hit/attack/cast rate x DPS multiplier x quantity multiplier. Excludes added damage-over-time unless read through CombinedDPS.",
	},
	FullDPS = {
		label = "Full DPS", unit = "damage/second", kind = "total_damage", scope = "offense",
		definition = "PoB's FullDPS roll-up: CombinedDPS of all skill groups ticked 'Include in Full DPS' (calcFullDPS). Zero when no group is included.",
	},
	AverageHit = {
		label = "Average Hit", unit = "damage", kind = "average_hit", scope = "offense",
		definition = "Average damage of one hit, mixing non-crit and crit damage by crit chance; before the chance-to-hit multiplier.",
	},
	AverageDamage = {
		label = "Average Damage", unit = "damage", kind = "average_hit", scope = "offense",
		definition = "AverageHit multiplied by HitChance / 100. PoB's power stat list labels AverageDamage 'Average Hit'; it is chance-to-hit adjusted unless HitChance is 100%.",
	},
	Speed = {
		label = "Attack/Cast Speed", unit = "actions/second", kind = "rate", scope = "offense",
		definition = "PoB's Speed output for the main skill: actions per second (1 / action time after PoB's speed multipliers and caps).",
	},
	CastRate = {
		label = "Cast Rate", unit = "actions/second", kind = "rate", scope = "offense",
		definition = "PoB's CastRate output when exposed for the main skill (casts per second).",
	},
	HitSpeed = {
		label = "Hit Rate", unit = "hits/second", kind = "rate", scope = "offense",
		definition = "PoB's HitSpeed output when exposed for the main skill (hit rate used for hit-based damage and effects).",
	},
	WithIgniteDPS = {
		label = "Hit + Ignite DPS", unit = "damage/second", kind = "total_damage", scope = "offense",
		definition = "PoB's WithIgniteDPS: skill damage plus ignite damage per second (or per use in Average Damage mode).",
	},
	WithBleedDPS = {
		label = "Hit + Bleed DPS", unit = "damage/second", kind = "total_damage", scope = "offense",
		definition = "PoB's WithBleedDPS: skill damage plus bleed damage per second (or per use in Average Damage mode).",
	},
	WithPoisonDPS = {
		label = "Hit + Poison DPS", unit = "damage/second", kind = "total_damage", scope = "offense",
		definition = "PoB's WithPoisonDPS: skill damage plus poison damage per second (or per use in Average Damage mode).",
	},
	IgniteDPS = {
		label = "Ignite DPS", unit = "damage/second", kind = "total_damage", scope = "offense",
		definition = "PoB's IgniteDPS output when exposed for the main skill.",
	},
	BleedDPS = {
		label = "Bleed DPS", unit = "damage/second", kind = "total_damage", scope = "offense",
		definition = "PoB's BleedDPS output when exposed for the main skill.",
	},
	PoisonDPS = {
		label = "Poison DPS", unit = "damage/second", kind = "total_damage", scope = "offense",
		definition = "PoB's PoisonDPS output when exposed for the main skill.",
	},
	TotalDot = {
		label = "Total DoT", unit = "damage", kind = "total_damage", scope = "offense",
		definition = "PoB's TotalDot output: damage-over-time component used in combined calculations.",
	},
	TotalDotDPS = {
		label = "Total DoT DPS", unit = "damage/second", kind = "total_damage", scope = "offense",
		definition = "PoB's TotalDotDPS output: summed damage-over-time per second (capped by PoB's DoT cap).",
	},
	CritChance = {
		label = "Crit Chance", unit = "%", kind = "other", scope = "offense",
		definition = "PoB's effective critical strike chance for the main skill.",
	},
	CritMultiplier = {
		label = "Crit Multiplier", unit = "x", kind = "other", scope = "offense",
		definition = "PoB's critical strike damage multiplier for the main skill.",
	},
	Accuracy = {
		label = "Accuracy", unit = "rating", kind = "other", scope = "offense",
		definition = "PoB's Accuracy rating for the main skill when exposed.",
	},
	HitChance = {
		label = "Hit Chance", unit = "%", kind = "other", scope = "offense",
		definition = "PoB's chance for the main skill to hit the configured enemy.",
	},
	MinionCombinedDPS = {
		label = "Minion Combined DPS", unit = "damage/second", kind = "total_damage", scope = "offense",
		definition = "PoB's Minion.CombinedDPS output. Like CombinedDPS, a skill in Average Damage mode reports combined damage per use rather than per second.",
	},
	MinionAverageHit = {
		label = "Minion Average Hit", unit = "damage", kind = "average_hit", scope = "offense",
		definition = "PoB's Minion.AverageHit output when a minion is calculated for the main skill.",
	},
	MinionSpeed = {
		label = "Minion Attack/Cast Speed", unit = "actions/second", kind = "rate", scope = "offense",
		definition = "PoB's Minion.Speed output: the minion's actions per second.",
	},

	-- Defence, pools and attributes
	Life = {
		label = "Life", unit = "life", kind = "pool", scope = "defense",
		definition = "PoB's maximum Life output.",
	},
	Mana = {
		label = "Mana", unit = "mana", kind = "pool", scope = "defense",
		definition = "PoB's maximum Mana output.",
	},
	EnergyShield = {
		label = "Energy Shield", unit = "energy shield", kind = "pool", scope = "defense",
		definition = "PoB's maximum Energy Shield output.",
	},
	Spirit = {
		label = "Spirit", unit = "spirit", kind = "pool", scope = "defense",
		definition = "PoB's maximum Spirit output.",
	},
	SpiritUnreserved = {
		label = "Unreserved Spirit", unit = "spirit", kind = "pool", scope = "defense",
		definition = "PoB's Spirit left after reservations.",
	},
	Ward = {
		label = "Runic Ward", unit = "ward", kind = "pool", scope = "defense",
		definition = "PoB's maximum Runic Ward output.",
	},
	TotalEHP = {
		label = "Effective Hit Pool", unit = "damage", kind = "pool", scope = "defense",
		definition = "PoB's TotalEHP: effective damage the configured enemy must deal to kill the character through all defensive layers.",
	},
	SecondMinimalMaximumHitTaken = {
		label = "Effective Maximum Hit Taken", unit = "damage", kind = "pool", scope = "defense",
		definition = "PoB's SecondMinimalMaximumHitTaken output: the smallest maximum hit the character can survive across damage types.",
	},
	PhysicalMaximumHitTaken = {
		label = "Physical Max Hit", unit = "damage", kind = "pool", scope = "defense",
		definition = "PoB's PhysicalMaximumHitTaken output: largest physical hit survivable with current pools and defences.",
	},
	FireMaximumHitTaken = {
		label = "Fire Max Hit", unit = "damage", kind = "pool", scope = "defense",
		definition = "PoB's FireMaximumHitTaken output.",
	},
	ColdMaximumHitTaken = {
		label = "Cold Max Hit", unit = "damage", kind = "pool", scope = "defense",
		definition = "PoB's ColdMaximumHitTaken output.",
	},
	LightningMaximumHitTaken = {
		label = "Lightning Max Hit", unit = "damage", kind = "pool", scope = "defense",
		definition = "PoB's LightningMaximumHitTaken output.",
	},
	ChaosMaximumHitTaken = {
		label = "Chaos Max Hit", unit = "damage", kind = "pool", scope = "defense",
		definition = "PoB's ChaosMaximumHitTaken output.",
	},
	Armour = {
		label = "Armour", unit = "armour", kind = "other", scope = "defense",
		definition = "PoB's Armour output.",
	},
	Evasion = {
		label = "Evasion", unit = "evasion", kind = "other", scope = "defense",
		definition = "PoB's Evasion output.",
	},
	BlockChance = {
		label = "Block Chance", unit = "%", kind = "other", scope = "defense",
		definition = "PoB's BlockChance output.",
	},
	SpellBlockChance = {
		label = "Spell Block Chance", unit = "%", kind = "other", scope = "defense",
		definition = "PoB's SpellBlockChance output.",
	},
	SpellSuppressionChance = {
		label = "Spell Suppression Chance", unit = "%", kind = "other", scope = "defense",
		definition = "PoB's SpellSuppressionChance output.",
	},
	FireResist = {
		label = "Fire Resistance", unit = "%", kind = "resistance", scope = "defense",
		definition = "PoB's FireResist output after the resistance floor and cap. MissingFireResist and FireResistTotal are separate outputs.",
	},
	ColdResist = {
		label = "Cold Resistance", unit = "%", kind = "resistance", scope = "defense",
		definition = "PoB's ColdResist output after floor and cap.",
	},
	LightningResist = {
		label = "Lightning Resistance", unit = "%", kind = "resistance", scope = "defense",
		definition = "PoB's LightningResist output after floor and cap.",
	},
	ChaosResist = {
		label = "Chaos Resistance", unit = "%", kind = "resistance", scope = "defense",
		definition = "PoB's ChaosResist output after floor and cap.",
	},
	MissingFireResist = {
		label = "Missing Fire Resistance", unit = "%", kind = "resistance", scope = "defense",
		definition = "PoB's MissingFireResist output: percentage below the Fire resistance cap.",
	},
	MissingColdResist = {
		label = "Missing Cold Resistance", unit = "%", kind = "resistance", scope = "defense",
		definition = "PoB's MissingColdResist output: percentage below the Cold resistance cap.",
	},
	MissingLightningResist = {
		label = "Missing Lightning Resistance", unit = "%", kind = "resistance", scope = "defense",
		definition = "PoB's MissingLightningResist output: percentage below the Lightning resistance cap.",
	},
	MissingChaosResist = {
		label = "Missing Chaos Resistance", unit = "%", kind = "resistance", scope = "defense",
		definition = "PoB's MissingChaosResist output: percentage below the Chaos resistance cap.",
	},
	Str = {
		label = "Strength", unit = "", kind = "attribute", scope = "defense",
		definition = "PoB's Strength attribute output.",
	},
	Dex = {
		label = "Dexterity", unit = "", kind = "attribute", scope = "defense",
		definition = "PoB's Dexterity attribute output.",
	},
	Int = {
		label = "Intelligence", unit = "", kind = "attribute", scope = "defense",
		definition = "PoB's Intelligence attribute output.",
	},
	TotalAttr = {
		label = "Total Attributes", unit = "", kind = "attribute", scope = "defense",
		definition = "PoB's TotalAttr output: sum of Strength, Dexterity and Intelligence.",
	},

	-- Resources, costs and recovery
	LifeCost = {
		label = "Life Cost", unit = "life", kind = "cost", scope = "resources",
		definition = "PoB's LifeCost output for the main skill per use.",
	},
	ManaCost = {
		label = "Mana Cost", unit = "mana", kind = "cost", scope = "resources",
		definition = "PoB's ManaCost output for the main skill per use.",
	},
	SpiritCost = {
		label = "Spirit Cost", unit = "spirit", kind = "cost", scope = "resources",
		definition = "PoB's SpiritCost output when exposed.",
	},
	LifePerSecondCost = {
		label = "Life Cost per Second", unit = "life/second", kind = "cost", scope = "resources",
		definition = "PoB's LifePerSecondCost output.",
	},
	ManaPerSecondCost = {
		label = "Mana Cost per Second", unit = "mana/second", kind = "cost", scope = "resources",
		definition = "PoB's ManaPerSecondCost output.",
	},
	EnergyShieldPerSecondCost = {
		label = "Energy Shield Cost per Second", unit = "energy shield/second", kind = "cost", scope = "resources",
		definition = "PoB's Energy Shield per-second cost output when exposed.",
	},
	LifeRegen = {
		label = "Life Regeneration", unit = "life/second", kind = "rate", scope = "resources",
		definition = "PoB's LifeRegen output: Life recovered per second by regeneration.",
	},
	ManaRegen = {
		label = "Mana Regeneration", unit = "mana/second", kind = "rate", scope = "resources",
		definition = "PoB's ManaRegen output: Mana recovered per second by regeneration.",
	},
	EnergyShieldRegen = {
		label = "Energy Shield Regeneration", unit = "energy shield/second", kind = "rate", scope = "resources",
		definition = "PoB's EnergyShieldRegen output: Energy Shield recovered per second by regeneration.",
	},
	EnergyShieldRecharge = {
		label = "Energy Shield Recharge", unit = "energy shield/second", kind = "rate", scope = "resources",
		definition = "PoB's EnergyShieldRecharge output: Energy Shield recovered per second while recharging.",
	},
	LifeRecovery = {
		label = "Life Recovery", unit = "life", kind = "recovery", scope = "resources",
		definition = "PoB's LifeRecovery output when exposed.",
	},
	ManaRecovery = {
		label = "Mana Recovery", unit = "mana", kind = "recovery", scope = "resources",
		definition = "PoB's ManaRecovery output when exposed.",
	},
	EnergyShieldRecovery = {
		label = "Energy Shield Recovery", unit = "energy shield", kind = "recovery", scope = "resources",
		definition = "PoB's EnergyShieldRecovery output when exposed.",
	},
	LifeReserved = {
		label = "Life Reserved", unit = "life", kind = "other", scope = "resources",
		definition = "PoB's LifeReserved output.",
	},
	ManaReserved = {
		label = "Mana Reserved", unit = "mana", kind = "other", scope = "resources",
		definition = "PoB's ManaReserved output.",
	},
	SpiritReserved = {
		label = "Spirit Reserved", unit = "spirit", kind = "other", scope = "resources",
		definition = "PoB's SpiritReserved output.",
	},
	LifeLeechRateTotal = {
		label = "Life Leech Rate", unit = "life/second", kind = "rate", scope = "resources",
		definition = "PoB's LifeLeechRateTotal output: total Life leeched per second.",
	},
	ManaLeechRateTotal = {
		label = "Mana Leech Rate", unit = "mana/second", kind = "rate", scope = "resources",
		definition = "PoB's ManaLeechRateTotal output: total Mana leeched per second.",
	},
	EnergyShieldLeechRateTotal = {
		label = "Energy Shield Leech Rate", unit = "energy shield/second", kind = "rate", scope = "resources",
		definition = "PoB's EnergyShieldLeechRateTotal output: total Energy Shield leeched per second.",
	},
	RageRegen = {
		label = "Rage Regeneration", unit = "rage/second", kind = "rate", scope = "resources",
		definition = "PoB's RageRegen output when exposed.",
	},
	RageRecovery = {
		label = "Rage Recovery", unit = "rage", kind = "recovery", scope = "resources",
		definition = "PoB's RageRecovery output when exposed.",
	},

	-- Timing
	Time = {
		label = "Skill Use Time", unit = "seconds", kind = "time", scope = "offense",
		definition = "PoB's Time output: seconds per use of the main skill as calculated (before speed multipliers where PoB keeps them separate).",
	},
	HitTime = {
		label = "Hit Time", unit = "seconds", kind = "time", scope = "offense",
		definition = "PoB's HitTime output when exposed: time between hits.",
	},
	Cooldown = {
		label = "Cooldown", unit = "seconds", kind = "time", scope = "offense",
		definition = "PoB's Cooldown output when exposed for the main skill.",
	},
}

local function combinedDpsUsesAverage(build)
	local env = build and build.calcsTab and build.calcsTab.mainEnv
	local skill = env and env.player and env.player.mainSkill
	return skill and skill.skillData and skill.skillData.showAverage and true or false
end

local function findPowerStat(stat)
	if not data or not data.powerStatList then
		return nil
	end
	for _, entry in ipairs(data.powerStatList) do
		if entry.stat == stat then
			return entry
		end
	end
end

-- Full metric description for one metric id. Unknown ids are described as PoB output fields without guessing a unit.
local function metricInfo(stat, build)
	local spec = METRIC_SPECS[stat]
	if stat == "CombinedDPS" then
		if combinedDpsUsesAverage(build) then
			return {
				id = stat,
				label = "Combined Damage per Use (PoB CombinedDPS)",
				unit = "damage",
				kind = "total_damage",
				scope = "offense",
				definition = "In Average Damage mode PoB sets CombinedDPS from AverageDamage (plus added ailment/impale damage), not from TotalDPS. It is damage per use, so raising attack/cast speed can lower or leave this value unchanged. Use TotalDPS for the per-second hit rate product.",
			}
		end
		return {
			id = stat,
			label = "Combined DPS",
			unit = "damage/second",
			kind = "total_damage",
			scope = "offense",
			definition = "PoB's CombinedDPS: TotalDPS plus combined damage-over-time/impale/other effects per second. Distinct from FullDPS, which sums ticked skill groups.",
		}
	elseif stat == "CombinedAvg" then
		if combinedDpsUsesAverage(build) then
			return {
				id = stat,
				label = "Combined Average Damage (PoB CombinedAvg)",
				unit = "damage",
				kind = "average_hit",
				scope = "offense",
				definition = "PoB's CombinedAvg in Average Damage mode: AverageDamage plus added ailment damage, before culling/reservation multipliers.",
			}
		end
		return {
			id = stat,
			label = "Combined Average (PoB CombinedAvg)",
			unit = "damage/second",
			kind = "total_damage",
			scope = "offense",
			definition = "PoB's CombinedAvg output. In non-Average-Damage mode it starts from TotalDPS (before TotalDotDPS is added to CombinedDPS).",
		}
	elseif stat == "WithIgniteDPS" or stat == "WithBleedDPS" or stat == "WithPoisonDPS" then
		local ailment = stat:match("^With(%a+)DPS$")
		if combinedDpsUsesAverage(build) then
			return {
				id = stat,
				label = "Hit + " .. ailment .. " Damage per Use (PoB " .. stat .. ")",
				unit = "damage",
				kind = "total_damage",
				scope = "offense",
				definition = "In PoB's Average Damage mode " .. stat .. " is base AverageDamage plus " .. ailment:lower() .. " damage per use (with combined mode semantics where PoB sets it), not damage per second.",
			}
		end
		return {
			id = stat,
			label = spec.label,
			unit = spec.unit,
			kind = spec.kind,
			scope = spec.scope,
			definition = spec.definition,
		}
	elseif spec then
		return {
			id = stat, label = spec.label, unit = spec.unit, kind = spec.kind, scope = spec.scope, definition = spec.definition,
		}
	end
	local powerEntry = findPowerStat(stat)
	if powerEntry and powerEntry.label then
		return {
			id = stat, label = powerEntry.label, unit = "unknown", kind = "other", scope = "offense",
			definition = "PoB power stat '" .. tostring(stat) .. "'. This engine does not classify its unit or quantity kind.",
		}
	end
	return {
		id = stat, label = tostring(stat), unit = "unknown", kind = "other", scope = "other",
		definition = "Caller-selected PoB output field '" .. tostring(stat) .. "'; unit and quantity kind are not classified by this engine.",
	}
end

function Inspect.Metrics(build, request)
	local current = requireBuild()
	request = type(request) == "table" and request or { }
	local scope = request.scope or "all"
	if scope ~= "all" and scope ~= "offense" and scope ~= "defense" and scope ~= "resources" then
		error("metrics.list scope is 'all', 'offense', 'defense' or 'resources', not '" .. tostring(scope) .. "'", 0)
	end
	local output = current.calcsTab.mainOutput or { }
	local env = current.calcsTab.mainEnv or { }
	local skill = env.player and env.player.mainSkill
	local effect = skill and skill.activeEffect and skill.activeEffect.grantedEffect
	local group = current.skillsTab.socketGroupList[current.mainSocketGroup]
	local skillInfo = {
		name = effect and effect.name or (group and group.displayLabel) or "the main skill",
		id = effect and effect.id or nil,
		label = group and (group.displayLabel or group.label) or nil,
		group = current.mainSocketGroup,
		part = skill and skill.activeEffect and skill.activeEffect.srcInstance and skill.activeEffect.srcInstance.skillPart or nil,
	}
	local warnings = { }
	if request.skill ~= nil then
		local wanted = tostring(request.skill)
		local lower = wanted:lower()
		local matched = tostring(skillInfo.group) == wanted
			or tostring(skillInfo.name):lower() == lower
			or tostring(skillInfo.id or ""):lower() == lower
			or tostring(skillInfo.label or ""):lower():find(lower, 1, true) ~= nil
		skillInfo.requested = wanted
		skillInfo.matched = matched and true or false
		if not matched then
			table.insert(warnings, "metrics.list reports the build's main skill (" .. tostring(skillInfo.name) .. "); requested skill '" .. wanted .. "' is not selected as the main skill, so values are for the main skill.")
		end
	end

	local averageMode = combinedDpsUsesAverage(current)
	if averageMode and (scope == "all" or scope == "offense") then
		table.insert(warnings, "CombinedDPS is labelled as combined damage per use because this skill is in PoB's Average Damage mode; it is not damage per second.")
	end

	local metrics = { }
	for _, id in ipairs(METRIC_ORDER) do
		local info = metricInfo(id, current)
		if scope == "all" or info.scope == scope then
			local value
			if id == "MinionCombinedDPS" then
				value = output.Minion and output.Minion.CombinedDPS
			elseif id == "MinionAverageHit" then
				value = output.Minion and output.Minion.AverageHit
			elseif id == "MinionSpeed" then
				value = output.Minion and output.Minion.Speed
			else
				value = output[id]
			end
			local available = finiteNumber(value) and true or false
			table.insert(metrics, {
				id = id,
				label = info.label,
				unit = info.unit,
				kind = info.kind,
				scope = info.scope,
				definition = info.definition,
				available = available,
				value = available and value or nil,
			})
		end
	end
	local scenario = Combat.Scenario(current)
	scenario.applied = false
	scenario.averaged = false
	scenario.valueSource = "build.calcsTab.mainOutput (the build's current configured state)"
	scenario.note = scenario.active
		and "The shared combat profile/uptimes are active for ranking tools, but metrics.list reports the build's current configured state from mainOutput; values are not averaged over them."
		or "No shared combat profile/uptimes are active; metrics.list reports the build's current configured state from mainOutput; values are not averaged."
	return {
		skill = skillInfo,
		metrics = jsonArray(metrics),
		scenario = scenario,
		averaged = false,
		valueSource = scenario.valueSource,
		note = scenario.note,
		warnings = jsonArray(warnings),
	}
end

-- Reads any output field of the build's current state by name, including nested Minion.* and dotted paths.
function Inspect.Values(build, request)
	local current = requireBuild()
	request = type(request) == "table" and request or { }
	if type(request.metrics) ~= "table" then
		error("metrics.values needs 'metrics' as an array of metric ids", 0)
	end
	local output = mainOutputOf(current)
	local values = { }
	local missing = { }
	local infoMap = { }
	for _, id in ipairs(request.metrics) do
		if type(id) ~= "string" then
			error("metrics.values metric ids must be strings", 0)
		end
		infoMap[id] = metricInfo(id, current)
		local value = readOutputValue(output, id)
		if finiteNumber(value) then
			values[id] = value
		else
			missing[#missing + 1] = id
		end
	end
	return {
		values = values,
		missing = jsonArray(missing),
		metricInfo = infoMap,
	}
end

-- ----------------------------------------------------------------------------------------------------------------
-- Capabilities
-- ----------------------------------------------------------------------------------------------------------------

-- Every engine command, including the modules other agents own. Metadata is exposed by capabilities so
-- clients can discover the whole surface before calling individual commands.
local COMMAND_DEFS = {
	-- Core engine (Ext/Engine/Engine.lua)
	{ "ping", "Engine", true, "{}" },
	{ "load", "Engine", false, "{ xml? | file?, name? }" },
	{ "buildfile", "Engine", false, "{ json, name? }" },
	{ "summary", "Engine", true, "{}" },
	{ "save", "Engine", true, "{}" },
	{ "power.plan", "NodePower", true, "{ slices, stat? }" },
	{ "power.run", "NodePower", true, "{ ids, stat?, maxDepth?, cluster? }" },
	{ "power.stats", "NodePower", true, "{}" },
	{ "tree", "Tree", true, "{}" },
	{ "tree.state", "Tree", true, "{}" },
	{ "tree.spec", "TreeSpecs", false, "{ index }" },
	{ "tree.alloc", "Tree", false, "{ id, attribute? }" },
	{ "tree.dealloc", "Tree", false, "{ id }" },
	{ "tree.preview", "Tree", true, "{ id }" },
	{ "tree.undo", "Tree", false, "{}" },
	{ "tree.redo", "Tree", false, "{}" },
	{ "sheet", "Sheet", true, "{}" },
	{ "sheet.state", "Sheet", true, "{}" },
	{ "skills.main", "Sheet", false, "{ index }" },
	{ "skills.part", "Sheet", false, "{ part }" },
	{ "config.set", "Sheet", false, "{ var, value? }" },
	{ "undo", "Journal", false, "{}" },
	{ "redo", "Journal", false, "{}" },
	{ "journal.state", "Journal", true, "{}" },
	{ "journal.snapshot", "Journal", false, "{}" },
	{ "journal.restore", "Journal", false, "{}" },
	{ "journal.discard", "Journal", false, "{}" },
	{ "build.new", "BuildInfo", false, "{}" },
	{ "build.classes", "BuildInfo", true, "{}" },
	{ "build.class", "BuildInfo", false, "{ name, tree? }" },
	{ "build.ascendancy", "BuildInfo", false, "{ name }" },
	{ "build.level", "BuildInfo", false, "{ level? , auto? }" },
	{ "gems.catalog", "Gems", true, "{}" },
	{ "gems.candidates", "Gems", true, "{ group, slot, kind?, stat?, level?, measure? }" },
	{ "gems.run", "Gems", true, "{ group, slot, kind, ids, stat?, level?, measure? }" },
	{ "gems.tooltip", "Gems", true, "{ gemId, level? }" },
	{ "gems.compare", "Gems", true, "{ group, slot, gemId }" },
	{ "skills.setGem", "Gems", false, "{ group, slot, gemId, level? }" },
	{ "skills.gem", "Gems", false, "{ group, slot, level?, quality?, enabled? }" },
	{ "skills.removeGem", "Gems", false, "{ group, slot }" },
	{ "skills.group", "Groups", false, "{ group, label?, set1?, set2?, enabled?, fullDPS? }" },
	{ "skills.newGroup", "Groups", false, "{}" },
	{ "skills.deleteGroup", "Groups", false, "{ group }" },
	{ "skills.deleteAll", "Groups", false, "{}" },
	{ "skills.options", "Groups", false, "{ sortByDPS?, sortStat?, defaultLevel?, defaultQuality?, showSupports?, showLegacy? }" },
	{ "items.list", "Items", true, "{ loadout? }" },
	{ "items.catalog", "Items", true, "{ db }" },
	{ "items.db", "Items", true, "{ db, slot?, type?, league?, requirement?, obtainable?, searchMode?, search? }" },
	{ "items.power", "Items", true, "{ db, names, stat }" },
	{ "items.tooltip", "Items", true, "{ id? | db?, name? | raw?, slot? }" },
	{ "items.add", "Items", false, "{ db?, name? | raw? }" },
	{ "items.equip", "Items", false, "{ id? | db?, name? | raw?, slot?, second? }" },
	{ "items.activate", "Slots", false, "{ slot, on }" },
	{ "items.weaponSet", "Slots", false, "{ set }" },
	{ "items.delete", "Items", false, "{ id? | unused? | all? }" },
	{ "items.sort", "Items", false, "{}" },
	{ "items.shared", "Items", true, "{ file }" },
	{ "items.share", "Items", false, "{ file, id? | db?, name? | raw? }" },
	{ "items.unshare", "Items", false, "{ file, index, raw? }" },
	{ "items.bench", "Items", true, "{ raw?, id?, open?, ui?, act? | popup? | tip? }" },
	{ "items.keep", "Items", false, "{ raw, id?, slot? }" },
	{ "gc", "Engine", true, "{}" },
	{ "mem", "Engine", true, "{}" },
	{ "gameart.tables", "GameArt", true, "{}" },
	{ "gameart.map", "GameArt", true, "{ dir }" },
	{ "links.match", "Links", true, "{ links }" },
	{ "screen.frame", "Screen", true, "{ width?, height?, x?, y?, keys?, events?, time?, paste? }" },
	{ "uptime.set", "Uptime", false, "{ uptimes }" },
	{ "uptime.plan", "Uptime", true, "{}" },
	{ "uptime.run", "Uptime", true, "{ states }" },
	{ "uptime.combine", "Uptime", true, "{ outputs }" },
	{ "combat.get", "Combat", true, "{}" },
	{ "combat.set", "Combat", false, "{ profile }" },
	{ "parts.export", "Parts", true, "{}" },
	{ "parts.apply", "Parts", false, "{ data? | parts?, which? }" },
	{ "setups.list", "Setups", true, "{}" },
	{ "setups.save", "Setups", false, "{ name, from? }" },
	{ "setups.apply", "Setups", false, "{ name }" },
	{ "setups.delete", "Setups", false, "{ name }" },
	{ "planner.checks", "Checks", true, "{}" },
	{ "planner.upgrades", "Planner", true, "{ stat?, budget?, constraints?, constraintAggregation?, prices?, maxPoints?, candidates?, includeNodes?, includeItems?, includeGems?, items?, slot?, limit?, nodeLimit?, candidatesOnly? }" },
	{ "planner.transition", "Planner", true, "{ target }" },
	{ "trade.build", "Trade", true, "{ slot? | item? | raw? | text? | criteria?, league?, status?, similar?, maxPrice?, currency?, exact?, filterEdits?, filters?, includeDefences? }" },
	{ "trade.simulate", "Trade", true, "{ slot?, listings? | rows?, stat?, constraints?, budget? }" },
	{ "craft.help", "Craft", true, "{ slot? | id? | raw? | item? | text?, stat?, maxOutcomes?, maxCandidates? }" },
	{ "character.info", "Character", true, "{}" },
	{ "character.apply", "Character", false, "{ character, preserve?, meta? }" },

	-- Inspection (Ext/Engine/Inspect.lua)
	{ "capabilities", "Inspect", true, "{ includeSchemas? }" },
	{ "schema.get", "Inspect", true, "{ name? | names? | all?, includeResponse? }" },
	{ "build.inspect", "Inspect", true, "{ sections?, detail? }" },
	{ "data.search", "Inspect", true, "{ query, categories?, role?, unparsed?, limit? }" },
	{ "metrics.list", "Inspect", true, "{ skill?, scope? }" },
	{ "metrics.values", "Inspect", true, "{ metrics }" },
	{ "stat.explain", "Inspect", true, "{ stat, source?, detail? }" },
	{ "checks.inspect", "Inspect", true, "{}" },
	{ "rank.candidates", "Inspect", true, "{ kind, candidates?, metric?, sort?, limit?, constraints?, constraintAggregation?, prices?, budget?, maxPoints?, maxDepth?, cluster?, group?, slot?, gemKind?, level?, measure?, stat? }" },

	-- Crafting (Crafting.lua / Craft.lua)
	{ "item.inspect", "Crafting", true, "{ slot? | id? | raw? | item? | text? }" },
	{ "craft.actions", "Crafting", true, "{ slot? | id? | raw? | item? | text? }" },
	{ "craft.simulate", "Crafting", true, "{ item, action, options?, maxOutcomes? }" },
	{ "craft.plan", "Crafting", true, "{ item, plan, target?, budget?, prices?, stat?, runs?, maxAttempts?, options?, slot? }" },
	{ "craft.quote", "Crafting", true, "{ item | base, route? | steps?, prices?, basePrice?, attempts? | retries?, buy? | buyPrice?, outcomes?, stat?, currency? }" },
	{ "craft.transitions", "Crafting", true, "{ slot? | id? | raw? | item? | text?, maxStates?, maxDepth?, maxOutcomes?, maxTransitions?, maxRuneChoices? }" },
	{ "craft.routes", "Crafting", true, "{ item, target?, maxSteps?, budget?, prices?, maxRoutes?, maxStates?, maxOutcomes?, maxTransitions?, maxRuneChoices?, slot?, stat? }" },
	{ "item.observe", "Crafting", true, "{ previous? | previousRaw? | previousText? | slot?, raw? | text? | listing?, predictedChanges? }" },

	-- Trade / market (Trade.lua / Market.lua)
	{ "trade.listings", "Trade", true, "{ listings, league?, queryId?, realm? }" },
	{ "resources.owned", "Market", true, "{ items?, stash?, inventory?, currency?, sharedItems?, sharedFile? }" },

	-- Analysis (Analysis.lua)
	{ "analysis.sensitivity", "Analysis", true, "{ property? | operation?, var?, mod?, rawTemplate?, baseRaw?, baseItem?, group?, slot?, values, stat?, settings? }" },
	{ "analysis.breakpoints", "Analysis", true, "{ property? | operation?, var?, mod?, rawTemplate?, baseRaw?, baseItem?, group?, slot?, values, stat?, settings?, minDelta?, tolerance?, minChange? }" },
	{ "analysis.search", "Analysis", true, "{ candidates?, locked?, pointLimit?, budget?, currency?, currencyRates?, prices?, objectives? | stat?, constraints?, requireConstraints?, limit?, settings?, maxEvaluations?, maxExamined?, maxOperations? }" },
	{ "analysis.replay", "Analysis", true, "{ operations? | replay? | package?, objectives? | metric? | stat?, budget?, currency?, currencyRates?, constraints? }" },
	{ "analysis.encounter", "Analysis", true, "{ duration, actions, enemy?, enemyRarity?, enemyStunDuration?, monsterPower?, resources?, initialGlory?, maxGlory?, assumptions?, incomingHits?, settings?, step?, executionStep?, maxSegments? }" },
	{ "analysis.uncertainty", "Analysis", true, "{ candidates? | operations?, inputs, metric? | stat?, samples?, seed?, settings?, threshold? }" },

	-- Knowledge (Knowledge.lua)
	{ "knowledge.mechanic_support", "Knowledge", true, "{ mechanic? | text? }" },
	{ "knowledge.patch_impact", "Knowledge", true, "{ baseline?, changes?, snapshot?, stat?, metrics? }" },
	{ "knowledge.compare_versions", "Knowledge", true, "{ snapshot?, revisions? | engines?, stat?, metrics? }" },
}

-- ----------------------------------------------------------------------------------------------------------------
-- Machine-readable request contracts
-- ----------------------------------------------------------------------------------------------------------------

local function schemaExtend(schema, desc, extra)
	if desc then
		schema.description = desc
	end
	if extra then
		for key, value in pairs(extra) do
			schema[key] = value
		end
	end
	return schema
end

local function sStr(desc, extra)
	return schemaExtend({ type = "string" }, desc, extra)
end

local function sNum(desc, extra)
	return schemaExtend({ type = "number" }, desc, extra)
end

local function sInt(desc, extra)
	return schemaExtend({ type = "integer" }, desc, extra)
end

local function sBool(desc, extra)
	return schemaExtend({ type = "boolean" }, desc, extra)
end

local function sArr(items, desc, extra)
	return schemaExtend({ type = "array", items = items or { } }, desc, extra)
end

local function sObj(properties, desc, extra)
	return schemaExtend({
		type = "object",
		properties = properties or { },
		required = jsonArray({ }),
		additionalProperties = false,
	}, desc, extra)
end

local function sEnum(values, desc)
	return schemaExtend({ type = "string", enum = jsonArray(values) }, desc)
end

local function sStrMap(desc)
	return schemaExtend({ type = "object", additionalProperties = sStr() }, desc)
end

local function spec(args, required, examples, unsupported, extra)
	local out = {
		args = args or { },
		required = required or { },
		examples = examples,
		unsupported = unsupported or { },
	}
	if extra then
		for key, value in pairs(extra) do out[key] = value end
	end
	return out
end

local function unsupported(combination, reason)
	return { combination = combination, reason = reason }
end

local S_STRING_MAP = { type = "object", additionalProperties = sStr("Configuration value.") }
local S_NUMBER_MAP = { type = "object", additionalProperties = sNum() }

local Spec = { }

Spec.S_WORK = sObj({
	cancelFile = sStr("Path to a host-owned cancellation file. 'timeout' marks timeout, otherwise the file means cancelled."),
}, "Optional cooperative cancellation metadata accepted on every Engine.Handle request; unknown fields are tolerated.", { additionalProperties = true })

Spec.S_NULLABLE_BOOL = { anyOf = jsonArray({ sBool(), { type = "null" } }) }
Spec.S_BOOL_OR_NIL = Spec.S_NULLABLE_BOOL
Spec.S_NULLABLE_NUMBER = { anyOf = jsonArray({ sNum(), { type = "null" } }) }
Spec.S_NULLABLE_STRING = { anyOf = jsonArray({ sStr(), { type = "null" } }) }
Spec.S_ANY = { description = "Arbitrary JSON value accepted through the handler." }
Spec.S_GENERIC_OBJECT = { type = "object", additionalProperties = true }

local S_PRICE_VALUE = {
	anyOf = jsonArray({
		sNum("Amount in the plan's currency (unitless legacy scalar).", { minimum = 0 }),
		sStr("Numeric amount as a string; parsed like a number.", { pattern = "^%s*%d+%.?%d*%s*$" }),
		sObj({
			amount = sNum("Amount; alias value.", { minimum = 0 }),
			price = sNum("Alias of amount.", { minimum = 0 }),
			value = sNum("Alias of amount.", { minimum = 0 }),
			currency = sStr("Currency name. Mixed currencies must not be treated as one numeric unit."),
			currencyName = sStr("Alias of currency."),
			option = sStr("Planner currency alias for currency."),
			known = sBool("False marks the price explicitly unknown."),
			reason = sStr("Why the price is unknown."),
		}, "Typed amount with currency provenance, or an unknown-price marker."),
	}),
}

local S_RATE_VALUE = {
	anyOf = jsonArray({
		sNum("Numeric conversion rate.", { exclusiveMinimum = 0 }),
		sStr("Numeric conversion rate as a string.", { pattern = "^%s*%d+%.?%d*%s*$" }),
		sObj({
			from = sStr("Source currency."),
			fromCurrency = sStr("Alias of from."),
			to = sStr("Target currency."),
			toCurrency = sStr("Alias of to."),
			currency = sStr("Target currency alias."),
			currencyName = sStr("Alias of currency."),
			pair = sStr("Currency pair 'from:to' or 'from/to'."),
			rate = sNum("Multiplier from -> to.", { exclusiveMinimum = 0 }),
			value = sNum("Alias of rate.", { exclusiveMinimum = 0 }),
			amount = sNum("Alias of rate.", { exclusiveMinimum = 0 }),
			known = sBool("False marks the rate explicitly unknown."),
			source = sStr("Observed rate source/provenance."),
			observedAt = { anyOf = jsonArray({ sNum("Numeric observation timestamp."), sStr("Observed timestamp text.") }) },
			observedAtText = sStr("Original timestamp text when observedAt was non-numeric."),
			timestamp = { anyOf = jsonArray({ sNum(), sStr() }) },
			updatedAt = { anyOf = jsonArray({ sNum(), sStr() }) },
			updated_at = { anyOf = jsonArray({ sNum(), sStr() }) },
			time = { anyOf = jsonArray({ sNum(), sStr() }) },
			depth = sNum("Conversion path depth.", { minimum = 0 }),
			league = sStr("League the rate was observed in."),
		}, "Observed conversion rate record with source/time provenance.", { additionalProperties = true }),
	}),
}

Spec.S_RATE_SOURCE = sObj({
	base = sStr("Base/target currency alias."),
	baseCurrency = sStr("Base currency."),
	targetCurrency = sStr("Target currency."),
	currency = sStr("Default target currency alias."),
	source = sStr("Rate source/provenance label."),
	observedAt = { anyOf = jsonArray({ sNum(), sStr() }) },
	timestamp = { anyOf = jsonArray({ sNum(), sStr() }) },
	updatedAt = { anyOf = jsonArray({ sNum(), sStr() }) },
	depth = sNum("Default conversion path depth.", { minimum = 0 }),
	league = sStr("League for the rate source."),
	rates = { type = "object", additionalProperties = true, description = "Nested rate collection." },
	currencyRates = { type = "object", additionalProperties = true, description = "Nested rate collection." },
	conversions = { type = "object", additionalProperties = true, description = "Nested rate collection." },
	conversionRates = { type = "object", additionalProperties = true, description = "Nested rate collection." },
	observedRates = { type = "object", additionalProperties = true, description = "Nested rate collection." },
}, "Rate source wrapper with metadata and nested rate entries.", { additionalProperties = S_RATE_VALUE })

local S_RATES = {
	description = "Observed currency conversion rates with provenance: list of rate records/numbers, a source wrapper with metadata, or an object map of currency pairs/'from:to' keys to rates/records.",
	anyOf = jsonArray({
		sArr(S_RATE_VALUE, "Rate records."),
		Spec.S_RATE_SOURCE,
		{ type = "object", additionalProperties = S_RATE_VALUE },
	}),
}

local S_PRICES = {
	type = "object",
	properties = {
		currency = sStr("Default currency for scalar prices."),
		defaultCurrency = sStr("Default currency alias."),
		priceCurrency = sStr("Price currency alias."),
		budgetCurrency = sStr("Budget currency alias."),
		baseCurrency = sStr("Base currency for conversion records."),
		targetCurrency = sStr("Target currency to resolve totals into."),
		source = sStr("Default conversion rate source."),
		observedAt = { anyOf = jsonArray({ sNum(), sStr() }) },
		timestamp = { anyOf = jsonArray({ sNum(), sStr() }) },
		updatedAt = { anyOf = jsonArray({ sNum(), sStr() }) },
		depth = sNum("Default conversion path depth.", { minimum = 0 }),
		league = sStr("League for the prices/rates."),
		rates = S_RATES,
		currencyRates = S_RATES,
		conversions = S_RATES,
		conversionRates = S_RATES,
		observedRates = S_RATES,
	},
	additionalProperties = S_PRICE_VALUE,
	description = "Map of candidate id, item id ('id:12'), item name, gem id or material name to a price. Scalar prices are legacy currency-less values; use { amount, currency, known? } for typed/mixed currencies and unknown prices. Currency/conversion metadata keys (including observed-rate source/time/depth) are also accepted.",
}

local S_BUDGET = {
	anyOf = jsonArray({
		sNum("Nonnegative finite budget.", { minimum = 0 }),
		sObj({
			amount = sNum("Budget amount.", { minimum = 0 }),
			value = sNum("Alias of amount.", { minimum = 0 }),
			currency = sStr("Currency name."),
			currencyName = sStr("Alias of currency."),
		}, "Typed budget with currency.", {
			anyOf = jsonArray({
				{ required = jsonArray({ "amount" }) },
				{ required = jsonArray({ "value" }) },
			}),
		}),
	}),
}

local S_ITEM_REF = sObj({
	raw = sStr("Full item text."),
	text = sStr("Alias of raw item text."),
	id = sStr("Build item id or numeric id."),
	db = sEnum({ "unique", "rare" }, "Item database/template kind."),
	name = sStr("Item name in db."),
}, "An item reference: raw/text item text, build item id, or db + name.", {
	anyOf = jsonArray({
		{ required = jsonArray({ "raw" }) },
		{ required = jsonArray({ "text" }) },
		{ required = jsonArray({ "id" }) },
		{ required = jsonArray({ "db", "name" }) },
	}),
})

local S_ITEM_SELECTOR = sObj({
	raw = sStr("Item text."),
	text = sStr("Alias of raw item text."),
	id = sNum("Build item id."),
	slot = sStr("Equipped item slot name, for example 'Ring 1'."),
	item = {
		anyOf = jsonArray({
			sStr("Raw item text."),
			S_ITEM_REF,
		}),
	},
}, "Select an item by raw/text, build id, item reference, or equipped slot.")

Spec.S_STARTING_STATE = sEnum({ "fresh", "fresh_base", "owned", "current", "item", "as_is" }, "Reachability starting state: fresh/fresh_base from a clean base, or owned/current/item/as_is for the item itself.")
Spec.S_INITIAL_STATE = {
	anyOf = jsonArray({
		Spec.S_STARTING_STATE,
		sStr("Raw item text used as the starting state."),
		sObj({
			raw = sStr("Item text of the starting state."),
			text = sStr("Alias of raw."),
			item = { anyOf = jsonArray({ sStr(), sObj({ raw = sStr(), text = sStr(), id = { anyOf = jsonArray({ sInt(), sStr() }) }, db = sEnum({ "unique", "rare" }, "Item database."), name = sStr() }, "Item reference.") }) },
			slot = sStr("Equipped slot."),
		}, "Item state used as the starting state."),
	}),
}
local S_CONSTRAINTS = sObj({
	keepResistances = sBool("Do not lose any resistance."),
	cappedResistances = sBool("Keep all checked resistances at cap."),
	keepBlock = sBool("Do not lose block or spell block."),
	keepLife = sBool("Do not lose maximum Life."),
	keepEHP = sBool("Do not lose effective hit pool."),
	minLife = sNum("Minimum maximum Life.", { minimum = 0 }),
	minBlock = sNum("Minimum block chance percentage.", { minimum = 0 }),
	minMana = sNum("Minimum maximum Mana.", { minimum = 0 }),
	minManaUnreserved = sNum("Minimum unreserved Mana.", { minimum = 0 }),
	minEnergyShield = sNum("Minimum Energy Shield.", { minimum = 0 }),
	minTotalEHP = sNum("Minimum effective hit pool.", { minimum = 0 }),
	minFireResist = sNum("Minimum Fire Resistance percentage."),
	minColdResist = sNum("Minimum Cold Resistance percentage."),
	minLightningResist = sNum("Minimum Lightning Resistance percentage."),
	minChaosResist = sNum("Minimum Chaos Resistance percentage."),
	minStr = sNum("Minimum Strength.", { minimum = 0 }),
	minDex = sNum("Minimum Dexterity.", { minimum = 0 }),
	minInt = sNum("Minimum Intelligence.", { minimum = 0 }),
	keepAttributes = sBool("Do not lose Strength, Dexterity or Intelligence."),
	simplePlaystyle = sBool("Reject text needing triggers or temporary conditions."),
	satisfyRequirements = sBool("Requirement checks for repaired/replacement packages."),
	keepRequirements = sBool("Keep current attribute/gem requirements."),
	aggregation = sEnum({ "all", "average", "any" }, "Per-state constraint aggregation when combat/uptimes are active."),
}, "Ranking constraints. Supported keys are listed (including dynamic min<Stat> names); unknown keys are ignored by handlers.", { additionalProperties = true })

local S_UPTIME = sObj({
	var = sStr("Configuration option name."),
	percent = sNum("Uptime percentage for a checkbox option (0..100).", { minimum = 0, maximum = 100 }),
	spread = sArr(sObj({
		value = sNum("Value held."),
		percent = sNum("Share of time (0..100).", { minimum = 0, maximum = 100 }),
	}, "One value and its percentage of time."), "Spread for numeric options; percents should total 100."),
}, "Uptime entry: { var, percent } for a checkbox or { var, spread } for a numeric option.", {
	required = jsonArray({ "var" }),
	oneOf = jsonArray({
		{ required = jsonArray({ "percent" }), ["not"] = { required = jsonArray({ "spread" }) } },
		{ required = jsonArray({ "spread" }), ["not"] = { required = jsonArray({ "percent" }) } },
	}),
})

local S_SETTINGS = sObj({
	config = { type = "object", additionalProperties = { anyOf = jsonArray({ sStr(), sNum(), sBool() }) }, description = "Configuration option overrides (or put option names flat in settings)." },
	combat = sObj({ preset = sStr("Combat preset id, or 'current'."), overrides = sStrMap() }, "Combat profile applied temporarily."),
	uptimes = sArr(S_UPTIME, "Temporary uptimes."),
	operations = sStr("Unsupported inside settings; supply operations on the command itself."),
}, "Optional settings overrides. Flat Configuration option maps are also accepted; structured keys are config, combat, uptimes.", { additionalProperties = { anyOf = jsonArray({ sStr(), sNum(), sBool(), { type = "object", additionalProperties = true } }) } })

local S_SOURCE_FILTER = sObj({
	slot = sStr("Item slot name."),
	item = sStr("Item name or id substring."),
	gem = sStr("Gem name or id."),
	passive = sStr("Passive node id or name."),
	group = sNum("Skill group index."),
}, "Filter contributing modifiers by source for stat.explain.")

local S_NODE_ID = {
	anyOf = jsonArray({
		sInt("Passive node id."),
		sStr("Numeric passive node id."),
	}),
}

local S_PLANNER_CANDIDATE = sObj({
	kind = sEnum({ "node", "item", "gem" }, "Candidate kind. Planner ranks node and item candidates; gem candidates are handled by includeGems or rank.candidates."),
	id = {
		anyOf = jsonArray({ sInt("Node id or build item id."), sStr("Node or item id.") }),
	},
	raw = sStr("Item text."),
	text = sStr("Alias of raw item text."),
	db = sEnum({ "unique", "rare" }, "Item database."),
	name = sStr("Item name."),
	item = S_ITEM_REF,
	slot = sStr("Target slot."),
	cost = S_PRICE_VALUE,
}, "Planner candidate: { kind = 'node', id } or { kind = 'item', item = ref, slot?, cost? }.", {
	anyOf = jsonArray({
		{ required = jsonArray({ "kind", "id" }) },
		{ required = jsonArray({ "kind", "item" }) },
		{ required = jsonArray({ "kind", "raw" }) },
		{ required = jsonArray({ "kind", "db", "name" }) },
	}),
})

local S_RANK_CANDIDATE = {
	description = "Candidate shapes depend on kind: item candidates are raw text or { raw | db+name | id | item, slot?, cost? }; node candidates are node ids or { id|node|nodeId, cost? }; gem candidates are gem ids or { id|gemId }.",
	anyOf = jsonArray({
		sStr("Raw item text or gem id, depending on kind."),
		sNum("Passive node id."),
		sObj({
			raw = sStr("Item text."),
			text = sStr("Alias of raw item text."),
			id = { anyOf = jsonArray({ sInt(), sStr() }) },
			db = sEnum({ "unique", "rare" }, "Item database."),
			name = sStr("Item or gem name."),
			gemId = sStr("Gem id."),
			item = S_ITEM_REF,
			slot = sStr("Target slot."),
			cost = sNum("Nonnegative cost.", { minimum = 0 }),
			node = sInt("Passive node id."),
			nodeId = sInt("Passive node id."),
		}, "Object candidate; fields are interpreted according to rank.candidates kind."),
	}),
}

local S_CRAFT_TARGET = sObj({
	any = sArr({ ["$ref"] = "#/$defs/craftTarget" }, "Any nested target must match."),
	all = sArr({ ["$ref"] = "#/$defs/craftTarget" }, "All nested targets must match."),
	affixes = sArr({ ["$ref"] = "#/$defs/craftTarget" }, "Alias of all over affix targets."),
	mods = sArr({ ["$ref"] = "#/$defs/craftTarget" }, "Alias of all over modifier targets."),
	modId = sStr("Exact affix/modifier id."),
	affix = sStr("Affix name."),
	group = sStr("Affix group."),
	side = sEnum({ "Prefix", "Suffix" }, "Required affix side."),
	tier = sInt("Affix tier.", { minimum = 1 }),
	level = sInt("Exact affix level.", { minimum = 0 }),
	minRoll = sNum("Minimum matching roll value.", { minimum = 0 }),
	rune = sStr("Required rune name."),
	runes = sArr(sStr(), "Required rune names."),
	quality = sNum("Minimum item quality percentage.", { minimum = 0 }),
	minQuality = sNum("Alias of quality.", { minimum = 0 }),
	flags = { type = "object", additionalProperties = sBool(), description = "Required item flags (for example corrupted, mirrored, fractured)." },
	occupied = sObj({ prefixes = sInt("Minimum occupied prefixes.", { minimum = 0 }), suffixes = sInt("Minimum occupied suffixes.", { minimum = 0 }) }, "Minimum occupied affix slots."),
	itemLevel = sInt("Minimum item level.", { minimum = 0 }),
	stat = sStr("Calculated stat to compare."),
	minValue = sNum("Minimum calculated stat value."),
	min = sNum("Alias of minValue."),
	value = sNum("Alias of minValue."),
	item = S_ITEM_REF,
	["not"] = { ["$ref"] = "#/$defs/craftTarget" },
}, "Crafting target matcher. Target fields are ANDed; use any/all/affixes/mods for nested matchers and stat for calculated thresholds.")
local CRAFT_TARGET = S_CRAFT_TARGET

local S_CRAFT_ACTION = {
	description = "Crafting action id or object. Modeled/verified ids: quality/set_quality/quality_currency, rune/socket_rune, add_affix/add_random_affix, essence/apply_essence (hypothetical mapping from data/Essence.lua), anoint (verified deterministic TreeData/1_0 recipe + LiquidEmotions mapping; pass node/notable and optional enchantSlot). Currency ids (transmute, alter, augment, regal, exalt, chaos, annul) and special ids (desecrate, fracture, sanctify, corrupt, runeforge, emotion) are reported as unsupported with missing evidence.",
	anyOf = jsonArray({
		sStr("Action id or name.", {
			enum = jsonArray({
				"quality", "set_quality", "quality_currency",
				"rune", "socket_rune",
				"add_affix", "add_random_affix",
				"essence", "apply_essence",
				"anoint",
				"transmute", "alter", "augment", "regal", "exalt", "chaos", "annul",
				"desecrate", "fracture", "sanctify", "corrupt", "runeforge", "emotion",
			}),
		}),
		sObj({
			id = sStr("Action id."),
			action = sStr("Alias of id."),
			kind = sStr("Alias of id."),
			name = sStr("Action name."),
			side = sEnum({ "Prefix", "Suffix" }, "Affix side for add_affix."),
			rune = sStr("Rune name for rune action."),
			runeName = sStr("Alias of rune."),
			socket = sInt("Rune socket index.", { minimum = 1 }),
			socketIndex = sInt("Alias of socket.", { minimum = 1 }),
			essence = sStr("Essence name or metadata id for essence action."),
			essenceName = sStr("Alias of essence."),
			node = sStr("Notable node name/id for anoint action."),
			nodeId = sStr("Notable node id for anoint action."),
			notable = sStr("Alias of node/notable for anoint action."),
			notableId = sStr("Alias of nodeId."),
			notableName = sStr("Alias of node name."),
			allocates = sStr("Alias for the notable anoint target."),
			enchantSlot = sInt("Anoint enchant slot index (default 1).", { minimum = 1 }),
			anointSlot = sInt("Alias of enchantSlot.", { minimum = 1 }),
			quality = sNum("Current or requested quality.", { minimum = 0 }),
			targetQuality = sNum("Target quality for quality action.", { minimum = 0 }),
			rolls = { anyOf = jsonArray({ sStr("'mid'/'min'/'max' or a numeric roll."), sNum(), { type = "object", additionalProperties = sNum() } }), description = "Roll selection for modeled affixes." },
			samples = sInt("Sampling count for randomized outcomes.", { minimum = 1 }),
			seed = sInt("Deterministic sampling seed."),
			maxOutcomes = sInt("Outcome cap.", { minimum = 1 }),
			cost = S_PRICE_VALUE,
			currency = sStr("Currency for explicit action cost."),
			material = { anyOf = jsonArray({ sStr("Material name."), sObj({ name = sStr(), quantity = sNum("Quantity.", { minimum = 0 }), quantityKnown = sBool() }, "Material record.") }) },
			options = { type = "object", description = "Action options object; known keys mirror the fields above." },
		}, "Action object; id/action/kind/name names the operation."),
	}),
}


local S_CRAFT_PLAN_STEP = sObj({
	id = sStr("Action id."),
	action = { anyOf = jsonArray({ sStr("Alias of id or nested action spec."), S_CRAFT_ACTION }) },
	kind = sStr("Alias of id."),
	name = sStr("Action name."),
	side = sEnum({ "Prefix", "Suffix" }, "Affix side."),
	rune = sStr("Rune name."),
	runeName = sStr("Alias of rune."),
	socket = sInt("Socket index.", { minimum = 1 }),
	socketIndex = sInt("Alias of socket.", { minimum = 1 }),
	essence = sStr("Essence name or metadata id."),
	essenceName = sStr("Alias of essence."),
	node = sStr("Notable node name/id for anoint."),
	nodeId = sStr("Notable node id for anoint."),
	notable = sStr("Alias of node/notable for anoint."),
	notableId = sStr("Alias of nodeId."),
	notableName = sStr("Alias of node name."),
	allocates = sStr("Alias for the notable anoint target."),
	enchantSlot = sInt("Anoint enchant slot index.", { minimum = 1 }),
	anointSlot = sInt("Alias of enchantSlot.", { minimum = 1 }),
	quality = sNum("Quality.", { minimum = 0 }),
	targetQuality = sNum("Target quality.", { minimum = 0 }),
	material = { anyOf = jsonArray({ sBool("Whether this step consumes a material cost."), sStr("Material name."), sObj({ name = sStr(), quantity = sNum("Quantity.", { minimum = 0 }), quantityKnown = sBool() }, "Material record.") }) },
	cost = S_PRICE_VALUE,
	options = { type = "object", description = "Inline step options." },
	prices = S_PRICES,
	rolls = { anyOf = jsonArray({ sStr(), sNum(), { type = "object", additionalProperties = sNum() } }), description = "Roll selection." },
	samples = sInt("Sampling count.", { minimum = 1 }),
	seed = sInt("Sampling seed."),
	maxOutcomes = sInt("Outcome cap.", { minimum = 1 }),
	salvage = S_PRICE_VALUE,
	resale = S_PRICE_VALUE,
	salvagePrice = S_PRICE_VALUE,
	resalePrice = S_PRICE_VALUE,
	baseCost = S_PRICE_VALUE,
	resetCost = S_PRICE_VALUE,
	basePrice = S_PRICE_VALUE,
	resetPrice = S_PRICE_VALUE,
	baseItemCost = S_PRICE_VALUE,
	resetItemCost = S_PRICE_VALUE,
	baseCostCurrency = sStr("Currency for baseCost."),
	resetCostCurrency = sStr("Currency for resetCost."),
	costCurrency = sStr("Currency for step cost."),
	budgetCurrency = sStr("Currency for budget."),
	currency = sStr("Shared currency label."),
	defaultCurrency = sStr("Default currency."),
	priceCurrency = sStr("Price currency."),
	baseCurrency = sStr("Base currency for conversions."),
	targetCurrency = sStr("Target currency for cost resolution."),
	source = sStr("Rate/price source label."),
	rates = S_RATES,
	currencyRates = S_RATES,
	conversions = S_RATES,
	conversionRates = S_RATES,
	observedRates = S_RATES,
	attempt = sInt("Attempt index/count.", { minimum = 1 }),
	retry = { anyOf = jsonArray({ sBool(), sInt("Retry count.", { minimum = 1 }) }) },
	retries = { anyOf = jsonArray({ sBool(), sInt("Retry count.", { minimum = 1 }) }) },
	retryOnFailure = sBool("Retry when the action fails."),
	maxSpendStates = sInt("Spend-state cap for repeated attempts.", { minimum = 1 }),
}, "One linear plan step. Supports action fields, typed costs/currencies/observed rates, retries/repeats and resale/salvage estimates; plans are supplied linear action sequences without conditional branching.")

local S_CRAFT_PLAN = {
	description = "Crafting plan: an array of steps, a single action, or an object with steps/action, repeat/target settings, costs, currencies/rates and resale estimates. Supplied actions are evaluated without a conditional-plan language.",
	anyOf = jsonArray({
		sArr(S_CRAFT_PLAN_STEP, "Steps array."),
		S_CRAFT_ACTION,
		sObj({
			steps = sArr(S_CRAFT_PLAN_STEP, "Steps."),
			step = S_CRAFT_PLAN_STEP,
			action = S_CRAFT_ACTION,
			id = sStr("Single action id."),
			options = { type = "object", description = "Plan-wide action options." },
			prices = S_PRICES,
			target = S_CRAFT_TARGET,
			successCondition = S_CRAFT_TARGET,
			["until"] = { anyOf = jsonArray({ sBool(), S_CRAFT_TARGET }), description = "Repeat-until target." },
			repeatUntil = { anyOf = jsonArray({ sBool(), S_CRAFT_TARGET }), description = "Repeat-until target." },
			repeatUntilSuccess = sBool("Repeat up to maxAttempts until target succeeds."),
			["repeat"] = { anyOf = jsonArray({ sBool(), sInt("Attempt count.", { minimum = 1 }) }), description = "Repeat flag or count." },
			maxAttempts = sInt("Maximum repeat attempts.", { minimum = 1 }),
			retry = { anyOf = jsonArray({ sBool(), sInt("Retry count.", { minimum = 1 }) }) },
			retries = { anyOf = jsonArray({ sBool(), sInt("Retry count.", { minimum = 1 }) }) },
			retryOnFailure = sBool("Retry when an attempt fails."),
			maxSpendStates = sInt("Spend-state cap for repeated attempts, default 5000.", { minimum = 1 }),
			attempt = sInt("Attempt count/index.", { minimum = 1 }),
			salvage = S_PRICE_VALUE,
			resale = S_PRICE_VALUE,
			salvagePrice = S_PRICE_VALUE,
			resalePrice = S_PRICE_VALUE,
			baseCost = S_PRICE_VALUE,
			resetCost = S_PRICE_VALUE,
			basePrice = S_PRICE_VALUE,
			resetPrice = S_PRICE_VALUE,
			baseItemCost = S_PRICE_VALUE,
			resetItemCost = S_PRICE_VALUE,
			baseCostCurrency = sStr("Currency for baseCost."),
			resetCostCurrency = sStr("Currency for resetCost."),
			currency = sStr("Default currency."),
			defaultCurrency = sStr("Default currency alias."),
			priceCurrency = sStr("Price currency."),
			budgetCurrency = sStr("Budget currency."),
			costCurrency = sStr("Cost currency."),
			baseCurrency = sStr("Base currency for conversions."),
			targetCurrency = sStr("Target currency."),
			source = sStr("Rate source."),
			rates = S_RATES,
			currencyRates = S_RATES,
			conversions = S_RATES,
			conversionRates = S_RATES,
			observedRates = S_RATES,
			essence = sStr("Essence name for action shorthand."),
			essenceName = sStr("Alias of essence."),
			side = sEnum({ "Prefix", "Suffix" }, "Top-level side option."),
			rune = sStr("Top-level rune option."),
			runeName = sStr("Alias of rune."),
			socket = sInt("Top-level socket option.", { minimum = 1 }),
			socketIndex = sInt("Alias of socket.", { minimum = 1 }),
			quality = sNum("Top-level quality option.", { minimum = 0 }),
			targetQuality = sNum("Top-level target quality.", { minimum = 0 }),
			rolls = { anyOf = jsonArray({ sStr(), sNum(), { type = "object", additionalProperties = sNum() } }) },
			samples = sInt("Sampling count.", { minimum = 1 }),
			seed = sInt("Sampling seed."),
			maxOutcomes = sInt("Outcome cap.", { minimum = 1 }),
			material = { anyOf = jsonArray({ sBool(), sStr(), Spec.S_GENERIC_OBJECT }) },
			cost = S_PRICE_VALUE,
		}, "Plan metadata object; steps/action/id describe the supplied linear plan.", {
			anyOf = jsonArray({
				{ required = jsonArray({ "steps" }) },
				{ required = jsonArray({ "action" }) },
				{ required = jsonArray({ "id" }) },
			}),
		}),
	}),
}

local S_QUOTE_ROUTE = {
	description = "Caller-supplied route steps for a lightweight quote: an array of action steps, a single action object, or a wrapper with steps/base price/attempts metadata. No route search or policy is performed.",
	anyOf = jsonArray({
		sArr(S_CRAFT_PLAN_STEP, "Caller-supplied route steps."),
		S_CRAFT_PLAN_STEP,
		sObj({
			steps = sArr(S_CRAFT_PLAN_STEP, "Caller-supplied route steps."),
			options = { type = "object", additionalProperties = true, description = "Route-wide action options." },
			prices = S_PRICES,
			basePrice = S_PRICE_VALUE,
			baseCost = S_PRICE_VALUE,
			baseItemCost = S_PRICE_VALUE,
			attempts = sInt("Number of attempts priced.", { minimum = 1 }),
			retries = sInt("Alias of attempts.", { minimum = 1 }),
			buy = S_PRICE_VALUE,
			buyPrice = S_PRICE_VALUE,
			buyCost = S_PRICE_VALUE,
			stat = sStr("Calculated stat alias."),
		}, "Route wrapper with steps and optional base/buy/attempt metadata."),
	}),
}

local S_QUOTE_OUTCOME = {
	description = "Caller-supplied possible outcome item to evaluate through PoB in the target slot: raw item text or an item reference.",
	anyOf = jsonArray({
		sStr("Raw item text."),
		S_ITEM_SELECTOR,
	}),
}

local S_UNCERTAINTY_RANGE = {
	anyOf = jsonArray({
		sObj({
			min = sNum("Minimum value."),
			max = sNum("Maximum value."),
			step = sNum("Optional discrete step; without step the range is sampled uniformly.", { exclusiveMinimum = 0 }),
		}, "Range object { min, max, step? }."),
		sArr(sNum(), "Range tuple [min, max, step?].", { minItems = 2, maxItems = 3 }),
	}),
}

local S_UNCERTAINTY_INPUT = sObj({
	name = sStr("Input name referenced by candidates/overrides."),
	var = sStr("Alias of name."),
	property = sStr("Alias of name."),
	template = sStr("Modifier/line template containing {value} for hypothetical item inputs."),
	line = sStr("Alias of template."),
	values = sArr({
		anyOf = jsonArray({
			sNum("Discrete numeric value."),
			sStr("Discrete value."),
			sBool("Discrete boolean value."),
			sObj({
				value = { anyOf = jsonArray({ sNum(), sStr(), sBool() }) },
				weight = sNum("Relative weight.", { minimum = 0 }),
				percent = sNum("Weight percentage.", { minimum = 0 }),
				probability = sNum("Probability weight.", { minimum = 0 }),
			}, "Weighted discrete value."),
		}),
	}, "Discrete values with optional weights."),
	range = S_UNCERTAINTY_RANGE,
	distribution = {
		anyOf = jsonArray({
			sEnum({ "uniform" }, "Uniform distribution shorthand (requires min/max)."),
			sObj({
				type = sEnum({ "uniform", "discrete", "constant", "fixed" }, "Distribution kind."),
				min = sNum(), max = sNum(), low = sNum(), high = sNum(),
				value = { anyOf = jsonArray({ sNum(), sStr() }) },
				values = sArr({
					anyOf = jsonArray({ sNum(), sStr(), sObj({ value = {}, weight = sNum(), percent = sNum(), probability = sNum() }, "Weighted value.") }),
				}, "Discrete distribution values."),
			}, "Distribution object. Unsupported kinds such as normal, triangular or beta are rejected."),
		}),
	},
	min = sNum("Minimum for uniform distribution shorthand."),
	max = sNum("Maximum for uniform distribution shorthand."),
	slot = sStr("Optional slot for item-like inputs."),
	mod = sStr("Optional modifier template."),
	baseRaw = sStr("Optional base item text."),
}, "One uncertain input. Supply name/var/property plus values, range or distribution; modifier/item inputs use template/mod/baseRaw/slot.", {
	anyOf = jsonArray({
		{ required = jsonArray({ "name" }) },
		{ required = jsonArray({ "var" }) },
		{ required = jsonArray({ "property" }) },
	}),
})

local S_UNCERTAINTY_OPERATION = sObj({
	kind = sEnum({ "item", "items", "crafting", "setting", "config", "node", "removeNode", "gem", "gems" }, "Operation kind."),
	category = sStr("Alias of kind."),
	id = { anyOf = jsonArray({ sInt(), sStr() }) },
	var = sStr("Configuration option name for setting/config."),
	value = { anyOf = jsonArray({ sNum(), sStr(), sBool() }) },
	raw = sStr("Item text."),
	text = sStr("Alias of raw."),
	item = S_ITEM_REF,
	slot = sStr("Target slot."),
	nodeId = sInt("Passive node id."),
	gemId = sStr("Gem id."),
	group = sInt("Skill group index.", { minimum = 1 }),
	level = { anyOf = jsonArray({ sInt(), sStr() }) },
	quality = sNum("Gem quality.", { minimum = 0 }),
	enabled = sBool("Gem enabled."),
}, "Candidate operation inside analysis.uncertainty / analysis.search.")

local S_UNCERTAINTY_CANDIDATE = sObj({
	id = sStr("Candidate id."),
	name = sStr("Candidate label."),
	operations = sArr(S_UNCERTAINTY_OPERATION, "Ordered operations."),
	changes = sObj({
		settings = { type = "object", additionalProperties = { anyOf = jsonArray({ sStr(), sNum(), sBool() }) } },
		items = sArr(S_ITEM_REF, "Item changes."),
		gems = sArr(sObj({ gemId = sStr(), id = sStr(), group = sInt(), slot = sInt(), level = { anyOf = jsonArray({ sInt(), sStr() }) } }, "Gem change."), "Gem changes."),
		nodes = sArr(S_NODE_ID, "Nodes to allocate."),
		removeNodes = sArr(S_NODE_ID, "Nodes to remove."),
	}, "Structured candidate changes."),
	settings = { type = "object", additionalProperties = { anyOf = jsonArray({ sStr(), sNum(), sBool() }) }, description = "Candidate Configuration overrides." },
	items = sArr(S_ITEM_REF, "Candidate items."),
	item = S_ITEM_REF,
	raw = sStr("Item text."),
	slot = sStr("Target slot."),
	property = sStr("Property key for property-based candidate changes."),
	value = sNum("Property value."),
	mod = sStr("Modifier template."),
	baseRaw = sStr("Base item text."),
}, "One baseline/candidate alternative evaluated across uncertainty scenarios.")

local S_LISTING_PRICE = {
	anyOf = jsonArray({
		sNum("Price amount.", { minimum = 0 }),
		sObj({
			amount = sNum("Amount.", { minimum = 0 }),
			price = sNum("Alias of amount.", { minimum = 0 }),
			value = sNum("Alias of amount.", { minimum = 0 }),
			currency = sStr("Currency name."),
			known = sBool("False marks price explicitly unknown."),
		}, "Typed listing price."),
	}),
}

local S_LISTING = sObj({
	text = sStr("Raw item text."),
	raw = sStr("Alias of text."),
	item = { anyOf = jsonArray({ sStr("Item text."), { type = "object", description = "Trade API item object (typeLine, properties, explicitMods, ...)." } }) },
	listing = { type = "object", description = "Trade API listing object containing price/account/indexed/stash." },
	price = S_LISTING_PRICE,
	amount = sNum("Price amount alias.", { minimum = 0 }),
	currency = sStr("Currency name."),
	currencyName = sStr("Alias of currency."),
	priceKnown = sBool("Whether the price is known."),
	id = sStr("Listing query/item id."),
	queryId = sStr("Trade query id."),
	account = { anyOf = jsonArray({ sStr(), { type = "object", description = "Trade API account object." } }) },
	indexed = sStr("ISO indexed time."),
	whisper = sStr("Trade whisper."),
	stash = { type = "object", description = "Trade API stash location." },
}, "One listing: raw item text with optional price, a trade API entry, or { item, listing }.")

local S_LISTINGS = {
	description = "Trade API result { result = [...], league?, queryId? }, array of listing entries/strings, single listing entry, or raw JSON string.",
	anyOf = jsonArray({
		sStr("Raw JSON string or pasted item text."),
		S_LISTING,
		sArr({ anyOf = jsonArray({ sStr("Pasted item text."), S_LISTING }) }, "Listing entries."),
		sObj({
			result = sArr({ anyOf = jsonArray({ S_LISTING, { type = "object" } }) }, "Trade API result entries."),
			rows = sArr({ anyOf = jsonArray({ S_LISTING, { type = "object" } }) }, "Already converted rows."),
			league = sStr("League."),
			queryId = sStr("Query id."),
			id = sStr("Alias of queryId."),
		}, "Trade API response wrapper."),
	}),
}

local S_CANDIDATE_SEARCH_ITEM = sObj({
	raw = sStr("Item text."),
	text = sStr("Alias of raw."),
	id = { anyOf = jsonArray({ sInt(), sStr() }) },
	key = sStr("Cost lookup key."),
	name = sStr("Display name."),
	item = S_ITEM_REF,
	slot = sStr("Target slot."),
	cost = sNum("Nonnegative cost.", { minimum = 0 }),
	currency = sStr("Cost currency."),
	conditional = sBool("Mark result conditional."),
	notes = sStr("Notes."),
	itemLevel = sInt("Item level.", { minimum = 0 }),
	lines = sArr(sStr(), "Hypothetical modifier lines."),
}, "Item candidate for analysis.search.")

local S_CANDIDATE_SEARCH_GEM = sObj({
	gemId = sStr("Gem id."),
	id = sStr("Alias of gemId."),
	gem = sStr("Alias of gemId."),
	name = sStr("Gem name lookup."),
	key = sStr("Cost lookup key."),
	group = sInt("Skill group index.", { minimum = 1 }),
	slot = sInt("Gem slot index.", { minimum = 1 }),
	level = { anyOf = jsonArray({ sInt(), sStr("'max', 'character', 'current' or level.") }) },
	quality = sNum("Gem quality.", { minimum = 0 }),
	enabled = sBool("Gem enabled."),
	cost = sNum("Nonnegative cost.", { minimum = 0 }),
	currency = sStr("Cost currency."),
	conditional = sBool("Mark result conditional."),
}, "Gem candidate for analysis.search.")

local S_CANDIDATE_SEARCH_NODE = sObj({
	id = { anyOf = jsonArray({ sInt(), sStr() }) },
	nodeId = sInt("Passive node id."),
	key = sStr("Cost lookup key."),
	points = sInt("Point cost.", { minimum = 1 }),
	remove = sBool("Remove an allocated node instead of allocating."),
	kind = sStr("Operation kind; 'removeNode' removes."),
	cost = sNum("Nonnegative cost.", { minimum = 0 }),
	currency = sStr("Cost currency."),
	conditional = sBool("Mark result conditional."),
}, "Node candidate for analysis.search.")

local S_CANDIDATE_SEARCH_SETTING = sObj({
	var = sStr("Configuration option name."),
	value = { anyOf = jsonArray({ sNum(), sStr(), sBool() }) },
	values = sArr({ anyOf = jsonArray({ sNum(), sStr(), sBool() }) }, "Several values for the same setting."),
	key = sStr("Cost lookup key."),
	cost = sNum("Nonnegative cost.", { minimum = 0 }),
	currency = sStr("Cost currency."),
	conditional = sBool("Mark result conditional."),
}, "Configuration candidate for analysis.search; a settings map is also accepted.")

local S_ANALYSIS_CANDIDATES = sObj({
	items = sArr({ anyOf = jsonArray({ sStr("Raw item text."), S_CANDIDATE_SEARCH_ITEM }) }, "Item candidates."),
	gems = sArr({ anyOf = jsonArray({ sStr("Gem id."), S_CANDIDATE_SEARCH_GEM }) }, "Gem candidates."),
	nodes = sArr({ anyOf = jsonArray({ S_NODE_ID, S_CANDIDATE_SEARCH_NODE }) }, "Node candidates."),
	settings = { anyOf = jsonArray({ S_CANDIDATE_SEARCH_SETTING, sArr(S_CANDIDATE_SEARCH_SETTING), sStrMap() }), description = "Configuration candidates: list/map of option overrides or structured { config, combat, uptimes }." },
	crafting = sArr({ anyOf = jsonArray({ sStr("Raw item text."), S_CANDIDATE_SEARCH_ITEM }) }, "Crafting outcome candidates (marked conditional)."),
}, "Candidate pools for analysis.search.")

local S_OPERATION = sObj({
	kind = sEnum({ "item", "items", "crafting", "setting", "config", "node", "removeNode", "gem", "gems" }, "Operation kind."),
	category = sStr("Alias of kind."),
	id = { anyOf = jsonArray({ sInt(), sStr() }) },
	var = sStr("Configuration option name."),
	value = { anyOf = jsonArray({ sNum(), sStr(), sBool() }) },
	raw = sStr("Item text."),
	text = sStr("Alias of raw."),
	item = S_ITEM_REF,
	slot = sStr("Slot."),
	id = { anyOf = jsonArray({ sInt(), sStr() }) },
	name = sStr("Display name."),
	nodeId = sInt("Passive node id."),
	points = sInt("Point cost.", { minimum = 1 }),
	gemId = sStr("Gem id."),
	group = sInt("Skill group index."),
	level = { anyOf = jsonArray({ sInt(), sStr() }) },
	quality = sNum("Gem quality."),
	enabled = sBool(),
	cost = S_PRICE_VALUE,
	currency = sStr("Cost currency."),
	conditional = sBool("True when this operation depends on a conditional route/modeled outcome."),
	probability = sNum("Conditional probability mass when reported.", { minimum = 0, maximum = 1 }),
	notes = sStr("Operation notes."),
}, "Portable build operation; the same shape is returned in package.replay.operations and accepted by analysis.replay.")

Spec.S_PROVENANCE_FIELDS = sObj({
	engineVersion = sStr(), gameVersion = sStr(), targetVersion = sStr(), treeVersion = sStr(), dataRevision = sStr(),
	forkVersion = sStr(), forkRevision = sStr(), luaRevision = sStr(), revision = sStr(), commit = sStr(),
	dirty = { anyOf = jsonArray({ sBool(), sStr() }) }, dirtyStatus = sStr("clean, dirty or unknown."),
	dirtyKnown = sBool(), luaDirty = { anyOf = jsonArray({ sBool(), sStr() }) },
	dirtyFiles = sArr(sStr(), "Modified file paths."), dirtyCount = sInt(),
	contentDigest = sStr("Artifact/content digest when available."), dirtyDigest = sStr("Dirty-content digest when available."),
	diffDigest = sStr("Diff digest when available."), artifactDigest = sStr("Executing artifact manifest digest."),
	artifactManifest = sArr(Spec.S_GENERIC_OBJECT, "Artifact path/digest records."),
	dirtyFileDigests = sArr(Spec.S_GENERIC_OBJECT, "Per-file dirty content digests."),
	contentSource = sStr("How contentDigest was derived (git clean/dirty, engine artifacts)."),
	dirtyComplete = sBool("True when all dirty file contents are known."),
	dirtyContentsKnown = sBool("True when dirty content identity is known."),
	artifactsKnown = sBool("True when the executing engine artifact manifest is complete."),
	identity = { type = "object", additionalProperties = true },
	identityKnown = sBool(), unknown = sBool("True when provenance is unknown; unknown is never treated as clean."),
	unknownReason = sStr("Why provenance is unknown."),
	kind = sStr("Provenance role, e.g. executing or baseline."),
	engineLifecycleId = sStr("Executing engine lifecycle id."),
	executionId = sStr("Composite execution identity."),
	hostArtifacts = { type = "object", additionalProperties = true },
}, "Executing/baseline provenance record; unknown fields stay explicit.", { additionalProperties = true })

local S_REVISION_RECORD = {
	anyOf = jsonArray({
		sStr("Revision name, version or engine path for comparison."),
		sObj({
			id = sStr("Record id."),
			name = sStr("Display name."),
			revision = sStr("Revision id."),
			commit = sStr("Alias of revision/commit."),
			ref = sStr("Revision ref/tag/branch."),
			pin = sStr("Pinned revision alias."),
			gitRevision = sStr("Alias of revision."),
			version = { anyOf = jsonArray({ sStr(), { type = "object", properties = { engineVersion = sStr(), name = sStr(), gameVersion = sStr(), targetVersion = sStr(), treeVersion = sStr(), dataRevision = sStr(), forkVersion = sStr(), forkRevision = sStr() }, additionalProperties = true } }) },
			engineVersion = sStr("Engine version shorthand."),
			gameVersion = sStr("Game version shorthand."),
			dataRevision = sStr("Data revision shorthand."),
			luaRevision = sStr("Lua checkout revision."),
			path = sStr("Optional supplied engine path metadata."),
			executable = sStr("Alias of path."),
			enginePath = sStr("Alias of path."),
			binary = sStr("Alias of path."),
			stats = { type = "object", additionalProperties = sNum(), description = "Supplied result stats." },
			summary = { type = "object", additionalProperties = true },
			metrics = { type = "object", additionalProperties = sNum() },
			measurements = { type = "object", additionalProperties = sNum(), description = "Alias of stats/measurements." },
			results = { type = "object", additionalProperties = true },
			result = { type = "object", additionalProperties = true, description = "Alias of results." },
			compatibilityFailures = { anyOf = jsonArray({ sArr({ anyOf = jsonArray({ sStr(), Spec.S_GENERIC_OBJECT }) }), Spec.S_GENERIC_OBJECT, sStr() }), description = "Compatibility failures supplied with the result record." },
			compatibility = { anyOf = jsonArray({ sArr({ anyOf = jsonArray({ sStr(), Spec.S_GENERIC_OBJECT }) }), Spec.S_GENERIC_OBJECT, sStr() }), description = "Alias of compatibilityFailures." },
			warnings = sArr(sStr()),
			identity = Spec.S_PROVENANCE_FIELDS,
			provenance = Spec.S_PROVENANCE_FIELDS,
			dirtyStatus = sStr("clean, dirty or unknown."),
			dirty = { anyOf = jsonArray({ sBool(), sStr() }) },
			luaDirty = { anyOf = jsonArray({ sBool(), sStr() }) },
			dirtyFiles = sArr(sStr()),
			contentDigest = sStr("Artifact/content digest; required to distinguish different dirty contents."),
			dirtyDigest = sStr("Dirty-content digest."),
			artifactDigest = sStr("Executing artifact digest."),
			artifactManifest = sArr(Spec.S_GENERIC_OBJECT),
			treeVersion = sStr("Tree version."),
			forkVersion = sStr("Fork version."),
			forkRevision = sStr("Fork revision."),
		}, "Revision record: supplied result stats/version/provenance.", { additionalProperties = true }),
	}),
}

local S_ACTION_ITEM = sArr(sObj({
	skill = sStr("Skill name, id or group selector."),
	group = sInt("Skill group index."),
	slot = sInt("Gem slot index."),
	name = sStr("Display name."),
	at = sNum("Start time in seconds.", { minimum = 0 }),
	["until"] = sNum("End time in seconds.", { minimum = 0 }),
	duration = sNum("Action duration in seconds.", { minimum = 0 }),
	cooldown = sNum("Cooldown in seconds.", { minimum = 0 }),
	occupancy = sNum("Action occupancy in seconds.", { minimum = 0 }),
	occupancySeconds = sNum("Alias of occupancy.", { minimum = 0 }),
	castTime = sNum("Alias of occupancy.", { minimum = 0 }),
	actionTime = sNum("Alias of occupancy.", { minimum = 0 }),
	count = sNum("Number of uses.", { minimum = 0 }),
	uses = sNum("Alias of count.", { minimum = 0 }),
	casts = sNum("Alias of count.", { minimum = 0 }),
	attacks = sNum("Alias of count.", { minimum = 0 }),
	hits = sNum("Hit count.", { minimum = 0 }),
	storedUses = sNum("Caller-supplied stored uses/charges override; otherwise skill data storedUses is used.", { minimum = 0 }),
	charges = sNum("Alias of storedUses.", { minimum = 0 }),
	multiplier = sNum("Caller-supplied damage multiplier (recorded as assumed/unsupported, not validated)."),
	hitMultiplier = sNum("Caller-supplied per-hit multiplier."),
	rampSeconds = sNum("Caller-supplied linear ramp duration.", { minimum = 0 }),
	rampStart = sNum("Ramp start factor."),
	rampEnd = sNum("Ramp end factor."),
	ramp = { anyOf = jsonArray({ sNum(), sObj({ seconds = sNum(), from = sNum(), to = sNum() }, "Ramp descriptor.") }) },
	impactDelay = sNum("Caller-supplied impact delay in seconds.", { minimum = 0 }),
	atIsImpact = sBool("Mark action.at as impact time."),
	heavyStun = sBool("Caller-supplied heavy-stun event at this action; executable evaluation also accumulates PoB HeavyStunBuildupAvg per hit."),
	triggeredBy = sStr("Trigger event/action reference (e.g. heavy_stun). Omit at so a supplied trigger schedules at the qualifying event."),
	trigger = { anyOf = jsonArray({
		sStr("Trigger event name."),
		sObj({
			event = sStr("Trigger event, e.g. heavy_stun."),
			kind = sStr("Alias of event."),
			delay = sNum("Delay after the trigger event in seconds.", { minimum = 0 }),
			requiresRareOrUnique = sBool("Require a Rare or Unique enemy for the trigger."),
			enemyRarity = sStr("Expected trigger enemy rarity: normal, magic, rare or unique."),
		}, "Trigger descriptor."),
	}) },
	enemyRarity = sEnum({ "normal", "magic", "rare", "unique" }, "Enemy rarity for trigger validation (overrides request.enemy.rarity)."),
	enemyStunDuration = sNum("Caller-supplied heavy-stun window duration override in seconds.", { minimum = 0 }),
	allowOverlap = sBool("Allow overlapping occupancy with other actions (still validated)."),
	gloryGained = sNum("Caller-supplied Glory gained."),
	glory = sNum("Alias of gloryGained."),
	ignoreGloryRequirement = sBool("Ignore cited Glory requirement (reported as assumed)."),
	cost = { type = "object", description = "Optional resource cost override." },
	assumptions = { type = "object", additionalProperties = true },
}, "Encounter action with caller-supplied timing; cited occupancy/cooldowns/resources/Glory/triggers are validated and failed actions are excluded from executableTimeline/executableTotals while caller multipliers stay assumed/unsupported.", { additionalProperties = true }), "Timeline actions.")

local S_ENEMY = {
	type = "object",
	additionalProperties = true,
	description = "Enemy/configuration overrides; may include rarity = 'normal'|'magic'|'rare'|'unique', monsterPower, settings = { config, combat, uptimes }.",
	properties = {
		rarity = sEnum({ "normal", "magic", "rare", "unique" }, "Enemy rarity used for rare/unique trigger validation."),
		monsterPower = sNum("Caller-supplied Monster Power for Glory generation.", { minimum = 0 }),
		settings = S_SETTINGS,
	},
}

local S_PATCH_RECORD = {
	anyOf = jsonArray({
		sStr("Workspace snapshot id (host must resolve) or label."),
		{ type = "object", additionalProperties = true, description = "Supplied result record, parts snapshot, or build metadata." },
	}),
}

local S_ITEM_DB = sEnum({ "unique", "rare" }, "Item database: unique or rare template.")
local S_LEVEL = { anyOf = jsonArray({ sInt("Gem level.", { minimum = 1 }), sEnum({ "max", "character", "current" }, "Gem level mode.") }) }
local S_SKILL_GROUP = { anyOf = jsonArray({ sInt("Skill group index.", { minimum = 1 }), sEnum({ "new" }, "'new' creates a virtual socket ranking.") }) }
local S_GEM_KIND = sEnum({ "active", "support", "new" }, "Gem socket kind.")
local S_ITEM_INPUT_EXAMPLES = {
	raw = "Rarity: RARE\nTest Ring\nGold Ring\nImplicits: 0\n+50 to maximum Life",
	slot = "Ring 1",
}

local S_ITEM_COMMAND = spec({
	raw = sStr("Item text."),
	text = sStr("Alias of raw item text."),
	id = sNum("Build item id."),
	slot = sStr("Equipped slot name."),
	item = { anyOf = jsonArray({ sStr("Raw item text."), S_ITEM_REF }) },
}, {}, {
	{ cmd = "item.inspect", slot = "Ring 1" },
	{ cmd = "item.inspect", raw = S_ITEM_INPUT_EXAMPLES.raw },
}, {
	unsupported("no raw, id, item or slot", "itemFromRequest errors when no item selector is supplied."),
	unsupported("unparseable item text", "PoB's Item parser rejects text without a known base."),
})

local REQUEST_SPECS = {
	-- Core engine
	["journal.snapshot"] = spec({}, {}, { { cmd = "journal.snapshot" } }, {
		unsupported("snapshot inside an edit step", "Journal.Capture rejects capture while an edit step is active."),
		unsupported("multiple snapshots", "the journal keeps one in-memory checkpoint per engine; a new snapshot replaces it."),
	}),
	["journal.restore"] = spec({}, {}, { { cmd = "journal.restore" } }, {
		unsupported("no captured snapshot", "journal.restore errors unless journal.snapshot or apply_changes captured one."),
		unsupported("restoring in a different engine process", "checkpoints are in-memory and per engine lifecycle."),
	}),
	["journal.discard"] = spec({}, {}, { { cmd = "journal.discard" } }, {
		unsupported("discarding with no snapshot", "journal.discard is a no-op when nothing was captured."),
	}),
	load = spec({
		xml = sStr("Build XML text."),
		file = sStr("Path to build XML."),
		name = sStr("Build name."),
	}, {}, {
		{ cmd = "load", file = "../spec/System/fixtures/Engine/witch61.xml", name = "Engine fixture" },
	}, {
		unsupported("neither xml nor file", "load errors without build XML text or a file path."),
		unsupported("xml and file together", "xml takes precedence; file is ignored."),
	}, {
		anyOf = jsonArray({
			{ required = jsonArray({ "xml" }) },
			{ required = jsonArray({ "file" }) },
		}),
	}),
	buildfile = spec({
		json = sStr("Game build planner .build JSON text."),
		name = sStr("Build name."),
	}, { "json" }, {
		{ cmd = "buildfile", json = "{}", name = "Imported" },
	}, {
		unsupported("non-string json", "buildfile requires the file text in 'json'."),
	}),
	power_plan = nil,
	["power.plan"] = spec({
		slices = sInt("Whole number of slices, at least 1.", { minimum = 1 }),
		stat = sStr("Stat to rank by."),
	}, { "slices" }, {
		{ cmd = "power.plan", slices = 1, stat = "CombinedDPS" },
	}),
	["power.run"] = spec({
		ids = sArr(S_NODE_ID, "Node ids of one slice from power.plan."),
		stat = sStr("Stat to rank by."),
		maxDepth = sNum("Maximum path depth.", { minimum = 1 }),
		cluster = sBool("Include cluster jewel nodes."),
	}, { "ids" }, {
		{ cmd = "power.run", ids = { 57710 }, stat = "Life", maxDepth = 2 },
	}),
	["tree.spec"] = spec({ index = sInt("Saved tree spec index.", { minimum = 1 }) }, { "index" }, {
		{ cmd = "tree.spec", index = 1 },
	}),
	["tree.alloc"] = spec({
		id = sInt("Passive node id.", { minimum = 1 }),
		attribute = sStr("Attribute choice for attribute nodes."),
	}, { "id" }, {
		{ cmd = "tree.alloc", id = 57710, attribute = "Int" },
	}),
	["tree.dealloc"] = spec({ id = sInt("Passive node id.", { minimum = 1 }) }, { "id" }, {
		{ cmd = "tree.dealloc", id = 57710 },
	}),
	["tree.preview"] = spec({ id = sInt("Passive node id.", { minimum = 1 }) }, { "id" }, {
		{ cmd = "tree.preview", id = 57710 },
	}),
	["skills.main"] = spec({ index = sInt("Skill group index.", { minimum = 1 }) }, { "index" }, {
		{ cmd = "skills.main", index = 1 },
	}),
	["skills.part"] = spec({ part = sInt("Main skill part index.", { minimum = 1 }) }, { "part" }, {
		{ cmd = "skills.part", part = 1 },
	}),
	["config.set"] = spec({
		var = sStr("Configuration option name."),
		value = { anyOf = jsonArray({ sBool(), sNum(), sStr() }), description = "Option value; omitted clears." },
	}, { "var" }, {
		{ cmd = "config.set", var = "conditionFullLife", value = false },
	}),
	["build.class"] = spec({
		name = sStr("Class name."),
		tree = sEnum({ "reset", "connect" }, "How to handle a tree not connected to the new class."),
	}, { "name" }, {
		{ cmd = "build.class", name = "Witch", tree = "connect" },
	}, {
		unsupported("unknown class name", "BuildInfo.SetClass errors for a class not in PoB's classes."),
	}),
	["build.ascendancy"] = spec({ name = sStr("Ascendancy name or 'None'.") }, { "name" }, {
		{ cmd = "build.ascendancy", name = "Infernalist" },
	}),
	["build.level"] = spec({
		level = sInt("Character level.", { minimum = 1, maximum = 100 }),
		auto = sBool("Return to automatic level from spent points."),
	}, {}, {
		{ cmd = "build.level", level = 90 },
		{ cmd = "build.level", auto = true },
	}, {
		unsupported("level and auto together", "SetLevel applies auto mode over a level when auto is true."),
		unsupported("neither level nor auto", "no level change is requested."),
	}, {
		anyOf = jsonArray({
			{ required = jsonArray({ "level" }) },
			{ required = jsonArray({ "auto" }) },
		}),
	}),
	["gems.candidates"] = spec({
		group = S_SKILL_GROUP,
		slot = sInt("Gem socket index.", { minimum = 1 }),
		kind = S_GEM_KIND,
		stat = sStr("Stat to measure."),
		level = S_LEVEL,
		measure = sEnum({ "main", "group" }, "Measure the build main skill or the socket group's skill."),
	}, { "group", "slot" }, {
		{ cmd = "gems.candidates", group = 1, slot = 1, kind = "active", stat = "CombinedDPS", level = "max", measure = "main" },
	}, {
		unsupported("group='new' with slot other than 1", "a new skill group has one socket (slot 1)."),
		unsupported("kind mismatch with occupant", "a socket's gem kind must match the active/support gem already there."),
		unsupported("group='new' with kind other than 'new'", "virtual new groups rank with kind 'new'."),
	}),
	["gems.run"] = spec({
		group = S_SKILL_GROUP,
		slot = sInt("Gem socket index.", { minimum = 1 }),
		kind = S_GEM_KIND,
		ids = sArr(sStr("Gem id."), "Gem ids from gems.candidates."),
		stat = sStr("Stat to measure."),
		level = S_LEVEL,
		measure = sEnum({ "main", "group" }, "Measure the build main skill or the socket group's skill."),
	}, { "group", "slot", "kind", "ids" }, {
		{ cmd = "gems.run", group = 1, slot = 1, kind = "active", ids = { "Metadata/Items/Gems/SkillGemFireball" }, stat = "CombinedDPS" },
	}, {
		unsupported("missing kind", "gems.run needs the kind gems.candidates answered."),
		unsupported("unknown, duplicate or wrong-kind gem ids", "ids must be distinct existing gems of the socket's active/support kind."),
	}),
	["gems.tooltip"] = spec({
		gemId = sStr("Gem id."),
		level = S_LEVEL,
	}, { "gemId" }, {
		{ cmd = "gems.tooltip", gemId = "Metadata/Items/Gems/SkillGemFireball", level = 20 },
	}),
	["gems.compare"] = spec({
		group = S_SKILL_GROUP,
		slot = sInt("Gem socket index.", { minimum = 1 }),
		gemId = sStr("Gem id."),
	}, { "group", "slot", "gemId" }, {
		{ cmd = "gems.compare", group = 1, slot = 1, gemId = "Metadata/Items/Gems/SkillGemFireball" },
	}),
	["skills.setGem"] = spec({
		group = S_SKILL_GROUP,
		slot = sInt("Gem socket index.", { minimum = 1 }),
		gemId = sStr("Gem id."),
		level = S_LEVEL,
	}, { "group", "slot", "gemId" }, {
		{ cmd = "skills.setGem", group = 1, slot = 1, gemId = "Metadata/Items/Gems/SkillGemFireball", level = "character" },
	}),
	["skills.gem"] = spec({
		group = S_SKILL_GROUP,
		slot = sInt("Gem socket index.", { minimum = 1 }),
		level = S_LEVEL,
		quality = sInt("Gem quality.", { minimum = 0 }),
		enabled = sBool("Gem enabled."),
	}, { "group", "slot" }, {
		{ cmd = "skills.gem", group = 1, slot = 1, level = 20, quality = 20, enabled = true },
	}),
	["skills.removeGem"] = spec({
		group = S_SKILL_GROUP,
		slot = sInt("Gem socket index.", { minimum = 1 }),
	}, { "group", "slot" }, {
		{ cmd = "skills.removeGem", group = 1, slot = 2 },
	}),
	["skills.group"] = spec({
		group = sInt("Skill group index.", { minimum = 1 }),
		label = sStr("Group label."),
		set1 = sBool("Enabled in weapon set 1."),
		set2 = sBool("Enabled in weapon set 2."),
		enabled = sBool("Group enabled."),
		fullDPS = sBool("Include in Full DPS."),
	}, { "group" }, {
		{ cmd = "skills.group", group = 1, label = "Main", set1 = true, set2 = true, enabled = true, fullDPS = true },
	}, {
		unsupported("set1=false and set2=false together", "a skill group must be used in at least one weapon set."),
	}),
	["skills.deleteGroup"] = spec({ group = sInt("Skill group index.", { minimum = 1 }) }, { "group" }, {
		{ cmd = "skills.deleteGroup", group = 1 },
	}, {
		unsupported("group sourced from an item or the passive tree", "PoB does not let those groups be deleted."),
	}),
	["skills.options"] = spec({
		sortByDPS = sBool("Sort by DPS."),
		sortStat = sStr("Stat to sort by."),
		defaultLevel = S_LEVEL,
		defaultQuality = sInt("Default gem quality.", { minimum = 0 }),
		showSupports = sBool("Show supports."),
		showLegacy = sBool("Show legacy gems."),
	}),
	["items.list"] = spec({ loadout = sInt("Loadout filter index.", { minimum = 1 }) }),
	["items.catalog"] = spec({ db = S_ITEM_DB }, { "db" }, {
		{ cmd = "items.catalog", db = "unique" },
	}),
	["items.db"] = spec({
		db = S_ITEM_DB,
		slot = sStr("Slot filter."),
		type = sStr("Base type filter."),
		league = sStr("League filter."),
		requirement = sStr("Requirement filter name."),
		obtainable = sBool("Obtainable filter."),
		searchMode = sStr("Search mode."),
		search = sStr("Search text."),
	}, { "db" }, {
		{ cmd = "items.db", db = "unique", slot = "Ring 1", search = "Life" },
	}),
	["items.power"] = spec({
		db = S_ITEM_DB,
		names = sArr(sStr("Unique name."), "Names to rank."),
		stat = sStr("Stat to evaluate."),
	}, { "db", "names", "stat" }, {
		{ cmd = "items.power", db = "unique", names = { "Gold Ring" }, stat = "Life" },
	}, {
		unsupported("db not 'unique'", "items.power ranks uniques only."),
		unsupported("non-string names or missing stat", "names must be an array of unique names and stat a power stat."),
	}),
	["items.tooltip"] = spec({
		id = sNum("Build item id."),
		db = S_ITEM_DB,
		name = sStr("Item name."),
		raw = sStr("Item text."),
		slot = sStr("Slot name."),
	}, {}, {
		{ cmd = "items.tooltip", id = 1, slot = "Ring 1" },
	}, {
		unsupported("no id, db+name or raw", "Items.itemOf requires one of id, db/name, or raw."),
		unsupported("unknown slot", "slot must be a slot in PoB's slots table."),
	}),
	["items.add"] = spec({
		db = S_ITEM_DB,
		name = sStr("Database item name."),
		raw = sStr("Item text."),
	}, {}, {
		{ cmd = "items.add", raw = "Rarity: RARE\nTest Ring\nGold Ring\nImplicits: 0\n+50 to maximum Life" },
	}, {
		unsupported("no db+name or raw", "items.add needs an item source."),
	}),
	["items.equip"] = spec({
		id = sNum("Build item id; id 0 empties the slot."),
		db = S_ITEM_DB,
		name = sStr("Database item name."),
		raw = sStr("Item text."),
		slot = sStr("Target slot."),
		second = sBool("Equip into the second ring/weapon slot."),
	}, {}, {
		{ cmd = "items.equip", id = 1, slot = "Ring 1" },
	}, {
		unsupported("id 0 without slot", "emptying a slot requires that slot."),
		unsupported("unknown slot", "slot must be an existing slot."),
	}),
	["items.activate"] = spec({
		slot = sStr("Flask or charm slot name."),
		on = sBool("Activate state."),
	}, { "slot", "on" }, {
		{ cmd = "items.activate", slot = "Flask 1", on = true },
	}),
	["items.weaponSet"] = spec({
		set = { anyOf = jsonArray({ sInt("Weapon set number."), sStr("Weapon set name or number.") }) },
	}, { "set" }, {
		{ cmd = "items.weaponSet", set = 1 },
	}),
	["items.delete"] = spec({
		id = sNum("Build item id to delete."),
		unused = sBool("Delete unused items."),
		all = sBool("Delete all build items."),
	}, {}, {
		{ cmd = "items.delete", unused = true },
	}, {
		unsupported("no selection", "one of id, unused or all is required."),
	}),
	["items.shared"] = spec({ file = sStr("Path to PoB Settings.xml.") }, { "file" }, {
		{ cmd = "items.shared", file = "Settings.xml" },
	}),
	["items.share"] = spec({
		file = sStr("Path to PoB Settings.xml."),
		id = sNum("Build item id."),
		db = S_ITEM_DB,
		name = sStr("Database item name."),
		raw = sStr("Item text."),
	}, { "file" }, {
		{ cmd = "items.share", file = "Settings.xml", id = 1 },
	}, {
		unsupported("missing item source", "share needs id, db+name, or raw."),
	}),
	["items.unshare"] = spec({
		file = sStr("Path to PoB Settings.xml."),
		index = sInt("Shared item index.", { minimum = 1 }),
		raw = sStr("Expected raw text guard."),
	}, { "file", "index" }, {
		{ cmd = "items.unshare", file = "Settings.xml", index = 1 },
	}, {
		unsupported("raw guard mismatch", "raw must equal the shared item at index when supplied."),
	}),
	["items.bench"] = spec({
		raw = sStr("Item text."),
		id = sNum("Build item id."),
		open = { anyOf = jsonArray({ sBool(), { type = "object", additionalProperties = true } }) },
		ui = { type = "object", additionalProperties = true },
		act = { anyOf = jsonArray({ sStr(), { type = "object", additionalProperties = true } }) },
		popup = { type = "object", additionalProperties = true },
		tip = { type = "object", additionalProperties = true },
	}),
	["items.keep"] = spec({
		raw = sStr("Item text."),
		id = sNum("Existing build item id."),
		slot = sStr("Equip slot."),
	}, { "raw" }, {
		{ cmd = "items.keep", raw = "Rarity: RARE\nTest Ring\nGold Ring\nImplicits: 0\n+50 to maximum Life", slot = "Ring 1" },
	}),
	["gameart.map"] = spec({ dir = sStr("Directory containing extracted .datc64 game tables.") }, { "dir" }, {
		{ cmd = "gameart.map", dir = "/path/to/tables" },
	}),
	["links.match"] = spec({ links = sArr(sStr("Build link."), "Links to classify.") }, { "links" }, {
		{ cmd = "links.match", links = { "https://pobb.in/example" } },
	}),
	["screen.frame"] = spec({
		width = sInt("Frame width.", { minimum = 1 }),
		height = sInt("Frame height.", { minimum = 1 }),
		x = sNum("Cursor x."),
		y = sNum("Cursor y."),
		keys = sArr(sStr("Held key or button name."), "Keys/buttons held."),
		events = sArr(sObj({
			type = sEnum({ "down", "up", "char", "wheel" }, "Event type."),
			key = sStr("Key/text."),
			double = sBool("Double click."),
			x = sNum("Cursor x."),
			y = sNum("Cursor y."),
		}, "Input event."), "Input events since the last frame."),
		time = sNum("Window clock in milliseconds.", { minimum = 0 }),
		paste = sStr("Clipboard text."),
	}),
	["uptime.set"] = spec({
		uptimes = sArr(S_UPTIME, "Uptimes; empty clears them. At most 64 states and 12 spread parts."),
	}, { "uptimes" }, {
		{ cmd = "uptime.set", uptimes = { { var = "conditionEnemyShocked", percent = 40 } } },
	}, {
		unsupported("checkbox uptime with spread", "checkbox options take percent, not spread."),
		unsupported("numeric option with percent", "numeric options take spread, not percent."),
		unsupported("spread percents not totaling 100", "each spread must total 100 (+/- 0.01)."),
		unsupported("duplicate var or more than 64 combined states", "each option once and combined state count at most 64."),
	}),
	["uptime.run"] = spec({
		states = sArr({ type = "object", additionalProperties = true, description = "One state values map from uptime.plan." }, "States to evaluate."),
	}, { "states" }, {
		{ cmd = "uptime.run", states = { { conditionEnemyShocked = true } } },
	}),
	["uptime.combine"] = spec({
		outputs = { anyOf = jsonArray({ { type = "object", additionalProperties = true }, sArr({ type = "object", additionalProperties = true }) }), description = "Outputs from uptime.run." },
	}, { "outputs" }, {
		{ cmd = "uptime.combine", outputs = { { values = { conditionEnemyShocked = true }, output = { CombinedDPS = 1 }, weight = 1 } } },
	}),
	["combat.set"] = spec({
		profile = sObj({
			preset = sStr("Combat preset id."),
			overrides = sStrMap(),
		}, "Combat profile saved with the build.", { additionalProperties = true }),
	}, { "profile" }, {
		{ cmd = "combat.set", profile = { preset = "boss" } },
	}),
	["parts.apply"] = spec({
		data = { type = "object", additionalProperties = true, description = "Parts snapshot from parts.export." },
		parts = { type = "object", additionalProperties = true, description = "Alias of data." },
		which = { anyOf = jsonArray({ sStr("Section name."), sArr(sStr("Section name."), "Sections to apply.") }), description = "Subset of parts to apply." },
	}, {}, {
		{ cmd = "parts.apply", parts = { tree = { hashList = { } } }, which = { "tree" } },
	}, {
		unsupported("neither data nor parts", "parts.apply requires a parts object."),
	}),
	["setups.save"] = spec({
		name = sStr("Setup name."),
		from = { anyOf = jsonArray({ sStr("Source setup name."), { type = "object", additionalProperties = true } }), description = "Optional source snapshot/setup." },
	}, { "name" }, {
		{ cmd = "setups.save", name = "Baseline" },
	}),
	["setups.apply"] = spec({ name = sStr("Setup name.") }, { "name" }, {
		{ cmd = "setups.apply", name = "Baseline" },
	}, {
		unsupported("unknown setup name", "errors when there is no saved setup with that name."),
	}),
	["setups.delete"] = spec({ name = sStr("Setup name.") }, { "name" }, {
		{ cmd = "setups.delete", name = "Baseline" },
	}),
	["planner.upgrades"] = spec({
		stat = sStr("Metric to rank by, default CombinedDPS."),
		budget = S_BUDGET,
		currency = sStr("Default currency for scalar costs/budgets."),
		budgetCurrency = sStr("Currency for budget, overriding currency."),
		baseCurrency = sStr("Base currency for conversion records."),
		pricingCurrency = sStr("Target currency for price comparison when no budget currency is given."),
		costCurrency = sStr("Alias of pricingCurrency."),
		source = sStr("Rate/price source label."),
		marketSource = sStr("Alias of source."),
		priceSource = sStr("Conversion rate source label."),
		observedAt = { anyOf = jsonArray({ sNum("Observation timestamp."), sStr("Observed timestamp text.") }) },
		timestamp = { anyOf = jsonArray({ sNum(), sStr() }) },
		updatedAt = { anyOf = jsonArray({ sNum(), sStr() }) },
		depth = sNum("Default conversion path depth.", { minimum = 0 }),
		league = sStr("League for observed rates."),
		rates = S_RATES,
		currencyRates = S_RATES,
		conversions = S_RATES,
		conversionRates = S_RATES,
		observedRates = S_RATES,
		constraints = S_CONSTRAINTS,
		constraintAggregation = sEnum({ "all", "average", "any" }, "Per-state constraint aggregation; defaults to constraints.aggregation or 'all'."),
		prices = S_PRICES,
		maxPoints = sInt("Maximum passive path points.", { minimum = 0 }),
		candidates = sArr(S_PLANNER_CANDIDATE, "Explicit candidates ranked alongside automatic ones unless candidatesOnly."),
		includeNodes = sBool("Include automatic node candidates, default true."),
		includeItems = sBool("Include automatic item candidates, default true."),
		includeGems = sBool("Include automatic gem candidates, default false."),
		items = sArr(S_ITEM_REF, "Extra item references to rank."),
		slot = sStr("Slot for explicit item references."),
		limit = sInt("Maximum returned rows, default 30; 0 means all.", { minimum = 0 }),
		nodeLimit = sInt("Maximum automatic node candidates to calculate, default 25.", { minimum = 0 }),
		candidatesOnly = sBool("Skip automatic candidates."),
	}, {}, {
		{
			cmd = "planner.upgrades",
			stat = "Life",
			budget = { amount = 10, currency = "exalted" },
			currency = "exalted",
			constraints = { keepResistances = true, minLife = 1200 },
			constraintAggregation = "all",
			prices = { ["id:12"] = { amount = 5, currency = "exalted" } },
			maxPoints = 3,
			candidates = {
				{ kind = "item", item = { raw = S_ITEM_INPUT_EXAMPLES.raw }, slot = "Ring 1", cost = { amount = 5, currency = "exalted" } },
				{ kind = "node", id = 57710, cost = 0 },
			},
			limit = 10,
		},
	}, {
		unsupported("gem candidates in 'candidates'", "Planner only ranks node and item candidates; use includeGems or rank.candidates for gems."),
		unsupported("constraints on gem candidates from includeGems", "resistance/defence constraints are only checked for nodes and items; gem rows get a warning."),
		unsupported("mixed currencies without observed conversion rates", "typed costs/budgets convert only with an explicit observed rate; otherwise affordability remains unknown/not comparable."),
		unsupported("negative or non-finite budget/cost/price", "budget and costs must be finite and nonnegative; rates must be finite and positive."),
	}),
	["planner.transition"] = spec({
		target = { anyOf = jsonArray({ sStr("Saved setup name."), sObj({ name = sStr("Saved setup name."), setup = sStr("Alias of name.") }, "Target selector.") }) },
	}, { "target" }, {
		{ cmd = "planner.transition", target = "Baseline" },
	}, {
		unsupported("unknown setup name", "planner.transition errors when the target setup is not saved."),
	}),
	["trade.build"] = spec({
		slot = sStr("Target slot."),
		item = { anyOf = jsonArray({ sStr("Item text."), S_ITEM_REF }) },
		raw = sStr("Item text."),
		text = sStr("Alias of raw."),
		criteria = sObj({
			league = sStr("League."),
			status = sEnum({ "online", "securable", "available", "any" }, "Listing status."),
			name = { anyOf = jsonArray({ sStr("Exact unique name."), sBool("false disables name filter.") }) },
			type = { anyOf = jsonArray({ sStr("Base type."), sBool("true uses item base type; false disables type filter.") }) },
			category = { anyOf = jsonArray({ sStr("Trade category."), sBool("false disables category.") }) },
			rarity = { anyOf = jsonArray({ sStr("Rarity option."), sBool("false disables rarity.") }) },
			foulborn = sBool("Foulborn filter."),
			ilvl = sObj({ min = sInt("Minimum item level.", { minimum = 0 }), max = sInt("Maximum item level.", { minimum = 0 }) }, "Item level range."),
			ilvlMin = sInt("Minimum item level.", { minimum = 0 }),
			ilvlMax = sInt("Maximum item level.", { minimum = 0 }),
			defences = { type = "object", additionalProperties = { anyOf = jsonArray({ sNum(), { type = "object", additionalProperties = true } }) }, description = "Defence filters (ar, ev, es, ward)." },
			includeDefences = sBool("Derive defence minimums from target item."),
			stats = sArr(sObj({
				id = sStr("Trade stat id."),
				value = { anyOf = jsonArray({ sNum("Numeric value."), { type = "object", additionalProperties = true } }) },
				min = sNum("Minimum value."),
				max = sNum("Maximum value."),
				option = { anyOf = jsonArray({ sStr(), sNum() }) },
				exact = sBool("Require exact value."),
				type = sStr("Filter type."),
				text = sStr("Display text."),
				enabled = sBool(),
			}, "Trade stat filter.", { required = jsonArray({ "id" }) }), "Explicit stat filters."),
			["not"] = sArr({ type = "object", additionalProperties = true }, "Excluded stat filters."),
			price = { anyOf = jsonArray({ sNum("Maximum price.", { minimum = 0 }), sObj({ currency = sStr("Currency option."), min = sNum("Minimum price.", { minimum = 0 }), max = sNum("Maximum price.", { minimum = 0 }) }, "Price range.") }) },
			filters = { type = "object", additionalProperties = true, description = "Raw trade API filter sections merged over generated filters." },
		}, "Trade query criteria; can be the sole target instead of item/slot."),
		league = sStr("League name, default Standard."),
		status = sEnum({ "online", "securable", "available", "any" }, "Listing status."),
		similar = { anyOf = jsonArray({ sBool("false disables similar filters; true enables default all."), sObj({
			match = sEnum({ "all", "any", "weighted", "none" }, "Similarity mode."),
			mode = sEnum({ "all", "any", "weighted", "none" }, "Alias of match."),
			exact = sBool("Exact mod values."),
			minMatches = sInt("Minimum matching mods.", { minimum = 1 }),
			count = sInt("Alias of minMatches.", { minimum = 1 }),
			weighted = sBool("Use weighted mode."),
			statWeights = { anyOf = jsonArray({ sStrMap(), sArr({ type = "object", additionalProperties = true }) }), description = "Stat id to weight map or list of stat weight entries." },
			includeDefences = sBool("Include defence minimums."),
			minWeight = sNum("Minimum weighted score."),
		}, "Similarity options.") }) },
		maxPrice = sNum("Maximum listing price.", { minimum = 0 }),
		currency = sStr("Currency for price filters, default exalted."),
		exact = sBool("Require exact mod values."),
		includeDefences = sBool("Derive defence minimums from target item."),
		statWeights = { anyOf = jsonArray({ sStrMap(), sArr({ type = "object", additionalProperties = true }) }), description = "Explicit stat weights for weighted similar search." },
		filterEdits = { anyOf = jsonArray({ sArr({ type = "object", additionalProperties = true }), { type = "object", additionalProperties = true } }), description = "Filter edits applied before query generation." },
		baseType = sBool("Include base type filter."),
		rarity = { anyOf = jsonArray({ sStr(), sBool() }) },
		queryId = sStr("Optional query id."),
	}, {}, {
		{ cmd = "trade.build", slot = "Ring 1", criteria = { rarity = "rare" }, league = "Standard", maxPrice = 5 },
	}, {
		unsupported("no item target and empty criteria", "trade.build needs slot/item/raw/text or explicit criteria."),
		unsupported("weighted similar without item target", "weighted similarity derives weights from a target item."),
		unsupported("voice/static account operations", "trade.build only builds a query; it does not perform live searches or authenticated requests."),
	}),
	["trade.simulate"] = spec({
		slot = sStr("Slot to compare listings in."),
		listings = S_LISTINGS,
		rows = sArr({ type = "object", additionalProperties = true }, "Converted listing rows alias."),
		stat = sStr("Stat to compare, default CombinedDPS."),
		constraints = S_CONSTRAINTS,
		constraintAggregation = sEnum({ "all", "average", "any" }, "Per-state constraint aggregation; defaults to constraints.aggregation or 'all'."),
		budget = S_BUDGET,
		currency = sStr("Default currency for scalar budget/listing prices."),
		budgetCurrency = sStr("Budget currency override."),
		pricingCurrency = sStr("Target currency for price comparison when no budget currency is given."),
		costCurrency = sStr("Alias of pricingCurrency."),
		baseCurrency = sStr("Base currency for conversion records."),
		source = sStr("Rate/price source label."),
		marketSource = sStr("Alias of source."),
		priceSource = sStr("Conversion rate source label."),
		observedAt = { anyOf = jsonArray({ sNum("Observation timestamp."), sStr("Observed timestamp text.") }) },
		timestamp = { anyOf = jsonArray({ sNum(), sStr() }) },
		updatedAt = { anyOf = jsonArray({ sNum(), sStr() }) },
		depth = sNum("Default conversion path depth.", { minimum = 0 }),
		rates = S_RATES,
		currencyRates = S_RATES,
		conversions = S_RATES,
		conversionRates = S_RATES,
		observedRates = S_RATES,
		league = sStr("League."),
		queryId = sStr("Query id."),
		realm = sStr("Realm."),
	}, {}, {
		{
			cmd = "trade.simulate",
			slot = "Ring 1",
			stat = "Life",
			budget = { amount = 5, currency = "exalted" },
			currency = "exalted",
			constraints = { minLife = 1000 },
			constraintAggregation = "all",
			listings = { { text = "Rarity: RARE\nTest Ring\nGold Ring\nImplicits: 0\n+50 to maximum Life", price = { amount = 3, currency = "exalted" } } },
		},
	}, {
		unsupported("mixed currencies without observed conversion rates", "listing and budget currencies convert only with an explicit observed rate; otherwise affordability stays unknown, not over/within budget."),
		unsupported("listings missing item text", "listings without text/item produce row errors rather than estimates."),
		unsupported("unknown or missing prices", "unpriced listings stay priceKnown=false and are not treated as zero cost."),
	}),
	["craft.help"] = spec({
		raw = sStr("Item text."),
		text = sStr("Alias of raw."),
		id = sNum("Build item id."),
		item = { anyOf = jsonArray({ sStr("Raw item text."), S_ITEM_REF }) },
		slot = sStr("Comparison slot."),
		stat = sStr("Stat to compare, default CombinedDPS."),
		maxOutcomes = sInt("Maximum outcome rows.", { minimum = 1 }),
		maxCandidates = sInt("Maximum candidate actions examined.", { minimum = 1 }),
	}, {}, {
		{ cmd = "craft.help", slot = "Ring 1", stat = "Life" },
	}, {
		unsupported("no item selector", "craft.help needs raw, id, item or slot."),
		unsupported("no comparison slot for item", "the item must fit or be assigned to a slot in the build."),
	}),
	["character.apply"] = spec({
		character = { type = "object", additionalProperties = true, description = "Character import payload." },
		preserve = { anyOf = jsonArray({ sBool(), sArr(sStr(), "Preserved sections."), { type = "object", additionalProperties = true } }), description = "Planned changes to preserve." },
		meta = { type = "object", additionalProperties = true, description = "Character metadata." },
	}, { "character" }, {
		{ cmd = "character.apply", character = { name = "Imported" }, preserve = true },
	}),
	["capabilities"] = spec({
		includeSchemas = sBool("Include full commandSchemas and commandSchemaDefinitions (large); default false, use schema.get for individual schemas."),
	}, {}, {
		{ cmd = "capabilities" },
		{ cmd = "capabilities", includeSchemas = true },
	}, {
		unsupported("full schemas on every capabilities call", "default capabilities is compact; request individual command schemas with schema.get or pass includeSchemas=true explicitly."),
	}),
	["schema.get"] = spec({
		name = sStr("Single engine command name."),
		names = sArr(sStr("Engine command name."), "Command names to retrieve."),
		all = sBool("Return every command schema (large)."),
		includeResponse = sBool("Include response contracts; default true."),
	}, {}, {
		{ cmd = "schema.get", name = "craft.simulate" },
		{ cmd = "schema.get", names = { "capabilities", "analysis.search" }, includeResponse = false },
	}, {
		unsupported("missing name/names/all", "schema.get needs a command name, names list or all=true."),
		unsupported("unknown command", "schema.get errors for unknown command names."),
	}),
	["build.inspect"] = spec({
		sections = sArr(sEnum({ "summary", "equipment", "skills", "trees", "sets", "configuration", "selectedSkill", "companion", "character", "stats", "parts" }, "Section name."), "Sections to include.",
			{ uniqueItems = true }),
		detail = sEnum({ "summary", "full" }, "Detail level, default summary."),
	}, {}, {
		{ cmd = "build.inspect", sections = { "summary", "equipment" }, detail = "summary" },
	}, {
		unsupported("unknown section name", "build.inspect errors listing valid sections."),
		unsupported("detail other than summary/full", "build.inspect rejects other detail values."),
	}),
	["data.search"] = spec({
		query = sStr("Case-insensitive substring to search."),
		categories = sArr(sEnum({ "skills", "supports", "passives", "uniques", "bases", "runes", "modifiers" }, "Category."), "Categories to search; aliases like skill/support/mod are accepted.",
			{ uniqueItems = true }),
		role = sEnum({ "needs", "produces", "removes", "converts" }, "Only entries with a line that mentions the query and, by its wording, needs, produces, removes a limit on or converts something. Rows then carry the matching lines."),
		unparsed = sBool("Only entries with a line mentioning the query that PoB does not turn into numbers."),
		limit = sInt("Maximum rows, default 50, capped at 200.", { minimum = 1, maximum = 200 }),
	}, { "query" }, {
		{ cmd = "data.search", query = "Fireball", categories = { "skills" }, limit = 5 },
		{ cmd = "data.search", query = "Frenzy Charge", role = "produces" },
	}, {
		unsupported("missing query or non-string", "data.search requires a string query."),
		unsupported("empty or unknown categories", "categories must be a non-empty list of valid category names."),
		unsupported("limit below 1", "data.search rejects non-positive limits; limits above 200 are capped."),
	}),
	["metrics.list"] = spec({
		skill = sStr("Skill name/id/label to check against the main skill."),
		scope = sEnum({ "all", "offense", "defense", "resources" }, "Metric scope, default all."),
	}, {}, {
		{ cmd = "metrics.list", scope = "offense" },
	}, {
		unsupported("bogus scope", "metrics.list rejects scopes outside all/offense/defense/resources."),
	}),
	["metrics.values"] = spec({
		metrics = sArr(sStr("Output field or metric id, including Minion.* or dotted paths."), "Metric ids to read.", { minItems = 1 }),
	}, { "metrics" }, {
		{ cmd = "metrics.values", metrics = { "AverageHit", "FireResist", "Minion.CombinedDPS" } },
	}, {
		unsupported("non-array metrics or non-string id", "metrics.values requires an array of string metric ids."),
		unsupported("missing metric", "missing output fields are reported in missing rather than as zero."),
	}),
	["stat.explain"] = spec({
		stat = sStr("Output stat id."),
		source = S_SOURCE_FILTER,
		detail = sEnum({ "summary", "full", "brief", "short" }, "Detail level; summary/brief/short are compact, full/default complete."),
	}, { "stat" }, {
		{ cmd = "stat.explain", stat = "FireResist", source = { slot = "Ring 1" }, detail = "summary" },
	}, {
		unsupported("empty or non-string stat", "stat.explain requires a non-empty stat string."),
		unsupported("non-object source", "source must be an object such as { slot, item, gem, passive, group }."),
		unsupported("invalid detail", "detail must be summary/full (short/brief alias summary)."),
		unsupported("stat with no structured breakdown", "supported=false and sources are raw modifiers, not a formula breakdown."),
	}),
	["rank.candidates"] = spec({
		kind = sEnum({ "item", "node", "gem" }, "Candidate kind."),
		candidates = S_RANK_CANDIDATE,
		metric = sStr("Metric to rank by."),
		stat = sStr("Alias of metric."),
		sort = sBool("Return sorted rows in addition to requested order, default true."),
		limit = sInt("Maximum returned rows.", { minimum = 1 }),
		constraints = S_CONSTRAINTS,
		constraintAggregation = sEnum({ "all", "average", "any" }, "Per-state constraint aggregation."),
		prices = S_PRICES,
		budget = sNum("Nonnegative finite budget.", { minimum = 0 }),
		maxPoints = sInt("Maximum node path points.", { minimum = 0 }),
		maxDepth = sNum("Maximum node path depth.", { minimum = 1 }),
		cluster = sBool("Include cluster nodes."),
		group = S_SKILL_GROUP,
		slot = { anyOf = jsonArray({ sInt("Gem slot index.", { minimum = 1 }), sStr("Item slot name.") }) },
		gemKind = S_GEM_KIND,
		socketKind = S_GEM_KIND,
		level = S_LEVEL,
		measure = sEnum({ "main", "group" }, "Gem measure mode."),
	}, { "kind" }, {
		{
			cmd = "rank.candidates",
			kind = "item",
			metric = "Life",
			slot = "Ring 1",
			candidates = { { raw = S_ITEM_INPUT_EXAMPLES.raw, cost = 5 } },
			prices = { ["id:1"] = 5 },
			budget = 10,
			constraints = { minLife = 1 },
			constraintAggregation = "average",
			sort = true,
			limit = 10,
		},
	}, {
		unsupported("invalid kind", "rank.candidates supports item, node and gem kinds."),
		unsupported("constraints on gem candidates", "gem ranking warns that constraints are only evaluated for node/item candidates."),
		unsupported("maxPoints on item/gem candidates", "maxPoints applies to node candidates and is ignored with a warning for items/gems."),
		unsupported("constraints with catalogued node candidates", "constraints for node catalogues require explicit candidates with node ids."),
		unsupported("negative/NaN budget, limit or maxPoints", "budget must be finite/nonnegative and limit positive."),
	}),
	["item.inspect"] = spec({
		raw = sStr("Item text."),
		text = sStr("Alias of raw item text."),
		id = sNum("Build item id."),
		slot = sStr("Equipped slot name."),
		item = { anyOf = jsonArray({ sStr("Raw item text."), S_ITEM_REF }) },
		startingState = sEnum({ "fresh", "owned" }, "Reachability starting state: a fresh base or the owned item itself."),
		initialState = sEnum({ "fresh", "owned" }, "Alias of startingState."),
		from = sEnum({ "fresh", "owned" }, "Alias of startingState."),
	}, {}, {
		{ cmd = "item.inspect", slot = "Ring 1" },
		{ cmd = "item.inspect", raw = S_ITEM_INPUT_EXAMPLES.raw, startingState = "owned" },
	}, {
		unsupported("no raw, id, item or slot", "itemFromRequest errors when no item selector is supplied."),
		unsupported("unparseable item text", "PoB's Item parser rejects text without a known base."),
		unsupported("unknown startingState", "startingState must be fresh or owned; other values fall back to fresh."),
	}),
	["craft.actions"] = spec({
		raw = sStr("Item text."),
		text = sStr("Alias of raw item text."),
		id = sNum("Build item id."),
		slot = sStr("Equipped slot name."),
		item = { anyOf = jsonArray({ sStr("Raw item text."), S_ITEM_REF }) },
		startingState = Spec.S_STARTING_STATE,
		initialState = Spec.S_INITIAL_STATE,
		from = Spec.S_STARTING_STATE,
	}, {}, {
		{ cmd = "craft.actions", slot = "Ring 1" },
		{ cmd = "craft.actions", raw = S_ITEM_INPUT_EXAMPLES.raw, startingState = "owned" },
	}, {
		unsupported("no raw, id, item or slot", "itemFromRequest errors when no item selector is supplied."),
		unsupported("monetary value claims", "actions are discovered only; currency operations without verified evidence stay marked supported=false with missingEvidence."),
		unsupported("unverified action rules as verified", "actions carry ruleStatus (verified, partially_verified, modeled_not_verified_game_odds, hypothetical_experiment, unsupported), evidence and missingEvidence."),
	}),
	["craft.simulate"] = spec({
		raw = sStr("Item text."),
		text = sStr("Alias of raw."),
		id = sNum("Build item id."),
		slot = sStr("Equipped slot."),
		item = { anyOf = jsonArray({ sStr("Raw item text."), S_ITEM_REF }) },
		action = S_CRAFT_ACTION,
		options = sObj({
			rune = sStr("Rune name."),
			runeName = sStr("Alias of rune."),
			socket = sInt("Socket index.", { minimum = 1 }),
			socketIndex = sInt("Alias of socket.", { minimum = 1 }),
			side = sEnum({ "Prefix", "Suffix" }, "Affix side."),
			essence = sStr("Essence name or metadata id."),
			essenceName = sStr("Alias of essence."),
			quality = sNum("Current quality.", { minimum = 0 }),
			targetQuality = sNum("Target quality for quality action.", { minimum = 0 }),
			rolls = { anyOf = jsonArray({ sStr(), sNum(), { type = "object", additionalProperties = sNum() } }) },
			samples = sInt("Sample count.", { minimum = 1 }),
			seed = sInt("Sampling seed."),
			maxOutcomes = sInt("Outcome cap.", { minimum = 1 }),
		}, "Action options; top-level aliases rune/socket/side/quality/targetQuality/rolls/samples/seed are also accepted.", { additionalProperties = true }),
		maxOutcomes = sInt("Maximum outcomes, default 10.", { minimum = 1 }),
		side = sEnum({ "Prefix", "Suffix" }, "Top-level side alias."),
		rune = sStr("Top-level rune alias."),
		socket = sInt("Top-level socket alias.", { minimum = 1 }),
		quality = sNum("Top-level quality alias.", { minimum = 0 }),
		targetQuality = sNum("Top-level targetQuality alias.", { minimum = 0 }),
		rolls = { anyOf = jsonArray({ sStr(), sNum(), { type = "object", additionalProperties = sNum() } }) },
		samples = sInt("Top-level samples alias.", { minimum = 1 }),
		seed = sInt("Top-level seed alias."),
		startingState = Spec.S_STARTING_STATE,
	}, { "action" }, {
		{
			cmd = "craft.simulate",
			raw = S_ITEM_INPUT_EXAMPLES.raw,
			action = { id = "rune", rune = "Desert Rune", socket = 1 },
			options = { },
			maxOutcomes = 10,
		},
	}, {
		unsupported("currency actions (transmute/alter/augment/regal/exalt/chaos/annul)", "their outcome rules are not verified for this game version and they return unsupported with missing evidence."),
		unsupported("special actions (desecrate/fracture/sanctify/corrupt/runeforge/emotion)", "their eligibility/outcome rules are not encoded in repo data; simulation reports them unsupported with missing evidence."),
		unsupported("add_affix probabilities or rolls as verified game odds", "add_affix probabilities come from PoB spawn weights and roll distributions are not modeled; results are modeled_not_verified_game_odds."),
		unsupported("quality currency quantity/increment model", "quality sets the requested target directly; material quantity and increments are not modeled."),
		unsupported("essence rules as fully verified", "essence actions are hypothetical experiments mapped from data/Essence.lua, not a verified currency rule set."),
	}),
	["craft.plan"] = spec({
		raw = sStr("Item text."),
		text = sStr("Alias of raw."),
		id = sNum("Build item id."),
		slot = sStr("Comparison slot."),
		item = { anyOf = jsonArray({ sStr("Raw item text."), S_ITEM_REF }) },
		plan = S_CRAFT_PLAN,
		steps = sArr(S_CRAFT_PLAN_STEP, "Alias of plan steps."),
		action = S_CRAFT_ACTION,
		target = S_CRAFT_TARGET,
		successCondition = S_CRAFT_TARGET,
		budget = S_BUDGET,
		prices = S_PRICES,
		stat = sStr("Calculated stat for target comparisons."),
		runs = sInt("Repeat attempts alias.", { minimum = 1 }),
		maxAttempts = sInt("Maximum repeat attempts.", { minimum = 1 }),
		options = { type = "object", additionalProperties = true, description = "Action options." },
		maxSpendStates = sInt("Spend-state cap for repeat search, default 5000.", { minimum = 1 }),
		["repeat"] = { anyOf = jsonArray({ sBool(), sInt("Attempt count.", { minimum = 1 }) }) },
		repeatUntil = { anyOf = jsonArray({ sBool(), S_CRAFT_TARGET }) },
		repeatUntilSuccess = sBool(),
		retries = { anyOf = jsonArray({ sBool(), sInt("Retry count.", { minimum = 1 }) }) },
		retry = { anyOf = jsonArray({ sBool(), sInt("Retry count.", { minimum = 1 }) }) },
		retryOnFailure = sBool(),
		side = sEnum({ "Prefix", "Suffix" }, "Top-level side option."),
		rune = sStr("Top-level rune option."),
		socket = sInt("Top-level socket option.", { minimum = 1 }),
		quality = sNum("Top-level quality option.", { minimum = 0 }),
		targetQuality = sNum("Top-level target quality.", { minimum = 0 }),
		rolls = { anyOf = jsonArray({ sStr(), sNum(), { type = "object", additionalProperties = sNum() } }) },
		samples = sInt("Sampling count.", { minimum = 1 }),
		seed = sInt("Sampling seed."),
		maxOutcomes = sInt("Outcome cap.", { minimum = 1 }),
		essence = sStr("Top-level essence option."),
		essenceName = sStr("Alias of essence."),
		startingState = Spec.S_STARTING_STATE,
		initialState = Spec.S_INITIAL_STATE,
		from = Spec.S_STARTING_STATE,
		observed = { anyOf = jsonArray({ sStr("Observed raw item text."), Spec.S_GENERIC_OBJECT }), description = "Confirmed observation/result from item.observe used to continue planning from the observed state." },
		currency = sStr("Default currency."),
		defaultCurrency = sStr("Default currency."),
		priceCurrency = sStr("Price currency."),
		budgetCurrency = sStr("Budget currency."),
		costCurrency = sStr("Cost currency."),
		baseCurrency = sStr("Base currency for conversion records."),
		targetCurrency = sStr("Currency totals resolve into."),
		source = sStr("Conversion rate source."),
		observedAt = { anyOf = jsonArray({ sNum(), sStr() }) },
		timestamp = { anyOf = jsonArray({ sNum(), sStr() }) },
		updatedAt = { anyOf = jsonArray({ sNum(), sStr() }) },
		depth = sNum("Conversion path depth.", { minimum = 0 }),
		league = sStr("League for observed rates."),
		rates = S_RATES,
		currencyRates = S_RATES,
		conversions = S_RATES,
		conversionRates = S_RATES,
		observedRates = S_RATES,
		baseCost = S_PRICE_VALUE,
		baseCostCurrency = sStr("Currency for baseCost."),
		resetCost = S_PRICE_VALUE,
		resetCostCurrency = sStr("Currency for resetCost."),
		salvage = S_PRICE_VALUE,
		resale = S_PRICE_VALUE,
		salvagePrice = S_PRICE_VALUE,
		resalePrice = S_PRICE_VALUE,
	}, {}, {
		{
			cmd = "craft.plan",
			raw = S_ITEM_INPUT_EXAMPLES.raw,
			slot = "Ring 1",
			plan = {
				steps = {
					{ id = "quality", targetQuality = 20 },
					{ id = "add_affix", side = "Prefix" },
					{ id = "rune", rune = "Desert Rune", socket = 1 },
				},
				baseCost = { amount = 1, currency = "exalted" },
				resetCost = { amount = 1, currency = "exalted" },
				salvage = { amount = 2, currency = "exalted" },
				maxSpendStates = 500,
			},
			target = { all = { { rune = "Desert Rune" }, { quality = 20 } } },
			budget = { amount = 10, currency = "exalted" },
			prices = { ["Desert Rune"] = { amount = 1, currency = "exalted" }, currency = "exalted" },
			stat = "Life",
			runs = 1,
		},
	}, {
		unsupported("unknown plan/step keys", "validatePlanKeys rejects any key outside the advertised set, before evaluation."),
		unsupported("plan with no steps or action", "craft.plan errors without a supplied step sequence or action."),
		unsupported("negative, NaN or non-finite budget/cost/price", "budget and costs must be finite and nonnegative."),
		unsupported("unverified currency/special actions", "currency and special action ids return unsupported with their missing evidence; they are not treated as verified outcomes."),
		unsupported("mixed currencies without observed conversion rates", "costs remain costKnown=false/not comparable when currencies differ without rates; typed prices keep provenance but do not invent conversion."),
		unsupported("add_affix odds or roll distributions as verified game rules", "add_affix uses PoB spawn weights and is marked modeled/unverified; roll distribution is not modeled."),
		unsupported("essence outcomes as verified crafting rules", "essence actions are hypothetical experiments mapped from data/Essence.lua."),
		unsupported("resale/salvage subtracted from material costs", "resale/salvage estimates are reported separately in resaleEstimates and never reduce material cost."),
		unsupported("probability bounds/percentiles as unconditional when truncated", "probabilityBounds/costStatistics/omittedOutcomes expose truncation scope and denominators; samplingError is separate from unverified rule assumptions."),
	}, {
		defs = {
			craftTarget = CRAFT_TARGET,
			craftAction = S_CRAFT_ACTION,
			craftPlan = S_CRAFT_PLAN,
			craftPlanStep = S_CRAFT_PLAN_STEP,
		},
	}),
	["craft.quote"] = spec({
		raw = sStr("Item text."),
		text = sStr("Alias of raw item text."),
		id = sNum("Build item id."),
		slot = sStr("Comparison slot."),
		item = { anyOf = jsonArray({ sStr("Raw item text."), S_ITEM_REF }) },
		startingState = Spec.S_STARTING_STATE,
		initialState = Spec.S_INITIAL_STATE,
		from = Spec.S_STARTING_STATE,
		observed = { anyOf = jsonArray({ sStr("Observed raw item text."), Spec.S_GENERIC_OBJECT }), description = "Observed/confirmed item state to quote from." },
		base = { anyOf = jsonArray({
			sStr("Fresh base name."),
			sObj({
				name = sStr("Base name."),
				base = sStr("Alias of name."),
				baseName = sStr("Alias of name."),
				type = sStr("Alias of name."),
				baseType = sStr("Alias of name."),
				rarity = sEnum({ "NORMAL", "MAGIC", "RARE" }, "Fresh base rarity."),
				itemLevel = sInt("Fresh base item level.", { minimum = 0 }),
				quality = sNum("Fresh base quality.", { minimum = 0 }),
			}, "Fresh base selector."),
		}), description = "Fresh base selector when no raw/text/item/slot item is supplied." },
		baseName = sStr("Fresh base name alias."),
		baseType = sStr("Fresh base name alias."),
		rarity = sEnum({ "NORMAL", "MAGIC", "RARE" }, "Fresh base rarity."),
		itemLevel = sInt("Fresh base item level.", { minimum = 0 }),
		baseQuality = sNum("Fresh base quality.", { minimum = 0 }),
		route = S_QUOTE_ROUTE,
		steps = sArr(S_CRAFT_PLAN_STEP, "Alias of route steps."),
		prices = S_PRICES,
		basePrice = S_PRICE_VALUE,
		baseCost = S_PRICE_VALUE,
		baseItemCost = S_PRICE_VALUE,
		attempts = sInt("Number of attempts priced, default 1.", { minimum = 1 }),
		retries = sInt("Alias of attempts: total attempts priced.", { minimum = 1 }),
		buy = S_PRICE_VALUE,
		buyPrice = S_PRICE_VALUE,
		buyCost = S_PRICE_VALUE,
		outcomes = sArr(S_QUOTE_OUTCOME, "Caller-supplied possible outcome items evaluated through PoB in the target slot."),
		stat = sStr("Calculated stat for outcome evaluation, default CombinedDPS."),
		metric = sStr("Alias of stat."),
		options = { type = "object", additionalProperties = true, description = "Action options." },
		side = sEnum({ "Prefix", "Suffix" }, "Top-level side option."),
		rune = sStr("Top-level rune option."),
		runeName = sStr("Alias of rune."),
		socket = sInt("Top-level socket option.", { minimum = 1 }),
		socketIndex = sInt("Alias of socket.", { minimum = 1 }),
		quality = sNum("Top-level action quality option.", { minimum = 0 }),
		targetQuality = sNum("Top-level target quality option.", { minimum = 0 }),
		essence = sStr("Top-level essence option."),
		essenceName = sStr("Alias of essence."),
		node = sStr("Notable node name/id for anoint."),
		nodeId = sStr("Notable node id for anoint."),
		notable = sStr("Alias of node/notable for anoint."),
		notableId = sStr("Alias of nodeId."),
		notableName = sStr("Alias of node name."),
		allocates = sStr("Alias for the notable anoint target."),
		enchantSlot = sInt("Anoint enchant slot index.", { minimum = 1 }),
		anointSlot = sInt("Alias of enchantSlot.", { minimum = 1 }),
		rolls = { anyOf = jsonArray({ sStr(), sNum(), { type = "object", additionalProperties = sNum() } }) },
		samples = sInt("Sampling count.", { minimum = 1 }),
		seed = sInt("Sampling seed."),
		maxOutcomes = sInt("Outcome cap.", { minimum = 1 }),
		material = { anyOf = jsonArray({ sBool(), sStr(), Spec.S_GENERIC_OBJECT }) },
		currency = sStr("Default currency."),
		defaultCurrency = sStr("Default currency alias."),
		priceCurrency = sStr("Price currency."),
		costCurrency = sStr("Cost currency."),
		baseCurrency = sStr("Base currency for conversion records."),
		targetCurrency = sStr("Currency totals resolve into."),
		source = sStr("Conversion rate source."),
		observedAt = { anyOf = jsonArray({ sNum(), sStr() }) },
		timestamp = { anyOf = jsonArray({ sNum(), sStr() }) },
		updatedAt = { anyOf = jsonArray({ sNum(), sStr() }) },
		depth = sNum("Conversion path depth.", { minimum = 0 }),
		league = sStr("League for observed rates."),
		rates = S_RATES,
		currencyRates = S_RATES,
		conversions = S_RATES,
		conversionRates = S_RATES,
		observedRates = S_RATES,
	}, {}, {
		{
			cmd = "craft.quote",
			raw = S_ITEM_INPUT_EXAMPLES.raw,
			slot = "Ring 1",
			route = { { id = "quality", targetQuality = 20 } },
			prices = { ["Armourer's Scrap"] = { amount = 1, currency = "exalted" } },
			basePrice = { amount = 2, currency = "exalted" },
			attempts = 2,
			buyPrice = { amount = 6, currency = "exalted" },
			outcomes = { S_ITEM_INPUT_EXAMPLES.raw },
			stat = "Life",
		},
	}, {
		unsupported("success probabilities, expected cost per success, percentiles, spend distributions or expected-success estimates", "the lightweight quote does not report them; only supplied route validity, material/base pricing, specified attempt costs, buy-price comparison and supplied outcome evaluation are returned."),
		unsupported("unknown prices or unknown material quantities as zero", "missing/unknown prices and unknown material quantities keep costKnown=false with unknownReasons; no default price is invented."),
		unsupported("specified attempts as guaranteed outcomes", "N attempts are priced as N repetitions of the route; outcomeGuaranteed=false and guaranteeNote state that no outcome is guaranteed."),
		unsupported("automatic route search or policy search", "the caller supplies route/steps; no search, policy or prescribed workflow is performed."),
		unsupported("mixed currencies without observed conversion rates", "buy comparison stays comparable=false and cheaper=null with reasons unless currencies match or caller-supplied observed rates convert them."),
		unsupported("illegal or unsupported steps as legal", "each step reports legal/supported, reasons, evidence and missingEvidence; illegal/unsupported steps make the route invalid and total cost unknown."),
	}, {
		defs = {
			craftAction = S_CRAFT_ACTION,
			craftPlanStep = S_CRAFT_PLAN_STEP,
		},
	}),
	["craft.transitions"] = spec({
		raw = sStr("Item text."),
		text = sStr("Alias of raw."),
		id = sNum("Build item id."),
		slot = sStr("Equipped slot."),
		item = { anyOf = jsonArray({ sStr("Raw item text."), S_ITEM_REF }) },
		startingState = Spec.S_STARTING_STATE,
		initialState = Spec.S_INITIAL_STATE,
		from = Spec.S_STARTING_STATE,
		observed = { anyOf = jsonArray({ sStr(), Spec.S_GENERIC_OBJECT }), description = "Observed/confirmed state for continuation." },
		maxStates = sInt("Maximum states in graph.", { minimum = 1 }),
		maxDepth = sInt("Maximum graph depth.", { minimum = 1 }),
		maxSteps = sInt("Alias of maxDepth.", { minimum = 1 }),
		maxOutcomes = sInt("Maximum outcomes per action.", { minimum = 1 }),
		maxTransitions = sInt("Maximum transitions.", { minimum = 1 }),
		maxRuneChoices = sInt("Maximum rune choices modeled.", { minimum = 1 }),
	}, {}, {
		{ cmd = "craft.transitions", raw = S_ITEM_INPUT_EXAMPLES.raw, maxStates = 5, maxDepth = 1, maxOutcomes = 1, maxRuneChoices = 1 },
	}, {
		unsupported("unverified currency operations", "the graph omits unsupported currency actions and reports them in unsupported."),
		unsupported("truncated outcomes/states", "coverage reports truncation and remainingProbability is scoped to its state/action distribution."),
	}),
	["craft.routes"] = spec({
		raw = sStr("Item text."),
		text = sStr("Alias of raw."),
		id = sNum("Build item id."),
		slot = sStr("Comparison slot."),
		item = { anyOf = jsonArray({ sStr("Raw item text."), S_ITEM_REF }) },
		startingState = Spec.S_STARTING_STATE,
		initialState = Spec.S_INITIAL_STATE,
		from = Spec.S_STARTING_STATE,
		observed = { anyOf = jsonArray({ sStr(), Spec.S_GENERIC_OBJECT }), description = "Observed/confirmed state for continuation." },
		target = S_CRAFT_TARGET,
		maxSteps = sInt("Maximum route steps, default 3.", { minimum = 0 }),
		budget = S_BUDGET,
		prices = S_PRICES,
		maxRoutes = sInt("Maximum returned routes, default 20.", { minimum = 1 }),
		maxStates = sInt("Maximum graph states.", { minimum = 1 }),
		maxOutcomes = sInt("Maximum outcomes per action.", { minimum = 1 }),
		maxTransitions = sInt("Maximum transitions.", { minimum = 1 }),
		maxRuneChoices = sInt("Maximum rune choices.", { minimum = 1 }),
		stat = sStr("Calculated stat for target comparisons."),
		currency = sStr("Default currency."),
		defaultCurrency = sStr("Default currency alias."),
		priceCurrency = sStr("Price currency."),
		budgetCurrency = sStr("Budget currency."),
		baseCurrency = sStr("Base currency for conversion records."),
		targetCurrency = sStr("Currency totals resolve into."),
		source = sStr("Conversion rate source."),
		rates = S_RATES,
		currencyRates = S_RATES,
		conversions = S_RATES,
		conversionRates = S_RATES,
		observedRates = S_RATES,
		salvage = S_PRICE_VALUE,
		resale = S_PRICE_VALUE,
		salvagePrice = S_PRICE_VALUE,
		resalePrice = S_PRICE_VALUE,
	}, {}, {
		{
			cmd = "craft.routes",
			raw = S_ITEM_INPUT_EXAMPLES.raw,
			slot = "Ring 1",
			target = { rune = "Desert Rune" },
			maxSteps = 2,
			budget = 10,
			prices = { ["Desert Rune"] = 1 },
		},
	}, {
		unsupported("unknown price with budget", "routes without priced costs report costKnown=false; affordability stays unknown rather than proven."),
		unsupported("unverified currency operations", "routes cover quality, rune and modeled add_affix only."),
		unsupported("truncated graph mass as total success probability", "truncated outcome mass is scoped to its state/action distribution; route coverage reports limits."),
	}, {
		defs = { craftTarget = CRAFT_TARGET, craftAction = S_CRAFT_ACTION },
	}),
	["item.observe"] = spec({
		previous = { anyOf = jsonArray({ sStr("Previous raw item text."), S_ITEM_SELECTOR }) },
		previousRaw = sStr("Previous item text alias."),
		previousText = sStr("Previous item text alias."),
		slot = sStr("Slot whose current item is the previous item."),
		raw = sStr("Fresh observed item text."),
		text = sStr("Alias of raw."),
		listing = { anyOf = jsonArray({ sStr("Listing text."), sObj({ raw = sStr(), text = sStr(), item = { anyOf = jsonArray({ sStr(), { type = "object" } }) }, rarity = sStr(), name = sStr(), title = sStr(), base = sStr(), baseName = sStr(), type = sStr() }, "Listing header/item fields.") }) },
		predictedChanges = Spec.S_ANY,
		predicted = Spec.S_ANY,
		prediction = Spec.S_ANY,
		expectedChanges = Spec.S_ANY,
		expected = Spec.S_ANY,
		planPrediction = Spec.S_ANY,
		plan = { type = "object", additionalProperties = true, description = "Plan metadata that may carry predictedChanges/prediction/expectedChanges/expected." },
	}, {}, {
		{ cmd = "item.observe", slot = "Ring 1", raw = S_ITEM_INPUT_EXAMPLES.raw },
		{
			cmd = "item.observe",
			slot = "Ring 1",
			raw = S_ITEM_INPUT_EXAMPLES.raw,
			predictedChanges = { { field = "quality", after = 20 } },
		},
	}, {
		unsupported("listing with header only", "missing modifier text remains uncertain and no affix removal is asserted."),
		unsupported("no fresh raw/text/listing", "item.observe needs fresh observed item text."),
	}),
	["trade.listings"] = spec({
		listings = S_LISTINGS,
		league = sStr("League override."),
		queryId = sStr("Query id."),
		realm = sStr("Realm."),
	}, { "listings" }, {
		{ cmd = "trade.listings", listings = { result = { { item = { typeLine = "Gold Ring", explicitMods = { { description = "+80 to maximum Life" } } }, listing = { price = { amount = 1, currency = "exalted" }, account = { name = "seller" }, indexed = "2026-12-22T00:00:00Z", stash = { name = "Stash", x = 1, y = 2 }, whisper = "buy" } } } } },
	}, {
		unsupported("empty listings", "trade.listings requires non-empty entries."),
		unsupported("invalid JSON string", "listings string must decode to JSON."),
		unsupported("untradeable/live availability guarantees", "converted rows preserve account/indexed/stash/whisper/listingLink and availability fields; live market availability is not verified here."),
		unsupported("unknown listing prices as zero", "listings with no price stay priceKnown=false/unpriced=true with missing.price and warnings."),
	}),
	["resources.owned"] = spec({
		items = { anyOf = jsonArray({ { type = "object", additionalProperties = true }, sArr({ type = "object", additionalProperties = true }) }), description = "Owned item entries or currency entries." },
		stash = { type = "object", additionalProperties = true, description = "Supplied stash snapshot." },
		inventory = { type = "object", additionalProperties = true, description = "Supplied inventory snapshot." },
		currency = { type = "object", additionalProperties = { anyOf = jsonArray({ sNum(), { type = "object", additionalProperties = true } }) }, description = "Currency name to amount or {amount, known}." },
		sharedItems = { anyOf = jsonArray({ { type = "object", additionalProperties = true }, sArr({ type = "object", additionalProperties = true }) }), description = "Shared item texts." },
		sharedFile = sStr("Path to PoB Settings.xml shared items."),
	}, {}, {
		{ cmd = "resources.owned", currency = { exalted = 10 }, items = { { raw = S_ITEM_INPUT_EXAMPLES.raw } } },
	}, {
		unsupported("live stash/inventory/currency APIs", "Lua only inspects supplied snapshots and explicit imports; no live account connection exists."),
		unsupported("unknown currency without known=false", "known=false marks unknown counts; they are not valued or summed."),
		unsupported("sharedFile unreadable", "the file error is reported in warnings/limits."),
	}),
	["analysis.sensitivity"] = spec({
		property = sStr("Property key (life, damage, config:<var>, skillLevel, itemMod) or configuration var."),
		operation = { anyOf = jsonArray({ sStr("Property/var."), sObj({ property = sStr(), kind = sStr(), var = sStr(), mod = sStr(), rawTemplate = sStr(), baseRaw = sStr(), baseItem = S_ITEM_REF, group = sInt(), slot = { anyOf = jsonArray({ sStr(), sInt() }) }, settings = S_SETTINGS }, "Structured operation descriptor.") }) },
		var = sStr("Configuration option name."),
		mod = sStr("Modifier template containing {value}."),
		rawTemplate = sStr("Full item text template containing {value}."),
		baseRaw = sStr("Base item text for hypothetical replacement."),
		baseItem = S_ITEM_REF,
		group = sInt("Gem group index.", { minimum = 1 }),
		slot = { anyOf = jsonArray({ sStr("Item slot."), sInt("Gem slot index.", { minimum = 1 }) }) },
		values = sArr({ anyOf = jsonArray({ sNum("Sample value."), sStr("Configuration value.") }) }, "Sample values to evaluate.", { minItems = 1 }),
		stat = sStr("Metric to sample, default CombinedDPS."),
		settings = S_SETTINGS,
	}, { "values" }, {
		{ cmd = "analysis.sensitivity", property = "life", values = { 10, 20 }, stat = "CombinedDPS" },
	}, {
		unsupported("unknown property", "sensitivity errors listing supported properties/config/skillLevel/itemMod."),
		unsupported("empty values", "values must be a non-empty numeric/config list."),
		unsupported("template without {value}", "mod/rawTemplate must contain the {value} placeholder."),
		unsupported("no generic base for item slot", "item sensitivity needs baseItem, baseRaw or rawTemplate for slots without a generic base."),
		unsupported("settings.operations inside settings", "operations are rejected inside settings."),
	}),
	["analysis.breakpoints"] = spec({
		property = sStr("Property key or configuration var."),
		operation = { anyOf = jsonArray({ sStr(), { type = "object", additionalProperties = true } }) },
		var = sStr("Configuration option name."),
		mod = sStr("Modifier template containing {value}."),
		rawTemplate = sStr("Item text template containing {value}."),
		baseRaw = sStr("Base item text."),
		baseItem = S_ITEM_REF,
		group = sInt("Gem group index."),
		slot = { anyOf = jsonArray({ sStr(), sInt() }) },
		values = sArr({ anyOf = jsonArray({ sNum(), sStr() }) }, "Sample values.", { minItems = 1 }),
		stat = sStr("Metric."),
		settings = S_SETTINGS,
		minDelta = sNum("Minimum slope change magnitude.", { minimum = 0 }),
		tolerance = sNum("Relative slope tolerance, default 0.15.", { minimum = 0 }),
		minChange = sNum("Absolute metric change floor.", { minimum = 0 }),
	}, { "values" }, {
		{ cmd = "analysis.breakpoints", property = "life", values = { 0, 50, 100 }, stat = "TotalEHP", tolerance = 0.15 },
	}, {
		unsupported("fewer than two samples", "breakpoint inference requires at least two sample values."),
		unsupported("same property/template restrictions as analysis.sensitivity", "unknown properties, missing {value}, or unbounded item bases fail."),
	}),
	["analysis.search"] = spec({
		candidates = S_ANALYSIS_CANDIDATES,
		locked = { anyOf = jsonArray({ sArr(sStr("Locked category."), "Locked categories."), { type = "object", additionalProperties = sBool(), description = "Category name to locked boolean map." } }), description = "Categories to exclude from search." },
		pointLimit = sNum("Maximum passive point spend.", { minimum = 0 }),
		budget = S_BUDGET,
		currency = sStr("Budget/price currency."),
		currencyRates = S_RATES,
		conversionRates = S_RATES,
		prices = S_PRICES,
		objectives = { anyOf = jsonArray({ sStr("Metric id."), sArr({ anyOf = jsonArray({ sStr(), sObj({ stat = sStr(), id = sStr(), name = sStr(), label = sStr() }, "Objective descriptor.") }) }, "Objective ids.") }), description = "Objective metric ids, default CombinedDPS." },
		stat = sStr("Single objective alias."),
		constraints = S_CONSTRAINTS,
		requireConstraints = sBool("Drop packages that fail constraints instead of returning them with constraintSatisfied=false."),
		limit = sInt("Maximum packages returned.", { minimum = 1 }),
		settings = S_SETTINGS,
		maxEvaluations = sInt("Maximum package evaluations, default 50, max 500.", { minimum = 1, maximum = 500 }),
		maxExamined = sInt("Maximum candidates examined, default maxEvaluations*5, max 5000.", { minimum = 1, maximum = 5000 }),
		maxOperations = sInt("Maximum combined operations per package.", { minimum = 0 }),
	}, {}, {
		{
			cmd = "analysis.search",
			candidates = {
				items = { { raw = S_ITEM_INPUT_EXAMPLES.raw, slot = "Ring 1", cost = 5, currency = "exalted" } },
				nodes = { { id = 57710, points = 1 } },
				settings = { { var = "conditionFullLife", value = true } },
			},
			objectives = { "CombinedDPS", "Life" },
			constraints = { minLife = 1, keepResistances = true },
			requireConstraints = true,
			budget = { amount = 10, currency = "exalted" },
			currencyRates = { { from = "exalted", to = "divine", rate = 0.2, source = "observed-fixture" } },
			prices = { ["id:12"] = { amount = 5, currency = "exalted" } },
			limit = 10,
		},
	}, {
		unsupported("settings.uptimes inside candidates.settings", "uptimes are a scenario, not a single setting candidate; pass request.settings instead."),
		unsupported("mixed currencies without conversion rates", "costs/budget in different currencies stay conditional/not comparable; supply observed currencyRates."),
		unsupported("unknown candidate kind or invalid operation", "unknown items/gems/nodes are skipped with warnings; settings.operations is rejected."),
		unsupported("negative/NaN budget, prices or limits", "numeric inputs must be finite and nonnegative; limit must be a positive integer."),
		unsupported("requireConstraints without constraints", "requireConstraints only filters when request.constraints is supplied."),
	}),
	["analysis.replay"] = spec({
		operations = sArr(S_OPERATION, "Replay operations from a returned package.replay.operations list."),
		replay = sObj({
			operations = sArr(S_OPERATION, "Replay operations."),
			objectives = { anyOf = jsonArray({ sStr("Objective metric id."), sArr(Spec.S_ANY, "Objective descriptors or ids.") }) },
			budget = S_BUDGET,
			budgetCurrency = sStr("Budget currency."),
			currency = sStr("Currency alias."),
			currencyRates = S_RATES,
			conversionRates = S_RATES,
			constraints = S_CONSTRAINTS,
		}, "Replay block returned by analysis.search.", { additionalProperties = true }),
		package = { anyOf = jsonArray({ Spec.S_GENERIC_OBJECT, sObj({ replay = Spec.S_GENERIC_OBJECT }, "Package with replay block.") }), description = "Package object whose replay block (or operations) is replayed." },
		objectives = { anyOf = jsonArray({ sStr("Objective metric id."), sArr(Spec.S_ANY, "Objective descriptors or ids.") }) },
		metric = sStr("Single metric alias when objectives are omitted."),
		stat = sStr("Alias of metric."),
		budget = S_BUDGET,
		currency = sStr("Budget currency override."),
		budgetCurrency = sStr("Alias of currency."),
		currencyRates = S_RATES,
		conversionRates = S_RATES,
		constraints = S_CONSTRAINTS,
	}, {}, {
		{
			cmd = "analysis.replay",
			operations = {
				{ kind = "items", raw = S_ITEM_INPUT_EXAMPLES.raw, slot = "Ring 1", cost = 5, currency = "exalted" },
				{ kind = "node", nodeId = 57710, cost = 1, currency = "exalted" },
			},
			objectives = { "Life", "CombinedDPS" },
			budget = { amount = 10, currency = "exalted" },
			currencyRates = { { from = "exalted", to = "divine", rate = 0.2, source = "observed-fixture" } },
			constraints = { minLife = 1 },
		},
		{ cmd = "analysis.replay", replay = { operations = { { kind = "node", nodeId = 57710 } }, objectives = { "Life" } } },
	}, {
		unsupported("missing operations", "analysis.replay errors without operations or a package/replay object carrying them."),
		unsupported("unknown operation kind/node/gem/item reference", "replay errors on operations that cannot be reconstructed on this build."),
		unsupported("unknown or excluded starting state", "replay recalculates on the current build; use isolated experiments for a different baseline."),
		unsupported("mixed currencies without observed rates", "cost/withinBudget stay unknown (nil) when currencies differ without currencyRates."),
	}),
	["analysis.encounter"] = spec({
		duration = sNum("Encounter duration in seconds.", { exclusiveMinimum = 0 }),
		actions = S_ACTION_ITEM,
		enemy = S_ENEMY,
		assumptions = sObj({
			incomingHits = sArr(sObj({ time = sNum("Hit time in seconds.", { minimum = 0 }), amount = sNum("Damage amount.", { minimum = 0 }), type = sStr("Damage type.") }, "Incoming hit.", { additionalProperties = true }), "Incoming hit assumptions."),
		}, "Encounter assumptions.", { additionalProperties = true }),
		incomingHits = sArr(sObj({ time = sNum("Hit time in seconds.", { minimum = 0 }), amount = sNum("Damage amount.", { minimum = 0 }), type = sStr("Damage type.") }, "Incoming hit.", { additionalProperties = true }), "Incoming hit assumptions."),
		resources = sObj({ life = sNum("Starting life.", { minimum = 0 }), mana = sNum("Starting mana.", { minimum = 0 }), energyShield = sNum("Starting energy shield.", { minimum = 0 }), glory = sNum("Starting Glory.", { minimum = 0 }), maxGlory = sNum("Maximum Glory.", { minimum = 0 }), monsterPower = sNum("Caller-supplied Monster Power alias.", { minimum = 0 }) }, "Starting resource overrides; applied to both approximate and executable timelines."),
		initialGlory = sNum("Starting Glory alias.", { minimum = 0 }),
		glory = sNum("Starting Glory alias.", { minimum = 0 }),
		maxGlory = sNum("Maximum Glory alias.", { minimum = 0 }),
		monsterPower = sNum("Caller-supplied Monster Power for Glory generation; default PoB unique-enemy power 20.", { minimum = 0 }),
		enemyRarity = sEnum({ "normal", "magic", "rare", "unique" }, "Enemy rarity for rare/unique trigger validation (alias of enemy.rarity)."),
		enemyStunDuration = sNum("Caller-supplied heavy-stun window duration override in seconds.", { minimum = 0 }),
		settings = S_SETTINGS,
		step = sNum("Approximate timeline resolution in seconds.", { exclusiveMinimum = 0 }),
		executionStep = sNum("Executable timeline grid resolution in seconds.", { exclusiveMinimum = 0 }),
		maxSegments = sInt("Maximum timeline segments, default 100.", { minimum = 1 }),
	}, { "duration", "actions" }, {
		{
			cmd = "analysis.encounter",
			duration = 10,
			actions = { { skill = "Fireball", at = 0, duration = 2.5, count = 4 } },
			enemy = { preset = "boss" },
			assumptions = { incomingHits = { { time = 5, amount = 500, type = "fire" } } },
		},
		{
			cmd = "analysis.encounter",
			duration = 6,
			enemy = { rarity = "rare" },
			initialGlory = 20,
			maxGlory = 100,
			monsterPower = 20,
			resources = { mana = 400 },
			actions = {
				{ skill = "Fireball", at = 0, duration = 1, occupancy = 0.5, hits = 4, heavyStun = true, name = "stun" },
				{ skill = "Anchor Drop", duration = 2, occupancy = 0.5, triggeredBy = "heavy_stun", name = "anchor" },
			},
		},
	}, {
		unsupported("enemy AI, movement, distance, crowd control, stacking and phases", "the approximate timeline is assembled from caller timings; executable evaluation resolves actions on events but still does not simulate enemy AI."),
		unsupported("overlapping actions not executable together", "overlapping intervals are validated against cited occupancy/cooldowns/resources and failed actions are excluded from executableTimeline/executableTotals while approximate totals remain separate."),
		unsupported("incoming mitigation derived from PoB defences", "supplied hit amounts are deducted as unmitigated approximations."),
		unsupported("missing or non-positive duration / non-list actions", "encounter requires positive duration and an actions list."),
		unsupported("unsupported mechanics or caller assumptions", "mechanics without evidence and non-incomingHits assumptions are listed in unsupported/assumed rather than validated."),
		unsupported("caller multipliers/hitMultipliers/ramps claimed as validated", "they affect computed values but are listed in assumed/unsupported and make timelineValidation.validated/executableTotals.validated false."),
		unsupported("heavy-stun buildup decay, multi-target poise and automatic companion scheduling", "buildup accumulates per hit from PoB HeavyStunBuildupAvg without decay; Squire actions are only evaluated when referenced explicitly."),
	}),
	["analysis.uncertainty"] = spec({
		inputs = sArr(S_UNCERTAINTY_INPUT, "Uncertain inputs; at least one required.", { minItems = 1 }),
		candidates = sArr(S_UNCERTAINTY_CANDIDATE, "Alternative candidates to evaluate across scenarios."),
		operations = sArr(S_OPERATION, "Candidate operations; creates baseline vs candidate when candidates is omitted."),
		metric = sStr("Metric to evaluate, default CombinedDPS."),
		stat = sStr("Alias of metric."),
		samples = sInt("Number of sampled scenarios, default 24, capped 1..128.", { minimum = 1, maximum = 128 }),
		seed = sInt("Deterministic LCG seed, default 1234567."),
		settings = S_SETTINGS,
		threshold = sNum("Metric threshold for probability summaries."),
		metricThreshold = sNum("Alias of threshold."),
	}, { "inputs" }, {
		{
			cmd = "analysis.uncertainty",
			metric = "CombinedDPS",
			inputs = {
				{ name = "lifeRoll", values = { { value = 40, weight = 0.5 }, { value = 60, weight = 0.5 } } },
				{ name = "price", distribution = { type = "uniform", min = 1, max = 5 } },
			},
			candidates = {
				{ id = "base", name = "Baseline" },
				{ id = "ring", name = "Ring swap", operations = { { kind = "item", raw = S_ITEM_INPUT_EXAMPLES.raw, slot = "Ring 1" } } },
			},
			samples = 16,
			seed = 42,
		},
	}, {
		unsupported("unsupported distribution kinds (normal, triangular, beta, ...)", "only uniform, discrete and constant/fixed distributions are supported."),
		unsupported("missing values/range/distribution", "each uncertainty input needs one source of values."),
		unsupported("more than 128 samples", "sampling count is capped at 128; discrete cartesian enumeration applies only under its product limit."),
		unsupported("candidate operations with unknown kinds", "unknown operation kinds are ignored; item/gem candidates that fail to resolve are reported in warnings."),
	}, {
		defs = { uncertaintyInput = S_UNCERTAINTY_INPUT, uncertaintyCandidate = S_UNCERTAINTY_CANDIDATE },
	}),
	["knowledge.mechanic_support"] = spec({
		mechanic = sStr("Mechanic name."),
		text = sStr("Mechanic description or modifier text."),
	}, {}, {
		{ cmd = "knowledge.mechanic_support", mechanic = "stun" },
	}, {
		unsupported("empty mechanic and text", "mechanic_support requires a query."),
		unsupported("no matching record as proven unsupported", "an unmatched query is reported as unknown with its raw support facts, not proven unsupported."),
	}),
	["knowledge.patch_impact"] = spec({
		baseline = S_PATCH_RECORD,
		base = S_PATCH_RECORD,
		changes = S_PATCH_RECORD,
		snapshot = S_PATCH_RECORD,
		stat = sStr("Single metric."),
		metrics = sArr(sStr("Metric id."), "Metrics to compare.", { minItems = 1 }),
	}, {}, {
		{
			cmd = "knowledge.patch_impact",
			baseline = { name = "before", stats = { CombinedDPS = 100 }, version = { gameVersion = "1.0" } },
			changes = { name = "after", stats = { CombinedDPS = 110 }, version = { gameVersion = "1.0" }, parts = { } },
			metrics = { "CombinedDPS", "Life" },
		},
	}, {
		unsupported("workspace snapshot id string", "Lua cannot resolve host workspace snapshots; host must load it and pass baseline/changes or inline records."),
		unsupported("disconnected baseline/changes with no snapshot", "no comparison is available without supplied records or snapshot parts."),
		unsupported("attributing changes to specific code/data without demonstration", "reported diffs are numerical evidence, not code-attribution claims."),
	}),
	["knowledge.compare_versions"] = spec({
		snapshot = S_PATCH_RECORD,
		revisions = sArr(S_REVISION_RECORD, "Supplied result records or revision references to compare."),
		engines = sArr(S_REVISION_RECORD, "Alias of revisions."),
		stat = sStr("Single metric."),
		metrics = sArr(sStr("Metric id."), "Metrics to compare."),
	}, {}, {
		{
			cmd = "knowledge.compare_versions",
			revisions = {
				{ id = "base", revision = "a1", version = { engineVersion = "1.0" }, stats = { CombinedDPS = 100 }, provenance = { dirtyStatus = "unknown" } },
				{ id = "next", revision = "b2", version = { engineVersion = "1.1" }, stats = { CombinedDPS = 105 }, compatibilityFailures = { "operation unsupported" } },
			},
			metrics = { "CombinedDPS" },
		},
	}, {
		unsupported("launching alternate engine binaries from Lua", "CompareVersions compares supplied result records only; no engine checkout or execution is attempted."),
		unsupported("workspace snapshot id string", "Lua cannot resolve stored snapshots; host must load them or pass inline result records."),
		unsupported("parts snapshot without result stats in Lua", "supplied parts alone are not evaluated against alternate engines here."),
		unsupported("engine path string without supplied results in Lua", "path is checked for existence only; no execution occurs inside Lua."),
		unsupported("dirty checkouts without content digests", "identical revisions with different dirty contents cannot be distinguished unless contentDigest/dirtyDigest identities are supplied; warning preserved."),
	}),

}

Spec.S_RESPONSE_STATE_CONSTRAINT = sObj({
	state = { anyOf = jsonArray({ sInt(), sStr() }) },
	index = sInt(),
	label = sStr(),
	weight = sNum(),
	pass = sBool("Whether this state satisfies the constraints."),
	ok = sBool("Alias of pass."),
	values = S_NUMBER_MAP,
	reasons = sArr(sStr(), "Failed constraint reasons in this state."),
	aggregation = sEnum({ "all", "average", "any" }),
}, "Per-state constraint values/failures; failures remain visible even when aggregation hides them.", { additionalProperties = true })

Spec.S_RESPONSE_RULE_COVERAGE = sObj({
	gameVersion = sStr("Game data version the rule evidence is scoped to."),
	verified = sArr(Spec.S_GENERIC_OBJECT, "Verified rules/actions with evidence."),
	partiallyVerified = sArr(Spec.S_GENERIC_OBJECT, "Partially verified rules."),
	modeled = sArr(Spec.S_GENERIC_OBJECT, "Modeled (spawn-weight) rules."),
	hypothetical = sArr(Spec.S_GENERIC_OBJECT, "Hypothetical experiments."),
	unsupported = sArr(Spec.S_GENERIC_OBJECT, "Unsupported actions with missingEvidence/reason."),
	unverifiedAssumptions = sArr(sStr(), "Unverified assumptions."),
	evidence = sArr(Spec.S_GENERIC_OBJECT, "Evidence records (source/rule/reference)."),
}, "Action/rule coverage: verified/modeled/hypothetical/unsupported separated with evidence and missingEvidence.", { additionalProperties = true })

Spec.S_RESPONSE_SPEND_DISTRIBUTION = sObj({
	method = sStr("Spend distribution method (e.g. exact_dp)."),
	maxAttempts = sInt("Maximum modeled attempts.", { minimum = 1 }),
	costKnown = sBool(),
	withinBudgetProbability = Spec.S_NULLABLE_NUMBER,
	eventualTargetProbability = Spec.S_NULLABLE_NUMBER,
	expectedCost = Spec.S_NULLABLE_NUMBER,
	medianCost = Spec.S_NULLABLE_NUMBER,
	percentiles = Spec.S_GENERIC_OBJECT,
	spendPercentiles = Spec.S_GENERIC_OBJECT,
	states = sInt("Spend DP states."),
	truncated = sBool(),
	note = sStr(),
}, "Budget-limited repeated-attempt spend distribution; success-within-budget and eventual target probability are separate.", { additionalProperties = true })

Spec.S_RESPONSE_PROBABILITY_BOUNDS = sObj({
	lower = Spec.S_NULLABLE_NUMBER,
	upper = Spec.S_NULLABLE_NUMBER,
	denominator = sStr("Population the bounds apply to."),
	conditional = sBool(),
	complete = sBool(),
	truncated = sBool(),
	semantics = sStr("Scope/semantics of the probability bounds."),
	note = sStr(),
}, "Probability bounds with explicit truncation/conditional semantics.", { additionalProperties = true })

Spec.S_RESPONSE_COST_STATISTICS = sObj({
	conditional = sBool(),
	expectedCostBasis = sStr(),
	percentilesBasis = sStr(),
	denominator = Spec.S_NULLABLE_NUMBER,
	percentileDenominator = Spec.S_NULLABLE_NUMBER,
	keptProbabilityMass = sNum(),
	costKnownProbabilityMass = sNum(),
	unconditionalExpectedCost = Spec.S_NULLABLE_NUMBER,
	truncated = sBool(),
	note = sStr(),
}, "Cost/percentile denominators and conditional/unconditional basis.", { additionalProperties = true })

Spec.S_RESPONSE_OMITTED_OUTCOMES = sObj({
	truncated = sBool(),
	omittedProbability = sNum(),
	probabilityMass = sNum(),
	unknown = sBool(),
	distributions = sArr(Spec.S_GENERIC_OBJECT, "Per-distribution omitted mass."),
	maxOmittedProbability = sNum(),
	omittedActions = sInt(),
	note = sStr(),
}, "Omitted probability mass scoped to its state/action distribution or plan steps (not renormalized).", { additionalProperties = true })

Spec.S_RESPONSE_SAMPLING_ERROR = sObj({
	used = sBool(),
	method = sStr(),
	samples = sInt(),
	seed = sInt(),
	maxStandardError = sNum(),
	standardErrors = sArr(Spec.S_GENERIC_OBJECT, "Per-outcome standard errors."),
	note = sStr(),
}, "Sampling error kept separate from unverified rule assumptions.", { additionalProperties = true })

Spec.S_RESPONSE_RESALE = sObj({
	provided = sBool(),
	value = Spec.S_NULLABLE_NUMBER,
	currency = Spec.S_NULLABLE_STRING,
	known = sBool(),
	unknownReasons = sArr(sStr()),
	conversions = sArr(Spec.S_GENERIC_OBJECT, "Observed conversions used."),
	note = sStr(),
}, "Resale/salvage estimate reported separately and never subtracted from material costs.", { additionalProperties = true })

Spec.S_RESPONSE_MATERIAL = sObj({
	name = sStr(),
	quantity = Spec.S_NULLABLE_NUMBER,
	quantityKnown = sBool(),
	currency = sStr(),
	note = sStr(),
}, "Expected material consumption.", { additionalProperties = true })

Spec.RESPONSE_SPECS = {
	["analysis.search"] = {
		packages = sArr(sObj({
			id = sStr(), name = sStr(),
			operations = sArr(S_OPERATION, "Replayable operations."),
			metrics = S_NUMBER_MAP, deltas = S_NUMBER_MAP,
			cost = Spec.S_NULLABLE_NUMBER, costKnown = sBool(), costByCurrency = S_NUMBER_MAP, currencies = sArr(sStr()),
			budgetComparable = sBool(), conditional = sBool(), tradeoffs = sArr(Spec.S_GENERIC_OBJECT),
			withinBudget = Spec.S_NULLABLE_BOOL, constraintReasons = sArr(sStr()), constraintSatisfied = Spec.S_NULLABLE_BOOL,
			replay = sObj({ operations = sArr(S_OPERATION), objectives = sArr(Spec.S_ANY), budget = Spec.S_NULLABLE_NUMBER, budgetCurrency = sStr(), currencyRates = S_RATES, constraints = S_CONSTRAINTS }, "Replay block; pass to analysis.replay."),
		}, "Evaluated package with metrics/deltas/costs/constraints and replay block."), "Packages."),
		scope = Spec.S_GENERIC_OBJECT,
		evaluated = sInt(), examined = sInt(), truncated = sBool(),
		metricMetadata = Spec.S_GENERIC_OBJECT,
		notes = sArr(sStr()), assumptions = sArr(sStr()), scenario = Spec.S_GENERIC_OBJECT,
		coverage = Spec.S_GENERIC_OBJECT,
	},
	["analysis.replay"] = {
		metrics = S_NUMBER_MAP,
		metricMetadata = Spec.S_GENERIC_OBJECT,
		cost = Spec.S_NULLABLE_NUMBER,
		costKnown = sBool(),
		costByCurrency = S_NUMBER_MAP,
		currencies = sArr(sStr()),
		budgetComparable = sBool(),
		budget = Spec.S_NULLABLE_NUMBER,
		budgetCurrency = Spec.S_NULLABLE_STRING,
		withinBudget = Spec.S_NULLABLE_BOOL,
		conditional = sBool(),
		constraintReasons = sArr(sStr()),
		constraintSatisfied = Spec.S_NULLABLE_BOOL,
		operations = sArr(S_OPERATION),
		replayable = sBool("True: the returned operations can be replayed again."),
	},
	["analysis.encounter"] = {
		timeline = sArr(Spec.S_GENERIC_OBJECT), totals = Spec.S_GENERIC_OBJECT, approximation = sBool(),
		approximationLimits = sArr(sStr(), "Explicit limits of the approximate top-level timeline/totals."),
		executableTimeline = sArr(sObj({
			time = sNum(), dps = sNum(), actions = sArr(Spec.S_GENERIC_OBJECT),
			resources = sObj({ life = sNum(), energyShield = sNum(), mana = sNum() }, "Resources at this time."),
			manaSpent = sNum(), lifeSpent = sNum(), damage = sNum(),
			glory = sNum(), heavyStunned = sBool(), heavyStunBuildup = sNum(),
		}, "Executable time-resolved state point; failed/unavailable actions are excluded.")),
		executableTotals = sObj({
			damage = sNum(), duration = sNum(), averageDps = sNum(), manaSpent = sNum(), lifeSpent = sNum(),
			energyShieldRecharged = sNum(), perSkill = Spec.S_GENERIC_OBJECT,
			resourcesStart = Spec.S_GENERIC_OBJECT, resourcesMax = Spec.S_GENERIC_OBJECT, resourcesEnd = Spec.S_GENERIC_OBJECT,
			resourceTotals = Spec.S_GENERIC_OBJECT, regenPerSecond = Spec.S_GENERIC_OBJECT,
			glory = Spec.S_GENERIC_OBJECT, heavyStunnedSeconds = sNum(),
			failedActionCount = sInt(), executedActionCount = sInt(),
			validated = sBool("False when violations or unsupported caller multipliers/ramps remain."),
			unsupported = sArr(sStr()), assumptions = sArr(sStr()),
		}, "Executable totals excluding failed/unavailable actions with resolved resources, Glory and heavy-stun state."),
		executableActions = sArr(sObj({
			action = sInt(), name = sStr(), group = sInt(), status = sEnum({ "executed", "failed" }),
			executed = sBool(), validated = sBool(), failure = sStr(), failureMessage = sStr(),
			start = sNum(), stop = sNum(), damageStart = sNum(), damage = sNum(),
			occupancy = sNum(), occupancyStop = sNum(), occupancySource = sStr(),
			minChannelSeconds = sNum(), channelStartAnimationSeconds = sNum(), manaPerMinute = sNum(),
			attackTimeSeconds = sNum(), additionalAttackTimeSeconds = sNum(),
			averageDamageMode = sBool(), dpsSource = sStr(), impactDelay = sNum(), impactDelaySource = sStr(),
			cooldownSeconds = sNum(), cooldownSource = sStr(), storedUses = sNum(), storedUsesSource = sStr(),
			uses = sNum(), hits = sNum(), requiresGlory = sNum(), gloryGained = sNum(), heavyStunEvents = sInt(),
			triggeredBy = Spec.S_ANY, triggerKind = sStr(), enemyRarity = sStr(),
			unsupported = sArr(sStr()), states = Spec.S_GENERIC_OBJECT,
		}, "Per-action executable result with resolved start/stop, damage, failure reason and normal/heavy-stunned PoB states.")),
		failedActions = sArr(sObj({
			action = sInt(), name = sStr(), group = sInt(), start = sNum(), failureAt = sNum(),
			kind = sStr(), failure = sStr(), message = sStr(),
		}, "Failed/unavailable action excluded from executable totals.")),
		triggerEvents = sArr(sObj({
			at = sNum(), kind = sStr("heavy_stun/action_trigger/heavy_stun_end."), action = sInt(),
			actionName = sStr(), triggeredBy = sStr(), scheduledStart = sNum(), duration = sNum(),
			source = sStr(), enemyRarity = sStr(), buildup = sNum(),
		}, "Resolved trigger event.")),
		heavyStun = sObj({
			thresholdPercent = sNum(), buildupSource = sStr(), durationSource = sStr(), decayModeled = sBool(),
			events = sArr(Spec.S_GENERIC_OBJECT), windows = sArr(Spec.S_GENERIC_OBJECT), assumptions = sArr(sStr()),
		}, "Heavy-stun buildup/window state from PoB HeavyStunBuildupAvg/EnemyStunDuration or caller override."),
		glory = sObj({
			start = sNum(), ending = sNum(), spent = sNum(), gained = sNum(), max = Spec.S_NULLABLE_NUMBER,
			monsterPower = sNum(), monsterPowerSource = sStr(), generationConstants = sArr(sStr()),
			sources = sArr(Spec.S_GENERIC_OBJECT), events = sArr(Spec.S_GENERIC_OBJECT),
		}, "Executable Glory pool, consumption and cited generation."),
		execution = sObj({
			executable = sBool(), validated = sBool(), executedActions = sInt(), failedActions = sInt(),
			unsupportedInteractions = sArr(sStr()), approximation = sBool(),
		}, "Executable evaluation summary separating validated rules, assumptions and unsupported interactions."),
		metricMetadata = Spec.S_GENERIC_OBJECT,
		supported = sArr(sStr()), unsupported = sArr(sStr()), validated = sArr(sStr()), assumed = sArr(sStr()),
		violations = sArr(Spec.S_GENERIC_OBJECT,
			"Occupancy/cooldown/resource/trigger violations."),
		timelineValidation = sObj({
			executable = sBool("True only when no occupancy/cooldown/resource/dependent violations."),
			validated = sBool("True only when executable and no unsupported caller multipliers/ramps remain."),
			occupancyValid = sBool(), cooldownsValid = sBool(), resourcesValid = sBool(), dependentMechanicsValid = sBool(),
			violations = sArr(Spec.S_GENERIC_OBJECT), resourceShortfall = Spec.S_GENERIC_OBJECT,
			executableResourceShortfall = Spec.S_GENERIC_OBJECT,
			occupancySources = Spec.S_GENERIC_OBJECT,
			glory = Spec.S_GENERIC_OBJECT,
			heavyStun = Spec.S_GENERIC_OBJECT,
			failedActions = sArr(Spec.S_GENERIC_OBJECT),
			unsupportedInteractions = sArr(sStr()),
		}, "Validated occupancy/cooldown/resource/Glory/heavy-stun/dependent-mechanic checks; executable=false when violations exist, validated=false when unsupported inputs remain."),
		mechanics = sArr(sObj({
			id = sStr(), name = sStr(), present = sBool(), status = sStr("evidence_backed_partial or unsupported."),
			notes = Spec.S_ANY, evidence = sArr(Spec.S_GENERIC_OBJECT), sources = sArr(Spec.S_GENERIC_OBJECT),
			missingEvidence = sArr(sStr()), missing = sArr(sStr()),
		}, "Cited mechanic record with evidence/missingEvidence.")),
		evidence = sArr(sObj({
			mechanic = sStr(), kind = sStr("source/rule/missing_evidence."), path = sStr(), role = sStr(), detail = sStr(),
		}, "Evidence row.")),
		assumptions = sArr(sStr()), warnings = sArr(sStr()), actions = sArr(Spec.S_GENERIC_OBJECT),
		scenario = Spec.S_GENERIC_OBJECT, coverage = Spec.S_GENERIC_OBJECT,
	},
	["analysis.uncertainty"] = {
		metric = sStr(), metricMetadata = Spec.S_GENERIC_OBJECT,
		outcomes = sArr(Spec.S_GENERIC_OBJECT), distributions = sArr(Spec.S_GENERIC_OBJECT),
		crossoverConditions = sArr(Spec.S_GENERIC_OBJECT), scenarioWeights = sArr(sNum()),
		method = sStr(), hypothetical = sBool(),
		inputs = sArr(Spec.S_GENERIC_OBJECT), assumptions = sArr(sStr()), warnings = sArr(sStr()), scenario = Spec.S_GENERIC_OBJECT,
	},
	["item.inspect"] = {
		item = Spec.S_GENERIC_OBJECT,
		status = sObj({
			pobCalculable = sBool(), structurallyValid = sBool(), structurallyVerified = sBool(),
			provenInvalid = sBool("True only for proven structural illegality, not ambiguity."),
			uncertain = sBool("True when affix identity/capacity/eligibility is uncertain."),
			validity = sEnum({ "invalid", "uncertain", "valid" }),
			modifiable = sBool("False for corrupted/mirrored/sanctified items."),
			reachable = Spec.S_NULLABLE_BOOL,
			reachableKnown = sBool(),
			reachability = sObj({
				from = Spec.S_STARTING_STATE, reachable = Spec.S_NULLABLE_BOOL, known = sBool(), transitions = sInt(),
				reasons = sArr(sStr()), note = sStr(),
			}, "Stated starting state and reachability evidence."),
			reasons = sObj({
				pobCalculable = sArr(sStr()), structurallyValid = sArr(sStr()), uncertain = sArr(sStr()),
				reachable = sArr(sStr()), modifiable = sArr(sStr()),
			}, "Reasons grouped by status dimension."),
		}, "Item validity/uncertainty/modifiability/reachability status."),
		warnings = sArr(sStr()),
		enchantLines = sArr(Spec.S_GENERIC_OBJECT),
		allocatedNotables = sArr(Spec.S_GENERIC_OBJECT),
	},
	["craft.actions"] = {
		item = Spec.S_GENERIC_OBJECT, status = Spec.S_GENERIC_OBJECT,
		actions = sArr(sObj({
			id = sStr(), name = sStr(), kind = sStr(),
			ruleStatus = sEnum({ "verified", "partially_verified", "modeled_not_verified_game_odds", "hypothetical_experiment", "unsupported" }),
			evidence = sArr({ anyOf = jsonArray({ sStr(), Spec.S_GENERIC_OBJECT }) }), missingEvidence = sArr({ anyOf = jsonArray({ sStr(), Spec.S_GENERIC_OBJECT }) }),
			eligible = sBool(), reasons = sArr(sStr()), materials = sArr(Spec.S_RESPONSE_MATERIAL),
			choices = Spec.S_GENERIC_OBJECT, outcomeRules = Spec.S_GENERIC_OBJECT,
			supported = sBool(), probabilityKnown = sBool(), modelProbabilitiesKnown = sBool(),
			probabilityBasis = sStr(), hypothetical = sBool(), ruleVerified = sBool(),
			notes = sArr(sStr()),
		}, "Crafting action with evidence status and eligibility.")),
		unsupported = sArr(Spec.S_GENERIC_OBJECT), ruleCoverage = Spec.S_RESPONSE_RULE_COVERAGE, warnings = sArr(sStr()),
	},
	["craft.simulate"] = {
		action = sStr(), deterministic = sBool(), method = sStr(), outcomes = sArr(Spec.S_GENERIC_OBJECT),
		probabilitiesKnown = sBool(), modelProbabilitiesKnown = sBool(), probabilityBasis = sStr(),
		samples = sInt(), seed = sInt(), truncated = sBool(), remainingProbability = Spec.S_NULLABLE_NUMBER,
		omittedOutcomes = Spec.S_RESPONSE_OMITTED_OUTCOMES, samplingError = Spec.S_RESPONSE_SAMPLING_ERROR,
		warnings = sArr(sStr()), unsupported = sArr(sStr()), assumptions = sArr(sStr()), unverifiedAssumptions = sArr(sStr()),
		ruleStatus = sEnum({ "verified", "partially_verified", "modeled_not_verified_game_odds", "hypothetical_experiment", "unsupported" }),
		ruleVerified = sBool(), hypothetical = sBool(),
		evidence = sArr({ anyOf = jsonArray({ sStr(), Spec.S_GENERIC_OBJECT }) }, "Rule evidence for the simulated action when applicable."),
		missingEvidence = sArr({ anyOf = jsonArray({ sStr(), Spec.S_GENERIC_OBJECT }) }, "Missing rule evidence when unsupported/hypothetical."),
		ruleCoverage = Spec.S_RESPONSE_RULE_COVERAGE, limits = sArr(sStr()),
	},
	["craft.plan"] = {
		plan = Spec.S_GENERIC_OBJECT, method = sStr(),
		successProbability = Spec.S_NULLABLE_NUMBER, eventualTargetProbability = Spec.S_NULLABLE_NUMBER,
		successWithinBudgetProbability = Spec.S_NULLABLE_NUMBER, withinBudgetProbability = Spec.S_NULLABLE_NUMBER,
		probabilityBounds = Spec.S_RESPONSE_PROBABILITY_BOUNDS,
		expectedCost = Spec.S_NULLABLE_NUMBER, expectedCostUnconditional = Spec.S_NULLABLE_NUMBER,
		medianCost = Spec.S_NULLABLE_NUMBER, percentiles = Spec.S_GENERIC_OBJECT,
		costStatistics = Spec.S_RESPONSE_COST_STATISTICS,
		costKnown = sBool(), costCurrency = Spec.S_NULLABLE_STRING, costByCurrency = S_NUMBER_MAP,
		budget = Spec.S_NULLABLE_NUMBER, budgetCurrency = Spec.S_NULLABLE_STRING, withinBudget = Spec.S_NULLABLE_BOOL,
		budgetComparable = Spec.S_NULLABLE_BOOL, budgetUnknownReason = Spec.S_NULLABLE_STRING,
		probabilitiesKnown = sBool(), modelProbabilitiesKnown = sBool(), probabilityBasis = sStr(),
		sampling = Spec.S_GENERIC_OBJECT, samplingError = Spec.S_RESPONSE_SAMPLING_ERROR,
		omittedOutcomes = Spec.S_RESPONSE_OMITTED_OUTCOMES, uncertainty = Spec.S_GENERIC_OBJECT,
		conversionProvenance = sArr(Spec.S_GENERIC_OBJECT), ruleCoverage = Spec.S_RESPONSE_RULE_COVERAGE,
		materialConsumption = sArr(Spec.S_RESPONSE_MATERIAL), resaleEstimates = Spec.S_RESPONSE_RESALE,
		outcomes = sArr(Spec.S_GENERIC_OBJECT), partialOutcomes = sArr(Spec.S_GENERIC_OBJECT),
		lossRisks = sArr(Spec.S_GENERIC_OBJECT), buildEffect = Spec.S_GENERIC_OBJECT,
		attempts = sObj({
			unknown = sBool(), reason = sStr(),
			maxAttempts = sInt(), baseCost = sBool(), resetCost = sBool(),
			spendDistribution = Spec.S_RESPONSE_SPEND_DISTRIBUTION,
			probabilityBasis = sStr(), note = sStr(),
		}, "Attempt/spend modeling metadata including spendDistribution."),
		scenario = Spec.S_GENERIC_OBJECT, assumptions = sArr(sStr()), unverifiedAssumptions = sArr(sStr()),
		warnings = sArr(sStr()), unsupported = sArr(sStr()), truncated = sBool(),
	},
	["craft.quote"] = {
		method = sStr(),
		item = Spec.S_GENERIC_OBJECT, status = Spec.S_GENERIC_OBJECT,
		route = sObj({
			valid = sBool(), stepCount = sInt(), steps = sArr(Spec.S_GENERIC_OBJECT), note = sStr(),
		}, "Caller-supplied route validity and steps."),
		steps = sArr(sObj({
			index = sInt(), id = sStr(), canonicalId = sStr(), name = sStr(), kind = sStr(),
			legal = sBool(), supported = sBool(), ruleStatus = sStr(),
			evidence = sArr({ anyOf = jsonArray({ sStr(), Spec.S_GENERIC_OBJECT }) }),
			missingEvidence = sArr({ anyOf = jsonArray({ sStr(), Spec.S_GENERIC_OBJECT }) }),
			reasons = sArr(sStr()), materials = sArr(Spec.S_RESPONSE_MATERIAL),
			costKnown = sBool(), cost = Spec.S_NULLABLE_NUMBER, currency = Spec.S_NULLABLE_STRING,
			costByCurrency = S_NUMBER_MAP, costUnknownReasons = sArr(sStr()),
			conversions = sArr(Spec.S_GENERIC_OBJECT), deterministic = sBool(), stateAdvanced = sBool(),
			actionCost = Spec.S_GENERIC_OBJECT,
		}, "Per-step validation and attempt-step cost.")),
		attempts = sInt(),
		costPerAttempt = sObj({
			known = sBool(), amount = Spec.S_NULLABLE_NUMBER, currency = Spec.S_NULLABLE_STRING,
			byCurrency = S_NUMBER_MAP, unknownReasons = sArr(sStr()),
			conversions = sArr(Spec.S_GENERIC_OBJECT), attempts = sInt(),
			materials = sArr(Spec.S_RESPONSE_MATERIAL), note = sStr(),
		}, "Cost of one attempt (base plus step materials); unknown prices/quantities stay unknown."),
		totalCost = sObj({
			known = sBool(), amount = Spec.S_NULLABLE_NUMBER, currency = Spec.S_NULLABLE_STRING,
			byCurrency = S_NUMBER_MAP, unknownReasons = sArr(sStr()),
			conversions = sArr(Spec.S_GENERIC_OBJECT), attempts = sInt(),
			materials = sArr(Spec.S_RESPONSE_MATERIAL), note = sStr(),
		}, "Total cost of the caller-specified attempts; attempts do not guarantee outcomes."),
		costKnown = sBool(), costCurrency = Spec.S_NULLABLE_STRING, costByCurrency = S_NUMBER_MAP,
		costUnknownReasons = sArr(sStr()), unknownReasons = sArr(sStr()),
		conversions = sArr(Spec.S_GENERIC_OBJECT),
		conversionProvenance = sArr(Spec.S_GENERIC_OBJECT),
		outcomeGuaranteed = sBool("Always false: paying for N attempts does not guarantee any outcome."),
		guaranteeNote = sStr(),
		buyComparison = sObj({
			supplied = sBool(), costBasis = sStr(), attempts = sInt(),
			comparable = sBool(), cheaper = Spec.S_NULLABLE_STRING,
			buy = Spec.S_NULLABLE_BOOL, craft = Spec.S_NULLABLE_BOOL,
			buyCheaper = Spec.S_NULLABLE_BOOL, craftingCheaper = Spec.S_NULLABLE_BOOL,
			equal = Spec.S_NULLABLE_BOOL,
			buyPrice = Spec.S_GENERIC_OBJECT, currency = Spec.S_NULLABLE_STRING,
			costAmount = Spec.S_NULLABLE_NUMBER, buyAmount = Spec.S_NULLABLE_NUMBER,
			difference = Spec.S_NULLABLE_NUMBER, conversions = sArr(Spec.S_GENERIC_OBJECT),
			reasons = sArr(sStr()), note = sStr(),
		}, "Buy comparison against total attempt cost; comparable=false and cheaper=null when currencies cannot be compared."),
		outcomes = sArr(sObj({
			index = sInt(), valid = sBool(), evaluated = sBool(), raw = sStr(),
			error = sStr(), reason = sStr(), status = Spec.S_GENERIC_OBJECT, item = Spec.S_GENERIC_OBJECT,
			warnings = sArr(sStr()), slot = sStr(), stat = sStr(),
			value = Spec.S_NULLABLE_NUMBER, delta = Spec.S_NULLABLE_NUMBER,
			metrics = S_NUMBER_MAP, deltas = S_NUMBER_MAP,
		}, "Caller-supplied outcome item evaluated through PoB; invalid text is reported per outcome.")),
		outcomeEvaluation = sObj({
			slot = Spec.S_NULLABLE_STRING, stat = sStr(), base = Spec.S_NULLABLE_NUMBER,
			evaluated = sInt(), invalid = sInt(), total = sInt(), method = sStr(),
			hypothetical = sBool(), scenario = Spec.S_GENERIC_OBJECT, note = sStr(),
		}, "Outcome evaluation metadata."),
		scenario = Spec.S_GENERIC_OBJECT, warnings = sArr(sStr()), limits = sArr(sStr()),
	},
	["craft.transitions"] = {
		states = sArr(sObj({ id = sStr(), depth = sInt(), item = Spec.S_GENERIC_OBJECT, status = Spec.S_GENERIC_OBJECT, summary = Spec.S_GENERIC_OBJECT }, "Crafting graph state.")),
		transitions = sArr(Spec.S_GENERIC_OBJECT), initialId = sStr(),
		coverage = sObj({
			states = sInt(), transitions = sInt(), complete = sBool(), truncated = sBool(), partial = sBool(),
			stopReason = Spec.S_NULLABLE_STRING, truncatedOutcomes = sBool(),
			remainingProbability = sNum(), remainingProbabilitySemantics = sStr(),
			maxOmittedProbability = sNum(), distributions = sArr(Spec.S_GENERIC_OBJECT),
			omittedActions = sInt(), limits = Spec.S_GENERIC_OBJECT, truncationReasons = sArr(sStr()), notes = sArr(sStr()),
		}, "Graph coverage with per-distribution truncation/omitted probability."),
		unsupported = sArr(Spec.S_GENERIC_OBJECT),
	},
	["craft.routes"] = {
		routes = sArr(sObj({
			kind = sStr(), steps = sArr(Spec.S_GENERIC_OBJECT), probability = Spec.S_NULLABLE_NUMBER,
			probabilityBounds = Spec.S_RESPONSE_PROBABILITY_BOUNDS, cost = Spec.S_NULLABLE_NUMBER,
			expectedCost = Spec.S_NULLABLE_NUMBER, medianCost = Spec.S_NULLABLE_NUMBER, percentiles = Spec.S_GENERIC_OBJECT,
			costKnown = sBool(), currency = Spec.S_NULLABLE_STRING, withinBudget = Spec.S_NULLABLE_BOOL,
			meetsTarget = Spec.S_BOOL_OR_NIL, materials = sArr(Spec.S_RESPONSE_MATERIAL), losses = Spec.S_GENERIC_OBJECT,
			conversions = sArr(Spec.S_GENERIC_OBJECT), budgetUnknownReason = sStr(),
		}, "Crafting route.")),
		scope = Spec.S_GENERIC_OBJECT, truncated = sBool(),
		probabilityBounds = Spec.S_RESPONSE_PROBABILITY_BOUNDS,
		coverage = sObj({
			states = sInt(), transitions = sInt(), complete = sBool(), truncatedOutcomes = sBool(),
			remainingProbability = sNum(), remainingProbabilitySemantics = sStr(),
			distributions = sArr(Spec.S_GENERIC_OBJECT), omittedActions = sInt(), pathsExplored = sInt(),
			routesFound = sInt(), maxRoutes = sInt(), graph = Spec.S_GENERIC_OBJECT,
		}, "Graph/route coverage."),
		omittedOutcomes = Spec.S_RESPONSE_OMITTED_OUTCOMES,
		conversionProvenance = sArr(Spec.S_GENERIC_OBJECT), ruleCoverage = Spec.S_RESPONSE_RULE_COVERAGE,
		unverifiedAssumptions = sArr(sStr()), resaleEstimates = Spec.S_RESPONSE_RESALE,
		warnings = sArr(sStr()), unsupported = sArr(sStr()),
	},
	["item.observe"] = {
		updated = sObj({ changed = sBool(), item = Spec.S_GENERIC_OBJECT, status = Spec.S_GENERIC_OBJECT, warnings = sArr(sStr()), raw = sStr() }, "Updated observed item/status/raw."),
		status = Spec.S_GENERIC_OBJECT,
		changes = sArr(sObj({ field = sStr(), before = Spec.S_ANY, after = Spec.S_ANY, detail = sStr(), change = sStr("added/changed/removed."), modId = sStr(), group = sStr(), side = sStr(), socket = sInt() }, "Confirmed observed/predicted change record.")),
		observedChanges = sArr(Spec.S_GENERIC_OBJECT, "Observed changes from item text/status comparison."),
		predictedChanges = sArr(Spec.S_GENERIC_OBJECT, "Modeled/predicted changes kept separate from observed changes."),
		predictionComparison = Spec.S_GENERIC_OBJECT,
		uncertainInterpretations = sArr(sStr()), missingInformation = sArr(sStr()),
	},
	["rank.candidates"] = {
		kind = sStr(), metric = sStr(), metricLabel = sStr(), metricInfo = Spec.S_GENERIC_OBJECT,
		base = Spec.S_NULLABLE_NUMBER, total = sInt(), truncated = sBool(),
		rows = sArr(Spec.S_GENERIC_OBJECT), sorted = sArr(Spec.S_GENERIC_OBJECT),
		constraintAggregation = sEnum({ "all", "average", "any" }),
		stateConstraints = sArr(Spec.S_RESPONSE_STATE_CONSTRAINT),
		scenario = Spec.S_GENERIC_OBJECT, warnings = sArr(sStr()), coverage = Spec.S_GENERIC_OBJECT,
	},
	["planner.upgrades"] = {
		stat = sStr(), base = Spec.S_NULLABLE_NUMBER, baseAggregation = sStr(), valueAggregation = sStr(),
		constraintAggregation = sEnum({ "all", "average", "any" }),
		stateConstraints = sArr(Spec.S_RESPONSE_STATE_CONSTRAINT),
		rows = sArr(sObj({
			kind = sStr(), name = sStr(), benefit = Spec.S_NULLABLE_NUMBER,
			cost = Spec.S_NULLABLE_NUMBER, costKnown = sBool(), costCurrency = Spec.S_NULLABLE_STRING,
			eligible = sBool(), reasons = sArr(sStr()), withinBudget = Spec.S_NULLABLE_BOOL,
			budgetComparison = sObj({
				status = sEnum({ "within", "over", "unknown" }), known = sBool(),
				budget = Spec.S_GENERIC_OBJECT, cost = Spec.S_GENERIC_OBJECT, comparableAmount = Spec.S_NULLABLE_NUMBER,
				comparableCurrency = Spec.S_NULLABLE_STRING, conversion = Spec.S_GENERIC_OBJECT,
				convertedCost = Spec.S_GENERIC_OBJECT, conversionUnavailable = sBool(), reason = sStr(),
			}, "Budget comparison with observed conversion provenance or unknown reason."),
			affordability = sEnum({ "within", "over", "unknown" }),
			affordabilityKnown = sBool(),
			costConversion = Spec.S_GENERIC_OBJECT, convertedCost = Spec.S_GENERIC_OBJECT,
			comparableCost = Spec.S_NULLABLE_NUMBER, comparableCurrency = Spec.S_NULLABLE_STRING,
			constraintAggregation = sEnum({ "all", "average", "any" }),
			stateConstraints = sArr(Spec.S_RESPONSE_STATE_CONSTRAINT),
		}, "Ranked row with cost/currency/affordability/constraint provenance.")),
		scenario = Spec.S_GENERIC_OBJECT, warnings = sArr(sStr()), coverage = Spec.S_GENERIC_OBJECT,
		truncated = sBool(), partial = sBool(), cancelled = sBool(), stopReason = Spec.S_NULLABLE_STRING,
	},
	["trade.simulate"] = {
		slot = sStr(), stat = sStr(), base = Spec.S_NULLABLE_NUMBER, baseAggregation = sStr(), valueAggregation = sStr(),
		constraintAggregation = sEnum({ "all", "average", "any" }),
		stateConstraints = sArr(Spec.S_RESPONSE_STATE_CONSTRAINT),
		budget = Spec.S_NULLABLE_NUMBER, budgetCurrency = Spec.S_NULLABLE_STRING, budgetInfo = Spec.S_GENERIC_OBJECT,
		rows = sArr(sObj({
			index = sInt(), price = Spec.S_NULLABLE_NUMBER, currency = Spec.S_NULLABLE_STRING,
			priceKnown = sBool(), unpriced = sBool(),
			affordability = sEnum({ "within", "over", "unknown" }), affordabilityKnown = sBool(), affordabilityReason = sStr(),
			budgetComparison = Spec.S_GENERIC_OBJECT,
			priceConversion = Spec.S_GENERIC_OBJECT, convertedPrice = Spec.S_GENERIC_OBJECT,
			comparablePrice = Spec.S_NULLABLE_NUMBER, comparableCurrency = Spec.S_NULLABLE_STRING,
			withinBudget = Spec.S_NULLABLE_BOOL,
			item = Spec.S_GENERIC_OBJECT, name = sStr(), raw = sStr(), slot = sStr(),
			value = Spec.S_NULLABLE_NUMBER, delta = Spec.S_NULLABLE_NUMBER, fits = sBool(),
			ok = sBool(), reasons = sArr(sStr()),
			constraintAggregation = sEnum({ "all", "average", "any" }),
			stateConstraints = sArr(Spec.S_RESPONSE_STATE_CONSTRAINT),
			valueAggregation = sStr(), error = sStr(),
		}, "Simulated listing row with per-state constraints and affordability.")),
		scenario = Spec.S_GENERIC_OBJECT, currencyRates = S_RATES, coverage = Spec.S_GENERIC_OBJECT,
		warnings = sArr(sStr()), partial = sBool(), cancelled = sBool(), stopReason = Spec.S_NULLABLE_STRING,
	},
	["trade.listings"] = {
		rows = sArr(sObj({
			index = sInt(), id = sStr(), itemId = sStr(), queryId = sStr(),
			name = sStr(), base = sStr(), rarity = sStr(), itemLevel = Spec.S_NULLABLE_NUMBER,
			text = sStr(), raw = sStr(), parsed = sBool(), item = Spec.S_GENERIC_OBJECT,
			price = Spec.S_GENERIC_OBJECT, priceKnown = sBool(), unpriced = sBool(),
			amount = Spec.S_NULLABLE_NUMBER, currency = Spec.S_NULLABLE_STRING, currencyName = Spec.S_NULLABLE_STRING,
			priceType = Spec.S_NULLABLE_STRING,
			availability = sObj({ account = Spec.S_ANY, indexed = sStr(), stash = sStr(), stashX = Spec.S_NULLABLE_NUMBER, stashY = Spec.S_NULLABLE_NUMBER, whisper = sStr(), online = sBool("Account online when supplied.") }, "Listing availability fields.", { additionalProperties = true }),
			account = Spec.S_ANY, indexed = sStr(), listingLink = Spec.S_NULLABLE_STRING,
			properties = sArr(Spec.S_GENERIC_OBJECT), requirements = sArr(Spec.S_GENERIC_OBJECT),
			affixes = Spec.S_GENERIC_OBJECT, sockets = sArr(Spec.S_GENERIC_OBJECT), flags = Spec.S_GENERIC_OBJECT,
			warnings = sArr(sStr()), missing = sArr(sStr()), error = sStr(),
		}, "Converted trade listing with price/currency/availability/listing link and item fields.")),
		warnings = sArr(sStr()), queryId = Spec.S_NULLABLE_STRING, league = Spec.S_NULLABLE_STRING, coverage = Spec.S_GENERIC_OBJECT,
		partial = sBool(), cancelled = sBool(), stopReason = Spec.S_NULLABLE_STRING,
	},
	["knowledge.mechanic_support"] = {
		query = sStr("Nullable query."),
		mechanics = sArr(sObj({
			id = sStr(), name = sStr(), status = sStr(), supported = sBool(), approximated = sBool(), ignored = sBool(), forkFix = sBool(),
			notes = Spec.S_ANY, sources = sArr(Spec.S_GENERIC_OBJECT), evidence = sArr(Spec.S_GENERIC_OBJECT),
		}, "Mechanic support row with raw support facts, notes and source/evidence references.")),
		warnings = sArr(sStr()),
	},
	["knowledge.patch_impact"] = {
		available = sBool(), baseline = Spec.S_GENERIC_OBJECT, changes = Spec.S_GENERIC_OBJECT, diffs = sArr(Spec.S_GENERIC_OBJECT),
		dataChanges = sArr(Spec.S_GENERIC_OBJECT), metrics = Spec.S_GENERIC_OBJECT,
		method = sStr(), limitations = sArr(sStr()), warnings = sArr(sStr()),
		baselineSnapshot = Spec.S_GENERIC_OBJECT, changesSnapshot = Spec.S_GENERIC_OBJECT,
		version = Spec.S_GENERIC_OBJECT, dataChanges = sArr(Spec.S_GENERIC_OBJECT),
	},
	["knowledge.compare_versions"] = {
		available = sBool(), current = Spec.S_GENERIC_OBJECT, currentIdentity = Spec.S_PROVENANCE_FIELDS,
		revisions = sArr(Spec.S_GENERIC_OBJECT), diffs = sArr(Spec.S_GENERIC_OBJECT),
		compatibilityFailures = sArr(Spec.S_GENERIC_OBJECT),
		reason = Spec.S_NULLABLE_STRING, method = sStr(), snapshot = Spec.S_GENERIC_OBJECT,
		warnings = sArr(sStr()), stat = Spec.S_NULLABLE_STRING,
	},

}

Inspect.COMMAND_INFO = { }
Inspect.COMMANDS = { }
Inspect.COMMAND_SCHEMAS = { }
Inspect.SCHEMA_DEFS = {
	craftTarget = CRAFT_TARGET,
	craftAction = S_CRAFT_ACTION,
	craftPlan = S_CRAFT_PLAN,
	craftPlanStep = S_CRAFT_PLAN_STEP,
	uncertaintyInput = S_UNCERTAINTY_INPUT,
	uncertaintyCandidate = S_UNCERTAINTY_CANDIDATE,
}
Inspect.INSPECT_COMMANDS = {
	"capabilities", "schema.get", "build.inspect", "data.search", "metrics.list", "metrics.values", "stat.explain", "checks.inspect", "rank.candidates",
}

local function makeCommandInfo(name, module, readOnly, requestText)
	local requestSpec = REQUEST_SPECS[name] or {
		args = { },
		required = { },
		examples = { { cmd = name } },
		unsupported = { },
	}
	local properties = {
		cmd = {
			type = "string",
			const = name,
			description = "Command name for a one-request-per-line Engine.Handle call.",
		},
		_work = Spec.S_WORK,
	}
	for key, value in pairs(requestSpec.args or { }) do
		properties[key] = value
	end
	local required = { "cmd" }
	for _, key in ipairs(requestSpec.required or { }) do
		required[#required + 1] = key
	end
	local summary = requestSpec.summary or (readOnly
		and (module .. " read-only command '" .. name .. "'.")
		or (module .. " command '" .. name .. "' (mutates the open build or external file)."))
	local schema = {
		type = "object",
		properties = properties,
		required = jsonArray(required),
		additionalProperties = false,
		description = summary,
	}
	if requestSpec.anyOf then
		schema.anyOf = requestSpec.anyOf
	end
	if requestSpec.oneOf then
		schema.oneOf = requestSpec.oneOf
	end
	if requestSpec.defs then
		schema["$defs"] = requestSpec.defs
	end
	local requiredSet = { }
	for _, key in ipairs(required) do
		requiredSet[key] = true
	end
	local argumentRows = { }
	for _, key in ipairs(sortedKeys(requestSpec.args or { })) do
		local prop = requestSpec.args[key]
		argumentRows[#argumentRows + 1] = {
			name = key,
			type = prop.type or (prop.anyOf and "anyOf") or (prop.oneOf and "oneOf") or "any",
			required = requiredSet[key] and true or false,
			description = prop.description,
			default = prop.default,
			options = prop.enum,
			schema = prop,
		}
	end
	argumentRows[#argumentRows + 1] = {
		name = "_work",
		type = "object",
		required = false,
		description = Spec.S_WORK.description,
		schema = Spec.S_WORK,
	}
	local examples = { }
	for _, example in ipairs(requestSpec.examples or { { cmd = name } }) do
		examples[#examples + 1] = example
	end
	local unsupportedList = { }
	for _, entry in ipairs(requestSpec.unsupported or { }) do
		if type(entry) == "string" then
			unsupportedList[#unsupportedList + 1] = unsupported(entry, entry)
		else
			unsupportedList[#unsupportedList + 1] = entry
		end
	end
	local responseSpec = Spec.RESPONSE_SPECS[name] or { }
	local responseProperties = {
		ok = sBool("True on success; false with error on failure."),
		error = sStr("Failure message when ok=false."),
		partial = sBool("True when cooperative cancellation/timeout returned partial results."),
		cancelled = sBool("True when stopped by cancellation."),
		timedOut = sBool("True when stopped by timeout."),
		stopReason = sEnum({ "cancelled", "timeout" }, "Why long work stopped early."),
		coverage = { type = "object", additionalProperties = true, description = "Coverage counts/limits with complete and partial/stopReason metadata where relevant." },
	}
	for key, value in pairs(responseSpec) do
		responseProperties[key] = value
	end
	local response = {
		type = "object",
		properties = responseProperties,
		additionalProperties = true,
		description = "Response contract for '" .. name .. "'; new diagnostic fields may be added, but listed status/cost/evidence/coverage fields keep these meanings and nullable fields stay explicitly null when unknown.",
	}
	return {
		name = name,
		module = module,
		readOnly = readOnly and true or false,
		mutates = not readOnly,
		request = requestText or "{}",
		description = summary,
		schema = schema,
		response = response,
		arguments = jsonArray(argumentRows),
		examples = jsonArray(examples),
		unsupported = jsonArray(unsupportedList),
	}
end

local seenCommands = { }
for _, entry in ipairs(COMMAND_DEFS) do
	local name = entry[1]
	if not seenCommands[name] then
		seenCommands[name] = true
		Inspect.COMMANDS[#Inspect.COMMANDS + 1] = name
		Inspect.COMMAND_INFO[name] = makeCommandInfo(name, entry[2], entry[3], entry[4])
		Inspect.COMMAND_SCHEMAS[name] = Inspect.COMMAND_INFO[name].schema
	end
end

local DATA_SOURCES = {
	{ id = "gems", label = "Skill and support gems", categories = { "skills", "supports" }, source = "data.gems / Gems.Catalog" },
	{ id = "passives", label = "Passive tree nodes", categories = { "passives" }, source = "build/spec passive tree" },
	{ id = "uniques", label = "Unique items", categories = { "uniques" }, source = "main.uniqueDB / Items.Catalog" },
	{ id = "bases", label = "Item bases", categories = { "bases" }, source = "data.itemBases" },
	{ id = "runes", label = "Runes and soul cores", categories = { "runes" }, source = "data.itemMods.Runes" },
	{ id = "modifiers", label = "Item modifiers", categories = { "modifiers" }, source = "data.itemMods.*" },
}

function Inspect.Capabilities(build, options)
	options = type(options) == "table" and options or { }
	local current = build or getBuild()
	local checkout = luaCheckout()
	local revision = dataRevision(checkout)
	local provenance = lifecycleProvenance(checkout)
	local metricIds = { }
	for _, id in ipairs(METRIC_ORDER) do
		metricIds[#metricIds + 1] = id
	end
	local metricLabels = { }
	for _, id in ipairs(METRIC_ORDER) do
		local info = metricInfo(id, current)
		metricLabels[id] = { label = info.label, unit = info.unit, kind = info.kind, scope = info.scope }
	end
	local sources = { }
	for _, entry in ipairs(DATA_SOURCES) do
		local available = true
		if entry.id == "gems" then
			available = data ~= nil and data.gems ~= nil
		elseif entry.id == "passives" then
			available = main ~= nil and (hasBuild() or (main.tree and main.tree[latestTreeVersion] ~= nil))
		elseif entry.id == "uniques" then
			available = main ~= nil and main.uniqueDB ~= nil
		elseif entry.id == "bases" then
			available = data ~= nil and data.itemBases ~= nil
		elseif entry.id == "runes" then
			available = data ~= nil and data.itemMods ~= nil and data.itemMods.Runes ~= nil
		elseif entry.id == "modifiers" then
			available = data ~= nil and data.itemMods ~= nil
		end
		sources[#sources + 1] = {
			id = entry.id,
			label = entry.label,
			categories = copyList(entry.categories),
			source = entry.source,
			revision = revision,
			available = available and true or false,
		}
	end
	local commandSummaries = { }
	for _, name in ipairs(Inspect.COMMANDS) do
		local info = Inspect.COMMAND_INFO[name]
		commandSummaries[name] = {
			name = name,
			module = info.module,
			readOnly = info.readOnly,
			mutates = info.mutates,
			request = info.request,
			description = info.description,
			hasSchema = true,
			hasResponseSchema = true,
		}
	end
	local result = {
		engineVersion = tostring(launch and launch.versionNumber or "unknown"),
		engineBranch = launch and launch.versionBranch or nil,
		gameVersion = gameVersion(),
		treeVersion = treeVersion(),
		gameVersionSource = "latestTreeVersion",
		dataRevision = revision,
		luaCheckout = checkout,
		luaRevision = checkout.revision,
		luaShortRevision = checkout.shortRevision,
		luaDirty = checkout.dirty,
		luaDirtyKnown = checkout.dirtyKnown,
		luaDirtyComplete = checkout.dirtyComplete,
		luaDirtyContentsKnown = checkout.dirtyContentsKnown,
		luaDirtyFiles = checkout.dirtyFiles,
		luaDirtyFileDigests = checkout.dirtyFileDigests,
		luaContentDigest = checkout.contentDigest,
		luaContentSource = checkout.contentSource,
		luaDirtyDigest = checkout.dirtyDigest,
		luaDiffDigest = checkout.diffDigest,
		luaArtifactDigest = checkout.artifactDigest,
		luaArtifactManifest = checkout.artifactManifest,
		luaArtifactsKnown = checkout.artifactsKnown,
		provenance = provenance,
		buildLoaded = hasBuild() and true or false,
		buildTreeVersion = current and current.spec and current.spec.treeVersion or nil,
		buildTargetVersion = current and current.targetVersion or nil,
		commands = jsonArray({ unpack(Inspect.COMMANDS) }),
		commandSummaries = commandSummaries,
		schemaAccess = {
			command = "schema.get",
			request = "{ cmd = \"schema.get\", name? | names? | all?, includeResponse? }",
			note = "Full command schemas are omitted from capabilities by default; call schema.get for individual command schemas or pass capabilities includeSchemas=true explicitly.",
		},
		inspectCommands = jsonArray({ unpack(Inspect.INSPECT_COMMANDS) }),
		metrics = jsonArray(metricIds),
		metricLabels = metricLabels,
		dataSources = jsonArray(sources),
		limits = {
			searchDefaultLimit = 50,
			searchMaxLimit = 200,
			explainSourceLimit = 100,
			conditionsLimit = 100,
			summaryDetail = "summary omits item/gem tooltips, full tree nodes/links/art and full parts snapshots",
		},
	}
	if options.includeSchemas == true then
		result.commandSchemas = Inspect.COMMAND_INFO
		result.commandSchemaDefinitions = Inspect.SCHEMA_DEFS
	end
	return result
end

function Inspect.CommandSchema(request)
	request = type(request) == "table" and request or { }
	local names = { }
	local function add(value)
		if type(value) == "string" and value ~= "" then
			names[#names + 1] = value
		elseif type(value) == "table" then
			for _, item in ipairs(value) do add(item) end
		end
	end
	if request.all == true then
		for _, name in ipairs(Inspect.COMMANDS) do names[#names + 1] = name end
	else
		add(request.name or request.command)
		add(request.names or request.commands)
	end
	if #names == 0 then
		error("schema.get needs name, names or all=true", 0)
	end
	local includeResponse = request.includeResponse ~= false
	local schemas = { }
	local returned = { }
	for _, name in ipairs(names) do
		local info = Inspect.COMMAND_INFO[name]
		if not info then
			error("unknown engine command '" .. tostring(name) .. "'; use capabilities.commands or schema.get all=true", 0)
		end
		if not schemas[name] then
			local copy = { }
			for key, value in pairs(info) do
				if key ~= "response" or includeResponse then copy[key] = value end
			end
			schemas[name] = copy
			returned[#returned + 1] = name
		end
	end
	return {
		schemas = schemas,
		names = jsonArray(returned),
		commandCount = #Inspect.COMMANDS,
		includeResponse = includeResponse and true or false,
		note = "Individual engine command schema metadata; capabilities omits full schemas by default.",
	}
end

-- ----------------------------------------------------------------------------------------------------------------
-- Build inspection
-- ----------------------------------------------------------------------------------------------------------------

local ALL_SECTIONS = {
	"summary", "equipment", "skills", "trees", "sets", "configuration", "selectedSkill", "companion", "character", "stats", "parts",
}

local SECTION_ALIASES = {
	config = "configuration",
	selected_skill = "selectedSkill",
	selected = "selectedSkill",
}

local function resolveSections(request)
	if request.sections == nil then
		return ALL_SECTIONS
	end
	if type(request.sections) ~= "table" then
		error("build.inspect 'sections' must be an array of section names", 0)
	end
	local known = { }
	for _, name in ipairs(ALL_SECTIONS) do
		known[name] = true
	end
	local wanted = { }
	for _, name in ipairs(request.sections) do
		if type(name) ~= "string" then
			error("build.inspect section names must be strings", 0)
		end
		local resolved = SECTION_ALIASES[name] or name
		if not known[resolved] then
			error("unknown build.inspect section '" .. name .. "'; sections are " .. table.concat(ALL_SECTIONS, ", "), 0)
		end
		wanted[#wanted + 1] = resolved
	end
	return wanted
end

local function statSummary(output)
	local stats = { }
	for _, name in ipairs({
		"Life", "Mana", "EnergyShield", "Spirit", "SpiritUnreserved", "Armour", "Evasion", "TotalEHP",
		"CombinedDPS", "FullDPS", "TotalDPS", "Str", "Dex", "Int",
	}) do
		local value = output[name]
		if finiteNumber(value) then
			stats[name] = value
		end
	end
	return stats
end

local function stripGemLines(groups)
	for _, group in ipairs(groups) do
		for _, gem in ipairs(group.gems or { }) do
			gem.lines = nil
		end
	end
	return groups
end

local function stripItemLines(items)
	for _, item in ipairs(items) do
		item.lines = nil
	end
	return items
end

local function buildSummary(build, detail)
	local output = build.calcsTab.mainOutput or { }
	local state = Tree.State(build)
	return {
		name = build.buildName,
		className = build.spec.curClassName,
		ascendancy = build.spec.curAscendClassName,
		level = build.characterLevel,
		levelAuto = build.characterLevelAutoMode and true or false,
		allocatedNodes = #state.alloc,
		stats = statSummary(output),
		warnings = Sheet.Warnings(build),
		sidebar = detail == "full" and Sheet.Sidebar(build) or nil,
	}
end

local function buildEquipment(build, detail)
	local items = Sheet.Items(build)
	if detail ~= "full" then
		stripItemLines(items)
	end
	return {
		items = items,
		inventory = Sheet.Inventory(build),
	}
end

local function buildSkills(build, detail)
	local groups = Sheet.Skills(build)
	if detail ~= "full" then
		stripGemLines(groups)
	end
	local main
	for _, group in ipairs(groups) do
		if group.main then
			main = group
			break
		end
	end
	return {
		groups = groups,
		main = build.mainSocketGroup,
		part = main and main.part or nil,
		parts = main and main.parts or nil,
	}
end

local function buildTrees(build, detail)
	local spec = build.spec
	local state = Tree.State(build)
	local specs = TreeSpecs.List(build)
	local info = {
		version = spec.treeVersion,
		className = spec.curClassName,
		ascendancy = spec.curAscendClassBaseName,
		ascendancyName = spec.curAscendClassName,
		secondaryAscendancy = state.secondaryAscendancy,
		attribute = state.attribute,
		specs = jsonArray(specs),
		activeSpec = build.treeTab.activeSpec,
		allocated = state.alloc,
		points = state.points,
		canUndo = state.canUndo,
		canRedo = state.canRedo,
		counts = {
			allocated = #state.alloc,
			reachable = #state.reach,
			locked = #state.locked,
			jewels = #state.jewels,
		},
	}
	if detail == "full" then
		local exported = Tree.Export(build)
		info.tree = exported
		info.state = exported.state
	else
		info.state = {
			alloc = state.alloc,
			points = state.points,
			canUndo = state.canUndo,
			canRedo = state.canRedo,
			className = state.className,
			ascendancy = state.ascendancy,
			ascendancyName = state.ascendancyName,
			secondaryAscendancy = state.secondaryAscendancy,
			attribute = state.attribute,
		}
	end
	return info
end

local function itemSetRows(build, detail)
	local tab = build.itemsTab
	local rows = { }
	for _, id in ipairs(tab.itemSetOrderList or { }) do
		local set = tab.itemSets[id]
		if set then
			local slots = { }
			for _, slot in ipairs(tab.orderedSlots or { }) do
				local entry = set[slot.slotName]
				local item = entry and tab.items[entry.selItemId]
				if item then
					local row = detail == "full" and Sheet.ItemFields(item) or { name = item.name, title = item.title, base = item.baseName, rarity = item.rarity }
					row.slot = slot.slotName
					slots[#slots + 1] = row
				end
			end
			rows[#rows + 1] = {
				id = id,
				title = set.title,
				active = id == tab.activeItemSetId,
				slotCount = #slots,
				slots = jsonArray(slots),
			}
		end
	end
	return jsonArray(rows)
end

local function buildSets(build, detail)
	local setups = Setups.List(build)
	return {
		itemSets = itemSetRows(build, detail),
		activeItemSet = build.itemsTab.activeItemSetId,
		weaponSets = Sheet.Inventory(build),
		savedSetups = setups.setups,
		activeSetup = setups.active,
	}
end

local function buildConfiguration(build, detail)
	local sections = Sheet.Config(build)
	if detail ~= "full" then
		for _, section in ipairs(sections) do
			for _, option in ipairs(section.options or { }) do
				option.tip = nil
				option.placeholder = nil
			end
		end
	end
	return {
		sections = sections,
		combat = Combat.Info(build),
		uptimes = Uptime.List(build),
	}
end

local function buildSelectedSkill(build, detail)
	local groups = Sheet.Skills(build)
	if detail ~= "full" then
		stripGemLines(groups)
	end
	local main
	for _, group in ipairs(groups) do
		if group.main then
			main = group
			break
		end
	end
	local rawGroup = build.skillsTab.socketGroupList[build.mainSocketGroup]
	local active = rawGroup and rawGroup.displaySkillList and rawGroup.displaySkillList[rawGroup.mainActiveSkill or 1]
	local effect = active and active.activeEffect and active.activeEffect.grantedEffect
	return {
		group = build.mainSocketGroup,
		label = rawGroup and (rawGroup.displayLabel or rawGroup.label) or nil,
		activeSkill = effect and { name = effect.name, id = effect.id } or nil,
		mainActiveSkill = rawGroup and (rawGroup.mainActiveSkill or 1) or nil,
		parts = main and main.parts or nil,
		part = main and main.part or nil,
		skills = main,
	}
end

local SQUIRE_EFFECT_ID = "SquireCompanionPlayer"

local function buildCompanion(build, detail)
	local foundGem
	for groupIndex, group in ipairs(build.skillsTab.socketGroupList or { }) do
		for slot, gem in ipairs(group.gemList or { }) do
			local gemData = gem.gemData
			local effect = gemData and gemData.grantedEffect
			if effect and effect.id == SQUIRE_EFFECT_ID then
				foundGem = {
					group = groupIndex,
					slot = slot,
					name = gem.nameSpec ~= nil and gem.nameSpec ~= "" and gem.nameSpec or gemData.name,
					gemId = gem.gemId or gemData.id,
					level = gem.level,
					selectedSetId = gem.skillMinionItemSet or gem.skillMinionItemSetCalcs,
				}
				break
			end
		end
		if foundGem then
			break
		end
	end
	local tab = build.itemsTab
	local sets = { }
	for _, id in ipairs(tab.itemSetOrderList or { }) do
		local set = tab.itemSets[id]
		if set and (set.title == "Squire" or (foundGem and id == foundGem.selectedSetId)) then
			local slots = { }
			for _, slot in ipairs(tab.orderedSlots or { }) do
				local entry = set[slot.slotName]
				local item = entry and tab.items[entry.selItemId]
				if item then
					local row = detail == "full" and Sheet.ItemFields(item) or { name = item.name, title = item.title, base = item.baseName, rarity = item.rarity }
					row.slot = slot.slotName
					slots[#slots + 1] = row
				end
			end
			sets[#sets + 1] = {
				id = id,
				title = set.title,
				active = id == tab.activeItemSetId,
				selectedForSquire = foundGem and id == foundGem.selectedSetId or false,
				slots = jsonArray(slots),
			}
		end
	end
	return {
		present = (foundGem ~= nil or #sets > 0) and true or false,
		gem = foundGem,
		itemSets = jsonArray(sets),
	}
end

local function numberOrNil(value)
	return finiteNumber(value) and value or nil
end

local function resistanceStats(output, element)
	local value = numberOrNil(output[element .. "Resist"])
	local missing = numberOrNil(output["Missing" .. element .. "Resist"])
	local cap = value and missing and value + missing or nil
	local row = {
		value = value,
		missing = missing,
		cap = cap,
		overCap = numberOrNil(output[element .. "ResistOverCap"]),
		total = numberOrNil(output[element .. "ResistTotal"]),
	}
	if row.value == nil and row.missing == nil and row.overCap == nil and row.total == nil then
		return nil
	end
	return row
end

local function buildStats(build)
	local output = build.calcsTab.mainOutput or { }
	local function values(names)
		local out = { }
		for _, name in ipairs(names) do
			local value = numberOrNil(output[name])
			if value ~= nil then
				out[name] = value
			end
		end
		return out
	end
	return {
		summary = statSummary(output),
		pools = values({
			"Life", "Mana", "EnergyShield", "Spirit", "SpiritUnreserved", "Ward", "TotalEHP",
		}),
		resourceCosts = values({
			"LifeCost", "ManaCost", "SpiritCost", "LifePerSecondCost", "ManaPerSecondCost",
			"EnergyShieldPerSecondCost", "RageCost", "SoulCost",
		}),
		recovery = values({
			"LifeRegen", "ManaRegen", "EnergyShieldRegen", "EnergyShieldRecharge",
			"LifeRecovery", "ManaRecovery", "EnergyShieldRecovery",
			"LifeReserved", "ManaReserved", "SpiritReserved",
			"LifeLeechRateTotal", "ManaLeechRateTotal", "EnergyShieldLeechRateTotal", "RageRegen", "RageRecovery",
		}),
		attributes = values({
			"Str", "Dex", "Int", "TotalAttr", "ReqStr", "ReqDex", "ReqInt",
		}),
		resistances = {
			Fire = resistanceStats(output, "Fire"),
			Cold = resistanceStats(output, "Cold"),
			Lightning = resistanceStats(output, "Lightning"),
			Chaos = resistanceStats(output, "Chaos"),
		},
		timing = values({
			"Speed", "CastRate", "HitSpeed", "Time", "HitTime", "Cooldown", "WeaponSwapSpeed",
		}),
		maxHit = values({
			"SecondMinimalMaximumHitTaken", "PhysicalMaximumHitTaken", "FireMaximumHitTaken",
			"ColdMaximumHitTaken", "LightningMaximumHitTaken", "ChaosMaximumHitTaken",
		}),
	}
end

local function buildParts(build, detail)
	if detail == "full" then
		return Parts.Snapshot(build)
	end
	local snap = Parts.Snapshot(build)
	return {
		summaryOnly = true,
		counts = {
			treeNodes = #(snap.tree and snap.tree.hashList or { }),
			items = #(snap.items or { }),
			skillGroups = #(snap.skills or { }),
			customMods = #(snap.config and snap.config.customModsList or { }),
			uptimes = #(snap.uptimes or { }),
		},
		level = snap.level,
		mainIndex = snap.mainIndex,
		mainGem = snap.mainGem,
		combat = snap.combat,
	}
end

function Inspect.Build(build, request)
	local current = requireBuild()
	request = type(request) == "table" and request or { }
	local detail = request.detail or "summary"
	if detail ~= "summary" and detail ~= "full" then
		error("build.inspect detail is 'summary' or 'full', not '" .. tostring(detail) .. "'", 0)
	end
	local sections = resolveSections(request)
	local out = { }
	for _, name in ipairs(sections) do
		if name == "summary" then
			out.summary = buildSummary(current, detail)
		elseif name == "equipment" then
			out.equipment = buildEquipment(current, detail)
		elseif name == "skills" then
			out.skills = buildSkills(current, detail)
		elseif name == "trees" then
			out.trees = buildTrees(current, detail)
		elseif name == "sets" then
			out.sets = buildSets(current, detail)
		elseif name == "configuration" then
			out.configuration = buildConfiguration(current, detail)
		elseif name == "selectedSkill" then
			out.selectedSkill = buildSelectedSkill(current, detail)
		elseif name == "companion" then
			out.companion = buildCompanion(current, detail)
		elseif name == "character" then
			out.character = Character.Info(current)
		elseif name == "stats" then
			out.stats = buildStats(current)
		elseif name == "parts" then
			out.parts = buildParts(current, detail)
		end
	end
	return { detail = detail, sections = jsonArray(copyList(sections)), build = out }
end

-- ----------------------------------------------------------------------------------------------------------------
-- Game data search
-- ----------------------------------------------------------------------------------------------------------------

local SEARCH_CATEGORIES = { "skills", "supports", "passives", "uniques", "bases", "runes", "modifiers" }
local CATEGORY_ALIASES = {
	skill = "skills", support = "supports", passive = "passives", unique = "uniques",
	base = "bases", rune = "runes", modifier = "modifiers", mod = "modifiers", mods = "modifiers",
}

local function resolveCategories(requested)
	if requested == nil then
		return { unpack(SEARCH_CATEGORIES) }
	end
	if type(requested) ~= "table" or #requested == 0 then
		error("data.search categories must be a non-empty array of category names", 0)
	end
	local valid = { }
	for _, name in ipairs(SEARCH_CATEGORIES) do valid[name] = true end
	local resolved, seen = { }, { }
	for _, raw in ipairs(requested) do
		local name = type(raw) == "string" and (CATEGORY_ALIASES[raw] or raw) or nil
		if not name or not valid[name] then
			error("unknown data.search category '" .. tostring(raw) .. "'; categories are " .. table.concat(SEARCH_CATEGORIES, ", "), 0)
		end
		if not seen[name] then
			seen[name] = true
			resolved[#resolved + 1] = name
		end
	end
	return resolved
end

local function ensureItemDatabases()
	if main and main.onFrameFuncs then
		local step = main.onFrameFuncs["LoadItems"]
		while step do
			step()
			step = main.onFrameFuncs["LoadItems"]
		end
	end
end

local function sortBy(arr, comparator)
	table.sort(arr, comparator)
end

local function addSearchRow(state, row, queryLower, text)
	if text:lower():find(queryLower, 1, true) == nil then
		return
	end
	state.total = state.total + 1
	if #state.rows < state.limit then
		state.rows[#state.rows + 1] = row
	end
end

local function modLineTexts(mod)
	local lines = { }
	for index = 1, #mod do
		local value = mod[index]
		if type(value) == "string" then
			lines[#lines + 1] = value
		end
	end
	local bonded = mod.bonded
	if type(bonded) == "table" then
		for index = 1, #bonded do
			if type(bonded[index]) == "string" then
				lines[#lines + 1] = bonded[index]
			end
		end
	end
	return lines
end

-- What a sentence of game text says about the thing it mentions, by its verbs.
-- shortcut: wording only, so it finds leads to read and not proven interactions; tag by stat id if it misses too much.
local ROLE_PATTERNS = {
	needs = { "consum", "expend", "requir", "can only", "while ", "if you", "if they", "that has been", "that have been",
		"when you", "against ", "primed for", "per ", "target an? ", "targets an? " },
	produces = { "gain", "grant", "generat", "inflict", "appl[yi]", "creat", "summon", "trigger", "chance to", "recover", "spawn",
		"build", "leav" },
	removes = { "ignor", "bypass", "skip", "not expend", "not consume", "do not", "does not", "cannot", "can't", "no longer", "without", "counts? as", "treated as",
		"^no ", " no ", "fewer", "reset", "restor", "additional cooldown use", "instead of", "threshold", "regardless" },
	converts = { "convert", "instead", "as extra", "as though", "counts? as", "treated as", "also appl", "equal to" },
}
local SEARCH_ROLES = { "needs", "produces", "removes", "converts" }

local function lineRoles(line)
	local text, roles = line:lower(), { }
	for _, role in ipairs(SEARCH_ROLES) do
		for _, pattern in ipairs(ROLE_PATTERNS[role]) do
			if text:find(pattern) then
				roles[#roles + 1] = role
				break
			end
		end
	end
	return roles
end

-- True when PoB does not (fully) turn this modifier into numbers, so a build using it is under-reported.
local function isUnparsed(line)
	local list, extra = modLib.parseMod((itemLib.applyRange(line, 1)))
	return not list or extra ~= nil
end

-- Game text often only names a buff ("Gain Finality for 0.5 seconds"); the game's keyword popup says what it does.
-- The popup sentences that answer this search, so an entry naming the buff can be found by what the buff does.
local function buffSentences(queryLower, role)
	local found = { }
	for _, id in ipairs(sortedKeys(data.keywordPopups or { })) do
		local popup = data.keywordPopups[id]
		local name, text = popup.name or "", popup.description or ""
		local isBuff = text:find("[Buff", 1, true) or text:find("[Debuff", 1, true) or text:find(" grants ", 1, true)
		if name ~= "" and isBuff and not name:lower():find(queryLower, 1, true) then
			text = text:gsub("%[([^%]|]+)%]", "%1"):gsub("%[[^%]|]+|([^%]]+)%]", "%1")
			for sentence in (text:gsub("[\r\n]+", "\n") .. "\n"):gsub("%. ", ".\n"):gmatch("([^\n]+)\n") do
				local roles = lineRoles(sentence)
				if sentence:lower():find(queryLower, 1, true) and (not role or isValueInArray(roles, role)) then
					found[#found + 1] = { name = name, line = sentence, roles = roles }
				end
			end
		end
	end
	return found
end

-- Whether an entry answers the search. With role or unparsed, one of its lines must both mention the query and fit;
-- those lines come back as the reason.
local function matchEntry(state, queryLower, searchText, getLines)
	if not state.byLine then
		return searchText:lower():find(queryLower, 1, true) ~= nil
	end
	local matches = { }
	for _, line in ipairs(getLines()) do
		local text = type(line) == "table" and line.text or line
		local answers = { }
		if text:lower():find(queryLower, 1, true) then
			local roles = lineRoles(text)
			if not state.role or isValueInArray(roles, state.role) then
				answers[1] = { line = text, roles = roles }
			end
		end
		for _, buff in ipairs(state.buffs) do
			if text:find(buff.name, 1, true) then
				answers[#answers + 1] = { line = text, roles = buff.roles, buff = buff.name, buffText = buff.line }
			end
		end
		if #answers > 0 then
			local unparsed
			if type(line) == "table" then unparsed = line.unparsed else unparsed = isUnparsed(line) end
			if not state.unparsed or unparsed then
				for _, answer in ipairs(answers) do
					answer.roles, answer.unparsed = jsonArray(copyList(answer.roles)), unparsed
					matches[#matches + 1] = answer
				end
			end
		end
	end
	return #matches > 0, jsonArray(matches)
end

-- A gem's own words: its description by sentence, then its level 20 stats with normal and alternate quality.
-- Description sentences carry no unparsed mark: PoB never reads them.
local gemLineCache = { }
local function gemLines(id, gemData)
	if gemLineCache[id] then return gemLineCache[id] end
	local lines, seen = { }, { }
	local function add(text, unparsed)
		text = StripEscapes(text)
		if text:match("%S") and not seen[text] then
			seen[text] = true
			lines[#lines + 1] = { text = text, unparsed = unparsed }
		end
	end
	local effects = { gemData.grantedEffect }
	for _, effect in ipairs(gemData.additionalGrantedEffects or { }) do effects[#effects + 1] = effect end
	for _, effect in ipairs(effects) do
		for sentence in ((effect.description or "") .. " "):gmatch("(.-%.)%s") do add(sentence) end
		for _, statSet in ipairs(effect.statSets or { }) do
			local level = effect.levels[20] and 20 or 1
			local stats = calcLib.buildSkillInstanceStats({ level = level, quality = 20 }, effect, statSet, true)
			local described, lineMap = data.describeStats(stats, statSet.statDescriptionScope)
			for _, line in ipairs(described) do
				local stat = lineMap[line]
				add(line, not (stat and statSet.statMap and statSet.statMap[stat]))
			end
		end
	end
	gemLineCache[id] = lines
	return lines
end

local function itemLines(item)
	local lines = { }
	for _, field in ipairs({ "implicitModLines", "explicitModLines", "enchantModLines", "runeModLines" }) do
		for _, line in ipairs(item[field] or { }) do
			if line.line and item:CheckModLineVariant(line) then
				lines[#lines + 1] = line.line
			end
		end
	end
	return lines
end

local function copyItemModTexts(item)
	local texts = { implicit = { }, explicit = { }, enchant = { }, rune = { } }
	local lists = {
		implicit = "implicitModLines", explicit = "explicitModLines",
		enchant = "enchantModLines", rune = "runeModLines",
	}
	for kind, field in pairs(lists) do
		for _, line in ipairs(item[field] or { }) do
			if line.line then
				texts[kind][#texts[kind] + 1] = tostring(line.line)
			end
		end
	end
	return texts
end

local function searchGems(state, build, categoriesWanted, queryLower)
	local wanted = categoriesWanted.skills or categoriesWanted.supports
	if not wanted then
		return
	end
	local ids = { }
	for id in pairs(data.gems or { }) do
		ids[#ids + 1] = id
	end
	sortBy(ids, function(a, b)
		local nameA = data.gems[a] and data.gems[a].name or a
		local nameB = data.gems[b] and data.gems[b].name or b
		if nameA ~= nameB then return nameA < nameB end
		return a < b
	end)
	for _, id in ipairs(ids) do
		local gemData = data.gems[id]
		local kind = Gems.Kind(gemData)
		local category = kind == "support" and "supports" or "skills"
		if categoriesWanted[category] then
			local effect = gemData.grantedEffect or { }
			local tags = sortedKeys(gemData.tags or { })
			local first = effect.levels and effect.levels[1]
			local searchText = table.concat({
				tostring(gemData.name or ""), tostring(id), tostring(gemData.gameId or ""),
				tostring(gemData.grantedEffectId or ""), tostring(effect.name or ""), tostring(effect.id or ""),
				tostring(kind), table.concat(tags, " "), tostring(gemData.tagString or ""),
				tostring(gemData.gemType or ""), tostring(gemData.gemFamily or ""),
			}, " ")
			local found, matches = matchEntry(state, queryLower, searchText, function() return gemLines(id, gemData) end)
			if found then
				state.total = state.total + 1
				if #state.rows < state.limit then
				local properties = {
					gameId = gemData.gameId,
					skillId = gemData.grantedEffectId,
					kind = kind,
					tier = gemData.Tier,
					tags = copyList(tags),
					tagString = gemData.tagString,
					gemType = gemData.gemType,
					family = gemData.gemFamily,
					weapon = safeCopy(gemData.weaponRequirements),
					attr = ({ "Str", "Dex", "Int" })[effect.color],
					reqStr = gemData.reqStr,
					reqDex = gemData.reqDex,
					reqInt = gemData.reqInt,
					levelRequirement = first and first.levelRequirement or nil,
					maxLevel = gemData.naturalMaxLevel,
					icon = effect.icon,
					legacy = effect.legacy and true or false,
					fromItem = effect.fromItem and true or false,
					fromTree = effect.fromTree and true or false,
					description = effect.description,
					castTime = effect.castTime,
					grantedEffect = {
						id = effect.id,
						name = effect.name,
						support = effect.support and true or false,
					},
				}
				state.rows[#state.rows + 1] = {
					kind = category == "supports" and "support" or "skill",
					id = id,
					name = gemData.name,
					matches = matches,
					properties = properties,
					applicable = not (effect.legacy and true) or false,
					sourceVersion = dataRevision(),
				}
				end
			end
		end
	end
end

local function searchPassives(state, build, queryLower)
	local tree, version
	if build and build.spec and build.spec.tree then
		tree = build.spec.tree
		version = build.spec.treeVersion
	elseif main and main.tree then
		if not main.tree[latestTreeVersion] then
			pcall(function() main:LoadTree(latestTreeVersion) end)
		end
		tree = main.tree[latestTreeVersion]
		version = latestTreeVersion
	end
	if not tree then
		return
	end
	local nodes = tree.nodes or { }
	local ids = { }
	for id in pairs(nodes) do ids[#ids + 1] = id end
	sortBy(ids, function(a, b)
		local na, nb = tonumber(a), tonumber(b)
		if na and nb then return na < nb end
		return tostring(a) < tostring(b)
	end)
	for _, id in ipairs(ids) do
		local node = nodes[id]
		local name = node.dn or node.name
		if name then
			local stats = node.sd or { }
			local statText = table.concat(stats, " ")
			local searchText = table.concat({
				tostring(name), tostring(id), tostring(node.type or ""), tostring(node.ascendancyName or ""), statText,
			}, " ")
			local found, matches = matchEntry(state, queryLower, searchText, function() return stats end)
			if found then
				state.total = state.total + 1
				if #state.rows < state.limit then
					state.rows[#state.rows + 1] = {
						kind = "passive",
						matches = matches,
						id = node.id or id,
						name = tostring(name),
						properties = {
							type = node.type,
							ascendancy = node.ascendancyName,
							stats = copyList(stats),
							allocated = node.alloc and true or false,
							isNotable = node.isNotable and true or false,
							isKeystone = node.isKeystone and true or false,
							isMastery = node.isMastery and true or false,
							nodeId = node.id or id,
						},
						applicable = true,
						sourceVersion = sourceRevisionVersion(version or latestTreeVersion),
					}
				end
			end
		end
	end
end

local function searchUniques(state, queryLower)
	ensureItemDatabases()
	local db = main and main.uniqueDB and main.uniqueDB.list
	if not db then return end
	local names = sortedKeys(db)
	for _, name in ipairs(names) do
		local item = db[name]
		local searchParts = {
			tostring(name), tostring(item.title or ""), tostring(item.baseName or ""),
			tostring(item.type or ""), tostring(item.rarity or ""), tostring(item.source or ""),
			tostring(item.league or ""),
		}
		for _, field in ipairs({ "implicitModLines", "explicitModLines", "enchantModLines", "runeModLines" }) do
			for _, line in ipairs(item[field] or { }) do
				searchParts[#searchParts + 1] = tostring(line.line or "")
			end
		end
		local searchText = table.concat(searchParts, " ")
		local found, matches = matchEntry(state, queryLower, searchText, function() return itemLines(item) end)
		if found then
			state.total = state.total + 1
			if #state.rows < state.limit then
				local properties = Sheet.ItemFields(item)
				local ok, raw = pcall(function() return item:BuildRaw() end)
				properties.raw = ok and raw or nil
				properties.modLines = copyItemModTexts(item)
				properties.source = item.source
				properties.league = item.league
				properties.requirements = safeCopy(item.requirements)
				properties.uniqueId = item.uniqueID
				state.rows[#state.rows + 1] = {
					kind = "unique",
					matches = matches,
					id = item.uniqueID or name,
					name = item.name or name,
					properties = properties,
					applicable = true,
					sourceVersion = dataRevision(),
				}
			end
		end
	end
end

local function searchBases(state, queryLower)
	local bases = data and data.itemBases or { }
	local ids = sortedKeys(bases)
	for _, id in ipairs(ids) do
		local base = bases[id]
		local tags = base.tags and sortedKeys(base.tags) or { }
		local searchText = table.concat({
			tostring(base.name or ""), tostring(id), tostring(base.type or ""), tostring(base.subType or ""),
			table.concat(tags, " "), tostring(base.implicit or ""),
		}, " ")
		local found, matches = matchEntry(state, queryLower, searchText, function() return base.implicit and { base.implicit } or { } end)
		if found then
			state.total = state.total + 1
			if #state.rows < state.limit then
				local properties = safeCopy(base) or { }
				properties.id = id
				properties.name = base.name
				properties.type = base.type
				properties.subType = base.subType
				properties.tags = copyList(tags)
				properties.implicit = base.implicit
				properties.implicitLines = copyList(base.implicitLines)
				properties.req = safeCopy(base.req)
				properties.hidden = base.hidden and true or false
				state.rows[#state.rows + 1] = {
					kind = "base",
					matches = matches,
					id = id,
					name = base.name or id,
					properties = properties,
					applicable = not (base.hidden and true) or false,
					sourceVersion = dataRevision(),
				}
			end
		end
	end
end

local function searchRunes(state, queryLower)
	local runes = data and data.itemMods and data.itemMods.Runes or { }
	local names = sortedKeys(runes)
	for _, name in ipairs(names) do
		local slots = runes[name]
		local searchParts, runeLines = { tostring(name) }, { }
		for slotName, slotData in pairs(slots) do
			searchParts[#searchParts + 1] = tostring(slotName)
			searchParts[#searchParts + 1] = tostring(slotData.type or "")
			for _, line in ipairs(modLineTexts(slotData)) do
				searchParts[#searchParts + 1] = line
				runeLines[#runeLines + 1] = line
			end
			for _, tag in ipairs(slotData.modTags or { }) do
				searchParts[#searchParts + 1] = tostring(tag)
			end
		end
		local searchText = table.concat(searchParts, " ")
		local found, matches = matchEntry(state, queryLower, searchText, function() return runeLines end)
		if found then
			state.total = state.total + 1
			if #state.rows < state.limit then
				local properties = { name = name, slots = { } }
				for slotName, slotData in pairs(slots) do
					local slot = {
						type = slotData.type,
						levelReq = slotData.levelReq,
						localMod = slotData.localMod,
						limit = slotData.limit,
						limitId = slotData.limitId,
						lines = copyList(modLineTexts(slotData)),
						modTags = copyList(slotData.modTags),
						statOrder = safeCopy(slotData.statOrder),
						isSocketBound = slotData.isSocketBound,
						canSocketInUniqueItems = slotData.canSocketInUniqueItems,
						canSocketInJewellery = slotData.canSocketInJewellery,
						canSocketInCorruptedSanctified = slotData.canSocketInCorruptedSanctified,
					}
					if type(slotData.bonded) == "table" then
						slot.bondedLines = copyList(modLineTexts({ slotData.bonded }))
					end
					properties.slots[slotName] = slot
				end
				state.rows[#state.rows + 1] = {
					kind = "rune",
					matches = matches,
					id = name,
					name = name,
					properties = properties,
					applicable = true,
					sourceVersion = dataRevision(),
				}
			end
		end
	end
end

local MODIFIER_LISTS = {
	"Item", "Exclusive", "Corrupted", "Desecrated", "Bloodmarked", "Jewel", "Flask", "Charm",
	"Prospero's Coin", "IncursionLimb",
}

local function modifierApplicable(mod)
	if type(mod.weightVal) ~= "table" or #mod.weightVal == 0 then
		return true
	end
	for _, weight in ipairs(mod.weightVal) do
		if type(weight) == "number" and weight > 0 then
			return true
		end
	end
	return false
end

local function searchModifiers(state, queryLower)
	local itemMods = data and data.itemMods or { }
	for _, listName in ipairs(MODIFIER_LISTS) do
		local list = itemMods[listName]
		if list then
			local ids = sortedKeys(list)
			for _, modId in ipairs(ids) do
				local mod = list[modId]
				local lines = modLineTexts(mod)
				local tags = mod.modTags or { }
				local searchText = table.concat({
					tostring(modId), tostring(listName), tostring(mod.type or ""), tostring(mod.affix or ""),
					tostring(mod.group or ""), table.concat(lines, " "), table.concat(tags, " "),
				}, " ")
				local found, matches = matchEntry(state, queryLower, searchText, function() return lines end)
				if found then
					state.total = state.total + 1
					if #state.rows < state.limit then
						local tradeHashes = { }
						if type(mod.tradeHashes) == "table" then
							for hash, tradeLines in pairs(mod.tradeHashes) do
								tradeHashes[#tradeHashes + 1] = { hash = tostring(hash), lines = copyList(tradeLines) }
							end
							table.sort(tradeHashes, function(a, b) return a.hash < b.hash end)
						end
						local properties = {
							sourceList = listName,
							type = mod.type,
							affix = mod.affix,
							group = mod.group,
							level = mod.level,
							levelReq = mod.levelReq,
							localMod = mod.localMod,
							lines = copyList(lines),
							modTags = copyList(tags),
							statOrder = safeCopy(mod.statOrder),
							weightKey = copyList(mod.weightKey),
							weightVal = copyList(mod.weightVal),
							tradeHashes = jsonArray(tradeHashes),
							limit = mod.limit,
							limitId = mod.limitId,
						}
						state.rows[#state.rows + 1] = {
							kind = "modifier",
							matches = matches,
							id = listName .. ":" .. modId,
							name = lines[1] or mod.affix or modId,
							properties = properties,
							applicable = modifierApplicable(mod),
							sourceVersion = dataRevision(),
						}
					end
				end
			end
		end
	end
end

function Inspect.SearchData(build, request)
	request = type(request) == "table" and request or { }
	if type(request.query) ~= "string" then
		error("data.search needs 'query' as a string", 0)
	end
	local categories = resolveCategories(request.categories)
	local limit = request.limit == nil and 50 or tonumber(request.limit)
	if not limit or limit ~= math.floor(limit) or limit < 1 then
		error("data.search limit is a whole number from 1 to 200, not '" .. tostring(request.limit) .. "'", 0)
	end
	if limit > 200 then
		limit = 200
	end
	if request.role ~= nil and not isValueInArray(SEARCH_ROLES, request.role) then
		error("unknown data.search role '" .. tostring(request.role) .. "'; roles are " .. table.concat(SEARCH_ROLES, ", "), 0)
	end
	if request.unparsed ~= nil and type(request.unparsed) ~= "boolean" then
		error("data.search unparsed is true or false", 0)
	end
	local current = build or getBuild()
	local wanted = { }
	for _, category in ipairs(categories) do wanted[category] = true end
	local state = { rows = { }, total = 0, limit = limit, role = request.role, unparsed = request.unparsed,
		byLine = request.role ~= nil or request.unparsed == true }
	local queryLower = request.query:lower()
	if state.byLine then
		state.buffs = buffSentences(queryLower, state.role)
	end
	if wanted.skills or wanted.supports then
		searchGems(state, current, wanted, queryLower)
	end
	if wanted.passives then
		searchPassives(state, current, queryLower)
	end
	if wanted.uniques then
		searchUniques(state, queryLower)
	end
	if wanted.bases then
		searchBases(state, queryLower)
	end
	if wanted.runes then
		searchRunes(state, queryLower)
	end
	if wanted.modifiers then
		searchModifiers(state, queryLower)
	end
	return {
		query = request.query,
		categories = jsonArray(categories),
		rows = jsonArray(state.rows),
		total = state.total,
		truncated = state.total > #state.rows,
		limit = limit,
	}
end

-- ----------------------------------------------------------------------------------------------------------------
-- Stat explanation
-- ----------------------------------------------------------------------------------------------------------------

local STAT_ALIASES = {
	HitDPS = "TotalDPS",
	AttackSpeed = "Speed",
	CastSpeed = "Speed",
}

local function resolveStatName(stat, output)
	if type(stat) ~= "string" then
		error("stat.explain needs 'stat' as a string", 0)
	end
	local resolved = STAT_ALIASES[stat] or stat
	-- Direct output field wins, including aliases already present in output
	if readOutputValue(output, resolved) ~= nil then
		return resolved, resolved
	end
	if readOutputValue(output, stat) ~= nil then
		return stat, stat
	end
	return resolved, resolved
end

local function statOutputInfo(stat, output)
	if stat:match("^Minion%.") then
		return stat:match("^Minion%.(.+)$"), true
	end
	if stat:match("^Minion%u") then
		return stat:sub(7), true
	end
	return stat, false
end

local function smallValue(value, depth, seen)
	depth = depth or 0
	if type(value) ~= "table" then
		if type(value) == "string" or type(value) == "number" or type(value) == "boolean" then
			return value
		end
		return nil
	end
	if depth >= 3 then
		return nil
	end
	seen = seen or { }
	if seen[value] then
		return nil
	end
	seen[value] = true
	local out = { }
	for key, item in pairs(value) do
		if type(key) == "string" or type(key) == "number" then
			local copy = smallValue(item, depth + 1, seen)
			if copy ~= nil then
				out[key] = copy
			end
		end
	end
	seen[value] = nil
	return out
end

local function sanitizeSlot(slot)
	local out = { }
	for key, value in pairs(slot) do
		if key == "item" then
			if type(value) == "table" then
				out.item = value.name or value.title or nil
			elseif type(value) == "string" then
				out.item = value
			end
		elseif type(value) == "string" or type(value) == "number" or type(value) == "boolean" then
			out[key] = value
		end
	end
	return out
end

local function sanitizeBreakdown(entry)
	local result = { stages = { }, rows = nil, columns = nil, slots = nil, reservations = nil, label = nil, footer = nil, radius = nil }
	if type(entry) ~= "table" then
		return result
	end
	for index = 1, #entry do
		local value = entry[index]
		if type(value) == "string" then
			result.stages[#result.stages + 1] = value
		elseif type(value) == "number" then
			result.stages[#result.stages + 1] = tostring(value)
		end
	end
	if entry.label then result.label = tostring(entry.label) end
	if entry.footer then result.footer = tostring(entry.footer) end
	if type(entry.radius) == "number" then result.radius = entry.radius end
	if type(entry.rowList) == "table" then
		local rows = { }
		for index, row in ipairs(entry.rowList) do
			rows[index] = smallValue(row) or { }
		end
		result.rows = jsonArray(rows)
	end
	if type(entry.colList) == "table" then
		result.columns = jsonArray(smallValue(entry.colList) or { })
	end
	if type(entry.slots) == "table" then
		local slots = { }
		for index, slot in ipairs(entry.slots) do
			slots[index] = sanitizeSlot(slot)
		end
		result.slots = jsonArray(slots)
	end
	if type(entry.reservations) == "table" then
		local reservations = { }
		for index, row in ipairs(entry.reservations) do
			reservations[index] = smallValue(row) or { }
		end
		result.reservations = jsonArray(reservations)
	end
	return result
end

local function parseSource(build, mod)
	local raw = mod.source
	local source = { raw = raw ~= "" and raw or nil }
	if not raw or raw == "" then
		source.kind = "unknown"
	elseif raw == "Base" then
		source.kind = "base"
		source.name = "Base"
	elseif raw:match("^Item:(%d+):(.+)$") then
		local itemId, itemName = raw:match("^Item:(%d+):(.+)$")
		source.kind = "item"
		source.id = tonumber(itemId) or itemId
		source.name = itemName
		local item = build and build.itemsTab and build.itemsTab.items[tonumber(itemId)]
		if item then
			source.name = item.name or itemName
		end
		if build and build.itemsTab then
			if type(mod.sourceSlot) == "string" then
				source.slot = mod.sourceSlot
			else
				for _, slot in ipairs(build.itemsTab.orderedSlots or { }) do
					if slot.selItemId == tonumber(itemId) then
						source.slot = slot.slotName
						break
					end
				end
			end
		end
	elseif raw:match("^Tree:(%-?%d+)$") then
		local treeId = raw:match("^Tree:(%-?%d+)$")
		local id = tonumber(treeId) or treeId
		source.kind = "passive"
		source.id = id
		local node = build and build.spec and (build.spec.nodes[id] or (build.spec.tree and build.spec.tree.nodes[id]))
		if node then
			source.name = node.dn or node.name
			source.nodeType = node.type
			source.ascendancy = node.ascendancyName
		else
			source.name = treeId
		end
	elseif raw:match("^Skill:(.+)$") then
		local skillId = raw:match("^Skill:(.+)$")
		source.kind = "gem"
		source.skillId = skillId
		source.name = (data and data.skills and data.skills[skillId] and data.skills[skillId].name) or skillId
		if build and build.skillsTab then
			for groupIndex, group in ipairs(build.skillsTab.socketGroupList or { }) do
				for slot, gem in ipairs(group.gemList or { }) do
					local gemData = gem.gemData
					local effect = gemData and gemData.grantedEffect
					if gemData and (gemData.grantedEffectId == skillId or (effect and effect.id == skillId)) then
						source.group = groupIndex
						source.slot = slot
						source.gemId = gemData.id
						source.gemName = gem.nameSpec ~= nil and gem.nameSpec ~= "" and gem.nameSpec or gemData.name
						source.name = source.gemName or source.name
						break
					end
				end
				if source.group then break end
			end
		end
	elseif raw == "Config" then
		source.kind = "config"
		source.name = "Config"
	elseif raw:match("^Many Sources:(.+)$") then
		source.kind = "many"
		source.name = raw:match("^Many Sources:(.+)$")
	elseif raw:match("^Rune:(.+)$") then
		source.kind = "rune"
		source.name = raw:match("^Rune:(.+)$")
	elseif raw:match("^Pantheon:(.+)$") then
		source.kind = "pantheon"
		source.name = raw:match("^Pantheon:(.+)$")
	elseif raw:match("^Spectre:(.+)$") then
		source.kind = "spectre"
		source.name = raw:match("^Spectre:(.+)$")
	elseif raw:match("^Custom:(.+)$") then
		source.kind = "custom"
		source.name = raw:match("^Custom:(.+)$")
	else
		local prefix, rest = raw:match("^([^:]+):?(.*)$")
		source.kind = prefix and prefix:lower() or "other"
		source.name = rest ~= "" and rest or raw
	end
	if mod.sourceSlot and not source.slot then
		source.slot = mod.sourceSlot
	end
	return source
end

local function modConditions(mod)
	local conditions = { }
	if type(mod[1]) == "table" then
		for _, tag in ipairs(mod[1]) do
			if type(tag) == "table" then
				local label
				if tag.type == "Condition" or tag.type == "ActorCondition" then
					local var = tag.var or (tag.varList and table.concat(tag.varList, "/")) or "?"
					label = (tag.neg and "Not " or "") .. tostring(var)
				elseif tag.type == "SkillName" then
					label = "SkillName:" .. tostring(tag.skillName or (tag.skillNameList and table.concat(tag.skillNameList, "/")) or "?")
				elseif tag.type == "SkillType" then
					label = "SkillType:" .. tostring(tag.skillType or (tag.skillTypeList and table.concat(tag.skillTypeList, "/")) or "?")
				elseif tag.type == "Multiplier" or tag.type == "MultiplierThreshold" then
					label = tostring(tag.type) .. ":" .. tostring(tag.var or (tag.varList and table.concat(tag.varList, "/")) or "?")
				elseif tag.type == "GemTag" then
					label = "GemTag:" .. tostring(tag.gemTag or (tag.gemTagList and table.concat(tag.gemTagList, "/")) or "?")
				elseif tag.type then
					label = tostring(tag.type) .. (tag.var and (":" .. tostring(tag.var)) or "")
				end
				if label then
					conditions[#conditions + 1] = label
				end
			end
		end
	end
	return jsonArray(conditions)
end

local function forEachMod(store, wantedNames, fn)
	if type(store) ~= "table" then return end
	if store.mods then
		for name, list in pairs(store.mods) do
			if not wantedNames or wantedNames[name] then
				for _, mod in ipairs(list) do
					fn(mod)
				end
			end
		end
	else
		for _, mod in ipairs(store) do
			if not wantedNames or wantedNames[mod.name] then
				fn(mod)
			end
		end
	end
end

local DAMAGE_MOD_NAMES = {
	"Damage", "PhysicalDamage", "FireDamage", "ColdDamage", "LightningDamage", "ChaosDamage",
	"ElementalDamage", "AttackDamage", "SpellDamage", "ProjectileDamage", "MinionDamage",
	"Speed", "CritChance", "CritMultiplier", "DpsMultiplier", "HitChance", "Accuracy",
}

local function wantedModNames(stat, actor)
	local names = { }
	local function add(name)
		if name then names[name] = true end
	end
	add(stat)
	if stat:match("Resist") and not stat:match("^Missing") then
		add("ElementalResist")
	end
	if stat == "Speed" or stat == "CastRate" or stat == "HitSpeed" then add("Speed") end
	if stat == "AverageHit" or stat == "AverageDamage" or stat == "TotalDPS" or stat == "CombinedDPS"
		or stat == "CombinedAvg" or stat == "FullDPS" or stat:match("DPS$") or stat == "TotalDot" then
		for _, name in ipairs(DAMAGE_MOD_NAMES) do add(name) end
	end
	if stat == "TotalEHP" or stat:match("MaximumHitTaken$") then
		for _, name in ipairs({ "Life", "Mana", "EnergyShield", "Armour", "Evasion", "DamageTaken", "PhysicalDamageReduction", "BlockChance", "SpellBlockChance" }) do add(name) end
	end
	if actor and actor.modDB and actor.modDB.mods then
		if stat == "EnergyShield" then
			add("EnergyShield")
		elseif stat == "Spirit" or stat == "SpiritUnreserved" then
			add("Spirit")
		end
	end
	return names
end

local function collectSources(build, actor, stat)
	local wantedNames = wantedModNames(stat, actor)
	local rows = { }
	local seen = { }
	local function addMod(mod)
		if not wantedNames[mod.name] then return end
		local source = parseSource(build, mod)
		local conditions = modConditions(mod)
		local value = type(mod.value) == "number" and mod.value or (type(mod.value) == "string" and mod.value or nil)
		local key = table.concat({
			tostring(source.kind), tostring(source.raw), tostring(mod.name), tostring(mod.type),
			tostring(value), tostring(mod.flags), tostring(mod.keywordFlags),
		}, "|")
		if not seen[key] then
			seen[key] = true
			rows[#rows + 1] = {
				modName = mod.name,
				modType = mod.type,
				value = value,
				flags = mod.flags,
				keywordFlags = mod.keywordFlags,
				source = source,
				conditions = conditions,
			}
		end
	end
	if actor and actor.modDB then
		forEachMod(actor.modDB, wantedNames, addMod)
	end
	local skill = actor and actor.mainSkill
	if skill then
		for _, store in ipairs({ skill.skillModList, skill.baseSkillModList, skill.extraSkillModList }) do
			forEachMod(store, wantedNames, addMod)
		end
	end
	sortBy(rows, function(a, b)
		local ka = table.concat({ tostring(a.source.kind), tostring(a.source.name or ""), tostring(a.source.slot or ""), tostring(a.source.group or ""), tostring(a.modName), tostring(a.modType), tostring(a.value or "") }, "|")
		local kb = table.concat({ tostring(b.source.kind), tostring(b.source.name or ""), tostring(b.source.slot or ""), tostring(b.source.group or ""), tostring(b.modName), tostring(b.modType), tostring(b.value or "") }, "|")
		return ka < kb
	end)
	return rows
end

local function matchesSourceFilter(source, filter)
	if type(filter) ~= "table" then
		return true
	end
	if filter.slot ~= nil then
		if source.slot ~= filter.slot and source.raw ~= nil and not tostring(source.raw):find(":" .. tostring(filter.slot), 1, true) then
			return false
		end
	end
	if filter.item ~= nil then
		local wanted = tostring(filter.item)
		if source.kind ~= "item" or (tostring(source.id) ~= wanted and not tostring(source.name or ""):lower():find(wanted:lower(), 1, true)) then
			return false
		end
	end
	if filter.gem ~= nil then
		local wanted = tostring(filter.gem)
		local lower = wanted:lower()
		if source.kind ~= "gem" or (tostring(source.gemId) ~= wanted and tostring(source.skillId) ~= wanted
			and not tostring(source.name or ""):lower():find(lower, 1, true)
			and not tostring(source.gemName or ""):lower():find(lower, 1, true)) then
			return false
		end
	end
	if filter.passive ~= nil then
		local wanted = tostring(filter.passive)
		if source.kind ~= "passive" or (tostring(source.id) ~= wanted and not tostring(source.name or ""):lower():find(wanted:lower(), 1, true)) then
			return false
		end
	end
	if filter.group ~= nil then
		local wanted = tostring(filter.group)
		if tostring(source.group or "") ~= wanted then
			return false
		end
	end
	return true
end

local function capsForStat(stat, output)
	local caps = { }
	local elem = stat:match("^(%u%l+)Resist$")
	if elem and stat ~= "EffectiveResist" then
		local value = numberOrNil(output[stat])
		local missing = numberOrNil(output["Missing" .. elem .. "Resist"])
		if value ~= nil or missing ~= nil then
			caps.min = data and data.misc and data.misc.ResistFloor or nil
			caps.max = value and missing and value + missing or nil
			caps.total = numberOrNil(output[elem .. "ResistTotal"])
			caps.overCap = numberOrNil(output[elem .. "ResistOverCap"])
		end
	end
	local maxField = output[stat .. "Max"]
	if numberOrNil(maxField) then
		caps.max = maxField
	end
	local capField = output[stat .. "Cap"]
	if numberOrNil(capField) then
		caps.cap = capField
	end
	return caps
end

local function collectConditions(build)
	local env = build.calcsTab.mainEnv or { }
	local seen, list = { }, { }
	local function add(name)
		if type(name) == "string" and not seen[name] then
			seen[name] = true
			list[#list + 1] = name
		end
	end
	for name in pairs(env.conditionsUsed or { }) do add(name) end
	for name in pairs(env.enemyConditionsUsed or { }) do add(name) end
	if env.modDB and type(env.modDB.conditions) == "table" then
		for name in pairs(env.modDB.conditions) do add(name) end
	end
	sortBy(list, function(a, b) return a < b end)
	return list
end

function Inspect.ExplainStat(build, request)
	local current = requireBuild()
	request = type(request) == "table" and request or { }
	if type(request.stat) ~= "string" or request.stat == "" then
		error("stat.explain needs 'stat' as a non-empty string", 0)
	end
	local detail = request.detail
	if detail == nil or detail == "" or detail == "full" then
		detail = "full"
	elseif detail == "summary" or detail == "brief" or detail == "short" then
		detail = "summary"
	else
		error("stat.explain detail is 'summary' or 'full', not '" .. tostring(detail) .. "'", 0)
	end
	local summaryDetail = detail == "summary"
	local output = current.calcsTab.mainOutput or { }
	local env = current.calcsTab.mainEnv or { }
	local stat, breakdownStat
	stat, breakdownStat = resolveStatName(request.stat, output)
	local field, isMinion = statOutputInfo(stat)
	if not isMinion then
		field = stat
	end
	local value = readOutputValue(output, stat)
	local info = metricInfo(stat, current)
	local actor = isMinion and env.minion or env.player
	local notes = { }
	if isMinion and not actor then
		notes[#notes + 1] = "PoB has no calculated minion actor for this build, so only available minion output fields were read."
	end
	local entry = actor and actor.breakdown and actor.breakdown[field]
	local supported = type(entry) == "table"
	local sanitized = supported and sanitizeBreakdown(entry) or { stages = { } }
	local sources = actor and collectSources(current, actor, field) or { }
	if request.source ~= nil then
		if type(request.source) ~= "table" then
			error("stat.explain 'source' must be an object such as { slot, item, gem, passive, group }", 0)
		end
		local filtered = { }
		for _, row in ipairs(sources) do
			if matchesSourceFilter(row.source, request.source) then
				filtered[#filtered + 1] = row
			end
		end
		sources = filtered
		if #sources == 0 then
			notes[#notes + 1] = "No contributing modifier matched the requested source drill-down."
		end
	end
	local sourceLimit = summaryDetail and 10 or 100
	local truncated = false
	if #sources > sourceLimit then
		local kept = { }
		for index = 1, sourceLimit do kept[index] = sources[index] end
		sources = kept
		truncated = true
		notes[#notes + 1] = "Contributing sources were truncated to " .. sourceLimit .. " rows."
	end
	local fullStages = sanitized.stages
	local stageLimit = summaryDetail and 20 or nil
	if stageLimit and #fullStages > stageLimit then
		local kept = { }
		for index = #fullStages - stageLimit + 1, #fullStages do
			kept[#kept + 1] = fullStages[index]
		end
		sanitized.stages = kept
		truncated = true
		notes[#notes + 1] = "Breakdown stages were truncated to the last " .. stageLimit .. " lines."
	end
	local conditionLimit = summaryDetail and 20 or 100
	local conditions = collectConditions(current)
	if #conditions > conditionLimit then
		local kept = { }
		for index = 1, conditionLimit do kept[index] = conditions[index] end
		conditions = kept
		truncated = true
		notes[#notes + 1] = "Condition list was truncated to " .. conditionLimit .. " entries."
	end
	local caps = capsForStat(field, output)
	local rounding = {
		raw = finiteNumber(value) and value or nil,
		display = fullStages[#fullStages],
		note = "raw is PoB's unrounded numeric output; breakdown lines keep PoB's own formatting",
	}
	local reason
	if not supported then
		reason = "PoB does not expose a structured breakdown for '" .. tostring(stat) .. "' in the main calculation env.breakdown table."
		notes[#notes + 1] = reason
		if #sources > 0 then
			notes[#notes + 1] = "sources lists raw modifiers for related stat names; it is not a structured formula breakdown."
		end
	elseif #sanitized.stages == 0 and not sanitized.rows and not sanitized.slots and not sanitized.reservations then
		notes[#notes + 1] = "PoB exposes a breakdown table for '" .. tostring(stat) .. "' but it contains no lines or rows in this calculation."
	end
	return {
		stat = request.stat,
		resolvedStat = stat,
		detail = detail,
		value = finiteNumber(value) and value or nil,
		label = info.label,
		unit = info.unit,
		kind = info.kind,
		supported = supported,
		reason = reason,
		breakdown = {
			stages = jsonArray(sanitized.stages),
			tables = (not summaryDetail) and sanitized.rows and jsonArray({ { label = sanitized.label, columns = sanitized.columns, rows = sanitized.rows, footer = sanitized.footer } }) or nil,
			slots = summaryDetail and nil or sanitized.slots,
			reservations = summaryDetail and nil or sanitized.reservations,
			sources = jsonArray(sources),
			conditions = jsonArray(conditions),
			caps = caps,
			rounding = rounding,
		},
		sources = jsonArray(sources),
		notes = jsonArray(notes),
		truncated = truncated or nil,
	}
end

-- ----------------------------------------------------------------------------------------------------------------
-- Checks with affected sources
-- ----------------------------------------------------------------------------------------------------------------

local function parseSlotGroupFromKey(key)
	local group, slot = key:match("^[^%.]+%.[^%.]+%.(%d+)%.(%d+)$")
	if not group then
		group, slot = key:match("^(%d+)%.(%d+)$")
	end
	return tonumber(group), tonumber(slot)
end

local function requirementSource(build, output, attr)
	local req = output["Req" .. attr .. "Item"]
	local source = { kind = "requirement", attribute = attr, need = numberOrNil(output["Req" .. attr]), have = numberOrNil(output[attr]) }
	if type(req) == "table" then
		if req.source == "Item" and req.sourceItem then
			source.kind = "item"
			source.id = req.sourceItem.id
			source.name = req.sourceItem.name
			if build and build.itemsTab then
				for _, slot in ipairs(build.itemsTab.orderedSlots or { }) do
					if slot.selItemId == req.sourceItem.id then
						source.slot = slot.slotName
						break
					end
				end
			end
		elseif req.source == "Gem" and req.sourceGem then
			source.kind = "gem"
			source.name = req.sourceGem.nameSpec ~= nil and req.sourceGem.nameSpec ~= "" and req.sourceGem.nameSpec
				or (req.sourceGem.gemData and req.sourceGem.gemData.name)
			source.gemId = req.sourceGem.gemId or (req.sourceGem.gemData and req.sourceGem.gemData.id)
		elseif req.source == "Support Gems" then
			source.kind = "support_gems"
			source.name = "support gems"
		elseif req.source then
			source.kind = tostring(req.source):lower():gsub("%s+", "_")
		end
		if req.sourceSlot then
			source.slot = req.sourceSlot
		end
	elseif type(req) == "string" then
		source.name = req
	end
	if type(req) == "table" and req.sourceGem then
		source.name = source.name or (req.sourceGem.gemData and req.sourceGem.gemData.name)
	end
	return source
end

function Inspect.Checks(build)
	local current = requireBuild()
	local result = Checks.Run(current)
	local output = current.calcsTab.mainOutput or { }
	local affected = { }
	local function addAffected(key, source, detail)
		affected[#affected + 1] = { key = key, source = source, detail = detail }
	end
	for _, problem in ipairs(result.problems or { }) do
		local key = problem.key
		local detail = problem.detail ~= "" and problem.detail or problem.title
		local added = 0
		if key:match("^attribute%.") then
			local attr = key:match("^attribute%.(.+)$")
			addAffected(key, requirementSource(current, output, attr), detail)
			added = added + 1
		elseif key:match("^resist%.") then
			local elem = key:match("^resist%.(.+)$")
			addAffected(key, {
				kind = "stat",
				stat = elem .. "Resist",
				value = numberOrNil(output[elem .. "Resist"]),
				missing = numberOrNil(output["Missing" .. elem .. "Resist"]),
			}, detail)
			added = added + 1
		end
		if problem.slot or problem.item then
			local source = { kind = "slot", slot = problem.slot, name = problem.item }
			if problem.item and current.itemsTab then
				for _, item in pairs(current.itemsTab.items) do
					if item.name == problem.item then
						source.itemId = item.id
						break
					end
				end
				for _, slot in ipairs(current.itemsTab.orderedSlots or { }) do
					local item = current.itemsTab.items[slot.selItemId]
					if item and item.name == problem.item and (not problem.slot or slot.slotName == problem.slot) then
						source.slot = slot.slotName
						source.itemId = item.id
						break
					end
				end
			end
			addAffected(key, source, detail)
			added = added + 1
		end
		if problem.group then
			local groupIndex, slotIndex = parseSlotGroupFromKey(key)
			local source = { kind = "group", group = problem.group, slot = slotIndex or nil }
			local group = current.skillsTab.socketGroupList[problem.group]
			if group then
				source.name = group.displayLabel or group.label
				if slotIndex and group.gemList and group.gemList[slotIndex] then
					local gem = group.gemList[slotIndex]
					local gemData = gem.gemData
					source.gem = {
						id = gem.gemId or (gemData and gemData.id),
						name = gem.nameSpec ~= nil and gem.nameSpec ~= "" and gem.nameSpec or (gemData and gemData.name),
						slot = slotIndex,
					}
				end
			end
			addAffected(key, source, detail)
			added = added + 1
		elseif key:match("^gem%.") or key:match("^support%.") then
			local groupIndex, slotIndex = parseSlotGroupFromKey(key)
			if groupIndex then
				local source = { kind = "group", group = groupIndex, slot = slotIndex }
				local group = current.skillsTab.socketGroupList[groupIndex]
				if group then
					source.name = group.displayLabel or group.label
					if slotIndex and group.gemList and group.gemList[slotIndex] then
						local gem = group.gemList[slotIndex]
						local gemData = gem.gemData
						source.gem = {
							id = gem.gemId or (gemData and gemData.id),
							name = gem.nameSpec ~= nil and gem.nameSpec ~= "" and gem.nameSpec or (gemData and gemData.name),
							slot = slotIndex,
						}
					end
				end
				addAffected(key, source, detail)
				added = added + 1
			end
		end
		if key:match("^skill%.") then
			local env = current.calcsTab.mainEnv or { }
			local skill = env.player and env.player.mainSkill
			local effect = skill and skill.activeEffect and skill.activeEffect.grantedEffect
			addAffected(key, { kind = "skill", name = effect and effect.name or nil, id = effect and effect.id or nil, group = current.mainSocketGroup }, detail)
			added = added + 1
		end
		if key:match("^config%.") then
			addAffected(key, { kind = "config", setting = "custom modifiers" }, detail)
			added = added + 1
		elseif key:match("^pob%.warning") then
			addAffected(key, { kind = "pob_warning" }, detail)
			added = added + 1
		elseif key == "uptimes.approximation" then
			addAffected(key, { kind = "uptimes" }, detail)
			added = added + 1
		end
		if added == 0 then
			addAffected(key, { kind = "check", key = key }, detail)
		end
	end
	return {
		problems = result.problems,
		counts = result.counts,
		affected = jsonArray(affected),
	}
end

-- ----------------------------------------------------------------------------------------------------------------
-- Candidate ranking
-- ----------------------------------------------------------------------------------------------------------------

local function candidateLimit(request)
	if request.limit == nil then
		return nil
	end
	local limit = tonumber(request.limit)
	if not limit or limit ~= math.floor(limit) or limit < 1 then
		error("rank.candidates limit is a positive whole number, not '" .. tostring(request.limit) .. "'", 0)
	end
	return limit
end

local function candidateSortEnabled(request)
	if request.sort == nil then
		return true
	end
	if type(request.sort) ~= "boolean" then
		error("rank.candidates sort is true or false, not '" .. tostring(request.sort) .. "'", 0)
	end
	return request.sort
end

local function applyCandidateLimit(rows, sorted, total, limit)
	local outRows = rows
	if limit then
		outRows = { }
		for index = 1, math.min(limit, #rows) do outRows[index] = rows[index] end
		outRows = jsonArray(outRows)
	else
		outRows = jsonArray(outRows)
	end
	local outSorted
	if sorted then
		outSorted = sorted
		if limit then
			outSorted = { }
			for index = 1, math.min(limit, #sorted) do outSorted[index] = sorted[index] end
			outSorted = jsonArray(outSorted)
		else
			outSorted = jsonArray(outSorted)
		end
	end
	return outRows, outSorted, total > #outRows
end

local function priceFor(request, id, name)
	local prices = request and request.prices
	if type(prices) ~= "table" then return nil end
	return tonumber(prices[tostring(id)] or prices[id] or (name and prices[name]) or (name and prices[tostring(name)]))
end

local function checkBudget(request)
	if request.budget == nil then return nil end
	local budget = tonumber(request.budget)
	if type(budget) ~= "number" or budget ~= budget or budget == math.huge or budget == -math.huge or budget < 0 then
		error("budget must be a non-negative number, not '" .. tostring(request.budget) .. "'", 0)
	end
	return budget
end

local function applyPriceBudget(row, request, id, name, benefit)
	local cost = priceFor(request, id, name)
	if cost == nil then return end
	row.cost = cost
	row.costKnown = true
	if type(benefit) == "number" then
		if cost > 0 then
			row.ratio = benefit / cost
		else
			row.ratio = benefit
		end
	end
	local budget = checkBudget(request)
	if budget ~= nil then
		row.withinBudget = cost <= budget
		if not row.withinBudget then
			row.eligible = false
			row.reasons = row.reasons or jsonArray({ })
			table.insert(row.reasons, ("costs %s, over the %s budget"):format(tostring(cost), tostring(budget)))
		elseif row.eligible == nil then
			row.eligible = true
		end
	end
end

local function candidateSortValue(row)
	if type(row.value) == "number" and finiteNumber(row.value) then
		return row.value
	end
	if type(row.benefit) == "number" and finiteNumber(row.benefit) then
		return row.benefit
	end
	return nil
end

local function candidateUsable(row)
	if row.usable == false then return false end
	if row.eligible == false then return false end
	if row.ranked == false then return false end
	return true
end

local function sortCandidates(rows)
	local sorted = { }
	for index, row in ipairs(rows) do sorted[index] = row end
	table.sort(sorted, function(a, b)
		local ua, ub = candidateUsable(a), candidateUsable(b)
		if ua ~= ub then
			return ua
		end
		local va, vb = candidateSortValue(a), candidateSortValue(b)
		if (va ~= nil) ~= (vb ~= nil) then
			return va ~= nil
		end
		if va ~= nil and vb ~= nil and va ~= vb then
			return va > vb
		end
		local ba = tostring(a.id or a.name or "")
		local bb = tostring(b.id or b.name or "")
		if ba ~= bb then return ba < bb end
		return tostring(a.slot or "") < tostring(b.slot or "")
	end)
	return sorted
end

local function nodeCandidateRow(entry, node)
	return {
		id = entry and entry.id or (node and node.id),
		name = entry and entry.name or (node and node.dn),
		type = entry and entry.type or (node and node.type),
		ascendancy = entry and entry.ascendancy or (node and node.ascendancyName),
		alloc = entry and entry.alloc or (node and node.alloc and true or false),
		allocated = entry and entry.alloc or (node and node.alloc and true or false),
		distance = entry and entry.distance,
		singleStat = entry and entry.singleStat,
		pathPower = entry and entry.pathPower,
		offence = entry and entry.offence,
		defence = entry and entry.defence,
		value = entry and (entry.singleStat or entry.pathPower) or nil,
		available = entry ~= nil,
	}
end

local function candidateWarnings(request)
	local warnings = { }
	if request.constraints ~= nil and type(request.constraints) ~= "table" then
		error("rank.candidates constraints must be an object", 0)
	end
	if request.prices ~= nil and type(request.prices) ~= "table" then
		error("rank.candidates prices must be an object", 0)
	end
	if request.maxPoints ~= nil and (not tonumber(request.maxPoints) or tonumber(request.maxPoints) < 0) then
		error("rank.candidates maxPoints must be a non-negative number", 0)
	end
	return warnings
end

local function candidatesNode(build, request)
	local stat = request.metric or request.stat or "CombinedDPS"
	NodePower.FindStat(stat)
	local warnings = candidateWarnings(request)
	local stopReason = nil
	local evaluated = 0
	local maxPoints = request.maxPoints and tonumber(request.maxPoints) or nil
	local opts = {
		stat = stat,
		maxDepth = tonumber(request.maxDepth) or nil,
		cluster = request.cluster and true or false,
	}
	local power = NodePower.RunAll(build, opts)
	local byId = { }
	for _, entry in ipairs(power.nodes or { }) do
		stopReason = Work.Poll()
		if stopReason then break end
		byId[entry.id] = entry
	end
	local supplied = nil
	if request.candidates ~= nil then
		if type(request.candidates) ~= "table" then
			error("rank.candidates 'candidates' for nodes is an array of node ids", 0)
		end
		supplied = { }
		for _, candidate in ipairs(request.candidates) do
			stopReason = Work.Poll()
			if stopReason then break end
			local rawId = type(candidate) == "table" and (candidate.id or candidate.node or candidate.nodeId) or candidate
			local node = build.spec.nodes[tonumber(rawId)]
			if not node then
				error("there is no passive node " .. tostring(rawId) .. " in this tree", 0)
			end
			supplied[#supplied + 1] = {
				node = node,
				cost = type(candidate) == "table" and candidate.cost or nil,
			}
		end
	end
	local plannerById = { }
	local scenario
	local constraintAggregation = request.constraintAggregation
	if constraintAggregation == nil and type(request.constraints) == "table" then
		constraintAggregation = request.constraints.aggregation
	end
	local baseStateConstraints
	local wantsPlanner = supplied and (request.constraints ~= nil or request.prices ~= nil
		or request.budget ~= nil or maxPoints ~= nil or request.constraintAggregation ~= nil)
	if wantsPlanner then
		local plannerCandidates = { }
		for _, entry in ipairs(supplied) do
			plannerCandidates[#plannerCandidates + 1] = { kind = "node", id = entry.node.id, cost = entry.cost }
		end
		local ok, result = pcall(Planner.Upgrades, build, {
			stat = stat,
			candidatesOnly = true,
			includeNodes = false,
			includeItems = false,
			candidates = plannerCandidates,
			constraints = request.constraints,
			constraintAggregation = request.constraintAggregation,
			prices = request.prices,
			budget = request.budget,
			maxPoints = maxPoints,
			limit = 0,
		})
		if ok then
			if result.partial then stopReason = stopReason or result.stopReason end
			scenario = result.scenario
			constraintAggregation = result.constraintAggregation
			baseStateConstraints = result.stateConstraints
			for _, row in ipairs(result.rows or { }) do
				if row.id ~= nil then plannerById[row.id] = row end
			end
		else
			warnings[#warnings + 1] = "Planner constraint evaluation failed: " .. tostring(result)
		end
	end
	local function makeRow(node, suppliedEntry)
		local entry = byId[node.id]
		local row = nodeCandidateRow(entry, node)
		row.value = entry and entry.singleStat or nil
		row.points = node.path and #node.path or nil
		if maxPoints and not node.alloc and row.points and row.points > maxPoints then
			row.usable = false
			row.eligible = false
			row.reasons = jsonArray({ ("path needs %d points, over maxPoints %d"):format(row.points, maxPoints) })
		end
		local plannerRow = plannerById[node.id]
		if plannerRow then
			row.eligible = plannerRow.eligible
			row.reasons = plannerRow.reasons
			row.cost = plannerRow.cost
			row.costKnown = plannerRow.costKnown
			row.ratio = plannerRow.ratio
			row.withinBudget = plannerRow.withinBudget
			row.benefit = plannerRow.benefit
			row.constraintAggregation = plannerRow.constraintAggregation
			row.stateConstraints = plannerRow.stateConstraints
			row.constraintChecked = true
		elseif suppliedEntry then
			local cost = suppliedEntry.cost or priceFor(request, node.id, node.dn)
			if cost ~= nil then
				row.cost = tonumber(cost)
				row.costKnown = true
				local benefit = type(row.value) == "number" and row.value or nil
				if benefit then
					row.ratio = row.cost > 0 and benefit / row.cost or benefit
				end
				local budget = checkBudget(request)
				if budget ~= nil and row.cost > budget then
					row.withinBudget = false
					row.eligible = false
					row.reasons = row.reasons or jsonArray({ })
					table.insert(row.reasons, ("costs %s, over the %s budget"):format(tostring(row.cost), tostring(budget)))
				elseif budget ~= nil then
					row.withinBudget = true
				end
			end
		end
		return row
	end
	local rows = { }
	if supplied then
		for _, entry in ipairs(supplied) do
			stopReason = Work.Poll()
			if stopReason then break end
			evaluated = evaluated + 1
			local row = makeRow(entry.node, entry)
			rows[#rows + 1] = row
		end
	else
		if request.constraints ~= nil then
			warnings[#warnings + 1] = "constraints for catalogued node candidates are only evaluated when candidates are supplied; use candidates with explicit node ids."
		end
		for _, entry in ipairs(power.nodes or { }) do
			stopReason = Work.Poll()
			if stopReason then break end
			evaluated = evaluated + 1
			local node = build.spec.nodes[entry.id]
			if node then
				local row = makeRow(node, nil)
				if request.prices ~= nil or request.budget ~= nil then
					applyPriceBudget(row, request, node.id, node.dn, row.value)
				end
				rows[#rows + 1] = row
			end
		end
		table.sort(rows, function(a, b)
			local na, nb = tonumber(a.id), tonumber(b.id)
			if na and nb then return na < nb end
			return tostring(a.id) < tostring(b.id)
		end)
	end
	local sorted = candidateSortEnabled(request) and sortCandidates(rows) or nil
	local total = #rows
	local limit = candidateLimit(request)
	local outRows, outSorted, truncated = applyCandidateLimit(rows, sorted, total, limit)
	local info = metricInfo(stat, build)
	local result = {
		kind = "node",
		metric = stat,
		metricLabel = info.label,
		metricInfo = info,
		base = numberOrNil(power.powerMax and power.powerMax.singleStat) or numberOrNil(power.powerMax and power.powerMax.offence) or 0,
		powerMax = power.powerMax,
		rows = outRows,
		sorted = outSorted,
		total = total,
		truncated = truncated or stopReason ~= nil,
		constraintAggregation = constraintAggregation,
		stateConstraints = baseStateConstraints,
		scenario = scenario or Combat.Scenario(build),
		warnings = jsonArray(warnings),
		coverage = { candidatesRequested = total, candidatesEvaluated = evaluated, rows = #outRows, complete = stopReason == nil and not truncated },
	}
	if stopReason then
		Work.Mark(result, stopReason, { candidatesRequested = total, candidatesEvaluated = evaluated, rows = #outRows, complete = false })
	end
	return result
end

local function extractGemCandidates(list)
	local ids = { }
	for _, entry in ipairs(list) do
		local id = type(entry) == "table" and (entry.id or entry.gemId) or entry
		if type(id) ~= "string" then
			error("gem candidates are gem ids (strings) or { id = ... } objects", 0)
		end
		ids[#ids + 1] = id
	end
	return ids
end

local function candidatesGem(build, request)
	local warnings = candidateWarnings(request)
	local groupArg = request.group
	if groupArg == nil then groupArg = build.mainSocketGroup end
	local slot = request.slot
	if slot == nil then
		local group = build.skillsTab.socketGroupList[tonumber(groupArg) or build.mainSocketGroup]
		slot = group and (#group.gemList + 1) or 1
	end
	-- rank.candidates uses 'kind' for the candidate type ("gem"); the gem socket kind is separate
	local socketKind = request.gemKind or request.socketKind
	if socketKind == "gem" then socketKind = nil end
	local metric = request.metric or request.stat
	if request.constraints ~= nil and next(request.constraints) ~= nil then
		warnings[#warnings + 1] = "constraints are not evaluated for gem candidates: Gems.Run returns only the selected stat, not defensive outputs."
	end
	if request.maxPoints ~= nil then
		warnings[#warnings + 1] = "maxPoints applies to node candidates only and was ignored for gems."
	end
	local candidates = Gems.Candidates(build, {
		group = groupArg,
		slot = slot,
		kind = socketKind,
		stat = metric,
		level = request.level,
		measure = request.measure,
	})
	local ids
	if request.candidates ~= nil then
		if type(request.candidates) ~= "table" then
			error("rank.candidates 'candidates' for gems is an array of gem ids", 0)
		end
		ids = extractGemCandidates(request.candidates)
	else
		ids = { }
		for _, id in ipairs(candidates.ids or { }) do ids[#ids + 1] = id end
	end
	local run = Gems.Run(build, {
		group = groupArg,
		slot = slot,
		kind = socketKind or candidates.kind,
		ids = ids,
		stat = metric or candidates.stat,
		level = request.level,
		measure = request.measure,
	})
	local byId = { }
	for _, row in ipairs(run.rows or { }) do
		byId[row.id] = row
	end
	local base = numberOrNil(run.base) or 0
	local rows = { }
	local stopReason = nil
	local evaluated = 0
	for _, id in ipairs(ids) do
		stopReason = Work.Poll()
		if stopReason then break end
		evaluated = evaluated + 1
		local row = byId[id]
		if not row then
			row = { id = id, usable = false, reason = "PoB did not return a value for this gem", value = nil }
		end
		local gemData = build.data.gems[id]
		row.kind = "gem"
		row.name = gemData and gemData.name or id
		if type(row.value) == "number" then
			row.benefit = row.value - base
		end
		applyPriceBudget(row, request, id, row.name, row.benefit)
		rows[#rows + 1] = row
	end
	local sorted = candidateSortEnabled(request) and sortCandidates(rows) or nil
	local total = #ids
	local limit = candidateLimit(request)
	local outRows, outSorted, truncated = applyCandidateLimit(rows, sorted, total, limit)
	local metricId = run.stat or candidates.stat
	local info = metricInfo(metricId, build)
	local result = {
		kind = "gem",
		metric = metricId,
		metricLabel = info.label,
		metricInfo = info,
		base = base,
		group = candidates.group,
		slot = candidates.slot or slot,
		socketKind = run.kind or candidates.kind,
		measure = run.measure,
		rows = outRows,
		sorted = outSorted,
		total = total,
		truncated = truncated or stopReason ~= nil,
		scenario = Combat.Scenario(build),
		warnings = jsonArray(warnings),
		coverage = { candidatesRequested = #ids, candidatesEvaluated = evaluated, rows = #outRows, complete = stopReason == nil and not truncated },
	}
	if stopReason then
		Work.Mark(result, stopReason, { candidatesRequested = #ids, candidatesEvaluated = evaluated, rows = #outRows, complete = false })
	end
	return result
end

local function normalizeItemCandidate(candidate, defaultSlot)
	if type(candidate) == "string" then
		return { kind = "item", item = { raw = candidate }, slot = defaultSlot }
	end
	if type(candidate) ~= "table" then
		error("item candidates are objects such as { raw = ... } or { db = 'unique', name = ... }", 0)
	end
	if candidate.item and type(candidate.item) == "table" then
		return { kind = "item", item = candidate.item, slot = candidate.slot or defaultSlot, cost = candidate.cost }
	end
	local ref = { }
	if candidate.id ~= nil then ref.id = candidate.id end
	if candidate.db ~= nil then
		ref.db = candidate.db
		ref.name = candidate.name
	end
	if candidate.raw ~= nil then ref.raw = candidate.raw end
	if next(ref) == nil and candidate.name ~= nil then
		ref.name = candidate.name
	end
	return { kind = "item", item = ref, slot = candidate.slot or defaultSlot, cost = candidate.cost }
end

local function candidateItemName(build, candidate)
	local ref = candidate.item or { }
	if ref.id ~= nil and build.itemsTab and build.itemsTab.items[tonumber(ref.id)] then
		return build.itemsTab.items[tonumber(ref.id)].name
	end
	if ref.raw then
		local ok, item = pcall(function() return new("Item"):Item(ref.raw) end)
		if ok and item then
			return item.name or item.baseName or ref.raw:match("[^\n]+")
		end
		return ref.raw:match("[^\n]+")
	end
	if ref.name then return ref.name end
	return "item"
end

local function baseValueForMetric(build, metricId)
	local profile = Combat.Get(build)
	local output = Combat.AverageOutput(build, profile, function()
		local _, calcBase = build.calcsTab:GetMiscCalculator()
		return calcBase or build.calcsTab.mainOutput or { }
	end)
	for _, entry in ipairs(data.powerStatList or { }) do
		if entry.stat == metricId then
			local ok, value = pcall(data.powerStatList.GetFromOutput, output, entry)
			if ok and finiteNumber(value) then
				return value
			end
		end
	end
	return numberOrNil(readOutputValue(output, metricId)) or 0
end

local function candidatesItem(build, request)
	local warnings = candidateWarnings(request)
	local metric = request.metric or request.stat or "CombinedDPS"
	local rows = { }
	local base
	local scenario
	local constraintAggregation
	local baseStateConstraints
	local limit = candidateLimit(request)
	local stopReason = nil
	local evaluated = 0
	if request.candidates ~= nil then
		if type(request.candidates) ~= "table" then
			error("rank.candidates 'candidates' for items is an array of item candidate objects", 0)
		end
		if request.maxPoints ~= nil then
			warnings[#warnings + 1] = "maxPoints applies to node candidates only and was ignored for items."
		end
		for _, rawCandidate in ipairs(request.candidates) do
			stopReason = Work.Poll()
			if stopReason then break end
			evaluated = evaluated + 1
			local candidate = normalizeItemCandidate(rawCandidate, request.slot)
			local result = Planner.Upgrades(build, {
				stat = metric,
				candidatesOnly = true,
				includeNodes = false,
				includeItems = false,
				candidates = { candidate },
				budget = request.budget,
				constraints = request.constraints,
				constraintAggregation = request.constraintAggregation,
				prices = request.prices,
				limit = 0,
			})
			if result.partial then stopReason = stopReason or result.stopReason end
			if base == nil then base = result.base end
			scenario = scenario or result.scenario
			constraintAggregation = constraintAggregation or result.constraintAggregation
			baseStateConstraints = baseStateConstraints or result.stateConstraints
			if result.rows and result.rows[1] then
				local row = result.rows[1]
				row.kind = "item"
				row.name = row.name or candidateItemName(build, candidate)
				row.id = candidate.item and (candidate.item.id or candidate.item.name or candidate.item.db or candidate.item.raw) or row.name
				rows[#rows + 1] = row
			else
				rows[#rows + 1] = {
					kind = "item",
					id = candidate.item and (candidate.item.id or candidate.item.name or candidate.item.db or candidate.item.raw) or nil,
					name = candidateItemName(build, candidate),
					slot = candidate.slot,
					ranked = false,
					usable = false,
					baseValue = result.base,
					constraintAggregation = result.constraintAggregation,
					note = "Planner.Upgrades returned no row for this candidate (no positive benefit, equippable slot, or unsupported item data).",
				}
			end
		end
		if base == nil then base = baseValueForMetric(build, metric) end
	else
		local db = request.db or "unique"
		if request.constraints ~= nil and next(request.constraints) ~= nil then
			warnings[#warnings + 1] = "catalogued item candidates use Items.Power and are not constraint-checked; supply candidates to evaluate constraints via Planner.Upgrades."
		end
		if request.maxPoints ~= nil then
			warnings[#warnings + 1] = "maxPoints applies to node candidates only and was ignored for items."
		end
		local names = request.names
		if names == nil then
			ensureItemDatabases()
			local uniqueNames = {}
			if main and main.uniqueDB and main.uniqueDB.list then
				for name in pairs(main.uniqueDB.list) do
					if request.search == nil or tostring(name):lower():find(tostring(request.search):lower(), 1, true) then
						uniqueNames[#uniqueNames + 1] = name
					end
				end
			end
			table.sort(uniqueNames)
			names = uniqueNames
		end
		local power = Items.Power(build, { db = db, names = names, stat = metric })
		local baseValue = baseValueForMetric(build, metric)
		for _, row in ipairs(power.rows or { }) do
			stopReason = Work.Poll()
			if stopReason then break end
			evaluated = evaluated + 1
			row.kind = "item"
			row.id = row.name
			row.usable = finiteNumber(row.value)
			if type(row.value) == "number" then
				row.benefit = row.value - baseValue
			end
			applyPriceBudget(row, request, row.name, row.name, row.benefit)
			rows[#rows + 1] = row
		end
		base = baseValue
	end
	local sorted = candidateSortEnabled(request) and sortCandidates(rows) or nil
	local total = #rows
	local outRows, outSorted, truncated = applyCandidateLimit(rows, sorted, total, limit)
	local info = metricInfo(metric, build)
	local result = {
		kind = "item",
		metric = metric,
		metricLabel = info.label,
		metricInfo = info,
		base = numberOrNil(base) or 0,
		rows = outRows,
		sorted = outSorted,
		total = total,
		truncated = truncated or stopReason ~= nil,
		constraintAggregation = constraintAggregation,
		stateConstraints = baseStateConstraints,
		scenario = scenario or Combat.Scenario(build),
		warnings = jsonArray(warnings),
		coverage = { candidatesRequested = total, candidatesEvaluated = evaluated, rows = #outRows, complete = stopReason == nil and not truncated },
	}
	if stopReason then
		Work.Mark(result, stopReason, { candidatesRequested = total, candidatesEvaluated = evaluated, rows = #outRows, complete = false })
	end
	return result
end

function Inspect.Candidates(build, request)
	local current = requireBuild()
	request = type(request) == "table" and request or { }
	checkBudget(request)
	local aggregation = request.constraintAggregation
	if aggregation == nil and type(request.constraints) == "table" then
		aggregation = request.constraints.aggregation
	end
	if aggregation ~= nil and aggregation ~= "all" and aggregation ~= "average" and aggregation ~= "any" then
		error("constraintAggregation is 'all', 'average' or 'any', not '" .. tostring(aggregation) .. "'", 0)
	end
	local kind = request.kind
	if kind ~= "node" and kind ~= "gem" and kind ~= "item" then
		error("rank.candidates kind is 'node', 'gem' or 'item', not '" .. tostring(kind) .. "'", 0)
	end
	if kind == "node" then
		return candidatesNode(current, request)
	elseif kind == "gem" then
		return candidatesGem(current, request)
	end
	return candidatesItem(current, request)
end

return Inspect
