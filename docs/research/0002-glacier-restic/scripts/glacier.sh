#!/bin/bash
# Carries out the approved Glacier Deep Archive experiment of
# https://github.com/frippz/Svalbard/issues/8 with restic 0.20.0: setup,
# backup, retrieval, verified restore and teardown, one command per step of
# the plan. The README in the parent folder says in which order to run them.
#
# Run from the repository root:
#   docs/research/0002-glacier-restic/scripts/glacier.sh [--apply] <command> [args]
#
# Without --apply every command that talks to AWS is a dry run: it prints the
# resources it would create, the expected cost and each command, and sends
# nothing. With --apply it prints the same and asks for "yes" first. fetch
# and dataset are local and always run: they download restic from GitHub and
# write random data under the gitignored out/ directory.
#
# Live runs read everything account-specific from the environment, never
# from the repository:
#   SVALBARD_AWS_PROFILE  the local AWS profile that creates and deletes the
#                         resources and assumes the experiment's role
#   SVALBARD_AWS_REGION   the region the developer chose for the experiment,
#                         one the account uses for nothing else, so the bill
#                         shows the experiment's cost alone
# Optional: SVALBARD_COST_LIMIT (USD, default 2), SVALBARD_SESSION_SECONDS
# (lifetime of the role's credentials, default 3600).
#
# State (bucket and role names, the repository password) lives in
# out/state/, results in out/results/; both are gitignored. It replaces the
# bucket, account, region, user and host
# names in the logs only when run as "glacier.sh scrub", after the last
# command finishes: rewriting a log another tab still writes would cut it.
set -uo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
out="$here/out"
bin="$out/bin"
data="$out/dataset"
state="$out/state"
results="$out/results"

apply=false
[ "${1:-}" = --apply ] && { apply=true; shift; }
cmd=${1:-help}
shift || true

die() { echo "glacier.sh: $*" >&2; exit 1; }
say() { echo "== $*"; }

# A real AWS or restic configuration must never reach the experiment; the
# profile and region come only from the SVALBARD_ variables above.
for var in $(env | cut -d= -f1 | grep -E '^(RESTIC_|AWS_)'); do
  case $var in AWS_CONFIG_FILE | AWS_SHARED_CREDENTIALS_FILE) ;; *) unset "$var" ;; esac
done
export PATH="$bin:$PATH"

# --- limits and prices ---------------------------------------------------

mib=1048576
dataset_limit=$((1024 * mib)) # the plan refuses more than 1 GiB in total
cost_limit=${SVALBARD_COST_LIMIT:-2}
# Standard retrievals take up to 12 hours and Bulk up to 48
# (https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html);
# restic's own default timeout is 24h (README, restic's cold storage support).
timeout_standard=13h
timeout_bulk=49h

# Upper-bound prices in USD: the highest of every commercial region listed in
# the AWS Price List offers AmazonS3GlacierDeepArchive, AmazonS3 and
# AWSDataTransfer, publication 2026-11-29, so the estimate holds whatever
# region the developer chose. The README's cost model gives the sources.
p_gda_gb_month=0.0032   # Deep Archive storage and early deletion, per GB-month
p_std_gb_month=0.0405   # S3 Standard storage (restored copies), per GB-month
p_gda_put=0.0001        # PUT to Deep Archive, per request
p_restore_std=0.00014   # Standard restore request, per request
p_restore_bulk=0.000035 # Bulk restore request, per request
p_retr_std_gb=0.028     # Standard retrieval, per GB
p_retr_bulk_gb=0.008    # Bulk retrieval, per GB
p_get=0.00000056        # GET and HEAD, per request
p_egress_gb=0.154       # internet egress, per GB

