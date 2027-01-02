#!/usr/bin/env python3
"""Runs the client, or-dm, against a disk manager ROM in MAME.

usage: run_client.py <arm> <image> <rom-dir>

<arm>, <image> and <rom-dir> are as for dm_run.sh.  MAME runs the image with
drives 8 and 9, which are 1541s unless CBM_DRIVE is another, and dm_link.lua joins its RBCP pipes to files.  This script
relays the files to and from a pseudo-terminal, which is or-dm's serial port.

  read-disk of drive 8 must match its disk.
  read-disk of a disk with one bad sector must report that sector and no other,
  and the rest must match.  The file must have an error byte for each sector.
  write-disk to drive 9 must match once MAME saves its disk.
  copy-floppy from drive 8 to drive 9 must match drive 8's disk.
  format --quick of drive 9 must leave an empty directory with the new name.
  format of drive 9 must leave a disk that reads back as an empty one, with the new
  name and ID.  This is full.
  test-floppy of drive 9 must find no bad sectors.  This is test.
  write-disk of a D71 to a one-sided disk in a 1571 must format both sides, and read
  back.  This is grow.
  format --image must create a disk that the drive can use.  This is image.
  put, ls, get and rm of a file on drive 9.  This is files.
  No command drives a 1541's head against its stop more than once.

After a full format MAME can stop responding when it saves a D64, D71 or D81, which it
does each time the drive's motor stops.  So full, test and grow don't use the disk that
is saved.  MAME always saves its own format, MFI.  With --unformatted, full and test
have an unformatted disk in it, and --mfi is a disk for full, test and grow.

--commands selects some of read, bad, write, copy, format, full, test, grow, image
and files.  The default is the first five.  --image is the kind
of disk, d64, d71 or d81.  The default is the largest the drive has.  bad requires
d64, because MAME has no format for a bad sector on the others.  --client is another
build of or-dm.  --limit is the seconds of real time before a run of MAME is stopped,
1800 by default.  Logs and disks are in the ROM's build/client-<arm>/.

The client's timeouts are in real time, so a copy can fail on a computer that is too busy
to run MAME at close to full speed.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import sys

# Nothing is written outside build/, bytecode included.
sys.dont_write_bytecode = True

import argparse
import os
import random
import select
import shutil
import signal
import subprocess
import threading
import time
import tty

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
CLIENT = os.path.join(REPO, "client", "build", "release", "or-dm")

IN_CHANNEL = 512                        # One ROM's channel 1

# Neither the first sector of its track nor the first the ROM reads after it.
BAD = (3, 5)
# A D64's error bytes: for a sector that was read, and for DOS error 23, which is BAD's.
READ, ERROR_23 = 1, 5

started = time.monotonic()
failures = 0
running = None                          # the Mame that is running


def say(text):
    print("[test] %6.1f %s" % (time.monotonic() - started, text), flush=True)


def check(ok, text):
    global failures
    if not ok:
        failures += 1
    say(("ok    " if ok else "FAIL  ") + text)


def read_file(path):
    with open(path, "rb") as f:
        return f.read()


class Relay(threading.Thread):
    """Between dm_link.lua's files and the pseudo-terminal."""

    def __init__(self, link, master):
        super().__init__(daemon=True)
        self.link, self.master, self.stopping = link, master, False

    def rom_has_read(self):
        try:
            return int(read_file(os.path.join(self.link, "to_rom.read")))
        except (OSError, ValueError):
            return 0

    def run(self):
        out = open(os.path.join(self.link, "to_rom"), "ab", buffering=0)
        inp = open(os.path.join(self.link, "from_rom"), "rb", buffering=0)
        sent, pending = 0, b""
        while not self.stopping:
            room = IN_CHANNEL - (sent - self.rom_has_read())
            pending += inp.read(65536) or b""
            r, w, _ = select.select([self.master] if room > 0 else [],
                                    [self.master] if pending else [], [], 0.001)
            try:
                if r:
                    data = os.read(self.master, room)
                    out.write(data)
                    sent += len(data)
                if w:
                    pending = pending[os.write(self.master, pending):]
            except BlockingIOError:
                pass


