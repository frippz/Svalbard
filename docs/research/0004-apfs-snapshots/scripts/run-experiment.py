#!/usr/bin/env python3
"""Runs the APFS snapshot experiments and prints what each step did.

Run from the repository root, after the engine evaluation's fetch-engines.sh:

    docs/research/0004-apfs-snapshots/scripts/run-experiment.py [snapshots] [copies]

Everything it writes, erases or deletes is on disk images this script creates
in a fresh temporary directory and removes on exit. Outside them it only opens
macOS's privacy database, to learn whether it has Full Disk Access, without
reading it, and runs one short `launchd` job. It needs no root. Each part takes one to two
minutes, and the two can run side by side. It never calls
`tmutil localsnapshot`, which would snapshot the startup volume, and erases or
deletes only on a device that one of its own attached images supplies at that
moment.
"""
import os
import plistlib
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
RESTIC = os.path.join(HERE, "../../0001-backup-engine-evaluation/out/bin/restic")
ROUNDS = 12
ENTITLEMENT = {"com.apple.developer.vfs.snapshot": True}

work = None  # the temporary directory, set by main
children = []


def scrub(text):
    return text.replace(work, "$WORK").replace(os.path.expanduser("~"), "$HOME")


def say(text=""):
    print(scrub(str(text)), flush=True)


def run(*args, check=False, timeout=60, **kw):
    r = subprocess.run(args, capture_output=True, text=True, timeout=timeout, **kw)
    if check and r.returncode:
        raise RuntimeError(scrub(f"{args} exited {r.returncode}: {r.stdout}{r.stderr}"))
    return r


def show(label, *args, **kw):
    """Runs a step whose failure is a result, and prints its exit and last line."""
    r = run(*args, **kw)
    lines = (r.stdout + r.stderr).strip().splitlines()
    code = f"killed by signal {-r.returncode}" if r.returncode < 0 else f"exit {r.returncode}"
    say(f"  {label}: {code}{'; ' + lines[-1].strip() if lines else ''}")
    return r


def plist(*args):
    return plistlib.loads(subprocess.run(args, capture_output=True, check=True, timeout=60).stdout)


def attach(image, mountpoint):
    os.makedirs(mountpoint, exist_ok=True)
    found = plist("hdiutil", "attach", "-plist", "-nobrowse", "-owners", "on",
                  "-mountpoint", mountpoint, image)["system-entities"]
    return next(e["dev-entry"] for e in found if e.get("mount-point"))


def attached():
    """This script's attached images and their devices now. Asked each time,
    because macOS gives a freed device number to the next disk."""
    return {i["image-path"]: [e["dev-entry"] for e in i["system-entities"]]
            for i in plist("hdiutil", "info", "-plist")["images"]
            if os.path.realpath(i["image-path"]).startswith(work + "/")}


def detach(image, check=True):
    devices = next((d for path, d in attached().items() if os.path.realpath(path) == image), None)
    if devices:
        return run("hdiutil", "detach", "-force", "-quiet", min(devices, key=len), check=check)


def image(name, fs="APFS", size="300m"):
    path = f"{work}/{name}.dmg"
    run("hdiutil", "create", "-quiet", "-size", size, "-fs", fs, "-volname", name, path, check=True)
    return attach(path, f"{work}/{name}")


def mine(device):
    if not any(device in devices for devices in attached().values()):
        raise RuntimeError(f"{device} does not belong to this experiment")
    return device


def mounted_at(device):
    return plist("diskutil", "info", "-plist", device).get("MountPoint")


def remount(device, mountpoint):
    run("diskutil", "unmount", mine(device), check=True)
    run("diskutil", "mount", "-mountOptions", "nobrowse,owners", "-mountPoint", mountpoint, device, check=True)


def snapshots(device):
    return plist("diskutil", "apfs", "listSnapshots", "-plist", device)["Snapshots"]


def replicate(source, target, mountpoint):
    """Erases target and copies source to it; asr leaves a snapshot on target."""
    r = run("asr", "restore", "--source", mine(source), "--target", mine(target),
            "--erase", "--noprompt")
    if r.returncode == 0:
        remount(target, mountpoint)
    return r


def delete(device, snapshot):
    return ("diskutil", "apfs", "deleteSnapshot", mine(device), "-uuid", snapshot["SnapshotUUID"], "-wait")


def mount_snapshot(volume, snapshot, directory):
    os.makedirs(directory, exist_ok=True)
    return ("mount_apfs", "-o", "rdonly,nobrowse", "-s", snapshot["SnapshotName"], volume, directory)


