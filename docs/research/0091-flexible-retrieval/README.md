# Restoring from S3 Glacier Flexible Retrieval with restic

**Status:** prepared, not run. The scripts are ready; the maintainer starts
the live run, and its results complete this document.

## Question

Does data restic stores in S3 Glacier Flexible Retrieval come back complete,
and how long do the Standard and Bulk tiers take?
Ticket: [#91](https://github.com/frippz/Svalbard/issues/91).

## Sources

- The [Glacier research](../0002-glacier-restic/README.md) and the
  [live run](../0008-glacier-live-run/README.md) on Deep Archive. Their
  sources are not repeated here.
- restic 0.20.0 treats the classes `GLACIER` and `DEEP_ARCHIVE` alike:
  [`s3.go`](https://github.com/restic/restic/blob/9c88ff768f10c192dc6a87619a65a16374080e33/internal/backend/s3/s3.go#L38).
- [Retrieval options](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html):
  typically 3 to 5 hours at the Standard tier and 5 to 12 at Bulk, read on
  2026-12-24.
- [Switching to a role](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use_switch-role-cli.html):
  the account's root user cannot assume one, read on 2026-12-24.
- Prices: the public AWS Price List offers `AmazonS3`, publication
  2026-12-14, and `AWSDataTransfer`, publication 2026-12-16
  (`https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/<offer>/current/<region>/index.json`).

## Assumptions

- One region, one account and one run stand for the class in general.
- 512 MiB of random data in 16 MiB packs behaves like a larger repository,
  apart from the time to download it.

## Method

[`flexible.sh`](scripts/flexible.sh) runs the
[Deep Archive scripts](../0002-glacier-restic/README.md#the-live-experiments-scripts)
with the storage class, data, prices and limits of this experiment. Every
command that talks to AWS is a dry run unless given `--apply`; then it prints
the cost bound and asks for `yes`. It creates one bucket and one role, works
on nothing else, and refuses to start when the bound is over 1 USD or the data
over 1 GB.

### Before the run

- The AWS CLI and jq on the `PATH`.
- A sign-in that may create buckets and roles and is not the account's root
  user, such as an IAM Identity Center profile. Setup refuses the root user.
- `SVALBARD_AWS_PROFILE` set to that profile and `SVALBARD_AWS_REGION` to a
  region the account uses for nothing else, so the bill shows this run alone.
- A Mac that stays awake until the restores end: run `caffeinate -i` in a
  Terminal tab of its own, on power and with the lid open.

### The commands

From the repository root, with
`S=docs/research/0091-flexible-retrieval/scripts/flexible.sh`:

| # | Command | What it does | Time |
| --- | --- | --- | --- |
| 1 | `$S fetch` | downloads restic 0.20.0, checked by SHA-256 | seconds |
| 2 | `$S dataset` | writes 512 MiB of random data, half for each tier | seconds |
| 3 | `$S estimate` | prints the cost bound | instant |
| 4 | `$S --apply setup` | creates the bucket and the role | under a minute |
| 5 | `$S --apply backup core` | backs up, data packs in `GLACIER` | under a minute |
| 6 | `$S --apply inspect core` | checks that the data packs are archived and a plain read fails | under a minute |
| 7 | `$S --apply backup bulk` | as 5 | under a minute |
| 8 | `$S --apply inspect bulk` | as 6 | under a minute |
| 9 | `$S --apply restore core all` | Standard tier; stops the wait once after 2 minutes, then resumes it | 3 to 5 hours |
| 10 | `$S --apply restore bulk all`, in a second tab while 9 runs | Bulk tier, not stopped | 5 to 12 hours |
| 11 | `$S --apply verify core all`, when 9 ends | compares every file with its source by checksum, then `check --read-data` | minutes |
| 12 | `$S --apply verify bulk all`, when 10 ends | as 11 | minutes |
| 13 | `$S --apply teardown` | deletes every object, the bucket and the role, and checks that they are gone | under a minute |
| 14 | `$S scrub` | replaces account, bucket, region, user, host and profile names in the logs | instant |

- The second tab needs `S` and both `SVALBARD_` variables too.
- **When the sign-on expires** during 9 or 10, the command stops and names the
  `aws sso login` command to run. Then run the same step again: S3 goes on
  retrieving meanwhile, and the elapsed time still counts from the first
  request.
- Run 11 and 12 on the day the restore ends. A restored copy expires after
  about a day, and `check --read-data` would then wait for a new retrieval.
- `$S --apply status core` (or `bulk`) shows the state of each retrieval.
- **To stop early**, run 13 at any point after 4. Rerun it until it says
  "bucket gone" and "role gone".

The logs in `out/results/` hold the results: "elapsed" for each tier, the
checksum comparison, the resumed wait and the teardown's check.

### The cost bound

0.69 USD, by the highest price of any commercial region, of which 0.46 is
internet egress. It counts 1 GB stored for the class's 90-day minimum,
retrieved twice and downloaded three times. Per GB: storage 0.00765 a month,
Standard retrieval 0.014, Bulk free, egress 0.154. Per 1,000 requests: PUT
0.042, Standard retrieval 0.07, Bulk free. **Documented**.

### Tested without AWS

On macOS 27.3 (arm64) with restic 0.20.0 and bash 3.2.57:

- Every command as a dry run, for this experiment and for Deep Archive, whose
  commands stayed the same.
- The refusals: a bound over the limit, a limit raised above 1 USD, and steps
  that belong to the other experiment.
- `fetch` and `dataset`, 537,023,040 bytes.
- The backup, restore and verify functions against a local restic repository
  with stand-ins for AWS: a stopped wait that resumes, a sign-on that expires,
  the rerun after it, and both datasets matching their source.

## Results

None yet. The live run has not been started.

## Limitations

- Expedited retrieval is out of scope:
  [#91](https://github.com/frippz/Svalbard/issues/91) says why.
- Nothing above shows that S3 returns the data. Only the live run can.

## Open questions

The question itself, until the run is done.

## Implications

None yet. The [design](../../backup-runner.md#restoring-from-glacier) keeps
Flexible Retrieval out until a restore from it is tested.

## Next steps

The maintainer runs the commands. The results then go into this document, and
the design's statement is updated to them.
