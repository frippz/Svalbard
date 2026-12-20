---
status: accepted
---

# Drive restic, and defer S3 Glacier Deep Archive

Accepted by [#10](https://github.com/frippz/Svalbard/issues/10), which also
ends the deferral: Svalbard may offer Deep Archive destinations, because
[restores from it were verified](../research/0008-glacier-live-run/README.md#results)
and the early deletion charge for packs an interrupted backup leaves behind is
accepted. `s3-restore` is still Alpha, so a restore from Deep Archive is tested
again before Svalbard bundles a newer restic. The decision also rests on the
[engine evaluation](../research/0001-backup-engine-evaluation/README.md), the
[fidelity spike](../research/0003-filesystem-fidelity/README.md#results) and the
[NAS run](../research/0007-nas-lifecycle/README.md#nas-run), where restic
reported success for a backup whose share had vanished.

Svalbard needs an established engine whose backups keep every file's data
and user-visible metadata, and stay recoverable without Svalbard. We
propose bundling restic as the engine, replacing rustic, which
[ADR 0001](0001-backup-engine.md) proposed. rustic 0.12.0 silently cuts
every resource fork over 4 KiB, such as a custom folder icon, to 4 KiB at
backup, and `rustic check --read-data` cannot see it; restic preserved
every extended attribute in the
[filesystem fidelity spike](../research/0003-filesystem-fidelity/README.md#results).
That is the failure ADR 0001 named as its reason to switch, and data
integrity comes before features. Both engines write the same repository
format, so the switch moves no data.

The cost is S3 Glacier Deep Archive. restic stores data packs in Deep
Archive and keeps metadata in STANDARD, but restores them only behind its
Alpha `s3-restore` feature flag, and its prune deletes unused packs
younger than Deep Archive's 180-day minimum, which incurs an early
deletion charge
([Glacier compatibility](../research/0001-backup-engine-evaluation/README.md#glacier-compatibility)).
Svalbard offers no Deep Archive destination until a restore from it with
restic is verified on S3
([#8](https://github.com/frippz/Svalbard/issues/8)) and the early
deletion charge is judged acceptable. Acceptance belongs to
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

When a released rustic reads resource forks in full, and the fidelity
experiment run against it preserves them, rustic is again a candidate,
for Deep Archive in particular.

## Consequences

restic 0.20.0 has behaviour the app must handle:

- A backup killed with SIGKILL left a stale lock that made `check` fail
  until `restic unlock` removed it, and `prune` needs the same exclusive
  lock, so Svalbard must detect and clear stale locks safely
  ([locking](../research/0001-backup-engine-evaluation/README.md#repository-locking-and-concurrent-access)).
- Prune fails at once beside a running backup, so Svalbard runs
  maintenance only when no backup runs (same source).
- restic keeps no ACLs or birth times, keeps Finder's hidden flag only
  where Finder info carries it, and does not restore symlink times on
  macOS, so Svalbard's restore says what is not kept
  ([why each loss happens](../research/0003-filesystem-fidelity/README.md#why-each-loss-happens)).

Issues #2 and #8 were planned around rustic's hot/cold layout; under this
proposal they would test restic's storage class and `s3-restore` instead.