# Quantities for the whole plan, both add-ons included, with margins: every
# byte stored 180 days, every byte retrieved twice and downloaded three
# times, restored copies kept 7 days, and far more requests than restic makes.
estimate() {
  awk -v gda="$p_gda_gb_month" -v std="$p_std_gb_month" -v put="$p_gda_put" \
    -v rs="$p_restore_std" -v rb="$p_restore_bulk" -v gs="$p_retr_std_gb" \
    -v gb="$p_retr_bulk_gb" -v get="$p_get" -v eg="$p_egress_gb" -v lim="$cost_limit" '
    BEGIN {
      stored = 1.0; std_gb = 0.75; bulk_gb = 0.25
      item("Deep Archive storage, 180 days minimum", stored * gda * 6)
      item("restored copies in Standard, 7 days", stored * std * 7 / 30)
      item("retrieval, Standard tier, twice", 2 * std_gb * gs)
      item("retrieval, Bulk tier, twice", 2 * bulk_gb * gb)
      item("PUT requests, 2000", 2000 * put)
      item("restore requests, 1000", 1000 * (rs > rb ? rs : rb))
      item("GET and HEAD requests, 50000", 50000 * get)
      item("internet egress, 3 GB", 3 * eg)
      printf "   %-44s $%.2f (limit $%.2f)\n", "upper bound for the whole plan", total, lim
      exit (total > lim)
    }
    function item(name, usd) { total += usd; printf "   %-44s $%.3f\n", name, usd }'
}

# --- dry run, confirmation, recording ----------------------------------

need_env() {
  [ -n "${SVALBARD_AWS_PROFILE:-}" ] || die "set SVALBARD_AWS_PROFILE"
  [ -n "${SVALBARD_AWS_REGION:-}" ] || die "set SVALBARD_AWS_REGION"
  command -v aws >/dev/null || die "the AWS CLI is not on PATH"
  command -v jq >/dev/null || die "jq is not on PATH"
}

# Prints what a command creates and costs, then, on a live run, asks.
confirm() { # what-it-does
  say "$1"
  say "Expected cost:"
  estimate || die "the expected cost exceeds the limit of \$$cost_limit"
  if ! $apply; then say "Dry run: nothing is sent. Add --apply to run it."; return 0; fi
  need_env
  printf 'Type yes to run this against AWS: '
  read -r answer </dev/tty
  [ "$answer" = yes ] || die "not confirmed"
}

# Every AWS and restic call goes through x: a dry run prints it, a live run
# runs it. Credentials travel in the environment, never in the arguments.
x() {
  if $apply; then "$@"; else echo "   would run: $*"; fi
}

log=""
begin_log() { # name
  mkdir -p "$results"
  log="$results/$(date -u +%Y%m%dT%H%M%SZ)-$1.log"
  $apply || { log=/dev/null; return; }
  exec > >(tee -a "$log") 2>&1
  say "$(date -u +%FT%TZ) $1"
}

scrub() (
  # The newest state file names the run, torn down or not.
  # shellcheck disable=SC2012
  f=$(ls -t "$state"/state.env* 2>/dev/null | head -1)
  [ -d "$results" ] && [ -n "$f" ] || exit 0
  # shellcheck source=/dev/null
  . "$f"
  find "$results" -type f -name '*.log' -print0 | S_BUCKET=$BUCKET S_ACCOUNT=$ACCOUNT \
    S_REGION=$REGION S_HOME=$HOME S_HOST=$(hostname) S_SHORT=$(hostname -s) S_USER=$(id -un) \
    xargs -0 perl -pi -e '
      # An empty pattern would reuse the last match, so skip empty values.
      for my $v (["S_BUCKET", "<bucket>"], ["S_ACCOUNT", "<account>"], ["S_REGION", "<region>"],
                 ["S_HOME", "<home>"], ["S_HOST", "<host>"], ["S_SHORT", "<host>"], ["S_USER", "<user>"]) {
        my $s = $ENV{$v->[0]}; s/\Q$s\E/$v->[1]/g if length $s;
      }'
)

# --- state and credentials ----------------------------------------------

BUCKET="<bucket>"; ROLE_NAME="<role>"; ROLE_ARN="<role-arn>"; ACCOUNT="<account>"
REGION=${SVALBARD_AWS_REGION:-<region>}

load_state() {
  if [ -f "$state/state.env" ]; then
    # shellcheck source=/dev/null
    . "$state/state.env"
    [ "$REGION" = "${SVALBARD_AWS_REGION:-$REGION}" ] || die "SVALBARD_AWS_REGION differs from the setup's region"
  elif $apply; then
    die "no state in $state; run setup first"
  fi
  case $BUCKET in svalbard-0002-* | '<bucket>') ;; *) die "refusing unexpected bucket $BUCKET" ;; esac
}

