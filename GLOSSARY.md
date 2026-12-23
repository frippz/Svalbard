# Glossary

Svalbard's domain terms. Use these words in code, documentation, issues and
pull requests. The rules for adding a term are in
[`domain-modeling`](.agents/skills/domain-modeling/GLOSSARY-FORMAT.md).

## Language

**Backup plan**:
A named selection of files and folders to back up, with its exclusion rules.
_Avoid_: job, profile

**Destination**:
A place where backups are stored, such as a disk, a NAS share or an S3
bucket.
_Avoid_: target, storage location

**Backup set**:
What one backup plan keeps at one destination, with its own schedule,
retention rules, budget and storage class.
_Avoid_: archive, plan destination

**Repository**:
The encrypted store that holds the snapshots of exactly one backup set.
_Avoid_: vault

**Snapshot**:
A backup plan's files as they were at one point in time, kept in a backup
set. The file system's own kind is always called an "APFS snapshot".
_Avoid_: backup record, version

**Retention rules**:
How many hourly, daily, weekly and monthly snapshots a backup set keeps.
_Avoid_: thinning

**Budget**:
The most a backup set may store, as an estimated monthly storage cost on S3
or a size elsewhere.
_Avoid_: cap, quota

**Operation**:
One thing Svalbard must finish against one repository, such as a backup, a
restore, a check or a removal of old snapshots. It is saved to disk before it
starts, and may take several runs.
_Avoid_: job, task

**Run**:
One try at finishing an operation: the restic process that does the work and,
for a backup, the checks before and after it.
_Avoid_: attempt, execution
