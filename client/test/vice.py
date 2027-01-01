#!/usr/bin/env python3
"""Runs BASIC programs on a C64 or PET with a Commodore drive in VICE.

vice.py make <vice-bin-dir> [model]
                              writes disks with each drive's own DOS and stores
                              their sectors in src/fs/cbm/testdata
vice.py geos <vice-bin-dir>   builds GEOS programs with cc65 and stores them there
                              with a disk VICE's c1541 writes them to
vice.py list <vice-bin-dir>   captures what LIST displays of the directories in
                              LISTINGS, and stores them in src/files/testdata
vice.py patterns <vice-bin-dir>
                              stores which names each drive selects for a pattern
                              with * or ? in src/fs/cbm/testdata
vice.py check <vice-bin-dir> [model]
                              has each drive check the disks the client's tests
                              wrote, with the drive's own V command

<vice-bin-dir> is the directory with x64sc, petcat and c1541. Run cargo test before
check. VICE runs without a window or sound. Its files are in build/vice. With a
model, one of DRIVES or PET_DRIVES, only its disks are made or checked, one at a time.
"""

import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time

CLIENT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORK = os.path.join(CLIENT, "build", "vice")
DATA = os.path.join(CLIENT, "src", "fs", "cbm", "testdata")
LISTED = os.path.join(CLIENT, "src", "files", "testdata")
WRITTEN = os.path.join(CLIENT, "build", "test-tmp")

# Model, image file extension and size.
DRIVES = [("1541", "d64", 174848), ("1571", "d71", 349696), ("1581", "d81", 819200)]

# The drives of a PET.
PET_DRIVES = [
    ("2040", "d67", 176640), ("8050", "d80", 533248), ("8250", "d82", 1066496), ("D9060", "d90", 5013504),
    ("D9090", "d90", 7520256),
]
PET = [d[0] for d in PET_DRIVES]
# What VICE calls the hard disks. It tells them apart by the image's size.
VICE_TYPES = {"D9060": "9000", "D9090": "9000"}
HARD_DISKS = list(VICE_TYPES)
# DOS 1 has no REL files. Those of these drives have more than one group of side
# sectors.
NO_REL = ["2040"]
LONG_REL = ["1581", "8250", "D9060", "D9090"]

# A program stores at DONE when it has finished. On a PET it is in a tape buffer.
DONE = 0xC000
PET_DONE = 0x033A
SCREEN = 0x0400
PET_SCREEN = 0x8000

# Reads the drive's status. Prints the number, the text and any track and sector.
STATUS = """
9000 input#15,e,e$,t,s:print"@"e;e$;t;s:return
"""

# The blocks free line of a directory, whose number is the last one's.
FREE = """
9100 open1,8,0,"$0":get#1,a$,a$
9110 get#1,a$,a$:if st then close1:print"@free"n:return
9120 get#1,a$,b$:n=asc(a$+chr$(0))+256*asc(b$+chr$(0))
9130 get#1,a$:if a$<>""then9130
9140 goto9110
"""

# Reads a sector of track 1. VICE writes a track to the image when the drive's
# head leaves it.
MOVE = """
9200 open5,8,5,"#":print#15,"u1 5 0 1 0":close5:return
"""

MAKE = """
10 print chr$(147)
20 open15,8,15{mode}
30 print#15,"n0:real disk,rd":gosub9000{init}
40 open2,8,2,"boot,p,w":for i=0 to 999:print#2,chr$(i and 255);:next:close2
50 open2,8,2,"scores,s,w":for i=1 to 30:print#2,"line"i:next:close2
70 open2,8,2,"exactly 255,s,w":for i=1 to 255:print#2,chr$(i);:next:close2
80 open2,8,2,"gone,s,w":print#2,"x":close2
90 for i=1 to 12:open2,8,2,"file"+str$(i)+",s,w":print#2,i:close2:next
100 print#15,"s0:gone":gosub9000
110 open2,8,2,"a/b "+chr$(193)+chr$(94)+chr$(95)+chr$(92)+",p,w":print#2,"y":close2
{rel}
140 open2,8,2,"exactly 254,u,w":for i=1 to 254:print#2,chr$(i);:next:close2
{part}
800 print#15,"v0":gosub9000
810 gosub9100
820 open2,8,2,"unfinished,s,w":for i=1 to 300:print#2,"z";:next
830 print#15,"uj":for i=1 to 3000:next:gosub9200
840 poke{done},1:end
8000 for i=1 to r step int(r/10)
8010 print#15,"p"+chr$(98)+chr$(i and 255)+chr$(i/256)+chr$(1)
8020 print#2,"record"i;chr$(13);:next
8030 return
"""

