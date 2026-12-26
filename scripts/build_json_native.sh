#!/usr/bin/env bash
set -euo pipefail

if (($# < 2)) || [[ $(uname -s) != Linux || $(uname -m) != x86_64 ]]; then
    printf 'Usage (Linux x86_64): bash %s NEW_OUTPUT {primitives|custom|yyjson|formats}...\n' "$0" >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
destination=$1
shift
for component in "$@"; do
    case "$component" in primitives|custom|yyjson|formats) ;; *) printf 'Unknown JSON component: %s\n' "$component" >&2; exit 2;; esac
done
mkdir -m 700 -- "$destination"
out=$(cd -- "$destination" && pwd)
cc=${CC:-clang}
ar=${AR:-ar}
primitives=$root/src/json/json_native_primitives/native
vendor=$root/third_party/yyjson
flags=(-std=c17 -O2 -fPIC -Wall -Wextra -Werror "-ffile-prefix-map=$root=." -I"$primitives")
build_primitives() {
    [[ ! -f $out/libol_json_primitives.a ]] || return 0
    local unit
    for unit in scanner writer_format limits tape; do
        "$cc" "${flags[@]}" -c "$primitives/ol_json_${unit}.c" -o "$out/$unit.o"
    done
    # The standalone shortest-roundtrip formatter uses only local vendor symbols.
    "$cc" "${flags[@]}" -I"$vendor" -Wno-unused-function -c "$primitives/ol_json_float_format.c" -o "$out/float_format.o"
    "$ar" rcsD "$out/libol_json_primitives.a" "$out"/{scanner,writer_format,limits,tape,float_format}.o
}

for component in "$@"; do
    case "$component" in
        primitives) build_primitives ;;
        custom)
            build_primitives
            "$cc" "${flags[@]}" -c "$root/src/json/json_native/native/ol_json_compact.c" -o "$out/custom.o"
            "$cc" "${flags[@]}" -c "$root/src/json/json_native/native/ol_json_compact_stats.c" -o "$out/custom_stats.o"
            "$ar" rcsD "$out/libol_json_custom.a" "$out"/{custom,custom_stats}.o
            ;;
        yyjson)
            build_primitives
            "$cc" "${flags[@]}" -I"$vendor" -c "$root/src/json/json_yyjson/native/ol_json_yyjson.c" -o "$out/yyjson_adapter.o"
            "$cc" -std=c17 -O2 -fPIC -fvisibility=hidden -Wall -Wextra -c "$vendor/yyjson.c" -o "$out/yyjson_vendor.o"
            # Do not alter official source bytes. Isolate both the definitions and
            # the adapter's references even when another yyjson is linked statically.
            nm -g --defined-only "$out/yyjson_vendor.o" |
                awk '$NF ~ /^(unsafe_)?yyjson_/ { print $NF, "ol_vendor_" $NF }' > "$out/yyjson-symbols.map"
            [[ -s $out/yyjson-symbols.map ]]
            for unit in yyjson_adapter yyjson_vendor; do
                "${OBJCOPY:-objcopy}" --redefine-syms="$out/yyjson-symbols.map" "$out/$unit.o"
            done
            "$ar" rcsD "$out/libol_json_yyjson.a" "$out"/{yyjson_adapter,yyjson_vendor}.o
            ;;
        formats)
            pkg-config --exists libidn2
            read -r -a idn_flags <<< "$(pkg-config --cflags libidn2)"
            "$cc" "${flags[@]}" "${idn_flags[@]}" -c "$root/src/json/json_schema_formats/native/ol_schema_formats.c" -o "$out/schema_formats.o"
            "$ar" rcsD "$out/libol_json_schema_formats.a" "$out/schema_formats.o"
            ;;
    esac
done