admin() { x aws --profile "${SVALBARD_AWS_PROFILE:-<profile>}" --region "$REGION" "$@"; }

# Runs a command with fresh temporary credentials of the experiment's role,
# so restic and the checks below have only the role's permissions.
as_role() {
  if ! $apply; then echo "   would run as the role: ${RESTIC_FEATURES:+RESTIC_FEATURES=$RESTIC_FEATURES }$*"; return 0; fi
  local creds
  creds=$(aws --profile "$SVALBARD_AWS_PROFILE" --region "$REGION" sts assume-role \
    --role-arn "$ROLE_ARN" --role-session-name svalbard-0002 \
    --duration-seconds "${SVALBARD_SESSION_SECONDS:-3600}" \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text) ||
    die "could not assume $ROLE_NAME; if the SSO login expired, run aws sso login --profile $SVALBARD_AWS_PROFILE and rerun this step"
  # shellcheck disable=SC2086
  set -- $creds "$@"
  # A background run is a subshell that execs, so that stopping its process
  # stops restic; exporting keeps the secrets out of any argument list.
  if [ "${AS_ROLE_EXEC:-}" = 1 ]; then
    export AWS_ACCESS_KEY_ID=$1 AWS_SECRET_ACCESS_KEY=$2 AWS_SESSION_TOKEN=$3 AWS_DEFAULT_REGION=$REGION
    shift 3; exec "$@"
  fi
  AWS_ACCESS_KEY_ID=$1 AWS_SECRET_ACCESS_KEY=$2 AWS_SESSION_TOKEN=$3 \
    AWS_DEFAULT_REGION=$REGION "${@:4}"
}

repo_env() { # repository-name
  export RESTIC_REPOSITORY="s3:https://s3.$REGION.amazonaws.com/$BUCKET/$1"
  export RESTIC_PASSWORD_FILE="$state/password"
  export RESTIC_CACHE_DIR="$state/cache"
}
restic_() { as_role restic -o s3.region="$REGION" "$@"; }
cold_restore_opts() { # tier timeout
  echo "-o s3.enable-restore=true -o s3.restore-tier=$1 -o s3.restore-days=1 -o s3.restore-timeout=$2"
}

# Runs a command for at most the given seconds; returns 124 when stopped.
limited() { # seconds command...
  local limit=$1; shift
  AS_ROLE_EXEC=1 "$@" & local pid=$! waited=0
  while kill -0 "$pid" 2>/dev/null; do
    [ "$waited" -ge "$limit" ] && break
    sleep 5; waited=$((waited + 5))
  done
  if kill -0 "$pid" 2>/dev/null; then
    stop "$pid"; echo "stopped after ${limit}s"; return 124
  fi
  wait "$pid"
}

# Stops a background process: INT, which restic handles, then KILL if it is
# still running after 30 seconds.
stop() { # pid
  local waited=0
  kill -INT "$1" 2>/dev/null
  while kill -0 "$1" 2>/dev/null && [ $waited -lt 30 ]; do sleep 1; waited=$((waited + 1)); done
  kill -KILL "$1" 2>/dev/null
  wait "$1"
}

# Runs a restic command that may wait hours for retrievals, again with fresh
# credentials each time the role's ran out, up to 60 times. Returns its exit.
until_done() { # restic arguments...
  local attempt=1 rc run="$state/run-$$.log" # per process, so repositories can run in parallel
  $apply || { restic_ "$@"; echo "   rerun with fresh credentials while they expire"; return; }
  while :; do
    say "run $attempt at $(date -u +%FT%TZ), fresh credentials"
    restic_ "$@" 2>&1 | tee "$run"
    rc=${PIPESTATUS[0]}; echo "exit $rc"
    [ "$rc" = 0 ] && return 0
    grep -q 'could not assume' "$run" && return "$rc"
    grep -q -i -e ExpiredToken -e 'token.*expired' "$run" && [ $attempt -lt 60 ] || return "$rc"
    # The expired run could not remove its own lock, which check refuses to
    # run beside; unlock removes only stale ones (docs/backup-runner.md#locks).
    restic_ unlock || return 1
    attempt=$((attempt + 1))
  done
}

