#!/usr/bin/env python3
"""mame.py — runs MAME, and stops it if it doesn't end

usage: mame.py <MAME's arguments>

MAME_LIMIT is the seconds of real time it can take, 600 by default.
MAME_PROGRAM is the MAME program to run, mame by default.

A test's Lua script ends MAME.  After an error in the script MAME runs on, so this stops it
there.  It adds a line that starts with FAIL to MAME's output for an error, a crash and the limit.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""
import os
import queue
import signal
import subprocess
import sys
import threading
import time

GRACE = 10                              # seconds for MAME to end after the test's result


def main():
    limit = float(os.environ.get("MAME_LIMIT") or 600)
    program = os.environ.get("MAME_PROGRAM") or "mame"
    mame = subprocess.Popen([program, *sys.argv[1:]], stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, lambda *_: (mame.kill(), sys.exit(1)))
    lines = queue.Queue()

    def read():
        for line in mame.stdout:
            lines.put(line)
        lines.put(None)
    threading.Thread(target=read, daemon=True).start()

    out = sys.stdout.buffer
    result = False
    end, why = time.monotonic() + limit, f"FAIL MAME stopped after {limit:.0f} s"
    while True:
        try:
            line = lines.get(timeout=max(0, end - time.monotonic()))
        except queue.Empty:
            mame.kill()
            mame.wait()
            out.write(why.encode() + b"\n")
            return 1
        if line is None:
            break
        out.write(line)
        out.flush()
        if line.startswith((b"PASS", b"FAIL", b"RESULT", b"[LUA ERROR]")):
            result = True
            soon = time.monotonic() + GRACE
            if soon < end:
                end = soon
                why = "FAIL an error in the test's script" if line.startswith(b"[LUA") else "FAIL MAME didn't end after the result"
    code = mame.wait()
    if code < 0:
        out.write(f"FAIL MAME crashed: {signal.Signals(-code).name}\n".encode())
    elif not result:
        out.write(b"FAIL MAME ended without a result\n")
        return 1
    return 1 if code else 0


sys.exit(main())
