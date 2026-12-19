# APFS snapshots and consistent backups

## Question

How can Svalbard back up files that change during the backup consistently,
and are APFS snapshots feasible and necessary for the first version? Ticket:
[#4](https://github.com/frippz/Svalbard/issues/4).

In short: the first version does not need them. Files that change during a
backup can be saved in a broken state, and restic does not say so, but
creating a snapshot of our own needs root and an entitlement that Apple must
grant. On a disk image the user owns, mounting and deleting one needs neither;
on the startup volume, deleting one probably does.

## Sources

- `fs_snapshot_create(2)`, `clonefile(2)`, `mount_apfs(8)`, `tmutil(8)`,
  `diskutil(8)` and `asr(8)`: the manual pages of macOS 27.3 (26C62).
- Apple: [About Time Machine local snapshots](https://support.apple.com/en-us/102154)
  (6 July 2026),
  [macOS 27.3 release notes](https://developer.apple.com/documentation/macos-release-notes/macos-27_3-release-notes),
  [Updates to Full Disk Access in macOS](https://developer.apple.com/news/?id=p6zjojqw)
  (2 October 2026) and the
  [security content of macOS 10.15.5](https://support.apple.com/en-us/HT211170).
- [CVE-2020-9771](https://theevilbit.github.io/posts/cve_2020_9771/): its
  finder's account of mounting Time Machine snapshots without root.
- SQLite: [How to corrupt a database](https://www.sqlite.org/howtocorrupt.html#_backup_or_restore_while_a_transaction_is_active)
  and [write-ahead logging](https://www.sqlite.org/wal.html).
- restic [v0.20.0](https://github.com/restic/restic/tree/9c88ff768f10c192dc6a87619a65a16374080e33),
  and a [restic forum thread](https://forum.restic.net/t/utilizing-macos-local-apfs-snapshots-for-restic-backups/4232)
  on Time Machine snapshots.
- Arq: [permission requirements](https://www.arqbackup.com/documentation/arq7/English.lproj/permissionRequirements.html).

Apple's developer forum could not be read, because it refuses automated
readers. Claims known only from search results that quote it are marked
**Unverified**.

## Assumptions

- The engine is restic 0.20.0, as [ADR 0002](../../adr/0002-restic-engine.md)
  proposes.
- Svalbard runs as the user, without root.
- The developer has no paid Apple Developer membership yet.

## Method

From the repository root, download the pinned engines, then run the
experiment:

```sh
docs/research/0001-backup-engine-evaluation/scripts/fetch-engines.sh
docs/research/0004-apfs-snapshots/scripts/run-experiment.py
```

[`run-experiment.py`](scripts/run-experiment.py) writes, erases and deletes
only on disk images it creates in a temporary directory and removes on exit,
without root. Outside them it opens macOS's privacy database, without reading
it, to learn whether it has Full Disk Access, and runs one short `launchd` job
that does the same and mounts a snapshot. It has two parts, which can be run
alone by name:

- **`snapshots`** tries to create a snapshot with the system calls, through
  [`snap.c`](scripts/snap.c), then lists, mounts, reads and deletes one that
  `asr` made. It also covers a killed reader, an image detached and attached
  again, and HFS+ and ExFAT volumes.
- **`copies`** runs [`writer.py`](scripts/writer.py), which keeps writing to a
  60 MB SQLite database in WAL mode and to two files that are always written
  in the same order. Each method copies the directory 12 times, and every copy
  is checked: SQLite's integrity check, account balances that must add up to
  0, all transactions committed before the copy began, and the order of the
  two files.

The images get their snapshot from `asr`, Apple's volume replication tool,
which can leave one on the volume it copies to. It erases that volume, so it is
a test aid, not a backup method.

`tmutil localsnapshot` was not run. It snapshots every volume in the Time
Machine backup (`tmutil(8)`), so it would have touched the startup volume,
which the ticket forbids. `tmutil deletelocalsnapshots` was not run either,
because it deletes Time Machine's own snapshots.

Run on 2026-12-19 on an Apple silicon Mac with macOS 27.3 (26C62), restic
0.20.0 and Python 3.12.13 with SQLite 3.50.4. The process running the script
had Full Disk Access. Each part takes one to two minutes.

## Results

### What each step needs

| Step | Method | Needs | Result here |
| --- | --- | --- | --- |
| Create | `fs_snapshot_create` | root and an entitlement | `EPERM` as the user. **Verified** |
| Create | the same, ad-hoc signed with the entitlement | Apple's grant | killed at launch. **Verified** |
| Create | `tmutil localsnapshot` | Time Machine includes the volume | not run. **Documented** |
| List | `fs_snapshot_list`, `diskutil apfs listSnapshots` | nothing, though the manual says root and an entitlement | works. **Verified** |
| Mount | `fs_snapshot_mount` | root and an entitlement | `EPERM`. **Verified** |
| Mount | `mount_apfs -s` | nothing on a disk image; Full Disk Access on the startup volume | works on the image, read-only. **Verified** |
| Delete | `fs_snapshot_delete` | root and an entitlement | `EPERM`. **Verified** |
| Delete | `diskutil apfs deleteSnapshot` | owning the disk | works on the image. **Verified** |
| Delete | `tmutil deletelocalsnapshots` | a Time Machine snapshot | not run. **Documented** |

- **The entitlement** is `com.apple.developer.vfs.snapshot`. The manual page
  says all the snapshot calls need superuser privileges and an additional
  entitlement, without naming it. **Documented**. Apple is said to grant it on
  request, to backup applications only. **Unverified**.
- **Root is what calls for a privileged helper.** With the entitlement alone
  the call still needs superuser privileges. **Documented**.
- **Mounting worked without Full Disk Access** on the disk image, from a
  `launchd` job that did not have it. **Verified**. On the startup volume it
  has needed that access since Apple fixed CVE-2020-9771
  ([account](https://theevilbit.github.io/posts/cve_2020_9771/)).
  **Documented**, not tested here. Deleting a snapshot of the startup volume
  needs ownership of that disk (`diskutil(8)`), which a user does not have.
  **Unverified**.

### Cleanup and crashes

- A mounted snapshot cannot be deleted: `diskutil` fails with "busy
  (mounted)". **Verified**.
- Nothing cleaned up when the process reading a snapshot was killed: the mount
  and the snapshot stayed. **Verified**.
- The snapshot was still there after the image was detached and attached again,
  and could then be deleted. **Verified**. A forced detach was refused while the
  snapshot was mounted. **Verified**.
- The snapshot was marked purgeable, so macOS may remove it when space runs
  low. **Verified** that it is marked; the effect is **Unverified**.
- So an app that makes snapshots must give them a name it recognises, and at
  launch unmount and delete its own. A snapshot that is left behind holds on to
  the space of files deleted since (`fs_snapshot_create(2)`). **Documented**.

### Several volumes

A snapshot covers one volume, the one whose root directory is given
(`fs_snapshot_create(2)`). **Documented**. Each volume therefore needs its own,
taken at a slightly different moment, and a volume mounted in a folder of
another is not in the other's snapshot. No call for several volumes at once is
in the manual pages. **Documented**; this experiment could not create snapshots
of two live volumes.

### Time Machine

- Time Machine takes a snapshot of the startup disk about every hour, keeps it
  for 24 hours, and deletes snapshots when space is needed
  ([Apple](https://support.apple.com/en-us/102154)). **Documented**.
- `tmutil localsnapshot` adds one to the same set, for all APFS volumes in the
  Time Machine backup; it takes no volume. **Documented**. Its manual entry
  does not ask for root, unlike others on the page. **Documented**.
- The experiment's disk image was excluded from Time Machine, so that command
  would not have covered it. **Verified** that it is excluded.
- Borrowing these snapshots works for others: a restic user reports
  `tmutil localsnapshot /`, then `mount_apfs -s`, with Full Disk Access
  ([thread](https://forum.restic.net/t/utilizing-macos-local-apfs-snapshots-for-restic-backups/4232)).
  **Documented**. The cost: Svalbard would depend on the user's Time Machine
  settings and snapshot volumes the plan does not cover. To clean up it would
  run `tmutil deletelocalsnapshots` with the date, which deletes the snapshots
  of that date on every mounted disk (`tmutil(8)`). **Documented**.

### Privacy access

A snapshot does not replace Full Disk Access, which a backup needs anyway:
without it macOS blocks folders such as Mail, Messages and Photos, as
[Arq explains](https://www.arqbackup.com/documentation/arq7/English.lproj/permissionRequirements.html)
to its users. **Documented**.

macOS 27.3 changed that permission. For a new approval, users can now limit an
app to chosen folders or have it ask every time, and Apple tells apps to handle
partial access. Backup apps can request an entitlement to keep the earlier
experience; its details are to come
([release notes](https://developer.apple.com/documentation/macos-release-notes/macos-27_3-release-notes)).
**Documented**.

### Consistency while files change

| Method | Broken copies of 12 | What was wrong |
| --- | --- | --- |
| Copy of the database file alone | 6 | committed transactions missing |
| Copy of all files, as fast as possible | 0 | |
| Copy of all files, the database read over a second | 12 | balances did not add up in 12, transactions missing in 1 |
| `clonefile` of each file | 9 | files out of order in 9, balances wrong in 1 |
| SQLite's backup API, database only | 0 | |
| `restic backup`, then restore | 12 | files out of order in 12, balances wrong in 1 |
| `asr`, which copies the whole volume at one moment | 0 of 1 | |

**Verified** for every row. The counts vary between runs, so they show what can
happen, not how often it will on a real Mac, where few files are written
without pause.

- **restic does not notice.** It exited 0 for all 12 broken backups.
  **Verified**. Before reading a file it checks only that it is still a regular
  file
  ([archiver.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/archiver/archiver.go#L557-L588)).
  **Documented**. In an earlier run some backups exited 3 instead
  (**Verified**), which means that some files could not be read
  ([exit codes](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/075_scripting.rst?plain=1#L148-L176)).
  **Documented**.
- **SQLite's integrity check does not notice either.** No broken copy failed
  it; only the balances showed the damage. **Verified**. SQLite warns that a
  backup made during a transaction may mix old and new content
  ([SQLite](https://www.sqlite.org/howtocorrupt.html#_backup_or_restore_while_a_transaction_is_active)).
  **Documented**.
- **The `-wal` file belongs to the database.** Without it, recent transactions
  are lost ([SQLite](https://www.sqlite.org/wal.html)). **Documented** and
  **Verified**. A plan that excludes `*-wal` files would do this.
- **A clone freezes one file, not a set.** Each clone is made at once, but the
  files of an app are cloned one after another. **Verified**. `clonefile(2)`
  also discourages cloning folders. **Documented**.
- **A snapshot is like a power cut.** It holds what was on the volume at one
  moment, which SQLite is built to recover from, and the replica had no faults.
  **Verified** once. An app that cannot survive a power cut is not helped.

### Volumes without snapshots

HFS+ and ExFAT volumes report support for neither snapshots nor clones, and
both calls fail with `ENOTSUP`. **Verified**. A backup of them can only read
the live files, so Svalbard needs that path whatever it does on APFS.

### restic and snapshots

- restic's own option, `--use-fs-snapshot`, exists only on Windows
  ([cmd_backup.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/cmd/restic/cmd_backup.go#L136-L138)).
  **Documented**.
- restic stores the path it reads, so the repository would hold the snapshot's
  mount point instead of the user's folder. **Verified**.
- With the snapshot mounted twice at one path, restic saw the file as
  unmodified but every folder as changed. **Verified**. The cause was not
  investigated.

## Limitations

- No snapshot was created on a live volume by this experiment's own call, so
  creating, and everything on the startup volume, rests on documentation.
- The root half of the requirement was not tested; nothing ran as root.
- No restart or power cut was simulated: the image was detached normally once
  its snapshot was unmounted.
- The writer never pauses, which is harsher than normal use.
- Only SQLite and a pair of files were tested. Photo libraries and other apps'
  formats were not.
- The whole-volume copy was checked once.

## Open questions

- Will Apple grant the snapshot entitlement to a free, personal backup app,
  and is it the same request as the new Full Disk Access entitlement?
- How often does a backup of the developer's real folders meet a file that
  changes while it is read?

## Implications

**Recommendation: the first version reads live files, without snapshots.**

- Snapshots cost a root helper, a paid membership for a signing identity that
  can carry the entitlement (**Unverified**), and an approval from Apple that
  may not come. The live path is needed anyway for volumes that are not APFS.
- The risk is limited to files written during the backup. A later backup reads
  them again, and older snapshots stay in the repository.
- The risk must not be silent, because restic's is. After a backup Svalbard
  can compare the files it saved with the disk, and report those modified
  after the run began as possibly inconsistent.
- Borrowing Time Machine's snapshots is not worth it for the first version: it
  ties Svalbard to the user's Time Machine settings, and takes and deletes
  snapshots on volumes the plan does not cover.

**What snapshot support would take later:**

1. A paid membership, and Apple's grant of the entitlement.
2. A small helper that runs as root and only creates, mounts and deletes
   snapshots with Svalbard's own name prefix.
3. Cleanup at launch of what a crash left behind.
4. One snapshot per volume, and live reading where snapshots are unsupported.
5. A way to keep the user's paths in the repository.

## Next steps

- A new issue: report files that changed during a backup, in the backup's
  result and in the log.
- A new issue: once there is a paid membership, ask Apple
  for the snapshot and Full Disk Access entitlements.
- An ADR that the first version reads live files, if a maintainer accepts the
  recommendation.