def cleanup():
    """Removes everything the run made; returns whether that worked."""
    for child in children:
        child.kill()
    try:
        for line in run("mount").stdout.splitlines():
            where = line.split(" on ", 1)[1].rsplit(" (", 1)[0]
            if where.startswith(work + "/") and "@/dev/" in line.split(" on ")[0]:
                run("umount", "-f", where)
        for path in attached():
            detach(os.path.realpath(path), check=False)
        left = list(attached()) or [x for x in run("mount").stdout.splitlines() if work in x]
    except (subprocess.SubprocessError, OSError) as e:
        left = [e]
    if left:
        print(f"CLEANUP INCOMPLETE: {left}, {work} kept", file=sys.stderr)
        return False
    shutil.rmtree(work)
    return True


def restic_env(repository):
    return {"HOME": f"{work}/home", "RESTIC_PASSWORD": "disposable", "PATH": "/usr/bin:/bin",
            "RESTIC_REPOSITORY": f"{work}/{repository}", "TMPDIR": work}


def full_disk_access():
    """Opens the privacy database, which needs Full Disk Access, and reads nothing."""
    try:
        os.close(os.open("/Library/Application Support/com.apple.TCC/TCC.db", os.O_RDONLY))
        return True
    except PermissionError:
        return False


def without_full_disk_access(*args):
    """Runs a command as a launchd job, which does not inherit this process's privacy access."""
    label, log = f"svalbard-0004-{os.getpid()}", f"{work}/job.log"
    probe = "(: < '/Library/Application Support/com.apple.TCC/TCC.db') 2>/dev/null && echo FDA yes || echo FDA no"
    script = f'{probe}; "$@" 2>&1; echo "exit $?"; echo finished; sleep 60'
    try:
        run("launchctl", "submit", "-l", label, "-o", log, "--", "/bin/sh", "-c", script, "sh", *args, check=True)
        for _ in range(40):
            time.sleep(0.25)
            if os.path.exists(log) and "finished" in open(log).read():
                return " | ".join(open(log).read().split("\n")[:-2])
        return "no answer in 10 s"
    finally:
        run("launchctl", "remove", label)


def context():
    say("== Context")
    version = [run("sw_vers", f"-{x}", check=True).stdout.strip() for x in ("productVersion", "buildVersion")]
    say(f"  macOS {version[0]} ({version[1]}), {run(RESTIC, 'version', check=True).stdout.strip()}")
    say(f"  python {sys.version.split()[0]}, SQLite {sqlite3.sqlite_version}, uid {os.getuid()}")
    say(f"  this process has Full Disk Access: {full_disk_access()}")

def build_snap():
    run("clang", "-Wall", "-Werror", "-o", f"{work}/snap", f"{HERE}/snap.c", check=True)
    shutil.copy(f"{work}/snap", f"{work}/snap-entitled")
    with open(f"{work}/entitlement.plist", "wb") as f:
        plistlib.dump(ENTITLEMENT, f)
    run("codesign", "-s", "-", "-f", "--entitlements", f"{work}/entitlement.plist",
        f"{work}/snap-entitled", check=True)


