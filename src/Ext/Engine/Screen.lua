-- Path of Building (fork)
--
-- Module: Engine / Screen
-- PoB's own window for the window's "PoB UI" (app/src/pob/): PoB's Lua draws its screens here as it would in its
-- own window, and Screen.Frame hands what it drew to the window, which paints it and sends the mouse and keys back.
--
-- PoB draws through SimpleGraphic, a program the engine doesn't have: without a window its functions do nothing
-- (_SimpleGraphic.def.lua). While a frame is drawn, this module stands in for the ones that draw or ask about the
-- screen: DrawImage, DrawImageQuad and DrawString go into the frame with the colour, layer and viewport in force, and
-- PoB's questions (the screen's size, the cursor, the keys held, how wide a text is, the time, the clipboard) get the
-- window's answers. Between frames every function is what it was, so the other requests see no difference.
--
-- A frame is a list of records in the order the window paints them: by draw layer, then sublayer, and within one
-- sublayer in the order drawn, as SimpleGraphic sorts them. Each record is 32-bit words, sent as base64:
--   word 0  kind (1 image, 2 quad, 3 text) + 16 * the number of its clip in `clips`
--   word 1  colour, as bytes R, G, B, A
--   word 2  the image's number in `images` (0: none, a plain colour), or the text's number in `strings`
--   then 32-bit floats:
--     image  x, y, width, height, s1, t1, s2, t2, layer of the texture array
--     quad   x1, y1, x2, y2, x3, y3, x4, y4, s1, t1, s2, t2, s3, t3, s4, t4, layer
--     text   x, y, height, align (1 LEFT, 2 CENTER, 3 RIGHT, 4 CENTER_X, 5 RIGHT_X), font (ScreenFonts.NAMES)
-- Positions are relative to the record's clip, which is a viewport PoB set (x, y, width, height); clip 1 is the
-- whole screen.
--
local ffi = require("ffi")
local bit = require("bit")
local ScreenFonts = LoadModule("Ext/Engine/ScreenFonts")

local band, bor, lshift, rshift = bit.band, bit.bor, bit.lshift, bit.rshift
local m_floor, m_min, m_max = math.floor, math.min, math.max
local t_insert = table.insert

local Screen = { }

local KIND_IMAGE, KIND_QUAD, KIND_TEXT = 1, 2, 3
local IMAGE_WORDS, QUAD_WORDS, TEXT_WORDS = 12, 20, 8
local ALIGN = { LEFT = 1, CENTER = 2, RIGHT = 3, CENTER_X = 4, RIGHT_X = 5 }
-- SimpleGraphic's colour codes ^0 to ^9
local ESCAPE_COLOURS = {
	[0] = { 0, 0, 0 }, { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 }, { 1, 1, 0 },
	{ 0.5, 0, 1 }, { 0, 1, 1 }, { 1, 1, 1 }, { 0.7, 0.7, 0.7 }, { 0.4, 0.4, 0.4 },
}
Screen.ESCAPE_COLOURS = ESCAPE_COLOURS

-- The records of one draw layer and sublayer, in a buffer that grows
local Bucket = { }
Bucket.__index = Bucket

local function newBucket(layer, subLayer)
	local words = ffi.new("uint32_t[?]", 1024)
	return setmetatable({ layer = layer, subLayer = subLayer, words = words, floats = ffi.cast("float*", words), capacity = 1024, length = 0 }, Bucket)
end

-- Makes room for `count` words and returns where they start
function Bucket:reserve(count)
	local at = self.length
	if at + count > self.capacity then
		local capacity = self.capacity * 2
		while at + count > capacity do
			capacity = capacity * 2
		end
		local words = ffi.new("uint32_t[?]", capacity)
		ffi.copy(words, self.words, at * 4)
		self.words, self.floats, self.capacity = words, ffi.cast("float*", words), capacity
	end
	self.length = at + count
	return at
end

-- What the frame being drawn has so far, and what PoB is told about the screen. `recording` is true only while
-- Screen.Frame runs.
local recording = false
local buckets = { }
local used, layer, subLayer, bucket
local clips, clipNumber, clip
local colour, red, green, blue, alpha
local images, imageUsed, strings
local width, height, cursorX, cursorY, keys, time, clock
local copied, paste, urls, askedBuilds

