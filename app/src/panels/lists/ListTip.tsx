// The list view's tooltips: the game's own tooltip for a gem or an item (the same pieces the picture view uses), then
// PoB's differences under it, which Ctrl+D hides and shows. A tooltip floats beside what it is for, in that element's
// window (a pane can be popped out), inside the window, and never takes the pointer.

import { useLayoutEffect, useRef, type ReactNode } from "react";
import { createPortal } from "react-dom";
import type { ItemShown } from "../../api";
import { ItemTooltip } from "../gear/ItemTooltip";
import { PobText } from "../../text/PobText";
import { tidyLines } from "../skills/model";
import { splitDifferences, useDifferences, type DiffBlock, type Line } from "./differences";

/** Room left between the tooltip and what it is for, and the window's edges. */
const GAP = 6;
const EDGE = 8;

/** A tooltip beside `anchor`: to its right, else to its left, else under it. With `beside` (a table the anchor is a
 *  row of), to the right or left of that instead, so that it covers none of the row's other boxes. */
export function FloatTip({ anchor, beside, children }: { anchor: Element; beside?: Element | null; children: ReactNode }): ReactNode {
  const box = useRef<HTMLDivElement>(null);
  const doc = anchor.ownerDocument;

  // Placed again whenever what it holds changes size (the differences arrive after the tooltip)
  useLayoutEffect(() => {
    const element = box.current;
    if (!element) return;
    const place = () => {
      const view = doc.documentElement;
      const width = view.clientWidth;
      const height = view.clientHeight;
      const at = anchor.getBoundingClientRect();
      const side = beside ? beside.getBoundingClientRect() : at;
      const w = element.offsetWidth;
      const h = element.offsetHeight;
      const clamp = (value: number, low: number, high: number) => Math.max(low, Math.min(value, high));
      let left: number;
      let top = clamp(at.top, EDGE, height - h - EDGE);
      if (side.right + GAP + w <= width - EDGE) left = side.right + GAP;
      else if (side.left - GAP - w >= EDGE) left = side.left - GAP - w;
      else {
        left = clamp(at.left, EDGE, width - w - EDGE);
        top = at.bottom + GAP + h <= height - EDGE ? at.bottom + GAP : clamp(at.top - GAP - h, EDGE, height - h - EDGE);
      }
      element.style.left = `${Math.round(left)}px`;
      element.style.top = `${Math.round(Math.max(EDGE, top))}px`;
      element.style.visibility = "visible";
    };
    place();
    const sizes = new ResizeObserver(place);
    sizes.observe(element);
    return () => sizes.disconnect();
  }, [anchor, beside, doc]);

  return createPortal(
    <div ref={box} role="tooltip" className="lt-tip" style={{ visibility: "hidden" }}>
      {children}
    </div>,
    doc.body,
  );
}

/** PoB's differences, as it words them, each stat with its change and share; or the hint that Ctrl+D shows them. */
export function Differences({ blocks, pending = false }: { blocks: DiffBlock[]; pending?: boolean }): ReactNode {
  const shown = useDifferences();
  if (!shown) return <p className="lt-tip-hint">Ctrl+D shows what it would change.</p>;
  if (pending) return <p className="lt-tip-hint">Working out what it would change…</p>;
  return blocks.map((block, index) => (
    <div key={index} className="diff lt-diff">
      <p className="diff-head">{block.head}</p>
      <ul>
        {block.rows.map((row, at) =>
          row.text !== undefined ? (
            <li key={at} className={`${row.kind} lt-wide`}>
              <span className="k">
                <PobText text={row.text} />
              </span>
            </li>
          ) : (
            <li key={at} className={row.kind}>
              <span className="k">{row.stat}</span>
              <span className="v">{row.change}</span>
              <span className="p">{row.percent ?? ""}</span>
            </li>
          ),
        )}
      </ul>
    </div>
  ));
}

/** A gem's tooltip as the game draws it: its name plate, then PoB's lines for it. */
export function GemCard({ name, lines }: { name: string; lines: Line[] }): ReactNode {
  const tidy = tidyLines(lines, name);
  return (
    <div className="tt r-gem tt-gem">
      <div className="plate">
        <span>
          <span>
            <b>{name}</b>
          </span>
        </span>
      </div>
      {tidy.length > 0 && (
        <div className="tt-body">
          {tidy.map((line, index) =>
            line ? (
              <p key={index} className={line[1] >= 22 ? "h" : line[1] <= 14 ? "small" : undefined}>
                <PobText text={line[0]} />
              </p>
            ) : (
              <div key={index} className="tt-sep" />
            ),
          )}
        </div>
      )}
    </div>
  );
}

/** A gem with PoB's lines for it, and the differences they end with. `lines` null: still being asked for. */
export function GemTip({ anchor, beside, name, lines }: { anchor: Element; beside?: Element | null; name: string; lines: Line[] | null }): ReactNode {
  const { own, blocks } = splitDifferences(lines ?? []);
  return (
    <FloatTip anchor={anchor} beside={beside}>
      <GemCard name={name} lines={own} />
      {(lines === null || blocks.length > 0) && <Differences blocks={blocks} pending={lines === null} />}
    </FloatTip>
  );
}

/** An item as the game draws it, and the differences PoB's tooltip ends with. */
export function ItemTip({ anchor, item, pending = false }: { anchor: Element; item: ItemShown; pending?: boolean }): ReactNode {
  const { own, blocks } = splitDifferences(item.lines);
  return (
    <FloatTip anchor={anchor}>
      <ItemTooltip item={{ ...item, lines: own, active: true }} className="lt-item" />
      {(pending || blocks.length > 0) && <Differences blocks={blocks} pending={pending} />}
    </FloatTip>
  );
}
