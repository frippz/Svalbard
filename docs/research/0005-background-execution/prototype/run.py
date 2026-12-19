#!/usr/bin/env python3
"""Builds the prototype app, registers its launch agents and logs what happens.

Run from the repository root:

    docs/research/0005-background-execution/prototype/run.py [IDENTITY [NAME]]

IDENTITY is a code signing identity; without one, or with "-", the app is
signed ad hoc. NAME ends the app's bundle ID, because macOS refuses a bundle ID
it has seen with another signature (see Signing in the README). The script
registers two launch agents named se.frodlund.svalbard-0005.NAME.*, adds one
Keychain item of that name and posts quiet notifications. On exit it removes
all of them and resets the privacy records of that bundle ID. macOS shows its own "background item added" message. Nothing is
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
os.makedirs(f"{HERE}/../out", exist_ok=True)  # gitignored; not a temporary folder, see Notifications in the README
work = os.path.realpath(tempfile.mkdtemp(prefix="svalbard-0005-", dir=f"{HERE}/../out"))
app = f"{work}/SvalbardProbe.app"
program = f"{app}/Contents/MacOS/Probe"
log = f"{work}/log"
shown = 0


def run(*args, check=False):
    r = subprocess.run(args, capture_output=True, text=True, timeout=60)
    if check and r.returncode:  # without the arguments, which can hold the signing identity
        error = r.stderr if IDENTITY == "-" else r.stderr.replace(IDENTITY, "IDENTITY")
        raise RuntimeError(f"{args[0]} exited {r.returncode}: {error}")
    return r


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
    """Undoes every step, whatever happens to the others; returns what failed."""
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGALRM, signal.SIGHUP):
        signal.signal(number, signal.SIG_IGN)
    domain = f"gui/{os.getuid()}/{PREFIX}"
    failed = []

    def step(name, *args, fine=(0,)):
        try:
            r = run(*args)
            if r.returncode not in fine:
                failed.append(f"{name}: {(r.stdout + r.stderr).strip()}")
        except (OSError, subprocess.SubprocessError) as e:
            failed.append(f"{name}: {e}")

    if os.path.exists(f"{app}/Contents/_CodeSignature"):
        step("unregister", program, "unregister")
        step("Keychain item", program, "keychain-delete")
        step("privacy records", "tccutil", "reset", "All", PREFIX)
        step("Launch Services", LSREGISTER, "-u", app)
    for name in ("app", "tool"):  # normally gone by now, which is exit 3
        step(f"job {name}", "launchctl", "bootout", f"{domain}.{name}", fine=(0, 3))
    step("processes", "pkill", "-KILL", "-f", f"{os.path.basename(work)}/SvalbardProbe.app/", fine=(0, 1))
    failed += [f"job {n} is still loaded" for n in ("app", "tool") if run("launchctl", "print", f"{domain}.{n}").returncode == 0]
    shutil.rmtree(work, ignore_errors=True)
    return failed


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
            print("== The app crashes while its child runs")
            child = next(x for x in lines() if x.startswith("[child ") and "Probe, its parent" in x)
            os.kill(pid(started), signal.SIGKILL)
            wait("] ready")
            print(f"  child outlived the app: {any(f'{pid(child)}] child outlived' in x for x in lines())}")
            print("== The leftover child is interrupted")
            os.kill(pid(child), signal.SIGINT)
            wait("child got signal", 5)
            print("== The app is quit")
            open(log + ".quit", "w").close()
            wait("quitting")
            wait(None, 12)
            print("  launchd: " + launchctl_state("app"))
            print("== The user opens the app, then launchd starts it too")
            os.remove(log + ".quit")
            run("open", app)
            time.sleep(2)
            run("launchctl", "kickstart", f"gui/{os.getuid()}/{PREFIX}.app")
            wait("other instance is gone", 10)
            wait("] ready", 10)
            print("  launchd: " + launchctl_state("app"))
    finally:
        failed = cleanup()
        print("cleanup: " + ("; ".join(failed) if failed else "done"), file=sys.stderr)
    if failed:
        sys.exit(1)


if __name__ == "__main__":
    main()
