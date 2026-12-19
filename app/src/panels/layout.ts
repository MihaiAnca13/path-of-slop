// The panes of the workspace, how they are arranged to start with, and the arrangement the user has saved.

import { Orientation, type SerializedDockview, type SerializedFloatingGroup, type SerializedGridObject } from "dockview-react";

export type PaneId = "stats" | "gear" | "tree" | "skills" | "power" | "calcs" | "config" | "stash";

export const PANES: PaneId[] = ["stats", "gear", "tree", "skills", "power", "calcs", "config", "stash"];

/**
 * Panes the app starts without, saved arrangements included. The best next nodes are node power, which is off at
 * every start, as PoB's "Show Node Power" is; opening the pane turns it on. The pane keeps its place in LAYOUTS,
 * which is where it goes back in.
 */
export const START_CLOSED: PaneId[] = ["power"];

export const PANE_TITLE: Record<PaneId, string> = {
  stats: "Stats",
  gear: "Gear",
  tree: "Tree",
  skills: "Skills",
  power: "Best next nodes",
  calcs: "Calcs",
  config: "Config",
  stash: "Stash",
};

/** The name panes are registered under with the dock (see Workspace.tsx). */
export const PANE_COMPONENT = "pane";

interface Column {
  /** Pixels to start with; null for the column that takes what is left. */
  width: number | null;
  /** The panes of the column's upper (or only) box. More than one share it as tabs. */
  top: PaneId[];
  bottom?: PaneId[];
  /** Height of the lower box to start with. */
  bottomHeight?: number;
}

interface Layout {
  name: string;
  /** Used when the workspace is at least this wide. */
  from: number;
  columns: Column[];
}

const STATS: Column = { width: 268, top: ["stats"] };

/** The arrangements the app comes with: the table by width below, and PoB's own window. */
export type PresetId = "workspace" | "pob";

/**
 * PoB's own window, rebuilt from our panes: Stats down the left and one big box for the rest, a tab each in PoB's
 * order (its Items is our Gear and the Stash beside it). Best next nodes is a tab at the end that starts closed, as
 * everywhere (START_CLOSED).
 */
const POB_CLASSIC: Column[] = [STATS, { width: null, top: ["tree", "skills", "gear", "stash", "calcs", "config", "power"] }];

/**
 * Widest first. On a wide screen every part of the build has its own box; with less room, parts share a box
 * as tabs. The tree always has a box of its own.
 */
const LAYOUTS: Layout[] = [
  {
    name: "ultra",
    from: 4168,
    columns: [
      STATS,
      { width: 430, top: ["gear"] },
      { width: 470, top: ["stash"] },
      { width: 380, top: ["skills"] },
      { width: null, top: ["tree"] },
      { width: 360, top: ["power"] },
      { width: 560, top: ["calcs"] },
      { width: 460, top: ["config"] },
    ],
  },
  {
    name: "wide",
    from: 2968,
    columns: [
      STATS,
      { width: 400, top: ["gear"], bottom: ["stash"], bottomHeight: 420 },
      { width: null, top: ["tree"], bottom: ["skills"], bottomHeight: 270 },
      { width: 348, top: ["power"] },
      { width: 430, top: ["calcs"] },
      { width: 430, top: ["config"] },
    ],
  },
  {
    name: "large",
    from: 2268,
    columns: [
      STATS,
      { width: 390, top: ["gear"], bottom: ["stash"], bottomHeight: 400 },
      { width: null, top: ["tree"], bottom: ["skills"], bottomHeight: 250 },
      { width: 348, top: ["power"] },
      { width: 420, top: ["calcs"], bottom: ["config"], bottomHeight: 520 },
    ],
  },
  {
    name: "desk",
    from: 1768,
    columns: [
      STATS,
      { width: 360, top: ["gear", "skills"], bottom: ["stash"], bottomHeight: 360 },
      { width: null, top: ["tree"] },
      { width: 380, top: ["power", "calcs", "config"] },
    ],
  },
  {
    name: "small",
    from: 0,
    columns: [
      STATS,
      { width: null, top: ["tree"] },
      { width: 380, top: ["power", "gear", "skills", "calcs", "config"], bottom: ["stash"], bottomHeight: 420 },
    ],
  },
];

export const MIN_WIDTH = 220;
export const MIN_TREE = 320;
export const MIN_HEIGHT = 110;

/** Which of the arrangements a workspace of this width starts with. */
export function layoutName(width: number): string {
  return (LAYOUTS.find((layout) => width >= layout.from) ?? LAYOUTS[LAYOUTS.length - 1]).name;
}

