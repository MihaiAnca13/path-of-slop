// The item viewer: PoB's Items tab viewer and its windows, in a window of the game's look over the app. An item is
// crafted ("Craft item..."), made from its text ("Create custom...", or Ctrl+V with an item copied in the game),
// or opened from a list to be changed (the build's items, the uniques, the templates, the shared items). Its
// controls are on the left, as PoB lays them out; its tooltip on the right, with what equipping it in each slot
// would change, and its lines PoB can't read. "Add to build" (or "Save" for one of the build's items) and "Equip in
// …" put it in the build, as one edit with undo. The state and its requests: bench/model.ts; the controls:
// bench/BenchControls.tsx; the look: look/bench.css.

import { useCallback, useEffect, useMemo, useRef, useState, type KeyboardEvent } from "react";
import { createPortal } from "react-dom";
import { api, type BenchControl, type BenchItem, type BenchSection, type Edited } from "../api";
import { GameImg, useGameArt } from "../gameart";
import { PobText, plainText } from "../text/PobText";
import { ControlRow, TipBox, type ControlActs } from "./bench/BenchControls";
import { useBench, type BenchStart } from "./bench/model";
import { ItemTooltip } from "./gear/ItemTooltip";
import { rarityOf } from "./gear/model";

export type { BenchStart } from "./bench/model";

export interface WorkbenchProps {
  start: BenchStart;
  /** The window it opens in: the main one, or the pop-out its button was in. */
  win: Window;
  /** The build and its edit: the item's comparisons are asked again after an edit. */
  generation: string;
  /** An edit of the build is on its way. */
  busy: boolean;
  onChange(action: () => Promise<Edited>): Promise<boolean>;
  onClose(): void;
}

/** The headings of the viewer's parts. */
const SECTIONS: Record<BenchSection, string> = {
  variant: "Variant",
  sockets: "Sockets",
  enchant: "Enchantments",
  quality: "Quality",
  catalyst: "Catalyst",
  cluster: "Cluster jewel",
  runes: "Runes",
  sorting: "Modifiers",
  affixes: "Modifiers",
  custom: "Custom modifiers",
  range: "Rolls",
};

const TITLES: Record<BenchStart["kind"], string> = { craft: "Craft Item", text: "Create Custom Item", paste: "Pasted Item", item: "Item" };

const FOCUSABLE = "button:not([disabled]), input:not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex='-1'])";

/** The viewer's controls, part by part. */
function Sections({ item, acts }: { item: BenchItem; acts: ControlActs }) {
  const groups = useMemo(() => {
    const list: { heading: string; controls: BenchControl[] }[] = [];
    for (const control of item.controls) {
      const heading = SECTIONS[control.section ?? "custom"];
      const last = list[list.length - 1];
      if (last && last.heading === heading) last.controls.push(control);
      else list.push({ heading, controls: [control] });
    }
    return list;
  }, [item.controls]);
  if (groups.length === 0) return <p className="wb-none">PoB has nothing to change on this item here. Its text can be changed with "Edit text…".</p>;
  return (
    <>
      {groups.map((group, at) => (
        <section key={`${group.heading}-${at}`} className="wb-sec">
          <h2>{group.heading}</h2>
          {group.controls.map((control) => (
            <ControlRow key={control.name} control={control} acts={acts} />
          ))}
        </section>
      ))}
    </>
  );
}

/** The item's picture and name, over its controls. */
function ItemHead({ item }: { item: BenchItem }) {
  const art = useGameArt();
  const picture = art.item(item.item.baseId, item.item.title);
  return (
    <div className={`wb-head r-${rarityOf(item.item)}`}>
      <span className="wb-art">
        <GameImg path={picture?.path} />
      </span>
      <span className="wb-name">
        <b>{item.item.title ?? item.item.name}</b>
        {item.item.title && item.item.base && <small>{item.item.base}</small>}
        {item.id !== undefined && <small className="wb-note">one of the build&rsquo;s items: Save puts it back in its place</small>}
      </span>
    </div>
  );
}

