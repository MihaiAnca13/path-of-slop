// The Stash pane: the build's items, PoB's uniques and rare templates, and the items shared between builds, in the
// game's stash tabs, a row for each item. The pointer on an item shows PoB's tooltip
// for it with what equipping it would change; an item is equipped by picking it up and clicking a lit slot of the Gear
// pane, by dragging it there, or with Ctrl+click as in PoB (Ctrl+Shift+click: the second ring slot).
// The lists and choices: stash/model.ts; the rows: stash/StashCells.tsx; the look: look/stash.css.

import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type Dispatch, type DragEvent, type MouseEvent, type SetStateAction } from "react";
import { createPortal } from "react-dom";
import { api, errorText, type Edited, type ItemDb, type ItemRef, type ItemSlot, type ItemTip, type SharedItem } from "../api";
import { holdPictures, UI_PICTURES, useGameArt } from "../gameart";
import type { BenchStart } from "./bench/model";
import { ItemTooltip } from "./gear/ItemTooltip";
import { placeTip } from "./GearPane";
import { StashRows, type Acts, type Entry } from "./stash/StashCells";
import { DRAG_TYPE, fetchTip, STASH_TABS, useBuildItems, useCatalog, useDbList, useItemTip, useSharedItems, useUniquePower, type DbChoice, type HeldItem, type StashChoices } from "./stash/model";

export interface StashPaneProps {
  buildKey: number;
  /** Counts the build's edits: the lists and tooltips are asked again after each. */
  revision: number;
  /** An edit is on its way: no other may start. */
  busy: boolean;
  choices: StashChoices;
  onChoices(change: Partial<StashChoices>): void;
  held: HeldItem | null;
  onHold: Dispatch<SetStateAction<HeldItem | null>>;
  onChange(action: () => Promise<Edited>): Promise<boolean>;
  /** Opens the item viewer: to craft an item, make one from its text, or change one. */
  onOpenItem?(start: BenchStart, from: Element): void;
}

/** The words PoB's filter boxes don't say themselves. */
const FILTER_NAMES: Record<string, string> = {
  slot: "Slot",
  type: "Type",
  league: "League",
  requirement: "Requirements",
  obtainable: "Source",
  searchMode: "Search in",
};

/** The item under the pointer while it is over the pane, in the game's tooltip beside the pane. */
function StashTip({ entry, tip, anchor, pane }: { entry: Entry; tip: ItemTip | null | undefined; anchor: Element; pane: HTMLElement }) {
  const box = useRef<HTMLDivElement>(null);
  const [at, setAt] = useState<{ left: number; top: number; maxHeight: number } | null>(null);
  const doc = pane.ownerDocument;
  useLayoutEffect(() => {
    const win = doc.defaultView;
    if (box.current && win) setAt(placeTip(box.current, anchor, pane, null, win));
  }, [tip, anchor, pane, doc]);
  // The tooltip draws an item of the Gear pane: what it needs of one, without a slot
  const item: ItemSlot = { ...entry.item, slot: "", label: "", active: true, lines: tip?.lines ?? [] };
  return createPortal(
    <ItemTooltip
      ref={box}
      item={item}
      className={`tt-float g-float st-tip${tip === undefined ? " is-waiting" : ""}`}
      style={at ? { left: at.left, top: at.top, maxHeight: at.maxHeight } : { left: 0, top: 0, visibility: "hidden" }}
    />,
    doc.body,
  );
}

interface TabProps {
  generation: string;
  acts: Acts;
  held: string | null;
  pointed: string | null;
  busy: boolean;
  onChange(action: () => Promise<Edited>): Promise<boolean>;
  onScroll(): void;
}

