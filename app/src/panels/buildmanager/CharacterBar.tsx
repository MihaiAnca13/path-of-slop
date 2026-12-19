// Class, ascendancy and level of the open build, as PoB's top bar has them: the level box with Auto/Manual, the class
// box and the ascendancy box. Each change goes to every engine through the journal, so undo takes it back. A class
// that isn't connected to the allocated tree asks first, with PoB's words and its two ways: reset the tree, or connect
// a path to the new class's start.

import { useEffect, useRef, useState } from "react";
import { errorText, type Edited, type Summary } from "../../api";
import { GameImg } from "../../gameart";
import { buildsApi, type ClassChoice, type Classes, type ClassTree } from "./api";
import { characterPicture, classPicture } from "./classArt";
import type { Ask } from "./Dialogs";

interface Props {
  summary: Summary;
  /** An edit is on its way, or a build is loading. */
  busy: boolean;
  ask: Ask;
  change(action: () => Promise<Edited>): Promise<boolean>;
  onProblem(text: string): void;
}

/** How long + and − wait for another click before the level goes to the engines. */
const LEVEL_WAIT_MS = 350;

function Portrait({ className, ascendancy, size }: { className: string; ascendancy?: string; size: "small" | "tiny" }) {
  const path = ascendancy === undefined ? classPicture(className) : characterPicture(className, ascendancy);
  return <GameImg className={`cb-portrait ${size}`} path={path} fallback={<span className={`cb-portrait ${size} none`}>{(ascendancy && ascendancy !== "None" ? ascendancy : className).slice(0, 1)}</span>} />;
}

