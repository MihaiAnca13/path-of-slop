// The controls of the item viewer and of PoB's windows over it, drawn from what the engine describes (BenchControl):
// a list (PoB's drop-down, with its tooltip for each choice), a slider, a field, a button, a box, PoB's list of
// notables to anoint. The item viewer (Workbench.tsx) lays them out; the look is look/bench.css.

import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type CSSProperties, type KeyboardEvent, type ReactNode, type Ref } from "react";
import { createPortal } from "react-dom";
import type { BenchAct, BenchCheck, BenchChoice, BenchControl, BenchList, BenchNodes, BenchSlider, BenchText, TipLine } from "../../api";
import { GameImg, useGameArt } from "../../gameart";
import { PobText, plainText } from "../../text/PobText";
import { ItemTooltip } from "../gear/ItemTooltip";
import { rarityOfLines } from "./model";

/** What a control does when it is used, and the tooltip of a list's choice. */
export interface ControlActs {
  act(act: BenchAct, key?: string): void;
  tip?(control: string, index: number): Promise<TipLine[] | null>;
  /** A button that opens one of PoB's windows. */
  openWindow?(control: BenchControl): void;
  disabled: boolean;
}

/** PoB's tooltip lines: as the game's item tooltip when they start with an item's name, else as plain lines. */
export function TipBox({ lines, className = "", style, ref }: { lines: TipLine[]; className?: string; style?: CSSProperties; ref?: Ref<HTMLDivElement> }) {
  const named = lines.some((line) => line && line[1] >= 20);
  if (named) {
    const item = { slot: "", label: "", name: "", rarity: rarityOfLines(lines), active: true, corrupted: false, sockets: 0, runes: [], lines };
    return <ItemTooltip ref={ref} item={item} className={className} style={style} />;
  }
  return (
    <div ref={ref} className={`tt g-tt wb-tipbox ${className}`} style={style}>
      <div className="tt-body">
        {lines.map((line, index) =>
          line ? (
            <p key={index} className={line[1] <= 14 ? "g-small" : undefined}>
              <PobText text={line[0]} />
            </p>
          ) : (
            <div key={index} className="tt-sep" />
          ),
        )}
      </div>
    </div>
  );
}

/** Where a box goes beside `anchor` in its window: right of it if it fits, else left, kept on screen. */
function besides(anchor: DOMRect, box: DOMRect, win: Window): { left: number; top: number; maxHeight: number } {
  const gap = 8;
  const width = win.innerWidth;
  const height = win.innerHeight;
  let left = anchor.right + gap;
  if (left + box.width > width - 4) left = Math.max(4, anchor.left - gap - box.width);
  const top = Math.max(4, Math.min(anchor.top, height - box.height - 4));
  return { left, top, maxHeight: height - 8 };
}

/** A choice's tooltip, beside the open list. */
function ChoiceTip({ lines, anchor, win }: { lines: TipLine[]; anchor: DOMRect; win: Window }) {
  const box = useRef<HTMLDivElement>(null);
  const [at, setAt] = useState<{ left: number; top: number; maxHeight: number } | null>(null);
  useLayoutEffect(() => {
    if (box.current) setAt(besides(anchor, box.current.getBoundingClientRect(), win));
  }, [lines, anchor, win]);
  return createPortal(
    <TipBox ref={box} lines={lines} className="wb-float" style={at ? { left: at.left, top: at.top, maxHeight: at.maxHeight } : { left: 0, top: 0, visibility: "hidden" }} />,
    win.document.body,
  );
}

/** The picture of a choice: a base's, a rune's. */
function ChoicePicture({ choice, runes }: { choice?: BenchChoice; runes: boolean }) {
  const art = useGameArt();
  const path = !choice ? null : choice.id ? (art.item(choice.id)?.path ?? null) : runes && choice.name ? art.rune(choice.name) : null;
  if (!path) return null;
  return (
    <span className="wb-pic">
      <GameImg path={path} />
    </span>
  );
}

/** PoB's drop-down list: the choice made, and when open the choices, with a search for long lists and PoB's tooltip
 *  for the choice under the pointer. */
