import { useEffect, useRef, useState, type ReactNode } from "react";
import { api, errorText, type CharacterRow, type EngineStatus } from "../api";
import * as format from "../format";

interface Props {
  status: EngineStatus;
  /** The build manager: the builds and folders (panels/buildmanager/BuildManager). */
  list: ReactNode;
  loggedIn: boolean;
  disabled: boolean;
  onPickFile(): void;
  onImport(code: string): void;
  onRefresh(): void;
  onGrab(name: string, realm: string): Promise<boolean>;
}

function ImportDialog({ onImport }: { onImport(code: string): void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [code, setCode] = useState("");
  return (
    <>
      <button onClick={() => dialog.current?.showModal()}>Paste code…</button>
      <dialog ref={dialog} className="dialog" onClose={() => setCode("")}>
        <form
          method="dialog"
          onSubmit={() => {
            if (code.trim()) onImport(code);
          }}
        >
          <h2>Open a build from its code or a link</h2>
          <p>Paste a Path of Building build code (the long text PoB gives under Import/Export Build → Generate), a build's XML, the text of a game build planner (.build) file, or a link to a build: pobb.in, pob.codes, poe.ninja, Maxroll and the other sites PoB imports from, or a build guide that links to one. A link is downloaded when you press Open.</p>
          <textarea value={code} onChange={(event) => setCode(event.target.value)} autoFocus spellCheck={false} placeholder="eNrtfVtz..." />
          <div className="dialog-actions">
            <button type="button" onClick={() => dialog.current?.close()}>Cancel</button>
            <button type="submit" className="primary" disabled={!code.trim()}>Open</button>
          </div>
        </form>
      </dialog>
    </>
  );
}

function EngineLine({ status }: { status: EngineStatus }) {
  if (status.state === "starting") {
    return <p className="engine"><span className="spinner" />Starting the engines…</p>;
  }
  if (status.state === "failed") {
    return <p className="engine bad" title={status.error ?? ""}>The engines didn't start: {status.error}</p>;
  }
  if (status.growing) {
    return <p className="engine"><span className="spinner" />Starting the engines for node power: {status.engines} of {status.capacity} running…</p>;
  }
  const more = status.capacity > status.engines ? `, ${status.capacity} for node power` : "";
  return (
    <p className="engine" title={status.pobRoot ?? ""}>
      <span className="dot" />
      {status.engines} {status.engines === 1 ? "engine" : "engines"}{more}{status.pinned ? ", one per core" : ""} · PoB {status.pobVersion ?? "?"} · up in {format.seconds(status.bootMs)}
    </p>
  );
}


function CharacterGrab({ loggedIn, disabled, onGrab }: { loggedIn: boolean; disabled: boolean; onGrab(name: string, realm: string): Promise<boolean> }) {
  const [characters, setCharacters] = useState<CharacterRow[] | null>(null);
  const [choice, setChoice] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [done, setDone] = useState<string | null>(null);
  useEffect(() => {
    if (!loggedIn) {
      setCharacters(null);
      setChoice("");
      setError(null);
      setDone(null);
    }
  }, [loggedIn]);
  const grab = async (row: CharacterRow) => {
    setBusy(true);
    setError(null);
    setDone(null);
    try {
      const ok = await onGrab(row.name, row.realm ?? "poe2");
      if (ok) setDone(`Grabbed ${row.name}.`);
    } catch (err) {
      setError(errorText(err));
    } finally {
      setBusy(false);
    }
  };
  const load = async () => {
    setBusy(true);
    setError(null);
    setDone(null);
    try {
      const list = await api.characterList("poe2");
      setCharacters(list.characters);
      if (list.characters.length === 0) {
        setChoice("");
        setError("No characters found on this account.");
        return;
      }
      const first = list.characters[0];
      setChoice(first.name);
      if (list.characters.length === 1) await grab(first);
    } catch (err) {
      setError(errorText(err));
    } finally {
      setBusy(false);
    }
  };
  if (!loggedIn) {
    return (
      <div className="sidebar-character">
        <h3>Character</h3>
        <button className="btn" disabled title="Log in first">Grab my character</button>
        <p className="hint">Log in in the top bar to grab your latest character.</p>
      </div>
    );
  }
  return (
    <div className="sidebar-character">
      <h3>Character</h3>
      {characters === null ? (
        <button className="btn" disabled={disabled || busy} onClick={() => void load()}>{busy ? "Loading…" : "Grab my character"}</button>
      ) : (
        <>
          <div className="grab-row">
            <select value={choice} onChange={(event) => setChoice(event.target.value)} aria-label="Character to grab">
              {characters.map((row) => <option key={row.name} value={row.name}>{`${row.name} · Lv ${row.level ?? "?"} ${row.class ?? ""}`}</option>)}
            </select>
            <button className="btn" disabled={disabled || busy || !choice} onClick={() => { const row = characters.find((entry) => entry.name === choice); if (row) void grab(row); }}>{busy ? "Grabbing…" : "Grab"}</button>
          </div>
          <button className="ghost grab-reload" disabled={disabled || busy} onClick={() => void load()}>Load my characters again</button>
        </>
      )}
      {error && <p className="bad">{error}</p>}
      {done && <p className="pl-ok">{done}</p>}
    </div>
  );
}

export function BuildList({ status, list, loggedIn, disabled, onPickFile, onImport, onRefresh, onGrab }: Props) {
  return (
    <aside className="sidebar">
      <div className="sidebar-head">
        <h2>Builds</h2>
        <button className="ghost" onClick={onRefresh} title="Look for builds again" aria-label="Refresh the list of builds">↻</button>
      </div>
      {list}
      <CharacterGrab loggedIn={loggedIn} disabled={disabled} onGrab={onGrab} />

      <div className="sidebar-actions">
        <button onClick={onPickFile} disabled={disabled}>Open file…</button>
        <ImportDialog onImport={onImport} />
      </div>
      <EngineLine status={status} />
    </aside>
  );
}
