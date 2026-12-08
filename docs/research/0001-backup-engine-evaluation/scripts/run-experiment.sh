#!/bin/bash
# Runs the backup lifecycle of each engine against a disposable repository
# and a generated dataset, both under a fresh temporary directory, and writes
# the output of every step to the gitignored out/results directory.
#
# Run from the repository root, after fetch-engines.sh:
#   docs/research/0001-backup-engine-evaluation/scripts/run-experiment.sh [rustic|restic|kopia|hotcold ...]
#
# Safety: HOME points into the temporary directory, the engine and cloud
# variables listed below are cleared and the script refuses to run when a
# system-wide rustic profile exists, so no engine can pick up a real
# configuration profile, cache, password or repository; kopia is kept out of
# the macOS Keychain. Nothing here talks to the network. KEEP=1 keeps the
# temporary directory for inspection.
set -uo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
bin="$here/out/bin"
results="$here/out/results"
for tool in rustic restic kopia; do
  [ -x "$bin/$tool" ] || { echo "missing $bin/$tool; run fetch-engines.sh" >&2; exit 1; }
done

# rustic merges /etc/rustic/rustic.toml, which HOME does not redirect
# (https://github.com/rustic-rs/rustic/blob/c4ce22f5b22074fc5a30838580a846cfdbab0782/src/config.rs#L316-L367);
# a profile there could name a real hot repository or hooks.
[ -e /etc/rustic ] && { echo "refusing to run: /etc/rustic exists" >&2; exit 1; }
for var in $(env | cut -d= -f1 | grep -E '^(RESTIC_|RUSTIC_|KOPIA_|AWS_|B2_|AZURE_|GOOGLE_|RCLONE_|OS_|ST_|SWIFT_)'); do
  unset "$var"
