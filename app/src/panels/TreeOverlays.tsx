// What floats over the tree: the tooltip of the hovered node, the legend, and the toolbar.

import { useLayoutEffect, useRef, useState, type ReactNode, type RefObject } from "react";
import type { Attribute, NodePreview, PowerRow, TreeNode } from "../api";
import { PobText, plainText } from "../text/PobText";
import { heatGradient } from "../tree/colors";
import type { Ranking } from "../tree/model";
import type { Anchor } from "../tree/renderer";
import { NodeShape } from "./NodeShape";
import { figures as nodeFigures, scoreText } from "./score";

const TYPE_LABEL: Record<string, string> = {
  Normal: "Passive",
  Notable: "Notable",
  Keystone: "Keystone",
  Socket: "Jewel socket",
  ClassStart: "Class start",
  AscendClassStart: "Ascendancy start",
  Mastery: "Mastery",
};

interface TooltipProps {
  anchor: Anchor;
  node: TreeNode;
  allocated: boolean;
  /** Passive points to reach it; undefined when it can't be reached. */
  points: number | undefined;
  row: PowerRow | undefined;
  ranking: Ranking | null;
  /** Its place in the ranked list, from 1. */
  place: number | undefined;
  score: number | undefined;
  /** What PoB says the node would change; undefined until the engine has answered. */
  preview: NodePreview | undefined;
  bounds: { width: number; height: number };
}

/** The headings of the two lists of a preview: for the node alone, and for the node with what goes with it. */
function previewTitles(preview: NodePreview): [string, string] {
  const count = preview.pathLength;
  if (preview.mode === "allocate") return ["This node", `With the path · ${count} points`];
  if (preview.mode === "deallocate") return ["Without this node", `Without it and what depends on it · ${count} nodes`];
  return ["Granted by an item · without it", ""];
}

/** One line of a preview. PoB appends what a path gives per point in grey brackets: that goes to the right. */
function Change({ line }: { line: string }) {
  const cut = line.indexOf(" ^8[");
  if (cut < 0 || !line.endsWith("]")) {
    // "Minion:" and "Player:" divide the list when the main skill has a minion
    const divider = /^[A-Za-z ]+:$/.test(plainText(line));
    return <p className={divider ? "changes-who" : undefined}><PobText text={line} /></p>;
  }
  return (
    <p>
      <span><PobText text={line.slice(0, cut)} /></span>
      <span className="per-point">{line.slice(cut + 4, -1).replace(" per point", " / pt")}</span>
    </p>
  );
}

function Changes({ preview }: { preview: NodePreview }) {
  const [alone, together] = previewTitles(preview);
  const lists = [
    { title: alone, lines: preview.node },
    { title: together, lines: preview.path },
  ].filter((list) => list.lines.length > 0);
  if (lists.length === 0) return <p className="changes-none">{preview.mode === "allocate" ? "Changes none of the stats PoB compares" : "Nothing changes without it"}</p>;
  return (
    <div className="changes">
      {lists.map((list) => (
        <section key={list.title}>
          <h3>{list.title}</h3>
          {list.lines.map((line, index) => (
            <Change key={index} line={line} />
          ))}
        </section>
      ))}
    </div>
  );
}

export function NodeTooltip({ anchor, node, allocated, points, row, ranking, place, score, preview, bounds }: TooltipProps) {
  const width = 360;
  const element = useRef<HTMLDivElement>(null);
  // Measured, because the list of changes can make it several times as tall
  const [height, setHeight] = useState(220);
  useLayoutEffect(() => {
    const measured = element.current?.offsetHeight;
    if (measured && measured !== height) setHeight(measured);
  });

  // To the right of the node unless that would leave the tree
  // Far enough to clear the rank badge the best nodes carry
  const gap = anchor.radius + 26;
  const right = anchor.x + gap + width < bounds.width;
  const left = right ? anchor.x + gap : Math.max(8, anchor.x - gap - width);
  const top = Math.min(Math.max(8, anchor.y - 28), Math.max(8, bounds.height - height - 8));
  const start = node.type === "ClassStart" || node.type === "AscendClassStart";

  const figures = row && ranking && !allocated ? nodeFigures(row, ranking, points ?? 1) : [];

  let action: string | null = null;
  if (!start) {
    if (allocated) action = "Click to remove it, and what only it connects";
    else if (points !== undefined) action = `Click to allocate · ${points} point${points === 1 ? "" : "s"}`;
    else action = "Can't be reached from your tree";
  }

  return (
    <div className="tooltip" style={{ left, top, width }} role="tooltip" ref={element}>
      <header>
        <NodeShape type={node.type} />
        <div>
          <strong>{node.name}</strong>
          <span>
            {TYPE_LABEL[node.type] ?? node.type}
            {node.ascendancy ? ` · ${node.ascendancy}` : ""}
            {allocated ? " · allocated" : ""}
          </span>
        </div>
        {place !== undefined && ranking && score !== undefined && (
          <div className="tooltip-rank">
            <strong>#{place}</strong>
            <span>{scoreText(ranking, score)}</span>
          </div>
        )}
      </header>
      {node.stats.length > 0 && (
        <div className="mods">
          {node.stats.map((line, index) => (
            <p key={index} className="mod">{line}</p>
          ))}
        </div>
      )}
      {figures.length > 0 && (
        <dl className="figures">
          {figures.map(([label, text]) => (
            <div key={label}>
              <dt>{label}</dt>
              <dd>{text}</dd>
            </div>
          ))}
        </dl>
      )}
      {preview && <Changes preview={preview} />}
      {action && <footer>{action}</footer>}
    </div>
  );
}

