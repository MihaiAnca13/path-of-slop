import { describe, expect, it } from "vitest";
import type { Power, PowerRow, TreeArt, TreeNode, TreeState } from "../api";
import { buildModel, buildView, pathTo, rank, searchNodes } from "./model";

const node = (id: number, extra: Partial<TreeNode> = {}): TreeNode => ({ id, x: 0, y: 0, type: "Normal", name: `node ${id}`, stats: [], ...extra });

const art: TreeArt = { files: [], images: {}, groups: [], decor: [], connectors: [] };

const state = (extra: Partial<TreeState> = {}): TreeState => ({
  activeSpec: 1,
  specs: [{ index: 1, title: "Default" }],
  alloc: [],
  reach: [],
  locked: [],
  depends: [],
  jewels: [],
  backdrop: [],
  hiddenAscendancies: [],
  ownAscendancies: [],
  points: { used: 0, max: 0, ascendancyUsed: 0, ascendancyMax: 0 },
  className: "Witch",
  attribute: "Int",
  canUndo: false,
  canRedo: false,
  ...extra,
});

const power = (nodes: PowerRow[], stat: string | null = null): Power => ({
  ticket: 1,
  stat,
  maxDepth: null,
  nodes,
  powerMax: { singleStat: 0, offence: 0, offencePerPoint: 0, defence: 0, defencePerPoint: 0 },
  ms: 0,
  engines: 8,
});

const tree = (nodes: TreeNode[], extra: Partial<TreeState> = {}) => {
  const model = buildModel({ version: "0_3", nodes, links: [], art, state: state(extra) });
  return { model, view: buildView(model, state(extra)) };
};

describe("the tree as the window uses it", () => {
  it("finds a node by its id", () => {
    const model = buildModel({ version: "0_3", nodes: [node(1), node(7)], links: [], art, state: state() });
    expect(model.byId.get(7)?.id).toBe(7);
    expect(model.byId.get(3)).toBeUndefined();
  });

  it("draws what isn't locked or in an ascendancy the build hasn't taken", () => {
    const { view } = tree([node(1), node(2, { ascendancy: "Slayer" }), node(3, { ascendancy: "Lich" })], {
      locked: [1],
      hiddenAscendancies: ["Slayer"],
    });
    expect([...view.visible]).toEqual([3]);
    expect(view.locked.has(1)).toBe(true);
  });

  it("counts the build's own ascendancies, and the one whose nodes it uses", () => {
    const { view } = tree([], { ascendancy: "Abyssal Lich", secondaryAscendancy: "Lich", ownAscendancies: ["Lich"] });
    expect([...view.ownAscendancies].sort()).toEqual(["Abyssal Lich", "Lich"]);
  });

  it("gives the nodes that go with an allocated one", () => {
    const { view } = tree([], { depends: [[5, 6, 7]] });
    expect(view.depends.get(5)).toEqual([6, 7]);
  });
});

describe("the path a click would take", () => {
  it("starts at the node and follows the way back to the tree", () => {
    const { view } = tree([], { reach: [[4, 3, 2], [2, 1, 1], [1, 0]] });
    expect(pathTo(view, 4)).toEqual([4, 2, 1]);
  });

  it("is empty for a node that can't be reached", () => {
    const { view } = tree([]);
    expect(pathTo(view, 9)).toEqual([]);
  });
});

describe("ranking nodes by what they would add", () => {
  const nodes = [node(1), node(2), node(3), node(4)];
  const reach: TreeState["reach"] = [[1, 1], [2, 2], [3, 1], [4, 1]];

  it("keeps only nodes that are drawn, unallocated, reachable and worth something", () => {
    const { model, view } = tree(nodes, { reach, alloc: [1], locked: [3] });
    const rows = rank(model, view, power([{ id: 1, offence: 0.5 }, { id: 2, offence: 0.2 }, { id: 3, offence: 0.9 }, { id: 4, offence: 0 }]), "perPoint", "offence").rows;
    expect(rows.map((row) => row.node.id)).toEqual([2]);
  });

  it("divides the gain by the points the node costs", () => {
    const { model, view } = tree(nodes, { reach });
    const ranked = rank(model, view, power([{ id: 1, offence: 0.4 }, { id: 2, offence: 0.4, distance: 2 }]), "perPoint", "offence");
    expect(ranked.rows.map((row) => [row.node.id, row.score, row.points])).toEqual([
      [1, 0.4, 1],
      [2, 0.2, 2],
    ]);
    // The heat map is the share of the best node, best first
    expect(ranked.best).toBe(0.4);
    expect([...ranked.fill]).toEqual([
      [1, 1],
      [2, 0.5],
    ]);
  });

  it("ranks the node alone, or the whole path, when that is what is asked for", () => {
    const { model, view } = tree(nodes, { reach });
    const rows = [{ id: 1, singleStat: 1, pathPower: 9, distance: 3 }];
    expect(rank(model, view, power(rows, "CombinedDPS"), "node", "offence").rows[0].score).toBe(1);
    expect(rank(model, view, power(rows, "CombinedDPS"), "path", "offence").rows[0].score).toBe(9);
  });

  it("has no whole-path view when it ranks offence against defence, so it counts the points", () => {
    const { model, view } = tree(nodes, { reach });
    const ranked = rank(model, view, power([{ id: 1, offence: 0.6, defence: 30, distance: 2 }]), "path", "offence");
    expect(ranked.metric).toBe("perPoint");
    expect(ranked.fillHue).toBe("warm");
    expect(ranked.rows[0].score).toBe(0.3);
    // The other side is drawn as a ring, on its own scale
    expect(ranked.ring?.get(1)).toBe(1);
    expect(ranked.ringHue).toBe("cool");
  });

  it("puts the cheaper node first when two are worth the same, and the lower id after that", () => {
    const { model, view } = tree(nodes, { reach });
    const ranked = rank(model, view, power([{ id: 3, offence: 0.5 }, { id: 2, offence: 0.5 }, { id: 1, offence: 0.5 }]), "node", "offence");
    expect(ranked.rows.map((row) => row.node.id)).toEqual([1, 3, 2]);
  });
});

describe("searching the tree", () => {
  const nodes = [
    node(1, { name: "Cold to Fire", stats: ["50% of Cold Damage gained as Fire"] }),
    node(2, { name: "Fire Resistance", stats: ["+10% to Fire Resistance"] }),
    node(3, { type: "ClassStart", name: "Witch", stats: [] }),
  ];

  it("wants every word, in the name or in the text", () => {
    const { model, view } = tree(nodes);
    expect([...searchNodes(model, view, "cold fire")]).toEqual([1]);
    expect([...searchNodes(model, view, "fire")].sort()).toEqual([1, 2]);
    expect([...searchNodes(model, view, "FIRE resistance")]).toEqual([2]);
  });

  it("finds nothing for no words, and never a class start", () => {
    const { model, view } = tree(nodes);
    expect(searchNodes(model, view, "  ").size).toBe(0);
    expect(searchNodes(model, view, "witch").size).toBe(0);
  });
});
