// What every window of the app needs: the main one, and the pop-outs that panes are moved into.
// An element in a pop-out belongs to that window's own `HTMLElement`, so `instanceof` against ours fails there:
// these go by tag name instead.

/** Inputs that take no typing: a key pressed while one has the focus (after a click on it) is still a shortcut. */
const NOT_TYPED = new Set(["checkbox", "radio", "button", "submit", "reset", "range", "color"]);

/** Whether a key press went into a field, so it isn't a shortcut. */
export function isTyping(target: EventTarget | null): boolean {
  const tag = (target as Element | null)?.tagName;
  if (tag === "INPUT") return !NOT_TYPED.has((target as HTMLInputElement).type);
  return tag === "TEXTAREA" || tag === "SELECT";
}

/** For `contextmenu`: the web view's own menu ("Save image as", "Inspect") has no place in the app; text fields keep theirs for pasting. */
export function withoutBrowserMenu(event: Event): void {
  const target = event.target as Element | null;
  if (!target?.closest?.("input, textarea, [contenteditable]")) event.preventDefault();
}
