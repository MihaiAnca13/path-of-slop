// The builds, as PoB's builds screen has them (New, New Folder, Open, Copy, Rename, Delete, the sort box, the search
// and the folder path), in the look of the game's character select: each build a character, with its class art,
// level and class, and where it is.
//
// A click selects, a double click (or Enter, or Open) opens a build or goes into a folder, as in PoB. F2 renames,
// Delete deletes, Backspace goes up a folder. A build or folder is moved by dragging it onto a folder or onto a
// folder of the path, or with Ctrl+X here and Ctrl+V in another folder, as in PoB.

import { useEffect, useMemo, useRef, useState, type DragEvent, type KeyboardEvent } from "react";
import { errorText, type BuildEntry, type BuildList } from "../../api";
import * as format from "../../format";
import { GameImg } from "../../gameart";
import { buildsApi } from "./api";
import { characterPicture, CLASS_COLOURS } from "./classArt";
import type { Ask } from "./Dialogs";
import { canMoveTo, crumbs, locationPath, nameProblem, pathWithin, rowLocation, rowParent, rowsAt, sameLocation, samePath, samples, SORTS, TOP, type Location, type Row, type SortMode } from "./model";

/** What a change to the files did, for the window to follow the open build and look at the list again. */
export type FileChange = { kind: "moved"; from: string; to: string } | { kind: "deleted"; path: string } | { kind: "made"; path: string };

interface Props {
  list: BuildList | null;
  location: Location;
  onLocation(at: Location): void;
  search: string;
  onSearch(text: string): void;
  sort: SortMode;
  onSort(mode: SortMode): void;
  openPath: string | null;
  dirty: boolean;
  /** Builds can't be opened now: the engines are starting, or a build is loading. */
  busy: boolean;
  ask: Ask;
  onOpen(path: string): void;
  onNew(): void;
  onChanged(change: FileChange): Promise<void>;
  onProblem(text: string): void;
}

/** "Level 61 Infernalist", as PoB's list says it. */
function levelLine(build: BuildEntry): string | null {
  if (!build.className) return null;
  return `Level ${build.level ?? 1} ${build.ascendancy ?? build.className}`;
}

function Portrait({ build }: { build: BuildEntry }) {
  const initial = <span className="bm-portrait none">{(build.ascendancy ?? build.className ?? "?").slice(0, 1)}</span>;
  return <GameImg className="bm-portrait" path={characterPicture(build.className, build.ascendancy)} fallback={initial} />;
}

/** The first free "<name>[2]", "<name>[3]"... beside a build or folder, as PoB names a build pasted where its name is taken. */
function freeName(list: BuildList, row: Row): string {
  const parent = rowParent(row);
  const taken = (name: string) =>
    row.kind === "build"
      ? list.builds.some((build) => build.root === parent?.root && build.folder === parent?.folder && build.name.toLowerCase() === name.toLowerCase())
      : list.dirs.some((dir) => dir.root === parent?.root && dir.folder.toLowerCase() === (parent.folder ? `${parent.folder}/${name}` : name).toLowerCase());
  let number = 2;
  while (taken(`${row.name}[${number}]`)) number += 1;
  return `${row.name}[${number}]`;
}

