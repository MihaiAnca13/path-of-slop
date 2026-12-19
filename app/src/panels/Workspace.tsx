import {
  DockviewReact,
  type DockviewApi,
  type DockviewGroupPanel,
  type DockviewReadyEvent,
  type DockviewTheme,
  type IDockviewHeaderActionsProps,
  type IDockviewPanelHeaderProps,
  type IDockviewPanelProps,
  type SerializedDockview,
} from "dockview-react";
import "dockview-react/dist/styles/dockview.css";
import { createContext, forwardRef, useCallback, useContext, useEffect, useImperativeHandle, useMemo, useRef, useState, type MouseEvent, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { api as backend } from "../api";
import "./dock.css";
import { MIN_HEIGHT, MIN_TREE, MIN_WIDTH, PANES, PANE_COMPONENT, PANE_TITLE, defaultLayout, defaultWidth, layoutName, neighbour, popoutId, popoutUrl, type PaneId } from "./layout";
import { activeEntry, forgetLayout, loadLayout, saveLayout, setActive, setDriver } from "./layouts";

export interface Pane {
  /** Shown at the right end of the header of the box the pane is in front of. */
  aside?: ReactNode;
  body: ReactNode;
  /** What the pane adds at the top of its box's menu while it is in front, such as another view of it. */
  menu?: MenuItem[];
}

export interface WorkspaceHandle {
  /** Closes the pane, or puts it back where it was to start with. */
  toggle(pane: PaneId): void;
  /** Closes the pane if it is open, wherever it is. */
  close(pane: PaneId): void;
  /** Back to the arrangement the app comes with. */
  reset(): void;
}

interface Props {
  panes: Record<PaneId, Pane>;
  /** A closed pane is being put back (from Layout or a box's "+"), in the same step as it appears. */
  onAdd(pane: PaneId): void;
  /** Which panes are in the workspace, in front or behind a tab. */
  onOpen(open: ReadonlySet<PaneId>): void;
  /** The windows the workspace has panes in: the main one, then the pop-outs. */
  onWindows(windows: Window[]): void;
  /** A pane went to another box or another window. */
  onMoved(): void;
}

interface Shared {
  panes: Record<PaneId, Pane>;
  open: ReadonlySet<PaneId>;
  /** Changes whenever a box is maximised or restored. */
  maximised: number;
  /** Puts a closed pane back: as a tab of this box, or else where it was to start with. */
  add(pane: PaneId, group?: DockviewGroupPanel): void;
  popOut(group: DockviewGroupPanel): void;
  float(group: DockviewGroupPanel): void;
  /** From floating or a pop-out back into the main window's grid, at the right. */
  dock(group: DockviewGroupPanel): void;
  /** One pane, or with no pane every pane of the box. */
  close(group: DockviewGroupPanel, pane?: PaneId): void;
}

const SharedContext = createContext<Shared | null>(null);

/** The look comes from dock.css alone; this only names the class it hangs on. */
const THEME: DockviewTheme = { name: "pob", className: "dockview-theme-pob", colorScheme: "dark", gap: 0, dndOverlayMounting: "relative", dndPanelOverlay: "content" };

/** The header's icons, drawn on a 12-pixel grid in the colour of the text around them. */
const ICONS = {
  close: "M3 3l6 6M9 3l-6 6",
  add: "M6 2.5v7M2.5 6h7",
  more: "M2.5 6h.01M6 6h.01M9.5 6h.01",
  maximise: "M2.5 2.5h7v7h-7z",
  restore: "M4.5 2.5h5v5M2.5 4.5h5v5h-5z",
};

function Icon({ name }: { name: keyof typeof ICONS }) {
  return (
    <svg className="dock-svg" viewBox="0 0 12 12" width="12" height="12" aria-hidden="true">
      <path d={ICONS[name]} fill="none" stroke="currentColor" strokeWidth={name === "more" ? 2 : 1.2} strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  );
}

function PaneBody({ api }: IDockviewPanelProps) {
  const shared = useContext(SharedContext);
  return <div className="pane-body">{shared?.panes[api.id as PaneId]?.body}</div>;
}

function PaneTab({ api }: IDockviewPanelHeaderProps) {
  const shared = useContext(SharedContext);
  const close = () => (shared ? shared.close(api.group, api.id as PaneId) : api.close());
  return (
    <div
      className="dock-tab"
      onAuxClick={(event) => {
        if (event.button === 1) close();
      }}
    >
      <span>{api.title}</span>
      <button
        className="dock-icon dock-close"
        title="Close (add it back from Layout)"
        aria-label={`Close ${api.title}`}
        // Not the start of dragging the tab
        onPointerDown={(event) => event.stopPropagation()}
        onClick={(event) => {
          event.stopPropagation();
          close();
        }}
      >
        <Icon name="close" />
      </button>
    </div>
  );
}

export interface MenuItem {
  label: string;
  action(): void;
}

/** A button that opens a short list under it, in whichever window the button is. */
function MenuButton({ label, title, items }: { label: ReactNode; title: string; items: MenuItem[] }) {
  const [at, setAt] = useState<{ body: HTMLElement; top: number; right: number } | null>(null);
  const toggle = (event: MouseEvent<HTMLButtonElement>) => {
    if (at) return setAt(null);
    const button = event.currentTarget;
    const box = button.getBoundingClientRect();
    const page = button.ownerDocument;
    setAt({ body: page.body, top: box.bottom + 2, right: Math.max(4, page.documentElement.clientWidth - box.right) });
  };
  return (
    <>
      <button className={at ? "dock-icon on" : "dock-icon"} title={title} aria-label={title} aria-expanded={at !== null} onClick={toggle}>
        {label}
      </button>
      {at &&
        createPortal(
          <>
            <div className="dock-menu-scrim" onPointerDown={() => setAt(null)} />
            <div className="dock-menu" role="menu" style={{ top: at.top, right: at.right }}>
              {items.map((item) => (
                <button
                  key={item.label}
                  role="menuitem"
                  onClick={() => {
                    setAt(null);
                    item.action();
                  }}
                >
                  {item.label}
                </button>
              ))}
            </div>
          </>,
          at.body,
        )}
    </>
  );
}

/**
 * What the pane in front of a box has to say. It is a header part of its own, not a child of the buttons' part, so that
 * it can give way on its own: in a narrow box it goes before the title or the buttons lose any room (see dock.css).
 */
function BoxAside({ activePanel }: IDockviewHeaderActionsProps) {
  const shared = useContext(SharedContext);
  const aside = activePanel && shared?.panes[activePanel.id as PaneId]?.aside;
  return aside ? <div className="pane-aside">{aside}</div> : null;
}

/** The right end of a box's header: what can be done with the box. */
function BoxActions({ api, group, panels, activePanel }: IDockviewHeaderActionsProps) {
  const shared = useContext(SharedContext);
  if (!shared) return null;
  const closed = PANES.filter((pane) => !shared.open.has(pane));
  const where = api.location.type;
  const more: MenuItem[] = [...((activePanel && shared.panes[activePanel.id as PaneId]?.menu) ?? [])];
  if (where !== "popout") more.push({ label: "Pop out to a window", action: () => shared.popOut(group) });
  if (where === "grid") more.push({ label: "Float over the others", action: () => shared.float(group) });
  if (where !== "grid") more.push({ label: "Dock in the main window", action: () => shared.dock(group) });
  more.push({ label: panels.length > 1 ? "Close these tabs" : "Close", action: () => shared.close(group) });
  const maximised = api.isMaximized();
  return (
    <div className="dock-actions">
      {closed.length > 0 && <MenuButton label={<Icon name="add" />} title="Add a closed pane here, as a tab" items={closed.map((pane) => ({ label: PANE_TITLE[pane], action: () => shared.add(pane, group) }))} />}
      <MenuButton label={<Icon name="more" />} title="Pop out, float or close" items={more} />
      {where === "grid" && (
        <button className={maximised ? "dock-icon on" : "dock-icon"} title={maximised ? "Back to its place" : "Fill the window"} aria-label={maximised ? "Restore" : "Maximise"} onClick={() => (maximised ? api.exitMaximized() : api.maximize())}>
          <Icon name={maximised ? "restore" : "maximise"} />
        </button>
      )}
    </div>
  );
}

function Empty() {
  return <div className="dock-empty">Every pane is closed. Open one from Layout, in the bar at the top.</div>;
}

const COMPONENTS = { [PANE_COMPONENT]: PaneBody };

/*
 * The dock opens a pop-out with window.open and closes it with the page's window.close(), which takes away only
 * the web view and leaves an empty window; the app closing the window on top of that hung it once. So the app
 * alone closes a pop-out, from the moment it is opened: also one the dock gives up on before it has loaded.
 * (The window object window.open returns stays the same when the pop-out's page loads.)
 * Each pop-out also gets a window name of its own: the dock names them after a box, and a name that is still in
 * use would load the new page into that window instead, taking away the pane that is in it.
 */
const NATIVE_OPEN = Symbol.for("pob.nativeOpen");
const host = window as Window & { [NATIVE_OPEN]?: typeof window.open };
if (!host[NATIVE_OPEN]) {
  const open = (host[NATIVE_OPEN] = window.open);
  window.open = (url, target, features) => {
    const id = url === undefined ? null : popoutId(String(url));
    const opened = open.call(window, url, id ? `popout-${id}` : target, features);
    if (opened && id) opened.close = () => void backend.closePopout(id);
    return opened;
  };
}

/** Where a box is in the grid, told by a box next to it, so that it can go back there. */
interface Place {
  next: DockviewGroupPanel;
  position: "top" | "bottom" | "left" | "right";
  /** Of a box that shares its column. */
  height?: number;
}

function placeOf(group: DockviewGroupPanel, groups: DockviewGroupPanel[]): Place | undefined {
  const rect = (box: DockviewGroupPanel) => box.element.getBoundingClientRect();
  const near = (a: number, b: number) => Math.abs(a - b) < 2;
  const box = rect(group);
  const others = groups.filter((other) => other !== group && other.api.location.type === "grid" && other.width > 0 && other.height > 0);
  // Sharing a column: under the box above it, or else over the one below
  const column = others.filter((other) => near(rect(other).left, box.left) && near(rect(other).width, box.width));
  const above = column.find((other) => near(rect(other).bottom, box.top));
  if (above) return { next: above, position: "bottom", height: box.height };
  const below = column.find((other) => near(rect(other).top, box.bottom));
  if (below) return { next: below, position: "top", height: box.height };
  // A column of its own: beside a neighbouring column that is a single box too (beside a box that shares its
  // column, the dock would split that box)
  const whole = others.filter((other) => near(rect(other).top, box.top) && near(rect(other).height, box.height));
  const left = whole.find((other) => near(rect(other).right, box.left));
  if (left) return { next: left, position: "right" };
  const right = whole.find((other) => near(rect(other).left, box.right));
  return right ? { next: right, position: "left" } : undefined;
}

/**
 * The build's parts as panes in a dock: side by side, each resizable, movable to another box as a tab, closable,
 * floating over the rest, maximised, or in a window of its own. The arrangement is the app's own until the user
 * changes it; from then on it is theirs and kept between sessions.
 */
export const Workspace = forwardRef<WorkspaceHandle, Props>(function Workspace({ panes, onAdd, onOpen, onWindows, onMoved }, ref) {
  const root = useRef<HTMLDivElement>(null);
  const dock = useRef<DockviewApi | null>(null);
  const [open, setOpen] = useState<ReadonlySet<PaneId>>(() => new Set(PANES));
  const [maximised, setMaximised] = useState(0);

  /** The user has arranged the panes themselves: the arrangement no longer follows the width of the window. */
  const custom = useRef(false);
  /** Which of the app's own arrangements is in place. */
  const arrangement = useRef<string | null>(null);
  /** Counts our own changes to the dock that are still being reported: those aren't the user's. */
  const quiet = useRef(0);
  const leaving = useRef(false);
  /** The width each pane's column had when it left the grid (closed, floated), for when it comes back. */
  const leftAt = useRef(new Map<string, number>());
  /** Where each floating box was in the grid. */
  const floatedFrom = useRef(new WeakMap<DockviewGroupPanel, Place>());
  /** A change of ours that looks after the widths itself is being made. */
  const minding = useRef(0);
  const handlers = useRef({ onAdd, onOpen, onWindows, onMoved });
  handlers.current = { onAdd, onOpen, onWindows, onMoved };

  /** Runs a change of our own. The dock reports changes a moment later, all at once. */
  const quietly = useCallback((change: () => void) => {
    quiet.current += 1;
    try {
      change();
    } finally {
      setTimeout(() => (quiet.current -= 1), 0);
    }
  }, []);

  /**
   * Runs a change that takes a box out of the grid or puts one in, and gives the room it frees or takes to the
   * tree: the dock would share it out over every column, so a column of stats would grow to twice its width.
   * `arriving` are new boxes, which get the width they would have to start with. So does every box when the
   * tree comes back into the grid (without it, the others had shared out its room), and with `fresh`.
   * A change that returns a promise has happened when the promise settles (a pop-out once its window is open).
   */
  const keepingWidths = useCallback((change: () => unknown, arriving?: () => (DockviewGroupPanel | undefined)[], fresh = false) => {
    const api = dock.current;
    if (!api) return void change();
    const column = (group: DockviewGroupPanel) => Math.round(group.element.getBoundingClientRect().left);
    const treeInGrid = () => {
      const tree = api.getPanel("tree")?.group;
      return tree?.api.location.type === "grid" ? tree : null;
    };
    const inTreeColumn = (group: DockviewGroupPanel) => {
      const tree = treeInGrid();
      return !!tree && (group === tree || column(group) === column(tree));
    };
    const inGrid = () => api.groups.filter((group) => group.api.location.type === "grid" && group.width > 0 && !inTreeColumn(group));
    const widths = new Map(treeInGrid() && !fresh ? inGrid().map((group) => [group, group.width]) : []);
    const members = new Map([...widths.keys()].map((group) => [group, group.panels.map((panel) => panel.id)]));
    // The places that boxes in pop-out windows left: hidden, and shown again when the box comes back
    const places = new Set(api.groups.filter((group) => group.api.location.type === "grid" && group.width === 0));
    const settle = () => {
      if (!treeInGrid()) return;
      const staying = new Set(inGrid());
      for (const [group, panes] of members) if (!staying.has(group)) for (const pane of panes) leftAt.current.set(pane, widths.get(group)!);
      const coming = new Set(arriving?.());
      // A box coming back gets the width it had when it left; one that wasn't there, the width it starts with
      const natural = (group: DockviewGroupPanel) => {
        const pane = group.activePanel?.id ?? "";
        return (!fresh && leftAt.current.get(pane)) || defaultWidth(pane as PaneId);
      };
      // One width per column, from a box that was there before if there is one: boxes stacked in a column would
      // each ask for their own
      const columns = new Map<number, DockviewGroupPanel>();
      for (const group of inGrid()) {
        const first = columns.get(column(group));
        if (!first || (!widths.has(first) && widths.has(group))) columns.set(column(group), group);
      }
      // A box that was in the grid keeps its width, and so does one coming back to the place it left (from a
      // pop-out), which the dock gives the width it had
      const kept = (group: DockviewGroupPanel) => widths.get(group) ?? (places.has(group) ? group.width : undefined);
      const targets = [...columns.values()].map((group) => [group, (!fresh && !coming.has(group) && kept(group)) || natural(group)] as const);
      // When they don't all fit, the tree keeps a third of the window (every first arrangement gives it more) and
      // the others give up the same share each
      const room = api.width - Math.max(MIN_TREE, Math.round(api.width / 3));
      const wanted = targets.reduce((sum, [, width]) => sum + width, 0);
      const squeeze = wanted > room ? room / wanted : 1;
      // Each of the other columns is held at its width for a moment, so all the room that is left goes to the
      // tree's column (the dock would give it to the last column), then let go to be resized again
      for (const [group, width] of targets) {
        const held = Math.max(MIN_WIDTH, Math.floor(width * squeeze));
        group.api.setConstraints({ minimumWidth: held, maximumWidth: held });
      }
      for (const [group] of targets) group.api.setConstraints({ minimumWidth: MIN_WIDTH, maximumWidth: Number.MAX_SAFE_INTEGER });
    };
    minding.current += 1;
    let changing: unknown;
    try {
      changing = change();
    } finally {
      minding.current -= 1;
    }
    if (changing instanceof Promise) void changing.then(settle, settle);
    else settle();
  }, []);

  /** Tells the app which panes are in the workspace. */
  const panesChanged = useCallback(() => {
    const api = dock.current;
    if (!api) return;
    const now = new Set(api.panels.map((panel) => panel.id as PaneId));
    setOpen(now);
    handlers.current.onOpen(now);
  }, []);

  const load = useCallback((layout: SerializedDockview) => {
    quietly(() => dock.current?.fromJSON(layout, { reuseExistingPanels: true }));
    // The dock tells of the panes it takes away, but not of those an arrangement keeps
    panesChanged();
  }, [quietly, panesChanged]);

  const loadDefault = useCallback(() => {
    const element = root.current;
    if (!element || element.clientWidth === 0 || element.clientHeight === 0) return;
    const preset = activeEntry().preset;
    load(defaultLayout(element.clientWidth, element.clientHeight, preset));
    // Only the table by width follows the width of the window
    arrangement.current = preset === "workspace" ? layoutName(element.clientWidth) : preset;
  }, [load]);

  const ready = useCallback((event: DockviewReadyEvent) => {
    const api = event.api;
    dock.current = api;
    // For checking the arrangement from the developer tools
    if (import.meta.env.DEV) (window as unknown as { dock: DockviewApi }).dock = api;
    custom.current = false;
    arrangement.current = null;

    const windowsChanged = () => handlers.current.onWindows([window, ...api.getPopouts().map((popout) => popout.window)]);
    const keep = () => {
      // A maximised box isn't part of what is kept: the arrangement is saved again when it goes back
      if (custom.current && !leaving.current && !api.hasMaximizedGroup()) quietly(() => saveLayout(api.toJSON()));
    };
    // The dock scrolls a box's tabs to the one in front when it comes to the front, not when the box gets
    // narrower later: then the pane shown could have its tab out of sight
    const revealActiveTabs = () => {
      for (const group of api.groups) {
        const strip = group.element.querySelector<HTMLElement>(".dv-tabs-container");
        const tab = strip?.querySelector<HTMLElement>(".dv-active-tab");
        if (!strip || !tab) continue;
        const start = tab.offsetLeft;
        const end = start + tab.offsetWidth;
        if (start < strip.scrollLeft) strip.scrollLeft = start;
        else if (end > strip.scrollLeft + strip.clientWidth) strip.scrollLeft = Math.min(start, end - strip.clientWidth);
      }
    };
    // Also once the change has settled: a box in a pop-out has its size only after that window has laid it out
    let revealing: ReturnType<typeof setTimeout> | undefined;
    const revealSoon = () => {
      revealActiveTabs();
      clearTimeout(revealing);
      revealing = setTimeout(revealActiveTabs, 0);
    };
    let maximising = false;
    // The tree can come back into the grid in a way that runs no code of ours: a tab dragged out of a pop-out or
    // a floating box. The other columns then go back to their own widths, as when it comes back from the menu.
    const treeOutside = () => {
      const tree = api.getPanel("tree");
      return !!tree && tree.group.api.location.type !== "grid";
    };
    let wasOutside = false;

    api.onDidAddPanel(panesChanged);
    api.onDidRemovePanel(panesChanged);
    api.onDidMaximizedGroupChange(() => {
      maximising = true;
      setMaximised((count) => count + 1);
    });
    api.onDidLayoutChange((change) => {
      handlers.current.onMoved();
      revealSoon();
      const ours = quiet.current > 0 || maximising;
      maximising = false;
      const back = wasOutside && !treeOutside();
      wasOutside = treeOutside();
      if (quiet.current > 0) return;
      if (back) setTimeout(() => keepingWidths(() => {}, undefined, true), 0);
      // Bringing a tab to the front is not rearranging
      if (!ours && (change.reasons.has("structure") || change.reasons.has("geometry"))) custom.current = true;
      keep();
    });
    api.onDidPopoutGroupSizeChange(() => {
      revealSoon();
      keep();
    });
    api.onDidPopoutGroupPositionChange(keep);
    api.onDidAddPopoutGroup(() => {
      windowsChanged();
      handlers.current.onMoved();
      revealSoon();
    });
    api.onDidRemovePopoutGroup(() => {
      windowsChanged();
      handlers.current.onMoved();
    });
    // A pop-out window that closes (its own X, or "Dock in the main window") puts its boxes back where they were,
    // right after this, and the dock would take their room from the last column. An arrangement being loaded
    // closes the pop-outs it replaces and brings its own widths, and a box closed from its menu has had its
    // place taken away already (the dock shares out its room) by the time its window closes.
    api.onWillClosePopoutWindow(() => {
      if (leaving.current || quiet.current > 0 || minding.current > 0) return;
      if (!treeOutside()) return keepingWidths(() => Promise.resolve());
      // When the tree is back with this, the last column has given back the room it took when the tree left,
      // which is the arrangement as it was. (The dock tells us of the change after this check.)
      queueMicrotask(() => {
        if (!treeOutside()) wasOutside = false;
      });
    });

    const saved = loadLayout();
    if (saved) {
      try {
        quietly(() => api.fromJSON(saved));
        custom.current = true;
      } catch {
        // Written by a version that arranged things differently
        forgetLayout();
        api.clear();
      }
    }
    if (!custom.current) loadDefault();
    panesChanged();
    wasOutside = treeOutside();
    windowsChanged();
  }, [quietly, loadDefault, keepingWidths, panesChanged]);

  // Until the user arranges the panes themselves, the arrangement is the one for the width at hand
  useEffect(() => {
    const element = root.current!;
    const observer = new ResizeObserver(() => {
      if (custom.current || !dock.current) return;
      if (activeEntry().preset === "workspace" && arrangement.current !== layoutName(element.clientWidth)) loadDefault();
    });
    observer.observe(element);
    // The pop-outs go with the page, which is not the user closing them
    leaving.current = false;
    const leave = () => (leaving.current = true);
    window.addEventListener("beforeunload", leave);
    return () => {
      observer.disconnect();
      window.removeEventListener("beforeunload", leave);
      // The workspace goes (another build, or a reload of this code while working on it) and the dock closes
      // the pop-outs with it: the arrangement stays as it was
      leaving.current = true;
    };
  }, [loadDefault]);

  const shared = useMemo<Shared>(() => {
    const add = (pane: PaneId, group?: DockviewGroupPanel) => {
      const api = dock.current;
      if (!api || api.getPanel(pane)) return;
      // Before the dock tells of the new pane, so that the app takes both in at once
      handlers.current.onAdd(pane);
      // In PoB classic everything but Stats is a tab of one box: a pane comes back as a tab of it
      const boxed = activeEntry().preset === "pob" && !group ? PANES.map((other) => api.getPanel(other)).find((panel) => panel && panel.id !== "stats")?.group : undefined;
      const into = group ?? boxed;
      const beside = neighbour(pane, new Set(api.panels.map((panel) => panel.id as PaneId)));
      const panel = () =>
        api.addPanel({
          id: pane,
          component: PANE_COMPONENT,
          title: PANE_TITLE[pane],
          renderer: pane === "tree" ? "always" : undefined,
          minimumWidth: pane === "tree" ? MIN_TREE : MIN_WIDTH,
          minimumHeight: MIN_HEIGHT,
          ...(into ? { position: { referenceGroup: into } } : beside ? { position: { referencePanel: beside.pane, direction: beside.side } } : {}),
        });
      // As a tab nothing moves; as a column of its own it takes its width from the tree
      if (into) panel();
      else keepingWidths(panel, () => [api.getPanel(pane)?.group]);
    };
    return {
      panes,
      open,
      maximised,
      add,
      popOut: (group) => keepingWidths(() => dock.current?.addPopoutGroup(group, { popoutUrl: popoutUrl() })),
      float: (group) => {
        const box = group.element.getBoundingClientRect();
        const inside = root.current!.getBoundingClientRect();
        const place = placeOf(group, dock.current?.groups ?? []);
        if (place) floatedFrom.current.set(group, place);
        keepingWidths(() => dock.current?.addFloatingGroup(group, { x: Math.max(24, box.left - inside.left + 24), y: Math.max(24, box.top - inside.top + 24), width: Math.min(box.width, 640), height: Math.min(box.height, 720) }));
      },
      dock: (group) => {
        // Alone in a window of its own, it goes back where it was, as when that window is closed
        const where = group.api.location;
        if (where.type === "popout") {
          const window = where.getWindow();
          const sharing = (dock.current?.groups ?? []).filter((other) => other.api.location.type === "popout" && other.api.location.getWindow() === window);
          if (sharing.length === 1) return void window.close();
        }
        // A floating box goes back next to the box it was beside, if that is still there; anything else to the right
        const place = floatedFrom.current.get(group);
        floatedFrom.current.delete(group);
        const pane = group.activePanel?.id;
        keepingWidths(() => {
          if (place && place.next.api.location.type === "grid" && dock.current?.groups.includes(place.next)) {
            group.api.moveTo({ group: place.next, position: place.position });
            if (place.height) group.api.setSize({ height: place.height });
          } else group.api.moveTo({ position: "right" });
        }, () => [pane ? dock.current?.getPanel(pane)?.group : undefined]);
      },
      close: (group, pane) =>
        keepingWidths(() => {
          if (pane && group.panels.length > 1) group.panels.find((panel) => panel.id === pane)?.api.close();
          else dock.current?.removeGroup(group);
        }),
    };
  }, [panes, open, maximised, keepingWidths]);

  useImperativeHandle(ref, () => {
    const close = (pane: PaneId) => {
      const panel = dock.current?.getPanel(pane);
      if (!panel) return;
      // The dock lets go of a box that fills the window whenever a box leaves the grid (a pop-out's place too):
      // another box filling it goes on filling it
      const filling = dock.current?.groups.find((group) => group !== panel.group && group.api.isMaximized());
      shared.close(panel.group, pane);
      if (filling && dock.current?.groups.includes(filling) && !filling.api.isMaximized()) filling.api.maximize();
    };
    return {
      toggle: (pane) => (dock.current?.getPanel(pane) ? close(pane) : shared.add(pane)),
      close,
      reset: () => {
        forgetLayout();
        custom.current = false;
        loadDefault();
      },
    };
  }, [shared, loadDefault]);

  // The layout tabs (LayoutTabs.tsx) change the layout through this. Switching moves only the panes: the build, the
  // power ranking and the engines are not touched.
  useEffect(() => {
    /** The dock as it is, a maximised box put back first (a maximised dock is not what is kept). */
    const current = () => {
      const api = dock.current;
      if (!api) return null;
      if (api.hasMaximizedGroup()) quietly(() => api.exitMaximizedGroup());
      return api.toJSON();
    };
    setDriver({
      current,
      reset: () => {
        forgetLayout();
        custom.current = false;
        loadDefault();
      },
      switchTo: (id) => {
        // What the user left in the layout goes into it; a layout still as it came has nothing to keep
        const kept = custom.current ? current() : null;
        if (kept) saveLayout(kept);
        setActive(id);
        // Loading closes the pop-outs of the one left and opens those of the one entered, one after the other (popout.rs)
        const saved = loadLayout();
        if (saved) {
          try {
            load(saved);
            custom.current = true;
            return;
          } catch {
            // Written by a version that arranged things differently
            forgetLayout();
          }
        }
        custom.current = false;
        loadDefault();
      },
    });
    return () => setDriver(null);
  }, [quietly, load, loadDefault]);

  return (
    <div className="workspace" ref={root}>
      <SharedContext.Provider value={shared}>
        <DockviewReact
          components={COMPONENTS}
          defaultTabComponent={PaneTab}
          leftHeaderActionsComponent={BoxAside}
          rightHeaderActionsComponent={BoxActions}
          watermarkComponent={Empty}
          theme={THEME}
          onReady={ready}
          floatingGroupBounds="boundedWithinViewport"
          scrollbars="native"
        />
      </SharedContext.Provider>
    </div>
  );
});
