#!/usr/bin/env bash
# Independent consumer trial for one Oros delivery.
#
# Usage: bash tests/trial/run.sh <delivery-dir> <tar> <new-work-dir> <trusted-delivery-manifest-sha256>
#
# The platform tools bind the bytes: `sha256sum` checks the archive, its
# extraction and the delivery manifest; `tar` extracts. The Cangjie programs
# then decide what the retained tables mean, in two lanes that differ only in
# how a file is opened: `std.fs` (pure) and the extracted `oros_linux`
# provider (backend). Both lanes are built against the extracted archive, never
# against this checkout.
set -euo pipefail

if (($# != 4)) || [[ ! $4 =~ ^[0-9a-f]{64}$ ]]; then
    printf 'Usage: bash %s <delivery-dir> <tar> <new-work-dir> <trusted-delivery-manifest-sha256>\n' "$0" >&2
    exit 2
fi
delivery=$(cd -- "$1" && pwd)
tarfile=$(cd -- "$(dirname -- "$2")" && pwd)/$(basename -- "$2")
work=$3
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
trial_root="$root/tests/trial"

if [[ ! -f $tarfile ]]; then printf 'trial: no archive at %s\n' "$tarfile" >&2; exit 2; fi
if [[ -e $work ]]; then printf 'trial: work directory exists: %s\n' "$work" >&2; exit 2; fi
mkdir -m 700 -- "$work"
work=$(cd -- "$work" && pwd -P)
extract=$work/extract
mkdir -- "$extract"
build=$work/build

step() { printf 'trial: %s\n' "$1"; }

# 1. The archive's bytes are the ones the delivery manifest declares.
step "verifying archive digest"
(cd -- "$delivery"
    printf '%s  DELIVERY-SHA256SUMS\n' "$4" | sha256sum --check --strict --status
    sha256sum --check --strict --quiet DELIVERY-SHA256SUMS)
expected=$(awk '$2 == "oros-linux-x86_64-daily.tar" { print $1 }' "$delivery/DELIVERY-SHA256SUMS")
if [[ -z $expected ]]; then printf 'trial: DELIVERY-SHA256SUMS does not list the archive\n' >&2; exit 1; fi
printf '%s  %s\n' "$expected" "$tarfile" | sha256sum --check --strict --status || {
    printf 'trial: archive digest differs from the delivery manifest\n' >&2; exit 1; }

# 2. Extraction is checked against the archive's own manifest.
step "extracting and checking the archive manifest"
tar --extract --file "$tarfile" --directory "$extract"
(cd "$extract" && sha256sum --check --strict --quiet SHA256SUMS)

# Stage only the application sources. Neither a checkout lockfile nor a prior CJPM target is an install input.
for pkg in pure backend trialcore; do
    mkdir -p -- "$work/app/$pkg"
    cp -R -- "$trial_root/$pkg/cjpm.toml" "$trial_root/$pkg/src" "$work/app/$pkg/"
done
step "building the pure lane from the extracted archive"
(cd "$work/app/pure" && OROS_TRIAL_ROOT=$extract cjpm build --target-dir "$build/pure") > "$work/pure-build.log" 2>&1
step "building the backend lane from the extracted archive"
(cd "$work/app/backend" && OROS_TRIAL_ROOT=$extract cjpm build --target-dir "$build/backend") > "$work/backend-build.log" 2>&1
# A checkout path in the build log would mean the wrong sources were used.
if grep -Fq -e "$root/src/core/" -e "$root/src/platforms/linux/" "$work/pure-build.log" "$work/backend-build.log"; then
    printf 'trial: a lane compiled files from the checkout, not the archive\n' >&2
    exit 1
fi

pure=$build/pure/release/bin/main
backend=$build/backend/release/bin/main

# 4. Refusals: each entry point must reject and report its own status.
step "checking refusal paths"
expect_status() {
    local want=$1; shift
    local got=0
    "$@" > "$work/refusal.out" 2>&1 || got=$?
    if [[ $got -ne $want ]]; then
        printf 'trial: expected status %d, got %d: %s\n' "$want" "$got" "$*" >&2
        cat "$work/refusal.out" >&2
        exit 1
    fi
}
expect_status 2 "$pure" --release "$delivery"
expect_status 2 "$pure" --release "$delivery" --bundle "$delivery/signoff" --extract "$extract"
expect_status 2 "$backend" --unknown-option x
expect_status 3 "$pure" --release "$delivery" --bundle "$work/absent-bundle" --extract "$extract" \
    --archive "$tarfile"
grep -Fq -- "$work/absent-bundle" "$work/refusal.out"
expect_status 3 "$backend" --release "$delivery" --bundle "$delivery/signoff" --extract "$work/absent" \
    --archive "$tarfile"
grep -Fq -- "$work/absent" "$work/refusal.out"
expect_status 3 "$backend" --release "$delivery" --bundle "$delivery/signoff" --extract "$extract" \
    --archive "$work/missing-archive.tar"
grep -Fq -- "$work/missing-archive.tar" "$work/refusal.out"
grep -Fq 'transferred=0 native=2 ' "$work/refusal.out"

# 5. A structurally damaged table must be a data failure, not a crash.
step "checking a tampered table is refused"
mkdir -- "$work/tampered"
cp -a -- "$delivery/signoff" "$work/tampered/signoff"
printf 'X\tdup\tdup\tdup\n' >> "$work/tampered/signoff/scope.txt"
expect_status 4 "$pure" --release "$delivery" --bundle "$work/tampered/signoff" --extract "$extract" \
    --archive "$tarfile"
grep -Fq 'scope.txt does not name the same IDs' "$work/refusal.out"
expect_status 4 "$backend" --release "$delivery" --bundle "$work/tampered/signoff" --extract "$extract" \
    --archive "$tarfile"
grep -Fq 'scope.txt does not name the same IDs' "$work/refusal.out"

step "checking equivalent and changed numeric spellings under recomputed digests"
python3 -B "$trial_root/receipt_cases.py" "$delivery" "$work" "$tarfile" "$extract" "$pure" "$backend"

# Check both lanes against the receipt, not only against each other. Keep wall times separate from the package's microbenchmarks.
step "reconciling both consumers and measuring the receiving workload"
python3 -B "$trial_root/receive.py" "$delivery" "$work" "$tarfile"
printf 'trial: PASS files=%s archive=%s\n' "$(find "$extract" -type f | wc -l)" "$expected"
