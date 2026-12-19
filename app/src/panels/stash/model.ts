// The Stash's lists and what was chosen in them, apart from how they are drawn: the Stash pane draws them as rows in the
// game's stash; another window layout (PoB's classic one) can draw the same lists as PoB's. Everything here is asked of the
// engines only while a pane that shows it is open: nothing is fetched at start or while the window is idle.

import { useCallback, useEffect, useRef, useState } from "react";
import { api, errorText, type BuildItems, type ItemDb, type ItemDbList, type ItemPower, type ItemRef, type ItemTip, type SharedItems, type StashItem } from "../../api";

export type StashTab = "build" | "unique" | "rare" | "shared";

export const STASH_TABS: { id: StashTab; label: string; title: string }[] = [
  { id: "build", label: "Build", title: "The build's items, as PoB's list of them has them" },
  { id: "unique", label: "Uniques", title: "Every unique PoB knows" },
  { id: "rare", label: "Templates", title: "PoB's rare templates: a typical rare of each kind" },
  { id: "shared", label: "Shared", title: "Items kept for every build, in PoB's own settings" },
];

/** What was chosen above one list to pick from: each box's choice (from 1) by its name, the search text, and the
 *  sort (an index into `sorts`, 0 being by name). */
export interface DbChoice {
  filters: Record<string, number>;
  search: string;
  sort: number;
}

/** Everything chosen in the Stash. Kept by the app, so that it outlives the pane being behind another tab. */
export interface StashChoices {
  tab: StashTab;
  /** The build list's loadout filter, from 1. */
  loadout: number;
  unique: DbChoice;
  rare: DbChoice;
}

export const START_CHOICES: StashChoices = {
  tab: "build",
  loadout: 1,
  unique: { filters: {}, search: "", sort: 0 },
  rare: { filters: {}, search: "", sort: 0 },
};

/** An item picked up from the Stash: the Gear pane lights the slots it can go in, and a click there puts it in. */
export interface HeldItem {
  ref: ItemRef;
  /** Its key in the list it was picked from ("id:3", "unique:Andvarius, Gold Ring", "shared:2"). */
  key: string;
  item: StashItem;
  from: StashTab;
  /** The slots it can go in now; null until PoB answered. */
  slots: string[] | null;
  /** Picked up by dragging it: let go when the drag ends. */
  dragging?: boolean;
}

/** A name for an item that is the same for the same item. */
export function refKey(ref: ItemRef): string {
  if ("id" in ref) return `id:${ref.id}`;
  if ("db" in ref) return `${ref.db}:${ref.name}`;
  return `raw:${ref.raw}`;
}

/** The slot each of PoB's item types goes in, as a row of the Stash says it. Weapons are in WEAPON_TYPES. */
const SLOT_OF_TYPE: Record<string, string> = {
  Helmet: "Helmet",
  "Body Armour": "Body Armour",
  Gloves: "Gloves",
  Boots: "Boots",
  Belt: "Belt",
  Amulet: "Amulet",
  Ring: "Ring",
  Shield: "Off Hand",
  Focus: "Off Hand",
  Quiver: "Off Hand",
  Flask: "Flask",
  Charm: "Charm",
  Jewel: "Jewel",
};

/** PoB's weapon types (the "type" of src/Data/Bases/*.lua) that go in a weapon slot. */
const WEAPON_TYPES = new Set([
  "One Hand Axe", "One Hand Mace", "One Hand Sword", "Two Hand Axe", "Two Hand Mace", "Two Hand Sword", "Bow", "Crossbow",
  "Claw", "Dagger", "Flail", "Sceptre", "Spear", "Staff", "Talisman", "TrapTool", "Wand", "Fishing Rod",
]);

/** The slot an item goes in; a type this doesn't know is said as PoB says it, and an item without one gives "". */
export function slotKind(item: { type?: string }): string {
  const type = item.type;
  if (!type) return "";
  return SLOT_OF_TYPE[type] ?? (WEAPON_TYPES.has(type) ? "Weapon" : type);
}

/** The type of the data a drag carries, so that a drop knows it is an item of the Stash. */
export const DRAG_TYPE = "application/x-pob-item";

// --- tooltips ---

/** Tooltips already asked for, of the build as it is now. They are cleared by any edit. */
const tips = new Map<string, Promise<ItemTip | null>>();
let tipsFor = "";

/** PoB's tooltip for an item of the build as it is at `generation` (build and edit), asked once and kept until the
 *  next edit. Null when it can't be had. */
export function fetchTip(ref: ItemRef, generation: string): Promise<ItemTip | null> {
  if (tipsFor !== generation) {
    tips.clear();
    tipsFor = generation;
  }
  const key = refKey(ref);
  const known = tips.get(key);
  if (known) return known;
  const asked = (async () => {
    // The engines drop a tooltip asked for before another: the pointer has moved on. The one still wanted asks again.
    for (let tries = 0; tries < 4; tries++) {
      try {
        const tip = await api.itemTooltip(ref);
        if (tip) return tip;
      } catch {
        return null;
      }
    }
    return null;
  })();
  tips.set(key, asked);
  // A tooltip that wasn't had is asked again next time
  asked.then((tip) => {
    if (!tip && tips.get(key) === asked) tips.delete(key);
  });
  return asked;
}