class Layout:
    """The sectors of a D64, D71 or D81, and a disk's header and directory."""

    TRACKS = {"d64": 35, "d71": 70, "d81": 80}

    def __init__(self, image):
        self.image, self.tracks = image, self.TRACKS[image]
        self.sectors = sum(self.sectors_in(t) for t in range(1, self.tracks + 1))
        self.header = self.at(40 if image == "d81" else 18, 0)
        self.name = self.header + (4 if image == "d81" else 0x90)
        self.directory = self.header + (3 if image == "d81" else 1) * 256

    def sectors_in(self, track):
        if self.image == "d81":
            return 40
        track = (track - 1) % 35 + 1
        return 21 if track < 18 else 19 if track < 25 else 18 if track < 31 else 17

    def at(self, track, sector):
        return (sum(self.sectors_in(t) for t in range(1, track)) + sector) * 256

    def free(self, track):
        n = self.sectors_in(track)
        return ((1 << n) - 1).to_bytes((n + 7) // 8, "little")

    def random(self, rng, name, disk_id):
        """Random sectors with a valid header, block availability map and an empty
        directory."""
        disk = bytearray(rng.randbytes(self.sectors * 256))

        def put(at, data):
            disk[at:at + 256] = data.ljust(256, b"\0")

        label = name.ljust(16, b"\xa0") + b"\xa0\xa0" + disk_id
        if self.image == "d81":
            put(self.header, b"\x28\x03D\0" + label + b"\xa03D\xa0\xa0")
            for half, link in enumerate((b"\x28\x02", b"\0\xff")):
                free = b"".join(b"\x28" + self.free(t)
                                for t in range(1 + half * 40, 41 + half * 40))
                put(self.header + 256 * (1 + half),
                    link + b"D\xbb" + disk_id + b"\xc0" + bytes(9) + free)
        else:
            count = lambda t: bytes([self.sectors_in(t)])
            two = self.image == "d71"
            first = (b"\x12\x01A" + (b"\x80" if two else b"\0")
                     + b"".join(count(t) + self.free(t) for t in range(1, 36))
                     + label + b"\xa02A" + b"\xa0" * 4)
            if two:
                first = first.ljust(0xDD, b"\0") + b"".join(map(count, range(36, 71)))
                put(self.at(53, 0), b"".join(map(self.free, range(36, 71))))
            put(self.header, first)
        put(self.directory, b"\0\xff")
        return bytes(disk)


def same_sectors(want, got):
    return sum(want[i:i + 256] == got[i:i + 256]
               for i in range(0, len(want), 256))


class Mame:
    def __init__(self, args, work, disks, bad=None, blank=False):
        self.link = os.path.join(work, "link")
        shutil.rmtree(self.link, ignore_errors=True)
        os.makedirs(self.link)
        for name in ("to_rom", "from_rom"):
            open(os.path.join(self.link, name), "wb").close()
        if bad:
            shutil.copy(disks[0], os.path.join(self.link, "bad.d64"))
        target, base, drive, expansion = args.stage
        env = dict(os.environ, SDL_VIDEODRIVER="dummy", CBM_LINK=self.link,
                   CBM_TEST=HERE, CBM_TARGET=target, CBM_ROM_BASE=base,
                   CBM_EXP=expansion, CBM_BAD="%d %d" % bad if bad else "",
                   CBM_BLANK="9" if blank else "", CBM_IMAGE=args.image,
                   CBM_IMAGE2="" if args.arm == "c64-combined"
                   else args.image.replace("image1.bin", "image2.bin"))
        cmd = [os.environ.get("MAME", "mame"), target]
        if expansion not in ("", "none"):
            cmd += ["-exp", expansion]
        cmd += ["-iec8", drive, "-iec9", args.drive9 or drive,
                "-flop1", disks[0], *([] if blank else ["-flop2", disks[1]]),
                "-rompath", args.rompath, "-video", "none", "-sound", "none",
                "-skip_gameinfo", "-nothrottle", "-seconds_to_run", "200000",
                "-cfg_directory", os.path.join(work, "cfg"),
                "-nvram_directory", os.path.join(work, "nvram"),
                "-snapshot_directory", work,
                "-autoboot_script", os.path.join(HERE, "dm_link.lua")]
        self.log = open(os.path.join(work, "mame.log"), "ab")
        # MAME can be a wrapper, so it has a process group, and all of it is killed.  The
        # watcher kills it when this script ends, however that happens.
        self.client = None              # the or-dm that is running
        self.over = False               # after the limit
        self.proc = subprocess.Popen(cmd, env=env, stdout=self.log,
                                     stderr=subprocess.STDOUT, start_new_session=True)
        self.watcher = subprocess.Popen(
            ["sh", "-c", 'read _; kill -9 -- "-$1"', "sh", str(self.proc.pid)],
            stdin=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
        self.limit = threading.Timer(args.limit, self.too_long, [args.limit])
        self.limit.daemon = True
        self.limit.start()
        master, slave = os.openpty()
        tty.setraw(master)
        tty.setraw(slave)
        os.set_blocking(master, False)
        self.fds = (master, slave)
        self.port = os.ttyname(slave)
        self.relay = Relay(self.link, master)
        self.relay.start()

    def knocks(self):
        try:
            return int(read_file(os.path.join(self.link, "knocks")))
        except (OSError, ValueError):
            return 0

    def kill(self):
        try:
            os.killpg(self.proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass                        # it has ended

    def too_long(self, limit):
        """or-dm can wait for the disk manager for ever, so it is stopped too."""
        self.over = True
        self.kill()
        if self.client:
            self.client.kill()
        check(False, "MAME was stopped after %d s" % limit)

    def stop(self, saves=True):
        """MAME saves the disks as it exits.  With saves false it can fail to."""
        open(os.path.join(self.link, "stop"), "wb").close()
        try:
            self.proc.wait(60 if saves else 10)
        except subprocess.TimeoutExpired:
            if saves:
                check(False, "MAME didn't stop")
        self.limit.cancel()
        self.kill()
        self.proc.wait()
        self.watcher.kill()
        self.watcher.wait()
        self.relay.stopping = True
        self.relay.join()
        for fd in self.fds:
            os.close(fd)


def client(mame, work, *command, fails=False):
    """Runs or-dm.  Returns its output, or None if it didn't exit as expected."""
    say("or-dm " + " ".join(os.path.basename(c) for c in command))
    begun, knocks = time.monotonic(), mame.knocks()
    with subprocess.Popen([CLIENT, command[0], "--serial", mame.port, *command[1:]],
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as p:
        mame.client = p
        try:
            if mame.over:
                p.kill()
            text = p.stdout.read().decode("utf-8", "replace").replace("\r", "\n")
        except BaseException:
            p.kill()
            raise
    with open(os.path.join(work, "client.log"), "a") as f:
        f.write("$ or-dm %s\n%s\n" % (" ".join(command), text))
    lines = [l for l in text.split("\n") if l.strip()]
    for line in lines[-4:]:
        print("         " + line)
    check((p.returncode != 0) == fails, "%s exited with status %d after %.0f s"
          % (command[0], p.returncode, time.monotonic() - begun))
    knocks = mame.knocks() - knocks
    check(knocks <= 1, "%d against the stop" % knocks)
    return text if (p.returncode != 0) == fails else None


COMMANDS = ("two", "alone", "five", "read", "bad", "write", "copy", "format", "full", "test", "grow",
            "image", "files")


def stopped(number, _):
    if running:
        running.kill()
    sys.exit("stopped by %s" % signal.Signals(number).name)


def main():
    global running
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, stopped)
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("arm")
    parser.add_argument("image")
    parser.add_argument("rom_dir")
    parser.add_argument("--commands")
    parser.add_argument("--image", dest="kind", choices=sorted(Layout.TRACKS))
    parser.add_argument("--unformatted", action="store_true")
    parser.add_argument("--mfi")
    parser.add_argument("--client", default=CLIENT)
    parser.add_argument("--limit", type=int, default=1800)
    args = parser.parse_args()
    drive = os.environ.setdefault("CBM_DRIVE", "1541")
    kind = args.kind or {"1571": "d71", "1581": "d81"}.get(drive, "d64")
    layout = Layout(kind)
    globals()["CLIENT"] = args.client
    if not os.path.exists(CLIENT):
        sys.exit("%s not found — use cargo build --release in client/" % CLIENT)

    build = os.path.dirname(os.path.abspath(args.image))
    work = os.path.join(build, "client-" + args.arm)
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work)
    stage = subprocess.run([os.path.join(HERE, "dm_run.sh"), args.arm, args.image,
                            work, args.rom_dir], env=dict(os.environ, CBM_RUNS="stage"),
                           capture_output=True, text=True)
    if stage.returncode != 0:
        sys.exit(stage.stderr.strip())
    args.stage = (stage.stdout.rstrip("\n").split(" ") + [""])[:4]
    args.rompath = os.path.join(work, "test-" + args.arm, "roms")
    # CBM_DRIVE9 is drive 9's model, if it isn't CBM_DRIVE
    args.drive9, other = None, os.environ.get("CBM_DRIVE9")
    if other:
        os.makedirs(work + "/9")
        stage = subprocess.run([os.path.join(HERE, "dm_run.sh"), args.arm, args.image, work + "/9", args.rom_dir],
                               env=dict(os.environ, CBM_RUNS="stage", CBM_DRIVE=other), capture_output=True, text=True)
        args.drive9 = stage.stdout.split(" ")[2]
        args.rompath += ";" + os.path.join(work, "9", "test-" + args.arm, "roms")

    rng = random.Random(int(os.environ.get("CBM_SEED") or "1"))
    disk8 = layout.random(rng, b"DRIVE 8", b"D8")
    kind9 = {"1571": "d71", "1581": "d81", "1541": "d64"}.get(other, kind)
    disk9 = Layout(kind9).random(rng, b"DRIVE 9", b"D9")
    new = layout.random(rng, b"NEW DISK", b"ND")
    both = Layout("d71")
    grown = both.random(rng, b"BOTH SIDES", b"BS")
    one_sided = bytearray(both.random(rng, b"ONE SIDE", b"OS"))
    one_sided[both.header + 3] = 0
    path8 = os.path.join(work, "drive8." + kind)
    path9 = os.path.join(work, "drive9." + kind9)
    commands = (args.commands or "read,bad,write,copy,format").split(",")
    if kind != "d64" and not args.commands:
        commands.remove("bad")
    for command in commands:
        if command not in COMMANDS:
            sys.exit("%s isn't one of the commands" % command)

    # A run of MAME for each command that changes a disk, because MAME saves the
    # disk when it exits.
    back = os.path.join(work, "back." + kind)
    for command in commands:
        for path, disk in ((path8, disk8),
                           (path9, one_sided if command == "grow" else disk9)):
            with open(path, "wb") as f:
                f.write(disk)
        if command == "image":
            os.remove(path9)
            made = subprocess.run([CLIENT, "format", "--image", path9, "--name", "MADE",
                                   "--id", "MD", "--yes"], stdin=subprocess.DEVNULL,
                                  capture_output=True, text=True)
            check(made.returncode == 0 and os.path.getsize(path9) == len(disk9),
                  "format --image makes a %s of %d bytes" % (kind, len(disk9)))
        if command in ("two", "alone", "five"):                    # MAME's 1541 can lose bits of what it writes, so its file is there before
            source = rng.randbytes(6000)
            with open(os.path.join(work, "source.prg"), "wb") as f:
                f.write(source)
            made = subprocess.run([CLIENT, "put", "--image", path8, "--yes", os.path.join(work, "source.prg"), "8:SOURCE"],
                                  stdin=subprocess.DEVNULL, capture_output=True, text=True)
            subprocess.run([CLIENT, "put", "--image", path9, "--yes", os.path.join(work, "source.prg"), "8:SOURCE"], stdin=subprocess.DEVNULL, capture_output=True)
            # MAME's 1541 can't write some sectors, and these move the file and its directory entry to others
            fill = os.path.join(work, "fill.prg")
            for p, k in (path8, kind), (path9, kind9):
                for n in range(8 if k == "d64" else 0):
                    with open(fill, "wb") as f:
                        f.write(rng.randbytes(700))
                    subprocess.run([CLIENT, "put", "--image", p, "--yes", fill, "8:FILL%d" % n], stdin=subprocess.DEVNULL, capture_output=True)
            check(made.returncode == 0, "drive 8's disk has SOURCE " + made.stderr.strip()[-80:])
        disks = (path8, path9)
        if args.mfi and command in ("full", "test", "grow"):
            disks = (path8, os.path.join(work, "drive9.mfi"))
            shutil.copy(args.mfi, disks[1])
        mame = Mame(args, work, disks, BAD if command == "bad" else None,
                    args.unformatted and command in ("full", "test"))
        running = mame
        try:
            if command == "read":
                copy = os.path.join(work, "read." + kind)
                client(mame, work, "read-disk", "--drive", "8", "--yes", copy)
                got = read_file(copy) if os.path.exists(copy) else b""
                check(got == disk8, "%d of %d sectors match drive 8's disk"
                      % (same_sectors(disk8, got), layout.sectors))
            elif command == "bad":
                copy = os.path.join(work, "bad.d64")
                text = client(mame, work, "read-disk", "--drive", "8", "--yes", copy,
                              fails=True)
                got = read_file(copy) if os.path.exists(copy) else b""
                at = layout.at(*BAD)
                rest = [i for i in range(0, len(disk8), 256)
                        if i != at and disk8[i:i + 256] != got[i:i + 256]]
                check(len(got) >= len(disk8) and not rest,
                      "%d of the other %d sectors match"
                      % (layout.sectors - 1 - len(rest), layout.sectors - 1))
                errors = bytearray([READ]) * layout.sectors
                errors[at // 256] = ERROR_23
                check(got[len(disk8):] == errors, "%d error bytes, and %d for track %d sector %d"
                      % (len(got) - len(disk8), got[len(disk8) + at // 256] if len(got) > len(disk8) + at // 256 else 0, *BAD))
                reports = [l.strip() for l in (text or "").split("\n") if "sector" in l.lower()
                           and "rack" in l]
                print("         " + "\n         ".join(reports))
                check(any("rack %d" % BAD[0] in l and "sector %d" % BAD[1] in l
                          for l in reports) and len(set(reports)) == 1,
                      "it reports track %d sector %d and no other" % BAD)
            elif command == "write":
                path = os.path.join(work, "new." + kind)
                with open(path, "wb") as f:
                    f.write(new)
                client(mame, work, "write-disk", "--drive", "9", "--yes", path)
            elif command == "five":
                # Five copies one after the other, and each finds both drives.  The file is read back after each
                found = lost = 0
                for n, (a, b) in enumerate([("8", "9"), ("9", "8"), ("8", "9"), ("9", "8"), ("8", "9")]):
                    name = "%s:COPY%d" % (b, n)
                    for c in (["cp", "--from-drive", a, "--to-drive", b, "--yes", a + ":SOURCE", name],
                              ["get", "--drive", b, "--yes", name, os.path.join(work, "got.prg")]):
                        if os.path.exists(os.path.join(work, "got.prg")):
                            os.remove(os.path.join(work, "got.prg"))
                        p = subprocess.run([CLIENT, c[0], "--serial", mame.port, *c[1:]], stdin=subprocess.DEVNULL,
                                           capture_output=True, timeout=800)
                        text = (p.stdout + p.stderr).decode("utf-8", "replace").replace("\r", "\n")
                        last = text.strip().split("\n")[-1]
                        check("not detected" not in text and "Detected drives" not in text, "%s: %s" % (" ".join(c[:1] + c[-2:]).replace(work + "/", ""), last if p.returncode else "right"))
                        if p.returncode and "READ ERROR" in last and (drive if b == "8" else other or drive) != "1581":
                            lost += 1           # MAME's 1541 loses bits of what it writes
                            break
                        check(p.returncode == 0, "exit status %d" % p.returncode)
                        if c[0] == "get":
                            check(os.path.exists(work + "/got.prg") and read_file(work + "/got.prg") == source, name + " has the same bytes")
                            found += 1
                # A D64 that MAME saves after a lost write can have other sectors wrong, so this is read before it ends
                for n in "89":
                    if os.path.exists(os.path.join(work, "got.prg")):
                        os.remove(os.path.join(work, "got.prg"))
                    client(mame, work, "get", "--drive", n, "--yes", n + ":SOURCE", os.path.join(work, "got.prg"))
                    check(os.path.exists(work + "/got.prg") and read_file(work + "/got.prg") == source, n + ":SOURCE is as it was")
                print("         %d copies right, and %d that MAME's 1541 lost" % (found, lost))
                check(found + lost == 5, "each copy is right, or its write is one that MAME's 1541 lost")
            elif command == "alone":
                path = os.path.join(work, "one.prg")
                with open(path, "wb") as f:
                    f.write(rng.randbytes(1500))
                client(mame, work, "put", "--drive", "8", "--yes", path, "8:SHORT")
            elif command == "two":
                # Both drives in one command, each read and written
                path, got = os.path.join(work, "one.prg"), os.path.join(work, "got.prg")
                short = rng.randbytes(1500)
                with open(path, "wb") as f:
                    f.write(short)
                def same(name, data):
                    if os.path.exists(got):
                        os.remove(got)
                    client(mame, work, "get", "--drive", name[0], "--yes", name, got)
                    check(os.path.exists(got) and read_file(got) == data, name + " has the same bytes")
                client(mame, work, "cp", "--from-drive", "8", "--to-drive", "9", "--yes", "8:SOURCE", "9:COPY")
                same("9:COPY", source)
                client(mame, work, "put", "--drive", "9", "--yes", path, "9:SHORT")
                client(mame, work, "cp", "--from-drive", "9", "--to-drive", "8", "--yes", "9:SHORT", "8:SHORT")
                same("8:SHORT", short)
            elif command == "copy":
                client(mame, work, "copy-floppy", "--from-drive", "8",
                       "--to-drive", "9", "--yes")
            elif command == "format":
                client(mame, work, "format", "--drive", "9", "--quick", "--name",
                       "QUICK", "--yes")
            elif command == "image":
                client(mame, work, "format", "--drive", "9", "--quick", "--name",
                       "QUICK", "--yes")
            elif command == "files":
                prg = rng.randbytes(5000)
                path = os.path.join(work, "boot.prg")
                with open(path, "wb") as f:
                    f.write(prg)
                client(mame, work, "put", "--drive", "9", "--yes", path, "9:")
                listing = client(mame, work, "ls", "--drive", "9", "9:") or ""
                check("BOOT" in listing.upper(), "ls has the file")
                out = os.path.join(work, "out.prg")
                client(mame, work, "get", "--drive", "9", "--yes",
                       "9:BOOT", out)
                check(os.path.exists(out) and read_file(out) == prg, "it is the same")
                client(mame, work, "rm", "--drive", "9", "9:BOOT")
                listing = client(mame, work, "ls", "--drive", "9", "9:")
                check(listing is not None and "BOOT" not in listing.upper(),
                      "ls doesn't have the file after rm")
            elif command == "full":
                if client(mame, work, "format", "--drive", "9", "--name", "FULL",
                          "--id", "FU", "--yes") is None:
                    continue
                client(mame, work, "read-disk", "--drive", "9", "--yes", back)
                got = read_file(back) if os.path.exists(back) else b""
                at = layout.name
                check(got[at:at + 20] == b"FULL".ljust(18, b"\xa0") + b"FU",
                      "the new name and ID")
                at = layout.directory
                check(got[at:at + 2] == b"\0\xff", "an empty directory")
                check(len(got) == len(disk9), "%d sectors" % (len(got) // 256))
            elif command == "test":
                client(mame, work, "test-floppy", "--drive", "9", "--passes", "1",
                       "--id", "TF", "--yes")
            elif command == "grow":
                path = os.path.join(work, "both.d71")
                with open(path, "wb") as f:
                    f.write(grown)
                if client(mame, work, "write-disk", "--drive", "9", "--yes",
                          path) is None:
                    continue
                back = os.path.join(work, "back.d71")
                client(mame, work, "read-disk", "--drive", "9", "--yes", back)
                got = read_file(back) if os.path.exists(back) else b""
                check(got == grown, "%d of %d sectors read back the same"
                      % (same_sectors(grown, got), len(grown) // 256))
        finally:
            mame.stop(command not in ("full", "test", "grow"))
        got = read_file(path9)
        if command in ("write", "copy"):
            want = new if command == "write" else disk8
            check(got == want, "%d of %d sectors match in the disk MAME saved"
                  % (same_sectors(want, got), layout.sectors))
        elif command in ("format", "image"):
            at = layout.name
            check(got[at:at + 16] == b"QUICK".ljust(16, b"\xa0"), "the new name")
            at = layout.directory
            check(got[at:at + 2] == b"\0\xff", "an empty directory")

    print("PASS" if failures == 0 else "FAIL")
    sys.exit(failures != 0)


if __name__ == "__main__":
    main()
