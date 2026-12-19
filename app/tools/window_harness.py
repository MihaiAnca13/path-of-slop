"""Runs Path of Slop on a hidden X display and takes pictures of its window.

It starts Xvfb, the Vite dev server when the program is a development build (a release build has the window inside
it), and the program itself, and stops all three again. The window is resized with xdotool and captured with
ImageMagick. With no Path of Exile 2 install, as on this machine, the panes come out in their text look.

The window gets a data folder of its own, `<out>/profile`, so every run starts the same way and the player's own
window is left alone: the arrangement follows the width, and the build at the top of the list is opened. Without
one it would sit on "No build open", which is not worth a picture.

The command line is `window-shot` next to this file; the class is here to be used from other tools:

    from window_harness import Harness

    with Harness(out="app/screenshots", width=5120) as window:
        window.wait_ready()
        window.resize(2560, 960)
        window.shot("shot-2560x960")

Needs Xvfb, ImageMagick (import, identify) and xdotool, and Node.js for a development build.
"""

import os
import pathlib
import shutil
import signal
import subprocess
import time
import urllib.request

APP = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_BINARY = APP / "target" / "debug" / "path-of-slop"
VITE_URL = "http://localhost:1420"
# What the window measures across: about 0.033 with only the list of builds on screen, about 0.08 and up once the
# build is drawn, and under 0.03 for the screens before them
LISTED, DRAWN = 0.03, 0.06
# The window starts 1600 wide (tauri.conf.json), so the screen has to hold that even when every shot is narrower
NARROWEST_SCREEN = 1600
# Three tabs reach the first build of a window with none open, which is the sample build, and Return opens it
OPEN_FIRST_BUILD = ("Tab", "Tab", "Tab", "Return")


class Harness:
    """The X display, the program running on it, and the window on it."""

    def __init__(self, out, width, height=1080, binary=DEFAULT_BINARY, vite=None):
        self.out = pathlib.Path(out).resolve()
        self.width, self.height = max(width, NARROWEST_SCREEN), height
        self.binary = pathlib.Path(binary).resolve()
        self.vite = "debug" in self.binary.parts if vite is None else vite
        self.display = next(f":{number}" for number in range(99, 1000) if not self._socket(number).exists())
        # Without WEBKIT_DISABLE_COMPOSITING_MODE: with it the tree loses its node art once the window is resized
        self.env = dict(
            os.environ,
            DISPLAY=self.display,
            GDK_BACKEND="x11",
            LIBGL_ALWAYS_SOFTWARE="1",
            XDG_DATA_HOME=str(self.out / "profile"),
        )
        self.log = self.out / "app.log"
        self.processes: list[subprocess.Popen] = []

    def start(self) -> "Harness":
        self.out.mkdir(parents=True, exist_ok=True)
        shutil.rmtree(self.out / "profile", ignore_errors=True)
        log = self.log.open("w")
        self._spawn(["Xvfb", self.display, "-screen", "0", f"{self.width}x{self.height}x24"], APP, log)
        self._wait_display()
        if self.vite:
            self._spawn(["npm", "run", "dev"], APP, log)
            self._wait_vite()
        self._spawn([str(self.binary)], APP, log, self.env)
        return self

    def stop(self) -> None:
        for process in reversed(self.processes):
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGTERM)
                try:
                    process.wait(10)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait()
        self.processes.clear()

    def wait_ready(self, timeout=120) -> None:
        """Return once the window is drawing the build, opening the first one in its list if none is open."""
        deadline = time.monotonic() + timeout
        before = b""
        opened = False
        while time.monotonic() < deadline:
            if self._windows():
                frame = self._frame()
                settled = frame == before
                before = frame
                deviation = self._deviation(frame)
                if settled and deviation > DRAWN:
                    return
                if settled and not opened and deviation > LISTED:
                    self._keys(*OPEN_FIRST_BUILD)
                    opened = True
            time.sleep(0.5)
        raise RuntimeError(f"the window was still blank after {timeout} s\n{self.log_tail()}")

    def resize(self, width: int, height: int | None = None) -> None:
        self._xdotool("windowsize", self.window(), str(width), str(height or self.height))

    def shot(self, name: str) -> pathlib.Path:
        path = self.out / f"{name}.png"
        subprocess.run(["import", "-window", "root", "-crop", self._box(), str(path)], env=self.env, check=True)
        return path

    def window(self) -> str:
        """The id of the app's window: the biggest one the searches find."""
        found = self._windows()
        if not found:
            raise RuntimeError("the app's window has not appeared\n" + self.log_tail())
        return max(found, key=self._area)

    def log_tail(self, lines: int = 20) -> str:
        return "\n".join(self.log.read_text(errors="replace").splitlines()[-lines:])

    def __enter__(self) -> "Harness":
        return self.start()

    def __exit__(self, *error) -> None:
        self.stop()

    def _keys(self, *keys: str) -> None:
        self._xdotool("windowfocus", self.window())
        self._xdotool("key", "--clearmodifiers", *keys)

    def _spawn(self, command: list[str], folder: pathlib.Path, log, env=None) -> None:
        self.processes.append(
            subprocess.Popen(command, cwd=folder, env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        )

    @staticmethod
    def _socket(number: int) -> pathlib.Path:
        return pathlib.Path(f"/tmp/.X11-unix/X{number}")

    def _wait_display(self) -> None:
        for _ in range(100):
            if self._socket(int(self.display[1:])).exists():
                return
            time.sleep(0.1)
        raise RuntimeError(f"Xvfb did not open {self.display}\n{self.log_tail()}")

    def _wait_vite(self, timeout=60) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                with urllib.request.urlopen(VITE_URL, timeout=1):
                    return
            except OSError:
                time.sleep(0.5)
        raise RuntimeError(f"Vite did not answer on {VITE_URL}\n{self.log_tail()}")

    def _deviation(self, frame: bytes) -> float:
        """How much a frame differs from one colour: about 0 while the window is blank."""
        spread = subprocess.run(
            ["identify", "-format", "%[fx:standard_deviation]", "-"], input=frame, capture_output=True
        )
        return float(spread.stdout.decode())

    def _frame(self) -> bytes:
        return subprocess.run(["import", "-window", "root", "-crop", self._box(), "png:-"], env=self.env, capture_output=True).stdout

    def _box(self) -> str:
        geometry = self._geometry(self.window())
        return f"{geometry['WIDTH']}x{geometry['HEIGHT']}+{geometry['X']}+{geometry['Y']}"

    def _windows(self) -> list[str]:
        # The app's title takes a moment to arrive; until then any visible window will do
        for search in (["--name", "Path of Slop"], ["--class", "Path"], ["--onlyvisible", "--name", "."]):
            found = self._xdotool("search", *search).split()
            if found:
                return found
        return []

    def _xdotool(self, *args: str) -> str:
        try:
            return subprocess.run(["xdotool", *args], env=self.env, capture_output=True, text=True).stdout
        except FileNotFoundError:
            raise RuntimeError("xdotool is missing: sudo apt install xdotool") from None

    def _geometry(self, window: str) -> dict[str, str]:
        shell = self._xdotool("getwindowgeometry", "--shell", window)
        return dict(field.split("=", 1) for field in shell.split() if "=" in field)

    def _area(self, window: str) -> int:
        geometry = self._geometry(window)
        return int(geometry["WIDTH"]) * int(geometry["HEIGHT"])
