import { open as pickFile, save as pickSavePath } from "@tauri-apps/plugin-dialog";
import { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { GameArtProvider } from "./gameart";
import { api, errorText, type Attribute, type BuildList as Builds, type CharacterAuth, type Edited, type EditOp, type EngineStatus, type GemSocket, type NodePreview, type Opened, type Power, type PowerPart, type PowerStat, type Sheet, type Summary, type TreeState, type Uptime, type Weighted } from "./api";
import { BuildList } from "./panels/BuildList";
import { buildsApi } from "./panels/buildmanager/api";
import { CharacterBar } from "./panels/buildmanager/CharacterBar";
import { useBuildManager } from "./panels/buildmanager/useBuildManager";
import { CalcsView } from "./panels/CalcsView";
import { ConfigView } from "./panels/ConfigView";
import { GearPane } from "./panels/GearPane";
import { roman } from "./panels/gear/model";
import { GemPicker } from "./panels/GemPicker";
import { Planner } from "./panels/Planner";
import { PowerPanel, type PowerPrefs } from "./panels/PowerPanel";
import { Sidebar } from "./panels/Sidebar";
import { SkillsView } from "./panels/SkillsView";
import { placeHeld, StashPane } from "./panels/StashPane";
import { START_CHOICES, type HeldItem, type StashChoices } from "./panels/stash/model";
import { TopBar, type Ui } from "./panels/TopBar";
import { Legend, NodeTooltip, TreeToolbar } from "./panels/TreeOverlays";
import { TreeSelector } from "./panels/TreeSelector";
import { PANES, type PaneId } from "./panels/layout";
import { paneView, snapshot as layoutsNow, subscribe as onLayouts } from "./panels/layouts";
import { GearList } from "./panels/lists/GearList";
import { SkillsList } from "./panels/lists/SkillsList";
import { Workspace, type WorkspaceHandle } from "./panels/Workspace";
import { PobView } from "./pob/PobView";
import { buildModel, buildView, pathTo, rank, searchNodes, type TreeModel } from "./tree/model";
import type { Anchor, Marks } from "./tree/renderer";
import { TreeCanvas, type TreeCanvasHandle } from "./tree/TreeCanvas";
import { isItemText } from "./panels/bench/model";
import { Workbench, type BenchStart } from "./panels/Workbench";
import { isTyping, withoutBrowserMenu } from "./windows";

interface Build {
  /** Changes with every build opened and saved tree selected. */
  key: number;
  name: string;
  path: string | null;
  model: TreeModel;
  powerStats: PowerStat[];
  baseline: Summary;
}

const DEFAULT_PREFS: PowerPrefs = { stat: null, metric: "perPoint", side: "offence", maxDepth: null, kinds: { Normal: true, Notable: true, Keystone: true, Ascendancy: true } };
const PREFS_KEY = "pob.power";
const LAST_BUILD_KEY = "pob.lastBuild";
/** Which window is shown: the new panes, or PoB's own window. */
const UI_KEY = "slop.ui";

/** Whether two paths name the same file. A Windows path is the same in any case and with either slash: the drive
 *  letter alone comes as "C:" or "c:" depending on how the app was started. */
function samePath(a: string, b: string): boolean {
  const windows = /^[a-z]:[\\/]/i;
  if (!windows.test(a) || !windows.test(b)) return a === b;
  const fold = (path: string) => path.replace(/\//g, "\\").toLowerCase();
  return fold(a) === fold(b);
}

/** What the tree's positions depend on: the class (its start) and the ascendancies drawn in the middle. */
function treeKey(state: TreeState): string {
  return [state.className, ...state.ownAscendancies].join("|");
}

/** How many of the best nodes carry a numbered label on the tree. */
const LABELLED = 5;

function loadPrefs(): PowerPrefs {
  try {
    const saved = JSON.parse(localStorage.getItem(PREFS_KEY) ?? "{}");
    return { ...DEFAULT_PREFS, ...saved, kinds: { ...DEFAULT_PREFS.kinds, ...saved.kinds } };
  } catch {
    return DEFAULT_PREFS;
  }
}

export function App() {
  const [status, setStatus] = useState<EngineStatus>({ state: "starting", engines: 0, capacity: 0, growing: false, pinned: false, bootMs: 0, error: null, pobRoot: null, pobVersion: null });
  const [builds, setBuilds] = useState<Builds | null>(null);
  const [build, setBuild] = useState<Build | null>(null);
  const [summary, setSummary] = useState<Summary | null>(null);
  const [treeState, setTreeState] = useState<TreeState | null>(null);
  const [sheet, setSheet] = useState<Sheet | null>(null);
  const [buildsOpen, setBuildsOpen] = useState(false);
  const [plannerOpen, setPlannerOpen] = useState(false);
  const [loggingIn, setLoggingIn] = useState(false);
  const [loggingOut, setLoggingOut] = useState(false);
  const [account, setAccount] = useState<CharacterAuth>({ loggedIn: false, name: null });
  /** Counts the edits of the open build and changes to its uptimes; node power and rankings are worked out again for each. */
  const [revision, setRevision] = useState(0);
  const [loading, setLoading] = useState(false);
  const [editing, setEditing] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);
  /** Good news, such as where a build was saved. */
  const [done, setDone] = useState<string | null>(null);
  /** The open build has changes its file doesn't have (or it has no file). */
  const [dirty, setDirty] = useState(false);
  /** The top bar's toggle: the new panes, or PoB's own window in their place. */
  const [ui, setUi] = useState<Ui>(() => (localStorage.getItem(UI_KEY) === "pob" ? "pob" : "new"));
  /** PoB's window stays once shown, so switching back to it is instant; hidden, it draws nothing. */
  const pobShown = useRef(false);
  if (ui === "pob") pobShown.current = true;

  const [prefs, setPrefs] = useState<PowerPrefs>(loadPrefs);
  /** Node power is shown, as with PoB's "Show Node Power": off at every start, and nothing is calculated while it is off. */
  const [powerOn, setPowerOn] = useState(false);
  const [power, setPower] = useState<Power | null>(null);
  const [powerBusy, setPowerBusy] = useState(false);
  const [powerError, setPowerError] = useState<string | null>(null);

  /** The numbers averaged over the uptimes, and the build, edit and uptimes they are for. */
  const [weighed, setWeighed] = useState<{ key: string; numbers: Weighted | null } | null>(null);
  const [weighing, setWeighing] = useState(false);
  const [uptimeError, setUptimeError] = useState<string | null>(null);

  const [attribute, setAttribute] = useState<Attribute>("Str");
  const [search, setSearch] = useState("");
  const [hover, setHover] = useState<Anchor | null>(null);
  const [listHover, setListHover] = useState<number | null>(null);
  const [focus, setFocus] = useState<number | null>(null);

  const canvas = useRef<TreeCanvasHandle>(null);
  const stage = useRef<HTMLDivElement>(null);
  const searchBox = useRef<HTMLInputElement>(null);
  const workspace = useRef<WorkspaceHandle>(null);
  const buildKey = useRef(0);
  const ticket = useRef(0);

  /** The panes that are in the workspace, in front or behind a tab; the others were closed. */
  const [openPanes, setOpenPanes] = useState<ReadonlySet<PaneId>>(() => new Set(PANES));
  /** The main window, and the windows of panes that were popped out of it. */
  const [windows, setWindows] = useState<Window[]>(() => [window]);
  const paneMoved = useCallback(() => canvas.current?.rehome(), []);
  /** The socket the gem picker is open for, the window it is open in, and which opening it is: each starts afresh,
   *  also when another window's Skills pane opens it for another socket while it is open. */
  const [picker, setPicker] = useState<{ socket: GemSocket; win: Window; id: number } | null>(null);
  const pickerOpenings = useRef(0);
  const pickGem = useCallback((socket: GemSocket, from: Element) => setPicker({ socket, win: from.ownerDocument.defaultView ?? window, id: ++pickerOpenings.current }), []);
  const closePicker = useCallback(() => setPicker(null), []);
  /** What was chosen in the Stash, kept while the pane is behind another tab; the item picked up from it, which a
   *  slot of the Gear pane takes. */
  const [stash, setStash] = useState<StashChoices>(START_CHOICES);
  const stashChoices = useCallback((change: Partial<StashChoices>) => setStash((now) => ({ ...now, ...change })), []);
  const [held, setHeld] = useState<HeldItem | null>(null);
  /** The item viewer: how it was opened, the window it is open in, and which opening it is (each starts afresh). */
  const [bench, setBench] = useState<{ start: BenchStart; win: Window; id: number } | null>(null);
  const benchOpenings = useRef(0);
  const openBench = useCallback((start: BenchStart, from: Element | Window) => {
    const win = "document" in from ? from : (from.ownerDocument.defaultView ?? window);
    setBench({ start, win, id: ++benchOpenings.current });
  }, []);
  const closeBench = useCallback(() => setBench(null), []);
  // Developing: window.pobPickGem(1, 2) opens the picker for a socket, in the main window
  useEffect(() => {
    if (import.meta.env.DEV)
      (window as unknown as { pobPickGem: (group: number | "new", slot: number) => void }).pobPickGem = (group, slot) => setPicker({ socket: { group, slot }, win: window, id: ++pickerOpenings.current });
  }, []);
  // A picker in a pop-out goes with its window, and so does the item viewer
  useEffect(() => {
    setPicker((open) => (open && !windows.includes(open.win) ? null : open));
    setBench((open) => (open && !windows.includes(open.win) ? null : open));
  }, [windows]);

  // --- engines and the list of builds ---

  const refreshBuilds = useCallback(() => api.listBuilds().then(setBuilds, (error) => setNotice(errorText(error))), []);

  useEffect(() => {
    let stop = false;
    const unlisten = api.onStatus((next) => !stop && setStatus(next));
    // The engines may have started before this window could listen
    api.status().then((next) => !stop && setStatus(next));
    return () => {
      stop = true;
      unlisten.then((off) => off());
    };
  }, []);

  useEffect(() => {
    let stop = false;
    api.characterAuthStatus().then((status) => !stop && setAccount(status), () => undefined);
    return () => {
      stop = true;
    };
  }, []);

  /** A build is loading, for `change`, which can't wait for a render to know it. */
  const loadingNow = useRef(false);
  /** The class and ascendancy the tree's positions are for (see treeKey). */
  const treeFor = useRef("");
  /** The open build was unsaved when it was opened: Reset brings that back. */
  const openedUnsaved = useRef(false);

  /** `unsaved`: the build opened isn't in a file (one from a build code), as PoB marks an imported build changed. */
  const load = useCallback(async (action: () => Promise<Opened>, unsaved = false) => {
    loadingNow.current = true;
    setLoading(true);
    setNotice(null);
    // A gem picked now would go to the socket of the build that is going away, and so would an item
    setPicker(null);
    setHeld(null);
    setBench(null);
    setPlannerOpen(false);
    try {
      const opened = await action();
      setBuild({ key: ++buildKey.current, name: opened.name, path: opened.path, model: buildModel(opened.tree), powerStats: opened.powerStats, baseline: opened.summary });
      treeFor.current = treeKey(opened.tree.state);
      openedUnsaved.current = unsaved;
      setDirty(unsaved);
      setSummary(opened.summary);
      setTreeState(opened.tree.state);
      setSheet(opened.sheet);
      setBuildsOpen(false);
      setAttribute(opened.tree.state.attribute);
      setRevision(0);
      setPicker(null);
      setPower(null);
      setFocus(null);
      setHover(null);
      setSearch("");
      if (opened.unknowns.length) setNotice(`Opened, but PoB can't take ${opened.unknowns.length}: ${opened.unknowns.join("; ")}. They are in the build's notes.`);
      if (opened.path) localStorage.setItem(LAST_BUILD_KEY, opened.path);
    } catch (error) {
      setNotice(errorText(error));
    } finally {
      loadingNow.current = false;
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    if (status.state !== "ready") return;
    api.listBuilds().then((list) => {
      setBuilds(list);
      // Carry on where the last session stopped
      const last = localStorage.getItem(LAST_BUILD_KEY);
      const entry = last ? list.builds.find((build) => samePath(build.path, last)) : undefined;
      if (entry) load(() => api.openBuild(entry.path));
    }, (error) => setNotice(errorText(error)));
  }, [status.state, load]);

  /** The open build's file is now `path` (null: it has none), named `name`; `unsaved`: the build differs from it. */
  const fileChanged = useCallback((name: string, path: string | null, unsaved: boolean) => {
    setBuild((open) => open && { ...open, name, path });
    setDirty(unsaved);
    // Reset goes back to the build as opened, which the file no longer is
    if (!unsaved) openedUnsaved.current = true;
    if (path) localStorage.setItem(LAST_BUILD_KEY, path);
    else localStorage.removeItem(LAST_BUILD_KEY);
  }, []);

  /** The build manager in the Builds list, and what keeps unsaved changes from being lost (panels/buildmanager/). */
  const manager = useBuildManager({
    list: builds,
    refresh: refreshBuilds,
    open: build ? { name: build.name, path: build.path } : null,
    dirty,
    busy: status.state !== "ready" || loading,
    load,
    onFile: fileChanged,
    onProblem: setNotice,
    onDone: setDone,
  });
  const saveNow = useRef(manager.save);
  saveNow.current = manager.save;

  const pick = useCallback(async () => {
    const path = await pickFile({ title: "Open a Path of Building build", multiple: false, filters: [{ name: "Path of Building build", extensions: ["xml", "build"] }] });
    if (typeof path === "string") manager.open(path);
  }, [manager]);

  const saveAs = useCallback(async () => {
    if (!build) return;
    const folder = builds?.folders[0];
    const fileName = `${build.name.replace(/[\\/:*?"<>|]/g, " ").trim() || "Build"} (plan).xml`;
    const path = await pickSavePath({ title: "Save the build as", defaultPath: folder ? `${folder}\\${fileName}` : fileName, filters: [{ name: "Path of Building build", extensions: ["xml"] }] });
    if (!path) return;
    setNotice(null);
    try {
      const written = await api.saveBuild(path);
      setDone(`Saved to ${written}`);
      // The open build is that file now, as after any Save As
      fileChanged(written.split(/[\\/]/).pop()?.replace(/\.xml$/i, "") ?? build.name, written, false);
      refreshBuilds();
    } catch (error) {
      setNotice(errorText(error));
    }
  }, [build, builds, refreshBuilds, fileChanged]);

  useEffect(() => {
    if (!done) return;
    const timer = setTimeout(() => setDone(null), 6000);
    return () => clearTimeout(timer);
  }, [done]);

  // --- the tree and its edits ---

  const model = build?.model ?? null;
  const view = useMemo(() => (model && treeState ? buildView(model, treeState) : null), [model, treeState]);

  /** The allocated nodes, the ascendancy's in the middle among them. */
  const buildNodes = useMemo(() => (model && treeState ? treeState.alloc : []), [model, treeState]);

  /** The jewel sockets of the passive tree that are allocated: the Gear pane draws the empty ones too. */
  const jewelSockets = useMemo(() => (model && treeState ? treeState.alloc.filter((id) => model.byId.get(id)?.type === "Socket") : []), [model, treeState]);

  /** No edit may start: one is on its way, or another build is loading. What the panes are told as `busy`. */
  const changing = editing || loading;

  /** Changes wait for one another: the engines take one at a time. */
  const queue = useRef<Promise<unknown>>(Promise.resolve());
  const waiting = useRef(0);
  /** The uptimes the engine holds, as the last answer said: a change of one is made to them when its turn comes. */
  const uptimesNow = useRef<Uptime[]>([]);
  uptimesNow.current = sheet?.uptimes ?? [];

  /** Sends one change to the engines and takes the build as it is afterwards. */
  const login = async () => {
    if (loggingIn) return;
    setLoggingIn(true);
    setNotice(null);
    try {
      const status = await api.characterLogin();
      setAccount({ loggedIn: status.loggedIn, name: status.name });
      setDone(status.name ? `Hi, ${status.name} — logged in to Path of Exile.` : "Logged in to Path of Exile.");
    } catch (error) {
      setNotice(errorText(error));
    } finally {
      setLoggingIn(false);
    }
  };

  const logout = async () => {
    if (loggingOut) return;
    setLoggingOut(true);
    setNotice(null);
    try {
      setAccount(await api.characterLogout());
      setDone("Logged out of Path of Exile.");
    } catch (error) {
      setNotice(errorText(error));
    } finally {
      setLoggingOut(false);
    }
  };

  const change = useCallback((action: () => Promise<Edited>): Promise<boolean> => {
    // Aimed at the build that is going away: a pane in a pop-out still shows it while another loads
    if (loadingNow.current) return Promise.resolve(false);
    waiting.current += 1;
    setEditing(true);
    const result = queue.current.then(async () => {
      setNotice(null);
      try {
        const edited = await action();
        // A new class or ascendancy moves the tree's ascendancy nodes and its start: the tree is asked for again
        if (treeKey(edited.state) !== treeFor.current) {
          const tree = await buildsApi.tree();
          treeFor.current = treeKey(tree.state);
          setBuild((open) => open && { ...open, model: buildModel(tree) });
        }
        setSummary(edited.summary);
        setTreeState(edited.state);
        setSheet(edited.sheet);
        if (edited.tree) {
          const model = buildModel(edited.tree);
          const key = ++buildKey.current;
          setBuild((current) => current ? { ...current, key, model } : current);
          setAttribute(edited.state.attribute);
          setPicker(null);
          setFocus(null);
          setHover(null);
          setListHover(null);
          // A ranking for the old tree must not appear over the new tree's nodes.
          ticket.current += 1;
          setPower(null);
          setPowerBusy(false);
          setPowerError(null);
        }
        uptimesNow.current = edited.sheet.uptimes;
        setRevision((count) => count + 1);
        setDirty(true);
        return true;
      } catch (error) {
        setNotice(errorText(error));
        return false;
      } finally {
        waiting.current -= 1;
        if (waiting.current === 0) setEditing(false);
      }
    });
    queue.current = result;
    return result;
  }, []);

  /** Pulls a character from the Path of Exile API and applies it to the open build, or a new build if none is open. */
  const grabCharacter = useCallback(async (name: string, realm: string): Promise<boolean> => {
    setNotice(null);
    try {
      const character = await api.characterFetch(name, realm);
      if (!build) await load(() => buildsApi.newBuild());
      const ok = await change(() => api.characterApply(character, true, realm));
      if (ok) {
        setBuildsOpen(false);
        setDone(`Grabbed ${name} from Path of Exile.`);
      }
      return ok;
    } catch (error) {
      setNotice(errorText(error));
      return false;
    }
  }, [build, change, load]);

  /** PoB's own window edited the build in engine 0: the new panes show the build as it is now. */
  const pobEdited = useCallback((edited: Edited) => {
    setSummary(edited.summary);
    setTreeState(edited.state);
    setSheet(edited.sheet);
    setRevision((count) => count + 1);
  }, []);

  const edit = useCallback(async (op: EditOp | "reset", id?: number) => {
    // A click on the tree while it is changing was aimed at the tree as it was
    if (changing) return;
    const done = await change(() => (op === "reset" ? api.reloadBuild() : api.editTree(op, id, op === "alloc" ? attribute : undefined)));
    if (done && (op !== "alloc" || id === focus)) setFocus(null);
    // Back as it was opened: as its file has it, if it has one
    if (done && op === "reset") setDirty(openedUnsaved.current);
  }, [change, changing, attribute, focus]);

  const setMainSkill = useCallback((index: number) => {
    change(() => api.setMainSkill(index));
  }, [change]);

  const setTreeSpec = useCallback((index: number) => {
    if (changing || index === treeState?.activeSpec) return;
    setPicker(null);
    change(() => api.setTreeSpec(index));
  }, [change, changing, treeState?.activeSpec]);

  const setSkillPart = useCallback((part: number) => {
    change(() => api.setSkillPart(part));
  }, [change]);

  const setConfig = useCallback((name: string, value: boolean | number | "") => change(() => api.setConfig(name, value)), [change]);

  /** The Stash's held item, put into a slot of the Gear pane. */
  const placeInGear = useCallback((slot: string) => {
    if (!held) return;
    setHeld(null);
    change(placeHeld(held, slot));
  }, [held, change]);

  /** Sets or clears (null) the uptime of one option, in its turn among the changes. Not an edit of the build: PoB's own
   *  numbers stay, and undo doesn't take it back. Counts as a new revision so rankings that average over uptimes refresh. */
  const setUptime = useCallback((name: string, uptime: Uptime | null): Promise<boolean> => {
    if (loadingNow.current) return Promise.resolve(false);
    const result = queue.current.then(async () => {
      const bare = (each: Uptime): Uptime => ({ var: each.var, percent: each.percent, spread: each.spread });
      const others = uptimesNow.current.map(bare);
      const at = others.findIndex((each) => each.var === name);
      const next = uptime ? (at >= 0 ? others.map((each, index) => (index === at ? bare(uptime) : each)) : [...others, bare(uptime)]) : others.filter((each) => each.var !== name);
      try {
        const kept = await api.setUptimes(next);
        uptimesNow.current = kept;
        setSheet((current) => (current ? { ...current, uptimes: kept } : current));
        setRevision((count) => count + 1);
        return true;
      } catch (error) {
        setNotice(errorText(error));
        return false;
      }
    });
    queue.current = result;
    return result;
  }, []);

  const clickNode = useCallback((id: number) => {
    const node = model?.byId.get(id);
    if (!node || !view || node.type === "ClassStart" || node.type === "AscendClassStart") return;
    if (view.alloc.has(id)) edit("dealloc", id);
    else if (view.reach.has(id)) edit("alloc", id);
    else setNotice(`${node.name} can't be reached from your tree.`);
  }, [model, view, edit]);

  // The Skills and Gear panes show pictures or PoB's lists, as the look in the top bar says
  useSyncExternalStore(onLayouts, layoutsNow);
  const skillsView = paneView("skills");
  const gearView = paneView("gear");

  /** Node power shows on the tree and in the list of the best nodes: with both closed, nobody would see it. */
  const powerSeen = openPanes.has("tree") || openPanes.has("power");

  /** Turning node power off closes the list of the best nodes in the same step, as PoB hides its power report. */
  const showPower = useCallback((on: boolean) => {
    setPowerOn(on);
    if (!on) workspace.current?.close("power");
  }, []);

  // The shortcuts work in every window the build is shown in
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      const typing = isTyping(event.target);
      if (event.key === "Escape") {
        setBuildsOpen(false);
        setSearch("");
        setFocus(null);
        setHeld(null);
        if (typing) (event.target as HTMLElement).blur();
      } else if (event.key === "/" && !typing) {
        event.preventDefault();
        // The tree may be in another window than the one the key was pressed in
        searchBox.current?.ownerDocument.defaultView?.focus();
        searchBox.current?.focus();
      } else if (event.ctrlKey && event.key.toLowerCase() === "s" && treeState) {
        // PoB's Ctrl+S: to the build's file, or asking where
        event.preventDefault();
        saveNow.current();
      } else if (event.ctrlKey && !typing && treeState) {
        const key = event.key.toLowerCase();
        if (key === "z" && !event.shiftKey && treeState.canUndo) edit("undo");
        else if ((key === "y" || (key === "z" && event.shiftKey)) && treeState.canRedo) edit("redo");
      } else if (event.key.toLowerCase() === "p" && !typing && !event.ctrlKey && !event.altKey && !event.metaKey && !event.repeat && treeState && powerSeen) {
        // PoB's key for node power. Not while it can't be seen: the change would only show when the tree comes back
        showPower(!powerOn);
      }
    };
    for (const each of windows) each.addEventListener("keydown", onKey);
    return () => {
      for (const each of windows) each.removeEventListener("keydown", onKey);
    };
  }, [edit, treeState, windows, showPower, powerOn, powerSeen]);

  // Ctrl+V with an item copied in the game (or its text from anywhere) opens it in the item viewer, as in PoB's Items
  // tab; not into a field, where it is the text being pasted
  const pasteOpens = !!build && !loading && !picker;
  useEffect(() => {
    if (!pasteOpens) return;
    const onPaste = (event: ClipboardEvent) => {
      if (isTyping(event.target) || (event.target as Element | null)?.closest?.("[contenteditable]")) return;
      const text = event.clipboardData?.getData("text/plain") ?? "";
      if (!isItemText(text)) return;
      event.preventDefault();
      const win = (event.currentTarget as Document).defaultView ?? window;
      setBench({ start: { kind: "paste", text }, win, id: ++benchOpenings.current });
    };
    for (const each of windows) each.document.addEventListener("paste", onPaste);
    return () => {
      for (const each of windows) each.document.removeEventListener("paste", onPaste);
    };
  }, [windows, pasteOpens]);

  useEffect(() => {
    // The main window has had this since main.tsx
    const popouts = windows.slice(1);
    for (const each of popouts) each.document.addEventListener("contextmenu", withoutBrowserMenu);
    return () => {
      for (const each of popouts) each.document.removeEventListener("contextmenu", withoutBrowserMenu);
    };
  }, [windows]);

  // A pop-out's title bar says what is in it
  useEffect(() => {
    for (const each of windows.slice(1)) each.document.title = build ? `${build.name} · Path of Slop` : "Path of Slop";
  }, [windows, build?.name]);

  // --- node power ---

  useEffect(() => localStorage.setItem(PREFS_KEY, JSON.stringify(prefs)), [prefs]);
  useEffect(() => localStorage.setItem(UI_KEY, ui), [ui]);

  /** While node power is off the last ranking is kept: turned on again with no change in between, it is shown at once. */
  const powerWanted = powerOn && powerSeen;
  /** The build and edit the ranking on screen is for. */
  const powerFor = useRef("");

  useEffect(() => {
    if (!build || !powerWanted) return;
    // Closing and opening a pane changes nothing about the build
    const asked = `${build.key}/${revision}/${prefs.stat}/${prefs.maxDepth}`;
    if (asked === powerFor.current) return;
    powerFor.current = asked;
    const mine = ++ticket.current;
    setPowerBusy(true);
    setPowerError(null);
    const { stat, maxDepth } = prefs;
    const onPart = (part: PowerPart) => {
      if (mine !== ticket.current) return;
      setPower((shown) => {
        // A part that comes after the whole answer has nothing new
        if (shown?.ticket === mine && !shown.partial) return shown;
        const nodes = shown?.ticket === mine ? shown.nodes.concat(part.nodes) : part.nodes;
        return { ticket: mine, stat, maxDepth, nodes, powerMax: part.powerMax, ms: part.ms, engines: part.engines, partial: { done: part.done, slices: part.slices } };
      });
    };
    api.nodePower(stat, maxDepth, mine, onPart).then((result) => {
      // An answer that a newer request has overtaken is dropped
      if (mine !== ticket.current) return;
      if (result) setPower(result);
      setPowerBusy(false);
    }, (error) => {
      if (mine === ticket.current) {
        setPowerError(errorText(error));
        setPowerBusy(false);
      }
    });
    // Runs for a new build, an edit or uptime change, another stat or another reach, and for nothing else
  }, [build?.key, revision, prefs.stat, prefs.maxDepth, powerWanted]);

  // Off, the tree has no marks for it and a node's tooltip no rank, as in PoB with "Show Node Power" off
  const ranking = useMemo(() => (powerOn && model && view && power ? rank(model, view, power, prefs.metric, prefs.side) : null), [powerOn, model, view, power, prefs.metric, prefs.side]);
  const powerById = useMemo(() => new Map(power?.nodes.map((row) => [row.id, row])), [power]);
  const placeById = useMemo(() => new Map(ranking?.rows.map((entry, index) => [entry.node.id, index + 1])), [ranking]);

  const matches = useMemo(() => (model && view && search.trim() ? searchNodes(model, view, search) : null), [model, view, search]);

  const marked = hover?.id ?? listHover ?? focus;
  const marks = useMemo<Marks>(() => {
    const path = view && marked !== null && !view.alloc.has(marked) ? new Set(pathTo(view, marked)) : new Set<number>();
    return { hover: hover?.id ?? listHover, focus, path, search: matches ?? new Set(), top: ranking?.rows.slice(0, LABELLED).map((entry) => entry.node.id) ?? [] };
  }, [view, marked, hover?.id, listHover, focus, matches, ranking]);

  const focusNode = useCallback((id: number | null) => {
    setFocus(id);
    if (id !== null) canvas.current?.centerOn(id);
  }, []);

  // --- uptimes ---

  const uptimes = useMemo(() => sheet?.uptimes ?? [], [sheet]);
  /** The averaged numbers show in the Stats and Calcs panes: with both closed, nobody would see them. */
  const uptimeSeen = openPanes.has("stats") || openPanes.has("calcs");
  const weighKey = build && uptimes.length > 0 ? `${build.key}/${revision}/${JSON.stringify(uptimes.map((each) => [each.var, each.percent, each.spread]))}` : "";
  const weighedFor = useRef("");
  const uptimeTicket = useRef(0);

  useEffect(() => {
    if (!weighKey) {
      // An answer still on its way is for uptimes that are gone
      uptimeTicket.current += 1;
      weighedFor.current = "";
      setWeighed(null);
      setWeighing(false);
      setUptimeError(null);
      return;
    }
    // Runs for a new build, an edit or other uptimes, and for nothing else
    if (!uptimeSeen || weighKey === weighedFor.current) return;
    weighedFor.current = weighKey;
    const mine = ++uptimeTicket.current;
    setWeighing(true);
    setUptimeError(null);
    api.uptimeNumbers(mine).then((result) => {
      // An answer that a newer request has overtaken is dropped
      if (mine !== uptimeTicket.current) return;
      if (result) setWeighed({ key: weighKey, numbers: result.weighted });
      setWeighing(false);
    }, (error) => {
      if (mine === uptimeTicket.current) {
        setUptimeError(errorText(error));
        setWeighing(false);
      }
    });
  }, [weighKey, uptimeSeen]);

  /** The averaged numbers for the build as it is now; null while they are worked out. */
  const weighted = weighed && weighed.key === weighKey ? weighed.numbers : null;

  // --- what the hovered node would change ---

  /** What the engine has answered, for the build as it is now. */
  const previews = useRef(new Map<number, NodePreview>());
  const previewsFor = useRef(0);
  const [preview, setPreview] = useState<{ id: number; changes: NodePreview } | null>(null);

  useEffect(() => {
    previews.current.clear();
    previewsFor.current += 1;
    setPreview(null);
  }, [build?.key, revision]);

  const hoverId = hover?.id ?? null;
  useEffect(() => {
    if (hoverId === null || editing) return;
    const known = previews.current.get(hoverId);
    if (known) {
      setPreview({ id: hoverId, changes: known });
      return;
    }
    let stop = false;
    const asked = previewsFor.current;
    // Not for every node the pointer crosses on its way
    const timer = setTimeout(() => {
      api.previewNode(hoverId).then(
        (changes) => {
          if (asked === previewsFor.current) previews.current.set(hoverId, changes);
          if (!stop) setPreview({ id: hoverId, changes });
        },
        // PoB has no tooltip for some nodes, class starts among them
        () => undefined,
      );
    }, 80);
    return () => {
      stop = true;
      clearTimeout(timer);
    };
  }, [hoverId, editing, build?.key, revision]);

  const hovered = hover && model ? model.byId.get(hover.id) : undefined;
  const statLabel = build?.powerStats.find((entry) => entry.stat === prefs.stat)?.label ?? prefs.stat ?? "";
  const stageBox = stage.current?.getBoundingClientRect();

  return (
    // The game's pictures and fonts, in every window the panes are shown in
    <GameArtProvider windows={windows}>
    <div className="app">
      <TopBar
        status={status}
        name={build ? (dirty ? `${build.name} *` : build.name) : null}
        summary={summary}
        state={treeState}
        editing={changing}
        buildsOpen={buildsOpen || (!build && !loading && status.state === "ready")}
        builds={
          <BuildList
            status={status}
            list={manager.list}
            loggedIn={account.loggedIn}
            disabled={status.state !== "ready" || loading}
            onPickFile={pick}
            onImport={(code) => manager.replace(() => load(() => api.importCode(code), true))}
            onRefresh={refreshBuilds}
            onGrab={grabCharacter}
          />
        }
        character={summary && build && <CharacterBar summary={summary} busy={changing} ask={manager.ask} change={change} onProblem={setNotice} />}
        loggedIn={account.loggedIn}
        accountName={account.name}
        loggingIn={loggingIn}
        loggingOut={loggingOut}
        onLogin={login}
        onLogout={logout}
        onPlanner={() => setPlannerOpen(true)}
        onBuilds={setBuildsOpen}
        ui={ui}
        onUi={setUi}
        layout={build && ui === "new" ? { open: openPanes, onToggle: (pane) => workspace.current?.toggle(pane), onReset: () => workspace.current?.reset() } : null}
        onUndo={() => edit("undo")}
        onRedo={() => edit("redo")}
        onReset={() => edit("reset")}
        onSave={saveAs}
        onSaveFile={() => manager.save()}
      />
      {build && summary && treeState && sheet ? (
        <div className={ui === "pob" ? "body pob-on" : "body"}>
          <Workspace
            ref={workspace}
            // The list of the best nodes is node power: opening it turns power on, as PoB's power report needs it on
            onAdd={(pane) => pane === "power" && setPowerOn(true)}
            onOpen={setOpenPanes}
            onWindows={setWindows}
            onMoved={paneMoved}
            panes={{
              stats: { body: <Sidebar summary={summary} baseline={build.baseline} skills={sheet.skills} busy={changing} onMainSkill={setMainSkill} onSkillPart={setSkillPart} uptimes={uptimes} weighted={weighted} weighing={weighing} uptimeError={uptimeError} /> },
              gear: {
                aside: <span>Weapon set <strong>{roman(sheet.inventory.weaponSet)}</strong></span>,
                body:
                  gearView === "list" ? (
                    <GearList slots={sheet.slots} stock={sheet.stock} items={sheet.items} inventory={sheet.inventory} busy={changing} revision={revision} buildKey={build.key} onChange={change} held={held} onPlace={placeInGear} />
                  ) : (
                    <GearPane items={sheet.items} inventory={sheet.inventory} jewelSockets={jewelSockets} held={held} onPlace={placeInGear} onEdit={(item, from) => item.id !== undefined && openBench({ kind: "item", ref: { id: item.id } }, from)} />
                  ),
              },
              tree: {
                aside: (
                  <>
                    <span>Passives <strong className={treeState.points.used > treeState.points.max ? "over" : ""}>{treeState.points.used}</strong> / {treeState.points.max}</span>
                    <span>Ascendancy <strong className={treeState.points.ascendancyUsed > treeState.points.ascendancyMax ? "over" : ""}>{treeState.points.ascendancyUsed}</strong> / {treeState.points.ascendancyMax}</span>
                  </>
                ),
                body: (
                  <div className="stage" ref={stage}>
                    <TreeCanvas ref={canvas} model={model} view={view} ranking={ranking} marks={marks} fitKey={build.key} fitIds={buildNodes} onHover={setHover} onClick={clickNode} onProblem={setNotice} />
                    <TreeToolbar
                      treeSelector={<TreeSelector state={treeState} busy={changing} onSelect={setTreeSpec} />}
                      searchBox={searchBox}
                      search={search}
                      matches={matches ? matches.size : null}
                      attribute={attribute}
                      power={powerOn}
                      powerBusy={powerBusy}
                      list={openPanes.has("power")}
                      onSearch={setSearch}
                      onAttribute={setAttribute}
                      onPower={showPower}
                      onList={() => workspace.current?.toggle("power")}
                      onZoom={(factor) => canvas.current?.zoomBy(factor)}
                      onFitBuild={() => canvas.current?.fit(buildNodes, true)}
                      onFitTree={() => canvas.current?.fit(undefined, true)}
                    />
                    <Legend ranking={ranking} statLabel={statLabel} />
                    {hover && hovered && view && stageBox && (
                      <NodeTooltip
                        anchor={hover}
                        node={hovered}
                        allocated={view.alloc.has(hovered.id)}
                        points={view.reach.get(hovered.id)?.points}
                        row={powerById.get(hovered.id)}
                        ranking={ranking}
                        place={placeById.get(hovered.id)}
                        score={ranking?.rows[(placeById.get(hovered.id) ?? 0) - 1]?.score}
                        preview={preview?.id === hovered.id ? preview.changes : undefined}
                        bounds={{ width: stageBox.width, height: stageBox.height }}
                      />
                    )}
                  </div>
                ),
              },
              skills: {
                body:
                  skillsView === "list" ? (
                    <SkillsList skills={sheet.skills} options={sheet.gemOptions} summary={summary} busy={changing} revision={revision} buildKey={build.key} onMainSkill={setMainSkill} onChange={change} />
                  ) : (
                    <SkillsView skills={sheet.skills} summary={summary} busy={changing} onMainSkill={setMainSkill} onPickGem={pickGem} onChange={change} />
                  ),
              },
              power: {
                body: (
                  <PowerPanel
                    ranking={ranking}
                    power={power}
                    busy={powerBusy}
                    startingEngines={status.growing}
                    error={powerError}
                    uptimes={uptimes.length > 0}
                    stats={build.powerStats}
                    prefs={prefs}
                    onPrefs={(change) => setPrefs((current) => ({ ...current, ...change }))}
                    matches={matches}
                    focus={focus}
                    pointsLeft={treeState.points.max - treeState.points.used}
                    ascendancyPointsLeft={treeState.points.ascendancyMax - treeState.points.ascendancyUsed}
                    editing={changing}
                    onFocus={focusNode}
                    onHover={setListHover}
                    onAllocate={(id) => edit("alloc", id)}
                  />
                ),
              },
              calcs: { body: <CalcsView sections={sheet.calcs} uptimes={uptimes} weighted={weighted} weighing={weighing} uptimeError={uptimeError} /> },
              config: { body: <ConfigView sections={sheet.config} onSet={setConfig} uptimes={uptimes} onUptime={setUptime} /> },
              stash: {
                body: <StashPane buildKey={build.key} revision={revision} busy={changing} choices={stash} onChoices={stashChoices} held={held} onHold={setHeld} onChange={change} onOpenItem={openBench} />,
              },
            }}
          />
          {pobShown.current && <PobView shown={ui === "pob"} revision={revision} onEdited={pobEdited} onBuilds={() => setBuildsOpen(true)} />}
          {loading && <div className="veil"><span className="spinner" />Loading the build into every engine…</div>}
        </div>
      ) : (
        <div className="welcome">
          {status.state === "failed" ? (
            <>
              <h1>The engines didn't start</h1>
              <p className="bad">{status.error}</p>
              <p>This window needs to run from inside the Path of Building checkout it belongs to, or with <code>POB_ROOT</code> set to that folder.</p>
            </>
          ) : loading || status.state === "starting" ? (
            <p className="working"><span className="spinner" />{loading ? "Loading the build into every engine…" : "Starting Path of Building on every core…"}</p>
          ) : (
            <p>Open a build from the list, from a file, or from a build code or link.</p>
          )}
        </div>
      )}
      {done && !notice && (
        <div className="notice good" role="status">
          <span>{done}</span>
          <button className="ghost" onClick={() => setDone(null)} aria-label="Dismiss">✕</button>
        </div>
      )}
      {/* Not while another build loads: a pop-out's Skills pane still shows the old one */}
      {picker && build && summary && sheet && !loading && (
        <GemPicker key={picker.id} socket={picker.socket} win={picker.win} skills={sheet.skills} summary={summary} busy={changing} startingEngines={status.growing} uptimes={uptimes.length > 0} revision={revision} buildKey={build.key} onChange={change} onClose={closePicker} />
      )}
      {plannerOpen && build && summary && treeState && sheet && !loading && (
        <Planner buildKey={build.key} revision={revision} busy={changing} summary={summary} sheet={sheet} onChange={change} onClose={() => setPlannerOpen(false)} />
      )}
      {manager.dialogs}
      {bench && build && !loading && (
        <Workbench key={bench.id} start={bench.start} win={bench.win} generation={`${build.key}/${revision}`} busy={changing} onChange={change} onClose={closeBench} />
      )}
      {notice && (
        <div className="notice" role="alert">
          <span>{notice}</span>
          <button className="ghost" onClick={() => setNotice(null)} aria-label="Dismiss">✕</button>
        </div>
      )}
    </div>
    </GameArtProvider>
  );
}
