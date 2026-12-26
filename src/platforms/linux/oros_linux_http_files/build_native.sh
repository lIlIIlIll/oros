#!/usr/bin/env bash
# Builds the optional file-service archive for the Linux target.
#
# This archive is not part of the default `oros` or `oros_linux` build. A
# consumer selects it by building this script's output and passing the archive
# to the linker alongside `oros_linux_http_files`.
set -euo pipefail

if (($# != 1)); then
    printf 'Usage: bash %s <new-output-directory>\n' "$0" >&2
    exit 2
fi
if [[ $(uname -s) != Linux ]]; then
    printf 'The file-service provider builds only on Linux\n' >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "$0")" && pwd)
mkdir -m 700 -- "$1"
out=$(cd -- "$1" && pwd)
cc -std=c17 -O2 -g -Wall -Wextra -Werror \
    -fdebug-prefix-map="$root"=. -fdebug-prefix-map="$PWD"=. \
    -c "$root/native/oros_http_files.c" -o "$out/oros_http_files.o"
# The selected object must expose precisely the v2 ABI; no old download
# entry, independent directory owner or qualification witness may leak.
expected=(oros_http_files_abi_version oros_http_files_classify_errno
    oros_http_files_upload_begin oros_http_files_upload_write
    oros_http_files_upload_prepare oros_http_files_upload_publish oros_http_files_upload_abort)
definitions=$(nm -g --defined-only "$out/oros_http_files.o" | awk 'NF == 3 {print $3}' | LC_ALL=C sort)
if [[ $definitions != "$(printf '%s\n' "${expected[@]}" | LC_ALL=C sort)" ]]; then
    printf 'Unexpected file-service v2 exports:\n%s\n' "$definitions" >&2
    exit 1
fi
ar rcsD "$out/liboros_http_files_native.a" "$out/oros_http_files.o"
cp -- "$root/../../../../LICENSE" "$out/LICENSE"
