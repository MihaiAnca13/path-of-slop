// PoB's own window for the open build, in place of the new panes while the top bar's toggle says "PoB UI". PoB's Lua
// draws it in engine 0 (src/Ext/Engine/Screen.lua). It shows PoB's look on purpose (AGENTS.md rule 6): it is for
// people who know PoB.

import { useEffect, useRef, useState } from "react";
import type { Edited } from "../api";
import { PobScreen } from "./screen";
import "./pob.css";

interface Props {
  /** Hidden, it asks for no frames and draws nothing. */
  shown: boolean;
  /** Goes up whenever the build changes; PoB's window draws it again. */
  revision: number;
  /** Input in PoB's window edited the build. */
  onEdited: (edited: Edited) => void;
  /** PoB's window asked for its build list. */
  onBuilds: () => void;
}

export function PobView({ shown, revision, onEdited, onBuilds }: Props) {
  const canvas = useRef<HTMLCanvasElement>(null);
  const screen = useRef<PobScreen | null>(null);
  const edited = useRef(onEdited);
  edited.current = onEdited;
  const builds = useRef(onBuilds);
  builds.current = onBuilds;
  const [problem, setProblem] = useState<string | null>(null);

  useEffect(() => {
    if (!canvas.current) return;
    let made: PobScreen;
    try {
      made = new PobScreen(canvas.current, { onEdited: (change) => edited.current(change), onProblem: setProblem, onBuilds: () => builds.current() });
    } catch (error) {
      setProblem(error instanceof Error ? error.message : String(error));
      return;
    }
    screen.current = made;
    return () => {
      made.dispose();
      screen.current = null;
    };
  }, []);

  useEffect(() => {
    screen.current?.invalidate();
  }, [revision]);

  // Shown, the keys go to PoB at once
  useEffect(() => {
    if (shown) canvas.current?.focus();
  }, [shown]);

  return (
    <div className="pob-view" hidden={!shown}>
      <canvas ref={canvas} className="pob-canvas" tabIndex={0} />
      {problem && <div className="pob-problem">{problem}</div>}
    </div>
  );
}
