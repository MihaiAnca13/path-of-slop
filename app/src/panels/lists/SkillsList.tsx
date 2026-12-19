// The Skills pane as a list: PoB's own Skills tab, in its words and its order, plain text without the game's pictures.
// On the left the socket groups (New, Delete All, Delete) and PoB's Gem Options box; on the right the selected group's
// Label, Set 1 and Set 2, Enabled and "Include in Full DPS", then its gems, one row each: × to take it out, its name
// box, Level and Quality with − and +, Enabled. Every change goes through PoB's own controls in the engines
// (src/Ext/Engine/Groups.lua), so the rules, the undo steps and what PoB saves are PoB's.

import { useCallback, useEffect, useState, type MouseEvent, type ReactNode } from "react";
import { api, type Edited, type Gem, type GemOptions, type GemOptionsChange, type GroupChange, type SkillGroup, type Summary } from "../../api";
import { PobText } from "../../text/PobText";
import { listenForDifferences } from "./differences";
import { GemBox } from "./GemBox";
import { GemTip } from "./ListTip";
import { NumberBox } from "./NumberBox";

export interface SkillsListProps {
  skills: SkillGroup[];
  options: GemOptions;
  summary: Summary;
  busy: boolean;
  revision: number;
  buildKey: number;
  onMainSkill(index: number): void;
  onChange(action: () => Promise<Edited>): Promise<boolean>;
}

/** A group's line in PoB's list (SkillListControl:GetRowValue), with its colour codes. */
function rowLabel(group: SkillGroup): string {
  let label = group.label || "?";
  const disabled = !group.enabled;
  if (disabled) label = `${group.main ? "" : "^x7F7F7F"}${label} (Disabled)`;
  if (group.main) label += `^x60C060${disabled ? " (Forced Active)" : " (Active)"}`;
  if (group.inFullDPS) label += "^x5CF0BB (FullDPS)";
  return label;
}

/** The skill an item or the tree grants is the group's first gem, and PoB doesn't let it change. */
const generated = (group: SkillGroup, slot: number) => slot === 1 && group.source !== undefined;

