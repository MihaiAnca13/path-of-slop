// A number box with − and + beside it, as the list view's gem rows and Gem Options have: the buttons change it at
// once, a typed number when Enter is pressed or the box is left.

import { useState, type ReactNode } from "react";

export interface NumberBoxProps {
  value: number | undefined;
  min: number;
  max: number;
  disabled: boolean;
  /** What the box is, for the buttons' names: "level", "quality". */
  name: string;
  onSet(value: number): void;
}

export function NumberBox({ value, min, max, disabled, name, onSet }: NumberBoxProps): ReactNode {
  /** What is being typed; null shows the value. */
  const [typed, setTyped] = useState<string | null>(null);
  const commit = () => {
    if (typed === null) return;
    setTyped(null);
    const number = Number.parseInt(typed, 10);
    if (Number.isFinite(number)) {
      const clamped = Math.max(min, Math.min(max, number));
      if (clamped !== value) onSet(clamped);
    }
  };
  const step = (by: number) => {
    if (value === undefined) return;
    const next = Math.max(min, Math.min(max, value + by));
    if (next !== value) onSet(next);
  };
  return (
    <span className="lt-num">
      <button className="lt-btn lt-step" disabled={disabled || value === undefined || value <= min} aria-label={`Lower the ${name}`} onClick={() => step(-1)}>
        −
      </button>
      <input
        className="lt-input"
        inputMode="numeric"
        value={typed ?? (value ?? "")}
        disabled={disabled || value === undefined}
        aria-label={name}
        onChange={(event) => setTyped(event.target.value.replace(/\D/g, "").slice(0, 2))}
        onBlur={commit}
        onKeyDown={(event) => {
          if (event.key === "Enter") commit();
          else if (event.key === "Escape") setTyped(null);
          else if (event.key === "ArrowUp" || event.key === "ArrowDown") {
            event.preventDefault();
            step(event.key === "ArrowUp" ? 1 : -1);
          }
        }}
      />
      <button className="lt-btn lt-step" disabled={disabled || value === undefined || value >= max} aria-label={`Raise the ${name}`} onClick={() => step(1)}>
        +
      </button>
    </span>
  );
}
