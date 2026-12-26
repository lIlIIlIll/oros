#!/usr/bin/env bash
# Use the pinned Linux Daily. Never retain or export the generated credentials.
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
mkdir "$out/src"
cp -a --parents src/core/{cjpm.toml,src} src/platforms/linux/{cjpm.toml,src,native,build_native.sh} LICENSE src/providers/tls/{cjpm.toml,src} \
    examples/https_loopback/{cjpm.toml,src} tests/consumer/qualification/{tls_material,gzip_wire}_test.cj \
    tests/consumer/interop/{tls_provider_material,gzip_interop,gzip_wire_interop}.py \
    tests/supplemental/wirestack-material.sh "$out/src/"
cd "$out/src"
find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > "$out/inputs.sha256"
bash src/platforms/linux/build_native.sh "$out/native"
cp tests/consumer/qualification/{tls_material,gzip_wire}_test.cj examples/https_loopback/src/
export OROS_NATIVE_DIR="$out/native" OROS_TLS_NATIVE_DIR="$tls/lib"
(cd examples/https_loopback && timeout -k 5s 240s cjpm test -j3 --no-run --target-dir "$out/target" \
    --no-progress --no-color) > "$out/build.log" 2>&1
export OROS_TLS_TEST_MATERIAL="$out/material"
trap 'rm -rf -- "$out/material"' EXIT
timeout -k 2s 45s python3 tests/consumer/interop/tls_provider_material.py "$out/material"
cp "$out/material/leaf.pk8" "$out/material/trailing.pk8"
printf '\0' >> "$out/material/trailing.pk8"
truncate -s 262145 "$out/material/oversize"
exe="$out/target/release/unittest_bin/oros_https_loopback_example"
for test in explicitTrustBundleDoesNotPutTheReferenceNameInClientHello \
    providerRejectsTrailingPkcs8AndAcceptsTheOriginalRegularFile \
    nativeCertificateParserAcceptsOneExactDerObjectAndRejectsTrailingBytes \
    mismatchedCertificateAndPrivateKeyFailAtEngineConfiguration; do
    timeout -k 3s 30s "$exe" --filter="$test" --timeout-each=20s --no-progress --no-color > "$out/$test.log" 2>&1
    grep -F "[ PASSED ] CASE: $test (" "$out/$test.log"
done
timeout -k 5s 75s python3 tests/consumer/interop/gzip_wire_interop.py "$exe" > "$out/gzip.log" 2>&1
grep -F '[ PASSED ] CASE: gzipWireMetadataCodingAndIncrementalLimitsOnBothRoutes (' "$out/gzip.log"
grep -Fx 'PASS gzip HTTP=24 HTTPS=22 metadata coding bodyless failure abandon incremental' "$out/gzip.log"
