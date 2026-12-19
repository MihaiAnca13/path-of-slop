// An item's tooltip as the game draws it, with PoB's own lines, and what the build would gain or lose by the item.

import { useMemo, type CSSProperties, type Ref } from "react";
import type { ItemSlot, TipLine } from "../../api";
import { cssUrl, useGameArt } from "../../gameart";
import { PobText, plainText } from "../../text/PobText";
import { rarityOf } from "./model";

type Line = TipLine;

/** One line of what the build would gain or lose: a figure and its share, or a line PoB words otherwise. */
export interface Change {
  kind: "up" | "down" | "";
  key: string;
  figure?: string;
  percent?: string;
  /** PoB's own text, for a line that isn't a figure ("Minion:"). */
  text?: string;
}

/** One of the comparisons at the end of PoB's tooltip: removing the item, equipping it somewhere, a flask on or off. */
export interface Comparison {
  /** Equipping or activating: what the build gains by the item, not what it loses without it. */
  gain: boolean;
  /** Where and in place of what, for equipping. */
  note?: string;
  changes: Change[];
}

/** The heading PoB starts a comparison with (ItemsTab:AddItemTooltip). */
const HEAD = /^(Removing|Equipping|Activating|Deactivating) this (?:item|flask|charm)(?: in (.+?))?(?: from .+?)? will give you:/;
/** "-1,405 Effective Hit Pool (-34.5%)" */
const FIGURE = /^([+-][\d,.]+%?)\s+(.*?)(?:\s+\(([+-][\d.,]+%)\))?$/;
const REPLACING = /^\(replacing (.+)\)$/;

const minus = (text: string) => text.replace(/^-/, "−");

/** PoB's tooltip, split into the name, the item's own lines, and the comparisons it ends with. PoB's hints about its
 *  own keys ("Tip: …") don't apply here and are left out. */
export function splitTooltip(lines: Line[]) {
  const kept = lines.filter((line) => !line || !plainText(line[0]).startsWith("Tip:"));
  const cut = kept.findIndex((line) => line && HEAD.test(plainText(line[0]).trim()));
  const own = cut < 0 ? kept : kept.slice(0, cut);
  // One separator where dropping the tips left two in a row, none at either end
  const text = own.filter((line, index, all) => line || (index > 0 && all[index - 1] !== false));
  while (text.length > 0 && text[0] === false) text.shift();
  while (text.length > 0 && text[text.length - 1] === false) text.pop();
  // The name: the first lines in PoB's large size (one for normal and magic items, two for rare and unique)
  let named = 0;
  while (named < 2 && named < text.length && text[named] !== false && (text[named] as [string, number])[1] >= 20) named++;
  const names = text.slice(0, named).map((line) => plainText((line as [string, number])[0]).trim());
  const body = text.slice(named);
  while (body.length > 0 && body[0] === false) body.shift();

  const comparisons: Comparison[] = [];
  for (const line of cut < 0 ? [] : kept.slice(cut)) {
    if (!line) continue;
    const plain = plainText(line[0]).trim();
    if (!plain) continue;
    const head = HEAD.exec(plain);
    if (head) {
      comparisons.push({ gain: head[1] === "Equipping" || head[1] === "Activating", note: head[2] ? `In ${head[2]}` : undefined, changes: [] });
      continue;
    }
    const current = comparisons[comparisons.length - 1];
    const replacing = REPLACING.exec(plain);
    if (replacing) {
      current.note = `${current.note ?? "In its slot"}, in place of ${replacing[1]}`;
      continue;
    }
    const code = line[0].toLowerCase();
    const kind = code.includes("dd0022") ? "down" : code.includes("33ff77") ? "up" : "";
    const figure = FIGURE.exec(plain);
    current.changes.push(figure ? { kind, key: figure[2], figure: minus(figure[1]), percent: figure[3] ? minus(figure[3]) : undefined } : { kind, key: plain, text: line[0] });
  }
  return { names, body, comparisons };
}

const FIRE_RUNE = /\bDesert Rune\b/i;

/** An item's rune sockets, filled or empty: on the item in the doll (`runes`) or in the tooltip (`tt-sockets`).
 *  The game draws a fire rune's socket in its own picture; any other rune is its own picture in an empty socket. */
