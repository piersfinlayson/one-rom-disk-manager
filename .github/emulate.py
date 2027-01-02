#!/usr/bin/env python3
"""emulate.py — one CI job's share of the emulator runs

usage: emulate.py <job> <jobs> <rom-dir>
       emulate.py --list <jobs>

emulators.txt has the runs, and the time each takes.  They are shared out so that the jobs take
about as long as each other.  A job has as many runs at once as the computer has processors.
<rom-dir> is run.sh's.  The ROMs have to be built.

Each run has its own copy of rom/, in EMULATE_DIR, or in build/emulate by default.

A run's result is displayed as soon as it ends.  On GitHub a failed check is also an error
annotation, which can be read without a login, and the job's summary has every run.

Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
"""
import concurrent.futures
import os
import re
import shutil
import signal
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SLOWEST = 8                             # a slow GitHub computer's time for 1 second in emulators.txt
LEAST = 120                             # the lowest limit for a run, in seconds
JOB = 20 * 60                           # a job's own limit, which is below the workflow's
ANNOTATIONS = 10                        # GitHub keeps this many for a step
GITHUB = os.environ.get("GITHUB_ACTIONS") == "true"


class Run:
    def __init__(self, line):
        cost, self.dir, self.target, self.exp, self.drive, self.run = line.split()
        self.cost = float(cost)
        self.exp = self.exp.strip("-")
        self.name = "-".join(x for x in (self.dir, self.target, self.exp, self.drive, self.run) if x)
        self.limit = max(LEAST, self.cost * SLOWEST)
        self.result, self.seconds = "not started", 0


def table():
    with open(os.path.join(HERE, "emulators.txt")) as f:
        runs = [Run(line) for line in f if line.strip() and not line.startswith("#")]
    names = [r.name for r in runs]
    twice = {n for n in names if names.count(n) > 1}
    if twice:
        sys.exit(f"emulators.txt has {', '.join(sorted(twice))} twice")
    return runs


def share(runs, jobs):
    """The longest run first, each to the job with the least to do."""
    shares = [[] for _ in range(jobs)]
    for run in sorted(runs, key=lambda r: (-r.cost, r.name)):
        min(shares, key=lambda s: sum(r.cost for r in s)).append(run)
    return shares


def escape(text, title=False):
    for a, b in (("%", "%25"), ("\r", "%0D"), ("\n", "%0A")) + (((":", "%3A"), (",", "%2C")) if title else ()):
        text = text.replace(a, b)
    return text


running = set()


def emulate(run, rom_dir, work, job_end):
    began = time.monotonic()
    if job_end - began < 5:
        return ""
    copy = os.path.join(work, run.name)
    shutil.rmtree(copy, ignore_errors=True)
    shutil.copytree(os.path.join(ROOT, "rom"), os.path.join(copy, "rom"), ignore=shutil.ignore_patterns("test-*"))
    limit = min(run.limit, job_end - time.monotonic())
    env = dict(os.environ, CBM_TARGET=run.target, CBM_EXP=run.exp, CBM_DRIVE=run.drive, CBM_RUNS=run.run,
               MAME=os.path.join(HERE, "mame.py"), MAME_LIMIT=str(round(limit)))
    script = subprocess.Popen(["test/run.sh", rom_dir], cwd=os.path.join(copy, "rom", run.dir), env=env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", start_new_session=True)
    running.add(script)
    try:
        output, _ = script.communicate(timeout=limit + 30)
    except subprocess.TimeoutExpired:
        os.killpg(script.pid, signal.SIGKILL)
        output, _ = script.communicate()
        output += f"FAIL run.sh stopped after {limit + 30:.0f} s\n"
    running.discard(script)
    run.seconds = time.monotonic() - began
    passed = script.returncode == 0 and re.search(r"^PASS \d+ checks", output, re.M) and not re.search(r"^\s*FAIL\b", output, re.M)
    run.result = "passed" if passed else "FAILED"
    if not passed:
        output += tail(output)
    else:
        shutil.rmtree(copy)
    return output


def tail(output):
    """The end of MAME's own log, which run.sh displays only from START."""
    m = re.search(r"^FAIL the whole log is (.+)$", output, re.M)
    if not m or not os.path.exists(m[1]):
        return ""
    with open(m[1], errors="replace") as f:
        return "The end of MAME's log:\n" + "".join("  " + line for line in f.readlines()[-30:])


def failures(run, output):
    """What to display for a failed run: each failed check, or else why it ended."""
    lines = [line.strip() for line in output.splitlines()]
    found = []
    for line in lines:
        known = line in ("FAIL", "PASS") or line.startswith("FAIL the whole log") or re.match(r"FAIL \d+ of \d+ checks", line)
        if (line.startswith("FAIL") and not known or "[LUA ERROR]" in line or "Segmentation fault" in line) and line not in found:
            found.append(line)
    return found or [next((line for line in reversed(lines) if line), f"{run.name} has no output")]


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--list":
        for n, runs in enumerate(share(table(), int(sys.argv[2])), 1):
            print(f"{n}: {sum(r.cost for r in runs):.0f} s, {', '.join(r.name for r in runs)}")
        return 0
    if len(sys.argv) != 4 or not os.path.isdir(sys.argv[3]):
        sys.exit("usage: emulate.py <job> <jobs> <rom-dir>")
    runs = share(table(), int(sys.argv[2]))[int(sys.argv[1]) - 1]
    rom_dir = os.path.abspath(sys.argv[3])
    work = os.environ.get("EMULATE_DIR") or os.path.join(ROOT, "build", "emulate")
    os.makedirs(work, exist_ok=True)
    began = time.monotonic()
    job_end = began + float(os.environ.get("EMULATE_LIMIT") or JOB)
    at_once = int(os.environ.get("EMULATE_AT_ONCE") or os.cpu_count())

    def stop(*_):
        for script in list(running):
            os.killpg(script.pid, signal.SIGKILL)
        os._exit(1)
    for s in (signal.SIGINT, signal.SIGTERM):
        signal.signal(s, stop)

    annotated = 0
    with concurrent.futures.ThreadPoolExecutor(at_once) as pool:
        waiting = {pool.submit(emulate, run, rom_dir, work, job_end): run for run in runs}
        for done in concurrent.futures.as_completed(waiting):
            run = waiting[done]
            try:
                output = done.result()
            except Exception as e:
                run.result, output = "FAILED", f"FAIL {e}"
            print(f"{run.name}: {run.result}, {run.seconds:.0f} s")
            bad = run.result != "passed"
            if GITHUB:
                print(f"::group::{run.name}'s output")
            if bad or GITHUB:
                print(output.rstrip())
            if GITHUB:
                print("::endgroup::")
            if GITHUB and bad and run.result != "not started":
                # The last one is for the list of failed runs.
                for line in failures(run, output)[:2]:
                    if annotated < ANNOTATIONS - 1:
                        print(f"::error title={escape(run.name, True)}::{escape(line)}")
                        annotated += 1
            sys.stdout.flush()

    bad = [r for r in runs if r.result != "passed"]
    print(f"{len(runs) - len(bad)} of {len(runs)} runs passed in {time.monotonic() - began:.0f} s")
    if bad and GITHUB:
        print(f"::error title=Runs that didn't pass::{escape(', '.join(r.name + ' ' + r.result for r in bad))}")
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
            f.write("| Run | Result | Time | Limit |\n| --- | --- | --- | --- |\n")
            for r in sorted(runs, key=lambda r: (r.result == "passed", -r.seconds)):
                f.write(f"| {r.name} | {r.result} | {r.seconds:.0f} s | {r.limit:.0f} s |\n")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
