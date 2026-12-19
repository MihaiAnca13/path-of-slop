import type { SkillGroup, Summary } from "../api";
import { number, signed } from "../format";
import { PobText, plainText } from "../text/PobText";

interface Props {
  summary: Summary;
  /** The build as it was opened: what the changes are measured against. */
  baseline: Summary;
  skills: SkillGroup[];
  busy: boolean;
  onMainSkill(index: number): void;
  /** Chooses the part of the main skill the numbers are for, counted from 1. */
  onSkillPart(part: number): void;
}

/** A build's one DPS figure: Full DPS when the build counts skills towards it, else the main skill's, which for a
 *  minion skill is its minion's (the player's own is 0). */
function dpsOf(summary: Summary): number {
  const full = summary.stats.FullDPS ?? 0;
  return full > 0 ? full : (summary.stats.MinionCombinedDPS ?? summary.stats.CombinedDPS ?? 0);
}

/** A stat (or a figure worked out from the stats), and how far it has moved from the build as opened. */
function Headline({ label, stat, summary, baseline, tone }: { label: string; stat: string | ((summary: Summary) => number); summary: Summary; baseline: Summary; tone?: string }) {
  const of = (from: Summary) => (typeof stat === "function" ? stat(from) : (from.stats[stat] ?? 0));
  const value = of(summary);
  const change = value - of(baseline);
  const moved = Math.abs(change) >= 0.5;
  return (
    <div className={tone ? `headline ${tone}` : "headline"}>
      <span className="headline-label">{label}</span>
      <span className="headline-value">{number(value)}</span>
      {moved && <span className={change > 0 ? "delta up" : "delta down"}>{change > 0 ? "▲" : "▼"} {signed(change).replace(/^[+-]/, "")}</span>}
    </div>
  );
}

/** PoB's sidebar: the main skill, and every number PoB lists for it. */
export function Sidebar({ summary, baseline, skills, busy, onMainSkill, onSkillPart }: Props) {
  const main = skills.find((group) => group.main);
  const parts = main?.parts ?? [];
  return (
    <div className="sheet">
      <div className="headlines">
        <Headline label="DPS" stat={dpsOf} summary={summary} baseline={baseline} tone="big" />
        <Headline label="Life" stat="Life" summary={summary} baseline={baseline} tone="life" />
        <Headline label="Energy shield" stat="EnergyShield" summary={summary} baseline={baseline} tone="es" />
        <Headline label="Mana" stat="Mana" summary={summary} baseline={baseline} tone="mana" />
        <Headline label="Effective HP" stat="TotalEHP" summary={summary} baseline={baseline} />
      </div>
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
        {summary.sidebar.map((row, index) => {
          if (!row) return <div key={index} className="sheet-gap" />;
          const [label, value] = row;
          if (!value) return <div key={index} className="sheet-note"><PobText text={label} /></div>;
          return (
            <div key={index} className="sheet-row">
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
