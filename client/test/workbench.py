#!/usr/bin/env python3
"""Captures what AmigaDOS's List displays, on an A1200 with Workbench 3.1 in MAME.

workbench.py <workbench-adf> <kickstart-rom>

<workbench-adf> is the Workbench 3.1 disk, and <kickstart-rom> the A1200's
Kickstart 3.1 (40.68). Neither is changed. Run cargo test first, which makes the
disks to list. This stores the listings in src/files/testdata.
"""

import hashlib
import os
import re
import shutil
import subprocess
import sys

CLIENT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORK = os.path.join(CLIENT, "build", "workbench")
DISKS = os.path.join(CLIENT, "build", "test-tmp")
LISTED = os.path.join(CLIENT, "src", "files", "testdata")

# The name of each capture and its command.
LISTINGS = [
    ("volume", "List DF1:"),
    ("directory", "List DF1:Dir"),
    ("empty-directory", 'List "DF1:Empty dir"'),
    ("only-directories", "List DF1:Dir DIRS"),
    ("file", "List DF1:Comment"),
    ("file-in-directory", "List DF1:dir/INSIDE"),
    ("empty", "List DF2:"),
    ("hard", "List DH0:"),
    ("ofs", "List DF3:"),
    ("no-path", "CD DF1:Dir\nList"),
    ("current-directory-file", "List INSIDE"),
    ("current-directory", "List Only"),
    ("links", """CD DF1:Dir/Sub
MakeLink >SER: "a file" DF1:Blocks HARD
MakeLink >SER: "a directory" "DF1:Empty dir" HARD FORCE
MakeLink >SER: "protected" "DF1:No bits" HARD
MakeLink >SER: "commented" "DF1:Comment" HARD
List"""),
]

STARTUP = """Date 24-Dec-26 12:00:00
FailAt 30
%s
Echo >SER: "==end"
Wait 5
"""

# MAME's names for the two halves of the Kickstart ROM, and their checksums.
HALVES = [
    ("391773-01.u6a", 0, "b8800f5f909298109ea69690b1b8523fa22ddb37"),
    ("391774-01.u6b", 2, "90e331be1970b0e53f53a9b0390b51b59b3869c2"),
]


def roms(kickstart):
    """Makes MAME's ROM set. The keyboard's ROM is blank, as nothing is typed."""
    directory = os.path.join(WORK, "roms", "a1200")
    os.makedirs(directory, exist_ok=True)
    with open(kickstart, "rb") as f:
        rom = f.read()
    for name, first, sha1 in HALVES:
        half = b"".join(rom[i + 1:i + 2] + rom[i:i + 1] for i in range(first, len(rom), 4))
        if hashlib.sha1(half).hexdigest() != sha1:
            raise SystemExit("%s: not the A1200's Kickstart 3.1 (40.68)" % kickstart)
        with open(os.path.join(directory, name), "wb") as f:
            f.write(half)
    for name, size in (("dfa_rev_b_a1200_hc705.bin", 8192), ("bootstrap.bin", 240)):
        with open(os.path.join(directory, name), "wb") as f:
            f.write(bytes(size))
    return os.path.dirname(directory)


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    workbench, kickstart = sys.argv[1:]
    os.makedirs(WORK, exist_ok=True)
    client = os.path.join(CLIENT, "build", "debug", "or-dm")
    boot = os.path.join(WORK, "boot.adf")
    shutil.copy(workbench, boot)
    os.chmod(boot, 0o644)
    startup = os.path.join(WORK, "Startup-Sequence")
    commands = "".join('Echo >SER: "==%s"\n%s\n' % (n, re.sub(r"(?m)^List", "List >SER:", c)) for n, c in LISTINGS)
    with open(startup, "w") as f:
        f.write(STARTUP % commands.rstrip())
    subprocess.run([client, "put", "--image", boot, "--yes", "--force", startup, "DF0:S/Startup-Sequence"], check=True,
                   stdout=subprocess.DEVNULL)
    for name in ("list-files.adf", "list-empty.adf", "list-ofs.adf", "list-hard.hdf"):
        shutil.copy(os.path.join(DISKS, name), os.path.join(WORK, name))
    output = os.path.join(WORK, "serial.txt")
    if os.path.exists(output):
        os.remove(output)
    command = [
        "mame", "a1200", "-bios", "kick31", "-rompath", roms(kickstart),
        "-fdc:1", "35dd", "-fdc:2", "35dd", "-fdc:3", "35dd", "-ata:0", "hdd",
        "-flop1", boot, "-flop2", os.path.join(WORK, "list-files.adf"), "-flop3", os.path.join(WORK, "list-empty.adf"),
        "-flop4", os.path.join(WORK, "list-ofs.adf"), "-hard", os.path.join(WORK, "list-hard.hdf"),
        "-rs232", "null_modem", "-bitbanger", output,
        "-video", "none", "-sound", "none", "-skip_gameinfo", "-nothrottle", "-seconds_to_run", "180",
        "-cfg_directory", os.path.join(WORK, "cfg"), "-nvram_directory", os.path.join(WORK, "nvram"),
    ]
    with open(os.path.join(WORK, "mame.log"), "w") as log:
        # Without the dummy driver MAME takes over the desktop.
        subprocess.run(command, env=dict(os.environ, SDL_VIDEODRIVER="dummy"), stdout=log, stderr=log, cwd=WORK)
    with open(output, "rb") as f:
        text = f.read().decode("latin1")
    if "==end" not in text:
        raise SystemExit("the listings didn't finish. See %s" % output)
    parts = re.split(r"==(\S+)\r?\n", text)
    os.makedirs(LISTED, exist_ok=True)
    for name, listing in zip(parts[1::2], parts[2::2]):
        if name != "end":
            with open(os.path.join(LISTED, "amiga-%s.txt" % name), "w", encoding="utf-8", newline="") as f:
                f.write(listing)


if __name__ == "__main__":
    main()