/** The width a pane's column starts with on the widest screen: what it gets when it is added back. */
export function defaultWidth(pane: PaneId): number {
  return LAYOUTS[0].columns.find((column) => column.top.includes(pane))?.width ?? 520;
}

export function panelState(pane: PaneId): SerializedDockview["panels"][string] {
  return {
    id: pane,
    contentComponent: PANE_COMPONENT,
    title: PANE_TITLE[pane],
    // The tree's canvases stay in the page while another tab is in front of them
    renderer: pane === "tree" ? "always" : undefined,
    minimumWidth: pane === "tree" ? MIN_TREE : MIN_WIDTH,
    minimumHeight: MIN_HEIGHT,
  };
}

/** The arrangement a workspace of this size starts with, in the form the dock loads. */
export function defaultLayout(width: number, height: number, preset: PresetId = "workspace"): SerializedDockview {
  const layout = preset === "pob" ? { columns: POB_CLASSIC } : (LAYOUTS.find((entry) => width >= entry.from) ?? LAYOUTS[LAYOUTS.length - 1]);
  // A column left without panes goes, and the tree has its room
  const starts = (pane: PaneId) => !START_CLOSED.includes(pane);
  const shown = layout.columns.flatMap((column): Column[] => {
    const top = column.top.filter(starts);
    const bottom = column.bottom?.filter(starts) ?? [];
    if (top.length === 0) return bottom.length > 0 ? [{ width: column.width, top: bottom }] : [];
    return [{ ...column, top, bottom: bottom.length > 0 ? bottom : undefined }];
  });
  const fixed = shown.filter((column) => column.width !== null);
  // What the fixed columns may take together, leaving the tree its minimum
  const room = Math.max(width - MIN_TREE, fixed.length * MIN_WIDTH);
  const wanted = fixed.reduce((sum, column) => sum + column.width!, 0);
  const squeeze = Math.min(1, room / wanted);
  const widths = shown.map((column) => (column.width === null ? null : Math.max(MIN_WIDTH, Math.floor(column.width * squeeze))));
  const taken = widths.reduce<number>((sum, value) => sum + (value ?? 0), 0);

  let group = 0;
  const box = (panes: PaneId[], size: number) => ({ type: "leaf" as const, size, data: { id: `box-${++group}`, views: panes, activeView: panes[0] } });
  const columns = shown.map((column, index) => {
    const columnWidth = widths[index] ?? Math.max(MIN_TREE, width - taken);
    if (!column.bottom) return box(column.top, columnWidth);
    const lower = Math.min(Math.max(column.bottomHeight ?? 240, MIN_HEIGHT), Math.max(MIN_HEIGHT, height - 160));
    return { type: "branch" as const, size: columnWidth, data: [box(column.top, height - lower), box(column.bottom, lower)] };
  });

  return {
    grid: { root: { type: "branch", data: columns, size: height }, width, height, orientation: Orientation.HORIZONTAL },
    panels: Object.fromEntries(PANES.filter(starts).map((pane) => [pane, panelState(pane)])),
  };
}

/** Where a pane that was closed goes back in: next to the open pane that is nearest to it in the widest arrangement. */
export function neighbour(pane: PaneId, open: ReadonlySet<PaneId>): { pane: PaneId; side: "left" | "right" } | null {
  const order = LAYOUTS[0].columns.map((column) => column.top[0]);
  const at = order.indexOf(pane);
  for (let distance = 1; distance < order.length; distance++) {
    const before = order[at - distance];
    if (before && open.has(before)) return { pane: before, side: "right" };
    const after = order[at + distance];
    if (after && open.has(after)) return { pane: after, side: "left" };
  }
  return null;
}

// --- pop-out windows and the panes of a saved arrangement ---

let popouts = 0;

const POPOUT_PAGE = "/popout.html";

/** A name for a new pop-out window, which the app (popout.rs) turns into the window's label. */
export function popoutUrl(): string {
  popouts += 1;
  return `${POPOUT_PAGE}?id=${Date.now().toString(36)}${popouts.toString(36)}`;
}

/** The name in an address made by `popoutUrl`; null for any other address. */
export function popoutId(url: string): string | null {
  const address = new URL(url, location.href);
  return address.origin === location.origin && address.pathname === POPOUT_PAGE ? address.searchParams.get("id") : null;
}

type Box = NonNullable<SerializedFloatingGroup["data"]>;
type GridNode = SerializedGridObject<Box>;
type Grid = SerializedDockview["grid"];

