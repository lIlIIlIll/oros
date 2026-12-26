#!/usr/bin/env bash
# Run under the pinned Linux Daily with the output of src/providers/tls/build_native.sh.
set -euo pipefail
umask 077
if (($# != 2)); then echo "usage: $0 TLS_DELIVERY NEW_DIRECTORY" >&2; exit 2; fi
root=$(cd "$(dirname "$0")/../.." && pwd)
tls=$(realpath -e "$1")
mkdir -- "$2"
out=$(cd "$2" && pwd)
export TMPDIR="$out" TMP="$out" TEMP="$out" PYTHONDONTWRITEBYTECODE=1
cd "$root"
cjc -v > "$out/sdk.txt"
grep -Eq '^Cangjie Compiler: 1\.3\.0(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)? \(cjnative\)$' "$out/sdk.txt"
grep -Fxq 'Target: x86_64-unknown-linux-gnu' "$out/sdk.txt"
[[ $(uname -sm) == 'Linux x86_64' ]]
(cd "$tls" && sha256sum --quiet -c SHA256SUMS)
grep -Fxq 'source=0058686c2ce423c9c416c0597ae84bb30d07ee71271acf58e110f69f802f6478' "$tls/build-inputs.txt"
(cd src/providers/tls/native/aws_lc && cmp <(sha256sum oros_tls_provider.h oros_tls_provider.c) <(tail -2 "$tls/build-inputs.txt"))
mkdir "$out/src" "$out/queue" "$out/provider"
cp "$tls/lib/liboros_tls_awslc.a" "$out/provider/"
(cd "$out/provider" && grep '  lib/liboros_tls_awslc.a$' "$tls/SHA256SUMS" | sed 's|  lib/|  |' | sha256sum -c -)
cp -a --parents src/core/{cjpm.toml,src} src/platforms/linux/{cjpm.toml,src,native,build_native.sh} LICENSE src/providers/tls/{cjpm.toml,src} \
    examples/{resolver,https_loopback}/{cjpm.toml,src} tests/consumer/native/resolver_{retirement,queue}.c \
    tests/consumer/qualification/{resolver_queue,https_partition}_test.cj tests/consumer/interop/*.py "$out/src/"
cd "$out/src"
find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > "$out/inputs.sha256"
bash src/platforms/linux/build_native.sh "$out/native"
flags=(-std=c17 -O2 -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -Isrc/platforms/linux/native)
cc "${flags[@]}" -Dgetaddrinfo=ol_held_lookup -Dfreeaddrinfo=ol_counted_freeaddrinfo \
    -c src/platforms/linux/native/ol_resolver.c -o "$out/queue/lookup.o"
cc "${flags[@]}" -Dol_resolver_submit=ol_real_submit -Dol_resolver_request_stop=ol_real_stop \
    -Dol_resolver_ack=ol_real_ack -Dol_resolver_free=ol_real_free \
    -c src/platforms/linux/native/ol_resolver_request.c -o "$out/queue/record.o"
cc "${flags[@]}" -c tests/consumer/native/resolver_queue.c -o "$out/queue/controller.o"
ar rcsD "$out/queue/liboros_linux_native.a" "$out/native/"{ol_native,ol_stream,ol_process,ol_network}.o \
    "$out/queue/"{lookup,record,controller}.o
cp tests/consumer/qualification/resolver_queue_test.cj examples/resolver/src/
cp tests/consumer/qualification/https_partition_test.cj examples/https_loopback/src/
build_test() {
    (cd "examples/$1" && timeout -k 5s 240s cjpm test -j4 --no-run --target-dir "$out/$1" \
        --no-progress --no-color) > "$out/$1-build.log" 2>&1
}
export OROS_NATIVE_DIR="$out/queue" cjProcessorNum=4
build_test resolver
# Separate processes give each scenario fresh native observation counters.
for test in boundedResolverRejectsOverflowAndRetiresQueuedStops resolverBoundsCoverTheWholeLiveSetNotJustWaiters; do
    timeout -k 2s 30s "$out/resolver/release/unittest_bin/oros_resolver_example" --filter="$test" \
        --timeout-each=20s --no-progress --no-color > "$out/$test.log" 2>&1
    grep -F "[ PASSED ] CASE: $test (" "$out/$test.log"
done
export OROS_NATIVE_DIR="$out/native" OROS_TLS_NATIVE_DIR="$out/provider"
build_test https_loopback
exe="$out/https_loopback/release/unittest_bin/oros_https_loopback_example"
nm "$exe" > "$out/https.symbols"
grep -Eq ' T oros_tls_engine_handshake_step$' "$out/https.symbols"
if grep -Eq ' ol_(retirement_|resolver_test_|queue_wait_)' "$out/https.symbols"; then exit 1; fi
timeout -k 3s 55s python3 tests/consumer/interop/https_partition_interop.py "$exe" > "$out/https.log" 2>&1
grep -F '[ PASSED ] CASE: realTlsPartitionsReuseOnlyTheSelectedAuthenticatedWire (' "$out/https.log"
grep -F 'PASS H1 proxies=2' "$out/https.log"
