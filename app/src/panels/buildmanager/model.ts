// The build manager's list, worked out as PoB's builds screen does it (src/Modules/BuildListHelpers.lua): which
// builds and folders a place shows, the search with its `class:` filter, and the four ways to sort.

import type { BuildDir, BuildEntry, BuildList } from "../../api";

export type SortMode = "NAME" | "CLASS" | "EDITED" | "LEVEL";

/** PoB's sort box, in its order. */
export const SORTS: { mode: SortMode; label: string }[] = [
  { mode: "NAME", label: "Sort by Name" },
  { mode: "CLASS", label: "Sort by Class" },
  { mode: "EDITED", label: "Sort by Last Edited" },
  { mode: "LEVEL", label: "Sort by Level" },
];

/** A place in the builds folders: which of them, and the folder below it, "/" between the names ("" for its top). */
export interface Location {
  root: number;
  folder: string;
}

export const TOP: Location = { root: 0, folder: "" };

/** One line of the list. `sub` is where it is below the place shown, for search results from deeper folders. */
export type Row =
  | { kind: "build"; path: string; name: string; sub: string; build: BuildEntry }
  | { kind: "folder"; path: string; name: string; sub: string; dir: BuildDir; builds: number }
  /** Another builds folder (PoB run from this checkout), shown at the top of the first. */
  | { kind: "root"; path: string; name: string; sub: string; root: number; builds: number };

export function sameLocation(a: Location, b: Location): boolean {
  return a.root === b.root && a.folder === b.folder;
}

/** The folder a folder is in: "League" for "League/Witch", "" for "League". */
export function parentFolder(folder: string): string {
  const cut = folder.lastIndexOf("/");
  return cut < 0 ? "" : folder.slice(0, cut);
}

/** Whether `folder` is `base` or below it. */
function within(folder: string, base: string): boolean {
  return base === "" || folder === base || folder.startsWith(base + "/");
}

/** What a builds folder is called in the path: PoB's "Builds" for the first; the others by where they are. */
export function rootLabel(list: BuildList, root: number): string {
  if (root === 0) return "Builds";
  const parts = (list.folders[root] ?? "").split(/[\\/]/).filter(Boolean);
  return parts.length > 1 ? `Builds in ${parts[parts.length - 2]}` : `Builds ${root + 1}`;
}

/** The path above the list: "Builds ▸ League ▸ …", each a place to go to. */
export function crumbs(list: BuildList, at: Location): { label: string; location: Location }[] {
  const out = [{ label: rootLabel(list, 0), location: TOP }];
  if (at.root !== 0) out.push({ label: rootLabel(list, at.root), location: { root: at.root, folder: "" } });
  let folder = "";
  for (const part of at.folder.split("/").filter(Boolean)) {
    folder = folder ? `${folder}/${part}` : part;
    out.push({ label: part, location: { root: at.root, folder } });
  }
  return out;
}

/** The absolute path of a place, for making folders and saving into it. */
export function locationPath(list: BuildList, at: Location): string | null {
  if (at.folder === "") return list.folders[at.root] ?? null;
  return list.dirs.find((dir) => dir.root === at.root && dir.folder === at.folder)?.path ?? null;
}

/** The place a row stands for when it is gone into or dropped onto; null for a build. */
export function rowLocation(row: Row): Location | null {
  if (row.kind === "folder") return { root: row.dir.root, folder: row.dir.folder };
  if (row.kind === "root") return { root: row.root, folder: "" };
  return null;
}

/** Where a row is: the place that lists it without a search. */
export function rowParent(row: Row): Location | null {
  if (row.kind === "build") return row.build.root === undefined ? null : { root: row.build.root, folder: row.build.folder };
  if (row.kind === "folder") return { root: row.dir.root, folder: parentFolder(row.dir.folder) };
  return null;
}

/** PoB's naturalSortCompare (src/Modules/Common.lua): runs of digits compare as numbers, letters without case first. */
export function naturalCompare(a: string, b: string): number {
  const less = (x: string, y: string): boolean => {
    const run = /(\D*?)(\d+)/y;
    let xi = 0;
    let yi = 0;
    for (;;) {
      run.lastIndex = xi;
      const xm = run.exec(x);
      run.lastIndex = yi;
      const ym = run.exec(y);
      let xs: string, ys: string;
      if (!xm || !ym) {
        xs = x.slice(xi);
        ys = y.slice(yi);
      } else {
        xs = xm[1];
        ys = ym[1];
      }
      const xu = xs.toUpperCase();
      const yu = ys.toUpperCase();
      if (xu !== yu) return xu < yu;
      if (xs !== ys) return xs < ys;
      if (!xm || !ym) return x < y;
      const xn = Number(xm[2]);
      const yn = Number(ym[2]);
      if (xn !== yn) return xn < yn;
      if (xm[2] !== ym[2]) return xm[2] < ym[2];
      xi += xm[0].length;
      yi += ym[0].length;
    }
  };
  if (less(a, b)) return -1;
  if (less(b, a)) return 1;
  return 0;
}

