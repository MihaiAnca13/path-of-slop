import { useEffect, useState } from "react";
import type { ConfigOption, Uptime } from "../api";
import { plainText } from "../text/PobText";
import "./uptime.css";

/** PoB ends the labels of its fields with a colon, for its own layout. */
const labelText = (label: string) => plainText(label).replace(/:\s*$/, "");

/** A percent as typed: whole numbers as they are, others to two decimals at most. */
const percentText = (percent: number) => String(Math.round(percent * 100) / 100);

/** An uptime in a few words: "40%", or "0 for 30%, 5 for 70%". */
export function uptimeText(uptime: Uptime): string {
  if (uptime.spread) return uptime.spread.map((part) => `${part.value} for ${percentText(part.percent)}%`).join(", ");
  return `${percentText(uptime.percent ?? 0)}% of the time`;
}

/** An uptime with the option it is for: "Do you have Onslaught? 40% of the time". */
export function uptimeLine(uptime: Uptime): string {
  return `${labelText(uptime.label ?? uptime.var)} ${uptimeText(uptime)}`;
}

/** What the button beside an option says about its uptime. */
export function uptimeBadge(uptime: Uptime | undefined): string {
  if (!uptime) return "%";
  if (uptime.spread) return uptime.spread.length === 1 ? `${uptime.spread[0].value} only` : `${uptime.spread.length} values`;
  return `${percentText(uptime.percent ?? 0)}%`;
}

interface Props {
  option: ConfigOption;
  uptime: Uptime | undefined;
  /** null clears the uptime. Resolves to false when the engine refused it. */
  onSet(uptime: Uptime | null): Promise<boolean>;
  onClose(): void;
}

/** A percent from 0 to 100 typed into a box, or NaN. */
function parsePercent(text: string): number {
  const number = Number(text.trim());
  return text.trim() !== "" && Number.isFinite(number) && number >= 0 && number <= 100 ? number : NaN;
}

function CheckEditor({ uptime, onSet, onClose }: Omit<Props, "option">) {
  const current = uptime?.percent !== undefined ? percentText(uptime.percent) : "";
  const [text, setText] = useState(current);
  useEffect(() => setText(current), [current]);
  const percent = parsePercent(text);

  const commit = async (value: string) => {
    const number = parsePercent(value);
    if (value === current || Number.isNaN(number)) return setText(current);
    if (!(await onSet({ var: "", percent: number }))) setText(current);
  };

  return (
    <div className="uptime-edit">
      <div className="uptime-line">
        <span>Ticked</span>
        <input
          className="opt-number"
          inputMode="decimal"
          aria-label="Percent of the time"
          value={text}
          placeholder="0–100"
          onChange={(event) => setText(event.target.value)}
          onBlur={(event) => commit(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === "Enter") event.currentTarget.blur();
            if (event.key === "Escape") onClose();
          }}
        />
        <span>% of the time</span>
      </div>
      <input
        className="uptime-range"
        type="range"
        min={0}
        max={100}
        step={5}
        aria-label="Percent of the time"
        value={Number.isNaN(percent) ? 0 : percent}
        onChange={(event) => setText(event.target.value)}
        // Worked out once the slider is let go, not at every step on the way
        onPointerUp={(event) => commit(event.currentTarget.value)}
        onKeyUp={(event) => commit(event.currentTarget.value)}
      />
      <div className="uptime-actions">
        {uptime && <button type="button" className="btn small" onClick={() => onSet(null)}>Clear</button>}
        <button type="button" className="btn small" onClick={onClose}>Done</button>
      </div>
    </div>
  );
}

interface Part {
  value: string;
  percent: string;
}

function SpreadEditor({ option, uptime, onSet, onClose }: Props) {
  const fromUptime = (): Part[] =>
    uptime?.spread?.map((part) => ({ value: String(part.value), percent: percentText(part.percent) })) ?? [
      { value: typeof option.value === "number" ? String(option.value) : option.placeholder !== undefined ? String(option.placeholder) : "", percent: "50" },
      { value: "", percent: "50" },
    ];
  const [parts, setParts] = useState<Part[]>(fromUptime);
  const key = JSON.stringify(uptime?.spread ?? null);
  useEffect(() => setParts(fromUptime()), [key]);

  const values = parts.map((part) => Number(part.value.trim()));
  const percents = parts.map((part) => parsePercent(part.percent));
  const total = percents.reduce((sum, percent) => sum + (Number.isNaN(percent) ? 0 : percent), 0);
  const valid =
    parts.length > 0 &&
    parts.every((part, index) => part.value.trim() !== "" && Number.isFinite(values[index]) && !Number.isNaN(percents[index])) &&
    new Set(values).size === values.length &&
    Math.abs(total - 100) <= 0.01;

  const change = (index: number, field: keyof Part, text: string) => setParts(parts.map((part, at) => (at === index ? { ...part, [field]: text } : part)));
  const apply = () => valid && onSet({ var: "", spread: parts.map((_, index) => ({ value: values[index], percent: percents[index] })) });

  return (
    <div className="uptime-edit">
      {parts.map((part, index) => (
        <div key={index} className="uptime-line">
          <input className="opt-number" inputMode="decimal" aria-label="Value" placeholder="Value" value={part.value} onChange={(event) => change(index, "value", event.target.value)} />
          <span>for</span>
          <input className="opt-number" inputMode="decimal" aria-label="Percent of the time" placeholder="%" value={part.percent} onChange={(event) => change(index, "percent", event.target.value)} />
          <span>% of the time</span>
          <button type="button" className="ghost" aria-label="Remove this value" disabled={parts.length === 1} onClick={() => setParts(parts.filter((_, at) => at !== index))}>✕</button>
        </div>
      ))}
      <div className="uptime-actions">
        <button type="button" className="btn small" disabled={parts.length >= 12} onClick={() => setParts([...parts, { value: "", percent: percentText(Math.max(0, 100 - total)) }])}>
          Add a value
        </button>
        <span className={Math.abs(total - 100) <= 0.01 ? "uptime-total" : "uptime-total off"}>Total {percentText(total)}%</span>
        {uptime && <button type="button" className="btn small" onClick={() => onSet(null)}>Clear</button>}
        <button type="button" className="btn small gold" disabled={!valid} onClick={apply}>Apply</button>
        <button type="button" className="btn small" onClick={onClose}>Done</button>
      </div>
    </div>
  );
}

/**
 * Sets how much of the time an option holds: a percent for an option that is ticked or not, or a spread of values
 * for a number. The window then averages DPS and the other per-second numbers over those states.
 */
export function UptimeEditor({ option, uptime, onSet, onClose }: Props) {
  // The editors leave `var` to this
  const set = (next: Uptime | null) => onSet(next && { ...next, var: option.var });
  return option.kind === "check" ? <CheckEditor uptime={uptime} onSet={set} onClose={onClose} /> : <SpreadEditor option={option} uptime={uptime} onSet={set} onClose={onClose} />;
}
