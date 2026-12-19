import { describe, expect, it } from "vitest";
import type { Gem, GemInfo, GemPower, GemRow, GemTab, SkillGroup } from "../../api";
import {
  barOf,
  candidatesOf,
  changeBlocks,
  figure,
  groupName,
  matcher,
  percent,
  roman,
  searchText,
  shortReason,
  signed,
  socketHolds,
  socketInfo,
  tierBlocks,
  verdicts,
  windowOrder,
} from "./model";

const gem = (id: string, extra: Partial<GemInfo> = {}): GemInfo => ({
  id,
  gameId: id,
  skillId: id,
  name: id,
  kind: "active",
  tags: [],
  lineage: false,
  ...extra,
});

const row = (id: string, value: number | undefined, extra: Partial<GemRow> = {}): GemRow => ({ id, value, usable: true, ...extra });

const ranking = (rows: GemRow[], base?: number): GemPower => ({
  ticket: 1,
  kind: "active",
  group: 1,
  slot: 1,
  stat: "CombinedDPS",
  measure: "main",
  base,
  canSupport: [],
  rows,
  ms: 0,
  engines: 8,
});

const tabs: GemTab[] = ["Assassin", "Sorceress", "Sword", "Home"].map((id) => ({ id, name: id, icon: "", background: "" }));

describe("the game's tabs", () => {
  it("come in the order the Gemcutting window shows them, with the ones it doesn't know last", () => {
    expect(windowOrder(tabs).map((tab) => tab.id)).toEqual(["Sorceress", "Assassin", "Sword", "Home"]);
  });
});

describe("the socket a picker is opened for", () => {
  const gems: Gem[] = [
    { name: "Fireball", slot: 1, enabled: true, support: false, count: 1, id: "Fireball" },
    { name: "Controlled Destruction", slot: 2, enabled: true, support: true, count: 1 },
  ];
  const groups: SkillGroup[] = [
    { index: 1, label: "", ownLabel: "", inFullDPS: false, enabled: true, main: true, weaponSets: [1], fullDPS: false, gems },
    { index: 2, label: "Auras", ownLabel: "Auras", inFullDPS: false, enabled: true, main: false, weaponSets: [1], fullDPS: false, gems: [] },
  ];

  it("knows the socket's gem, its group and whether it is the main one", () => {
    expect(socketInfo(groups, 1, 2)).toMatchObject({ current: gems[1], inMain: true, mainGem: gems[0], newGroup: false, newSocket: false });
    expect(socketInfo(groups, "new", 1)).toMatchObject({ group: null, current: null, newGroup: true, mainGem: gems[0] });
  });

  it("knows the socket after the last gem is a new one", () => {
    expect(socketInfo(groups, 1, 3).newSocket).toBe(true);
    expect(socketHolds(socketInfo(groups, 1, 3), 3)).toBe("a new socket");
    expect(socketHolds(socketInfo(groups, 1, 4), 4)).toBeNull();
    expect(socketHolds(socketInfo(groups, 1, 1), 1)).toBe("gem Fireball Fireball");
    expect(socketHolds(socketInfo(groups, "new", 1), 1)).toBe("a new group");
    // A group that has gone since the picker opened holds nothing
    expect(socketHolds(socketInfo(groups, 9, 1), 1)).toBeNull();
  });

  it("names a group by PoB's label, else by its skill", () => {
    expect(groupName(groups[1])).toBe("Auras");
    expect(groupName(groups[0])).toBe("Fireball");
    expect(groupName(null)).toBe("a new group");
    expect(groupName({ ...groups[0], label: "  ", gems: [] })).toBe("group 1");
  });
});

describe("the gems a socket could take", () => {
  it("leaves out the ones the game didn't offer: granted skills, legacy gems and the other kind", () => {
    const gems = [
      gem("a"),
      gem("b", { kind: "support" }),
      gem("c", { granted: "item" }),
      gem("d", { legacy: true }),
      gem("e", { granted: "tree" }),
    ];
    expect(candidatesOf(gems, "active").map((each) => each.id)).toEqual(["a"]);
  });
});