-- Image numbers last for the engine's life, so the window keeps its textures from one frame to the next
local imageNumbers = setmetatable({ }, { __mode = "k" })
local nextImageNumber = 1

local function useBucket()
	local key = layer * 65536 + subLayer
	bucket = buckets[key]
	if not bucket then
		bucket = newBucket(layer, subLayer)
		buckets[key] = bucket
	end
	if not bucket.used then
		bucket.used = true
		bucket.length = 0
		t_insert(used, bucket)
	end
end

local function byte(value)
	return m_max(0, m_min(255, m_floor((tonumber(value) or 0) * 255 + 0.5)))
end

local function setColour(r, g, b, a)
	red, green, blue, alpha = r, g, b, a
	colour = byte(r) + byte(g) * 256 + byte(b) * 65536 + byte(a) * 16777216
end

local function begin(request)
	recording = true
	used = { }
	for _, each in pairs(buckets) do
		each.used = false
	end
	layer, subLayer = 0, 0
	useBucket()
	width = m_max(1, m_floor(tonumber(request.width) or 1920))
	height = m_max(1, m_floor(tonumber(request.height) or 1080))
	clips, clipNumber, clip = { { 0, 0, width, height } }, { }, 1
	setColour(1, 1, 1, 1)
	images, imageUsed, strings = { }, { }, { }
	cursorX, cursorY = tonumber(request.x) or -1, tonumber(request.y) or -1
	keys = { }
	for _, key in ipairs(request.keys or { }) do
		keys[key] = true
	end
	time, clock = tonumber(request.time) or 0, os.clock()
	copied, paste, urls, askedBuilds = nil, request.paste, { }, false
end

local function imageNumber(handle)
	local file = rawget(handle, "fileName")
	if not file then
		return 0
	end
	local number = imageNumbers[handle]
	if not number or rawget(handle, "screenFile") ~= file then
		-- A handle that loaded another file gets a new number, so the window doesn't paint the old picture
		number = nextImageNumber
		nextImageNumber = nextImageNumber + 1
		imageNumbers[handle] = number
		handle.screenFile = file
	end
	if not imageUsed[number] then
		imageUsed[number] = true
		t_insert(images, { id = number, file = file, ["repeat"] = not handle.clamp })
	end
	return number
end

-- The stand-ins, while a frame is drawn

local draw = { }

function draw.DrawImage(handle, x, y, w, h, ...)
	local image = 0
	if handle then
		image = imageNumber(handle)
		if image == 0 then
			return
		end
	end
	local count = select("#", ...)
	local s1, t1, s2, t2, stack = 0, 0, 1, 1, nil
	if count >= 4 then
		s1, t1, s2, t2, stack = ...
	elseif count >= 1 then
		stack = ...
	end
	local at = bucket:reserve(IMAGE_WORDS)
	local words, floats = bucket.words, bucket.floats
	words[at] = KIND_IMAGE + clip * 16
	words[at + 1] = colour
	words[at + 2] = image
	floats[at + 3] = tonumber(x) or 0
	floats[at + 4] = tonumber(y) or 0
	floats[at + 5] = tonumber(w) or 0
	floats[at + 6] = tonumber(h) or 0
	floats[at + 7] = tonumber(s1) or 0
	floats[at + 8] = tonumber(t1) or 0
	floats[at + 9] = tonumber(s2) or 1
	floats[at + 10] = tonumber(t2) or 1
	floats[at + 11] = (tonumber(stack) or 1) - 1
end

