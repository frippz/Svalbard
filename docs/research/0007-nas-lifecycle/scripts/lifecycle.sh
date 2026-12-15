#!/bin/bash
# Runs Svalbard's backup and restore lifecycle with restic 0.20.0 or rustic
# 0.12.0 against a repository it creates, and reports each step's PASS or
# FAIL: https://github.com/frippz/Svalbard/issues/7. The README in the parent
# folder records the results.
#
# Run from the repository root:
#   docs/research/0007-nas-lifecycle/scripts/lifecycle.sh [--apply] <command> [args]
#
# Commands:
#   fetch                      download the pinned engines into out/bin
#   dataset                    generate the random test dataset in out/dataset
#   image attach|detach        a disk image mounted at out/mnt/local, the local
#                              stand-in for a mounted NAS share
#   sftpd start|stop           an sshd of your own user on 127.0.0.1, the local
#                              SFTP server; it changes no system setting
#   run <engine> <location>    the whole lifecycle; engine is restic or rustic
#   cleanup <run>              delete the repository of a run in out/state
#   scrub                      replace user, host and home names in the logs
#
# A location is a directory, such as the mount point of a share (a folder
# inside a share is not seen as a mount), or sftp:<host>:<dir>,
# where host is an ~/.ssh/config alias or 127.0.0.1 for the local sshd. run
# creates a new folder svalbard-0007-<engine>-<random> in it, with a marker
# file, and reads and writes nothing else there. cleanup deletes only a
# folder whose marker matches the run's state.
#
# A location outside out/ is a dry run without --apply: it prints the plan
# and touches nothing. With --apply it asks for "yes" first.
#
# On a mounted location the run force-unmounts it twice, to make the
# destination unavailable and show the disconnected-mount risk, and mounts it
# again: the disk image itself, any other mount by asking you to.
#
# State (passwords, keys, run records) lives in out/state, logs in
# out/results; both are gitignored. Optional: SVALBARD_DATASET_MIB (default
# 128), SVALBARD_EXTRA_MIB (data added per interrupted backup, default 512),
# SVALBARD_SFTPD_PORT (default 22722), SVALBARD_KILL_AFTER (seconds before an
# interruption when no pack can be watched, default 3).
set -uo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
out="$here/out"
bin="$out/bin"
data="$out/dataset"
state="$out/state"
results="$out/results"
mib=1048576

apply=false
[ "${1:-}" = --apply ] && { apply=true; shift; }
cmd=${1:-help}
shift || true

die() { echo "lifecycle.sh: $*" >&2; exit 1; }
say() { echo "== $*"; }

# A real engine configuration must never reach the experiment.
for var in $(env | cut -d= -f1 | grep -E '^(RESTIC_|RUSTIC_)'); do unset "$var"; done
export PATH="$bin:$PATH"

# --- engines ---------------------------------------------------------------

fetch() {
  # The versions and SHA-256 values research 0001 pins and checked against
  # each project's own checksum file.
  local gh=https://github.com dl="$out/download"
  mkdir -p "$bin" "$dl"
  get() { # url file sha256
    curl --fail --silent --show-error --location --proto '=https' -o "$dl/$2" "$1/$2" || die "download of $2 failed"
    [ "$(shasum -a 256 "$dl/$2" | cut -d' ' -f1)" = "$3" ] || die "SHA-256 mismatch for $2"
  }
  get "$gh/restic/restic/releases/download/v0.20.0" restic_0.20.0_darwin_arm64.bz2 \
    0962c515acd9fb6937a658e9d8505200f72a6a0c6a2d334c0290b8002377dfb7
  get "$gh/rustic-rs/rustic/releases/download/v0.12.0" rustic-v0.12.0-aarch64-apple-darwin.tar.gz \
    a8f7ddf306bdad9dca7670fba9a009509300190f84fe7fb8efde5997ccd37348
  bunzip2 -c "$dl/restic_0.20.0_darwin_arm64.bz2" >"$bin/restic" && chmod 0755 "$bin/restic"
  tar -xzf "$dl/rustic-v0.12.0-aarch64-apple-darwin.tar.gz" -C "$dl" &&
    install -m 0755 "$(find "$dl" -type f -name rustic -perm -u+x | head -1)" "$bin/rustic"
  restic version && rustic --version
}