export function ChoiceList({ control, acts, onSelect }: { control: BenchList; acts: ControlActs; onSelect?(index: number): void }) {
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [active, setActive] = useState(control.selected);
  const [tip, setTip] = useState<{ index: number; lines: TipLine[] } | null>(null);
  const button = useRef<HTMLButtonElement>(null);
  const pop = useRef<HTMLDivElement>(null);
  const [place, setPlace] = useState<{ left: number; top: number; width: number; maxHeight: number } | null>(null);
  const [popBox, setPopBox] = useState<DOMRect | null>(null);
  const win = button.current?.ownerDocument.defaultView ?? window;
  const chosen = control.choices[control.selected - 1];
  const long = control.choices.length > 12;
  const runes = control.name.startsWith("displayItemRune");

  const shown = useMemo(() => {
    const words = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
    const all = control.choices.map((choice, index) => ({ choice, index: index + 1 }));
    if (words.length === 0) return all;
    return all.filter(({ choice }) => {
      const text = plainText(choice.label).toLowerCase();
      return words.every((word) => text.includes(word));
    });
  }, [control.choices, query]);

  const close = useCallback((focus = true) => {
    setOpen(false);
    setPlace(null);
    setQuery("");
    setTip(null);
    if (focus) button.current?.focus({ preventScroll: true });
  }, []);

  const choose = (index: number) => {
    close();
    if (index === control.selected) return;
    if (onSelect) onSelect(index);
    else acts.act({ control: control.name, select: index });
  };

  // Placed under the button, or over it when there is more room there
  useLayoutEffect(() => {
    if (!open || !button.current) return;
    const at = button.current.getBoundingClientRect();
    const below = win.innerHeight - at.bottom - 8;
    const above = at.top - 8;
    const width = Math.min(Math.max(at.width, 340), win.innerWidth - 16);
    const left = Math.max(8, Math.min(at.left, win.innerWidth - width - 8));
    if (below >= 240 || below >= above) setPlace({ left, top: at.bottom + 2, width, maxHeight: below });
    else setPlace({ left, top: Math.max(8, at.top - 2 - Math.min(above, 480)), width, maxHeight: Math.min(above, 480) });
  }, [open, win]);
  useLayoutEffect(() => {
    if (open && pop.current) setPopBox(pop.current.getBoundingClientRect());
  }, [open, place, shown.length]);
  // The keys go to the list once it is placed (a hidden box can't take the focus): to its search when it has one
  const placed = open && place !== null;
  useEffect(() => {
    if (placed) pop.current?.querySelector<HTMLElement>(".wb-pop-find, .wb-pop-list")?.focus({ preventScroll: true });
  }, [placed]);

  // A click elsewhere, or the dialog scrolling, closes it
  useEffect(() => {
    if (!open) return;
    const away = (event: Event) => {
      const target = event.target as Node | null;
      if (target && (pop.current?.contains(target) || button.current?.contains(target))) return;
      close(false);
    };
    win.document.addEventListener("pointerdown", away, true);
    win.document.addEventListener("scroll", away, true);
    return () => {
      win.document.removeEventListener("pointerdown", away, true);
      win.document.removeEventListener("scroll", away, true);
    };
  }, [open, win, close]);

  // PoB's tooltip for the choice under the pointer, a moment after it stops there
  const pointed = open && control.tips && acts.tip ? active : null;
  useEffect(() => {
    if (pointed === null || !acts.tip) return;
    let stop = false;
    const timer = setTimeout(() => {
      acts.tip!(control.name, pointed).then(
        (lines) => !stop && lines && setTip({ index: pointed, lines }),
        () => undefined,
      );
    }, 140);
    return () => {
      stop = true;
      clearTimeout(timer);
    };
  }, [pointed, control.name, acts]);

  useEffect(() => {
    if (!open) return;
    pop.current?.querySelector<HTMLElement>(`[data-index="${active}"]`)?.scrollIntoView({ block: "nearest" });
  }, [active, open]);

  const onKey = (event: KeyboardEvent) => {
    const at = shown.findIndex((each) => each.index === active);
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      close();
    } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      const next = shown[Math.max(0, Math.min(shown.length - 1, at + (event.key === "ArrowDown" ? 1 : -1)))];
      if (next) setActive(next.index);
    } else if (event.key === "Enter") {
      event.preventDefault();
      const pick = shown[at] ?? shown[0];
      if (pick) choose(pick.index);
    }
  };

  return (
    <>
      <button
        ref={button}
        type="button"
        className={`wb-select${open ? " is-open" : ""}`}
        disabled={acts.disabled || !control.enabled}
        aria-haspopup="listbox"
        aria-expanded={open}
        aria-label={control.label ? plainText(control.label) : control.name}
        onClick={() => {
          if (open) close();
          else {
            setActive(control.selected);
            setOpen(true);
          }
        }}
        onKeyDown={(event) => {
          if (!open && (event.key === "ArrowDown" || event.key === "ArrowUp")) {
            event.preventDefault();
            setActive(control.selected);
            setOpen(true);
          }
        }}
      >
        <ChoicePicture choice={chosen} runes={runes} />
        <span className="wb-select-text">{chosen ? <PobText text={chosen.label} /> : "…"}</span>
      </button>
      {open &&
        createPortal(
          <div
            ref={pop}
            className="wb-pop"
            role="listbox"
            aria-label={control.label ? plainText(control.label) : control.name}
            style={place ? { left: place.left, top: place.top, width: place.width, maxHeight: place.maxHeight } : { left: 0, top: 0, visibility: "hidden" }}
            onKeyDown={onKey}
          >
            {long && (
              <input
                className="wb-pop-find"
                type="search"
                placeholder="Type to find…"
                aria-label="Find a choice"
                value={query}
                spellCheck={false}
                onChange={(event) => setQuery(event.target.value)}
              />
            )}
            <div className="wb-pop-list" tabIndex={long ? -1 : 0}>
              {shown.map(({ choice, index }) => (
                <div
                  key={index}
                  data-index={index}
                  role="option"
                  aria-selected={index === control.selected}
                  className={`wb-opt${index === active ? " is-active" : ""}${index === control.selected ? " is-chosen" : ""}`}
                  onPointerEnter={() => setActive(index)}
                  onClick={() => choose(index)}
                >
                  <ChoicePicture choice={choice} runes={runes} />
                  <span className="wb-opt-text">
                    <PobText text={choice.label} />
                  </span>
                  {choice.tiers !== undefined && choice.tiers > 1 && <span className="wb-opt-n">{choice.tiers} tiers</span>}
                </div>
              ))}
              {shown.length === 0 && <p className="wb-pop-none">Nothing matches.</p>}
            </div>
          </div>,
          win.document.body,
        )}
      {open && tip && tip.index === active && popBox && <ChoiceTip lines={tip.lines} anchor={popBox} win={win} />}
    </>
  );
}

