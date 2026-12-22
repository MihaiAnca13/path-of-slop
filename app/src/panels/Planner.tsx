import { useCallback, useEffect, useMemo, useState } from "react";
import {
  api,
  errorText,
  type AssistantInfo,
  type CombatInfo,
  type CompareResult,
  type CraftHelp,
  type Edited,
  type PlannerChecks,
  type SetupRow,
  type SetupsList,
  type Sheet,
  type Summary,
  type TradeSearch,
  type TradeSimulation,
  type TransitionPlan,
  type UpgradeConstraints,
  type UpgradeRanking,
} from "../api";
import "./planner.css";

type Tab = "checks" | "upgrades" | "setups" | "transition" | "trade" | "craft" | "compare" | "character" | "combat" | "assistant";

const TABS: [Tab, string][] = [
  ["checks", "What's wrong?"],
  ["upgrades", "Best upgrade"],
  ["setups", "Saved setups"],
  ["transition", "Transition"],
  ["trade", "Trade"],
  ["craft", "Crafting"],
  ["compare", "Compare"],
  ["character", "Character"],
  ["combat", "Combat settings"],
  ["assistant", "Assistant"],
];

const STATS = ["CombinedDPS", "FullDPS", "TotalDPS", "TotalEHP", "Life", "EnergyShield", "Mana", "Spirit", "Armour", "Evasion"];

interface Props {
  buildKey: number;
  revision: number;
  busy: boolean;
  summary: Summary;
  sheet: Sheet;
  onChange(action: () => Promise<Edited>): Promise<boolean>;
  onClose(): void;
}

function num(value: number | undefined | null, digits = 1): string {
  if (value === undefined || value === null || !Number.isFinite(value)) return "—";
  if (Math.abs(value) >= 10000) return Math.round(value).toLocaleString("en-US");
  return value.toFixed(digits).replace(/\.0+$/, "");
}

function signed(value: number | undefined | null, digits = 1): string {
  if (value === undefined || value === null || !Number.isFinite(value)) return "—";
  return (value >= 0 ? "+" : "") + num(value, digits);
}

function ChecksTab({ buildKey, revision }: { buildKey: number; revision: number }) {
  const [data, setData] = useState<PlannerChecks | null>(null);
  const [error, setError] = useState<string | null>(null);
  const load = useCallback(() => {
    api.plannerChecks().then(setData, (e) => setError(errorText(e)));
  }, []);
  useEffect(() => {
    setData(null);
    setError(null);
    load();
  }, [buildKey, revision, load]);
  return (
    <div className="pl-tab">
      <div className="pl-bar">
        <button className="btn" onClick={load}>Check again</button>
        {data && <span className="pl-muted">{data.counts.error} errors · {data.counts.warning} warnings · {data.counts.info} notes</span>}
      </div>
      {error && <p className="bad">{error}</p>}
      {!data && !error && <p className="pl-muted">Checking the build…</p>}
      {data && data.problems.length === 0 && <p className="pl-ok">No problems found.</p>}
      <ul className="pl-list">
        {data?.problems.map((problem) => (
          <li key={problem.key} className={`pl-problem ${problem.severity}`}>
            <strong>{problem.title}</strong>
            {problem.detail && <p>{problem.detail}</p>}
            {problem.slot && <small>{problem.slot}{problem.item ? ` · ${problem.item}` : ""}</small>}
          </li>
        ))}
      </ul>
    </div>
  );
}

interface ItemCandidate {
  kind: "item";
  item: { raw: string };
  slot?: string;
  cost?: number;
}

// Same block splitting as trade listings in Trade.lua: a new Rarity line starts the next item, with its Item Class
// line carried over. Optional "price: N" / "cost: N" and "slot: X" lines are read and removed from the item text.
function parseCandidates(text: string): ItemCandidate[] {
  const blocks: string[][] = [];
  let current: string[] = [];
  let seenRarity = false;
  const flush = () => {
    if (current.length > 0 && seenRarity) blocks.push(current);
    current = [];
    seenRarity = false;
  };
  for (const line of text.replace(/\r/g, "").split("\n")) {
    if (/^Rarity:/.test(line) && seenRarity) {
      const last = current[current.length - 1];
      if (last && /^Item Class:/.test(last)) {
        current.pop();
        flush();
        current.push(last);
      } else {
        flush();
      }
    }
    if (/^-{8}/.test(line)) continue;
    current.push(line);
    if (/^Rarity:/.test(line)) seenRarity = true;
  }
  flush();
  const candidates: ItemCandidate[] = [];
  for (const block of blocks) {
    let slot: string | undefined;
    let cost: number | undefined;
    const lines: string[] = [];
    for (const line of block) {
      const slotMatch = /^\s*slot\s*:\s*(.+?)\s*$/i.exec(line);
      if (slotMatch) {
        slot = slotMatch[1];
        continue;
      }
      const costMatch = /^\s*(?:price|cost)\s*:\s*(\d+(?:\.\d+)?)\s*$/i.exec(line);
      if (costMatch) {
        cost = Number(costMatch[1]);
        continue;
      }
      lines.push(line);
    }
    const raw = lines.join("\n").trim();
    if (!raw) continue;
    const candidate: ItemCandidate = { kind: "item", item: { raw } };
    if (slot) candidate.slot = slot;
    if (cost !== undefined) candidate.cost = cost;
    candidates.push(candidate);
  }
  return candidates;
}

