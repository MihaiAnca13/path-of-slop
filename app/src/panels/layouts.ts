// The layouts: several named arrangements of the panes, the one in use, and what is kept of each between sessions.

import type { SerializedDockview } from "dockview-react";
import { PANES, START_CLOSED, panelState, popoutUrl, withoutPanes, type PaneId, type PresetId } from "./layout";

export interface LayoutEntry {
  id: string;
  name: string;
  /** What "reset" goes back to: one of the arrangements the app comes with. */
  preset: PresetId;
  /** One of the two that come with the app: deleting it asks first. */
  bundled?: boolean;
  /** The arrangement the user left in it; null while it is still the one it came as. */
  dock: SerializedDockview | null;
}

/** The window's look: the Skills and Gear panes show the game's pictures, or plain lists as PoB's Skills and Items tabs. */
export type PaneView = "pictures" | "list";

/** The panes that have a list view as well as their pictures. */
export const LIST_PANES: readonly PaneId[] = ["skills", "gear"];

interface State {
  active: string;
  layouts: LayoutEntry[];
}

const KEY = "pob.layouts.v1";
/** The look, kept on its own: it is the same in every layout. */
const LOOK_KEY = "pob.look.v1";
/** The one arrangement this replaces, from before there were layouts: it becomes the Workspace layout. */
const LEGACY_KEY = "pob.layout.v1";
/** The sizes of the workspace before that, from before it had a dock. */
const OLD_SIZES_KEY = "pob.workspace";

export const PRESET_NAME: Record<PresetId, string> = { workspace: "Workspace", pob: "PoB classic" };

const fresh = (preset: PresetId, dock: SerializedDockview | null = null, bundled = false): LayoutEntry => ({
  id: `${preset}-${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}`,
  name: PRESET_NAME[preset],
  preset,
  bundled: bundled || undefined,
  dock,
});

const parse = (text: string | null): unknown => {
  try {
    return JSON.parse(text ?? "null");
  } catch {
    return null;
  }
};

const isDock = (value: unknown): value is SerializedDockview => {
  const dock = value as SerializedDockview | null;
  return !!dock?.grid && !!dock.panels;
};

function read(): State {
  localStorage.removeItem(OLD_SIZES_KEY);
  const stored = parse(localStorage.getItem(KEY)) as State | null;
  if (stored && Array.isArray(stored.layouts) && stored.layouts.length > 0 && stored.layouts.every((entry) => entry && typeof entry.id === "string" && typeof entry.name === "string" && (entry.preset === "workspace" || entry.preset === "pob"))) {
    const layouts = stored.layouts.map((entry) => ({ ...entry, dock: isDock(entry.dock) ? entry.dock : null }));
    return { layouts, active: layouts.some((entry) => entry.id === stored.active) ? stored.active : layouts[0].id };
  }
  // First start with layouts: what was saved becomes the Workspace layout
  const old = parse(localStorage.getItem(LEGACY_KEY));
  const workspace = fresh("workspace", isDock(old) ? old : null, true);
  return { layouts: [workspace, fresh("pob", null, true)], active: workspace.id };
}

let state = read();
const listeners = new Set<() => void>();

function persist(): void {
  localStorage.setItem(KEY, JSON.stringify(state));
  // Only once the new key is written is the old one let go
  localStorage.removeItem(LEGACY_KEY);
}
persist();

/** Replaces the state, which tells whoever shows it (the tabs). */
function change(next: State): void {
  state = next;
  persist();
  for (const listener of listeners) listener();
}

export function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

/** The layouts and the one in use. A new object whenever one is added, renamed, removed or switched to. */
export function snapshot(): State {
  return state;
}

export function activeEntry(): LayoutEntry {
  return state.layouts.find((entry) => entry.id === state.active) ?? state.layouts[0];
}

// --- what the dock does for the layouts: Workspace.tsx is its host ---

export interface Driver {
  /** Saves the layout in use, closes its pop-outs, shows another one and opens its pop-outs. */
  switchTo(id: string): void;
  /** The arrangement in front of the user now. */
  current(): SerializedDockview | null;
  /** The layout in use goes back to how it came. */
  reset(): void;
}

let driver: Driver | null = null;

export function setDriver(next: Driver | null): void {
  driver = next;
}

// --- changing the set of layouts ---

/** Makes the layout the one in use. */
export function select(id: string): void {
  if (id === state.active || !state.layouts.some((entry) => entry.id === id)) return;
  if (driver) driver.switchTo(id);
  else change({ ...state, active: id });
}

