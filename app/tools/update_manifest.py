"""Signs the release archives and writes the update manifest the program's updater reads.

    python app/tools/update_manifest.py <dist folder> <tag>        # e.g. dist slop-v0.3.0

Needs the `minisign` command and the secret key in the file named by the UPDATE_SIGNING_KEY_FILE variable. The key has
no password (`minisign -G -W`): minisign asks for a password at a terminal, which CI doesn't have, and the repository
secret is what protects it. The public key is app/src-tauri/update-key.pub.

For every archive in the folder it writes `<archive>.minisig` and checks it with the public key, then writes
`update-manifest.json` there:

    { "version": "0.3.0", "tag": "slop-v0.3.0",
      "targets": { "windows-x86_64": { "archive", "size", "sha256", "signature" }, "linux-x86_64": { ... } } }

The signature's trusted comment is "<tag> <archive>", which the program checks: a signature is good for one file in one
release. The program is in app/src-tauri/src/updater.rs. It fails (loudly) when anything is missing.
"""

import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys

APP = pathlib.Path(__file__).resolve().parent.parent

# The ending of each archive's name, and the system it is for
TARGETS = {
    "-win64.zip": "windows-x86_64",
    "-linux-x86_64.tar.gz": "linux-x86_64",
}


def run(command: list[str], **kwargs) -> None:
    result = subprocess.run(command, capture_output=True, text=True, **kwargs)
    if result.returncode != 0:
        sys.exit(f"{' '.join(command[:2])} failed: {result.stderr.strip() or result.stdout.strip()}")


def main() -> None:
    if len(sys.argv) != 3:
        sys.exit("usage: update_manifest.py <dist folder> <tag>")
    dist, tag = pathlib.Path(sys.argv[1]), sys.argv[2]
    match = re.fullmatch(r"slop-v(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)", tag)
    if not match:
        sys.exit(f"{tag} is not a slop-vX.Y.Z tag")
    version = match.group(1)

    key_file = os.environ.get("UPDATE_SIGNING_KEY_FILE")
    if not key_file or not pathlib.Path(key_file).is_file():
        sys.exit("UPDATE_SIGNING_KEY_FILE is not set or the file is not there")
    public_key = APP / "src-tauri" / "update-key.pub"
    if "PLACEHOLDER" in public_key.read_text(encoding="utf-8"):
        sys.exit("app/src-tauri/update-key.pub is still the placeholder: put the real public key there first (RELEASE.md)")

    targets = {}
    for archive in sorted(dist.iterdir()):
        name = next((target for ending, target in TARGETS.items() if archive.name.endswith(ending)), None)
        if name is None:
            continue
        if f"-{version}-" not in archive.name:
            sys.exit(f"{archive.name} does not carry the version {version}")
        signature_file = archive.with_name(archive.name + ".minisig")
        run(["minisign", "-S", "-s", key_file, "-m", str(archive), "-x", str(signature_file), "-t", f"{tag} {archive.name}"])
        # The program's own check: the public key in the repository must be this key's
        run(["minisign", "-V", "-p", str(public_key), "-m", str(archive), "-x", str(signature_file)])
        data = archive.read_bytes()
        targets[name] = {
            "archive": archive.name,
            "size": len(data),
            "sha256": hashlib.sha256(data).hexdigest(),
            "signature": signature_file.read_text(encoding="utf-8"),
        }
    if not targets:
        sys.exit(f"no archives in {dist}")

    manifest = {"version": version, "tag": tag, "targets": targets}
    (dist / "update-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(f"signed {', '.join(targets)} for {tag}")


main()
