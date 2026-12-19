// The build manager's questions: PoB's popups (Save Changes, Save, New Folder, Rename, Copy, Confirm Delete) in the
// frame of the game's own windows. One at a time; `ask` answers with the button pressed, or null for Cancel and Escape.

import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";

export interface DialogButton {
  id: string;
  label: string;
  /** What Enter presses; disabled while the name box has a problem. */
  primary?: boolean;
}

export interface DialogSpec {
  title: string;
  text?: ReactNode;
  /** A name box, with its label. `check` answers what is wrong with a name, or null; "" when it is only not
   *  changed yet (nothing to say, but the button waits). */
  input?: { label: string; value: string; check?(value: string, place: string): string | null };
  /** A folder box: the places to choose from, by key. */
  places?: { label: string; options: { key: string; label: string }[]; value: string };
  /** In their order; Cancel is added at the end. */
  buttons: DialogButton[];
}

export interface DialogAnswer {
  button: string;
  value: string;
  place: string;
}

export type Ask = (spec: DialogSpec) => Promise<DialogAnswer | null>;

function GameDialog({ spec, onAnswer }: { spec: DialogSpec; onAnswer(answer: DialogAnswer | null): void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [value, setValue] = useState(spec.input?.value ?? "");
  const [place, setPlace] = useState(spec.places?.value ?? "");
  const problem = spec.input?.check?.(value, place) ?? null;

  useEffect(() => {
    const element = dialog.current;
    if (!element) return;
    element.showModal();
    const input = element.querySelector("input");
    if (input) {
      input.focus();
      input.select();
    }
    return () => element.close();
  }, []);

  const answer = (button: string) => onAnswer({ button, value: value.trim(), place });
  const primary = spec.buttons.find((button) => button.primary);

  return (
    <dialog
      ref={dialog}
      className="g-dialog"
      onCancel={(event) => {
        event.preventDefault();
        onAnswer(null);
      }}
      // Escape closes this, not the builds list behind it
      onKeyDown={(event) => event.key === "Escape" && event.stopPropagation()}
    >
      <form
        method="dialog"
        onSubmit={(event) => {
          event.preventDefault();
          if (primary && problem === null) answer(primary.id);
        }}
      >
        <header className="g-dialog-title">
          <h2>{spec.title}</h2>
        </header>
        <div className="g-dialog-body">
          {spec.text && <div className="g-dialog-text">{spec.text}</div>}
          {spec.input && (
            <label className="g-dialog-field">
              <span>{spec.input.label}</span>
              <input value={value} maxLength={100} spellCheck={false} onChange={(event) => setValue(event.target.value)} />
            </label>
          )}
          {spec.places && (
            <label className="g-dialog-field">
              <span>{spec.places.label}</span>
              <select value={place} onChange={(event) => setPlace(event.target.value)}>
                {spec.places.options.map((option) => (
                  <option key={option.key} value={option.key}>{option.label}</option>
                ))}
              </select>
            </label>
          )}
          {spec.input && <p className="g-dialog-problem" aria-live="polite">{value ? problem : ""}</p>}
        </div>
        <footer className="g-dialog-buttons">
          {spec.buttons.map((button) => (
            <button
              key={button.id}
              type={button.primary ? "submit" : "button"}
              className={button.primary ? "g-btn is-on" : "g-btn"}
              disabled={button.primary && problem !== null}
              onClick={button.primary ? undefined : () => answer(button.id)}
            >
              {button.label}
            </button>
          ))}
          <button type="button" className="g-btn" onClick={() => onAnswer(null)}>Cancel</button>
        </footer>
      </form>
    </dialog>
  );
}

/** The dialog to put in the page, and the function that asks with it. */
export function useDialogs(): { element: ReactNode; ask: Ask } {
  const [open, setOpen] = useState<{ spec: DialogSpec; resolve(answer: DialogAnswer | null): void; id: number } | null>(null);
  const count = useRef(0);
  const current = useRef(open);
  current.current = open;

  const ask = useCallback<Ask>((spec) => new Promise((resolve) => {
    // A question asked while another is open replaces it: the other is cancelled
    current.current?.resolve(null);
    setOpen({ spec, resolve, id: ++count.current });
  }), []);

  const element = open && (
    <GameDialog
      key={open.id}
      spec={open.spec}
      onAnswer={(answer) => {
        setOpen((now) => (now?.id === open.id ? null : now));
        open.resolve(answer);
      }}
    />
  );
  return { element, ask };
}
