#!/bin/bash
# Backs up the fidelity fixture with each engine and restores it twice: to a
# case-sensitive volume with the engine's sparse-file option, and to the
# default case-insensitive volume with default options. verify.py compares
# each restore with the source; controls compare the source with itself, a
# ditto copy and a cp -R copy. Results go to the gitignored out/results.
#
# Run from the repository root, after 0001's fetch-engines.sh:
#   docs/research/0003-filesystem-fidelity/scripts/run-experiment.sh [control|rustic|restic|kopia ...]
#
# Safety, as in 0001's run-experiment.sh: HOME and TMPDIR point into a fresh
# temporary directory, engine and cloud variables are cleared, the script
# refuses to run when a system-wide rustic profile exists, and kopia is kept
# out of the macOS Keychain. The fixture lives on a disk image the script
# creates and detaches. Nothing here talks to the network. KEEP=1 keeps the
# temporary directory and leaves the image attached.
set -uo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
scripts="$here/scripts"
bin="$here/../0001-backup-engine-evaluation/out/bin"
results="$here/out/results"
for tool in rustic restic kopia; do
  [ -x "$bin/$tool" ] || {
    echo "missing $bin/$tool; run docs/research/0001-backup-engine-evaluation/scripts/fetch-engines.sh" >&2
    exit 1
  }
done
python=$(command -v python3) || { echo "python3 not found" >&2; exit 1; }

# rustic merges /etc/rustic/rustic.toml, which HOME does not redirect; see
# 0001's run-experiment.sh.
[ -e /etc/rustic ] && { echo "refusing to run: /etc/rustic exists" >&2; exit 1; }
for var in $(env | cut -d= -f1 | grep -E '^(RESTIC_|RUSTIC_|KOPIA_|AWS_|B2_|AZURE_|GOOGLE_|RCLONE_|OS_|ST_|SWIFT_)'); do
  unset "$var"
