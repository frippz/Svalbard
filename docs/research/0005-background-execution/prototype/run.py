#!/usr/bin/env python3
"""Builds the prototype app, registers its launch agents and logs what happens.

Run from the repository root:

    docs/research/0005-background-execution/prototype/run.py [IDENTITY [NAME [update]]]

IDENTITY is a code signing identity; without one, or with "-", the app is
signed ad hoc. NAME ends the app's bundle ID, because macOS refuses a bundle ID
it has seen with another signature (see Signing in the README). With "update",
the app is replaced by a new version while it runs, instead of the other steps;
that run needs a NAME of its own. The script
registers two launch agents named se.frodlund.svalbard-0005.NAME.*, adds one
Keychain item of that name and posts quiet notifications. On exit it removes
all of them and resets the privacy records of that bundle ID. macOS shows its own "background item added" message. Nothing is
installed system-wide, and no other setting is changed.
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
DOMAIN = f"gui/{os.getuid()}/{PREFIX}"
LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
os.makedirs(f"{HERE}/../out", exist_ok=True)  # gitignored; not a temporary folder, see Notifications in the README
work = os.path.realpath(tempfile.mkdtemp(prefix="svalbard-0005-", dir=f"{HERE}/../out"))
app = f"{work}/SvalbardProbe.app"
program = f"{app}/Contents/MacOS/Probe"
log = f"{work}/log"
shown = 0


def run(*args, check=False):
    r = subprocess.run(args, capture_output=True, text=True, timeout=60)
    if check and r.returncode:
        raise RuntimeError(f"{args[0]} exited {r.returncode}: {r.stderr}")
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


def open_by_hand():
    """Opens the app as a user would, without arguments, so it logs nowhere; returns its process."""
    run("open", app)
    time.sleep(3)
    return int(run("pgrep", "-f", f"^{program}$", check=True).stdout)


def pid(line):
    return int(line.split("]")[0].split()[-1])


def launchctl_state(name):
    out = run("launchctl", "print", f"{DOMAIN}.{name}").stdout
    keep = ("state =", "last exit code", "runs =", "program =", "spawn type")
    return "; ".join(x.strip() for x in out.splitlines() if x.strip().startswith(keep)).replace(work, "$WORK") or "not loaded"


def ask(step, text, seconds):
    """Asks the running app for a step and waits for the text it logs."""
    request = f"{log}.{step}"
    open(request, "w").close()
    wait(text, seconds)
    if os.path.exists(request):  # or a later instance would act on it
        os.remove(request)
        print(f"  (no running app read the request {step!r})", flush=True)


def sign(*paths):
    for path in paths:
        try:
            run("codesign", "-s", IDENTITY, "-f", "-o", "runtime", "--timestamp=none", path, check=True)
        except (RuntimeError, subprocess.SubprocessError) as e:  # its text can hold the signing identity
            sys.exit(f"codesign failed ({type(e).__name__}); run it by hand to see why")


def install_version_2():
    """Replaces the app's bundle in one go, as an updater does."""
    shutil.copytree(app, f"{work}/new.app")
    with open(f"{work}/new.app/Contents/Info.plist", "r+b") as f:
        info = plistlib.load(f) | {"CFBundleVersion": "2"}
        f.seek(0)
        f.truncate()
        plistlib.dump(info, f)
    sign(f"{work}/new.app")
    os.rename(app, f"{work}/old.app")
    os.rename(f"{work}/new.app", app)
    run(LSREGISTER, "-f", app, check=True)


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
    sign(f"{app}/Contents/MacOS/tool", app)
    run(LSREGISTER, "-f", app, check=True)


def cleanup():
    """Undoes every step, whatever happens to the others; returns what failed."""
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGALRM, signal.SIGHUP):
        signal.signal(number, signal.SIG_IGN)
    failed = []

    def step(name, *args, fine=(0,)):
        try:
            r = run(*args)
            if r.returncode not in fine:
                failed.append(f"{name}: {(r.stdout + r.stderr).strip()}")
        except (OSError, subprocess.SubprocessError) as e:
            failed.append(f"{name}: {e}")

    if not os.path.exists(app) and os.path.exists(f"{work}/old.app"):  # stopped halfway an update
        os.rename(f"{work}/old.app", app)
    if os.path.exists(f"{app}/Contents/_CodeSignature"):
        step("unregister", program, "unregister")
        step("Keychain item", program, "keychain-delete")
        step("privacy records", "tccutil", "reset", "All", PREFIX)
        step("Launch Services", LSREGISTER, "-u", app)
    for name in ("app", "tool"):  # normally gone by now, which is exit 3
        step(f"job {name}", "launchctl", "bootout", f"{DOMAIN}.{name}", fine=(0, 3))
    step("processes", "pkill", "-KILL", "-f", f"{os.path.basename(work)}/SvalbardProbe.app/", fine=(0, 1))
    for name in ("app", "tool"):  # 113: no such job
        step(f"job {name} is still loaded", "launchctl", "print", f"{DOMAIN}.{name}", fine=(113,))
    if failed:
        failed.append(f"kept {work}, to finish by hand")
        return failed
    try:
        shutil.rmtree(work)
    except OSError as e:
        failed.append(f"folder: {e}")
    return failed


def normal_steps(started):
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
        ask("quit", "quitting", 25)
        wait(None, 12)
        print("  launchd: " + launchctl_state("app"))
        print("== The app is opened by hand, and crashes")
        os.kill(open_by_hand(), signal.SIGKILL)
        wait("[app", 15)  # launchd waits up to 10 s before it starts a job again
        print("  launchd: " + launchctl_state("app"))
        print("== The app is opened by hand, then registered")
        probe("unregister")
        open_by_hand()
        probe("register")
        wait("other instance is gone", 10)
        wait("] ready", 10)
        print("  launchd: " + launchctl_state("app"))


def update(started):
    print("== The app is replaced by version 2, then crashes")
    install_version_2()
    os.kill(pid(started), signal.SIGKILL)
    wait("] ready")
    print("  launchd: " + launchctl_state("app"))
    print("== The app registers itself again")
    ask("reregister-itself", "registered again", 8)
    print("  launchd: " + launchctl_state("app"))
    print("== A process outside the app registers it")
    probe("register")
    wait("] ready")
    print("  launchd: " + launchctl_state("app"))
    print("== The app has its child register it again")
    ask("reregister-child", "registered again", 8)
    wait("] ready")
    wait(None, 3)
    print("  launchd: " + launchctl_state("app"))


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
        if sys.argv[3:] == ["update"]:
            update(started)
        else:
            normal_steps(started)
    finally:
        failed = cleanup()
        print("cleanup: " + ("; ".join(failed) if failed else "done"), file=sys.stderr)
    if failed:
        sys.exit(1)


if __name__ == "__main__":
    main()
