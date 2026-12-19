import type { SkillGroup, Summary, Uptime, Weighted } from "../api";
import { number, signed } from "../format";
import { PobText, plainText } from "../text/PobText";
import { UptimeNote } from "./UptimeNote";

interface Props {
  summary: Summary;
  /** The build as it was opened: what the changes are measured against. */
  baseline: Summary;
  skills: SkillGroup[];
  busy: boolean;
  onMainSkill(index: number): void;
  /** Chooses the part of the main skill the numbers are for, counted from 1. */
  onSkillPart(part: number): void;
  /** The build's uptimes; empty for none. */
  uptimes: Uptime[];
  /** The numbers averaged over the uptimes, for the build as it is now; null while they are worked out, or without
   *  uptimes. */
  weighted: Weighted | null;
  /** The averaged numbers are being worked out. */
  weighing: boolean;
  /** Why they couldn't be. */
  uptimeError: string | null;
}

/** A build's one DPS figure: Full DPS when the build counts skills towards it, else the main skill's, which for a
 *  minion skill is its minion's (the player's own is 0). */
function dpsOf(summary: Summary): number {
  const full = summary.stats.FullDPS ?? 0;
  return full > 0 ? full : (summary.stats.MinionCombinedDPS ?? summary.stats.CombinedDPS ?? 0);
}

/** A stat (or a figure worked out from the stats), and how far it has moved from the build as opened. */
function Headline({ label, stat, summary, baseline, tone, weighted }: { label: string; stat: string | ((summary: Summary) => number); summary: Summary; baseline: Summary; tone?: string; weighted?: boolean }) {
  const of = (from: Summary) => (typeof stat === "function" ? stat(from) : (from.stats[stat] ?? 0));
  const value = of(summary);
  const change = value - of(baseline);
  // An average over uptimes isn't measured against the build as it was opened, which has none
  const moved = !weighted && Math.abs(change) >= 0.5;
  return (
    <div className={tone ? `headline ${tone}` : "headline"}>
      <span className="headline-label">{label}{weighted && <span className="weighted-tag" title="Averaged over the uptimes set in Configuration"> · averaged over uptimes</span>}</span>
      <span className="headline-value">{number(value)}</span>
      {moved && <span className={change > 0 ? "delta up" : "delta down"}>{change > 0 ? "▲" : "▼"} {signed(change).replace(/^[+-]/, "")}</span>}
    </div>
  );
}

/** PoB's sidebar: the main skill, and every number PoB lists for it. */
export function Sidebar({ summary, baseline, skills, busy, onMainSkill, onSkillPart, uptimes, weighted, weighing, uptimeError }: Props) {
  const main = skills.find((group) => group.main);
  const parts = main?.parts ?? [];
  // With uptimes, the DPS and the sidebar are the averaged ones once they are there; PoB's own until then
  const shown: Summary = weighted ? { ...summary, stats: weighted.stats, sidebar: weighted.sidebar } : summary;
  return (
    <div className="sheet">
      <div className="headlines">
        <Headline label="DPS" stat={dpsOf} summary={shown} baseline={baseline} tone="big" weighted={!!weighted} />
        <Headline label="Life" stat="Life" summary={summary} baseline={baseline} tone="life" />
        <Headline label="Energy shield" stat="EnergyShield" summary={summary} baseline={baseline} tone="es" />
        <Headline label="Mana" stat="Mana" summary={summary} baseline={baseline} tone="mana" />
        <Headline label="Effective HP" stat="TotalEHP" summary={summary} baseline={baseline} />
      </div>
      {uptimes.length > 0 && <UptimeNote uptimes={uptimes} weighted={weighted} weighing={weighing} error={uptimeError} where="sidebar" />}
      {skills.length > 0 && (
        <label className="main-skill">
          <span>Main skill</span>
          <select value={main?.index ?? ""} disabled={busy} onChange={(event) => onMainSkill(Number(event.target.value))}>
            {skills.map((group) => (
              <option key={group.index} value={group.index}>{plainText(group.label) || `Group ${group.index}`}</option>
            ))}
          </select>
        </label>
      )}
      {/* PoB's sidebar lists the parts of a skill split into cases under the main skill, when there are two or more */}
      {parts.length > 1 && (
        <label className="main-skill">
          <span>Skill part</span>
          <select value={main?.part ?? 1} disabled={busy} onChange={(event) => onSkillPart(Number(event.target.value))}>
            {parts.map((name, index) => (
              <option key={index} value={index + 1}>{plainText(name)}</option>
            ))}
          </select>
        </label>
      )}
      <div className="sheet-rows">
        {shown.sidebar.map((row, index) => {
          if (!row) return <div key={index} className="sheet-gap" />;
          const [label, value] = row;
          if (!value) return <div key={index} className="sheet-note"><PobText text={label} /></div>;
          const averaged = weighted?.changed[index] === true;
          return (
            <div key={index} className={averaged ? "sheet-row weighted" : "sheet-row"} title={averaged ? "Averaged over the uptimes: PoB's own number for the options as set differs" : undefined}>
              <span><PobText text={label.replace(/:(\^7)?$/, "")} /></span>
              <span><PobText text={value} /></span>
            </div>
          );
        })}
      </div>
      {summary.warnings.length > 0 && (
        <ul className="warnings">
          {summary.warnings.map((line, index) => <li key={index}><PobText text={line} /></li>)}
        </ul>
      )}
    </div>
  );
}
