-- Live character sync: one manager per PoB process, created in main:Init as main.liveSync.
-- Polls tracked characters through main.api (and so through its rate limiter), stores a snapshot
-- whenever a character changes, and imports pending snapshots into the linked build while it is open.
-- See DESIGN.md in this folder for the contracts.
local dkjson = require "dkjson"
local m_min = math.min
local m_max = math.max
local t_insert = table.insert

local DEFAULT_CLIENT_ID = "pob"
local DEFAULT_REALM = "poe2"
local DEFAULT_INTERVAL = 300
local MIN_INTERVAL = 60
local FIRST_POLL_DELAY = 5 -- seconds after start (or after a busy limiter) before polling
local MAX_BACKOFF = 3600
local MAX_CLIENT_ERRORS = 3 -- consecutive 4xx answers (except 429) before polling a character stops
local REQUEST_TIMEOUT = 180 -- a request without a callback after this long is dropped
local LIMITER_BUSY = 7 * 24 * 3600 -- the limiter answers far in the future while another request on the policy is in flight
local TOKEN_URL = "https://www.pathofexile.com/oauth/token"
local REFRESH_MARGIN = 60 -- refresh the access token when it expires within this many seconds
local MIN_REFRESH_RETRY = 60 -- after a refresh that failed on the network
local SLEEP_GAP = 60 -- a longer gap between frames means the computer slept
local SLEEP_DELAY = 30 -- after a sleep, wait this long before polling (the network may still be coming up)

local Manager = { }
Manager.__index = Manager

local M = { }

local function readFile(path)
	local file = io.open(path, "rb")
	if not file then
		return nil
	end
	local text = file:read("*a")
	file:close()
	return text
end

local function fileExists(path)
	local file = io.open(path, "rb")
	if file then
		file:close()
		return true
	end
	return false
end

local function writeFile(path, text)
	local file, err = io.open(path, "wb")
	if not file then
		return nil, err
	end
	file:write(text)
	file:close()
	return true
end

-- Same character set as buildMode:OpenSaveAsPopup
local function sanitizeName(name)
	return (tostring(name):gsub("[\\/:%*%?\"<>|%c]", "-"))
end

-- Paths compared the way Windows does: slashes either way, any case.
local function samePath(a, b)
	if type(a) ~= "string" or type(b) ~= "string" then
		return false
	end
	return a:gsub("\\", "/"):lower() == b:gsub("\\", "/"):lower()
end

local function withSlash(path)
	if path ~= "" and not path:match("[\\/]$") then
		return path .. "/"
	end
	return path
end

local function decodeJSON(text)
	if type(text) ~= "string" then
		return nil, "no data"
	end
	local ok, value, _, err = pcall(dkjson.decode, text)
	if not ok then
		return nil, tostring(value)
	end
	if type(value) ~= "table" then
		return nil, err or "invalid JSON"
	end
	return value
end

-- The message of an API error body ({"error":{"code":1,"message":"Resource not found"}}), else errMsg.
local function apiErrorMessage(body, errMsg)
	if type(body) == "string" and body:match("^%s*{") then
		local decoded = decodeJSON(body)
		if decoded and type(decoded.error) == "table" and decoded.error.message then
			return tostring(decoded.error.message) .. " (" .. tostring(errMsg) .. ")"
		end
	end
	return errMsg
end

local function defaultSettings()
	return { clientId = DEFAULT_CLIENT_ID, pollIntervalSec = DEFAULT_INTERVAL, characters = { } }
end

-- Settings from disk, checked field by field; anything unusable falls back to the default.
local function sanitizeSettings(raw)
	local settings = defaultSettings()
	if type(raw) ~= "table" then
		return settings
	end
	if type(raw.clientId) == "string" and raw.clientId:match("%S") then
		settings.clientId = raw.clientId
	end
	if tonumber(raw.pollIntervalSec) then
		settings.pollIntervalSec = m_max(MIN_INTERVAL, tonumber(raw.pollIntervalSec))
	end
	if type(raw.characters) == "table" then
		for _, entry in pairs(raw.characters) do
			if type(entry) == "table" and type(entry.name) == "string" and entry.name ~= "" then
				local realm = type(entry.realm) == "string" and entry.realm ~= "" and entry.realm or DEFAULT_REALM
				settings.characters[realm .. "/" .. entry.name] = {
					realm = realm,
					name = entry.name,
					league = type(entry.league) == "string" and entry.league or nil,
					class = type(entry.class) == "string" and entry.class or nil,
					buildFile = type(entry.buildFile) == "string" and entry.buildFile or nil,
					enabled = entry.enabled ~= false,
					halted = type(entry.halted) == "string" and entry.halted or nil,
				}
			end
		end
	end
	return settings
end