check_repo() { # name
  case $1 in core | bulk | lifecycle) ;; *) die "repository must be core, bulk or lifecycle" ;; esac
}

dataset_size() { find "$data" -type f -exec stat -f %z {} + 2>/dev/null | awk '{s+=$1} END {print s+0}'; }
check_dataset() {
  local size; size=$(dataset_size)
  [ "$size" -le "$dataset_limit" ] || die "the dataset holds $size bytes, more than the plan's 1 GiB"
}

# --- commands --------------------------------------------------------------

fetch() {
  # restic 0.20.0, the version the research pins; the hash matches the
  # project's SHA256SUMS and docs/research/0001-backup-engine-evaluation.
  local file=restic_0.20.0_darwin_arm64.bz2 sum=0962c515acd9fb6937a658e9d8505200f72a6a0c6a2d334c0290b8002377dfb7
  mkdir -p "$bin" "$out/download"
  curl --fail --silent --show-error --location --proto '=https' -o "$out/download/$file" \
    "https://github.com/restic/restic/releases/download/v0.20.0/$file" || die "download failed"
  [ "$(shasum -a 256 "$out/download/$file" | cut -d' ' -f1)" = "$sum" ] || die "SHA-256 mismatch for $file"
  bunzip2 -c "$out/download/$file" >"$bin/restic" && chmod 0755 "$bin/restic"
  "$bin/restic" version
}

# Random, incompressible data: one file over 16 MiB, so it spans packs, plus
# many small files, so each repository holds several data packs.
dataset() {
  make_set() { # name large-MiB small-MiB
    local dir="$data/$1" i=0
    rm -rf "$dir" && mkdir -p "$dir/small"
    [ "$2" = 0 ] || head -c $(($2 * mib)) /dev/urandom >"$dir/large.bin"
    while [ $i -lt $(($3 * 4)) ]; do
      head -c $((mib / 4)) /dev/urandom >"$dir/small/$i.bin"; i=$((i + 1))
    done
    (cd "$dir" && find . -type f | sort | xargs shasum -a 256) >"$data/$1.sha256"
  }
  # 1016 MiB in all, under the plan's 1 GiB limit.
  make_set core 24 472
  make_set increment 0 8
  make_set bulk 24 232
  make_set lifecycle 24 232
  check_dataset
  say "dataset: $(dataset_size) bytes in $data"
}