export function SkillsList({ skills, options, summary, busy, revision, buildKey, onMainSkill, onChange }: SkillsListProps): ReactNode {
  /** The group shown on the right: PoB's selected group. It starts at the main skill's. */
  const [selected, setSelected] = useState<number | null>(() => skills.find((group) => group.main)?.index ?? skills[0]?.index ?? null);
  /** A Delete or Delete All waiting for PoB's question to be answered. */
  const [confirm, setConfirm] = useState<"one" | "all" | null>(null);
  const [tip, setTip] = useState<{ gem: Gem; anchor: Element } | null>(null);
  const [root, setRoot] = useState<HTMLDivElement | null>(null);

  // Another build starts at its main skill
  useEffect(() => {
    setSelected(skills.find((group) => group.main)?.index ?? skills[0]?.index ?? null);
    setConfirm(null);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [buildKey]);

  // Ctrl+D in this pane's window hides and shows the differences in the tooltips
  useEffect(() => {
    const win = root?.ownerDocument.defaultView;
    return win ? listenForDifferences(win) : undefined;
  }, [root]);

  // A tooltip goes when what it was for changes or goes
  useEffect(() => setTip(null), [revision, selected]);

  const group = skills.find((each) => each.index === selected) ?? null;

  const edit = useCallback((action: () => Promise<Edited>) => void onChange(action), [onChange]);
  const editGroup = (change: GroupChange) => group && edit(() => api.editGroup(group.index, change));
  const setOptions = (change: GemOptionsChange) => edit(() => api.setGemOptions(change));

  const newGroup = async () => {
    const count = skills.length;
    if (await onChange(() => api.newGroup())) setSelected(count + 1);
  };
  const deleteGroup = async () => {
    setConfirm(null);
    if (group && (await onChange(() => api.deleteGroup(group.index)))) setSelected(null);
  };
  const deleteAll = async () => {
    setConfirm(null);
    if (await onChange(() => api.deleteAllGroups())) setSelected(null);
  };

  // PoB's list: a click selects, a right-click makes it the main skill, Ctrl with either switches the group or its
  // Full DPS box
  const onRow = (event: MouseEvent, each: SkillGroup) => {
    event.preventDefault();
    if (busy) return;
    const right = event.type === "contextmenu";
    if (event.ctrlKey) edit(() => api.editGroup(each.index, right ? { fullDPS: !each.inFullDPS } : { enabled: !each.enabled }));
    else if (right) onMainSkill(each.index);
    else setSelected(each.index);
  };

  const asking = confirm === "all" ? "Are you sure you want to delete all socket groups in this build?" : confirm === "one" && group ? `Are you sure you want to delete '${group.label}'?` : null;

  return (
    <div className="lt lt-skills" ref={setRoot}>
      <div className="lt-side">
        <div className="lt-bar">
          <span className="lt-label">Socket Groups:</span>
          <span className="lt-buttons">
            <button className="lt-btn" disabled={busy} onClick={newGroup}>New</button>
            <button className="lt-btn" disabled={busy || skills.length === 0} onClick={() => setConfirm("all")}>Delete All</button>
            <button
              className="lt-btn"
              disabled={busy || !group || group.source !== undefined}
              title={group?.source !== undefined ? "An item or the passive tree grants this group: PoB doesn't let it be deleted." : undefined}
              // An empty group goes without asking, as in PoB
              onClick={() => (group && group.gems.length === 0 ? deleteGroup() : setConfirm("one"))}
            >
              Delete
            </button>
          </span>
        </div>
        {asking && (
          <div className="lt-confirm" role="alertdialog">
            <p>{asking}</p>
            <span className="lt-buttons">
              <button className="lt-btn" disabled={busy} onClick={confirm === "all" ? deleteAll : deleteGroup}>Delete</button>
              <button className="lt-btn" onClick={() => setConfirm(null)}>Cancel</button>
            </span>
          </div>
        )}
        <div className="lt-box lt-groups" role="listbox" aria-label="Socket groups">
          {skills.map((each) => (
            <div
              key={each.index}
              role="option"
              aria-selected={each.index === selected}
              className={each.index === selected ? "lt-row on" : "lt-row"}
              title="Right-click: main skill. Ctrl+click: enable or disable. Ctrl+right-click: Full DPS."
              onClick={(event) => onRow(event, each)}
              onContextMenu={(event) => onRow(event, each)}
            >
              <PobText text={rowLabel(each)} />
            </div>
          ))}
        </div>
        <GemOptionsBox options={options} busy={busy} onSet={setOptions} />
      </div>

      <div className="lt-main">
        {group ? (
          <>
            <label className="lt-field">
              <span className="lt-label">Label:</span>
              <LabelBox key={`${group.index}:${group.ownLabel}`} value={group.ownLabel} disabled={busy} onSet={(label) => editGroup({ label })} />
            </label>
            <div className="lt-checks">
              {([1, 2] as const).map((set) => (
                <label key={set} className={group.setsFixed ? "lt-check off" : "lt-check"} title={group.setsFixed}>
                  <span className="lt-label">Set {set}:</span>
                  <input
                    type="checkbox"
                    checked={group.weaponSets.includes(set)}
                    disabled={busy || group.setsFixed !== undefined}
                    onChange={(event) => editGroup(set === 1 ? { set1: event.target.checked } : { set2: event.target.checked })}
                  />
                </label>
              ))}
              <label className="lt-check">
                <span className="lt-label">Enabled:</span>
                <input type="checkbox" checked={group.enabled} disabled={busy} onChange={(event) => editGroup({ enabled: event.target.checked })} />
              </label>
              <label className="lt-check">
                <span className="lt-label">Include in Full DPS:</span>
                <input type="checkbox" checked={group.inFullDPS} disabled={busy} onChange={(event) => editGroup({ fullDPS: event.target.checked })} />
              </label>
            </div>
            <div className="lt-gems" role="table" aria-label="Gems">
              <div className="lt-gem lt-gem-head" role="row">
                <span />
                <span className="lt-label">Gem name:</span>
                <span className="lt-label">Level:</span>
                <span className="lt-label">Quality:</span>
                <span className="lt-label">Enabled:</span>
              </div>
              {[...group.gems, undefined].map((gem) => {
                const slot = gem ? gem.slot : group.gems.length + 1;
                const fixed = generated(group, slot);
                return (
                  <div key={gem ? `${slot}:${gem.id ?? gem.name}` : "new"} className="lt-gem" role="row">
                    <button
                      className="lt-btn lt-x"
                      disabled={busy || !gem || fixed}
                      title={gem && !fixed ? "Remove this gem." : undefined}
                      aria-label={gem ? `Remove ${gem.name}` : undefined}
                      style={gem ? undefined : { visibility: "hidden" }}
                      onClick={() => gem && edit(() => api.removeGem(group.index, gem.slot))}
                    >
                      ×
                    </button>
                    <GemBox
                      group={group}
                      slot={slot}
                      gem={gem}
                      options={options}
                      characterLevel={summary.level}
                      revision={revision}
                      buildKey={buildKey}
                      disabled={busy || fixed}
                      onPick={(gemId) => edit(() => api.setGem(group.index, slot, gemId))}
                      onHover={(anchor) => setTip(gem && anchor && gem.lines ? { gem, anchor } : null)}
                    />
                    <NumberBox name="level" value={gem?.level} min={1} max={99} disabled={busy || !gem || fixed} onSet={(level) => gem && edit(() => api.editGem(group.index, gem.slot, { level }))} />
                    <NumberBox name="quality" value={gem?.quality} min={0} max={99} disabled={busy || !gem || fixed} onSet={(quality) => gem && edit(() => api.editGem(group.index, gem.slot, { quality }))} />
                    <span className="lt-cell">
                      <input
                        type="checkbox"
                        aria-label="Enabled"
                        checked={gem?.enabled ?? false}
                        disabled={busy || !gem || fixed}
                        style={gem ? undefined : { visibility: "hidden" }}
                        onChange={() => {
                          if (!gem) return;
                          const enabled = !gem.enabled;
                          edit(() => api.editGem(group.index, gem.slot, { enabled }));
                        }}
                      />
                    </span>
                  </div>
                );
              })}
            </div>
          </>
        ) : (
          <p className="lt-hint">{skills.length > 0 ? "Pick a socket group on the left." : "This build has no socket groups. New makes one."}</p>
        )}
      </div>
      {tip && <GemTip anchor={tip.anchor} beside={tip.anchor.closest(".lt-gems")} name={tip.gem.name} lines={tip.gem.lines ?? []} />}
    </div>
  );
}

/** The group's Label box: PoB's 50 characters, sent when Enter is pressed or the box is left. */
function LabelBox({ value, disabled, onSet }: { value: string; disabled: boolean; onSet(label: string): void }): ReactNode {
  const [text, setText] = useState(value);
  const commit = () => text !== value && onSet(text);
  return (
    <input
      className="lt-input lt-wide"
      value={text}
      maxLength={50}
      disabled={disabled}
      spellCheck={false}
      onChange={(event) => setText(event.target.value)}
      onBlur={commit}
      onKeyDown={(event) => {
        if (event.key === "Enter") commit();
        else if (event.key === "Escape") setText(value);
      }}
    />
  );
}

/** PoB's Gem Options box: settings of the build that the gem name boxes follow. */
function GemOptionsBox({ options, busy, onSet }: { options: GemOptions; busy: boolean; onSet(change: GemOptionsChange): void }): ReactNode {
  return (
    <fieldset className="lt-box lt-options">
      <legend>Gem Options</legend>
      <div className="lt-field">
        <span className="lt-label">Sort gems by DPS:</span>
        <input type="checkbox" aria-label="Sort gems by DPS" checked={options.sortByDPS} disabled={busy} onChange={(event) => onSet({ sortByDPS: event.target.checked })} />
        <select className="lt-select" aria-label="The stat to sort by" value={options.sortStat} disabled={busy} onChange={(event) => onSet({ sortStat: event.target.value })}>
          {options.stats.map((choice) => (
            <option key={choice.value} value={choice.value}>{choice.label}</option>
          ))}
        </select>
      </div>
      <label className="lt-field">
        <span className="lt-label">Default gem level:</span>
        <select className="lt-select" value={options.defaultLevel} disabled={busy} onChange={(event) => onSet({ defaultLevel: event.target.value })}>
          {options.levels.map((choice) => (
            <option key={choice.value} value={choice.value}>{choice.label}</option>
          ))}
        </select>
      </label>
      <div className="lt-field">
        <span className="lt-label">Default gem quality:</span>
        <NumberBox name="default gem quality" value={options.defaultQuality} min={0} max={99} disabled={busy} onSet={(defaultQuality) => onSet({ defaultQuality })} />
      </div>
      <label className="lt-field">
        <span className="lt-label">Show support gems:</span>
        <select className="lt-select" value={options.showSupports} disabled={busy} onChange={(event) => onSet({ showSupports: event.target.value })}>
          {options.supports.map((choice) => (
            <option key={choice.value} value={choice.value}>{choice.label}</option>
          ))}
        </select>
      </label>
      <label className="lt-field">
        <span className="lt-label">Show legacy gems:</span>
        <input type="checkbox" checked={options.showLegacy} disabled={busy} onChange={(event) => onSet({ showLegacy: event.target.checked })} />
      </label>
    </fieldset>
  );
}