/** The tooltip of the item under the pointer, asked for once the pointer has stayed on it a moment: moving over a
 *  list asks for nothing. Undefined while waiting, null when there is none. */
export function useItemTip(ref: ItemRef | null, generation: string, delay = 150): ItemTip | null | undefined {
  const key = ref ? `${generation}/${refKey(ref)}` : null;
  const [got, setGot] = useState<{ key: string; tip: ItemTip | null } | null>(null);
  useEffect(() => {
    if (!ref || !key) return;
    let stop = false;
    const timer = setTimeout(() => {
      fetchTip(ref, generation).then((tip) => !stop && setGot({ key, tip }));
    }, delay);
    return () => {
      stop = true;
      clearTimeout(timer);
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key]);
  return got && got.key === key ? got.tip : undefined;
}

// --- the lists ---

interface Loaded<T> {
  data: T | null;
  error: string | null;
}

/** Asks `load` whenever `key` changes, keeping what it had until the answer comes; an answer to an older key is dropped. */
function useLoaded<T>(key: string, load: () => Promise<T>): Loaded<T> & { set(data: T): void } {
  const [state, setState] = useState<Loaded<T>>({ data: null, error: null });
  const latest = useRef(key);
  latest.current = key;
  useEffect(() => {
    let stop = false;
    load().then(
      (data) => !stop && setState({ data, error: null }),
      (error) => !stop && setState((now) => ({ data: now.data, error: errorText(error) })),
    );
    return () => {
      stop = true;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key]);
  const set = useCallback((data: T) => setState({ data, error: null }), []);
  return { ...state, set };
}

/** The build's items for a choice of its loadout filter, asked again after every edit. */
export function useBuildItems(loadout: number, generation: string) {
  return useLoaded<BuildItems>(`${generation}/${loadout}`, () => api.itemList(loadout).catch((error) => {
    // A loadout that went away (undo): the first choice instead
    if (loadout !== 1) return api.itemList(1);
    throw error;
  }));
}

/** Every unique or template PoB has, by name: the same for every build, so asked once. */
const catalogs = new Map<ItemDb, Promise<Map<string, StashItem>>>();

export function useCatalog(db: ItemDb): Loaded<Map<string, StashItem>> {
  return useLoaded(db, () => {
    let asked = catalogs.get(db);
    if (!asked) {
      asked = api.itemCatalog(db).then((answer) => new Map(answer.items.map((item) => [item.name, item])));
      catalogs.set(db, asked);
      asked.catch(() => catalogs.delete(db));
    }
    return asked;
  });
}

/** The names of a list to pick from that PoB's filters let through, in order by name. The search waits for typing to
 *  pause. Asked again after an edit: a filter such as "can be used" depends on the build. */
export function useDbList(db: ItemDb, choice: DbChoice, generation: string): Loaded<ItemDbList> {
  const [search, setSearch] = useState(choice.search);
  useEffect(() => {
    if (choice.search === search) return;
    const timer = setTimeout(() => setSearch(choice.search), 200);
    return () => clearTimeout(timer);
  }, [choice.search, search]);
  const request: Record<string, number | string> = { ...choice.filters, search };
  return useLoaded(`${db}/${generation}/${JSON.stringify(request)}`, () => api.itemDb(db, request));
}

let powerTickets = 0;

/** The uniques in `names` sorted by the build's `stat` (null: by name, nothing asked). Asked again after an edit; while
 *  that runs the last order is kept. */
export function useUniquePower(names: string[] | null, stat: string | null, generation: string): Loaded<ItemPower> & { busy: boolean } {
  const [state, setState] = useState<Loaded<ItemPower> & { busy: boolean }>({ data: null, error: null, busy: false });
  const key = stat && names ? `${generation}/${stat}/${names.join("\n")}` : null;
  useEffect(() => {
    if (!key || !stat || !names) {
      setState({ data: null, error: null, busy: false });
      return;
    }
    let stop = false;
    const ticket = ++powerTickets;
    setState((now) => ({ ...now, busy: true }));
    api.itemPower(names, stat, ticket).then(
      (power) => !stop && power && setState({ data: power, error: null, busy: false }),
      (error) => !stop && setState((now) => ({ data: now.data, error: errorText(error), busy: false })),
    );
    return () => {
      stop = true;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key]);
  return state;
}

/** The items shared between builds: read when the tab opens, and replaced by what sharing or deleting one answers. */
export function useSharedItems(opened: number) {
  return useLoaded<SharedItems>(`shared/${opened}`, () => api.sharedItems());
}
