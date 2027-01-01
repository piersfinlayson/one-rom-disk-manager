#!/usr/bin/env python3
"""Runs the Disk Manager ROM on an emulated Amiga 600 against the client.

usage: run_pc.py <rom-dir> [--drive hd0|hd1] [--floppy]

MAME runs the built image with disks on IDE, and rbcp_dev_link.lua joins its
RBCP pipes to files.  This script relays those files to and from a
pseudo-terminal, and the client in client/ communicates with the Disk Manager ROM
through it and mounts the drive as disk.hdf.  The script then reads disk.hdf
whole and compares it with the disk MAME started with, writes known data at
several offsets and stops the client.  A second run of the client makes
partial-sector writes before any read, so it has to read those sectors from the
Amiga first.  The script then stops MAME and compares MAME's disk image with
what was written.

With --floppy the client works on floppy disks instead: DF0 holds a random
ADF and DF1 a random ADF MAME can't write to.  read-disk of DF1 must match its
ADF.  write-disk to DF0 must match once MAME takes the disk out.  write-disk to
DF1 must fail.  copy-floppy from DF1 to DF0 must match DF1, with two drives and
with the disks swapped in DF0.  A file cp copies on DF0 must match.  The shell
must follow DF0 to two other disks, and test-floppy must pass a new unformatted
disk and leave a volume info can read.

RBCP_TARGET, RBCP_HD0_KB, RBCP_HD1_KB, RBCP_SEED and RBCP_DIRTY are as
for run.sh.  RBCP_SECONDS is MAME's -seconds_to_run.  Logs, the disks and the
relayed bytes are left in ../build/pc.

macOS only, because the client mounts the disk over NFS there.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import sys

# Nothing is written outside build/, bytecode included.
sys.dont_write_bytecode = True

import argparse
import fcntl
import hashlib
import os
import random
import re
import select
import shutil
import signal
import socket
import subprocess
import threading
import time
import tty
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOP = os.path.dirname(HERE)
REPO = os.path.dirname(os.path.dirname(TOP))
BUILD = os.path.join(TOP, "build", "pc")
CLIENT_DIR = os.path.join(REPO, "client")
CLIENT = os.path.join(CLIENT_DIR, "build", "release", "or-dm")
IMAGE = os.path.join(TOP, "build", "amiga_dm.bin")
LUA = os.path.join(HERE, "rbcp_dev_link.lua")

MACHINE = "a600"
BIOS = "kick204"
SOCKET = "390979-01.u6"                 # 512 KB
KBD = "6570-036"                        # the keyboard MCU, a real dump

SECTOR = 512
IN_CHANNEL = 512                        # One ROM's channel 1
HELLO, READ, WRITE = 0x01, 0x04, 0x05
HEADER = 16

# Real seconds.
MOUNT_WAIT = 600
FLOPPY_WAIT = 3600
CLIENT_STOP_WAIT = 120
MAME_STOP_WAIT = 60

started = time.monotonic()


def say(fmt, *args):
    print("[test] %6.1f " % (time.monotonic() - started) + (fmt % args),
          flush=True)


def fail_setup(msg):
    print(msg, file=sys.stderr)
    sys.exit(1)


# ---------------------------------------------------------------------------
# The relay between rbcp_dev_link.lua's files and the pseudo-terminal
# ---------------------------------------------------------------------------
def write_count(path, n):
    with open(path + ".tmp", "w") as f:
        f.write(str(n))
    os.replace(path + ".tmp", path)


def read_count(path):
    try:
        with open(path) as f:
            return int(f.read())
    except (OSError, ValueError):
        return None


class Relay(threading.Thread):
    def __init__(self, link, master):
        super().__init__(daemon=True)
        self.link = link
        self.master = master
        self.to_pc = 0                  # bytes passed to the PC
        self.to_amiga = 0               # bytes passed to the Amiga
        self.stopping = False

    def run(self):
        out = open(os.path.join(self.link, "to_amiga"), "ab", buffering=0)
        inp = open(os.path.join(self.link, "from_amiga"), "rb", buffering=0)
        read_path = os.path.join(self.link, "to_amiga.read")
        sent_path = os.path.join(self.link, "from_amiga.sent")
        pending = b""
        while not self.stopping:
            consumed = read_count(read_path) or 0
            room = IN_CHANNEL - (self.to_amiga - consumed)
            inp.seek(self.to_pc + len(pending))
            pending += inp.read(65536) or b""
            r, w, _ = select.select([self.master] if room > 0 else [],
                                    [self.master] if pending else [], [],
                                    0.001)
            if r:
                try:
                    data = os.read(self.master, room)
                except BlockingIOError:
                    data = b""
                if data:
                    out.write(data)
                    self.to_amiga += len(data)
            if w:
                try:
                    n = os.write(self.master, pending)
                except BlockingIOError:
                    n = 0
                if n:
                    pending = pending[n:]
                    self.to_pc += n
                    write_count(sent_path, self.to_pc)


# ---------------------------------------------------------------------------
# Processes
# ---------------------------------------------------------------------------
class Echo(threading.Thread):
    """Saves a process's output to a log and prints the lines that match."""

    def __init__(self, proc, path, prefix, show):
        super().__init__(daemon=True)
        self.proc, self.path, self.prefix, self.show = proc, path, prefix, show
        self.lines = []

    def run(self):
        with open(self.path, "w") as log:
            for raw in self.proc.stdout:
                line = raw.decode("utf-8", "replace").rstrip("\n")
                log.write(line + "\n")
                log.flush()
                self.lines.append(line)
                if self.show(line):
                    print("%s %s" % (self.prefix, line), flush=True)

    def seen(self, text):
        return any(text in line for line in self.lines)