export function BuildManager({ list, location, onLocation, search, onSearch, sort, onSort, openPath, dirty, busy, ask, onOpen, onNew, onChanged, onProblem }: Props) {
  const [selected, setSelected] = useState<string | null>(() => (openPath && list?.builds.find((build) => samePath(build.path, openPath))?.path) ?? null);
  /** A build or folder cut with Ctrl+X, to paste with Ctrl+V in another folder. */
  const [cut, setCut] = useState<Row | null>(null);
  /** The folder or place of the path a drag is over. */
  const [dropOn, setDropOn] = useState<string | null>(null);
  const dragged = useRef<Row | null>(null);
  const listBox = useRef<HTMLUListElement>(null);
  const now = Date.now();

  const rows = useMemo(() => (list ? rowsAt(list, location, search, sort) : []), [list, location, search, sort]);
  const atTop = sameLocation(location, TOP) && !search.trim();
  const sampleRows = useMemo<Row[]>(() => (list && atTop ? samples(list).map((build) => ({ kind: "build", path: build.path, name: build.name, sub: "", build })) : []), [list, atTop]);
  const shown = useMemo(() => [...rows, ...sampleRows], [rows, sampleRows]);
  const current = shown.find((row) => row.path === selected) ?? null;
  const changeable = current !== null && current.kind !== "root" && !(current.kind === "build" && current.build.source === "sample");
  const here = list ? locationPath(list, location) : null;

  // A place that is gone (deleted or renamed elsewhere) goes back to the top
  useEffect(() => {
    if (list && location.folder && !list.dirs.some((dir) => dir.root === location.root && dir.folder === location.folder)) onLocation(TOP);
  }, [list, location, onLocation]);

  const selectAfter = async (change: FileChange, select: string | null) => {
    await onChanged(change);
    setSelected(select);
  };

  const run = async (work: () => Promise<void>) => {
    try {
      await work();
    } catch (error) {
      onProblem(errorText(error));
    }
  };

  const activate = (row: Row) => {
    const into = rowLocation(row);
    if (into) {
      onLocation(into);
      onSearch("");
      setSelected(null);
    } else if (!busy) {
      onOpen(row.path);
    }
  };

  const newFolder = () => run(async () => {
    if (!list || !here) return;
    const taken = (name: string) => list.dirs.some((dir) => dir.root === location.root && dir.folder.toLowerCase() === (location.folder ? `${location.folder}/${name}` : name).toLowerCase());
    const answer = await ask({
      title: "New Folder",
      input: { label: "Enter folder name:", value: "", check: (name) => nameProblem(name) ?? (taken(name.trim()) ? "There is a folder with this name here already." : null) },
      buttons: [{ id: "create", label: "Create", primary: true }],
    });
    if (!answer) return;
    const path = await buildsApi.makeFolder(here, answer.value);
    await selectAfter({ kind: "made", path }, path);
  });

  /** PoB's Rename and Copy popups: the new name, which must not be taken beside it. */
  const askName = async (row: Row, copy: boolean): Promise<string | null> => {
    if (!list) return null;
    const parent = rowParent(row);
    const taken = (name: string) =>
      row.kind === "build"
        ? list.builds.some((build) => build.root === parent?.root && build.folder === parent?.folder && build.name.toLowerCase() === name.toLowerCase() && build.path !== row.path)
        : list.dirs.some((dir) => dir.root === parent?.root && dir.folder.toLowerCase() === (parent.folder ? `${parent.folder}/${name}` : name).toLowerCase() && dir.path !== row.path);
    const isOpen = !copy && openPath !== null && pathWithin(openPath, row.path);
    const what = row.kind === "build" ? "Build" : "Folder";
    const answer = await ask({
      title: `${copy ? "Copy" : "Rename"} ${what}`,
      text: isOpen ? (dirty ? "This build is open, with unsaved changes. They stay open under the new name, and Save writes them there." : "This build is open: it stays open under the new name.") : undefined,
      input: {
        label: `Enter the new name for this ${what.toLowerCase()}:`,
        value: copy ? freeName(list, row) : row.name,
        check: (name) => nameProblem(name) ?? (name.trim() === row.name ? "" : taken(name.trim()) ? `There is a ${what.toLowerCase()} with this name here already.` : null),
      },
      buttons: [{ id: "save", label: copy ? "Copy" : "Rename", primary: true }],
    });
    return answer?.value ?? null;
  };

  const copy = () => run(async () => {
    if (!current || !changeable) return;
    const name = await askName(current, true);
    if (!name) return;
    const path = await buildsApi.copy(current.path, name);
    await selectAfter({ kind: "made", path }, path);
  });

  const rename = () => run(async () => {
    if (!current || !changeable) return;
    const name = await askName(current, false);
    if (!name) return;
    const path = await buildsApi.rename(current.path, name);
    await selectAfter({ kind: "moved", from: current.path, to: path }, path);
  });

  const remove = () => run(async () => {
    if (!current || !changeable) return;
    const folder = current.kind === "folder";
    const inside = folder && list ? list.builds.filter((build) => pathWithin(build.path, current.path)).length : 0;
    const isOpen = openPath !== null && pathWithin(openPath, current.path);
    const answer = await ask({
      title: folder ? "Confirm Folder Delete" : "Confirm Delete",
      text: (
        <>
          <p>
            Are you sure you want to delete {folder ? "folder" : "build"}: <b>{current.name}</b>
            {folder && inside > 0 && <>, and the {inside === 1 ? "build" : `${inside} builds`} in it</>}?
          </p>
          <p>It goes to the recycle bin, where it can be restored from.</p>
          {isOpen && <p>{folder ? "The open build is in it" : "It is open"}: it stays open{dirty ? ", with its unsaved changes," : ""} until you open another, and Save writes it to a new file.</p>}
        </>
      ),
      buttons: [{ id: "delete", label: "Delete", primary: true }],
    });
    if (!answer) return;
    await buildsApi.delete(current.path);
    const index = shown.indexOf(current);
    await selectAfter({ kind: "deleted", path: current.path }, shown[index + 1]?.path ?? shown[index - 1]?.path ?? null);
  });

  const moveTo = (row: Row, to: Location) => run(async () => {
    if (!list || !canMoveTo(row, to)) return;
    const into = locationPath(list, to);
    if (!into) return;
    const path = await buildsApi.move(row.path, into);
    await selectAfter({ kind: "moved", from: row.path, to: path }, sameLocation(to, location) ? path : null);
  });

  const select = (step: number) => {
    if (!shown.length) return;
    const at = current ? shown.indexOf(current) : -1;
    const next = shown[Math.max(0, Math.min(shown.length - 1, at < 0 && step < 0 ? shown.length - 1 : at + step))];
    setSelected(next.path);
    listBox.current?.querySelector(`[data-path="${CSS.escape(next.path)}"]`)?.scrollIntoView({ block: "nearest" });
  };

  const onKey = (event: KeyboardEvent<HTMLUListElement>) => {
    const key = event.key;
    let handled = true;
    if (key === "ArrowDown") select(1);
    else if (key === "ArrowUp") select(-1);
    else if (key === "Enter" && current) activate(current);
    else if (key === "F2") rename();
    else if (key === "Delete") remove();
    else if (key === "Backspace" && (location.folder || location.root !== 0)) onLocation(location.folder ? { root: location.root, folder: location.folder.split("/").slice(0, -1).join("/") } : TOP);
    else if (event.ctrlKey && key.toLowerCase() === "x" && changeable && current) setCut(current);
    else if (event.ctrlKey && key.toLowerCase() === "v" && cut) {
      moveTo(cut, location);
      setCut(null);
    } else handled = false;
    if (handled) event.preventDefault();
  };

  // --- dragging onto a folder or a place of the path ---

  const dragProps = (target: Location, key: string) => ({
    onDragOver: (event: DragEvent) => {
      if (dragged.current && canMoveTo(dragged.current, target)) {
        event.preventDefault();
        event.dataTransfer.dropEffect = "move";
        setDropOn(key);
      }
    },
    onDragLeave: () => setDropOn((on) => (on === key ? null : on)),
    onDrop: (event: DragEvent) => {
      event.preventDefault();
      setDropOn(null);
      if (dragged.current) moveTo(dragged.current, target);
      dragged.current = null;
    },
  });

  const entry = (row: Row) => {
    const into = rowLocation(row);
    const sample = row.kind === "build" && row.build.source === "sample";
    const open = openPath !== null && row.kind === "build" && samePath(row.path, openPath);
    const classes = ["bm-row", row.kind, row.path === selected ? "is-sel" : "", open ? "is-open" : "", cut?.path === row.path ? "is-cut" : "", dropOn === row.path ? "is-drop" : ""];
    const line = row.kind === "build" ? levelLine(row.build) : row.builds === 1 ? "1 build" : `${row.builds} builds`;
    const colour = row.kind === "build" && row.build.className ? CLASS_COLOURS[row.build.className.toUpperCase()] : undefined;
    const when = row.kind === "build" ? row.build.modified : row.kind === "folder" ? row.dir.modified : 0;
    return (
      <li
        key={row.path}
        role="option"
        aria-selected={row.path === selected}
        data-path={row.path}
        className={classes.filter(Boolean).join(" ")}
        title={row.path}
        draggable={!sample && row.kind !== "root"}
        onDragStart={(event) => {
          dragged.current = row;
          event.dataTransfer.effectAllowed = "move";
          event.dataTransfer.setData("text/plain", row.path);
        }}
        onDragEnd={() => {
          dragged.current = null;
          setDropOn(null);
        }}
        {...(into ? dragProps(into, row.path) : {})}
        onClick={() => setSelected(row.path)}
        onDoubleClick={() => activate(row)}
      >
        {row.kind === "build" ? <Portrait build={row.build} /> : <span className={`bm-portrait ${row.kind}`} aria-hidden />}
        <span className="bm-name">
          {row.sub && <span className="bm-sub">{row.sub}</span>}
          {row.name}
        </span>
        <span className="bm-line" style={colour ? { color: colour } : undefined}>{line}</span>
        {when > 0 && <span className="bm-when">{format.ago(when, now)}</span>}
        {open && <span className="bm-open">{dirty ? "Open, unsaved" : "Open"}</span>}
      </li>
    );
  };

  return (
    <div className="bm">
      <div className="bm-tools">
        <button className="g-btn" disabled={busy} onClick={onNew} title="Start an empty build (PoB's New)">New</button>
        <button className="g-btn" disabled={!here} onClick={newFolder}>New Folder</button>
        <button className="g-btn" disabled={!changeable} onClick={copy}>Copy</button>
        <button className="g-btn" disabled={!changeable} onClick={rename} title="Rename (F2)">Rename</button>
        <button className="g-btn" disabled={!changeable} onClick={remove} title="Send to the recycle bin (Delete)">Delete</button>
        <select className="bm-sort" value={sort} onChange={(event) => onSort(event.target.value as SortMode)} aria-label="Sort">
          {SORTS.map((option) => (
            <option key={option.mode} value={option.mode}>{option.label}</option>
          ))}
        </select>
      </div>
      <label className="bm-search">
        <input type="search" value={search} spellCheck={false} placeholder="Search (e.g. class:invoker myfilename)" onChange={(event) => onSearch(event.target.value)} />
      </label>
      {list && (
        <nav className="bm-path" aria-label="Folder">
          {crumbs(list, location).map((crumb, index, all) => {
            const key = `crumb:${crumb.location.root}:${crumb.location.folder}`;
            const last = index === all.length - 1;
            return (
              <span key={key} className="bm-crumb">
                {index > 0 && <span className="bm-sep">▸</span>}
                <button className={[last ? "is-here" : "", dropOn === key ? "is-drop" : ""].filter(Boolean).join(" ")} onClick={() => onLocation(crumb.location)} {...dragProps(crumb.location, key)}>
                  {crumb.label}
                </button>
              </span>
            );
          })}
        </nav>
      )}
      <ul ref={listBox} className="bm-list" role="listbox" tabIndex={0} aria-label="Builds" onKeyDown={onKey}>
        {rows.map(entry)}
        {list && rows.length === 0 && (
          <li className="bm-empty">
            {search.trim() ? "No build matches the search here or in the folders inside." : location.folder ? "This folder is empty. Drag builds onto it to move them here." : (
              <>
                No saved builds yet. PoB saves them to
                {list.folders.slice(0, 1).map((folder) => <code key={folder}>{folder}</code>)}
              </>
            )}
          </li>
        )}
        {sampleRows.length > 0 && <li className="bm-heading" role="presentation">Sample</li>}
        {sampleRows.map(entry)}
      </ul>
      <div className="bm-foot">
        <span className="bm-count">{search.trim() ? `${rows.length} found` : ""}</span>
        <button className="g-btn is-on" disabled={!current || (busy && current.kind === "build")} onClick={() => current && activate(current)}>Open</button>
      </div>
    </div>
  );
}