function UpgradesTab({ busy, onChange }: { busy: boolean; onChange: Props["onChange"] }) {
  const [stat, setStat] = useState("CombinedDPS");
  const [budget, setBudget] = useState("");
  const [includeNodes, setIncludeNodes] = useState(true);
  const [includeItems, setIncludeItems] = useState(true);
  const [includeGems, setIncludeGems] = useState(false);
  const [constraints, setConstraints] = useState<UpgradeConstraints>({ keepResistances: true, cappedResistances: false, keepBlock: false, simplePlaystyle: false });
  const [pricesText, setPricesText] = useState("");
  const [candidatesText, setCandidatesText] = useState("");
  const candidates = useMemo(() => parseCandidates(candidatesText), [candidatesText]);
  const [result, setResult] = useState<UpgradeRanking | null>(null);
  const [busyRanking, setBusyRanking] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [message, setMessage] = useState<string | null>(null);
  const rank = async () => {
    setBusyRanking(true);
    setError(null);
    setMessage(null);
    try {
      const prices: Record<string, number> = {};
      for (const line of pricesText.split(/\n/)) {
        const match = /^\s*(.+?)\s*=\s*(\d+(?:\.\d+)?)\s*$/.exec(line);
        if (match) prices[match[1]] = Number(match[2]);
      }
      setResult(await api.plannerUpgrades({
        stat, budget: budget ? Number(budget) : undefined, includeNodes, includeItems, includeGems, constraints,
        prices: Object.keys(prices).length ? prices : undefined,
        candidates: candidates.length ? candidates : undefined,
      }));
    } catch (e) {
      setError(errorText(e));
    } finally {
      setBusyRanking(false);
    }
  };
  const apply = async (row: UpgradeRanking["rows"][number]) => {
    setMessage(null);
    if (row.kind === "node" && row.id !== undefined) {
      if (await onChange(() => api.editTree("alloc", row.id!))) setMessage(`Allocated ${row.name}.`);
    } else if (row.kind === "item" && row.ref) {
      if (await onChange(() => api.equipItem(row.ref!, typeof row.slot === "string" ? row.slot : null))) setMessage(`Equipped ${row.name} in ${row.slot}.`);
    } else if (row.kind === "gem" && row.group !== undefined && row.gemId) {
      if (await onChange(() => api.setGem(row.group!, Number(row.slot), row.gemId!))) setMessage(`Gem change requested for ${row.name}.`);
    }
  };
  const toggle = (key: keyof UpgradeConstraints) => setConstraints((now) => ({ ...now, [key]: !now[key] }));
  return (
    <div className="pl-tab">
      <div className="pl-form">
        <label>Stat <select value={stat} onChange={(e) => setStat(e.target.value)}>{STATS.map((each) => <option key={each}>{each}</option>)}</select></label>
        <label>Budget <input type="number" min="0" value={budget} onChange={(e) => setBudget(e.target.value)} placeholder="none" /></label>
        <div className="pl-checks">
          <label><input type="checkbox" checked={includeNodes} onChange={(e) => setIncludeNodes(e.target.checked)} /> Passive nodes</label>
          <label><input type="checkbox" checked={includeItems} onChange={(e) => setIncludeItems(e.target.checked)} /> Stash items</label>
          <label><input type="checkbox" checked={includeGems} onChange={(e) => setIncludeGems(e.target.checked)} /> Gem sockets</label>
          <label><input type="checkbox" checked={!!constraints.keepResistances} onChange={() => toggle("keepResistances")} /> Keep resistances</label>
          <label><input type="checkbox" checked={!!constraints.cappedResistances} onChange={() => toggle("cappedResistances")} /> Resistances capped</label>
          <label><input type="checkbox" checked={!!constraints.keepBlock} onChange={() => toggle("keepBlock")} /> Keep block</label>
          <label><input type="checkbox" checked={!!constraints.keepLife} onChange={() => toggle("keepLife")} /> Keep life</label>
          <label><input type="checkbox" checked={!!constraints.simplePlaystyle} onChange={() => toggle("simplePlaystyle")} /> Simple playstyle</label>
        </div>
        <button className="btn gold" disabled={busyRanking || busy} onClick={rank}>{busyRanking ? "Ranking…" : "Rank upgrades"}</button>
      </div>
      <label className="pl-block">Item prices for the budget (one per line: item name or id:&lt;id&gt; = cost)
        <textarea rows={2} value={pricesText} onChange={(e) => setPricesText(e.target.value)} placeholder="Planned Band, Gold Ring = 10" />
      </label>
      <label className="pl-block">Priced item candidates (optional; paste one or more items, with optional price: 10 and slot: Ring 1 lines)
        <textarea rows={5} value={candidatesText} onChange={(e) => setCandidatesText(e.target.value)} placeholder={"Rarity: RARE\nSapphire Ring\n...\nprice: 10\nslot: Ring 1"} />
        <span className="pl-muted">{candidates.length} item candidate{candidates.length === 1 ? "" : "s"} parsed</span>
      </label>
      {error && <p className="bad">{error}</p>}
      {message && <p className="pl-ok">{message}</p>}
      {result && (
        <>
          <p className="pl-muted">Base {result.stat}: {num(result.base)} · {result.rows.length} changes</p>
          <table className="pl-table">
            <thead><tr><th>#</th><th>Change</th><th>Gain</th><th>Cost</th><th>Gain / cost</th><th></th></tr></thead>
            <tbody>
              {result.rows.map((row, index) => (
                <tr key={`${row.kind}:${row.name}:${row.id ?? row.slot ?? ""}:${index}`} className={row.eligible ? "" : "blocked"}>
                  <td>{index + 1}</td>
                  <td>
                    <strong>{row.name}</strong>
                    <div className="pl-muted">
                      {row.kind}{row.slot ? ` · ${row.slot}` : ""}{row.points ? ` · ${row.points} pts` : ""}
                      {!row.costKnown && " · price unknown"}
                    </div>
                    {row.reasons && row.reasons.length > 0 && <div className="bad">{row.reasons.join("; ")}</div>}
                    {row.warnings && row.warnings.length > 0 && <div className="pl-muted">{row.warnings.join("; ")}</div>}
                  </td>
                  <td>{signed(row.benefit, 2)}</td>
                  <td>{row.costKnown ? num(row.cost) : "?"}</td>
                  <td>{!row.costKnown ? "cost unknown" : row.cost > 0 ? num(row.ratio, 2) : "free"}</td>
                  <td>{row.eligible && <button className="btn" disabled={busy || (row.kind === "gem" && row.group === undefined)} onClick={() => apply(row)}>Apply</button>}</td>
                </tr>
              ))}
            </tbody>
          </table>
          {result.rows.length === 0 && <p className="pl-muted">No upgrade passed the limits.</p>}
        </>
      )}
      <p className="pl-muted">Prices come from the request; items in the stash without a price are shown with cost unknown. The Trade tab can turn listings with prices into candidates.</p>
    </div>
  );
}

