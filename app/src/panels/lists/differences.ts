// PoB's differences at the end of a tooltip ("Equipping this item in Gloves will give you:", "Selecting this gem will
// give you:"), split off the tooltip and read line by line, and the Ctrl+D switch that hides and shows them.

import { useSyncExternalStore } from "react";
import { plainText } from "../../text/PobText";

export type Line = [text: string, size: number] | false;

/** One stat of a difference: PoB's line "+1,234.5 Total DPS (+12.3%)", read into its parts. */
export interface DiffRow {
  /** Better or worse for the build, by PoB's colour for the line. */
  kind: "up" | "down" | "";
  stat: string;
  change?: string;
  percent?: string;
  /** PoB's own text, for a line that isn't a figure ("Minion:"). */
  text?: string;
}

export interface DiffBlock {
  /** PoB's heading, as it words it: "Equipping this item in Gloves will give you:". */
  head: string;
  rows: DiffRow[];
}

/** A heading of PoB's differences: "<doing> this <thing> [in|from <slot>] will give you:". */
const HEAD = /will give you:$/;
/** "+1,234.5 Total DPS (+12.3%)", "-12% Fire Resistance" */
const FIGURE = /^([+-][\d,.]+%?)\s+(.*?)(?:\s+\(([+-][\d.,]+%)\))?$/;

const minus = (text: string) => text.replace(/^-/, "−");

/** The tooltip's own lines, and the differences it ends with. PoB's hints about its own keys ("Tip: …") are left out. */
export function splitDifferences(lines: Line[]): { own: Line[]; blocks: DiffBlock[] } {
  const kept = lines.filter((line) => !line || !plainText(line[0]).trim().startsWith("Tip:"));
  const cut = kept.findIndex((line) => line && HEAD.test(plainText(line[0]).trim()));
  const own = cut < 0 ? kept : kept.slice(0, cut);
  while (own.length > 0 && own[own.length - 1] === false) own.pop();
  const blocks: DiffBlock[] = [];
  for (const line of cut < 0 ? [] : kept.slice(cut)) {
    if (!line) continue;
    const plain = plainText(line[0]).trim();
    if (!plain) continue;
    if (HEAD.test(plain)) {
      blocks.push({ head: plain, rows: [] });
      continue;
    }
    const code = line[0].toLowerCase();
    const kind = code.includes("dd0022") ? "down" : code.includes("33ff77") ? "up" : "";
    const figure = FIGURE.exec(plain);
    blocks[blocks.length - 1].rows.push(figure ? { kind, stat: figure[2], change: minus(figure[1]), percent: figure[3] ? minus(figure[3]) : undefined } : { kind, stat: plain, text: line[0] });
  }
  return { own, blocks };
}

// --- Ctrl+D: PoB's key for showing the differences in tooltips, kept between sessions ---

const KEY = "pob.listDiffs";
let shown = localStorage.getItem(KEY) !== "off";
const listeners = new Set<() => void>();

function toggle(): void {
  shown = !shown;
  localStorage.setItem(KEY, shown ? "on" : "off");
  for (const listener of listeners) listener();
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => listeners.delete(listener);
};

/** Whether the list view's tooltips show PoB's differences. */
export function useDifferences(): boolean {
  return useSyncExternalStore(subscribe, () => shown);
}

/** The windows that listen for Ctrl+D, and how many list panes in each want it: one listener per window, however
 *  many lists it shows. */
const listening = new Map<Window, number>();

function onKey(event: KeyboardEvent): void {
  if (event.ctrlKey && !event.altKey && !event.shiftKey && !event.metaKey && event.key.toLowerCase() === "d" && !event.repeat) {
    event.preventDefault();
    toggle();
  }
}

/** Ctrl+D in the window `win` hides and shows the differences, while the caller is there. Returns the way to stop. */
export function listenForDifferences(win: Window): () => void {
  const count = listening.get(win) ?? 0;
  if (count === 0) win.addEventListener("keydown", onKey);
  listening.set(win, count + 1);
  return () => {
    const left = (listening.get(win) ?? 1) - 1;
    if (left > 0) listening.set(win, left);
    else {
      listening.delete(win);
      win.removeEventListener("keydown", onKey);
    }
  };
}
