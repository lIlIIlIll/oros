#!/usr/bin/env bash
set -euo pipefail

if (($# != 2)); then
    printf 'Usage: bash %s NEW_WORK YYJSON_0_11_1_TAR_GZ\n' "$0" >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "$0")/../../.." && pwd)
prior=$(realpath -- "$2")
printf '610a38a5e59192063f5f581ce0c3c1869971c458ea11b58dfe00d1c8269e255d  %s\n' "$prior" | sha256sum --check --strict --status
mkdir -m 700 -- "$1"
work=$(cd -- "$1" && pwd)
mkdir "$work/tmp"
export TMPDIR=$work/tmp TMP=$work/tmp TEMP=$work/tmp
export OL_REAL_CC=${CC:-clang}
cat > "$work/cc-sanitized" <<'SH'
#!/usr/bin/env bash
exec "$OL_REAL_CC" -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer "$@"
SH
chmod 700 "$work/cc-sanitized"
export CC=$work/cc-sanitized ASAN_OPTIONS=detect_leaks=1 UBSAN_OPTIONS=halt_on_error=1
bash "$root/scripts/build_json_native.sh" "$work/archives" custom yyjson
build=$work/archives
sources=$root/tests/consumer/json_native
primitives=$root/src/json/json_native_primitives/native
yyjson=$root/src/json/json_yyjson/native
vendor=$root/third_party/yyjson
flags=(-std=c17 -O1 -Wall -Wextra -Werror -I"$primitives" -I"$yyjson" -I"$vendor")

"$CC" "${flags[@]}" "$sources/test_json_scanner.c" "$build/libol_json_primitives.a" -lm -o "$work/scanner"
"$CC" "${flags[@]}" "$sources/test_json_compact.c" "$build/libol_json_custom.a" "$build/libol_json_primitives.a" -lm -o "$work/custom"
"$CC" "${flags[@]}" -DOL_TESTING -c "$yyjson/ol_json_yyjson.c" -o "$work/yyjson-probed.o"
"${OBJCOPY:-objcopy}" --redefine-syms="$build/yyjson-symbols.map" "$work/yyjson-probed.o"
"$CC" "${flags[@]}" -DOL_TESTING "$sources/test_json_yyjson.c" "$work/yyjson-probed.o" \
    "$build/libol_json_yyjson.a" "$build/libol_json_primitives.a" -lm -o "$work/yyjson"
"$CC" "${flags[@]}" -DOL_FUZZ_STANDALONE -c "$sources/fuzz_json_semantics.c" -o "$work/fuzz.o"
"${OBJCOPY:-objcopy}" --redefine-syms="$build/yyjson-symbols.map" "$work/fuzz.o"
"$CC" "$work/fuzz.o" "$build/libol_json_custom.a" "$build/libol_json_yyjson.a" \
    "$build/libol_json_primitives.a" -lm -o "$work/fuzz"
"$CC" "${flags[@]}" -g -fsanitize=fuzzer-no-link -c "$sources/fuzz_json_semantics.c" -o "$work/libfuzzer.o"
"${OBJCOPY:-objcopy}" --redefine-syms="$build/yyjson-symbols.map" "$work/libfuzzer.o"
"$CC" -fsanitize=fuzzer "$work/libfuzzer.o" "$build/libol_json_custom.a" "$build/libol_json_yyjson.a" \
    "$build/libol_json_primitives.a" -lm -o "$work/libfuzzer"

# Both vendor implementations are in this final process, not compared as isolated runs.
for file in yyjson.c yyjson.h; do
    tar -xOf "$prior" "yyjson-0.11.1/src/$file" > "$work/$file"
    [[ -s $work/$file ]]
done
"$CC" -std=c17 -O1 -c "$work/yyjson.c" -o "$work/prior-yyjson.o"
"$CC" -std=c17 -O1 -Wall -Wextra -Werror -DOL_TESTING -I"$work" -I"$primitives" -I"$yyjson" \
    "$sources/test_yyjson_colink.c" "$work/prior-yyjson.o" "$work/yyjson-probed.o" "$build/libol_json_yyjson.a" \
    "$build/libol_json_primitives.a" -lm -o "$work/colink"
readelf --wide --symbols "$work/colink" > "$work/colink.symbols"
grep -E '[[:space:]]yyjson_version$' "$work/colink.symbols" >/dev/null
grep -E '[[:space:]]ol_vendor_yyjson_version$' "$work/colink.symbols" >/dev/null
nm "$work/custom" > "$work/custom.symbols"
nm "$work/yyjson" > "$work/yyjson.symbols"
if grep -Eq '[[:space:]]ol_yyjson_' "$work/custom.symbols" ||
   grep -Eq '[[:space:]]ol_compact_parse' "$work/yyjson.symbols"; then
    printf 'Cross-backend symbol leaked into a standalone consumer\n' >&2
    exit 1
fi

for program in scanner custom yyjson; do
    timeout 15s "$work/$program" > "$work/$program.log" 2>&1
    printf 'PASS json-native-%s ASan+UBSan\n' "$program"
done
timeout 15s "$work/colink" 0x000c00 0x000b01 > "$work/colink.log" 2>&1
printf 'PASS json-native-colink ASan+UBSan\n'
OL_JSON_NUMERIC_FORCE_SCALAR=1 timeout 15s "$work/scanner" > "$work/scalar.log" 2>&1
printf 'PASS json-native-scalar ASan+UBSan\n'
timeout 45s "$work/fuzz" 10000 > "$work/fuzz.log" 2>&1
printf 'PASS json-native-differential ASan+UBSan seed=6a09e667f3bcc909 cases=10000\n'
mkdir "$work/seed"
printf '%s' '[0,-0.0,1E+003,9223372036854775808,true,null,"\uD83D\uDE00"]' > "$work/seed/mixed"
printf '%s' '{"name":1,"\u006eame":2}' > "$work/seed/decoded-duplicate"
(
    cd "$work"
    sha256sum seed/* > seed.sha256
    timeout 45s ./libfuzzer seed -runs=20000 -seed=2885301 -max_len=512 -artifact_prefix=./ > libfuzzer.log 2>&1
    grep -aq '^Done 20000 runs ' libfuzzer.log
)
printf 'PASS json-native-libfuzzer ASan+UBSan seed=2885301 cases=20000\n'