setup() {
  confirm "Creates one S3 bucket (unversioned, no Object Lock, public access blocked, SSE-S3, tagged svalbard-experiment=0002) and one IAM role, svalbard-0002-<random>, that may only list that bucket and get, put, delete and restore its objects."
  if $apply; then
    [ -e "$state/state.env" ] && die "state exists; tear the last run down first"
    mkdir -p "$state" && chmod 0700 "$state"
    ACCOUNT=$(aws --profile "$SVALBARD_AWS_PROFILE" sts get-caller-identity --query Account --output text) || die "no identity"
    local suffix; suffix=$(openssl rand -hex 6)
    BUCKET=svalbard-0002-$suffix; ROLE_NAME=svalbard-0002-$suffix
    ROLE_ARN=arn:aws:iam::$ACCOUNT:role/$ROLE_NAME
    # Written before anything exists, so teardown can remove a partial setup.
    printf 'BUCKET=%s\nROLE_NAME=%s\nROLE_ARN=%s\nACCOUNT=%s\nREGION=%s\n' \
      "$BUCKET" "$ROLE_NAME" "$ROLE_ARN" "$ACCOUNT" "$REGION" >"$state/state.env"
    openssl rand -base64 32 >"$state/password" && chmod 0600 "$state/password"
  fi
  begin_log setup
  # us-east-1 takes no location constraint (unverified).
  if [ "$REGION" = us-east-1 ]; then admin s3api create-bucket --bucket "$BUCKET"
  else admin s3api create-bucket --bucket "$BUCKET" --create-bucket-configuration "LocationConstraint=$REGION"; fi || die "create-bucket failed"
  admin s3api put-bucket-tagging --bucket "$BUCKET" --tagging 'TagSet=[{Key=svalbard-experiment,Value=0002}]' || die "tagging failed"
  admin s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true || die "public access block failed"
  admin s3api put-bucket-encryption --bucket "$BUCKET" --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' || die "encryption failed"
  local trust policy
  trust=$(jq -nc --arg a "arn:aws:iam::$ACCOUNT:root" \
    '{Version:"2012-10-17",Statement:[{Effect:"Allow",Principal:{AWS:$a},Action:"sts:AssumeRole"}]}')
  policy=$(jq -nc --arg b "arn:aws:s3:::$BUCKET" '{Version:"2012-10-17",Statement:[
    {Effect:"Allow",Action:"s3:ListBucket",Resource:$b},
    {Effect:"Allow",Action:["s3:GetObject","s3:PutObject","s3:DeleteObject","s3:RestoreObject"],Resource:($b+"/*")}]}')
  admin iam create-role --role-name "$ROLE_NAME" --assume-role-policy-document "$trust" \
    --max-session-duration 43200 --tags Key=svalbard-experiment,Value=0002 || die "create-role failed"
  admin iam put-role-policy --role-name "$ROLE_NAME" --policy-name svalbard-0002 --policy-document "$policy" || die "put-role-policy failed"
  say "Verify: no versioning, no Object Lock"
  if $apply; then
    # Under pipefail a failing aws call fails a pipeline even when grep
    # matches, so each output is captured first and searched afterwards.
    local reply
    reply=$(admin s3api get-bucket-versioning --bucket "$BUCKET" --query Status --output text) ||
      die "could not read the bucket's versioning"
    [ "$reply" = None ] || die "the bucket has versioning: $reply"
    reply=$(admin s3api get-object-lock-configuration --bucket "$BUCKET" 2>&1) && die "the bucket has Object Lock"
    grep -q ObjectLockConfigurationNotFoundError <<<"$reply" || die "could not read the bucket's Object Lock: $reply"
  fi
  say "setup done; if the first call as the role is refused, wait a minute for IAM and rerun it (unverified)"
}

backup() { # repository
  check_repo "$1"; check_dataset
  local class="-o s3.storage-class=DEEP_ARCHIVE"
  [ "$1" = lifecycle ] && class="" # uploaded as STANDARD; the lifecycle rule moves it
  confirm "Initialises the restic repository $1/ in the bucket and backs up $data/$1${class:+ with data packs in DEEP_ARCHIVE}."
  begin_log "backup-$1"; repo_env "$1"
  restic_ init || die "init failed"
  # shellcheck disable=SC2086
  restic_ $class backup --tag first "$data/$1" || die "backup failed"
  restic_ snapshots || die "snapshots failed"
  if [ "$1" = lifecycle ]; then
    say "Adds a lifecycle rule moving lifecycle/data/ to DEEP_ARCHIVE; rules run daily and asynchronously, so check with status"
    admin s3api put-bucket-lifecycle-configuration --bucket "$BUCKET" --lifecycle-configuration \
      '{"Rules":[{"ID":"svalbard-0002","Status":"Enabled","Filter":{"Prefix":"lifecycle/data/"},"Transitions":[{"Days":0,"StorageClass":"DEEP_ARCHIVE"}]}]}' ||
      die "lifecycle rule failed"
  fi
}

# Lists every object of a repository with its storage class and, for
# archived ones, the x-amz-restore state from head-object.
status() { # repository
  check_repo "$1"
  $apply || { as_role aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "$1/"; return; }
  as_role list_status "$1"
}
list_status() { # prefix; runs with the role's credentials
  local key class
  aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "$1/" \
    --query 'Contents[].[Key,StorageClass]' --output text |
    while read -r key class; do
      case $class in
        GLACIER | DEEP_ARCHIVE)
          printf '%s\t%s\t%s\n' "$key" "$class" \
            "$(aws s3api head-object --bucket "$BUCKET" --key "$key" --query Restore --output text || echo HEAD-FAILED)" ;;
        *) printf '%s\t%s\t-\n' "$key" "$class" ;;
      esac
    done
}
# Only the archived objects, with their restore state.
cold() { status "$1" | awk -F'\t' '$3 != "-"'; }

