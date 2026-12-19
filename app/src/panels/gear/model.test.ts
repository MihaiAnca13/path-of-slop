import { describe, expect, it } from "vitest";
import type { ItemSlot } from "../../api";
import { DOLL, dollPlaces, jewelsOf, placeName, roman } from "./model";

const nothing = { ring3: false, weaponSetCount: 2 as const };
const thirdSet = { ring3: false, weaponSetCount: 3 as const };

describe("the Gear pane's paper doll", () => {
  it("has places for set III's two weapon slots", () => {
    const places = DOLL.filter((place) => place.set === 3);
    expect(places.map((place) => place.slot)).toEqual(["Weapon 1 Set 3", "Weapon 2 Set 3"]);
    expect(places.map((place) => placeName({ slot: place.slot, label: place.name, active: false } as ItemSlot))).toEqual([
      "Weapon 1, set III",
      "Weapon 2, set III",
    ]);
    expect(roman(3)).toBe("III");
  });

  it("shows set III only when the build has a third set or an item in it", () => {
    expect(dollPlaces(nothing, []).some((place) => place.set === 3)).toBe(false);
    expect(dollPlaces(thirdSet, []).filter((place) => place.set === 3).map((place) => place.slot)).toEqual([
      "Weapon 1 Set 3",
      "Weapon 2 Set 3",
    ]);
    const item: ItemSlot = { slot: "Weapon 1 Set 3", label: "Weapon 1 Set 3", active: false } as ItemSlot;
    expect(dollPlaces(nothing, [item]).some((place) => place.slot === "Weapon 1 Set 3")).toBe(true);
  });

  it("leaves set III's weapons off the tree jewel list", () => {
    const slots = ["Weapon 1 Set 3", "Weapon 2 Set 3", "Jewel 1"].map((slot) => ({ slot, label: slot, active: false }) as ItemSlot);
    expect(jewelsOf(slots).map((item) => item.slot)).toEqual(["Jewel 1"]);
  });
});