done
tmp=$(mktemp -d "${TMPDIR:-/tmp}/svalbard-0001.XXXXXX") || exit 1
# pwd -P: engines record the resolved path, which the scrub below must match.
root=$(cd "$tmp" && pwd -P) || exit 1
# Everything below deletes under $root; make sure it is the directory just
# created and nothing else, such as the checkout.
is_disposable() { case $1 in /*/svalbard-0001.??????) [ -d "$1" ] ;; *) false ;; esac; }
is_disposable "$root" || { echo "unexpected temporary directory: $root" >&2; exit 1; }
real_home=$HOME
export HOME="$root/home"
mkdir -p "$HOME" "$root/tmp"
# rustic wrote its crash report to TMPDIR in an early run; keep such files in
# the disposable root.
export TMPDIR="$root/tmp"
# The repository is public: replace the temporary path, user and host names
# in recorded output, on every exit, before anyone copies it into a document.
# perl's \Q...\E matches them as literal strings, not patterns.
scrub() {
  [ -d "$results" ] || return 0
  find "$results" -type f -print0 | SCRUB_ROOT=$root SCRUB_TMP=$tmp SCRUB_HOME=$real_home \
    SCRUB_HOST=$(hostname) SCRUB_SHORT=$(hostname -s) SCRUB_USER=$(id -un) xargs -0 perl -pi -e '
      s/\Q$ENV{SCRUB_ROOT}\E/<root>/g; s/\Q$ENV{SCRUB_TMP}\E/<root>/g;
      s/\Q$ENV{SCRUB_HOME}\E/<home>/g; s/\Q$ENV{SCRUB_HOST}\E/<host>/g;
      s/\Q$ENV{SCRUB_SHORT}\E/<host>/g; s/\Q$ENV{SCRUB_USER}\E/<user>/g'
}
cleanup() {
  scrub
  if [ "${KEEP:-0}" = 1 ]; then echo "kept $root"
  elif is_disposable "$root"; then rm -rf "$root"; fi
}
trap cleanup EXIT
cd "$root" || exit 1

# The repositories, sources and restore targets all live under $root.
under_root() { case $1 in "$root"/*) ;; *) echo "refusing path outside $root: $1" >&2; exit 1 ;; esac; }

export PATH="$bin:/usr/bin:/bin:/usr/sbin:/sbin"
password=svalbard-experiment-only
host=svalbard-test

# --- helpers -------------------------------------------------------------

engine=""
n=0
summary=""

begin() { # engine
  engine=$1; n=0
  rm -rf "${results:?}/$engine"; mkdir -p "$results/$engine"
  summary="$results/$engine/summary.tsv"
  printf 'step\tname\texit\tseconds\n' > "$summary"
}

# step NAME CMD...: runs CMD, keeps stdout and stderr, records the exit code
# and duration. A failing step is recorded, never hidden.
step() {
  local name=$1; shift
  n=$((n + 1))
  local base; base=$(printf '%s/%s/%02d-%s' "$results" "$engine" "$n" "$name")
  local start; start=$(date +%s)
  "$@" > "$base.out" 2> "$base.err"
  local rc=$?
  printf '%02d\t%s\t%d\t%d\n' "$n" "$name" "$rc" "$(( $(date +%s) - start ))" >> "$summary"
  printf '  %-28s exit %d\n' "$name" "$rc"
  return $rc
}

# note NAME TEXT: records an observation as a step with exit 0.
note() { step "$1" printf '%s\n' "$2"; }

# Lists every regular file as "<sha256>  <relative path>", sorted, so two
# trees compare equal only when their contents and names match.
manifest() { (cd "$1" && find . -type f -print0 | sort -z | xargs -0 shasum -a 256); }

# verify_restore SOURCE RESTORED: file contents and names, the symlink target
# and one extended attribute. Exit 0 only when all of them match. Modes,
# timestamps, flags, ACLs and the rest of metadata fidelity belong to the
# fidelity spike (#3).
verify_restore() {
  local src=$1 dst=$2 rc=0
  diff -r --no-dereference "$src" "$dst" || rc=1
  diff <(manifest "$src") <(manifest "$dst") || rc=1
  [ "$(readlink "$dst/link")" = "$(readlink "$src/link")" ] || { echo "symlink differs"; rc=1; }
  local probe; probe=$(xattr -p org.svalbard.probe "$dst/xattr.txt" 2>/dev/null)
  if [ "$probe" = "probe-value" ]; then echo "xattr: restored"; else echo "xattr: NOT restored"; rc=1; fi
  return $rc
}

repo_size() { du -sk "$1" | cut -f1; }

# no_plaintext REPO: exit 0 when the sentinel from the dataset appears in no
# file of the repository, as client-side encryption requires.
sentinel=SVALBARD-PLAINTEXT-SENTINEL
no_plaintext() {
  if grep -rl "$sentinel" "$1"; then echo "plaintext found"; return 1; fi
  echo "sentinel not found in $(find "$1" -type f | wc -l | tr -d ' ') repository files"
}

# --- dataset -------------------------------------------------------------

make_dataset() {
  local src=$root/src
  mkdir -p "$src/docs" "$src/random" "$src/nested/a/b/c"
  for i in $(seq 1 50); do printf 'document %d\n%s\n' "$i" "$(seq 1 200)" > "$src/docs/doc$i.txt"; done
  head -c $((8 * 1024 * 1024)) /dev/urandom > "$src/random/r1.bin"
  cp "$src/random/r1.bin" "$src/random/duplicate-of-r1.bin"
  head -c $((2 * 1024 * 1024)) /dev/urandom > "$src/random/r2.bin"
  printf 'deep\n' > "$src/nested/a/b/c/deep.txt"
  : > "$src/empty"
  printf 'unicode\n' > "$src/Räksmörgås ✓.txt"
  ln -s docs/doc1.txt "$src/link"
  # About 4 MiB of repeated text shows whether the engine compresses.
  for i in $(seq 1 100000); do echo "$sentinel line of compressible text"; done > "$src/docs/compressible.txt"
  printf 'xattr probe\n' > "$src/xattr.txt"
  xattr -w org.svalbard.probe probe-value "$src/xattr.txt"
  # The large source makes a backup last long enough to interrupt.
  mkdir -p "$root/big"
  head -c $((1024 * 1024 * 1024)) /dev/urandom > "$root/big/large.bin"
}

change_dataset() {
  printf 'changed\n' >> "$root/src/docs/doc1.txt"
  head -c $((4 * 1024 * 1024)) /dev/urandom > "$root/src/random/r3.bin"
  rm "$root/src/random/r2.bin"
}

# interrupt_backup SIGNAL CMD...: starts a backup of $root/big, sends SIGNAL
# after one second (a 1 GiB backup takes about three here), prints the
# backup's exit code and returns it. INT is Ctrl-C; TERM is the usual
# polite stop for a child process (unverified for launchd and Foundation's
# Process); KILL cannot be handled. Whether the signal arrived in time is
# shown by the snapshot listing the caller records next.
interrupt_backup() {
  local sig=$1; shift
  "$@" > "$root/interrupt.out" 2>&1 &
  local pid=$!
  sleep 1
  if kill -0 "$pid" 2>/dev/null; then kill -"$sig" "$pid"; else echo "backup finished before SIG$sig"; fi
  wait "$pid"
  local rc=$?
  tail -n 5 "$root/interrupt.out"
  echo "backup exit code after SIG$sig: $rc"
  return "$rc"
}

# concurrent BACKUP_CMD -- OTHER_CMD...: runs a backup of $root/big and,
# a second later, OTHER_CMD on the same repository; prints both exit codes
# and returns OTHER_CMD's when it is non-zero, else the backup's.
concurrent() {
  local backup=() other=()
  while [ "$1" != "--" ]; do backup+=("$1"); shift; done; shift
  other=("$@")
  "${backup[@]}" > "$root/concurrent-backup.out" 2>&1 &
  local pid=$!
  sleep 1
  "${other[@]}" > "$root/concurrent-other.out" 2>&1
  local other_rc=$?
  wait "$pid"
  local backup_rc=$?
  echo "--- other command (exit $other_rc)"; tail -n 8 "$root/concurrent-other.out"
  echo "--- backup (exit $backup_rc)"; tail -n 3 "$root/concurrent-backup.out"
  [ "$other_rc" -ne 0 ] && return "$other_rc"
  return "$backup_rc"
}

# restic_on REPO CACHE CMD...: runs CMD with restic pointed at REPO. The
# password goes through the environment, never a command line.
restic_on() {
  local repo=$1 cache=$2; shift 2
  RESTIC_REPOSITORY=$repo RESTIC_PASSWORD=$password RESTIC_CACHE_DIR=$cache "$@"
}

# --- engines -------------------------------------------------------------

run_restic() {
  begin restic
  export RESTIC_REPOSITORY=$root/restic-repo RESTIC_PASSWORD=$password RESTIC_CACHE_DIR=$root/cache/restic
  under_root "$RESTIC_REPOSITORY"
  local src=$root/src out=$root/restore/restic
  step version restic version --json
  step init restic init --json
  step backup-1 restic backup --json --host "$host" "$src"
  note size-after-backup-1 "repo KiB $(repo_size "$RESTIC_REPOSITORY"), source KiB $(repo_size "$src")"
  change_dataset
  step backup-2-incremental restic backup --json --host "$host" "$src"
  step snapshots restic snapshots --json
  step restore restic restore --json "latest:$src" --target "$out"
  step verify-restore verify_restore "$src" "$out"
  step check-read-data restic check --read-data --json
  step forget-keep-last-1-prune restic forget --keep-last 1 --prune --json
  step snapshots-after-forget restic snapshots --json
  step check-after-prune restic check --read-data --json
  rm -rf "$out"
  step restore-after-prune restic restore --json "latest:$src" --target "$out"
  step verify-after-prune verify_restore "$src" "$out"
  step no-plaintext no_plaintext "$RESTIC_REPOSITORY"
  for sig in INT TERM KILL; do
    step "interrupt-$sig" interrupt_backup "$sig" restic backup --json --host "$host" "$root/big"
    step "snapshots-after-$sig" restic snapshots --json --path "$root/big"
    step "locks-after-$sig" restic list locks --no-lock
    step "check-after-$sig" restic check --json
  done
  # A killed process cannot remove its lock; restic unlock removes stale ones.
  step unlock-after-KILL restic unlock
  step check-after-unlock restic check --json
  step backup-after-interrupt restic backup --json --host "$host" "$root/big"
  step concurrent-backup-and-prune concurrent restic backup --host "$host" --force "$root/big" -- restic prune
  step check-after-concurrent restic check --read-data --json
  step retention-policy-dry-run restic forget --dry-run --json --keep-hourly 24 --keep-daily 30 --keep-weekly 52 --keep-monthly 60
  unset RESTIC_REPOSITORY RESTIC_PASSWORD RESTIC_CACHE_DIR
}

run_rustic() {
  begin rustic
  local repo=$root/rustic-repo src=$root/src out=$root/restore/rustic
  under_root "$repo"
  export RUSTIC_REPOSITORY=$repo RUSTIC_PASSWORD=$password RUSTIC_CACHE_DIR=$root/cache/rustic
  step version rustic --version
  step init rustic init
  step backup-1 rustic backup --json --host "$host" "$src"
  note size-after-backup-1 "repo KiB $(repo_size "$repo"), source KiB $(repo_size "$src")"
  change_dataset
  step backup-2-incremental rustic backup --json --host "$host" "$src"
  step snapshots rustic snapshots --json
  step restore rustic restore "latest:$src" "$out"
  step verify-restore verify_restore "$src" "$out"
  step check-read-data rustic check --read-data
  step forget-keep-last-1 rustic forget --keep-last 1 --json
  # Default prune only marks unused packs; a later prune deletes them once
  # --keep-marked (23h) has passed. The second run shortens that wait.
  step prune-default rustic prune
  note size-after-marking "repo KiB $(repo_size "$repo")"
  step prune-keep-marked-0 rustic prune --keep-marked 0s
  note size-after-delete "repo KiB $(repo_size "$repo")"
  step check-after-prune rustic check --read-data
  rm -rf "$out"
  step restore-after-prune rustic restore "latest:$src" "$out"
  step verify-after-prune verify_restore "$src" "$out"
  step restic-check-of-rustic-repo restic_on "$repo" "$root/cache/restic-x" restic check --read-data
  step no-plaintext no_plaintext "$repo"
  for sig in INT TERM KILL; do
    step "interrupt-$sig" interrupt_backup "$sig" rustic backup --json --host "$host" "$root/big"
    step "snapshots-after-$sig" rustic snapshots --json --filter-paths "$root/big"
    step "check-after-$sig" rustic check
  done
  step backup-after-interrupt rustic backup --json --host "$host" "$root/big"
  step concurrent-backup-and-prune concurrent rustic backup --host "$host" --force "$root/big" -- rustic prune
  step check-after-concurrent rustic check --read-data
  step retention-policy-dry-run rustic forget --dry-run --json --keep-hourly 24 --keep-daily 30 --keep-weekly 52 --keep-monthly 60
  unset RUSTIC_REPOSITORY RUSTIC_PASSWORD RUSTIC_CACHE_DIR
}

run_kopia() {
  begin kopia
  local repo=$root/kopia-repo src=$root/src out=$root/restore/kopia
  under_root "$repo"
  export KOPIA_PASSWORD=$password KOPIA_CONFIG_PATH=$root/kopia-config/repository.config KOPIA_LOG_DIR=$root/kopia-logs
  # On macOS kopia stores the repository password in the login Keychain by
  # default (cli/password_darwin.go); keep the experiment out of it.
  local k=(kopia --no-progress --no-use-keychain --no-persist-credentials)
  step version kopia --version
  step init "${k[@]}" repository create filesystem --path "$repo" \
    --cache-directory "$root/cache/kopia" --override-hostname "$host" --override-username tester
  step global-policy-defaults "${k[@]}" policy show --global --json
  step backup-1 "${k[@]}" snapshot create --json "$src"
  note size-after-backup-1 "repo KiB $(repo_size "$repo"), source KiB $(repo_size "$src")"
  change_dataset
  step backup-2-incremental "${k[@]}" snapshot create --json "$src"
  step snapshots "${k[@]}" snapshot list --json "$src"
  local id; id=$(jq -r '.[-1].id' "$(printf '%s/kopia/%02d-snapshots.out' "$results" "$n")")
  step restore "${k[@]}" snapshot restore "$id" "$out"
  step verify-restore verify_restore "$src" "$out"
  step snapshot-verify-all-files "${k[@]}" snapshot verify --verify-files-percent=100
  step content-verify-download "${k[@]}" content verify --download-percent=100
  step retention-keep-latest-1 "${k[@]}" policy set "$src" --keep-latest 1 --keep-hourly 0 --keep-daily 0 --keep-weekly 0 --keep-monthly 0 --keep-annual 0
  step expire "${k[@]}" snapshot expire --delete "$src"
  step snapshots-after-expire "${k[@]}" snapshot list --json "$src"
  # Without --safety=none, full maintenance waits hours before deleting
  # unreferenced data, as the maintenance safety documentation says.
  step maintenance-full-default "${k[@]}" maintenance run --full
  note size-after-default-maintenance "repo KiB $(repo_size "$repo")"
  step maintenance-full-safety-none "${k[@]}" maintenance run --full --safety=none
  note size-after-unsafe-maintenance "repo KiB $(repo_size "$repo")"
  step content-verify-after-maintenance "${k[@]}" content verify --download-percent=100
  rm -rf "$out"
  step snapshots-before-restore-after-gc "${k[@]}" snapshot list --json "$src"
  id=$(jq -r '.[-1].id' "$(printf '%s/kopia/%02d-snapshots-before-restore-after-gc.out' "$results" "$n")")
  step restore-after-maintenance "${k[@]}" snapshot restore "$id" "$out"
  step verify-after-maintenance verify_restore "$src" "$out"
  step no-plaintext no_plaintext "$repo"
  for sig in INT TERM KILL; do
    step "interrupt-$sig" interrupt_backup "$sig" "${k[@]}" snapshot create --json "$root/big"
    step "snapshots-after-$sig" "${k[@]}" snapshot list --incomplete --json "$root/big"
    step "content-verify-after-$sig" "${k[@]}" content verify
  done
  step backup-after-interrupt "${k[@]}" snapshot create --json "$root/big"
  step concurrent-backup-and-maintenance concurrent "${k[@]}" snapshot create --force-hash=100 "$root/big" -- "${k[@]}" maintenance run --full
  step content-verify-after-concurrent "${k[@]}" content verify --download-percent=100
  step retention-policy "${k[@]}" policy set "$src" --keep-latest 0 --keep-hourly 24 --keep-daily 30 --keep-weekly 52 --keep-monthly 60 --keep-annual 0
  step retention-policy-show "${k[@]}" policy show --json "$src"
  unset KOPIA_PASSWORD KOPIA_CONFIG_PATH KOPIA_LOG_DIR
}

# Rustic with a hot and a cold repository, both local. Making every cold data
# pack unreadable stands in for objects in Glacier Deep Archive that have not
# been restored: a step that succeeds did not need to read one.
run_hotcold() {
  begin hotcold
  local cold=$root/hc-cold hot=$root/hc-hot src=$root/src out=$root/restore/hotcold
  under_root "$cold"; under_root "$hot"
  export RUSTIC_REPOSITORY=$cold RUSTIC_REPO_HOT=$hot RUSTIC_PASSWORD=$password RUSTIC_CACHE_DIR=$root/cache/hc
  step init rustic init
  step backup-1 rustic backup --json --host "$host" "$src"
  step file-counts sh -c "echo cold data files: \$(find '$cold/data' -type f | wc -l); echo hot data files: \$(find '$hot/data' -type f | wc -l); echo cold total: \$(find '$cold' -type f | wc -l); echo hot total: \$(find '$hot' -type f | wc -l)"
  step freeze-cold-data sh -c "find '$cold/data' -type f -exec chmod 000 {} +; echo frozen \$(find '$cold/data' -type f ! -perm -u+r | wc -l) cold data files"
  # Packs that also exist in the hot repository hold metadata; the warm
  # copy is read from hot, so thawing the cold copy of those is not needed.
  change_dataset
  step backup-2-cold-frozen rustic backup --json --host "$host" "$src"
  step snapshots-cold-frozen rustic snapshots --json
  step check-cold-frozen rustic check
  step forget-cold-frozen rustic forget --keep-last 1 --json
  step prune-cold-frozen-keep-pack rustic prune --keep-pack 180d
  step prune-cold-frozen-instant rustic prune --instant-delete
  step restore-cold-frozen rustic restore "latest:$src" "$out"
  # The crash report rustic writes to TMPDIR names the panic's cause.
  step crash-report-causes sh -c 'grep -h "^cause" "$1"/report-*.toml' sh "$TMPDIR"
  # The warm-up command stands in for an S3 RestoreObject request: it makes
  # only the packs rustic asks for readable, and logs which ones they were.
  printf '#!/bin/sh\nf=%q/data/$(echo "$1" | cut -c1-2)/$1\nchmod u+r "$f" && echo "$1" >> %q/warmed.log\n' "$cold" "$root" > "$root/thaw.sh"
  chmod +x "$root/thaw.sh"
  rm -rf "$out"
  step restore-with-warm-up rustic restore --warm-up-command "$root/thaw.sh %id" "latest:$src" "$out"
  step warmed-packs sh -c "echo warmed: \$(sort -u '$root/warmed.log' | wc -l); echo still frozen: \$(find '$cold/data' -type f ! -perm -u+r | wc -l)"
  step verify-restore-warmed verify_restore "$src" "$out"
  step thaw-all-cold-data chmod -R u+r "$cold/data"
  unset RUSTIC_REPO_HOT
  # Disaster recovery without Svalbard or rustic: restic alone reads the
  # cold repository.
  rm -rf "$out"
  step restic-snapshots-of-cold restic_on "$cold" "$root/cache/restic-hc" restic snapshots --json
  step restic-check-of-cold restic_on "$cold" "$root/cache/restic-hc" restic check --read-data
  step restic-restore-of-cold restic_on "$cold" "$root/cache/restic-hc" restic restore "latest:$src" --target "$out"
  step verify-restic-restore-of-cold verify_restore "$src" "$out"
  step rustic-hot-alone env RUSTIC_REPOSITORY="$hot" RUSTIC_CACHE_DIR="$root/cache/hc-alone" rustic snapshots
  unset RUSTIC_REPOSITORY RUSTIC_PASSWORD RUSTIC_CACHE_DIR
}

footprint() {
  begin footprint
  for tool in rustic restic kopia; do
    step "$tool-file" file "$bin/$tool"
    step "$tool-size" stat -f '%z bytes' "$bin/$tool"
    step "$tool-linked-libraries" otool -L "$bin/$tool"
    step "$tool-codesign" codesign -dv --verbose=2 "$bin/$tool"
  done
}

# --- main ----------------------------------------------------------------

echo "macOS $(sw_vers -productVersion) ($(uname -m)), root $root"
targets=("$@")
[ ${#targets[@]} -eq 0 ] && targets=(footprint rustic restic kopia hotcold)
for t in "${targets[@]}"; do
  echo "== $t"
  # Each engine starts from the original dataset.
  rm -rf "$root/src" "$root/big" "$root/restore"
  [ "$t" = footprint ] || make_dataset
  case $t in
    rustic) run_rustic ;; restic) run_restic ;; kopia) run_kopia ;;
    hotcold) run_hotcold ;; footprint) footprint ;;
    *) echo "unknown target $t" >&2; exit 1 ;;
  esac
done

echo "results in $results"
