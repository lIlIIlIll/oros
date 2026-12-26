#!/usr/bin/env bash
# The relocated install and the hash-pinned prior source are the only library inputs.
set -euo pipefail
if (($# != 3)); then
    printf 'Usage: %s INSTALL YYJSON_0_11_1_TAR_GZ NEW_WORK\n' "$0" >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "$0")/../../.." && pwd)
install=$(realpath -- "$1")
prior=$(realpath -- "$2")
printf '610a38a5e59192063f5f581ce0c3c1869971c458ea11b58dfe00d1c8269e255d  %s\n' "$prior" | sha256sum --check --strict --status
mkdir -m 700 -- "$3"
work=$(cd -- "$3" && pwd)
cc=${CC:-clang}
for member in yyjson.c yyjson.h; do
    tar -xOf "$prior" "yyjson-0.11.1/src/$member" > "$work/$member"
done
"$cc" -std=c17 -O2 -c "$work/yyjson.c" -o "$work/prior.o"
"$cc" -std=c17 -O2 -Wall -Wextra -Werror -DOL_COLINK -I"$install/include" -I"$work" \
    -c "$root/tests/consumer/json_native/test_installed_yyjson.c" -o "$work/check.o"
lib=$install/lib/oros_json_yyjson
for mode in archive dynamic; do
    if [[ $mode == archive ]]; then
        libs=("$install/lib/native/libol_json_yyjson.a" "$install/lib/native/libol_json_primitives.a")
    else
        : "${CANGJIE_HOME:?load the target Daily SDK}"
        libs=("$lib/liboros_json_yyjson.so"
              -Wl,--whole-archive "$install/lib/native/libol_json_primitives.a" -Wl,--no-whole-archive
              "$CANGJIE_HOME/lib/linux_x86_64_cjnative/libclang_rt-builtins.a" -Wl,--export-dynamic)
    fi
    "$cc" "$work/check.o" "$work/prior.o" "${libs[@]}" -Wl,--allow-shlib-undefined -lm -o "$work/$mode"
    LD_BIND_NOW=1 LD_LIBRARY_PATH="$lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        timeout 15s "$work/$mode" > "$work/$mode.log"
    grep -Fxq 'PASS installed yyjson C ABI' "$work/$mode.log"
    printf 'PASS independent yyjson co-link %s\n' "$mode"
done