# Step 2: data packs archived, metadata STANDARD, a plain read refused.
inspect() { # repository
  check_repo "$1"
  confirm "Reads the object listing, the repository index and one byte of a data pack."
  begin_log "inspect-$1"; repo_env "$1"
  $apply || { as_role aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "$1/"; return; }
  local types="$state/$1-pack-types" listing="$state/$1-status" bad=0 key class type
  # restic marks a pack holding tree blobs as metadata and keeps it STANDARD.
  local ids id
  ids=$(restic_ list index) && [ -n "$ids" ] || die "could not list the index"
  for id in $ids; do
    restic_ cat index "$id" | jq -r '.packs[] | "\(.id) \(.blobs[0].type)"' || die "could not read index $id"
  done >"$types"
  status "$1" >"$listing" && [ -s "$listing" ] || die "could not list the repository's objects"
  while IFS=$'\t' read -r key class _; do
    case $key in
      */data/*) type=$(awk -v id="${key##*/}" '$1 == id {print $2}' "$types") ;;
      *) type=metadata ;;
    esac
    expect=STANDARD
    [ "$type" = data ] && expect=DEEP_ARCHIVE
    # A lifecycle rule on data/ also moves tree packs of 128 KB or more.
    [ "$1" = lifecycle ] && [ "$type" = tree ] && continue
    [ "$class" = "$expect" ] || { echo "UNEXPECTED $key ($type) is $class, expected $expect"; bad=1; }
  done <"$listing"
  cut -f2 "$listing" | sort | uniq -c
  key=$(awk -F'\t' '$2 == "DEEP_ARCHIVE" {print $1; exit}' "$listing")
  if [ -n "$key" ]; then
    say "Plain read of $key (expected to fail with InvalidObjectState)"
    local reply
    reply=$(as_role aws s3api get-object --bucket "$BUCKET" --key "$key" --range bytes=0-0 /dev/null 2>&1)
    echo "$reply"
    grep -q InvalidObjectState <<<"$reply" || { echo "UNEXPECTED: the read did not fail with InvalidObjectState"; bad=1; }
  else
    echo "UNEXPECTED: no DEEP_ARCHIVE object"; bad=1
  fi
  [ $bad = 0 ] || die "inspect: NOT as expected; see above"
  say "inspect: as expected"
}

# Step 3: what works while the data is archived, without s3-restore.
archived() {
  confirm "Runs snapshots, check without --read-data and a small second backup against core/, without the s3-restore flag."
  begin_log archived; repo_env core
  restic_ snapshots; echo "exit $?"
  restic_ check; echo "exit $?"
  restic_ -o s3.storage-class=DEEP_ARCHIVE backup --tag increment "$data/increment"; echo "exit $?"
}

