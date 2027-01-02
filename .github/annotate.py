#!/usr/bin/env python3
"""annotate.py — runs a command of a CI job, and makes its failure readable without a login

usage: annotate.py <title> <seconds> <command>...

The command is stopped after <seconds>.  If it fails, the lines that say why are error
annotations on GitHub.  The job's summary has the command's result and its time.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""
import os
import re
import signal
import subprocess
import sys
import threading
import time

from emulate import ANNOTATIONS, GITHUB, escape

# cargo, rustc, make, ca65, vasm, the Amiga's test and a shell script
WHY = re.compile(r"^error|\.\.\. FAILED$|panicked at|\bFAIL\b|\*\*\* |: [Ee]rror\b|^FAIL|not found|^curl: ")


def main():
    title, limit, command = sys.argv[1], float(sys.argv[2]), sys.argv[3:]
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(errors="replace")
    began = time.monotonic()
    posix = os.name == "posix"
    process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               encoding="utf-8", errors="replace", start_new_session=posix)
    stopped = []

    def stop(*_):
        stopped.append(True)
        if posix:
            os.killpg(process.pid, signal.SIGKILL)
        else:
            subprocess.run(["taskkill", "/F", "/T", "/PID", str(process.pid)], capture_output=True)
    timer = threading.Timer(limit, stop)
    timer.start()
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    why, last = [], "no output"
    for line in process.stdout:
        print(line, end="", flush=True)
        line = line.strip()
        last = line or last
        if WHY.search(line) and line not in why:
            why.append(line)
    code = process.wait()
    timer.cancel()
    seconds = time.monotonic() - began
    result = f"stopped after {seconds:.0f} s" if stopped else "FAILED" if code else "passed"
    if result == "passed":
        why = []
    elif stopped:
        why.insert(0, f"{result}: {last}")
    print(f"{title}: {result}, {seconds:.0f} s")
    if GITHUB and result != "passed":
        for line in (why or [last])[:ANNOTATIONS]:
            print(f"::error title={escape(title, True)}::{escape(line)}")
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as f:
            f.write(f"| Command | Result | Time |\n| --- | --- | --- |\n| {title} | {result} | {seconds:.0f} s |\n\n")
    return 0 if result == "passed" else 1


if __name__ == "__main__":
    sys.exit(main())
