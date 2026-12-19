import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { App } from "./App";
import "./styles.css";
// The game's look for the Gear, Skills, Stash and gem picker panes and the build manager, and PoB's for the list view:
// imported here, once, so that every window has them (the dock copies the main window's styles into a pop-out when it
// opens)
import "./look/shared.css";
import "./look/gear.css";
import "./look/skills.css";
import "./look/picker.css";
import "./look/stash.css";
import "./look/lists.css";
import "./look/builds.css";
import "./look/bench.css";
import { withoutBrowserMenu } from "./windows";

// The pop-out windows get the same from App.tsx, when they open
document.addEventListener("contextmenu", withoutBrowserMenu);

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <App />
  </StrictMode>,
);
