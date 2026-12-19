// The game's interface pictures and fonts that the look (src/look/*.css) is drawn with, and the <style> that gives
// them their addresses in each window. Nothing of the game is in the repository: every address points into the
// player's own install (see GameArt in api.ts), and without an install every picture is `none`.
//
// UI_PICTURES is the one list: CSS variable (without its `--ui-` prefix) -> the picture's logical game name, with
// the file's size and, where the game pads it, the size of the picture inside (look.css draws with those). A pane
// uses a picture in CSS as `var(--ui-plaque)`. To add one: add a line here, then use the variable in a look file.

/** Interface pictures under Art/2DArt/UIImages/InGame/ and Art/2DArt/UIImages/Common/. */
const IN = "Art/2DArt/UIImages/InGame/";
const CO = "Art/2DArt/UIImages/Common/";

export const UI_PICTURES = {
  // --- inventory ---
  "slot-frame": IN + "InventoryPanel/InventoryPanelRingSlot", // 100x100, picture 90x90
  "slot-weapon": IN + "SkillPanel/ItemSlotWeapon", // 120x212, picture 112x204
  "slot-helmet": IN + "SkillPanel/ItemSlotHelmet", // 120x120, picture 112x112
  "slot-body": IN + "SkillPanel/ItemSlotBody",
  "slot-gloves": IN + "SkillPanel/ItemSlotGloves",
  "slot-boots": IN + "SkillPanel/ItemSlotBoots",
  "slot-ring": IN + "SkillPanel/ItemSlotRing",
  "slot-amulet": IN + "SkillPanel/ItemSlotAmulet",
  "slot-belt": IN + "SkillPanel/ItemSlotBelt", // 120x72, picture 112x64
  cell: IN + "InventoryPanel/InventorySquare", // 104x104, picture 94x94
  "flask-life": IN + "InventoryPanel/InventoryPanelPotionLifeLeft", // 128x176
  "flask-mana": IN + "InventoryPanel/InventoryPanelPotionManaRight", // 128x176
  charms: IN + "InventoryPanel/InventoryPanelCharmSlots3x1", // 256x96, picture 246x88
  "charm-lock": IN + "InventoryPanel/InventoryPanelCharmBlocker", // 88x88, picture 80x78
  "rune-empty": IN + "SoulCoresSocketEmpty", // 72x72
  "rune-fire": IN + "RuneSocketFilledFire", // 72x72
  "sel-tl": CO + "SelectionBorderTopLeft", // 56x56, picture 48x45
  "sel-tr": CO + "SelectionBorderTopRight",
  "sel-bl": CO + "SelectionBorderBottomLeft",
  "sel-br": CO + "SelectionBorderBottomRight",
  warn: CO + "4K/IconExclamationRed", // 56x56, the "!" is (6,0)-(39,47)
  plaque: IN + "GemcuttingNew/BookmarkEmpty", // 76x52, picture 68x44
  sep: IN + "Separator", // 552x44

  // --- stash ---
  "stash-bg": IN + "StashTabWindow/StashTabBG", // 980x1152, picture 970x1142, a frame of about 10 around paper
  "stash-tab-l": IN + "StashTabWindow/StashTabLabelLeft", // 48x48, picture 37x37
  "stash-tab-m": IN + "StashTabWindow/StashTabLabelCenter", // 64x48, picture 54x37
  "stash-tab-r": IN + "StashTabWindow/StashTabLabelRight", // 48x48, picture 36x37
  "stash-strip": IN + "StashTabWindow/StashTabLabelTexture", // 924x48, picture 916x38

  // --- item name plates: left and right ends, middle tiles (two lines 88/96x96, one line 64/72x64) ---
  "plate-normal-l": IN + "ItemsHeaderWhiteLeft",
  "plate-normal-m": IN + "ItemsHeaderWhiteMiddle",
  "plate-normal-r": IN + "ItemsHeaderWhiteRight",
  "plate-magic-l": IN + "ItemsHeaderMagicLeft",
  "plate-magic-m": IN + "ItemsHeaderMagicMiddle",
  "plate-magic-r": IN + "ItemsHeaderMagicRight",
  "plate-rare-l": IN + "ItemsHeaderRareLeft",
  "plate-rare-m": IN + "ItemsHeaderRareMiddle",
  "plate-rare-r": IN + "ItemsHeaderRareRight",
  "plate-unique-l": IN + "ItemsHeaderUniqueLeft",
  "plate-unique-m": IN + "ItemsHeaderUniqueMiddle",
  "plate-unique-r": IN + "ItemsHeaderUniqueRight",
  "plate-gem-l": IN + "ItemsHeaderGemLeft",
  "plate-gem-m": IN + "ItemsHeaderGemMiddle",
  "plate-gem-r": IN + "ItemsHeaderGemRight",

  // --- Skills panel ---
  row: IN + "SkillPanel/SkillPanelCollapseDefault", // 848x88, picture 840x80
  "row-main": IN + "SkillPanel/SkillPanelCollapseGemFill", // the gold trim
  "row-granted": IN + "SkillPanel/SkillPanelCollapseGranted",
  stone: IN + "SkillPanel/SkillGemPanelBgFill", // 1000x168, tiles
  "icon-frame": IN + "SkillPanel/SkillPanelSkillIconFrame", // 80x80, picture 70x70
  "icon-frame-main": IN + "SkillSelectorSelectedFrame", // 120x120
  "active-ring": IN + "SkillPanel/SkillPanelSocketActiveCollapseWhite", // 76x76, picture 68x68
  "active-ring-main": IN + "SkillPanel/SkillPanelSocketActiveCollapseGold",
  "stone-int": IN + "SkillPanel/SkillPanelGemActiveCollapseBlue", // 76x76
  "stone-str": IN + "SkillPanel/SkillPanelGemActiveCollapseRed",
  "stone-dex": IN + "SkillPanel/SkillPanelGemActiveCollapseGreen",
  "stone-white": IN + "SkillPanel/SkillPanelGemActiveCollapseWhite",
  "item-skill": IN + "SkillPanel/SkillPanelItemIcon", // 88x88, a skill that comes from an item
  "sup-int": IN + "SkillPanel/SkillPanelSocketSupportBlue", // 80x80, picture 72x72
  "sup-int-top": IN + "SkillPanel/SkillPanelSocketSupportBlueTop", // the ring's piece drawn over the icon
  "sup-str": IN + "SkillPanel/SkillPanelSocketSupportRed",
  "sup-str-top": IN + "SkillPanel/SkillPanelSocketSupportRedTop",
  "sup-dex": IN + "SkillPanel/SkillPanelSocketSupportGreen",
  "sup-dex-top": IN + "SkillPanel/SkillPanelSocketSupportGreenTop",
  "sup-white": IN + "SkillPanel/SkillPanelSocketSupportWhite",
  "sup-white-top": IN + "SkillPanel/SkillPanelSocketSupportWhiteTop",
  "sup-empty": IN + "SkillPanel/SupportSocketEmptyPng", // 92x92
  button: IN + "GemcuttingNew/CategoryButtonRegular", // 288x48, picture 280x40
  "button-hover": IN + "GemcuttingNew/CategoryButtonHover",
  "button-on": IN + "GemcuttingNew/CategoryButtonPressed",

  // --- Gemcutting window (the gem picker) ---
  "gc-tabs-bg": IN + "GemcuttingNew/GemcuttingBgTabs", // 368x1048
  "gc-tab": IN + "GemcuttingNew/GemcuttingTab", // 300x80, picture 290x70
  "gc-tab-equipped": IN + "GemcuttingNew/GemcuttingTabEquipped",
  "gc-tab-all": IN + "GemcuttingNew/GemcuttingTabAll",
  "gc-tab-glow": IN + "GemcuttingNew/GemcuttingTabGlowSearch", // over a tab with search matches
  "gc-tab-on": IN + "GemcuttingNew/GemcuttingTabExpanded", // 308x132, picture 300x124: the selected tab (300x69) over a row of sockets
  "gc-tab-all-on": IN + "GemcuttingNew/GemcuttingTabAllExpanded", // the same for All Gems
  "gc-tab-on-glow": IN + "Gemcutting/GemcuttingTabGlow", // 248x60, the old window's gold frame round a tab: 224x50 at 16,0
  "gc-tabs-divider": IN + "GemcuttingNew/GemcuttingBgTabsDivider", // 328x128
  "gc-main": IN + "GemcuttingNew/GemcuttingBgMain", // 1368x1468, the window's frame; the plate under the paper is 420x68 at 470,1348
  "gc-paper": IN + "GemcuttingNew/GemcuttingPaperDefault", // 1028x1208
  "gc-catbar": IN + "GemcuttingNew/CategoryBg", // 1028x60, picture 1020x52
  "gc-divider": IN + "GemcuttingNew/GemcuttingTierDivider", // 1008x48, tiles
  "gc-frame": IN + "GemcuttingNew/GemBgFrame", // 244x164, picture 236x156
  "gc-band": IN + "GemcuttingNew/GemBgColour", // 244x164, the dark band under the name
  "gc-square": IN + "GemcuttingNew/GemBgSquare", // 128x128, frame 74x74 at 23,23
  "gc-square-glow": IN + "GemcuttingNew/GemBgSquareGlow",
  "gc-square-search": IN + "GemcuttingNew/GemBgSquareGlowSearch",
  "gc-selected": IN + "GemcuttingNew/GemBgSelected", // 288x208, picture 278x180 at 0,20
  search: CO + "SearchLine", // 704x64
  "title-l": CO + "WindowTitleBarLeft", // 144x72
  "title-m": CO + "WindowTitleBarMiddle",
  "title-r": CO + "WindowTitleBarRight",
  cross: IN + "Cross", // 72x72, the red cross for closing a window
  "claw-lt": IN + "Gemcutting/GemcuttingClawLTop", // 120x104
  "claw-rt": IN + "Gemcutting/GemcuttingClawRTop",
  "claw-lb": IN + "Gemcutting/GemcuttingClawLBot", // 120x92
  "claw-rb": IN + "Gemcutting/GemcuttingClawRBot",
} as const;

