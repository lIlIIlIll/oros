#!/usr/bin/env bash
# Builds the optional WebSocket handshake crypto archive for Linux.
#
# The archive links the system `libcrypto`; it is not part of the default
# `oros` build and `oros.http` never imports it. A consumer selects it by
# building this output and passing the archive to the linker alongside
# `oros_linux_http_crypto`.
set -euo pipefail

if (($# != 1)); then
    printf 'Usage: bash %s <new-output-directory>\n' "$0" >&2
    exit 2
fi
if [[ $(uname -s) != Linux ]]; then
    printf 'The WebSocket crypto provider builds only on Linux\n' >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "$0")" && pwd)
mkdir -m 700 -- "$1"
out=$(cd -- "$1" && pwd)
# `pkg-config` supplies the platform's libcrypto include and link flags; the
# archive is static, so only the object is produced here.
cflags=$(pkg-config --cflags libcrypto 2>/dev/null || true)
cc -std=c17 -O2 -g -Wall -Wextra -Werror $cflags \
    -fdebug-prefix-map="$root"=. -fdebug-prefix-map="$PWD"=. \
    -c "$root/native/oros_http_crypto.c" -o "$out/oros_http_crypto.o"
expected=(oros_http_crypto_abi_version oros_http_crypto_random oros_http_crypto_sha1_base64)
definitions=$(nm -g --defined-only "$out/oros_http_crypto.o" | awk '{print $3}')
for symbol in "${expected[@]}"; do
    if ! grep -qx "$symbol" <<< "$definitions"; then
        printf 'Missing crypto symbol %s\n' "$symbol" >&2
        exit 1
    fi
done
ar rcsD "$out/liboros_http_crypto_native.a" "$out/oros_http_crypto.o"
# The link requirement travels with the archive so an unselected build never
# acquires it silently.
printf '%s\n' '-lcrypto' > "$out/link-options.txt"
cp -- "$root/../../../../LICENSE" "$out/LICENSE"
