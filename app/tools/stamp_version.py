"""Puts a release's version into the build, so that the program knows which version it is.

    python app/tools/stamp_version.py <version>        # e.g. 0.3.0, from the tag slop-v0.3.0

The program reads its version from `app/src-tauri/Cargo.toml` (`env!("CARGO_PKG_VERSION")`); the updater compares it
with the newest release's tag. Run this before building a tagged release. It also sets `tauri.conf.json`, so that the
two agree. The change stays in the CI checkout: nothing is committed.
"""

import json
import pathlib
import re
import sys

APP = pathlib.Path(__file__).resolve().parent.parent


def main() -> None:
    if len(sys.argv) != 2 or not re.fullmatch(r"\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?", sys.argv[1]):
        sys.exit("usage: stamp_version.py <version>, for example 0.3.0")
    version = sys.argv[1]

    cargo = APP / "src-tauri" / "Cargo.toml"
    text = cargo.read_text(encoding="utf-8")
    # The first `version = "..."` line is the [package] one
    stamped, count = re.subn(r'(?m)^version = "[^"]*"', f'version = "{version}"', text, count=1)
    if count != 1:
        sys.exit(f"no version line in {cargo}")
    cargo.write_text(stamped, encoding="utf-8")

    conf = APP / "src-tauri" / "tauri.conf.json"
    data = json.loads(conf.read_text(encoding="utf-8"))
    data["version"] = version
    conf.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    print(f"stamped version {version}")


main()
