#!/usr/bin/env bash
# Reuse the queue qualification controller; no hooks enter a production archive.
set -euo pipefail
umask 077
if (($# != 1)); then echo "usage: $0 NEW_DIRECTORY" >&2; exit 2; fi
root=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -- "$1"
out=$(cd "$1" && pwd)
export TMPDIR="$out" TMP="$out" TEMP="$out" OROS_NATIVE_DIR="$out/queue" cjProcessorNum=4
cd "$root"
cjc -v > "$out/sdk.txt"
grep -Fx 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' "$out/sdk.txt"
grep -Fx 'Target: x86_64-unknown-linux-gnu' "$out/sdk.txt"
mkdir "$out/src" "$out/queue"
cp -a --parents src/core/{cjpm.toml,src} src/platforms/linux/{cjpm.toml,src,native,build_native.sh} LICENSE \
    examples/resolver/{cjpm.toml,src/main.cj} tests/consumer/native/resolver_{retirement,queue,observation}.c \
    tests/consumer/qualification/resolver_{queue,observation}_test.cj tests/supplemental/wirestack-resolver-observation.sh "$out/src/"
cd "$out/src"
find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > "$out/inputs.sha256"
bash src/platforms/linux/build_native.sh "$out/native"
flags=(-std=c17 -O2 -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -Isrc/platforms/linux/native)
cc "${flags[@]}" -Dgetaddrinfo=ol_held_lookup -Dfreeaddrinfo=ol_counted_freeaddrinfo \
    -Dol_resolver_stop=ol_observed_real_stop -c src/platforms/linux/native/ol_resolver.c -o "$out/queue/lookup.o"
cc "${flags[@]}" -Dol_resolver_submit=ol_real_submit -Dol_resolver_request_stop=ol_real_stop \
    -Dol_resolver_ack=ol_real_ack -Dol_resolver_free=ol_real_free \
    -Dol_resolver_result_address=ol_real_result_address \
    -c src/platforms/linux/native/ol_resolver_request.c -o "$out/queue/record.o"
cc "${flags[@]}" -c tests/consumer/native/resolver_observation.c -o "$out/queue/controller.o"
ar rcsD "$out/queue/liboros_linux_native.a" "$out/native/"{ol_native,ol_stream,ol_process,ol_network}.o \
    "$out/queue/"{lookup,record,controller}.o
cp tests/consumer/qualification/resolver_{queue,observation}_test.cj examples/resolver/src/
cd examples/resolver
timeout -k 5s 240s cjpm test -j4 --no-run --target-dir "$out/target" --no-progress --no-color > "$out/build.log" 2>&1
exe="$out/target/release/unittest_bin/oros_resolver_example"
for name in boundedResolverRejectsOverflowAndRetiresQueuedStops resolverBoundsCoverTheWholeLiveSetNotJustWaiters \
    corruptNativeFamilyFailsClosedAndReleasesTheOnlyLookupSlot negativeResolverCountsAndInvalidLimitsCannotCreateDiagnostics \
    localhostRetiresOneListAndOneRecordBeforeRepeatedShutdown managedHeartbeatRunsWhileEightLookupsAreOutstanding \
    cancelledPairRemainsChargedUntilTheWorkerReturns shutdownCannotFreezeAnOutstandingCancelledLookup \
    staticFamilyFilterAndPreCancellationUseNoNativeLookups; do
    timeout -k 2s 30s "$exe" --filter="$name" --timeout-each=20s --no-progress --no-color > "$out/$name.log" 2>&1
    [[ $(grep -Fc "[ PASSED ] CASE: $name (" "$out/$name.log") == 1 ]]
    printf 'PASS %s\n' "$name"
done
