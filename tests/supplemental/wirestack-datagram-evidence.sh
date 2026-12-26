#!/usr/bin/env bash
set -euo pipefail
umask 077
ulimit -c 0
if (($# != 1)); then echo "usage: $0 NEW_DIRECTORY" >&2; exit 2; fi
root=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -- "$1"
out=$(cd "$1" && pwd)
export TMPDIR="$out" TMP="$out" TEMP="$out" OROS_NATIVE_DIR="$out/native"
cd "$root"
cjc -v > "$out/sdk.txt"
grep -Fx 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' "$out/sdk.txt"
grep -Fx 'Target: x86_64-unknown-linux-gnu' "$out/sdk.txt"
mkdir "$out/src"
cp -a --parents src/core/{cjpm.toml,src} src/platforms/linux/{cjpm.toml,src,native,build_native.sh} LICENSE \
    examples/dns_loopback/{cjpm.toml,src/main.cj,src/observation.cj} tests/consumer/interop/{dns,datagram_evidence}_interop.py \
    tests/consumer/qualification/datagram_evidence_test.cj tests/consumer/native/udp_control_result.c \
    tests/supplemental/wirestack-datagram-evidence.sh "$out/src/"
cd "$out/src"
find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > "$out/inputs.sha256"
bash src/platforms/linux/build_native.sh "$out/native"
cc -std=c17 -O2 -Wall -Wextra -Werror -pthread -Isrc/platforms/linux/native tests/consumer/native/udp_control_result.c \
    "$out/native/liboros_linux_native.a" -o "$out/control"
timeout 10 "$out/control" > "$out/control.log"
grep -Fx 'PASS UDP ABI dispatch=positive admission=negative legacy=negative joined=1' "$out/control.log"
cp tests/consumer/qualification/datagram_evidence_test.cj examples/dns_loopback/src/
(cd examples/dns_loopback && timeout -k 5s 240s cjpm test -j3 --target-dir "$out/target" --no-run \
    --no-progress --no-color) > "$out/build.log" 2>&1
exe="$out/target/release/unittest_bin/oros_dns_loopback"
timeout -k 3s 45s python3 tests/consumer/interop/datagram_evidence_interop.py "$exe" > "$out/peer.log" 2>&1
for name in failedDnsExchangeReportsOnlyItsOwnTransportPort udpControlFailureRetainsBindingPrefixAndOriginalCause; do
    [[ $(grep -Fc "[ PASSED ] CASE: $name (" "$out/peer.log") == 1 ]]
done
grep -Fx 'PASS DNS source ports udp=matched tcp=matched dial=refused extra=0' "$out/peer.log"
