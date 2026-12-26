#!/usr/bin/env bash
# The only injected failure is in the isolated, explicitly armed qualification
# park. The original raw-fd and adopted-binding cleanup paths run unmodified.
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
    examples/resolver/{cjpm.toml,src/main.cj} tests/consumer/qualification/{network_qualification,handoff_ownership_test}.cj \
    tests/consumer/negative/transport_ownership.cj tests/supplemental/wirestack-ownership.sh "$out/src/"
cd "$out/src"
find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > "$out/inputs.sha256"
bash src/platforms/linux/build_native.sh "$out/native"
cp tests/consumer/qualification/handoff_ownership_test.cj examples/resolver/src/
park=tests/consumer/qualification/network_qualification.cj
[[ $(grep -Fc 'while (!released[slot]) { handOffGate.wait() }' "$park") == 1 ]]
sed '/while (!released\[slot\]) { handOffGate.wait() }/a\        checkNetworkStorageForQualification("handoff")' \
    "$park" > src/platforms/linux/src/net/network_qualification.cj
sha256sum src/platforms/linux/src/net/network_qualification.cj > "$out/overlay.sha256"
cc -std=c17 -O2 -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -c src/platforms/linux/native/ol_network.c -o "$out/qualified/ol_network.o"
ar rcsD "$out/qualified/liboros_linux_native.a" "$out/native/"{ol_native,ol_process,ol_resolver,ol_stream}.o \
    "$out/qualified/ol_network.o"
(cd examples/resolver && timeout -k 5s 240s cjpm test -j3 --target-dir "$out/target" --timeout-each=45s \
    --no-progress --no-color) > "$out/handoff.log" 2>&1
grep -F '[ PASSED ] CASE: failedHandoffsRetireOnlyTheCurrentOwnerAndLeaveAdmissionReusable (' "$out/handoff.log"
status=0
timeout 30s cjc --error-count-limit all --diagnostic-format=noColor --output-type=staticlib \
    --import-path="$out/target/release" tests/consumer/negative/transport_ownership.cj -o "$out/rejected.a" \
    > "$out/negative.log" 2>&1 || status=$?
[[ $status == 1 && ! -e "$out/rejected.a" ]]
for name in localAddress remoteAddress; do
    [[ $(grep -Fc "'$name' is not a member of class 'MemoryDuplex'" "$out/negative.log") == 1 ]]
done
for name in markConnecting markAccepted markOpen markClosed; do
    [[ $(grep -Fc "'$name' is not a member of struct 'TcpConnection'" "$out/negative.log") == 1 ]]
done
[[ $(grep -c '^error:' "$out/negative.log") == 6 ]]
echo 'PASS memory endpoints=2 manual transitions=4 rejected'
