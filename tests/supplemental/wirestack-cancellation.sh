#!/usr/bin/env bash
# Qualification only. Samples include the release of the native barrier;
# they are not production latency measurements or Wirestack performance gates.
set -euo pipefail
umask 077
if (($# != 1)); then echo "usage: $0 NEW_DIRECTORY" >&2; exit 2; fi
root=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -- "$1"
out=$(cd "$1" && pwd)
export TMPDIR="$out" TMP="$out" TEMP="$out" OROS_NATIVE_DIR="$out/qualified"
cd "$root"
cjc -v > "$out/sdk.txt"
grep -Fx 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' "$out/sdk.txt"
grep -Fx 'Target: x86_64-unknown-linux-gnu' "$out/sdk.txt"
mkdir "$out/src" "$out/qualified"
cp -a --parents src/core/{cjpm.toml,src} src/platforms/linux/{cjpm.toml,src,native,build_native.sh} LICENSE \
    examples/resolver/{cjpm.toml,src/main.cj} tests/consumer/qualification/cancellation_profile_test.cj \
    tests/supplemental/wirestack-cancellation.sh "$out/src/"
cd "$out/src"
find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > "$out/inputs.sha256"
bash src/platforms/linux/build_native.sh "$out/native"
cc -std=c17 -O2 -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -c src/platforms/linux/native/ol_stream.c -o "$out/qualified/ol_stream.o"
ar rcsD "$out/qualified/liboros_linux_native.a" "$out/native/"{ol_native,ol_process,ol_resolver,ol_network}.o \
    "$out/qualified/ol_stream.o"
cp tests/consumer/qualification/cancellation_profile_test.cj examples/resolver/src/
cd examples/resolver
timeout -k 5s 240s cjpm test -j3 --target-dir "$out/target" --no-run --no-progress --no-color > "$out/build.log" 2>&1
exe="$out/target/release/unittest_bin/oros_resolver_example"
export OROS_CANCEL_ROUNDS=20
for name in cancelledReadJoinsBothTasksAndRetiresEveryPair blockedWriteRetiresOnlyItsAcceptedPrefix; do
    timeout -k 3s 90s "$exe" --filter="$name" --no-progress --no-color --timeout-each=75s > "$out/$name.log" 2>&1
    grep -F "[ PASSED ] CASE: $name (" "$out/$name.log"
    grep -Eq '^\s*OROS_RETIRED pairs=21 joined=42 outstanding=0$' "$out/$name.log"
done
