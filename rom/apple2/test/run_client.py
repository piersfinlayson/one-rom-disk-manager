#!/usr/bin/env python3
"""Runs the client, or-dm, against the Apple II's disk manager ROM in MAME.

usage: run_client.py <rom-dir> <disk-ii-dir> [--dos <image>] [--prodos <image>] [--card35 <card35-dir>]

<rom-dir> and <disk-ii-dir> are as for run.sh, and so are A2_MACHINE, A2_BUILD and MAME.
<image> is a real DOS 3.3 or ProDOS disk's image, .dsk or .po.  a2_link.lua joins the ROM's RBCP pipes to
files, and this relays them to and from a pseudo-terminal, which is or-dm's serial port.

  read    read-disk of S6D1 must match its disk.
  write   write-disk --verify to S6D2 must match once MAME saves its disk.
  copy    copy-floppy from S6D1 to S6D2 must match S6D1's disk.
  test    test-floppy of S6D2 must find no bad sectors.
  format  format of S6D2 must leave a disk with nothing on it, that put, ls, get and rm work on.
  blank   The same, of a disk that has never been formatted.
  dos     ls and get of every file on the DOS 3.3 disk must be the same as from its image.
  prodos  The same for the ProDOS disk.
  read35, write35, copy35, test35, files35
          The same with 3.5" disks in S5D1 and S5D2, on Apple's card or in a IIc Plus's own drives.  files35 is
          format, then put, ls, get and rm.
  No command drives a head against its stop more than once.

--commands selects some of them.  dos and prodos run only with an image, and the 3.5" ones with <card35-dir>, which is
as for run.sh.  On apple2cp A2_APPLE_ROM is
required in its place.  test, format and blank don't run on
apple2c0 and apple2cp, because MAME can't format on them.  See a2_test.lua.  --client is another build of or-dm, as
<path> or <path>@<sha256>.  It is copied, and with a sha256, or its first 12 or more characters, it has to be
that.  A2_SHA256 is the sha256 of the ROM's images.  See ran.sh.
With sim/link.sh as MAME, or-dm uses the simulator's machine.
--limit is the seconds of real time before a run of MAME is stopped, 600 by default.  Logs and disks are in
the ROM's build/client-<machine>/.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import sys

# Nothing is written outside build/, bytecode included.
sys.dont_write_bytecode = True

import argparse
import hashlib
import importlib.util
import os
import random
import shutil
import signal
import subprocess
import threading
import time
import tty

HERE = os.path.dirname(os.path.abspath(__file__))
# The C64's script of the same name has the relay.
spec = importlib.util.spec_from_file_location("cbm_client", os.path.join(HERE, "../../cbm-8bit/test/run_client.py"))
cbm = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cbm)

say, check, read_file = cbm.say, cbm.check, cbm.read_file
SIZE = 35 * 16 * 256
SIZE_35 = 1600 * 512
COMMANDS = ("read", "write", "copy", "test", "format", "blank", "dos", "prodos",
            "read35", "write35", "copy35", "test35", "files35")


class Mame:
    def __init__(self, args, work, disk1, disk2, blank=False, sony=False):
        self.link = os.path.join(work, "link")
        shutil.rmtree(self.link, ignore_errors=True)
        os.makedirs(self.link)
        for name in ("to_rom", "from_rom"):
            open(os.path.join(self.link, name), "wb").close()
        env = dict(os.environ, A2_RUNS="link", A2_LINK=self.link, A2_DISK1=disk1,
                   A2_DISK2="" if blank else disk2, A2_SECONDS="200000")
        if blank:
            env["A2_BLANK"] = "1"
        dirs = [args.rom_dir, args.disk_ii_dir]
        if sony:
            env["A2_LINK_35"] = "1"
            if args.card35 and args.machine != "apple2cp":
                dirs += ["-", args.card35]
        self.log = open(os.path.join(work, "mame.log"), "ab")
        # run.sh and MAME have a process group, and all of it is stopped.
        self.proc = subprocess.Popen([os.path.join(HERE, "run.sh")] + dirs,
                                     env=env, stdout=self.log, stderr=subprocess.STDOUT, start_new_session=True)
        self.client, self.over = None, False
        master, slave = os.openpty()
        tty.setraw(master)
        tty.setraw(slave)
        os.set_blocking(master, False)
        self.fds, self.port = (master, slave), os.ttyname(slave)
        self.relay = cbm.Relay(self.link, master)
        self.relay.start()
        # MAME can wait for its turn before it starts.
        while self.proc.poll() is None and not self.linked(args):
            time.sleep(0.2)
        self.limit = threading.Timer(args.limit, self.too_long, [args.limit])
        self.limit.daemon = True
        self.limit.start()

    def linked(self, args):
        ram = os.environ.get("A2_RAM")
        path = os.path.join(args.build, "test", "%s%s-link.log" % (args.machine, "-" + ram if ram else ""))
        try:
            return os.path.getmtime(path) >= os.path.getmtime(self.link) and b"LINKED" in read_file(path)
        except OSError:
            return False

    def stops(self):
        try:
            return int(read_file(os.path.join(self.link, "stops")))
        except (OSError, ValueError):
            return 0

    def kill(self):
        try:
            os.killpg(self.proc.pid, signal.SIGTERM)    # so the queue for emulators is left tidy
        except (ProcessLookupError, PermissionError):
            pass

    def too_long(self, limit):
        self.over = True
        self.kill()
        if self.client:
            self.client.kill()
        check(False, "MAME was stopped after %d s" % limit)

    def stop(self):
        """MAME saves the disks as it exits."""
        open(os.path.join(self.link, "stop"), "wb").close()
        try:
            self.proc.wait(60)
        except subprocess.TimeoutExpired:
            check(False, "MAME didn't stop")
        self.limit.cancel()
        self.kill()
        self.proc.wait()
        self.relay.stopping = True
        self.relay.join()
        for fd in self.fds:
            os.close(fd)


def client(args, mame, work, *command):
    """Runs or-dm.  Returns its output, or None if it failed."""
    say("or-dm " + " ".join(os.path.basename(c) for c in command))
    begun, stops = time.monotonic(), mame.stops()
    mame.client = subprocess.Popen([args.client, command[0], "--serial", mame.port, *command[1:]],
                                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    text = mame.client.communicate()[0].decode("utf-8", "replace").replace("\r", "\n")
    code = mame.client.returncode
    with open(os.path.join(work, "client.log"), "a") as f:
        f.write("$ or-dm %s\n%s\n" % (" ".join(command), text))
    for line in [l for l in text.split("\n") if l.strip()][-6:]:
        print("         " + line)
    check(code == 0, "%s exited with status %d after %.0f s" % (command[0], code, time.monotonic() - begun))
    stops = mame.stops() - stops
    check(stops <= 1, "%d head stops" % stops)
    return text if code == 0 else None


def ran(args, work):
    """Prints the sha256 of each file that is about to run, and copies or-dm, so that the copy runs."""
    path, _, want = args.client.rpartition("@") if "@" in args.client else (args.client, "", "")
    if not os.path.exists(path):
        sys.exit("%s not found — use cargo build --release in client/" % path)
    if want and len(want) < 12:
        sys.exit("12 characters or more of a sha256 are required")
    args.client = os.path.join(work, "or-dm")
    shutil.copy2(path, args.client)
    names = {"apple2p": ["apple2_dm_image%d.bin" % n for n in range(1, 9)], "apple2e": ["apple2e_dm_image1.bin", "apple2e_dm_image2.bin"],
             "apple2ee": ["apple2e_dm_image1.bin", "apple2e_dm_image2.bin"]}.get(args.machine, ["apple2_dm_combined.bin"])
    if subprocess.run([os.path.join(HERE, "ran.sh")] + [os.path.join(args.build, n) for n in names]).returncode:
        sys.exit(1)
    got = hashlib.sha256(read_file(args.client)).hexdigest()
    print("sha256: %s or-dm" % got, flush=True)
    if not got.startswith(want):
        sys.exit("or-dm isn't %s" % want)


def image_client(args, *command):
    return subprocess.run([args.client, *command], stdin=subprocess.DEVNULL, capture_output=True, text=True)


def files_on(args, mame, work, image, letter):
    """Every file on a real disk, through the ROM and straight from its image."""
    text = client(args, mame, work, "ls", "--drive", "S6D1")
    straight = image_client(args, "ls", "--image", image)
    check(text is not None and text.strip().split("\n")[-1:] and straight.returncode == 0,
          "%d lines listed" % len((text or "").splitlines()))
    lines = lambda t: [l.rstrip() for l in t.splitlines() if l.strip()]
    # Through the ROM, or-dm displays what it connected to first.
    first = ["Connecting to the Disk Manager ROM...", "S6D1: Disk II, 560 sectors"]
    check(lines(text or "") == first + lines(straight.stdout), "ls is the same as from the image")
    for name, source in (("drive", ["--serial", mame.port, "--drive", "S6D1"]), ("image", ["--image", image])):
        where = os.path.join(work, letter + "-" + name)
        shutil.rmtree(where, ignore_errors=True)
        os.makedirs(where)
        r = subprocess.run([args.client, "get", *source, "-r", "--yes", "S6D1:", where], stdin=subprocess.DEVNULL,
                           capture_output=True, text=True)
        with open(os.path.join(work, "client.log"), "a") as f:
            f.write("$ or-dm get -r from the %s [%d]\n%s%s\n" % (name, r.returncode, r.stdout, r.stderr))
        check(r.returncode == 0, "get of everything from the %s: %s" % (name, (r.stdout + r.stderr).strip().split("\n")[-1]))
    tree = lambda d: {os.path.relpath(os.path.join(p, f), d): read_file(os.path.join(p, f))
                      for p, _, fs in os.walk(d) for f in fs}
    a, b = (tree(os.path.join(work, letter + "-" + n)) for n in ("drive", "image"))
    check(a == b and a, "%d files are the same" % len(a))


def files_put(args, mame, work, rng, drive="S6D2"):
    path = os.path.join(work, "TEST_0x2000.bin")
    data = rng.randbytes(5000)
    with open(path, "wb") as f:
        f.write(data)
    back = os.path.join(work, "back")
    shutil.rmtree(back, ignore_errors=True)
    os.makedirs(back)
    client(args, mame, work, "put", "--drive", drive, path, drive + ":")
    text = client(args, mame, work, "ls", "--drive", drive)
    check(text and "TEST" in text, "ls lists the file")
    client(args, mame, work, "get", "--drive", drive, drive + ":TEST", back)
    got = [read_file(os.path.join(back, f)) for f in os.listdir(back)]
    check(got == [data], "it comes back the same")
    client(args, mame, work, "rm", "--drive", drive, drive + ":TEST")
    text = client(args, mame, work, "ls", "--drive", drive)
    check(text is not None and "TEST" not in text, "and is gone after rm")


def same(a, b):
    """How many sectors, or blocks of a 3.5 inch disk, are the same."""
    n = 512 if len(a) == SIZE_35 else 256
    return sum(a[i:i + n] == b[i:i + n] for i in range(0, len(a), n))


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("rom_dir")
    parser.add_argument("disk_ii_dir")
    parser.add_argument("--dos")
    parser.add_argument("--prodos")
    parser.add_argument("--card35")
    parser.add_argument("--commands", default=",".join(COMMANDS))
    parser.add_argument("--client", default=cbm.CLIENT)
    parser.add_argument("--limit", type=int, default=600)
    args = parser.parse_args()
    args.machine = os.environ.get("A2_MACHINE") or "apple2e"
    args.build = os.path.abspath(os.environ.get("A2_BUILD") or os.path.join(HERE, "..", "build"))
    work = os.path.join(args.build, "client-" + args.machine)
    os.makedirs(work, exist_ok=True)
    ran(args, work)
    rng = random.Random(int(os.environ.get("A2_SEED") or "1"))
    floppies = [rng.randbytes(SIZE) for _ in range(3)]
    for command in args.commands.split(","):
        if command not in COMMANDS:
            sys.exit("%s isn't one of the commands" % command)
        real = {"dos": args.dos, "prodos": args.prodos}.get(command)
        if command in ("dos", "prodos") and not real:
            continue
        if command in ("test", "format", "blank") and args.machine in ("apple2c0", "apple2cp"):
            say("%s isn't tested, because MAME's %s can't write for more than a turn" % (command, args.machine))
            continue
        sony = command.endswith("35")
        if sony and not (os.environ.get("A2_APPLE_ROM") if args.machine == "apple2cp" else args.card35):
            continue
        one, two, new = [rng.randbytes(SIZE_35) for _ in range(3)] if sony else floppies
        kind, end = ("S5D%d", ".po") if sony else ("S6D%d", ".dsk")
        d1, d2, blocks = kind % 1, kind % 2, "1600 blocks" if sony else "560 sectors"
        path1, path2 = os.path.join(work, "one" + end), os.path.join(work, "two" + end)
        command = command.removesuffix("35")
        first = path1
        with open(path1, "wb") as f:
            f.write(one)
        with open(path2, "wb") as f:
            f.write(two)
        if real:
            first = os.path.join(work, command + os.path.splitext(real)[1])
            shutil.copy(real, first)
        mame = Mame(args, work, first, path2, command == "blank", sony)
        try:
            if command == "read":
                copy = os.path.join(work, "read" + end)
                client(args, mame, work, "read-disk", "--drive", d1, "--yes", copy)
                got = read_file(copy) if os.path.exists(copy) else b""
                check(got == one, "%d of %s match" % (same(one, got), blocks))
            elif command == "write":
                path = os.path.join(work, "new" + end)
                with open(path, "wb") as f:
                    f.write(new)
                client(args, mame, work, "write-disk", "--drive", d2, "--verify", "--yes", path)
            elif command == "copy":
                client(args, mame, work, "copy-floppy", "--from-drive", d1, "--to-drive", d2, "--yes")
            elif command == "test":
                client(args, mame, work, "test-floppy", "--drive", d2, "--passes", "1", "--yes")
            elif command in ("format", "blank", "files"):
                client(args, mame, work, "format", "--drive", d2, "--yes")
                files_put(args, mame, work, rng, d2)
            else:
                files_on(args, mame, work, first, command)
        finally:
            mame.stop()
        want = {"write": new, "copy": one}.get(command)
        if want:
            got = read_file(path2)
            check(got == want, "MAME saved the disk: %d of %s match" % (same(want, got), blocks))
            n = len(want) // int(blocks.split()[0])
            for at in [i for i in range(0, len(want), n) if got[i:i + n] != want[i:i + n]][:8]:
                part = got[at:at + n]
                print("         %d has %s" % (at // n, "what was there before" if part == two[at:at + n] else "zeros" if not any(part)
                      else "%d bytes that differ, the first at %d" % (sum(a != b for a, b in zip(part, want[at:at + n])),
                                                                      next(i for i in range(n) if part[i] != want[at + i]))))
            if got != want:
                shutil.copy(path2, path2 + ".differs")
                with open(os.path.join(work, "wanted"), "wb") as f:
                    f.write(want)
    say("%s" % ("PASS" if not cbm.failures else "%d failures" % cbm.failures))
    sys.exit(cbm.failures != 0)


if __name__ == "__main__":
    main()