/** The build's items, with the buttons of PoB's list of them. */
function BuildTab({ loadout, onLoadout, generation, acts, held, pointed, busy, onChange, onScroll, onOpenItem }: TabProps & { loadout: number; onLoadout(loadout: number): void; onOpenItem?(start: BenchStart, from: Element): void }) {
  const { data, error } = useBuildItems(loadout, generation);
  const [askAll, setAskAll] = useState(false);
  // In state, not a ref: the rows follow its scrolling once it is in the page
  const [scroller, setScroller] = useState<HTMLDivElement | null>(null);
  const entries = useMemo<Entry[]>(
    () =>
      (data?.items ?? []).map((item) => ({
        ref: { id: item.id },
        key: `id:${item.id}`,
        item,
        from: "build",
        note: item.equipped ? `equipped in ${item.equipped}` : item.unused ? "unused" : undefined,
        state: item.equipped ? " is-equipped" : item.unused ? " is-unused" : "",
      })),
    [data],
  );
  const shown = data?.loadout ?? loadout;
  useEffect(() => setAskAll(false), [generation]);
  return (
    <>
      <div className={onOpenItem && !askAll ? "st-bar has-make" : "st-bar"}>
        <select aria-label="Loadout" value={shown} onChange={(event) => onLoadout(Number(event.target.value))}>
          {(data?.loadouts ?? ["Any Loadout"]).map((label, index) => (
            <option key={index} value={index + 1}>
              {label}
            </option>
          ))}
        </select>
        <span className="st-count">
          {entries.length} {entries.length === 1 ? "item" : "items"}
        </span>
        {onOpenItem && !askAll && (
          <>
            {/* Its own group, so that a narrow pane puts it on a line with the count (see stash.css) */}
            <span className="st-make">
              <button type="button" className="g-btn" title="PoB's Craft item: a base, then its modifiers" onClick={(event) => onOpenItem({ kind: "craft" }, event.currentTarget)}>
                Craft item…
              </button>
              <button type="button" className="g-btn" title="PoB's Create custom: an item from its text, as the game copies it with Ctrl+C (Ctrl+V anywhere does the same)" onClick={(event) => onOpenItem({ kind: "text" }, event.currentTarget)}>
                Create custom…
              </button>
            </span>
            <span className="st-break" />
          </>
        )}
        <span className="st-btns">
        {askAll ? (
          <span className="st-ask" role="group" aria-label="Delete every item?">
            Delete every item?
            <button type="button" className="g-btn" disabled={busy} onClick={() => onChange(() => api.deleteItems({ all: true })).then(() => setAskAll(false))}>
              Delete all
            </button>
            <button type="button" className="g-btn" onClick={() => setAskAll(false)}>
              Keep
            </button>
          </span>
        ) : (
          <>
            <button type="button" className="g-btn" disabled={busy || entries.length === 0} title="Sort as PoB does: by slot, the equipped first, then by name" onClick={() => onChange(() => api.sortItems())}>
              Sort
            </button>
            <button type="button" className="g-btn" disabled={busy || entries.length === 0} title="Delete the items no item set or tree uses" onClick={() => onChange(() => api.deleteItems({ unused: true }))}>
              Del Unused
            </button>
            <button type="button" className="g-btn" disabled={busy || entries.length === 0} onClick={() => setAskAll(true)}>
              Del All
            </button>
          </>
        )}
        </span>
      </div>
      {error && <p className="st-error">{error}</p>}
      <div className="st-body" ref={setScroller} onScroll={onScroll}>
        <StashRows entries={entries} acts={acts} held={held} pointed={pointed} scroller={scroller} empty={data ? (loadout === 1 ? "This build has no items." : "No items here.") : "…"} />
      </div>
    </>
  );
}

