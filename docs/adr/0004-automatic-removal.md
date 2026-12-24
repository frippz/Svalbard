---
status: accepted
---

# Remove old snapshots automatically, within limits

After a complete backup, Svalbard removes the snapshots that the backup
set's retention rules no longer keep, then the oldest ones until it is
within budget. The user approves the rules and budget once. Any change that
would remove more snapshots shows what would go and needs a new approval.
Every removal is logged.

- The latest complete snapshot is never removed. A backup that
  [could not read every file](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/040_backup.rst)
  is incomplete and removes nothing. A backup is complete only when it read
  every file and Svalbard has confirmed its snapshot at the destination. An
  incomplete snapshot never takes a complete one's place in the retention
  rules.
- If removal cannot reach the budget, the budget removes nothing and
  Svalbard alerts the user. Snapshots share unchanged data, so
  [Arq's rule](https://www.arqbackup.com/documentation/arq7/English.lproj/createBackupPlan.html)
  of deleting until under the limit could erase the history and still miss
  it.
- Retention
  [counts only periods that have a snapshot](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/060_forget.rst),
  so a long break does not age out old backups. Arq uses
  [time windows](https://www.arqbackup.com/documentation/arq7/English.lproj/createBackupPlan.html),
  so imported rules keep a different set.
- In a storage class with a
  [minimum storage duration](https://docs.aws.amazon.com/AmazonS3/latest/userguide/storage-class-intro.html),
  neither retention nor budget removes a snapshot until that minimum has
  passed since its backup finished: 180 days in Glacier Deep Archive, 90 days
  in Glacier Instant and Flexible Retrieval, 30 days in Standard-IA and One
  Zone-IA. AWS
  [bills that minimum anyway](../research/0002-glacier-restic/README.md#what-each-storage-class-needs).
