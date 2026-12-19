import { useCallback, useEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import "./updatenotice.css";

// The window's updater (app/src-tauri/src/updater.rs). It checks once at start and then once a day, only while the
// "check by itself" setting is on, tells the player quietly, and downloads only after a click.

interface Available {
  version: string;
  tag: string;
  notesUrl: string;
  size: number;
}

interface Info {
  current: string;
  unsupported: string | null;
  checks: boolean;
  ready: Available | null;
  report: { ok: boolean; version: string; message: string } | null;
}

type Phase = "idle" | "downloading" | "ready" | "confirm" | "restarting";

const DAY = 24 * 60 * 60 * 1000;

function megabytes(bytes: number): string {
  return `${Math.round(bytes / 1048576)} MB`;
}

/** The update notice in the top bar, and the small menu with the update setting. Shows nothing while there is nothing to say. */
export function UpdateNotice() {
  const [info, setInfo] = useState<Info | null>(null);
  const [found, setFound] = useState<Available | null>(null);
  const [phase, setPhase] = useState<Phase>("idle");
  const [done, setDone] = useState(0);
  const [error, setError] = useState<string | null>(null);
  const [message, setMessage] = useState<string | null>(null);
  const [menu, setMenu] = useState(false);
  const [dismissed, setDismissed] = useState<string | null>(null);
  const timer = useRef<number | undefined>(undefined);

  const check = useCallback(async (manual: boolean) => {
    setError(null);
    try {
      const update = await invoke<Available | null>("check_update", { manual });
      setFound(update);
      if (manual) setMessage(update ? null : "This is the newest version.");
    } catch (reason) {
      // A check that nobody asked for fails quietly: the network may be off
      if (manual) setError(String(reason));
    }
  }, []);

  // At start, and then once a day. A timer, not polling: nothing runs in between.
  const schedule = useCallback(() => {
    window.clearInterval(timer.current);
    void check(false);
    timer.current = window.setInterval(() => void check(false), DAY);
  }, [check]);

  useEffect(() => {
    let stop = false;
    invoke<Info>("update_info").then((loaded) => {
      if (stop) return;
      setInfo(loaded);
      if (loaded.ready) {
        setFound(loaded.ready);
        setPhase("ready");
      }
      if (loaded.report) {
        setMessage(loaded.report.ok ? `Updated to ${loaded.report.version}.` : `The update to ${loaded.report.version} failed, and ${loaded.current} is still running: ${loaded.report.message}`);
      }
      if (!loaded.unsupported && loaded.checks) schedule();
    });
    return () => {
      stop = true;
      window.clearInterval(timer.current);
    };
  }, [schedule]);

  useEffect(() => {
    const progress = listen<{ done: number; total: number }>("update-progress", (event) => setDone(event.payload.done));
    return () => void progress.then((off) => off());
  }, []);

  const setChecks = (enabled: boolean) => {
    window.clearInterval(timer.current);
    void invoke("set_update_checks", { enabled });
    setInfo((previous) => (previous ? { ...previous, checks: enabled } : previous));
    if (enabled) schedule();
  };

  const download = async () => {
    setError(null);
    setDone(0);
    setPhase("downloading");
    try {
      await invoke("download_update");
      setPhase("ready");
    } catch (reason) {
      setError(String(reason));
      setPhase("idle");
    }
  };

  const restart = async () => {
    setPhase("restarting");
    try {
      await invoke("restart_update");
    } catch (reason) {
      setError(String(reason));
      setPhase("ready");
    }
  };

  const showNotice = found && dismissed !== found.tag;
  return (
    <div className="update">
      {showNotice && phase === "idle" && (
        <span className="update-notice">
          Path of Slop {found.tag} is out
          <button className="link" onClick={() => void invoke("open_release_notes")}>Release notes</button>
          <button className="btn small" onClick={() => void download()} title={`Downloads ${megabytes(found.size)}, checks it, and swaps the folder when you restart`}>Update</button>
          <button className="link" onClick={() => setDismissed(found.tag)} title="Hide this until the next start">Not now</button>
        </span>
      )}
      {phase === "downloading" && found && (
        <span className="update-notice">Downloading {found.tag}: {found.size ? Math.min(100, Math.floor((done / found.size) * 100)) : 0}%</span>
      )}
      {phase === "ready" && found && (
        <span className="update-notice">
          {found.tag} is ready
          <button className="btn small gold" onClick={() => setPhase("confirm")}>Restart to update</button>
        </span>
      )}
      {phase === "confirm" && (
        <span className="update-notice">
          Unsaved changes to the open build are lost.
          <button className="btn small gold" onClick={() => void restart()}>Restart now</button>
          <button className="btn small" onClick={() => setPhase("ready")}>Cancel</button>
        </span>
      )}
      {phase === "restarting" && <span className="update-notice">Restarting…</span>}
      {error && <span className="update-notice bad" role="alert">{error}</span>}
      {message && !error && phase === "idle" && !showNotice && (
        <span className="update-notice">
          {message}
          <button className="link" onClick={() => setMessage(null)}>Dismiss</button>
        </span>
      )}
      {info && (
        <div className="topbar-menu">
          <button className={menu ? "update-version on" : "update-version"} aria-expanded={menu} onClick={() => setMenu(!menu)} title="Updates">
            v{info.current}
          </button>
          {menu && (
            <>
              <div className="scrim" onClick={() => setMenu(false)} />
              <div className="menu-pop" role="menu">
                {info.unsupported ? (
                  <span className="update-reason">{info.unsupported}</span>
                ) : (
                  <>
                    <button role="menuitem" onClick={() => { setMenu(false); void check(true); }}>
                      <span className="menu-check" />
                      Check for updates now
                    </button>
                    <button role="menuitemcheckbox" aria-checked={info.checks} onClick={() => setChecks(!info.checks)}>
                      <span className="menu-check">{info.checks ? "✓" : ""}</span>
                      Check for updates by itself
                    </button>
                  </>
                )}
              </div>
            </>
          )}
        </div>
      )}
    </div>
  );
}
