// The build manager's part of the window: where the list is, its search and sort, and what keeps the open build
// safe: before another build replaces it, a build with unsaved changes asks first (PoB's Save Changes popup), and when
// its file is renamed, moved or deleted the open build follows. Save writes the open build to its file, or for a build
// without one (new, imported, the sample) asks for a name and a folder, as PoB's Save popup does.

import { useEffect, useRef, useState, type ReactNode } from "react";
import { api, errorText, type BuildList, type Opened } from "../../api";
import { buildsApi } from "./api";
import { BuildManager, type FileChange } from "./BuildManager";
import { useDialogs, type Ask } from "./Dialogs";
import { allLocations, buildNamed, locationPath, movedPath, nameProblem, pathWithin, samePath, TOP, type Location, type SortMode } from "./model";

const SORT_KEY = "pob.buildSort";

/** The open build as the window knows it: a build without a file has no path. */
export interface OpenBuild {
  name: string;
  path: string | null;
}

interface Options {
  list: BuildList | null;
  /** Looks for builds again. */
  refresh(): Promise<void>;
  open: OpenBuild | null;
  /** The open build has changes that aren't in its file. */
  dirty: boolean;
  /** Builds can't be opened now: the engines are starting, or a build is loading. */
  busy: boolean;
  load(action: () => Promise<Opened>): Promise<void>;
  /** The open build's file is now `path` (null: it has none), with the name `name`; `dirty` says whether the build
   *  differs from that file. */
  onFile(name: string, path: string | null, dirty: boolean): void;
  onProblem(text: string): void;
  onDone(text: string): void;
}

export interface BuildManagerPart {
  /** The list, for the Builds button. */
  list: ReactNode;
  /** The dialogs, for the page. */
  dialogs: ReactNode;
  ask: Ask;
  /** Asks to save first when the open build has unsaved changes; true when it may go. */
  mayLeave(doing: string): Promise<boolean>;
  /** Opens a build file, asking first about unsaved changes. */
  open(path: string): Promise<void>;
  /** Runs `load` once the open build may go. */
  replace(load: () => Promise<void>): Promise<void>;
  /** PoB's Save: to the build's file, or asking where. True when it was saved. */
  save(): Promise<boolean>;
}

/** A name a file can have, from a build's name: PoB's Save popup puts "-" for what a name can't have. */
function fileName(name: string): string {
  return name.replace(/[\\/:*?"<>|\u0000-\u001f]/g, "-").replace(/[. ]+$/, "") || "Build";
}

const placeKey = (at: Location) => `${at.root}|${at.folder}`;

export function useBuildManager(options: Options): BuildManagerPart {
  const { list, open, dirty, busy } = options;
  const { element: dialogs, ask } = useDialogs();
  const [location, setLocation] = useState<Location>(TOP);
  const [search, setSearch] = useState("");
  const [sort, setSortMode] = useState<SortMode>(() => (localStorage.getItem(SORT_KEY) as SortMode | null) ?? "NAME");
  const setSort = (mode: SortMode) => {
    setSortMode(mode);
    localStorage.setItem(SORT_KEY, mode);
  };

  // The list opens where the open build is, as PoB's opens at the folder of the build it came from
  const shownFor = useRef<string | null>(null);
  useEffect(() => {
    const path = open?.path ?? null;
    if (!list || !path || shownFor.current === path) return;
    shownFor.current = path;
    const entry = list.builds.find((build) => build.root !== undefined && samePath(build.path, path));
    if (entry && entry.root !== undefined) setLocation({ root: entry.root, folder: entry.folder });
  }, [list, open?.path]);

  /** The sample build is the tests' file: Save doesn't write over it. */
  const ownFile = (path: string | null): path is string => path !== null && !list?.builds.some((build) => build.source === "sample" && samePath(build.path, path));

  const saveNew = async (): Promise<boolean> => {
    if (!list || !open) return false;
    const places = allLocations(list);
    if (places.length === 0) {
      options.onProblem("There is no builds folder to save to: use Save as… instead.");
      return false;
    }
    const placeOf = (key: string) => places.find((place) => placeKey(place.location) === key)?.location ?? TOP;
    const start = places.some((place) => placeKey(place.location) === placeKey(location)) ? placeKey(location) : placeKey(places[0].location);
    const answer = await ask({
      title: "Save",
      input: {
        label: "Enter new build name:",
        value: fileName(open.name),
        check: (name, place) => nameProblem(name) ?? (buildNamed(list, placeOf(place), name) ? "There is a build with this name in that folder already." : null),
      },
      places: { label: "Folder:", options: places.map((place) => ({ key: placeKey(place.location), label: place.label })), value: start },
      buttons: [{ id: "save", label: "Save", primary: true }],
    });
    if (!answer) return false;
    const at = placeOf(answer.place);
    const folder = locationPath(list, at);
    if (!folder) return false;
    try {
      const path = await buildsApi.saveIn(folder, answer.value, false);
      options.onFile(answer.value, path, false);
      options.onDone(`Saved to ${path}`);
      setLocation(at);
      await options.refresh();
      return true;
    } catch (error) {
      options.onProblem(errorText(error));
      return false;
    }
  };

  const save = async (): Promise<boolean> => {
    if (!open) return false;
    if (!ownFile(open.path)) return saveNew();
    try {
      const path = await api.saveBuild(open.path);
      options.onFile(open.name, path, false);
      options.onDone(`Saved to ${path}`);
      await options.refresh();
      return true;
    } catch (error) {
      options.onProblem(errorText(error));
      return false;
    }
  };

  const mayLeave = async (doing: string): Promise<boolean> => {
    if (!open || !dirty) return true;
    const answer = await ask({
      title: "Save Changes",
      text: (
        <p>
          This build has unsaved changes.
          <br />
          Do you want to save them {doing}?
        </p>
      ),
      buttons: [
        { id: "save", label: "Save", primary: true },
        { id: "drop", label: "Don't Save" },
      ],
    });
    if (!answer) return false;
    return answer.button === "save" ? save() : true;
  };

  const replace = async (load: () => Promise<void>) => {
    if (await mayLeave("before opening another build")) await load();
  };

  const openFile = (path: string) => replace(() => options.load(() => api.openBuild(path)));

  /** After a change to the files: the open build follows its file, and the list is looked at again. */
  const changed = async (change: FileChange) => {
    if (open?.path) {
      if (change.kind === "moved" && pathWithin(open.path, change.from)) {
        const path = movedPath(open.path, change.from, change.to);
        const name = samePath(open.path, change.from) ? (path.split(/[\\/]/).pop() ?? open.name).replace(/\.xml$/i, "") : open.name;
        options.onFile(name, path, dirty);
      } else if (change.kind === "deleted" && pathWithin(open.path, change.path)) {
        // It stays open, with no file: Save asks where to write it
        options.onFile(open.name, null, true);
      }
    }
    await options.refresh();
  };

  const manager = (
    <BuildManager
      list={list}
      location={location}
      onLocation={setLocation}
      search={search}
      onSearch={setSearch}
      sort={sort}
      onSort={setSort}
      openPath={open?.path ?? null}
      dirty={dirty}
      busy={busy}
      ask={ask}
      onOpen={(path) => void openFile(path)}
      onNew={() => void replace(() => options.load(buildsApi.newBuild))}
      onChanged={changed}
      onProblem={options.onProblem}
    />
  );

  return { list: manager, dialogs, ask, mayLeave, open: openFile, replace, save };
}
