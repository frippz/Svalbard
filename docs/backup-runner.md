# Backup runner

How Svalbard drives restic: when it starts a run, what it passes, how it
survives sleep and long waits, and when it calls a run a success.

**Proposed design; nothing here is built.** It assumes restic 0.20.0, as the
proposed [ADR 0002](adr/0002-restic-engine.md) does, and is revised if
[#10](https://github.com/frippz/Svalbard/issues/10) decides otherwise. It
leaves which process runs backups, and how it is started, to
[#5](https://github.com/frippz/Svalbard/issues/5).

Backup plan, destination, backup set, repository, snapshot, retention rules and
budget mean what [#9](https://github.com/frippz/Svalbard/issues/9) settled;
[#26](https://github.com/frippz/Svalbard/issues/26) adds them to the
[glossary](../GLOSSARY.md). A backup set is one plan at one destination and has
its own repository.

Claims marked "seen in #8" were observed in the live Glacier run of
[#8](https://github.com/frippz/Svalbard/issues/8), whose findings are not yet
in the [Glacier research](research/0002-glacier-restic/README.md). Treat them
as unverified until they are.

## Shape

- An **operation** is one thing to finish: a backup, a restore, a check, a
  removal of old snapshots. It is saved to disk before it starts, so it
  outlives the process.
- A **run** is one restic process working on an operation. An operation may
  need several.

An operation's file holds what is needed to start the same restic command again, its
state, its attempts and its last error. It never holds a secret.
Every restic command below is safe to run again, so recovery from sleep, quit,
crash, network loss and restart is one rule: **start the operation's next run.**

One runner owns all operations. It runs one restic process per repository at a time,
which removes three problems at once: a prune beside a backup fails
([locking](research/0001-backup-engine-evaluation/README.md#repository-locking-and-concurrent-access)),
two backups compete, and nobody can tell whose lock is whose. The cost is that
a backup set makes no backups while an archive restore from it waits; its plan's
other backup sets are unaffected. See [Open questions](#open-questions).

## Scheduling

A pure function decides which backup sets are due from each one's schedule, the last finished
backup and the current time. It is evaluated at launch, on wake, when a
destination becomes reachable and when the next due time arrives.

- **Missed runs collapse into one.** A Mac that slept through six hourly
  backups makes one on wake.
- **Svalbard does not wake the Mac.** A missed backup runs at the next wake.
- **A destination that cannot be reached** leaves the backup due, not failed.
  Svalbard shows how long it has been due.
- **A failed run** is tried again after 5, 15 and 60 minutes, then at the next
  scheduled time. Every failure is logged and shown; the user is notified when
  the retries are used up, or at once when only they can fix it.

## A backup run

1. Check the destination: [mount](#vanished-mounts), then repository ID.
   `restic cat config` returns an ID that identifies the repository wherever
   it is reached ([design](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/design.rst?plain=1#L64-L81)); it must equal
   the one saved when the backup set was created. This replaces the marker file
   the [NAS research](research/0007-nas-lifecycle/README.md#disconnected-mount-guards)
   tested.
2. Run `restic backup --json` and keep its output.
3. Check the mount again.
4. Ask the repository for the snapshot ID that the backup's summary named.
5. Record the result.

**Exit 0 is not success.** When a share was unmounted during a backup, restic
wrote 444 MiB into the empty mount point on the startup disk, said "snapshot
... saved" and exited 0
([NAS run](research/0007-nas-lifecycle/README.md#nas-run)). A backup succeeded
only when steps 3 and 4 also pass. That proves the snapshot is there, not that
it can be restored; only a verified restore does.

Svalbard runs `restic init` only when the user creates a backup set. A repository
that has gone missing is an error, never a reason to create one.

| Exit | Meaning ([scripting](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/075_scripting.rst?plain=1#L148-L176)) | Svalbard |
| --- | --- | --- |
| 0 | done | success, if steps 3 and 4 pass |
| 3 | backup: some files could not be read | incomplete: the snapshot is kept, the files are listed, never shown as a plain success |
| 10 | no repository | stop and tell the user |
| 11 | locked | see [Locks](#locks) |
| 12 | wrong password | stop and tell the user |
| 130 | cancelled | cancelled if the user asked, otherwise failed |
| other | failed | failed, retried |

To cancel, Svalbard sends SIGINT, on which restic exits 130 without a snapshot
([interruption](research/0001-backup-engine-evaluation/README.md#cancellation-and-interruption)),
and SIGKILL only if it has not exited after 30 seconds.

**A failed check is not proof of damage.** restic prints "The repository is
damaged and must be repaired" for any error that names no broken pack or
snapshot ([cmd_check.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/cmd/restic/cmd_check.go#L402-L433)). In #8 expired
credentials produced that text on a sound repository (seen in #8). Svalbard
shows "could not verify" unless `broken_packs` or a broken snapshot is reported
and a second check reports it again. It never starts a repair itself.

### Removing old snapshots

#9 settled that Svalbard removes snapshots after a backup, within the retention
rules and budget the user approved. The runner adds three limits:

- It starts only after the backup passed steps 3 and 4, so a backup that went
  astray never costs an older snapshot.
- It names each snapshot to `restic forget` by ID and logs it, then runs
  `restic prune`. Svalbard picks the IDs, because restic has no rule for the
  180 days that Deep Archive snapshots are kept.
- On an archive class it passes `--repack-cacheable-only`, so prune never reads
  an archived pack
  ([prune](research/0002-glacier-restic/README.md#restics-cold-storage-support)).

## Sleep, wake and quit

**While data moves,** Svalbard asks macOS not to idle-sleep, with
[`idleSystemSleepDisabled`](https://developer.apple.com/documentation/foundation/processinfo/activityoptions/idlesystemsleepdisabled).
That flag covers idle sleep only; closing the lid still sleeps (unverified).
While an archive restore only waits, the Mac may sleep.

**On wake,** a running restic is left alone. After a long sleep it refreshes its
own lock if the lock still exists, and otherwise stops
([lock.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock.go#L187-L268)). If it exits, the
operation's next run starts. Whether an SMB or S3 connection survives sleep is unverified,
and the design does not depend on it.

**On quit, restart or crash,** the operation's file remains and the next launch starts
the next run. An interrupted backup uploads unfinished data again: after a
stopped first backup of one 1 GiB file, restic added the whole file again
([interruption](research/0001-backup-engine-evaluation/README.md#cancellation-and-interruption)).
What happens to a backup when the window closes or the app quits is #5's.

## Restoring from Glacier

A restore from Flexible Retrieval or Deep Archive first asks S3 to bring the
packs back, which takes up to 12 hours from Deep Archive at the Standard tier
and 48 at Bulk
([storage classes](research/0002-glacier-restic/README.md#what-each-storage-class-needs)).
Offering these classes at all waits for #8 and #10.

**Before it starts,** the user sees the size, the longest wait, the estimated
retrieval and download cost, and chooses the tier. Nothing is requested before
they accept.

**The command** is an ordinary `restic restore` with the Alpha flag
`RESTIC_FEATURES=s3-restore` and these options
([s3-restore](research/0002-glacier-restic/README.md#restics-cold-storage-support)):

| Option | Value | Why |
| --- | --- | --- |
| `s3.enable-restore` | `true` | off by default |
| `s3.restore-tier` | `Standard` or `Bulk` | the user's choice |
| `s3.restore-days` | `7` | restic's default; leaves time for a slow download and reruns |
| `s3.restore-timeout` | `24h` Standard, `72h` Bulk | restic's default of 24h is shorter than a Bulk retrieval |

**Waiting.** restic checks each pack once a minute, and ends if a check fails
about ten times in a row
([s3.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L567-L610)). So a long network outage ends
the run but not the retrieval, which carries on inside S3. restic's source notes
that its timers pause during standby
([lock.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock.go#L197-L199)), so the timeout counts
roughly the hours awake, and Svalbard keeps its own deadline by the clock:
the tier's longest wait plus 24 hours. Past it, the operation stops and asks
the user.

**Resuming** is the same command again:

- packs still being retrieved are not requested twice, and packs already back
  are read at once
  ([s3.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L481-L546));
- a copy that expires within `restore-days` is requested again to extend it,
  which costs a request per pack but no new wait (same source);
- files already restored are verified and only mismatching parts are fetched
  ([restore](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/050_restore.rst?plain=1#L126-L132)).

In #8 a one-file restore finished after 7 runs and 8.4 hours, with matching
checksums (seen in #8). Reruns follow the retry delays above and then every
hour. #8's script retried without a delay and used up 60 attempts in 12 seconds
once its login had expired (seen in #8).

**Progress.** restic prints only how many packs it waits for. The first version
shows that count, the start time and the latest expected end. Polling S3
for each pack would need an S3 client of our own.

## Credentials

**S3 uses one long-lived IAM access key,** kept in the Keychain, where
[Settings already stores it](../README.md). restic reads credentials from its
environment once, at start
([credentials](research/0002-glacier-restic/README.md#restics-cold-storage-support)),
so it cannot pick up renewed ones mid-run:

- **Temporary credentials** from a role assumed through single sign-on last at
  most an hour
  ([IAM](research/0002-glacier-restic/README.md#what-each-storage-class-needs)),
  and runs failed when they ran out (seen in #8).
- **The sign-on itself** expired after about 35 hours, inside a Bulk wait, and
  needs a person to renew it (seen in #8).

A key that does not expire is the simpler choice for unattended work, and its
risk is limited by what it may do: list one bucket, and get, put, delete and
restore objects in it. Delete is needed even without pruning, because restic
removes its own locks. The user creates the key; Svalbard never asks for
administrator credentials.

**The encryption password** is its own Keychain item, shared by all
repositories, as #9 settled. Without it every backup is unreadable, so Svalbard
makes the user save a copy elsewhere before the first repository is created.

**Reaching restic.** Svalbard reads both secrets from the Keychain when a run
starts and passes them in the environment of that process alone:
`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `RESTIC_PASSWORD`. They never
appear in arguments, the operation's file or the log. The environment is built from
nothing, so a stray `AWS_PROFILE` or `RESTIC_*` of the user's cannot change a
run. Considered instead:

- `--password-command` needs a helper that can read the Keychain item;
- a password file puts the secret on disk;
- neither covers the S3 key, which would still need the environment or a
  credentials file.

Whether another process of the same user can read that environment on macOS is
unverified.

If the Keychain refuses an item, the run does not start and the user is told.
Ad-hoc signed builds may prompt again after each build (unverified); unattended
runs need a stable signing identity, which #5 covers.

## Locks

restic locks the repository while it works. A run that is killed, or whose
credentials expire (seen in #8), leaves its lock behind. Backups still work
beside a leftover ordinary lock, but check and prune need the repository to
themselves and fail with exit 11
([lock_file.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock_file.go#L155-L208)). Taking a lock
never considers whether the old one is stale; only `restic unlock` does, which
explains why check failed after a kill in the
[engine evaluation](research/0001-backup-engine-evaluation/README.md#repository-locking-and-concurrent-access).

On exit 11 Svalbard:

1. makes sure it has no live restic process on that repository;
2. runs `restic unlock`, and logs it;
3. starts the operation's next run;
4. if it is still locked, reports that another computer or program is using the
   repository, and leaves the operation to the normal retries.

`restic unlock` removes a lock only when it is over 30 minutes old, or was made
on this host by a process that no longer exists
([lock_file.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock_file.go#L244-L278)). A live run
renews its lock every 5 minutes, so another computer's live lock is safe. If
that computer is asleep its lock can be removed, but its restic notices on wake
and stops
([lock_file.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock_file.go#L324-L362)).

**Svalbard never runs `unlock --remove-all`,** which also removes live locks. If
this Mac's host name has changed, or another process has reused the old
process ID, the lock simply clears after 30 minutes.

## Vanished mounts

This applies to every destination reached through a mount. Over SFTP a dropped
connection fails the backup with exit 1
([NAS run](research/0007-nas-lifecycle/README.md#nas-run)), and S3 has no mount.

**The guard is a read-only mount point.** Svalbard creates a folder of its own
for each share, removes its write permission, and mounts the share over it. If
the share vanishes, restic finds a folder it cannot write to and fails with exit
1. It was the only guard tested that held while a backup was running, and the
share mounted over it normally
([guards](research/0007-nas-lifecycle/README.md#disconnected-mount-guards)).

| When | Check | Catches |
| --- | --- | --- |
| Before | the folder is a mount point (its device differs from its parent's), and the repository ID matches | share not mounted, wrong share |
| During | the read-only folder underneath | share vanishing mid-run |
| After | the same device as before, and the snapshot is listed | anything the first two missed |

Before mounting, Svalbard also checks that the folder is empty and still
read-only. If it is not, it stops and shows what it found; it deletes nothing.

Svalbard refuses a mounted destination it cannot guard this way. Shares that
Finder mounts, and external disks, get their mount points from macOS; whether
those are safe when the volume vanishes is unverified, so they need a test
before Svalbard supports them.

## Open questions

- **#5:** which process hosts the runner, and Full Disk Access and Keychain
  access from it.
- **#9:** settled, except how to estimate the monthly S3 cost that a budget
  limits, which is [#27](https://github.com/frippz/Svalbard/issues/27).
- **#10:** accepting restic, and whether one early-deletion charge is
  acceptable. The 180-day rule keeps snapshots, but prune also deletes the packs
  an interrupted backup left behind, however young they are
  ([prune](research/0002-glacier-restic/README.md#restics-cold-storage-support)).
- **Backups during an archive restore:** one process per repository holds that
  backup set's backups back for up to 48 hours. restic allows a backup beside a restore, so
  the rule can be loosened for that pair if the wait proves a problem.
- **A real network drop:** only forced unmounts were tested. A hung SMB share
  may stall restic instead of failing it.

## Tickets to cut

After #10 accepts the engine:

1. Run restic: build the environment, parse its JSON, map exit codes, cancel.
2. Operations: save, resume after a relaunch, retry.
3. Confirm a backup, and clear stale locks.
4. Mount guard for SMB shares, with a test of a real network drop.
5. Scheduling, after #5.
6. Removing old snapshots, after #26, and for budgets after #27.
7. Archive restores: cost estimate, waiting and resuming, after #8.

Ready before then: a research ticket on external disks and Finder-mounted
shares.