const holdsTree = (node: GridNode): boolean => (node.type === "leaf" ? (node.data as Box).views.includes("tree") : (node.data as GridNode[]).some(holdsTree));

/**
 * The children of a branch of a saved grid without the panes `gone`. A box left empty goes, and so does an empty
 * box in `dropped`: the hidden place in the grid of a pop-out that goes. The room a box leaves goes to the one
 * beside it that holds the tree, or else to the one before it.
 */
function pruneBranch(node: GridNode, gone: Set<string>, dropped: Set<string>): GridNode[] {
  const out: GridNode[] = [];
  const freed: { size: number; at: number }[] = [];
  for (const child of node.data as GridNode[]) {
    const left = prune(child, gone, dropped);
    // A hidden box (the place of a pop-out) takes no room
    if (left.length === 0 && child.visible !== false && child.size) freed.push({ size: child.size, at: out.length });
    out.push(...left);
  }
  for (const { size, at } of freed) {
    const shown = out.flatMap((child, index) => (child.visible === false ? [] : [index]));
    const to = shown.find((index) => holdsTree(out[index])) ?? shown.filter((index) => index < at).pop() ?? shown[0];
    if (to !== undefined) out[to] = { ...out[to], size: (out[to].size ?? 0) + size };
  }
  return out;
}

/** What takes a node's place in its branch: nothing when it is left empty; a branch left with one child gives way to it. */
function prune(node: GridNode, gone: Set<string>, dropped: Set<string>): GridNode[] {
  if (node.type === "leaf") {
    const box = node.data as Box;
    const views = box.views.filter((pane) => !gone.has(pane));
    if (views.length === 0 && (views.length < box.views.length || dropped.has(box.id))) return [];
    if (views.length === box.views.length) return [node];
    return [{ ...node, data: { ...box, views, activeView: box.activeView && views.includes(box.activeView) ? box.activeView : views[0] } }];
  }
  const children = pruneBranch(node, gone, dropped);
  if (children.length !== 1) return children.length === 0 ? [] : [{ ...node, data: children }];
  // A branch's only branch runs the way its parent does: its children join the parent
  const [only] = children;
  return only.type === "leaf" ? [{ ...only, size: node.size }] : (only.data as GridNode[]);
}

/** A whole grid without the panes. Its top branch stays, also when empty, unless one branch is all that is left of it: that becomes the top. */
function pruneGrid<T extends Grid>(grid: T, gone: Set<string>, dropped: Set<string>): T {
  const children = pruneBranch(grid.root, gone, dropped);
  if (children.length === 1 && children[0].type === "branch") {
    const orientation = grid.orientation === Orientation.HORIZONTAL ? Orientation.VERTICAL : Orientation.HORIZONTAL;
    return { ...grid, orientation, root: { type: "branch", data: children[0].data, size: orientation === Orientation.VERTICAL ? grid.width : grid.height } };
  }
  return { ...grid, root: { ...grid.root, data: children } };
}

/** A saved arrangement without these panes: in the grid, floating or in pop-outs. The same object when it has none of them. */
export function withoutPanes(layout: SerializedDockview, panes: PaneId[]): SerializedDockview {
  const gone = new Set<string>(panes);
  if (!Object.keys(layout.panels).some((id) => gone.has(id))) return layout;
  const dropped = new Set<string>();
  // A floating box or a pop-out holds one box, or a grid of them
  const outside = <T extends { data?: Box; grid?: Grid }>(entry: T): T | null => {
    if (entry.grid) {
      const grid = pruneGrid(entry.grid, gone, dropped);
      return (grid.root.data as GridNode[]).length > 0 ? { ...entry, grid } : null;
    }
    const [left] = entry.data ? prune({ type: "leaf", data: entry.data, size: 0 }, gone, dropped) : [];
    return left ? { ...entry, data: left.data as Box } : null;
  };
  const popoutGroups = layout.popoutGroups?.flatMap((entry) => {
    const left = outside(entry);
    if (!left && entry.gridReferenceGroup) dropped.add(entry.gridReferenceGroup);
    return left ? [left] : [];
  });
  const floatingGroups = layout.floatingGroups?.flatMap((entry) => outside(entry) ?? []);
  return {
    ...layout,
    grid: pruneGrid(layout.grid, gone, dropped),
    panels: Object.fromEntries(Object.entries(layout.panels).filter(([id]) => !gone.has(id))),
    floatingGroups,
    popoutGroups,
  };
}