-- opts = { api, now, userPath, rootDir, makeDir, sleepGap }, all optional (tests inject them).
function M.new(main, opts)
	opts = opts or { }
	local self = setmetatable({
		main = main,
		opts = opts,
		nowFunc = opts.now or os.time,
		makeDir = opts.makeDir or function(path) MakeDir(path) end,
		settings = defaultSettings(),
		runtime = { }, -- [charKey] = { state, nextPoll, failures, clientErrors, lastError, lastPoll }
		stores = { },
		pendingCache = { },
		failedImports = { }, -- [charKey .. "#" .. id] = message, imports that raised an error this session
		warnedBuilds = { },
		dirsMade = { },
		requestSeq = 0,
		refreshFailures = 0,
		sleepGap = opts.sleepGap or SLEEP_GAP,
	}, Manager)
	local ok, err = pcall(function()
		self.CharModel = LoadModule("Ext/LiveSync/CharModel")
		self.Stats = LoadModule("Ext/LiveSync/Stats")
		self.Diff = LoadModule("Ext/LiveSync/Diff")
		self.SnapshotStore = LoadModule("Ext/LiveSync/SnapshotStore")
		self.Importer = LoadModule("Ext/LiveSync/Importer", { Stats = self.Stats })
		self.BuildLink = LoadModule("Ext/LiveSync/BuildLink")
	end)
	if not ok then
		-- Keep PoB usable when the feature is broken; Status() reports it.
		self.broken = tostring(err)
		ConPrintf("LiveSync disabled: %s", self.broken)
		return self
	end
	self.startTime = self:Now()
	self:CheckUserPath()
	return self
end

function Manager:Now()
	return self.nowFunc()
end

---------------------------------------------------------------------------------------------------
-- Paths and settings
---------------------------------------------------------------------------------------------------

-- The user path is read lazily: main.userPath can be set or changed after main:Init (OpenPathPopup).
function Manager:UserPath()
	local path = self.opts.userPath or self.main.userPath
	if type(path) ~= "string" then
		return nil
	end
	return withSlash(path)
end

function Manager:BaseDir()
	local userPath = self:UserPath()
	return userPath and (userPath .. "LiveSync/")
end

function Manager:SettingsPath()
	local base = self:BaseDir()
	return base and (base .. "settings.json")
end

function Manager:RootDir()
	if self.opts.rootDir then
		return withSlash(self.opts.rootDir)
	end
	local base = self:BaseDir()
	return base and (base .. "characters/")
end

-- Reloads the settings when the user path changed since they were read.
function Manager:CheckUserPath()
	local userPath = self.opts.userPath or self.main.userPath
	if self.settingsLoaded and userPath == self.loadedUserPath then
		return
	end
	self.settingsLoaded = true
	self.loadedUserPath = userPath
	self.runtime = { }
	self.stores = { }
	self.pendingCache = { }
	self.inFlight = nil
	self:LoadSettings()
end

function Manager:LoadSettings()
	local raw
	local path = self:SettingsPath()
	local text = path and readFile(path)
	if text then
		local decoded, err = decodeJSON(text)
		if decoded then
			raw = decoded
		else
			ConPrintf("LiveSync: ignoring unreadable settings '%s': %s", path, tostring(err))
		end
	end
	self.settings = sanitizeSettings(raw)
	local api = self:Api(true)
	if api then
		api.clientId = self.settings.clientId
	end
end

-- Creates <userPath>LiveSync/ and the store root, one level at a time, the first time something is written.
function Manager:EnsureDirs()
	local dirs = { }
	if self.opts.rootDir then
		local base = self:BaseDir()
		if base then
			t_insert(dirs, base)
		end
		t_insert(dirs, self:RootDir())
	else
		local base = self:BaseDir()
		if not base then
			return false
		end
		t_insert(dirs, base)
		t_insert(dirs, base .. "characters/")
	end
	for _, dir in ipairs(dirs) do
		if not self.dirsMade[dir] then
			self.makeDir(dir)
			self.dirsMade[dir] = true
		end
	end
	return true
end

function Manager:SaveSettings()
	local path = self:SettingsPath()
	if not path or not self:EnsureDirs() then
		return false, "no user path"
	end
	local characters = { }
	for charKey, entry in pairs(self.settings.characters) do
		characters[charKey] = entry
	end
	local text = dkjson.encode({
		clientId = self.settings.clientId,
		pollIntervalSec = self.settings.pollIntervalSec,
		characters = setmetatable(characters, { __jsontype = "object" }),
	}, { indent = true, keyorder = { "clientId", "pollIntervalSec", "characters" } })
	local tmpPath = path .. ".tmp"
	local ok, err = writeFile(tmpPath, text)
	if ok then
		-- Windows' rename doesn't overwrite
		os.remove(path)
		if not os.rename(tmpPath, path) then
			ok, err = writeFile(path, text)
			os.remove(tmpPath)
		end
	end
	if not ok then
		ConPrintf("LiveSync: couldn't save settings '%s': %s", path, tostring(err))
	end
	return ok, err
end

function Manager:Interval()
	return m_max(MIN_INTERVAL, tonumber(self.settings.pollIntervalSec) or DEFAULT_INTERVAL)
end

function Manager:SetPollInterval(sec)
	sec = m_max(MIN_INTERVAL, math.floor(tonumber(sec) or DEFAULT_INTERVAL))
	if sec == self.settings.pollIntervalSec then
		return sec
	end
	self.settings.pollIntervalSec = sec
	self:SaveSettings()
	-- Reschedule characters that are polling normally
	for _, rt in pairs(self.runtime) do
		if rt.state == "idle" and rt.lastPoll then
			rt.nextPoll = rt.lastPoll + sec
		end
	end
	return sec
end

function Manager:SetClientId(id)
	id = type(id) == "string" and id:match("^%s*(.-)%s*$") or ""
	if id == "" then
		id = DEFAULT_CLIENT_ID
	end
	if id == self.settings.clientId then
		return false
	end
	self.settings.clientId = id
	self:SaveSettings()
	local api = self:Api()
	if api then
		api.clientId = id
		-- Refresh tokens are bound to the client that issued them
		api:ResetDetails()
	end
	return true