def mounted(mnt):
    out = subprocess.run(["mount"], capture_output=True, text=True).stdout
    return any((" on %s " % mnt) in line for line in out.splitlines())


class Client:
    """One run of the client, from start to the end of its mount."""

    def __init__(self, port_path, drive, mnt, log):
        self.mnt = mnt
        self.proc = subprocess.Popen(
            [CLIENT, "mount", "--serial", port_path, "--drive", drive,
             "--dir", mnt, "--port", str(free_port())],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            stdin=subprocess.DEVNULL, start_new_session=True)
        self.out = Echo(self.proc, log, "[client]", lambda l: True)
        self.out.start()

    def use(self, work):
        """Waits for the mount and runs `work`.  Returns whether it mounted
        and the failures seen."""
        try:
            deadline = time.monotonic() + MOUNT_WAIT
            while not self.out.seen(": mounted as ") and self.proc.poll() is None \
                    and time.monotonic() < deadline:
                time.sleep(0.2)
            if self.proc.poll() is not None:
                say("FAIL the client exited with status %d before mounting",
                    self.proc.returncode)
                return False, 1
            if not self.out.seen(": mounted as "):
                say("FAIL the client did not mount within %d s", MOUNT_WAIT)
                return False, 1
            say("mounted")
            return True, work()
        except KeyboardInterrupt:
            say("FAIL interrupted")
        except OSError as e:
            say("FAIL %s", e)
        return False, 1

    def stop(self):
        """Stops the client with SIGINT, which unmounts.  Returns False when it
        doesn't exit or the mount stays."""
        if self.proc.poll() is None:
            say("stopping the client")
            self.proc.send_signal(signal.SIGINT)
            try:
                self.proc.wait(CLIENT_STOP_WAIT)
            except subprocess.TimeoutExpired:
                say("FAIL the client has not exited %d s after SIGINT",
                    CLIENT_STOP_WAIT)
                return False
        self.out.join(5)
        say("the client exited with status %d", self.proc.returncode)
        if mounted(self.mnt):
            say("FAIL %s is still mounted after the client exited", self.mnt)
            return False
        return True


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def sha(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()[:16]


# ---------------------------------------------------------------------------
# Comparing
# ---------------------------------------------------------------------------
def differences(want, got, what):
    """Prints how `got` differs from `want`, and returns the count of sectors
    that differ."""
    if len(want) != len(got):
        say("FAIL %s is %d bytes and should be %d", what, len(got), len(want))
    bad = [s for s in range(min(len(want), len(got)) // SECTOR)
           if want[s * SECTOR:(s + 1) * SECTOR] != got[s * SECTOR:(s + 1) * SECTOR]]
    if not bad and len(want) == len(got):
        return 0
    say("FAIL %s: %d sectors differ", what, len(bad))
    for s in bad[:4]:
        a = s * SECTOR
        off = next(i for i in range(SECTOR) if want[a + i] != got[a + i])
        say("  sector %d first differs at byte %d", s, off)
        say("    want %s", want[a + off:a + off + 16].hex(" "))
        say("    got  %s", got[a + off:a + off + 16].hex(" "))
    return max(len(bad), 1)


def writes(sectors):
    """The writes made through disk.hdf: (offset, length) pairs."""
    return [
        (10 * SECTOR, SECTOR),                          # one sector
        ((sectors - 1) * SECTOR, SECTOR),               # the last sector
        (1000 * SECTOR + 37, 100),                      # part of one sector
        (1500 * SECTOR + 300, 700),                     # parts of two
        (200 * SECTOR, 200 * SECTOR),                   # over MAX_SECTORS
        (600 * SECTOR + 5, 150 * SECTOR),               # the same, unaligned
    ]


# ---------------------------------------------------------------------------
# The checks on the mounted disk
# ---------------------------------------------------------------------------
def checks(hdf, want, rng):
    """Reads disk.hdf whole and makes the writes.  `want` is what the disk
    holds, and is changed by every write.  Returns the failures seen."""
    failures = 0
    sectors = len(want) // SECTOR

    say("reading disk.hdf whole")
    t = time.monotonic()
    got = bytearray()
    with open(hdf, "rb", buffering=0) as f:
        while True:
            chunk = f.read(256 * 1024)
            if not chunk:
                break
            got += chunk
            say("  %d KB read", len(got) // 1024)
    secs = time.monotonic() - t
    say("read %d bytes in %.1f s, %.0f bytes a second", len(got), secs,
        len(got) / secs if secs else 0)
    failures += differences(bytes(want), got, "disk.hdf read whole")

    say("writing")
    fd = os.open(hdf, os.O_RDWR)
    try:
        for off, n in writes(sectors):
            data = rng.randbytes(n)
            t = time.monotonic()
            done = os.pwrite(fd, data, off)
            os.fsync(fd)
            secs = time.monotonic() - t
            if done != n:
                say("FAIL %d bytes at %d: pwrite wrote %d", n, off, done)
                failures += 1
            want[off:off + done] = data[:done]
            say("  %6d bytes at %8d, sectors %d-%d, in %.1f s", n, off,
                off // SECTOR, (off + n - 1) // SECTOR, secs)
        say("reading the writes back")
        for off, n in writes(sectors):
            back = os.pread(fd, n, off)
            if back != want[off:off + n]:
                say("FAIL %d bytes at %d read back differ", n, off)
                failures += 1
    finally:
        os.close(fd)
    return failures


def cold_writes(sectors):
    """The partial-sector writes of the second session.  Sector 1000 and the
    last sector were written by the first."""
    return [
        (1000 * SECTOR + 300, 50),
        (1200 * SECTOR + 200, 100),
        (1300 * SECTOR + 400, 300),                     # parts of two
        ((sectors - 1) * SECTOR + 500, 12),
    ]


def cold(hdf, want, rng):
    """Makes the partial-sector writes with nothing read yet.  Returns the
    failures seen."""
    failures = 0
    fd = os.open(hdf, os.O_RDWR)
    # Without this the NFS client reads the block around each write first,
    # and the client then has every sector cached.
    fcntl.fcntl(fd, fcntl.F_NOCACHE, 1)
    try:
        for off, n in cold_writes(len(want) // SECTOR):
            data = rng.randbytes(n)
            t = time.monotonic()
            done = os.pwrite(fd, data, off)
            os.fsync(fd)
            if done != n:
                say("FAIL %d bytes at %d: pwrite wrote %d", n, off, done)
                failures += 1
            want[off:off + done] = data[:done]
            say("  %6d bytes at %8d, sectors %d-%d, in %.1f s", n, off,
                off // SECTOR, (off + n - 1) // SECTOR, time.monotonic() - t)
    finally:
        os.close(fd)
    return failures


def read_first(to_amiga):
    """Checks that the second session READ every sector it wrote before the
    WRITE.  Its requests start at the first HELLO after any other request.
    Returns the failures seen."""
    stream = open(to_amiga, "rb").read()
    reqs = []
    i = 0
    while i + HEADER <= len(stream):
        if stream[i] != 0xA5:
            say("FAIL the bytes sent to the Amiga lose framing at %d", i)
            return 1
        n = (stream[i + 6] << 8) | stream[i + 7]
        reqs.append((stream[i + 1], stream[i + HEADER:i + HEADER + n]))
        i += HEADER + n + (4 if n else 0)
    types = [t for t, _ in reqs]
    start = next((k for k in range(1, len(reqs))
                  if types[k] == HELLO and types[k - 1] != HELLO), None)
    if start is None:
        say("FAIL no second session in the bytes sent to the Amiga")
        return 1
    read = set()
    reads = writes = 0
    failures = 0
    for message_type, p in reqs[start:]:
        if message_type not in (READ, WRITE):
            continue
        count = int.from_bytes(p[4:8], "big")
        lba = int.from_bytes(p[8:16], "big")
        span = set(range(lba, lba + count))
        if message_type == READ:
            read |= span
            reads += 1
            continue
        writes += 1
        if not span <= read:
            say("FAIL the second session wrote sectors %s before reading them",
                sorted(span - read))
            failures += 1
    say("the second session sent %d READs and %d WRITEs, every sector written "
        "read first" if not failures else
        "the second session sent %d READs and %d WRITEs", reads, writes)
    return failures


# ---------------------------------------------------------------------------
# Floppy disks
# ---------------------------------------------------------------------------
def run_client(args, log):
    """Runs one client command to the end.  Returns its status and
    output."""
    say("or-dm %s", " ".join(args))
    p = subprocess.run([CLIENT] + args, stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                       timeout=FLOPPY_WAIT)
    out = p.stdout.decode("utf-8", "replace")
    with open(log, "a") as f:
        f.write("$ or-dm %s\n%s[status %d]\n"
                % (" ".join(args), out, p.returncode))
    for line in out.splitlines():
        print("[client] %s" % line.split("\r")[-1], flush=True)
    return p.returncode, out


def change_df0(link, what):
    """Has rbcp_dev_link.lua change the disk in DF0 and waits until it has."""
    done = os.path.join(link, "df0.done")
    if os.path.exists(done):
        os.remove(done)
    path = os.path.join(link, "df0")
    with open(path + ".tmp", "w") as f:
        f.write(what)
    os.replace(path + ".tmp", path)
    deadline = time.monotonic() + 60
    while not os.path.exists(done):
        if time.monotonic() > deadline:
            raise OSError("MAME did not change the disk in DF0")
        time.sleep(0.1)


class Shell:
    """The client's shell on a pseudo-terminal."""

    PROMPT = re.compile(rb"> (\r|\x1b\[[0-9;?]*[A-Za-z])*$")

    def __init__(self, args, log):
        import pty
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.execv(CLIENT, [CLIENT] + args)
        self.log = open(log, "ab")
        self.out = b""

    def read(self, until, timeout=FLOPPY_WAIT):
        """Reads until `until` matches.  Returns what was read, or None."""
        got = b""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            r, _, _ = select.select([self.fd], [], [], 0.2)
            if not r:
                continue
            try:
                data = os.read(self.fd, 4096)
            except OSError:
                return None
            if not data:
                return None
            self.log.write(data)
            got += data
            if until.search(got):
                return got
        return None

    def run(self, line):
        """Runs a command and returns its output, without control codes."""
        os.write(self.fd, line.encode() + b"\r")
        got = self.read(self.PROMPT) or b""
        text = re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", got).decode("latin-1")
        for l in text.replace("\r", "").splitlines():
            print("[shell] %s" % l, flush=True)
        return text

    def end(self):
        """Ends the session with Ctrl-D.  Returns the exit status."""
        os.write(self.fd, b"\x04")
        self.read(re.compile(rb"$^"), 10)
        _, status = os.waitpid(self.pid, 0)
        os.close(self.fd)
        self.log.close()
        return os.waitstatus_to_exitcode(status)


def adf_writer(path, want):
    """Compares the ADF MAME wrote back with what was written.

    MAME's ADF writer (adf_format::save in src/lib/formats/ami_dsk.cpp) decodes
    each track into one uninitialised buffer and writes the buffer out.  It
    misses a sector whose header starts past the index, so that sector keeps
    what the buffer held: the previous track's copy, or anything at all on
    track 0.  rbcp_dev_disk.lua allows for the same.  Returns how many sectors
    were lost that way, and a list of the other sectors that differ.  Only one
    sector a track can be lost, so any more are in the list."""
    back, want = (open(p, "rb").read() for p in (path, want))
    sect = lambda b, n: b[n * SECTOR:(n + 1) * SECTOR]
    lost, wrong = 0, []
    for t in range(160):
        old = []
        for i in range(t * 11, t * 11 + 11):
            if sect(back, i) == sect(want, i):
                continue
            if t == 0 or sect(back, i) == sect(back, i - 11):
                old.append(i)
            else:
                wrong.append(i)
        lost += min(len(old), 1)
        wrong += old[1:]
    return lost, wrong


def floppy_checks(port, link, adf):
    """Runs the floppy commands.  Returns the failures."""
    failures = 0
    log = os.path.join(BUILD, "floppy.log")
    disks = os.path.dirname(adf["df0"])

    def expect(ok, what):
        nonlocal failures
        if ok:
            say("%s", what)
        else:
            say("FAIL %s", what)
            failures += 1

    def same(a, b):
        return open(a, "rb").read() == open(b, "rb").read()

    out = os.path.join(disks, "df1-read.adf")
    rc, _ = run_client(["read-disk", "--serial", port, "--drive", "df1", out], log)
    expect(rc == 0 and same(out, adf["df1.ref"]), "read-disk of DF1 matches its ADF")

    rc, _ = run_client(["write-disk", "--serial", port, "--yes", adf["new"]], log)
    expect(rc == 0, "write-disk to DF0 succeeded")
    back = os.path.join(disks, "df0-read.adf")
    rc, _ = run_client(["read-disk", "--serial", port, back], log)
    expect(rc == 0 and same(back, adf["new"]), "read-disk of DF0 matches what was written")
    change_df0(link, "")
    shutil.copyfile(adf["df0"], adf["df0"] + ".back")
    lost, wrong = adf_writer(adf["df0"] + ".back", adf["new"])
    say("MAME's DF0 ADF: %d sectors lost by MAME's ADF writer", lost)
    expect(not wrong, "MAME's DF0 ADF: %d sectors differ from what was written "
           "and are not explained by MAME's ADF writer %s" % (len(wrong), wrong))
    change_df0(link, adf["df0"])

    rc, text = run_client(["write-disk", "--serial", port, "--drive", "df1", "--yes",
                         adf["new"]], log)
    expect(rc == 1 and "DF1: write-protected" in text,
           "write-disk to the write-protected DF1 fails")

    pair = lambda a, b: ["--serial", port, "--from-drive", a, "--to-drive", b]
    rc, _ = run_client(["copy-floppy"] + pair("df1", "df0") + ["--yes"], log)
    expect(rc == 0, "copy-floppy from DF1 to DF0 succeeded")
    rc, _ = run_client(["read-disk", "--serial", port, "--yes", back], log)
    expect(rc == 0 and same(back, adf["df1.ref"]), "DF0 matches DF1's ADF")
    rc, text = run_client(["copy-floppy"] + pair("df0", "df1") + ["--yes"], log)
    expect(rc == 1 and "DF1: write-protected" in text,
           "copy-floppy to the write-protected DF1 fails")

    # One drive: DF0's disk is read, a new one put in and written.
    sh = Shell(["copy-floppy"] + pair("df0", "df0"), os.path.join(BUILD, "swap.log"))
    swap = re.compile(rb"press Enter\. ")
    expect(sh.read(swap) is not None, "copy-floppy in one drive asks for the disk")
    change_df0(link, "create " + os.path.join(disks, "swap.adf"))
    ask = re.compile(rb"press Enter\. |\[y/N\] ")
    got = b""
    for _ in range(5):
        os.write(sh.fd, b"\r")
        got = sh.read(ask) or b""
        if b"[y/N]" in got:
            break
        time.sleep(3)
    expect(b"[y/N]" in got, "copy-floppy finds the new disk")
    os.write(sh.fd, b"y\r")
    sh.read(re.compile(rb"$^"), FLOPPY_WAIT)
    _, status = os.waitpid(sh.pid, 0)
    os.close(sh.fd)
    sh.log.close()
    expect(os.waitstatus_to_exitcode(status) == 0, "copy-floppy in one drive succeeded")
    rc, _ = run_client(["read-disk", "--serial", port, "--yes", back], log)
    expect(rc == 0 and same(back, adf["df1.ref"]), "the swapped disk matches DF1's ADF")

    rc, _ = run_client(["format", "--serial", port, "--drive", "df0", "--name", "One",
                      "--yes"], log)
    expect(rc == 0, "format of DF0 succeeded")

    data = os.path.join(disks, "cp.bin")
    with open(data, "wb") as f:
        f.write(os.urandom(20000))
    rc, _ = run_client(["put", "--serial", port, "--drive", "df0", data, "One:a"], log)
    expect(rc == 0, "put to One succeeded")
    rc, _ = run_client(["cp"] + pair("df0", "df0") + ["One:a", "One:b"], log)
    expect(rc == 0, "cp on DF0 succeeded")
    copied = os.path.join(disks, "cp.back")
    if os.path.exists(copied):
        os.remove(copied)
    rc, _ = run_client(["get", "--serial", port, "--drive", "df0", "One:b", copied], log)
    expect(rc == 0 and same(copied, data), "the file cp copied matches")

    sh = Shell(["shell", "--serial", port, "--drive", "df0"],
               os.path.join(BUILD, "shell.log"))
    expect(sh.read(Shell.PROMPT) is not None, "the shell started")
    expect("One" in sh.run("info"), "the shell is on One")
    change_df0(link, adf["alt"])
    expect("DF0: disk changed (Volume: Alt)" in sh.run("ls"), "the shell follows DF0 to Alt")
    # Not back to df0.adf: MAME rewrote it when the disk came out, and its ADF
    # writer can lose the boot block or the root block (see adf_writer).
    change_df0(link, adf["two"])
    expect("DF0: disk changed (Volume: Two)" in sh.run("ls"), "the shell follows DF0 to Two")
    expect(sh.end() == 0, "the shell ended with status 0")

    change_df0(link, "create " + adf["blank"])
    rc, text = run_client(["test-floppy", "--serial", port, "--yes", "--passes", "1"], log)
    expect(rc == 0 and "DF0: passed" in text and "Formatted DF0\n  Volume: Empty" in text,
           "test-floppy passes a new disk and formats it")
    rc, text = run_client(["info", "--serial", port, "--drive", "df0"], log)
    expect(rc == 0 and "volume Empty" in text, "info finds the volume test-floppy wrote")
    return failures


# ---------------------------------------------------------------------------
# Running it
# ---------------------------------------------------------------------------
def stage(rom_dir, target):
    """Builds MAME's ROM set as run.sh does."""
    size = {"256": 262144, "512": 524288}.get(target)
    if size is None:
        fail_setup("RBCP_TARGET must be 256 or 512")
    if not os.path.isfile(IMAGE):
        fail_setup("%s not found — use make to build it" % IMAGE)
    # The Makefile writes the same file name whichever size it built.
    have = os.path.getsize(IMAGE)
    if have != size:
        fail_setup("%s is %d bytes and a %s KB build is %d\nuse: make ROM_KB=%s"
                   % (IMAGE, have, target, size, target))
    if not os.path.isfile(os.path.join(rom_dir, KBD)):
        fail_setup("%s is missing: %s\nthat is the Amiga keyboard MCU, and no "
                   "a600 starts without it\nit comes with a MAME ROM set for the "
                   "Amiga 500" % (rom_dir, KBD))
    with open(IMAGE, "rb") as f:
        rom = f.read()
    roms = os.path.join(BUILD, "mame-roms")
    os.makedirs(roms)
    # The A600 socket holds 512 KB.  A 256 KB build goes in twice.
    with zipfile.ZipFile(os.path.join(roms, MACHINE + ".zip"), "w") as z:
        z.write(os.path.join(rom_dir, KBD), KBD)
        z.writestr(SOCKET, rom * (524288 // len(rom)))
    return roms


def make_disk(name, kb):
    """Random sectors.  MAME writes to the .hd copy and the .img stays as it
    was made.  MAME sets a raw image to 16 heads and 32 sectors a track, so a
    disk is a whole number of 256 KB cylinders."""
    if kb % 256 or kb < 1024:
        fail_setup("a disk is a whole number of 256 KB cylinders and at least "
                   "1024 KB, not %d KB" % kb)
    disks = os.path.join(BUILD, "disks")
    os.makedirs(disks, exist_ok=True)
    img = os.path.join(disks, name + ".img")
    with open(img, "wb") as f:
        f.write(os.urandom(kb * 1024))
    shutil.copyfile(img, os.path.join(disks, name + ".hd"))
    return img, os.path.join(disks, name + ".hd")


def main():
    ap = argparse.ArgumentParser(description="Runs the Disk Manager ROM in MAME "
                                 "against the client.")
    ap.add_argument("rom_dir", help="holds the Amiga ROM files under the "
                    "names MAME uses for them")
    ap.add_argument("--drive", choices=["hd0", "hd1"], default="hd0",
                    help="the drive the client mounts.  hd1 adds a second "
                    "disk.")
    ap.add_argument("--floppy", action="store_true",
                    help="run the floppy commands instead of mounting a drive")
    args = ap.parse_args()

    if sys.platform != "darwin":
        fail_setup("this test runs on macOS only")
    if not os.path.isdir(args.rom_dir):
        fail_setup("%s: not a directory" % args.rom_dir)
    if shutil.which("mame") is None:
        fail_setup("mame is not installed")
    if not os.access(CLIENT, os.X_OK):
        fail_setup("%s not found — build it with cargo build --release in %s"
                   % (CLIENT, CLIENT_DIR))

    # Never clear a directory that is still mounted.
    mnt = os.path.join(BUILD, "mnt")
    if mounted(mnt):
        fail_setup("%s is mounted from an earlier run" % mnt)
    shutil.rmtree(BUILD, ignore_errors=True)
    os.makedirs(BUILD)

    roms = stage(args.rom_dir, os.environ.get("RBCP_TARGET", "256"))
    disks = {"hd0": make_disk(
        "hd0", int(os.environ.get("RBCP_HD0_KB", "2048")))}
    attach = ["-ata:0", "hdd", "-hard1", disks["hd0"][1]]
    if args.drive == "hd1":
        disks["hd1"] = make_disk(
            "hd1", int(os.environ.get("RBCP_HD1_KB", "1024")))
        attach += ["-ata:1", "hdd", "-hard2", disks["hd1"][1]]

    adf = {}
    if args.floppy:
        for name in ("df0", "df1", "new"):
            adf[name] = os.path.join(BUILD, "disks", name + ".adf")
            with open(adf[name], "wb") as f:
                f.write(os.urandom(901120))
        adf["df1.ref"] = adf["df1"] + ".ref"
        shutil.copyfile(adf["df1"], adf["df1.ref"])
        os.chmod(adf["df1"], 0o444)
        for name in ("alt", "two"):
            adf[name] = os.path.join(BUILD, "disks", name + ".adf")
            with open(adf[name], "wb") as f:
                f.write(bytes(901120))
            subprocess.run([CLIENT, "format", "--image", adf[name], "--name",
                            name.capitalize(), "--yes"], check=True,
                           stdout=subprocess.DEVNULL)
        adf["blank"] = os.path.join(BUILD, "disks", "blank.adf")
        attach += ["-fdc:1", "35dd", "-flop1", adf["df0"], "-flop2", adf["df1"]]

    link = os.path.join(BUILD, "link")
    os.makedirs(link)
    for name in ("to_amiga", "from_amiga"):
        open(os.path.join(link, name), "wb").close()
    os.makedirs(mnt)

    master, slave = os.openpty()
    tty.setraw(slave)
    os.set_blocking(master, False)
    port_path = os.ttyname(slave)
    relay = Relay(link, master)
    relay.start()

    say("client %s, sha256 %s", os.path.relpath(CLIENT, REPO), sha(CLIENT))
    say("image %s, sha256 %s", os.path.relpath(IMAGE, TOP), sha(IMAGE))

    # Without SDL_VIDEODRIVER=dummy MAME takes over the desktop.
    # -seconds_to_run ends the run if the stop file never does.
    env = dict(os.environ, SDL_VIDEODRIVER="dummy", RBCP_LINK=link)
    mame = subprocess.Popen(
        ["mame", MACHINE, "-bios", BIOS, "-rompath", roms] + attach +
        ["-video", "none", "-sound", "none", "-skip_gameinfo", "-nothrottle",
         "-seconds_to_run", os.environ.get("RBCP_SECONDS", "36000"),
         "-cfg_directory", os.path.join(BUILD, "mame-cfg"),
         "-nvram_directory", os.path.join(BUILD, "mame-nvram"),
         "-snapshot_directory", BUILD,
         "-autoboot_script", LUA],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        stdin=subprocess.DEVNULL, start_new_session=True)
    mame_out = Echo(mame, os.path.join(BUILD, "mame.log"), "[mame]",
                    lambda l: l.startswith("[dev]") or "error" in l.lower())
    mame_out.start()

    failures = 0
    want = bytearray(open(disks[args.drive][0], "rb").read())
    rng = random.Random(int(os.environ.get("RBCP_SEED", "1")))
    hdf = os.path.join(mnt, "disk.hdf")
    second = False
    if args.floppy:
        try:
            failures += floppy_checks(port_path, link, adf)
        except (OSError, subprocess.TimeoutExpired) as e:
            say("FAIL %s", e)
            failures += 1
    for n, (what, run) in enumerate([] if args.floppy else
                                    [("first", checks), ("second", cold)]):
        say("%s session", what)
        client = Client(port_path, args.drive, mnt,
                        os.path.join(BUILD, "client%d.log" % (n + 1)))
        second = n == 1
        ok, failed = client.use(lambda: run(hdf, want, rng))
        failures += failed
        if not client.stop():
            say("left running: client pid %d, MAME pid %d.  Not stopped, "
                "because the client may still have %s mounted.",
                client.proc.pid, mame.pid, mnt)
            return 2
        if not ok:
            break

    say("stopping MAME")
    open(os.path.join(link, "stop"), "w").close()
    try:
        mame.wait(MAME_STOP_WAIT)
    except subprocess.TimeoutExpired:
        say("FAIL MAME has not exited %d s after the stop file", MAME_STOP_WAIT)
        mame.terminate()
        mame.wait()
        failures += 1
    mame_out.join(5)
    relay.stopping = True
    relay.join(5)
    os.close(master)
    os.close(slave)
    say("relayed %d bytes to the Amiga and %d to the PC", relay.to_amiga,
        relay.to_pc)

    if args.floppy:
        if open(adf["df1"], "rb").read() == open(adf["df1.ref"], "rb").read():
            say("the write-protected DF1 ADF is as it was made")
        else:
            say("FAIL the write-protected DF1 ADF has changed")
            failures += 1

    # Every sector MAME wrote must be the one written through disk.hdf, and
    # every other sector as it was made.
    for name, (img, hd) in disks.items():
        expect = want if name == args.drive else open(img, "rb").read()
        got = open(hd, "rb").read()
        if differences(expect, got, "MAME's %s disk" % name) == 0:
            say("MAME's %s disk holds what was written", name)
        else:
            failures += 1

    if second:
        failures += read_first(os.path.join(link, "to_amiga"))

    say("%s, %d failures, %.0f s", "PASS" if failures == 0 else "FAIL",
        failures, time.monotonic() - started)
    print("logs: %s" % BUILD)
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