function draw.DrawImageQuad(handle, x1, y1, x2, y2, x3, y3, x4, y4, ...)
	local image = 0
	if handle then
		image = imageNumber(handle)
		if image == 0 then
			return
		end
	end
	local count = select("#", ...)
	local s1, t1, s2, t2, s3, t3, s4, t4, stack = 0, 0, 1, 0, 1, 1, 0, 1, nil
	if count >= 8 then
		s1, t1, s2, t2, s3, t3, s4, t4, stack = ...
	elseif count >= 1 then
		stack = ...
	end
	local at = bucket:reserve(QUAD_WORDS)
	local words, floats = bucket.words, bucket.floats
	words[at] = KIND_QUAD + clip * 16
	words[at + 1] = colour
	words[at + 2] = image
	floats[at + 3] = tonumber(x1) or 0
	floats[at + 4] = tonumber(y1) or 0
	floats[at + 5] = tonumber(x2) or 0
	floats[at + 6] = tonumber(y2) or 0
	floats[at + 7] = tonumber(x3) or 0
	floats[at + 8] = tonumber(y3) or 0
	floats[at + 9] = tonumber(x4) or 0
	floats[at + 10] = tonumber(y4) or 0
	floats[at + 11] = tonumber(s1) or 0
	floats[at + 12] = tonumber(t1) or 0
	floats[at + 13] = tonumber(s2) or 1
	floats[at + 14] = tonumber(t2) or 0
	floats[at + 15] = tonumber(s3) or 1
	floats[at + 16] = tonumber(t3) or 1
	floats[at + 17] = tonumber(s4) or 0
	floats[at + 18] = tonumber(t4) or 1
	floats[at + 19] = (tonumber(stack) or 1) - 1
end

function draw.DrawString(left, top, align, textHeight, font, text)
	if text == nil then
		return
	end
	text = tostring(text)
	if text == "" then
		return
	end
	t_insert(strings, text)
	local at = bucket:reserve(TEXT_WORDS)
	local words, floats = bucket.words, bucket.floats
	words[at] = KIND_TEXT + clip * 16
	words[at + 1] = colour
	words[at + 2] = #strings
	floats[at + 3] = tonumber(left) or 0
	floats[at + 4] = tonumber(top) or 0
	floats[at + 5] = tonumber(textHeight) or 0
	floats[at + 6] = ALIGN[align] or ALIGN.LEFT
	floats[at + 7] = ScreenFonts.NUMBER[font] or ScreenFonts.NUMBER["VAR"]
end

function draw.DrawStringWidth(textHeight, font, text)
	return ScreenFonts.Width(tonumber(textHeight) or 0, font, text)
end

function draw.DrawStringCursorIndex(textHeight, font, text, x, y)
	return ScreenFonts.CursorIndex(tonumber(textHeight) or 0, font, text, tonumber(x) or 0, tonumber(y) or 0)
end

function draw.SetDrawLayer(newLayer, newSubLayer)
	layer = m_floor(tonumber(newLayer) or layer)
	subLayer = m_floor(tonumber(newSubLayer) or 0)
	useBucket()
end

function draw.GetDrawLayer()
	return layer, subLayer
end

function draw.SetViewport(x, y, w, h)
	if x == nil then
		clip = 1
		return
	end
	local key = tostring(x)..","..tostring(y)..","..tostring(w)..","..tostring(h)
	clip = clipNumber[key]
	if not clip then
		t_insert(clips, { tonumber(x) or 0, tonumber(y) or 0, tonumber(w) or 0, tonumber(h) or 0 })
		clip = #clips
		clipNumber[key] = clip
	end
end

function draw.SetDrawColor(r, g, b, a)
	if type(r) == "string" then
		local digit = r:match("^%^(%d)")
		if digit then
			local escape = ESCAPE_COLOURS[tonumber(digit)]
			setColour(escape[1], escape[2], escape[3], 1)
			return
		end
		local hex = r:match("^%^[xX](%x%x%x%x%x%x)")
		if hex then
			setColour(tonumber(hex:sub(1, 2), 16) / 255, tonumber(hex:sub(3, 4), 16) / 255, tonumber(hex:sub(5, 6), 16) / 255, 1)
		end
		return
	end
	setColour(tonumber(r) or 0, tonumber(g) or 0, tonumber(b) or 0, tonumber(a) or 1)
end

function draw.GetDrawColor()
	return red, green, blue, alpha
end

function draw.GetScreenSize()
	return width, height
end

function draw.GetCursorPos()
	return cursorX, cursorY
end

function draw.IsKeyDown(key)
	return keys[key] == true
end

-- The window's clock at the start of the frame, moving on with the work done since, so that PoB's work spread over
-- frames (node power) still stops after its share of a frame
function draw.GetTime()
	return m_floor(time + (os.clock() - clock) * 1000)