/** A slider of PoB's (a roll, an affix's tier and roll, a cluster jewel's node count), with PoB's tooltip for it at
 *  its value. While it is dragged its knob follows the pointer, not the answers. */
export function RangeSlider({ control, acts }: { control: BenchSlider; acts: ControlActs }) {
  const [value, setValue] = useState(control.value);
  const dragging = useRef(false);
  useEffect(() => {
    if (!dragging.current) setValue(control.value);
  }, [control.value]);
  const send = (next: number) => acts.act({ control: control.name, value: next }, control.name);
  const steps = control.steps && control.steps > 1 ? control.steps : 0;
  return (
    <span className="wb-slider">
      <input
        type="range"
        min={0}
        max={1}
        step={0.001}
        value={value}
        disabled={acts.disabled || !control.enabled}
        aria-label={control.label ? plainText(control.label) : control.name}
        style={steps ? ({ "--steps": steps } as CSSProperties) : undefined}
        className={steps ? "has-steps" : undefined}
        onPointerDown={() => (dragging.current = true)}
        onPointerUp={() => (dragging.current = false)}
        onBlur={() => (dragging.current = false)}
        onChange={(event) => {
          const next = Number(event.target.value);
          setValue(next);
          send(next);
        }}
      />
      {control.tip && control.tip.length > 0 && (
        <span className="wb-slider-tip">
          {control.tip.map((line, index) =>
            line ? (
              <span key={index}>
                <PobText text={line[0]} />
              </span>
            ) : null,
          )}
        </span>
      )}
    </span>
  );
}

/** A field of PoB's: sent when Enter is pressed, when it loses the focus, or a moment after typing stops. */
export function TextField({ control, acts, multiline = false, autoFocus = false }: { control: BenchText; acts: ControlActs; multiline?: boolean; autoFocus?: boolean }) {
  const [text, setText] = useState(control.value);
  const editing = useRef(false);
  const timer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const sent = useRef(control.value);
  useEffect(() => {
    if (!editing.current) {
      setText(control.value);
      sent.current = control.value;
    }
  }, [control.value]);
  useEffect(() => () => clearTimeout(timer.current), []);
  const send = (value: string) => {
    clearTimeout(timer.current);
    if (value === sent.current) return;
    sent.current = value;
    acts.act({ control: control.name, text: value }, control.name);
  };
  const common = {
    value: text,
    disabled: acts.disabled || !control.enabled,
    spellCheck: false,
    autoFocus,
    placeholder: control.prompt,
    "aria-label": control.label ? plainText(control.label) : control.prompt ?? control.name,
    onFocus: () => (editing.current = true),
    onBlur: () => {
      editing.current = false;
      send(text);
    },
    onChange: (event: { target: { value: string } }) => {
      const value = event.target.value;
      setText(value);
      clearTimeout(timer.current);
      timer.current = setTimeout(() => send(value), multiline ? 350 : 500);
    },
  };
  if (multiline) return <textarea className="wb-textarea" {...common} />;
  return (
    <input
      className={`wb-field${control.numeric ? " is-number" : ""}`}
      {...common}
      inputMode={control.numeric ? "numeric" : undefined}
      onKeyDown={(event) => {
        if (event.key === "Enter") send(text);
      }}
    />
  );
}