/** The ascendancy as PoB reads it from a file's header: a build saved by PoB says "None" when it has none. */
function ascendancyOf(build: BuildEntry): string | undefined {
  return build.ascendancy ?? (build.className ? "None" : undefined);
}

/** PoB's BuildListHelpers.SortList: folders first, then builds, each in the order of the mode. */
export function sortRows(rows: Row[], mode: SortMode): Row[] {
  const fileName = (row: Row) => (row.kind === "build" ? row.name + ".xml" : row.name);
  const modified = (row: Row) => (row.kind === "build" ? row.build.modified : row.kind === "folder" ? row.dir.modified : 0);
  return [...rows].sort((a, b) => {
    const aFolder = a.kind !== "build";
    const bFolder = b.kind !== "build";
    if (aFolder !== bFolder) return aFolder ? -1 : 1;
    if (mode === "EDITED") {
      const byTime = modified(b) - modified(a);
      return byTime !== 0 ? byTime : naturalCompare(fileName(a), fileName(b));
    }
    if (a.kind !== "build" || b.kind !== "build") return naturalCompare(a.name, b.name);
    if (mode === "CLASS") {
      const [ac, bc] = [a.build.className ?? undefined, b.build.className ?? undefined];
      if (ac === undefined && bc !== undefined) return -1;
      if (ac !== undefined && bc === undefined) return 1;
      if (ac !== undefined && bc !== undefined && ac !== bc) return ac < bc ? -1 : 1;
      const [aa, ba] = [ascendancyOf(a.build), ascendancyOf(b.build)];
      if (aa === undefined && ba !== undefined) return -1;
      if (aa !== undefined && ba === undefined) return 1;
      if (aa !== undefined && ba !== undefined && aa !== ba) return aa < ba ? -1 : 1;
    } else if (mode === "LEVEL") {
      const [al, bl] = [a.build.level ?? undefined, b.build.level ?? undefined];
      if (al !== undefined && bl === undefined) return 1;
      if (al === undefined && bl !== undefined) return -1;
      if (al !== undefined && bl !== undefined && al !== bl) return al - bl;
    }
    return naturalCompare(fileName(a), fileName(b));
  });
}

/** PoB's MatchEntry: every word must match. `class:x` matches the class, the ascendancy or a folder's name; another
 *  word matches the name, a folder's name, the class, the ascendancy or the folder the entry is in. */
function matches(row: Row, terms: string[]): boolean {
  const build = row.kind === "build" ? row.build : null;
  const className = build?.className?.toLowerCase();
  const ascendancy = build ? ascendancyOf(build)?.toLowerCase() : undefined;
  const folderName = row.kind !== "build" ? row.name.toLowerCase() : undefined;
  const buildName = build ? row.name.toLowerCase() : undefined;
  const subPath = row.kind === "build" ? (build!.folder ? build!.folder + "/" : "") : row.kind === "folder" ? (parentFolder(row.dir.folder) ? parentFolder(row.dir.folder) + "/" : "") : "";
  const has = (text: string | undefined, term: string) => text !== undefined && text.includes(term);
  return terms.every((term) => {
    const lower = term.toLowerCase();
    if (lower.startsWith("class:")) {
      const value = lower.slice(6);
      return value === "" || has(className, value) || has(ascendancy, value) || has(folderName, value);
    }
    return has(buildName, lower) || has(folderName, lower) || has(className, lower) || has(ascendancy, lower) || has(subPath.toLowerCase(), lower);
  });
}

/** The words of a search, as PoB splits them. */
export function searchTerms(search: string): string[] {
  return search.split(/\s+/).filter(Boolean);
}

/**
 * The rows of a place: without a search, its folders and builds (and, at the top of the first builds folder, the
 * other builds folders); with one, everything at the place and below it that matches, as PoB searches the folder it
 * shows and the ones inside it. Sorted as `mode` says.
 */
