// The item viewer's state in the window: the item as its text, the PoB window open over it (Craft item, the text,
// Add modifier, Anoint, Corrupt), and the requests that change them. The engine keeps nothing between requests, so
// each request carries the item as the one before left it: they go one at a time, in order. A slider dragged or a
// field typed into sends only its latest value while an earlier request is on its way.

import { useCallback, useEffect, useRef, useState } from "react";
import { api, errorText, type BenchAct, type BenchAnswer, type BenchItem, type BenchPopup, type BenchRequest, type BenchWindow, type ItemRef, type TipLine } from "../../api";

/** How the viewer was opened: PoB's "Craft item...", "Create custom..." (with text to start from), Ctrl+V with an
 *  item's text, or an item of a list (the build's opens to be changed in place). */
export type BenchStart = { kind: "craft" } | { kind: "text"; text?: string } | { kind: "paste"; text: string } | { kind: "item"; ref: ItemRef };

/** One of PoB's windows, open over the viewer: what was done in it, in order, and how it is now. */
export interface OpenWindow {
  name: BenchWindow;
  slot?: number;
  set: BenchAct[];
  view: BenchPopup;
  /** PoB's tooltip for what the window would make: the base chosen, or the item with the change. */
  preview?: TipLine[];
  /** The lines of that item PoB can't read (the text window's). */
  unread?: string[];
}

export interface BenchState {
  item: BenchItem | null;
  window: OpenWindow | null;
  error: string | null;
  /** A request is on its way. */
  busy: boolean;
  /** The first request has been answered. */
  started: boolean;
}

/** The control of each window whose tooltip shows what the window would make. */
const PREVIEW: Record<BenchWindow, string> = { craft: "base", text: "save", modifier: "save", anoint: "save", corrupt: "save" };

interface Job {
  /** Jobs with the same key replace one another while they wait: only the latest is sent. */
  key?: string;
  make(now: BenchState): BenchRequest | null;
  failed?(error: string): void;
  done?(): void;
}

/** The item the window holds, for a request. */
function holding(now: BenchState, rest: BenchRequest): BenchRequest {
  return now.item ? { raw: now.item.raw, id: now.item.id, ui: now.item.ui, ...rest } : rest;
}

function windowRequest(name: BenchWindow, slot: number | undefined, set: BenchAct[]): BenchRequest["popup"] {
  return { name, slot, set, tip: { control: PREVIEW[name] } };
}

/** The acts of a window with one more: an earlier act on the same control goes, as the new one supersedes it. */
function withAct(set: BenchAct[], act: BenchAct): BenchAct[] {
  return [...set.filter((each) => each.control !== act.control), act];
}

export interface Bench {
  state: BenchState;
  /** Does something in the viewer. */
  act(act: BenchAct, key?: string): void;
  /** Opens one of PoB's windows over the item. */
  open(name: BenchWindow, slot?: number): void;
  /** Does something in the open window. */
  set(act: BenchAct, key?: string): void;
  /** Presses the open window's "save" button (Create, Save, Add, Anoint, Corrupt). */
  press(): void;
  /** Closes the open window without its change. */
  dismiss(): void;
  /** PoB's tooltip for a choice of a list: in the open window when one is open, else in the viewer. Null when a newer
   *  tooltip overtook it. */
  tip(control: string, index: number): Promise<TipLine[] | null>;
  clearError(): void;
}

/** The viewer, opened as `start` says, for the build as `generation` names it: after an edit of the build the item's
 *  tooltip and comparisons are asked again. */