# Steps 4 to 6: restores. 'plain' runs without the flag for 10 minutes;
# 'one' restores large.bin; 'all' restores the first snapshot, stops it once
# during the wait and then reruns it, with fresh credentials, until it ends.
restore() { # repository plain|one|all
  check_repo "$1"
  local mode=${2:-} tier=Standard timeout=$timeout_standard target="$out/restore/$1-${2:-}"
  [ "$1" = bulk ] && { tier=Bulk; timeout=$timeout_bulk; }
  case $mode in plain | one | all) ;; *) die "restore mode must be plain, one or all" ;; esac
  confirm "Restores the first snapshot of $1/ ($mode) into $target, requesting $tier retrievals with restore-days=1 where the flag is set."
  begin_log "restore-$1-$mode"; repo_env "$1"
  local opts; opts=$(cold_restore_opts "$tier" "$timeout")
  if ! $apply; then
    case $mode in
      plain) as_role restic restore "<first>" --target "$target"; echo "   for at most 10 minutes" ;;
      one) as_role env RESTIC_FEATURES=s3-restore restic "$opts" restore "<first>" --include large.bin --target "$target" ;;
      all) as_role env RESTIC_FEATURES=s3-restore restic "$opts" restore "<first>" --target "$target"
        echo "   stopped 2 minutes into the warm-up, then rerun with fresh credentials until it ends" ;;
    esac
    return
  fi
  rm -rf "$target"; mkdir -p "$target"
  local snap start run="$state/first-run-$1.log" rc
  snap=$(restic_ snapshots --tag first --json | jq -r '.[0].id // empty') && [ -n "$snap" ] || die "no first snapshot"
  say "before:"; cold "$1"
  start=$(date +%s)
  case $mode in
    # Expected to fail or be stopped: what the user sees is the result.
    plain) limited 600 restic_ restore "$snap" --target "$target"; echo "exit $?"; rc=0 ;;
    one)
      # shellcheck disable=SC2086
      RESTIC_FEATURES=s3-restore until_done $opts restore "$snap" --include large.bin --target "$target"; rc=$? ;;
    all)
      say "first run, stopped 2 minutes after the warm-up starts"
      # shellcheck disable=SC2086
      AS_ROLE_EXEC=1 RESTIC_FEATURES=s3-restore restic_ $opts restore "$snap" --target "$target" >"$run" 2>&1 &
      local pid=$! waited=0
      while kill -0 $pid 2>/dev/null && ! grep -q 'warming up' "$run" && [ $waited -lt 1800 ]; do
        sleep 10; waited=$((waited + 10))
      done
      grep -q 'warming up' "$run" || echo "UNEXPECTED: no warm-up message before the stop"
      sleep 120; stop $pid; echo "first run exit $?"; cat "$run"
      say "after the stop:"; cold "$1"
      # shellcheck disable=SC2086
      RESTIC_FEATURES=s3-restore until_done $opts restore "$snap" --target "$target"; rc=$? ;;
  esac
  say "elapsed $(($(date +%s) - start)) s"
  say "after:"; cold "$1"
  [ "$rc" = 0 ] || die "restore failed with exit $rc"
}

# Step 7: restored files against the source, then check --read-data.
verify() { # repository [one|all]
  check_repo "$1"
  local mode=${2:-all} target root
  target="$out/restore/$1-$mode"
  begin_log "verify-$1-$mode"
  root=$(dirname "$(find "$target" -name large.bin -type f | head -1)")
  [ -f "$root/large.bin" ] || die "no restored large.bin under $target"
  if [ "$mode" = one ]; then
    grep ' ./large.bin$' "$data/$1.sha256" | (cd "$root" && shasum -a 256 -c -) || die "large.bin differs"
  else
    (cd "$root" && shasum -a 256 -c --quiet "$data/$1.sha256") || die "checksums differ"
    diff -r "$data/$1" "$root" || die "diff -r found differences"
  fi
  say "verify: restored files match the source"
  [ "$mode" = all ] || return 0
  confirm "Runs check --read-data on $1/ with the s3-restore flag; packs not yet retrieved, such as the second backup's, are retrieved first."
  repo_env "$1"
  local tier=Standard timeout=$timeout_standard
  [ "$1" = bulk ] && { tier=Bulk; timeout=$timeout_bulk; }
  # Runs that expired during the restore left their locks, see until_done.
  restic_ unlock || die "unlock failed"
  # shellcheck disable=SC2086
  RESTIC_FEATURES=s3-restore until_done $(cold_restore_opts "$tier" "$timeout") check --read-data ||
    die "check --read-data failed"
}

# Step 8: forget the first snapshot and prune cacheable packs only. Run it
# once no restored copy is left, so any read of an archived pack fails
# visibly. The expiry date is not enough: copies outlived it in #8.
prune() {
  confirm "Forgets the first snapshot of core/ and runs prune --repack-cacheable-only, deleting the data packs only it used (each incurs Deep Archive's early-deletion charge)."
  begin_log prune; repo_env core
  local listing; listing=$(status core) && ! grep -q HEAD-FAILED <<<"$listing" || die "could not read the objects' state"
  say "restored copies still present (should be none):"; grep -c 'ongoing-request="false"' <<<"$listing"
  restic_ unlock || die "unlock failed"
  local snap='<first>'
  $apply && { snap=$(restic_ snapshots --tag first --json | jq -r '.[0].id // empty') && [ -n "$snap" ] || die "no first snapshot"; }
  # forget needs an ID: with only --tag and no keep policy it removes
  # nothing (Verified locally, README Method).
  restic_ forget "$snap" || die "forget failed"
  restic_ prune --repack-cacheable-only --dry-run -v || die "prune --dry-run failed"
  restic_ prune --repack-cacheable-only -v || die "prune failed"
  status core
}

