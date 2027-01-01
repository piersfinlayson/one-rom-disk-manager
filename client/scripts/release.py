#!/usr/bin/env python3
"""Publishes an or-dm release.

    release.py --input-dir <dir> --images-dir <dir>

Uploads the six packages in --input-dir to a GitHub release tagged
or-dm-v<version>, then adds the release to
roms/host-control/amiga-disk-manager/releases.json
in the one-rom-images checkout at --images-dir.  Requires gh, signed in.
"""

import argparse
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

REPO = "piersfinlayson/one-rom-disk-manager"
MANIFEST = Path("roms/host-control/amiga-disk-manager/releases.json")


def error(msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def gh(*args):
    """Runs gh and returns its output.  Exits if gh fails."""
    result = subprocess.run(["gh", *args], capture_output=True, text=True)
    if result.returncode != 0:
        error(f"gh {' '.join(args)} failed:\n{result.stderr.strip()}")
    return result.stdout


def assets(release_id):
    """The release's files on GitHub, by name."""
    out = gh("api", "--paginate",
             f"repos/{REPO}/releases/{release_id}/assets?per_page=100",
             "--jq", ".[] | {name, size, state, digest, "
                     "url: .browser_download_url}")
    return {a["name"]: a for a in map(json.loads, out.splitlines())}


def upload(tag, version, files, sha256):
    """Uploads the files that aren't on the tag's release, creating the
    release if it doesn't exist.  Checks every file on GitHub against its size
    and SHA-256, and returns each file's download URL, by name."""
    result = subprocess.run(["gh", "api", f"repos/{REPO}/releases/tags/{tag}",
                             "--jq", ".id"], capture_output=True, text=True)
    if result.returncode != 0:
        gh("release", "create", tag, "--repo", REPO,
           "--title", f"or-dm {version}",
           "--notes", f"One ROM Disk Manager client {version}")
        print(f"Created release {tag}")
    release_id = gh("api", f"repos/{REPO}/releases/tags/{tag}",
                    "--jq", ".id").strip()

    on_github = assets(release_id)
    extra = sorted(set(on_github) - {f.name for f in files})
    if extra:
        error(f"{tag}: files on GitHub that don't belong there: "
              f"{', '.join(extra)}")

    for f in files:
        if f.name not in on_github:
            print(f"Uploading {f.name}")
            gh("release", "upload", tag, str(f), "--repo", REPO)

    on_github = assets(release_id)
    urls = {}
    for f in files:
        where = f"{tag}/{f.name}"
        asset = on_github.get(f.name)
        if asset is None:
            error(f"{where}: not on GitHub after upload")
        if asset["state"] != "uploaded":
            error(f"{where}: state is {asset['state']}")
        if asset["size"] != f.stat().st_size:
            error(f"{where}: {asset['size']} bytes on GitHub")
        if asset.get("digest") != f"sha256:{sha256[f.name]}":
            error(f"{where}: SHA-256 on GitHub is {asset.get('digest')}")
        if not asset["url"].endswith("/" + f.name):
            error(f"{where}: URL {asset['url']} doesn't end in the file's name")
        urls[f.name] = asset["url"]
    return urls


def targets(version):
    """Each package's file name and its Rust target."""
    return {
        f"or-dm-mac-{version}.zip": "universal-apple-darwin",
        f"or-dm-win-{version}-x86_64.zip": "x86_64-pc-windows-msvc",
        f"or-dm-win-{version}-arm64.zip": "aarch64-pc-windows-msvc",
        f"or-dm_{version}-1_amd64.deb": "x86_64-unknown-linux-gnu",
        f"or-dm_{version}-1_arm64.deb": "aarch64-unknown-linux-gnu",
        f"or-dm_{version}-1_armhf.deb": "arm-unknown-linux-gnueabihf",
    }


def main():
    parser = argparse.ArgumentParser(description="Publishes an or-dm release")
    parser.add_argument("--input-dir", required=True, type=Path,
                        help="directory holding the six packages")
    parser.add_argument("--images-dir", required=True, type=Path,
                        help="one-rom-images checkout")
    args = parser.parse_args()

    if not args.input_dir.is_dir():
        error(f"{args.input_dir} is not a directory")
    manifest_path = args.images_dir / MANIFEST
    if not manifest_path.is_file():
        error(f"{manifest_path} not found")

    files = sorted(f for f in args.input_dir.iterdir()
                   if f.suffix in (".zip", ".deb"))
    versions = {m.group(1) for f in files
                if (m := re.search(r"(\d+\.\d+\.\d+)", f.name))}
    if len(versions) != 1:
        error(f"expected packages of one version, found {sorted(versions)}")
    version = versions.pop()

    wanted = targets(version)
    names = {f.name for f in files}
    if names != set(wanted):
        error(f"missing {sorted(set(wanted) - names)}, "
              f"unexpected {sorted(names - set(wanted))}")

    manifest = json.loads(manifest_path.read_text())
    if any(r["version"] == version for r in manifest["releases"]):
        error(f"version {version} is already in {manifest_path}")

    sha256 = {f.name: hashlib.sha256(f.read_bytes()).hexdigest()
              for f in files}
    tag = f"or-dm-v{version}"
    urls = upload(tag, version, files, sha256)
    platforms = [{"target": wanted[f.name], "filename": f.name,
                  "url": urls[f.name], "sha256": sha256[f.name]}
                 for f in files]

    manifest["releases"].insert(0, {"version": version, "path": tag,
                                    "platforms": platforms})
    for p in platforms:
        manifest["latest"][p["target"]] = version
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"Released {tag}.  Commit {manifest_path}.")


if __name__ == "__main__":
    main()
