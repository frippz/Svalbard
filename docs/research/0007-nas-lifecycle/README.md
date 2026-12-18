# Backup and restore lifecycle on a local repository

## Question

Can the candidate engines run Svalbard's whole lifecycle reliably against a
local disk and a NAS, over a mounted SMB share and over SFTP, including an
interrupted backup and an unavailable destination? And how do we stop a
backup from writing into the empty local mount-point folder that a
disconnected NAS share leaves behind? This document answers both for local
stand-ins and, with the same script, for a [NAS](#nas-run).
Tickets: [#7](https://github.com/frippz/Svalbard/issues/7) and
[#12](https://github.com/frippz/Svalbard/issues/12).

## Sources

- The [engine evaluation](../0001-backup-engine-evaluation/README.md), which
  recommends rustic and pins restic 0.20.0 and rustic 0.12.0 with their
  SHA-256 values, and its findings on
  [interruption](../0001-backup-engine-evaluation/README.md#cancellation-and-interruption)
  and [locking](../0001-backup-engine-evaluation/README.md#repository-locking-and-concurrent-access).
- The proposed [ADR 0001](../../adr/0001-backup-engine.md) (rustic) and the
  proposed [ADR 0002](../../adr/0002-restic-engine.md) (restic), which
  supersedes it. Neither is accepted, so this ticket tests both engines.
- The [Glacier experiment script](../0002-glacier-restic/scripts/glacier.sh),
  whose dry-run, confirmation and log-scrubbing pattern the script follows.
- The engines' own `--help` output, and the `diskutil`, `hdiutil`, `sshd`
  and `sftp` manual pages of macOS 27.3.
- OpenSSH's [sshd_config(5)](https://man.openbsd.org/sshd_config#MaxStartups)
  on `MaxStartups`, read on 2026-12-15.

## Assumptions

- A mounted NAS share behaves like any other mounted volume in the one way
  this risk depends on: when it disconnects, its mount point is left as an
  empty folder on the startup disk. A disk image mounted at a folder of our
  choosing reproduces that.
- Force-unmounting a volume during a backup stands in for a share that
  drops, and killing the SSH client stands in for an SFTP connection that
  drops. A real SMB disconnect can behave differently, for example by
  hanging instead of failing; neither run tested one.
- The local SFTP server, an `sshd` started as the user on `127.0.0.1`,
  behaves like the NAS's SFTP server for these steps, apart from limits on
  concurrent connections (see [Lifecycle](#lifecycle)).

## Method

The script is
[`scripts/lifecycle.sh`](scripts/lifecycle.sh). Its header lists the
commands. Run from the repository root:

```sh
s=docs/research/0007-nas-lifecycle/scripts/lifecycle.sh
o=$PWD/docs/research/0007-nas-lifecycle/out
$s fetch && $s dataset
$s image attach && $s sftpd start && mkdir -p "$o/dir" "$o/sftp"
for engine in restic rustic; do
  $s run $engine "$o/dir"
  $s run $engine "$o/mnt/local"
  $s run $engine "sftp:127.0.0.1:$o/sftp"
done
$s scrub
```

`run <engine> <location>` creates a new folder
`svalbard-0007-<engine>-<random>` in the location, writes a random marker
file into it, and does every step against that folder only. Each step prints
PASS or FAIL, observations print INFO, and a summary closes the log in
`out/results/`. The steps:

1. Create the repository.
2. Back up a copy of the dataset, recording a SHA-256 manifest of every file.
3. Modify a file, change another, delete a file and a folder, add a file;
   back up again with a second manifest.
4. Browse: list both snapshots, and check that each lists every file of its
   manifest.
5. Restore single files from both snapshots, and the deleted file from the
   first, and compare their checksums.
6. Restore each whole snapshot and one subfolder, and compare every restored
   file with the manifest: each mismatched, missing or unexpected file is
   printed.
7. `check`.
8. Interrupt: back up 512 MiB of new random data and send SIGKILL to the
   engine once its first new pack exists; then `check`, unlock (restic
   only), `check`, a new backup and `check`. The step fails if the backup
   had already saved its snapshot.
9. Unavailable destination: back up new data and cut the destination once a
   pack exists, by force-unmounting a mounted location or killing the SSH
   connections to an SFTP host; record the engine's exit and anything it
   wrote into the empty mount point; make the destination available again;
   then recover as in step 8.
10. Disconnected mount (mounted locations only): with the volume unmounted,
    evaluate the guards below and a backup with no guard; then make the
    mount point read-only underneath, mount again, cut another backup
    mid-way, and recover.
11. `check --read-data`.

A location outside `out/` is a dry run unless `--apply` is given, and then
the script asks for `yes`; `cleanup <run>` deletes a run's folder only if
its marker matches the run's state. The dataset is 128 MiB of random files
in nested folders, with an empty file. Logs are scrubbed of user, host and
home names.

Run on 2026-12-15 on a Mac with Apple silicon (M2 Max), macOS 27.3, with
restic 0.20.0, rustic 0.12.0 (both verified against the pinned SHA-256
values), the system's OpenSSH 10.6p1, jq 1.8.2 and OpenSSL 4.1.1. The plain
directory was a folder under `out/`; the mounted location was a 4 GiB
APFS sparse disk image attached at `out/mnt/local`; the SFTP location was a
folder under `out/` served by the script's `sshd` on `127.0.0.1:22722`,
which needs no system setting such as Remote Login. The script ran
each engine once against the plain directory, twice against the disk image
and twice over SFTP, and rustic three more times over SFTP; earlier runs
while the script was being written are counted where they add
observations.

For [#12](https://github.com/frippz/Svalbard/issues/12) the unchanged script
ran on 2026-12-15 and 2026-12-18 from the same Mac, with macOS 27.3 and the
same engine versions, against a dedicated, empty test share on a Synology
NAS. Each engine ran once over SMB, with the share mounted by the user at a
folder in the home directory, and once over SFTP, through an `~/.ssh/config`
alias with key authentication:

```sh
$s --apply run <engine> <mount point of the share>
$s --apply run <engine> sftp:<alias>:/<share>
```

Over SFTP to a NAS the script cannot see the repository's packs, so it
interrupts and cuts the backup in steps 8 and 9 after 3 seconds
(`SVALBARD_KILL_AFTER`) instead of at the first new pack. The two rustic
runs ran at the same time, each in its own repository.

## Results

### Lifecycle

| Step | Plain directory, both engines | Disk image, both engines | SFTP, restic | SFTP, rustic |
| --- | --- | --- | --- | --- |
| Create, two backups | PASS | PASS | PASS | PASS in 4 of 5 runs |
| Browse both snapshots | PASS | PASS | PASS | PASS in those 4 |
| Restore single files | PASS | PASS | PASS | PASS in those 4 |
| Restore whole folders, every checksum | PASS | PASS | PASS | PASS in those 4 |
| Interrupted backup, then recovery | PASS | PASS | PASS | PASS in those 4 |
| Unavailable destination, then recovery | not tested: no mount | PASS | PASS | PASS in those 4 |
| `check --read-data` at the end | PASS | PASS | PASS | PASS in those 4 |

In the fifth rustic SFTP run, creating the repository failed and every
later step failed with it (below).

**Verified.** Both engines complete the lifecycle on all three stand-ins:
every restored file of both snapshots, of a subfolder and of single files,
including one deleted after the first snapshot, matches its manifest's
SHA-256, and `check --read-data` passes after all scenarios.

**Verified.** rustic's SFTP backend failed to create the repository in one
of five runs: the local `sshd` dropped a connection with "drop connection
#10 ... MaxStartups", and rustic stopped with "Creating directory
`data/ff/` failed". rustic opens many SSH connections at once (24 master
connections were left running after one run). **Documented:** OpenSSH's
default `MaxStartups 10:30:100` starts refusing new unauthenticated
connections at 10 (sshd_config(5)). **Verified:** restic uses one SSH
connection and never hit the limit.

**Verified.** rustic over SFTP leaves an SSH master connection
(`ControlPersist=yes`) running after each command, 14 to 24 per run, with a
folder holding its socket and a log under `$XDG_STATE_HOME`, by default
`~/.local/state/.ssh-connection*`. The masters outlive rustic. Its
`known_hosts_strategy = "accept"` option also added the test server's host
key to the user's own `~/.ssh/known_hosts` during a probe; the script now
gives rustic a wrapper that keeps the key in `out/`, and points
`XDG_STATE_HOME` at a short folder in `/tmp` (a path under `out/` is too
long for the socket), and stops the masters after the run.

### Interrupted backup

**Verified.** restic: after SIGKILL the next `check` fails with exit 11,
"repository is already locked", until `restic unlock` removes the stale
lock; then `check` passes and the next backup succeeds. This matches the
engine evaluation.

**Verified.** rustic: it takes no locks, so `check` passes straight after
SIGKILL, with a warning for each pack the killed run uploaded: "pack ... not
referenced in index. Can be a parallel backup job. To repair: 'rustic
repair index'". The next backup succeeds. The warnings stay until a repair
or prune.

### Unavailable destination

**Verified.** Over SFTP, killing the SSH connections makes both engines
fail the backup with exit 1 (restic: "ssh command exited: exit status
255"); restic leaves its lock, which needs `unlock`. Both recover as after
an interruption.

**Verified, and the main risk.** On a mounted location, force-unmounting
the volume during a backup does not stop either engine. Both carry on
writing into the empty mount point on the startup disk, recreating the
repository's folders there:

| Engine | Exit | Written into the empty mount point |
| --- | --- | --- |
| restic, 4 runs | 0 each time, "snapshot ... saved" | 440 to 465 MiB: data packs, an index and a snapshot file |
| rustic, 3 runs | 0 once, 1 twice ("Not all snapshots were generated successfully!") | 370 to 445 MiB of data packs, with an index and a snapshot file in the run that exited 0 |

restic reports success even though its snapshot exists only in a stray
folder on the startup disk; its only complaint is a warning that it could
not remove its lock. An app that trusts the exit code would record a
backup that is not in the repository and fill the startup disk.

### Disconnected-mount guards

With the volume unmounted, the mount point is an empty folder:

| Guard | Detects the disconnect before a backup | Stops writes during a backup |
| --- | --- | --- |
| None: run the engine | Yes: both refuse a folder with no repository (restic exit 10, "repository does not exist"; rustic exit 1) | No: see the table above |
| Mount check: the location's device differs from its parent's (`stat -f %d`) | Yes | No, unless repeated during the backup |
| Marker file in the repository folder | Yes | No |
| Read-only mount point: the folder under the mount has no write permission | Not by itself | Yes: both engines fail with exit 1 and write nothing |

**Verified.** Each row was observed with both engines. The engines' own
refusal protects only a backup started after the disconnect, and only
because the repository folder is missing; a backup that creates a
repository is not stopped: `rustic backup --init` into an empty folder
created a new repository there and saved its snapshot (a manual probe,
not part of the script). The
read-only mount point is the only guard that held while a backup was
running, and it needs no Svalbard code at run time: the owner of the mount
point removes its write permission once, while the share is unmounted.

The same guards held against a real SMB mount: see [NAS run](#nas-run).

### NAS run

| Step | SMB, restic | SMB, rustic | SFTP, restic | SFTP, rustic |
| --- | --- | --- | --- | --- |
| Create, two backups, browse | PASS | PASS | PASS | PASS |
| Restore files and folders, every checksum | PASS | PASS | PASS | PASS |
| Interrupted backup, then recovery | PASS | PASS | PASS | PASS |
| Unavailable destination, then recovery | PASS | PASS | PASS | PASS |
| Guards, then recovery | PASS, recovery by hand | PASS | no mount | no mount |
| `check --read-data` at the end | PASS, by hand | PASS | PASS | PASS |

**Verified.** The lifecycle proven locally holds on the NAS for both engines
over both transports.

**Verified.** The main risk is real on an SMB mount. Force-unmounting the
share during a backup left both engines writing into the empty mount point
on the startup disk:

| Engine | Exit | Written into the empty mount point |
| --- | --- | --- |
| restic | 0, "snapshot ... saved" | 444 MiB: data packs, an index and a snapshot file |
| rustic | 1, "Not all snapshots were generated successfully!" | 428 MiB of data packs |

**Verified.** The guards behaved as on the disk image, with both engines:
the mount check and the marker file detected the unmounted share; a backup
started without a guard was refused (restic exit 10, rustic exit 1) and
wrote nothing; and with a read-only mount point, a backup cut mid-way failed
with exit 1 and wrote nothing into it. The user could mount the share over
the read-only mount point without changing its mode.

**Verified.** Over SFTP, killing the SSH connections failed the backup with
exit 1 for both engines. rustic's SFTP backend worked with the
`~/.ssh/config` alias and did not hit a connection limit in its one run; it
left 24 SSH master connections running.

**Verified.** After a forced unmount, macOS did not mount the share again by
itself: in the longest observed wait it was still unmounted after more than
10 minutes.

**Verified.** The restic SMB run's script process ended during a three-day
pause, while it waited for the last remount. The steps left, the recovery
after the read-only guard and `check --read-data`, were then run by hand
with the script's restic commands on the same repository: `check` failed
with exit 11 on the 65-hour-old lock, `unlock` removed it, and `check`, a
new backup, `check` and `check --read-data` passed.

**Verified.** All four test repositories were deleted, the SFTP ones through
the SMB mount after the same marker check that `cleanup` does. The share was
empty afterwards, and the test user, who has no access to any other shared
folder, saw its home folder unchanged in a listing taken before and after.

## Limitations

- The NAS run covers one NAS and one run per engine and transport. One
  rustic run over SFTP does not rule out the connection failure seen
  locally in one of five.
- A forced unmount, of a disk image or an SMB share, is not a dropped
  network connection, and neither is a killed SSH client. **Unverified:**
  smbfs or the SFTP client may then hang, retry or return different errors,
  and macOS may remount the share on its own.
- The interruption and cut points are the first new pack, or 3 seconds into
  the backup over SFTP to the NAS; other points, such as during index or
  snapshot writes, were not targeted.

## Open questions

- How a backup behaves when the network or the NAS itself drops an SMB
  share, whether macOS then remounts it at the same mount point, and how a
  backup behaves while it does.
- Whether rustic's connection count can hit the NAS server's limits over
  more runs.

## Implications

- Svalbard must never treat an engine's exit 0 as proof that a backup
  reached a NAS destination on a mount. Before and after each backup it
  checks that the location is still the mounted volume and that the
  repository's marker is present, and it treats a backup during which the
  mount disappeared as failed.
- Svalbard should guard the mount point itself, by mounting shares it
  manages over a mount point without write permission, or by talking to
  the NAS over SFTP, where a dropped connection fails the backup.
- Svalbard should never initialise a repository on a location that was
  expected to hold one, and never pass rustic's `--init` on a scheduled
  backup.
- With restic, a killed or cut backup leaves a lock that Svalbard must
  clear safely, as ADR 0002 says. With rustic, the unreferenced packs need
  a repair or prune.
- If rustic is chosen, its SFTP backend needs Svalbard to limit or reuse
  SSH connections and to stop the master connections it leaves behind.

## Next steps

- A ticket for the app's mount guard: the mount check and marker before
  and after each backup, and how Svalbard prepares a read-only mount point.
- Record in ADR 0002's consequences, if it is accepted, that restic
  reports success for a backup cut by a disconnected mount.
