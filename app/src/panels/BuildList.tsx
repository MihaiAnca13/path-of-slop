import { useRef, useState, type ReactNode } from "react";
import type { EngineStatus } from "../api";
import * as format from "../format";

interface Props {
  status: EngineStatus;
  /** The build manager: the builds and folders (panels/buildmanager/BuildManager). */
  list: ReactNode;
  disabled: boolean;
  onPickFile(): void;
  onImport(code: string): void;
  onRefresh(): void;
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

export function BuildList({ status, list, disabled, onPickFile, onImport, onRefresh }: Props) {
  return (
    <aside className="sidebar">
      <div className="sidebar-head">
        <h2>Builds</h2>
        <button className="ghost" onClick={onRefresh} title="Look for builds again" aria-label="Refresh the list of builds">↻</button>
      </div>
      {list}

      <div className="sidebar-actions">
        <button onClick={onPickFile} disabled={disabled}>Open file…</button>
        <ImportDialog onImport={onImport} />
      </div>
      <EngineLine status={status} />
    </aside>
  );
}
