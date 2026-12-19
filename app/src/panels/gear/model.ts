// Where each of PoB's item slots sits in the Gear pane, and the words for an item's place and state.

import type { Inventory, ItemSlot, WeaponSet } from "../../api";

export type Rarity = "normal" | "magic" | "rare" | "unique";

/** The rarity class (r-…) the look files colour an item by. */
export function rarityOf(item: Pick<ItemSlot, "rarity">): Rarity {
  switch ((item.rarity ?? "").toLowerCase()) {
    case "magic":
      return "magic";
    case "rare":
      return "rare";
    case "unique":
    case "relic":
      return "unique";
    default:
      return "normal";
  }
}

/** A grid area of the paper doll (gear.css) and the silhouette its empty slot shows. */
export type Area = "w1" | "w2" | "s1" | "s2" | "t1" | "t2" | "hm" | "bd" | "am" | "r1" | "r2" | "r3" | "bt" | "gl" | "bo";
export type Kind = "weapon" | "helmet" | "body" | "gloves" | "boots" | "ring" | "amulet" | "belt";

export interface Place {
  area: Area;
  /** PoB's slot name. */
  slot: string;
  kind: Kind;
  /** What the slot is called here. */
  name: string;
  /** The weapon set of a weapon slot. */
  set?: 1 | 2 | 3;
}

export const DOLL: Place[] = [
  { area: "w1", slot: "Weapon 1", kind: "weapon", name: "Weapon 1", set: 1 },
  { area: "s1", slot: "Weapon 1 Swap", kind: "weapon", name: "Weapon 1, set II", set: 2 },
  { area: "hm", slot: "Helmet", kind: "helmet", name: "Helmet" },
  { area: "s2", slot: "Weapon 2 Swap", kind: "weapon", name: "Weapon 2, set II", set: 2 },
  { area: "t1", slot: "Weapon 1 Set 3", kind: "weapon", name: "Weapon 1, set III", set: 3 },
  { area: "t2", slot: "Weapon 2 Set 3", kind: "weapon", name: "Weapon 2, set III", set: 3 },
  { area: "w2", slot: "Weapon 2", kind: "weapon", name: "Weapon 2", set: 1 },
  { area: "r3", slot: "Ring 3", kind: "ring", name: "Ring 3" },
  { area: "bd", slot: "Body Armour", kind: "body", name: "Body Armour" },
  { area: "am", slot: "Amulet", kind: "amulet", name: "Amulet" },
  { area: "r1", slot: "Ring 1", kind: "ring", name: "Ring 1" },
  { area: "r2", slot: "Ring 2", kind: "ring", name: "Ring 2" },
  { area: "gl", slot: "Gloves", kind: "gloves", name: "Gloves" },
  { area: "bt", slot: "Belt", kind: "belt", name: "Belt" },
  { area: "bo", slot: "Boots", kind: "boots", name: "Boots" },
];

const DOLL_SLOTS = new Set(DOLL.map((place) => place.slot));

/** The paper doll's places for this build: the third ring when it has one, and set III's weapons when the build has a third set. */
export function dollPlaces(inventory: Pick<Inventory, "ring3" | "weaponSetCount">, items: ItemSlot[]): Place[] {
  const present = new Set(items.map((item) => item.slot));
  return DOLL.filter((place) =>
    (place.area !== "r3" || inventory.ring3 || present.has(place.slot))
    && (place.set !== 3 || inventory.weaponSetCount === 3 || present.has(place.slot)),
  );
}

export const FLASKS = ["Flask 1", "Flask 2"] as const;
export const CHARMS = ["Charm 1", "Charm 2", "Charm 3"] as const;
const BELT_SLOTS = new Set<string>([...FLASKS, ...CHARMS]);

/** The items that go in neither the doll nor the belt row: the tree's jewels (and anything PoB adds later). */
export function jewelsOf(items: ItemSlot[]): ItemSlot[] {
  return items.filter((item) => !DOLL_SLOTS.has(item.slot) && !BELT_SLOTS.has(item.slot));
}

export function roman(set: WeaponSet): string {
  return ["I", "II", "III"][set - 1];
}

/** The item's place in words, for the details' header and the slot's label. */
export function placeName(item: ItemSlot): string {
  const place = DOLL.find((each) => each.slot === item.slot);
  if (place) return place.set === 1 ? `${place.name}, set I` : place.name;
  if (item.socket !== undefined) return `Tree jewel, ${item.label.replace(/^Socket/, "socket")}`;
  return item.label;
}

/** Why PoB's calculation leaves the item out, in words; null when it uses it. */
export function whyUnused(item: ItemSlot, inventory: Inventory): string | null {
  if (item.active) return null;
  if (item.weaponSet && item.weaponSet !== inventory.weaponSet) return `Weapon set ${roman(item.weaponSet)} is not in use`;
  const charm = /^Charm (\d)$/.exec(item.slot);
  if (charm && Number(charm[1]) > inventory.charmSlots) {
    const slots = inventory.charmSlots;
    return `Locked: the build has ${slots === 0 ? "no charm slots" : `only ${slots} charm slot${slots === 1 ? "" : "s"}`}, so PoB does not use it`;
  }
  if (item.on === false) return "Switched off";
  if (item.slot === "Ring 3" && !inventory.ring3) return "Nothing gives a third ring slot";
  if (item.socket !== undefined) return "The socket is not allocated";
  return "Not in use";
}

/** The plain name of an item: a rare's or unique's own name, else its whole name. */
export function itemName(item: ItemSlot): string {
  return item.title ?? item.name;
}

/** A short word for a flask or charm in a small cell without art: "Life flask", "Thawing". */
export function shortName(item: ItemSlot): string {
  const base = item.base ?? item.name;
  const flask = /\b(Life|Mana)\s+Flask\b/i.exec(base);
  if (flask) return `${flask[1]} flask`;
  if (item.type === "Charm") return base.replace(/\s*Charm$/i, "");
  return item.title ?? base;
}
