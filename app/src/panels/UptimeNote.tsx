import type { Uptime, Weighted } from "../api";
import { uptimeLine } from "./UptimeEditor";
import "./uptime.css";

interface Props {
  uptimes: Uptime[];
  weighted: Weighted | null;
  weighing: boolean;
  error: string | null;
  /** The pane it is in: the Stats pane marks rows, the Calcs pane rows of its tables. */
  where: "sidebar" | "calcs";
}

/** Says that the numbers below are averaged over uptimes, over which, and what that leaves out. */
export function UptimeNote({ uptimes, weighted, weighing, error, where }: Props) {
  return (
    <div className="uptime-note" role="note">
      <div className="uptime-note-head">{weighted ? "Averaged over uptimes" : "Uptimes"}</div>
      <ul>
        {uptimes.map((uptime) => <li key={uptime.var}>{uptimeLine(uptime)}</li>)}
      </ul>
      {error ? (
        <p className="bad">The averaged numbers couldn't be worked out: {error}</p>
      ) : weighted ? (
        <p>
          DPS and the other per-second numbers{where === "sidebar" ? " (≈)" : ", in rows marked ≈,"} are the average of PoB's numbers in{" "}
          {weighted.states === 1 ? "one state" : `${weighted.states} states`}, each weighted by how much of the time it holds. Life, defences
          and everything else are for the options as set in Configuration. An approximation: the uptimes are taken to hold independently,
          and some effects don't add up linearly. Node power, gem rankings and item rankings average over the same uptimes.
        </p>
      ) : (
        <p className="working">{weighing ? <><span className="spinner" />Working the build out in each state…</> : "PoB's own numbers until the averaged ones are worked out."}</p>
      )}
    </div>
  );
}
