import { useEffect, useMemo, useRef, useState } from "react";
import type { Power, PowerStat } from "../api";
import * as format from "../format";
import { heatSwatch } from "../tree/colors";
import type { Metric, RankedNode, Ranking, Side } from "../tree/model";
import { NodeShape } from "./NodeShape";
import { figures, scoreText } from "./score";

export interface PowerPrefs {
  /** Null is PoB's combined offence/defence view. */
  stat: string | null;
  metric: Metric;
  side: Side;
  /** Only nodes at most this many points away. Null: the whole tree. */
  maxDepth: number | null;
  kinds: Record<Kind, boolean>;
}

/** What the list can be narrowed to. Ascendancy nodes are their own kind: they cost ascendancy points. */
export type Kind = "Normal" | "Notable" | "Keystone" | "Ascendancy";

interface Props {
  ranking: Ranking | null;
  power: Power | null;
  busy: boolean;
  /** Some of the other engines are starting: engine 0 works meanwhile, and the others join as they come up. */
  startingEngines: boolean;
  error: string | null;
  /** The build has uptimes: node power doesn't average over them, and says so. */
  uptimes?: boolean;
  stats: PowerStat[];
  prefs: PowerPrefs;
  onPrefs(change: Partial<PowerPrefs>): void;
  /** Ids the search box matched; null when it is empty. */
  matches: Set<number> | null;
  focus: number | null;
  pointsLeft: number;
  ascendancyPointsLeft: number;
  editing: boolean;
  onFocus(id: number | null): void;
  onHover(id: number | null): void;
  onAllocate(id: number): void;
}

const DEPTHS: [label: string, value: number | null][] = [["Whole tree", null], ["Within 1 point", 1], ["Within 2 points", 2], ["Within 3 points", 3], ["Within 5 points", 5], ["Within 8 points", 8], ["Within 12 points", 12]];
const KINDS: [kind: Kind, label: string][] = [["Normal", "Small"], ["Notable", "Notable"], ["Keystone", "Keystone"], ["Ascendancy", "Ascendancy"]];
const PAGE = 60;

const METRIC_LABEL: Record<Metric, string> = { perPoint: "Per point", path: "Whole path", node: "Node alone" };

function Details({ entry, ranking }: { entry: RankedNode; ranking: Ranking }) {
  return (
    <div className="row-details">
      {entry.node.stats.map((line, index) => (
        <p key={index} className="mod">{line}</p>
      ))}
      <dl className="figures">
        {figures(entry.row, ranking, entry.points).map(([label, text]) => (
          <div key={label}>
            <dt>{label}</dt>
            <dd>{text}</dd>
          </div>
        ))}
      </dl>
    </div>
  );
}

