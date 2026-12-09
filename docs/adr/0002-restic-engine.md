---
status: proposed
---

# Drive restic, and defer S3 Glacier Deep Archive

Svalbard needs an established engine whose backups keep every file's data
and user-visible metadata, and stay recoverable without Svalbard. We
propose bundling restic as the engine, replacing rustic, which
[ADR 0001](0001-backup-engine.md) proposed. rustic 0.12.0 silently cuts
every resource fork, such as a custom folder icon, to 4 KiB at backup, and
`rustic check --read-data` cannot see it; restic preserved every extended
attribute in the
[filesystem fidelity spike](../research/0003-filesystem-fidelity/README.md).
That is the failure ADR 0001 named as its reason to switch, and data
integrity comes before features. Both engines write the same repository
format, so the switch moves no data.

The cost is S3 Glacier Deep Archive. restic stores data packs in Deep
Archive and keeps metadata in STANDARD, but restores them only behind its
Alpha `s3-restore` feature flag, and its prune deletes unused packs
younger than Deep Archive's 180-day minimum, which incurs an early
deletion charge but loses no data
([backup engine evaluation](../research/0001-backup-engine-evaluation/README.md#glacier-compatibility)).
Svalbard offers no Deep Archive destination until a restore from it with
restic is verified on S3
([#8](https://github.com/frippz/Svalbard/issues/8)). Acceptance belongs to
[#10](https://github.com/frippz/Svalbard/issues/10).

## Considered options

- **rustic with a Svalbard-side copy of large resource forks.** A plain
  restic or rustic restore would give a 4 KiB fork plus a file the user
  must merge by hand, so recovery without Svalbard breaks. Rejected.
- **rustic, warning about resource forks over 4 KiB before each backup.**
  The loss becomes visible but stays a loss. Rejected.
- **rustic built from source with the attribute read fixed.** Keeps
  rustic's hot/cold layout, at the cost of carrying a patched dependency,
  a Rust build and a fidelity only Svalbard's binary has. Not chosen while
  restic needs no patch.
- **Reopening rustic.** When a released rustic reads resource forks in
  full, and the fidelity experiment run against it preserves them, rustic
  is again a candidate, for Deep Archive in particular.

## Consequences

restic 0.20.0 has behaviour the app must handle:

- A backup killed with SIGKILL leaves a stale lock that blocks `check`
  and `prune` until it is removed, so Svalbard must detect and clear stale
  locks safely ([#7](https://github.com/frippz/Svalbard/issues/7)).
- Prune takes an exclusive lock and fails at once beside a running backup,
  so Svalbard runs maintenance only when no backup runs.
- No snapshot format keeps ACLs, birth times or Finder's hidden flag, and
  restic does not restore symlink times on macOS, so Svalbard's restore
  says that they are not kept.

The Deep Archive results in #2 and #8 were planned around rustic's
hot/cold layout; they now test restic's storage class and `s3-restore`.