end

---------------------------------------------------------------------------------------------------
-- API and auth
---------------------------------------------------------------------------------------------------

-- main.api, created like ImportTab does when it doesn't exist yet (polling also runs on the build list).
function Manager:Api(noCreate)
	local api = self.opts.api
	if not api then
		api = self.main.api
		if not api and not noCreate then
			api = new("PoEAPI"):PoEAPI(self.main.lastToken, self.main.lastRefreshToken, self.main.tokenExpiry)
			self.main.api = api
		end
	end
	if api then
		api.clientId = self.settings.clientId
	end
	return api
end

function Manager:IsAuthenticated()
	local api = self:Api()
	return api ~= nil and api.authToken ~= nil
end

-- PoEAPI:DownloadWithRateLimit drops the "token refreshed" flag. Refresh tokens rotate and are single-use,
-- so the refreshed ones must be saved or the next start reuses a dead refresh token.
function Manager:PersistToken()
	local api = self:Api(true)
	if api and api.UpdateMain and api.authToken ~= self.main.lastToken then
		api:UpdateMain()
	end
end

-- True when the access token expires within REFRESH_MARGIN seconds and can be refreshed. Token times are os.time().
function Manager:NeedsRefresh(api)
	local expiry = tonumber(api.tokenExpiry)
	return api.authToken ~= nil and api.refreshToken ~= nil and expiry ~= nil and expiry < os.time() + REFRESH_MARGIN
end

-- Refreshes the access token before a poll, one refresh at a time. PoEAPI's own refresh (ValidateAuth) logs out on any
-- error, including a network error after the computer woke up; this one only logs out when the server rejects the token.
function Manager:RefreshToken()
	local api = self:Api()
	local usedToken = api.refreshToken
	local request = { started = self:Now() }
	self.refreshing = request
	local formText = "client_id=" .. self.settings.clientId .. "&grant_type=refresh_token&refresh_token=" .. usedToken
	launch:DownloadPage(TOKEN_URL, function(response, errMsg)
		if self.refreshing ~= request then
			return
		end
		self.refreshing = nil
		self:HandleRefresh(api, usedToken, response, errMsg)
	end, { body = formText })
end

function Manager:HandleRefresh(api, usedToken, response, errMsg)
	if errMsg and tostring(errMsg):match("^Response code: 4%d%d") then
		-- The server rejected the refresh token. Another refresh (ImportTab) may have rotated it meanwhile: keep its tokens.
		self.refreshFailures = 0
		self.refreshRetryAt = nil
		if api.refreshToken == usedToken then
			ConPrintf("LiveSync: the login was rejected (%s), signing out", tostring(errMsg))
			api:ResetDetails()
		end
		return false
	end
	local decoded, err
	if not errMsg then
		decoded, err = decodeJSON(response and response.body)
		if decoded and not decoded.access_token then
			decoded, err = nil, "no access token in the answer"
		end
	end
	if not decoded then
		-- Network trouble or a garbled answer: keep the tokens and try again later
		local now = self:Now()
		self.refreshFailures = self.refreshFailures + 1
		local delay = m_max(MIN_REFRESH_RETRY, self:Backoff(self.refreshFailures))
		self.refreshRetryAt = now + delay
		local message = "Couldn't refresh the login (network): " .. tostring(errMsg or err)
		ConPrintf("LiveSync: %s", message)
		for charKey in pairs(self.settings.characters) do
			local rt = self:Runtime(charKey)
			rt.state = "waiting"
			rt.lastError = message
			rt.nextPoll = m_max(rt.nextPoll, now + delay)
		end
		return false
	end
	api.authToken = decoded.access_token
	api.refreshToken = decoded.refresh_token or api.refreshToken
	api.tokenExpiry = os.time() + (tonumber(decoded.expires_in) or 0)
	api.retries = 0
	self.refreshFailures = 0
	self.refreshRetryAt = nil
	self:PersistToken()
	return true
end

function Manager:Login(callback)
	local api = self:Api()
	api:FetchAuthToken(function(_, errCode)
		if api.authToken then
			api:UpdateMain()
			if callback then
				callback(true)
			end
		elseif callback then
			callback(false, errCode or api.ERROR_NO_AUTH)
		end
	end)
end

function Manager:FetchCharacterList(callback)
	if not self:IsAuthenticated() then
		callback(nil, "noauth")
		return
	end
	local api = self:Api()
	api:DownloadCharacterList(DEFAULT_REALM, function(body, errMsg)
		self:PersistToken()
		if errMsg == api.ERROR_NO_AUTH then
			callback(nil, "noauth")
			return
		elseif errMsg and errMsg:match("429") then
			local retryAt = tonumber(body)
			if retryAt and retryAt - self:Now() > LIMITER_BUSY then
				-- The limiter's placeholder while another request on the policy is in flight
				retryAt = nil
			end
			callback(nil, "ratelimited", retryAt)
			return
		elseif errMsg then
			callback(nil, apiErrorMessage(body, errMsg))
			return
		elseif body == "false" then
			callback(nil, "Failed to retrieve the character list")
			return
		end
		local decoded, err = decodeJSON(body)
		if not decoded or type(decoded.characters) ~= "table" then
			callback(nil, "Couldn't read the character list: " .. tostring(err or "no characters"))
			return
		end
		local tree = self.main.tree and self.main.tree[latestTreeVersion]
		local list = { }
		for _, char in ipairs(decoded.characters) do
			if type(char) == "table" and char.name then
				local class = char.class
				local mapped = tree and tree.internalAscendNameMap and class and tree.internalAscendNameMap[class]
				if mapped and mapped.ascendClass then
					class = mapped.ascendClass.name
				end
				t_insert(list, { name = char.name, league = char.league, class = class, level = char.level, realm = char.realm or DEFAULT_REALM })
			end
		end
		table.sort(list, function(a, b)
			return tostring(a.name):lower() < tostring(b.name):lower()
		end)
		callback(list)
	end)