export function rowsAt(list: BuildList, at: Location, search: string, mode: SortMode): Row[] {
  const terms = searchTerms(search);
  const rootsHere = (root: number) => root === at.root || (at.root === 0 && at.folder === "" && terms.length > 0);
  const countIn = (root: number, folder: string) => list.builds.filter((build) => build.root === root && within(build.folder, folder)).length;
  const relative = (root: number, folder: string) => {
    if (root !== at.root) return `${rootLabel(list, root)}/${folder ? folder + "/" : ""}`;
    const rest = at.folder === "" ? folder : folder.slice(at.folder.length + 1);
    return rest ? rest + "/" : "";
  };
  const rows: Row[] = [];
  for (const dir of list.dirs) {
    if (!rootsHere(dir.root)) continue;
    const parent = parentFolder(dir.folder);
    const here = dir.root === at.root ? (terms.length ? within(parent, at.folder) : parent === at.folder) : terms.length > 0;
    if (here) rows.push({ kind: "folder", path: dir.path, name: dir.name, sub: relative(dir.root, parent), dir, builds: countIn(dir.root, dir.folder) });
  }
  for (const build of list.builds) {
    if (build.root === undefined || !rootsHere(build.root)) continue;
    const here = build.root === at.root ? (terms.length ? within(build.folder, at.folder) : build.folder === at.folder) : terms.length > 0;
    if (here) rows.push({ kind: "build", path: build.path, name: build.name, sub: relative(build.root, build.folder), build });
  }
  if (at.root === 0 && at.folder === "" && terms.length === 0) {
    list.folders.forEach((path, root) => {
      const builds = countIn(root, "");
      if (root > 0 && (builds > 0 || list.dirs.some((dir) => dir.root === root))) rows.push({ kind: "root", path, name: rootLabel(list, root), sub: "", root, builds });
    });
  }
  const shown = terms.length ? rows.filter((row) => matches(row, terms)) : rows;
  return sortRows(shown, mode);
}

/** The sample build, which isn't in any builds folder: listed apart at the top of the first. */
export function samples(list: BuildList): BuildEntry[] {
  return list.builds.filter((build) => build.source === "sample");
}

/** PoB's CanMoveToSubPath: not to where it is, and a folder not into itself or a folder inside it. */
export function canMoveTo(row: Row, to: Location): boolean {
  const from = rowParent(row);
  if (!from || row.kind === "root" || sameLocation(from, to)) return false;
  if (row.kind === "folder" && row.dir.root === to.root && within(to.folder, row.dir.folder)) return false;
  return true;
}

/** Whether a build of this name is at the place already, for the save dialog (Windows names have no case). */
export function buildNamed(list: BuildList, at: Location, name: string): BuildEntry | undefined {
  const wanted = name.trim().toLowerCase();
  return list.builds.find((build) => build.root === at.root && build.folder === at.folder && build.name.toLowerCase() === wanted);
}

/** What PoB's name box refuses: these characters and control characters, a blank name, more than 100 characters.
 *  Windows also refuses a name that ends in a dot or a space. Null when the name is fine. */
export function nameProblem(name: string): string | null {
  if (!name.trim()) return "Enter a name.";
  if ([...name].length > 100) return "At most 100 characters.";
  if (/[\\/:*?"<>|\u0000-\u001f]/.test(name)) return 'A name can\'t have \\ / : * ? " < > | in it.';
  if (/[. ]$/.test(name)) return "A name can't end in a dot or a space.";
  return null;
}

/** Whether two paths name the same file. Windows paths are the same in any case and with either slash. */
export function samePath(a: string, b: string): boolean {
  return pathWithin(a, b) && pathWithin(b, a);
}

/** Whether `path` is `base` or inside it. Windows paths are the same in any case and with either slash. */
export function pathWithin(path: string, base: string): boolean {
  const fold = (text: string) => text.replace(/\//g, "\\").replace(/\\+$/, "").toLowerCase();
  const [p, b] = [fold(path), fold(base)];
  return p === b || p.startsWith(b + "\\");
}

/** `path` with the start `from` changed to `to`: where a build went when it, or a folder it is in, moved. */
export function movedPath(path: string, from: string, to: string): string {
  const rest = path.replace(/\//g, "\\").slice(from.replace(/\//g, "\\").replace(/\\+$/, "").length);
  return to.replace(/[\\/]+$/, "") + rest;
}

/** The location of a list's builds folders and folders, for the save dialog's folder box: every place, in order. */
export function allLocations(list: BuildList): { location: Location; label: string }[] {
  const out: { location: Location; label: string }[] = [];
  list.folders.forEach((_, root) => {
    if (root > 0 && !list.dirs.some((dir) => dir.root === root) && !list.builds.some((build) => build.root === root)) return;
    out.push({ location: { root, folder: "" }, label: rootLabel(list, root) });
    const dirs = list.dirs.filter((dir) => dir.root === root).sort((a, b) => naturalCompare(a.folder, b.folder));
    for (const dir of dirs) out.push({ location: { root, folder: dir.folder }, label: `${rootLabel(list, root)} ▸ ${dir.folder.split("/").join(" ▸ ")}` });
  });
  return out;
}