# Each engine command runs against the run's repository: RUN_* from its state.
# With EXEC=exec, a background run becomes the engine's own process, so that
# its PID is the engine's and a signal reaches the engine.
e() {
  case $ENGINE in
    restic)
      local opt=()
      [ -n "$SSH_CMD" ] && opt=(-o "sftp.command=$SSH_CMD")
      ${EXEC:-} restic -r "$RUN_URL" --password-file "$RUN_STATE/password" --cache-dir "$RUN_STATE/cache" ${opt[@]+"${opt[@]}"} "$@" ;;
    rustic) PATH=$RUN_PATH XDG_STATE_HOME=$RUN_XDG ${EXEC:-} rustic -P "$RUN_STATE/rustic" "$@" ;;
  esac
}
e_init() { e init; }
e_backup() { e backup "$@"; } # dir; restic and rustic both print the snapshot
e_unlock() { if [ "$ENGINE" = restic ]; then e unlock; else echo "rustic takes no locks"; fi; }
e_check() { e check "$@"; }
e_snapshot_ids() { # oldest first
  case $ENGINE in
    restic) e snapshots --json | jq -r 'sort_by(.time)[].id' ;;
    rustic) e snapshots --json | jq -r '[.[].snapshots[]] | sort_by(.time)[].id' ;;
  esac
}
e_ls() { e ls "$1" | sed 's|^/||'; } # paths without the leading slash
e_restore_dir() { # id absolute-dir target: the directory's contents into target
  case $ENGINE in
    restic) e restore "$1:$2" --target "$3" ;;
    rustic) e restore "$1:$2" "$3" ;;
  esac
}
e_restore_file() { # id absolute-file target-file
  case $ENGINE in
    restic)
      local tmp="$3.restore"
      e restore "$1" --include "$2" --target "$tmp" && mv "$tmp$2" "$3" && rm -rf "$tmp" ;;
    rustic) e restore "$1:$2" "$3" ;;
  esac
}

# --- dataset and manifests --------------------------------------------------

# Random, incompressible data in nested folders: a few large files that
# span packs, many small ones and an empty file.
dataset() {
  local size=${SVALBARD_DATASET_MIB:-128} d i
  rm -rf "$data" && mkdir -p "$data/base"
  head -c $((size / 4 * mib)) /dev/urandom >"$data/base/large-1.bin"
  head -c $((size / 8 * mib)) /dev/urandom >"$data/base/large-2.bin"
  for d in docs photos/2025 photos/2026 music/a music/b; do
    mkdir -p "$data/base/$d"
    for i in $(seq 1 $((size / 2))); do
      head -c $((mib / 4)) /dev/urandom >"$data/base/$d/f$i.bin"
    done
  done
  : >"$data/base/docs/empty.txt"
  echo "first version" >"$data/base/docs/notes.txt"
  say "dataset: $(du -sh "$data/base" | cut -f1) in $data/base"
}

manifest() { # dir: "sha256  ./path" lines, sorted
  (cd "$1" && find . -type f -print0 | sort -z | xargs -0 shasum -a 256)
}