/** For the dock, once it has saved the layout it leaves. */
export function setActive(id: string): void {
  change({ ...state, active: id });
}

const taken = (name: string) => state.layouts.some((entry) => entry.name.toLowerCase() === name.toLowerCase());

/** "Layout 2", "Layout 3": the first that no layout has. */
function newName(): string {
  for (let n = state.layouts.length + 1; ; n++) if (!taken(`Layout ${n}`)) return `Layout ${n}`;
}

/** A name like `name`, that no other layout has: "PoB classic copy", "PoB classic copy 2". */
function copyName(name: string): string {
  const base = `${name} copy`;
  if (!taken(base)) return base;
  for (let n = 2; ; n++) if (!taken(`${base} ${n}`)) return `${base} ${n}`;
}

/** A new layout copied from the one in use, which is then switched to. */
export function addLayout(): void {
  const from = activeEntry();
  const copy: LayoutEntry = { ...fresh(from.preset), name: newName(), dock: driver?.current() ?? from.dock };
  change({ ...state, layouts: [...state.layouts, copy] });
  select(copy.id);
}

/** A copy of a layout, next to it; it stays where it is. */
export function duplicateLayout(id: string): void {
  const from = state.layouts.find((entry) => entry.id === id);
  if (!from) return;
  const dock = id === state.active ? (driver?.current() ?? from.dock) : from.dock;
  const copy: LayoutEntry = { ...fresh(from.preset), name: copyName(from.name), dock };
  const at = state.layouts.indexOf(from) + 1;
  change({ ...state, layouts: [...state.layouts.slice(0, at), copy, ...state.layouts.slice(at)] });
}

export function renameLayout(id: string, name: string): void {
  const clean = name.trim();
  if (!clean) return;
  change({ ...state, layouts: state.layouts.map((entry) => (entry.id === id ? { ...entry, name: clean } : entry)) });
}

/** Back to how the layout came: the layout in use is arranged again, one that isn't forgets what it had. */
export function resetLayout(id: string): void {
  const active = id === state.active && driver;
  change({ ...state, layouts: state.layouts.map((entry) => (entry.id === id ? { ...entry, dock: active ? entry.dock : null } : entry)) });
  if (active) driver?.reset();
}

/** Whether a layout can go: the last one can't. */
export const canDelete = (): boolean => state.layouts.length > 1;

export function deleteLayout(id: string): void {
  if (!canDelete()) return;
  const at = state.layouts.findIndex((entry) => entry.id === id);
  if (at < 0) return;
  // The one in use gives way to its neighbour first, so that the dock shows another before this one is forgotten
  if (id === state.active) select((state.layouts[at + 1] ?? state.layouts[at - 1]).id);
  change({ ...state, layouts: state.layouts.filter((entry) => entry.id !== id) });
}

// --- the look of the window ---

let look: PaneView = localStorage.getItem(LOOK_KEY) === "list" ? "list" : "pictures";

/** How the panes that have a list view show: one choice for the whole window, pictures unless it was changed. */
export function paneView(pane: PaneId): PaneView {
  return LIST_PANES.includes(pane) ? look : "pictures";
}

export const currentLook = (): PaneView => look;

/** Shows every pane that has a list view one way, and keeps that. */
export function setLook(next: PaneView): void {
  if (next === look) return;
  look = next;
  localStorage.setItem(LOOK_KEY, next);
  change({ ...state });
}

// --- the arrangement of the layout in use, for the dock ---

/** What the dock shows for the layout in use: what the user left in it, or null when it is as it came (or can't be shown). */
export function loadLayout(): SerializedDockview | null {
  const stored = activeEntry().dock;
  if (!stored) return null;
  try {
    // A pane this version doesn't have would be an empty box
    if (Object.keys(stored.panels).some((id) => !PANES.includes(id as PaneId))) return null;
    // Without the panes the app starts without, also in what is kept: they were open when it was saved
    const saved: SerializedDockview = structuredClone(withoutPanes(stored, START_CLOSED));
    for (const pane of Object.keys(saved.panels)) saved.panels[pane] = { ...saved.panels[pane], ...panelState(pane as PaneId) };
    // Every window gets a name of its own, also when two copies of the page ask for the same one (as React does in development)
    for (const popout of saved.popoutGroups ?? []) popout.url = popoutUrl();
    return saved;
  } catch {
    return null;
  }
}

/** Keeps the arrangement in front of the user in the layout in use. No one is told: only the dock changes. */
export function saveLayout(dock: SerializedDockview): void {
  activeEntry().dock = dock;
  persist();
}

export function forgetLayout(): void {
  activeEntry().dock = null;
  persist();
}