function SetupsTab({ buildKey, revision, busy, onChange }: { buildKey: number; revision: number; busy: boolean; onChange: Props["onChange"] }) {
  const [list, setList] = useState<SetupsList | null>(null);
  const [name, setName] = useState("current");
  const [from, setFrom] = useState("");
  const [error, setError] = useState<string | null>(null);
  const load = useCallback(() => api.setupsList().then(setList, (e) => setError(errorText(e))), []);
  useEffect(() => { load(); }, [buildKey, revision, load]);
  const save = async () => {
    setError(null);
    if (await onChange(() => api.setupsSave(name.trim() || "current", from || null))) {
      load();
    }
  };
  const apply = async (target: string) => {
    setError(null);
    if (await onChange(() => api.setupsApply(target))) {
      load();
    }
  };
  const remove = async (target: string) => {
    setError(null);
    if (await onChange(() => api.setupsDelete(target))) load();
  };
  return (
    <div className="pl-tab">
      <div className="pl-form">
        <label>Name <input value={name} onChange={(e) => setName(e.target.value)} list="pl-setup-names" /></label>
        <datalist id="pl-setup-names">{["current", "cheap upgrade", "goal"].map((each) => <option key={each} value={each} />)}</datalist>
        <label>Copy from <select value={from} onChange={(e) => setFrom(e.target.value)}><option value="">This build now</option>{list?.setups.map((setup) => <option key={setup.name} value={setup.name}>{setup.name}</option>)}</select></label>
        <button className="btn gold" disabled={busy} onClick={save}>Save setup</button>
      </div>
      {error && <p className="bad">{error}</p>}
      <div className="pl-setups">
        {list?.setups.map((setup) => (
          <div key={setup.name} className={setup.active ? "pl-setup active" : "pl-setup"}>
            <div>
              <strong>{setup.name}</strong>{setup.active && <span className="pl-badge">active</span>}
              <div className="pl-muted">
                {Object.entries(setup.stats).filter(([, v]) => typeof v === "number").map(([k, v]) => `${k} ${num(v, 0)}`).join(" · ")}
              </div>
            </div>
            <div className="pl-row-btns">
              <button className="btn" disabled={busy} onClick={() => apply(setup.name)}>Switch</button>
              <button className="btn" disabled={busy} onClick={() => remove(setup.name)}>Delete</button>
            </div>
          </div>
        ))}
        {list && list.setups.length === 0 && <p className="pl-muted">No setups saved yet. Save "current", then switch to "cheap upgrade" or "goal" when you have built them.</p>}
      </div>
    </div>
  );
}

function TransitionTab({ busy, setups, onChange }: { busy: boolean; setups: SetupRow[]; onChange: Props["onChange"] }) {
  const [target, setTarget] = useState("");
  const [plan, setPlan] = useState<TransitionPlan | null>(null);
  const [busyNow, setBusyNow] = useState(false);
  const [error, setError] = useState<string | null>(null);
  useEffect(() => { if (!target && setups.length) setTarget(setups[0].name); }, [setups, target]);
  const make = async () => {
    if (!target) return;
    setBusyNow(true);
    setError(null);
    try {
      setPlan(await api.plannerTransition(target));
    } catch (e) {
      setError(errorText(e));
    } finally {
      setBusyNow(false);
    }
  };
  const apply = async () => {
    if (!target) return;
    if (await onChange(() => api.setupsApply(target))) setError(null);
  };
  return (
    <div className="pl-tab">
      <div className="pl-form">
        <label>Target setup <select value={target} onChange={(e) => setTarget(e.target.value)}><option value="">Choose…</option>{setups.map((setup) => <option key={setup.name} value={setup.name}>{setup.name}</option>)}</select></label>
        <button className="btn gold" disabled={!target || busyNow || busy} onClick={make}>Plan route</button>
        <button className="btn" disabled={!target || busy} onClick={apply}>Switch straight to target</button>
      </div>
      {error && <p className="bad">{error}</p>}
      {plan && (
        <>
          <p className="pl-muted">Level {plan.currentLevel} → {Math.max(plan.requiredLevel, plan.targetLevel)} (tree needs {plan.requiredLevel}) · {plan.steps.length} steps</p>
          <ol className="pl-steps">
            {plan.steps.map((step, index) => (
              <li key={index} className={`pl-step ${step.kind}`}>
                <span className="pl-kind">{step.kind}</span>
                <div>
                  <strong>{step.title}</strong>
                  {step.detail && <p>{step.detail}</p>}
                  {step.requires && step.requires.length > 0 && <div className="pl-muted">Needed first: {step.requires.join(", ")}</div>}
                </div>
              </li>
            ))}
          </ol>
        </>
      )}
    </div>
  );
}

