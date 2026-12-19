// The open list of a dropdown in the list view, as PoB draws one: plain rows on black under the box, in the box's own
// window, the row under the pointer or the keys lit. It closes on a click anywhere else.

import { useEffect, useLayoutEffect, useRef, type ReactNode } from "react";
import { createPortal } from "react-dom";

/** Rows shown before the list scrolls, as PoB's own lists. */
const ROWS = 16;
const ROW_HEIGHT = 20;
const EDGE = 8;

export interface DropListProps<T> {
  /** The box the list opens under (or over, when there is no room under it). */
  anchor: HTMLElement;
  rows: readonly T[];
  rowKey(row: T): string;
  render(row: T): ReactNode;
  /** The row lit by the keys, -1 for none. */
  active: number;
  onActive(index: number): void;
  onPick(row: T): void;
  /** The row under the pointer and its element, or null when the pointer leaves the list. */
  onHover(row: T | null, element: Element | null): void;
  onClose(): void;
  /** A line above the rows (PoB's "Sorting…"). */
  header?: ReactNode;
  empty?: ReactNode;
}

export function DropList<T>({ anchor, rows, rowKey, render, active, onActive, onPick, onHover, onClose, header, empty }: DropListProps<T>): ReactNode {
  const box = useRef<HTMLDivElement>(null);
  const doc = anchor.ownerDocument;

  useLayoutEffect(() => {
    const element = box.current;
    if (!element) return;
    const at = anchor.getBoundingClientRect();
    const view = doc.documentElement;
    // Under the box when the list fits there or there is more room there, else over it
    const below = view.clientHeight - at.bottom - EDGE;
    const above = at.top - EDGE;
    const wanted = Math.min(element.scrollHeight + 2, ROWS * ROW_HEIGHT + (header ? ROW_HEIGHT : 0) + 2);
    const under = wanted <= below || below >= above;
    const height = Math.max(Math.min(ROW_HEIGHT * 3, wanted), Math.min(wanted, under ? below : above));
    element.style.minWidth = `${Math.round(at.width)}px`;
    element.style.maxHeight = `${Math.round(height)}px`;
    const width = element.offsetWidth;
    element.style.top = `${Math.round(under ? at.bottom : Math.max(EDGE, at.top - height))}px`;
    element.style.left = `${Math.round(Math.max(EDGE, Math.min(at.left, view.clientWidth - width - EDGE)))}px`;
    element.style.visibility = "visible";
  }, [anchor, doc, rows.length, header]);

  // A click outside the list and its box closes it
  useEffect(() => {
    const away = (event: PointerEvent) => {
      const target = event.target as Node | null;
      if (target && (box.current?.contains(target) || anchor.contains(target))) return;
      onClose();
    };
    doc.addEventListener("pointerdown", away, true);
    return () => doc.removeEventListener("pointerdown", away, true);
  }, [anchor, doc, onClose]);

  // The row the keys light stays in sight
  useEffect(() => {
    if (active < 0) return;
    box.current?.querySelector(`[data-row="${active}"]`)?.scrollIntoView({ block: "nearest" });
  }, [active]);

  return createPortal(
    <div
      ref={box}
      className="lt-drop"
      role="listbox"
      style={{ visibility: "hidden" }}
      // The box keeps the focus, also while the list's scroll bar is dragged
      onMouseDown={(event) => event.preventDefault()}
      onPointerLeave={() => onHover(null, null)}
    >
      {header && <div className="lt-drop-head">{header}</div>}
      {rows.length === 0 && empty && <div className="lt-drop-empty">{empty}</div>}
      {rows.map((row, index) => (
        <div
          key={rowKey(row)}
          data-row={index}
          role="option"
          aria-selected={index === active}
          className={index === active ? "lt-drop-row on" : "lt-drop-row"}
          onMouseDown={(event) => {
            event.preventDefault();
            if (event.button === 0) onPick(row);
          }}
          onPointerEnter={(event) => {
            onActive(index);
            onHover(row, event.currentTarget);
          }}
        >
          {render(row)}
        </div>
      ))}
    </div>,
    doc.body,
  );
}