export function useBench(start: BenchStart, generation: string): Bench {
  const [state, setState] = useState<BenchState>({ item: null, window: null, error: null, busy: true, started: false });
  const now = useRef(state);
  const jobs = useRef<Job[]>([]);
  const running = useRef(false);
  const alive = useRef(true);

  const update = useCallback((change: Partial<BenchState>) => {
    now.current = { ...now.current, ...change };
    if (alive.current) setState(now.current);
  }, []);

  const apply = useCallback(
    (request: BenchRequest, answer: BenchAnswer) => {
      const change: Partial<BenchState> = { error: null, started: true };
      if (request.open !== undefined || request.raw !== undefined || answer.bench) change.item = answer.bench ?? null;
      if (request.popup) {
        change.window = answer.popup
          ? { name: request.popup.name, slot: request.popup.slot, set: request.popup.set ?? [], view: answer.popup, preview: answer.tip, unread: answer.unread }
          : null;
      }
      update(change);
    },
    [update],
  );

  const pump = useCallback(async () => {
    if (running.current) return;
    running.current = true;
    update({ busy: true });
    while (jobs.current.length > 0 && alive.current) {
      const job = jobs.current.shift()!;
      const request = job.make(now.current);
      if (!request) continue;
      try {
        const answer = await api.itemBench(request);
        if (!answer || !alive.current) continue;
        apply(request, answer);
        job.done?.();
        // "Create" on a unique goes on to PoB's text window, as in PoB
        if (answer.next === "text") jobs.current.unshift({ make: (at) => holding(at, { popup: windowRequest("text", undefined, []) }) });
      } catch (error) {
        const text = errorText(error);
        update({ error: text, started: true });
        job.failed?.(text);
      }
    }
    running.current = false;
    update({ busy: false });
  }, [apply, update]);

  const enqueue = useCallback(
    (job: Job) => {
      const waiting = job.key === undefined ? -1 : jobs.current.findIndex((each) => each.key === job.key);
      if (waiting >= 0) jobs.current[waiting] = job;
      else jobs.current.push(job);
      void pump();
    },
    [pump],
  );

  // The first request: what opens the viewer
  useEffect(() => {
    alive.current = true;
    const textWindow = (text?: string, done?: () => void): Job => ({ make: () => ({ popup: windowRequest("text", undefined, text ? [{ control: "edit", text }] : []) }), done });
    if (start.kind === "craft") enqueue({ make: () => ({ popup: windowRequest("craft", undefined, []) }) });
    else if (start.kind === "text") enqueue(textWindow(start.text));
    else if (start.kind === "paste")
      enqueue({
        make: () => ({ open: { paste: start.text } }),
        // What PoB can't read goes to its text window, to be put right there
        failed: (error) => jobs.current.unshift(textWindow(start.text, () => update({ error }))),
      });
    else enqueue({ make: () => ({ open: start.ref }) });
    return () => {
      alive.current = false;
      jobs.current = [];
    };
    // Opened once: a new start is a new viewer (the dialog's key)
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  // After an edit of the build (undo, a change in another pane) the comparisons are asked again
  const seen = useRef(generation);
  useEffect(() => {
    if (seen.current === generation) return;
    seen.current = generation;
    enqueue({
      key: "refresh",
      make: (at) => {
        if (at.window) return holding(at, { popup: windowRequest(at.window.name, at.window.slot, at.window.set) });
        return at.item ? holding(at, {}) : null;
      },
    });
  }, [generation, enqueue]);

  const act = useCallback((what: BenchAct, key?: string) => enqueue({ key, make: (at) => (at.item ? holding(at, { act: what }) : null) }), [enqueue]);

  const open = useCallback((name: BenchWindow, slot?: number) => enqueue({ make: (at) => holding(at, { popup: windowRequest(name, slot, []) }) }), [enqueue]);

  const set = useCallback(
    (what: BenchAct, key?: string) =>
      enqueue({
        key,
        make: (at) => (at.window ? holding(at, { popup: windowRequest(at.window.name, at.window.slot, withAct(at.window.set, what)) }) : null),
      }),
    [enqueue],
  );

  const press = useCallback(
    () =>
      enqueue({
        make: (at) => (at.window ? holding(at, { popup: { name: at.window.name, slot: at.window.slot, set: at.window.set, press: "save" } }) : null),
      }),
    [enqueue],
  );

  const dismiss = useCallback(() => {
    // A change still waiting was for the window
    jobs.current = jobs.current.filter((job) => job.key === "refresh");
    update({ window: null, error: null });
  }, [update]);

  const tip = useCallback(async (control: string, index: number) => {
    const at = now.current;
    const request = at.window
      ? holding(at, { popup: { name: at.window.name, slot: at.window.slot, set: at.window.set, tip: { control, index } } })
      : holding(at, { tip: { control, index } });
    const answer = await api.itemBench(request, true);
    return answer?.tip ?? null;
  }, []);

  const clearError = useCallback(() => update({ error: null }), [update]);

  return { state, act, open, set, press, dismiss, tip, clearError };
}

/** The rarity a tooltip's name is coloured in, for one without an item to say it (a base in the Craft window). */
export function rarityOfLines(lines: TipLine[] | undefined): string | undefined {
  const first = lines?.find((line) => line && line[1] >= 20);
  if (!first) return undefined;
  const code = first[0].toLowerCase();
  if (code.includes("af6025")) return "UNIQUE";
  if (code.includes("ffff77")) return "RARE";
  if (code.includes("8888ff")) return "MAGIC";
  return "NORMAL";
}

/** Whether a paste is an item's text, as the game copies it (Ctrl+C on an item) or PoB writes it. */
export function isItemText(text: string): boolean {
  return /^\s*(Item Class: [^\n]*\r?\n)?Rarity: /i.test(text);
}
