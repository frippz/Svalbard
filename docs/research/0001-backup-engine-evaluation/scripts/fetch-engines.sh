#!/bin/bash
# Downloads the pinned macOS arm64 release of each engine into the
# gitignored out/bin directory and refuses any archive whose SHA-256 differs
# from the value pinned here. The pinned values were cross-checked against
# each project's own checksum file (rustic .sha256, restic SHA256SUMS, kopia
# checksums.txt), which this script also downloads and compares.
#
# Run from the repository root:
#   docs/research/0001-backup-engine-evaluation/scripts/fetch-engines.sh
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
bin="$here/out/bin"
dl="$here/out/download"
mkdir -p "$bin" "$dl"

fetch() { # url file
  curl --fail --silent --show-error --location --proto '=https' -o "$dl/$2" "$1"
}

verify() { # file pinned-sha256 published-checksum-file
  local actual
  actual=$(shasum -a 256 "$dl/$1" | cut -d' ' -f1)
  [ "$actual" = "$2" ] || { echo "SHA-256 mismatch for $1: $actual" >&2; exit 1; }
  grep -q "$2" "$dl/$3" || { echo "$1: pinned hash not in $3" >&2; exit 1; }
  echo "verified $1 $actual"
}

gh_dl=https://github.com
rustic=rustic-v0.12.0-aarch64-apple-darwin.tar.gz
fetch "$gh_dl/rustic-rs/rustic/releases/download/v0.12.0/$rustic" "$rustic"
fetch "$gh_dl/rustic-rs/rustic/releases/download/v0.12.0/$rustic.sha256" rustic.sha256
verify "$rustic" a8f7ddf306bdad9dca7670fba9a009509300190f84fe7fb8efde5997ccd37348 rustic.sha256

restic=restic_0.20.0_darwin_arm64.bz2
fetch "$gh_dl/restic/restic/releases/download/v0.20.0/$restic" "$restic"
fetch "$gh_dl/restic/restic/releases/download/v0.20.0/SHA256SUMS" restic.SHA256SUMS
verify "$restic" 0962c515acd9fb6937a658e9d8505200f72a6a0c6a2d334c0290b8002377dfb7 restic.SHA256SUMS

kopia=kopia-0.23.1-macOS-arm64.tar.gz
fetch "$gh_dl/kopia/kopia/releases/download/v0.23.1/$kopia" "$kopia"
fetch "$gh_dl/kopia/kopia/releases/download/v0.23.1/checksums.txt" kopia.checksums.txt
verify "$kopia" 19e6ed637221f4dfd46a46e978ec4c509c386b522d746db2cd6762b217478111 kopia.checksums.txt

tar -xzf "$dl/$rustic" -C "$dl"
install -m 0755 "$(find "$dl" -type f -name rustic -perm -u+x | head -1)" "$bin/rustic"
bunzip2 -c "$dl/$restic" > "$bin/restic" && chmod 0755 "$bin/restic"
tar -xzf "$dl/$kopia" -C "$dl"
install -m 0755 "$(find "$dl" -type f -name kopia -perm -u+x | head -1)" "$bin/kopia"

"$bin/rustic" --version
"$bin/restic" version
"$bin/kopia" --version