export function CharacterBar({ summary, busy, ask, change, onProblem }: Props) {
  const [menu, setMenu] = useState<"class" | "ascendancy" | null>(null);
  /** Asked for each time a menu opens: whether a class is connected depends on the tree as it is. */
  const [classes, setClasses] = useState<Classes | null>(null);
  /** The level + and − are heading for, before it reaches the engines. */
  const [pending, setPending] = useState<number | null>(null);
  const [typed, setTyped] = useState<string | null>(null);
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);

  useEffect(() => () => {
    if (timer.current) clearTimeout(timer.current);
  }, []);

  const level = pending ?? summary.level;

  const show = async (which: "class" | "ascendancy") => {
    if (menu === which) {
      setMenu(null);
      return;
    }
    setMenu(which);
    try {
      setClasses(await buildsApi.classes());
    } catch (error) {
      setMenu(null);
      onProblem(errorText(error));
    }
  };

  const pickClass = async (choice: ClassChoice) => {
    setMenu(null);
    if (choice.name === summary.className) return;
    let tree: ClassTree | null = null;
    if (!choice.connected) {
      const answer = await ask({
        title: "Class Change",
        text: (
          <p>
            Changing class to {choice.name} will reset your passive tree.
            <br />
            This can be avoided by connecting one of the {choice.name} starting nodes to your tree.
          </p>
        ),
        buttons: [
          { id: "reset", label: "Continue", primary: true },
          { id: "connect", label: "Connect Path" },
        ],
      });
      if (!answer) return;
      tree = answer.button as ClassTree;
    }
    await change(() => buildsApi.setClass(choice.name, tree));
  };

  const pickAscendancy = async (name: string) => {
    setMenu(null);
    if (name !== summary.ascendancy) await change(() => buildsApi.setAscendancy(name));
  };

  const sendLevel = (target: number | "auto") => {
    change(() => buildsApi.setLevel(target)).finally(() => setPending(null));
  };

  /** + and −: clicks in a row add up, and go to the engines as one change. */
  const step = (by: number) => {
    const target = Math.min(100, Math.max(1, level + by));
    if (target === level) return;
    setPending(target);
    if (timer.current) clearTimeout(timer.current);
    timer.current = setTimeout(() => {
      timer.current = null;
      sendLevel(target);
    }, LEVEL_WAIT_MS);
  };

  const commitTyped = () => {
    if (typed === null) return;
    const number = Number(typed);
    setTyped(null);
    if (Number.isInteger(number) && typed.trim() !== "") {
      const target = Math.min(100, Math.max(1, number));
      if (target !== summary.level || summary.levelAuto) {
        setPending(target);
        sendLevel(target);
      }
    }
  };

  const ownClass = classes?.classes.find((entry) => entry.name === summary.className);

  return (
    <div className="charbar">
      <Portrait className={summary.className} ascendancy={summary.ascendancy} size="small" />
      <div className="cb-level" title="Character level. Auto: PoB works it out from the passive points spent; typing a level, the arrow keys or + and − set it (Manual)">
        <span className="cb-label">Level</span>
        <button className="cb-step" disabled={busy || level <= 1} onClick={() => step(-1)} aria-label="One level down">−</button>
        <input
          className="cb-number"
          inputMode="numeric"
          value={typed ?? String(level)}
          disabled={busy && pending === null}
          onChange={(event) => setTyped(event.target.value.replace(/\D/g, "").slice(0, 3))}
          onBlur={commitTyped}
          onKeyDown={(event) => {
            if (event.key === "Enter") commitTyped();
            // The arrow keys do what − and + do (narrow windows don't show those)
            if ((event.key === "ArrowUp" || event.key === "ArrowDown") && typed === null && !busy) {
              event.preventDefault();
              step(event.key === "ArrowUp" ? 1 : -1);
            }
            if (event.key === "Escape") {
              setTyped(null);
              event.stopPropagation();
            }
          }}
          aria-label="Character level"
        />
        <button className="cb-step" disabled={busy || level >= 100} onClick={() => step(1)} aria-label="One level up">+</button>
        <button className={summary.levelAuto ? "cb-auto is-on" : "cb-auto"} disabled={busy} onClick={() => sendLevel(summary.levelAuto ? summary.level : "auto")} title={summary.levelAuto ? "Auto: click to keep the level where it is (Manual)" : "Manual: click to let PoB work the level out from the points spent (Auto)"}>
          {summary.levelAuto ? "Auto" : "Manual"}
        </button>
      </div>
      <div className="cb-pick">
        <button className={menu === "class" ? "cb-drop is-open" : "cb-drop"} disabled={busy} onClick={() => show("class")} aria-expanded={menu === "class"}>
          {summary.className}
        </button>
        {menu === "class" && (
          <div className="cb-menu" role="menu">
            {!classes && <span className="cb-wait">…</span>}
            {classes?.classes.map((choice) => (
              <button key={choice.name} role="menuitemradio" aria-checked={choice.name === summary.className} onClick={() => pickClass(choice)} title={choice.connected ? undefined : "Changing to it resets the passive tree, unless a path is connected to its start"}>
                <Portrait className={choice.name} size="tiny" />
                <span>{choice.name}</span>
                {!choice.connected && <span className="cb-note">resets tree</span>}
              </button>
            ))}
          </div>
        )}
      </div>
      <div className="cb-pick">
        <button className={menu === "ascendancy" ? "cb-drop is-open" : "cb-drop"} disabled={busy} onClick={() => show("ascendancy")} aria-expanded={menu === "ascendancy"}>
          {summary.ascendancy === "None" ? "No ascendancy" : summary.ascendancy}
        </button>
        {menu === "ascendancy" && (
          <div className="cb-menu" role="menu">
            {!ownClass && <span className="cb-wait">…</span>}
            {ownClass?.ascendancies.map((name) => (
              <button key={name} role="menuitemradio" aria-checked={name === summary.ascendancy} onClick={() => pickAscendancy(name)}>
                <Portrait className={summary.className} ascendancy={name} size="tiny" />
                <span>{name === "None" ? "None" : name}</span>
              </button>
            ))}
          </div>
        )}
      </div>
      {menu && <div className="scrim cb-scrim" onClick={() => setMenu(null)} />}
    </div>
  );
}
