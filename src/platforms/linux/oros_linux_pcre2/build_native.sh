#!/usr/bin/env bash
set -euo pipefail
if [[ $# != 1 || $(uname -s) != Linux ]]; then
    printf 'Usage on Linux: bash %s <new-output-directory>\n' "$0" >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "$0")" && pwd)
mkdir -m 700 -- "$1"
out=$(cd -- "$1" && pwd)
cc -std=c17 -O2 -Wall -Wextra -Werror -c "$root/native/ol_pcre2.c" -o "$out/ol_pcre2.o"
ar rcsD "$out/liboros_pcre2_native.a" "$out/ol_pcre2.o"
cp -- "$root/../../../../LICENSE" "$out/LICENSE"
