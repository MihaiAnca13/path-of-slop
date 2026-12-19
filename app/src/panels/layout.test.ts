import { beforeAll, describe, expect, it } from "vitest";
import type { SerializedDockview } from "dockview-react";
import { MIN_WIDTH, defaultLayout, layoutName, neighbour, panelState, popoutId, popoutUrl, withoutPanes, type PaneId } from "./layout";

type GridNode = SerializedDockview["grid"]["root"];

const columns = (layout: SerializedDockview) => layout.grid.root.data as GridNode[];
const views = (node: GridNode): PaneId[] =>
  node.type === "leaf" ? ((node.data as { views: PaneId[] }).views ?? []) : ((node.data as GridNode[]) ?? []).flatMap(views);
const allViews = (layout: SerializedDockview) => columns(layout).flatMap(views);
const widthOf = (layout: SerializedDockview) => columns(layout).reduce((sum, column) => sum + (column.size ?? 0), 0);

beforeAll(() => {
  // popoutId reads the window's address, which node doesn't have
  Object.defineProperty(globalThis, "location", { value: { href: "http://localhost:1420/", origin: "http://localhost:1420" }, configurable: true });
});

describe("the arrangement a workspace starts with", () => {
  it("is the widest one that fits", () => {
    expect([0, 1100, 1767].map(layoutName)).toEqual(["small", "small", "small"]);
    expect(layoutName(1768)).toBe("desk");
    expect(layoutName(2268)).toBe("large");
    expect(layoutName(2968)).toBe("wide");
    expect(layoutName(4168)).toBe("ultra");
    expect(layoutName(5120)).toBe("ultra");
  });

  it("gives every column its width and the tree what is left", () => {
    for (const width of [1100, 1600, 2560, 5120]) {
      const layout = defaultLayout(width, 1080);
      expect(widthOf(layout)).toBe(width);
      for (const column of columns(layout)) if (views(column).includes("tree")) expect(column.size).toBeGreaterThanOrEqual(320);
    }
  });

  it("starts without node power, in every arrangement", () => {
    for (const width of [1100, 1600, 2560, 5120]) {
      const layout = defaultLayout(width, 1080);
      expect(layout.panels.power).toBeUndefined();
      expect(allViews(layout)).not.toContain("power");
    }
    // And the pane that is closed is not a box of its own anywhere
    expect(allViews(defaultLayout(5120, 1080))).toEqual(["stats", "gear", "stash", "skills", "tree", "calcs", "config"]);
  });

  it("puts a lower box under the tree where it shares the column", () => {
    const layout = defaultLayout(2560, 1080);
    const tree = columns(layout).find((column) => column.type === "branch" && views(column).includes("tree"));
    expect(views(tree!)).toEqual(["tree", "skills"]);
    const boxes = tree!.data as GridNode[];
    expect(boxes.reduce((sum, box) => sum + (box.size ?? 0), 0)).toBe(1080);
  });

  it("rebuilds PoB's own window: Stats down the left, one box of tabs in PoB's order", () => {
    const layout = defaultLayout(1600, 960, "pob");
    expect(columns(layout).map(views)).toEqual([["stats"], ["tree", "skills", "gear", "stash", "calcs", "config"]]);
    expect(layout.panels.tree.contentComponent).toBe(panelState("tree").contentComponent);
  });

  it("never starts a pane narrower than the dock allows", () => {
    for (const width of [1100, 1600, 2560, 5120]) {
      for (const column of columns(defaultLayout(width, 1080))) {
        if (views(column).includes("tree")) continue;
        expect(column.size).toBeGreaterThanOrEqual(MIN_WIDTH);
      }
    }
  });
});

describe("putting a closed pane back", () => {
  it("goes next to the nearest open pane", () => {
    expect(neighbour("power", new Set(["tree", "calcs"]))).toEqual({ pane: "tree", side: "right" });
    expect(neighbour("power", new Set(["calcs"]))).toEqual({ pane: "calcs", side: "left" });
    expect(neighbour("power", new Set<PaneId>())).toBeNull();
  });
});

describe("taking panes out of a saved arrangement", () => {
  // 1900 px is the "desk" arrangement: Stats | Gear and Skills sharing a box | Tree | Calcs and Config
  it("leaves the boxes that still hold something, and takes a box left empty with it", () => {
    const layout = defaultLayout(1900, 960);
    const without = withoutPanes(layout, ["gear"]);
    expect(without.panels.gear).toBeUndefined();
    expect(allViews(without)).toEqual(["stats", "skills", "stash", "tree", "calcs", "config"]);

    const narrower = withoutPanes(without, ["stats"]);
    expect(allViews(narrower)).toEqual(["skills", "stash", "tree", "calcs", "config"]);
    expect(narrower.panels.stats).toBeUndefined();
  });

  it("hands the room of the box that goes to the tree", () => {
    const layout = defaultLayout(1900, 960);
    const tree = (saved: SerializedDockview) => columns(saved).find((column) => views(column).includes("tree"))!.size!;
    const stats = columns(layout).find((column) => views(column).includes("stats"))!.size!;
    expect(tree(withoutPanes(layout, ["stats"]))).toBe(tree(layout) + stats);
  });

  it("is the same object when the pane isn't in it", () => {
    const layout = defaultLayout(1600, 960);
    expect(withoutPanes(layout, ["power"])).toBe(layout);
  });
});

describe("pop-out names", () => {
  it("are all different, and read back only from this app's own address", () => {
    const first = popoutUrl();
    const second = popoutUrl();
    expect(second).not.toBe(first);
    expect(popoutId(first)).toBeTruthy();
    expect(popoutId(second)).not.toBe(popoutId(first));
    expect(popoutId("http://elsewhere/popout.html?id=x")).toBeNull();
    expect(popoutId("/index.html?id=x")).toBeNull();
  });
});
