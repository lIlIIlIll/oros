#!/usr/bin/env bash
# Source-bound qualification; only the copied package links the native test witnesses.
set -euo pipefail
ulimit -c 0
if (($# != 1)); then
    printf 'Usage: bash %s <new-output-directory>\n' "$0" >&2
    exit 2
fi
module=$(cd -- "$(dirname -- "$0")" && pwd)
root=$(cd -- "$module/../.." && pwd)
mkdir -m 700 -- "$1"
work=$(cd -- "$1" && pwd)
staged="$work/linux/oros_linux_http_files"
mkdir -p -m 700 "$staged" "$work/core" "$work/witness" "$work/tmp"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp"
cp -a -- "$root/core/src" "$root/core/cjpm.toml" "$work/core/"
cp -a -- "$root/linux/src" "$root/linux/cjpm.toml" "$work/linux/"
cp -a -- "$module/src" "$staged/"
cp -- "$root/consumer/qualification/http_files_upload_qualification.cj" "$work/linux/src/rooted_upload_qualification.cj"
cp -- "$root/consumer/qualification/http_files_upload_lifecycle_test.cj" "$staged/src/"
bash "$module/build_native.sh" "$work/archive"
bash "$root/linux/build_native.sh" "$work/provider"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -I "$module/native" \
    -c "$root/consumer/native/http_files_upload_lifecycle.c" -o "$work/witness/witness.o"
ar rcsD "$work/witness/liboros_upload_witness.a" "$work/witness/witness.o"
wraps='--wrap=oros_http_files_upload_write --wrap=oros_http_files_upload_prepare'
wraps+=' --wrap=oros_http_files_upload_publish --wrap=oros_http_files_upload_abort --wrap=oros_http_files_upload_begin'
awk -v flags="-loros_upload_witness -loros_http_files_native -loros_linux_native -lpthread $wraps" '
    /^  link-option = / { print "  link-option = \"" flags "\""; found++; next }
    { print }
    END { if (found != 1) exit 1 }
' "$module/cjpm.toml" > "$staged/cjpm.toml"
export LIBRARY_PATH="$work/witness:$work/archive:$work/provider${LIBRARY_PATH:+:$LIBRARY_PATH}"
# Daily's standalone test path needs the selected dependency closure staged
# before collecting its tests; in particular the bridge imports oros.http.
(cd -- "$staged" && cjpm build -i -j1 --target-dir "$work/target") \
    > "$work/selected-build.log" 2>&1 || { grep -E -A6 '^error:|^Error:|No space' "$work/selected-build.log" >&2; exit 1; }
(cd -- "$staged" && cjpm test -j1 --target-dir "$work/target" --no-run --no-progress --no-color) \
    > "$work/build.log" 2>&1 || { grep -E -A6 '^error:|^Error:|No space' "$work/build.log" >&2; exit 1; }
filters=stagedUploadAbortWaitsForExactlyOneNativeOwner,stagedUploadChecksStopAfterDurabilityBeforePublication
filters+=,rootFencePrecedesCloseDispatchAndStageClockCallbacks,downloadPreservesClockRegistrationFailureWithoutLookup
filters+=,downloadWakeRetirementCannotJoinItsDispatcher
timeout -k 2s 35s "$work/target/release/unittest_bin/oros_linux_http_files" \
    --filter="$filters" --timeout-each=28s --no-progress --no-color | tee "$work/test.log"
grep -Fxq 'PASS optional native upload write, success/conflict publication and joined abort' "$work/test.log"
grep -Fxq 'PASS optional upload checks cancellation and deadline after real durability' "$work/test.log"
grep -Fxq 'PASS rooted file checks callbacks before leases and seals before native close dispatch' "$work/test.log"
grep -Fxq 'PASS download clock registration preserves exception identity with zero lookup' "$work/test.log"
grep -Fxq 'PASS download dispatcher rejects reentrant joined root close before side effects' "$work/test.log"
