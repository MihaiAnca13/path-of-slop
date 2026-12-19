// What the build manager and the class, ascendancy and level controls ask of the Rust side:
// app/src-tauri/src/build_files.rs and character.rs.

import { invoke } from "@tauri-apps/api/core";
import type { Edited, Opened, TreeData } from "../../api";

/** What the class and ascendancy boxes offer (`build.classes` in src/Ext/Engine/BuildInfo.lua). */
export interface ClassChoice {
  name: string;
  /** "None" first. */
  ascendancies: string[];
  /** False when changing to this class would reset the passive tree: PoB asks first. */
  connected: boolean;
}

export interface Classes {
  classes: ClassChoice[];
  className: string;
  ascendancy: string;
  level: number;
  levelAuto: boolean;
}

/** What to do with the tree when the new class isn't connected to it: PoB's Continue, or its Connect Path. */
export type ClassTree = "reset" | "connect";

export const buildsApi = {
  /** Makes a folder in a builds folder or a folder in one; answers with its path. */
  makeFolder: (parent: string, name: string) => invoke<string>("make_build_folder", { parent, name }),
  /** Copies a build or a folder beside itself under a new name; answers with the copy's path. */
  copy: (path: string, name: string) => invoke<string>("copy_build", { path, name }),
  /** Renames a build or a folder; answers with its new path. */
  rename: (path: string, name: string) => invoke<string>("rename_build", { path, name }),
  /** Moves a build or a folder into another folder; answers with its new path. A build whose name is taken there
   *  becomes "<name>[2]", as in PoB. */
  move: (path: string, into: string) => invoke<string>("move_build", { path, into }),
  /** Sends a build or a folder to the recycle bin. */
  delete: (path: string) => invoke<void>("delete_build", { path }),
  /** Writes the open build as `<name>.xml` in a builds folder; answers with the path. */
  saveIn: (folder: string, name: string, replace: boolean) => invoke<string>("save_build_in", { folder, name, replace }),

  /** Loads the empty build PoB's New button makes. */
  newBuild: () => invoke<Opened>("new_build"),
  classes: () => invoke<Classes>("build_classes"),
  /** The whole tree again, after the class or ascendancy changed. */
  tree: () => invoke<TreeData>("build_tree"),
  setClass: (name: string, tree: ClassTree | null = null) => invoke<Edited>("set_class", { name, tree }),
  setAscendancy: (name: string) => invoke<Edited>("set_ascendancy", { name }),
  /** A level from 1 to 100 (PoB's Manual), or back to Auto. */
  setLevel: (level: number | "auto") => invoke<Edited>("set_level", { level: level === "auto" ? null : level, auto: level === "auto" ? true : null }),
};
