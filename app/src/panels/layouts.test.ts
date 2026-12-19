import { beforeEach, describe, expect, it, vi } from "vitest";
import { defaultLayout, panelState, type PaneId } from "./layout";

/** What the window keeps between sessions. Each test starts with its own. */
type Store = Map<string, string>;

function install(store: Store): void {
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: {
      getItem: (key: string) => store.get(key) ?? null,
      setItem: (key: string, value: string) => void store.set(key, value),
      removeItem: (key: string) => void store.delete(key),
      clear: () => store.clear(),
      key: (index: number) => [...store.keys()][index] ?? null,
      get length() {
        return store.size;
      },
    },
  });
}

const LAYOUTS = "pob.layouts.v1";
const LEGACY = "pob.layout.v1";

/** The module as it starts, with the window's storage holding `store`. */
async function load(store: Store = new Map()) {
  install(store);
  vi.resetModules();
  return import("./layouts");
}

beforeEach(() => install(new Map()));

describe("the layouts a session starts with", () => {
  it("are the two that come with the app, Workspace in use", async () => {
    const store: Store = new Map();
    const layouts = await load(store);
    expect(layouts.snapshot().layouts.map((entry) => entry.name)).toEqual(["Workspace", "PoB classic"]);
    expect(layouts.snapshot().layouts.every((entry) => entry.bundled)).toBe(true);
    expect(layouts.activeEntry().preset).toBe("workspace");
    expect(JSON.parse(store.get(LAYOUTS)!).layouts).toHaveLength(2);
  });

  it("turns the one arrangement saved before layouts into Workspace", async () => {
    const store: Store = new Map();
    const dock = defaultLayout(1600, 960);
    store.set(LEGACY, JSON.stringify(dock));
    const layouts = await load(store);
    expect(layouts.activeEntry().dock).toEqual(dock);
    expect(store.has(LEGACY)).toBe(false);
  });

  it("ignores what it can't read, rather than start with nothing", async () => {
    for (const written of ["{not json", "null", JSON.stringify({ active: "x", layouts: [{ id: "a", name: "A", preset: "past" }] })]) {
      const store: Store = new Map([[LAYOUTS, written]]);
      const layouts = await load(store);
      expect(layouts.snapshot().layouts.map((entry) => entry.name)).toEqual(["Workspace", "PoB classic"]);
    }
  });

  it("starts on the first layout when the one saved is gone", async () => {
    const layouts = await load();
    const state = { active: "gone", layouts: layouts.snapshot().layouts };
    const store: Store = new Map([[LAYOUTS, JSON.stringify(state)]]);
    const again = await load(store);
    expect(again.activeEntry().id).toBe(state.layouts[0].id);
  });
});

describe("adding, copying, renaming and deleting", () => {
  it("adds a copy of the layout in use, and switches to it", async () => {
    const layouts = await load();
    layouts.addLayout();
    expect(layouts.snapshot().layouts.map((entry) => entry.name)).toEqual(["Workspace", "PoB classic", "Layout 3"]);
    expect(layouts.activeEntry().name).toBe("Layout 3");
  });

  it("puts a copy next to the layout it copies, by a name of its own", async () => {
    const layouts = await load();
    const pob = layouts.snapshot().layouts[1];
    layouts.duplicateLayout(pob.id);
    expect(layouts.snapshot().layouts.map((entry) => entry.name)).toEqual(["Workspace", "PoB classic", "PoB classic copy"]);
    layouts.duplicateLayout(pob.id);
    expect(layouts.snapshot().layouts.map((entry) => entry.name)).toEqual(["Workspace", "PoB classic", "PoB classic copy 2", "PoB classic copy"]);
  });

  it("takes a new name without the spaces round it, and no name at all", async () => {
    const layouts = await load();
    const workspace = layouts.snapshot().layouts[0].id;
    layouts.renameLayout(workspace, "  Raiding  ");
    expect(layouts.activeEntry().name).toBe("Raiding");
    layouts.renameLayout(workspace, "   ");
    expect(layouts.activeEntry().name).toBe("Raiding");
  });

  it("gives way to the next layout when the one in use goes, and keeps the last one", async () => {
    const layouts = await load();
    layouts.addLayout();
    const [workspace, pob] = layouts.snapshot().layouts;
    layouts.deleteLayout(workspace.id);
    expect(layouts.activeEntry().name).toBe("Layout 3");
    expect(layouts.canDelete()).toBe(true);
    layouts.deleteLayout(layouts.activeEntry().id);
    expect(layouts.activeEntry().id).toBe(pob.id);
    expect(layouts.canDelete()).toBe(false);
    layouts.deleteLayout(pob.id);
    expect(layouts.snapshot().layouts).toHaveLength(1);
  });

  it("tells whoever shows the tabs", async () => {
    const layouts = await load();
    let heard = 0;
    const stop = layouts.subscribe(() => (heard += 1));
    layouts.addLayout();
    layouts.renameLayout(layouts.activeEntry().id, "Mine");
    const told = heard;
    stop();
    expect(told).toBeGreaterThan(0);
    layouts.addLayout();
    expect(heard).toBe(told);
  });
});

describe("the arrangement the dock is given", () => {
  const withPower = (dock: ReturnType<typeof defaultLayout>) => {
    const columns = dock.grid.root.data as { data: { views: PaneId[] } }[];
    columns[0].data.views.push("power");
    dock.panels.power = panelState("power");
    return dock;
  };

  it("is nothing while the layout is still the one it came as", async () => {
    const layouts = await load();
    expect(layouts.loadLayout()).toBeNull();
  });

  it("comes back as it was saved, without the panes that start closed", async () => {
    const layouts = await load();
    layouts.saveLayout(withPower(defaultLayout(5120, 1440)));
    const loaded = layouts.loadLayout()!;
    expect(loaded.panels.power).toBeUndefined();
    expect(JSON.stringify(loaded.grid)).not.toContain('"power"');
    expect(loaded.panels.stats.title).toBe("Stats");
  });

  it("is refused when it holds a pane this version doesn't have", async () => {
    const layouts = await load();
    const dock = defaultLayout(1600, 960);
    dock.panels["old-pane" as PaneId] = { ...panelState("stats"), id: "old-pane" };
    layouts.saveLayout(dock);
    expect(layouts.loadLayout()).toBeNull();
  });

  it("is forgotten on reset, so the layout comes back as it came", async () => {
    const layouts = await load();
    layouts.saveLayout(defaultLayout(2520, 1440));
    layouts.resetLayout(layouts.activeEntry().id);
    expect(layouts.loadLayout()).toBeNull();
  });
});
