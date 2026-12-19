import { useState, useSyncExternalStore, type ReactNode } from "react";
import type { EngineStatus, Summary, TreeState } from "../api";
import { PANES, PANE_TITLE, type PaneId } from "./layout";
import { LayoutTabs } from "./LayoutTabs";
import { UpdateNotice } from "./UpdateNotice";
import { currentLook, setLook, subscribe } from "./layouts";

/** Which window is shown under the top bar: the new panes, or PoB's own window (pob/PobView.tsx). */
export type Ui = "new" | "pob";

interface LayoutProps {
  /** The panes that are in the workspace. */
  open: ReadonlySet<PaneId>;
  onToggle(pane: PaneId): void;
  onReset(): void;
}

/** Which panes are shown: the way back for one that was closed. */
function LayoutMenu({ open, onToggle, onReset }: LayoutProps) {
  const [shown, setShown] = useState(false);
  return (
    <div className="topbar-menu">
      <button className={shown ? "btn on" : "btn"} aria-expanded={shown} onClick={() => setShown(!shown)} title="Show or hide panes, or go back to the arrangement the app comes with">Layout</button>
      {shown && (
        <>
          <div className="scrim" onClick={() => setShown(false)} />
          <div className="menu-pop" role="menu">
            {PANES.map((pane) => (
              <button key={pane} role="menuitemcheckbox" aria-checked={open.has(pane)} onClick={() => onToggle(pane)}>
                <span className="menu-check">{open.has(pane) ? "✓" : ""}</span>
                {PANE_TITLE[pane]}
              </button>
            ))}
            <hr />
            <button
              role="menuitem"
              onClick={() => {
                setShown(false);
                onReset();
              }}
            >
              <span className="menu-check" />
              Reset layout
            </button>
          </div>
        </>
      )}
    </div>
  );
}

/** One choice for the whole window: the game's pictures, or PoB's plain lists (Skills and Gear). */
function LookSwitch() {
  const look = useSyncExternalStore(subscribe, currentLook);
  return (
    <div className="look-switch" role="group" aria-label="Look of the window">
      <button className={look === "pictures" ? "btn on" : "btn"} aria-pressed={look === "pictures"} onClick={() => setLook("pictures")} title="Skills and Gear with the game's pictures">Game look</button>
      <button className={look === "list" ? "btn on" : "btn"} aria-pressed={look === "list"} onClick={() => setLook("list")} title="Skills and Gear as PoB's plain lists">PoB look</button>
    </div>
  );
}

interface Props {
  status: EngineStatus;
  name: string | null;
  summary: Summary | null;
  state: TreeState | null;
  editing: boolean;
  buildsOpen: boolean;
  /** The list of builds, shown under the Builds button while it is open. */
  builds: ReactNode;
  onBuilds(open: boolean): void;
  ui: Ui;
  onUi(ui: Ui): void;
  /** The workspace's panes; null while no build is open or PoB's window is shown. */
  layout: LayoutProps | null;
  onUndo(): void;
  onRedo(): void;
  onReset(): void;
  onSave(): void;
  loggedIn: boolean;
  accountName: string | null;
  loggingIn: boolean;
  loggingOut: boolean;
  onLogin(): void;
  onLogout(): void;
  /** The open build's class, ascendancy and level, to change (panels/buildmanager/CharacterBar). */
  character?: ReactNode;
  /** Opens the Planner: checks, upgrades, setups, trade, crafting, comparisons and assistant access. */
  onPlanner?(): void;
  /** PoB's Save: to the build's file, or asking for a name and a folder. */
  onSaveFile?(): void;
}

/** The bar across the top: which build is open, and what was done to it. */
export function TopBar({ status, name, summary, state, editing, buildsOpen, builds, onBuilds, loggedIn, accountName, loggingIn, loggingOut, onLogin, onLogout, layout, onUndo, onRedo, onReset, onSave, character, onPlanner, onSaveFile, ui, onUi }: Props) {
  const engines = status.state === "ready" ? (status.growing ? `Starting engines… ${status.engines} of ${status.capacity}` : `${status.engines} ${status.engines === 1 ? "engine" : "engines"} · PoB ${status.pobVersion ?? "?"}`) : status.state === "failed" ? "Engines failed" : "Starting engines…";
  return (
    <header className="topbar">
      <div className="topbar-builds">
        <button className={buildsOpen ? "btn on" : "btn"} aria-expanded={buildsOpen} onClick={() => onBuilds(!buildsOpen)}>Builds</button>
        {buildsOpen && (
          <>
            <div className="scrim" onClick={() => onBuilds(false)} />
            <div className="builds-pop">{builds}</div>
          </>
        )}
      </div>
      {loggedIn ? (
        <>
          <span className="topbar-user" title="Path of Exile account">Hi, {accountName ?? "Exile"}</span>
          <button className="btn" disabled={loggingOut} onClick={onLogout} title="Log out of Path of Exile">{loggingOut ? "Logging out…" : "Log out"}</button>
        </>
      ) : (
        <button className="btn" disabled={loggingIn} onClick={onLogin} title="Log in to your Path of Exile account in the browser (read-only) to pull your characters">
          {loggingIn ? "Waiting for login…" : "Log in"}
        </button>
      )}
      <div className="topbar-build">
        {name && summary ? (
          <>
            <strong>{name}</strong>
            {character ?? <span>{[summary.className, summary.ascendancy !== "None" ? summary.ascendancy : null, `level ${summary.level}`].filter(Boolean).join(" · ")}</span>}
          </>
        ) : (
          <span>No build open</span>
        )}
      </div>
      <div className="segments ui-toggle" role="group" aria-label="Window">
        <button className={ui === "new" ? "on" : ""} aria-pressed={ui === "new"} onClick={() => onUi("new")} title="The new panes">New UI</button>
        <button className={ui === "pob" ? "on" : ""} aria-pressed={ui === "pob"} onClick={() => onUi("pob")} title="Path of Building's own window, as PoB draws it">PoB UI</button>
      </div>
      {layout && <LayoutTabs />}
      {layout && <LookSwitch />}
      <div className="topbar-actions">
        {onPlanner && <button className="btn" disabled={!name} onClick={onPlanner} title="Checks, upgrades, saved setups, trade, crafting, comparisons and assistant access">Planner</button>}
        <UpdateNotice />
        {layout && <LayoutMenu {...layout} />}
        <button className="btn" disabled={!state?.canUndo || editing} onClick={onUndo} title="Undo (Ctrl+Z)">Undo</button>
        <button className="btn" disabled={!state?.canRedo || editing} onClick={onRedo} title="Redo (Ctrl+Y)">Redo</button>
        <button className="btn" disabled={!name || editing} onClick={onReset} title="Back to the build as it was opened">Reset</button>
        {onSaveFile && <button className="btn gold" disabled={!name} onClick={onSaveFile} title="Write the build, with your changes, to its file, or for a new build to one you name (Ctrl+S)">Save</button>}
        <button className="btn gold" disabled={!name} onClick={onSave} title="Write the build, with your changes, to a file PoB can open">Save as…</button>
        <span className={status.state === "failed" ? "engines bad" : "engines"} title={status.error ?? status.pobRoot ?? ""}>
          <span className={status.growing ? "dot starting" : `dot ${status.state}`} />{engines}
        </span>
      </div>
    </header>
  );
}