function TradeTab({ sheet, revision, busy }: { sheet: Sheet; revision: number; busy: boolean }) {
  const itemSlots = useMemo(() => sheet.slots.filter((slot) => slot.item !== 0), [sheet]);
  const [slot, setSlot] = useState("");
  const [raw, setRaw] = useState("");
  const [league, setLeague] = useState("Standard");
  const [search, setSearch] = useState<TradeSearch | null>(null);
  const [listings, setListings] = useState("");
  const [sim, setSim] = useState<TradeSimulation | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [working, setWorking] = useState(false);
  useEffect(() => { setSearch(null); setSim(null); }, [revision]);
  const buildSearch = async () => {
    setWorking(true);
    setError(null);
    try {
      setSearch(await api.tradeBuild({ slot: slot || undefined, raw: raw.trim() || undefined, league, status: "online" }));
    } catch (e) {
      setError(errorText(e));
    } finally {
      setWorking(false);
    }
  };
  const simulate = async () => {
    setWorking(true);
    setError(null);
    try {
      setSim(await api.tradeSimulate({ slot: slot || search?.slot || undefined, listings, stat: "CombinedDPS", budget: undefined }));
    } catch (e) {
      setError(errorText(e));
    } finally {
      setWorking(false);
    }
  };
  return (
    <div className="pl-tab">
      <div className="pl-form">
        <label>Slot <select value={slot} onChange={(e) => setSlot(e.target.value)}><option value="">Infer from item</option>{itemSlots.map((each) => <option key={each.slot} value={each.slot}>{each.slot}</option>)}</select></label>
        <label>League <input value={league} onChange={(e) => setLeague(e.target.value)} /></label>
        <button className="btn gold" disabled={busy || working || (!slot && !raw.trim())} onClick={buildSearch}>Build search</button>
      </div>
      <label className="pl-block">Upgrade target item text (optional; otherwise the item in the slot)
        <textarea rows={4} value={raw} onChange={(e) => setRaw(e.target.value)} placeholder="Rarity: RARE\n..." />
      </label>
      {error && <p className="bad">{error}</p>}
      {search && (
        <div className="pl-result">
          <p><strong>{search.item.name}</strong> in {search.slot} · {search.category ?? search.rarity}</p>
          {search.url && <p><a href={search.url} target="_blank" rel="noreferrer">Open trade search</a> <button className="btn" onClick={() => navigator.clipboard?.writeText(search.url)}>Copy URL</button></p>}
          <ul className="pl-list compact">
            {search.filters.map((filter, index) => (
              <li key={index} className={filter.unsupported ? "blocked" : ""}>
                {filter.unsupported ? "No trade stat: " : ""}{filter.text}
                {filter.value && <span className="pl-muted"> {JSON.stringify(filter.value)}</span>}
              </li>
            ))}
          </ul>
          <details><summary>Query JSON</summary><pre>{JSON.stringify(search.query, null, 2)}</pre></details>
        </div>
      )}
      <div className="pl-divider" />
      <label className="pl-block">Paste trade listings (one or more items, with optional prices)
        <textarea rows={6} value={listings} onChange={(e) => setListings(e.target.value)} placeholder="Paste item text from the game or trade site…" />
      </label>
      <div className="pl-form"><button className="btn gold" disabled={busy || working || !listings.trim()} onClick={simulate}>Simulate listings</button></div>
      {sim && (
        <table className="pl-table">
          <thead><tr><th>Listing</th><th>Change ({sim.stat})</th><th>Price</th><th>Fits / limits</th></tr></thead>
          <tbody>
            {sim.rows.map((row) => (
              <tr key={row.index} className={row.ok === false || row.error ? "blocked" : ""}>
                <td><strong>{row.name ?? `Listing ${row.index}`}</strong><div className="pl-muted">{row.item?.base ?? ""}</div></td>
                <td>{row.error ? "—" : signed(row.delta, 2)}</td>
                <td>{row.price !== undefined ? `${row.price} ${row.currency ?? ""}` : "—"}</td>
                <td>{row.error ?? (row.ok ? (row.fits ? "Fits" : "Doesn't fit the slot") : (row.reasons?.join("; ") || "Fits"))}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}
      <p className="pl-muted">Simulations use PoB's own calculator with the pasted item in that slot; nothing is bought or changed.</p>
    </div>
  );
}

function CraftTab({ sheet, busy }: { sheet: Sheet; busy: boolean }) {
  const itemSlots = useMemo(() => sheet.slots.filter((slot) => slot.item !== 0), [sheet]);
  const [slot, setSlot] = useState("");
  const [raw, setRaw] = useState("");
  const [help, setHelp] = useState<CraftHelp | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [working, setWorking] = useState(false);
  const analyze = async () => {
    setWorking(true);
    setError(null);
    try {
      setHelp(await api.craftHelp({ slot: slot || undefined, raw: raw.trim() || undefined }));
    } catch (e) {
      setError(errorText(e));
    } finally {
      setWorking(false);
    }
  };
  return (
    <div className="pl-tab">
      <div className="pl-form">
        <label>Equipped slot <select value={slot} onChange={(e) => setSlot(e.target.value)}><option value="">Choose or paste text</option>{itemSlots.map((each) => <option key={each.slot} value={each.slot}>{each.slot}</option>)}</select></label>
        <button className="btn gold" disabled={busy || working || (!slot && !raw.trim())} onClick={analyze}>Analyze item</button>
      </div>
      <label className="pl-block">Or paste an item's text
        <textarea rows={4} value={raw} onChange={(e) => setRaw(e.target.value)} placeholder="Rarity: RARE\n..." />
      </label>
      {error && <p className="bad">{error}</p>}
      {help && (
        <div className="pl-result">
          <p><strong>{help.item.name}</strong> in {help.slot} · {help.analysis.rarity} {help.analysis.type} · ilvl {help.analysis.itemLevel ?? "?"} · quality {help.analysis.quality ?? 0}%</p>
          <p>Current {help.stat}: {num(help.value, 2)} · prefixes {help.analysis.prefixes}/{help.analysis.affixLimit / 2} · suffixes {help.analysis.suffixes}/{help.analysis.affixLimit / 2} · rune sockets {help.analysis.emptyRunes.length} empty</p>
          <ol className="pl-steps">
            {help.steps.map((step, index) => (
              <li key={index} className={`pl-step ${step.kind ?? ""}`}><div><strong>{step.step}</strong><p>{step.detail}</p></div></li>
            ))}
          </ol>
          {help.outcomes.runes.length > 0 && (
            <><h3>Rune outcomes</h3><table className="pl-table"><thead><tr><th>Socket</th><th>Rune</th><th>Gain</th><th>Lines</th></tr></thead><tbody>
              {help.outcomes.runes.map((outcome, index) => <tr key={index}><td>{outcome.socket}</td><td>{outcome.label ?? outcome.rune}</td><td>{signed(outcome.gain, 2)}</td><td className="pl-muted">{outcome.lines?.join(" / ")}</td></tr>)}
            </tbody></table></>
          )}
          {help.outcomes.affixes.length > 0 && (
            <><h3>Affix outcomes</h3><table className="pl-table"><thead><tr><th>Side</th><th>Affix</th><th>Gain</th><th>Lines</th></tr></thead><tbody>
              {help.outcomes.affixes.map((outcome, index) => <tr key={index}><td>{outcome.side}</td><td>{outcome.affix}</td><td>{signed(outcome.gain, 2)}</td><td className="pl-muted">{outcome.lines?.join(" / ")}</td></tr>)}
            </tbody></table></>
          )}
        </div>
      )}
    </div>
  );
}

function CompareTab({ busy }: { busy: boolean }) {
  const [references, setReferences] = useState("");
  const [stat, setStat] = useState("CombinedDPS");
  const [result, setResult] = useState<CompareResult | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [working, setWorking] = useState(false);
  const run = async () => {
    const refs = references.split(/\s*\n\s*/).map((line) => line.trim()).filter(Boolean);
    if (!refs.length) return;
    setWorking(true);
    setError(null);
    try {
      setResult(await api.compareBuilds(refs, stat));
    } catch (e) {
      setError(errorText(e));
    } finally {
      setWorking(false);
    }
  };
  return (
    <div className="pl-tab">
      <label className="pl-block">poe.ninja / pobb.in / Maxroll links or build codes, one per line
        <textarea rows={4} value={references} onChange={(e) => setReferences(e.target.value)} placeholder="https://poe.ninja/poe2/builds/..." />
      </label>
      <div className="pl-form">
        <label>Stat <select value={stat} onChange={(e) => setStat(e.target.value)}>{STATS.map((each) => <option key={each}>{each}</option>)}</select></label>
        <button className="btn gold" disabled={busy || working || !references.trim()} onClick={run}>{working ? "Comparing…" : "Compare"}</button>
      </div>
      {error && <p className="bad">{error}</p>}
      {result && (
        <div className="pl-result">
          <p className="pl-muted">{result.note} Yours: {num(result.yours.stats[result.stat])} {result.stat}.</p>
          {result.comparisons.map((comparison) => (
            <div key={comparison.source} className="pl-comparison">
              <h3>{comparison.name} <span className={comparison.gap >= 0 ? "pl-ok" : "bad"}>{signed(comparison.gap, 1)} {result.stat}</span></h3>
              <div className="pl-causes">
                {Object.entries(comparison.causes).map(([key, value]) => (
                  <div key={key} className="pl-cause"><span>{key}</span><strong>{signed(value, 1)}</strong><span className="pl-bar"><span style={{ width: `${Math.min(100, Math.abs(value) / Math.max(1, Math.abs(comparison.gap)) * 100)}%` }} /></span></div>
                ))}
              </div>
              <div className="pl-muted">Items: {comparison.diff.items.map((item) => `${item.slot}: ${item.yours ?? "—"} → ${item.theirs ?? "—"}`).join("; ") || "same"}</div>
              <div className="pl-muted">Tree: {comparison.diff.tree.yours} → {comparison.diff.tree.theirs} nodes (+{comparison.diff.tree.added.length} / -{comparison.diff.tree.removed.length})</div>
              <div className="pl-muted">Level: {comparison.diff.level.yours} → {comparison.diff.level.theirs} · Skills: {comparison.diff.skills.theirs.join(", ")}</div>
            </div>
          ))}
        </div>
      )}
    </div>
  );
}

function CharacterTab({ buildKey, revision, busy, onChange }: { buildKey: number; revision: number; busy: boolean; onChange: Props["onChange"] }) {
  const [info, setInfo] = useState<Record<string, unknown> | null>(null);
  const [name, setName] = useState("");
  const [realm, setRealm] = useState("poe2");
  const [pasted, setPasted] = useState("");
  const [preserve, setPreserve] = useState(true);
  const [message, setMessage] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [working, setWorking] = useState(false);
  const loadInfo = useCallback(() => api.characterInfo().then(setInfo, () => undefined), []);
  useEffect(() => { loadInfo(); }, [buildKey, revision, loadInfo]);
  useEffect(() => { const linked = info?.name; if (linked && !name) setName(String(linked)); if (info?.realm) setRealm(String(info.realm)); }, [info, name]);
  const refresh = async () => {
    if (!name.trim()) return;
    setWorking(true);
    setError(null);
    setMessage(null);
    try {
      const character = await api.characterFetch(name.trim(), realm);
      setMessage("Character downloaded; applying…");
      if (await onChange(() => api.characterApply(character, preserve, realm))) {
        setMessage("Refreshed from the character. Planned changes since the last refresh were kept.");
        loadInfo();
      }
    } catch (e) {
      setError(errorText(e));
    } finally {
      setWorking(false);
    }
  };
  const applyPasted = async () => {
    setWorking(true);
    setError(null);
    setMessage(null);
    try {
      const parsed = JSON.parse(pasted);
      if (await onChange(() => api.characterApply(parsed, preserve, realm))) {
        setMessage("Applied the pasted character JSON. Planned changes since the last refresh were kept.");
        setPasted("");
        loadInfo();
      }
    } catch (e) {
      setError(errorText(e));
    } finally {
      setWorking(false);
    }
  };
  return (
    <div className="pl-tab">
      <p className="pl-muted">Use Log in in the top bar to authorize your Path of Exile account, then refresh. The first refresh records the character as the base. Later refreshes pull new gear, gems and passives and reapply changes you made since (items, passives, gem shapes and rolls, configuration, level).</p>
      {info && typeof info.linked !== "undefined" && (
        <p className="pl-muted">{info.linked ? `Linked base: ${String(info.name ?? "")} (${String(info.realm ?? "")} ${String(info.league ?? "")}), ${String(info.items ?? 0)} items, ${String(info.nodes ?? 0)} nodes` : "No character base stored in this build yet."}</p>
      )}
      <div className="pl-form">
        <label>Character <input value={name} onChange={(e) => setName(e.target.value)} placeholder="CharacterName" /></label>
        <label>Realm <select value={realm} onChange={(e) => setRealm(e.target.value)}><option value="poe2">PoE 2</option><option value="pc">PC</option><option value="sony">PS4</option><option value="xbox">Xbox</option></select></label>
        <label><input type="checkbox" checked={preserve} onChange={(e) => setPreserve(e.target.checked)} /> Keep planned changes</label>
        <button className="btn gold" disabled={busy || working || !name.trim()} onClick={refresh}>{working ? "Working…" : "Refresh from character"}</button>
      </div>
      {error && <p className="bad">{error}</p>}
      {message && <p className="pl-ok">{message}</p>}
      <label className="pl-block">Or paste character JSON (from the game's character API / PoB import)
        <textarea rows={5} value={pasted} onChange={(e) => setPasted(e.target.value)} placeholder='{"character": …}' />
      </label>
      <div className="pl-form"><button className="btn" disabled={busy || working || !pasted.trim()} onClick={applyPasted}>Apply pasted character</button></div>
    </div>
  );
}

function CombatTab({ buildKey, revision, busy, onChange }: { buildKey: number; revision: number; busy: boolean; onChange: Props["onChange"] }) {
  const [info, setInfo] = useState<CombatInfo | null>(null);
  const [preset, setPreset] = useState("current");
  const [overrides, setOverrides] = useState("{}");
  const [message, setMessage] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const load = useCallback(() => api.combatGet().then((next) => {
    setInfo(next);
    setPreset(next.profile.preset);
    setOverrides(JSON.stringify(next.profile.overrides, null, 2));
  }, (e) => setError(errorText(e))), []);
  useEffect(() => { load(); }, [buildKey, revision, load]);
  const apply = async () => {
    setError(null);
    setMessage(null);
    let parsed: Record<string, boolean | number | string>;
    try {
      parsed = JSON.parse(overrides || "{}");
    } catch (e) {
      setError("Overrides are JSON: " + errorText(e));
      return;
    }
    if (await onChange(() => api.combatSet({ preset, overrides: parsed }))) {
      setMessage("Combat settings saved. Tree, gem and item rankings use them.");
      load();
    }
  };
  const chosen = info?.presets.find((entry) => entry.id === preset);
  return (
    <div className="pl-tab">
      <p className="pl-muted">One mapping/boss profile for node power, gem rankings and unique comparisons. The Config pane's uptimes are averaged into every ranking too.</p>
      <div className="pl-form">
        <label>Profile <select value={preset} onChange={(e) => setPreset(e.target.value)}>{info?.presets.map((entry) => <option key={entry.id} value={entry.id}>{entry.label}</option>)}</select></label>
        <button className="btn gold" disabled={busy} onClick={apply}>Save profile</button>
      </div>
      {chosen && <p className="pl-muted">{chosen.detail}</p>}
      <label className="pl-block">Configuration overrides (JSON object of option name to value)
        <textarea rows={4} value={overrides} onChange={(e) => setOverrides(e.target.value)} placeholder='{"enemyIsBoss":"Pinnacle"}' />
      </label>
      {info && <p className="pl-muted">{info.active ? `Active: ${info.states} ranking state${info.states === 1 ? "" : "s"}.` : "Current configuration; no extra ranking states."} Uptimes on {info.uptimes.length} option{info.uptimes.length === 1 ? "" : "s"} (at most {info.maxStates} states for rankings).</p>}
      {error && <p className="bad">{error}</p>}
      {message && <p className="pl-ok">{message}</p>}
    </div>
  );
}

function AssistantTab() {
  const [info, setInfo] = useState<AssistantInfo | null>(null);
  const [error, setError] = useState<string | null>(null);
  useEffect(() => { api.assistantInfo().then(setInfo, (e) => setError(errorText(e))); }, []);
  return (
    <div className="pl-tab">
      <p className="pl-muted">A local-only HTTP/MCP server on 127.0.0.1 lets an assistant inspect the open build, discover tools/metrics/game data, pull your latest Path of Exile 2 character read-only, and explore changes on isolated scratch engines without editing build XML. Most tools are read-only or isolated; two write tools change the open build through ordinary editing commands with undo: <code>apply_changes</code> and <code>save_setup</code>. Tools are independent: no investigation order, stage or quota is imposed.</p>
      {error && <p className="bad">{error}</p>}
      {info && (
        <>
          <p><strong>{info.running ? "Running" : "Not running"}</strong>{info.url && <> at <code>{info.url}</code></>}</p>
          {info.mcp && <p>MCP endpoint: <code>{info.mcp}</code></p>}
          {info.build && <p>Open build JSON: <code>GET {info.build}</code> · Experiments: <code>POST {info.experiment}</code>{info.cancel && <> · Cancel: <code>POST {info.cancel}</code></>}</p>}
          {info.workspace && (
            <p>
              Workspace file: <code>{info.workspace.path}</code>{info.workspace.exists ? "" : " (not created yet)"} · {info.workspace.snapshots} snapshot{info.workspace.snapshots === 1 ? "" : "s"} · {info.workspace.experiments} experiment{info.workspace.experiments === 1 ? "" : "s"} · {info.workspace.prices} price{info.workspace.prices === 1 ? "" : "s"} · {info.workspace.craftOutcomes} craft outcome{info.workspace.craftOutcomes === 1 ? "" : "s"} · {info.workspace.notes} note{info.workspace.notes === 1 ? "" : "s"} · {info.workspace.comparisons} comparison{info.workspace.comparisons === 1 ? "" : "s"}. Records stay outside PoB build XML and survive restarts.
              {info.workspace.error && <span className="bad"> {info.workspace.error}</span>}
            </p>
          )}
          <h3>What it does</h3>
          <ul className="pl-list compact">
            <li><strong>Inspect and discover:</strong> <code>get_capabilities</code> (compact tool summaries, metrics, provenance and engine command summaries; full schemas omitted by default), <code>get_schema</code> (retrieve individual assistant tool input schemas and engine command schemas on demand), <code>get_build</code>, <code>get_checks</code>, <code>get_metrics</code>, <code>explain_stat</code>, <code>search_game_data</code>, <code>get_combat_settings</code>, <code>get_owned_resources</code>.</li>
            <li><strong>Experiments and records:</strong> immutable snapshots (<code>create_snapshot</code>, <code>release_snapshot</code> retaining baseline/target XML and explaining dependencies), isolated evaluations (<code>evaluate_changes</code>/<code>experiment</code>, <code>evaluate_many</code>, <code>compare_snapshots</code>) with authoritative selected metrics, per-operation results and scenario/version metadata, and stored records (<code>list_experiments</code>, <code>get_experiment</code>, <code>present_comparison</code>). Presentation recalculates missing snapshot/comparison metrics on demand and keeps historical values/versions separate from the executing revision. Baseline and comparison-target XML is retained independently of snapshot lifetime; release explains dependencies and refuses unreproducible ones.</li>
            <li><strong>Provenance and work control:</strong> snapshots and experiments record executing engine, game/data versions, fork version/revision, Lua checkout revision, dirty status/files and dirty content/diff/artifact digests plus the host executable manifest and digest (SHA-256); missing Git, packaged builds or unreadable host artifacts report unknown provenance, never clean, and baseline identity stays separate from the executing identity. Cooperative cancellation (<code>cancel_work</code> or <code>POST /cancel</code>) polls a per-request cancel file in long Lua searches via <code>Work.lua</code>, returning partial/cancelled/timedOut/stopReason/coverage between recalc/sample boundaries (not inside a single PoB recalc, and some non-owned modules cancel only at handler boundaries) while restoring build state. <code>evaluate_many</code> accepts optional <code>workers</code> (default 1, bounded by available scratch engines/cores, started on demand and stopped after idle); complete successful evaluations reuse a bounded 64-entry in-memory cache keyed by baseline/settings/operations/outputs/provenance with <code>cached</code>/<code>reuse</code> metadata (lost on restart, invalidated by key changes); worker speedup is modest under in-process contention.</li>
            <li><strong>Rankings and constraints:</strong> <code>rank_candidates</code>, <code>rank_upgrades</code>, <code>transition_plan</code> and listing simulation (<code>simulate_listings</code>). Rankings, listing simulation and analysis search/replay check constraints in each combat/uptime state, return per-state <code>stateConstraints</code>, and accept <code>constraintAggregation</code>: <code>all</code> (default, every state must pass), <code>average</code> or <code>any</code>; objective values report their <code>valueAggregation</code> (weighted average or configured state) separately from constraint satisfaction. Typed budgets/prices and observed conversion-rate provenance report currency-aware affordability; unknown affordability stays distinct from proven over-budget, and hidden per-state losses keep their values/failures.</li>
            <li><strong>Supplied replacements:</strong> evaluations accept complete supplied items, combinations of item/tree/gem/config changes and replayable operation packages (<code>analysis.replay</code>), checking base/level restrictions, affix capacity, lost current stats, requirements and costs from known prices/observed conversions while reporting unknown costs/availability. Candidate generation, repair choice and acquisition strategy stay with the caller; there is no automatic replacement/repair generator or recommendation layer.</li>
            <li><strong>Crafting:</strong> <code>inspect_item</code>, <code>get_crafting_actions</code>, <code>simulate_craft</code>, <code>get_craft_transitions</code>, <code>quote_crafting_route</code> and supplied action-sequence evaluation expose a versioned action catalogue: deterministic quality target edits, rune socketing, Anoint, catalyst/socket property edits and unique runeforging base transforms are verified from repo data; basic currency orbs (transmute, alter, augment, regal, exalt, chaos, annul), fracture, sanctify, desecration, distilled-emotion jewel enchanting and add-affix simulation use cited game item text/data with spawn-weight or uniform model odds, <em>not</em> verified in-game odds; essence actions remain hypothetical experiments; corruption remains unsupported with its missing outcome evidence. Supplied sequences report rule status/coverage, probability bounds, cost statistics, omission scoped per state/action distribution, spend distributions/attempts, sampling error and separate resale/salvage estimates; spend DP truncates at maxSpendStates/attempt caps with tail mass reported separately. Lightweight quotes validate caller-supplied route steps, price bases/materials with typed prices and observed rates, report one-attempt and specified-attempt total costs, compare total cost with a supplied buy price only when comparable (otherwise <code>comparable=false</code>, <code>cheaper=null</code> with reasons), and evaluate supplied outcome items through PoB with values/deltas/status; they report no success probabilities, expected cost per success, percentiles, spend distributions or expected-success estimates, keep unknown prices/quantities unknown, and state that N attempts only cost N attempts and guarantee no outcome. Item status keeps proven invalidity distinct from uncertainty and checks reachability from a stated starting state; pasted/listing item text can be reconciled with predicted states, keeping observed changes separate from predicted ones. Conditional plan languages, policy search and automatic strategy selection are not provided.</li>
            <li><strong>Trade, prices and market:</strong> build/edit trade queries (<code>build_trade_query</code>/<code>build_trade_search</code>), <code>search_trade</code>, <code>fetch_listings</code>, <code>simulate_listings</code>, <code>get_market_prices</code>. Pasted/cached data works offline; live requests use only HTTPS on official hosts (<code>pathofexile.com</code>, <code>poe.ninja</code>; loopback only in tests). Market prices include a league-aware poe.ninja exchange adapter (active-league verification on by default; <code>verifyLeague</code>), legacy <code>currencyoverview</code>/<code>itemoverview</code> feed adaptation and generic caller-supplied HTTPS sources; provider prices are estimates where noted. Fetched trade listings report observed orderbook depth (fetched listings per price/currency); provider feeds without depth leave it null. Caller auth headers/tokens or the saved PoE login can authenticate; secrets are redacted from diagnostics and errors, and saved OAuth tokens refresh/rotate back to Settings.xml when possible. Rate-limit state is coordinated in-process and persisted across restarts, with structured retry timing, partial results and resumable pagination. Unknown prices stay unknown and conversions require explicit observed rates.</li>
            <li><strong>Combos and rotations:</strong> <code>simulate_encounter</code> evaluates a caller-supplied action sequence/rotation with supported action timing, cooldowns/charges, trigger order (deterministic priority/index tie-break), resource use/recovery, per-target heavy-stun buildup/decay from PoB and game constants, Glory generation constants/events, Chariot travel/banner events, optional Squire schedule expansion and PoB-mitigated typed incoming hits, reusing PoB calculations for relevant states and keeping validated rules/evidence separate from approximate totals. Overlapping sustained/action windows are rejected in executable evaluation and discrete single-cast costs are charged upfront. Enemy AI/movement, general stuns/CC, stacking, boss phases and full Glory pool cap remain unmodeled; unsupported interactions are not presented as validated. There is no automatic rotation search or recommendation.</li>
            <li><strong>Apply safely:</strong> <code>apply_changes</code> runs its baseline staleness check, edits, journal edit-sequence/epoch tracking and rollback under one session lock; for a recorded experiment/alternative it applies only successfully evaluated operations and reports skipped/failed ones. Stale baselines are refused unless <code>allowStale</code>/<code>force</code> is set; exact baseline identity distinguishes parts parentage from the evaluated baseline. A transactional journal checkpoint with rollback preflights restoration before mutating and restores visible state, active sets, settings, setup metadata and preexisting undo/redo histories across the pool engines. <code>save_setup</code> stores a named setup inside the build.</li>
            <li><strong>CLI:</strong> <code>pob-engine tool [--url URL] [--offline] [--list] [--json] &lt;name&gt; [&lt;json args&gt;]</code> calls Rust-owned assistant tools, workspace records and market adapters through the running app's local HTTP/MCP endpoint (<code>--url</code> or <code>PATH_OF_SLOP_ASSISTANT_URL</code>, loopback HTTP only) or, with <code>--offline</code>, runs workspace inspection/release and market/owned-resource tools directly against the same workspace file without the app server. Engine-backed tools still need the running app; <code>pob-engine ask</code> remains a Lua-engine command tool.</li>
          </ul>
          <h3>Tools ({info.tools.length})</h3>
          <ul className="pl-list compact">{info.tools.map((tool) => <li key={tool}><code>{tool}</code></li>)}</ul>
          <h3>Examples</h3>
          <p className="pl-muted">Read the open build: <code>{`curl ${info.build ?? "http://127.0.0.1:<port>/build"}`}</code></p>
          <p className="pl-muted">Run an isolated experiment (<code>Content-Type: application/json</code> is required for POST bodies): <code>{`curl -X POST ${info.experiment ?? "http://127.0.0.1:<port>/experiment"} -H 'Content-Type: application/json' -d '{"operations":[{"cmd":"tree.alloc","id":123}]}'`}</code></p>
          {info.mcp && <p className="pl-muted">List MCP tools: <code>{`curl -X POST ${info.mcp} -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'`}</code></p>}
        </>
      )}
    </div>
  );
}

export function Planner({ buildKey, revision, busy, summary, sheet, onChange, onClose }: Props) {
  const [tab, setTab] = useState<Tab>("checks");
  const [setups, setSetups] = useState<SetupRow[]>([]);
  const loadSetups = useCallback(() => api.setupsList().then((list) => setSetups(list.setups), () => undefined), []);
  useEffect(() => { loadSetups(); }, [buildKey, revision, loadSetups]);
  return (
    <div className="planner-scrim" onPointerDown={(event) => event.target === event.currentTarget && onClose()}>
      <section className="planner" role="dialog" aria-label="Planner">
        <header className="pl-head">
          <div className="pl-tabs" role="tablist">
            {TABS.map(([id, label]) => (
              <button key={id} role="tab" aria-selected={tab === id} className={tab === id ? "pl-tab-btn on" : "pl-tab-btn"} onClick={() => setTab(id)}>{label}</button>
            ))}
          </div>
          <button className="btn" onClick={onClose} aria-label="Close planner">✕</button>
        </header>
        <div className="pl-build"><strong>{summary.name}</strong> · {summary.className} · level {summary.level}</div>
        <div className="pl-body">
          {tab === "checks" && <ChecksTab buildKey={buildKey} revision={revision} />}
          {tab === "upgrades" && <UpgradesTab busy={busy} onChange={onChange} />}
          {tab === "setups" && <SetupsTab buildKey={buildKey} revision={revision} busy={busy} onChange={onChange} />}
          {tab === "transition" && <TransitionTab busy={busy} setups={setups} onChange={onChange} />}
          {tab === "trade" && <TradeTab sheet={sheet} revision={revision} busy={busy} />}
          {tab === "craft" && <CraftTab sheet={sheet} busy={busy} />}
          {tab === "compare" && <CompareTab busy={busy} />}
          {tab === "character" && <CharacterTab buildKey={buildKey} revision={revision} busy={busy} onChange={onChange} />}
          {tab === "combat" && <CombatTab buildKey={buildKey} revision={revision} busy={busy} onChange={onChange} />}
          {tab === "assistant" && <AssistantTab />}
        </div>
      </section>
    </div>
  );
}
