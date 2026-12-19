// The Gear pane: the build's equipment drawn like the game's inventory (paper doll, flasks and charms, the tree's
// jewels) with the item under the pointer or pinned shown in full below, in the game's tooltip. The look:
// look/gear.css and look/shared.css; the design: gear.html, gear-hover.html and gear-noart.html of the Stage 4 kit.

import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type CSSProperties, type DragEvent, type ReactNode } from "react";
import { createPortal } from "react-dom";
import type { Inventory, ItemSlot } from "../api";
import { GameImg, useGameArt } from "../gameart";
import { ItemTooltip, RuneSockets } from "./gear/ItemTooltip";
import { CHARMS, FLASKS, dollPlaces, itemName, jewelsOf, placeName, rarityOf, roman, shortName, whyUnused, type Place } from "./gear/model";
import { DRAG_TYPE } from "./stash/model";

/** What a cell with an item needs from the pane: its state and its handlers. */
interface Pointing {
  hovered: string | null;
  pinned: string | null;
  /** The props of the cell's button for the item in `slot`. */
  cell(slot: string): {
    "data-slot": string;
    "aria-pressed": boolean;
    onPointerEnter(): void;
    onPointerLeave(): void;
    onFocus(): void;
    onBlur(): void;
    onClick(): void;
  };
  /** A slot as a place to put the Stash's held item: lit when it can go there; a click or a drop there puts it in. */
  target(slot: string): Target;
}

/** The class and handlers of a slot the held item can go in; none while nothing is held. */
interface Target {
  className: string;
  onDragOver?(event: DragEvent): void;
  onDrop?(event: DragEvent): void;
  /** For an empty slot: a click puts the held item in. */
  onClick?(): void;
  role?: "button";
}

/** The state classes every cell with an item has. */
function states(item: ItemSlot, pointing: Pointing): string {
  return `${item.active ? "" : " is-off"}${item.slot === pointing.hovered ? " is-hover" : ""}${item.slot === pointing.pinned ? " is-pinned" : ""}${pointing.target(item.slot).className}`;
}

const NO_TARGET: Target = { className: "" };

/** A filled slot's drop handlers: its class and click are the cell's own. */
function drops(target: Target): Pick<Target, "onDragOver" | "onDrop"> {
  return { onDragOver: target.onDragOver, onDrop: target.onDrop };
}

/** An empty slot's: it is lit with its class, and a click there puts the held item in. */
function emptyTarget(target: Target): Omit<Target, "className"> {
  const { className: _, ...rest } = target;
  return rest;
}

/** The name in the item's rarity colour, where there is no picture. */
function ItemText({ item, short = false }: { item: ItemSlot; short?: boolean }) {
  if (short) return <span className="item-text">{shortName(item)}</span>;
  return (
    <span className="item-text">
      {itemName(item)}
      {item.title && item.base && <small>{item.base}</small>}
    </span>
  );
}

/** What a cell says to a screen reader: where, what, and why it isn't used. */
function cellLabel(item: ItemSlot, inventory: Inventory): string {
  const why = whyUnused(item, inventory);
  const runes = item.sockets > 0 ? `, rune sockets: ${item.runes.map((rune) => rune || "empty").join(", ")}` : "";
  return `${placeName(item)}: ${item.name}${item.corrupted ? ", corrupted" : ""}${runes}${why ? `. ${why}` : ""}`;
}

function DollSlot({ place, item, inventory, pointing }: { place: Place; item?: ItemSlot; inventory: Inventory; pointing: Pointing }) {
  const art = useGameArt();
  const mini = place.area === "s1" || place.area === "s2" || place.area === "t1" || place.area === "t2" ? " mini" : "";
  const plaque = place.set ? (
    <span className={`plaque set${inventory.weaponSet === place.set ? "" : " is-off"}`} aria-hidden="true">
      {roman(place.set)}
    </span>
  ) : null;
  if (!item) {
    const name = place.set ? `${place.name}${place.set === 1 ? ", set I" : ""}` : place.name;
    return (
      <div className={`slot is-empty k-${place.kind}${mini}${pointing.target(place.slot).className}`} data-area={place.area} role="img" aria-label={`${name}: empty`} title={`${name}: empty`} {...emptyTarget(pointing.target(place.slot))}>
        {plaque}
      </div>
    );
  }
  const picture = art.item(item.baseId, item.title);
  const size = { "--w": picture?.w ?? 1, "--h": picture?.h ?? 1 } as CSSProperties;
  return (
    <button
      type="button"
      className={`slot is-filled k-${place.kind} r-${rarityOf(item)}${mini}${item.corrupted ? " is-corrupted" : ""}${states(item, pointing)}`}
      data-area={place.area}
      aria-label={cellLabel(item, inventory)}
      {...pointing.cell(item.slot)}
      {...drops(pointing.target(item.slot))}
    >
      {plaque}
      <GameImg path={picture?.path} className={picture?.w ? "item" : "item fill"} style={size} fallback={<ItemText item={item} />} />
      {item.sockets > 0 && <RuneSockets item={item} className="runes" />}
    </button>
  );
}