/** One of PoB's lists to pick from, with its filters, its search and, for the uniques, its sort by a stat. */
function DbTab({ db, choice, onChoice, generation, acts, held, pointed, onScroll }: Omit<TabProps, "busy" | "onChange"> & { db: ItemDb; choice: DbChoice; onChoice(choice: DbChoice): void }) {
  const catalog = useCatalog(db);
  const list = useDbList(db, choice, generation);
  // In state, not a ref: the rows follow its scrolling once it is in the page
  const [scroller, setScroller] = useState<HTMLDivElement | null>(null);
  const sorts = list.data?.sorts;
  const stat = choice.sort > 0 ? (sorts?.[choice.sort]?.stat ?? null) : null;
  const power = useUniquePower(stat ? (list.data?.names ?? null) : null, stat, generation);
  const ranked = stat && power.data?.stat === stat ? power.data : null;

  const order = useMemo(() => {
    const names = list.data?.names ?? [];
    if (!ranked) return names;
    const wanted = new Set(names);
    const first = ranked.rows.filter((row) => wanted.has(row.name)).map((row) => row.name);
    const seen = new Set(first);
    return [...first, ...names.filter((name) => !seen.has(name))];
  }, [list.data, ranked]);
  const values = useMemo(() => (ranked ? new Map(ranked.rows.map((row) => [row.name, row.value])) : undefined), [ranked]);
  const entries = useMemo<Entry[]>(
    () =>
      order.flatMap((name) => {
        const item = catalog.data?.get(name);
        return item ? [{ ref: { db, name }, key: `${db}:${name}`, item, from: db }] : [];
      }),
    [order, catalog.data, db],
  );

  // A new filter or sort starts at the top
  useEffect(() => {
    scroller?.scrollTo({ top: 0 });
  }, [scroller, db, JSON.stringify(choice.filters), choice.search, choice.sort]);

  const filters = list.data?.filters ?? [];
  const box = (name: string) => {
    const filter = filters.find((each) => each.name === name);
    if (!filter) return null;
    return (
      <select key={name} aria-label={FILTER_NAMES[name] ?? name} title={FILTER_NAMES[name]} value={choice.filters[name] ?? 1} onChange={(event) => onChoice({ ...choice, filters: { ...choice.filters, [name]: Number(event.target.value) } })}>
        {filter.choices.map((label, index) => (
          <option key={index} value={index + 1}>
            {label}
          </option>
        ))}
      </select>
    );
  };
  const total = catalog.data?.size;
  return (
    <>
      <div className="st-bar st-filters">
        {filters.filter((filter) => filter.name !== "searchMode").map((filter) => box(filter.name))}
        {sorts && (
          <select aria-label="Sort by" title="Sort by" value={choice.sort} onChange={(event) => onChoice({ ...choice, sort: Number(event.target.value) })}>
            {sorts.map((sort, index) => (
              <option key={index} value={index}>
                {sort.label}
              </option>
            ))}
          </select>
        )}
      </div>
      <div className="st-bar st-search">
        <input type="search" className="st-find" placeholder={db === "unique" ? "Search the uniques" : "Search the templates"} aria-label="Search" value={choice.search} spellCheck={false} onChange={(event) => onChoice({ ...choice, search: event.target.value })} />
        {box("searchMode")}
        <span className="st-count">
          {power.busy ? <span className="st-wait">sorting…</span> : null}
          {list.data ? `${entries.length}${total ? ` of ${total}` : ""}` : "…"}
        </span>
      </div>
      {(list.error || catalog.error || power.error) && <p className="st-error">{list.error ?? catalog.error ?? power.error}</p>}
      <div className="st-body" ref={setScroller} onScroll={onScroll}>
        <StashRows entries={entries} acts={acts} values={values} valueTitle={ranked && stat ? `The build's ${sorts?.[choice.sort]?.label.replace(/^Sort by /, "") ?? stat} with this item, in the slot it does best in` : undefined} held={held} pointed={pointed} scroller={scroller} empty={list.data ? "Nothing matches these filters." : "…"} />
      </div>
    </>
  );
}

/** The items shared between builds, from PoB's Settings.xml. */
function SharedTab({ version, acts, held, pointed, onScroll }: Omit<TabProps, "busy" | "onChange" | "generation"> & { version: number }) {
  const { data, error } = useSharedItems(version);
  // In state, not a ref: the rows follow its scrolling once it is in the page
  const [scroller, setScroller] = useState<HTMLDivElement | null>(null);
  const entries = useMemo<Entry[]>(
    () =>
      (data?.items ?? []).map((item) => ({
        ref: { raw: item.raw },
        key: `shared:${item.index}`,
        item,
        from: "shared",
        note: item.known ? undefined : "PoB doesn't know its base",
      })),
    [data],
  );
  return (
    <>
      <div className="st-bar">
        <span className="st-count" title={data?.file}>
          {entries.length} shared {entries.length === 1 ? "item" : "items"}
        </span>
        <span className="st-gap" />
        <span className="st-note" title="PoB's own window keeps its list while it runs and writes it when it closes: share items while it is closed.">
          in PoB's settings
        </span>
      </div>
      {error && <p className="st-error">{error}</p>}
      <div className="st-body" ref={setScroller} onScroll={onScroll}>
        <StashRows entries={entries} acts={acts} held={held} pointed={pointed} scroller={scroller} empty={data ? "No shared items yet. Pick an item up in another tab and share it." : "…"} />
      </div>
    </>
  );
}