export function PowerPanel({ ranking, power, busy, startingEngines, error, uptimes, stats, prefs, onPrefs, matches, focus, pointsLeft, ascendancyPointsLeft, editing, onFocus, onHover, onAllocate }: Props) {
  const [shown, setShown] = useState(PAGE);
  const list = useRef<HTMLOListElement>(null);

  const rows = useMemo(() => {
    if (!ranking) return [];
    return ranking.rows.filter((entry) => {
      const kind: Kind = entry.node.ascendancy ? "Ascendancy" : entry.node.type === "Notable" || entry.node.type === "Keystone" ? entry.node.type : "Normal";
      return prefs.kinds[kind] && (!matches || matches.has(entry.node.id));
    });
  }, [ranking, prefs.kinds, matches]);

  useEffect(() => setShown(PAGE), [ranking?.stat, ranking?.metric, ranking?.side, matches]);

  // A node picked on the tree may be further down the list than is shown
  const focusIndex = focus === null ? -1 : rows.findIndex((entry) => entry.node.id === focus);
  useEffect(() => {
    if (focusIndex < 0) return;
    if (focusIndex >= shown) setShown(Math.ceil((focusIndex + 1) / PAGE) * PAGE);
    list.current?.querySelector(`[data-node="${focus}"]`)?.scrollIntoView({ block: "nearest" });
  }, [focus, focusIndex, shown]);

  const combined = prefs.stat === null;
  const metrics: Metric[] = combined ? ["perPoint", "node"] : ["perPoint", "path", "node"];
  const swatch = ranking ? heatSwatch(ranking.fillHue) : "transparent";
  const best = rows.length > 0 ? rows[0].score : 0;

  return (
    <div className="power">
      <header className="power-head">
        <label className="field">
          <span>Rank by</span>
          <select value={prefs.stat ?? ""} onChange={(event) => onPrefs({ stat: event.target.value || null })}>
            <option value="">Offence / Defence</option>
            {stats.map((entry) => (
              <option key={entry.stat} value={entry.stat}>{entry.label}</option>
            ))}
          </select>
        </label>
        {combined && (
          <div className="segments" role="group" aria-label="Side">
            {(["offence", "defence"] as Side[]).map((side) => (
              <button key={side} className={prefs.side === side ? "on" : ""} onClick={() => onPrefs({ side })}>
                {side === "offence" ? "Offence" : "Defence"}
              </button>
            ))}
          </div>
        )}
        <div className="segments" role="group" aria-label="Measure">
          {metrics.map((metric) => (
            <button key={metric} className={(ranking?.metric ?? prefs.metric) === metric ? "on" : ""} onClick={() => onPrefs({ metric })}>
              {METRIC_LABEL[metric]}
            </button>
          ))}
        </div>
        <label className="field">
          <span>Reach</span>
          <select value={prefs.maxDepth ?? ""} onChange={(event) => onPrefs({ maxDepth: event.target.value ? Number(event.target.value) : null })}>
            {DEPTHS.map(([label, value]) => (
              <option key={label} value={value ?? ""}>{label}</option>
            ))}
          </select>
        </label>
        <div className="chips" role="group" aria-label="Node kinds">
          {KINDS.map(([kind, label]) => (
            <button key={kind} className={prefs.kinds[kind] ? "chip on" : "chip"} aria-pressed={prefs.kinds[kind]} onClick={() => onPrefs({ kinds: { ...prefs.kinds, [kind]: !prefs.kinds[kind] } })}>
              {kind !== "Ascendancy" && <NodeShape type={kind} />}
              {label}
            </button>
          ))}
        </div>
        <p className="power-note" aria-live="polite">
          {error ? (
            <span className="bad">{error}</span>
          ) : busy && power?.partial ? (
            <span className="working"><span className="spinner" />{power.nodes.length.toLocaleString("en-US")} nodes so far on {power.engines} {power.engines === 1 ? "engine" : "engines"}{startingEngines ? ", more starting" : ""}…</span>
          ) : busy ? (
            <span className="working"><span className="spinner" />{startingEngines ? "Calculating while the engines start…" : `Calculating${power ? "" : " on every core"}…`}</span>
          ) : power ? (
            <>
              {format.number(power.nodes.length)} nodes in {format.seconds(power.ms)} on {power.engines} engines · {rows.length} improve this
              {uptimes && " · for the options as set in Configuration, not averaged over their uptimes"}
            </>
          ) : null}
        </p>
      </header>

      <ol className={busy && !power?.partial ? "rows stale" : "rows"} ref={list}>
        {ranking && rows.slice(0, shown).map((entry, index) => {
          const open = focus === entry.node.id;
          const ascendancy = Boolean(entry.node.ascendancy);
          const left = ascendancy ? ascendancyPointsLeft : pointsLeft;
          const afford = entry.points <= left;
          const unit = ascendancy ? "ascendancy point" : "passive point";
          return (
            <li key={entry.node.id} data-node={entry.node.id} className={open ? "row open" : "row"} onPointerEnter={() => onHover(entry.node.id)} onPointerLeave={() => onHover(null)}>
              <button className="row-main" onClick={() => onFocus(open ? null : entry.node.id)} aria-expanded={open}>
                <span className="rank">{index + 1}</span>
                <NodeShape type={entry.node.type} />
                <span className="row-name">{entry.node.name}</span>
                <span className={afford ? "points" : "points over"} title={afford ? `${entry.points} ${unit}${entry.points === 1 ? "" : "s"} to reach` : `${entry.points} ${unit}s to reach; ${left} left`}>
                  {entry.points} {ascendancy ? "asc" : entry.points === 1 ? "pt" : "pts"}
                </span>
                <span className="score">{scoreText(ranking, entry.score)}</span>
                <span className="bar" aria-hidden="true">
                  <span style={{ width: `${Math.max(1.5, (entry.score / best) * 100)}%`, background: swatch }} />
                </span>
              </button>
              {open && (
                <>
                  <Details entry={entry} ranking={ranking} />
                  <button className="primary allocate" disabled={editing} onClick={() => onAllocate(entry.node.id)}>
                    Allocate · {entry.points} point{entry.points === 1 ? "" : "s"}
                  </button>
                </>
              )}
            </li>
          );
        })}
      </ol>
      {ranking && rows.length > shown && (
        <button className="more" onClick={() => setShown(shown + PAGE)}>
          Show {Math.min(PAGE, rows.length - shown)} more of {rows.length}
        </button>
      )}
      {ranking && rows.length === 0 && !busy && (
        <p className="empty">{ranking.rows.length === 0 ? "No node within reach improves this." : "No node matches the filters."}</p>
      )}
    </div>
  );
}