end

---------------------------------------------------------------------------------------------------
-- Tracking and scheduling
---------------------------------------------------------------------------------------------------

function M.CharKey(realm, name)
	return (realm or DEFAULT_REALM) .. "/" .. name
end

function Manager:Track(link, buildFile)
	local realm = link.realm or DEFAULT_REALM
	local charKey = M.CharKey(realm, link.name)
	local old = self.settings.characters[charKey]
	self.settings.characters[charKey] = {
		realm = realm,
		name = link.name,
		league = link.league or (old and old.league),
		class = link.class or (old and old.class),
		buildFile = buildFile or (old and old.buildFile),
		enabled = true,
	}
	self:SaveSettings()
	self.runtime[charKey] = nil
	return charKey
end

function Manager:Untrack(charKey)
	if self.settings.characters[charKey] then
		self.settings.characters[charKey] = nil
		self:SaveSettings()
	end
	self.runtime[charKey] = nil
	if self.inFlight and self.inFlight.charKey == charKey then
		self.inFlight = nil
	end
end

function Manager:IsTracked(charKey)
	return self.settings.characters[charKey] ~= nil
end

function Manager:GetStore(charKey)
	local store = self.stores[charKey]
	if not store then
		local rootDir = self:RootDir()
		if not rootDir then
			return nil
		end
		-- Open() creates the root and the character's folder; their parents must exist by then
		self:EnsureDirs()
		store = self.SnapshotStore.Open((rootDir:gsub("[\\/]$", "")), charKey, { makeDir = self.makeDir, now = self.nowFunc })
		self.stores[charKey] = store
	end
	return store
end

function Manager:Runtime(charKey)
	local rt = self.runtime[charKey]
	if not rt then
		local now = self:Now()
		local nextPoll = m_max(now, (self.startTime or now) + FIRST_POLL_DELAY)
		local store = self:GetStore(charKey)
		local meta = store and store.index and store.index.meta
		local lastChecked = meta and tonumber(meta.lastChecked)
		if lastChecked then
			nextPoll = m_max(nextPoll, lastChecked + self:Interval())
		end
		rt = { state = "idle", nextPoll = nextPoll, failures = 0, clientErrors = 0 }
		self.runtime[charKey] = rt
	end
	return rt
end

function Manager:SyncNow(charKey)
	if not charKey then
		for key in pairs(self.settings.characters) do
			self:SyncNow(key)
		end
		return
	end
	local link = self.settings.characters[charKey]
	if not link then
		return
	end
	local rt = self:Runtime(charKey)
	if link.halted then
		link.halted = nil
		self:SaveSettings()
		-- One more client error stops polling again
		rt.clientErrors = MAX_CLIENT_ERRORS - 1
		rt.state = "idle"
	end
	-- The user asked: a login refresh that failed on the network may be tried again now
	self.refreshRetryAt = nil
	rt.nextPoll = self:Now()
end

