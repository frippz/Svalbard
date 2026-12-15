# S3 Glacier support with restic

## Question

Can Svalbard keep backups in the S3 Glacier storage classes and recover
them, driving restic as the proposed
[ADR 0002](../../adr/0002-restic-engine.md) says? In particular: which
restic commands work without an archival retrieval, how reliable restic's
own retrieval handling is, and what Svalbard must orchestrate around
asynchronous retrievals. This is desk research and the scripts for the live
experiment; [#8](https://github.com/frippz/Svalbard/issues/8) runs them.
Ticket: [#2](https://github.com/frippz/Svalbard/issues/2).

## Sources

restic 0.20.0 at
[`9c88ff7`](https://github.com/restic/restic/tree/9c88ff768f10c192dc6a87619a65a16374080e33),
the revision the [engine evaluation](../0001-backup-engine-evaluation/README.md)
pinned, and the S3 client it uses, minio-go v7.4.1 at
[`1a663bb`](https://github.com/minio/minio-go/tree/1a663bb8410192408632982a36bd36d72e28d5d1)
([go.mod](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/go.mod)):

- [internal/backend/s3/s3.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go)
  and [config.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/config.go)
- the warm-up callers in
  [filerestorer.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/restorer/filerestorer.go#L204-L215),
  [checker.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/checker.go#L268-L279)
  and [repack.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/repack.go#L69-L79)
- [prune.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/prune.go#L438-L461)
  and the [FAQ on cold storage](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/faq.rst?plain=1#L292-L322)
- minio-go [api-restore.go](https://github.com/minio/minio-go/blob/1a663bb8410192408632982a36bd36d72e28d5d1/api-restore.go#L143-L182),
  [api.go](https://github.com/minio/minio-go/blob/1a663bb8410192408632982a36bd36d72e28d5d1/api.go#L688-L693)
  and [credentials.go](https://github.com/minio/minio-go/blob/1a663bb8410192408632982a36bd36d72e28d5d1/pkg/credentials/credentials.go#L208-L228)
- Upstream reports, read as claims to check:
  [restic/restic#22094](https://github.com/restic/restic/issues/22094) and
  [restic/restic#5659](https://github.com/restic/restic/issues/5659)

AWS documentation, read on 2026-12-09:

- [Storage classes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/storage-class-intro.html)
  and [archival storage](https://docs.aws.amazon.com/AmazonS3/latest/userguide/archival-storage.html)
- [Restoring an archived object](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects.html),
  [retrieval options](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html),
  [working with archived objects](https://docs.aws.amazon.com/AmazonS3/latest/userguide/archived-objects.html)
- [RestoreObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_RestoreObject.html)
  and [GetObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_GetObject.html)
- [Lifecycle transitions](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html)
- [Using roles](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use.html)
  and [AssumeRole](https://docs.aws.amazon.com/STS/latest/APIReference/API_AssumeRole.html)
- Prices: the public AWS Price List offers `AmazonS3`,
  `AmazonS3GlacierDeepArchive` and `AWSDataTransfer`, publication
  2026-11-29 (`https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/<offer>/current/<region>/index.json`),
  and the [S3 pricing page](https://aws.amazon.com/s3/pricing/)

## Assumptions

- Svalbard drives restic 0.20.0 as the proposed ADR 0002 says, against AWS
  S3, with one repository per bucket prefix.
- A "retrieval" is an S3 RestoreObject request and the temporary copy it
  makes; restic calls it a warm-up.
- Prices are quoted for US East (N. Virginia) as a reference region; the
  experiment's own region stays out of the repository.

## Method

Desk research only: restic's and minio-go's source at the pinned revisions,
AWS's documentation and price list. No AWS resource was created. The scripts
were run as dry runs, and their local parts (download, dataset, the
restore-include and verification logic, forget by ID and
`prune --repack-cacheable-only`) against a local restic repository, where
`forget --tag first` without a keep policy refused to remove anything, on macOS
27.2.1 (arm64) with restic 0.20.0, jq 1.8.2 and bash 3.2.57.

### The live experiment's scripts

[`scripts/glacier.sh`](scripts/glacier.sh) carries out
[#8](https://github.com/frippz/Svalbard/issues/8)'s approved plan, one
command per step. Every command that talks to AWS is a dry run unless given
`--apply`; then it prints what it creates and the plan's expected cost,
refuses to run when that exceeds the cost limit, and asks for `yes`. Live
runs take the AWS profile and region from `SVALBARD_AWS_PROFILE` and
`SVALBARD_AWS_REGION`, and keep names, the repository password and results
under the gitignored `out/`. restic and every check run with temporary
credentials of the experiment's role, never with the profile's own.

Run from the repository root, `S=docs/research/0002-glacier-restic/scripts/glacier.sh`:

| # | Command | Plan step |
| --- | --- | --- |
| 0 | `$S fetch`, `$S dataset` | restic 0.20.0 by pinned SHA-256; 1016 MiB of random data (core 496, increment 8, bulk 256, lifecycle 256); refuses over 1 GiB |
| 1 | `$S --apply setup` | bucket and role |
| 1 | `$S --apply backup core` | initialise and back up, data packs in `DEEP_ARCHIVE` |
| 2 | `$S --apply inspect core` | data packs `DEEP_ARCHIVE`, everything else `STANDARD`, a plain read fails |
| 3 | `$S --apply archived` | `snapshots`, `check`, a second small backup, without the flag |
| 4 | `$S --apply restore core plain` | restore without `s3-restore`, stopped after 10 minutes |
| 5 | `$S --apply restore core one`, then `$S verify core one` | one file, Standard tier, `restore-days=1` |
| 6 | `$S --apply restore core all` | whole first snapshot; stopped once during the wait, then rerun with fresh credentials until it ends |
| 7 | `$S --apply verify core all` | SHA-256 manifest and `diff -r`, then `check --read-data` |
| 8 | `$S --apply prune` | after the restored copies expire: forget the first snapshot, `prune --repack-cacheable-only` |
| add-on | `$S --apply backup bulk`, `inspect bulk`, `restore bulk all`, `verify bulk all` | Bulk tier |
| add-on | `$S --apply backup lifecycle`, then after the transition `inspect lifecycle`, `restore lifecycle all`, `verify lifecycle all` | lifecycle rule on `lifecycle/data/`, as in restic/restic#22094 |
| 9 | `$S --apply teardown`, then `$S scrub` | delete every object, the bucket and the role; verify they are gone |

`$S status <repo>` monitors the retrievals independently with
`head-object`. `$S estimate` prints the cost bound alone. Teardown only
deletes a bucket and a role that carry the tag `svalbard-experiment=0002`,
which setup sets.

## Results

### What each storage class needs

| | Glacier Instant Retrieval | Glacier Flexible Retrieval | Glacier Deep Archive |
| --- | --- | --- | --- |
| Readable without a retrieval | yes, in milliseconds | no | no |
| Retrieval tiers | none needed | Expedited 1-5 min, Standard 3-5 h, Bulk 5-12 h | Standard within 12 h, Bulk within 48 h; no Expedited |
| Minimum storage duration | 90 days | 90 days | 180 days |
| Minimum billable size or overhead | 128 KB per object | 40 KB per object (32 KB at the archive rate, 8 KB at Standard) | same as Flexible |

All **Documented**
([storage classes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/storage-class-intro.html),
[retrieval options](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html),
[archival storage](https://docs.aws.amazon.com/AmazonS3/latest/userguide/archival-storage.html)).
With restic's 16 MiB packs
([tuning](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/doc/047_tuning_parameters.rst?plain=1#L100-L102))
the 40 KB overhead is about 0.25 % of the data. **Documented**.

- **Readable without a retrieval.** A GET on an object in Flexible
  Retrieval or Deep Archive fails with `InvalidObjectState` until it is
  restored ([GetObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_GetObject.html));
  HEAD and LIST still work and report the storage class. **Documented**.
  Instant Retrieval behaves like Standard for reads, at a per-GB retrieval
  charge. **Documented**.
- **Starting and monitoring a restore.** RestoreObject with a `Days` and a
  tier starts it: `202 Accepted` for a new restore, `200 OK` when a copy is
  already restored, which only resets its expiry, and `409
  RestoreAlreadyInProgress` while one runs; a non-archived object returns
  `403 ObjectAlreadyInActiveTierError`. HEAD reports progress in
  `x-amz-restore`: `ongoing-request="true"`, then `ongoing-request="false"`
  with an `expiry-date`. An `s3:ObjectRestore:Completed` event notification
  is the push alternative to polling
  ([RestoreObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_RestoreObject.html),
  [restoring](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects.html)).
  **Documented**.
- **Resuming after the retrieval completes.** The restored copy is an
  ordinary readable object until it expires, so any later process can read
  it; nothing ties it to the process that asked. **Documented** (same
  sources).
- **How long copies stay.** `Days` from completion, rounded up to the next
  midnight UTC. The copy is billed at the Standard rate on top of the
  archived object, which keeps its storage class
  ([archived objects](https://docs.aws.amazon.com/AmazonS3/latest/userguide/archived-objects.html)).
  **Documented**.
- **Integrity verification while archived.** Only what HEAD and LIST show
  can be checked without a retrieval: that every expected object exists,
  with its size and storage class
  ([archived objects](https://docs.aws.amazon.com/AmazonS3/latest/userguide/archived-objects.html)).
  Reading the content, the only way to detect corruption, needs a retrieval
  in Flexible Retrieval and Deep Archive, and a per-GB retrieval charge in
  Instant Retrieval. **Documented**. With restic and Deep Archive, `check`
  without `--read-data` verifies the Standard metadata and that each
  indexed pack exists with the right size
  ([checker.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/checker.go#L188-L245)),
  while `check --read-data` warms up and reads every data pack (see
  [restic's cold storage support](#restics-cold-storage-support)).
  **Documented**; #8 steps 3 and 7 test both.
- **Minimum duration charges.** Deleting or overwriting an object before
  the minimum is charged pro rata for the remaining days, also for objects a
  lifecycle rule moved there
  ([lifecycle](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html)).
  **Documented**.
- **Lifecycle policies.** Rules are evaluated daily and run asynchronously;
  billing changes on the rule's date, not when the object moves. Since
  September 2024 objects under 128 KB do not transition by default; an
  `ObjectSizeGreaterThan` filter overrides that (same source). **Documented**.
  A transition may use `Days: 0`, as the script's rule does
  ([Transition](https://docs.aws.amazon.com/AmazonS3/latest/API/API_Transition.html));
  objects then become eligible at the next midnight UTC
  ([examples](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-configuration-examples.html#lifecycle-config-ex1)).
  **Documented**.
- **IAM and credentials.** RestoreObject needs `s3:RestoreObject`
  ([RestoreObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_RestoreObject.html)).
  AssumeRole credentials last 1 hour by default and at most the role's
  `MaxSessionDuration` (1 to 12 hours); a role assumed with credentials that
  are themselves from a role, such as an IAM Identity Center profile, is
  limited to 1 hour
  ([using roles](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use.html),
  [AssumeRole](https://docs.aws.amazon.com/STS/latest/APIReference/API_AssumeRole.html)).
  A Deep Archive retrieval of up to 12 hours, or 48 for Bulk, therefore
  outlives a session. **Documented**.

### restic's cold storage support

- **Which objects get the archive class.** With `-o s3.storage-class`,
  restic writes data packs in that class and everything else in Standard
  only when the class is `GLACIER` or `DEEP_ARCHIVE`
  ([s3.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L38),
  [useStorageClass](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L281-L288)).
  Packs of tree blobs count as metadata and stay Standard. For
  `GLACIER_IR`, which is not in that list, every object, metadata included,
  goes to Instant Retrieval, so each `snapshots`, `check` or backup pays its
  per-GB retrieval charge on metadata reads (outside the local cache).
  **Documented**.
- **The `s3-restore` flag.** An Alpha feature flag
  ([registry.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/feature/registry.go#L25));
  `-o s3.enable-restore=true` without it is refused
  ([s3.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L56-L58)).
  Options ([config.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/config.go#L25-L28)):
  `enable-restore` (default false), `restore-tier` (Standard, Bulk or
  Expedited; default Standard), `restore-days` (default 7) and
  `restore-timeout` (default 24h, shorter than a Bulk retrieval from Deep
  Archive may take). **Documented**.
- **How a warm-up works.** For each pack it needs, restic sends HEAD and
  treats the object as warm when its class is not archived or its restored
  copy outlives `restore-days` from now; it skips objects whose restore is
  ongoing, and otherwise sends RestoreObject, which also extends a copy
  about to expire
  ([requestRestore](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L481-L545)).
  It then waits pack by pack, sending one HEAD a minute, retrying a failed
  HEAD 10 times with backoff, and fails when `restore-timeout` passes or a
  pack is neither restored nor restoring
  ([WarmupWait](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L548-L604)).
  Because ongoing restores are skipped, a rerun after an interruption
  resumes without new requests, and only the count of packs is printed, not
  their names or progress. **Documented**; #8 step 6 tests the resume.
- **Which commands warm up.** With the flag, `restore` warms the packs of
  the files it restores before reading
  ([filerestorer.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/restorer/filerestorer.go#L204-L215)),
  `check --read-data` warms every pack it reads
  ([checker.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/checker.go#L268-L279)),
  and `prune` warms the packs it repacks
  ([repack.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/repack.go#L69-L79)).
  `check` without `--read-data`, `snapshots` and `backup` read only
  metadata, which stays Standard. **Documented**; #8 step 3 tests it.
- **Prune.** `prune --repack-cacheable-only` keeps every partly used data
  pack instead of repacking it, so it never reads one, but still deletes
  every fully unused pack
  ([prune.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/repository/prune.go#L438-L448)).
  restic has no minimum pack age, so a prune deletes unused packs younger
  than 180 days and incurs the early-deletion charge. **Documented**;
  deletion of all 32 packs only a forgotten snapshot used **Verified**
  locally.
- **Credentials.** restic reads AWS credentials once from the environment,
  the shared credentials file or instance metadata
  ([s3.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L108-L156)).
  With `RESTIC_AWS_ASSUME_ROLE_ARN` it assumes a role itself
  ([s3.go](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L158-L199)),
  and minio-go re-assumes it whenever its credentials expire
  ([credentials.go](https://github.com/minio/minio-go/blob/1a663bb8410192408632982a36bd36d72e28d5d1/pkg/credentials/credentials.go#L208-L228)),
  but only while the credentials it started with stay valid. **Documented**.
  That plain temporary credentials in the environment are not refreshed,
  so a long wait fails when they expire, is **Unverified** until #8 step 6.
- **Compared with rustic and Kopia.** rustic keeps a separate hot
  repository of metadata, runs a user-supplied warm-up command for restore
  and offers `--keep-pack 180d` to keep young packs; Kopia does not work
  with Deep Archive at all
  ([engine evaluation](../0001-backup-engine-evaluation/README.md#glacier-compatibility)).
  restic is the only one that sends the retrieval requests itself.
  **Documented**.

### The upstream reports

- **restic/restic#5659** (restore fails on `202 Accepted`) does not affect
  0.20.0. RestoreObject in minio-go accepts 200 and 202
  ([api-restore.go](https://github.com/minio/minio-go/blob/1a663bb8410192408632982a36bd36d72e28d5d1/api-restore.go#L178-L181)),
  and since minio-go v7.3.0 the request layer also counts 202 as success
  ([api.go](https://github.com/minio/minio-go/blob/1a663bb8410192408632982a36bd36d72e28d5d1/api.go#L688-L693),
  commit [`a0b2193`](https://github.com/minio/minio-go/commit/a0b219378572cc070a7a57a1d70cdde8daecef1a));
  restic 0.19.1 used v7.1.0 and 0.20.0 uses v7.4.1. The fix proposed in
  restic itself was closed unmerged. **Documented**; **Unverified** until
  #8 step 5.
- **restic/restic#22094** (no thaw requested for packs a lifecycle rule
  moved to Deep Archive, on 0.19.1, in a versioned bucket with Object Lock):
  the pinned source shows no path that skips the request for such an
  object. The storage class comes from the `x-amz-storage-class` header,
  which minio-go keeps, and nothing depends on how the object got its
  class. The only silent skips are a non-archive class header and an
  `InvalidObjectState` reply to RestoreObject, which restic treats as
  already warm without logging it
  ([requestRestore](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L500-L511)).
  Whether it affects 0.20.0 is **Unverified**; #8's lifecycle add-on tests
  the lifecycle part, without versioning or Object Lock.

### Is extra tooling needed?

restic issues, waits for and resumes retrievals itself, so no other tool is
needed to restore. **Documented**. Svalbard must still orchestrate around
it:

- keep restic running, or rerun it, through a wait of up to 12 hours (48
  for Bulk), across sleep, network loss and credential expiry, with
  `restore-timeout` above the tier's maximum;
- show the user what is pending and its cost before warming, and progress
  during it, which restic does not report per pack: Svalbard can list the
  needed packs from the index and poll `head-object` itself;
- be ready to request retrievals itself if restic does not, as
  restic/restic#22094 reports.

All three need only signed requests to the S3 REST API (HeadObject,
RestoreObject, ListObjectsV2). Signature Version 4 is HMAC-SHA256 over a
canonical request, which Foundation's `URLSession` and CryptoKit's `HMAC`
can build without a third-party SDK
([Signature Version 4](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv.html)).
**Unverified**: no Swift client was built.

### Cost model

US East (N. Virginia) prices from the Price List, publication 2026-11-29,
for a restic repository of 100 GB (about 6,400 packs) and 1 TB (about
65,500 packs); every figure in USD. The prices are **Documented** (price
list); the figures are computed from them with estimated pack counts.

| | Instant Retrieval | Flexible Retrieval | Deep Archive |
| --- | --- | --- | --- |
| Storage per GB-month | 0.004 | 0.0036 | 0.00099 |
| 100 GB: storage per month | 0.40 | 0.36 | 0.10 |
| 100 GB: upload requests | 0.13 | 0.19 | 0.32 |
| 100 GB: full restore, retrieval and requests | 3.06 | 1.32 (Standard) | 2.64 (Standard), 0.41 (Bulk) |
| 100 GB: deleted on day 1 | 1.20 | 1.08 | 0.59 |
| 1 TB: storage per month | 4.10 | 3.69 | 1.01 |
| 1 TB: upload requests | 1.31 | 1.97 | 3.28 |
| 1 TB: full restore, retrieval and requests | 31.38 | 13.52 (Standard) | 27.03 (Standard), 4.20 (Bulk) |
| 1 TB: deleted on day 1 | 12.29 | 11.06 | 6.08 |

The prices behind it, per request or per GB: PUT 0.00002, 0.00003 and
0.00005; retrieval 0.03 per GB (Instant), 0.01 per GB plus 0.00005 per
request (Flexible, Standard), 0.02 per GB plus 0.0001 per request (Deep
Archive, Standard), 0.0025 per GB plus 0.000025 per request (Deep Archive,
Bulk); early deletion at the storage rate for the remaining minimum.
S3 Standard, for comparison, is 0.023 per GB-month. Every full restore also
pays for the restored copies at the Standard rate, about 0.08 per day for
100 GB and 0.79 for 1 TB, and internet egress at 0.09 per GB after the
first 100 GB a month: nothing for 100 GB, 83.16 for 1 TB.

For the experiment, `glacier.sh estimate` bounds the whole of #8's plan at
$0.90 with the highest price of any commercial region for each item, under
the $2 limit; #8's own estimate for the approved region is about $0.21.

## Limitations

- Nothing here ran against AWS; every AWS behaviour above, and every
  restic behaviour except the locally verified prune, is Documented or
  Unverified until #8 runs the scripts.
- `glacier.sh` was exercised only in dry runs and in its local parts; the
  AWS calls, `inspect`'s classification and the resume loop are untested.
- Prices come from the price list for a reference region; the experiment's
  region differs, and #8 reads the actual cost from the bill.
- The cause of restic/restic#22094 was not found in source, so its scope
  is unknown.

## Open questions

- Does restic 0.20.0 request thaws for packs a lifecycle rule moved,
  unlike the 0.19.1 report? #8's lifecycle add-on.
- Do the restore requests survive a restic process that is stopped and
  rerun, without duplicate retrievals? #8 step 6.
- How should Svalbard pace prune on Deep Archive, given that restic has no
  minimum pack age? Belongs to the decision in
  [#10](https://github.com/frippz/Svalbard/issues/10).

## Implications

- Deep Archive suits restic's layout: metadata stays in Standard, so
  everyday commands need no retrieval. Instant Retrieval does not need
  `s3-restore` but puts restic's metadata in Instant Retrieval too, so its
  per-GB read charge applies to metadata. Flexible Retrieval works like Deep
  Archive with shorter waits and higher storage cost.
- A restore from Flexible Retrieval or Deep Archive is a long-running,
  resumable job of up to 48 hours. Svalbard needs a job model for it,
  credentials that outlast it, and a cost and time estimate the user
  accepts before it starts.
- Every prune on an archive class can incur early-deletion charges unless
  Svalbard holds it back, as [ADR 0002](../../adr/0002-restic-engine.md)
  already notes.

## Next steps

- Run [#8](https://github.com/frippz/Svalbard/issues/8) with these scripts,
  and record its results in this folder's successor document.
- After #8, an ADR on whether and how Svalbard offers archive storage
  classes, feeding [#10](https://github.com/frippz/Svalbard/issues/10).
- A spike on a minimal Swift S3 client (SigV4, HeadObject, RestoreObject),
  if #8 shows Svalbard must request retrievals itself.
