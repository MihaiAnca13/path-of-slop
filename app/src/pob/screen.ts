// Runs PoB's own window (pob/PobView.tsx): gathers the mouse and keys, asks engine 0 for a frame drawn after them, and
// paints it (painter.ts). A frame is asked for only when something happened: input, a change of size, a change of
// the build elsewhere, or work PoB still has in progress. At most one frame is on its way at a time, and at
// most one is asked for per display refresh. While it is hidden nothing is asked for at all.

import { api, errorText, type Edited, type Sheet, type Summary, type TreeState } from "../api";
import { buttonName, keyName, typed } from "./keys";
import { decodeFrame, Painter, type FrameDetails } from "./painter";

interface ScreenEvent {
  type: "down" | "up" | "char";
  key: string;
  double?: boolean;
  x?: number;
  y?: number;
}

interface Details extends FrameDetails {
  summary?: Summary;
  state?: TreeState;
  sheet?: Sheet;
  builds?: boolean;
}

export interface ScreenHooks {
  /** The input edited the build: the build as the other panes should now show it. */
  onEdited(edited: Edited): void;
  /** Something went wrong, or (null) is fine again. */
  onProblem(text: string | null): void;
  /** PoB asked for its build list ("<< Back"): the window shows its own, which opens builds in every engine. */
  onBuilds(): void;
}

/** Wheel movement, in pixels, that counts as one notch of a mouse wheel. */
const NOTCH = 50;
/** Keys the webview keeps for itself: reload and its developer tools. */
const KEPT = new Set(["F5", "F12"]);

export class PobScreen {
  private readonly painter: Painter;
  private events: ScreenEvent[] = [];
  private readonly held = new Set<string>();
  private x = -1;
  private y = -1;
  private paste: string | null = null;
  private wheel = 0;
  private wanted = true;
  private inFlight = false;
  private scheduled = 0;
  private visible = false;
  private disposed = false;
  private readonly observer: ResizeObserver;
  private readonly undo: (() => void)[] = [];

  constructor(
    private readonly canvas: HTMLCanvasElement,
    private readonly hooks: ScreenHooks,
  ) {
    this.painter = new Painter(canvas, () => this.visible && this.painter.paint(), (text) => hooks.onProblem(text));
    this.observer = new ResizeObserver(() => {
      this.visible = canvas.clientWidth > 0 && canvas.clientHeight > 0;
      if (this.visible) this.request();
    });
    this.observer.observe(canvas);

    const on = <K extends keyof HTMLElementEventMap>(target: HTMLElement | Window, type: K, handler: (event: HTMLElementEventMap[K]) => void, options?: AddEventListenerOptions) => {
      target.addEventListener(type, handler as EventListener, options);
      this.undo.push(() => target.removeEventListener(type, handler as EventListener, options));
    };
    on(canvas, "mousemove", (event) => this.move(event));
    on(canvas, "mousedown", (event) => {
      canvas.focus();
      this.move(event);
      const key = buttonName(event.button);
      if (!key) return;
      event.preventDefault();
      this.held.add(key);
      this.push({ type: "down", key, double: event.detail === 2, x: this.x, y: this.y });
      // Until the button is let go, PoB's window follows the mouse outside it too, as PoB's window does
      const follow = (moved: MouseEvent) => this.move(moved);
      const release = (up: MouseEvent) => {
        if (up.button !== event.button) return;
        window.removeEventListener("mousemove", follow);
        window.removeEventListener("mouseup", release);
        this.move(up);
        this.held.delete(key);
        this.push({ type: "up", key, x: this.x, y: this.y });
      };
      window.addEventListener("mousemove", follow);
      window.addEventListener("mouseup", release);
    });
    on(canvas, "contextmenu", (event) => event.preventDefault());
    on(
      canvas,
      "wheel",
      (event) => {
        event.preventDefault();
        this.move(event);
        this.wheel += event.deltaMode === WheelEvent.DOM_DELTA_PIXEL ? event.deltaY : event.deltaY * NOTCH;
        if (Math.abs(this.wheel) < NOTCH) return;
        const key = this.wheel < 0 ? "WHEELUP" : "WHEELDOWN";
        this.wheel = 0;
        this.push({ type: "down", key, x: this.x, y: this.y });
        this.push({ type: "up", key, x: this.x, y: this.y });
      },
      { passive: false },
    );
    on(canvas, "keydown", (event) => {
      const key = keyName(event);
      if (!key || KEPT.has(key)) return;
      // PoB's keys are PoB's: not also the window's own shortcuts (Ctrl+Z, P, /)
      event.preventDefault();
      event.stopPropagation();
      this.held.add(key);
      this.push({ type: "down", key });
      const character = typed(event);
      if (character) this.push({ type: "char", key: character });
      // Ctrl+V: the paste event that follows brings the clipboard's text
      if (key === "v" && event.ctrlKey) this.pasting();
    });
    on(canvas, "keyup", (event) => {
      const key = keyName(event);
      if (!key || KEPT.has(key)) return;
      event.preventDefault();
      event.stopPropagation();
      this.held.delete(key);
      this.push({ type: "up", key });
    });
    on(canvas, "blur", () => {
      // Keys let go while another window had the focus would otherwise stay held
      for (const key of this.held) if (!key.endsWith("BUTTON")) this.push({ type: "up", key });
      for (const key of [...this.held]) if (!key.endsWith("BUTTON")) this.held.delete(key);
    });
  }

