#!/usr/bin/env bash
# Reconsume a trusted protocol run's managed static packages with the actual
# Linux archive from relocated.sh and the separately verified TLS delivery.
set -euo pipefail
umask 077
if (( $# != 4 )); then
    echo 'Usage: bash tests/supplemental/wirestack-relocated.sh PROTOCOL_RUN TLS_RELEASE BASE_INSTALL NEW_DIRECTORY' >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
run=$(realpath -e -- "$1")
tls=$(realpath -e -- "$2")
base=$(realpath -e -- "$3")
mkdir -m 700 -- "$4"
work=$(realpath -e -- "$4")
mkdir "$work/tmp" "$work/stage" "$work/app"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp" LC_ALL=C PYTHONDONTWRITEBYTECODE=1
unset LIBRARY_PATH OROS_NATIVE_DIR OROS_TLS_NATIVE_DIR PYTHONOPTIMIZE
cjc -v > "$work/sdk.txt"
cmp "$work/sdk.txt" "$run/sdk.txt"
grep -Eq '^Cangjie Compiler: 1\.3\.0(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)? \(cjnative\)$' "$work/sdk.txt"
grep -Fxq 'Target: x86_64-unknown-linux-gnu' "$work/sdk.txt"
[[ $(uname -sm) == 'Linux x86_64' ]]
(cd "$root" && sha256sum --quiet --strict -c "$run/inputs.sha256")
cmp "$tls/SHA256SUMS" "$run/tls-input/SHA256SUMS"
(cd "$tls" && sha256sum --quiet --strict -c SHA256SUMS)
python3 -B "$root/tests/supplemental/wirestack_sources.py" "$run" "$base"
for module in oros oros_linux oros_awslc; do
    mkdir "$work/stage/$module"
    producer="$run/https-target/release/$module"
    for object in "$producer"/*.cjo; do
        package=$(basename "$object" .cjo)
        [[ $package != oros.testing ]] || continue
        cp -- "$object" "$producer/lib$package.a" "$work/stage/$module/"
    done
done
mkdir "$work/stage/native"
cp -- "$base/native/liboros_linux_native.a" "$tls/lib/liboros_tls_awslc.a" "$work/stage/native/"
(
    cd "$work/stage"
    grep -E '  native/liboros_linux_native\.a$' "$base/SHA256SUMS" | sha256sum --quiet --strict -c -
    cd native
    grep -E '  liboros_tls_awslc\.a$' "$run/archives.sha256" | sha256sum --quiet --strict -c -
)
cp -r -- "$tls/licenses" "$work/stage/"
(cd "$root" && cp --parents -- LICENSE THIRD_PARTY_NOTICES.md third_party/rfc7541/LICENSE \
    third_party/public_suffix/{LICENSE.MPL-2.0,public_suffix_list.dat,source.json,generate.py} \
    src/core/src/http/public_suffix_data.cj third_party/yjson/{LICENSE,THIRD_PARTY_NOTICES.md} "$work/stage/")
(cd "$work/stage" && python3 -B third_party/public_suffix/generate.py --check)
(cd "$work/stage" && find . -type f -print0 | sort -z | xargs -0 sha256sum) > "$work/installation.sha256"
mv -- "$work/stage" "$work/lib"
mkdir "$work/app/src"
for input in "$run/src/examples/tls_alpn_loopback/src/"*.cj; do
    [[ $input == *_test.cj ]] || cp -- "$input" "$work/app/src/"
done
cat > "$work/app/cjpm.toml" <<'MANIFEST'
[package]
  name = "oros_tls_alpn_loopback"
  version = "1.0.0"
  cjc-version = "1.3.0"
  output-type = "executable"
  compile-option = "-O2"
  link-option = "-lstdc++ -lpthread -ldl -lm"
[target.x86_64-unknown-linux-gnu.bin-dependencies]
  path-option = ["../lib/oros", "../lib/oros_linux", "../lib/oros_awslc"]
[ffi.c]
  oros_linux_native = { path = "../lib/native" }
  oros_tls_awslc = { path = "../lib/native" }
MANIFEST
cd "$work"
(cd app && timeout -k 5s 180s cjpm build -j1 --verbose --target-dir "$work/out") > build.log 2>&1
python3 -B - "$work/out" "$work/build.log" <<'PY'
import json, shlex, sys
from pathlib import Path
profiles = json.loads((Path(sys.argv[1]) / '.cjpm-history').read_bytes())['resolves']
app = [row for row in profiles if row['fullName'] == 'oros_tls_alpn_loopback']
if len(app) != 1 or '-O2' not in shlex.split(app[0].get('compile-option', '')):
    raise SystemExit('relocated TLS consumer missing -O2 in .cjpm-history')
lines = [l for l in Path(sys.argv[2]).read_text(errors='replace').splitlines()
         if l.startswith('Compiling package `oros_tls_alpn_loopback`:') and ' cjc ' in l]
if len(lines) != 1 or '-O2' not in shlex.split(lines[0].split(' cjc ', 1)[1]):
    raise SystemExit('relocated TLS consumer missing -O2 in cjc command')
PY
exe="$work/out/release/bin/main"
readelf -d "$exe" > dynamic.txt
nm "$exe" > symbols.txt
grep -Eq ' T oros_tls_engine_handshake_step$' symbols.txt
if grep -Eq 'NEEDED.*(libssl|libcrypto|wirestack|liboros)' dynamic.txt ||
    grep -Eq 'oros[.$_]testing| T ol_test_' symbols.txt; then
    echo 'Unexpected dependency in the installed TLS application' >&2
    exit 1
fi
for peer in tls_alpn adaptive_pool; do
    timeout -k 5s 180s python3 -B "$run/src/tests/consumer/interop/${peer}_interop.py" "$exe" > "$peer.txt"
    grep -q '^PASS ' "$peer.txt"
    cmp "$peer.txt" "$run/${peer//_/-}.txt"
done
(cd lib && sha256sum --quiet --strict -c ../installation.sha256)
sha256sum installation.sha256 app/cjpm.toml app/src/*.cj out/release/bin/main tls_alpn.txt adaptive_pool.txt > relocation.sha256
echo 'PASS relocated oros + oros_linux + oros_awslc: exact ALPN and adaptive pool results'
