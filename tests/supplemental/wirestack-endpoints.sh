#!/usr/bin/env bash
# Test bind attribution in a qualification archive, never in the shipped one.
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
    examples/resolver/{cjpm.toml,src/main.cj} tests/consumer/qualification/{network_qualification,endpoint_ownership_test,datagram_lifecycle_test}.cj \
    tests/consumer/native/{listener_stage,tcp_listener_options_probe}.c tests/consumer/negative/endpoint_ownership.cj \
    tests/supplemental/wirestack-endpoints.sh "$out/src/"
cd "$out/src"
find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > "$out/inputs.sha256"
bash src/platforms/linux/build_native.sh "$out/native"
nm "$out/native/liboros_linux_native.a" > "$out/symbols"
grep -Eq ' T ol_net_listener_result$' "$out/symbols"
if grep -Eq 'ol_(arm_(listen_failure|peer_failure|active_option|listener_query|endpoint_release)|endpoint_release_count|qualified_(listen|socket|getsockopt|setsockopt|close|connect|getpeername|getsockname))$' "$out/symbols"; then exit 1; fi
flags=(-std=c17 -O2 -Wall -Wextra -Werror -pthread -Isrc/platforms/linux/native)
cc "${flags[@]}" tests/consumer/native/tcp_listener_options_probe.c -L "$out/native" -loros_linux_native -o "$out/options"
timeout 30s "$out/options" > "$out/options.log" 2>&1
cp tests/consumer/qualification/network_qualification.cj src/platforms/linux/src/net/network_qualification.cj
cp tests/consumer/qualification/{endpoint_ownership,datagram_lifecycle}_test.cj examples/resolver/src/
cc "${flags[@]}" -Dlisten=ol_qualified_listen -Dsetsockopt=ol_qualified_setsockopt \
    -Dconnect=ol_qualified_connect -Dgetpeername=ol_qualified_getpeername -Dgetsockname=ol_qualified_getsockname \
    -Dsocket=ol_qualified_socket -Dclose=ol_qualified_close -Dgetsockopt=ol_qualified_getsockopt -DOL_TEST_PROBES \
    -c src/platforms/linux/native/ol_network.c -o "$out/qualified/ol_network.o"
cc "${flags[@]}" -c tests/consumer/native/listener_stage.c -o "$out/qualified/stage.o"
ar rcsD "$out/qualified/liboros_linux_native.a" "$out/native/"{ol_native,ol_stream,ol_process,ol_resolver}.o \
    "$out/qualified/"{ol_network,stage}.o
cd examples/resolver
timeout -k 5s 240s cjpm test -j3 --target-dir "$out/target" --no-run --no-progress --no-color > "$out/build.log" 2>&1
exe="$out/target/release/unittest_bin/oros_resolver_example"
status=0
timeout 30s cjc --error-count-limit all --diagnostic-format=noColor --output-type=staticlib \
    --import-path="$out/target/release" ../../tests/consumer/negative/endpoint_ownership.cj -o "$out/invalid.a" \
    > "$out/negative.log" 2>&1 || status=$?
[[ $status == 1 && ! -e "$out/invalid.a" && $(grep -c '^error:' "$out/negative.log") == 4 ]]
[[ $(grep -Fc "expected 'Class-IPSocketAddress', found 'Struct-UnixEndpoint'" "$out/negative.log") == 2 ]]
[[ $(grep -Fc 'expected 0 arguments, found 1' "$out/negative.log") == 2 ]]
for call in 'socket.connect(peer)' 'socket.sendTo(peer,' 'listener.close(options:' 'socket.close(options:'; do
    [[ $(grep -Fc "$call" "$out/negative.log") == 1 ]]
done
echo 'PASS rejected Unix peers=2 close options=2'
for name in onlyFailedBindCarriesTheAttemptedListenerAddress listenerCloseWakesAcceptAndCannotCloseItsReplacement \
    activeOptionPermissionFailureKeepsTheDeliveredSocket closingFollowersObserveOneFailureAndLaterCallsDoNothing \
    listenerQueryErrnoCannotMasqueradeAsAdmissionRefusal releaseReportingErrorCannotTurnIntoSuccessfulClose \
    deliveredUdpPeerChangesStayActiveAcrossNativeFailureSites \
    closeBeforeUdpControlDispatchLeavesTheReplacementUntouched \
    fencedShutdownRetainsAnExplicitClosersFailure \
    cancelledOwnerStillRetiresItsListenerWithoutAStopOption submittedUdpDeadlineRetiresBeforeTheNextPacket \
    udpStopsLeaveTheSocketUsableUntilCloseAndRebind udpExactMaximumZeroAndRetainedPayloadHaveIndependentStorage \
    closeWakesSubmittedUdpReceiveAndRemainsClosed cancelledConnectedReceiveRetainsPeerUntilExplicitDisconnect; do
    timeout -k 2s 30s "$exe" --filter="$name" --no-progress --no-color --timeout-each=20s > "$out/$name.log" 2>&1
    [[ $(grep -Fc "[ PASSED ] CASE: $name (" "$out/$name.log") == 1 ]]
    printf 'PASS %s\n' "$name"
done