end

function draw.Copy(text)
	copied = tostring(text)
end

function draw.Paste()
	return paste or ""
end

function draw.OpenURL(url)
	t_insert(urls, tostring(url))
end

-- Every stand-in replaces the global it is named after; between frames the global does what it did before. The
-- originals are kept from the first load, so loading this module again (the specs do) doesn't wrap the wrappers.
local headless = rawget(_G, "SlopScreenHeadless")
if not headless then
	headless = { }
	for name in pairs(draw) do
		headless[name] = _G[name]
	end
	rawset(_G, "SlopScreenHeadless", headless)
end
for name, standIn in pairs(draw) do
	_G[name] = function(...)
		if recording then
			return standIn(...)
		end
		return headless[name](...)
	end
end

-- Base64 of `length` bytes
local BASE64 = ffi.new("uint8_t[64]")
do
	local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	for index = 0, 63 do
		BASE64[index] = alphabet:byte(index + 1)
	end
end
local encoded, encodedCapacity = nil, 0
local function base64(bytes, length)
	local size = math.ceil(length / 3) * 4
	if size > encodedCapacity then
		encodedCapacity = size
		encoded = ffi.new("uint8_t[?]", size)
	end
	local out, i, o = encoded, 0, 0
	while i + 3 <= length do
		local value = bor(lshift(bytes[i], 16), lshift(bytes[i + 1], 8), bytes[i + 2])
		out[o] = BASE64[rshift(value, 18)]
		out[o + 1] = BASE64[band(rshift(value, 12), 63)]
		out[o + 2] = BASE64[band(rshift(value, 6), 63)]
		out[o + 3] = BASE64[band(value, 63)]
		i, o = i + 3, o + 4
	end
	local rest = length - i
	if rest > 0 then
		local value = lshift(bytes[i], 16)
		if rest == 2 then
			value = bor(value, lshift(bytes[i + 1], 8))
		end
		out[o] = BASE64[rshift(value, 18)]
		out[o + 1] = BASE64[band(rshift(value, 12), 63)]
		out[o + 2] = rest == 2 and BASE64[band(rshift(value, 6), 63)] or 61
		out[o + 3] = 61
	end
	return ffi.string(out, size)
end

-- The frame goes into the answer as it is: base64 needs no escaping, and dkjson's check for characters to escape
-- takes most of the time of a frame of the tree (a megabyte)
local RAW_JSON = {
	__tojson = function(raw)
		return "\"" .. raw.text .. "\""
	end,
}

local frameWords, frameCapacity = nil, 0
local function encode()
	table.sort(used, function(a, b)
		if a.layer ~= b.layer then
			return a.layer < b.layer
		end
		return a.subLayer < b.subLayer
	end)
	local total = 0
	for _, each in ipairs(used) do
		total = total + each.length
	end
	if total > frameCapacity then
		frameCapacity = total
		frameWords = ffi.new("uint32_t[?]", total)
	end
	local at = 0
	for _, each in ipairs(used) do
		ffi.copy(frameWords + at, each.words, each.length * 4)
		at = at + each.length
	end
	return base64(ffi.cast("uint8_t*", frameWords), total * 4), total
end

-- Whether PoB has work in progress that needs more frames: node power on the tree, or a background script
local function busy()
	local launch = rawget(_G, "launch")
	if launch and launch.subScripts and next(launch.subScripts) then
		return true
	end
	local build = rawget(_G, "build")
	local calcsTab = build and build.calcsTab
	if not calcsTab then
		return false
	end
	if calcsTab.powerBuilder ~= nil then
		return true
	end
	-- The flag only starts node power when the tree shows its heat map (PassiveTreeView:Draw)
	local viewer = build.treeTab and build.treeTab.viewer
	return calcsTab.powerBuildFlag == true and build.viewMode == "TREE" and viewer ~= nil and viewer.showHeatMap == true
end