  /** The build changed elsewhere: draw it again. */
  invalidate(): void {
    this.request();
  }

  dispose(): void {
    this.disposed = true;
    if (this.scheduled) cancelAnimationFrame(this.scheduled);
    this.observer.disconnect();
    for (const undo of this.undo) undo();
    this.painter.dispose();
  }

  private pasting(): void {
    navigator.clipboard
      .readText()
      .then((text) => {
        this.paste = text;
        this.request();
      })
      .catch(() => {
        // Nothing to paste then, rather than waiting for ever
        this.paste = "";
        this.request();
      });
  }

  private move(event: MouseEvent): void {
    const box = this.canvas.getBoundingClientRect();
    this.x = Math.round(event.clientX - box.left);
    this.y = Math.round(event.clientY - box.top);
    this.request();
  }

  private push(event: ScreenEvent): void {
    this.events.push(event);
    this.request();
  }

  private request(): void {
    this.wanted = true;
    this.schedule();
  }

  private schedule(): void {
    if (!this.wanted || this.inFlight || this.scheduled || !this.visible || this.disposed) return;
    this.scheduled = requestAnimationFrame(() => {
      this.scheduled = 0;
      this.fetch();
    });
  }

  private fetch(): void {
    if (this.disposed) return;
    // A paste waits for the clipboard's text, which comes a moment after the key
    if (this.events.some((event) => event.key === "v" && event.type === "down") && this.paste === null && this.held.has("CTRL")) {
      setTimeout(() => this.request(), 30);
      this.wanted = false;
      return;
    }
    this.wanted = false;
    this.inFlight = true;
    const events = this.events;
    this.events = [];
    const paste = this.paste;
    this.paste = null;
    const request = {
      width: Math.max(1, Math.round(this.canvas.clientWidth)),
      height: Math.max(1, Math.round(this.canvas.clientHeight)),
      x: this.x,
      y: this.y,
      keys: [...this.held],
      events,
      time: Math.round(performance.now()),
      paste,
    };
    api
      .pobFrame(request)
      .then((bytes) => {
        if (this.disposed) return;
        const frame = decodeFrame<Details>(bytes);
        this.painter.paint(frame);
        const details = frame.details;
        if (typeof details.copy === "string") navigator.clipboard.writeText(details.copy).catch(() => undefined);
        // Links PoB opens (its Import tab, trade searches) wait for the issue on what PoB asks of its host
        if (details.edited && details.summary && details.state && details.sheet) {
          this.hooks.onEdited({ summary: details.summary, state: details.state, sheet: details.sheet, ms: 0 });
        }
        if (details.builds) this.hooks.onBuilds();
        if (details.busy) this.wanted = true;
        this.hooks.onProblem(null);
      })
      .catch((error: unknown) => this.hooks.onProblem(errorText(error)))
      .finally(() => {
        this.inFlight = false;
        this.schedule();
      });
  }
}
