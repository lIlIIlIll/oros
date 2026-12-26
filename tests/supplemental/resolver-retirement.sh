#!/usr/bin/env bash
# Run in the pinned Daily environment with a new disk-backed output directory.
set -euo pipefail
umask 077
if (($# != 1)); then echo "usage: $0 NEW_DIRECTORY" >&2; exit 2; fi
root=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -- "$1"
out=$(cd "$1" && pwd)
export TMPDIR="$out" TMP="$out" TEMP="$out" OROS_NATIVE_DIR="$out/native"
cd "$root"
cjc -v > "$out/sdk.txt"
grep -Fx 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' "$out/sdk.txt"
grep -Fx 'Target: x86_64-unknown-linux-gnu' "$out/sdk.txt"
mkdir -p "$out/src/examples/resolver/src" "$out/native"
cp -a --parents src/core/{cjpm.toml,src} src/platforms/linux/{cjpm.toml,src,native,build_native.sh} LICENSE \
    examples/resolver/{cjpm.toml,src/main.cj} tests/consumer/native/resolver_retirement.c \
    tests/consumer/qualification/resolver_retirement_test.cj "$out/src/"
cd "$out/src"
find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > "$out/inputs.sha256"
cp tests/consumer/qualification/resolver_retirement_test.cj examples/resolver/src/
bash src/platforms/linux/build_native.sh "$out/release"
flags=(-std=c17 -O2 -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -Isrc/platforms/linux/native)
cc "${flags[@]}" -Dgetaddrinfo=ol_held_lookup -Dfreeaddrinfo=ol_counted_freeaddrinfo \
    -c src/platforms/linux/native/ol_resolver.c -o "$out/native/lookup.o"
cc "${flags[@]}" -Dol_resolver_submit=ol_real_submit -Dol_resolver_request_stop=ol_real_stop \
    -Dol_resolver_ack=ol_real_ack -Dol_resolver_free=ol_real_free \
    -c src/platforms/linux/native/ol_resolver_request.c -o "$out/native/record.o"
cc "${flags[@]}" -c tests/consumer/native/resolver_retirement.c -o "$out/native/controller.o"
ar rcsD "$out/native/liboros_linux_native.a" "$out/release/"{ol_native,ol_stream,ol_process,ol_network}.o \
    "$out/native/"{lookup,record,controller}.o
cd examples/resolver
export cjProcessorNum=4
timeout -k 5s 180s cjpm test -j4 --target-dir "$out/target" --timeout-each=20s --no-progress --no-color \
    > "$out/resolver.log" 2>&1
grep -E '^ +\[ PASSED \] CASE: systemResolverPublishesOnlyAfterNativeRetirement ' "$out/resolver.log"
