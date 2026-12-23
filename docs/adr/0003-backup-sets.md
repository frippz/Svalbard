---
status: accepted
---

# Give each backup plan its own repository at each destination

A backup plan says only what to back up. It can have several destinations,
and each pairing is a backup set with its own schedule, retention rules,
budget, storage class and repository. Each is backed up directly from the
Mac, so a lost or damaged destination cannot affect another. We chose one
repository per backup set because restic, the engine proposed in
[ADR 0002](0002-restic-engine.md),
[locks the whole repository to prune](../research/0001-backup-engine-evaluation/README.md#repository-locking-and-concurrent-access),
and because
[deduplication](../research/0001-backup-engine-evaluation/README.md#incremental-backup-and-deduplication)
across a repository would mix
[storage classes](../research/0002-glacier-restic/README.md#restics-cold-storage-support).

## Considered options

- **One plan per destination,
  [as in Arq](../research/0006-arq-plan-config-import/README.md#differences-from-svalbards-model).**
  The same folders must be kept in sync by hand.
- **Storage class per folder, as in Arq.** Needs several repositories behind
  one backup set. A second plan does the same visibly.
- **Copying one repository to another destination.** Reads the files once,
  but the copy depends on the first destination.

## Consequences

- Files in two plans are stored twice at a shared destination.
- Dropping a folder, a destination or a plan deletes no backups. A dropped
  folder's old backups expire through normal retention. Deleting a backup
  set's repository is a separate, confirmed step.
- A backup set's storage class is chosen when the set is created and never
  changes. restic writes
  [only new objects in a new class](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L281-L288),
  so a change would leave a mix. Another class means a new backup set and a
  full upload.
- All repositories share one encryption password, so one recovery kit covers
  them and one leak exposes them all.