function Manager:OnFrame()
	if self.broken then
		return
	end
	self:CheckUserPath()
	-- ImportTab may create main.api before the manager touches it; its login must use the same client
	local currentApi = self.opts.api or self.main.api
	if currentApi and currentApi.clientId ~= self.settings.clientId then
		currentApi.clientId = self.settings.clientId
	end
	-- Saves tokens refreshed by anyone (ImportTab's downloads too); a cheap compare when nothing changed
	if currentApi and currentApi.authToken ~= self.main.lastToken and currentApi.UpdateMain then
		currentApi:UpdateMain()
	end
	local now = self:Now()
	local lastFrame = self.lastFrameTime
	self.lastFrameTime = now
	if lastFrame and now - lastFrame > self.sleepGap then
		-- Woke up from sleep: give the network a moment before polling
		for _, rt in pairs(self.runtime) do
			rt.nextPoll = m_max(rt.nextPoll, now + SLEEP_DELAY)
		end
	end
	local characters = self.settings.characters
	if not next(characters) then
		return
	end
	if self.refreshing then
		if now - self.refreshing.started < REQUEST_TIMEOUT then
			return
		end
		self.refreshing = nil
		self:HandleRefresh(self:Api(), nil, nil, "Request timed out")
	end
	if self.inFlight then
		if now - self.inFlight.started < REQUEST_TIMEOUT then
			return
		end
		local charKey = self.inFlight.charKey
		self.inFlight = nil
		self:HandleResponse(charKey, nil, "Request timed out")
	end
	if not self:IsAuthenticated() then
		return
	end
	local bestKey, bestTime
	for charKey, link in pairs(characters) do
		if link.enabled ~= false and not link.halted then
			local rt = self:Runtime(charKey)
			if rt.nextPoll <= now and (not bestTime or rt.nextPoll < bestTime) then
				bestKey, bestTime = charKey, rt.nextPoll
			end
		end
	end
	if bestKey then
		local api = self:Api()
		if self:NeedsRefresh(api) then
			-- No poll while the token is refreshed; the margin keeps ValidateAuth from refreshing it again
			if not self.refreshRetryAt or now >= self.refreshRetryAt then
				self:RefreshToken()
			end
			return
		end
		self:Poll(bestKey)
	end
end

function Manager:Poll(charKey)
	local link = self.settings.characters[charKey]
	local rt = self:Runtime(charKey)
	local api = self:Api()
	local now = self:Now()
	-- Ask the limiter first so a request that would be refused locally isn't counted as a failure
	if api.rateLimiter and api.rateLimiter.NextRequestTime then
		local timeNext = api.rateLimiter:NextRequestTime("character-request-limit-poe2", now)
		if timeNext and timeNext > now then
			rt.state = "waiting"
			rt.nextPoll = (timeNext - now > LIMITER_BUSY) and (now + FIRST_POLL_DELAY) or timeNext
			return
		end
	end
	self.requestSeq = self.requestSeq + 1
	local request = { charKey = charKey, id = self.requestSeq, started = now }
	self.inFlight = request
	rt.state = "fetching"
	rt.lastPoll = now
	api:DownloadCharacter(link.realm or DEFAULT_REALM, link.name, function(body, errMsg)
		if self.inFlight ~= request then
			-- Timed out, untracked or the user path changed meanwhile
			self:PersistToken()
			return
		end
		self.inFlight = nil
		self:PersistToken()
		if self.settings.characters[charKey] then
			self:HandleResponse(charKey, body, errMsg)
		end
	end)
end

function Manager:Backoff(failures)
	return m_min(self:Interval() * 2 ^ m_max(0, failures - 1), MAX_BACKOFF)
end

function Manager:Fail(charKey, message, isClientError)
	local rt = self:Runtime(charKey)
	local now = self:Now()
	rt.failures = rt.failures + 1
	rt.lastError = message
	rt.state = "backoff"
	rt.nextPoll = now + self:Backoff(rt.failures)
	if isClientError then
		rt.clientErrors = rt.clientErrors + 1
		local link = self.settings.characters[charKey]
		if link and rt.clientErrors >= MAX_CLIENT_ERRORS then
			-- Every 4xx counts toward GGG's invalid request threshold: stop until SyncNow or a relink
			rt.state = "error"
			link.halted = message
			self:SaveSettings()
		end
	end
	return "error"
end

---------------------------------------------------------------------------------------------------
-- Responses and snapshots
---------------------------------------------------------------------------------------------------

function Manager:NodeName(id)
	local tree = self.main.tree and self.main.tree[latestTreeVersion]
	local nodes = tree and tree.nodes
	local node = nodes and (nodes[tonumber(id)] or nodes[id])
	return node and (node.dn or node.name) or nil
end

function Manager:DiffOpts()
	if not self.diffOpts then
		self.diffOpts = { nodeName = function(id) return self:NodeName(id) end }
	end
	return self.diffOpts
end

function Manager:LoadModel(store, id)
	local text = store:LoadCharJSON(id)
	local decoded = text and decodeJSON(text)
	if decoded then
		return self.CharModel.Normalize(decoded), decoded
	end
end

-- Handles a DownloadCharacter answer. Returns "changed", "unchanged" or "error".
function Manager:HandleResponse(charKey, body, errMsg)
	local rt = self:Runtime(charKey)
	local now = self:Now()
	local api = self:Api(true)
	local noAuth = api and api.ERROR_NO_AUTH or "No auth token"
	if errMsg == noAuth then
		rt.state = "noauth"
		rt.lastError = "Not signed in to the Path of Exile API"
		-- Polls again as soon as a token is there
		rt.nextPoll = now + FIRST_POLL_DELAY
		return "error"
	elseif errMsg and errMsg:match("Response code: 429") then
		rt.failures = rt.failures + 1
		rt.lastError = "Rate limited"
		rt.state = "waiting"
		local timeNext = tonumber(body) or now
		rt.nextPoll = m_max(timeNext, now + self:Backoff(rt.failures))
		return "error"
	elseif errMsg then
		local code = tonumber(errMsg:match("Response code: (%d+)"))
		return self:Fail(charKey, apiErrorMessage(body, errMsg), code ~= nil and code >= 400 and code < 500)
	elseif body == "false" or type(body) ~= "string" then
		return self:Fail(charKey, "Failed to retrieve character data")
	end
	local decoded, err = decodeJSON(body)
	if not decoded then
		return self:Fail(charKey, "Couldn't read character data: " .. tostring(err))
	end
	if type(decoded.error) == "table" then
		return self:Fail(charKey, apiErrorMessage(body, "API error"))
	end
	local character = decoded.character or decoded
	if type(character) ~= "table" or not character.name then
		return self:Fail(charKey, "Character data is missing")
	end
	local ok, result = pcall(self.StoreCharacter, self, charKey, body, decoded, now)
	if not ok then
		ConPrintf("LiveSync: couldn't store the snapshot of %s: %s", charKey, tostring(result))
		return self:Fail(charKey, "Couldn't store the snapshot: " .. tostring(result))
	end
	rt.failures = 0
	rt.clientErrors = 0
	rt.lastError = nil
	rt.state = "idle"
	rt.lastPoll = rt.lastPoll or now
	rt.nextPoll = now + self:Interval()
	return result
end

function Manager:StoreCharacter(charKey, body, decoded, now)
	local CharModel = self.CharModel
	local model = CharModel.Normalize(decoded)
	local hash = CharModel.Hash(model)
	local store = self:GetStore(charKey)
	if not store or not self:EnsureDirs() then
		error("no user path to store snapshots in")
	end
	if store:LastHash() == hash then
		store:SetMeta({ lastChecked = now })
		return "unchanged"
	end
	local prevModel
	local latest = store:Latest()
	if latest then
		prevModel = self:LoadModel(store, latest.id)
	end
	local diff = self.Diff.Compute(prevModel, model, self:DiffOpts())
	local summary = self.Diff.Summarize(diff)
	local added, addErr = store:Add({
		time = now,
		hash = hash,
		level = model.level,
		class = model.class,
		league = model.league,
		summary = summary,
		-- The API answer as received ({ "character": {...} }), so nothing is lost for later imports
		charJson = body,
	})
	if not added then
		error(addErr or "couldn't write the snapshot")
	end
	store:SetMeta({ lastChecked = now })
	self.pendingCache[charKey] = nil
	local link = self.settings.characters[charKey]
	if link and ((model.league and link.league ~= model.league) or (model.class and link.class ~= model.class)) then
		link.league = model.league or link.league
		link.class = model.class or link.class
		self:SaveSettings()
	end
	return "changed"
end

-- Oldest pending snapshot whose import hasn't failed (the store keeps `failed`; failedImports covers this session).
function Manager:NextPending(charKey)
	local store = self:GetStore(charKey)
	if not store then
		return nil
	end
	for _, entry in ipairs(store:Pending()) do
		if not entry.failed and not self.failedImports[charKey .. "#" .. tostring(entry.id)] then
			return entry, store
		end
	end
end

-- Newest snapshot that was imported into the build (has XML), or nil.
function Manager:LatestMaterialized(store)
	for _, entry in ipairs(store:List()) do
		if not entry.pending and not entry.failed then
			return entry
		end
	end
end

function Manager:HasPending(charKey)
	if not charKey then
		return false
	end
	local cached = self.pendingCache[charKey]
	if cached == nil then
		cached = self:NextPending(charKey) ~= nil
		self.pendingCache[charKey] = cached
	end
	return cached
end

-- The entry listed right after `id` in store:List() (newest first), i.e. the snapshot before it.
local function previousEntry(store, id)
	local list = store:List()
	for index, entry in ipairs(list) do
		if entry.id == id then
			return list[index + 1]
		end
	end
end

-- Imports the oldest pending snapshot into the linked build. Returns true if it imported one.
function Manager:MaterializeNext(build)
	if self.materializing or self.broken then
		return false
	end
	local link = build.liveLink
	if not (link and link:IsLive()) then
		return false
	end
	local charKey = link:CharKey()
	local entry, store = self:NextPending(charKey)
	if not entry then
		self.pendingCache[charKey] = false
		return false
	end
	self.materializing = true
	link.importing = true
	local popupsBefore = self:PopupCount()
	local ok, err = pcall(function()
		local model, decoded = self:LoadModel(store, entry.id)
		if not model then
			error("the snapshot's character data can't be read")
		end
		local stats, xml = self.Importer.Apply(build, decoded.character or decoded)
		if not xml then
			error("the build couldn't be saved")
		end
		local prev = previousEntry(store, entry.id)
		local prevModel = prev and self:LoadModel(store, prev.id)
		local diff = self.Diff.Compute(prevModel, model, self:DiffOpts())
		local summary = self.Diff.Summarize(diff, prev and prev.stats, stats)
		local updated, updateErr = store:Update(entry.id, { xml = xml, stats = stats, summary = summary })
		if not updated then
			error(updateErr or "couldn't write the snapshot's build")
		end
	end)
	self:ClosePopupsSince(popupsBefore)
	self:AfterImport(build, link)
	self.materializing = false
	self.pendingCache[charKey] = nil
	if not ok then
		local message = "Import of snapshot " .. tostring(entry.id) .. " failed: " .. tostring(err)
		ConPrintf("LiveSync: %s", message)
		self.failedImports[charKey .. "#" .. tostring(entry.id)] = message
		-- Persisted, so a later session doesn't import it after newer snapshots and roll the mirror back
		pcall(store.Update, store, entry.id, { failed = message })
		self:Runtime(charKey).lastError = message
		self.pendingCache[charKey] = nil
		if not self:HasPending(charKey) then
			-- Never leave (or save) a half-imported build
			self:RestoreBuild(build, store)
		end
		return false
	end
	if not self:HasPending(charKey) and build.dbFileName then
		build:SaveDBFile()
	end
	return true
end

-- How many popups PoB has open; nil when this Manager has no PoB window to ask.
function Manager:PopupCount()
	local popups = self.main and self.main.popups
	return popups and #popups
end

-- PoB's importer reports some things in a popup ("Unrecognised Gems", since PoB 0.26.0). A snapshot is imported in
-- the background, and nothing is imported while a popup is open (BuildLink:OnFrame), so a popup left by one
-- import would hold back every later snapshot until the player closed it. This closes the popups opened since
-- `before` (what Manager:PopupCount gave before the import) and writes what they said to the console.
function Manager:ClosePopupsSince(before)
	local popups = self.main and self.main.popups
	if not (popups and before) then
		return
	end
	while #popups > before do
		local popup = popups[1]
		local said = { }
		-- The message's lines are the popup's numbered controls, in order; its button has a name instead
		for _, control in ipairs(popup.controls or { }) do
			if type(control.label) == "string" then
				table.insert(said, control.label)
			end
		end
		ConPrintf("LiveSync: closed PoB's popup \"%s\": %s", tostring(popup.title), table.concat(said, " | "))
		self.main:ClosePopup()
	end
end

-- After an import: the import marks the tree and items as edited; keep the build unsaved without that counting as an edit.
function Manager:AfterImport(build, link)
	if build.spec then
		build.spec.modFlag = false
	end
	build.treeTab.modFlag = false
	build.itemsTab.modFlag = false
	build.modFlag = true
	link.importing = false
	link:ResetBaseline()
end

-- Puts the build back to its newest imported snapshot after a failed import, or reloads it from its file.
-- Returns "reapplied", "reloaded" or nil.
function Manager:RestoreBuild(build, store)
	local link = build.liveLink
	local latest = self:LatestMaterialized(store)
	local text = latest and store:LoadCharJSON(latest.id)
	local decoded = text and decodeJSON(text)
	if decoded then
		self.materializing = true
		link.importing = true
		local popupsBefore = self:PopupCount()
		local ok, err = pcall(self.Importer.Apply, build, decoded.character or decoded)
		self:ClosePopupsSince(popupsBefore)
		self:AfterImport(build, link)
		self.materializing = false
		if ok then
			if build.dbFileName then
				build:SaveDBFile()
			end
			return "reapplied"
		end
		ConPrintf("LiveSync: couldn't restore snapshot %s: %s", tostring(latest.id), tostring(err))
	end
	if build.dbFileName then
		-- The next frame switches before buildMode:OnFrame runs, so abortSave only skips the dev mode autosave
		build.abortSave = true
		self.main:SetMode("BUILD", build.dbFileName, build.buildName)
		return "reloaded"
	end
end

---------------------------------------------------------------------------------------------------
-- Builds
---------------------------------------------------------------------------------------------------

-- Keeps a build's <LiveSync> section as loaded while the feature is broken, so saving doesn't drop the link.
local function passThroughSaver()
	local saver = { }
	function saver:Load(xml)
		self.attrib = copyTable(xml.attrib or { })
	end
	function saver:Save(xml)
		if self.attrib then
			xml.attrib = copyTable(self.attrib)
		end
	end
	return saver
end

function Manager:AttachBuild(build)
	if self.broken then
		build.liveLink = nil
		if build.viewMode == "LIVE" then
			build.viewMode = "TREE"
		end
		if build.savers then
			build.savers["LiveSync"] = passThroughSaver()
		end
		return nil
	end
	local link = self.BuildLink.new(self, build)
	build.liveLink = link
	if build.savers then
		build.savers["LiveSync"] = link
	end
	link:AddControls()
	return link
end

-- True when `file` is the tracked mirror file of the character.
function Manager:IsMirrorFile(charKey, file)
	local entry = self.settings.characters[charKey]
	return entry ~= nil and samePath(entry.buildFile, file)
end

-- A build that carries a live link was loaded. The link travels in the file, so copies (Save As, the build list's Copy,
-- import codes) carry it too: only the tracked file stays live, copies become branches. Returns "live", "tracked",
-- "adopted" or "demoted".
function Manager:OnLiveBuildLoaded(link)
	local charKey = link:CharKey()
	local entry = self.settings.characters[charKey]
	local buildFile = link.build.dbFileName or nil
	if not buildFile then
		-- An import code or an unsaved copy
		link:Demote()
		return "demoted"
	end
	if not entry then
		-- The settings were lost: this file is the mirror
		self:Track(link.link, buildFile)
		return "tracked"
	end
	if samePath(entry.buildFile, buildFile) then
		return "live"
	end
	if not entry.buildFile or not fileExists(entry.buildFile) then
		-- The mirror was renamed or moved in the build list
		entry.buildFile = buildFile
		self:SaveSettings()
		return "adopted"
	end
	link:Demote()
	return "demoted"
end

function Manager:WasWarned(build)
	return self.warnedBuilds[build.dbFileName or build] == true
end

function Manager:SetWarned(build)
	self.warnedBuilds[build.dbFileName or build] = true
end

-- A free "<dir><name>.xml", adding " (2)", " (3)"... when taken.
local function uniqueBuildFile(dir, name)
	name = sanitizeName(name)
	local candidate = name
	local n = 2
	while fileExists(dir .. candidate .. ".xml") do
		candidate = name .. " (" .. n .. ")"
		n = n + 1
	end
	return dir .. candidate .. ".xml", candidate
end

-- Links the build to a character: saves an unsaved build as "Live - <name>.xml", tracks it and syncs now.
function Manager:LinkBuild(build, link)
	if self.broken or not build.liveLink then
		return nil, self.broken or "the build has no live link"
	end
	link = { realm = link.realm or DEFAULT_REALM, league = link.league, name = link.name, class = link.class }
	if not build.dbFileName then
		local path, name = uniqueBuildFile(self.main.buildPath, "Live - " .. link.name)
		build.dbFileName = path
		build.buildName = name
		build.dbFileSubPath = ""
	end
	build.liveLink:SetLink(link)
	local charKey = self:Track(link, build.dbFileName)
	build:SaveDBFile()
	if build.spec and build.spec.SetWindowTitleWithBuildClass then
		build.spec:SetWindowTitleWithBuildClass()
	end
	self:SyncNow(charKey)
	return charKey
end

function Manager:UnlinkBuild(build)
	local link = build.liveLink
	if not (link and link:IsLive()) then
		return
	end
	local charKey = link:CharKey()
	link:ClearLink()
	self:Untrack(charKey)
	if build.dbFileName then
		build:SaveDBFile()
	else
		build.modFlag = true
	end
	return charKey
end

-- Writes `xmlText` as a branch build (LiveSync link replaced by branchOf/fromSnapshot) and returns path, name.
function Manager:WriteBranch(xmlText, charKey, fromSnapshot, buildName)
	local dbXML, err = common.xml.ParseXML(xmlText)
	if not dbXML or not dbXML[1] or dbXML[1].elem ~= "PathOfBuilding2" then
		return nil, "the build XML can't be read: " .. tostring(err)
	end
	local root = dbXML[1]
	local branchNode = { elem = "LiveSync", attrib = { branchOf = charKey, fromSnapshot = fromSnapshot and tostring(fromSnapshot) } }
	local found = false
	for index, node in ipairs(root) do
		if type(node) == "table" then
			if node.elem == "LiveSync" then
				root[index] = branchNode
				found = true
			elseif node.elem == "Build" then
				node.attrib = node.attrib or { }
				node.attrib.viewMode = "TREE"
			end
		end
	end
	if not found then
		t_insert(root, branchNode)
	end
	local text, composeErr = common.xml.ComposeXML(root)
	if not text then
		return nil, composeErr
	end
	local path, name = uniqueBuildFile(self.main.buildPath, buildName)
	local ok, writeErr = writeFile(path, text)
	if not ok then
		return nil, "couldn't write '" .. path .. "': " .. tostring(writeErr)
	end
	return path, name
end

-- Branches a materialized snapshot into a new editable build. Returns path, buildName or nil, err.
function Manager:BranchSnapshot(charKey, id, buildName)
	local store = self:GetStore(charKey)
	local entry = store and store:Get(id)
	if not entry then
		return nil, "unknown snapshot"
	end
	if entry.failed then
		return nil, "this snapshot couldn't be imported: " .. tostring(entry.failed)
	end
	local xmlText = store:LoadXML(id)
	if not xmlText or xmlText == "" then
		return nil, "this snapshot hasn't been imported into its build yet"
	end
	local link = self.settings.characters[charKey]
	local charName = link and link.name or charKey:match("/(.*)$") or charKey
	if not buildName or not buildName:match("%S") then
		buildName = charName .. (entry.level and (" Lv" .. entry.level) or "") .. " #" .. tostring(entry.seq or id)
	end
	return self:WriteBranch(xmlText, charKey, id, buildName)
end

-- Branches the current (possibly edited) state of a live build. Returns path, buildName or nil, err.
function Manager:BranchBuild(build, buildName)
	local link = build.liveLink
	if not (link and link:IsLive()) then
		return nil, "the build isn't live"
	end
	local charKey = link:CharKey()
	local xmlText = build:SaveDB(build.dbFileName or "LiveSync")
	if not xmlText then
		return nil, "the build couldn't be saved"
	end
	local fromSnapshot
	local store = self:GetStore(charKey)
	local latest = store and self:LatestMaterialized(store)
	if latest then
		fromSnapshot = latest.id
	end
	if not buildName or not buildName:match("%S") then
		buildName = (build.buildName or link.link.name) .. " (branch)"
	end
	return self:WriteBranch(xmlText, charKey, fromSnapshot, buildName)
end

function Manager:DiffSnapshots(charKey, baseId, targetId)
	local store = self:GetStore(charKey)
	local target = store and store:Get(targetId)
	if not target then
		return nil, "unknown snapshot"
	end
	local base = baseId and store:Get(baseId)
	local baseModel = base and self:LoadModel(store, base.id)
	local targetModel = self:LoadModel(store, target.id)
	if not targetModel then
		return nil, "the snapshot's character data can't be read"
	end
	local diff = self.Diff.Compute(baseModel, targetModel, self:DiffOpts())
	if base and base.stats and target.stats then
		return self.Diff.Summarize(diff, base.stats, target.stats)
	end
	return self.Diff.Summarize(diff)
end

function Manager:Status(charKey)
	if self.broken then
		return { state = "error", lastError = "Live sync is disabled: " .. self.broken, pendingCount = 0, snapshotCount = 0 }
	end
	local link = charKey and self.settings.characters[charKey]
	local store = charKey and self:GetStore(charKey)
	local status = { pendingCount = 0, snapshotCount = 0 }
	if store then
		local meta = store.index and store.index.meta
		status.lastChecked = meta and meta.lastChecked
		status.pendingCount = #store:Pending()
		status.snapshotCount = #store:List()
		local latest = store:Latest()
		status.lastChange = latest and latest.time
	end
	if not link or link.enabled == false then
		status.state = "disabled"
		return status
	end
	local rt = self:Runtime(charKey)
	status.nextPoll = rt.nextPoll
	status.lastError = rt.lastError
	if link.halted then
		status.state = "error"
		status.lastError = link.halted
		status.nextPoll = nil
	elseif self.inFlight and self.inFlight.charKey == charKey then
		status.state = "fetching"
	elseif not self:IsAuthenticated() then
		status.state = "noauth"
	else
		status.state = rt.state == "noauth" and "idle" or rt.state
	end
	return status
end

return M