def snapshot_steps(source, source_dir, target, target_dir):
    snap, entitled = f"{work}/snap", f"{work}/snap-entitled"
    say("\n== Creating a snapshot")
    show("fs_snapshot_create, no entitlement", snap, "create", source_dir, "svalbard-test")
    show("fs_snapshot_create, ad-hoc signed with the entitlement", entitled, "create", source_dir, "svalbard-test")
    show("tmutil isexcluded (is the image in Time Machine?)", "tmutil", "isexcluded", source_dir)
    with open(f"{source_dir}/note", "w") as f:
        f.write("before")
    r = replicate(source, target, target_dir)
    say(f"  asr replication to a second image: exit {r.returncode}; snapshots on source {len(snapshots(source))}, on target {len(snapshots(target))}")
    if r.returncode:
        raise RuntimeError(r.stdout + r.stderr)
    s = snapshots(target)[0]

    say("\n== Listing, mounting and deleting it")
    with open(f"{target_dir}/note", "w") as f:
        f.write("after")
    where = f"{work}/snapshot"
    os.makedirs(where, exist_ok=True)
    show("fs_snapshot_list", snap, "list", target_dir)
    show("fs_snapshot_mount", snap, "mount", target_dir, s["SnapshotName"], where)
    say(f"  mount_apfs -s from a launchd job: {without_full_disk_access(*mount_snapshot(target_dir, s, where))}")
    if os.path.ismount(where):
        run("umount", where, check=True)
    show("mount_apfs -s", *mount_snapshot(target_dir, s, where))
    with open(f"{where}/note") as a, open(f"{target_dir}/note") as b:
        say(f"  note in the snapshot: {a.read()!r}; on the live volume: {b.read()!r}")
    show("write into the snapshot", "touch", f"{where}/new")
    show("fs_snapshot_delete", snap, "delete", target_dir, s["SnapshotName"])
    show("diskutil deleteSnapshot while mounted", *delete(target, s))

    say("\n== restic reading the snapshot, mounted twice at one path")
    env = restic_env("repo-paths")
    run(RESTIC, "init", env=env, check=True)
    for label in ("first mount", "second mount"):
        out = run(RESTIC, "backup", f"{where}/note", env=env, check=True).stdout
        say(f"  {label}: " + "; ".join(" ".join(x.split()) for x in out.splitlines() if x.startswith(("Files", "Dirs"))))
        run("umount", where, check=True)
        run(*mount_snapshot(target_dir, s, where), check=True)
    say(f"  path stored in the repository: {run(RESTIC, 'ls', 'latest', env=env, check=True).stdout.strip().splitlines()[-1]}")

    say("\n== After a crash")
    holder = subprocess.Popen(["tail", "-f", f"{where}/note"], stdout=subprocess.DEVNULL)
    children.append(holder)
    time.sleep(0.3)
    holder.send_signal(signal.SIGKILL)
    holder.wait()
    say(f"  reader killed: snapshot still mounted {os.path.ismount(where)}, still listed {len(snapshots(target)) == 1}")
    for label, force_first in (("after the snapshot was unmounted", False), ("after a refused forced detach", True)):
        if not snapshots(target):
            say("  the snapshot is gone, nothing left to test")
            break
        if force_first:
            run(*mount_snapshot(target_dir, s, where), check=True)
            r = detach(f"{work}/target.dmg", check=False)
            say(f"  image detached by force while the snapshot is mounted: exit {r.returncode}")
        run("umount", "-f", where)
        detach(f"{work}/target.dmg")
        target = attach(f"{work}/target.dmg", target_dir)
        say(f"  image attached again {label}: {len(snapshots(target))} snapshot(s)")
    for left in snapshots(target):
        say(f"  marked purgeable: {left.get('Purgeable')}")
        show("diskutil deleteSnapshot, not mounted", *delete(target, left))
    say(f"  snapshots left {len(snapshots(target))}")
    return target


def other_filesystems():
    say("\n== Volumes of other formats")
    for name, fs in (("apfs", "APFS"), ("hfs", "HFS+"), ("exfat", "ExFAT")):
        device = image(name, fs, "40m")
        where = mounted_at(device)
        with open(f"{where}/a", "w") as f:
            f.write("x")
        say(f"  {fs}: {run(work + '/snap', 'caps', where).stdout.strip()}; "
            f"{run(work + '/snap', 'list', where).stdout.strip()}; "
            f"{run(work + '/snap', 'clone', where + '/a', where + '/b').stdout.strip()}")


def committed(source_dir, writer):
    while True:
        if writer.poll() is not None:
            raise RuntimeError("the writer died")
        try:
            with open(f"{source_dir}/committed") as f:
                return int(f.read())
        except (FileNotFoundError, ValueError):
            time.sleep(0.05)


def judge(copy, at_least):
    """Names everything wrong with a copy of the writer's directory."""
    wrong = []
    try:
        db = sqlite3.connect(f"{copy}/app.db")
        if db.execute("pragma integrity_check").fetchone()[0] != "ok":
            wrong.append("integrity check fails")
        if db.execute("select sum(balance) from account").fetchone()[0] != 0:
            wrong.append("balances do not add up")
        if db.execute("select count(*) from ledger").fetchone()[0] < at_least:
            wrong.append("committed transactions missing")
        db.close()
    except sqlite3.DatabaseError as e:
        wrong.append(f"cannot be read ({e})")
    if not os.path.exists(f"{copy}/pair"):
        return wrong
    try:
        with open(f"{copy}/pair/first") as a, open(f"{copy}/pair/second") as b:
            if int(a.read()) < int(b.read()):
                wrong.append("file pair out of order")
    except FileNotFoundError:
        wrong.append("file missing")
    return wrong


