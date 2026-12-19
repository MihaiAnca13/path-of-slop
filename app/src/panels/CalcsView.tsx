import { useMemo, useState } from "react";
import type { CalcRow, CalcSection, Uptime, Weighted } from "../api";
import { PobText, plainText } from "../text/PobText";
import "./calcs.css";
import { UptimeNote } from "./UptimeNote";

/** A section's colour code ("^xE07030") as CSS; undefined for anything else. */
function cssColour(code: string): string | undefined {
  const match = /^\^x([0-9a-fA-F]{6})/.exec(code);
  return match ? `#${match[1]}` : undefined;
}

/** PoB ends its column headings with a colon, for its own layout. */
const headingOf = (text: string) => text.replace(/:\s*$/, "");

/** A section with several columns, or with a row of column headings, is shown as a table. */
const isTable = (rows: CalcRow[]) => rows.some((row) => !row.label || row.cells.length > 1);

function Rows({ rows }: { rows: CalcRow[] }) {
  return (
    <div className="calc-rows">
      {rows.map((row, index) => (
        <div key={index} className={row.weighted ? "calc-row weighted" : "calc-row"}>
          <span className="calc-row-label"><PobText text={(row.colour ?? "") + (row.label ?? "")} /></span>
          <span className="calc-row-value"><PobText text={row.cells[0] ?? ""} /></span>
        </div>
      ))}
    </div>
  );
}

function Table({ rows }: { rows: CalcRow[] }) {
  const columns = Math.max(0, ...rows.map((row) => row.cells.length));
  const cellsOf = (row: CalcRow) => Array.from({ length: columns }, (_, column) => row.cells[column] ?? "");
  return (
    <div className="calc-table-wrap">
      <table className="calc-table">
        <tbody>
          {rows.map((row, index) =>
            row.label ? (
              <tr key={index} className={row.weighted ? "weighted" : undefined}>
                <td className="calc-cell-label"><PobText text={(row.colour ?? "") + row.label} /></td>
                {cellsOf(row).map((cell, column) => <td key={column}><PobText text={cell} /></td>)}
              </tr>
            ) : (
              <tr key={index} className="calc-heads">
                <td className="calc-cell-label" />
                {cellsOf(row).map((cell, column) => <th key={column} scope="col"><PobText text={headingOf(cell)} /></th>)}
              </tr>
            ),
          )}
        </tbody>
      </table>
    </div>
  );
}

function Section({ section, open, onToggle }: { section: CalcSection; open: boolean; onToggle(): void }) {
  return (
    <section className={open ? "calc-section calc-open" : "calc-section"} style={{ borderLeftColor: cssColour(section.colour) }}>
      <button type="button" className="calc-head" aria-expanded={open} onClick={onToggle}>
        <span className="calc-chevron" aria-hidden="true" />
        <span className="calc-name">{plainText(section.name)}</span>
        {section.extra && <span className={section.weightedExtra ? "calc-extra weighted" : "calc-extra"}><PobText text={section.extra} /></span>}
      </button>
      {open && (isTable(section.rows) ? <Table rows={section.rows} /> : <Rows rows={section.rows} />)}
    </section>
  );
}

/** PoB's Calcs tab for the main skill: its sections, each one opened or closed on its header. */
interface Props {
  sections: CalcSection[];
  /** As the Stats pane has them: the uptimes, the averaged numbers for the build as it is now, and their state. */
  uptimes?: Uptime[];
  weighted?: Weighted | null;
  weighing?: boolean;
  uptimeError?: string | null;
}

export function CalcsView({ sections: own, uptimes = [], weighted = null, weighing = false, uptimeError = null }: Props) {
  // With uptimes, PoB's Calcs tab with the averaged numbers once they are there
  const sections = weighted ? weighted.calcs : own;
  const [filter, setFilter] = useState("");
  // What the user opened or closed, by section name: it outlives the sections, which come anew after every edit
  const [toggled, setToggled] = useState<Record<string, boolean>>({});
  // While filtering every match is open; these are the ones closed since the filter was last typed
  const [closedInFilter, setClosedInFilter] = useState<Record<string, boolean>>({});

  const words = useMemo(() => filter.toLowerCase().split(/\s+/).filter(Boolean), [filter]);
  const filtering = words.length > 0;

  const shown = useMemo(() => {
    if (words.length === 0) return sections;
    const matches = (text: string) => {
      const lower = text.toLowerCase();
      return words.every((word) => lower.includes(word));
    };
    const result: CalcSection[] = [];
    for (const section of sections) {
      const name = plainText(section.name);
      if (matches(name)) {
        result.push(section);
        continue;
      }
      // A row matches on its label, read with its section's name: "life regen" finds Regen under Life
      const hits = section.rows.filter((row) => row.label && matches(`${name} ${plainText(row.label)}`));
      if (hits.length === 0) continue;
      // The column headings stay above whatever rows are left of a table
      result.push({ ...section, rows: section.rows.filter((row) => !row.label || hits.includes(row)) });
    }
    return result;
  }, [sections, words]);

  const isOpen = (section: CalcSection) => (filtering ? !closedInFilter[section.name] : (toggled[section.name] ?? !section.collapsed));
  const toggle = (section: CalcSection) => {
    if (filtering) setClosedInFilter((closed) => ({ ...closed, [section.name]: !closed[section.name] }));
    else setToggled((open) => ({ ...open, [section.name]: !isOpen(section) }));
  };

  if (sections.length === 0) {
    return (
      <div className="calc-view">
        <p className="calc-empty">Nothing to calculate yet.</p>
      </div>
    );
  }

  return (
    <div className="calc-view">
      <div className="calc-bar">
        <input
          className="calc-filter"
          type="search"
          placeholder="Filter calcs"
          aria-label="Filter calcs"
          value={filter}
          onChange={(event) => {
            setFilter(event.target.value);
            setClosedInFilter({});
          }}
        />
      </div>
      <div className="calc-list">
        {uptimes.length > 0 && <UptimeNote uptimes={uptimes} weighted={weighted} weighing={weighing} error={uptimeError} where="calcs" />}
        {shown.length === 0 ? (
          <p className="calc-empty">Nothing matches the filter.</p>
        ) : (
          shown.map((section) => <Section key={section.name} section={section} open={isOpen(section)} onToggle={() => toggle(section)} />)
        )}
      </div>
    </div>
  );
}
