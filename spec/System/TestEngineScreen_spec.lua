-- Fork feature: Ext/Engine/Screen. The window's "PoB UI" is PoB's own window: a frame must hold what PoB drew, in the
-- format the window reads, PoB must measure its text as the window draws it, the window's clicks and keys must reach
-- PoB, and between frames SimpleGraphic must answer as it did before.
describe("Engine screen", function()
	local dkjson = require("dkjson")
	local ffi = require("ffi")
	local Engine, ScreenFonts
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"
	local WIDTH, HEIGHT = 1280, 800

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(tbl)
		local answer = request(tbl)
		assert.is_true(answer.ok, answer.error)
		return answer
	end

	local function frame(fields)
		local tbl = { cmd = "screen.frame", width = WIDTH, height = HEIGHT, x = -1, y = -1, keys = { }, events = { }, time = 0 }
		for key, value in pairs(fields or { }) do
			tbl[key] = value
		end
		return ok(tbl)
	end

	local function decodeBase64(text)
		local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
		local value = { }
		for index = 1, 64 do
			value[alphabet:byte(index)] = index - 1
		end
		local bytes = { }
		for at = 1, #text, 4 do
			local a, b, c, d = text:byte(at, at + 3)
			local n = value[a] * 262144 + value[b] * 4096 + (value[c] or 0) * 64 + (value[d] or 0)
			bytes[#bytes + 1] = string.char(math.floor(n / 65536) % 256)
			if c ~= 61 then
				bytes[#bytes + 1] = string.char(math.floor(n / 256) % 256)
			end
			if d ~= 61 then
				bytes[#bytes + 1] = string.char(n % 256)
			end
		end
		return table.concat(bytes)
	end

	-- The frame's records, as the window reads them (app/src/pob/painter.ts)
	local function records(answer)
		local bytes = decodeBase64(answer.frame)
		assert.are.equal(answer.words * 4, #bytes)
		local buffer = ffi.new("uint8_t[?]", #bytes + 4)
		ffi.copy(buffer, bytes, #bytes)
		local words, floats = ffi.cast("uint32_t*", buffer), ffi.cast("float*", buffer)
		local list = { }
		local at = 0
		while at < answer.words do
			local kind, clip = words[at] % 16, math.floor(words[at] / 16)
			local record = { kind = kind, clip = clip, colour = words[at + 1], number = words[at + 2] }
			local count = ({ 9, 17, 5 })[kind]
			assert.is_not_nil(count, "a record of kind "..kind)
			assert.is_true(clip >= 1 and clip <= #answer.clips, "a record in clip "..clip)
			for index = 1, count do
				record[index] = floats[at + 2 + index]
			end
			list[#list + 1] = record
			at = at + 3 + count
		end
		assert.are.equal(answer.words, at)
		return list
	end

	local function texts(answer)
		local found = { }
		for _, record in ipairs(records(answer)) do
			if record.kind == 3 then
				found[answer.strings[record.number]] = true
			end
		end
		return found
	end

	local function centre(control)
		local x, y = control:GetPos()
		local w, h = control:GetSize()
		return math.floor(x + w / 2), math.floor(y + h / 2)
	end

	local function click(x, y)
		return frame({ x = x, y = y, events = {
			{ type = "down", key = "LEFTBUTTON", x = x, y = y },
			{ type = "up", key = "LEFTBUTTON", x = x, y = y },
		} })
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		ScreenFonts = LoadModule("Ext/Engine/ScreenFonts")
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
	end)

	it("draws PoB's window into a frame", function()
		local answer = frame()
		assert.is_true(answer.words > 1000)
		assert.are.same({ 0, 0, WIDTH, HEIGHT }, answer.clips[1])
		local shown = texts(answer)
		for _, label in ipairs({ "Tree", "Skills", "Items", "Calcs", "Configuration" }) do
			assert.is_true(shown[label], label.." isn't on the screen")
		end
		assert.is_false(answer.edited)
		assert.is_nil(answer.summary)
		-- PoB laid itself out for PoB's window's size
		assert.are.equal(WIDTH, __mainObject__.main.screenW)
		assert.are.equal(HEIGHT, __mainObject__.main.screenH)
	end)

	it("records what is drawn by layer, with its colour and viewport", function()
		__callbackTable__.OnFrame = function()
			SetDrawLayer(5)
			SetDrawColor("^1")
			DrawString(10, 20, "CENTER_X", 16, "FONTIN SC", "later")
			SetDrawLayer(1, 2)
			SetViewport(100, 50, 200, 80)
			SetDrawColor(0, 0, 1, 0.5)
			DrawImage(nil, 1, 2, 3, 4)
			SetViewport()
			DrawImageQuad(nil, 1, 2, 3, 4, 5, 6, 7, 8)
		end
		local ok, answer = pcall(frame)
		__callbackTable__.OnFrame = nil
		assert.is_true(ok, answer)
		local list = records(answer)
		assert.are.equal(3, #list)
		local image, quad, text = list[1], list[2], list[3]
		-- Layer 1 comes before layer 5, and within a layer the order drawn
		assert.are.equal(1, image.kind)
		assert.are.equal(2, quad.kind)
		assert.are.equal(3, text.kind)
		-- A plain colour has no picture
		assert.are.equal(0, image.number)
		assert.are.same({ 1, 2, 3, 4, 0, 0, 1, 1, 0 }, { unpack(image, 1, 9) })
		assert.are.same({ 100, 50, 200, 80 }, answer.clips[image.clip])
		assert.are.equal(1, quad.clip)
		-- Colours are bytes R, G, B, A
		assert.are.equal(0 + 0 * 256 + 255 * 65536 + 128 * 16777216, image.colour)
		assert.are.equal(255 + 255 * 16777216, text.colour)
		assert.are.equal("later", answer.strings[text.number])
		assert.are.same({ 10, 20, 16, 4, ScreenFonts.NUMBER["FONTIN SC"] }, { unpack(text, 1, 5) })
	end)

	it("hides developer mode", function()
		frame()
		local main = __mainObject__.main
		for _, message in ipairs(main.toastMessages) do
			assert.is_nil(message:find("Developer Mode active", 1, true))
		end
		assert.is_false(main.controls.devMode:IsShown())
		assert.is_nil(texts(frame())["^xFF7700Dev Mode"])
	end)

	it("measures text with PoB's fonts", function()
		local life = ScreenFonts.Width(16, "VAR", "Life")
		assert.is_true(life > 10 and life < 40)
		-- Colour codes take no room
		assert.are.equal(life, ScreenFonts.Width(16, "VAR", "^1Life"))
		assert.are.equal(life, ScreenFonts.Width(16, "VAR", "^xFF0000Life"))
		-- A taller height is wider, and several lines are as wide as the widest
		assert.is_true(ScreenFonts.Width(32, "VAR", "Life") > life)
		assert.are.equal(ScreenFonts.Width(16, "VAR", "Energy Shield"), ScreenFonts.Width(16, "VAR", "Life\nEnergy Shield\nMana"))
		-- Each font is measured from its own file
		assert.are_not.equal(ScreenFonts.Width(16, "VAR", "Mmmm"), ScreenFonts.Width(16, "FIXED", "Mmmm"))
		-- The caret goes before the first letter at the left edge, and after the last one past the end
		assert.are.equal(1, ScreenFonts.CursorIndex(16, "VAR", "Life", 0, 0))
		assert.are.equal(5, ScreenFonts.CursorIndex(16, "VAR", "Life", life + 10, 0))
	end)

	it("answers PoB's questions about the screen only while it draws", function()
		local inside
		local main = __mainObject__.main
		local draw = main.OnFrame
		main.OnFrame = function(self)
			inside = { GetScreenSize() }
			inside.width = DrawStringWidth(16, "VAR", "Life")
			return draw(self)
		end
		frame({ x = 100, y = 50, keys = { "CTRL" } })
		main.OnFrame = draw
		assert.are.same({ WIDTH, HEIGHT }, { inside[1], inside[2] })
		assert.are.equal(ScreenFonts.Width(16, "VAR", "Life"), inside.width)
		-- Between frames, the headless answers
		local w, h = GetScreenSize()
		assert.are.same({ 1920, 1080 }, { w, h })
		assert.are.equal(1, DrawStringWidth(16, "VAR", "Life"))
		assert.is_falsy((IsKeyDown("CTRL")))
	end)

	it("takes clicks", function()
		frame()
		assert.are.equal("TREE", build.viewMode)
		local x, y = centre(build.controls.modeCalcs)
		local answer = click(x, y)
		assert.are.equal("CALCS", build.viewMode)
		-- Showing another tab isn't an edit
		assert.is_false(answer.edited)
	end)

	it("asks the window for its build list when PoB wants its own", function()
		frame()
		for _, changed in ipairs({ false, true }) do
			-- "<< Back" goes to the list, through the "save changes?" popup when the build has changes
			if changed then
				build.modFlag = true
				frame()
				assert.is_true(build.unsaved)
			end
			local answer = click(centre(build.controls.back))
			assert.is_true(answer.builds)
			-- The build stays open, with no popup and no autosave
			assert.are.equal("BUILD", __mainObject__.main.mode)
			assert.is_nil(__mainObject__.main.newMode)
			assert.are.equal(0, #__mainObject__.main.popups)
			assert.is_false(frame().builds)
		end
	end)

	it("says when input edited the build, with the build as the new panes show it", function()
		frame()
		local level = build.characterLevel
		local x, y = centre(build.controls.characterLevel.controls.buttonUp)
		local answer = click(x, y)
		assert.are.equal(level + 1, build.characterLevel)
		assert.is_true(answer.edited)
		assert.is_not_nil(answer.summary)
		assert.is_not_nil(answer.state)
		assert.is_not_nil(answer.sheet)
	end)

	it("takes typing", function()
		frame()
		local box = build.controls.characterLevel
		local x, y = centre(box)
		click(x, y)
		assert.is_true(box.hasFocus)
		-- Select everything, then type a new level and press Enter
		frame({ keys = { "CTRL" }, events = { { type = "down", key = "CTRL" }, { type = "down", key = "a" }, { type = "up", key = "a" }, { type = "up", key = "CTRL" } } })
		local answer = frame({ events = {
			{ type = "char", key = "7" }, { type = "char", key = "0" }, { type = "down", key = "RETURN" }, { type = "up", key = "RETURN" },
		} })
		assert.are.equal(70, build.characterLevel)
		assert.is_true(answer.edited)
	end)
end)