done
tmp=$(mktemp -d "${TMPDIR:-/tmp}/svalbard-0003.XXXXXX") || exit 1
root=$(cd "$tmp" && pwd -P) || exit 1
is_disposable() { case $1 in /*/svalbard-0003.??????) [ -d "$1" ] ;; *) false ;; esac; }
is_disposable "$root" || { echo "unexpected temporary directory: $root" >&2; exit 1; }
real_home=$HOME
export HOME="$root/home" TMPDIR="$root/tmp"
mkdir -p "$HOME" "$TMPDIR" "$root/host"
vol=$root/vol

# The repository is public: replace the temporary path, user and host names
# in recorded output.
scrub() {
  [ -d "$results" ] || return 0
  find "$results" -type f -print0 | SCRUB_ROOT=$root SCRUB_TMP=$tmp SCRUB_HOME=$real_home \
    SCRUB_HOST=$(hostname) SCRUB_SHORT=$(hostname -s) SCRUB_USER=$(id -un) xargs -0 perl -pi -e '
      s/\Q$ENV{SCRUB_ROOT}\E/<root>/g; s/\Q$ENV{SCRUB_TMP}\E/<root>/g;
      s/\Q$ENV{SCRUB_HOME}\E/<home>/g; s/\Q$ENV{SCRUB_HOST}\E/<host>/g;
      s/\Q$ENV{SCRUB_SHORT}\E/<host>/g; s/\Q$ENV{SCRUB_USER}\E/<user>/g'
}
# The fixture's "everyone deny delete" ACL also binds the owner, so ACLs are
# stripped before deleting. The image is detached before its file goes.
cleanup() {
  scrub
  if [ "${KEEP:-0}" = 1 ]; then echo "kept $root"; return; fi
  # Deleting the root while the image is attached would recurse into the
  # volume and orphan the image; keep everything and say so instead.
  if [ -d "$vol" ] && mount | grep -qF " on $vol " && ! hdiutil detach -quiet -force "$vol"; then
    echo "could not detach $vol; kept $root" >&2
    return
  fi
  if is_disposable "$root"; then
    find "$root" ! -type l -exec chmod -N {} + 2>/dev/null
    rm -rf "$root"
  fi
}
trap cleanup EXIT
cd "$root" || exit 1

export PATH="$bin:/usr/bin:/bin:/usr/sbin:/sbin"
password=svalbard-experiment-only
host=svalbard-test

# --- helpers, as in 0001 ---------------------------------------------------

engine=""
failed=0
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
  [ $rc -eq 0 ] || failed=1
  printf '%02d\t%s\t%d\t%d\n' "$n" "$name" "$rc" "$(( $(date +%s) - start ))" >> "$summary"
  printf '  %-28s exit %d\n' "$name" "$rc"
  return $rc
}

verify() { "$python" -I "$scripts/verify.py" "$@"; }

# restic_on REPO CMD...: runs CMD with restic pointed at REPO.
restic_on() {
  local repo=$1; shift
  RESTIC_REPOSITORY=$repo RESTIC_PASSWORD=$password RESTIC_CACHE_DIR=$root/cache/restic-x "$@"
}

# --- the fixture -----------------------------------------------------------

# A case-sensitive APFS image with owners enabled: a mounted image ignores
# ownership by default, which would make every ownership check pass.
make_fixture() {
  hdiutil create -quiet -size 512m -fs "Case-sensitive APFS" -volname SvalbardFidelity \
    -type UDIF "$root/fixture.dmg" || return 1
  hdiutil attach -quiet -nobrowse -owners on -mountpoint "$vol" "$root/fixture.dmg" || return 1
  touch "$vol/.metadata_never_index"
  "$python" -I "$scripts/make-fixture.py" "$vol/src"
}

describe() {
  sw_vers
  for d in "$vol" "$root/host"; do
    printf '%s: ' "$d"
    diskutil info "$(df -P "$d" | awk 'NR == 2 { print $1 }')" | grep -E 'Personality|Owners' |
      tr -s ' ' | tr '\n' ' '
    echo
  done
}

src=$vol/src

# --- runs ------------------------------------------------------------------

run_control() {
  begin control
  step identity verify "$src" "$src"
  # A second build must match the first in every row: the fixture is
  # reproducible.
  step rebuild-fixture "$python" -I "$scripts/make-fixture.py" "$vol/src-rebuilt"
  step verify-rebuilt-fixture verify "$src" "$vol/src-rebuilt"
  step ditto ditto "$src" "$vol/restore/ditto"
  step verify-ditto verify "$src" "$vol/restore/ditto"
  step cp-R cp -R "$src" "$vol/restore/cp-R"
  step verify-cp-R verify "$src" "$vol/restore/cp-R"
}

# restore_both NAME CS-CMD... -- DEFAULT-CMD...: the two restores and their
# verification. The targets are under $vol/restore and $root/host/restore.
restore_both() {
  local cs=() def=()
  while [ "$1" != "--" ]; do cs+=("$1"); shift; done; shift
  def=("$@")
  step restore-case-sensitive-sparse "${cs[@]}"
  step verify-case-sensitive-sparse verify "$src" "$vol/restore/$engine"
  step restore-default "${def[@]}"
  step verify-default verify "$src" "$root/host/restore/$engine"
}

run_restic() {
  begin restic
  export RESTIC_REPOSITORY=$root/repo/restic RESTIC_PASSWORD=$password RESTIC_CACHE_DIR=$root/cache/restic
  step version restic version
  step init restic init
  step backup restic backup --host "$host" "$src"
  restore_both \
    restic restore --sparse "latest:$src" --target "$vol/restore/restic" -- \
    restic restore "latest:$src" --target "$root/host/restore/restic"
  unset RESTIC_REPOSITORY RESTIC_PASSWORD RESTIC_CACHE_DIR
}

run_rustic() {
  begin rustic
  export RUSTIC_REPOSITORY=$root/repo/rustic RUSTIC_PASSWORD=$password RUSTIC_CACHE_DIR=$root/cache/rustic
  step version rustic --version
  step init rustic init
  step backup rustic backup --host "$host" "$src"
  step check-read-data rustic check --read-data
  restore_both \
    rustic restore --sparse by-content "latest:$src" "$vol/restore/rustic" -- \
    rustic restore "latest:$src" "$root/host/restore/rustic"
  # restic reading rustic's repository tells a loss at backup from one at
  # restore; the probe shows what getxattr returns for a 4 KiB buffer.
  step restic-restore-of-rustic-repo restic_on "$RUSTIC_REPOSITORY" \
    restic restore --sparse "latest:$src" --target "$vol/restore/restic-of-rustic"
  step verify-restic-restore-of-rustic-repo verify "$src" "$vol/restore/restic-of-rustic"
  step getxattr-4k-probe "$python" -I "$scripts/probe-getxattr.py" "$src/rsrc/forked.txt" "$src/xattr/plain.txt"
  unset RUSTIC_REPOSITORY RUSTIC_PASSWORD RUSTIC_CACHE_DIR
}

run_kopia() {
  begin kopia
  export KOPIA_PASSWORD=$password KOPIA_CONFIG_PATH=$root/kopia-config/repository.config KOPIA_LOG_DIR=$root/kopia-logs
  # On macOS kopia stores the repository password in the login Keychain by
  # default; keep the experiment out of it, as 0001 does.
  local k=(kopia --no-progress --no-use-keychain --no-persist-credentials)
  step version kopia --version
  step init "${k[@]}" repository create filesystem --path "$root/repo/kopia" \
    --cache-directory "$root/cache/kopia" --override-hostname "$host" --override-username tester
  step backup "${k[@]}" snapshot create "$src"
  step snapshots "${k[@]}" snapshot list --json "$src"
  local id
  id=$(jq -r '.[-1].id' "$(printf '%s/kopia/%02d-snapshots.out' "$results" "$n")")
  restore_both \
    "${k[@]}" snapshot restore --write-sparse-files "$id" "$vol/restore/kopia" -- \
    "${k[@]}" snapshot restore "$id" "$root/host/restore/kopia"
  unset KOPIA_PASSWORD KOPIA_CONFIG_PATH KOPIA_LOG_DIR
}

targets=("$@")
[ ${#targets[@]} -eq 0 ] && targets=(control rustic restic kopia)
mkdir -p "$results" "$vol" "$root/host/restore"
make_fixture || { echo "could not build the fixture" >&2; exit 1; }
mkdir -p "$vol/restore"
describe > "$results/environment.txt"
for t in "${targets[@]}"; do
  echo "== $t"
  case $t in
    control) run_control ;; rustic) run_rustic ;; restic) run_restic ;; kopia) run_kopia ;;
    *) echo "unknown target: $t" >&2; exit 2 ;;
  esac
done
# Every step's exit code is in its summary.tsv; a failed one also fails the run.
[ "$failed" = 0 ] || { echo "a step failed; see $results/*/summary.tsv" >&2; exit 1; }