function measureLabel(ranking: Ranking, statLabel: string): string {
  const what = ranking.stat === null ? (ranking.side === "offence" ? "DPS" : "Defence") : statLabel;
  const how = ranking.metric === "perPoint" ? "per point" : ranking.metric === "path" ? "whole path" : "node alone";
  return `${what} gained, ${how}`;
}

export function Legend({ ranking, statLabel }: { ranking: Ranking | null; statLabel: string }) {
  if (!ranking || ranking.best <= 0) return null;
  return (
    <div className="legend">
      {ranking && ranking.best > 0 && (
        <div className="legend-scale">
          <span className="legend-title">{measureLabel(ranking, statLabel)}</span>
          <span className="legend-ramp" style={{ background: heatGradient(ranking.fillHue) }} />
          <span className="legend-ends">
            <span>0</span>
            <span>{scoreText(ranking, ranking.best)}</span>
          </span>
        </div>
      )}
      {ranking?.ring && ranking.ringHue && (
        <div className="legend-scale">
          <span className="legend-title">Ring: {ranking.side === "offence" ? "defence" : "DPS"} gained</span>
          <span className="legend-ramp" style={{ background: heatGradient(ranking.ringHue) }} />
        </div>
      )}
    </div>
  );
}

interface ToolbarProps {
  treeSelector: ReactNode;
  /** The search field, for the shortcut that jumps to it. */
  searchBox: RefObject<HTMLInputElement | null>;
  search: string;
  matches: number | null;
  attribute: Attribute;
  /** Node power is shown, and worked out after each change. */
  power: boolean;
  /** It is being worked out: told to screen readers, not drawn. */
  powerBusy: boolean;
  /** The list of the best next nodes is open. */
  list: boolean;
  onSearch(text: string): void;
  onAttribute(attribute: Attribute): void;
  onPower(on: boolean): void;
  onList(): void;
  onZoom(factor: number): void;
  onFitBuild(): void;
  onFitTree(): void;
}

const ATTRIBUTE_LABEL: Record<Attribute, string> = { Str: "Strength", Dex: "Dexterity", Int: "Intelligence" };

export function TreeToolbar({ treeSelector, searchBox, search, matches, attribute, power, powerBusy, list, onSearch, onAttribute, onPower, onList, onZoom, onFitBuild, onFitTree }: ToolbarProps) {
  return (
    <div className="toolbar">
      {treeSelector}
      <label className="search">
        <input ref={searchBox} type="search" value={search} onChange={(event) => onSearch(event.target.value)} placeholder="Search nodes  ( / )" spellCheck={false} />
        {matches !== null && <span className="search-count">{matches} found</span>}
      </label>
      <div className="segments" role="group" aria-label="What attribute nodes on a new path become" title="What the “+5 to any Attribute” nodes on a new path become">
        {(["Str", "Dex", "Int"] as Attribute[]).map((name) => (
          <button key={name} className={attribute === name ? "on" : ""} onClick={() => onAttribute(name)} title={`Attribute nodes become ${ATTRIBUTE_LABEL[name]}`}>
            {name}
          </button>
        ))}
      </div>
      {/* PoB's "Show Node Power", and its "Show Power Report" while it is on */}
      <div className="segments" role="group" aria-label="Node power">
        <button className={power ? "on" : ""} aria-pressed={power} aria-busy={power && powerBusy} onClick={() => onPower(!power)} title="Node power (P): ranks every node by what it would add. While it is off, nothing is calculated.">
          Power
        </button>
        {/* Its place is kept while power is off: the search field would take it, and Power move from under the pointer */}
        <button className={!power ? "reserved" : list ? "on" : ""} aria-pressed={list} onClick={onList} title={list ? "Hide the list of the best next nodes" : "Show the best next nodes as a list"}>
          List
        </button>
      </div>
      <div className="segments" role="group" aria-label="View">
        <button onClick={() => onZoom(1 / 1.5)} title="Zoom out" aria-label="Zoom out">−</button>
        <button onClick={() => onZoom(1.5)} title="Zoom in" aria-label="Zoom in">+</button>
        <button onClick={onFitBuild} title="Show the allocated part of the tree">Build</button>
        <button onClick={onFitTree} title="Show the whole tree">Tree</button>
      </div>
    </div>
  );
}
