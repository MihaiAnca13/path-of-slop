import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type FocusEvent, type KeyboardEvent, type PointerEvent as ReactPointerEvent } from "react";
import { createPortal } from "react-dom";
import { api, errorText, uiArtPath, type Edited, type GemInfo, type GemLevel, type GemMeasure, type GemRankOptions, type GemSocket, type SkillGroup, type Summary } from "../api";
import { GameImg, holdPictures, UI_PICTURES, useGameArt } from "../gameart";
import { useCatalog } from "./gempicker/catalog";
import { GemList } from "./gempicker/GemList";
import { GemTip, type Anchor, type Line, type TipWords } from "./gempicker/GemTip";
import {
  ALL,
  CATEGORY_LABEL,
  CATEGORY_TITLE,
  EQUIPPED,
  candidatesOf,
  changeBlocks,
  figure,
  groupName,
  matcher,
  searchText,
  socketHolds,
  socketInfo,
  tierBlocks,
  verdicts,
  windowOrder,
  type Category,
  type SortMode,
  type TabKey,
} from "./gempicker/model";
import { useRanking, type RankRequest } from "./gempicker/ranking";

export interface GemPickerProps {
  /** The socket the picker chooses a gem for. */
  socket: GemSocket;
  /** The window it was asked for in, the main one or a pop-out: it opens there. */
  win: Window;
  skills: SkillGroup[];
  summary: Summary;
  /** A change is on its way to the engines. */
  busy: boolean;
  /** The other engines are starting for the ranking. */
  startingEngines: boolean;
  /** The build has uptimes: the ranking doesn't average over them, and says so. */
  uptimes?: boolean;
  /** Counts the changes made to the build since it was opened: a ranking made at another count is out of date. */
  revision: number;
  /** Changes with every build opened, also when the same file is opened again: what was kept for a build is its own. */
  buildKey: number;
  /** Sends one change to the engines (`() => api.setGem(...)`) and shows the build as it is afterwards; resolves to
   *  whether it went through. Undo takes it back. */
  onChange(action: () => Promise<Edited>): Promise<boolean>;
  onClose(): void;
}

/** The level gems are ranked and put in at; "current" is turned into the socket's own level, a number. */
type Level = Exclude<GemLevel, "current">;

const CATEGORIES: Category[] = ["active", "spirit", "support"];

/** What the picker remembers between openings: how the list is sorted, and whether unusable gems are hidden. */
const PREFS_KEY = "pob.gemPicker";
interface Prefs {
  sort: SortMode;
  hideUnusable: boolean;
}
function loadPrefs(): Prefs {
  try {
    const saved = JSON.parse(localStorage.getItem(PREFS_KEY) ?? "{}");
    return { sort: saved.sort === "change" ? "change" : "tier", hideUnusable: saved.hideUnusable === true };
  } catch {
    return { sort: "tier", hideUnusable: false };
  }
}

const NO_BLOCKS: ReturnType<typeof tierBlocks> = [];

const FOCUSABLE = "button:not([disabled]), input:not([disabled]), select:not([disabled]), [tabindex]:not([tabindex='-1'])";

/**
 * The gem picker, in the shape of the game's Gemcutting window (Skill Gems), with what each gem would change. A
 * modal dialog over the workspace of the window it was asked for in. It ranks the socket's gems once per change of
 * what is asked (kind, stat, level, measure, the build), and puts the gem clicked into the socket, then closes.
 */