describe("what a gem would change", () => {
  it("says why a gem can't be used, and nothing when PoB has no number", () => {
    const found = verdicts(ranking([row("a", 5, { usable: false, reason: "requires a shield" }), row("b", undefined), row("c", Infinity)], 10), null, true);
    expect(found.byId.get("a")).toEqual({ kind: "unusable", reason: "requires a shield" });
    expect(found.byId.get("b")).toEqual({ kind: "none" });
    expect(found.byId.get("c")).toEqual({ kind: "none" });
  });

  it("marks what goes up and down against the stat as it is now", () => {
    const found = verdicts(ranking([row("a", 120), row("b", 80), row("c", 100)], 100), null, true);
    expect(found.byId.get("a")).toEqual({ kind: "up", value: 120, pct: 20, delta: 20 });
    expect(found.byId.get("b")).toEqual({ kind: "down", value: 80, pct: -20, delta: -20 });
    expect(found.byId.get("c")).toEqual({ kind: "same", value: 100 });
    expect(found.scale).toBe(20);
    expect(found.base).toBe(100);
  });

  it("gives a gem that does nothing in the socket its figure as a group of its own", () => {
    // As a group of its own, b is the same as the group's own figure already is: it would leave the group with nothing
    const own = ranking([row("a", 40), row("b", 10)], 10);
    const found = verdicts(ranking([row("a", 0), row("b", 0)], 100), own, true);
    expect(found.byId.get("a")).toEqual({ kind: "own", value: 40, pct: 300, delta: 30 });
    expect(found.byId.get("b")).toEqual({ kind: "nodamage" });
    expect(found.scale).toBe(300);
  });

  it("waits for the group's own figures rather than call a gem useless", () => {
    const found = verdicts(ranking([row("a", 0)], 100), null, true, true);
    expect(found.byId.get("a")).toEqual({ kind: "pending" });
  });

  it("leaves out of the bars one gem far above the rest, and still marks it", () => {
    const found = verdicts(ranking([row("a", 1000), row("b", 105), row("c", 110)], 100), null, true);
    expect(found.byId.get("a")).toMatchObject({ kind: "up", outlier: true });
    expect(found.scale).toBe(10);
    expect(barOf(found.byId.get("a")!, found.scale)).toBe(1);
    expect(barOf(found.byId.get("b")!, found.scale)).toBe(0.5);
  });

  it("gives no bars to a gem that changes nothing", () => {
    const found = verdicts(ranking([row("a", 100)], 100), null, true);
    expect(barOf(found.byId.get("a")!, found.scale)).toBe(0);
    expect(found.scale).toBe(0);
    expect(barOf({ kind: "none" }, 5)).toBe(0);
  });
});

describe("the list of gems", () => {
  it("says the engine's reasons in a gem's cell, short", () => {
    expect(shortReason("The main hand weapon is not usable with this skill")).toBe("needs another weapon");
    expect(shortReason("Requires a shield")).toBe("needs a shield");
    expect(shortReason("Cannot apply to any of the active skills")).toBe("supports nothing here");
    expect(shortReason("Requires level 34")).toBe("needs level 34");
    expect(shortReason("Some other reason")).toBe("some other reason");
  });

  it("groups the gems by tier, a plaque each and the names in order", () => {
    const blocks = tierBlocks([gem("b", { tier: 2 }), gem("a", { tier: 2 }), gem("c", { tier: 1 }), gem("d")]);
    expect(blocks.map((block) => [block.plaque, block.gems.map((each) => each.id)])).toEqual([
      ["I", ["c"]],
      ["II", ["a", "b"]],
      ["–", ["d"]],
    ]);
    expect(blocks[2].plaqueTitle).toBe("No tier");
  });

  it("puts the gems in blocks by what they would change, best first", () => {
    const gems = [gem("up2"), gem("up1"), gem("down"), gem("same"), gem("none"), gem("bad")];
    const found = verdicts(ranking([row("up1", 150), row("up2", 200), row("down", 50), row("same", 100), row("none", undefined), row("bad", 0, { usable: false, reason: "requires a shield" })], 100), null, true);
    const blocks = changeBlocks(gems, found, undefined, { stat: "DPS", raises: "better than Fireball in its place" });
    expect(blocks.map((block) => [block.key, block.gems.map((each) => each.id)])).toEqual([
      ["up", ["up2", "up1"]],
      ["same", ["same"]],
      ["down", ["down"]],
      ["none", ["none"]],
      ["unusable", ["bad"]],
    ]);
    expect(blocks[0].heading).toBe("Raises DPS");
    expect(blocks[0].note).toBe("better than Fireball in its place");
    expect(blocks[1].heading).toBe("Same as now · 100.0");
    expect(blocks[4].note).toBe("requires a shield");
  });

  it("finds a gem by any of its words, and by its tag with a colon", () => {
    const fire = gem("fireball", { name: "Fireball", tags: ["fire", "projectile"], tagString: "Fire, Projectile" });
    const text = searchText(fire);
    expect(matcher("fireball project")!(fire, text)).toBe(true);
    expect(matcher(":proj")!(fire, text)).toBe(true);
    expect(matcher(":cold")!(fire, text)).toBe(false);
    expect(matcher("   ")).toBeNull();
  });
});

describe("the words under the figures", () => {
  it("writes a tier as the game's plaque does", () => {
    expect([1, 4, 9, 14, 0, undefined].map(roman)).toEqual(["I", "IV", "IX", "XIV", "–", "–"]);
  });

  it("writes figures as PoB's sidebar does", () => {
    expect(figure(1234.56)).toBe("1,234.6");
    expect(figure(12345.6)).toBe("12,346");
  });

  it("signs a change, in percent or in the stat", () => {
    expect(percent(12.345)).toBe("+12.3%");
    expect(percent(-0.05)).toBe("−0.05%");
    expect(percent(0)).toBe("±0%");
    expect(signed(12.34)).toBe("+12.3");
    expect(signed(-1234.5)).toBe("−1,234.5");
    expect(signed(0)).toBe("±0.0");
  });
});
