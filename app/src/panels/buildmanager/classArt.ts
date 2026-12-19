// The game's round class and ascendancy pictures, the ones its class choice and its ascendancy trials show. The
// file names are the game's own, from its Characters and Ascendancy tables: most are the name without spaces, a few
// are not (Spirit Walker's picture still has the name it had in the game's files before, Wildspeaker). The program
// serves them made smaller (app/gameart/src/picture.rs).

const FOLDER = "Art/2DArt/BaseClassIllustrations/";

/** Ascendancies whose picture isn't "<name without spaces>Ascendancy.dds" (the game's Ascendancy table). */
const ASCENDANCY_FILES: Record<string, string> = {
  "Spirit Walker": "WildspeakerAscendancy",
  Ritualist: "PrimalistAscendancy",
  "Abyssal Lich": "LichAbyssalAscendancy",
  Stormweaver: "StormcallerAscendancy",
  "Disciple of Varashta": "DiscipleoftheDjinnAscendancy",
  "Gemling Legionnaire": "GemlingAscendancy",
  "Martial Artist": "MartialArtistIllustration",
  Inquisitor: "InquisitorAscendency",
};

/** The picture of a class ("Witch"): its base illustration. */
export function classPicture(className: string | null | undefined): string | null {
  return className ? `${FOLDER}${className.replace(/\s+/g, "")}BaseIllustration.dds` : null;
}

/** The picture of an ascendancy, or of the class when there is none. */
export function characterPicture(className: string | null | undefined, ascendancy: string | null | undefined): string | null {
  if (!ascendancy || ascendancy === "None") return classPicture(className);
  return `${FOLDER}${ASCENDANCY_FILES[ascendancy] ?? ascendancy.replace(/\s+/g, "") + "Ascendancy"}.dds`;
}

/** PoB's colour for a class name in its build list (colorCodes[CLASS] in src/Data/Global.lua). */
export const CLASS_COLOURS: Record<string, string> = {
  SCION: "#FFF0F0",
  MARAUDER: "#E05030",
  RANGER: "#70FF70",
  WITCH: "#7070FF",
  DUELIST: "#E0E070",
  TEMPLAR: "#C040FF",
  SHADOW: "#30C0D0",
  WARRIOR: "#E05030",
  HUNTRESS: "#70FF70",
  MERCENARY: "#E0E070",
  SORCERESS: "#7070FF",
  MONK: "#30C0D0",
  DRUID: "#C040FF",
};