export function GemPicker({ socket, win, skills, summary, busy, startingEngines, uptimes, revision, onChange, onClose, buildKey }: GemPickerProps) {
  const art = useGameArt();
  // The pictures a cell only needs once the pointer is over it, or the gem is the one in the socket, and the selected
  // tab's: loaded now, so that they don't pop in the first time they are drawn
  useEffect(() => {
    holdPictures([UI_PICTURES["gc-square-glow"], UI_PICTURES["gc-square-search"], UI_PICTURES["gc-selected"], UI_PICTURES["gc-tab-glow"], UI_PICTURES["gc-tab-on"], UI_PICTURES["gc-tab-all-on"], UI_PICTURES["gc-tab-on-glow"]].map((name) => art.ui(name)));
  }, [art]);
  const { catalog, error: catalogError } = useCatalog(String(buildKey));
  const info = useMemo(() => socketInfo(skills, socket.group, socket.slot), [skills, socket.group, socket.slot]);
  const byId = useMemo(() => new Map((catalog?.gems ?? []).map((gem) => [gem.id, gem])), [catalog]);

  // The socket as it was at opening. When the build changes under the picker (an undo, or a gem taken out in another
  // window) and the socket is gone or holds another gem now, the picker closes rather than aim at another socket.
  // Before the paint, so that a picker for a socket that doesn't exist never shows
  const holds = socketHolds(info, socket.slot);
  const heldAtOpening = useRef(holds);
  useLayoutEffect(() => {
    if (holds === null || holds !== heldAtOpening.current) onClose();
  }, [holds, onClose]);

  // The gem in the socket now, as the catalog knows it (a skill an item grants has no entry)
  const currentGem = info.current?.id ? byId.get(info.current.id) : undefined;
  const replacing = !!info.current;
  const currentSupport = !!info.current?.support;

  // --- what is asked: each starts at the socket's own and is the user's once changed ---

  const allowed: Category[] = info.newGroup ? ["active", "spirit"] : info.newSocket ? CATEGORIES : currentSupport ? ["support"] : ["active", "spirit"];
  // A new socket is for a support, unless its group has no skill gem (it was taken out): then for a skill
  const skillless = info.newSocket && !info.group?.gems.some((gem) => !gem.support);
  const defaultCategory: Category = currentSupport
    ? "support"
    : currentGem?.kind === "spirit"
      ? "spirit"
      : replacing || info.newGroup || skillless
        ? "active"
        : "support";
  const [chosenCategory, setCategory] = useState<Category | null>(null);
  const category = chosenCategory && allowed.includes(chosenCategory) ? chosenCategory : defaultCategory;

  // The level of the gem being replaced; for a new socket the group's skill's, for a new group the main skill's
  const levelGem = info.current && !info.current.support ? info.current : info.newGroup ? info.mainGem : info.group?.gems.find((gem) => !gem.support) ?? null;
  const defaultLevel: Level = levelGem?.level ?? "max";
  const [chosenLevel, setLevel] = useState<Level | null>(null);
  const level = chosenLevel ?? defaultLevel;

  const [chosenStat, setStat] = useState<string | null>(null);
  const stat = chosenStat ?? catalog?.stat ?? null;
  const statLabel = catalog?.stats.find((each) => each.stat === stat)?.label ?? stat ?? "DPS";

  // A socket of a group that isn't the main skill is measured by its own group, unless asked otherwise
  const measureChoice = !info.newGroup && !info.inMain;
  const [chosenMeasure, setMeasure] = useState<GemMeasure | null>(null);
  const measure: GemMeasure = measureChoice ? chosenMeasure ?? "group" : "main";

  const [prefs, setPrefs] = useState<Prefs>(loadPrefs);
  const changePrefs = useCallback((change: Partial<Prefs>) => {
    setPrefs((now) => {
      const next = { ...now, ...change };
      localStorage.setItem(PREFS_KEY, JSON.stringify(next));
      return next;
    });
  }, []);
  const [query, setQuery] = useState("");

  // --- the ranking ---

  const supportRanking = category === "support";
  const expectedKind = info.newGroup ? "new" : supportRanking ? "support" : "active";
  const request = useMemo<RankRequest | null>(() => {
    if (!catalog || !stat) return null;
    const options: GemRankOptions = { stat, measure };
    if (info.newSocket) options.kind = supportRanking ? "support" : "active";
    if (!supportRanking) options.level = level;
    const own = !info.newGroup && info.inMain && replacing && !currentSupport && measure === "main" ? { stat, level, measure: "main" as const } : null;
    return { key: JSON.stringify([revision, socket.group, socket.slot, options, !!own]), group: socket.group, slot: socket.slot, options, own };
  }, [catalog, stat, measure, info.newSocket, info.newGroup, info.inMain, supportRanking, level, replacing, currentSupport, revision, socket.group, socket.slot]);
  const { ranking, own, working, error: rankError } = useRanking(request);
  // A ranking of another kind of gem says nothing about these; one of another level or stat is shown dimmed until
  // the new one comes
  const power = ranking && ranking.power.kind === expectedKind ? ranking.power : null;
  const stale = !!power && ranking?.key !== request?.key;
  const ownPending = !!request?.own && !own && working;
  const found = useMemo(() => verdicts(power, own?.power ?? null, expectedKind === "active", ownPending), [power, own, expectedKind, ownPending]);

  // --- the gems: the kind, the tab, hidden ones, the search ---

  const candidates = useMemo(() => {
    const all = candidatesOf(catalog?.gems ?? [], category);
    if (!power) return all;
    const ranked = new Set(power.rows.map((row) => row.id));
    return all.filter((gem) => ranked.has(gem.id));
  }, [catalog, category, power]);
  const texts = useMemo(() => new Map((catalog?.gems ?? []).map((gem) => [gem.id, searchText(gem)])), [catalog]);
  const tabs = useMemo(() => windowOrder(art.tabs), [art.tabs]);
  const tabsOfGem = useCallback((gem: GemInfo) => art.tabsOf(gem.gameId).map((tab) => tab.id), [art]);
  const equipped = useMemo(() => new Set(skills.flatMap((group) => group.gems.map((gem) => gem.id ?? ""))), [skills]);

  const match = useMemo(() => matcher(query), [query]);
  const shownAtAll = useMemo(
    () => candidates.filter((gem) => (!prefs.hideUnusable || found.byId.get(gem.id)?.kind !== "unusable") && (!match || match(gem, texts.get(gem.id) ?? ""))),
    [candidates, prefs.hideUnusable, found, match, texts],
  );
  /** Per tab: how many of the kind it has, and how many of those are shown (the search's matches). */
  const tabCounts = useMemo(() => {
    const counts = new Map<TabKey, { has: number; shown: number }>();
    const add = (key: TabKey, field: "has" | "shown") => {
      const entry = counts.get(key) ?? { has: 0, shown: 0 };
      entry[field] += 1;
      counts.set(key, entry);
    };
    for (const gem of candidates) {
      for (const id of tabsOfGem(gem)) add(id, "has");
      if (equipped.has(gem.id)) add(EQUIPPED, "has");
      add(ALL, "has");
    }
    for (const gem of shownAtAll) {
      for (const id of tabsOfGem(gem)) add(id, "shown");
      if (equipped.has(gem.id)) add(EQUIPPED, "shown");
      add(ALL, "shown");
    }
    return counts;
  }, [candidates, shownAtAll, tabsOfGem, equipped]);

  // The tab of the gem being replaced (for a new socket: of the group's skill), when it has gems of this kind
  const tabGem = currentGem ?? (levelGem?.id ? byId.get(levelGem.id) : undefined);
  const defaultTab: TabKey = (tabGem && tabsOfGem(tabGem).find((id) => (tabCounts.get(id)?.has ?? 0) > 0)) ?? ALL;
  const [chosenTab, setTab] = useState<TabKey | null>(null);
  const tab = chosenTab && (chosenTab === ALL || chosenTab === EQUIPPED || tabs.some((each) => each.id === chosenTab)) ? chosenTab : defaultTab;

  const shown = useMemo(
    () => (tab === ALL ? shownAtAll : tab === EQUIPPED ? shownAtAll.filter((gem) => equipped.has(gem.id)) : shownAtAll.filter((gem) => tabsOfGem(gem).includes(tab))),
    [shownAtAll, tab, equipped, tabsOfGem],
  );

  const currentName = info.current?.name;
  const blocks = useMemo(
    () =>
      prefs.sort === "tier"
        ? tierBlocks(shown)
        : changeBlocks(shown, found, info.current?.id, {
            stat: statLabel,
            raises: info.newGroup ? "as a new skill group" : currentName ? `better than ${currentName} in its place` : "with it in the new socket",
            current: currentName,
          }),
    [prefs.sort, shown, found, info.current?.id, info.newGroup, statLabel, currentName],
  );

  const levelOf = useCallback(
    (gem: GemInfo) => (gem.kind === "support" ? "" : typeof level === "number" ? `Lv ${level}` : level === "max" && gem.maxLevel ? `Lv ${gem.maxLevel}` : ""),
    [level],
  );
  const currentLevel = info.current?.level && !info.current.support ? `Lv ${info.current.level}` : "";

  // --- putting a gem in ---

  const [putting, setPutting] = useState<string | null>(null);
  /** The gem that didn't go in, and the engines' reason. */
  const [failed, setFailed] = useState<{ name: string; reason: string | null } | null>(null);
  const alive = useRef(true);
  useEffect(() => {
    alive.current = true;
    return () => {
      alive.current = false;
    };
  }, []);
  // A click is aimed at the list as it shows: not while the build is changing (the socket's number may move), nor
  // while the figures shown are for another level, stat or measure than the one asked now (the gem would go in at the
  // new level beside a figure for the old one). Why, for the tooltip; null when a click goes through
  const held = busy ? "Wait: the build is changing." : stale ? "Wait for the new figures: these are for what was asked before." : null;
  const put = useCallback(
    async (gem: GemInfo) => {
      if (putting || held) return;
      const verdict = found.byId.get(gem.id);
      // The gem that is there already only changes when it would change level
      if (gem.id === info.current?.id && !(verdict && (verdict.kind === "up" || verdict.kind === "down"))) return;
      setPutting(gem.id);
      setFailed(null);
      const putLevel = gem.kind === "support" ? null : level;
      // The reason is shown in the picker too: the app's own message is in the main window, under this one
      const why = { text: null as string | null };
      const done = await onChange(() =>
        api.setGem(socket.group, socket.slot, gem.id, putLevel).catch((error: unknown) => {
          why.text = errorText(error);
          throw error;
        }),
      );
      if (!alive.current) return;
      if (done) onClose();
      else {
        setPutting(null);
        setFailed({ name: gem.name, reason: why.text });
      }
    },
    [putting, held, found, info.current?.id, level, onChange, socket.group, socket.slot, onClose],
  );

  // --- the window: focus, keys, the click outside ---

  const dialog = useRef<HTMLElement>(null);
  const scroller = useRef<HTMLDivElement>(null);
  const searchBox = useRef<HTMLInputElement>(null);
  useEffect(() => {
    const before = win.document.activeElement as HTMLElement | null;
    searchBox.current?.focus({ preventScroll: true });
    // Escape closes it wherever the focus is in its window
    const onKey = (event: globalThis.KeyboardEvent) => {
      if (event.key === "Escape") {
        event.stopPropagation();
        event.preventDefault();
        onClose();
      }
    };
    win.addEventListener("keydown", onKey, true);
    return () => {
      win.removeEventListener("keydown", onKey, true);
      before?.focus?.({ preventScroll: true });
    };
  }, [win, onClose]);

  const onKeyDown = (event: KeyboardEvent<HTMLElement>) => {
    // The app's shortcuts are for the window behind
    event.stopPropagation();
    const root = dialog.current;
    if (!root) return;
    const active = win.document.activeElement as HTMLElement | null;
    if (event.key === "Tab") {
      // The focus stays in the dialog
      const all = Array.from(root.querySelectorAll<HTMLElement>(FOCUSABLE));
      if (all.length === 0) return;
      const at = active ? all.indexOf(active) : -1;
      if (event.shiftKey && at <= 0) {
        event.preventDefault();
        all[all.length - 1].focus();
      } else if (!event.shiftKey && (at === all.length - 1 || at < 0)) {
        event.preventDefault();
        all[0].focus();
      }
      return;
    }
    // Arrows move between the gems
    const cell = active?.closest?.("[data-gem]") as HTMLElement | null;
    if (!cell || !scroller.current || !/^Arrow(Left|Right|Up|Down)$/.test(event.key)) return;
    const cells = Array.from(scroller.current.querySelectorAll<HTMLElement>("[data-gem]"));
    const at = cells.indexOf(cell);
    let next: HTMLElement | undefined;
    if (event.key === "ArrowLeft") next = cells[at - 1];
    else if (event.key === "ArrowRight") next = cells[at + 1];
    else {
      const here = cell.getBoundingClientRect();
      const down = event.key === "ArrowDown";
      const row = cells.filter((each) => {
        const box = each.getBoundingClientRect();
        return down ? box.top > here.top + 4 : box.top < here.top - 4;
      });
      if (row.length > 0) {
        const edge = down ? Math.min(...row.map((each) => each.getBoundingClientRect().top)) : Math.max(...row.map((each) => each.getBoundingClientRect().top));
        const middle = here.left + here.width / 2;
        next = row
          .filter((each) => Math.abs(each.getBoundingClientRect().top - edge) < 4)
          .sort((a, b) => Math.abs(a.getBoundingClientRect().left + a.offsetWidth / 2 - middle) - Math.abs(b.getBoundingClientRect().left + b.offsetWidth / 2 - middle))[0];
      }
    }
    if (next) {
      event.preventDefault();
      next.focus();
      next.scrollIntoView({ block: "nearest" });
    }
  };

  // --- the tooltip of the gem under the pointer (or with the keyboard's focus) ---

  const [anchor, setAnchor] = useState<Anchor | null>(null);
  const anchorFor = useCallback((cell: Element): Anchor | null => {
    const id = cell.getAttribute("data-gem");
    const box = dialog.current?.getBoundingClientRect();
    if (!id || !box) return null;
    const at = cell.getBoundingClientRect();
    return { id, left: at.left - box.left, right: at.right - box.left, top: at.top - box.top, bottom: at.bottom - box.top, width: box.width, height: box.height };
  }, []);
  const onPointerOver = (event: ReactPointerEvent<HTMLDivElement>) => {
    const cell = (event.target as Element).closest?.("[data-gem]");
    if (!cell) {
      if (anchor) setAnchor(null);
      return;
    }
    if (cell.getAttribute("data-gem") !== anchor?.id) setAnchor(anchorFor(cell));
  };
  const onFocusIn = (event: FocusEvent<HTMLDivElement>) => {
    const cell = (event.target as Element).closest?.("[data-gem]");
    if (cell?.matches(":focus-visible")) setAnchor(anchorFor(cell));
  };

  // Scrolling moves the cells from under a still pointer: its tooltip goes. The keyboard's stays with its cell
  const onScroll = () => {
    if (!anchor) return;
    const focused = win.document.activeElement;
    if (focused?.getAttribute("data-gem") === anchor.id && focused.matches(":focus-visible")) setAnchor(anchorFor(focused));
    else setAnchor(null);
  };

  const hoverGem = anchor ? byId.get(anchor.id) : undefined;
  const tipLevel: Level | null = !hoverGem || hoverGem.kind === "support" ? null : level;
  const tipKey = hoverGem ? JSON.stringify([revision, hoverGem.id, tipLevel]) : null;
  const tips = useRef(new Map<string, Line[] | null>());
  const [, setTipsCame] = useState(0);
  useEffect(() => {
    if (!tipKey || !hoverGem || tips.current.has(tipKey)) return;
    // Only for the gem the pointer stays on
    const timer = setTimeout(() => {
      api.gemTooltip(hoverGem.id, tipLevel).then(
        (answer) => answer.lines,
        () => null,
      ).then((lines) => {
        tips.current.set(tipKey, lines);
        if (alive.current) setTipsCame((count) => count + 1);
      });
    }, 120);
    return () => clearTimeout(timer);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [tipKey]);
  const tipLines = tipKey ? tips.current.get(tipKey) : undefined;

  const tipWords: TipWords = {
    stat: measure === "group" ? `${statLabel} of this group` : statLabel,
    current: info.current?.id ? { id: info.current.id, name: info.current.name, level: info.current.support ? undefined : info.current.level } : undefined,
    newSocket: info.newSocket,
    newGroup: info.newGroup,
    base: power?.base,
    level: typeof level === "number" ? `Lv ${level}` : level === "max" && hoverGem?.maxLevel ? `Lv ${hoverGem.maxLevel}` : "",
    at:
      typeof level === "number"
        ? `level ${level}`
        : level === "max"
          ? hoverGem?.maxLevel
            ? `level ${hoverGem.maxLevel}`
            : "its highest level"
          : `the level a level ${summary.level} character uses`,
  };

  // --- the first sight: the gem being replaced, in the middle of the list ---

  const scrolledTo = useRef(false);
  useLayoutEffect(() => {
    if (scrolledTo.current || !info.current?.id || !scroller.current) return;
    const cell = scroller.current.querySelector(`[data-gem="${CSS.escape(info.current.id)}"]`);
    if (!cell) return;
    scrolledTo.current = true;
    const list = scroller.current.getBoundingClientRect();
    const at = cell.getBoundingClientRect();
    scroller.current.scrollTop += at.top - list.top - (list.height - at.height) / 2;
  });

  // --- the words around the list ---

  const title = CATEGORY_TITLE[category];
  const where = info.newGroup ? null : info.inMain ? "main skill group" : `${groupName(info.group)} group`;
  const usable = shown.filter((gem) => {
    const kind = found.byId.get(gem.id)?.kind;
    return kind !== undefined && kind !== "unusable";
  }).length;
  const levelWords =
    supportRanking ? (measure === "group" ? `figures for ${groupName(info.group)}` : "figures for the main skill") : typeof level === "number" ? `figures at gem level ${level}` : level === "max" ? "figures at each gem’s highest level" : `figures at the levels a level ${summary.level} character uses`;
  const matchedTabs = match ? tabs.filter((each) => (tabCounts.get(each.id)?.shown ?? 0) > 0).length : 0;
  /** The engines refused this socket (a skill an item grants, say): its gems can't be put in either. */
  const refused = !!rankError && !power;
  const status = busy ? "the build is changing…" : working || (!power && !rankError) ? (startingEngines ? "starting the engines…" : "working out the figures…") : refused ? "no figures" : null;
  const levelChoices = useMemo(() => {
    const top = Math.max(20, typeof level === "number" ? level : 0, info.current?.level ?? 0);
    return Array.from({ length: top }, (_, index) => top - index);
  }, [level, info.current?.level]);

  const pickTab = (key: TabKey) => {
    setTab(key);
    scroller.current?.scrollTo({ top: 0 });
  };

  const tabButton = (key: TabKey, label: string, icon: string | null, extra: string) => {
    const counts = tabCounts.get(key);
    const has = counts?.has ?? 0;
    const matches = match ? counts?.shown ?? 0 : 0;
    const classes = ["gc-tab", extra];
    if (tab === key) classes.push("is-on");
    if (has === 0) classes.push("is-empty");
    if (matches > 0) classes.push("is-match");
    return (
      <button key={key} type="button" className={classes.join(" ")} aria-pressed={tab === key} onClick={() => pickTab(key)} title={has === 0 ? `${label}: no ${CATEGORY_LABEL[category].toLowerCase()} gems here` : undefined}>
        {icon !== null ? <GameImg path={icon || null} /> : <span />}
        <span className="gc-tab-name">{label}</span>
        <span className="n">{matches > 0 ? matches : ""}</span>
      </button>
    );
  };

  const empty =
    catalogError ? (
      <p className="gc-msg bad">The list of gems couldn&rsquo;t be read: {catalogError}</p>
    ) : !catalog ? (
      <p className="gc-msg">Reading the gems PoB knows&hellip;</p>
    ) : shown.length > 0 ? null : match && (tabCounts.get(ALL)?.shown ?? 0) > 0 && tab !== ALL ? (
      <p className="gc-msg">
        Nothing on this tab matches &ldquo;{query.trim()}&rdquo;.{" "}
        <button type="button" className="g-btn" onClick={() => pickTab(ALL)}>
          Show the {tabCounts.get(ALL)?.shown} in All Gems
        </button>
      </p>
    ) : match ? (
      <p className="gc-msg">No {CATEGORY_LABEL[category].toLowerCase()} gem matches &ldquo;{query.trim()}&rdquo;.</p>
    ) : (tabCounts.get(tab)?.has ?? 0) === 0 ? (
      <p className="gc-msg">The game has no {CATEGORY_LABEL[category].toLowerCase()} gems on this tab{tab === EQUIPPED ? " in this build" : " yet"}.</p>
    ) : (
      <p className="gc-msg">Every gem here is hidden: none of them can be used here.</p>
    );

  return createPortal(
    <div
      className="gc-backdrop"
      onPointerDown={(event) => {
        if (event.target === event.currentTarget) onClose();
      }}
    >
      <section ref={dialog} className="gc" role="dialog" aria-modal="true" aria-labelledby="gc-title" tabIndex={-1} onKeyDown={onKeyDown}>
        <header className="gc-title">
          <div className="gc-title-m">
            <h1 id="gc-title">{title}</h1>
            <span className="for">
              {info.current ? (
                <>
                  for <b>{info.current.name}</b>
                  {where ? `, ${where}` : ""}
                </>
              ) : info.newGroup ? (
                "for a new skill group"
              ) : (
                `for a new socket, ${where}`
              )}
            </span>
            <button type="button" className="gc-close" aria-label="Close" title="Close (Esc)" onClick={onClose}>
              <svg width="12" height="12" viewBox="0 0 12 12" aria-hidden="true">
                <path d="M1 1l10 10M11 1L1 11" stroke="currentColor" strokeWidth="1.6" />
              </svg>
            </button>
          </div>
        </header>
        <div className="gc-main">
          <nav className="gc-tabs" aria-label="Gem tabs">
            {tabs.map((each) => tabButton(each.id, each.name, each.icon ? uiArtPath(each.icon) : "", ""))}
            {tabs.length > 0 && <span className="gc-tabs-divider" />}
            {tabButton(EQUIPPED, "Equipped Gems", null, "equipped")}
            {tabButton(ALL, "All Gems", null, "all")}
          </nav>
          <div className={`gc-list${stale || busy || (working && !power) ? " is-working" : ""}${held ? " is-held" : ""}`}>
            <div className="gc-bar">
              <span className="gc-cats" role="group" aria-label="Kind of gem">
                {CATEGORIES.map((each) => (
                  <button
                    key={each}
                    type="button"
                    className={`g-btn${category === each ? " is-on" : ""}`}
                    aria-pressed={category === each}
                    disabled={!allowed.includes(each)}
                    title={allowed.includes(each) ? undefined : `A ${CATEGORY_LABEL[each].toLowerCase()} gem can't go in this socket`}
                    onClick={() => {
                      setCategory(each);
                      setTab(null);
                      scroller.current?.scrollTo({ top: 0 });
                    }}
                  >
                    {CATEGORY_LABEL[each]}
                  </button>
                ))}
              </span>
              <span className="gap" />
              <label className="chk">
                <input type="checkbox" checked={prefs.hideUnusable} onChange={(event) => changePrefs({ hideUnusable: event.target.checked })} />
                <i aria-hidden="true" />
                Hide unusable
              </label>
              {!supportRanking && (
                <label>
                  Level
                  <span className="select">
                    <select
                      value={String(level)}
                      title="The gem level every gem is worked out at, and put in at"
                      onChange={(event) => {
                        const value = event.target.value;
                        setLevel(value === "max" || value === "character" ? value : Number(value));
                      }}
                    >
                      <option value="max">Max</option>
                      <option value="character">Char.</option>
                      {levelChoices.map((each) => (
                        <option key={each} value={each}>
                          {each}
                        </option>
                      ))}
                    </select>
                  </span>
                  {currentLevel && <small className="g-hint">in socket: {info.current?.level}</small>}
                </label>
              )}
              <label>
                Rank by
                <span className="select">
                  <select value={stat ?? ""} onChange={(event) => setStat(event.target.value)} disabled={!catalog}>
                    {(catalog?.stats ?? []).map((each) => (
                      <option key={each.stat} value={each.stat}>
                        {each.label}
                      </option>
                    ))}
                  </select>
                </span>
              </label>
              {measureChoice && (
                <label>
                  of
                  <span className="select">
                    <select value={measure} onChange={(event) => setMeasure(event.target.value as GemMeasure)} title="Whose figure: this group's own, as if it were the main skill, or the main skill's">
                      <option value="group">this group</option>
                      <option value="main">main skill</option>
                    </select>
                  </span>
                </label>
              )}
              <span className="gc-sort">
                Sort
                <span className="seg" role="group" aria-label="Sort">
                  <button type="button" className={`g-btn${prefs.sort === "tier" ? " is-on" : ""}`} aria-pressed={prefs.sort === "tier"} onClick={() => changePrefs({ sort: "tier" })}>
                    Tier
                  </button>
                  <button type="button" className={`g-btn${prefs.sort === "change" ? " is-on" : ""}`} aria-pressed={prefs.sort === "change"} onClick={() => changePrefs({ sort: "change" })}>
                    Change
                  </button>
                </span>
              </span>
            </div>
            <div
              ref={scroller}
              className="gc-scroll"
              aria-busy={!!held}
              onPointerOver={onPointerOver}
              onPointerLeave={() => setAnchor(null)}
              onFocus={onFocusIn}
              onBlur={() => setAnchor(null)}
              onScroll={onScroll}
              onClick={(event) => {
                const cell = (event.target as Element).closest?.("[data-gem]");
                const gem = cell ? byId.get(cell.getAttribute("data-gem") ?? "") : undefined;
                if (gem) put(gem);
              }}
            >
              {failed && (
                <p className="gc-msg bad" role="alert">
                  {failed.name} didn&rsquo;t go in{failed.reason ? `: ${failed.reason}` : "."}
                </p>
              )}
              {rankError && <p className="gc-msg bad">The engines couldn&rsquo;t rank the gems for this socket: {rankError}</p>}
              {!refused && empty}
              <GemList blocks={refused ? NO_BLOCKS : blocks} found={found} currentId={info.current?.id} currentLevel={currentLevel} levelOf={levelOf} sort={prefs.sort} putting={putting} />
            </div>
            <div className="gc-foot">
              <span className="sum">
                <b>{shown.length}</b> gems &middot; <b>{power ? usable : "–"}</b> usable
                {power?.base !== undefined && (
                  <>
                    {" "}
                    &middot; now <b>{figure(power.base)}</b>
                  </>
                )}
                {uptimes && <span title="Gem rankings are worked out for the options as set in Configuration"> &middot; not averaged over uptimes</span>}
              </span>
              <div className="gc-search">
                <input
                  ref={searchBox}
                  className="q"
                  type="search"
                  value={query}
                  placeholder={"Type keywords here\u2026"}
                  aria-label="Search the gems: words of a name or a tag; :fire for the tag"
                  spellCheck={false}
                  onChange={(event) => setQuery(event.target.value)}
                />
                {query && (
                  <button
                    type="button"
                    className="x"
                    aria-label="Clear the search"
                    onClick={() => {
                      setQuery("");
                      searchBox.current?.focus();
                    }}
                  >
                    &times;
                  </button>
                )}
              </div>
              <span className="count">
                {status ?? (
                  <>
                    {match ? `${matchedTabs} tab${matchedTabs === 1 ? "" : "s"} · ` : ""}
                    {levelWords}
                  </>
                )}
              </span>
            </div>
          </div>
        </div>
        {anchor && hoverGem && (
          <GemTip gem={hoverGem} verdict={found.byId.get(hoverGem.id)} anchor={anchor} words={tipWords} lines={tipLines} putting={putting === hoverGem.id} held={held} />
        )}
      </section>
    </div>,
    win.document.body,
  );
}
