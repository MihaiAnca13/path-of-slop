// The gem name box of PoB's Skills tab: type to find a gem, pick it from the text list under the box. The list offers
// what PoB's does (its Gem Options decide which supports, legacy gems and levels), names coloured by attribute. With
// "Sort gems by DPS" the gems that change the stat come first, best first, from the gem power of the gem picker
// (gempicker/ranking.ts), with PoB's marks: green better, red worse, yellow no change. The engines work that out only
// while the list is open. The gem under the pointer shows its tooltip, then what selecting it would give.

import { useCallback, useEffect, useImperativeHandle, useMemo, useRef, useState, type KeyboardEvent, type ReactNode, type Ref } from "react";
import { api, type Gem, type GemInfo, type GemOptions, type GemRankOptions, type SkillGroup } from "../../api";
import { useCatalog } from "../gempicker/catalog";
import { matcher, same, searchText } from "../gempicker/model";
import { useRanking, type RankRequest } from "../gempicker/ranking";
import { leadGem } from "../skills/model";
import { DropList } from "./DropList";
import type { Line } from "./differences";
import { GemTip } from "./ListTip";

/** How long the pointer rests on a gem before its tooltip is asked for: moving down the list asks for nothing. */
const REST_MS = 140;

const ATTR_CLASS: Record<string, string> = { Str: "a-str", Dex: "a-dex", Int: "a-int" };

/** The class that colours a gem's name by its attribute, as PoB's list does. */
export function gemColour(attr: string | undefined): string {
  return (attr && ATTR_CLASS[attr]) || "a-none";
}

export interface GemBoxProps {
  group: SkillGroup;
  /** The socket: the gem's slot, or one past the group's last gem for a new one. */
  slot: number;
  gem?: Gem;
  options: GemOptions;
  /** The character's level: with the default gem level "characterLevel", PoB offers only gems it can use. */
  characterLevel: number;
  revision: number;
  buildKey: number;
  disabled: boolean;
  onPick(gemId: string): void;
  /** The pointer on the box while its list is closed: the gem's own tooltip. */
  onHover(element: Element | null): void;
}

interface DropHandle {
  key(event: KeyboardEvent<HTMLInputElement>): boolean;
}

export function GemBox({ group, slot, gem, options, characterLevel, revision, buildKey, disabled, onPick, onHover }: GemBoxProps): ReactNode {
  const input = useRef<HTMLInputElement>(null);
  const drop = useRef<DropHandle>(null);
  const [open, setOpen] = useState(false);
  /** What was typed; null shows the gem's name. */
  const [query, setQuery] = useState<string | null>(null);

  const close = useCallback(() => {
    setOpen(false);
    setQuery(null);
  }, []);

  const pick = useCallback(
    (id: string) => {
      close();
      input.current?.blur();
      if (id !== gem?.id) onPick(id);
    },
    [close, gem?.id, onPick],
  );

  const onKey = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      close();
      input.current?.blur();
    } else if (!open && (event.key === "ArrowDown" || event.key === "Enter")) {
      event.preventDefault();
      setOpen(true);
    } else if (open && drop.current?.key(event)) {
      event.preventDefault();
    }
  };

  return (
    <span className="lt-gembox">
      <input
        ref={input}
        className={`lt-input ${query === null ? gemColour(gem?.attr) : ""}`}
        value={query ?? gem?.name ?? ""}
        placeholder={gem ? undefined : ""}
        disabled={disabled}
        spellCheck={false}
        onFocus={(event) => {
          event.currentTarget.select();
          onHover(null);
          setOpen(true);
        }}
        onBlur={close}
        // A click on the box when its list was closed with Escape opens it again
        onClick={() => !open && setOpen(true)}
        onChange={(event) => {
          setQuery(event.target.value);
          setOpen(true);
        }}
        onKeyDown={onKey}
        onPointerEnter={(event) => !open && onHover(event.currentTarget)}
        onPointerLeave={() => onHover(null)}
      />
      {open && input.current && (
        <GemDrop
          ref={drop}
          anchor={input.current}
          group={group}
          slot={slot}
          current={gem}
          query={query ?? ""}
          options={options}
          characterLevel={characterLevel}
          revision={revision}
          buildKey={buildKey}
          onPick={pick}
          onClose={close}
        />
      )}
    </span>
  );
}

interface GemDropProps {
  ref: Ref<DropHandle>;
  anchor: HTMLElement;
  group: SkillGroup;
  slot: number;
  current?: Gem;
  query: string;
  options: GemOptions;
  characterLevel: number;
  revision: number;
  buildKey: number;
  onPick(id: string): void;
  onClose(): void;
}

interface Row {
  gem: GemInfo;
  /** PoB's mark after the name: a tick for a support, a plus for a skill, coloured by what it does to the stat. */
  mark?: { sign: string; tone: "up" | "down" | "same" };
}

