#!/usr/bin/env bash
# Consumer only: the input is a verified wirestack-relocated.sh installation, not a checkout.
set -euo pipefail
umask 077
if [[ $# != 4 || ! $2 =~ ^[a-f0-9]{64}$ || ! $3 =~ ^(network|soak)$ ]]; then
    echo 'usage: build.sh INSTALLATION MANIFEST_SHA256 network|soak NEW_OUTPUT' >&2
    exit 2
fi
root=$(cd "$(dirname "$0")/../.." && pwd -P)
install=$(realpath -e "$1")
work=$(realpath -m "$4")
[[ $work != "$root" && $work != "$root/"* && $work != "$install/"* ]]
mkdir "$work"
mkdir -p "$work/tmp" "$work/app/src"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp"
cd "$work"
cjc -v > sdk.txt
cmp sdk.txt "$install/sdk.txt"
grep -Eq '^Cangjie Compiler: 1\.3\.0(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)? \(cjnative\)$' sdk.txt
grep -Fxq 'Target: x86_64-unknown-linux-gnu' sdk.txt
cp "$install/installation.sha256" .
printf '%s  installation.sha256\n' "$2" | sha256sum --check --strict -
cp -R "$install/lib" .
(cd lib; sha256sum --check --strict --quiet ../installation.sha256)
find lib ! -type d -printf './%P\n' | LC_ALL=C sort > members
cut -c67- installation.sha256 | LC_ALL=C sort | cmp - members
if find lib -type l -print -quit | grep -q .; then exit 1; fi
cp "$root/bench/network/build.sh" .
if [[ $3 == network ]]; then
    name=oros_delivery_bench
    cp "$root/bench/network/main.cj" "$root/bench/src/"{tcp_partial,http1_keep_alive,operation_context}.cj app/src/
    cp "$root/bench/network/stdx.cj" .
else
    name=oros_network_soak
    cp "$root/bench/soak/src/"*.cj app/src/
fi
cat > app/cjpm.toml <<EOF
[package]
name = "$name"
version = "1.0.0"
cjc-version = "1.3.0"
output-type = "executable"
compile-option = "-O2 --trimpath=$work"
link-option = "-lstdc++ -lpthread -ldl -lm"
[target.x86_64-unknown-linux-gnu.bin-dependencies]
path-option = ["../lib/oros", "../lib/oros_linux", "../lib/oros_awslc"]
[ffi.c]
oros_linux_native = { path = "../lib/native" }
EOF
if [[ $3 == soak ]]; then
    echo 'oros_tls_awslc = { path = "../lib/native" }' >> app/cjpm.toml
fi
sha256sum build.sh sdk.txt installation.sha256 app/src/*.cj app/cjpm.toml > inputs.sha256
(cd app; timeout -k 5s 300s cjpm build -j1 --target-dir "$work/target") > build.log 2>&1
cp target/release/bin/main "$3"
nm --defined-only "$3" > symbols.txt
readelf -d "$3" > dynamic.txt
grep -Eq ' T ol_net_new$' symbols.txt
if grep -Eq ' T ol_test_|oros[.$_]testing' symbols.txt || grep -Eq 'NEEDED.*(liboros|libssl|libcrypto)' dynamic.txt; then exit 1; fi
if [[ $3 == soak ]]; then
    grep -Eq ' T oros_tls_engine_handshake_step$' symbols.txt
else
    if grep -Eq ' T oros_tls_' symbols.txt; then exit 1; fi
    stdx=${CANGJIE_STDX_PATH:?select the same SDK static stdx directory}
    sha256sum stdx.cj >> inputs.sha256
    (cd "$stdx"; sha256sum *.a *.cjo) > stdx.sha256
    mkdir -p control/src
    { echo 'package http_control'; cat stdx.cj; } > control/src/main.cj
    cat > control/cjpm.toml <<EOF
[package]
name = "http_control"
version = "1.0.0"
cjc-version = "1.3.0"
output-type = "executable"
compile-option = "-O2 --trimpath=$work"
[target.x86_64-unknown-linux-gnu.bin-dependencies]
path-option = ["$stdx"]
EOF
    (cd control; timeout 120 cjpm build -j1) > stdx.log 2>&1
    cp control/target/release/bin/main reference
    (cd "$stdx"; sha256sum --quiet --strict -c "$work/stdx.sha256")
    sha256sum reference stdx.sha256 > reference.sha256
fi
(cd lib; sha256sum --check --strict --quiet ../installation.sha256)
sha256sum --check --quiet --strict inputs.sha256
sha256sum "$3" inputs.sha256 > executable.sha256
printf 'PASS installed %s build\n' "$3"
