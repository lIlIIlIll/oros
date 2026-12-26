#!/usr/bin/env bash
# Native qualification of the selected archive plus the production file worker.
set -euo pipefail
ulimit -c 0
if (($# != 1)); then
    printf 'Usage: bash %s <new-output-directory>\n' "$0" >&2
    exit 2
fi
module=$(cd -- "$(dirname -- "$0")" && pwd)
mkdir -m 700 -- "$1"
out=$(cd -- "$1" && pwd)
mkdir -m 700 -- "$out/tmp" "$out/root" "$out/root/nested"
export TMPDIR="$out/tmp" TMP="$out/tmp" TEMP="$out/tmp"
bash "$module/build_native.sh" "$out/archive"
bash "$module/../build_native.sh" "$out/provider"
printf '\000\375\012' > "$out/root/nested/report.bin"
ln -s nested "$out/root/alias"
ln -s nested/report.bin "$out/root/link.bin"
cc -std=c17 -O2 -Wall -Wextra -Werror -pthread -I "$module/native" \
    "$module/../../../../tests/consumer/native/http_files_confined_open.c" "$out/archive/liboros_http_files_native.a" \
    "$out/provider/liboros_linux_native.a" -Wl,--wrap=syscall -Wl,--wrap=openat -Wl,--wrap=fstatat -o "$out/confined-open"
timeout -k 1s 10s "$out/confined-open" "$out/root" "$out/retained-root" | tee "$out/confined-open.log"
