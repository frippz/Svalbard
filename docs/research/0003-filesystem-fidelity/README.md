# macOS filesystem fidelity of rustic, restic and kopia

## Question

Which macOS file characteristics do rustic, restic and kopia back up and
restore faithfully, and which losses would be acceptable for Svalbard?
Ticket: [#3](https://github.com/frippz/Svalbard/issues/3). The
[backup engine evaluation](../0001-backup-engine-evaluation/README.md)
checked contents, a symlink and one extended attribute only, and left the
rest to this document. Its proposal,
[ADR 0001](../../adr/0001-backup-engine.md) (proposed), names rustic as
the candidate engine and restic as the read-only recovery tool, so those
two get the most attention here.

## Sources

The engines are the releases pinned in the
[engine evaluation](../0001-backup-engine-evaluation/README.md#sources):

- rustic [v0.12.0](https://github.com/rustic-rs/rustic/tree/c4ce22f5b22074fc5a30838580a846cfdbab0782),
  with rustic_core 0.14.0
  ([`bf1de63`](https://github.com/rustic-rs/rustic_core/tree/bf1de630bd2e9b3bc82b0b481c12a009f9e07874))
  and the Rust `xattr` crate 1.7.0
  ([Cargo.lock](https://github.com/rustic-rs/rustic/blob/c4ce22f5b22074fc5a30838580a846cfdbab0782/Cargo.lock#L7613-L7614),
  [`c0d3de0`](https://github.com/Stebalien/xattr/tree/c0d3de0d4229e496584c4beb5882cbb1739f0632)).
- restic [v0.20.0](https://github.com/restic/restic/tree/9c88ff768f10c192dc6a87619a65a16374080e33).
- kopia [v0.23.1](https://github.com/kopia/kopia/tree/72ec08fd8edb86c67ed27099bf1b955e1f308ffa).
- The macOS 27 SDK header `sys/stat.h`, for `SF_DATALESS`.

Individual files are linked where they are used below.

## Assumptions

- Svalbard backs up a user's own files as that user, not as root, and
  restores them as the same user. Ownership the user cannot set, such as
  another user's files, is out of reach for both backup and restore here.
- A characteristic the fixture sets with Apple's own tools (`SetFile`,
  `chmod +a`, `chflags`, `codesign`, `NSWorkspace` for a folder icon) is
  stored the way an app or Finder would store it.
- Restoring as the same user to a fresh directory is the case that matters;
  restoring over existing files was not tested.

## Method

Two commands, run from the repository root: the engine evaluation's
download script, which fetches the pinned binaries and checks their
SHA-256, then this experiment, which runs the other scripts in
[`scripts/`](scripts/):

```sh
docs/research/0001-backup-engine-evaluation/scripts/fetch-engines.sh
docs/research/0003-filesystem-fidelity/scripts/run-experiment.sh
```

[`run-experiment.sh`](scripts/run-experiment.sh) takes its safety measures
from the engine evaluation: a fresh temporary directory holds `HOME`,
`TMPDIR`, the repositories and every restore; engine and cloud variables
are cleared; the script refuses to run when a system-wide rustic profile
exists; kopia runs with `--no-use-keychain --no-persist-credentials`, so it
never touches the Keychain; recorded output has paths, user and host names
replaced; and the temporary directory is deleted on exit. Nothing reaches
the network or an existing backup. The script then:

1. Creates a 512 MiB case-sensitive APFS disk image in the temporary
   directory and attaches it with owners enabled, because a mounted image
   ignores ownership by default (`diskutil info` showed "Owners: Disabled"
   while building the experiment; **Verified**) and every ownership check
   would pass.
2. Builds the fixture on it with [`make-fixture.py`](scripts/make-fixture.py).
3. For each engine: creates a repository, backs the fixture up (rustic
   also runs `check --read-data`) and restores it twice. The first restore
   goes to the case-sensitive image with the engine's sparse-file option (`restic restore --sparse`,
   `rustic restore --sparse by-content`,
   `kopia snapshot restore --write-sparse-files`); the second goes to the
   default, case-insensitive APFS volume with default options.
4. Compares each restore with the source with [`verify.py`](scripts/verify.py),
   which prints one row per characteristic: preserved, altered (present
   but different) or lost (absent), with the number of entries checked.
   A restored name counts only when a directory listing holds exactly its
   bytes, because APFS finds a name regardless of Unicode normalization,
   and a default volume regardless of case (`lstat` of the NFD form found
   a file created under its NFC name, and of `README.txt` a `readme.txt`;
   **Verified**). Times are compared at nanosecond resolution, birth times
   at microseconds: Python's `os.stat` has no nanosecond birth time on
   macOS (**Verified**) and gives it as a float.
5. Controls: compares the source with itself, with a second build of the
   fixture, with a `ditto` copy and with a `cp -R` copy, so a verifier bug
   cannot pass as an engine loss and the fixture is shown to be
   reproducible.
6. For rustic, also restores rustic's snapshot with restic, and runs
   [`probe-getxattr.py`](scripts/probe-getxattr.py), which shows what
   macOS returns for a 4 KiB `getxattr` buffer.

The fixture holds: extended attributes (text, binary, 16 KiB, quarantine,
one on a directory); a 200 KiB resource fork with a Finder type and
creator; a custom folder icon, which Finder stores in a 1.4 MB resource
fork of a hidden `Icon\r` file; Finder tags; modes 0600 to 0755, 0444,
setuid, setgid, a 0700 and a sticky 1777 directory; ACLs on a file and an
inheriting directory, using only the well-known groups `everyone` and
`staff`; relative, directory, dangling and absolute symlinks; three hard
links to one inode; a file in the `everyone` group; distinct sub-second
modification times and a birth time in 2001, before every modification
time; Finder's hidden flag; a 64 MiB sparse file with 32 KiB allocated;
four names each in NFC and NFD; `readme.txt` and `README.txt`; an empty
directory; an ad-hoc signed app bundle; and an ad-hoc signed script, whose
signature macOS keeps in extended attributes (it stopped verifying when
kopia dropped them; **Verified**).

Run on 2026-12-08 on an Apple silicon Mac with macOS 27.2.1 (26B131), with
rustic v0.12.0, restic 0.20.0 (go1.27.4), kopia 0.23.1 (`72ec08f`) and
Python 3.12.13. A full run takes about 15 seconds.

## Results

### Per characteristic

Each cell is the restore to the case-sensitive image with the sparse
option. All restores exited 0 and printed no warning; no loss below was
reported by any engine. **Verified** for every tested cell.

| Characteristic | rustic 0.12.0 | restic 0.20.0 | kopia 0.23.1 |
| --- | --- | --- | --- |
| Entries, file contents, names | preserved | preserved | preserved |
| Unicode names, NFC and NFD, as bytes | preserved | preserved | preserved |
| Names differing only in case | preserved | preserved | preserved |
| Extended attributes | preserved, except resource forks | preserved | lost |
| Resource fork | **altered: cut to 4 KiB** | preserved | lost |
| Finder info (type, creator, flags) | preserved | preserved | lost |
| Finder tags | preserved | preserved | lost |
| Quarantine attribute | preserved | preserved | lost |
| Signed script (signature in xattrs) | preserved | preserved | altered: not signed |
| App bundle passes `codesign --verify --deep --strict` | preserved | preserved | preserved |
| Permission bits | preserved | preserved | preserved |
| setuid, setgid, sticky | preserved | preserved | preserved |
| ACLs | lost | lost | lost |
| Symlink targets | preserved | preserved | preserved |
| Hard links | preserved | preserved | altered: separate copies |
| Ownership (uid and gid) | preserved | preserved | preserved |
| Modification time, files | preserved | preserved | preserved |
| Modification time, directories | preserved | preserved | altered (23 of 27) |
| Modification time, symlinks | preserved | altered: restore time | altered: rounded up to µs |
| Creation (birth) time | altered: set to the mtime | altered: set to the mtime | altered: set to the mtime |
| Finder's hidden flag | lost, unless Finder info carries it | lost, unless Finder info carries it | lost |
| Sparse file stays sparse | preserved | preserved | preserved |
| Dataless file | not tested | not tested | not tested |

The default restore to the case-insensitive volume differs in two ways,
the same for all three engines:

- `readme.txt` and `README.txt` restore to one file, with exit 0 and no
  warning: one name is lost, and the file that remains has the other's
  contents. Which name survived differs between engines in the recorded
  run, and varied between rustic runs while the experiment was built.
  **Verified**.
- Without the sparse option the sparse file is written out in full,
  64 MiB allocated. **Verified**.

The controls behaved as expected: the source compared with itself and with
a second build of the fixture is preserved in every row, and `cp -R` loses
or alters most metadata. `ditto`
loses setuid, setgid, sticky, the `everyone` group, symlink times, birth
times of directories and an inherited ACL entry, so it is not a perfect
reference either. **Verified**.

### Why each loss happens

- **rustic cuts resource forks to 4 KiB, at backup.** restic restoring
  rustic's snapshot gets the same 4,096 bytes, so the repository holds the
  cut value, and the 16 KiB ordinary attribute survives. rustic reads each
  attribute with `xattr::get`
  ([mapper.rs](https://github.com/rustic-rs/rustic_core/blob/bf1de630bd2e9b3bc82b0b481c12a009f9e07874/crates/core/src/backend/ignore/mapper.rs#L204-L220)),
  which first tries a 4 KiB buffer and asks for the real size only when
  the call fails with `ERANGE`
  ([util.rs](https://github.com/Stebalien/xattr/blob/c0d3de0d4229e496584c4beb5882cbb1739f0632/src/util.rs#L17-L28)).
  macOS returns `ERANGE` for an ordinary attribute but reads the first
  4,096 bytes of `com.apple.ResourceFork` and reports success, as the probe
  shows. **Verified**. The fixture's custom folder icon, one way a
  current Mac still gets a large resource fork, was cut from 1.4 MB to
  4 KiB. `rustic check --read-data` passed after the backup, because the
  repository is consistent with what rustic read. **Verified**.
- **No engine keeps ACLs.** macOS does not list an ACL among a file's
  extended attributes (`listxattr` on the fixture's ACL files returned only
  `com.apple.provenance`; **Verified**), and none of the three snapshot
  formats has an ACL field on macOS: restic's node has none outside its
  Windows generic attributes
  ([node.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/data/node.go#L85-L115),
  [generic attributes](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/data/node.go#L43-L48)),
  rustic's metadata has none
  ([node.rs](https://github.com/rustic-rs/rustic_core/blob/bf1de630bd2e9b3bc82b0b481c12a009f9e07874/crates/core/src/backend/node.rs#L242-L272)),
  and kopia's entry has none
  ([manifest.go](https://github.com/kopia/kopia/blob/72ec08fd8edb86c67ed27099bf1b955e1f308ffa/snapshot/manifest.go#L121-L131)).
  **Documented**. The POSIX ACLs that restic's `restore --help` mentions
  are, as far as known, Linux extended attributes, which macOS does not
  use. **Unverified**.
- **No engine keeps birth time or file flags.** The same three structures
  have no birth time or flags field on macOS (**Documented**). The restored
  birth time equals the modification time because setting an mtime earlier
  than a file's birth time moves the birth time back with it
  (**Verified** by the fixture build and every restore). Finder's hidden
  flag came back only on `Icon\r`, whose Finder info carries the invisible
  bit, which macOS keeps in step with the hidden flag (**Verified** that
  the bit and the flag are both set on the source and both restored; the
  mechanism is **Unverified**).
- **restic does not set symlink times on macOS:** its timestamp function
  for Unix systems other than Linux returns early for symlinks
  ([node_unix_notlinux.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/fs/node_unix_notlinux.go#L11-L21)).
  **Documented**.
- **kopia drops extended attributes and hard links:** its entry stores
  name, type, mode, size, mtime, uid and gid only
  ([manifest.go](https://github.com/kopia/kopia/blob/72ec08fd8edb86c67ed27099bf1b955e1f308ffa/snapshot/manifest.go#L121-L131)).
  **Documented**. Its directory times came back as the time of one of the
  directory's children, and its symlink times rounded up to whole microseconds.
  **Unverified** cause.
- **Case collisions** are a property of the target volume, not of the
  snapshot: all three restored both names to the case-sensitive image.
  No engine checks for the collision. **Verified** behaviour; no engine
  documentation found on it, **Unverified**.
- **Sparse files** are densified unless the restore asks otherwise; each
  engine documents its option in `restore --help`. **Documented** and
  **Verified**.
- **Dataless files were not produced.** A dataless file, such as an
  evicted iCloud Drive file, carries `SF_DATALESS` ("file is dataless
  object", `sys/stat.h`; **Documented**) and is created only by a File
  Provider extension. The one at hand is the developer's real iCloud
  account, which the [Safety rules](../../../AGENTS.md#safety-rules) keep
  out of experiments. Reading such a file during backup probably makes
  macOS download it, or fails when offline; **Unverified** for all three
  engines.

## Limitations

- One run of each engine, on one Mac and one macOS version, as one user.
  The fixture is reproducible on that machine; its folder icon comes from
  a system app and its birth times from local time, so another macOS
  version or time zone may build slightly different bytes.
  Root restores, restores over existing files and other users' files were
  not tested.
- The fixture is small. Large attributes other than resource forks (over
  16 KiB), very long names and deep trees were not tested.
- Birth times are compared at microsecond resolution only.
- APFS compression (`UF_COMPRESSED`), immutable flags, alias files,
  `com.apple.ResourceFork` on directories and Time Machine exclusion
  attributes were not in the fixture.
- No dataless file, see above.
- The case-insensitive restore was to the boot volume's default APFS
  format only, not to HFS+ or SMB.

## Open questions

- Will the `xattr` crate or rustic_core read resource forks in full, for
  example by asking for the size first on macOS? Until then, can Svalbard
  detect resource forks over 4 KiB before a backup and warn, or must it
  carry a patched rustic?
- What do the engines do with a dataless file: download it, fail, or back
  up an empty file? This needs a disposable File Provider or an approved
  test on a throwaway iCloud file.
- Does the developer's data contain files that depend on ACLs, birth times
  or the hidden flag, for example photo libraries or app containers?

## Implications

Recommendations on which losses are acceptable:

- **Rules an engine out: silent loss of file data or of user-visible
  attributes.** kopia loses all extended attributes, including Finder tags,
  resource forks and quarantine, and splits hard links; that confirms the
  engine evaluation's exclusion. rustic's resource fork truncation is of
  the same kind, silent corruption that `check` cannot see, and rules
  rustic 0.12.0 out as it is. It is narrow and its cause is known, so a
  fix upstream or a patched build would lift it. restic preserved every
  extended attribute and is the reference here.
- **Acceptable with disclosure:** ACLs, birth times and Finder's hidden
  flag. All three engines lose them, the snapshot format has no field for
  them, and on personal data they rarely carry meaning that cannot be
  restored by hand. Svalbard's restore must say that they are not kept.
- **Acceptable:** restic's symlink times; symlinks rarely carry meaningful
  times.
- **Svalbard's job, not the engine's:** always restore with the sparse
  option; check a restore target for case collisions, or restore to a
  case-sensitive location, and never let a collision pass silently; decide
  how to treat dataless files before backing up iCloud Drive.
- Restore verification in Svalbard cannot stop at contents: this verifier,
  or its checks, shows which metadata came back.

## Next steps

- [#10](https://github.com/frippz/Svalbard/issues/10): weigh rustic's
  resource fork truncation when deciding the engine; ADR 0001's condition
  that "rustic's macOS metadata fidelity" be acceptable is not met by
  0.12.0 as it is.
- A new issue: report the truncation upstream to rustic_core or the
  `xattr` crate, with the probe as the reproduction. A search of the rustic,
  rustic_core and `xattr` issue trackers on 2026-12-08 found no existing
  report. Filing upstream is
  public, so it waits for the developer.
- A new issue: detect name collisions on a case-insensitive restore target
  and report them.
- A new issue in `ready-for-human`: test dataless files with a disposable
  iCloud file or File Provider, once the developer approves what it may
  touch.
