#!/usr/bin/env bash
# Run with the pinned Daily environment, Python hyper-h2, OpenSSL CLI and a verified TLS release.
set -euo pipefail
if (( $# != 2 )); then echo 'Usage: scripts/validate_wirestack_protocols.sh <new-work-dir> <built-tls-release-dir>' >&2; exit 2; fi
export LC_ALL=C
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
tls=$(cd -- "$2" && pwd)
mkdir -m 700 -- "$1"
work=$(cd -- "$1" && pwd)
mkdir -m 700 "$work/src" "$work/tmp"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp" PYTHONDONTWRITEBYTECODE=1
unset LIBRARY_PATH OROS_NATIVE_DIR OROS_TLS_NATIVE_DIR OROS_HTTP_CRYPTO_DIR PYTHONOPTIMIZE
cjc -v > "$work/sdk.txt"
grep -Eq '^Cangjie Compiler: 1\.3\.0(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)? \(cjnative\)$' "$work/sdk.txt"
grep -Fxq 'Target: x86_64-unknown-linux-gnu' "$work/sdk.txt"
python3 -c 'import h2,ssl; print(h2.__version__); print(ssl.OPENSSL_VERSION)' > "$work/peer-versions.txt"
mkdir -p "$work/tls-input/lib" "$work/tls-input/include"
manifest=tls-input/SHA256SUMS
# Validate a new source-bound delivery, not the historical published digest.
# Require the fixed manifest shape before asking sha256sum to open any path.
expected=$(printf '%s\n' build-inputs.txt include/oros_tls_provider.h lib/liboros_tls_awslc.a \
    licenses/LICENSE licenses/THIRD_PARTY_NOTICES.md licenses/aws-lc/{LICENSE,NOTICE} | sort)
listed=$(awk 'NF != 2 || length($1) != 64 || $1 !~ /^[0-9a-f]+$/ { exit 2 } { print $2 }' "$tls/SHA256SUMS")
[[ $(printf '%s\n' "$listed" | sort) == "$expected" ]]
(cd "$tls" && sha256sum --strict -c SHA256SUMS) > "$work/tls-release-check.txt"
cp -- "$tls/SHA256SUMS" "$tls/build-inputs.txt" "$work/tls-input/"
cp -- "$tls/lib/liboros_tls_awslc.a" "$work/tls-input/lib/"
cp -- "$tls/include/oros_tls_provider.h" "$work/tls-input/include/"
(
    cd "$root"
    mapfile -d '' -t sync_sources < <(find examples/sync/src -type f -name '*.cj' -print0 | sort -z)
    mapfile -d '' -t sources < <(find src/core/src src/platforms/linux/src src/platforms/linux/native src/platforms/linux/oros_linux_http_crypto/{src,native} src/providers/tls/src \
        examples/{dns,race,https,h2,h2_gzip,h2_sse,http,websocket}_loopback/src -type f \
        \( -name '*.cj' -o -name cfg.toml -o -name '*.c' -o -name '*.h' \) -print0 | sort -z)
    mapfile -d '' -t alpn < <(find examples/tls_alpn_loopback/src -type f -name '*.cj' -print0 | sort -z)
    sources+=("${alpn[@]}" examples/tls_alpn_loopback/cjpm.toml tests/consumer/native/alpn_fatal_peer.c
        tests/consumer/interop/{tls_alpn,adaptive_pool,adaptive_retry,tls_route_profile}_interop.py)
    sources+=(tests/consumer/interop/{h2_client_publication,h2_client_security,h2_client_factory}_interop.py)
    sources+=(tests/consumer/interop/h2_client_rotation_material.py)
    sources+=(tests/consumer/interop/h2_client_mtls_rotation_interop.py)
    mapfile -d '' -t files_sources < <(find src/platforms/linux/oros_linux_http_files/{src,native} tests/interop/websocket/src \
        -type f \( -name '*.cj' -o -name '*.c' -o -name '*.h' \) -print0 | sort -z)
    sources+=("${files_sources[@]}" tests/interop/websocket/cjpm.toml
        src/platforms/linux/oros_linux_http_files/{cjpm.toml,build_native.sh,validate_native.sh,validate_upload_lifecycle.sh}
        tests/consumer/native/{http_files_confined_open.c,http_files_upload_lifecycle.c,file_probe_transport.h}
        tests/consumer/qualification/http_files_upload_{qualification,lifecycle_test}.cj)
    sources+=(src/platforms/linux/process-cfg/cjc tests/interop/tls_external_key/cjpm.toml tests/interop/tls_external_key/src/main.cj
        tests/interop/tls_external_key/validate_pending.sh
        tests/consumer/interop/tls_external_key_interop.py tests/consumer/interop/tls_pending_key_interop.py tests/consumer/native/tls_pending_key.c
        src/providers/tls/native/aws_lc/oros_tls_provider.{c,h} tests/consumer/negative/tls_external_callbacks.cj)
    sources+=(LICENSE src/platforms/linux/build_native.sh src/platforms/linux/oros_linux_http_crypto/{build_native.sh,cjpm.toml}
        src/core/cjpm.toml src/platforms/linux/cjpm.toml src/providers/tls/cjpm.toml
        examples/{dns,race,https,h2,h2_gzip,h2_sse,http,websocket}_loopback/cjpm.toml
        tests/consumer/interop/{dns,race,race_route,tls_native,https,ticket,route,h2,gzip,sse,sse_limits,websocket,wss}_interop.py
        tests/consumer/native/websocket_crypto_abi.c tests/consumer/interop/tls_provider_material.py
        tests/consumer/interop/{dial_error,tcp_stream_error,sse_writer,http1_pool,forward_proxy,connect,https_proxy,h2_drain,h2_pool,h2_tls_pool,h2_health,h2_gzip,wss_proxy}_interop.py
        tests/consumer/interop/{h2_connect,h2_connect_tls,h2_sse,h2_sse_writer,h2_websocket,h2_push}_interop.py
        tests/consumer/interop/{http,http1_continue,https_continue,http1_stage,http_upgrade}_interop.py
        tests/consumer/interop/{http1_generation,http1_retry,http1_retry_budget}_interop.py
        tests/consumer/interop/http1_resolver_retention_interop.py
        tests/consumer/interop/http1_resolver_idle_interop.py
        tests/consumer/interop/http1_resolver_security_interop.py
        tests/consumer/interop/{h2_generation,h2_retry,h2_pre_upload,h2_late_upload,h2_opening_retry,h2_tls_opening}_interop.py
        tests/consumer/interop/h2_resolver_generation_interop.py
        tests/consumer/interop/h2_resolver_upload_interop.py
        tests/consumer/interop/h2_tls_resolver_generation_interop.py
        tests/consumer/interop/adaptive_resolver_generation_interop.py
        tests/consumer/interop/{h2_outbound_budget,h2_outbound_budget_tls,h2_inbound_budget,h2_inbound_budget_tls}_interop.py
        tests/consumer/interop/{server_rotation,server_publication}_interop.py
        tests/consumer/interop/h2_close_fault_interop.py tests/consumer/native/config_http_connect.c
        tests/consumer/interop/{unix,unix_datagram,tcp_live_options}_interop.py tests/consumer/native/{unix_stream,unix_datagram}_probe.c
        examples/sync/cjpm.toml "${sync_sources[@]}"
        scripts/validate_wirestack_protocols.sh)
    sha256sum "${sources[@]}" > "$work/inputs.sha256"
    cp --parents -- "${sources[@]}" "$work/src/"
    cd "$work/src" && sha256sum --quiet -c "$work/inputs.sha256"
)
archiveHash=$(awk '$2=="lib/liboros_tls_awslc.a"{print $1}' "$work/$manifest")
headerHash=$(awk '$2=="include/oros_tls_provider.h"{print $1}' "$work/$manifest")
inputsHash=$(awk '$2=="build-inputs.txt"{print $1}' "$work/$manifest")
check_tls_copy() { (cd "$work/tls-input" &&
    printf '%s  lib/liboros_tls_awslc.a\n%s  include/oros_tls_provider.h\n%s  build-inputs.txt\n' \
        "$archiveHash" "$headerHash" "$inputsHash" | sha256sum --quiet --strict -c -); }
grep -Fxq 'source=0058686c2ce423c9c416c0597ae84bb30d07ee71271acf58e110f69f802f6478' "$work/tls-input/build-inputs.txt"
(cd "$work/src/src/providers/tls/native/aws_lc" &&
    cmp <(sha256sum oros_tls_provider.h oros_tls_provider.c) <(tail -n 2 "$work/tls-input/build-inputs.txt"))
cmp "$work/tls-input/include/oros_tls_provider.h" "$work/src/src/providers/tls/native/aws_lc/oros_tls_provider.h"
check_tls_copy
# Large packages can fill parallel CJPM dependency scan pipes before their readers start.
check_optimized_build() {
    python3 -B - "$1" "$2" <<'PY'
import json
import shlex
import sys
from pathlib import Path

target = Path(sys.argv[1])
build_log = Path(sys.argv[2]).read_text(errors='replace')
profiles = json.loads((target / '.cjpm-history').read_bytes())['resolves']
remaining = {row['fullName'] for row in profiles}
if 'oros' not in remaining or len(remaining) != len(profiles):
    raise SystemExit('missing core or duplicate package in build history')
for row in profiles:
    if shlex.split(row['compile-option']) != ['-O2']:
        raise SystemExit(f"unexpected compilation options for {row['fullName']}")
for line in build_log.splitlines():
    if not line.startswith('Compiling package `') or ' cjc ' not in line:
        continue
    name = line.split('`', 2)[1]
    args = shlex.split(line.split(' cjc ', 1)[1])
    if name not in remaining or [arg for arg in args if arg.startswith('-O')] != ['-O2']:
        raise SystemExit(f'unexpected package or optimization flags for {name}')
    remaining.remove(name)
if remaining:
    raise SystemExit(f'missing compiler commands: {sorted(remaining)}')
PY
}
build_consumer() (
    cd "$work/src/$1"
    timeout -k 10s 600s cjpm build -j1 --verbose --target-dir "$work/$2-target" > "$work/$2-build.log" 2>&1
    check_optimized_build "$work/$2-target" "$work/$2-build.log"
)
build_consumer examples/sync pure-export
pure="$work/pure-export-target/release/bin/main"
timeout -k 2s 10s "$pure" net-export > "$work/pure-export.txt" 2> "$work/pure-export.stderr"
grep -Fxq 'PASS pure bounded export: scoped Direct I/O, retained event order, no retry, joined close' "$work/pure-export.txt"
[[ ! -s "$work/pure-export.stderr" ]]
readelf --dynamic --wide "$pure" > "$work/pure-export-dynamic.log"
if grep -Ei 'NEEDED.*(ssl|crypto|awslc|wirestack|oros_linux)' "$work/pure-export-dynamic.log"; then exit 1; fi
bash "$work/src/src/platforms/linux/build_native.sh" "$work/native" > "$work/linux-build.log" 2>&1
export OROS_NATIVE_DIR="$work/native"
build_consumer examples/dns_loopback dns
python3 "$work/src/tests/consumer/interop/dns_interop.py" "$work/dns-target/release/bin/main" | tee "$work/dns.txt"
build_consumer examples/race_loopback race
python3 "$work/src/tests/consumer/interop/race_interop.py" "$work/race-target/release/bin/main" | tee "$work/race.txt"
python3 "$work/src/tests/consumer/interop/dial_error_interop.py" "$work/race-target/release/bin/main" | tee "$work/dial-error.txt"
python3 "$work/src/tests/consumer/interop/tcp_stream_error_interop.py" "$work/race-target/release/bin/main" | tee "$work/stream-error.txt"
python3 "$work/src/tests/consumer/interop/tcp_live_options_interop.py" "$work/race-target/release/bin/main" | tee "$work/tcp-live-options.txt"
cc -std=c17 -Wall -Wextra -Werror -pthread -I"$work/src/src/platforms/linux/native" \
    "$work/src/tests/consumer/native/unix_stream_probe.c" "$OROS_NATIVE_DIR/liboros_linux_native.a" -o "$work/unix-stream-probe"
timeout -k 2s 60s "$work/unix-stream-probe" > "$work/unix-kernel.txt" 2>&1
grep -E '^UNIX STREAM PROBE PASS checks=[1-9][0-9]* failures=0$' "$work/unix-kernel.txt"
python3 "$work/src/tests/consumer/interop/unix_interop.py" "$work/race-target/release/bin/main" | tee "$work/unix.txt"
cc -std=c17 -Wall -Wextra -Werror -pthread -I"$work/src/src/platforms/linux/native" \
    "$work/src/tests/consumer/native/unix_datagram_probe.c" "$OROS_NATIVE_DIR/liboros_linux_native.a" -o "$work/unix-datagram-probe"
timeout -k 2s 30s "$work/unix-datagram-probe" > "$work/unix-datagram-kernel.txt" 2>&1
grep -E '^UNIX DATAGRAM PROBE PASS checks=[1-9][0-9]* failures=0$' "$work/unix-datagram-kernel.txt"
python3 "$work/src/tests/consumer/interop/unix_datagram_interop.py" "$work/race-target/release/bin/main" | tee "$work/unix-datagram.txt"
build_consumer examples/h2_loopback h2
h2="$work/h2-target/release/bin/main"
nm "$h2" > "$work/h2-symbols.log"
if grep -Eq ' (oros_tls_|SSL_(new|read|write|connect)|OPENSSL_init_ssl)' "$work/h2-symbols.log"; then echo 'cleartext linked native TLS' >&2; exit 1; fi
readelf -d "$h2" > "$work/h2-dynamic.log"
if grep -Ei 'NEEDED.*(ssl|crypto|awslc|wirestack)' "$work/h2-dynamic.log"; then exit 1; fi
python3 "$work/src/tests/consumer/interop/h2_interop.py" "$h2" | tee "$work/h2.txt"
python3 "$work/src/tests/consumer/interop/h2_drain_interop.py" "$h2" | tee "$work/h2-drain.txt"
python3 "$work/src/tests/consumer/interop/h2_pool_interop.py" "$h2" | tee "$work/h2-pool.txt"
python3 "$work/src/tests/consumer/interop/h2_generation_interop.py" "$h2" | tee "$work/h2-generation.txt"
python3 "$work/src/tests/consumer/interop/h2_resolver_generation_interop.py" "$h2" | tee "$work/h2-resolver-generation.txt"
python3 "$work/src/tests/consumer/interop/h2_resolver_upload_interop.py" "$h2" | tee "$work/h2-resolver-upload.txt"
python3 "$work/src/tests/consumer/interop/h2_retry_interop.py" "$h2" | tee "$work/h2-retry.txt"
python3 "$work/src/tests/consumer/interop/h2_pre_upload_interop.py" "$h2" | tee "$work/h2-pre-upload.txt"
python3 "$work/src/tests/consumer/interop/h2_late_upload_interop.py" "$h2" | tee "$work/h2-late-upload.txt"
python3 "$work/src/tests/consumer/interop/h2_outbound_budget_interop.py" "$h2" | tee "$work/h2-outbound-budget.txt"
python3 "$work/src/tests/consumer/interop/h2_inbound_budget_interop.py" "$h2" | tee "$work/h2-inbound-budget.txt"
cc -std=c17 -Wall -Wextra -Werror -fPIC -shared "$work/src/tests/consumer/native/config_http_connect.c" \
    -ldl -o "$work/h2-close-witness.so"
python3 "$work/src/tests/consumer/interop/h2_close_fault_interop.py" "$h2" "$work/h2-close-witness.so" | tee "$work/h2-close-fault.txt"
python3 "$work/src/tests/consumer/interop/h2_health_interop.py" "$h2" | tee "$work/h2-health.txt"
python3 "$work/src/tests/consumer/interop/h2_connect_interop.py" "$h2" | tee "$work/h2-connect.txt"
python3 "$work/src/tests/consumer/interop/h2_websocket_interop.py" "$h2" | tee "$work/h2-websocket.txt"
python3 "$work/src/tests/consumer/interop/h2_push_interop.py" "$h2" | tee "$work/h2-push.txt"
python3 "$work/src/tests/consumer/interop/h2_opening_retry_interop.py" "$h2" | tee "$work/h2-opening-retry.txt"
build_consumer examples/h2_gzip_loopback h2gzip
h2gzip="$work/h2gzip-target/release/bin/main"
nm "$h2gzip" > "$work/h2gzip-symbols.log"
if grep -Eq ' (oros_tls_|SSL_(new|read|write|connect)|OPENSSL_init_ssl)' "$work/h2gzip-symbols.log"; then exit 1; fi
readelf -d "$h2gzip" > "$work/h2gzip-dynamic.log"
if grep -Ei 'NEEDED.*(ssl|crypto|awslc|wirestack)' "$work/h2gzip-dynamic.log"; then exit 1; fi
python3 "$work/src/tests/consumer/interop/h2_gzip_interop.py" "$h2gzip" | tee "$work/h2gzip.txt"
build_consumer examples/h2_sse_loopback h2sse
h2sse="$work/h2sse-target/release/bin/main"
nm "$h2sse" > "$work/h2sse-symbols.log"
if grep -Eq ' (oros_tls_|SSL_(new|read|write|connect)|OPENSSL_init_ssl)' "$work/h2sse-symbols.log"; then exit 1; fi
readelf -d "$h2sse" > "$work/h2sse-dynamic.log"
if grep -Ei 'NEEDED.*(ssl|crypto|awslc|wirestack)' "$work/h2sse-dynamic.log"; then exit 1; fi
python3 "$work/src/tests/consumer/interop/h2_sse_interop.py" "$h2sse" | tee "$work/h2sse.txt"
python3 "$work/src/tests/consumer/interop/h2_sse_writer_interop.py" "$h2sse" | tee "$work/h2sse-writer.txt"
build_consumer examples/http_loopback http
python3 "$work/src/tests/consumer/interop/gzip_interop.py" "$work/http-target/release/bin/main" | tee "$work/gzip.txt"
python3 "$work/src/tests/consumer/interop/http1_continue_interop.py" "$work/http-target/release/bin/main" | tee "$work/h1-continue.txt"
readelf -d "$work/http-target/release/bin/main" > "$work/http-dynamic.log"
nm "$work/http-target/release/bin/main" > "$work/http-symbols.log"
if grep -Eq '[[:space:]]oros_http_files_' "$work/http-symbols.log"; then
    echo 'plain HTTP unexpectedly linked selected file-service symbols' >&2
    exit 1
fi
if grep -Ei 'NEEDED.*(ssl|crypto|awslc|wirestack)' "$work/http-dynamic.log"; then exit 1; fi
python3 "$work/src/tests/consumer/interop/sse_interop.py" "$work/http-target/release/bin/main" | tee "$work/sse.txt"
python3 "$work/src/tests/consumer/interop/sse_limits_interop.py" "$work/http-target/release/bin/main" | tee "$work/sse-limits.txt"
python3 "$work/src/tests/consumer/interop/sse_writer_interop.py" "$work/http-target/release/bin/main" | tee "$work/sse-writer.txt"
python3 "$work/src/tests/consumer/interop/http1_pool_interop.py" "$work/http-target/release/bin/main" | tee "$work/http1-pool.txt"
python3 "$work/src/tests/consumer/interop/forward_proxy_interop.py" "$work/http-target/release/bin/main" | tee "$work/forward-proxy.txt"
python3 "$work/src/tests/consumer/interop/connect_interop.py" "$work/http-target/release/bin/main" | tee "$work/connect.txt"
python3 "$work/src/tests/consumer/interop/http_upgrade_interop.py" "$work/http-target/release/bin/main" | tee "$work/http-upgrade.txt"
python3 "$work/src/tests/consumer/interop/http1_generation_interop.py" "$work/http-target/release/bin/main" | tee "$work/http1-generation.txt"
python3 "$work/src/tests/consumer/interop/http1_resolver_retention_interop.py" "$work/http-target/release/bin/main" |
    tee "$work/http1-resolver-retention.txt"
python3 "$work/src/tests/consumer/interop/http1_resolver_idle_interop.py" "$work/http-target/release/bin/main" |
    tee "$work/http1-resolver-idle.txt"
python3 "$work/src/tests/consumer/interop/http1_resolver_security_interop.py" "$work/http-target/release/bin/main" |
    tee "$work/http1-resolver-security.txt"
python3 "$work/src/tests/consumer/interop/http1_retry_interop.py" "$work/http-target/release/bin/main" | tee "$work/http1-retry.txt"
python3 "$work/src/tests/consumer/interop/http1_retry_budget_interop.py" "$work/http-target/release/bin/main" | tee "$work/http1-retry-budget.txt"
bash "$work/src/src/platforms/linux/oros_linux_http_crypto/build_native.sh" "$work/http-crypto" > "$work/http-crypto-build.log" 2>&1
export OROS_HTTP_CRYPTO_DIR="$work/http-crypto"
build_consumer examples/websocket_loopback websocket
ws="$work/websocket-target/release/bin/main"
nm "$ws" > "$work/websocket-symbols.log"; readelf -d "$ws" > "$work/websocket-dynamic.log"
grep -Eq ' T oros_http_crypto_random$' "$work/websocket-symbols.log"
grep -Eq ' T oros_http_crypto_sha1_base64$' "$work/websocket-symbols.log"
grep -Eq 'NEEDED.*libcrypto\.' "$work/websocket-dynamic.log"
if grep -Eq ' (oros_tls_|SSL_(new|read|write|connect))' "$work/websocket-symbols.log" ||
    grep -Ei 'NEEDED.*(libssl|awslc|wirestack)' "$work/websocket-dynamic.log"; then exit 1; fi
python3 "$work/src/tests/consumer/interop/websocket_interop.py" "$ws" | tee "$work/websocket.txt"
bash "$work/src/src/platforms/linux/oros_linux_http_files/validate_native.sh" "$work/files-native" |
    tee "$work/files-native.txt"
grep -Fxq 'PASS http-files native stage lease: close deferred before duplication, retired before staging creation' \
    "$work/files-native.txt"
grep -Fxq 'PASS http-files shared root: both acquisitions retained original identity; staged commit after close' \
    "$work/files-native.txt"
(
    export LIBRARY_PATH="$OROS_NATIVE_DIR:$OROS_HTTP_CRYPTO_DIR:$work/files-native/archive"
    build_consumer tests/interop/websocket files
)
files="$work/files-target/release/bin/main"
nm "$files" > "$work/files-symbols.log"
grep -Eq ' T oros_http_files_upload_publish$' "$work/files-symbols.log"
if grep -Eq ' T oros_http_files_(root_open|root_close|download_open|file_read|file_close)$' \
    "$work/files-symbols.log"; then exit 1; fi
for scenario in files files-http; do
    mkdir -m 700 -- "$work/$scenario-root"
    timeout -k 2s 25s "$files" "$scenario" "$work/$scenario-root" | tee "$work/$scenario.txt"
    grep -Fxq "PASS $scenario" "$work/$scenario.txt"
done
grep -Fxq 'PASS file-replay passes=2 handler-error=500 connection=close active=0' "$work/files-http.txt"
grep -Fxq 'PASS file-root-close download retains real TCP body after root retirement' "$work/files-http.txt"
grep -Fxq 'PASS file-multipart binary=exact multiple=400 unsafe-name=400 limit=413 staged=0' "$work/files-http.txt"
bash "$work/src/src/platforms/linux/oros_linux_http_files/validate_upload_lifecycle.sh" "$work/files-guarded" |
    tee "$work/files-guarded.txt"
cmp "$work/files-native/archive/liboros_http_files_native.a" "$work/files-guarded/archive/liboros_http_files_native.a"
printf '%s\n' 'PASS file-service selected ABI 2, no legacy download, same Guarded archive, plain HTTP unselected'

export OROS_TLS_NATIVE_DIR="$work/tls-input/lib"
build_consumer examples/https_loopback https
https="$work/https-target/release/bin/main"
(
    cd "$work/src/examples/https_loopback"
    unset OROS_TLS_TEST_MATERIAL OROS_TLS_PROVIDER_MATERIAL
    timeout -k 10s 600s cjpm test -j1 --target-dir "$work/https-target" --no-progress --no-color --timeout-each=30s
) > "$work/provider-tests.log" 2>&1
grep -Fq 'PASSED: 11, SKIPPED: 0, ERROR: 0' "$work/provider-tests.log"
for name in disjointAlpnIsRefusedDuringTheNativeHandshake \
    verifiedPeerEvidenceSurvivesEngineCloseWithoutConfusingSniAndPins peerReportAcceptsTheFullAlpnProtocolNameRange; do
    [[ $(grep -Ec "^[[:space:]]*\\[ PASSED \\] CASE: $name \\([0-9]+ ns\\)$" "$work/provider-tests.log") == 1 ]]
done
nm "$https" > "$work/https-symbols.log"
grep -Eq ' T oros_tls_engine_handshake_step$' "$work/https-symbols.log"
grep -Eq ' T oros_tls_websocket_random$' "$work/https-symbols.log"
grep -Eq ' T oros_tls_websocket_sha1_base64$' "$work/https-symbols.log"
if grep -Eq ' T oros_http_crypto_' "$work/https-symbols.log"; then echo 'WSS linked the separate cleartext crypto shim' >&2; exit 1; fi
readelf -d "$https" > "$work/https-dynamic.log"
if grep -Ei 'NEEDED.*(libssl|libcrypto|wirestack)' "$work/https-dynamic.log"; then exit 1; fi
cc -std=c17 -Wall -Wextra -Werror -I"$work/tls-input/include" "$work/src/tests/consumer/native/websocket_crypto_abi.c" \
    "$OROS_TLS_NATIVE_DIR/liboros_tls_awslc.a" -lpthread -ldl -lm -o "$work/websocket-abi"
"$work/websocket-abi" | tee "$work/websocket-abi.txt"
python3 "$work/src/tests/consumer/interop/https_interop.py" "$https" | tee "$work/https.txt"
python3 "$work/src/tests/consumer/interop/server_rotation_interop.py" "$https" | tee "$work/server-rotation.txt"
python3 "$work/src/tests/consumer/interop/h2_outbound_budget_tls_interop.py" "$https" | tee "$work/h2-outbound-budget-tls.txt"
python3 "$work/src/tests/consumer/interop/h2_inbound_budget_tls_interop.py" "$https" | tee "$work/h2-inbound-budget-tls.txt"
python3 "$work/src/tests/consumer/interop/server_publication_interop.py" "$https" | tee "$work/server-publication.txt"
python3 "$work/src/tests/consumer/interop/https_continue_interop.py" "$https" | tee "$work/https-continue.txt"
python3 "$work/src/tests/consumer/interop/http1_stage_interop.py" "$https" | tee "$work/http1-stage.txt"
python3 "$work/src/tests/consumer/interop/https_proxy_interop.py" "$https" | tee "$work/https-proxy.txt"
python3 "$work/src/tests/consumer/interop/wss_proxy_interop.py" "$https" | tee "$work/wss-proxy.txt"
python3 "$work/src/tests/consumer/interop/h2_tls_pool_interop.py" "$https" | tee "$work/h2-tls-pool.txt"
python3 "$work/src/tests/consumer/interop/h2_tls_opening_interop.py" "$https" | tee "$work/h2-tls-opening.txt"
python3 "$work/src/tests/consumer/interop/h2_tls_resolver_generation_interop.py" "$https" |
    tee "$work/h2-tls-resolver-generation.txt"
python3 "$work/src/tests/consumer/interop/h2_connect_tls_interop.py" "$https" | tee "$work/h2-connect-tls.txt"
build_consumer examples/tls_alpn_loopback alpn
python3 "$work/src/tests/consumer/interop/tls_alpn_interop.py" "$work/alpn-target/release/bin/main" | tee "$work/tls-alpn.txt"
python3 "$work/src/tests/consumer/interop/adaptive_pool_interop.py" "$work/alpn-target/release/bin/main" | tee "$work/adaptive-pool.txt"
python3 "$work/src/tests/consumer/interop/adaptive_resolver_generation_interop.py" "$work/alpn-target/release/bin/main" |
    tee "$work/adaptive-resolver-generation.txt"
python3 "$work/src/tests/consumer/interop/adaptive_retry_interop.py" "$work/alpn-target/release/bin/main" | tee "$work/adaptive-retry.txt"
python3 "$work/src/tests/consumer/interop/tls_route_profile_interop.py" "$work/alpn-target/release/bin/main" | tee "$work/tls-route-profile.txt"
(
    cd "$work/src/examples/tls_alpn_loopback"
    timeout -k 10s 600s cjpm test -j1 --target-dir "$work/alpn-target" --no-run --no-progress --no-color
) > "$work/h2-client-tls-build.log" 2>&1
h2_client_tls_cases=strictHttp2GracefulTlsPublicationKeepsOldBodyAcrossNewerConnection
h2_client_tls_cases+=,adaptiveHttp2GracefulTlsPublicationKeepsOldBodyAcrossNewerConnection
h2_client_tls_cases+=,strictHttp2SecurityReplacementRevokesHeldBodyAndRequiresNewTrust
h2_client_tls_cases+=,gracefulTlsRotationUsesTheAdmittedFactoryContext
h2_client_tls_cases+=,securityTlsRotationDeniesTheLateFactoryBeforeAnyTlsByte
h2_client_tls_cases+=,rapidTlsRotationsRetireKeysWithoutReopeningClosedSourceOnDnsChange
h2_client_tls_cases+=,mtlsIdentityRemovalRevokesOldBodyAndRestorationMakesFreshAuthenticatedExchange
OROS_H2_PUBLICATION_PEER="$work/src/tests/consumer/interop/h2_client_publication_interop.py" \
OROS_H2_SECURITY_PEER="$work/src/tests/consumer/interop/h2_client_security_interop.py" \
OROS_H2_FACTORY_PEER="$work/src/tests/consumer/interop/h2_client_factory_interop.py" \
OROS_H2_ROTATION_MATERIAL="$work/src/tests/consumer/interop/h2_client_rotation_material.py" \
OROS_H2_MTLS_PEER="$work/src/tests/consumer/interop/h2_client_mtls_rotation_interop.py" \
    timeout -k 2s 90s "$work/alpn-target/release/unittest_bin/oros_tls_alpn_loopback" \
    --filter="$h2_client_tls_cases" --no-progress --no-color --timeout-each=25s |
    tee "$work/h2-client-tls.txt"
grep -Fxq 'PASS h2-client-publication strict tls1.2->tls1.3 alpn=h2 bytes=262144 sibling=32' "$work/h2-client-tls.txt"
grep -Fxq 'PASS h2-client-publication adaptive tls1.2->tls1.3 alpn=h2 bytes=262144 sibling=32' "$work/h2-client-tls.txt"
grep -Fxq 'PASS h2-client-security strict generations=4 revoked=Closed(0) rejects=2' "$work/h2-client-tls.txt"
[[ $(grep -c '^PASS h2-client-' "$work/h2-client-tls.txt") == 4 ]]
[[ $(grep -Fxc 'TLS owners while old body held=2' "$work/h2-client-tls.txt") == 2 ]]
[[ $(grep -Fxc 'TLS owners after old body and wire retired=1' "$work/h2-client-tls.txt") == 2 ]]
[[ $(grep -Fxc 'TLS owners after whole pool retired=0' "$work/h2-client-tls.txt") == 3 ]]
[[ $(grep -Fxc 'TLS owners after trust rejection=1 physical=0' "$work/h2-client-tls.txt") == 1 ]]
grep -Fxq 'ORIGINAL graceful tls=TLSv1.2 alpn=h2 body=none terminal=close-notify' "$work/h2-client-tls.txt"
grep -Fxq 'ORIGINAL revoked raw-eof tls_bytes=0' "$work/h2-client-tls.txt"
grep -Fxq 'PEER PASS mode=graceful accepts=2 rejected_http_bytes=0' "$work/h2-client-tls.txt"
grep -Fxq 'PEER PASS mode=security accepts=2 rejected_http_bytes=0' "$work/h2-client-tls.txt"
grep -Fxq 'PASS h2-client-rapid tls=2..101 dns=2 preflights=101+1 closed-copy-count=102 online=0' "$work/h2-client-tls.txt"
grep -Fxq 'ANONYMOUS missing-client-certificate authenticated=false http=0' "$work/h2-client-tls.txt"
grep -Fxq 'RESTORED authenticated leaf=exact resumed=false bytes=4' "$work/h2-client-tls.txt"
grep -Fxq 'PEER PASS h2-mtls accepts=3' "$work/h2-client-tls.txt"
# Only the external-key consumer opts into the process provider. The pinned
# CJPM needs the same two cfg values during dependency scanning as compilation.
(
    export OROS_PROCESS_CJC=$(command -v cjc)
    export PATH="$work/src/src/platforms/linux/process-cfg:$PATH"
    build_consumer tests/interop/tls_external_key external-key
)
python3 "$work/src/tests/consumer/interop/tls_external_key_interop.py" "$work/external-key-target/release/bin/main" | tee "$work/external-key.txt"
bash "$work/src/tests/interop/tls_external_key/validate_pending.sh" "$work/pending-key" | tee "$work/tls-pending-key.txt"
negative="$work/tls-external-callbacks-negative.log"
status=0
(cd "$work/src" && cjc --diagnostic-format=noColor --error-count-limit all --output-type=staticlib \
    --import-path="$work/external-key-target/release" tests/consumer/negative/tls_external_callbacks.cj \
    -o "$work/forbidden-tls-callbacks.a") > "$negative" 2>&1 || status=$?
[[ $status == 1 && $(grep -c '^error:' "$negative") == 2 ]]
grep -Fxq "error: can not access field 'signer'" "$negative"
grep -Fxq "error: can not access field 'decryptor'" "$negative"
printf '%s\n' 'PASS opaque TLS callback surface'
check_tls_copy
(cd "$work/native" && sha256sum liboros_linux_native.a
 cd "$OROS_TLS_NATIVE_DIR" && sha256sum liboros_tls_awslc.a
 cd "$OROS_HTTP_CRYPTO_DIR" && sha256sum liboros_http_crypto_native.a
 cd "$work/files-native/archive" && sha256sum liboros_http_files_native.a) > "$work/archives.sha256"
(cd "$work/src" && sha256sum --quiet -c "$work/inputs.sha256")
printf '%s\n' 'PASS independent DNS, TCP race, HTTP/1.1 and HTTP/2 gzip/SSE, WebSocket and HTTPS; only WebSocket selects system libcrypto'
