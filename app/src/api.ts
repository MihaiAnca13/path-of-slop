// What the window asks of the Rust side (app/src-tauri/src/main.rs), and the shapes that come back.
// The tree shapes are the engine's own: src/Ext/Engine/Tree.lua.

import { Channel, convertFileSrc, invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";

export interface EngineStatus {
  state: "starting" | "ready" | "failed";
  /** The engines running now: one until node power, gem power or uptimes start the others, and again after they stop. */
  engines: number;
  /** The engines that run for node power, gem power and uptimes. */
  capacity: number;
  /** Some of the other engines are starting because node power, gem power or uptimes asked for them. They don't
   *  wait: the engines join the work as they come up, and `engines` counts up. */
  growing: boolean;
  pinned: boolean;
  bootMs: number;
  error: string | null;
  pobRoot: string | null;
  pobVersion: string | null;
}

export interface BuildEntry {
  name: string;
  path: string;
  folder: string;
  source: "pob" | "dev" | "sample";
  className: string | null;
  ascendancy: string | null;
  level: number | null;
  modified: number;
  /** The builds folder it is in, an index into `BuildList.folders`; absent for the sample build. */
  root?: number;
}

/** A folder inside a builds folder (app/src-tauri/src/build_files.rs). */
export interface BuildDir {
  name: string;
  path: string;
  /** An index into `BuildList.folders`. */
  root: number;
  /** Where it is below its builds folder, "/" between the names: what `BuildEntry.folder` is for the builds in it. */
  folder: string;
  modified: number;
}

export interface BuildList {
  builds: BuildEntry[];
  /** The builds folders: an installed PoB's first, then that of PoB run from this checkout. */
  folders: string[];
  /** Every folder in them, empty ones too. */
  dirs: BuildDir[];
}

export type NodeType = "Normal" | "Notable" | "Keystone" | "Socket" | "ClassStart" | "AscendClassStart" | "Mastery";

export interface TreeNode {
  id: number;
  x: number;
  y: number;
  type: NodeType;
  name: string;
  stats: string[];
  ascendancy?: string;
  attribute?: boolean;
  /** The images PoB draws the node with. Sizes are half widths and half heights in tree units. */
  icon?: string;
  iconSize?: [number, number];
  /** Allocated, on the path being hovered, unallocated. A jewel socket is only its frame. */
  frame?: [string, string, string];
  frameSize?: [number, number];
  /** The pattern behind notables and keystones, faint until the node is allocated. */
  effect?: string;
  effectSize?: [number, number];
  /** The radius within which the pointer is on the node, in tree units. */
  size?: number;
}

/** x1, y1 ... x4, y4 in tree units. */
export type Quad = number[];

/** The artwork around the nodes, as PassiveTreeView:Draw uses it (src/Ext/Engine/Tree.lua). */
export interface TreeArt {
  /** Files in PoB's TreeData/<version>/. */
  files: string[];
  /** name -> [file (counted from 1), layer (counted from 1; 0 for a plain image), u0?, v0?, u1?, v1?] */
  images: Record<string, number[]>;
  groups: [x: number, y: number, image: string, halfWidth: number, halfHeight: number, isHalf: boolean][];
  decor: [x: number, y: number, image: string, halfWidth: number, halfHeight: number, nodeId: number][];
  /** Images and quads per state: normal, on the hovered path, allocated. One quad when all three are the same. */
  connectors: [a: number, b: number, ascendancy: string | false, images: (string | false)[], quads: Quad | Quad[], texture: number[]][];
}

export type Backdrop = [image: string, x: number, y: number, halfWidth: number, halfHeight: number, angle: number, brightness: number];

/** [a, b] is a straight line; [a, b, cx, cy, r] the shorter arc between them around (cx, cy). */
export type TreeLink = [number, number] | [number, number, number, number, number];

export type Attribute = "Str" | "Dex" | "Int";

export interface TreeState {
  activeSpec: number;
  specs: { index: number; title: string }[];
  alloc: number[];
  /** [id, points needed, next node towards the allocated tree (absent when the node touches it)] */
  reach: ([number, number] | [number, number, number])[];
  locked: number[];
  /** For allocated nodes that others hang from: [id, the nodes that go with it...] */
  depends: number[][];
  /** The jewel shown in an allocated socket. */
  jewels: [id: number, image: string][];
  /** The large images behind the tree, in drawing order. */
  backdrop: Backdrop[];
  /** Ascendancies not drawn: those PoB leaves out because another stands in their place, and once the build has
   *  an ascendancy, every other one, as in the game. */
  hiddenAscendancies: string[];
  /** The ascendancies whose nodes the engine moved into the circle in the middle of the tree: the build's own, and
   *  the one whose nodes it uses (Abyssal Lich uses Lich's, which keep the name "Lich"). Empty without an
   *  ascendancy. Node positions depend on it, so the tree must be asked for again if the ascendancy changes. */
  ownAscendancies: string[];
  points: { used: number; max: number; ascendancyUsed: number; ascendancyMax: number };
  className: string;
  ascendancy?: string;
  ascendancyName?: string;
  secondaryAscendancy?: string;
  attribute: Attribute;
  canUndo: boolean;
  canRedo: boolean;
}

export interface TreeData {
  version: string;
  nodes: TreeNode[];
  links: TreeLink[];
  art: TreeArt;
  classStart?: number;
  state: TreeState;
}

export interface Summary {
  name: string;
  className: string;
  ascendancy: string;
  level: number;
  /** PoB works the level out from the points spent (its Auto button); false when the level was set. */
  levelAuto: boolean;
  allocatedNodes: number;
  /** PoB's output for the main skill, by its own names ("Life", "CombinedDPS", ...), and `MinionCombinedDPS`: the
   *  minion's CombinedDPS when the main skill is a minion skill (the player's own is 0 for it), absent otherwise. */
  stats: Record<string, number | undefined>;
  /** PoB's sidebar, top to bottom: [label, value] with PoB's colour codes, false for a gap. */
  sidebar: ([label: string, value: string] | false)[];
  /** What PoB warns about under its sidebar. */
  warnings: string[];
}

export interface Gem {
  name: string;
  level?: number;
  quality?: number;
  enabled: boolean;
  /** A PoB colour code, such as "^x7070FF". */
  color?: string;
  support: boolean;
  /** Where the gem is in its group, counted from 1. A gem is addressed by its group's index and this. */
  slot: number;
  /** PoB's key in its gem data, such as "Metadata/Items/Gems/SkillGemFireball". Absent for a skill an item or the tree grants. */
  id?: string;
  /** The gem's id in the game's BaseItemTypes table, which its art is found by. Not always `id`. */
  gameId?: string;
  /** The id of the skill the gem grants, such as "FireballPlayer". */
  skillId?: string;
  /** The skill's icon in the game files, such as "Art/2DArt/SkillIcons/SorceressGreaterFireball.dds". Supports have none. */
  icon?: string;
  /** The attribute the gem belongs to, which colours it: red, green, blue. Absent for a gem of none of them (white). */
  attr?: "Str" | "Dex" | "Int";
  tier?: number;
  /** The highest level the gem reaches without corruption. */
  maxLevel?: number;
  /** How many of it PoB counts, for minions and the like; 1 for most gems. */
  count: number;
  /** Present when PoB records it for the gem. */
  corrupted?: boolean;
  /** PoB's tooltip for the gem, as its Skills tab shows it, in the shape of `ItemSlot.lines`. Absent when PoB has no
   *  gem data for it. */
  lines?: ([text: string, size: number] | false)[];
}

export interface SkillGroup {
  index: number;
  label: string;
  slot?: string;
  enabled: boolean;
  /** The group the sidebar's numbers and node power are for. */
  main: boolean;
  /** What grants the skill, as PoB writes it: "Item:<item id>:<item name>", "Tree:<node id>", "Default Attack" (a
   *  weapon's own attack), "Explode" or "Thorns". Absent for gems the build put in itself. */
  source?: string;
  /** The weapon sets the group's skills can be used in, out of the build's two (or three): [1, 2], [1], [2, 3] and so on. */
  weaponSets: WeaponSet[];
  /** The group counts towards Full DPS: it is ticked for it and enabled. */
  fullDPS: boolean;
  /** What the group's Label box holds: "" when PoB names the group after its skill (`label`). */
  ownLabel: string;
  /** Its "Include in Full DPS" box, ticked or not (`fullDPS` also needs the group enabled). */
  inFullDPS: boolean;
  /** Why PoB doesn't let its Set 1 and Set 2 boxes change; absent when it does. */
  setsFixed?: string;
  gems: Gem[];
  /** On the main group only, when its main skill has two parts or more (Hexblast's "Curse at least half expired", a
   *  secondary explosion): the names of the parts, as PoB's sidebar lists them, and the one the numbers are for,
   *  counted from 1. */
  parts?: string[];
  part?: number;
}

/** A weapon set: the third comes with "Gain an additional Weapon Set". */
export type WeaponSet = 1 | 2 | 3;
/** A line of PoB's tooltip: its text with PoB's colour codes and its font size; false for a separator. A line of the
 *  item in the item viewer also has its key, which a click on it sends to switch it off or on, and whether it is off. */
export type TipLine = [text: string, size: number, key?: number, off?: boolean] | false;

export interface ItemSlot {
  slot: string;
  label: string;
  /** The item's id in the build: what the item viewer opens it by. */
  id?: number;
  /** The passive node a jewel sits in. */
  socket?: number;
  /** PoB's calculation uses the item now. False for the weapon set not in use, a jewel socket that isn't
   *  allocated or that the item doesn't have, Ring 3 without the slot, an item another one disables, a flask or
   *  charm that isn't switched on (`on`), and a charm beyond `Sheet.inventory.charmSlots`. */
  active: boolean;
  /** A flask's or charm's "Activate" box. Absent for other slots. */
  on?: boolean;
  /** 1 to 3 for the weapon slots of each set ("Weapon 1", "Weapon 1 Swap", "Weapon 1 Set 3") and their jewel sockets. */
  weaponSet?: WeaponSet;
  /** For a jewel socket on an item ("Weapon 1 Jewel Socket 1"): the item's slot. */
  parent?: string;
  name: string;
  title?: string;
  base?: string;
  /** The base's id in the game's BaseItemTypes table, such as "Metadata/Items/Weapons/OneHandWeapons/Wands/FourWand3":
   *  what its art and size in the inventory are found by. */
  baseId?: string;
  type?: string;
  rarity?: string;
  quality?: number;
  corrupted: boolean;
  /** How many rune sockets the item has. */
  sockets: number;
  /** What is in them, in socket order: a rune's (or soul core's) name, false for an empty socket. As long as `sockets`. */
  runes: (string | false)[];
  /** PoB's own tooltip: [text with colour codes, font size] per line, false for a separator. */
  lines: TipLine[];
}

/** What the inventory looks like for the build. */
export interface Inventory {
  /** The weapon set PoB's calculation uses: the main skill's, or the Items tab's I/II/III when the skill works in all. */
  weaponSet: WeaponSet;
  /** How many charms PoB applies, 0 to 3: what the belt (and anything else) gives. Ticked charms beyond it do nothing. */
  charmSlots: number;
  /** PoB shows the third ring slot: something grants it. */
  ring3: boolean;
  /** The weapon set the Items tab's I/II switch shows. */
  shownSet: WeaponSet;
  weaponSetCount: 2 | 3;
}

/** One choice of a list in PoB's Gem Options box. */
export interface Choice {
  value: string;
  label: string;
}

/** PoB's Gem Options box on its Skills tab: settings of the build, saved with it (src/Ext/Engine/Groups.lua). */
export interface GemOptions {
  /** "Sort gems by DPS", and the stat it sorts by: one of `stats`. */
  sortByDPS: boolean;
  sortStat: string;
  /** The level a gem goes in at: one of `levels` ("normalMaximum", "characterLevel"...). */
  defaultLevel: string;
  defaultQuality: number;
  /** Which supports the gem lists offer: one of `supports` ("ALL", "NORMAL", "LINEAGE"). */
  showSupports: string;
  showLegacy: boolean;
  stats: Choice[];
  levels: Choice[];
  supports: Choice[];
}

/** One slot of PoB's Items tab, shown or not, as its list of slots has it (src/Ext/Engine/Slots.lua). */
export interface SlotRow {
  slot: string;
  label: string;
  /** PoB's Items tab shows the slot now: the weapon set shown, the third ring slot only with the slot, a socket in
   *  the tree only when it is allocated. */
  shown: boolean;
  /** The id of the item in it, 0 for none. */
  item: number;
  /** The ids of the items its dropdown offers besides "None", in the dropdown's order (`Sheet.stock`). */
  choices: number[];
  /** A flask's or charm's "Activate" box; absent for other slots. */
  on?: boolean;
  weaponSet?: WeaponSet;
  /** For a jewel socket on an item: the item's slot. */
  parent?: string;
  /** For a jewel socket in the passive tree: its node. */
  socket?: number;
}

/** One item of the build, equipped or not. */
export interface StockItem {
  id: number;
  name: string;
  /** "NORMAL", "MAGIC", "RARE", "UNIQUE" or "RELIC". */
  rarity: string;
  type?: string;
}

/** An item as `ItemSlot` describes an equipped one, for any item of the build in any slot: its tooltip then says
 *  what putting it there would give (an `ItemTip` for that slot, with the slot's name and label). */
export type ItemShown = Omit<ItemSlot, "active" | "on" | "weaponSet" | "parent">;

/** A change to a skill group's own boxes; a field left out stays as it is. */
export interface GroupChange {
  label?: string;
  set1?: boolean;
  set2?: boolean;
  enabled?: boolean;
  fullDPS?: boolean;
}

/** A change to the Gem Options box; a field left out stays as it is. */
export type GemOptionsChange = Partial<Pick<GemOptions, "sortByDPS" | "sortStat" | "defaultLevel" | "defaultQuality" | "showSupports" | "showLegacy">>;

/** The parts of a build beside the tree (src/Ext/Engine/Sheet.lua). */
export interface Sheet {
  skills: SkillGroup[];
  items: ItemSlot[];
  inventory: Inventory;
  config: ConfigSection[];
  calcs: CalcSection[];
  /** PoB's Items tab, slot by slot, and every item of the build: for the list view. */
  slots: SlotRow[];
  stock: StockItem[];
  gemOptions: GemOptions;
  /** How much of the time options of the Configuration tab hold; empty when the build has no uptimes. */
  uptimes: Uptime[];
}

/** One row of a section of PoB's Calcs tab. A row without a label holds the headings of the section's columns. */
export interface CalcRow {
  label?: string;
  /** One of PoB's colour codes, for the label. */
  colour?: string;
  /** The text of each cell, with PoB's colour codes left in; "" for an empty cell. */
  cells: string[];
  /** In the Calcs tab averaged over uptimes (`Weighted.calcs`): a cell differs from PoB's own. */
  weighted?: true;
}

/** A section of PoB's Calcs tab, as it shows it for the main skill. */
export interface CalcSection {
  name: string;
  /** The section's headline figure, shown beside its name. */
  extra?: string;
  /** PoB's colour code for the section: offence, life, mana, defence and so on. */
  colour: string;
  /** PoB starts with this section closed. */
  collapsed: boolean;
  rows: CalcRow[];
  /** In the Calcs tab averaged over uptimes: `extra` differs from PoB's own. */
  weightedExtra?: true;
}

/** One option of PoB's Configuration tab, with PoB's colour codes left in its label. */
export interface ConfigOption {
  var: string;
  kind: "check" | "number" | "list";
  label: string;
  tip?: string;
  /** Set to something other than PoB's default. */
  changed: boolean;
  /** check: ticked or not. number: what was typed; absent when the field is empty and PoB uses `placeholder`. */
  value?: boolean | number;
  placeholder?: number;
  /** list: the labels of the choices, and the 1-based index of the one in use. */
  choices?: string[];
  selected?: number;
}

/** A section of the Configuration tab with the options that apply to the build as it is now. */
export interface ConfigSection {
  name: string;
  options: ConfigOption[];
}

/**
 * How much of the time an option of the Configuration tab holds (src/Ext/Engine/Uptime.lua): an option that is
 * ticked or not for a percent of the time, or a number spread over several values. The window then shows DPS and the
 * other per-second numbers averaged over those states (`Weighted`).
 */
export interface Uptime {
  /** The option's name, as `ConfigOption.var`. */
  var: string;
  /** The option's label in the Configuration tab, with PoB's colour codes. Only in what the engine sends. */
  label?: string;
  /** An option that is ticked or not: how much of the time it is ticked, 0 to 100. */
  percent?: number;
  /** A number: the values it takes and how much of the time each holds, adding up to 100. */
  spread?: { value: number; percent: number }[];
}

/** The build's numbers averaged over the states its uptimes make, each state worked out by PoB. */
export interface Weighted {
  /** How many states were averaged. */
  states: number;
  uptimes: Uptime[];
  /** As `Summary.stats`: the per-second ones averaged, the others as the Configuration tab has them. */
  stats: Record<string, number | undefined>;
  /** PoB's sidebar with the averaged numbers, in the shape of `Summary.sidebar`. */
  sidebar: Summary["sidebar"];
  /** For each row of `sidebar`: its number differs from PoB's own for the build as it is. */
  changed: boolean[];
  /** The Calcs tab with the averaged numbers; rows that differ from PoB's own have `weighted`. */
  calcs: CalcSection[];
}

export interface UptimeNumbers {
  ticket: number;
  /** Null when the build has no uptimes. */
  weighted: Weighted | null;
  /** The states there are, and how many were worked out: the build's own state needs no calculation. */
  states: number;
  ran: number;
  ms: number;
  engines: number;
}

export interface PowerStat {
  stat: string;
  label: string;
}

export interface Opened {
  name: string;
  path: string | null;
  summary: Summary;
  tree: TreeData;
  powerStats: PowerStat[];
  sheet: Sheet;
  loadMs: number;
  /** What a game build planner file named that PoB can't take. */
  unknowns: string[];
}

export interface Edited {
  summary: Summary;
  state: TreeState;
  sheet: Sheet;
  /** Supplied when a saved tree is selected or the build is reset. */
  tree?: TreeData;
  ms: number;
}

export interface PowerRow {
  id: number;
  /** Passive points needed to reach the node. */
  distance?: number;
  /** One stat: its change from this node alone. */
  singleStat?: number;
  /** One stat: its change from the whole path to the node. */
  pathPower?: number;
  /** Combined view: DPS gained, as a fraction of current DPS. */
  offence?: number;
  /** Combined view: PoB's defence score. */
  defence?: number;
}

export interface Power {
  ticket: number;
  stat: string | null;
  maxDepth: number | null;
  nodes: PowerRow[];
  powerMax: { singleStat: number; offence: number; offencePerPoint: number; defence: number; defencePerPoint: number };
  ms: number;
  engines: number;
  /** Set while only some of the nodes are worked out: how many slices of the tree came back, of how many. */
  partial?: { done: number; slices: number };
}

/** The nodes of one more slice of the tree, while the engines for node power start and the list fills in. */
export interface PowerPart {
  ticket: number;
  nodes: PowerRow[];
  /** The largest values over every node so far. */
  powerMax: Power["powerMax"];
  done: number;
  slices: number;
  engines: number;
  ms: number;
}

/** Spirit gems are the active gems cut from Uncut Spirit Gems, and persistent buffs from elsewhere. */
export type GemKind = "active" | "spirit" | "support";

/** One gem PoB knows (src/Ext/Engine/Gems.lua). */
export interface GemInfo {
  /** The gem's key in PoB's data: what the other gem requests take. */
  id: string;
  /** The game's own id, which differs from `id` for most gems. */
  gameId: string;
  skillId: string;
  name: string;
  kind: GemKind;
  tier?: number;
  /** PoB's tag names, sorted: "fire", "projectile", "spell"... */
  tags: string[];
  /** The tags as the game writes them under the gem's name. */
  tagString?: string;
  gemType?: string;
  family?: string;
  lineage: boolean;
  /** The weapons the gem needs, as the game lists them. */
  weapon?: string;
  /** The gem's colour as an attribute; absent for white gems. */
  attr?: Attribute;
  reqStr?: number;
  reqDex?: number;
  reqInt?: number;
  /** The character level the gem's first level needs. */
  levelReq?: number;
  maxLevel?: number;
  /** PoB's name for the skill's icon; supports have none. */
  icon?: string;
  /** Not a gem but a skill an item or the passive tree gives. PoB's gem list doesn't offer these. */
  granted?: "item" | "tree";
  legacy?: true;
}

export interface GemCatalog {
  gems: GemInfo[];
  /** The stats gems can be ranked by: the Skills tab's "Sort gems by DPS" list. */
  stats: PowerStat[];
  /** The build's own choice among them. */
  stat: string;
}

/** One socket of a skill group, as the gem requests address it. */
export interface GemSocket {
  /** The group, counted from 1 (SkillGroup.index), or "new" for the first gem of a new group. */
  group: number | "new";
  /** The socket, counted from 1 (Gem.slot); one past the group's last gem is a new socket. 1 for group "new". */
  slot: number;
}

/** The level every gem of a ranking is worked out at: "current" is the level of the gem in the socket. */
export type GemLevel = "max" | "character" | "current" | number;

/**
 * What a ranking measures: "main" is the build's main skill, as PoB's gem list does, so most supports change
 * nothing in a group that isn't the main skill; "group" is the socket's own group, as if it were the main skill.
 */
export type GemMeasure = "main" | "group";

/** How to rank the gems for one socket; a field left out is left to the socket and the build. */
export interface GemRankOptions {
  /** A socket holding a gem ranks gems of its kind; a new socket ranks supports unless told "active". Leave it out
   *  for group "new": a new group always ranks active gems, and the engine refuses "active" or "support" there. */
  kind?: "active" | "support" | null;
  /** One of GemCatalog.stats; the build's own choice when left out. */
  stat?: string | null;
  /** The build's default gem level setting when left out. */
  level?: GemLevel | null;
  /** "main" when left out. */
  measure?: GemMeasure | null;
}

export interface GemRow {
  id: string;
  /** The stat with this gem in the socket; absent when PoB's number isn't finite. */
  value?: number;
  /** false when the gem can't work there; `reason` then says why. */
  usable: boolean;
  reason?: string;
}

/** The gems that could go into one socket, ranked as PoB's gem list does. */
export interface GemPower {
  ticket: number;
  /** "new" is the first gem of a new skill group. */
  kind: "active" | "support" | "new";
  group: number | "new";
  slot: number;
  /** The id of the gem in the socket now. */
  current?: string;
  stat: string;
  measure: GemMeasure;
  /** The stat as the build is now: of the main skill, or of the group's own with measure "group". */
  base?: number;
  /** Supports that can support a skill of the group; empty for active sockets. */
  canSupport: string[];
  /** Usable gems by value, best first, then the others. */
  rows: GemRow[];
  ms: number;
  engines: number;
}

/** What allocating a node (or deallocating an allocated one) would change, as PoB's tree tooltip says it. */
export interface NodePreview {
  /** "deallocate" for an allocated node, "granted" for a node an item grants (previewed as removed). */
  mode: "allocate" | "deallocate" | "granted";
  /** This node alone: PoB's lines with its colour codes, without its heading. Empty when nothing would change. */
  node: string[];
  /** With the whole path to it, or everything that depends on it. Empty when that is the node alone. */
  path: string[];
  /** Nodes in that path, the node included; 0 when it can't be reached. */
  pathLength: number;
  /** PoB's heading sentence for each block. */
  headers: { node: string; path?: string };
}

export type EditOp = "alloc" | "dealloc" | "undo" | "redo";

/**
 * The game's own pictures, read from the player's Path of Exile 2 install while the app runs (app/gameart,
 * src-tauri/src/gameart.rs). Nothing of the game is in the repository. `artUrl(art, path)` gives a picture's address.
 *
 * Finding the picture of:
 * - an item base: `art.bases[item.baseId]` is `[w, h, path]`, w x h its size in inventory cells (ItemSlot.baseId);
 * - a unique: `art.uniques[item.title]?.[0]` (a few uniques have several pictures, one per variant; the first is
 *   the usual one); its size is its base's;
 * - a socketed rune or soul core: its name -> `art.runes[name]`, a base id -> `art.bases[baseId]`;
 * - a support gem, or an active gem as an item: `art.bases[gem.gameId]`, 1 x 1;
 * - a skill icon: `gem.icon` is a path already ("Art/2DArt/SkillIcons/SorceressGreaterFireball.dds"): `artUrl(art, gem.icon)`.
 *
 * Pictures are PNG at the game's own size: 108 px for one cell and 104 more for each further cell (1x1 108x108,
 * 2x1 212x108, 2x2 212x212, 1x3 108x316, 2x3 212x316, 2x4 212x420; a few are smaller), skill icons 64x64. A flask
 * is stored as three layers and comes as one picture of the full flask, 105x212. Fit a picture into its cells
 * (object-fit: contain). A picture the game hasn't got answers 404, so an <img> fires `error`: show the text instead.
 *
 * Addresses hold `key`, and stop working when the game is patched while the app runs. So when a picture fails, call
 * `api.gameArt()` again (it answers at once while nothing changed): if `key` changed, make every address again from
 * the new answer; if not, the game really hasn't that picture.
 */
export interface GameArt {
  /** Pictures can be loaded: `key` is set. */
  available: boolean;
  /** Why there are no pictures ("Path of Exile 2 wasn't found; set POE2_PATH to its folder"), or why the maps
   *  below are empty although pictures load (skill icons need no map). */
  reason?: string;
  /** The version of the game the addresses are for; it changes when the game is patched. */
  key?: string;
  /** Item base id -> [width in cells, height in cells, art path]. */
  bases: Record<string, [w: number, h: number, path: string]>;
  /** Unique name -> its art paths. */
  uniques: Record<string, string[]>;
  /** Rune or soul core name -> its base id in `bases`. */
  runes: Record<string, string>;
  /** The tabs of the game's Gemcutting window, in the window's order; empty without the maps. */
  tabs: GemTab[];
  /** A gem's `gameId` -> the tabs it is on, as indexes into `tabs`; a gem on no tab is left out. */
  gemTabs: Record<string, number[]>;
  /** A support gem's `gameId` -> the round icon it has in a support socket, an art path for `artUrl`. */
  supports: Record<string, string>;
}

/** One tab of the game's Gemcutting window ("Elemental", "Mace"...). Its pictures are interface pictures, named as
 *  the game's data names them: `artUrl(art, uiArtPath(tab.icon))`. A picture the game's data names wrongly is "":
 *  show the tab without it. */
export interface GemTab {
  id: string;
  name: string;
  icon: string;
  background: string;
}

/** The art path of one of the game's interface pictures, from the name the game's data gives it:
 *  "Art/2DArt/UIImages/InGame/Common/Separator" is the file "Art/Textures/Interface/2D/2DArt/UIImages/InGame/Common/Separator.dds". */
export function uiArtPath(name: string): string {
  const bare = name.replace(/\.dds$/i, "");
  return `Art/Textures/Interface/2D/${bare.replace(/^Art\//i, "")}.dds`;
}

// --- the Stash: the build's items, PoB's uniques and rare templates, the shared items (src/Ext/Engine/Items.lua) ---

/** An item as a list draws it, without its tooltip: the fields of `ItemSlot` that describe the item itself. */
export interface StashItem {
  /** PoB's full name: "Andvarius, Gold Ring"; a unique's or template's name in its list. */
  name: string;
  title?: string;
  base?: string;
  baseId?: string;
  type?: string;
  rarity?: string;
  quality?: number;
  corrupted: boolean;
  sockets: number;
  runes: (string | false)[];
}

/** One of the build's items, as PoB's list of them shows it. */
export interface BuildItem extends StashItem {
  /** The item's id in the build. */
  id: number;
  /** PoB's line for it, with colour codes: its name, then "(Unused)" or "(Used in '…')". */
  label: string;
  /** The slot it is in, in the item set in use. */
  equipped?: string;
  /** PoB's "Del Unused" would delete it: equipped in no item set and socketed in no tree. */
  unused: boolean;
}

export interface BuildItems {
  items: BuildItem[];
  /** The choices of the list's loadout filter: "Any Loadout", "Current Loadout", "Unused Items", then the loadouts. */
  loadouts: string[];
  /** The one used, from 1. */
  loadout: number;
}

/** PoB's two lists to pick items from. */
export type ItemDb = "unique" | "rare";

/** One drop-down box above a list to pick from: its name ("slot", "type", "league", "requirement", "obtainable",
 *  "searchMode"), its choices as PoB words them, and the one chosen, from 1. */
export interface ItemFilter {
  name: string;
  choices: string[];
  selected: number;
}

/** The names PoB's filters let through, in order by name. The unique list also has the stats it can be sorted by, the
 *  first being by name (no `stat`). */
export interface ItemDbList {
  db: ItemDb;
  names: string[];
  filters: ItemFilter[];
  search: string;
  sorts?: { label: string; stat?: string }[];
}

/** The uniques sorted by the build's `stat` with each, best first; `value` is null where PoB has none. */
export interface ItemPower {
  ticket: number;
  stat: string;
  rows: { name: string; value: number | null }[];
  ms: number;
  engines: number;
}

/** How a request names an item: one of the build's by id, a unique or template by name, or any item by its text. */
export type ItemRef = { id: number } | { db: ItemDb; name: string } | { raw: string };

/** PoB's tooltip for an item, with what equipping it would change, and the slots it can go in now. */
export interface ItemTip {
  lines: TipLine[];
  slots: string[];
  item: StashItem;
}

/** An item shared between builds, in PoB's Settings.xml. */
export interface SharedItem extends StashItem {
  /** Its place in the list, from 1. */
  index: number;
  /** Its text, which names it in requests. */
  raw: string;
  /** PoB knows its base; one it doesn't can only be deleted. */
  known: boolean;
}

export interface SharedItems {
  /** PoB's Settings.xml the list is in. */
  file: string;
  items: SharedItem[];
}

// --- the item viewer: crafting, an item's text, Ctrl+V, editing an item (items.bench in src/Ext/Engine/Items.lua) ---

/** One choice of a list in the item viewer: its words; a base's name and id (for its picture); an affix's tiers. */
export interface BenchChoice {
  label: string;
  name?: string;
  id?: string;
  tiers?: number;
}

/** One tier of the affix chosen in a list, lowest first: its name ("of the Kaleidoscope"), its level and its lines. */
export interface BenchTier {
  id: string;
  affix?: string;
  level?: number;
  lines: string[];
}

/** Where in the viewer a control is, in PoB's order. */
export type BenchSection = "variant" | "sockets" | "enchant" | "quality" | "catalyst" | "cluster" | "runes" | "sorting" | "affixes" | "custom" | "range";

/** PoB's windows over the viewer: Craft item, an item's text, Add modifier, Anoint, Corrupt. */
export type BenchWindow = "craft" | "text" | "modifier" | "anoint" | "corrupt";

interface BenchControlBase {
  /** PoB's name for the control, which a request names it by. */
  name: string;
  /** The words PoB writes beside it. */
  label?: string;
  enabled: boolean;
  section?: BenchSection;
  /** A button that opens one of PoB's windows, and for anointing which anointment. */
  popup?: BenchWindow;
  slot?: number;
}

export interface BenchList extends BenchControlBase {
  kind: "list";
  choices: BenchChoice[];
  /** From 1. */
  selected: number;
  /** PoB has a tooltip for each choice. */
  tips: boolean;
  /** For an affix: the tiers of the one chosen. */
  tierList?: BenchTier[];
}

export interface BenchSlider extends BenchControlBase {
  kind: "slider";
  /** 0 to 1. */
  value: number;
  /** The tiers it spans, for an affix's roll. */
  steps?: number;
  /** PoB's tooltip for it at this value. */
  tip?: TipLine[];
}

export interface BenchText extends BenchControlBase {
  kind: "text";
  value: string;
  numeric: boolean;
  prompt?: string;
}

export interface BenchButton extends BenchControlBase {
  kind: "button" | "label";
  caption?: string;
}

export interface BenchCheck extends BenchControlBase {
  kind: "check";
  value: boolean;
}

/** A notable the item can be anointed with. */
export interface BenchNode {
  id: number;
  name: string;
  lines: string[];
  recipe: string[];
}

/** PoB's list of notables in its Anoint window, as its search and sort leave it. */
export interface BenchNodes extends BenchControlBase {
  kind: "nodes";
  rows: BenchNode[];
  /** The node chosen, by id. */
  selected?: number;
  search: string;
  sorts: string[];
  sort: number;
}

export type BenchControl = BenchList | BenchSlider | BenchText | BenchButton | BenchCheck | BenchNodes;

/** The choices of the viewer that aren't the item's: the order of the affix lists, the line the roll slider is for. */
export interface BenchUi {
  craftingSorting: number;
  displayItemRangeLine: number;
}

/** The item in the viewer. The window keeps `raw` and `id` and sends them with the next request. */
export interface BenchItem {
  raw: string;
  /** The build's item it is: keeping it puts it back in its place. */
  id?: number;
  /** PoB's words for keeping it: "Add to build", or "Save" for one of the build's items. */
  keep: string;
  controls: BenchControl[];
  /** PoB's tooltip for it, with what equipping it in each slot would change. */
  lines: TipLine[];
  /** The slots it can go in now. */
  slots: string[];
  item: StashItem;
  /** Its lines PoB can't read. */
  unread: string[];
  ui: BenchUi;
}

/** One of PoB's windows over the viewer, as it is after the request. */
export interface BenchPopup {
  name: BenchWindow;
  title: string;
  controls: BenchControl[];
  /** The buttons a request may press: "save" (Create, Save, Add, Anoint, Corrupt), and Corrupt's "enchants" and "rolls". */
  buttons: { name: string; caption: string; enabled: boolean }[];
}

/** Something done in the viewer or in one of its windows: choose in a list (from 1; a notable by its id), move a
 *  slider (0 to 1), type into a field, press a button, tick a box, or (in the viewer) click a line of the tooltip. */
export interface BenchAct {
  control?: string;
  select?: number;
  value?: number;
  text?: string;
  click?: boolean;
  check?: boolean;
  toggle?: number;
}

export interface BenchRequest {
  /** Puts an item in the viewer: one of the build's, a unique or template, any item's text, or a paste of one. */
  open?: ItemRef | { paste: string };
  /** The item the window holds. */
  raw?: string;
  id?: number;
  ui?: Partial<BenchUi>;
  act?: BenchAct;
  /** One of PoB's windows: opened, the acts done in it in order, a tooltip of one of its controls, a button pressed. */
  popup?: { name: BenchWindow; slot?: number; set?: BenchAct[]; tip?: { control: string; index?: number }; press?: string };
  /** PoB's tooltip for a choice of one of the viewer's lists. */
  tip?: { control: string; index: number };
}

export interface BenchAnswer {
  /** Absent while the viewer is empty (the Craft item window before "Create"). */
  bench?: BenchItem;
  /** Absent once the window closed. */
  popup?: BenchPopup;
  tip?: TipLine[];
  /** The lines of the item in the tooltip asked for that PoB can't read. */
  unread?: string[];
  /** PoB went on to its text window: "Create" on a unique does. */
  next?: "text";
}

/** The address of one of the game's pictures, for an <img> or a CSS url(), in any window of the app; null when the
 *  game's pictures can't be loaded. `path` is the game's own, in any case: "Art/2DItems/Rings/Basetypes/AmethystRing.dds".
 *  The game's fonts have addresses too, for an @font-face: "Art/2DArt/Fonts/fontin-smallcaps.ttf". */
export function artUrl(art: GameArt, path: string): string | null {
  return art.available && art.key ? convertFileSrc(`${art.key}/${path}`, "gameart") : null;
}

// --- the Planner: checks, upgrades, setups, transition, trade, crafting, combat settings, comparisons and assistant ---

export interface PlannerProblem {
  key: string;
  severity: "error" | "warning" | "info";
  title: string;
  detail: string;
  slot?: string;
  item?: string;
  group?: number;
}

export interface PlannerChecks {
  problems: PlannerProblem[];
  counts: { error: number; warning: number; info: number };
}

export interface UpgradeConstraints {
  keepResistances?: boolean;
  cappedResistances?: boolean;
  keepBlock?: boolean;
  keepLife?: boolean;
  keepEHP?: boolean;
  keepAttributes?: boolean;
  simplePlaystyle?: boolean;
  minLife?: number;
  minBlock?: number;
}

export interface UpgradeRow {
  kind: "node" | "item" | "gem";
  name: string;
  benefit: number;
  cost: number;
  costKnown: boolean;
  /** Absent when the cost is unknown. */
  ratio?: number;
  eligible: boolean;
  withinBudget?: boolean | null;
  reasons?: string[];
  warnings?: string[];
  id?: number;
  points?: number;
  slot?: string | number;
  ref?: ItemRef;
  itemId?: number;
  group?: number;
  gemId?: string;
  detail?: string;
  value?: number;
  baseValue?: number;
}

export interface UpgradeRanking {
  stat: string;
  base: number;
  budget?: number | null;
  rows: UpgradeRow[];
}

export interface SetupRow {
  name: string;
  active: boolean;
  stats: Record<string, number | undefined>;
}

export interface SetupsList {
  setups: SetupRow[];
  active: string | null;
}

export interface TransitionStep {
  kind: "refund" | "level" | "buy" | "equip" | "unequip" | "alloc" | "gem" | "config" | "class" | "done";
  title: string;
  detail: string;
  nodeId?: number;
  slot?: string;
  item?: string;
  var?: string;
  requires?: string[];
  levels?: number;
}

export interface TransitionPlan {
  target: string;
  currentLevel: number;
  requiredLevel: number;
  targetLevel: number;
  steps: TransitionStep[];
  counts: Record<string, number>;
}

export interface TradeSearch {
  slot: string;
  item: StashItem;
  rarity: "unique" | "rare";
  category?: string;
  query: unknown;
  url: string;
  filters: { text: string; ids: string[]; value?: Record<string, number>; type?: string; unsupported?: boolean }[];
}

export interface TradeListingRow {
  index: number;
  name?: string;
  raw?: string;
  price?: number;
  currency?: string;
  slot?: string;
  fits?: boolean;
  ok?: boolean;
  value?: number;
  delta?: number;
  reasons?: string[];
  withinBudget?: boolean;
  error?: string;
  item?: StashItem;
}

export interface TradeSimulation {
  slot?: string;
  stat: string;
  base: number;
  rows: TradeListingRow[];
}

export interface CraftOutcome {
  socket?: number;
  rune?: string;
  label?: string;
  lines?: string[];
  modId?: string;
  affix?: string;
  side?: string;
  level?: number;
  value?: number;
  gain?: number;
}

export interface CraftHelp {
  slot: string;
  stat: string;
  item: StashItem;
  value: number;
  analysis: {
    rarity?: string;
    type?: string;
    base?: string;
    itemLevel?: number;
    quality?: number;
    corrupted: boolean;
    crafted: boolean;
    prefixes: number;
    suffixes: number;
    affixLimit: number;
    openPrefixes: number;
    openSuffixes: number;
    open: number;
    emptyRunes: number[];
    runeSockets: number;
    unread: string[];
  };
  steps: { step: string; detail: string; kind?: string }[];
  outcomes: { runes: CraftOutcome[]; affixes: CraftOutcome[] };
  buyInstead: { recommended: boolean; reasons: string[] };
}

export interface CombatInfo {
  profile: { preset: string; overrides: Record<string, boolean | number | string> };
  presets: { id: string; label: string; detail: string; overrides: Record<string, boolean | number | string> }[];
  active: boolean;
  states: number;
  maxStates: number;
  uptimes: Uptime[];
}

export interface CompareResult {
  stat: string;
  yours: { name: string; summary: Summary; stats: Summary["stats"] };
  comparisons: {
    name: string;
    source: string;
    summary: Summary;
    gap: number;
    causes: Record<string, number>;
    diff: {
      items: { slot: string; yours?: string; theirs?: string }[];
      tree: { yours: number; theirs: number; added: number[]; removed: number[]; class?: number; ascendancy?: number };
      skills: { yours: string[]; theirs: string[] };
      level: { yours?: number; theirs?: number };
    };
  }[];
  note: string;
}

export interface WorkspaceCounts {
  path: string;
  exists: boolean;
  version?: number;
  snapshots: number;
  experiments: number;
  prices: number;
  craftOutcomes: number;
  notes: number;
  comparisons: number;
  error?: string;
}

export interface AssistantInfo {
  running: boolean;
  port: number | null;
  url: string | null;
  mcp: string | null;
  build?: string;
  experiment?: string;
  cancel?: string;
  tools: string[];
  writeTools?: string[];
  workspace?: WorkspaceCounts;
}

/** The saved Path of Exile login: whether tokens are present, and the account name from the last login. */
export interface CharacterAuth {
  loggedIn: boolean;
  name: string | null;
}

export interface CharacterRow {
  name: string;
  realm?: string;
  league?: string | null;
  class?: string | null;
  level?: number | null;
}

export interface CharacterList {
  characters: CharacterRow[];
}

export const api = {
  status: () => invoke<EngineStatus>("status"),
  onStatus: (handler: (status: EngineStatus) => void) => listen<EngineStatus>("engine-status", (event) => handler(event.payload)),
  listBuilds: () => invoke<BuildList>("list_builds"),
  openBuild: (path: string) => invoke<Opened>("open_build", { path }),
  importCode: (code: string) => invoke<Opened>("import_code", { code }),
  reloadBuild: () => invoke<Edited>("reload_build"),
  /** Writes the open build with its edits to a file; answers with the path written. */
  saveBuild: (path: string) => invoke<string>("save_build", { path }),
  editTree: (op: EditOp, id?: number, attribute?: Attribute) => invoke<Edited>("edit_tree", { op, id: id ?? null, attribute: attribute ?? null }),
  setTreeSpec: (index: number) => invoke<Edited>("set_tree_spec", { index }),
  /** What allocating (or deallocating) a node would change; changes nothing. */
  previewNode: (id: number) => invoke<NodePreview>("preview_node", { id }),
  /** Null when a newer request overtook this one while it waited for the engines. While the engines for node power
   *  start, `onPart` gets the nodes slice by slice as they are worked out; the answer then holds all of them. */
  nodePower: (stat: string | null, maxDepth: number | null, ticket: number, onPart: (part: PowerPart) => void) => {
    const parts = new Channel<PowerPart>();
    parts.onmessage = onPart;
    return invoke<Power | null>("node_power", { stat, maxDepth, ticket, onPart: parts });
  },
  setMainSkill: (index: number) => invoke<Edited>("set_main_skill", { index }),
  /** Chooses the part of the main skill the numbers are for (`SkillGroup.parts`, counted from 1). Undo takes it back. */
  setSkillPart: (part: number) => invoke<Edited>("set_skill_part", { part }),
  /** `value`: true or false for a check, a number or "" (empty) for a number, the 1-based choice for a list. */
  setConfig: (name: string, value: boolean | number | "") => invoke<Edited>("set_config", { var: name, value }),
  gemCatalog: () => invoke<GemCatalog>("gem_catalog"),
  /**
   * Ranks the gems for one socket: `group` counts from 1 or is "new", `slot` counts from 1 and one past the
   * group's last gem is a new socket. Null when a newer ranking overtook this one while it waited for the engines.
   */
  gemPower: (group: number | "new", slot: number, options: GemRankOptions, ticket: number) =>
    invoke<GemPower | null>("gem_power", { group, slot, options, ticket }),
  /**
   * Puts a gem into a socket as PoB's gem box does; group "new" makes a new skill group for it. With the `level`
   * of the ranking it came from, it goes in at the level it was worked out at. Undo takes it back.
   */
  setGem: (group: number | "new", slot: number | null, gemId: string, level: GemLevel | null = null) =>
    invoke<Edited>("set_gem", { group, slot, gemId, level }),
  /**
   * PoB's tooltip for a gem that isn't in a socket, as its gem list shows it: the shape of `Gem.lines`. `level` is
   * the one a ranking was made at, with the socket's own level as a number where that was "current"; null is the
   * build's own setting. It rejects when the engine has no tooltip for the gem: show the gem without one then.
   */
  gemTooltip: (gemId: string, level: Exclude<GemLevel, "current"> | null = null) => invoke<{ lines: ([text: string, size: number] | false)[] }>("gem_tooltip", { gemId, level }),
  /** Changes a gem's level (1 to 99), quality (0 to 99) or whether it is enabled; null leaves that as it is. */
  editGem: (group: number, slot: number, change: { level?: number; quality?: number; enabled?: boolean }) =>
    invoke<Edited>("edit_gem", { group, slot, level: change.level ?? null, quality: change.quality ?? null, enabled: change.enabled ?? null }),
  /** Takes a gem out of its group; the gems after it move up. */
  removeGem: (group: number, slot: number) => invoke<Edited>("remove_gem", { group, slot }),
  // The list view's edits, made through PoB's own controls on its Skills and Items tabs; undo takes them back, except
  // the Gem Options, which PoB doesn't undo either. Its item slots use equipItem and itemTooltip below.
  editGroup: (group: number, change: GroupChange) => invoke<Edited>("list_edit", { cmd: "skills.group", args: { group, ...change } }),
  /** A new empty skill group at the end, as PoB's "New" button. */
  newGroup: () => invoke<Edited>("list_edit", { cmd: "skills.newGroup", args: {} }),
  /** Rejects for a group an item or the tree grants. */
  deleteGroup: (group: number) => invoke<Edited>("list_edit", { cmd: "skills.deleteGroup", args: { group } }),
  deleteAllGroups: () => invoke<Edited>("list_edit", { cmd: "skills.deleteAll", args: {} }),
  setGemOptions: (change: GemOptionsChange) => invoke<Edited>("list_edit", { cmd: "skills.options", args: change }),
  /** A flask's or charm's Activate box. */
  activateItem: (slot: string, on: boolean) => invoke<Edited>("list_edit", { cmd: "items.activate", args: { slot, on } }),
  /** The Items tab's weapon set switch, I or II. */
  setWeaponSet: (set: WeaponSet) => invoke<Edited>("list_edit", { cmd: "items.weaponSet", args: { set } }),
  /** PoB's tooltip for a gem under the pointer in a gem box's list: the gem as it would go into the socket, then
   *  "Selecting this gem will give you:" when anything changes. Changes nothing. */
  gemCompare: (group: number, slot: number, gemId: string) =>
    invoke<{ lines: ([text: string, size: number] | false)[] }>("list_ask", { cmd: "gems.compare", args: { group, slot, gemId } }),
  /** The build's items for a choice of the list's loadout filter (from 1; null: the first, "Any Loadout"). */
  itemList: (loadout: number | null = null) => invoke<BuildItems>("item_list", { loadout }),
  /** Every unique or rare template PoB has: the same for every build. */
  itemCatalog: (db: ItemDb) => invoke<{ items: StashItem[] }>("item_catalog", { db }),
  /** The names PoB's filters let through: the choice of each box, from 1, by the box's name, and the search text. */
  itemDb: (db: ItemDb, filters: Record<string, number | string>) => invoke<ItemDbList>("item_db", { db, filters }),
  /** The uniques sorted by a stat of the build, as the unique list's "Sort by" does; the engines share the work. Null
   *  when a newer sort overtook this one while it waited for the engines. */
  itemPower: (names: string[], stat: string, ticket: number) => invoke<ItemPower | null>("item_power", { names, stat, ticket }),
  /** PoB's tooltip for an item, with its comparison in every slot it fits, or with `slot` in that slot alone, as the
   *  slot's dropdown shows it ("Equipping this item in Ring 2 will give you:"). Changes nothing. Null when another
   *  tooltip was asked for while it waited. */
  itemTooltip: (item: ItemRef, slot: string | null = null) => invoke<ItemTip | null>("item_tooltip", { item, slot }),
  /** A copy of a unique, template or shared item into the build's items, not equipped. Undo takes it back. */
  addItem: (item: ItemRef) => invoke<Edited>("add_item", { item }),
  /** Equips an item into `slot`, or with none where PoB's Ctrl+click puts it (`second`: as with Shift held, the second
   *  ring slot). An item that isn't the build's goes in as a copy; `{ id: 0 }` empties the slot, as "None" in its
   *  dropdown. Undo takes it back. */
  equipItem: (item: ItemRef, slot: string | null, second = false) => invoke<Edited>("equip_item", { item, slot, second }),
  /** Deletes one of the build's items, the unused ones, or all, as PoB's list's buttons do. Undo brings them back. */
  deleteItems: (which: { id: number } | { unused: true } | { all: true }) =>
    invoke<Edited>("delete_items", { id: "id" in which ? which.id : null, unused: "unused" in which, all: "all" in which }),
  /** Sorts the build's items as the Sort button of PoB's list does. */
  sortItems: () => invoke<Edited>("sort_items"),
  /** The items shared between builds, in PoB's own Settings.xml, so that PoB's window has the same ones. */
  sharedItems: () => invoke<SharedItems>("shared_items"),
  shareItem: (item: ItemRef) => invoke<SharedItems>("share_item", { item }),
  /** Takes a shared item out; `raw` is its text, so that a list changed since it was read isn't cut in the wrong place. */
  unshareItem: (index: number, raw: string) => invoke<SharedItems>("unshare_item", { index, raw }),
  /** The item viewer: one request, see BenchRequest. With `tip` the request only asks for a tooltip, and answers null
   *  when a newer one overtook it. */
  itemBench: (request: BenchRequest, tip = false) => invoke<BenchAnswer | null>("item_bench", { request, tip }),
  /** Puts the viewer's item in the build ("Add to build"), or back in place of the build's item `id` ("Save"); with
   *  `slot`, equips it there too. */
  keepItem: (raw: string, id: number | null, slot: string | null) => invoke<Edited>("keep_item", { raw, id, slot }),
  /** Replaces the build's uptimes (empty for none); answers with them as the engine keeps them, labels included. Not an
   *  edit: PoB's own numbers stay as they are, and undo doesn't take them back. Saved with the build. */
  setUptimes: (uptimes: Uptime[]) => invoke<Uptime[]>("set_uptimes", { uptimes }),
  /** The build's numbers averaged over the states of its uptimes, worked out on the engines. Null when a newer request
   *  overtook this one while it waited for the engines. */
  uptimeNumbers: (ticket: number) => invoke<UptimeNumbers | null>("uptime_numbers", { ticket }),
  /** One file of the tree's artwork: a DDS texture, already decompressed, or a PNG. */
  treeArt: (version: string, file: string) => invoke<ArrayBuffer>("tree_art", { version, file }),
  /** The game's pictures of items and gems (see GameArt). The first call after a patch or a PoB update takes a second
   *  or two; it rejects with "the engines are still starting" until they are, unless it was answered before. */
  gameArt: () => invoke<GameArt>("game_art"),
  /** Closes the window of a pane that was popped out; `id` is the one in the address the window was opened with. */
  closePopout: (id: string) => invoke<void>("close_popout", { id }),
  /** A picture or font file PoB's own window draws with ("Assets/ring.png", "Fonts/Liberation Sans.tgf"). */
  pobFile: (name: string) => invoke<ArrayBuffer>("pob_file", { name }),
  /** One frame of PoB's own window (the top bar's "PoB UI"), after its input (see pob/screen.ts). */
  pobFrame: (request: PobFrameRequest) => invoke<ArrayBuffer>("pob_frame", { request }),
  // --- the Planner ---
  plannerChecks: () => invoke<PlannerChecks>("planner_checks"),
  plannerUpgrades: (request: Record<string, unknown>) => invoke<UpgradeRanking>("planner_upgrades", { request }),
  plannerTransition: (target: string) => invoke<TransitionPlan>("planner_transition", { target }),
  setupsList: () => invoke<SetupsList>("setups_list"),
  setupsSave: (name: string, from: string | null = null) => invoke<Edited & { setups: SetupsList }>("setups_save", { name, from }),
  setupsApply: (name: string) => invoke<Edited & { setups: SetupsList; errors: string[] }>("setups_apply", { name }),
  setupsDelete: (name: string) => invoke<Edited & { setups: SetupsList }>("setups_delete", { name }),
  tradeBuild: (request: Record<string, unknown>) => invoke<TradeSearch>("trade_build", { request }),
  tradeSimulate: (request: Record<string, unknown>) => invoke<TradeSimulation>("trade_simulate", { request }),
  craftHelp: (request: Record<string, unknown>) => invoke<CraftHelp>("craft_help", { request }),
  combatGet: () => invoke<CombatInfo>("combat_get"),
  combatSet: (profile: { preset: string; overrides: Record<string, boolean | number | string> }) => invoke<Edited>("combat_set", { profile }),
  compareBuilds: (references: string[], stat: string | null = null) => invoke<CompareResult>("compare_builds", { references, stat }),
  characterFetch: (name: string, realm: string | null = null) => invoke<unknown>("character_fetch", { name, realm }),
  characterApply: (character: unknown, preserve: boolean | null = null, realm: string | null = null, league: string | null = null) =>
    invoke<Edited & { character: Record<string, unknown> }>("character_apply", { character, preserve, realm, league }),
  characterInfo: () => invoke<Record<string, unknown>>("character_info"),
  characterLogin: () => invoke<CharacterAuth & { expiresIn: number; tokenExpiry: number }>("character_login"),
  characterAuthStatus: () => invoke<CharacterAuth>("character_auth_status"),
  characterLogout: () => invoke<CharacterAuth>("character_logout"),
  characterList: (realm: string | null = null) => invoke<CharacterList>("character_list", { realm }),
  assistantInfo: () => invoke<AssistantInfo>("assistant_info"),
};

export interface PobFrameRequest {
  width: number;
  height: number;
  x: number;
  y: number;
  keys: string[];
  events: { type: "down" | "up" | "char"; key: string; double?: boolean; x?: number; y?: number }[];
  time: number;
  paste: string | null;
}

/** Rust sends errors as plain text. */
export function errorText(error: unknown): string {
  if (typeof error === "string") return error;
  if (error instanceof Error) return error.message;
  return String(error);
}
