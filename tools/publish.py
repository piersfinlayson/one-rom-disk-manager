#!/usr/bin/env python3
"""Publish a ROM's images to one-rom-images.

    publish.py <images-path> app <id> <binary> [<binary> ...]

This runs the RBCP repo's tools/publish.py, from the copy the build clones into
rbcp/, on the ROMs in rom/.

- <images-path> is the path to a one-rom-images checkout.
- <id> is the id in the ROM's app.json, for example disk-manager/amiga.
- <binary> is the path to one of its images, for example
  rom/amiga/build/amiga_dm_256k.bin.

See DEVELOPMENT.md.
"""

import os
import sys

# Nothing is written to rbcp/, bytecode included.
sys.dont_write_bytecode = True

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOLS = os.path.join(ROOT, "rbcp", "tools")

if not os.path.isfile(os.path.join(TOOLS, "publish.py")):
    sys.exit("publish: rbcp/ not found — use make to clone it")
# In place of this file's own directory, because this file is publish.py too.
sys.path[0] = TOOLS

import apps  # noqa: E402
import publish  # noqa: E402

apps.ROOT = os.path.join(ROOT, "rom")
publish.REPO = "https://github.com/piersfinlayson/one-rom-disk-manager/tree/main/rom/"

if __name__ == "__main__":
    publish.main()