MAKE_REL = """
120 open2,8,2,"levels,l,"+chr$(100):r=30:gosub8000:close2
130 open2,8,2,"big records,l,"+chr$(254):r=250:gosub8000:close2
"""

# A partition with a file in it, on a 1581.
PARTITION = """
500 print#15,"/0:data,"+chr$(10)+chr$(0)+chr$(144)+chr$(1)+",c":gosub9000
510 print#15,"/0:data":gosub9000
520 print#15,"n0:inside,in":gosub9000
530 open2,8,2,"inner,p,w":for i=0 to 599:print#2,chr$(i and 255);:next:close2
540 gosub9100
550 print#15,"/":gosub9000
"""

# Fills a disk: enough files for the directory to need several sectors, a REL
# file, and a file of every sector still free.
FILL = """
10 print chr$(147)
20 open15,8,15{mode}
30 print#15,"n0:full disk,fd":gosub9000{init}
40 for i=1 to {files}:open2,8,2,"f"+mid$(str$(i),2)+",s,w":print#2,i:close2:next
{rel}
80 gosub9100:z$=chr$(0):for i=1 to 7:z$=z$+z$:next:z$=z$+left$(z$,126)
90 open2,8,2,"rest,s,w":for i=1 to n-1:print#2,z$;:next:print#2,"end";:close2:gosub9000
100 gosub9100:gosub9200
110 poke{done},1:end
"""

FILL_REL = """
50 open2,8,2,"rel,l,"+chr$(254):gosub9000:r={blocks}
60 print#15,"p"+chr$(98)+chr$(r and 255)+chr$(r/256)+chr$(1):gosub9000
70 print#2,"last";:gosub9000:close2:gosub9000
"""

# Reads files the client wrote, then has the drive check the disk.
CHECK = """
10 print chr$(147)
20 open15,8,15{mode}:print#15,"i0":gosub9000
30 gosub9100
40 f$="renamed,p":gosub7000
50 f$="long,u":gosub7000
55 f$="empty,s":gosub7000
57 f$="full sectors,s":gosub7000
{rel}
{part}
90 print#15,"v0":gosub9000
100 gosub9100:gosub9200
110 poke{done},1:end
7000 open2,8,2,f$:n=0:c=0
7010 get#2,a$:n=n+1:c=c+asc(a$+chr$(0))*(1+(n and 7)):if st=0 then 7010
7020 close2:print"@"n;c:return
7100 open2,8,2,f$:print#15,"p"+chr$(98)+chr$(r and 255)+chr$(r/256)+chr$(1)
7110 input#2,a$:print"@"a$:close2:gosub9000:return
"""

CHECK_REL = """
60 f$="records":r=1:gosub7100:r=450:gosub7100:r=900:gosub7100
"""

# More than the side sectors of one group.
CHECK_LONG_REL = """
70 f$="many records":r=721:gosub7100:r=1000:gosub7100
"""

CHECK_PARTITION = """
80 print#15,"/0:part":gosub9000:f$="inside,p":gosub7000:print#15,"/":gosub9000
"""

# Changes files the client wrote: a REL file made longer, one deleted and one
# added. The drive's check then has nothing to correct.
CHANGE = """
10 print chr$(147)
20 open15,8,15{mode}:print#15,"i0":gosub9000
{rel}
40 print#15,"s0:long":gosub9000
50 open2,8,2,"added,s,w":for i=1 to 40:print#2,"line of text"i:next:close2:gosub9000
{append}
80 gosub9100
90 print#15,"v0":gosub9000
100 gosub9100:gosub9200
110 poke{done},1:end
7100 open2,8,2,f$:print#15,"p"+chr$(98)+chr$(r and 255)+chr$(r/256)+chr$(1)
7110 input#2,a$:print"@"a$:close2:gosub9000:return
7200 open2,8,2,"records":print#15,"p"+chr$(98)+chr$(r and 255)+chr$(r/256)+chr$(1)
7210 gosub9000:print#2,"new record":close2:gosub9000:return
"""

APPEND = """
60 open2,8,2,"empty,s,a":print#2,"more":close2:gosub9000
70 open2,8,2,"empty":input#2,a$:print"@"a$:close2:gosub9000
"""

CHANGE_REL = """
30 r=1100:gosub7200:r=900:f$="records":gosub7100:r=1100:gosub7100
"""


# Seconds a VICE can run for.
LIMIT = 900

