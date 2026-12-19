-- Path of Building (fork)
--
-- Module: Engine / ScreenFonts
-- How wide PoB's text is, measured with the bitmap fonts PoB's own window draws with (runtime/SimpleGraphic/Fonts),
-- so that PoB lays out its screens for the window's "PoB UI" exactly as the window draws them. The window reads the same
-- files the same way (app/src/pob/fonts.ts).
--
-- A font's .tgf file has 16 heights, each with the 128 ASCII glyphs: where the glyph is in that height's picture,
-- its width, and the space before and after it. These are SimpleGraphic's rules (r_font.cpp):
-- - Text of a height the font doesn't have uses the smallest height that is at least as tall, scaled down.
-- - A line is as wide as its glyphs and the space around them. Colour codes (^1 to ^9, ^xRRGGBB) take no room; a tab
--   is four spaces. A character outside ASCII is drawn as "?".
-- - Text with line breaks is as wide as its widest line, rounded down to whole pixels.
--
local m_floor = math.floor
local s_byte = string.byte

local ScreenFonts = { }

ScreenFonts.DIR = "../runtime/SimpleGraphic/Fonts/"

-- PoB's font names, and the files SimpleGraphic draws them with. The order gives each font its number in a frame
-- (Ext/Engine/Screen.lua).
ScreenFonts.NAMES = { "VAR", "VAR BOLD", "FIXED", "FONTIN", "FONTIN ITALIC", "FONTIN SC", "FONTIN SC ITALIC" }
ScreenFonts.FILES = {
	["VAR"] = "Liberation Sans",
	["VAR BOLD"] = "Liberation Sans Bold",
	["FIXED"] = "Bitstream Vera Sans Mono",
	["FONTIN"] = "Fontin",
	["FONTIN ITALIC"] = "Fontin Italic",
	["FONTIN SC"] = "Fontin SmallCaps",
	["FONTIN SC ITALIC"] = "Fontin SmallCaps Italic",
}
ScreenFonts.NUMBER = { }
for number, name in ipairs(ScreenFonts.NAMES) do
	ScreenFonts.NUMBER[name] = number
end

local CARET, LINE_BREAK, TAB, SPACE, QUESTION = s_byte("^"), s_byte("\n"), s_byte("\t"), s_byte(" "), s_byte("?")

-- Each font as a list of its heights, smallest first: { height, advance = { [code] = pixels } }
local fonts = { }

local function parse(file)
	local path = ScreenFonts.DIR..file..".tgf"
	local handle = io.open(path, "r")
	if not handle then
		error("PoB's font file "..path.." is missing", 0)
	end
	local font, current = { }, nil
	for line in handle:lines() do
		local height = line:match("^HEIGHT%s+(%d+)")
		if height then
			current = { height = tonumber(height), advance = { }, count = 0 }
			font[#font + 1] = current
		elseif current then
			local width, before, after = line:match("^GLYPH%s+%-?%d+%s+%-?%d+%s+(%-?%d+)%s+(%-?%d+)%s+(%-?%d+)")
			if width then
				current.advance[current.count] = tonumber(width) + tonumber(before) + tonumber(after)
				current.count = current.count + 1
			end
		end
	end
	handle:close()
	if #font == 0 then
		error("PoB's font file "..path.." has no heights", 0)
	end
	table.sort(font, function(a, b) return a.height < b.height end)
	return font
end

local function fontOf(name)
	local font = fonts[name]
	if not font then
		font = parse(ScreenFonts.FILES[name] or ScreenFonts.FILES["VAR"])
		fonts[name] = font
	end
	return font
end

-- The height of the font that draws text `height` pixels tall
local function sizeFor(font, height)
	for _, size in ipairs(font) do
		if size.height >= height then
			return size
		end
	end
	return font[#font]
end

-- The length of the colour code at `at`, or 0
local function escapeLength(text, at)
	if s_byte(text, at) ~= CARET then
		return 0
	end
	local next = s_byte(text, at + 1)
	if next and next >= 48 and next <= 57 then
		return 2
	end
	if (next == 120 or next == 88) and text:sub(at + 2, at + 7):match("^%x%x%x%x%x%x$") then
		return 8
	end
	return 0
end
ScreenFonts.EscapeLength = escapeLength

-- The bytes of the UTF-8 character that starts with `byte`
local function utf8Length(byte)
	if byte < 0xC0 then
		return 1
	elseif byte < 0xE0 then
		return 2
	elseif byte < 0xF0 then
		return 3
	end
	return 4
end

-- Walks one line from `from`, calling step(first byte, last byte, advance) for each character that takes room.
-- Returns where the line ends (the line break, or past the end).
local function walkLine(size, text, from, step)
	local at, length = from, #text
	local advance = size.advance
	while at <= length do
		local byte = s_byte(text, at)
		if byte == LINE_BREAK then
			return at
		end
		local skip = escapeLength(text, at)
		if skip > 0 then
			at = at + skip
		else
			local count, pixels = 1, nil
			if byte == TAB then
				pixels = 4 * (advance[SPACE] or 0)
			elseif byte >= 128 then
				count = utf8Length(byte)
				pixels = advance[QUESTION] or 0
			else
				pixels = advance[byte] or 0
			end
			if step then
				step(at, at + count - 1, pixels)
			end
			at = at + count
		end
	end
	return at
end

local function lineWidth(size, text, from)
	local width = 0
	local finish = walkLine(size, text, from, function(_, _, pixels)
		width = width + pixels
	end)
	return width, finish
end

-- DrawStringWidth(height, font, text)
function ScreenFonts.Width(height, name, text)
	text = tostring(text)
	local size = sizeFor(fontOf(name), height)
	local scale = height / size.height
	local widest, from = 0, 1
	while true do
		local width, finish = lineWidth(size, text, from)
		widest = math.max(widest, m_floor(width * scale))
		if finish > #text then
			return widest
		end
		from = finish + 1
	end
end

-- DrawStringCursorIndex(height, font, text, cursorX, cursorY): where a click at the cursor puts the caret, as the
-- position of the byte it goes before (1 is the start, #text + 1 the end). The cursor is relative to the text's
-- top left; the line is the one the cursor is over, and the caret goes before the character whose left half the
-- cursor is in.
function ScreenFonts.CursorIndex(height, name, text, cursorX, cursorY)
	text = tostring(text)
	local size = sizeFor(fontOf(name), height)
	local scale = height / size.height
	local from, lineBottom = 1, height
	while cursorY > lineBottom do
		local finish = walkLine(size, text, from)
		if finish > #text then
			break
		end
		from, lineBottom = finish + 1, lineBottom + height
	end
	local x, caret = 0, nil
	local finish = walkLine(size, text, from, function(first, _, pixels)
		if not caret then
			local width = pixels * scale
			if cursorX < x + width / 2 then
				caret = first
			end
			x = x + width
		end
	end)
	return caret or finish
end

return ScreenFonts
