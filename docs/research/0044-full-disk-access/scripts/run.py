#!/usr/bin/env python3
"""Drives the test app of #44, one step a call, because a logout ends any script.

Run from the repository root, with a code signing certificate's SHA-1 hash:

    export SVALBARD_IDENTITY=...   # from: security find-identity -v -p codesigning
    run=docs/research/0044-full-disk-access/scripts/run.py
    $run fetch     # download the pinned restic
    $run start     # build the app and register it as a launch agent
    $run try       # the app, then restic, read the targets
    $run rebuild   # a second build with the same certificate, registered again
    $run state     # what launchd knows about the app, and its log
    $run cleanup   # remove all of it, and check that it is gone

Everything is kept in the gitignored out/ folder beside scripts/. The script
registers one launch agent, se.frodlund.svalbard-0044, and cleanup resets the
privacy records of that bundle ID only. Granting access is left to the user.
The app and restic read the files below and store nothing of them.
"""
import bz2
import hashlib
import os
import plistlib
import shutil
import subprocess
import sys
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.realpath(f"{HERE}/..") + "/out"
WORK = f"{OUT}/run"
APP = f"{WORK}/Svalbard access test.app"
PROGRAM = f"{APP}/Contents/MacOS/Probe"
RESTIC = f"{OUT}/restic"
ID = "se.frodlund.svalbard-0044"
JOB = f"gui/{os.getuid()}/{ID}"
LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
# The same release and hash as 0001-backup-engine-evaluation/scripts/fetch-engines.sh.
URL = "https://github.com/restic/restic/releases/download/v0.20.0/restic_0.20.0_darwin_arm64.bz2"
SHA256 = "0962c515acd9fb6937a658e9d8505200f72a6a0c6a2d334c0290b8002377dfb7"
TARGETS = [
    f"{WORK}/unprotected",  # control: readable without a grant
    "/Library/Application Support/com.apple.TCC/TCC.db",
    os.path.expanduser("~/Library/Safari/Bookmarks.plist"),
]


def run(*args, check=True, **more):
    r = subprocess.run(args, capture_output=True, text=True, timeout=120, **more)
    if check and r.returncode:
        sys.exit(f"{os.path.basename(args[0])} exited {r.returncode}: {(r.stdout + r.stderr).strip()}")
    return r


def log_text():
    try:
        with open(f"{WORK}/log") as f:
            return f.read()
    except FileNotFoundError:
        return ""


def wait(text, seen, seconds):
    """Waits until the log holds the text after `seen`, then prints what is new."""
    end = time.time() + seconds
    while time.time() < end and text not in log_text()[seen:]:
        time.sleep(0.2)
    new = log_text()[seen:]
    print(new.replace(WORK, "$WORK"), end="")
    if text not in new:
        sys.exit(f"(nothing logged {text!r} in {seconds} s)")


def fetch():
    os.makedirs(OUT, exist_ok=True)
    with urllib.request.urlopen(URL) as r:
        data = r.read()
    if hashlib.sha256(data).hexdigest() != SHA256:
        sys.exit("restic: the download does not match the pinned SHA-256")
    with open(RESTIC, "wb") as f:
        f.write(bz2.decompress(data))
    os.chmod(RESTIC, 0o755)
    print(run(RESTIC, "version").stdout, end="")


def sign(path):
    identity = os.environ.get("SVALBARD_IDENTITY") or sys.exit("set SVALBARD_IDENTITY; an ad-hoc build would spoil the bundle ID")
    r = run("codesign", "-s", identity, "-f", "-o", "runtime", "--timestamp=none", path, check=False)
    if r.returncode:  # its text can hold the certificate's name
        sys.exit("codesign failed; run it by hand to see why")


def build(second):
    """Builds and signs a new app beside the installed one; returns its path."""
    new = f"{WORK}/new.app"
    shutil.rmtree(new, ignore_errors=True)
    os.makedirs(f"{new}/Contents/MacOS")
    os.makedirs(f"{new}/Contents/Library/LaunchAgents")
    run("swiftc", "-swift-version", "6", "-O", "-suppress-warnings", *(["-D", "SECOND_BUILD"] if second else []),
        "-o", f"{new}/Contents/MacOS/Probe", f"{HERE}/main.swift")
    shutil.copy(RESTIC, f"{new}/Contents/MacOS/restic")
    version = "2" if second else "1"
    with open(f"{new}/Contents/Info.plist", "wb") as f:
        plistlib.dump({"CFBundleIdentifier": ID, "CFBundleExecutable": "Probe", "CFBundleName": "Svalbard access test",
                       "CFBundlePackageType": "APPL", "CFBundleVersion": version, "CFBundleShortVersionString": version,
                       "LSUIElement": True, "LSMinimumSystemVersion": "27.0"}, f)
    with open(f"{new}/Contents/Library/LaunchAgents/{ID}.plist", "wb") as f:
        plistlib.dump({"Label": ID, "BundleProgram": "Contents/MacOS/Probe", "ProgramArguments": ["Probe", "agent", WORK],
                       "KeepAlive": {"SuccessfulExit": False}}, f)
    sign(f"{new}/Contents/MacOS/restic")
    sign(new)
    return new