export type UiPicture = keyof typeof UI_PICTURES;

/** The game's fonts: family, style, weight, file. `--title` and `--serif` (styles.css, look/shared.css) name them. */
const FONTS: [family: string, style: string, weight: number, path: string][] = [
  ["Fontin", "normal", 400, "Art/2DArt/Fonts/fontin-regular.ttf"],
  ["Fontin", "italic", 400, "Art/2DArt/Fonts/fontin-italic.ttf"],
  ["Fontin", "normal", 700, "Art/2DArt/Fonts/fontin-bold.ttf"],
  ["Fontin SmallCaps", "normal", 400, "Art/2DArt/Fonts/fontin-smallcaps.ttf"],
];

/** The id of the <style> in each window's <head>. */
export const STYLE_ID = "pob-game-art";
/** In the style's :root rule, so that a copy of it is recognised (the dock copies the main window's styles into a
 *  pop-out, rule by rule, when it opens). */
export const STYLE_MARKER = "--pob-game-art";

/** A picture's address as a CSS value: `url("…")`, or `none` without one. For an inline `--icon`. */
export function cssUrl(address: string | null | undefined): string {
  return address ? `url("${address}")` : "none";
}

/**
 * The text of the <style>: the fonts and every --ui-* picture, from `address` (an art path -> its address), or every
 * picture `none` and no fonts when `address` is null (no install, or still asking).
 */
export function artStyleText(address: ((path: string) => string | null) | null, uiPath: (name: string) => string): string {
  const fonts = address
    ? FONTS.map(([family, style, weight, path]) => {
        const at = address(path);
        return at ? `@font-face { font-family: "${family}"; font-style: ${style}; font-weight: ${weight}; font-display: swap; src: url("${at}") format("truetype"); }\n` : "";
      }).join("")
    : "";
  const vars = Object.entries(UI_PICTURES).map(([name, logical]) => `  --ui-${name}: ${cssUrl(address?.(uiPath(logical)))};`);
  return `${fonts}:root {\n  ${STYLE_MARKER}: ${address ? "1" : "0"};\n${vars.join("\n")}\n}\n`;
}
