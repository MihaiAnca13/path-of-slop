// What the Skills pane reads out of a skill group: its lead gem, where a granted skill comes from, a gem's words.

import type { Gem, SkillGroup, WeaponSet } from "../../api";
import { plainText } from "../../text/PobText";

/**
 * The group's skill: its first skill gem that is switched on, as PoB names a group and picks its skill by the gems
 * that are on; else its first skill gem; none when the group holds only supports (or nothing).
 */
export function leadGem(group: SkillGroup): Gem | undefined {
  return group.gems.find((gem) => !gem.support && gem.enabled) ?? group.gems.find((gem) => !gem.support);
}

/** The class that colours a gem by its attribute: red, green, blue, or white without one. */
export function attrClass(gem: Gem | undefined): string {
  switch (gem?.attr) {
    case "Str":
      return "a-str";
    case "Dex":
      return "a-dex";
    case "Int":
      return "a-int";
    default:
      return "a-none";
  }
}

export interface Source {
  kind: "item" | "tree" | "other";
  /** What the pane writes: the item's name ("Doom Song"), "Passive tree", or PoB's word ("Default Attack"). */
  text: string;
  /** The whole of it, for the title: "Doom Song, Attuned Wand". */
  full: string;
}

/** Where a granted skill comes from, from PoB's `source` ("Item:<id>:<name>", "Tree:<node id>", "Default Attack"...). */
export function sourceOf(group: SkillGroup): Source | null {
  const source = group.source;
  if (!source) return null;
  const item = /^Item:[^:]*:(.*)$/.exec(source);
  if (item) {
    const full = plainText(item[1]).trim();
    // A rare or unique is "Title, Base": the title is what the player knows it by
    const text = full.split(", ")[0] || full;
    return { kind: "item", text, full: full || "an item" };
  }
  const tree = /^Tree:(.*)$/.exec(source);
  if (tree) return { kind: "tree", text: "Passive tree", full: `The passive tree (node ${tree[1]})` };
  return { kind: "other", text: source, full: source };
}

/** The roman numeral of a weapon set. */
export const SET_NAME: Record<WeaponSet, string> = { 1: "I", 2: "II", 3: "III" };

/** "Level 14 · 10% quality"; supports have no levels in PoE2, so only their quality. */
export function levelText(gem: Gem): string {
  const parts: string[] = [];
  if (!gem.support && gem.level !== undefined) parts.push(`Level ${gem.level}`);
  if (gem.quality) parts.push(`${gem.quality}% quality`);
  return parts.join(" · ");
}

/** A support's short name, for its socket when there is no picture: "Fire Penetration I" -> "FPI". */
export function initials(name: string): string {
  const words = plainText(name).split(/[\s-]+/).filter(Boolean);
  const short = words.map((word) => (/^[IVX]+$/.test(word) ? word : (/[A-Za-z0-9]/.exec(word)?.[0] ?? "").toUpperCase())).join("");
  return short.slice(0, 4) || "?";
}

export type Line = import("../../api").TipLine;

/**
 * PoB's tooltip lines for a gem without what the pane shows another way: the name (the plate has it), the padding PoB
 * leaves for its own icon, and PoB's hint about Shift + Right-Click (a right-click takes a gem out here). One
 * separator between blocks, none at either end.
 */
export function tidyLines(lines: Line[], name: string): Line[] {
  const kept: Line[] = [];
  lines.forEach((line, index) => {
    if (!line) {
      if (kept.length > 0 && kept[kept.length - 1] !== false) kept.push(false);
      return;
    }
    const plain = plainText(line[0]).trim();
    if (plain === "" || (index === 0 && plain === plainText(name).trim()) || /right-click/i.test(plain)) return;
    // The padding is spaces before the text, also after the colour codes it starts with
    kept.push([line[0].replace(/^\s+/, "").replace(/^((?:\^(?:x[0-9a-fA-F]{6}|[0-9]))+)\s+/, "$1"), line[1]]);
  });
  while (kept.length > 0 && kept[kept.length - 1] === false) kept.pop();
  return kept;
}