export function RuneSockets({ item, className }: { item: ItemSlot; className: string }) {
  const art = useGameArt();
  const runes = Array.from({ length: item.sockets }, (_, index) => item.runes[index] ?? false);
  return (
    <span className={className}>
      {runes.map((rune, index) =>
        !rune ? (
          <i key={index} title="Empty rune socket" />
        ) : FIRE_RUNE.test(rune) ? (
          <i key={index} className="fire" title={rune} />
        ) : (
          <i key={index} className="has-rune" title={rune} style={{ "--rune": cssUrl(art.url(art.rune(rune))) } as CSSProperties} />
        ),
      )}
    </span>
  );
}

function ItemLine({ line, item, onToggle }: { line: Exclude<TipLine, false>; item: ItemSlot; onToggle?(key: number): void }) {
  const [text, size, key, off] = line;
  const plain = plainText(text);
  // PoB writes the sockets as letters ("Sockets: S S"); the game draws them
  if (plain.startsWith("Sockets:") && item.sockets > 0) {
    return (
      <p>
        <span className="g-prop">Sockets: </span>
        <RuneSockets item={item} className="tt-sockets" />
      </p>
    );
  }
  // A unique's flavour text is in the unique colour, in italics in the game
  const flavour = rarityOf(item) === "unique" && /^\^xAF6025/i.test(text);
  const look = size <= 14 ? "g-small" : flavour ? "g-flavour" : "";
  // In the item viewer a line of the item is switched off and on by a click, as in PoB's
  if (key !== undefined && onToggle) {
    return (
      <p className={`${look} tt-toggle${off ? " is-off" : ""}`}>
        <button type="button" title={off ? "Switched off: click to count it again" : "Click to switch this line off"} aria-pressed={!off} onClick={() => onToggle(key)}>
          <PobText text={text} />
        </button>
      </p>
    );
  }
  return (
    <p className={look || undefined}>
      <PobText text={text} />
    </p>
  );
}

function Changes({ comparison }: { comparison: Comparison }) {
  return (
    <div className="diff">
      <p className="diff-head">{comparison.gain ? "With it" : "Without it"}</p>
      {comparison.note && <p className="diff-note">{comparison.note}</p>}
      <ul>
        {comparison.changes.map((change, index) =>
          change.text !== undefined ? (
            <li key={index} className={`${change.kind} g-wide`}>
              <span className="k">
                <PobText text={change.text} />
              </span>
            </li>
          ) : (
            <li key={index} className={change.kind}>
              <span className="k">{change.key}</span>
              <span className="v">{change.figure}</span>
              <span className="p">{change.percent ?? ""}</span>
            </li>
          ),
        )}
      </ul>
    </div>
  );
}

/** The game's tooltip for an item: the name plate for its rarity, PoB's lines between the game's separators, then
 *  what the build would be like without it (or with it, for an item PoB doesn't use now). With `onToggle` the item's
 *  own lines are buttons that switch a line off and on (the item viewer's). */
export function ItemTooltip({ item, className = "", style, ref, onToggle }: { item: ItemSlot; className?: string; style?: CSSProperties; ref?: Ref<HTMLDivElement>; onToggle?(key: number): void }) {
  const { names, body, comparisons } = useMemo(() => splitTooltip(item.lines), [item.lines]);
  const plate = names.length > 0 ? names : [item.title ?? item.name, ...(item.title && item.base ? [item.base] : [])];
  // A long magic name ("Undiluted Gargantuan Life Flask of the Distiller") gets a smaller type, to stay in two lines
  const long = plate.some((name) => name.length > 26);
  return (
    <div ref={ref} className={`tt g-tt r-${rarityOf(item)} ${className}`} style={style}>
      <div className={`plate${plate.length > 1 ? " two" : ""}${long ? " long" : ""}`} title={long ? plate.join(", ") : undefined}>
        <span>
          <span>
            {plate.map((name, index) => (
              <b key={index}>{name}</b>
            ))}
          </span>
        </span>
      </div>
      {body.length > 0 && (
        <div className="tt-body">
          {body.map((line, index) => (line ? <ItemLine key={index} line={line} item={item} onToggle={onToggle} /> : <div key={index} className="tt-sep" />))}
        </div>
      )}
      {comparisons.map((comparison, index) => (
        <Changes key={index} comparison={comparison} />
      ))}
    </div>
  );
}
