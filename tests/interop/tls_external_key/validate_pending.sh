#!/usr/bin/env bash
set -euo pipefail
[[ $# == 1 ]] || { echo 'usage: validate_pending.sh NEW_WORKDIR' >&2; exit 2; }
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd)
OROS_NATIVE_DIR=$(cd -- "${OROS_NATIVE_DIR:?set the built Linux archive directory}" && pwd)
OROS_TLS_NATIVE_DIR=$(cd -- "${OROS_TLS_NATIVE_DIR:?set the built AWS-LC archive directory}" && pwd)
export OROS_NATIVE_DIR OROS_TLS_NATIVE_DIR
mkdir -m 700 -- "$1"
work=$(cd -- "$1" && pwd)
(cd -- "$OROS_TLS_NATIVE_DIR" && sha256sum liboros_tls_awslc.a) > "$work/archive.sha256"
module="$work/tests/interop/tls_external_key"
mkdir -p -m 700 "$module" "$work/src/platforms" "$work/src/providers" "$work/witness" "$work/tmp"
export OROS_TLS_PENDING_WITNESS_DIR="$work/witness"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp" PYTHONDONTWRITEBYTECODE=1
unset PYTHONOPTIMIZE
ln -s -- "$root/src/core" "$work/src/core"
ln -s -- "$root/src/platforms/linux" "$work/src/platforms/linux"
ln -s -- "$root/src/providers/tls" "$work/src/providers/tls"
cp -R -- "$root/tests/interop/tls_external_key/src" "$module/"
cc -std=c17 -Wall -Wextra -Werror -I "$root/src/providers/tls/native/aws_lc" \
    -c "$root/tests/consumer/native/tls_pending_key.c" -o "$work/witness/witness.o"
ar rcs "$work/witness/liboros_tls_pending_witness.a" "$work/witness/witness.o"
wraps='--wrap=oros_tls_engine_handshake_step --wrap=oros_tls_engine_fail_external_signature --wrap=oros_tls_engine_destroy'
awk -v wraps="$wraps" '
    /^  link-option = / { sub(/"$/, " " wraps "\""); found++ }
    { print }
    END {
        if (found != 1) exit 1
        print "  oros_tls_pending_witness = { path = \"${OROS_TLS_PENDING_WITNESS_DIR}\" }"
    }
' "$root/tests/interop/tls_external_key/cjpm.toml" > "$module/cjpm.toml"
(
    cd -- "$module" || exit 1
    export OROS_PROCESS_CJC=$(command -v cjc)
    export PATH="$root/src/platforms/linux/process-cfg:$PATH"
    timeout -k 10s 600s cjpm build -j1 --target-dir "$work/target"
) > "$work/build.log" 2>&1 || {
    tail -n 40 "$work/build.log" >&2
    exit 1
}
binary="$work/target/release/bin/main"
nm "$binary" > "$work/symbols.log"
for symbol in handshake_step fail_external_signature destroy; do
    grep -Eq " T __wrap_oros_tls_engine_${symbol}$" "$work/symbols.log"
done
python3 "$root/tests/consumer/interop/tls_pending_key_interop.py" "$binary" | tee "$work/peer.log"
