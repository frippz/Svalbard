# Backup runner

How Svalbard drives restic: when it starts a run, what it passes, how it
survives sleep and long waits, and when it calls a run a success.

**Mostly a proposed design.** Built so far: the app
[bundles restic](#the-bundled-restic), and `ResticRunner` starts one restic
process with the environment in [Reaching restic](#credentials), reads its
output, reports its
[exit code](#a-backup-run) and cancels it. `OperationRunner` saves operations
and runs them as [Shape](#shape) says; it retries a failed run after 5, 15 and
60 minutes and then ends the operation failed, except an
[archive restore](#restoring-from-glacier), and shows a failed or incomplete one in the menu bar. A
backup's stays there until a later backup of its backup set finishes, or the
set is removed. It
retries exit 11 like any failure. `BackupConfirmation` checks the repository ID
before and after each backup, and the snapshot after it. `Volumes` guards
[external disks](#external-disks); the guard for network shares is not built. `BackupSets`
creates a backup set's repository with `restic init`, after saving the
[encryption password](#credentials), then saves the backup set with the
repository ID; it reads both secrets for each run. On S3 the user first chooses
the backup set's [storage class](#s3-storage-classes). The main window creates
backup plans, destinations and backup sets, each set's repository in a new
folder of its own inside its destination. It also removes a destination that no
backup set uses, and, through `BackupScheduler`, a backup set without a waiting
or running backup; the repository is kept. `BackupScheduler` adds a
`restic backup` operation when a backup set's schedule says it is due, or
when the user chooses Back Up Now, as [Scheduling](#scheduling) says, except
watching for a destination to become reachable and notifying the user. It
records when each backup ended, and keeps the Mac from idle sleep while a
backup runs. The main window and the menu bar menu show each backup set's
[progress](#backup-progress), and the main window can cancel a backup. The main window [lists snapshots](#listing-snapshots) and
[restores](#restoring-files) from them, also from
[Glacier Deep Archive](#restoring-from-glacier).
Everything else here is planned. The design
assumes restic 0.20.0, the engine [ADR 0002](adr/0002-restic-engine.md) chose.
The runner lives in the app itself, which `launchd` starts, as
[ADR 0005](adr/0005-launch-agent.md) decides.

Backup plan, destination, backup set, repository, snapshot, retention rules and
budget are in the [glossary](../GLOSSARY.md). A backup set is one plan at one
destination and has
[its own repository](adr/0003-backup-sets.md).

Claims marked "seen in #8" were observed in the
[live Glacier run](research/0008-glacier-live-run/README.md).

## Shape

- An **operation** is one thing to finish: a backup, a restore, a check, a
  removal of old snapshots. It is saved to disk before it starts, so it
  outlives the process.
- A **run** is one try at finishing an operation: the restic process that does
  the work and, for a backup, the [checks](#a-backup-run) before and after it.
  An operation may need several.

An operation's file holds what the user asked for, its state, how many runs
failed, the process ID and start time of its current restic process, its last
error and, for a backup, what its checks need. It never holds a secret.
Each run builds its restic command afresh, from those choices and the
current settings, so recovery from sleep, quit, crash, network loss and restart
is one rule: **start the operation's next run.** At launch, Svalbard first stops a restic
process that a crashed Svalbard left running.

One runner owns all operations. It runs one restic process per repository at a
time, which removes three problems at once: a prune beside a backup fails
([locking](research/0001-backup-engine-evaluation/README.md#repository-locking-and-concurrent-access)),
two backups compete, and nobody can tell whose lock is whose.

**The one exception is a backup and an [archive
restore](#restoring-from-glacier),** which run beside each other, since the
restore can wait for days. Neither takes an exclusive lock
([lock.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/cmd/restic/lock.go#L34-L44)).
Everything else on the repository waits for the restore to end, such as a check,
a removal of old snapshots or a second restore. What waits for it does not hold
back later backups, unlike what waits for any other operation. An ordinary
restore holds its backup set's backups back until it ends.

## The bundled restic

- **Source.** `scripts/fetch-restic` downloads restic's official release and
  checks it against the SHA-256 pinned in
  [`Config/Restic.xcconfig`](../Config/Restic.xcconfig). The program is not in
  Git.
- **Build.** The build checks the program against the pin again and stops when
  it is missing or different. It never downloads.
- **Signing.** restic sits beside Svalbard's own executable and is signed with
  the app's identity and the hardened runtime, the layout in which one Full
  Disk Access grant [covered both](research/0044-full-disk-access/README.md#what-the-app-and-restic-could-read).
  After that its hash is no longer the pinned one; the app's signature covers
  it instead.

## S3 storage classes

Each backup set on S3 has a storage class, chosen before its repository is
created and never changed, as [ADR 0003](adr/0003-backup-sets.md) decides.
Svalbard offers Standard, Standard-IA, One Zone-IA and Glacier Instant
Retrieval, which can all be read at once, and Glacier Deep Archive, whose
backed up data must be [retrieved](#restoring-from-glacier) first. Flexible
Retrieval is not offered until a restore from it is tested.

Every restic command on the backup set's repository gets the class as
`-o s3.storage-class=<class>`, `init` included, since even a restore writes an
object: its lock
([cmd_restore.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/cmd/restic/cmd_restore.go#L149)). A command that only reads gets it too, where it changes
nothing. A backup set saved before classes existed is Standard, S3's
[default](https://docs.aws.amazon.com/AmazonS3/latest/API/API_PutObject.html).
A folder destination has no class and gets no option.

In Glacier Deep Archive restic keeps metadata in Standard, so snapshots can be
browsed at once. For the other classes it puts metadata in the chosen class too,
not only the backed up data
([which objects](research/0002-glacier-restic/README.md#restics-cold-storage-support)).
In Standard-IA, One Zone-IA and Glacier Instant Retrieval:

- small objects, such as locks, snapshots and small index files, are billed as
  128 KB, the classes' minimum size
  ([storage classes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/storage-class-intro.html));
- reading metadata outside restic's cache has the class's
  [retrieval fee](https://aws.amazon.com/s3/pricing/), also for a backup.

## Scheduling

A pure function decides which backup sets are due from each one's schedule, its
last ended backup, whatever its state, and the current time. It is evaluated at
launch, on wake, when the next due time arrives, when a schedule changes and
when a backup ends. Evaluating when a destination becomes reachable is planned.

- **Missed runs collapse into one.** A Mac that slept through six hourly
  backups makes one on wake.
- **Svalbard does not wake the Mac.** A missed backup runs at the next wake.
- **A destination that cannot be reached** fails the run, which is tried again
  as any other. The user is told to connect [a disk](#external-disks).
- **A failed run** is tried again after 5, 15 and 60 minutes, then at the next
  scheduled time. Every failure is logged and shown; the user is notified when
  the retries are used up, or at once when only they can fix it.

## A backup run

1. Check the destination: [mount](#vanished-mounts), then repository ID.
   `restic cat config --no-lock` returns an ID that identifies the repository
   wherever it is reached
   ([design](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/design.rst?plain=1#L64-L81));
   it must equal the one saved when the backup set was created. This replaces
   the marker file the [NAS
   research](research/0007-nas-lifecycle/README.md#disconnected-mount-guards)
   tested. This step comes before every restic command, not only a backup;
   so far only a backup checks the ID.
2. Run `restic backup --json` and keep its output. It leaves out
   `.Spotlight-V100` and `.Trashes` directly inside each of the plan's folders:
   the search index and Trash that macOS keeps at the top of a disk. macOS
   refused restic both (seen on macOS 27.3; unverified as a guarantee), so
   every backup of a whole disk would be incomplete. One that is itself a
   folder of the plan, or holds one, is not left out.
3. Check the mount and repository ID again.
4. Ask the repository for the snapshot ID that the backup's summary named,
   without restic's local cache, which proves nothing about the destination.
5. Record the result.

**Exit 0 is not success.** When a share was unmounted during a backup, restic
wrote 444 MiB into the empty mount point on the startup disk, said "snapshot
... saved" and exited 0
([NAS run](research/0007-nas-lifecycle/README.md#nas-run)). A backup succeeded
only when steps 3 and 4 also pass; otherwise the run failed and is retried. That
proves the snapshot is there, not that it can be restored; only a verified
restore does.

Svalbard runs `restic init` only when the user creates a backup set. A
repository that has gone missing is an error, never a reason to create one.

| Exit | Meaning ([scripting](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/075_scripting.rst?plain=1#L148-L176)) | Svalbard |
| --- | --- | --- |
| 0 | done | success, if steps 3 and 4 pass, otherwise failed, retried |
| 3 | backup: some files could not be read | incomplete, if steps 3 and 4 pass, otherwise failed, retried; the files are listed |
| 3 | forget: some snapshots could not be removed | failed, retried; prune does not run |
| 10 | no repository | stop and tell the user |
| 11 | locked | see [Locks](#locks) |
| 12 | wrong password | stop and tell the user |
| 130 | cancelled | failed, retried |
| other | failed | failed, retried |

Full Disk Access granted to Svalbard also covers restic. When the backup includes
protected files that Svalbard has no access to, because the grant is missing or
limited to other folders, restic exits 3 and names the files it was refused
([access check](research/0044-full-disk-access/README.md#what-the-app-and-restic-could-read)).

When the user cancelled the operation, it ends as cancelled whatever the exit
code, and is not retried.

To cancel, Svalbard sends SIGINT, on which restic exits 130 without a snapshot
([interruption](research/0001-backup-engine-evaluation/README.md#cancellation-and-interruption)),
and SIGKILL only if it has not exited after 30 seconds.

**A failed check is always shown, but not as proof of damage.** restic prints
"The repository is damaged and must be repaired" for any error that names no
broken pack or snapshot
([cmd_check.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/cmd/restic/cmd_check.go#L402-L433)), and expired credentials
produced that text on a sound repository (seen in #8). Svalbard reports that
verification failed, with restic's errors, and runs the check once more. If it
fails again, Svalbard says the backup may be damaged and what to do. It never
starts a repair itself.

### Backup progress

restic prints a status about 10 times a second (seen with 0.20.0; unverified
as a guarantee). `BackupReading` turns it into what Svalbard shows, since the
numbers mean less than they seem to
([progress.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/ui/backup/progress.go),
[json.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/ui/backup/json.go)):

- `bytes_done` is what restic has read, unchanged files included. It gives no
  uploaded amount until the backup ends, so nothing says "uploaded".
- Everything can be read long before the backup ends: a 48 MB backup with a
  limited upload rate said 100% after 0.8 of 7.6 seconds (seen with 0.20.0;
  unverified as a guarantee).
  Svalbard shows "Finishing…" instead of 100%.
- The total grows while restic counts files, so an early percentage can fall.
  Svalbard shows one only once the total has not changed for 3 seconds.
- `seconds_remaining` is left out when restic cannot tell, and then no time
  left is shown.

### Removing old snapshots

Svalbard removes snapshots after a complete backup, within the retention rules
and budget the user approved, as [ADR 0004](adr/0004-automatic-removal.md)
decides. The runner adds:

- It runs only after a backup that exited 0 and whose snapshot passed steps 3
  and 4. What happens when the destination is full is an
  [open question](#open-questions).
- Each run lists the snapshots and picks what to remove by the rules approved
  at that moment. A saved list would be unsafe to repeat: the rules may have
  changed, and `restic forget` removes nothing if one named snapshot is already
  gone
  ([cmd_forget.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/cmd/restic/cmd_forget.go#L204-L213)).
- It names the snapshots to `restic forget` by ID, then runs `restic prune`,
  and logs both. A rerun prunes even when no snapshot is left to remove, so a
  crash between the two leaves nothing behind. `--keep-within 180d` cannot
  express the Deep Archive rule, because it counts back from the latest
  snapshot, not from today
  ([forget](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/060_forget.rst?plain=1#L191-L195)).
- On an archive class it passes `--repack-cacheable-only`, so prune never reads
  an archived pack
  ([prune](research/0002-glacier-restic/README.md#restics-cold-storage-support)).
  It still deletes the packs an interrupted backup left behind, however young
  they are (same source); [ADR 0002](adr/0002-restic-engine.md) accepts the
  early deletion charge for them in Deep Archive.

## Sleep, wake and quit

**While data moves,** Svalbard asks macOS not to idle-sleep, with
[`idleSystemSleepDisabled`](https://developer.apple.com/documentation/foundation/processinfo/activityoptions/idlesystemsleepdisabled).
That flag covers idle sleep only; closing the lid still sleeps (unverified).
While an archive restore only waits, the Mac may sleep.

**On wake,** a running restic is left alone. After a long sleep it refreshes its
own lock if the lock still exists, and otherwise stops
([lock.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock.go#L187-L268)). If it exits, the
operation's next run starts. Whether an SMB or S3 connection survives sleep is
unverified, and the design does not depend on it.

**On quit, restart or crash,** the operation's file remains and the next launch
starts the next run. An interrupted backup uploads unfinished data again: after
a stopped first backup of one 1 GiB file, restic added the whole file again
([interruption](research/0001-backup-engine-evaluation/README.md#cancellation-and-interruption)).
Closing the windows does not touch a backup. When the app quits fully, it stops
a running restic first
([crash, quit and cancel](research/0005-background-execution/README.md#crash-quit-and-cancel)).
[ADR 0005](adr/0005-launch-agent.md) says what quits it.

## Listing snapshots

Browsing runs `restic snapshots --json`, then `restic ls --json` for one folder
at a time. These are not operations: they only read, nothing needs to finish
them later, and the user waits for them. They pass
[`--no-lock`](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/global/global.go#L99),
so they write nothing to the repository (seen with restic 0.20.0 on a
throwaway repository; unverified as a guarantee) and can run beside an
operation on it. Leaving the
folder cancels its listing. The repository ID is not checked first yet.

## Restoring files

A restore is an operation, so it survives quit and crash. The backup set's
backups wait until it ends, unless it is an [archive restore](#shape). It holds the snapshot, the folder in it, the
selected items and the target.

- **The target is a new folder** that Svalbard makes inside the one the user
  chose, named after the plan and the snapshot's time. It never restores over
  existing files, and refuses a place inside a repository on this Mac.
- **The command** is `restic restore <snapshot>:<folder> --verify`, with one
  `--include` for each item. An include is a
  [pattern](https://pkg.go.dev/path/filepath#Match), so special characters in
  names are escaped.
- **`--verify` is always passed,** so restic reads every restored file again
  and compares it with the snapshot
  ([restorer.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/restorer/restorer.go#L645-L692)).
- **Exit 0 is not enough.** An include that matches nothing also exits 0
  (seen with restic 0.20.0 on a throwaway repository; unverified as a guarantee), so
  Svalbard checks that each selected item is in the target.
- **A next run** restores into the same folder. If that folder is gone, the
  operation fails at once instead of making it again. Svalbard first makes
  the restored folders writable: after an error restic still gives them their
  saved permissions, and could not add a file that a read-only one lacks (seen
  with restic 0.20.0; unverified as a guarantee).
- **Too many items** for one command line are refused before anything is made;
  the user restores the folder that holds them instead.
- **File names,** like every argument and environment value, reach restic with
  their bytes unchanged. Foundation's `Process` decomposes accented letters in
  both, and restic compares bytes, so it would not find the files (seen on macOS 27.3; unverified as a
  guarantee).

## Restoring from Glacier

A restore from Flexible Retrieval or Deep Archive first asks S3 to bring the
packs back, which takes up to 12 hours from Deep Archive at the Standard tier
and 48 at Bulk ([storage
classes](research/0002-glacier-restic/README.md#what-each-storage-class-needs)).
[ADR 0002](adr/0002-restic-engine.md) allows Deep Archive destinations, and
restoring from them is built. Checked so far against a stand-in for S3 on the
same Mac, not yet by a restore from S3 with the app. A
restore from Deep Archive is tested again before Svalbard bundles a newer
restic, because the feature it needs is Alpha.

**Before it starts,** the user sees the size, the longest wait, the estimated
retrieval and download cost, and chooses the tier. Nothing is requested before
they accept. The size comes from the same restore with `--dry-run --no-lock`,
which reads no backed up data (seen with restic 0.20.0; unverified as a
guarantee). The estimate, in US dollars before tax, uses a price table built
into Svalbard, whose source and date
[`RetrievalPrices.swift`](../Sources/Svalbard/RetrievalPrices.swift) names. It
assumes full packs of 16 MiB and leaves out AWS's free monthly download, and is
an estimate because restic retrieves whole packs, which also hold other files. A
region without prices gets no estimate.

**The command** is an ordinary `restic restore` with the Alpha flag
`RESTIC_FEATURES=s3-restore` and these options
([s3-restore](research/0002-glacier-restic/README.md#restics-cold-storage-support)):

| Option | Value | Why |
| --- | --- | --- |
| `s3.enable-restore` | `true` | off by default |
| `s3.restore-tier` | `Standard` or `Bulk` | the user's choice |
| `s3.restore-days` | `7` | restic's default; leaves time for a slow download and reruns |
| `s3.restore-timeout` | `24h` Standard, `72h` Bulk | restic's default of 24h is shorter than a Bulk retrieval |

It runs without `--json`, with which restic leaves out that it waits
([cmd_restore.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/cmd/restic/cmd_restore.go#L188-L193)).
Its text has progress only with `RESTIC_PROGRESS_FPS`
([terminal.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/ui/progress/terminal.go#L13-L29)).

**The target** is a new, empty folder, which Svalbard asks the user not to edit
until the restore is done, because a later run overwrites changed files
([restore](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/050_restore.rst?plain=1#L126-L132)).

**Waiting.** restic checks each pack once a minute, and ends if a check fails
about ten times in a row
([s3.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L567-L610)). So a long network outage ends
the run but not the retrieval, which carries on inside S3. restic's source notes
that its timers pause during standby
([lock.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock.go#L197-L199)), so the timeout counts
roughly the hours awake. Svalbard keeps its own deadline by the clock: the
tier's longest wait plus 24 hours, from when restic first said that it waits for
packs, or until then from its first start. The first run to end in a failure after it
stops the operation and asks the user. A deadline never stops a run, so packs
that became ready while the Mac slept, and slow downloads, are still finished.

**Resuming** runs the same restore again, with the snapshot and tier the user
accepted:

- packs still being retrieved are not requested twice, and packs already back
  are read at once
  ([s3.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L481-L546));
- a copy that expires within `restore-days` is requested again to extend it,
  which costs a request per pack but no new wait (same source);
- files already restored are verified and only mismatching parts are fetched
  ([restore](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/050_restore.rst?plain=1#L126-L132)).

In #8 a one-file restore finished after 7 runs and 8.4 hours, with matching
checksums (seen in #8). Reruns follow the retry delays above and then every
hour. A run that restic could not even start, such as when the Keychain is
locked, has requested nothing; before the first start such runs get the ordinary
retries. #8's script retried without a delay and used up its last 34 attempts in 12
seconds once its login had expired (seen in #8).

**Refused credentials** are retried too, since a corrected key in Settings
finishes the restore, and shown at once with what to check. restic reported a
refused key only as "Access Denied" (seen with restic 0.20.0 against the
stand-in; unverified for S3), so Svalbard cannot tell an expired key from one
that lacks a permission, and names both.

**Cancelling** stops restic, not the retrievals already requested, which are
still billed. Svalbard says so.

**Progress.** restic prints only how many packs it waits for
([s3-restore](research/0002-glacier-restic/README.md#restics-cold-storage-support)).
Restores shows that count, the start time and the latest expected end, until the
restored percentage first grows.
Between runs it shows the same times and how many packs were not ready at the
last wait, not how many still are:
[restic does not say when they are ready](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/restorer/filerestorer.go#L209-L215).
Polling S3 for each pack would need an S3 client of our own.

## Credentials

**S3 uses one long-lived IAM access key,** kept in the Keychain, where
[Settings already stores it](../README.md). restic reads credentials from its
environment once, at start
([credentials](research/0002-glacier-restic/README.md#restics-cold-storage-support)).
Temporary ones do not fit a long wait:

- **Temporary credentials** from a role assumed through single sign-on last at
  most an hour
  ([IAM](research/0002-glacier-restic/README.md#what-each-storage-class-needs)),
  and runs failed when they ran out (seen in #8).
- **The sign-on itself** expired during a Bulk wait, and needs a person to
  renew it (seen in #8).
- **A role that restic assumes itself** is renewed by restic, but only while the
  credentials it started with stay valid
  ([credentials](research/0002-glacier-restic/README.md#restics-cold-storage-support)). Started from a
  sign-on it expires too; started from a permanent key it adds a role to set up
  and removes no secret.

A key that does not expire is the simpler choice for unattended work, and its
risk is limited by what it may do: create and list one bucket, and get, put,
delete and restore objects in it. Apart from creating the bucket, which
restic's `init` does when it is missing
([s3.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L210-L237))
and which needs `s3:CreateBucket` on that one bucket
([actions](https://docs.aws.amazon.com/service-authorization/latest/reference/list_amazons3.html)),
these are the permissions the #8 experiment's role has
([script](research/0002-glacier-restic/scripts/glacier.sh)). A new bucket
keeps AWS's defaults: no public access
([Block Public Access](https://docs.aws.amazon.com/AmazonS3/latest/userguide/access-control-block-public-access.html)),
ACLs disabled
([Object Ownership](https://docs.aws.amazon.com/AmazonS3/latest/userguide/about-object-ownership.html))
and SSE-S3 encryption
([default encryption](https://docs.aws.amazon.com/AmazonS3/latest/userguide/default-encryption-faq.html)).
Svalbard sets no versioning, lifecycle rule or Object Lock. Delete is needed
even without pruning, because restic removes its own locks
([lock_file.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock_file.go#L233-L242)). The user creates the key; Svalbard never asks for
administrator credentials.

**The encryption password** is its own Keychain item, shared by all
repositories, as [ADR 0003](adr/0003-backup-sets.md) decides. Without it every
backup is unreadable, so Svalbard makes the user save a copy elsewhere before
the first repository is created.

**Reaching restic.** Svalbard reads both secrets from the Keychain when a run
starts and passes them in the environment of that process alone:
`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `RESTIC_PASSWORD`. Their bytes
arrive [unchanged](#restoring-files), so a password with accented letters also
opens the repository outside Svalbard. They never appear in arguments, the operation's file or the log. Besides them the
environment holds only the repository's location, the feature flag and progress
rate an [archive restore](#restoring-from-glacier) needs, `HOME`, for restic's
[cache](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/cache/dir.go#L16-L25),
and a fixed `PATH`, for the `ssh` that SFTP needs
([sftp.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/sftp/sftp.go#L66)),
so a stray `AWS_PROFILE` or `RESTIC_*` of the user's cannot change a run.
SFTP keys held only in an SSH agent that `ssh` finds through `SSH_AUTH_SOCK` do
not work, because it is not passed (unverified).

Considered instead:

- `--password-command` needs a helper that can read the Keychain item;
- a password file puts the secret on disk;
- neither covers the S3 key, which would still need the environment or a
  credentials file.

Whether another process of the same user can read that environment on macOS is
unverified.

If the Keychain refuses an item, the run does not start and the user is told.
Ad-hoc signed builds may prompt again after each build (unverified); unattended
runs need a stable signing identity
([signing](research/0005-background-execution/README.md#signing)).

## Locks

restic locks the repository while it works. A run that is killed, or whose
credentials expire (seen in #8), leaves its lock behind. Backups still work
beside a leftover ordinary lock, but check and prune need the repository to
themselves and fail with exit 11
([lock_file.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock_file.go#L155-L208)).
Taking a lock never considers whether the old one is stale; only `restic
unlock` does, which explains why check failed after a kill in the [engine
evaluation](research/0001-backup-engine-evaluation/README.md#repository-locking-and-concurrent-access).

On exit 11 Svalbard lists the locks and reads their times, with
`restic list locks` and `restic cat lock --no-lock`:

- **Every lock is over 30 minutes old:** it runs `restic unlock`, logs it, and
  starts the operation's next run.
- **Any lock is younger:** it leaves them alone, and the normal retries try
  again. If the lock is still being renewed after the last retry, Svalbard says
  which computer holds it.

A running restic renews its lock every 5 minutes
([lock.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock.go#L34)),
so a lock over 30 minutes old belongs to a run that is dead or asleep. If it
wakes, it notices that its lock is gone and stops
([lock_file.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock_file.go#L324-L362)).

`restic unlock` would also remove a younger lock when its process is not found
on a computer with this host name. Svalbard waits instead, for two reasons:
another Mac can have the same name, and restic looks for the process by sending
it SIGHUP, which can end an unrelated program that now has that process ID
([lock_file.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock_file.go#L249-L278),
[lock_file_unix.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock_file_unix.go#L32-L49)).
The cost is that after a crash a check or prune, or a backup behind a crashed
check or prune, waits until the first retry after those 30 minutes.

**Svalbard never runs `unlock --remove-all`,** which also removes live locks
([lock.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock.go#L293-L303)). A lock file that is corrupt
makes restic exit 1 and suggest that command
([lock.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/lock.go#L90-L92)). Svalbard then names the file
and asks the user to delete it by hand once nothing else uses the repository.

## Vanished mounts

When a volume vanishes during a backup, restic can go on writing into the
folder it was mounted on, and exit 0
([NAS run](research/0007-nas-lifecycle/README.md#nas-run)). Over SFTP a
dropped connection fails the backup with exit 1 (same run), and S3 has no
mount. What protects a mounted destination depends on who owns its mount
point.

### External disks

Built, in `Volumes`. **The guard is macOS's own mount point.** macOS mounts a
disk directly in `/Volumes`, which belongs to root, and removes the mount point
when the disk goes. restic then cannot make the folder again, and fails with
exit 1. Seen with restic 0.20.0 on macOS 27.3, when disk images were forcibly
disconnected during a backup (APFS unmounted, APFS ejected, ExFAT ejected; one
run each): nothing was written to the startup disk. It is unverified as a
guarantee, and for a disk whose cable is pulled.

So Svalbard accepts a folder on the startup disk, or on a local volume mounted
directly in `/Volumes`, and refuses every other volume. It checks when a
destination gets its place and before it creates a repository.

Before each run Svalbard looks in the list of mounted volumes for the disk that
the repository's path names. A leftover folder or a share with that name does
not count. When the disk is missing, restic does not start: the run failed, is
retried, and the user is told which disk to connect. A run that failed is
checked again afterwards, so it says the same when the disk went during it. The
[checks around a backup](#a-backup-run) still decide whether a backup succeeded,
and catch another disk with the same name. A disk that macOS mounts under
another name, because its own was taken (unverified), counts as not connected.

### Network shares

Not built; Svalbard refuses them
([#53](https://github.com/frippz/Svalbard/issues/53)).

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
| After | the same device and repository ID as before, and the snapshot is listed | anything the first two missed |

Before mounting, Svalbard also checks that the folder is empty and still
read-only. If it is not, it stops and shows what it found; it deletes nothing.

Shares that Finder mounts get their mount points from macOS (unverified);
whether those are safe when the share vanishes needs a test
([#57](https://github.com/frippz/Svalbard/issues/57)).

## Open questions

- **[#27](https://github.com/frippz/Svalbard/issues/27):** how to estimate the
  monthly S3 cost that a budget limits.
- **Removal when the destination is full:** removal runs only after a complete
  backup, so a destination too full for a backup to finish never gets space
  freed. This needs its own ticket before removal is built.
- **A real network drop:** only forced unmounts were tested. A hung SMB share
  may stall restic instead of failing it.