# Compares a restored tree with a manifest and prints every mismatched,
# missing and unexpected file. Returns 1 if any.
verify_tree() { # restored-root manifest
  local got want bad
  got=$(manifest "$1"); want=$(cat "$2")
  bad=$(awk 'NR == FNR { want[$2] = $1; next }
    { seen[$2] = 1
      if (!($2 in want)) print "UNEXPECTED " $2
      else if (want[$2] != $1) print "MISMATCH " $2 }
    END { for (p in want) if (!(p in seen)) print "MISSING " p }' <(echo "$want") <(echo "$got") | sort)
  echo "verified $(echo "$want" | grep -c .) files from the manifest"
  [ -z "$bad" ] && return 0
  echo "$bad"; return 1
}

# --- steps and results -------------------------------------------------------

steps=()
# step <name> <command...>: runs it, records PASS or FAIL.
step() {
  local name=$1; shift
  say "STEP $name"
  if "$@"; then steps+=("PASS  $name"); say "PASS $name"
  else steps+=("FAIL  $name"); say "FAIL $name"; fi
}
# note <name> <outcome>: an observation, neither pass nor fail.
note() { steps+=("INFO  $1: $2"); say "INFO $1: $2"; }

summary() {
  say "SUMMARY $ENGINE on $KIND"
  printf '   %s\n' "${steps[@]}"
  printf '%s\n' "${steps[@]}" | grep -q '^FAIL' && return 1
  return 0
}

# --- locations ---------------------------------------------------------------

is_mounted() { [ "$(stat -f %d "$1")" != "$(stat -f %d "$1/..")" ]; }

under_out() { case $1 in "$out"/*) return 0 ;; *) return 1 ;; esac; }

# Sets KIND (mount, dir or sftp), HOST, DIR and SSH_CMD for a location.
parse_location() {
  SSH_CMD=""; HOST=""
  case $1 in
    sftp:*:*)
      KIND=sftp; HOST=${1#sftp:}; HOST=${HOST%%:*}; DIR=${1#sftp:"$HOST":}
      case $DIR in /*) ;; *) die "the SFTP directory must be absolute" ;; esac
      case $DIR in *..* | *' '*) die "the SFTP directory must have no .. and no spaces" ;; esac
      if [ "$HOST" = 127.0.0.1 ]; then
        [ -f "$state/sshd/sshd.pid" ] || die "start the local SFTP server first: sftpd start"
        SSH_CMD="ssh -F none -p $(cat "$state/sshd/port") -i $state/sshd/client_key -o IdentitiesOnly=yes -o BatchMode=yes -o UserKnownHostsFile=$state/sshd/known_hosts -o StrictHostKeyChecking=accept-new 127.0.0.1 -s sftp"
      fi ;;
    *)
      [ -d "$1" ] || die "$1 is not a directory"
      DIR=$(cd "$1" && pwd -P)
      if is_mounted "$DIR"; then KIND=mount; else KIND=dir; fi ;;
  esac
}

# A file the run wrote into its own folder over SFTP or locally.
put_marker() { # folder
  if [ "$KIND" = sftp ]; then
    printf 'mkdir %s\nput %s %s/svalbard-0007.marker\n' "$1" "$RUN_STATE/marker" "$1" |
      sftp_batch || return 1
  else
    mkdir "$1" && cp "$RUN_STATE/marker" "$1/svalbard-0007.marker"
  fi
}
sftp_batch() {
  if [ "$HOST" = 127.0.0.1 ]; then
    sftp -q -F none -P "$(cat "$state/sshd/port")" -i "$state/sshd/client_key" -o IdentitiesOnly=yes \
      -o UserKnownHostsFile="$state/sshd/known_hosts" -o StrictHostKeyChecking=accept-new -b - 127.0.0.1
  else
    sftp -q -b - "$HOST"
  fi
}

# --- local stand-ins ---------------------------------------------------------

image() {
  local img="$state/image/local.sparseimage" mp="$out/mnt/local"
  case ${1:-} in
    attach)
      mkdir -p "$state/image" "$mp"
      is_mounted "$mp" && die "$mp is already mounted"
      [ -f "$img" ] || hdiutil create -quiet -size 4g -fs APFS -type SPARSE -volname svalbard-0007 "$img" || die "hdiutil create failed"
      diskutil image attach --mountOptions nobrowse --mountPoint "$mp" "$img" >/dev/null || die "attach failed"
      is_mounted "$mp" || die "$mp did not mount"
      # The volume's node, to mount it again after a forced unmount.
      diskutil info "$mp" | awk '/Device Node:/ {print $3}' >"$state/image/device"
      say "mounted at $mp" ;;
    detach)
      local disk
      disk=$(hdiutil info | awk -v img="$img" '$1 == "image-path" { on = ($3 == img) }
        on && $1 ~ /^\/dev\/disk[0-9]+$/ { print $1; exit }')
      [ -n "$disk" ] || die "the image is not attached"
      hdiutil detach -quiet "$disk" || die "detach failed"
      say "detached" ;;
    *) die "image attach|detach" ;;
  esac
}

sftpd() {
  local dir="$state/sshd" port=${SVALBARD_SFTPD_PORT:-22722}
  case ${1:-} in
    start)
      [ -f "$dir/sshd.pid" ] && kill -0 "$(cat "$dir/sshd.pid")" 2>/dev/null && die "already running"
      mkdir -p "$dir" && chmod 0700 "$dir"
      [ -f "$dir/host_key" ] || ssh-keygen -q -t ed25519 -N '' -f "$dir/host_key"
      [ -f "$dir/client_key" ] || ssh-keygen -q -t ed25519 -N '' -f "$dir/client_key"
      cp "$dir/client_key.pub" "$dir/authorized_keys" && echo "$port" >"$dir/port"
      mkdir -p "$dir/bin"
      printf '#!/bin/sh\nexec /usr/bin/ssh -o UserKnownHostsFile=%s/known_hosts "$@"\n' "$dir" >"$dir/bin/ssh"
      chmod 0755 "$dir/bin/ssh"
      cat >"$dir/sshd_config" <<EOF
ListenAddress 127.0.0.1
Port $port
HostKey $dir/host_key
AuthorizedKeysFile $dir/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
PidFile $dir/sshd.pid
Subsystem sftp /usr/libexec/sftp-server
EOF
      /usr/sbin/sshd -f "$dir/sshd_config" -E "$dir/sshd.log" || die "sshd did not start; see $dir/sshd.log"
      sleep 1; say "SFTP on 127.0.0.1:$port; use sftp:127.0.0.1:<absolute dir under out/>" ;;
    stop)
      [ -f "$dir/sshd.pid" ] || die "not running"
      kill "$(cat "$dir/sshd.pid")" && rm -f "$dir/sshd.pid" && say "stopped" ;;
    *) die "sftpd start|stop" ;;
  esac
}

# --- making the destination unavailable --------------------------------------

force_unmount() { diskutil unmount force "$DIR" >/dev/null || umount -f "$DIR"; ! is_mounted "$DIR"; }

# Cuts the destination under the running backup BG_PID: force-unmounts a
# mount, or kills that engine's own SSH connections: restic's ssh child, and
# the master connections rustic starts in the run's RUN_XDG.
cut_destination() {
  case $KIND in
    mount) force_unmount ;;
    sftp)
      local n=0
      pkill -P "$BG_PID" -f '^(/usr/bin/)?ssh ' && n=1
      pkill -u "$(id -u)" -f "^(/usr/bin/)?ssh .*-E $RUN_XDG/" && n=1
      [ $n = 1 ] ;;
    *) return 1 ;;
  esac
}

remount() {
  is_mounted "$DIR" && return 0
  if [ "$DIR" = "$(cd "$out/mnt/local" 2>/dev/null && pwd -P)" ] && [ -f "$state/image/device" ]; then
    diskutil mount -mountPoint "$DIR" "$(cat "$state/image/device")" >/dev/null
  else
    printf 'Mount the share at %s again, then press Enter: ' "$DIR"; read -r _ </dev/tty
  fi
  is_mounted "$DIR"
}

# Waits up to the given seconds for a process; stops it if still running.
wait_for() { # pid seconds
  local waited=0
  while kill -0 "$1" 2>/dev/null && [ $waited -lt $(($2 * 10)) ]; do sleep 0.1; waited=$((waited + 1)); done
  if kill -0 "$1" 2>/dev/null; then
    echo "still running after $2 s; stopping it"; kill -INT "$1"; sleep 5; kill -KILL "$1" 2>/dev/null
  fi
  wait "$1"
}

pack_count() { [ -n "$RUN_REPO" ] || { echo 0; return; }; find "$RUN_REPO/data" -type f 2>/dev/null | wc -l | tr -d ' '; }

# Starts a backup of new random data in the background and returns once it
# is under way: a new pack exists, where the repository is visible here, or
# SVALBARD_KILL_AFTER seconds have passed. Sets BG_PID.
start_backup() { # name
  local before waited=0
  head -c $((${SVALBARD_EXTRA_MIB:-512} * mib)) /dev/urandom >"$RUN_WORK/extra-$1.bin"
  before=$(pack_count)
  EXEC=exec e_backup "$RUN_WORK" >"$RUN_STATE/$1.log" 2>&1 &
  BG_PID=$!
  if [ "$KIND" = sftp ] && [ "$HOST" != 127.0.0.1 ]; then
    sleep "${SVALBARD_KILL_AFTER:-3}"
  else
    while kill -0 "$BG_PID" 2>/dev/null && [ "$(pack_count)" = "$before" ] && [ $waited -lt 600 ]; do
      sleep 0.1; waited=$((waited + 1))
    done
  fi
  kill -0 "$BG_PID" 2>/dev/null || { echo "the backup ended before it could be interrupted"; return 1; }
}

# The repository recovers: check, unlock, check, a new backup, check.
recover() { # name
  e_check; note "$1: check before unlock" "exit $?"
  e_unlock; e_check || return 1
  e_backup "$RUN_WORK" || return 1
  e_check
}

# --- the lifecycle -------------------------------------------------------------

new_run() { # engine location
  ENGINE=$1
  case $ENGINE in restic | rustic) ;; *) die "engine must be restic or rustic" ;; esac
  [ -x "$bin/$ENGINE" ] || die "$ENGINE is not in out/bin; run fetch"
  command -v jq >/dev/null || die "jq is not on PATH"
  [ -d "$data/base" ] || die "no dataset; run dataset"
  parse_location "$2"
  local id; id=$(openssl rand -hex 4)
  RUN=$ENGINE-$KIND-$id
  RUN_NAME=svalbard-0007-$ENGINE-$id
  RUN_REPO=$DIR/$RUN_NAME
  RUN_URL=$RUN_REPO
  [ "$KIND" = sftp ] && RUN_URL=sftp:$HOST:$RUN_REPO
  # The local SFTP repository is a local folder too: watch and clean it here.
  [ "$KIND" = sftp ] && [ "$HOST" != 127.0.0.1 ] && RUN_REPO=""
  RUN_STATE=$state/runs/$RUN
  # rustic's SFTP backend keeps SSH sockets here; a path in out/ is too long.
  RUN_XDG=/tmp/svalbard-0007-$id
  RUN_PATH=$PATH
  # rustic runs ssh from PATH with options of its own. For the local server
  # a wrapper keeps the host key out of ~/.ssh/known_hosts.
  [ "$KIND" = sftp ] && [ "$HOST" = 127.0.0.1 ] && RUN_PATH=$state/sshd/bin:$PATH
  RUN_WORK=$out/work/$RUN
}

plan() {
  say "Run $RUN: $ENGINE against $KIND location $DIR"
  echo "   creates $DIR/$RUN_NAME and writes only there"
  echo "   backs up a copy of $data/base twice, plus up to $((3 * ${SVALBARD_EXTRA_MIB:-512})) MiB of new random data"
  [ "$KIND" = mount ] && echo "   force-unmounts $DIR twice during a backup, and mounts it again"
  [ "$KIND" = dir ] && echo "   skips the unavailable-destination and mount-guard steps: $DIR is not a mount point; give the mount point itself to run them"
  [ "$KIND" = sftp ] && echo "   kills your ssh connections to $HOST once during a backup"
  echo "   leaves the repository in place; delete it with: lifecycle.sh cleanup $RUN"
}

run() { # engine location
  [ $# = 2 ] || die "run <engine> <location>"
  new_run "$1" "$2"
  local local_run=false
  if [ "$KIND" = sftp ]; then [ "$HOST" = 127.0.0.1 ] && under_out "$DIR" && local_run=true
  else under_out "$DIR" && local_run=true; fi
  plan
  if ! $local_run; then
    $apply || { say "Dry run: nothing is written. Add --apply to run it."; return 0; }
    printf 'Type yes to write to %s: ' "$DIR"; read -r answer </dev/tty
    [ "$answer" = yes ] || die "not confirmed"
  fi
  [ "$KIND" = mount ] && ! is_mounted "$DIR" && die "$DIR is not mounted"
  mkdir -p "$results" "$RUN_STATE" "$RUN_XDG" && chmod 0700 "$RUN_STATE"
  exec > >(tee -a "$results/$(date -u +%Y%m%dT%H%M%SZ)-$RUN.log") 2>&1
  say "$(date -u +%FT%TZ) $RUN, $($ENGINE version 2>/dev/null || $ENGINE --version), macOS $(sw_vers -productVersion)"
  openssl rand -base64 32 >"$RUN_STATE/password" && chmod 0600 "$RUN_STATE/password"
  openssl rand -hex 16 >"$RUN_STATE/marker"
  printf 'ENGINE=%q\nKIND=%q\nHOST=%q\nDIR=%q\nRUN_NAME=%q\n' "$ENGINE" "$KIND" "$HOST" "$DIR" "$RUN_NAME" >"$RUN_STATE/run.env"
  [ "$ENGINE" = rustic ] && rustic_profile
  rm -rf "$RUN_WORK" && mkdir -p "$RUN_WORK" && cp -R "$data/base/." "$RUN_WORK/"

  step "create the repository" create_repo
  step "first backup" backup_one 1
  step "modify, add and delete files, second backup" second_backup
  step "browse both snapshots" browse
  step "restore single files" restore_files
  step "restore whole directories, every checksum" restore_dirs
  step "check after the restores" e_check
  step "interrupted backup: SIGKILL, then recovery" interrupted
  if [ "$KIND" = dir ]; then
    note "unavailable destination" "not tested: $DIR is no mount or SFTP location"
  else
    step "unavailable destination during a backup, then recovery" unavailable
  fi
  [ "$KIND" = mount ] && step "disconnected mount: risk and guards" mount_guards
  step "check --read-data" e_check --read-data
  if [ "$ENGINE" = rustic ] && [ "$KIND" = sftp ]; then stop_masters; else rm -rf "$RUN_XDG"; fi
  summary
}

# rustic's SFTP backend leaves an SSH master connection running after each
# command, with a folder holding its socket and log in XDG_STATE_HOME, which
# e() sets to RUN_XDG. Stops the masters and deletes the folders.
stop_masters() {
  local n
  n=$(pgrep -u "$(id -u)" -f "^(/usr/bin/)?ssh .*-E $RUN_XDG/" | wc -l | tr -d ' ')
  pkill -u "$(id -u)" -f "^(/usr/bin/)?ssh .*-E $RUN_XDG/"
  note "SSH master connections left running" "$n, now stopped"
  rm -rf "$RUN_XDG"
}

rustic_profile() {
  local f="$RUN_STATE/rustic.toml"
  {
    echo "[repository]"
    if [ "$KIND" = sftp ]; then echo 'repository = "opendal:sftp"'; else echo "repository = \"$RUN_REPO\""; fi
    echo "password-file = \"$RUN_STATE/password\""
    echo "cache-dir = \"$RUN_STATE/cache\""
    if [ "$KIND" = sftp ]; then
      echo "[repository.options]"
      echo "root = \"${RUN_URL#sftp:"$HOST":}\""
      if [ "$HOST" = 127.0.0.1 ]; then
        echo "endpoint = \"ssh://127.0.0.1:$(cat "$state/sshd/port")\""
        echo "user = \"$(id -un)\""
        echo "key = \"$state/sshd/client_key\""
        echo 'known_hosts_strategy = "accept"'
      else
        echo "endpoint = \"ssh://$HOST\""
      fi
    fi
  } >"$f"
}

create_repo() {
  put_marker "${RUN_URL#sftp:"$HOST":}" || return 1
  e_init
}

backup_one() { # n
  manifest "$RUN_WORK" >"$RUN_STATE/manifest-$1" && e_backup "$RUN_WORK"
}

second_backup() {
  echo "second version" >>"$RUN_WORK/docs/notes.txt"
  head -c $((mib / 4)) /dev/urandom >"$RUN_WORK/photos/2025/f1.bin"
  rm -rf "$RUN_WORK/music/b" "$RUN_WORK/docs/f1.bin"
  mkdir -p "$RUN_WORK/new" && head -c $((3 * mib)) /dev/urandom >"$RUN_WORK/new/added.bin"
  backup_one 2
}

browse() {
  local ids n=0 id bad=0
  ids=$(e_snapshot_ids) || return 1
  echo "snapshots: $ids" | tr '\n' ' '; echo
  [ "$(echo "$ids" | wc -l | tr -d ' ')" = 2 ] || { echo "expected 2 snapshots"; return 1; }
  for id in $ids; do
    n=$((n + 1))
    e_ls "$id" >"$RUN_STATE/ls-$n" || return 1
    # Every file of the manifest is listed, and nothing else in the work folder.
    local want got
    want=$(sed "s|^[0-9a-f]*  \./|${RUN_WORK#/}/|" "$RUN_STATE/manifest-$n" | sort)
    got=$(sed "s|/$||" "$RUN_STATE/ls-$n" | grep "^${RUN_WORK#/}/" | sort)
    comm -23 <(echo "$want") <(echo "$got") | sed 's/^/NOT LISTED /' | grep . && bad=1
    echo "snapshot $n lists all $(echo "$want" | wc -l | tr -d ' ') files"
  done
  echo "$ids" >"$RUN_STATE/snapshots"
  [ $bad = 0 ]
}

snap() { sed -n "${1}p" "$RUN_STATE/snapshots"; }

restore_files() {
  local t="$RUN_STATE/restore-files" bad=0 n f
  rm -rf "$t" && mkdir -p "$t"
  # notes.txt changed between the snapshots, f1.bin was deleted after the first.
  for n in 1 2; do
    for f in docs/notes.txt photos/2025/f1.bin; do
      e_restore_file "$(snap $n)" "$RUN_WORK/$f" "$t/$n-${f//\//_}" || { bad=1; continue; }
      [ "$(shasum -a 256 <"$t/$n-${f//\//_}" | cut -d' ' -f1)" = "$(grep " ./$f$" "$RUN_STATE/manifest-$n" | cut -d' ' -f1)" ] &&
        echo "snapshot $n $f matches" || { echo "MISMATCH snapshot $n $f"; bad=1; }
    done
  done
  e_restore_file "$(snap 1)" "$RUN_WORK/docs/f1.bin" "$t/deleted" &&
    [ "$(shasum -a 256 <"$t/deleted" | cut -d' ' -f1)" = "$(grep ' ./docs/f1.bin$' "$RUN_STATE/manifest-1" | cut -d' ' -f1)" ] &&
    echo "the file deleted after snapshot 1 restores from it" || { echo "MISMATCH deleted file"; bad=1; }
  [ $bad = 0 ]
}

restore_dirs() {
  local t="$RUN_STATE/restore-dirs" bad=0 n
  rm -rf "$t"
  for n in 1 2; do
    mkdir -p "$t/$n"
    e_restore_dir "$(snap $n)" "$RUN_WORK" "$t/$n" || { bad=1; continue; }
    verify_tree "$t/$n" "$RUN_STATE/manifest-$n" || bad=1
  done
  # One subfolder: music/ of snapshot 1, which still had music/b.
  mkdir -p "$t/music"
  e_restore_dir "$(snap 1)" "$RUN_WORK/music" "$t/music" &&
    verify_tree "$t/music" <(grep ' ./music/' "$RUN_STATE/manifest-1" | sed 's|  ./music/|  ./|') || bad=1
  [ $bad = 0 ]
}

interrupted() {
  local before after
  before=$(e_snapshot_ids) || return 1
  start_backup interrupted || return 1
  kill -KILL "$BG_PID"; wait "$BG_PID"; echo "backup killed, exit $?"
  after=$(e_snapshot_ids) || return 1
  [ "$after" = "$before" ] ||
    { echo "the backup saved its snapshot before the kill; raise SVALBARD_EXTRA_MIB"; return 1; }
  recover interrupted
}

unavailable() {
  start_backup unavailable || return 1
  cut_destination || { echo "could not cut the destination"; return 1; }
  say "destination cut at $(date -u +%T)"
  wait_for "$BG_PID" 300; local rc=$?
  tail -5 "$RUN_STATE/unavailable.log"
  note "unavailable destination: the backup" "exit $rc"
  if [ "$KIND" = mount ]; then strays; clear_strays; remount || return 1; fi
  recover unavailable
}

# What a backup wrote into the empty mount point after the unmount.
strays() {
  is_mounted "$DIR" && return 0
  local found; found=$(find "$DIR" -mindepth 1 2>/dev/null)
  if [ -n "$found" ]; then
    note "written into the empty mount point" "$(echo "$found" | wc -l | tr -d ' ') entries, $(du -sk "$DIR" | cut -f1) KiB"
    echo "$found" | sed "s|^$DIR/||" | head -20
  else
    note "written into the empty mount point" "nothing"
  fi
}
# Deletes the stray copy of the run's folder, only while unmounted.
clear_strays() {
  is_mounted "$DIR" && return 0
  [ -e "$DIR/$RUN_NAME" ] && rm -rf "${DIR:?}/$RUN_NAME" && echo "deleted the stray $DIR/$RUN_NAME"
  [ -z "$(find "$DIR" -mindepth 1 2>/dev/null)" ] || note "other entries in the mount point" "left in place"
}

# The disconnected-mount scenario: with the share unmounted, what each guard
# sees and what the engine does alone, then a backup cut mid-way with the
# mount point made read-only underneath.
mount_guards() {
  local mode bad=0 rc
  force_unmount || { echo "could not unmount $DIR"; return 1; }
  say "unmounted; the mount point is an empty local folder"
  if is_mounted "$DIR"; then note "guard: mount check" "MISSED the unmount"; bad=1
  else note "guard: mount check" "detects it: $DIR has its parent's device"; fi
  if [ -f "$DIR/$RUN_NAME/svalbard-0007.marker" ]; then note "guard: marker file" "MISSED the unmount"; bad=1
  else note "guard: marker file" "detects it: the marker is missing"; fi
  e_backup "$RUN_WORK" >"$RUN_STATE/no-guard.log" 2>&1; rc=$?
  tail -3 "$RUN_STATE/no-guard.log"
  note "no guard: backup into the empty mount point" "exit $rc"
  strays; clear_strays
  # Guard: a mount point with no write permission underneath the mount.
  mode=$(stat -f %Lp "$DIR") && chmod a-w "$DIR" ||
    { echo "could not make the mount point $DIR read-only"; return 1; }
  remount || { chmod "$mode" "$DIR"; return 1; }
  start_backup read-only || bad=1
  if ! force_unmount; then
    echo "could not unmount $DIR; the read-only guard is untested"
    echo "ACTION: once $DIR is unmounted, restore its mode with: chmod $mode $DIR"
    wait_for "$BG_PID" 300; return 1
  fi
  wait_for "$BG_PID" 300; rc=$?
  tail -3 "$RUN_STATE/read-only.log"
  note "guard: read-only mount point, backup cut mid-way" "exit $rc"
  if [ -n "$(find "$DIR" -mindepth 1 2>/dev/null)" ]; then
    note "guard: read-only mount point" "MISSED: entries were written"; strays; bad=1
  else
    note "guard: read-only mount point" "nothing was written into the mount point"
  fi
  clear_strays
  is_mounted "$DIR" || chmod "$mode" "$DIR" || { echo "could not restore the mode of $DIR"; bad=1; }
  remount || return 1
  recover read-only || bad=1
  [ $bad = 0 ]
}

# --- cleanup and scrub -----------------------------------------------------------

cleanup() { # run
  local rs="$state/runs/${1:-}"
  [ -f "$rs/run.env" ] || die "no run ${1:-} in $state/runs"
  # shellcheck source=/dev/null
  . "$rs/run.env"
  case $RUN_NAME in svalbard-0007-*) ;; *) die "refusing unexpected folder $RUN_NAME" ;; esac
  if [ "$KIND" = sftp ] && [ "$HOST" != 127.0.0.1 ]; then
    die "delete $DIR/$RUN_NAME through a mount of the same share: no SFTP deletion is scripted"
  fi
  local target="$DIR/$RUN_NAME"
  [ "$KIND" = mount ] && ! is_mounted "$DIR" && die "$DIR is not mounted"
  [ "$(cat "$target/svalbard-0007.marker" 2>/dev/null)" = "$(cat "$rs/marker")" ] ||
    die "$target has no marker of run $1; left untouched"
  rm -rf "$target" && [ ! -e "$target" ] || die "could not delete $target"
  rm -rf "$out/work/$1"
  say "deleted $target"
}

scrub() {
  [ -d "$results" ] || return 0
  find "$results" -type f -name '*.log' -print0 | S_HOME=$HOME S_HOST=$(hostname) S_SHORT=$(hostname -s) \
    S_USER=$(id -un) xargs -0 perl -pi -e '
      for my $v (["S_HOME", "<home>"], ["S_HOST", "<host>"], ["S_SHORT", "<host>"], ["S_USER", "<user>"]) {
        my $s = $ENV{$v->[0]}; s/\Q$s\E/$v->[1]/g if length $s;
      }'
}

case $cmd in
  fetch | dataset | scrub) "$cmd" ;;
  image | sftpd | run | cleanup) "$cmd" "$@" ;;
  *) sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
