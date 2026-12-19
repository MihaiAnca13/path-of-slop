"""Writes THIRD-PARTY-NOTICES.txt for a Path of Slop build.

It lists every crate compiled into the program for one target (Windows by default) and every npm package bundled into the window,
each with its declared licence and the licence files it ships. Path of Building's own parts are in LICENSE.md,
which goes into the build next to this file.

    python app/tools/notices.py <output file> [<target triple>]

The target is x86_64-pc-windows-msvc (the default), x86_64-unknown-linux-gnu or aarch64-apple-darwin.

Run it after `npm ci` (it reads app/node_modules) with cargo on PATH.
"""

import json
import pathlib
import re
import subprocess
import sys

APP = pathlib.Path(__file__).resolve().parent.parent
PROGRAM = "path-of-slop"
DEFAULT_TARGET = "x86_64-pc-windows-msvc"
LICENCE_FILE = re.compile(r"^(LICEN[CS]E|COPYING|NOTICE|UNLICENSE|COPYRIGHT)", re.IGNORECASE)
RULE = "-" * 100
# Packages whose label we don't go by
LICENCE_READ_AS = {"oozextract": "labelled MIT; a port of ooz, so read as GPL-3.0-or-later (see the top of this file)"}

HEADER = f"""Path of Slop: third-party notices

The path-of-slop program is built from the libraries below, LuaJIT and luautf8 included. Path of Building's own code
and the parts it bundles (libcurl, fonts and so on) are listed in LICENSE.md.

The program includes the oozextract crate, which unpacks the game's files. oozextract is labelled MIT, but it
is a port of ooz, which is under the GNU General Public License, version 3 or later. So the program as a
whole is distributed under the GPL-3.0-or-later; its text is in GPL-3.0.txt. The source code of this build is
the Path of Slop repository at the release's tag: https://github.com/Aleynikovich/path-of-slop
"""


def licence_files(folder: pathlib.Path) -> list[pathlib.Path]:
    return sorted(f for f in folder.iterdir() if f.is_file() and LICENCE_FILE.match(f.name))


# A licence text already written out, and the package it was written under: most crates ship the same
# Apache and MIT texts, which are given once
texts_given: dict[str, str] = {}


def entry(name: str, version: str, licence: str, home: str, folder: pathlib.Path) -> str:
    lines = [RULE, f"{name} {version}", f"Licence: {LICENCE_READ_AS.get(name, licence or 'not declared')}"]
    if home:
        lines.append(f"Source: {home}")
    files = licence_files(folder)
    if not files:
        lines += ["", "(The package ships no licence file; its declared licence applies.)"]
    for file in files:
        text = file.read_text(encoding="utf-8", errors="replace").strip()
        key = re.sub(r"\s+", " ", text)
        if key in texts_given:
            lines += ["", f"--- {file.name}: the same text as under {texts_given[key]}"]
        else:
            texts_given[key] = f"{name} {version}"
            lines += ["", f"--- {file.name}", "", text]
    return "\n".join(lines)


def crates(target: str) -> list[str]:
    out = subprocess.run(
        ["cargo", "metadata", "--format-version", "1", "--locked", "--filter-platform", target],
        cwd=APP, capture_output=True, check=True,
    ).stdout
    meta = json.loads(out.decode("utf-8"))
    packages = {p["id"]: p for p in meta["packages"]}
    nodes = {n["id"]: n for n in meta["resolve"]["nodes"]}
    root = next(p["id"] for p in meta["packages"] if p["name"] == PROGRAM and p["source"] is None)
    # What the program links: normal dependencies, followed down. Build scripts and dev-only crates don't ship.
    seen, todo = set(), [root]
    while todo:
        current = todo.pop()
        if current in seen:
            continue
        seen.add(current)
        for dep in nodes[current]["deps"]:
            if any(kind["kind"] is None for kind in dep["dep_kinds"]):
                todo.append(dep["pkg"])
    # Native code built into the program by the engine crate's build script (app/engine/build.rs), which the
    # normal-dependency walk above doesn't reach: LuaJIT and luautf8, both vendored in app/engine/vendor/
    vendor = APP / "engine" / "vendor"
    native = [
        entry("LuaJIT", "2.1 at commit 2460b3ff (vendored)", "MIT", "https://luajit.org", vendor / "luajit-2.1"),
        entry("luautf8", "vendored from starwing/luautf8", "MIT", "https://github.com/starwing/luautf8", vendor / "luautf8"),
    ]
    shipped = sorted((packages[i] for i in seen if packages[i]["source"] is not None), key=lambda p: (p["name"], p["version"]))
    return native + [
        entry(p["name"], p["version"], p["license"] or "", p.get("repository") or "", pathlib.Path(p["manifest_path"]).parent)
        for p in shipped
    ]


def npm_packages() -> list[str]:
    lock = json.loads((APP / "package-lock.json").read_text(encoding="utf-8"))
    entries = []
    for path, package in sorted(lock["packages"].items()):
        if not path or package.get("dev"):
            continue
        folder = APP / path
        name = path.split("node_modules/")[-1]
        entries.append(entry(name, package.get("version", ""), package.get("license", ""), f"https://www.npmjs.com/package/{name}", folder))
    return entries


def main() -> None:
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    rust, npm = crates(sys.argv[2] if len(sys.argv) == 3 else DEFAULT_TARGET), npm_packages()
    text = "\n\n".join([HEADER, f"Rust crates ({len(rust)})", *rust, RULE, f"npm packages in the window ({len(npm)})", *npm]) + "\n"
    pathlib.Path(sys.argv[1]).write_text(text, encoding="utf-8", newline="\r\n")
    print(f"{sys.argv[1]}: {len(rust)} crates, {len(npm)} npm packages")


if __name__ == "__main__":
    main()
