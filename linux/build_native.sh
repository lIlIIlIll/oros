#!/usr/bin/env bash
set -euo pipefail

if (($# != 1)); then
    printf 'Usage: bash %s <new-output-directory>\n' "$0" >&2
    exit 2
fi
if [[ $(uname -s) != Linux ]]; then
    printf 'The experimental POSIX file provider builds only on Linux\n' >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "$0")" && pwd)
mkdir -m 700 -- "$1"
out=$(cd -- "$1" && pwd)
# Keep consumer interposition and test-only entry points out of this archive;
# see the root validate.sh for the instrumented build, which defines
# OL_TEST_PROBES.
# `-fdebug-prefix-map` keeps this machine's paths out of the debug info and
# makes two builds under different directories byte-identical; `ar D` drops
# the archive's member timestamps. Both values are needed: the source root
# appears in DW_AT_name, and the invocation directory in DW_AT_comp_dir, so
# mapping only one of them still leaks the run's directory. Measured, not
# assumed.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -fdebug-prefix-map="$root"=. -fdebug-prefix-map="$PWD"=. \
    -c "$root/native/ol_native.c" -o "$out/ol_native.o"
# The stream lane has no test-only entry points, so it ships in the release
# archive; its probe lives in the consumer tree.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -fdebug-prefix-map="$root"=. -fdebug-prefix-map="$PWD"=. \
    -c "$root/native/ol_stream.c" -o "$out/ol_stream.o"
# A release archive must not export test-only readers even if one is added later.
if nm --defined-only "$out"/*.o | grep -Eq '[[:space:]]T ol_engine_handshake_bytes$'; then
    printf 'Release archive exports a test-only probe\n' >&2
    exit 1
fi
ar rcsD "$out/liboros_linux_native.a" "$out/ol_native.o" "$out/ol_stream.o"