function Flask({ slot, side, item, inventory, pointing }: { slot: string; side: "life" | "mana"; item?: ItemSlot; inventory: Inventory; pointing: Pointing }) {
  const art = useGameArt();
  if (!item) return <div className={`holder ${side}${pointing.target(slot).className}`} role="img" aria-label={`${slot}: empty`} title={`${slot}: empty`} {...emptyTarget(pointing.target(slot))} />;
  return (
    <button type="button" className={`holder ${side} r-${rarityOf(item)}${states(item, pointing)}`} aria-label={cellLabel(item, inventory)} {...pointing.cell(item.slot)} {...drops(pointing.target(item.slot))}>
      <GameImg path={art.item(item.baseId, item.title)?.path} fallback={<ItemText item={item} short />} />
      {item.on === false && <span className="g-tag">Off</span>}
    </button>
  );
}

function Charm({ index, item, inventory, pointing }: { index: number; item?: ItemSlot; inventory: Inventory; pointing: Pointing }) {
  const art = useGameArt();
  const locked = index > inventory.charmSlots;
  if (!item) {
    const what = `Charm slot ${index}: ${locked ? "locked, the build has no charm slot for it" : "empty"}`;
    return <div className={`charm${locked ? " is-locked" : ""}${pointing.target(CHARMS[index - 1]).className}`} role="img" aria-label={what} title={what} {...emptyTarget(pointing.target(CHARMS[index - 1]))} />;
  }
  return (
    <button
      type="button"
      className={`charm r-${rarityOf(item)}${locked ? " is-locked" : ""}${states(item, pointing)}`}
      aria-label={cellLabel(item, inventory)}
      {...pointing.cell(item.slot)}
      {...drops(pointing.target(item.slot))}
    >
      <GameImg path={art.item(item.baseId, item.title)?.path} fallback={<ItemText item={item} short />} />
      {locked ? <span className="warn" aria-hidden="true" /> : item.on === false && <span className="g-tag">Off</span>}
    </button>
  );
}

function Jewel({ item, inventory, pointing }: { item: ItemSlot; inventory: Inventory; pointing: Pointing }) {
  const art = useGameArt();
  return (
    <button type="button" className={`jewel is-filled r-${rarityOf(item)}${states(item, pointing)}`} aria-label={cellLabel(item, inventory)} {...pointing.cell(item.slot)} {...drops(pointing.target(item.slot))}>
      <GameImg path={art.item(item.baseId, item.title)?.path} fallback={<ItemText item={item} short />} />
    </button>
  );
}

function Section({ label, note, children }: { label: string; note: ReactNode; children: ReactNode }) {
  return (
    <section className="sect" aria-label={label}>
      <div className="strip-head">
        <span className="lbl">{label}</span>
        <span className="note">{note}</span>
      </div>
      {children}
    </section>
  );
}

/** Where the floating tooltip goes: beside the pane (over its neighbour, as the game puts a tooltip beside the
 *  inventory), or over the details column when they sit beside the doll; failing both, over the pane, under or above
 *  the item. Always inside the window, so that it never changes what scrolls. */
export function placeTip(tip: HTMLElement, anchor: Element, pane: Element, inv: Element | null, win: Window) {
  const EDGE = 4;
  const GAP = 6;
  const width = tip.offsetWidth;
  const maxHeight = win.innerHeight - 2 * EDGE;
  const height = Math.min(tip.scrollHeight, maxHeight);
  const clamp = (value: number, low: number, high: number) => Math.max(low, Math.min(value, high));
  const at = anchor.getBoundingClientRect();
  const box = pane.getBoundingClientRect();
  const doll = inv?.getBoundingClientRect() ?? box;
  const besideDoll = doll.right + 120 < box.right;
  const fits = (left: number) => left >= EDGE && left + width <= win.innerWidth - EDGE;
  const side = [besideDoll ? doll.right + GAP : box.right + GAP, box.left - GAP - width].find(fits);
  if (side !== undefined) return { left: side, top: clamp(at.top, EDGE, win.innerHeight - EDGE - height), maxHeight };
  const left = clamp(at.left + at.width / 2 - width / 2, EDGE, win.innerWidth - EDGE - width);
  const below = win.innerHeight - EDGE - (at.bottom + GAP);
  const above = at.top - GAP - EDGE;
  const top = height <= below || below >= above ? at.bottom + GAP : at.top - GAP - height;
  return { left, top: clamp(top, EDGE, win.innerHeight - EDGE - height), maxHeight };
}

