# Restoring from S3 Glacier Deep Archive with restic

## Question

Does data restic stores in S3 Glacier Deep Archive actually come back,
through restic's Alpha `s3-restore` path, as
[ADR 0002](../../adr/0002-restic-engine.md) requires before Svalbard offers a
Deep Archive destination? Ticket:
[#8](https://github.com/frippz/Svalbard/issues/8).

**Answer:** yes. Three repositories were restored from Deep Archive and every
file matched its source. The waits were 8 to 9 hours at the Standard tier and
35 to 38 at Bulk, and they outlived every credential the run used.

## Sources

- The [Glacier research](../0002-glacier-restic/README.md), whose documented
  claims this run tests. Its sources are not repeated here.
- The logs of the run, kept outside the repository because they name the
  account's resources.

## Assumptions

- One region, one account and one run stand for Deep Archive in general. AWS
  documents only the
  [longest waits](../0002-glacier-restic/README.md#what-each-storage-class-needs).
- 1 GiB of random data in 16 MiB packs behaves like a larger repository,
  apart from the time to download it.

## Method

[`glacier.sh`](../0002-glacier-restic/scripts/glacier.sh) ran the plan of #8
with the commands in the
[table of steps](../0002-glacier-restic/README.md#the-live-experiments-scripts),
from 2026-12-15 to 2026-12-19, on a Mac with Apple silicon, macOS 27.3, with
restic 0.20.0, AWS CLI 2.43.5 to 2.44.0 and jq 1.8.2. restic ran with
credentials of the experiment's role, assumed for one hour at a time from an
IAM Identity Center sign-on. Both add-ons, Bulk and the lifecycle rule, ran.
All times are UTC.

The script changed during the run:

- Each run got its own log, so that two repositories could be restored at
  once, and commands stopped scrubbing logs that another command was still
  writing. Both fixes came with
  [#18](https://github.com/frippz/Svalbard/pull/18).
- It removes stale locks before a rerun and before `check`, and stops when it
  cannot get credentials. Both fixes come with this document; the
  [failures](#what-went-wrong-while-waiting) below are why.

## Results

Everything in this section is **Verified** unless marked otherwise.

### Does it come back?

| Repository | Data | Archived by | Tier | From request to restored | Runs of restic | Check |
| --- | --- | --- | --- | --- | --- | --- |
| core, one file | 24 MiB, 4 packs | upload | Standard | 8 h 23 min | 7 | checksum matches |
| core, all | 496 MiB, 27 more packs | upload | Standard | 8 h 29 min | 1 stopped, then 7 | all files match; `check --read-data` read 34 of 34 packs |
| bulk | 256 MiB, 16 packs | upload | Bulk | between 35 h 12 min and 37 h 25 min | 1 stopped, 26 expired, then 2 the next day | all files match; 17 of 17 packs |
| lifecycle | 256 MiB, 16 packs | lifecycle rule | Standard | 8 h 38 min | 1 stopped, then 7 | all files match; 17 of 17 packs |

"Match" means a SHA-256 manifest of the source and, for whole snapshots,
`diff -r`. `check --read-data` also reads the packs of trees, and for core the
second backup's.

The Bulk time is a bound. The last run with valid credentials was still
waiting at about 21:46 on 16 December, and the copies' expiry date puts their
completion before midnight
([how long copies stay](../0002-glacier-restic/README.md#what-each-storage-class-needs)).
The sign-on had expired by then, so the files were restored the next day, in 6
seconds.

### Each step

1. **Backup.** 496 MiB took 8 seconds and 256 MiB 5 to 6 seconds.
2. **Archived before restoring.** Every data pack was `DEEP_ARCHIVE`; the
   config, key, index, snapshot and tree pack were `STANDARD`. A plain read of
   a data pack failed with `InvalidObjectState`.
3. **While archived.** `snapshots`, `check` and an 8 MiB incremental backup
   succeeded without the flag and without a retrieval.
4. **Restore without `s3-restore`.** restic retried the packs with growing
   delays and printed "The operation is not valid for the object's storage
   class", without naming Glacier, the flag or a way forward. It had not failed
   when the log ends, after 2.5 of the planned 10 minutes.
5. **One file.** restic asked for the 4 packs that hold the file and left the
   other 28 archived.
6. **Resuming.** After an interrupt during the wait, S3 went on with all 27
   retrievals. Each rerun waited for them and the seventh restored everything.
   That no pack was requested twice is **Documented**
   ([how a warm-up works](../0002-glacier-restic/README.md#restics-cold-storage-support));
   restic does not log its requests. The script read each pack's state with
   `head-object` before and after a restore and after the interrupt, not
   during the waits.
7. **Verification** is in the table above. `check --read-data` retrieved the
   one pack no restore had asked for.
8. **Prune.** After the first snapshot was forgotten,
   `prune --repack-cacheable-only` deleted its 32 packs, 31 of them in Deep
   Archive, kept the 2 still used and repacked none. So it had no archived
   pack to read.
9. **Teardown.** Every object, the bucket and the role were deleted on 19
   December at 08:25. S3 then answered 404 for the bucket and IAM
   `NoSuchEntity` for the role.

### The upstream reports

- [restic/restic#5659](https://github.com/restic/restic/issues/5659), a
  restore that fails on `202 Accepted`, did not occur: all 64 retrievals were
  accepted.
- [restic/restic#22094](https://github.com/restic/restic/issues/22094), no
  retrieval requested for packs a lifecycle rule moved, did not occur either.
  All 16 packs were requested and restored. The bucket had no versioning or
  Object Lock, unlike the one in the report. The rule had moved the packs when
  they were first checked, 58 hours after it was set.

### What went wrong while waiting

None of these harmed the data, but each ended a run or misled its user.

- **Credentials expire in the middle of a run, and restic cannot renew them.**
  Every run that waited longer than its one-hour credentials failed, 74 to 91
  minutes after it started. The script started it again with new ones.
- **The sign-on behind them expires too.** It expired during the Bulk wait, at
  night, and only a person can renew it. The script then used up its
  remaining attempts in 12 seconds.
- **An expired run leaves its lock behind,** because removing it needs the
  same credentials. Restores still ran beside the leftover locks, but `check`
  refused core with exit 11 until `restic unlock` had removed 12 of them. Bulk
  had 26, removed before its check.
- **Expired credentials look like damage.** `check --read-data` lost its
  credentials while waiting, read 0 of 34 packs and printed "The repository is
  damaged and must be repaired". The same check later read all 34 without an
  error.
- **The cause can be missing from the error.** Waiting runs ended with a bare
  `400 Bad Request`. It is probably the same expiry, on the HEAD requests
  restic polls with, whose replies have no body (**Unverified**).

### A copy can outlive its expiry date

At 08:19 on 19 December S3 still listed all 32 of core's archived packs as
restored. At 08:22 a plain read of one succeeded, and the same reply gave its
expiry date as 00:00 that day.
So the date is not the moment a copy stops being readable.

Asking again before that date moved it on by a day, without a new wait.

### What it cost

The bill for 15 to 21 December, read from Cost Explorer on 21 December, in
USD:

| Item | Cost |
| --- | --- |
| Retrieval, per GB: 760 MiB at Standard, 256 MiB at Bulk | 0.0191 |
| Retrieval requests: 83 Standard, 32 Bulk | 0.0109 |
| Early deletion, for the rest of the 180 days | 0.0101 |
| Other requests: uploads, reads, listings, the lifecycle transitions | 0.0120 |
| Storage, Deep Archive and Standard | 0.0018 |
| Data transfer | 0 |
| **Total** | **0.054** |

That is under the approved limit of $2, and under #8's estimate of about
$0.21. Request counts are the billed amounts divided by the region's prices.

The retrieval charge per GB matches the data restored, once. The request
counts match too: 48 packs retrieved at Standard plus 35 copies extended, the
4 of the one-file restore when the whole restore began and 31 when `check`
began; 16 at Bulk plus their 16 extensions by the second `restore bulk all`.
So an extension costs a request but no retrieval. Whether a rerun asked again
for packs still on their way, as step 6 leaves open, the bill cannot show: S3
refuses such a request, and whether a refused request is billed is not known.

## Limitations

- One run in one region. The waits say nothing certain about the next one.
- Prune was not tested against a pack that is only partly used, the case
  `--repack-cacheable-only` is for. Because the expired copies were still
  readable, the step also could not show by a failed read that prune reads no
  archived pack.
- How long the sign-on lasted is not known, because its renewals were not
  logged.
- The Mac was kept awake. Sleep and a lost network were not tested.

## Open questions

- Does #22094 occur in a bucket with versioning or Object Lock?
- How should Svalbard pace prune on Deep Archive? Still open from the
  [Glacier research](../0002-glacier-restic/README.md#open-questions), for
  [#10](https://github.com/frippz/Svalbard/issues/10).

## Implications

- The recovery that ADR 0002 makes a condition for a Deep Archive destination
  is verified. Its other condition, whether the early deletion charge is
  acceptable, is for #10.
- A restore must survive many restic runs. Svalbard needs credentials that
  outlast the wait, reruns with a delay, and an end to them that tells the
  user what to do.
- Svalbard must turn the flag on for an archived repository, and not pass on
  restic's own messages for a missing flag or for expired credentials.
- Svalbard must clear stale locks before it checks or prunes.
- A failed check is not proof of damage, and a successful read after the expiry
  date is not proof of a new retrieval.

The [backup runner design](../../backup-runner.md) already covers these, apart
from the expiry date.

## Next steps

- Decide the engine, and whether to offer Deep Archive, in #10.
