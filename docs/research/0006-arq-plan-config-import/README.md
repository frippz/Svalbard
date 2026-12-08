# Importing Arq 7 backup plan configuration

## Question

Can Svalbard read an existing Arq 7 backup plan's configuration, and which
settings map onto Svalbard's model? Only configuration is in scope, not
Arq's backup data. Ticket: [#6](https://github.com/frippz/Svalbard/issues/6).

## Sources

- [Arq 7 data format](https://www.arqbackup.com/documentation/arq7/English.lproj/dataFormat.html),
  read 2026-12-08. The page carries no version or date; its sample backup
  record names Arq 7.3.1.0.
- [arqc command-line utility](https://arqbackup.com/documentation/arq7/English.lproj/arqc.html),
  read 2026-12-08.
- [Moving to a new computer](https://www.arqbackup.com/documentation/arq7/English.lproj/movingToNewComputer.html),
  read 2026-12-08.
- [Arq 7 release notes](https://arqbackup.com/download/arqbackup/arq7_release_notes.html),
  read 2026-12-08, latest entry 7.53 (2026-12-04).
- [arq_restore](https://github.com/arqbackup/arq_restore/tree/e05e36edf5ad1cc0f0f00d0a10a237d86de61eda)
  at `e05e36e`: `arq7restore/Arq7KeySet.m` and
  `arq7restore/Arq7BackupRecord.m`.
- A sample the developer provided: `backupconfig.json`, `backupfolders.json`
  and `backupplan.json`, copied from the top level of one Arq 7 backup set
  on Amazon S3. The developer did not sanitise the copies: they hold the
  computer's name and the plan's UUID. So the findings report only their
  encoding and key names, never a value, and the files are not committed;
  the ticket commits a sample only with the developer's agreement.

## Assumptions

- The sample's backup set was written by a current Arq 7 (7.5x) on macOS.
- Svalbard's own configuration model does not exist yet; the
  [scope](../../scope.md) and its open questions stand in for it.

## Method

Desk research of the sources above, then a read-only inspection of the
sample on the developer's Mac (macOS 27.2.1, Python 3.12, the system
`xxd`), outside the repository. For each file:

```sh
head -c 4 <file> | xxd               # ARQO marks an encrypted Arq object
python3 -I -m json.tool <file> >/dev/null && echo JSON
```

and, for the JSON files, a listing of their keys and value types. Nothing
read the Arq installation, a repository other than the copied files, the
encryption password or any credential, as the ticket requires.

## Results

### Where configuration lives

- A backup set holds `backupconfig.json`, `backupfolders.json`,
  `backupplan.json`, `backupfolders/<folder UUID>/backupfolder.json` and the
  backup records. **Documented** by the data format page, which lists
  `backupplan.json` but does not describe its format or encryption.
- The top-level `backupplan.json` exists. **Verified**: the sample has one.
- Each backup record embeds a copy of the plan as `backupPlanJSON`, in
  old-style property list syntax, inside a record that is LZ4-compressed
  and optionally encrypted. **Documented**.
- Adopting a backup set on a new computer reads "the backup plan
  information from the backup set" and makes it an active plan.
  **Documented** (Moving to a new computer). That suggests the backup set
  carries the whole plan, apart from what adoption asks for again.
  **Unverified**.
- Where Arq keeps its active plans on the Mac is not documented.
  **Unverified**; not inspected, since the ticket excludes reading the
  installation.

### Encoding and encryption

| File | Encoding | Encrypted | Status |
| --- | --- | --- | --- |
| `backupconfig.json` | JSON, UTF-8 | No | **Verified** |
| `backupfolders.json` | JSON, UTF-8 | No | **Verified** |
| `backupplan.json` | Arq encrypted object (`ARQO` header) | Yes, in an encrypted backup set | **Verified** |
| `backupfolders/<UUID>/backupfolder.json` | JSON | No | **Documented** |
| `backupPlanJSON` in each backup record | Property list text, LZ4 | When the set is | **Documented** |

An `ARQO` object is AES-256-CBC with an HMAC-SHA256, under keys from
`encryptedkeyset.dat`, which are derived from the encryption password with
PBKDF2-SHA256 and 200,000 rounds. **Documented** by the data format page;
arq_restore's `Arq7KeySet.m` implements the key derivation. So an
encrypted plan can be read only with the backup set's encryption password.
Whether an unencrypted set stores `backupplan.json` as plain JSON is
**Unverified**.

### Structure

`backupconfig.json` describes the backup set's object format, not the plan:
`blobIdentifierType`, `maxPackedItemLength`, `backupName`, `isWORM`,
`containsGlacierArchives`, `additionalUnpackedBlobDirs`, `chunkerVersion`,
`computerName`, `computerSerial`, `blobStorageClass` and `isEncrypted`.
**Verified**: the sample has exactly these keys. The data format page marks
`isWORM` and `blobStorageClass` as unused, so `blobStorageClass` says
nothing about the plan's storage class.

`backupfolders.json` lists, per storage class, where existing objects are
found for deduplication: `standardObjectDirs`, `standardIAObjectDirs`,
`onezoneIAObjectDirs`, `s3GlacierObjectDirs`, `s3DeepArchiveObjectDirs`
and, for sets imported from Arq 5, `importedFrom`. **Documented**. The
sample also has `s3GlacierIRObjectDirs`, which the page does not list.
**Verified**. It holds no plan settings.

The plan's fields below are **Documented**, from the `backupPlanJSON`
sample on the data format page; the sample's `backupplan.json` could not be
read to confirm them.

- Plan: `name`, `planUUID`, `active`, `isEncrypted`, `storageLocationId`,
  `scheduleJSON`, `transferRateJSON`, `emailReportJSON`, the retention
  fields, `backupFolderPlansByUUID`, the Wi-Fi and network interface
  fields, `cpuUsage`, `threadCount`, `pauseOnBattery`, `preventSleep`,
  `wakeForBackup`, `useAPFSSnapshots`, `includeNewVolumes`,
  `noBackupsAlertDays`, `notifyOnError`, `notifyOnSuccess`,
  `includeFileListInActivityLog`, `keepDeletedFiles`, `version` and some
  Arq 5 migration flags.
- Each backup folder: `localPath`, `localMountPoint`, `diskIdentifier`,
  `useDiskIdentifier`, `allDrives`, `excludedDrives`, `ignoredRelativePaths`,
  `wildcardExcludes`, `regexExcludes`, `skipDuringBackup`,
  `skipIfNotMounted` and `blobStorageClass`.

### Configuration export features

- Arq 7 has Import and Export buttons for a plan's file selections, since
  7.21. **Documented** by the release notes; the export's file format is
  not documented.
- `arqc` has no command that prints or exports a plan's settings. Its
  `listBackupPlans` gives each active plan's UUID, name and storage
  location, and `stats` gives a health snapshot with some per-plan schedule
  and destination data. **Documented**.
- Arq 7 imports Arq 5 and Arq 6 settings; no export of a whole plan is
  documented. **Documented** by the release notes.

### Which settings can be extracted

"From the plan" means from `backupplan.json` or `backupPlanJSON`, so only
with the encryption password when the set is encrypted.

| Setting | Extractable | Where | Status |
| --- | --- | --- | --- |
| Included directories and files | Yes | `backupFolderPlansByUUID[].localPath`; per-file deselections in `ignoredRelativePaths`; also the file selections export | Documented |
| Exclusion rules | Yes | `wildcardExcludes`, `regexExcludes`, `ignoredRelativePaths`, `excludedDrives` | Documented |
| Schedule | Yes | `scheduleJSON`: `type`, `everyHours`, `minutesAfterHour`, `daysOfWeek`, a pause window, `startWhenVolumeIsConnected` | Documented |
| Retention | Yes | `retainHours`, `retainDays`, `retainWeeks`, `retainMonths`, `retainAll`, `keepDeletedFiles` | Documented |
| Storage class | Yes, per folder | `backupFolderPlansByUUID[].blobStorageClass`; not `backupconfig.json`, where it is unused | Documented |
| Destination | Partly | The plan holds only `storageLocationId`; the destination's type and name show in `arqc stats`. Bucket, endpoint and credentials are not in the backup set and should never be imported from it | Documented; credentials Unverified |
| Storage budget | Probably | Arq has budget-based retention since 7.1.1, "Limit storage used" on the Retention tab (release notes); the documented plan sample has no budget field | Documented that it exists; where it is stored Unverified |
| Bandwidth limit | Yes | `transferRateJSON`: `enabled`, `maxKBPS`, a daily time window and days | Documented |
| Encryption | Partly | `isEncrypted` only; the password is never in the plan | Documented |
| Network conditions | Yes | `includeWiFiNetworks`, `excludedWiFiNetworkNames`, network interface fields | Documented |
| Power and performance | Yes | `pauseOnBattery`, `preventSleep`, `wakeForBackup`, `cpuUsage`, `threadCount` | Documented |
| Snapshots | Yes | `useAPFSSnapshots` | Documented |
| Notifications and reports | Yes | `notifyOnError`, `notifyOnSuccess`, `noBackupsAlertDays`, `emailReportJSON` (SMTP settings) | Documented |
| Pre- and post-backup scripts | Probably | Arq runs pre- and post-backup scripts (release notes 7.52; a preflight script since 7.0.0.47); the documented plan sample has no script field | Documented that they exist; where they are stored Unverified |

### Differences from Svalbard's model

Svalbard's model is still an open question in the
[scope](../../scope.md#open-questions), so these are the differences an
importer must decide on, not decisions.

- **Plan and destination are one.** An Arq plan has one storage location,
  and schedule, retention and storage class live in it. Whether Svalbard
  separates a plan from its destinations is open; if it does, one Arq plan
  becomes a plan plus a destination, and two Arq plans with the same
  folders may become one plan with two destinations.
- **Retention is per-bucket counts.** Arq keeps the latest backup per hour,
  day, week and month for a number of each, plus `retainAll`. Restic,
  Rustic and Kopia are believed to express keep-hourly, keep-daily,
  keep-weekly and keep-monthly much the same way, but their rules for which
  snapshot each bucket keeps are not proven equal to Arq's. **Unverified**.
- **Exclusions.** Arq has wildcard and regular expression excludes and
  per-path deselections relative to each folder. An engine whose excludes
  are glob patterns may not express every regular expression.
  **Unverified**.
- **Storage class is per folder.** Arq sets it per folder within one plan.
  If Svalbard sets it per repository or destination, as the scope's hot/cold
  repository question suggests, one Arq plan may need several.
- **Scheduling conditions.** Wi-Fi network rules, battery, a daily pause
  window and "start when volume is connected" may have no Svalbard
  counterpart yet.
- **Bandwidth.** Arq limits the rate within a daily time window; an engine
  may offer only a fixed rate per run. **Unverified**.
- **E-mail reports.** Svalbard's scope has native notifications, not SMTP.
- **Arq-only settings.** The plan's `useBuzhash`, `threadCount`, `cpuUsage`
  and Arq 5 migration flags, and the backup set's `chunkerVersion`, describe
  Arq's engine and have no meaning for another engine.

### Importer report sketch

An importer lists every setting it read, grouped by outcome, and never
drops one silently, as the [scope](../../scope.md#in-scope-eventually)
requires. A sketch:

```text
Imported "<plan name>" from Arq 7

Translated
  Folders: 3 (paths kept)
  Schedule: every hour at :15
  Retention: 24 hourly, 30 daily, 52 weekly, 60 monthly

Partly translated
  Exclusions: 12 of 14 rules; 2 regular expressions have no equivalent:
    /\.tmp\d+$/ in "Documents"
  Storage class: Arq set "Glacier" for 1 of 3 folders; this destination
    uses one storage class: STANDARD

Needs your input
  Destination: Arq stores no bucket or credentials in the plan. Choose a
    destination and add its credentials.
  Encryption: enter a new encryption password for the Svalbard repository.

Not supported
  Wi-Fi network rules: only "Home" (ignored)
  E-mail reports: SMTP to <address> (Svalbard uses notifications)
  Arq-only settings: thread count 2, CPU usage 25%
```

Every line names the Arq value, what Svalbard did with it, and, for a
partial or unsupported one, why. The plan names and values are
illustrative; the categories depend on Svalbard's model.

## Limitations

- The plan's fields rest on Arq's documentation, not on the developer's
  `backupplan.json`, which is encrypted.
- The documentation's plan sample is from Arq 7.3.1 and is incomplete: it
  has no budget field, though budgets existed then, and later versions may
  have added more.
- The format of the file selections export is unknown.
- One backup set, on S3, was inspected; a local or NAS set was not.

## Open questions

- Does an unencrypted backup set store `backupplan.json` in plain JSON?
- What format does the file selections export use, and does it carry
  exclusions?
- Where does a current plan store its storage budget and pre- and
  post-backup scripts?
- Is an importer that asks for the Arq encryption password acceptable, or
  should it read only unencrypted sources such as the file selections
  export?

## Implications

- An importer can read a whole plan only from the backup set, and for an
  encrypted set only with the Arq encryption password. That needs the
  decryption in the data format page, which arq_restore implements under a
  BSD-style licence (its README).
- Without the password, only the file selections export and `arqc`'s
  summary are readable: folders, perhaps exclusions, and a summary of the
  schedule.
- Destinations and credentials never come from the backup set; an importer
  always asks for them.
- Most settings translate only partly, so the importer report is a core
  part of the feature, not an extra.

## Next steps

- Verify the plan's structure on a disposable sample: a throwaway Arq plan
  with encryption off, backing up dummy folders to a disposable local
  folder; inspect its `backupplan.json` and a file selections export. The
  developer creates it, as the ticket excludes reading the Arq
  installation.
- Settle in domain modelling whether a plan is separate from its
  destinations; the mapping above depends on it.
- After the engine is chosen, compare its retention and exclusion rules with
  Arq's.