/** The item under the pointer while another is pinned, in a tooltip that floats like the game's. It goes into the
 *  pane's own window (the main one or a pop-out) so that the pane's scrolling doesn't cut it. */
function FloatingTip({ item, pane, onGone }: { item: ItemSlot; pane: HTMLElement; onGone: () => void }) {
  const tip = useRef<HTMLDivElement>(null);
  const [at, setAt] = useState<{ left: number; top: number; maxHeight: number } | null>(null);
  const doc = pane.ownerDocument;

  useLayoutEffect(() => {
    const win = doc.defaultView;
    const anchor = pane.querySelector(`[data-slot="${item.slot.replace(/["\\]/g, "\\$&")}"]`);
    if (!tip.current || !anchor || !win) return;
    setAt(placeTip(tip.current, anchor, pane, pane.querySelector(".inv"), win));
  }, [item, pane, doc]);

  // Scrolling moves the item away from under the tooltip
  useEffect(() => {
    doc.addEventListener("scroll", onGone, true);
    return () => doc.removeEventListener("scroll", onGone, true);
  }, [doc, onGone]);

  return createPortal(
    <ItemTooltip
      ref={tip}
      item={item}
      className="tt-float g-float"
      style={at ? { left: at.left, top: at.top, maxHeight: at.maxHeight } : { left: 0, top: 0, visibility: "hidden" }}
    />,
    doc.body,
  );
}

/**
 * Everything the build has equipped, drawn like the game's inventory. The pointer on an item shows it in full below;
 * a click pins it there (a second click, Unpin or Escape lets it go), and while one is pinned the pointer on another
 * shows that one in a floating tooltip.
 *
 * `jewelSockets`: the passive tree's allocated jewel sockets (node ids), for the empty ones; without it only the
 * sockets with a jewel are drawn.
 */
