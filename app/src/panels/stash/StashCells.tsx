// How the Stash draws its items: one row each, in every tab, with the item's picture, its name in its rarity's colour,
// its base and the slot it goes in. Only the rows in sight and a screenful either side are in the page, so a list
// scrolls without limit.

import { memo, useLayoutEffect, useRef, useState, type DragEvent, type MouseEvent, type ReactNode } from "react";
import type { ItemRef, StashItem } from "../../api";
import { number } from "../../format";
import { GameImg, useGameArt } from "../../gameart";
import { rarityOf } from "../gear/model";
import { slotKind, type StashTab } from "./model";

/** One item of a list, as the pane passes it around: how requests name it, and what draws it. */
export interface Entry {
  ref: ItemRef;
  key: string;
  item: StashItem;
  from: StashTab;
  /** Words a screen reader says after the name: "equipped in Ring 1", "unused". */
  note?: string;
  /** Classes for its state: " is-equipped", " is-unused". */
  state?: string;
}

/** What a row does with the pointer and the keyboard; the pane decides what that means. */
export interface Acts {
  /** The item under the pointer, or with the keyboard's focus; null when it left. */
  point(entry: Entry | null, at: Element | null): void;
  click(entry: Entry, event: MouseEvent): void;
  dragStart(entry: Entry, event: DragEvent): void;
  dragEnd(): void;
}

function label(entry: Entry): string {
  const { item } = entry;
  return `${item.title ? `${item.title}, ${item.base ?? ""}` : item.name}${item.corrupted ? ", corrupted" : ""}${entry.note ? `, ${entry.note}` : ""}`;
}

/** The height of a row, in pixels. */
export const ROW = 36;
/** Rows drawn beyond either edge of what is in sight, so that a scroll finds them drawn, their pictures loaded. */
const OVERSCAN = 12;

const Row = memo(function Row({ entry, acts, top, value, valueTitle, held, pointed }: { entry: Entry; acts: Acts; top: number; value?: string; valueTitle?: string; held: boolean; pointed: boolean }) {
  const art = useGameArt();
  const picture = art.item(entry.item.baseId, entry.item.title);
  const { item } = entry;
  const name = item.title ?? item.name;
  // A magic or normal item's name holds its base: the base is said again only when it adds something
  const base = item.base && item.base !== name ? item.base : "";
  return (
    <button
      type="button"
      className={`st-row r-${rarityOf(item)}${entry.state ?? ""}${held ? " is-held" : ""}${pointed ? " is-hover" : ""}${item.corrupted ? " is-corrupted" : ""}`}
      style={{ top }}
      aria-label={label(entry)}
      aria-pressed={held}
      data-item={entry.key}
      draggable
      onPointerEnter={(event) => acts.point(entry, event.currentTarget)}
      onPointerLeave={() => acts.point(null, null)}
      onFocus={(event) => acts.point(entry, event.currentTarget)}
      onBlur={() => acts.point(null, null)}
      onClick={(event) => acts.click(entry, event)}
      onDragStart={(event) => acts.dragStart(entry, event)}
      onDragEnd={() => acts.dragEnd()}
    >
      <span className="st-thumb">
        <GameImg path={picture?.path} />
      </span>
      <span className="st-name">{name}</span>
      <span className="st-base">{base}</span>
      <span className="st-slot" title={entry.note}>
        {slotKind(item)}
      </span>
      {value !== undefined && (
        <span className="st-value" title={valueTitle}>
          {value}
        </span>
      )}
    </button>
  );
});

/**
 * A list as rows, of which only those in sight (and OVERSCAN either side) are in the page. `values`, when the list is
 * sorted by a stat, holds the build's figure for it with each item, as PoB sorts by it; `valueTitle` says so. The
 * scroller is the element given, so that the pane's toolbar stays.
 */
export function StashRows({ entries, acts, values, valueTitle, held, pointed, scroller, empty }: { entries: Entry[]; acts: Acts; values?: Map<string, number | null>; valueTitle?: string; held: string | null; pointed: string | null; scroller: HTMLElement | null; empty: ReactNode }) {
  const [view, setView] = useState({ first: 0, count: 30 });
  const list = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const element = scroller;
    if (!element) return;
    const look = () => {
      const offset = list.current?.offsetTop ?? 0;
      const first = Math.max(0, Math.floor((element.scrollTop - offset) / ROW));
      const count = Math.ceil(element.clientHeight / ROW) + 1;
      // Only a change of the rows in sight draws again: scrolling within a row costs nothing
      setView((now) => (now.first === first && now.count === count ? now : { first, count }));
    };
    look();
    element.addEventListener("scroll", look, { passive: true });
    const observer = new ResizeObserver(look);
    observer.observe(element);
    return () => {
      element.removeEventListener("scroll", look);
      observer.disconnect();
    };
  }, [scroller]);
  const from = Math.max(0, view.first - OVERSCAN);
  const to = Math.min(entries.length, view.first + view.count + OVERSCAN);
  if (entries.length === 0) return <p className="st-empty">{empty}</p>;
  return (
    <div ref={list} className={`st-rows${values ? " has-values" : ""}`} style={{ height: entries.length * ROW }} role="group">
      {entries.slice(from, to).map((entry, index) => {
        const value = values?.get(entry.item.name);
        return (
          <Row
            key={entry.key}
            entry={entry}
            acts={acts}
            top={(from + index) * ROW}
            value={values ? (value === null || value === undefined ? "–" : number(value)) : undefined}
            valueTitle={valueTitle}
            held={entry.key === held}
            pointed={entry.key === pointed}
          />
        );
      })}
    </div>
  );
}
