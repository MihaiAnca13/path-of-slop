// The Gear pane as a list: the slots of PoB's own Items tab, in its order and its words, plain text without the game's
// pictures. "Equipped items:" with the Weapon Set I/II switch, then a row per slot PoB shows: its name, a flask's or
// charm's Activate box, and a dropdown of the build's items that fit, names coloured by rarity. The item in a slot,
// or under the pointer in an open dropdown, shows the game's tooltip and then PoB's differences. Every change goes
// through PoB's own controls in the engines (src/Ext/Engine/Items.lua and Slots.lua). An item held from the Stash
// tints the slots it can go in, as PoB tints them while an item is dragged, and a click or a drop there puts it in.

import { useCallback, useEffect, useMemo, useRef, useState, type KeyboardEvent, type ReactNode } from "react";
import { api, type Edited, type Inventory, type ItemShown, type ItemSlot, type SlotRow, type StockItem } from "../../api";
import { DRAG_TYPE } from "../stash/model";
import { DropList } from "./DropList";
import { listenForDifferences } from "./differences";
import { ItemTip } from "./ListTip";

/** How long the pointer rests on an item of an open dropdown before its tooltip is asked for. */
const REST_MS = 140;

export interface GearListProps {
  slots: SlotRow[];
  stock: StockItem[];
  /** The equipped items, with PoB's tooltips for them in their slots. */
  items: ItemSlot[];
  inventory: Inventory;
  busy: boolean;
  revision: number;
  buildKey: number;
  onChange(action: () => Promise<Edited>): Promise<boolean>;
  /** The item held from the Stash: the slots it can go in (null until PoB answered). */
  held?: { slots: string[] | null } | null;
  /** Puts the held item into a slot. */
  onPlace?(slot: string): void;
}

/** The class that colours an item's name by its rarity, as PoB's dropdowns do. */
function rarityClass(rarity: string | undefined): string {
  switch (rarity) {
    case "MAGIC":
      return "r-magic";
    case "RARE":
      return "r-rare";
    case "UNIQUE":
      return "r-unique";
    case "RELIC":
      return "r-relic";
    default:
      return "r-normal";
  }
}

export function GearList({ slots, stock, items, inventory, busy, revision, buildKey, onChange, held, onPlace }: GearListProps): ReactNode {
  const [root, setRoot] = useState<HTMLDivElement | null>(null);
  const [tip, setTip] = useState<{ item: ItemShown; anchor: Element } | null>(null);
  const byId = useMemo(() => new Map(stock.map((item) => [item.id, item])), [stock]);
  const equipped = useMemo(() => new Map(items.map((item) => [item.slot, item])), [items]);
  const edit = useCallback((action: () => Promise<Edited>) => void onChange(action), [onChange]);

  // Ctrl+D in this pane's window hides and shows the differences in the tooltips
  useEffect(() => {
    const win = root?.ownerDocument.defaultView;
    return win ? listenForDifferences(win) : undefined;
  }, [root]);

  useEffect(() => setTip(null), [revision, buildKey]);

  return (
    <div className="lt lt-gear" ref={setRoot}>
      <div className="lt-items">
      <div className="lt-bar">
        <span className="lt-label">Equipped items:</span>
        <span className="lt-buttons" role="group" aria-label="Weapon set">
          {([1, 2, 3] as const).filter((set) => set <= inventory.weaponSetCount).map((set) => (
            <button
              key={set}
              className={inventory.shownSet === set ? "lt-btn on" : "lt-btn"}
              aria-pressed={inventory.shownSet === set}
              disabled={busy}
              title={`Weapon Set ${"I".repeat(set)}`}
              onClick={() => inventory.shownSet !== set && edit(() => api.setWeaponSet(set))}
            >
              {"I".repeat(set)}
            </button>
          ))}
        </span>
      </div>
      <div className="lt-slots">
        {slots
          .filter((row) => row.shown)
          .map((row) => (
            <div key={row.slot} className="lt-slot">
              <span className="lt-label">{row.label}:</span>
              <span className="lt-cell">
                {row.on !== undefined && (
                  <input
                    type="checkbox"
                    aria-label={`Activate the ${/Charm/.test(row.slot) ? "charm" : "flask"} in ${row.label}`}
                    title={`Activate this ${/Charm/.test(row.slot) ? "charm" : "flask"}.`}
                    checked={row.on}
                    disabled={busy || row.item === 0}
                    onChange={() => {
                      // What the box shows is what the build has: the click asks for the other
                      const on = !row.on;
                      edit(() => api.activateItem(row.slot, on));
                    }}
                  />
                )}
              </span>
              <ItemBox
                row={row}
                byId={byId}
                worn={equipped.get(row.slot)}
                disabled={busy}
                revision={revision}
                target={!!held?.slots?.includes(row.slot)}
                onPlace={() => onPlace?.(row.slot)}
                onPick={(id) => edit(() => api.equipItem({ id }, row.slot))}
                onHover={(anchor) => {
                  const worn = equipped.get(row.slot);
                  setTip(anchor && worn ? { item: worn, anchor } : null);
                }}
              />
            </div>
          ))}
      </div>
      </div>
      {tip && <ItemTip anchor={tip.anchor} item={tip.item} />}
    </div>
  );
}