def consistency(source, source_dir, target, target_dir):
    say(f"\n== Copying a directory while it is written, {ROUNDS} rounds each")
    data = f"{source_dir}/data"
    writer = subprocess.Popen([sys.executable, f"{HERE}/writer.py", data])
    children.append(writer)
    committed(source_dir, writer)
    time.sleep(1)
    env = restic_env("repo")
    run(RESTIC, "init", env=env, check=True)
    # Copies go beside the data, on the same volume, as clones require.

    def pair(copy):
        os.mkdir(f"{copy}/pair")
        for name in ("first", "second"):
            shutil.copyfile(f"{data}/pair/{name}", f"{copy}/pair/{name}")

    def database_only(copy):
        shutil.copyfile(f"{data}/app.db", f"{copy}/app.db")

    def files(copy):
        for name in ("app.db", "app.db-wal"):
            shutil.copyfile(f"{data}/{name}", f"{copy}/{name}")
        pair(copy)

    def slowly(copy):
        # Reads the database over about a second, as a backup limited by its upload does.
        with open(f"{data}/app.db", "rb") as a, open(f"{copy}/app.db", "wb") as b:
            part = os.path.getsize(f"{data}/app.db") // 20 + 1
            while block := a.read(part):
                b.write(block)
                time.sleep(0.05)
        shutil.copyfile(f"{data}/app.db-wal", f"{copy}/app.db-wal")
        pair(copy)

    def clone(source_file, copy):
        for _ in range(50):
            out = run(f"{work}/snap", "clone", source_file, copy)
            if out.returncode == 0:
                return
            refused.append(out.stdout.strip())
        raise RuntimeError(refused[-1])

    def clones(copy):
        for name in ("app.db", "app.db-wal"):
            clone(f"{data}/{name}", f"{copy}/{name}")
        os.mkdir(f"{copy}/pair")
        for name in ("first", "second"):
            clone(f"{data}/pair/{name}", f"{copy}/pair/{name}")

    def sqlite_backup(copy):
        db = sqlite3.connect(f"file:{data}/app.db?mode=ro", uri=True, timeout=20)
        out = sqlite3.connect(f"{copy}/app.db")
        db.backup(out)
        out.close()
        db.close()

    def restic(copy):
        out = run(RESTIC, "backup", ".", cwd=data, env=env)
        codes.append(out.returncode)
        refused.extend(x.strip() for x in out.stderr.splitlines() if x.startswith("error:"))
        saved = [x.split()[1] for x in out.stdout.splitlines() if x.startswith("snapshot ") and x.endswith(" saved")]
        run(RESTIC, "restore", saved[0], "--target", copy, env=env, check=True)

    for label, method in (("copy of app.db alone", database_only), ("copy of all files, fast", files),
                          ("copy of all files over a second", slowly),
                          ("clone of each file", clones), ("SQLite backup API", sqlite_backup),
                          ("restic backup and restore", restic)):
        codes, refused, faults, bad, started = [], [], {}, 0, time.time()
        for n in range(ROUNDS):
            copy = f"{source_dir}/copy"
            os.mkdir(copy)
            least = committed(source_dir, writer)
            method(copy)
            wrong = judge(copy, least)
            bad += bool(wrong)
            for w in wrong:
                faults[w] = faults.get(w, 0) + 1
            shutil.rmtree(copy)
        detail = "; ".join(f"{k}: {v}" for k, v in sorted(faults.items())) or "none"
        extra = f"; restic exit codes {sorted(set(codes))}" if codes else ""
        extra += f"; {len(refused)} error(s), such as {refused[0]!r}" if refused else ""
        say(f"  {label}: {bad} of {ROUNDS} inconsistent ({detail}){extra} [{time.time() - started:.0f} s]")

    say("\n== The whole volume frozen at one moment")
    least = committed(source_dir, writer)
    r = replicate(source, target, target_dir)
    say(f"  asr of the volume while it is written: exit {r.returncode}; {(r.stdout + r.stderr).strip().splitlines()[-1]}")
    say(f"  writer still running {writer.poll() is None}")
    if r.returncode == 0:
        say(f"  faults in the replica: {judge(target_dir + '/data', least) or 'none'}")


def main():
    parts = sys.argv[1:] or ["snapshots", "copies"]
    if set(parts) - {"snapshots", "copies"}:
        sys.exit("usage: run-experiment.py [snapshots] [copies]")
    global work
    if not os.access(RESTIC, os.X_OK):
        sys.exit("Run docs/research/0001-backup-engine-evaluation/scripts/fetch-engines.sh first.")
    work = os.path.realpath(tempfile.mkdtemp(prefix="svalbard-0004-"))
    clean = False
    for number in (signal.SIGTERM, signal.SIGALRM, signal.SIGHUP):
        signal.signal(number, lambda n, _: sys.exit(f"stopped by signal {n}"))  # so cleanup runs
    try:
        context()
        build_snap()
        source = image("source", size="900m")
        target = image("target", size="900m")
        source_dir, target_dir = f"{work}/source", f"{work}/target"
        if "snapshots" in parts:
            target = snapshot_steps(source, source_dir, target, target_dir)
            other_filesystems()
        if "copies" in parts:
            consistency(source, source_dir, target, target_dir)
    finally:
        clean = cleanup()
    if not clean:
        sys.exit(1)


if __name__ == "__main__":
    main()
