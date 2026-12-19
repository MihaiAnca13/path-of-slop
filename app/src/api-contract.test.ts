// The window and the program have to agree on the commands and the names of their arguments, and nothing else
// checks that: the window calls them through Tauri's `invoke`, which only fails when the thing is clicked.

import { readFileSync, readdirSync } from "node:fs";
import { describe, expect, it } from "vitest";

const read = (path: string) => readFileSync(new URL(path, import.meta.url), "utf8");

/** The characters of `source` from `at` to just past the one it closes on. */
function through(source: string, at: number): number {
  const pairs: Record<string, string> = { "<": ">", "(": ")", "{": "}", "[": "]" };
  const open = source[at];
  const close = pairs[open];
  let depth = 0;
  for (let index = at; index < source.length; index++) {
    if (source[index] === open) depth++;
    else if (source[index] === close && --depth === 0) return index + 1;
  }
  throw new Error(`no ${close} after ${source.slice(at, at + 40)}`);
}

/** The arguments of `source`, split where they are separated (shallowest brackets only). */
function split(source: string, separator: string): string[] {
  const parts: string[] = [];
  let depth = 0;
  let start = 0;
  for (let index = 0; index < source.length; index++) {
    const character = source[index];
    if ("(<[{".includes(character)) depth++;
    else if (">)]}".includes(character)) depth--;
    else if (character === separator && depth === 0) {
      parts.push(source.slice(start, index));
      start = index + 1;
    }
  }
  parts.push(source.slice(start));
  return parts.map((part) => part.trim()).filter(Boolean);
}

export interface Command {
  name: string;
  /** The keys of the window's argument object, as it writes them. */
  keys: string[];
}

/** Every command the window asks for, in src/api.ts. */
export function asked(): Command[] {
  const sources = readdirSync(new URL(".", import.meta.url), { recursive: true })
    .filter((name) => /\.tsx?$/.test(String(name)) && !String(name).endsWith(".test.ts"))
    .map((name) => read(`./${name}`));
  const source = sources.join("\n");
  const commands: Command[] = [];
  for (let at = source.indexOf("invoke"); at >= 0; at = source.indexOf("invoke", at + 1)) {
    let index = at + "invoke".length;
    // The type the answer is cast to, which may hold brackets of its own: no reply does, but the tooltip's does
    if (source[index] === "<") index = through(source, index);
    const call = /^\("([a-z_]+)"/.exec(source.slice(index));
    if (!call) continue;
    const after = index + call[0].length;
    const object = /^\s*,\s*\{/.exec(source.slice(after));
    const brace = after + (object?.[0].length ?? 0) - 1;
    const keys = object ? split(source.slice(brace + 1, through(source, brace) - 1), ",").map((part) => part.split(":")[0].trim()) : [];
    commands.push({ name: call[1], keys });
  }
  return commands;
}

/** Every command the program answers, with the arguments the window can give it, in src-tauri/src/main.rs. */
export function answered(): Command[] {
  const source = read("../src-tauri/src/main.rs");
  const handlers = /generate_handler!\[([\s\S]*?)\]/.exec(source);
  if (!handlers) throw new Error("no generate_handler! in src-tauri/src/main.rs");
  return split(handlers[1].replace(/\/\/[^\n]*/g, ""), ",").map((path) => {
    const parts = path.split("::");
    const name = parts.pop()!;
    const commandSource = parts.length ? read(`../src-tauri/src/${parts.join("/")}.rs`) : source;
    const at = commandSource.search(new RegExp(`#\\[tauri::command\\]\\s*(?:pub\\s+)?(?:async\\s+)?fn ${name}\\s*\\(`));
    if (at < 0) throw new Error(`no fn ${name} in src-tauri/src/main.rs`);
    const open = commandSource.indexOf("(", at);
    const params = split(commandSource.slice(open + 1, through(commandSource, open) - 1), ",");
    const keys = params
      // Arguments Tauri fills in itself: what the program is, and the window it acts on
      .filter((param) => !/State<|AppHandle|WebviewWindow|tauri::Window/.test(param))
      .map((param) => param.split(":")[0].trim().replace(/_([a-z])/g, (_, letter: string) => letter.toUpperCase()));
    return { name, keys };
  });
}

describe("the commands the window asks for", () => {
  it("are the commands the program answers, and no others", () => {
    expect([...new Set(asked().map((command) => command.name))].sort()).toEqual(answered().map((command) => command.name).sort());
  });

  it("give each command the arguments it takes", () => {
    const answered_ = new Map(answered().map((command) => [command.name, command.keys]));
    for (const command of asked()) expect([command.name, command.keys.slice().sort()]).toEqual([command.name, answered_.get(command.name)!.sort()]);
  });
});