/** What can be done with the item picked up, and how to put it in. */
function HeldBar({ held, busy, onEquip, onAdd, onShare, onDelete, onPutDown, onEdit }: { held: HeldItem; busy: boolean; onEquip(): void; onAdd(): void; onShare(): void; onDelete(): void; onPutDown(): void; onEdit?(from: Element): void }) {
  const name = held.item.title ?? held.item.name;
  const slots = held.slots;
  const hint = slots === null ? "…" : slots.length > 0 ? "Click a lit slot in the Gear pane, or drag the item there" : "No slot takes it now";
  return (
    <div className="st-held" role="group" aria-label={`Holding ${name}. ${hint}`}>
      <p title={hint}>
        <span className="lbl">Holding</span> <b className={`r-${(held.item.rarity ?? "normal").toLowerCase()}`}>{name}</b>
        {slots !== null && slots.length === 0 && <span className="st-hint"> · no slot takes it now</span>}
      </p>
      <div className="st-acts">
        <button type="button" className="g-btn" disabled={busy} title="Where PoB's Ctrl+click puts it" onClick={onEquip}>
          Equip
        </button>
        {held.from !== "build" && (
          <button type="button" className="g-btn" disabled={busy} title="A copy into the build's items, not equipped" onClick={onAdd}>
            Add to build
          </button>
        )}
        {onEdit && (
          <button type="button" className="g-btn" title={held.from === "build" ? "Open it in the item viewer to change it" : "Open a copy in the item viewer, to change before adding it"} onClick={(event) => onEdit(event.currentTarget)}>
            Edit…
          </button>
        )}
        {held.from !== "shared" && (
          <button type="button" className="g-btn" title="A copy into the items shared between builds" onClick={onShare}>
            Share
          </button>
        )}
        {(held.from === "build" || held.from === "shared") && (
          <button type="button" className="g-btn" disabled={busy && held.from === "build"} onClick={onDelete}>
            Delete
          </button>
        )}
        <button type="button" className="g-btn" onClick={onPutDown}>
          Put down
        </button>
      </div>
    </div>
  );
}