/** The lines PoB can't read: they count for nothing in its numbers. */
function Unread({ lines }: { lines: string[] }) {
  if (lines.length === 0) return null;
  return (
    <div className="wb-unread" role="note">
      <p>PoB can&rsquo;t read {lines.length === 1 ? "this line" : `these ${lines.length} lines`}, so {lines.length === 1 ? "it counts" : "they count"} for nothing:</p>
      <ul>
        {lines.map((line, index) => (
          <li key={index}>
            <PobText text={line} />
          </li>
        ))}
      </ul>
    </div>
  );
}

export function Workbench({ start, win, generation, busy, onChange, onClose }: WorkbenchProps) {
  const bench = useBench(start, generation);
  const { item, window: open, error, started } = bench.state;
  const [keeping, setKeeping] = useState(false);
  const [slot, setSlot] = useState<string>("");

  // The viewer's controls act on the item; a window's on the window
  const viewerActs = useMemo<ControlActs>(() => ({ act: bench.act, tip: bench.tip, openWindow: (control) => control.popup && bench.open(control.popup, control.slot), disabled: false }), [bench.act, bench.tip, bench.open]);
  const windowActs = useMemo<ControlActs>(() => ({ act: bench.set, tip: bench.tip, disabled: false }), [bench.set, bench.tip]);

  // Nothing to show once the window that opened the viewer is gone without an item
  useEffect(() => {
    if (started && !item && !open && !bench.state.busy && !error) onClose();
  }, [started, item, open, bench.state.busy, error, onClose]);

  const cancelWindow = useCallback(() => {
    if (item) bench.dismiss();
    else onClose();
  }, [item, bench, onClose]);

  const keep = useCallback(
    async (into: string | null) => {
      if (!item) return;
      setKeeping(true);
      const done = await onChange(() => api.keepItem(item.raw, item.id ?? null, into));
      setKeeping(false);
      if (done) onClose();
    },
    [item, onChange, onClose],
  );

  // --- the window: focus, keys ---

  const dialog = useRef<HTMLElement>(null);
  const escape = useRef(() => {});
  escape.current = () => (open ? cancelWindow() : onClose());
  useEffect(() => {
    const before = win.document.activeElement as HTMLElement | null;
    dialog.current?.focus({ preventScroll: true });
    // Escape closes PoB's window, then the viewer, wherever the focus is in its window; not while a list is open
    const onKey = (event: globalThis.KeyboardEvent) => {
      if (event.key !== "Escape" || win.document.querySelector(".wb-pop")) return;
      event.stopPropagation();
      event.preventDefault();
      escape.current();
    };
    win.addEventListener("keydown", onKey, true);
    return () => {
      win.removeEventListener("keydown", onKey, true);
      before?.focus?.({ preventScroll: true });
    };
  }, [win]);

  const onKeyDown = (event: KeyboardEvent<HTMLElement>) => {
    // The app's shortcuts (undo, node power) are for the window behind
    event.stopPropagation();
    if (event.key !== "Tab" || !dialog.current) return;
    const all = Array.from(dialog.current.querySelectorAll<HTMLElement>(FOCUSABLE));
    if (all.length === 0) return;
    const active = win.document.activeElement as HTMLElement | null;
    const at = active ? all.indexOf(active) : -1;
    if (event.shiftKey && at <= 0) {
      event.preventDefault();
      all[all.length - 1].focus();
    } else if (!event.shiftKey && (at === all.length - 1 || at < 0)) {
      event.preventDefault();
      all[0].focus();
    }
  };

  // --- what is shown ---

  const slots = item?.slots ?? [];
  useEffect(() => {
    if (slots.length > 0 && !slots.includes(slot)) setSlot(slots[0]);
  }, [slots, slot]);
  const title = open && !item ? open.view.title : item?.id !== undefined ? "Edit Item" : TITLES[start.kind];
  const waiting = bench.state.busy || busy || keeping;
  const tooltipItem = item ? { ...item.item, slot: "", label: "", active: true, lines: item.lines } : null;
  const unread = open?.name === "text" ? (open.unread ?? []) : (item?.unread ?? []);

  let side;
  if (open) {
    side = (
      <div className="wb-window" role="group" aria-label={open.view.title}>
        <h2 className="wb-window-title">{open.view.title}</h2>
        {open.view.controls.map((control) => (
          <ControlRow key={control.name} control={control} acts={windowActs} />
        ))}
      </div>
    );
  } else if (item) {
    side = (
      <>
        <ItemHead item={item} />
        <Sections item={item} acts={viewerActs} />
      </>
    );
  } else {
    side = <p className="wb-none">{error ? "" : "Opening…"}</p>;
  }

  let shown;
  if (open?.preview && open.preview.length > 0) {
    shown = (
      <>
        <p className="wb-caption-head">{open.name === "craft" ? "The base" : open.name === "text" ? "The item as PoB reads it" : "With this change"}</p>
        <TipBox lines={open.preview} />
      </>
    );
  } else if (tooltipItem) {
    shown = (
      <>
        <p className="wb-caption-head">Click a line to switch it off</p>
        <ItemTooltip item={tooltipItem} onToggle={(key) => bench.act({ toggle: key })} />
      </>
    );
  } else {
    shown = open?.name === "text" ? <p className="wb-none">The item shows here once PoB can read its first lines.</p> : null;
  }

  const save = open?.view.buttons.find((button) => button.name === "save");
  return createPortal(
    <div className="gc-backdrop wb-backdrop">
      <section ref={dialog} className="gc wb" role="dialog" aria-modal="true" aria-labelledby="wb-title" aria-busy={bench.state.busy} tabIndex={-1} onKeyDown={onKeyDown}>
        <header className="gc-title">
          <div className="gc-title-m">
            <h1 id="wb-title">{title}</h1>
            {item && <span className="for">{item.item.title ? `${item.item.title}, ${item.item.base ?? ""}` : item.item.name}</span>}
            <button type="button" className="gc-close" aria-label="Close" title="Close (Esc)" onClick={onClose}>
              <svg width="12" height="12" viewBox="0 0 12 12" aria-hidden="true">
                <path d="M1 1l10 10M11 1L1 11" stroke="currentColor" strokeWidth="1.6" />
              </svg>
            </button>
          </div>
        </header>
        <div className="wb-main">
          <div className="wb-side">
            {side}
            {error && (
              <p className="wb-error" role="alert">
                <span>{error}</span>
                <button type="button" className="ghost" aria-label="Dismiss" onClick={bench.clearError}>
                  ✕
                </button>
              </p>
            )}
          </div>
          <div className="wb-item">
            <Unread lines={unread} />
            {shown}
          </div>
        </div>
        <footer className="wb-foot">
          {open ? (
            <>
              {save && (
                <button type="button" className="g-btn wb-main-btn" disabled={!save.enabled || bench.state.busy} onClick={bench.press}>
                  {plainText(save.caption)}
                </button>
              )}
              <button type="button" className="g-btn" onClick={cancelWindow}>
                Cancel
              </button>
            </>
          ) : item ? (
            <>
              <button type="button" className="g-btn wb-main-btn" disabled={waiting} title={item.id !== undefined ? "Put the changed item back in place of the build's" : "A copy into the build's items, not equipped"} onClick={() => keep(null)}>
                {item.keep}
              </button>
              {slots.length > 0 && slots.length <= 3 ? (
                slots.map((each) => (
                  <button key={each} type="button" className="g-btn" disabled={waiting} onClick={() => keep(each)}>
                    Equip in {each}
                  </button>
                ))
              ) : slots.length > 3 ? (
                <span className="wb-equip">
                  <select aria-label="Slot to equip it in" value={slot} onChange={(event) => setSlot(event.target.value)}>
                    {slots.map((each) => (
                      <option key={each} value={each}>
                        {each}
                      </option>
                    ))}
                  </select>
                  <button type="button" className="g-btn" disabled={waiting || !slot} onClick={() => keep(slot)}>
                    Equip
                  </button>
                </span>
              ) : (
                <span className="wb-hint">No slot takes it now</span>
              )}
              <span className="wb-gap" />
              <button type="button" className="g-btn" disabled={bench.state.busy} title="PoB's text of the item, to change by hand" onClick={() => bench.open("text")}>
                Edit text…
              </button>
              <button type="button" className="g-btn" onClick={onClose}>
                Close
              </button>
            </>
          ) : (
            <button type="button" className="g-btn" onClick={onClose}>
              Close
            </button>
          )}
          {bench.state.busy && <span className="spinner wb-spin" aria-label="Working" />}
        </footer>
      </section>
    </div>,
    win.document.body,
  );
}
