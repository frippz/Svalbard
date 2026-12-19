#!/usr/bin/env python3
"""Builds the prototype app, registers its launch agents and logs what happens.

Run from the repository root:

    docs/research/0005-background-execution/prototype/run.py [IDENTITY [NAME]]

IDENTITY is a code signing identity; without one, or with "-", the app is
signed ad hoc. NAME ends the app's bundle ID, because macOS refuses a bundle ID
it has seen with another signature. The script registers two launch agents
named se.frodlund.svalbard-0005.NAME.*, adds one Keychain item of that name, posts quiet notifications, and removes all of
them on exit. macOS shows its own "background item added" message. Nothing is
installed system-wide, and no setting is changed.
"""
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
IDENTITY = sys.argv[1] if len(sys.argv) > 1 else "-"
PREFIX = "se.frodlund.svalbard-0005." + (sys.argv[2] if len(sys.argv) > 2 else "test")
LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
os.makedirs(f"{HERE}/../out", exist_ok=True)  # gitignored; macOS refuses notifications from an app in a temporary folder
work = os.path.realpath(tempfile.mkdtemp(prefix="svalbard-0005-", dir=f"{HERE}/../out"))
app = f"{work}/SvalbardProbe.app"
program = f"{app}/Contents/MacOS/Probe"
log = f"{work}/log"
shown = 0


def run(*args, check=False):
    return subprocess.run(args, capture_output=True, text=True, check=check, timeout=60)


def probe(role):
    r = run(program, role)
    print((r.stdout + r.stderr).rstrip() or f"  {role}: exit {r.returncode}", flush=True)


def lines():
    try:
        with open(log) as f:
            return f.read().splitlines()
    except FileNotFoundError:
        return []


def wait(text, seconds=25):
    """Prints new log lines until one holds the text."""
    global shown
    end = time.time() + seconds
    while time.time() < end:
        new = lines()[shown:]
        for line in new:
            shown += 1
            print("  " + line.replace(work, "$WORK"), flush=True)
            if text and text in line:
                return line
        time.sleep(0.1)
    if text:
        print(f"  (nothing logged {text!r} in {seconds} s)", flush=True)


def pid(line):
    return int(line.split("]")[0].split()[-1])


def launchctl_state(name):
    out = run("launchctl", "print", f"gui/{os.getuid()}/{PREFIX}.{name}").stdout
    keep = ("state =", "last exit code", "runs =", "program =", "spawn type")
    return "; ".join(x.strip() for x in out.splitlines() if x.strip().startswith(keep)).replace(work, "$WORK") or "not loaded"


def build():
    os.makedirs(f"{app}/Contents/MacOS")
    os.makedirs(f"{app}/Contents/Library/LaunchAgents")
    run("swiftc", "-swift-version", "6", "-O", "-suppress-warnings", "-o", program, f"{HERE}/main.swift", check=True)
    shutil.copy(program, f"{app}/Contents/MacOS/tool")
    with open(f"{app}/Contents/Info.plist", "wb") as f:
        plistlib.dump({"CFBundleIdentifier": f"{PREFIX}", "CFBundleExecutable": "Probe", "CFBundleName": "Svalbard test",
                       "CFBundlePackageType": "APPL", "CFBundleVersion": "1", "CFBundleShortVersionString": "1",
                       "LSUIElement": True, "LSMinimumSystemVersion": "27.0"}, f)
    jobs = {
        # The app itself, started at login and again after a crash, but not after a quit.
        "app": {"BundleProgram": "Contents/MacOS/Probe", "ProgramArguments": ["Probe", "app", log],
                "KeepAlive": {"SuccessfulExit": False}},
        # A command-line tool on a schedule.
        "tool": {"BundleProgram": "Contents/MacOS/tool", "ProgramArguments": ["tool", "tool", log], "StartInterval": 15},
    }
    for name, job in jobs.items():
        with open(f"{app}/Contents/Library/LaunchAgents/{PREFIX}.{name}.plist", "wb") as f:
            plistlib.dump({"Label": f"{PREFIX}.{name}", **job}, f)
    for path in (f"{app}/Contents/MacOS/tool", app):
        run("codesign", "-s", IDENTITY, "-f", "-o", "runtime", "--timestamp=none", path, check=True)
    run(LSREGISTER, "-f", app, check=True)


def cleanup():
    if os.path.exists(program):
        probe("unregister")
        probe("keychain-delete")
    for name in ("app", "tool"):
        run("launchctl", "bootout", f"gui/{os.getuid()}/{PREFIX}.{name}")
    run("pkill", "-KILL", "-f", f"{os.path.basename(work)}/SvalbardProbe.app/")
    run("tccutil", "reset", "All", PREFIX)
    run(LSREGISTER, "-u", app)
    left = [n for n in ("app", "tool") if launchctl_state(n) != "not loaded"]
    print(f"cleanup: jobs left {left or 'none'}")
    shutil.rmtree(work)


def main():
    for number in (signal.SIGTERM, signal.SIGALRM, signal.SIGHUP):
        signal.signal(number, lambda n, _: sys.exit(f"stopped by signal {n}"))
    try:
        build()
        print(f"signed {'ad hoc' if IDENTITY == '-' else 'with an identity'}")
        print("== Register, with a Keychain item added by the app")
        probe("keychain-add")
        probe("register")
        if launchctl_state("app") == "not loaded":
            sys.exit("the agents were not registered, nothing more to see")
        started = wait("] ready")
        print("  launchd: " + launchctl_state("app"))
        print("== Open the app while launchd's instance runs")
        run("open", app)
        wait("opened again", 5)
        print("== Scheduled tool")
        wait("exiting with its child")
        wait(None, 3)
        print("  launchd: " + launchctl_state("tool"))
        if started:
            print("== A running child is cancelled")
            child = next(x for x in lines() if x.startswith("[child ") and "Probe, its parent" in x)
            os.kill(pid(child), signal.SIGINT)
            wait("child got signal", 5)
            print("== The app crashes")
            os.kill(pid(started), signal.SIGKILL)
            wait("] ready")
            print("== The app is quit")
            open(log + ".quit", "w").close()
            wait("quitting")
            wait(None, 12)
            print("  launchd: " + launchctl_state("app"))
            print("== The user opens the app, then launchd starts it too")
            run("open", app)
            time.sleep(2)
            run("launchctl", "kickstart", f"gui/{os.getuid()}/{PREFIX}.app")
            wait("another instance", 10)
            time.sleep(1)
            print("  launchd: " + launchctl_state("app"))
        print("== Unregister")
    finally:
        cleanup()


if __name__ == "__main__":
    main()