# Runs a command. Ends it when this script ends for any reason, when it has run
# for its limit, or when it is terminated itself. Its arguments are the script's
# process ID, the limit in seconds and the command.
WATCH = """
import os, signal, subprocess, sys, time
stopped = []
for s in signal.SIGTERM, signal.SIGINT, signal.SIGHUP:
    signal.signal(s, lambda *_: stopped.append(1))
parent, end = int(sys.argv[1]), time.time() + int(sys.argv[2])
p = subprocess.Popen(sys.argv[3:])
while p.poll() is None and not stopped and os.getppid() == parent and time.time() < end:
    time.sleep(0.2)
if p.poll() is None:
    p.kill()
sys.exit(p.wait() != 0)
"""


class Machine:
    """A C64 or a PET with a drive 8, driven through VICE's text monitor."""

    def __init__(self, vice, name, model, image, port, start):
        self.name = name
        pet = model in PET
        self.done, self.screen = (PET_DONE, PET_SCREEN) if pet else (DONE, SCREEN)
        emulator = ["xpet", "-model", "4032", "+virtualdev8"] if pet else ["x64sc", "-pal"]
        home = os.path.join(WORK, "home-" + name)
        for d in (".cache", ".config", ".local/state", ".local/share"):
            os.makedirs(os.path.join(home, d), exist_ok=True)
        env = dict(os.environ, HOME=home, XDG_CONFIG_HOME=os.path.join(home, ".config"))
        self.log = open(os.path.join(WORK, name + ".log"), "w")
        command = [
            os.path.join(vice, emulator[0]), "-default", "-console", "-warp", "+sound", "-sounddev", "dummy",
        ] + emulator[1:] + [
            "-drive8type", VICE_TYPES.get(model, model), "-drive8truedrive", "-attach8rw", "-8", image,
        ] + start + [
            "-remotemonitor", "-remotemonitoraddress", "ip4://127.0.0.1:%d" % port,
        ]
        if sys.platform == "darwin":
            # Stops VICE from opening a window.
            command = ["sandbox-exec", "-p", NO_WINDOW] + command
        command = [sys.executable, "-c", WATCH, str(os.getpid()), str(LIMIT)] + command
        self.process = subprocess.Popen(command, env=env, stdout=self.log, stderr=self.log)
        for _ in range(300):
            try:
                self.socket = socket.create_connection(("127.0.0.1", port))
                break
            except OSError:
                time.sleep(0.1)
        else:
            raise SystemExit("%s: VICE didn't start. See %s" % (name, self.log.name))
        # Connecting can print a prompt of its own. It would be taken for the
        # answer to the first command.
        self.socket.settimeout(1)
        try:
            while self.socket.recv(65536):
                pass
        except socket.timeout:
            pass
        self.socket.settimeout(600)

    def command(self, text):
        self.socket.sendall((text + "\n").encode())
        return self.answer()

    def answer(self):
        got = b""
        while not re.search(rb"\(C:\$[0-9a-f]+\) $", got):
            data = self.socket.recv(65536)
            if not data:
                raise SystemExit("%s: VICE stopped" % self.name)
            got += data
        return got.decode("latin1")

    def memory(self, first, last):
        dump = self.command("m %04x %04x" % (first, last))
        while ">C:%04x" % first not in dump:
            # That was the answer to an earlier command.
            dump = self.answer()
        data = b""
        for line in re.finditer(r">C:[0-9a-f]{4}  (.*)", dump):
            # Up to 16 bytes, then the same as text, which can look like more.
            count = min(16, last - first + 1 - len(data))
            data += bytes(int(b, 16) for b in line[1].split(None, count)[:count])
        return data

    def wait(self):
        """Waits for the program to end."""
        self.command("break store %04x" % self.done)
        while not re.search(r">C:%04x  01" % self.done, self.command("m %04x %04x" % (self.done, self.done))):
            self.command("g")

    def finish(self):
        """Waits for the program to end and returns the screen's lines."""
        self.wait()
        codes = self.memory(self.screen, self.screen + 999)
        text = "".join(chr(c + 64) if c < 32 else chr(c) if c < 96 else "?" for c in codes)
        self.quit()
        return [text[i:i + 40].rstrip() for i in range(0, 1000, 40)]

    def quit(self):
        self.command("detach 8")
        try:
            self.socket.sendall(b"quit\n")
            self.process.wait(20)
        except (OSError, subprocess.TimeoutExpired):
            self.process.terminate()
            self.process.wait()


NO_WINDOW = """(version 1)
(allow default)
(deny mach-lookup (global-name-regex #"^com\\.apple\\.(window|dock|CGS|cgs|coreservices\\.appleevents)"))
(deny mach-lookup (global-name-regex #"windowserver"))
"""