/** The gems PoB's list offers, by its Gem Options (GemSelectControl:PopulateGemList and FilterSupport). */
function offered(gems: readonly GemInfo[], options: GemOptions, characterLevel: number): GemInfo[] {
  return gems.filter((gem) => {
    if (gem.granted) return false;
    if (gem.legacy && !options.showLegacy) return false;
    if (options.defaultLevel === "characterLevel" && (gem.levelReq ?? 1) > characterLevel) return false;
    if (gem.kind === "support" && options.showSupports !== "ALL" && (options.showSupports === "LINEAGE") !== gem.lineage) return false;
    return true;
  });
}

const byName = (a: GemInfo, b: GemInfo) => a.name.localeCompare(b.name);

function GemDrop({ ref, anchor, group, slot, current, query, options, characterLevel, revision, buildKey, onPick, onClose }: GemDropProps): ReactNode {
  const { catalog, error } = useCatalog(String(buildKey));
  const [active, setActive] = useState(-1);
  const [hover, setHover] = useState<{ gem: GemInfo; element: Element } | null>(null);

  // With "Sort gems by DPS", the gems of the socket's kind ranked by the stat PoB sorts by, for the build's main
  // skill as PoB's list does
  const kind: GemRankOptions["kind"] = current || leadGem(group) ? null : "active";
  const request = useMemo<RankRequest | null>(() => {
    if (!options.sortByDPS) return null;
    const rankOptions: GemRankOptions = { kind, stat: options.sortStat, level: null, measure: "main" };
    return { key: JSON.stringify([revision, group.index, slot, rankOptions]), group: group.index, slot, options: rankOptions, own: null };
  }, [options.sortByDPS, options.sortStat, kind, revision, group.index, slot]);
  const { ranking, working } = useRanking(request);
  const power = ranking && ranking.key === request?.key ? ranking.power : null;

  const rows = useMemo<Row[]>(() => {
    if (!catalog) return [];
    const match = matcher(query);
    const gems = offered(catalog.gems, options, characterLevel).filter((gem) => !match || match(gem, searchText(gem)));
    if (!power) return gems.sort(byName).map((gem) => ({ gem }));
    const byId = new Map(gems.map((gem) => [gem.id, gem]));
    const first: Row[] = [];
    for (const row of power.rows) {
      const gem = byId.get(row.id);
      if (!gem || !row.usable || row.value === undefined) continue;
      byId.delete(row.id);
      const tone = power.base === undefined || same(row.value, power.base) ? "same" : row.value > power.base ? "up" : "down";
      first.push({ gem, mark: { sign: gem.kind === "support" ? "✓" : "+", tone } });
    }
    return [...first, ...[...byId.values()].sort(byName).map((gem) => ({ gem }))];
  }, [catalog, query, options, characterLevel, power]);

  // Typing lights the first match; the list as it opens lights the gem in the socket
  useEffect(() => {
    setActive(query ? 0 : rows.findIndex((row) => row.gem.id === current?.id));
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [query, catalog]);

  useImperativeHandle(ref, () => ({
    key(event) {
      if (event.key === "ArrowDown" || event.key === "ArrowUp") {
        const step = event.key === "ArrowDown" ? 1 : -1;
        setActive((at) => Math.max(0, Math.min(rows.length - 1, at + step)));
        return true;
      }
      if (event.key === "Enter") {
        const row = rows[active] ?? (query ? rows[0] : undefined);
        if (row) onPick(row.gem.id);
        else onClose();
        return true;
      }
      return false;
    },
  }), [rows, active, query, onPick, onClose]);

  // What selecting the gem under the pointer would give, asked for once the pointer rests on it
  const [lines, setLines] = useState<{ key: string; lines: Line[] | false } | null>(null);
  const tipKey = hover ? JSON.stringify([revision, group.index, slot, hover.gem.id]) : null;
  useEffect(() => {
    if (!hover || !tipKey) return;
    let stop = false;
    const timer = setTimeout(() => {
      api.gemCompare(group.index, slot, hover.gem.id).then(
        (answer) => !stop && setLines({ key: tipKey, lines: answer.lines }),
        () => !stop && setLines({ key: tipKey, lines: false }),
      );
    }, REST_MS);
    return () => {
      stop = true;
      clearTimeout(timer);
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [tipKey]);
  const tipLines = lines && lines.key === tipKey ? lines.lines : null;

  const header = working ? "Sorting…" : error ? error : null;

  return (
    <>
      <DropList
        anchor={anchor}
        rows={rows}
        rowKey={(row) => row.gem.id}
        active={active}
        onActive={setActive}
        onPick={(row) => onPick(row.gem.id)}
        onHover={(row, element) => setHover(row && element ? { gem: row.gem, element } : null)}
        onClose={onClose}
        header={header}
        empty={catalog ? "<No matches>" : "Asking PoB for its gems…"}
        render={(row) => (
          <>
            <span className={`lt-name ${gemColour(row.gem.attr)}`}>{row.gem.name}</span>
            {row.mark && <span className={`lt-mark ${row.mark.tone}`}>{row.mark.sign}</span>}
          </>
        )}
      />
      {hover && <GemTip anchor={hover.element} name={hover.gem.name} lines={tipLines === false ? [] : tipLines} />}
    </>
  );
}
