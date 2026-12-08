# Backup engine evaluation: rustic, restic and kopia

## Question

Which established open-source backup engine should Svalbard drive: rustic,
restic or kopia? The [scope](../../scope.md#principles) requires an existing
engine, no vendor lock-in and recovery without Svalbard. The scope's
[open questions](../../scope.md#open-questions) name rustic as the lead
because of its hot/cold repository support; this document tests that as a
hypothesis. Ticket: [#1](https://github.com/frippz/Svalbard/issues/1).

## Sources

Pinned releases and the commits their tags point at:

- rustic [v0.12.0](https://github.com/rustic-rs/rustic/tree/c4ce22f5b22074fc5a30838580a846cfdbab0782)
  (`c4ce22f`), which depends on rustic_core 0.14.0
  ([`bf1de63`](https://github.com/rustic-rs/rustic_core/tree/bf1de630bd2e9b3bc82b0b481c12a009f9e07874)).
  Its user documentation lives in a separate repository, read at
  [`d9eb1d4`](https://github.com/rustic-rs/docs/tree/d9eb1d4c71f258f530c28effc5d3c09fae857fb1)
  (2026-11-17). That repository is not versioned with the releases, and in
  places it is stale: where it and the rustic_core source disagree, this
  document follows the source.
- restic [v0.20.0](https://github.com/restic/restic/tree/9c88ff768f10c192dc6a87619a65a16374080e33)
  (`9c88ff7`), with its documentation in `doc/`.
- kopia [v0.23.1](https://github.com/kopia/kopia/tree/72ec08fd8edb86c67ed27099bf1b955e1f308ffa)
  (`72ec08f`), with its documentation in `site/content/docs/`.
- The GitHub API on 2026-12-08, for release dates, stars, commits and
  contributors.

Individual files are linked where they are used below.

## Assumptions

- The developer's target is an Arq-like setup: a local or NAS repository
  plus S3 Glacier Deep Archive for a large photo library, with retention of
  24 hourly, 30 daily, 52 weekly and 60 monthly snapshots. Deep Archive
  has a 180-day minimum storage duration and an object must be restored
  before it can be read
  ([storage classes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/storage-class-intro.html#sc-compare),
  read 2026-12-08); a standard restore typically finishes within 12 hours,
  a bulk one within 48
  ([retrieval options](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html),
  read 2026-12-08).
  **Documented**.
- Svalbard drives the engine as a bundled command-line binary from Swift,
  not as a linked library. A library is a later option only for rustic
  (rustic_core).
- A local directory whose pack files are made unreadable is a fair stand-in
  for objects in Deep Archive that have not been restored. It shows which
  operations try to read cold data; it says nothing about S3 behaviour,
  cost or timing, which [#2](https://github.com/frippz/Svalbard/issues/2)
  and [#8](https://github.com/frippz/Svalbard/issues/8) cover.

## Method

Desk research of the sources above, then a local experiment with two
scripts, run from the repository root:

```sh
docs/research/0001-backup-engine-evaluation/scripts/fetch-engines.sh
docs/research/0001-backup-engine-evaluation/scripts/run-experiment.sh
```

[`fetch-engines.sh`](scripts/fetch-engines.sh) downloads the official
macOS arm64 release of each engine and refuses one whose SHA-256 differs
from the pinned value or from the project's own checksum file.
[`run-experiment.sh`](scripts/run-experiment.sh) creates a temporary
directory, points `HOME` and `TMPDIR` into it, clears the engine and cloud
variables it knows of, refuses to run when a system-wide rustic profile
exists, keeps kopia out of the macOS Keychain, generates a dataset and
runs each engine against its own repository there. It writes every step's
output, exit code (for an interrupted backup, the engine's; for a
concurrent run, the prune's or maintenance's when it failed, else the
backup's) and
duration to the gitignored `out/results/`, replaces paths, user and host
names in that output on any exit, and deletes the temporary directory. Nothing touches the network or an existing backup.

The dataset (about 23 MiB) holds 50 small text files, a 4 MiB file of
repeated text with a plaintext sentinel, 8 MiB of random data and an
identical copy, 2 MiB more random data, a nested file, an empty file, a
Unicode file name, a symlink and a file with one extended attribute. A
separate 1 GiB random file serves the interruption and concurrency steps.
Per engine the script runs: init; backup; change three files; incremental
backup; list snapshots; restore and verify; check with full data read;
forget all but the latest snapshot and prune; check, restore and verify
again; a search of the repository for the sentinel; a backup interrupted by
SIGINT, SIGTERM and SIGKILL in turn, each followed by a snapshot listing and
a check; a backup with a prune or maintenance started a second later; and a
dry run of the developer's retention policy. A fifth target runs rustic with
a hot and a cold repository, as described under
[Glacier compatibility](#glacier-compatibility).

Restore verification compares file contents and names (`diff -r` and a
SHA-256 manifest), the symlink target and the one extended attribute.
Modes, timestamps, flags, ACLs and other metadata are the fidelity spike's
job ([#3](https://github.com/frippz/Svalbard/issues/3)).

The cited run: 2026-12-08, about 19:22 to 19:23 UTC, scripts at `ef4b91d`, on an Apple
Silicon Mac with macOS 27.2.1, using rustic 0.12.0, restic 0.20.0 (go
1.27.4) and kopia 0.23.1.

## Results

**Verified** means the cited run showed it, **Documented** that a pinned
source says so, **Unverified** that it is believed without either.

### Summary

The marks are in the sections that follow.

| Criterion | rustic 0.12.0 | restic 0.20.0 | kopia 0.23.1 |
| --- | --- | --- | --- |
| Maturity | Young, 0.x, "moving fast" | Most mature, conservative | Mature, slower releases lately |
| Licence | Apache-2.0 or MIT | BSD-2-Clause | Apache-2.0 |
| macOS arm64 | Official binary, ad hoc signed | Official binary, ad hoc signed | Official binary, Developer ID signed |
| JSON output | backup, snapshots, forget, ls; not check, prune, restore | Nearly every command | Most commands |
| Format | restic format | restic format v1/v2, two implementations | Own format, one implementation |
| Recovery without Svalbard | rustic or restic | restic or rustic | kopia only |
| Dedup and incremental | Yes | Yes | Yes |
| Encryption | Yes, always | Yes, always | Yes, always |
| Compression by default | Yes | Yes | No |
| Exit code on SIGINT/SIGTERM | **0**, no snapshot | 130, no snapshot | **0**, "canceled" snapshot |
| Locking | Lock-free, two-phase prune | Locks; stale lock after kill | Maintenance owner, no snapshot lock |
| Integrity check | `check --read-data` | `check --read-data` | `snapshot verify`, `content verify` |
| Retention | Arq's policy expressible | Arq's policy expressible | Expressible, but default policy applies itself |
| Deep Archive | Hot/cold repositories, warm-up, minimum pack age | Data packs only, restore is Alpha, no minimum age | Not supported |
| Extended attributes | Restored | Restored | Not stored |
| Binary size | 21 MB | 37 MB | 48 MB |

Each row is detailed below.

### Maturity and maintenance activity

From the GitHub API on 2026-12-08:

| | rustic | restic | kopia |
| --- | --- | --- | --- |
| Repository created | 2022-03 | 2014-04 | 2015-12 |
| Stars | 3.5k | 37.8k | 15.1k |
| Latest release | v0.12.0, 2026-11-17 | v0.20.0, 2026-11-19 | v0.23.1, 2026-06-16 |
| Releases since 2025-12-08 | 7 | 3 | 2 |
| Commits on the default branch since 2026-06-08 | 32 (+60 in rustic_core) | 397 | 287 |
| Contributors | 66 (+41 in rustic_core) | 400 or more | 161 |

- rustic describes restic as "older and more mature" and itself as aiming
  for features and development speed
  ([README](https://github.com/rustic-rs/rustic/blob/c4ce22f5b22074fc5a30838580a846cfdbab0782/README.md#should-i-use-rustic-or-restic));
  its comparison calls its philosophy "moving fast, add new features early"
  ([comparison](https://github.com/rustic-rs/docs/blob/d9eb1d4c71f258f530c28effc5d3c09fae857fb1/src/comparison-restic.md)).
  Its FAQ says error handling "is not perfect yet"
  ([FAQ](https://github.com/rustic-rs/docs/blob/d9eb1d4c71f258f530c28effc5d3c09fae857fb1/src/FAQ.md#are-all-operations-lock-free)).
  0.12.0 changed prune defaults to prevent possible data loss with parallel
  runs, and fixed a case where rustic's chunker differed from restic's
  ([breaking changes](https://github.com/rustic-rs/docs/blob/d9eb1d4c71f258f530c28effc5d3c09fae857fb1/src/breaking_changes.md#0120)).
  **Documented**.
- restic is the reference implementation of the format both rustic and
  restic use. **Documented** (rustic README above).
- kopia's default branch is active, but there has been no release in the
  six months since v0.23.1. **Documented** (GitHub API).
- The experiment found two rustic defects that matter to an app driving it:
  a backup interrupted by SIGINT or SIGTERM exits 0, and a restore that
  cannot read a pack panics. See
  [Cancellation](#cancellation-and-interruption) and
  [Glacier compatibility](#glacier-compatibility). **Verified**.

### Licence and redistribution

- rustic: Apache-2.0 or MIT, at the user's choice
  ([README](https://github.com/rustic-rs/rustic/blob/c4ce22f5b22074fc5a30838580a846cfdbab0782/README.md#license)).
  Its `cargo deny` allow list admits only permissive licences plus MPL-2.0
  ([deny.toml](https://github.com/rustic-rs/rustic/blob/c4ce22f5b22074fc5a30838580a846cfdbab0782/deny.toml)).
  **Documented**.
- restic: BSD-2-Clause
  ([LICENSE](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/LICENSE)).
  **Documented**.
- kopia: Apache-2.0
  ([LICENSE](https://github.com/kopia/kopia/blob/72ec08fd8edb86c67ed27099bf1b955e1f308ffa/LICENSE)).
  **Documented**.
- All three permit bundling the binary in a free macOS app with their
  licence notice. Each binary also carries its dependencies' licences
  (see [Dependency footprint](#dependency-footprint-and-binary-size)), which must be shipped as notices too. Whether any
  transitive dependency needs more than a notice was not audited.
  **Unverified**.

### macOS and Apple Silicon support

- All three publish an official `darwin`/`macOS` arm64 binary; each ran
  every step of the experiment. **Verified**.
- The rustic and restic binaries are ad hoc, linker signed with no team
  identity; kopia's is signed with its vendor's Developer ID. Svalbard
  would re-sign a bundled binary with its own identity in any case.
  **Verified** (`codesign -dv`).
- All three link only system libraries and frameworks (libSystem,
  CoreFoundation, Security; rustic also Foundation, IOKit and libiconv).
  **Verified** (`otool -L`).

### CLI integration and machine-readable output

- restic documents a JSON format, exit codes and progress messages for
  scripting
  ([scripting](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/075_scripting.rst)),
  including distinct exit codes for "repository does not exist" (10),
  "failed to lock" (11) and "wrong password" (12). **Documented**; JSON from
  backup, restore, check, forget and snapshots, and exit codes 11 and 130,
  **Verified**.
- rustic offers `--json` on backup, snapshots, forget, ls, merge and
  repoinfo
  ([backup.rs](https://github.com/rustic-rs/rustic/blob/c4ce22f5b22074fc5a30838580a846cfdbab0782/src/commands/backup.rs#L103),
  and the other command files), but not on check, prune or restore, whose
  results appear only as log lines on stderr. **Documented**; JSON from
  backup, snapshots and forget, and the missing flag on check, prune and
  restore, **Verified**. It writes a
  progress stream with `--json-progress`. **Documented** (`--help` of the
  pinned binary).
- kopia offers `--json` on snapshot create and list and on policy show,
  among others. `content verify` reports its counters as a log line on
  stderr. **Verified**.
- Passwords reach all three without a command-line argument: through an
  environment variable, a password file or a password command (rustic,
  restic). kopia on macOS stores the repository password in the login
  Keychain by default
  ([password_darwin.go](https://github.com/kopia/kopia/blob/72ec08fd8edb86c67ed27099bf1b955e1f308ffa/cli/password_darwin.go#L8)),
  which raised a Keychain prompt in an early run until the script passed
  `--no-use-keychain --no-persist-credentials`. **Verified**.
- rustic reads configuration profiles from `~/Library/Application
  Support/rustic`, `/etc/rustic` and the working directory
  ([config.rs](https://github.com/rustic-rs/rustic/blob/c4ce22f5b22074fc5a30838580a846cfdbab0782/src/config.rs#L316-L367)),
  so Svalbard must keep a user's own profile from changing what it runs.
  **Documented**; the search list **Verified** in the log.

### Repository format stability and versioning

- restic's repository format has versions 1 and 2; restic refuses a version
  it does not understand
  ([design](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/design.rst?plain=1#L75-L79)).
  The format is documented in full in that design document. **Documented**.
- rustic reads and writes the same format and is meant to be
  interchangeable with restic on one repository
  ([README](https://github.com/rustic-rs/rustic/blob/c4ce22f5b22074fc5a30838580a846cfdbab0782/README.md#should-i-use-rustic-or-restic)).
  restic checked a rustic repository with a full data read without errors.
  **Verified**.
- kopia promises that each version reads snapshots of the current and at
  least one previous minor version; older ones only "likely"
  ([compatibility](https://github.com/kopia/kopia/blob/72ec08fd8edb86c67ed27099bf1b955e1f308ffa/site/content/docs/Advanced/Compatibility/_index.md?plain=1#L13-L25)).
  For a 60-month retention, that promise is short. **Documented**.

### Disaster recovery without Svalbard

- A rustic repository is restorable with either rustic or restic, two
  independent implementations in different languages. restic listed,
  checked and restored the cold part of a rustic hot/cold repository, and
  the restore matched the source. **Verified**.
- A kopia repository needs kopia; no other implementation is known.
  **Unverified**.
- All three are single binaries that run without configuration given a
  repository location and password. **Verified**.

### Incremental backup and deduplication

- All three stored the 8 MiB duplicate once: about 23.4 MiB of source
  became 10.0 MiB (rustic, restic) or 15.2 MiB (kopia, uncompressed) of
  repository. **Verified**.
- The incremental backup after changing three files read only the changed
  and new files and added about 4 MiB (rustic: 1 new, 1 changed, 57
  unmodified; restic: 1 new, 1 changed, 56 unmodified; the two count
  differently). **Verified**.
- rustic and restic use content-defined chunking with the same parameters,
  since rustic writes the same format
  ([rustic README](https://github.com/rustic-rs/rustic/blob/c4ce22f5b22074fc5a30838580a846cfdbab0782/README.md#about),
  [design](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/design.rst)),
  so either can deduplicate against the other's data. **Documented**.

### Encryption and compression

- restic encrypts with AES-256 in counter mode and authenticates with
  Poly1305-AES; keys derive from the password with scrypt
  ([design](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/design.rst?plain=1#L312)).
  rustic uses the same format. kopia uses envelope encryption with
  AES-256-GCM or ChaCha20-Poly1305 and scrypt
  ([encryption](https://github.com/kopia/kopia/blob/72ec08fd8edb86c67ed27099bf1b955e1f308ffa/site/content/docs/Advanced/Encryption/_index.md)).
  **Documented**. No engine left the plaintext sentinel in any repository
  file. **Verified**.
- restic compresses with zstd at level `auto` by default in format
  version 2
  ([tuning](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/047_tuning_parameters.rst?plain=1#L58-L62)).
  **Documented**. rustic and restic both compressed: the 4 MiB of repeated
  text left their repositories about 5 MiB smaller than kopia's. kopia's global policy has no compressor (`"compressorName":
  "none"`) until one is set. **Verified**.

### Cancellation and interruption

A backup of the 1 GiB file was signalled one second after it started:

| Signal | rustic | restic | kopia |
| --- | --- | --- | --- |
| SIGINT | exit **0**, no snapshot | exit 130, no snapshot | exit **0**, snapshot marked `"incomplete": "canceled"` |
| SIGTERM | exit **0**, no snapshot | exit 130, no snapshot | exit **0**, same |
| SIGKILL | exit 137, no snapshot | exit 137, no snapshot, **stale lock left** | exit 137, no new snapshot |

- rustic and kopia report a cancelled backup as success. kopia lists the
  partial snapshot only with `snapshot list --incomplete`. Svalbard cannot
  trust their exit codes and must confirm a backup from the snapshot list.
  **Verified**.
- After each interruption, rustic's check exited 0 but warned about pack
  files not in the index (8, 15 and 23 after the three signals; the count depends on timing); a later
  prune marks them for deletion. **Verified**.
- restic's check after SIGINT and SIGTERM found no errors and suggested a
  prune for the orphaned data. **Verified**.
- kopia's content verify found no errors after any of the three. **Verified**.
- No engine resumed the interrupted upload: the next backup added the whole
  1 GiB again. **Verified**.

### Repository locking and concurrent access

- restic takes a lock file in the repository: non-exclusive for backup,
  exclusive for prune
  ([design](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/design.rst?plain=1#L597-L640)).
  A prune started during a backup failed at once with exit 11. **Verified**.
- After SIGKILL, restic's lock stayed and made the next check, which
  needs a lock that excludes it, fail with exit 11 until `restic unlock` removed it. The design document says a lock
  whose process is gone on the same host counts as stale; in this run it
  did not. **Verified**; why, **Unverified**.
- rustic takes no locks. Prune marks unused packs and deletes them in a
  later run, after `--keep-marked` (23 hours by default), so a parallel
  backup can still reference them
  ([prune.rs](https://github.com/rustic-rs/rustic_core/blob/bf1de630bd2e9b3bc82b0b481c12a009f9e07874/crates/core/src/commands/prune.rs#L72-L94)).
  A prune during a backup succeeded, and a full check afterwards was clean.
  **Verified**.
- rustic ignores restic's locks: a `restic prune` while rustic writes can
  delete packs rustic just wrote
  ([FAQ](https://github.com/rustic-rs/docs/blob/d9eb1d4c71f258f530c28effc5d3c09fae857fb1/src/FAQ.md#can-i-use-rustic-with-my-existing-restic-repositories)).
  So restic may only read a repository that rustic writes. **Documented**.
- kopia runs maintenance only as a designated owner holding an exclusive
  lock, and snapshots need no lock
  ([maintenance](https://github.com/kopia/kopia/blob/72ec08fd8edb86c67ed27099bf1b955e1f308ffa/site/content/docs/Advanced/Maintenance/_index.md?plain=1#L27-L36)).
  Full maintenance during a snapshot succeeded, and a full content verify
  afterwards was clean. **Verified**.

### Integrity verification

- rustic and restic `check --read-data` read and verify every pack; both
  passed after every lifecycle step, apart from the restic check blocked by
  the stale lock. **Verified**. Both also check a subset with
  `--read-data-subset`. **Documented**
  ([comparison](https://github.com/rustic-rs/docs/blob/d9eb1d4c71f258f530c28effc5d3c09fae857fb1/src/comparison-restic.md)).
- kopia `snapshot verify --verify-files-percent=100` and `content verify
  --download-percent=100` passed. **Verified**.
- Every restore matched the source in contents, names and symlink target.
  **Verified**.

### Retention and pruning

- The developer's policy maps directly onto `forget --keep-hourly 24
  --keep-daily 30 --keep-weekly 52 --keep-monthly 60` in rustic and restic,
  and onto kopia's `policy set --keep-hourly 24 --keep-daily 30
  --keep-weekly 52 --keep-monthly 60`. All three accepted it. **Verified**.
- kopia applies the retention policy by itself after each snapshot
  ([command_snapshot_create.go](https://github.com/kopia/kopia/blob/72ec08fd8edb86c67ed27099bf1b955e1f308ffa/cli/command_snapshot_create.go#L371)).
  **Documented**. Its global defaults keep 10 latest, 48 hourly, 7 daily, 4 weekly, 24 monthly
  and 3 annual snapshots. Svalbard would have to set every field
  explicitly, or snapshots would expire by a policy the user never chose.
  **Verified** (`policy show --global`).
- rustic's first prune only marked packs; the second, with `--keep-marked
  0s`, deleted them. It left 2.0 MiB (14%) of unused data, above its 5%
  target, unrepacked; the reason is likely its 10% `max-repack` limit.
  **Verified**; the reason **Unverified**.
- restic's `forget --prune` deleted immediately, under its exclusive lock.
  **Verified**.
- kopia's full maintenance found 2.1 MB of expired data "too recent to
  delete"; run again with `--safety=none` it counted that data as unused,
  yet the repository shrank by only 8 KiB; kopia says reclaiming space takes several cycles over
  hours ([maintenance](https://github.com/kopia/kopia/blob/72ec08fd8edb86c67ed27099bf1b955e1f308ffa/site/content/docs/Advanced/Maintenance/_index.md?plain=1#L82-L95)).
  **Verified**; the cycles **Documented**.

### Glacier compatibility

- **rustic** splits a repository in two: a cold repository holding
  everything, and a hot repository holding only metadata (config, keys,
  snapshots, index and tree packs). Every command except restore reads from
  hot; restore runs a user-supplied warm-up command for the packs it needs
  ([cold storage](https://github.com/rustic-rs/docs/blob/d9eb1d4c71f258f530c28effc5d3c09fae857fb1/src/commands/init/cold_storage.md)).
  **Documented**. In the experiment, the two cold data files written by the
  first backup were made unreadable; packs written afterwards stayed
  readable. With those unreadable:
  - an incremental backup, snapshots, check, forget and prune all
    succeeded, so none needed a cold pack. **Verified** (locally).
  - prune repacks only hot-cacheable packs by default in a hot/cold
    repository
    ([prune.rs](https://github.com/rustic-rs/rustic_core/blob/bf1de630bd2e9b3bc82b0b481c12a009f9e07874/crates/core/src/commands/prune.rs#L117-L119),
    [default](https://github.com/rustic-rs/rustic_core/blob/bf1de630bd2e9b3bc82b0b481c12a009f9e07874/crates/core/src/commands/prune.rs#L683-L686)),
    and `--keep-pack 180d` keeps every pack younger than 180 days from being
    repacked or deleted, which matches Deep Archive's minimum duration.
    **Documented**; prune with both options succeeding while cold data was
    unreadable **Verified** (locally).
  - restore without a warm-up command crashed with a panic (exit 134)
    instead of reporting the unreadable pack; both crash reports it wrote
    give the cause as an `unwrap()` on the "Failed to open the file" error.
    **Verified**.
  - restore with a warm-up command that made only the requested packs
    readable warmed exactly the two data packs and matched the source.
    **Verified** (locally).
  - the hot repository alone is not a valid repository; rustic refused it.
    **Verified**.
  - the cold repository is a complete restic-format repository. With the
    rustic docs' [S3 example](https://github.com/rustic-rs/docs/blob/d9eb1d4c71f258f530c28effc5d3c09fae857fb1/src/commands/init/cold_storage.md?plain=1#L176-L196), where the cold bucket's default storage class
    is `DEEP_ARCHIVE`, its metadata is archived too, so recovering with
    restic alone means restoring the whole cold bucket from Deep Archive
    first. **Documented**; restic's restore from a readable cold part
    **Verified** (locally).
- **restic** stores data packs in an archive storage class and keeps
  metadata and tree packs in STANDARD within the same bucket
  ([s3.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L281-L289)).
  Restoring from GLACIER or DEEP_ARCHIVE needs the `s3-restore` feature flag,
  which is Alpha
  ([registry.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/feature/registry.go#L25));
  the FAQ calls cold storage support "early alpha" and lists backup, check,
  copy, prune and restore as the commands known to work
  ([FAQ](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/faq.rst?plain=1#L292-L322)).
  `prune --repack-cacheable-only` avoids reading data packs
  ([cmd_prune.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/cmd/restic/cmd_prune.go#L83)),
  but restic has no minimum pack age, so a prune deletes unused packs
  younger than 180 days and incurs Deep Archive's early-deletion charge.
  **Documented**.
- **kopia** works only with storage classes that allow instant access and
  says it will "not work" with Glacier Deep Archive
  ([storage tiers](https://github.com/kopia/kopia/blob/72ec08fd8edb86c67ed27099bf1b955e1f308ffa/site/content/docs/Advanced/Storage%20Tiers/_index.md?plain=1#L21)).
  A `.storageconfig` file can still give each blob prefix its own storage
  class. **Documented**.

### macOS filesystem fidelity

A summary only; the [fidelity spike](https://github.com/frippz/Svalbard/issues/3)
owns this question.

- rustic and restic restored the extended attribute; kopia did not.
  **Verified**.
- kopia's snapshot entry stores name, type, mode, size, mtime, uid and gid,
  with no field for extended attributes, ACLs, flags or creation time
  ([manifest.go](https://github.com/kopia/kopia/blob/72ec08fd8edb86c67ed27099bf1b955e1f308ffa/snapshot/manifest.go#L121-L131)).
  **Documented**. That would lose Finder tags, quarantine flags and
  resource forks, which macOS keeps in extended attributes (unverified).
- rustic's documentation says it does not save extended attributes
  ([special items](https://github.com/rustic-rs/docs/blob/d9eb1d4c71f258f530c28effc5d3c09fae857fb1/src/commands/backup/special_items_metadata.md?plain=1#L22-L27)),
  but 0.12.0 saved and restored one; the page is stale. **Verified**.

### Dependency footprint and binary size

- rustic 21.5 MB, restic 37.3 MB, kopia 48.2 MB, each a single arm64
  executable with no runtime beyond macOS. **Verified**.
- Build-time dependencies: rustic 736 crates in its
  [lock file](https://github.com/rustic-rs/rustic/blob/c4ce22f5b22074fc5a30838580a846cfdbab0782/Cargo.lock), restic about 100 Go modules in its
  [go.mod](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/go.mod), kopia about 140 in
  [its](https://github.com/kopia/kopia/blob/72ec08fd8edb86c67ed27099bf1b955e1f308ffa/go.mod). **Documented**.

## Limitations

- The cold storage results come from a local directory with unreadable
  files, not from S3. Warm-up timing, S3 restore requests, storage-class
  handling, cost and partial availability are untested.
- One run, on one Mac, with a 23 MiB dataset and a 1 GiB file. No
  performance, memory or large-repository behaviour was measured.
- Interruption was tested once per signal at one point in a backup; prune,
  restore and check were not interrupted.
- Restore verification covered contents, names, a symlink and one extended
  attribute only.
- No licence audit of transitive dependencies.

## Open questions

- Does rustic's hot/cold split work on S3 with Deep Archive, at what
  warm-up time and cost, and how does a partial or failed warm-up surface?
- Why did restic not treat the lock of a killed process on the same host as
  stale, as its design document describes?
- Do upstream rustic and kopia regard a cancelled backup exiting 0, and
  rustic's restore panic, as defects?
- Which repository layout serves both the NAS and Deep Archive destinations:
  two independent repositories, or one with `copy` between them?

## Implications

- kopia does not fit: it cannot use Deep Archive, it drops extended
  attributes, it can be restored only with kopia, and its compatibility
  promise is short for a 60-month retention.
- rustic and restic share one documented repository format with two
  independent implementations. Choosing between them is mostly choosing
  which program writes; the data stays readable by both. That makes the
  engine choice easier to reverse than the format choice.
- rustic is the only candidate that handles Deep Archive end to end: no
  cold reads for routine operations, a minimum pack age for prune, and a
  warm-up hook for restore. restic can store data packs in Deep Archive but
  restores from it only behind an Alpha flag and deletes young packs early.
- Whatever drives the engine must not trust exit codes alone: it confirms
  a backup by the snapshot it created, reads check and prune results from
  their logs (rustic) or JSON (restic), and handles stale locks (restic).
- A proposed decision is in [ADR 0001](../../adr/0001-backup-engine.md).

## Next steps

- [#10](https://github.com/frippz/Svalbard/issues/10): decide the engine
  and accept or revise ADR 0001.
- [#2](https://github.com/frippz/Svalbard/issues/2) and
  [#8](https://github.com/frippz/Svalbard/issues/8): test rustic's hot/cold
  layout and warm-up on S3 Glacier Deep Archive, and restic's restore of the
  cold part as the recovery path.
- [#3](https://github.com/frippz/Svalbard/issues/3): measure metadata
  fidelity for rustic and restic.
- [#9](https://github.com/frippz/Svalbard/issues/9): choose the repository
  layout for a NAS plus Deep Archive: two repositories, or one copied to
  the other.
- [#7](https://github.com/frippz/Svalbard/issues/7) and
  [#12](https://github.com/frippz/Svalbard/issues/12): the lifecycle on a
  local repository and on a NAS share, including interrupted prune and
  restore, why restic kept the lock of a killed process, and how Svalbard
  clears stale locks safely.
- A new issue: report rustic's exit 0 after SIGINT/SIGTERM and its restore
  panic upstream, and kopia's exit 0 after cancellation. Filing upstream is
  public, so it waits for the developer.
- A new issue: audit the licences of the chosen engine's transitive
  dependencies before bundling it.