def basic(vice, name, program, model=None):
    """The options that start a BASIC program."""
    source = os.path.join(WORK, name + ".bas")
    with open(source, "w") as f:
        f.write(program.strip() + "\n")
    prg = os.path.join(WORK, name + ".prg")
    dialect = ["-w40", "-l", "0401"] if model in PET else ["-w2"]
    subprocess.run([os.path.join(vice, "petcat"), *dialect, "-o", prg, "--", source], check=True)
    return ["-autostartprgmode", "1", "-autostart", prg]


def run(vice, name, model, image, port, program):
    """Runs a BASIC program and returns what it printed after each @."""
    if model == "2040":
        # DOS 1 requires a drive's number before a file's name.
        program = program.replace('open2,8,2,"', 'open2,8,2,"0:').replace('f$="', 'f$="0:')
    start = basic(vice, name, program, model)
    machine = Machine(vice, name, model, image, port, start)
    try:
        lines = machine.finish()
    except OSError as e:
        raise SystemExit("%s: %s" % (name, e))
    finally:
        if machine.process.poll() is None:
            machine.process.terminate()
            machine.process.wait()
    text = "\n".join(lines)
    return [" ".join(p.split("READY.")[0].split()) for p in text.split("@")[1:]], text


def sectors(path):
    """The sectors of an image that aren't blank, as text. A hard disk's format fills
    the free ones with $AA and $55, and its empty list of bad blocks with $FF."""
    data = open(path, "rb").read()
    out = []
    for n in range(len(data) // 256):
        s = data[n * 256:n * 256 + 256]
        bad_blocks = path.endswith(".d90") and n == 1
        if bad_blocks or s != bytes([s[-1]]) * 256 and s[1:] != bytes([1]) * 255 and s != b"\xaa\x55" * 128:
            end = len(s.rstrip(b"\0"))
            out.append("%d %s" % (n, s[:end].hex()))
    return "\n".join(out) + "\n"


def new_image(vice, name, model, size):
    """An image for a drive to format. A hard disk can only be formatted again."""
    image = os.path.join(WORK, name)
    with open(image, "wb") as f:
        f.write(bytes(size))
    if model in HARD_DISKS:
        command = [os.path.join(vice, "c1541"), image, "-format", "x,xx"]
        subprocess.run(command, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return image


def done(model):
    return PET_DONE if model in PET else DONE


def init(model):
    """DOS 1 can't write to a disk it has formatted until it has read it."""
    return ':print#15,"i0":gosub9000' if model == "2040" else ""


def fill(vice, model, extension, size, port):
    name = "fill-" + model
    image = new_image(vice, "full-%s.%s" % (model, extension), model, size)
    files, blocks = {
        "1541": (57, 300), "1571": (57, 700), "1581": (40, 2500), "2040": (57, 0), "8050": (57, 700), "8250": (57, 2500),
        "D9060": (57, 2500), "D9090": (57, 2500),
    }[model]
    mode = ':print#15,"u0>m1":gosub9000' if model == "1571" else ""
    rel = "" if model in NO_REL else FILL_REL.strip().format(blocks=blocks)
    program = FILL.format(mode=mode, init=init(model), files=files, rel=rel, done=done(model))
    printed, _ = run(vice, name, model, image, port, program + STATUS + FREE + MOVE)
    # A full hard disk's is 300 KB.
    if model not in HARD_DISKS:
        with open(os.path.join(DATA, "full-%s.txt" % model), "w") as f:
            f.write(sectors(image))
    return printed


def make(vice, model, extension, size, port):
    name = "make-" + model
    image = new_image(vice, "real-%s.%s" % (model, extension), model, size)
    mode = ':print#15,"u0>m1":gosub9000' if model == "1571" else ""
    rel = "" if model in NO_REL else MAKE_REL.strip()
    part = PARTITION if model == "1581" else ""
    program = MAKE.format(mode=mode, init=init(model), rel=rel, part=part, done=done(model)) + STATUS + FREE + MOVE
    printed, _ = run(vice, name, model, image, port, program)
    with open(os.path.join(DATA, "real-%s.txt" % model), "w") as f:
        f.write(sectors(image))
    return printed


def entry(name, kind=0x82, blocks=1, extra=b""):
    """A directory entry. `name` is padded, so what follows 0xA0 in it is after
    the closing quote."""
    e = bytes([kind, 1, 0]) + name.ljust(16, b"\xa0") + extra.ljust(9, b"\0") + blocks.to_bytes(2, "little")
    assert len(e) == 30
    return b"\0\0" + e


GEOS_EXTRA = bytes([1, 1, 0, 6, 88, 8, 19, 13, 35])

# Directories to list: the drive, the disk's name with what follows it in the
# header, and the entries. DOS displays the block count of an entry without
# reading the file, so the files aren't there.
LISTINGS = {
    "files": ("1541", b"GAMES".ljust(16, b"\xa0") + b"\xa0\xa0G1\xa02A", [
        entry(b"BOOT", blocks=1),
        entry(b"HIGH SCORES", 0x81, 10),
        entry(b"LEVELS", 0x84, 100),
        entry(b"SIXTEEN LETTERS!", 0x83, 664),
        entry(b"LOCKED", 0xC2, 35),
        entry(b"UNFINISHED", 0x02, 0),
        entry(b"BOTH", 0x42, 12),
        entry(b"DELETED", 0x80, 0),
        entry(b"TRAILING ", 0x82, 5),
        entry(b" LEADING", 0x82, 5),
    ]),
    "names": ("1541", b"MORE NAMES".ljust(16, b"\xa0") + b"\xa0\xa0MN\xa02A", [
        entry(b"AUTO\xa0,8,1", 0x82, 7),
        entry(b"SHIFTED\xa0\xc1\xc2\xd3", 0x82, 7),
        entry(b"FULL\xa0AFTER QUOTE", 0x82, 7),
        entry(b"QUO\"TE", 0x82, 7),
        entry(b"QUO\"T\xc5\xa0\xd8", 0x82, 7),
        entry(b"\xa0EMPTY", 0x82, 7),
        entry(b"\xa0" * 16, 0x82, 7),
        entry(b"Desk Top", 0x83, 120, GEOS_EXTRA),
    ]),
    "types-1541": ("1541", b"TYPES".ljust(16, b"\xa0") + b"\xc1\xa0\xc1\xc2\xff\xa0\xa0", [
        entry(b"FIVE", 0x85, 3),
        entry(b"SIX", 0xC6, 3),
        entry(b"SEVEN", 0x87, 3),
    ]),
    "types-1571": ("1571", b"TYPES".ljust(16, b"\xa0") + b"\xa0\xa0TY\xa02A", [
        entry(b"FIVE", 0x85, 3),
        entry(b"SIX", 0xC6, 3),
        entry(b"SEVEN", 0x87, 3),
    ]),
    "types-1581": ("1581", b"TYPES".ljust(16, b"\xa0") + b"\xa0\xa0TY\xa03D", [
        entry(b"SIX", 0xC6, 3),
        entry(b"SEVEN", 0x87, 3),
    ]),
    # Every byte but those that change what LIST does with the rest of the line,
    # which are in the next one.
    "low": ("1541", b"\x01\x05\x1c\"\x12".ljust(16, b"\xa0") + b"\xc1\xa0\x0112345", [
        entry(bytes(b if b not in (0x00, 0x0D, 0x22) else 0x2E for b in range(n, n + 16))) for n in range(0x00, 0x80, 16)
    ]),
    "high": ("1541", b"\xc1\xd3\xda\xde\xff\xa1".ljust(16, b"\xa0") + b"\xa0\xa0\xa0\xa0\xa0\xa0\xa0", [
        entry(bytes(b if b not in (0x8D, 0xA0) else 0x2E for b in range(n, n + 16))) for n in range(0x80, 0x100, 16)
    ]),
    "breaks": ("1541", b"SIXTEEN LETTERS!" + b"ABCDEFGHI", [
        entry(b"RETURN\rAFTER"),
        entry(b"SHIFT\x8dRETURN"),
        entry(b"NUL\0AFTER"),
        entry(b"NEXT"),
    ]),
    "1581": ("1581", b"PARTITIONS".ljust(16, b"\xa0") + b"\xa0\xa0PA\xa03D", [
        entry(b"BOOT", 0x82, 4),
        entry(b"BIG", 0x81, 1000),
        entry(b"BIGGER", 0x81, 3160),
        entry(b"DATA", 0x85, 400),
        entry(b"LOCKED DATA", 0xC5, 120),
        entry(b"UNFINISHED", 0x01, 0),
    ]),
    "empty": ("1571", b"NOTHING".ljust(16, b"\xa0") + b"\xa0\xa0NO\xa02A", []),
}


# Other listings: the listing above with the same disk or the disk DOS made for
# "make", what is sent to the drive first, and what is loaded.
SELECTED = {
    "pattern": ("files", "", "$:b*"),
    "pattern-one-character": ("files", "", "$:bo??"),
    "one-file": ("files", "", "$:levels"),
    "no-match": ("files", "", "$:nothing"),
    "partition": ("real-1581", "/0:data", "$"),
}


def make_listing(name, model, header, entries):
    """Makes a disk with a directory of files that aren't there."""
    extension, size = {d[0]: d[1:] for d in DRIVES}[model]
    image = bytearray(size)
    sector = lambda t, s: 256 * ((t - 1) * 40 + s if model == "1581" else 357 + s)
    with open(os.path.join(CLIENT, "src", "fs", "cbm", "empty-%s.txt" % model)) as f:
        for line in f:
            t, s, data = line.split()
            # The second side's directory track of a 1571.
            at = sector(int(t), int(s)) if t != "53" else 256 * (683 + 357 + int(s))
            image[at:at + 256] = bytes.fromhex(data)
    track, first, title = (40, 3, 4) if model == "1581" else (18, 1, 0x90)
    at = sector(track, 0) + title
    image[at:at + len(header)] = header
    for n in range(0, len(entries), 8):
        at = sector(track, first + n // 8)
        image[at:at + 256] = b"".join(entries[n:n + 8]).ljust(256, b"\0")
        image[at:at + 2] = bytes([track, first + n // 8 + 1] if n + 8 < len(entries) else [0, 0xFF])
    path = os.path.join(WORK, "%s.%s" % (name, extension))
    with open(path, "wb") as f:
        f.write(image)
    return path


def listing(vice, name, port):
    """Lists a directory on a C64. Returns the image and the screen."""
    disk, command, load = SELECTED.get(name, (name, "", "$"))
    if disk == "real-1581":
        path = os.path.join(WORK, "list-%s.d81" % name)
        shutil.copy(os.path.join(WORK, "real-1581.d81"), path)
        return capture(vice, name, "1581", path, command, load, port)
    model, header, entries = LISTINGS[disk]
    path = make_listing("list-" + name, model, header, entries)
    # A C64 leaves a 1571 in its one-sided mode.
    command = command or ("u0>m1" if model == "1571" else "")
    return capture(vice, name, model, path, command, load, port)


def capture(vice, name, model, path, command, load, port):
    keys = 'load"%s",8\\nlist\\n' % load
    if command:
        keys = 'open15,8,15,"%s":close15\\n' % command + keys
    c64 = Machine(vice, "list-" + name, model, path, port, ["-keybuf", keys])
    try:
        return path, *listed(c64, name)
    finally:
        c64.process.terminate()
        c64.process.wait()


def listed(c64, name):
    """The screen and the directory in the C64's memory, once it is listed."""
    # The listing's last lines, in screen codes.
    end = re.compile(rb"\x02\x0c\x0f\x03\x0b\x13 \x06\x12\x05\x05\. *\x12\x05\x01\x04\x19\.")
    for _ in range(60):
        c64.socket.sendall(b"g\n")
        time.sleep(0.3)
        screen = c64.memory(SCREEN, SCREEN + 999)
        if end.search(screen):
            break
    else:
        raise SystemExit("%s: the listing didn't end" % name)
    program = c64.memory(0x0801, 0x0801 + 1023)
    return screen, program


def lists(vice):
    os.makedirs(LISTED, exist_ok=True)

    failed = []

    def each(i, name):
        try:
            path, screen, program = listing(vice, name, 6320 + i)
        except SystemExit as e:
            failed.append(str(e))
            return
        with open(os.path.join(LISTED, "list-%s.txt" % name), "w") as f:
            f.write("".join(screen[n:n + 40].hex() + "\n" for n in range(0, 1000, 40)))
        # The client's test of a partition reads only the screen.
        if name != "partition":
            with open(os.path.join(LISTED, "program-%s.txt" % name), "w") as f:
                f.write(program[:program.index(b"BLOCKS FREE.") + 12].hex() + "\n")
        if name in LISTINGS:
            with open(os.path.join(LISTED, "disk-%s.txt" % name), "w") as f:
                f.write(sectors(path))

    threads = [threading.Thread(target=each, args=(i, n)) for i, n in enumerate([*LISTINGS, *SELECTED])]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    if failed:
        raise SystemExit("\n".join(failed))


# Names, and patterns to select from them. A name's block count is its place.
NAMES = [
    b"BOOT", b"BOO", b"BOTH", b"B", b"ABOOT", b"BOOTS", b"SIXTEEN LETTERS!", b"AB\xa0,8,1", b'Q"T', b"TRAIL ", b"B*", b"B?",
    b"XT", b" LEAD", b"B\xcf\xcfT", b"A*B", b"TXT", b"BB", b"AB", b"ABAB", b"TOO", b"OT", b"T", b"BOO T", b"A\xa0 B", b"BXB",
    b"AXA", b"ABC", b"ABCABC", b"\xc1\xc2", b"\xa0AFTER", b"\xa0" * 16,
]
PATTERNS = [
    "b*", "bo??", "boo?", "?", "*", "??", "*t", "b*t", "boo", "boot*", "boot?", "*ot", "?o*", "sixteen letters!",
    "sixteen letters!x", "sixteen letters*", "sixteen letters?", "ab", "ab*", "ab?", "q*", "q?t", "trail", "trail?", "b**",
    "b?*", "*?", "?*t", "b*x", "a*b", "* ", "bo*o*", "*b*", "t*t", "b*b", "ab*b", "ab*ab", "*b", "*1", "bo*oot", "bo*ot",
    "boot*boot", "sixteen*rs!", "*rs!", "sixteen letters*!", "sixteen letters!*", "sixteen letters!*x", "*sixteen letters!",
    "*o?", "*?t", "*?????", "*o", "a*?", "a*??", "*bc", "abc*abc", "*a?", "ot*ot", "?*?", "*xt", "*toot", "*? b", "a? b",
    "a?", "*????????????????", "???????????????*", "????????????????", "????????????????*",
]
# A byte for each pattern and name, set if the drive selects the name.
SELECTIONS = 0xC100

SELECT = """
10 print chr$(147):for i=0 to {bytes}:poke {at}+i,0:next
20 open15,8,15{mode}
30 for p=0 to {last}:read p$:open1,8,0,"$:"+p$:get#1,a$,a$
40 get#1,a$,a$:if st then close1:next:poke49152,1:end
50 get#1,a$,b$:n=asc(a$+chr$(0)):q=0
60 get#1,a$:if a$="" then 90
70 if a$=chr$(34) then q=1
80 goto60
90 if q=1 and n>0 then poke {at}+p*{names}+n-1,1
100 goto40
"""


def selections(vice, model, port):
    """The places of the names the drive selects for each pattern."""
    header = b"PATTERNS".ljust(16, b"\xa0") + b"\xa0\xa0PT\xa0" + (b"3D" if model == "1581" else b"2A")
    name = "patterns-" + model
    image = make_listing(name, model, header, [entry(n, blocks=i) for i, n in enumerate(NAMES, 1)])
    size = len(PATTERNS) * len(NAMES)
    program = SELECT.format(bytes=size - 1, at=SELECTIONS, last=len(PATTERNS) - 1, names=len(NAMES),
                            mode=':print#15,"u0>m1"' if model == "1571" else "")
    program += "".join('%d data "%s"\n' % (200 + i, p) for i, p in enumerate(PATTERNS))
    c64 = Machine(vice, name, model, image, port, basic(vice, name, program))
    try:
        c64.wait()
        data = c64.memory(SELECTIONS, SELECTIONS + size - 1)
    finally:
        c64.process.terminate()
        c64.process.wait()
    rows = [data[i:i + len(NAMES)] for i in range(0, size, len(NAMES))]
    return [[i for i, b in enumerate(row, 1) if b] for row in rows]


def patterns(vice):
    """Stores a line for each pattern: what a 1541, 1571 and 1581 select."""
    results = {}

    def each(i, model):
        results[model] = selections(vice, model, 6340 + i)

    threads = [threading.Thread(target=each, args=(i, d[0])) for i, d in enumerate(DRIVES)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    if len(results) != len(DRIVES):
        raise SystemExit("FAILED")
    with open(os.path.join(DATA, "patterns.txt"), "w") as f:
        for n in NAMES:
            f.write(n.ljust(16, b"\xa0").hex() + "\n")
        for i, p in enumerate(PATTERNS):
            found = (",".join(map(str, results[d[0]][i])) for d in DRIVES)
            f.write("|".join([p, *found]) + "\n")


def contents(size, seed):
    """The contents the client's tests give a file."""
    return bytes((i * 2654435761 + seed & 0xFFFFFFFF) >> 13 & 0xFF for i in range(size))


def totals(data):
    """What CHECK prints for a file."""
    return "%d %d" % (len(data), sum(b * (1 + (n & 7)) for n, b in enumerate(data, 1)))


def written(model, extension):
    return os.path.join(WRITTEN, "written-%s.%s" % (model, extension))


def copy(model, extension, name):
    image = os.path.join(WORK, "%s.%s" % (name, extension))
    shutil.copy(written(model, extension), image)
    return image, ':print#15,"u0>m1":gosub9000' if model == "1571" else ""


def check(vice, model, extension, size, port):
    """Fails unless the drive reads the files and its V changes nothing."""
    name = "check-" + model
    image, mode = copy(model, extension, name)
    long = model in LONG_REL
    rel = ("" if model in NO_REL else CHECK_REL.strip()) + (CHECK_LONG_REL.rstrip() if long else "")
    part = CHECK_PARTITION if model == "1581" else ""
    program = CHECK.format(mode=mode, rel=rel, part=part, done=done(model))
    printed, _ = run(vice, name, model, image, port, program + STATUS + FREE + MOVE)
    want = [totals(contents(100, 1)), totals(contents(5000, 4)), totals(contents(508, 6))]
    want += [] if model in NO_REL else ["RECORD 1", "RECORD 450", "RECORD 900"]
    want += ["RECORD 721", "RECORD 1000"] if long else []
    want += [totals(contents(3000, 5))] if model == "1581" else []
    got = [p for p in printed if p in want]
    if got != want:
        printed.append("FAILED: read %s, not %s" % (got, want))
    before, after = open(written(model, extension), "rb").read(), open(image, "rb").read()
    # DOS 1 leaves part of a directory's text after the end of the disk's name and ID.
    unused = range(357 * 256 + 0xAB, 358 * 256) if model == "2040" else ()
    changed = ["%d+%d" % divmod(i, 256) for i in range(size) if before[i] != after[i] and i not in unused]
    if changed:
        printed.append("FAILED: V changed %s" % changed[:20])
    return printed


def change(vice, model, extension, size, port):
    """Fails unless the drive's own changes can be read and V agrees with the map. DOS 1
    can't add to a file."""
    name = "change-" + model
    image, mode = copy(model, extension, name)
    rel = "" if model in NO_REL else CHANGE_REL.strip()
    append = "" if model == "2040" else APPEND.strip()
    program = CHANGE.format(mode=mode, rel=rel, append=append, done=done(model)) + STATUS + FREE + MOVE
    printed, _ = run(vice, name, model, image, port, program)
    free = [p for p in printed if p.startswith("FREE")]
    if len(free) != 2 or free[0] != free[1]:
        printed.append("FAILED: V changed the free blocks")
    want = [] if model == "2040" else ["RECORD 900", "NEW RECORD", "MORE"]
    got = [p for p in printed if p in want]
    if got != want:
        printed.append("FAILED: read %s, not %s" % (got, want))
    return printed


def geos(vice):
    """GEOS files from cc65, on a disk c1541 wrote."""
    image = os.path.join(WORK, "geos.d64")
    command = [os.path.join(vice, "c1541"), "-format", "geos,gs", "d64", image]
    for name in ("records", "single"):
        cvt = os.path.join(DATA, name + ".cvt")
        sources = []
        # The compiler puts its output next to the source.
        for source in (name + "res.grc", name + ".c"):
            sources.append(os.path.join(WORK, source))
            shutil.copy(os.path.join(CLIENT, "test", "geos", source), sources[-1])
        subprocess.run(["cl65", "-t", "geos-cbm", "-O", "-o", cvt] + sources, check=True, cwd=WORK)
        command += ["-geoswrite", cvt]
    subprocess.run(command, check=True, stdout=subprocess.DEVNULL)
    with open(os.path.join(DATA, "geos-1541.txt"), "w") as f:
        f.write(sectors(image))


def main():
    drives = DRIVES + PET_DRIVES
    only = sys.argv[3:]
    if len(sys.argv) < 3 or sys.argv[1] not in ("make", "geos", "list", "patterns", "check"):
        raise SystemExit(__doc__)
    if only and (sys.argv[1] not in ("make", "check") or only[0] not in [d[0] for d in drives] or only[1:]):
        raise SystemExit(__doc__)
    vice = sys.argv[2]
    os.makedirs(WORK, exist_ok=True)
    os.makedirs(DATA, exist_ok=True)
    if sys.argv[1] == "geos":
        geos(vice)
        return
    if sys.argv[1] == "list":
        lists(vice)
        return
    if sys.argv[1] == "patterns":
        patterns(vice)
        return
    drives = [d for d in drives if not only or d[0] == only[0]]
    jobs = [(f, d) for d in drives for f in ((make, fill) if sys.argv[1] == "make" else (check, change))]
    results = [None] * len(jobs)

    def each(i, job, drive):
        started = time.monotonic()
        try:
            results[i] = job(vice, *drive, 6300 + i)
            results[i].append("%d seconds" % (time.monotonic() - started))
        except SystemExit as e:
            results[i] = [str(e)]

    threads = [threading.Thread(target=each, args=(i, *j)) for i, j in enumerate(jobs)]
    for t in threads:
        t.start()
        if only:
            t.join()
    for t in threads:
        t.join()
    for (job, drive), printed in zip(jobs, results):
        print(job.__name__, drive[0])
        for p in printed:
            print("  " + p)
    if any(p.startswith("FAILED") for printed in results for p in printed):
        raise SystemExit("FAILED")


if __name__ == "__main__":
    main()
