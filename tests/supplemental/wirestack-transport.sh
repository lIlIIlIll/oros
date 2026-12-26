#!/usr/bin/env bash
# Keep the test-only network submission barrier out of the production archive.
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
    examples/resolver/{cjpm.toml,src/main.cj} tests/consumer/qualification/{network_qualification,transport_lifecycle_test,datagram_lifecycle_test}.cj \
    tests/consumer/native/transport_option_window.c tests/consumer/src/net_socket_parity.cj tests/supplemental/wirestack-transport.sh "$out/src/"
cd "$out/src"
find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > "$out/inputs.sha256"
bash src/platforms/linux/build_native.sh "$out/native"
cp tests/consumer/qualification/network_qualification.cj src/platforms/linux/src/net/network_qualification.cj
cp tests/consumer/qualification/{transport,datagram}_lifecycle_test.cj examples/resolver/src/
sed 's/^package oros_consumer$/package oros_resolver_example/' tests/consumer/src/net_socket_parity.cj \
    > examples/resolver/src/net_socket_parity.cj
flags=(-std=c17 -O2 -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES)
cc "${flags[@]}" -Dol_net_tcp_listener_option_v2=ol_real_listener_option \
    -c src/platforms/linux/native/ol_network.c -o "$out/qualified/ol_network.o"
cc "${flags[@]}" -Dgetsockopt=ol_test_stream_get -Dsetsockopt=ol_test_stream_set \
    -c src/platforms/linux/native/ol_stream.c -o "$out/qualified/ol_stream.o"
cc "${flags[@]}" -c tests/consumer/native/transport_option_window.c -o "$out/qualified/window.o"
ar rcsD "$out/qualified/liboros_linux_native.a" "$out/native/"{ol_native,ol_process,ol_resolver}.o \
    "$out/qualified/"{ol_network,ol_stream,window}.o
cd examples/resolver
timeout -k 5s 240s cjpm test -j3 --target-dir "$out/target" --no-run --no-progress --no-color > "$out/build.log" 2>&1
# Each process owns the global qualification rendezvous for exactly one case.
exe="$out/target/release/unittest_bin/oros_resolver_example"
mapfile -t names < <(sed -n 's/^func \([a-zA-Z0-9_]*\)(): Unit.*/\1/p' src/{transport,datagram}_lifecycle_test.cj)
((${#names[@]} > 0))
for name in "${names[@]}"; do
    timeout -k 2s 45s "$exe" --filter="$name" --no-progress --no-color --timeout-each=35s > "$out/$name.log" 2>&1
    [[ $(grep -Fc "[ PASSED ] CASE: $name (" "$out/$name.log") == 1 ]]
    printf 'PASS %s\n' "$name"
done
