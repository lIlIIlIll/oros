#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -ne 2 ]]; then
    echo "usage: $0 <aws-lc-native-dir> <new-output-dir>" >&2
    exit 2
fi
if [[ -e "$2" ]]; then
    echo "output directory must not exist: $2" >&2
    exit 2
fi

tls="$(cd "$1" && pwd)"
mkdir -p -m 700 -- "$2"
out="$(cd "$2" && pwd)"
cjc -v > "$out/sdk.txt"
grep -Fx 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' "$out/sdk.txt"
(cd "$tls" && sha256sum -c SHA256SUMS > /dev/null)

mkdir -p -m 700 -- "$out/src" "$out/tmp" "$out/home"
export TMPDIR="$out/tmp" TMP="$out/tmp" TEMP="$out/tmp" CJPM_HOME="$out/home"
cp -a --parents src/core/{cjpm.toml,src} src/platforms/linux/{cjpm.toml,src,native,build_native.sh} LICENSE src/providers/tls/{cjpm.toml,src} \
    examples/https_loopback/{cjpm.toml,src} \
    tests/consumer/qualification/{http_w4_facade_server,http_w4_h2_concurrency,https_partition,adaptive_wire}_test.cj \
    tests/consumer/interop/{tls_provider_material,tls_native_interop,https_partition_interop,adaptive_wire_interop}.py \
    tests/supplemental/wirestack-w4-http.sh "$out/src/"
cd "$out/src"
find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > "$out/inputs.sha256"
bash src/platforms/linux/build_native.sh "$out/native"
cp tests/consumer/qualification/{http_w4_facade_server,http_w4_h2_concurrency}_test.cj \
    examples/https_loopback/src/
export OROS_NATIVE_DIR="$out/native" OROS_TLS_NATIVE_DIR="$tls/lib"
(cd examples/https_loopback && timeout -k 5s 480s cjpm test -j4 --no-run --target-dir "$out/target" \
    --no-progress --no-color) > "$out/build.log" 2>&1

exe="$out/target/release/unittest_bin/oros_https_loopback_example"
nm "$exe" > "$out/https.symbols"
if grep -Eq ' ol_(stage_(socket|connect|bind|accept|set|close|arm|finish)|test_control_|retirement_|resolver_test_|queue_wait_)' "$out/https.symbols"; then
    echo "unexpected qualification probe symbol in production W4 binary" >&2
    exit 1
fi

trap 'rm -rf -- "$out/material"' EXIT
timeout -k 2s 45s python3 tests/consumer/interop/tls_provider_material.py "$out/material"
export OROS_TLS_TEST_MATERIAL="$out/material"

for test in \
    explicitHostsAndSystemResolversConnectAndFollowRedirectAndForwardProxy \
    httpsConnectProxySeparatesOriginDnsAndPartitionsRoutesAndRoles \
    cookiesRespond500AndUnavailablePushBehaveDeterministically \
    serverConstructorBoundsTlsValidationAndBoundedRotation \
    serverConnectionLimitAndCloseFenceAbortBlockedTlsAndCleartextPeers \
    cancellationTokensAndAbortRespectRequestConnectionAndHttp2StreamScopes \
    tlsHttp2SlowStreamFairnessStreamLimitTrailersAndRedirectPushCleanup \
    overlappingHttp2ServerBodiesCompleteAcrossOneAndOneThousandBatches \
    concurrentHttp2LifecycleSequenceRunsOneHundredRoundsAndTerminates; do
    timeout -k 5s 180s "$exe" --filter="$test" --timeout-each=150s --no-progress --no-color > "$out/$test.log" 2>&1
    grep -F "[ PASSED ] CASE: $test (" "$out/$test.log"
done