interface ItemBoxProps {
  row: SlotRow;
  byId: Map<number, StockItem>;
  /** The item in the slot, with PoB's tooltip for it there. */
  worn?: ItemSlot;
  disabled: boolean;
  revision: number;
  /** The Stash's held item can go in this slot: a click or a drop puts it in, instead of opening the list. */
  target: boolean;
  onPlace(): void;
  onPick(id: number): void;
  /** The pointer on the closed box: the item in it. */
  onHover(anchor: Element | null): void;
}

/** One slot's dropdown: "None" and the build's items that fit, as PoB's ItemSlotControl lists them. */
function ItemBox({ row, byId, worn, disabled, revision, target, onPlace, onPick, onHover }: ItemBoxProps): ReactNode {
  const button = useRef<HTMLButtonElement>(null);
  const [open, setOpen] = useState(false);
  const [active, setActive] = useState(-1);
  const [hover, setHover] = useState<{ id: number; element: Element } | null>(null);
  const choices = useMemo(() => [0, ...row.choices], [row.choices]);
  const current = byId.get(row.item);
  // PoB's box can't be opened while it has nothing to offer
  const empty = row.choices.length === 0;

  const close = useCallback(() => {
    setOpen(false);
    setHover(null);
  }, []);
  const pick = (id: number) => {
    close();
    if (id !== row.item) onPick(id);
  };

  const onKey = (event: KeyboardEvent<HTMLButtonElement>) => {
    if (!open) {
      if (event.key === "ArrowDown" || event.key === "Enter" || event.key === " ") {
        event.preventDefault();
        setActive(choices.indexOf(row.item));
        setOpen(true);
      }
      return;
    }
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      close();
    } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      setActive((at) => Math.max(0, Math.min(choices.length - 1, at + (event.key === "ArrowDown" ? 1 : -1))));
    } else if (event.key === "Enter" || event.key === " ") {
      event.preventDefault();
      if (choices[active] !== undefined) pick(choices[active]);
    }
  };

  // The item under the pointer, as it would be in this slot: the one in it already has its tooltip
  const [shown, setShown] = useState<{ key: string; item: ItemShown | null } | null>(null);
  const tipKey = hover && hover.id !== 0 && hover.id !== row.item ? JSON.stringify([revision, row.slot, hover.id]) : null;
  useEffect(() => {
    if (!hover || !tipKey) return;
    let stop = false;
    const timer = setTimeout(() => {
      api.itemTooltip({ id: hover.id }, row.slot).then(
        (tip) => !stop && setShown({ key: tipKey, item: tip && { ...tip.item, slot: row.slot, label: row.label, socket: row.socket, lines: tip.lines } }),
        () => !stop && setShown({ key: tipKey, item: null }),
      );
    }, REST_MS);
    return () => {
      stop = true;
      clearTimeout(timer);
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [tipKey]);
  const hoverItem = hover && hover.id === row.item ? worn : tipKey && shown?.key === tipKey ? shown.item : null;

  return (
    <>
      <button
        ref={button}
        className={`lt-input lt-pick ${current ? rarityClass(current.rarity) : ""}${target ? " is-target" : ""}`}
        disabled={disabled || (empty && !target)}
        aria-haspopup="listbox"
        aria-expanded={open}
        onClick={() => {
          if (target) return onPlace();
          if (open) return close();
          onHover(null);
          setActive(choices.indexOf(row.item));
          setOpen(true);
        }}
        onKeyDown={onKey}
        onBlur={close}
        onPointerEnter={(event) => !open && onHover(event.currentTarget)}
        onPointerLeave={() => onHover(null)}
        onDragOver={(event) => {
          if (!target || !event.dataTransfer.types.includes(DRAG_TYPE)) return;
          event.preventDefault();
          event.dataTransfer.dropEffect = "copy";
        }}
        onDrop={(event) => {
          if (!target || !event.dataTransfer.types.includes(DRAG_TYPE)) return;
          event.preventDefault();
          onPlace();
        }}
      >
        <span className="lt-name">{current ? current.name : "None"}</span>
      </button>
      {open && button.current && (
        <DropList
          anchor={button.current}
          rows={choices}
          rowKey={(id) => String(id)}
          active={active}
          onActive={setActive}
          onPick={pick}
          onHover={(id, element) => setHover(id !== null && element ? { id, element } : null)}
          onClose={close}
          render={(id) => {
            const item = byId.get(id);
            return <span className={`lt-name ${item ? rarityClass(item.rarity) : ""}`}>{item ? item.name : "None"}</span>;
          }}
        />
      )}
      {open && hover && hoverItem && <ItemTip anchor={hover.element} item={hoverItem} />}
    </>
  );
}
