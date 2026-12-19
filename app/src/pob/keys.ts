// The browser's keys and mouse buttons under the names PoB's window gets them by (SimpleGraphic's): "LEFTBUTTON",
// "CTRL", "RETURN", "a", "F5". Letters are lower case whatever Shift does, as PoB compares them ("z" with Ctrl is
// undo).

const NAMED: Record<string, string> = {
  Backspace: "BACK",
  Tab: "TAB",
  Enter: "RETURN",
  Escape: "ESCAPE",
  Shift: "SHIFT",
  Control: "CTRL",
  Alt: "ALT",
  Pause: "PAUSE",
  PageUp: "PAGEUP",
  PageDown: "PAGEDOWN",
  End: "END",
  Home: "HOME",
  ArrowLeft: "LEFT",
  ArrowUp: "UP",
  ArrowRight: "RIGHT",
  ArrowDown: "DOWN",
  Insert: "INSERT",
  Delete: "DELETE",
  PrintScreen: "PRINTSCREEN",
  NumLock: "NUMLOCK",
  ScrollLock: "SCROLLLOCK",
  " ": " ",
};

/** The key's name for PoB, or null for keys PoB doesn't know. */
export function keyName(event: KeyboardEvent): string | null {
  if (NAMED[event.key]) return NAMED[event.key];
  if (/^F([1-9]|1[0-5])$/.test(event.key)) return event.key;
  // Letters and digits by where they are, so Shift and the layout's extra characters don't change them
  const code = /^(?:Key([A-Z])|Digit([0-9])|Numpad([0-9]))$/.exec(event.code);
  if (code) return (code[1] ?? code[2] ?? code[3]).toLowerCase();
  if (event.key.length === 1) return event.key.toLowerCase();
  return null;
}

/** What a key typed, for PoB's OnChar: one printable character, never with Ctrl, Alt or the Windows key held. */
export function typed(event: KeyboardEvent): string | null {
  if (event.ctrlKey || event.metaKey || (event.altKey && !event.getModifierState("AltGraph"))) return null;
  return [...event.key].length === 1 ? event.key : null;
}

const BUTTONS = ["LEFTBUTTON", "MIDDLEBUTTON", "RIGHTBUTTON", "MOUSE4", "MOUSE5"];

export function buttonName(button: number): string | null {
  return BUTTONS[button] ?? null;
}