def install(new):
    shutil.rmtree(APP, ignore_errors=True)
    os.rename(new, APP)
    run(LSREGISTER, "-f", APP)
    for program in ("Probe", "restic"):
        details = run("codesign", "-dvvv", f"{APP}/Contents/MacOS/{program}").stderr
        print(f"{program}: " + next(x for x in details.splitlines() if x.startswith("CDHash=")))


def register():
    seen = len(log_text())
    print(run(PROGRAM, "register").stdout, end="")
    wait("started as agent", seen, 25)


def start():
    if os.path.exists(WORK):
        sys.exit("already started; run cleanup first")
    if not os.path.exists(RESTIC):
        sys.exit("run fetch first")
    os.makedirs(WORK)
    with open(f"{WORK}/unprotected", "w") as f:
        f.write("control\n")
    with open(f"{WORK}/targets", "w") as f:
        f.write("\n".join(TARGETS))
    run(RESTIC, "init", env={"RESTIC_REPOSITORY": f"{WORK}/repo", "RESTIC_PASSWORD": "disposable",
                             "RESTIC_CACHE_DIR": f"{WORK}/cache", "HOME": WORK})
    install(build(second=False))
    register()


def rebuild():
    new = build(second=True)  # first, so that a failed build leaves the agent as it was
    print(run(PROGRAM, "unregister").stdout, end="")
    end = time.time() + 15
    while time.time() < end and run("launchctl", "print", JOB, check=False).returncode == 0:
        time.sleep(0.2)
    if run("launchctl", "print", JOB, check=False).returncode == 0:
        sys.exit("launchd still runs the old app; run rebuild again")
    install(new)
    register()


def attempt():
    for who in ("app", "restic"):
        seen = len(log_text())
        request = f"{WORK}/try-{who}"
        open(request, "w").close()
        try:
            wait(f"{who}: done", seen, 330)
        finally:
            if os.path.exists(request):  # or the next instance would act on it
                os.remove(request)
                print("the app did not read the request; is it running?")


def state():
    r = run("launchctl", "print", JOB, check=False)
    keep = ("state =", "last exit code", "last terminating signal", "runs =", "pid =")
    print("launchd: " + ("; ".join(x.strip() for x in r.stdout.splitlines() if x.strip().startswith(keep)) or "not loaded"))
    print(log_text().replace(WORK, "$WORK"), end="")


def cleanup():
    """Undoes every step, whatever happens to the others; can be run again."""
    failed = []

    def step(name, *args, fine=(0,)):
        try:
            r = run(*args, check=False)
            if r.returncode not in fine:
                failed.append(f"{name}: exit {r.returncode} {(r.stdout + r.stderr).strip()}")
            return r.stdout
        except (OSError, subprocess.SubprocessError) as e:
            failed.append(f"{name}: {e}")
            return ""

    if os.path.exists(PROGRAM):
        step("unregister", PROGRAM, "unregister")
        step("privacy records", "tccutil", "reset", "All", ID)  # always with the ID, to touch no other app
    else:
        print("no app to unregister, and no privacy records reset")
    step("job", "launchctl", "bootout", JOB, fine=(0, 3, 113))
    time.sleep(1)
    step("the job is still loaded", "launchctl", "print", JOB, fine=(113,))
    # launchd's instance names only WORK in its arguments, without a slash.
    step("a process is left", "pgrep", "-f", WORK, fine=(1,))
    if not failed:
        try:
            if os.path.exists(OUT):
                shutil.rmtree(OUT)
        except OSError as e:
            failed.append(f"files: {e}")
        # Last: done before the files were deleted, it left a record behind.
        # Its exit code does not matter when the record is already gone.
        step("Launch Services", LSREGISTER, "-u", APP, fine=range(-255, 256))
        if ID in step("Launch Services dump", LSREGISTER, "-dump"):
            failed.append("Launch Services still knows the app")
    # macOS keeps a disabled background item record; see the README. It is not
    # read here, because sfltool once hung, perhaps waiting for a password.
    print("cleanup: " + ("; ".join(failed) + (f"; kept {WORK}" if os.path.exists(WORK) else "") if failed else "done, and the files are gone"))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    steps = {"fetch": fetch, "start": start, "try": attempt, "rebuild": rebuild, "state": state, "cleanup": cleanup}
    if len(sys.argv) != 2 or sys.argv[1] not in steps:
        sys.exit(__doc__)
    steps[sys.argv[1]]()