/** PoB's list of the notables to anoint with: its search, its sort, and the notables, the one chosen marked. */
export function NodeList({ control, acts }: { control: BenchNodes; acts: ControlActs }) {
  const [tip, setTip] = useState<{ id: number; lines: TipLine[]; at: DOMRect } | null>(null);
  const [pointed, setPointed] = useState<{ id: number; at: DOMRect } | null>(null);
  const win = useRef<Window>(window);
  useEffect(() => {
    if (!pointed || !acts.tip) return;
    let stop = false;
    const timer = setTimeout(() => {
      acts.tip!("notableDB", pointed.id).then(
        (lines) => !stop && lines && setTip({ id: pointed.id, lines, at: pointed.at }),
        () => undefined,
      );
    }, 140);
    return () => {
      stop = true;
      clearTimeout(timer);
    };
  }, [pointed, acts]);
  const sorts: BenchList = { name: "notableDB.sort", kind: "list", enabled: true, choices: control.sorts.map((label) => ({ label })), selected: control.sort, tips: false };
  const search: BenchText = { name: "notableDB.search", kind: "text", enabled: true, value: control.search, numeric: false, prompt: "Search the notables" };
  return (
    <div className="wb-nodes">
      <div className="wb-nodes-bar">
        <TextField control={search} acts={acts} />
        <ChoiceList control={sorts} acts={acts} />
      </div>
      <div className="wb-nodes-list" role="listbox" aria-label="Notables" onScroll={() => setPointed(null)} onPointerLeave={() => setPointed(null)}>
        {control.rows.map((row) => (
          <button
            key={row.id}
            type="button"
            role="option"
            aria-selected={row.id === control.selected}
            className={`wb-node${row.id === control.selected ? " is-chosen" : ""}`}
            disabled={acts.disabled}
            onPointerEnter={(event) => {
              win.current = event.currentTarget.ownerDocument.defaultView ?? window;
              setPointed({ id: row.id, at: event.currentTarget.getBoundingClientRect() });
            }}
            onClick={() => acts.act({ control: "notableDB", select: row.id })}
          >
            <b>{row.name}</b>
            {row.recipe.length > 0 && <small className="wb-recipe">{row.recipe.join(", ")}</small>}
            {row.lines.map((line, index) => (
              <span key={index}>
                <PobText text={line} />
              </span>
            ))}
          </button>
        ))}
        {control.rows.length === 0 && <p className="wb-pop-none">No notable matches.</p>}
      </div>
      {tip && pointed && tip.id === pointed.id && <ChoiceTip lines={tip.lines} anchor={tip.at} win={win.current} />}
    </div>
  );
}

/** One control with the words beside it. */
export function ControlRow({ control, acts, children }: { control: BenchControl; acts: ControlActs; children?: ReactNode }) {
  const label = control.label ? <PobText text={control.label.replace(/:\s*$/, "")} /> : null;
  let widget: ReactNode;
  switch (control.kind) {
    case "list":
      widget = <ChoiceList control={control} acts={acts} />;
      break;
    case "slider":
      widget = <RangeSlider control={control} acts={acts} />;
      break;
    case "text":
      widget = <TextField control={control} acts={acts} multiline={control.name === "edit"} autoFocus={control.name === "edit"} />;
      break;
    case "check":
      widget = <CheckBox control={control} acts={acts} />;
      break;
    case "nodes":
      widget = <NodeList control={control} acts={acts} />;
      break;
    case "button":
      widget = (
        <button
          type="button"
          className="g-btn"
          disabled={acts.disabled || !control.enabled}
          onClick={() => (control.popup && acts.openWindow ? acts.openWindow(control) : acts.act({ control: control.name, click: true }))}
        >
          {control.popup ? `${plainText(control.caption ?? control.name).replace(/\.\.\.$/, "")}…` : plainText(control.caption ?? control.name)}
        </button>
      );
      break;
    default:
      widget = <span className="wb-caption">{control.caption ? <PobText text={control.caption} /> : null}</span>;
  }
  return (
    <div className={`wb-row k-${control.kind}${control.name === "edit" ? " is-edit" : ""}`} data-control={control.name}>
      {label && <span className="wb-label">{label}</span>}
      <span className="wb-widget">
        {widget}
        {children}
      </span>
    </div>
  );
}

function CheckBox({ control, acts }: { control: BenchCheck; acts: ControlActs }) {
  return <input type="checkbox" className="wb-check" checked={control.value} disabled={acts.disabled || !control.enabled} onChange={(event) => acts.act({ control: control.name, check: event.target.checked })} />;
}