export function GearPane({ items, inventory, jewelSockets, held, onPlace, onEdit }: { items: ItemSlot[]; inventory: Inventory; jewelSockets?: number[]; held?: { slots: string[] | null } | null; onPlace?(slot: string): void; onEdit?(item: ItemSlot, from: Element): void }) {
  const [pinned, setPinned] = useState<string | null>(null);
  const [hovered, setHovered] = useState<string | null>(null);
  /** The item last pointed at, which the details keep showing when nothing is pinned, so the pointer can go there. */
  const [last, setLast] = useState<string | null>(null);
  const [pane, setPane] = useState<HTMLDivElement | null>(null);

  const bySlot = useMemo(() => new Map(items.map((item) => [item.slot, item])), [items]);

  // The items are replaced after every edit: a pin stays with its slot while the slot has an item
  useEffect(() => {
    if (pinned !== null && !bySlot.has(pinned)) setPinned(null);
    if (hovered !== null && !bySlot.has(hovered)) setHovered(null);
    if (last !== null && !bySlot.has(last)) setLast(null);
  }, [bySlot, pinned, hovered, last]);

  const unpin = () => {
    setLast(pinned);
    setPinned(null);
  };
  const leave = (slot: string) => setHovered((now) => (now === slot ? null : now));
  const enter = (slot: string) => {
    setHovered(slot);
    setLast(slot);
  };
  const gone = useCallback(() => setHovered(null), []);
  const canTake = (slot: string) => !!held?.slots?.includes(slot);

  const pointing: Pointing = {
    hovered,
    pinned,
    cell: (slot) => ({
      "data-slot": slot,
      "aria-pressed": slot === pinned,
      onPointerEnter: () => enter(slot),
      onPointerLeave: () => leave(slot),
      onFocus: () => enter(slot),
      onBlur: () => leave(slot),
      onClick: () => (canTake(slot) ? onPlace?.(slot) : setPinned((now) => (now === slot ? null : slot))),
    }),
    target: (slot) => {
      if (!canTake(slot)) return NO_TARGET;
      return {
        className: " is-target",
        role: "button",
        onDragOver: (event) => {
          if (!event.dataTransfer.types.includes(DRAG_TYPE)) return;
          event.preventDefault();
          event.dataTransfer.dropEffect = "copy";
        },
        onDrop: (event) => {
          if (!event.dataTransfer.types.includes(DRAG_TYPE)) return;
          event.preventDefault();
          onPlace?.(slot);
        },
        onClick: () => onPlace?.(slot),
      };
    },
  };

  const pinnedItem = pinned === null ? undefined : bySlot.get(pinned);
  const hoveredItem = hovered === null ? undefined : bySlot.get(hovered);
  const shown = pinnedItem ?? hoveredItem ?? (last === null ? undefined : bySlot.get(last));
  const floating = pinnedItem && hoveredItem && hoveredItem !== pinnedItem ? hoveredItem : undefined;

  const jewels = jewelsOf(items);
  const filledSockets = new Set(jewels.map((item) => item.socket));
  const emptySockets = (jewelSockets ?? []).filter((id) => !filledSockets.has(id));
  const allocated = jewelSockets ? new Set(jewelSockets) : null;
  const filled = allocated ? jewels.filter((item) => item.socket !== undefined && allocated.has(item.socket)).length : jewels.length;
  const why = shown ? whyUnused(shown, inventory) : null;
  const places = dollPlaces(inventory, items);
  const threeSets = places.some((place) => place.set === 3);

  return (
    // The box is the container the look's @container rules measure: .g-gear can't ask about its own width
    <div className="g-gear-box">
    <div
      ref={setPane}
      className="g-gear"
      onKeyDown={(event) => {
        if (event.key === "Escape" && pinned !== null) unpin();
      }}
    >
      <div className="inv">
        <div className={threeSets ? "doll has-set3" : "doll"} role="group" aria-label="Equipped items">
          {places.map((place) => (
            <DollSlot key={place.area} place={place} item={bySlot.get(place.slot)} inventory={inventory} pointing={pointing} />
          ))}
        </div>

        <Section label="Flasks & charms" note={<>charm slots <b>{inventory.charmSlots}</b> of 3</>}>
          <div className="belt-row">
            <Flask slot={FLASKS[0]} side="life" item={bySlot.get(FLASKS[0])} inventory={inventory} pointing={pointing} />
            <div className="charms">
              {CHARMS.map((slot, index) => (
                <Charm key={slot} index={index + 1} item={bySlot.get(slot)} inventory={inventory} pointing={pointing} />
              ))}
            </div>
            <Flask slot={FLASKS[1]} side="mana" item={bySlot.get(FLASKS[1])} inventory={inventory} pointing={pointing} />
          </div>
        </Section>

        {(jewels.length > 0 || emptySockets.length > 0) && (
          <Section
            label="Tree jewels"
            note={allocated ? <><b>{filled}</b> of {allocated.size} sockets filled</> : <><b>{filled}</b> {filled === 1 ? "socket" : "sockets"} filled</>}
          >
            <div className="jewels">
              {jewels.map((item) => (
                <Jewel key={item.slot} item={item} inventory={inventory} pointing={pointing} />
              ))}
              {emptySockets.map((id) => (
                <div key={id} className={`jewel${pointing.target(`Jewel ${id}`).className}`} role="img" aria-label="Jewel socket: allocated, empty" title="Jewel socket: allocated, empty" {...emptyTarget(pointing.target(`Jewel ${id}`))} />
              ))}
            </div>
          </Section>
        )}
      </div>

      <article className="details" aria-label="Item details">
        {shown ? (
          <>
            <header className="details-bar">
              {shown === pinnedItem && <span className="pin">Pinned</span>}
              <span className="what">{placeName(shown)}</span>
              <button type="button" className="act" onClick={() => (shown === pinnedItem ? unpin() : setPinned(shown.slot))}>
                {shown === pinnedItem ? "Unpin" : "Pin"}
              </button>
              {onEdit && shown.id !== undefined && (
                <button type="button" className="act" title="Open it in the item viewer to change it" onClick={(event) => onEdit(shown, event.currentTarget)}>
                  Edit…
                </button>
              )}
              {why && <span className="why">{why}</span>}
            </header>
            {/* A new item starts at its top; the same item after an edit keeps its place */}
            <ItemTooltip key={shown.slot} item={shown} />
          </>
        ) : (
          <p className="details-hint">{items.length > 0 ? "Point at an item to see it here; click it to keep it here." : "This build has no items."}</p>
        )}
      </article>

      {floating && pane && <FloatingTip item={floating} pane={pane} onGone={gone} />}
    </div>
    </div>
  );
}
