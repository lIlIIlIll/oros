#!/usr/bin/env bash
# Test-only syscall interception on ol_network.o. Production objects and the
# independent refusal peer are built before overlaying qualification hooks.
set -euo pipefail
umask 077
if (($# != 1)); then echo "usage: $0 NEW_DIRECTORY" >&2; exit 2; fi
root=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -- "$1"
out=$(cd "$1" && pwd)
export TMPDIR="$out" TMP="$out" TEMP="$out" PYTHONDONTWRITEBYTECODE=1
cd "$root"
cjc -v > "$out/sdk.txt"
grep -Fx 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' "$out/sdk.txt"
grep -Fx 'Target: x86_64-unknown-linux-gnu' "$out/sdk.txt"
mkdir "$out/src" "$out/qualified"
cp -a --parents src/core/{cjpm.toml,src} src/platforms/linux/{cjpm.toml,src,native,build_native.sh} LICENSE \
    examples/resolver/{cjpm.toml,src/main.cj} examples/race_loopback/{cjpm.toml,src} \
    tests/consumer/qualification/{network_qualification,socket_stage_test}.cj tests/consumer/negative/socket_stages.cj \
    tests/consumer/native/{socket_stage,transport_option_window,network_probe}.c tests/consumer/interop/dial_error_interop.py \
    tests/supplemental/wirestack-socket-stages.sh "$out/src/"
cd "$out/src"
find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > "$out/inputs.sha256"
bash src/platforms/linux/build_native.sh "$out/native"
nm "$out/native/liboros_linux_native.a" > "$out/symbols"
for symbol in listener_result listener_result_v2 udp_result result_socket_stage endpoint_close_error udp_set_peer_v2; do
    grep -Eq " T ol_net_${symbol}$" "$out/symbols"
done
if grep -Eq ' ol_(stage_(socket|connect|bind|accept|set|close|arm|finish|local|send|receive)|test_control_(arm|await|release))$' \
    "$out/symbols"; then exit 1; fi
export OROS_NATIVE_DIR="$out/native"
(cd examples/race_loopback && timeout -k 5s 240s cjpm build -j3 --target-dir "$out/race") > "$out/race-build.log" 2>&1
timeout 30s python3 tests/consumer/interop/dial_error_interop.py "$out/race/release/bin/main" > "$out/dial.log" 2>&1
grep '^PASS dial_error ' "$out/dial.log"
flags=(-std=c17 -O2 -Wall -Wextra -Werror -pthread -Isrc/platforms/linux/native -DOL_TEST_PROBES)
cc "${flags[@]}" tests/consumer/native/network_probe.c src/platforms/linux/native/ol_network.c \
    -Wl,--wrap=malloc,--wrap=recv,--wrap=fcntl,--wrap=socket,--wrap=connect,--wrap=getpeername,--wrap=getsockopt \
    -o "$out/probe"
timeout -k 2s 35s "$out/probe" > "$out/kernel.log" 2>&1
grep -E '^NETWORK PROBE PASS checks=[1-9][0-9]* failures=0$' "$out/kernel.log"
cp tests/consumer/qualification/network_qualification.cj src/platforms/linux/src/net/network_qualification.cj
cp tests/consumer/qualification/socket_stage_test.cj examples/resolver/src/
cc "${flags[@]}" -Dsocket=ol_stage_socket -Dclose=ol_stage_close -Daccept4=ol_stage_accept \
    -Dconnect=ol_stage_connect -Dbind=ol_stage_bind -Dsetsockopt=ol_stage_set \
    -Dgetsockname=ol_stage_local -Dsendto=ol_stage_send -Drecvmsg=ol_stage_receive \
    -Dol_net_tcp_listener_option_v2=ol_real_listener_option -c src/platforms/linux/native/ol_network.c -o "$out/qualified/ol_network.o"
cc "${flags[@]}" -c tests/consumer/native/socket_stage.c -o "$out/qualified/stage.o"
export OROS_NATIVE_DIR="$out/qualified"
ar rcsD "$out/qualified/liboros_linux_native.a" "$out/native/"{ol_native,ol_stream,ol_process,ol_resolver}.o \
    "$out/qualified/"{ol_network,stage}.o
(cd examples/resolver && timeout -k 5s 240s cjpm test -j3 --target-dir "$out/target" --no-run \
    --no-progress --no-color) > "$out/build.log" 2>&1
status=0
timeout 30s cjc --error-count-limit all --diagnostic-format=noColor --output-type=staticlib \
    --import-path="$out/target/release" tests/consumer/negative/socket_stages.cj -o "$out/invalid.a" \
    > "$out/negative.log" 2>&1 || status=$?
[[ $status == 1 && ! -e "$out/invalid.a" && $(grep -c '^error:' "$out/negative.log") == 24 ]]
reject_members() {
    local type=$1 member
    shift
    for member in "$@"; do
        [[ $(grep -Fxc "error: '$member' is not a member of enum '$type'" "$out/negative.log") == 1 ]]
    done
}
multicast=(MulticastTtl MulticastInterface MulticastHopLimit MulticastLoopback)
reject_members TcpStreamSetting ReuseAddress ReusePort Broadcast Ipv6Only "${multicast[@]}"
reject_members TcpListenerOptionName NoDelay KeepAlive Broadcast "${multicast[@]}"
reject_members UdpSocketSetting NoDelay KeepAlive Ipv6Only ReuseAddress ReusePort
for name in broadcast multicastTtl multicastInterface multicastLoopback; do
    [[ $(grep -Fxc "error: unknown named argument prefix '$name:'" "$out/negative.log") == 1 ]]
done
echo 'PASS stage rejections stream=8 listener=7 udp=5 bind=4'
exe="$out/target/release/unittest_bin/oros_resolver_example"
for name in eachFactoryOptionFailureRetiresExactlyOneUnpublishedSocket \
    creationAndAddressFailuresReturnEveryUnpublishedDescriptor timedOutConnectAndInvalidAcceptedOptionHaveDifferentOwners \
    activeDatagramErrorsDistinguishSendAndReceiveAndRemainUsable \
    acceptedOptionFailureClosesOnlyTheNewSocketAndPreservesThePolicy \
    listenerFenceDuringAcceptedConfigurationPreventsPublication udpWrongFamilyBatchCannotApplyItsFirstSetting \
    cancellationBeforeLateOptionFailureKeepsOnlyTheNativeDiagnostic; do
    timeout -k 2s 30s "$exe" --filter="$name" --no-progress --no-color --timeout-each=20s > "$out/$name.log" 2>&1
    [[ $(grep -Fc "[ PASSED ] CASE: $name (" "$out/$name.log") == 1 ]]
    printf 'PASS %s\n' "$name"
done