-- The engines run PoB from the repository, so PoB is in developer mode (the right folders for builds and the
-- change log come with it). "PoB UI" hides the two things that say so: the warning toast and the bottom label.
local quiet = false
local function quietDevMode()
	local launch = rawget(_G, "launch")
	local main = launch and launch.main
	if quiet or not main or not main.controls then
		return
	end
	quiet = true
	for index = #(main.toastMessages or { }), 1, -1 do
		if main.toastMessages[index]:find("Developer Mode active", 1, true) then
			table.remove(main.toastMessages, index)
			if index == 1 and main.toastMode then
				-- It was already sliding in: put the bar back
				main.toastMode, main.mainBarHeight = nil, 58
			end
		end
	end
	if main.controls.devMode then
		main.controls.devMode.shown = false
	end
end

-- The window keeps the builds: it opens them in every engine and saves them where the player chooses. So when PoB's
-- window asks for its build list (its "<< Back" button, the mouse's back button, or "Don't save" in its "save
-- changes?" popup), the build stays open and the answer asks the window to show its own list. PoB's objects keep the
-- original functions as slopSetMode and slopOpenSavePopup.
local function hostSetMode(self, mode, ...)
	if recording and mode == "LIST" then
		askedBuilds = true
		return
	end
	local current = rawget(_G, "build")
	if recording and current then
		-- Not PoB's developer mode autosave of the build it closes (see the engine's load request)
		current.abortSave = true
	end
	return self.slopSetMode(self, mode, ...)
end
local function hostOpenSavePopup(self, mode, ...)
	if recording and mode == "LIST" then
		askedBuilds = true
		return
	end
	return self.slopOpenSavePopup(self, mode, ...)
end
local function hostBuildList()
	local launch = rawget(_G, "launch")
	local main = launch and launch.main
	if main and main.SetMode ~= hostSetMode then
		main.slopSetMode = main.slopSetMode or main.SetMode
		main.SetMode = hostSetMode
	end
	local current = rawget(_G, "build")
	if current and current.OpenSavePopup ~= hostOpenSavePopup then
		current.slopOpenSavePopup = current.slopOpenSavePopup or current.OpenSavePopup
		current.OpenSavePopup = hostOpenSavePopup
	end
end

-- Draws one frame of PoB's window. The request:
--   width, height   the size of PoB's window in pixels
--   x, y            the cursor, relative to PoB's window
--   keys            the keys and mouse buttons held, by SimpleGraphic's names ("CTRL", "LEFTBUTTON", "a")
--   events          what happened since the last frame, in order: { type = "down" | "up" | "char", key, double?, x?, y? }
--                   ("down" and "up" for keys and buttons, the wheel as "WHEELUP" or "WHEELDOWN"; "char" for typing)
--   time            the window's clock in milliseconds
--   paste           the clipboard's text, when the events include a paste
-- The answer: frame (base64), words, strings, images ({ id, file, repeat }), clips, busy (PoB wants another frame
-- soon), edited (the input changed the build), copy (text PoB put on the clipboard), urls (links PoB opened),
-- builds (PoB asked for its build list: the window shows its own).
function Screen.Frame(request)
	local build = rawget(_G, "build")
	local revision = build and build.outputRevision
	local events = request.events or { }
	quietDevMode()
	hostBuildList()
	begin(request)
	local ok, err = pcall(function()
		for _, event in ipairs(events) do
			if event.x and event.y then
				cursorX, cursorY = tonumber(event.x) or cursorX, tonumber(event.y) or cursorY
			end
			if event.type == "down" then
				runCallback("OnKeyDown", event.key, event.double == true)
			elseif event.type == "up" then
				runCallback("OnKeyUp", event.key)
			elseif event.type == "char" then
				runCallback("OnChar", event.key)
			end
		end
		cursorX, cursorY = tonumber(request.x) or cursorX, tonumber(request.y) or cursorY
		runCallback("OnFrame")
	end)
	recording = false
	if not ok then
		error(err, 0)
	end
	local frame, words = encode()
	build = rawget(_G, "build")
	return {
		frame = setmetatable({ text = frame }, RAW_JSON),
		words = words,
		strings = strings,
		images = images,
		clips = clips,
		busy = busy(),
		edited = #events > 0 and build ~= nil and build.outputRevision ~= revision,
		copy = copied,
		urls = urls,
		builds = askedBuilds,
	}
end

return Screen
