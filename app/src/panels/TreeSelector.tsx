import type { TreeState } from "../api";
import "./tree-specs.css";

export function TreeSelector({ state, busy, onSelect }: { state: TreeState; busy: boolean; onSelect(index: number): void }) {
  if (state.specs.length < 2) return null;
  return (
    <label className="select tree-spec-select" title="Switch saved trees, with the gems and gear saved under the same name. Edits are kept; switching clears undo and redo history.">
      <span>Tree</span>
      <select aria-label="Passive tree" value={state.activeSpec} disabled={busy} onChange={(event) => onSelect(Number(event.target.value))}>
        {state.specs.map((spec) => <option key={spec.index} value={spec.index}>{spec.title}</option>)}
      </select>
    </label>
  );
}