export function StashPane({ buildKey, revision, busy, choices, onChoices, held, onHold, onChange, onOpenItem }: StashPaneProps) {
  const art = useGameArt();
  // The pictures a row or tab needs only on hover, or once it is picked: loaded when the pane opens
  useEffect(() => {
    holdPictures(["sel-tl", "sel-tr", "sel-bl", "sel-br", "button-hover", "button-on", "stash-tab-l", "stash-tab-m", "stash-tab-r", "cell"].map((name) => art.ui(UI_PICTURES[name as keyof typeof UI_PICTURES])));
  }, [art]);

  const generation = `${buildKey}/${revision}`;
  const [pane, setPane] = useState<HTMLDivElement | null>(null);
  const [pointed, setPointed] = useState<{ entry: Entry; at: Element } | null>(null);
  const tip = useItemTip(pointed?.entry.ref ?? null, generation);
  const [message, setMessage] = useState<{ text: string; bad: boolean } | null>(null);
  const [sharedVersion, setSharedVersion] = useState(0);

  useEffect(() => {
    if (!message) return;
    const timer = setTimeout(() => setMessage(null), message.bad ? 8000 : 3000);
    return () => clearTimeout(timer);
  }, [message]);

  const hold = useCallback(
    (entry: Entry, dragging: boolean) => {
      onHold({ ref: entry.ref, key: entry.key, item: entry.item, from: entry.from, slots: null, dragging });
      fetchTip(entry.ref, generation).then((found) => onHold((now) => (now && now.key === entry.key ? { ...now, slots: found?.slots ?? [] } : now)));
    },
    [onHold, generation],
  );

  // After an edit the held item may go in other slots, or be gone
  const heldNow = useRef(held);
  heldNow.current = held;
  useEffect(() => {
    const now = heldNow.current;
    if (!now) return;
    fetchTip(now.ref, generation).then((found) => onHold((current) => (current?.key !== now.key ? current : found ? { ...current, slots: found.slots } : null)));
  }, [generation, onHold]);

  const equip = useCallback((ref: ItemRef, slot: string | null, second: boolean) => onChange(() => api.equipItem(ref, slot, second)), [onChange]);

  // The rows' handlers are made once (the rows are memoised) and call the latest of these
  const latest = useRef({ hold, equip, busy, held });
  latest.current = { hold, equip, busy, held };
  const acts = useMemo<Acts>(
    () => ({
      point: (entry, at) => setPointed(entry && at ? { entry, at } : null),
      click: (entry, event: MouseEvent) => {
        const now = latest.current;
        if (event.ctrlKey || event.metaKey) {
          // PoB's Ctrl+click: into the item's slot, with Shift the second one
          if (!now.busy) now.equip(entry.ref, null, event.shiftKey);
          return;
        }
        if (now.held?.key === entry.key) onHold(null);
        else now.hold(entry, false);
      },
      dragStart: (entry, event: DragEvent) => {
        event.dataTransfer.setData(DRAG_TYPE, entry.key);
        event.dataTransfer.effectAllowed = "copy";
        setPointed(null);
        latest.current.hold(entry, true);
      },
      dragEnd: () => onHold((now) => (now?.dragging ? null : now)),
    }),
    [onHold],
  );
  const unpoint = useCallback(() => setPointed(null), []);

  const say = (text: string, bad = false) => setMessage({ text, bad });
  const heldActs = held && {
    onEquip: () => equip(held.ref, null, false),
    onAdd: () => onChange(() => api.addItem(held.ref)).then((done) => done && say(`${held.item.title ?? held.item.name} is in the build's items.`)),
    onShare: () =>
      api.shareItem(held.ref).then(
        () => {
          setSharedVersion((count) => count + 1);
          say(`${held.item.title ?? held.item.name} is shared.`);
        },
        (error) => say(errorText(error), true),
      ),
    onDelete: () => {
      onHold(null);
      if (held.from === "build" && "id" in held.ref) {
        const id = held.ref.id;
        onChange(() => api.deleteItems({ id }));
      } else if (held.from === "shared") {
        const item = held.item as SharedItem;
        api.unshareItem(item.index, item.raw).then(
          () => setSharedVersion((count) => count + 1),
          (error) => say(errorText(error), true),
        );
      }
    },
    onPutDown: () => onHold(null),
    onEdit: onOpenItem
      ? (from: Element) => {
          onHold(null);
          onOpenItem({ kind: "item", ref: held.ref }, from);
        }
      : undefined,
  };

  const tab = choices.tab;
  const tabProps = { generation, acts, held: held?.key ?? null, pointed: pointed?.entry.key ?? null, busy, onChange, onScroll: unpoint };
  return (
    <div
      ref={setPane}
      className="g-stash"
      onKeyDown={(event) => {
        if (event.key === "Escape" && held) onHold(null);
      }}
    >
      <div className="st-tabs" role="tablist" aria-label="Stash tabs">
        {STASH_TABS.map((each) => (
          <button
            key={each.id}
            type="button"
            role="tab"
            aria-selected={tab === each.id}
            className={`st-tab${tab === each.id ? " is-on" : ""}`}
            title={each.title}
            onClick={() => {
              setPointed(null);
              onChoices({ tab: each.id });
            }}
          >
            <span>{each.label}</span>
          </button>
        ))}
      </div>
      <div className="st-panel" role="tabpanel">
        {tab === "build" && <BuildTab {...tabProps} loadout={choices.loadout} onLoadout={(loadout) => onChoices({ loadout })} onOpenItem={onOpenItem} />}
        {(tab === "unique" || tab === "rare") && <DbTab key={tab} {...tabProps} db={tab} choice={choices[tab]} onChoice={(choice) => onChoices({ [tab]: choice })} />}
        {tab === "shared" && <SharedTab {...tabProps} version={sharedVersion} />}
        {held && heldActs && <HeldBar held={held} busy={busy} {...heldActs} />}
        {message && (
          <p className={`st-message${message.bad ? " is-bad" : ""}`} role={message.bad ? "alert" : "status"}>
            {message.text}
          </p>
        )}
      </div>
      {pointed && pane && pointed.at.isConnected && <StashTip entry={pointed.entry} tip={tip} anchor={pointed.at} pane={pane} />}
    </div>
  );
}

/** For the app: equips the held item into a slot of the Gear pane. */
export function placeHeld(held: HeldItem, slot: string): () => Promise<Edited> {
  return () => api.equipItem(held.ref, slot, false);
}

