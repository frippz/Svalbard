---
status: superseded by ADR-0002
---

# Drive rustic, writing restic-format repositories

Superseded by [ADR-0002](0002-restic-engine.md): rustic 0.12.0 cuts resource forks to 4 KiB.

Svalbard needs an established engine that keeps backups recoverable without
Svalbard and that works with S3 Glacier Deep Archive, whose objects need a
restore request before they can be read and are billed for at least 180
days. We propose bundling rustic as the engine. rustic writes the restic
repository format, so restic, an independent and more mature
implementation, can still check and restore every repository. rustic is
the only candidate whose routine operations avoid cold data, whose prune
can leave packs alone until a minimum age, and whose restore can request
cold packs first. restic restores from Deep Archive only behind an Alpha
feature flag and has no minimum pack age. kopia says it will not work with
Deep Archive, drops extended attributes, and can be restored only with
kopia. The evidence is in the
[backup engine evaluation](../research/0001-backup-engine-evaluation/README.md).

The proposal still depends on results this evaluation could not produce:

- rustic's hot/cold layout and warm-up working on S3 Glacier Deep Archive,
  and restic restoring the cold part there
  ([#2](https://github.com/frippz/Svalbard/issues/2),
  [#8](https://github.com/frippz/Svalbard/issues/8));
- rustic's macOS metadata fidelity being acceptable
  ([#3](https://github.com/frippz/Svalbard/issues/3));
- rustic's full lifecycle on a local repository and on a NAS share,
  including an interrupted prune and restore
  ([#7](https://github.com/frippz/Svalbard/issues/7),
  [#12](https://github.com/frippz/Svalbard/issues/12)).

If one of those fails for rustic but not for restic, restic replaces rustic
as the engine without migrating any data, and Deep Archive waits for
restic's cold storage support. Acceptance belongs to
[#10](https://github.com/frippz/Svalbard/issues/10).

## Consequences

rustic 0.12.0 has defects the app must work around:

- A backup stopped by SIGINT or SIGTERM exits 0 without a snapshot, so
  Svalbard confirms each backup from the snapshot it created, never from
  the exit code.
- `check` exits 0 with warnings about unindexed packs after an interrupted
  backup, and `check`, `prune` and `restore` have no JSON output, so their
  results come from parsed logs.
- `restore` panics when it cannot read a pack, so a failed restore must be
  reported as failed whatever its output says.

restic stays a read-only tool for repositories rustic writes: rustic takes
no locks, and a `restic prune` running beside rustic can delete packs
rustic has just written.
