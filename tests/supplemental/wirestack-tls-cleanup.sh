#!/usr/bin/env bash
# Run under the pinned Linux Daily with the verified AWS-LC delivery directory.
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
grep -Fx 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' "$out/sdk.txt"
grep -Fx 'Target: x86_64-unknown-linux-gnu' "$out/sdk.txt"
(cd "$tls" && sha256sum --quiet -c SHA256SUMS)
grep -Fxq 'source=0058686c2ce423c9c416c0597ae84bb30d07ee71271acf58e110f69f802f6478' "$tls/build-inputs.txt"
(cd src/providers/tls/native/aws_lc && cmp <(sha256sum oros_tls_provider.h oros_tls_provider.c) <(tail -2 "$tls/build-inputs.txt"))
mkdir "$out/src" "$out/home"
export CJPM_HOME="$out/home"
cp -a --parents src/core/{cjpm.toml,src} src/platforms/linux/{cjpm.toml,src,native,build_native.sh} LICENSE src/providers/tls/{cjpm.toml,src} \
    examples/https_loopback/{cjpm.toml,src} \
    tests/consumer/qualification/{tls_lifecycle_cleanup,tls_http_exchange,tls_material,adaptive_wire}_test.cj \
    tests/consumer/interop/{tls_provider_material,tls_native_interop,adaptive_wire_interop}.py \
    tests/supplemental/wirestack-tls-cleanup.sh "$out/src/"
cd "$out/src"
find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > "$out/inputs.sha256"
bash src/platforms/linux/build_native.sh "$out/native"
cp tests/consumer/qualification/{tls_lifecycle_cleanup,tls_http_exchange,tls_material,adaptive_wire}_test.cj \
    examples/https_loopback/src/
export OROS_NATIVE_DIR="$out/native" OROS_TLS_NATIVE_DIR="$tls/lib"
(cd examples/https_loopback && timeout -k 5s 240s cjpm test -j4 --no-run --target-dir "$out/target" \
    --no-progress --no-color) > "$out/build.log" 2>&1
export OROS_TLS_TEST_MATERIAL="$out/material"
trap 'rm -rf -- "$out/material"' EXIT
timeout -k 2s 45s python3 tests/consumer/interop/tls_provider_material.py "$out/material"
cp "$out/material/leaf.pk8" "$out/material/trailing.pk8"
printf '\0' >> "$out/material/trailing.pk8"
truncate -s 262145 "$out/material/oversize"
exe="$out/target/release/unittest_bin/oros_https_loopback_example"
nm "$exe" > "$out/https.symbols"
grep -Eq ' T oros_tls_engine_handshake_step$' "$out/https.symbols"
if grep -Eq ' ol_(stage_(socket|connect|bind|accept|set|close|arm|finish)|test_control_|retirement_|resolver_test_|queue_wait_)' "$out/https.symbols"; then exit 1; fi
for test in activeAwsLcEnginesCompleteHandshakeAndCloseAfterProviderClose \
    zeroLengthConnectionCloseDeliversImmediatelyAndRetiresWithoutPeerShutdown \
    closeDeadlineReleasesBlockedNativeTcpReadWithoutPeerAssistance \
    requiredAuthenticationRejectsAnonymousClientBeforeHttp \
    requiredClientCertificateCarriesAnAuthenticatedHttpExchange \
    optionalAnonymousPeerAndPinnedServerCarryAnHttpExchange \
    providerRejectsTrailingPkcs8AndAcceptsTheOriginalRegularFile \
    nativeCertificateParserAcceptsOneExactDerObjectAndRejectsTrailingBytes \
    mismatchedCertificateAndPrivateKeyFailAtEngineConfiguration; do
    timeout -k 3s 30s "$exe" --filter="$test" --timeout-each=20s --no-progress --no-color > "$out/$test.log" 2>&1
    grep -F "[ PASSED ] CASE: $test (" "$out/$test.log"
done
timeout -k 5s 90s python3 tests/consumer/interop/adaptive_wire_interop.py "$exe" > "$out/adaptive.log" 2>&1
grep -Fx 'PASS fallbackReusesTheAdoptedHttp1Wire handshakes=1 h2-streams=0' "$out/adaptive.log"
