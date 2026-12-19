// PoB's bitmap fonts (runtime/SimpleGraphic/Fonts), read and measured the way the engine measures them
// (src/Ext/Engine/ScreenFonts.lua), so that text lands where PoB laid it out. The rules are SimpleGraphic's:
// - each font has 16 heights with the 128 ASCII glyphs; text of another height uses the smallest height that is
//   at least as tall, scaled;
// - colour codes (^0 to ^9, ^xRRGGBB) change the colour and take no room; a tab is four spaces; a character outside
//   ASCII is drawn as "?";
// - CENTER and RIGHT place the line in the viewport, CENTER_X and RIGHT_X around x, rounded down to whole pixels.

/** PoB's font names in the engine's order: a text record's font number is its place here, from 1. */
export const FONT_NAMES = ["VAR", "VAR BOLD", "FIXED", "FONTIN", "FONTIN ITALIC", "FONTIN SC", "FONTIN SC ITALIC"] as const;

const FONT_FILES: Record<(typeof FONT_NAMES)[number], string> = {
  VAR: "Liberation Sans",
  "VAR BOLD": "Liberation Sans Bold",
  FIXED: "Bitstream Vera Sans Mono",
  FONTIN: "Fontin",
  "FONTIN ITALIC": "Fontin Italic",
  "FONTIN SC": "Fontin SmallCaps",
  "FONTIN SC ITALIC": "Fontin SmallCaps Italic",
};

/** SimpleGraphic's colour codes ^0 to ^9. */
export const ESCAPE_COLOURS: [number, number, number][] = [
  [0, 0, 0], [1, 0, 0], [0, 1, 0], [0, 0, 1], [1, 1, 0],
  [0.5, 0, 1], [0, 1, 1], [1, 1, 1], [0.7, 0.7, 0.7], [0.4, 0.4, 0.4],
];

export interface Glyph {
  x: number;
  y: number;
  width: number;
  before: number;
  after: number;
}

export interface FontSize {
  height: number;
  glyphs: Glyph[];
  /** "Fonts/<file>.<height>.tga": the picture the glyphs are in. */
  atlas: string;
}

export interface Font {
  /** Smallest first. */
  sizes: FontSize[];
}

export function parseFont(text: string, file: string): Font {
  const sizes: FontSize[] = [];
  let current: FontSize | null = null;
  for (const line of text.split(/\r?\n/)) {
    const height = /^HEIGHT\s+(\d+)/.exec(line);
    if (height) {
      current = { height: Number(height[1]), glyphs: [], atlas: `Fonts/${file}.${height[1]}.tga` };
      sizes.push(current);
      continue;
    }
    const glyph = /^GLYPH\s+(-?\d+)\s+(-?\d+)\s+(-?\d+)\s+(-?\d+)\s+(-?\d+)/.exec(line);
    if (glyph && current) {
      current.glyphs.push({ x: Number(glyph[1]), y: Number(glyph[2]), width: Number(glyph[3]), before: Number(glyph[4]), after: Number(glyph[5]) });
    }
  }
  if (sizes.length === 0) throw new Error(`the font ${file} has no heights`);
  sizes.sort((a, b) => a.height - b.height);
  return { sizes };
}

export function fontFile(number: number): string {
  return FONT_FILES[FONT_NAMES[number - 1] ?? "VAR"];
}

export function sizeFor(font: Font, height: number): FontSize {
  return font.sizes.find((size) => size.height >= height) ?? font.sizes[font.sizes.length - 1];
}

const CARET = 94; // ^
const QUESTION = 63; // ?
const SPACE = 32;
const TAB = 9;

/** The length of the colour code at `at`, or 0. */
export function escapeLength(text: string, at: number): number {
  if (text.charCodeAt(at) !== CARET) return 0;
  const next = text.charCodeAt(at + 1);
  if (next >= 48 && next <= 57) return 2;
  if ((next === 120 || next === 88) && /^[0-9a-fA-F]{6}$/.test(text.slice(at + 2, at + 8))) return 8;
  return 0;
}

/** The colour a code at `at` sets, as 0..1 RGB. */
export function escapeColour(text: string, at: number): [number, number, number] {
  const next = text.charCodeAt(at + 1);
  if (next >= 48 && next <= 57) return ESCAPE_COLOURS[next - 48];
  const hex = text.slice(at + 2, at + 8);
  return [parseInt(hex.slice(0, 2), 16) / 255, parseInt(hex.slice(2, 4), 16) / 255, parseInt(hex.slice(4, 6), 16) / 255];
}

/** The glyph a character of the text is drawn with, and how many UTF-16 units it takes. */
export function glyphAt(size: FontSize, text: string, at: number): { glyph: Glyph | undefined; units: number; advance: number } {
  const code = text.codePointAt(at) ?? QUESTION;
  const units = code > 0xffff ? 2 : 1;
  if (code === TAB) {
    const space = size.glyphs[SPACE];
    return { glyph: undefined, units, advance: space ? 4 * (space.width + space.before + space.after) : 0 };
  }
  const glyph = size.glyphs[code < 128 ? code : QUESTION];
  return { glyph, units, advance: glyph ? glyph.width + glyph.before + glyph.after : 0 };
}

/** The width of one line from `from` to its end (a line break or the end of the text), unscaled. */
export function lineWidth(size: FontSize, text: string, from: number): number {
  let width = 0;
  let at = from;
  while (at < text.length && text.charCodeAt(at) !== 10) {
    const skip = escapeLength(text, at);
    if (skip > 0) {
      at += skip;
      continue;
    }
    const { units, advance } = glyphAt(size, text, at);
    width += advance;
    at += units;
  }
  return width;
}