# Step 9: deletes every object, the bucket and the role, and checks each is
# gone. It refuses any bucket this script did not create and tag.
teardown() {
  confirm "Deletes every object and the bucket, the lifecycle rule and the role recorded in out/state, then verifies they are gone."
  begin_log teardown
  if ! $apply; then
    for c in "s3api delete-bucket-lifecycle" "s3api delete-objects, every object version, 1000 at a time" \
      "s3api abort-multipart-upload, each open upload" "s3api delete-bucket" "iam delete-role-policy" "iam delete-role"; do
      echo "   would run: aws $c"
    done
    echo "   would check: head-bucket returns 404 and get-role returns NoSuchEntity"
    return
  fi
  local tag batch key id ok=1
  tag=$(admin s3api get-bucket-tagging --bucket "$BUCKET" --output text \
    --query 'TagSet[?Key==`svalbard-experiment`].Value' 2>/dev/null)
  if [ "$tag" = 0002 ]; then
    admin s3api delete-bucket-lifecycle --bucket "$BUCKET"
    while :; do
      batch=$(admin s3api list-object-versions --bucket "$BUCKET" --max-items 1000 --output json |
        jq -c '{Objects: ([.Versions[]?, .DeleteMarkers[]?] | map({Key, VersionId})), Quiet: true}') ||
        die "listing the objects failed"
      [ "$(jq '.Objects | length' <<<"$batch")" = 0 ] && break
      admin s3api delete-objects --bucket "$BUCKET" --delete "$batch" >/dev/null || die "delete-objects failed"
    done
    admin s3api list-multipart-uploads --bucket "$BUCKET" --query 'Uploads[].[Key,UploadId]' --output text |
      while read -r key id; do
        [ -n "$id" ] && [ "$id" != None ] && admin s3api abort-multipart-upload --bucket "$BUCKET" --key "$key" --upload-id "$id"
      done
    admin s3api delete-bucket --bucket "$BUCKET" || die "delete-bucket failed"
  else
    say "$BUCKET is missing or not tagged svalbard-experiment=0002; left untouched"
  fi
  tag=$(admin iam list-role-tags --role-name "$ROLE_NAME" --output text \
    --query 'Tags[?Key==`svalbard-experiment`].Value' 2>/dev/null)
  if [ "$tag" = 0002 ]; then
    admin iam delete-role-policy --role-name "$ROLE_NAME" --policy-name svalbard-0002
    admin iam delete-role --role-name "$ROLE_NAME" || die "delete-role failed"
  else
    say "$ROLE_NAME is missing or not tagged svalbard-experiment=0002; left untouched"
  fi
  say "Verify:"
  local reply
  reply=$(admin s3api head-bucket --bucket "$BUCKET" 2>&1)
  grep -q "(404)" <<<"$reply" && echo "bucket gone" || { echo "BUCKET STILL EXISTS: $reply"; ok=0; }
  reply=$(admin iam get-role --role-name "$ROLE_NAME" 2>&1)
  grep -q NoSuchEntity <<<"$reply" && echo "role gone" || { echo "ROLE STILL EXISTS: $reply"; ok=0; }
  [ $ok = 1 ] || die "teardown incomplete; rerun it"
  mv "$state/state.env" "$state/state.env.torn-down-$(date -u +%Y%m%dT%H%M%SZ)"
}

case $cmd in
  scrub) scrub ;;
  fetch) fetch ;;
  dataset) dataset ;;
  estimate) estimate ;;
  setup) setup ;;
  backup | status | inspect | restore | verify) load_state; "$cmd" "$@" ;;
  archived | prune | teardown) load_state; "$cmd" ;;
  *) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
     echo "Commands: fetch, dataset, scrub, estimate, setup, backup <repo>, inspect <repo>, archived,"
     echo "  restore <repo> plain|one|all, status <repo>, verify <repo> [one|all], prune, teardown"
     echo "Repositories: core, bulk, lifecycle" ;;
esac
