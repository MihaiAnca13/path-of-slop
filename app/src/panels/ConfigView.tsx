import { useEffect, useMemo, useState } from "react";
import type { ConfigOption, ConfigSection, Uptime } from "../api";
import { PobText, plainText } from "../text/PobText";
import { UptimeEditor, uptimeBadge, uptimeText } from "./UptimeEditor";

type Value = boolean | number | "";

interface Props {
  sections: ConfigSection[];
  /** Resolves to false when PoB refused the value. */
  onSet(name: string, value: Value): Promise<boolean>;
  /** How much of the time options hold (Uptime); empty for none. */
  uptimes: Uptime[];
  /** Sets the uptime of one option, null clearing it. Resolves to false when the engine refused it. */
  onUptime(name: string, uptime: Uptime | null): Promise<boolean>;
}

/** PoB ends the labels of its fields with a colon, for its own layout. */
const labelOf = (option: ConfigOption) => option.label.replace(/:\s*$/, "");
/** A choice on one line: PoB's lists have colour codes and line breaks in them. */
const choiceText = (choice: string) => plainText(choice).replace(/\s*\n\s*/g, ", ");

function NumberField({ option, onSet }: { option: ConfigOption; onSet: Props["onSet"] }) {
  const current = typeof option.value === "number" ? String(option.value) : "";
  const [text, setText] = useState(current);
  // What the engines hold replaces what was typed
  useEffect(() => setText(current), [current]);

  const commit = async () => {
    const typed = text.trim();
    if (typed === current) return setText(current);
    const number = Number(typed);
    if (typed !== "" && !Number.isFinite(number)) return setText(current);
    if (!(await onSet(option.var, typed === "" ? "" : number))) setText(current);
  };

  return (
    <input
      className="opt-number"
      inputMode="decimal"
      aria-label={plainText(labelOf(option))}
      value={text}
      placeholder={option.placeholder !== undefined ? String(option.placeholder) : ""}
      onChange={(event) => setText(event.target.value)}
      onBlur={commit}
      onKeyDown={(event) => {
        if (event.key === "Enter") event.currentTarget.blur();
      }}
    />
  );
}

function Option({ option, onSet, uptime, onUptime }: { option: ConfigOption; onSet: Props["onSet"]; uptime: Uptime | undefined; onUptime: Props["onUptime"] }) {
  const [editing, setEditing] = useState(false);
  // An option that is ticked or a number can hold for part of the time; a choice from a list can't (yet)
  const timed = option.kind === "check" || option.kind === "number";
  return (
    <div className={editing ? "opt-block editing" : "opt-block"}>
      <label className={option.changed ? "opt changed" : "opt"} title={option.tip ? plainText(option.tip) : undefined}>
        <span className="opt-label"><PobText text={labelOf(option)} /></span>
        {option.kind === "check" && <input type="checkbox" checked={option.value === true} onChange={(event) => onSet(option.var, event.target.checked)} />}
        {option.kind === "number" && <NumberField option={option} onSet={onSet} />}
        {option.kind === "list" && (
          <select value={option.selected ?? 1} onChange={(event) => onSet(option.var, Number(event.target.value))}>
            {option.choices?.map((choice, index) => <option key={index} value={index + 1}>{choiceText(choice)}</option>)}
          </select>
        )}
        {/* After the option's own control, which the label must stay the label of; uptime.css puts it before */}
        {timed && (
          <button
            type="button"
            className={uptime ? "uptime-badge has-uptime" : "uptime-badge"}
            title={uptime ? `Uptime: ${uptimeText(uptime)}. The per-second numbers are averaged over it.` : option.kind === "check" ? "Set how much of the time this holds" : "Spread this over several values, each for part of the time"}
            aria-expanded={editing}
            onClick={(event) => {
              // Not the label's own click, which would tick the box
              event.preventDefault();
              setEditing(!editing);
            }}
          >
            {uptimeBadge(uptime)}
          </button>
        )}
      </label>
      {editing && timed && <UptimeEditor option={option} uptime={uptime} onSet={(next) => onUptime(option.var, next)} onClose={() => setEditing(false)} />}
    </div>
  );
}

/** PoB's Configuration tab: the options that apply to this build, section by section. */
export function ConfigView({ sections, onSet, uptimes, onUptime }: Props) {
  const [filter, setFilter] = useState("");
  const [changedOnly, setChangedOnly] = useState(false);

  const uptimeOf = useMemo(() => new Map(uptimes.map((uptime) => [uptime.var, uptime])), [uptimes]);
  /** Options with an uptime count as changed: they change the numbers the window shows. */
  const timedVars = useMemo(() => new Set(uptimes.map((uptime) => uptime.var)), [uptimes]);
  const changed = useMemo(() => sections.reduce((count, section) => count + section.options.filter((option) => option.changed || timedVars.has(option.var)).length, 0), [sections, timedVars]);
  const shown = useMemo(() => {
    const words = filter.toLowerCase().split(/\s+/).filter(Boolean);
    return sections
      .map((section) => ({
        name: section.name,
        options: section.options.filter((option) => {
          if (changedOnly && !option.changed && !timedVars.has(option.var)) return false;
          const text = plainText(option.label).toLowerCase();
          return words.every((word) => text.includes(word));
        }),
      }))
      .filter((section) => section.options.length > 0);
  }, [sections, filter, changedOnly, timedVars]);

  return (
    <div className="config">
      <div className="config-bar">
        <input className="config-filter" type="search" placeholder="Filter options" value={filter} onChange={(event) => setFilter(event.target.value)} />
        <button className={changedOnly ? "btn on" : "btn"} aria-pressed={changedOnly} disabled={changed === 0 && !changedOnly} onClick={() => setChangedOnly(!changedOnly)}>
          Changed · {changed}
        </button>
        <span className={uptimes.length > 0 ? "config-uptimes has-uptime" : "config-uptimes"}>
          {uptimes.length > 0 ? `Uptimes on ${uptimes.length} option${uptimes.length === 1 ? "" : "s"}: the Stats and Calcs panes average over them` : "Point at an option and click its % to set how much of the time it holds"}
        </span>
      </div>
      {shown.length === 0 ? (
        <p className="empty-view">No option matches.</p>
      ) : (
        <div className="config-sections">
          {shown.map((section) => (
            <section key={section.name} className="config-section">
              <h2>{section.name}</h2>
              {section.options.map((option) => <Option key={option.var} option={option} onSet={onSet} uptime={uptimeOf.get(option.var)} onUptime={onUptime} />)}
            </section>
          ))}
        </div>
      )}
    </div>
  );
}
