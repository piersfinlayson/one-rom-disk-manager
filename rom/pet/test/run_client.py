#!/usr/bin/env python3
"""Runs the client, or-dm, on a 2040 or a 4040 with a PET in MAME, and counts how often a head is
driven against its stop.

usage: run_client.py [--disks <kind> <kind>] <client> <rom-path> <job>...

<client> is or-dm, and <rom-path> is as for run.sh, which has the variables this uses.  A job is
an or-dm command, for example "read-disk --drive 8:0 --yes {out}".  In it {a} and {b} are the
files of the disks in 8:0 and 8:1, {new} is a third disk, {prg} is a file of 5,000 bytes and
{out} is a file the job writes.

<kind> is good, bad, which has one bad sector, or blank, which isn't formatted.  The default is
good good.

A job has to succeed if both disks are good, and one that starts with ! has to fail.  After read-disk {out} has to be the same as the disk,
but for its bad sector, and after get the same as {prg}.  That isn't checked after a job that changes
some of the disk, for example put.  MAME saves the disks when it ends, and one that write-disk or
copy-floppy wrote last has to be the same as what was written.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""

import sys

sys.dont_write_bytecode = True

import argparse
import os
import random
import signal
import subprocess
import time
import tty

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "cbm-8bit", "test"))
import mfi
import run_client as shared


def drive(words, option="--drive"):
    """The number of the drive in its unit that a job's option has, or 0 without the option."""
    return int(words[words.index(option) + 1][-1]) if option in words else 0


def main():
    p = argparse.ArgumentParser(usage=__doc__.split("\n")[3][7:])
    p.add_argument("--disks", nargs=2, default=["good", "good"], choices=("good", "bad", "blank"))
    p.add_argument("client")
    p.add_argument("rom_path")
    p.add_argument("jobs", nargs="+")
    a = p.parse_args()
    machine = os.environ.get("PET_MACHINE", "pet2001n32")
    socket = os.environ.get("PET_SOCKET", "9000")
    dos1 = os.environ.get("PET_DRIVE", "c4040") == "c2040"
    kind = "d67" if dos1 else "d64"
    build = os.path.join(HERE, "..", "build")
    link = os.path.abspath(os.path.join(build, "link-%s-%d" % (kind, os.getpid())))
    os.makedirs(link)
    for name in ("to_rom", "from_rom"):
        open(os.path.join(link, name), "wb").close()
    new, out = os.path.join(link, "new." + kind), os.path.join(link, "out." + kind)
    subprocess.run([sys.executable, "-B", os.path.join(HERE, "make_d64.py"), *(["--dos1"] if dos1 else []),
                    "--seed", "3", new], check=True)
    work = os.path.join(build, "mame", machine + "-" + socket)
    disk = [os.path.join(work, "drive%s.%s" % (n, kind)) for n in ("", "2")]

    env = dict(os.environ, PET_LINK=link, PET_LINK_DISKS=" ".join(a.disks))
    log = os.path.join(work, "link.log")
    mame = subprocess.Popen(["sh", os.path.join(HERE, "run.sh"), a.rom_path, "link"], env=env,
                            stdout=subprocess.DEVNULL)

    def stop(*_):
        if mame.poll() is None:
            mame.terminate()
        sys.exit("stopped")
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, stop)

    master, slave = os.openpty()
    tty.setraw(master)
    tty.setraw(slave)
    os.set_blocking(master, False)
    relay = shared.Relay(link, master)

    def knocks():
        return [float(v) for v in shared.read_file(os.path.join(link, "knocks")).split()]

    # What each drive's disk has, or None if that isn't known, and how many of its sectors are bad.
    holds, bad, written = [None, None], [0, 0], [False, False]
    failed = 0
    while not os.path.exists(os.path.join(link, "knocks")):
        if mame.poll() is not None:
            sys.exit("MAME didn't start: see " + log)
        time.sleep(0.1)
    relay.start()
    for n, k in enumerate(a.disks):
        holds[n] = None if k == "blank" else shared.read_file(disk[n])
        bad[n] = k == "bad"
    prg = os.path.join(link, "test.prg")
    with open(prg, "wb") as f:
        f.write(random.Random(4).randbytes(5000))
    names = {"prg": prg, "a": disk[0], "b": disk[1], "new": new, "out": out}
    try:
        for job in a.jobs:
            fails, job = job.startswith("!"), job.lstrip("! ")
            words = [w.format(**names) if "{" in w else w for w in job.split()]
            before = knocks()
            r = subprocess.run([a.client, words[0], "--serial", os.ttyname(slave), *words[1:]],
                               stdin=subprocess.DEVNULL, capture_output=True, text=True)
            time.sleep(0.5)
            after = knocks()
            k = [int(after[i] - before[i]) for i in (1, 2)]
            print("%-60s exit %d, %.0f s, against the stop %d and %d" % (job, r.returncode, after[0] - before[0], *k))
            failed += max(k) > 1 or (fails or a.disks == ["good", "good"]) and fails != (r.returncode != 0)
            lines = [l for l in (r.stdout + r.stderr).replace("\r", "\n").split("\n") if l.strip()]
            for l in lines[-6:]:
                print("    " + l)
            if words[0] == "read-disk" and os.path.exists(out) and holds[drive(words)]:
                n, got = drive(words), shared.read_file(out)
                same, every = shared.same_sectors(holds[n], got), len(holds[n]) // 256
                failed += same != every - bad[n]
                print("    %d of %d sectors are the same as the disk's" % (same, every))
            to = drive(words, "--to-drive") if words[0] == "copy-floppy" else drive(words)
            if words[0] in ("write-disk", "copy-floppy"):
                holds[to] = shared.read_file(new) if words[0] == "write-disk" else holds[drive(words, "--from-drive")]
                bad[to], written[to] = 0, True
            elif words[0] not in ("info", "ls", "get", "type", "read-disk"):
                holds[to], written[to] = None, False
            if words[0] == "get" and os.path.exists(out):
                same = shared.read_file(out) == shared.read_file(prg)
                failed += not same
                print("    the file is %s" % ("the same" if same else "different"))
            sys.stdout.flush()
            if mame.poll() is not None:
                print("MAME has stopped")
                failed += 1
                break
    finally:
        open(os.path.join(link, "stop"), "wb").close()
        relay.stopping = True
        try:
            mame.wait(20)
        except subprocess.TimeoutExpired:
            mame.terminate()
    for n in (0, 1):
        if written[n] and holds[n] and a.disks[n] == "good":
            same = mfi.same(shared.read_file(os.path.join(work, "drive%s-in.mfi" % ("2" if n else ""))), holds[n])
            print("%d of %d sectors of 8:%d are right" % (same, len(holds[n]) // 256, n))
            failed += same != len(holds[n]) // 256
    print("PASS" if not failed else "FAIL")
    sys.exit(bool(failed))


main()
