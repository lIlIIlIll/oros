#!/usr/bin/env bash
# Run from a trimmed source snapshot; consumers below see only installed artifacts.
set -euo pipefail
if (($# != 3)); then
    printf 'Usage: bash %s NEW_WORK COMBINED_OROS_DIRECTORY NEW_INSTALL\n' "$0" >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
combined=$(realpath -- "$2")
mkdir -m 700 -- "$1" "$3"
work=$(cd -- "$1" && pwd)
install=$(cd -- "$3" && pwd)
mkdir "$work/tools" "$work/tmp" "$install/lib" "$install/include"
export TMPDIR=$work/tmp TMP=$work/tmp TEMP=$work/tmp
export OROS_JSON_NATIVE_DIR=$work/native
{
    "${CC:-clang}" --version | sed -n '1p'
    "${CC:-clang}" -dumpmachine
    "${AR:-ar}" --version | sed -n '1p'
    "${OBJCOPY:-objcopy}" --version | sed -n '1p'
    nm --version | sed -n '1p'
    printf 'libidn2='
    pkg-config --modversion libidn2
} > "$work/toolchain.log"
bash "$root/scripts/build_json_native.sh" "$OROS_JSON_NATIVE_DIR" custom yyjson formats > "$work/native-build.log" 2>&1
printf 'PASS optional C archive build\n' >> "$work/native-build.log"

# Stable relative package inputs are needed for file-private CJC identities.
OROS_JSON_REAL_CJC=$(type -P cjc)
export OROS_JSON_REAL_CJC
cat > "$work/tools/cjc" <<'SH'
#!/usr/bin/env bash
set -eu
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
    [[ ${args[i]} == -p ]] || continue
    i=$((i + 1))
    args[i]=$(realpath --relative-to="$PWD" -- "${args[i]}")
done
exec "$OROS_JSON_REAL_CJC" "${args[@]}"
SH
chmod 700 "$work/tools/cjc"
export PATH="$work/tools:$PATH"

for pkg in json/json_macros json/json_algorithms json/json_backends json/json_native_primitives json/json_native_accel json/json_native json/json_yyjson json/json_schema_formats; do
    name=oros_$pkg
    # Keep core dependency scans serial, just as in the parent packaging gate.
    (cd "$root/$pkg"; timeout -k 10s 600s cjpm build -j1 --target-dir "$work/optional-target") > "$work/$pkg.log" 2>&1
    dir=$work/optional-target/release/$name
    case "$pkg" in
        json/json_macros) file="lib-macro_$name.so" ;;
        json/json_native|json/json_yyjson|json/json_schema_formats) file="lib$name.so" ;;
        *) file="lib$name.a" ;;
    esac
    producer=$work/producer/$name
    mkdir -p "$producer"
    # Capture this root product before another CJPM root can rebuild the same
    # dependency in optional-target with different import/optimization flags.
    mv -- "$dir/$name.cjo" "$dir/$file" "$producer/"
    mkdir "$install/lib/$name"
    cp -- "$producer/$name.cjo" "$producer/$file" "$install/lib/$name/"
done
mkdir "$install/lib/native"
cp -- "$OROS_JSON_NATIVE_DIR"/lib*.a "$install/lib/native/"
(cd "$root"; cp --parents -- LICENSE third_party/yjson/{LICENSE,THIRD_PARTY_NOTICES.md} \
    third_party/yjson_macros/LICENSE third_party/yyjson/LICENSE "$install/")
headers=$(python3 -B "$root/scripts/release_inputs.py" json-headers)
while IFS= read -r header; do
    cp -- "$root/$header" "$install/include/"
done <<< "$headers"

# Copy the install to a new physical location. No dependency path points back to
# any producer source or CJC target; only each consumer's input file is copied.
relocated=$work/relocated
mkdir -p "$relocated/oros" "$relocated/smoke/src" "$relocated/macro/src" "$relocated/deriving/src"
cp -- "$combined/"*.cjo "$combined/liboros.so" "$relocated/oros/"
cp -r -- "$install/lib" "$relocated/choices"
cp -r -- "$install/include" "$relocated/"
cp -- "$root/json/json_qualification/installed_native/main.cj" "$relocated/smoke/src/"
cp -- "$root/examples/json_codec/src/main.cj" "$relocated/macro/src/"
cp -- "$root/examples/value_deriving/src/main.cj" "$relocated/deriving/src/"
app_manifest() {
    local name=$1 paths=$2
    cat <<EOF_MANIFEST
[package]
  name = "$name"
  cjc-version = "1.3.0"
  version = "0.1.0"
  output-type = "executable"
  compile-option = "--trimpath=$relocated"

[target.x86_64-unknown-linux-gnu.bin-dependencies]
  path-option = [$paths]
EOF_MANIFEST
}
choice_paths='"../oros"'
for module in json/json_algorithms json/json_backends json/json_native_primitives json/json_native_accel json/json_native json/json_yyjson json/json_schema_formats; do
    choice_paths+=', "../choices/oros_'"$module"'"'
done
app_manifest oros_json_installed_native "$choice_paths" > "$relocated/smoke/cjpm.toml"
cat >> "$relocated/smoke/cjpm.toml" <<'EOF_MANIFEST'

[ffi.c]
  ol_json_primitives = { path = "../choices/native" }
EOF_MANIFEST
# Do not put the native choice libraries on the path of the generated macro caller.
mkdir "$relocated/macro-install"
cp -r -- "$relocated/choices/oros_json_macros" "$relocated/macro-install/"
macro_paths='"../oros", "../macro-install/oros_json_macros"'
app_manifest oros_json_codec_consumer "$macro_paths" > "$relocated/macro/cjpm.toml"
app_manifest oros_value_deriving_consumer "$macro_paths" > "$relocated/deriving/cjpm.toml"
for caller in smoke macro deriving; do
    (cd "$relocated/$caller"; cjpm build -j1 --verbose) > "$work/installed-$caller-build.log" 2>&1
    binary=$relocated/$caller/target/release/bin/main
    readelf -d "$binary" > "$work/installed-$caller.dynamic"
    nm "$binary" > "$work/installed-$caller.symbols"
    grep -F 'Shared library: [liboros.so]' "$work/installed-$caller.dynamic" > /dev/null
    loader=$relocated/oros
    if [[ $caller == smoke ]]; then
        loader+=:$relocated/choices/oros_json_native:$relocated/choices/oros_json_yyjson:$relocated/choices/oros_json_schema_formats
    fi
    LD_LIBRARY_PATH="$loader${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        timeout 15s "$binary" > "$work/installed-$caller.log" 2>&1
done
grep -Fx 'PASS json-installed-native' "$work/installed-smoke.log"
grep -Fx 'codec integration checks passed' "$work/installed-macro.log"
grep -Fx 'PASS value-deriving' "$work/installed-deriving.log"
for caller in macro deriving; do
    if grep -Ei 'oros_json_(native|yyjson|schema_formats)|lib-macro|libidn2' "$work/installed-$caller.dynamic" ||
        grep -Eq '[[:space:]](ol_(json|yyjson|compact|schema|vendor)_|(unsafe_)?yyjson_)' "$work/installed-$caller.symbols"; then
        printf 'Unexpected JSON native or macro runtime linkage: %s\n' "$caller" >&2
        exit 1
    fi
done
"${CC:-clang}" -std=c17 -O2 -Wall -Wextra -Werror -I"$relocated/include" \
    "$root/consumer/json_native/test_installed_yyjson.c" "$relocated/choices/native/libol_json_yyjson.a" \
    "$relocated/choices/native/libol_json_primitives.a" -lm -o "$relocated/installed-c"
timeout 15s "$relocated/installed-c" > "$work/installed-c.log"
grep -Fxq 'PASS installed yyjson C ABI' "$work/installed-c.log"

standalone() {
    local selection=$1; shift
    local dir=$relocated/standalone-$selection path paths='"../../oros"' loader=$relocated/oros
    local ffi=
    mkdir -p "$dir/consumer/src" "$dir/lib"
    cp "$root/json/json_qualification/installed_native/$selection/src/main.cj" "$dir/consumer/src/"
    for path in "$@"; do
        cp -r "$relocated/choices/oros_$path" "$dir/lib/"
        paths+=', "../lib/oros_'"$path"'"'
        loader+=:$dir/lib/oros_$path
        if [[ $path == json/json_native_primitives ]]; then ffi=primitives; fi
    done
    app_manifest "oros_installed_$selection" "$paths" > "$dir/consumer/cjpm.toml"
    if [[ $ffi == primitives ]]; then
        cp "$relocated/choices/native/libol_json_primitives.a" "$dir/lib/"
        printf '\n[ffi.c]\n  ol_json_primitives = { path = "../lib" }\n' >> "$dir/consumer/cjpm.toml"
    fi
    (cd "$dir/consumer"; cjpm build -j1 --verbose) > "$work/standalone-$selection-build.log" 2>&1
    local binary=$dir/consumer/target/release/bin/main
    readelf -d "$binary" > "$work/standalone-$selection.dynamic"
    LD_LIBRARY_PATH="$loader${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" LD_BIND_NOW=1 \
        timeout 15s "$binary" > "$work/standalone-$selection.log"
    grep -Fxq "PASS json-standalone-$selection" "$work/standalone-$selection.log"
}
standalone algorithms json/json_algorithms
standalone yyjson json/json_backends json/json_native_primitives json/json_yyjson
standalone custom json/json_backends json/json_native_primitives json/json_native
standalone accel json/json_native_primitives json/json_native_accel
standalone formats json/json_algorithms json/json_schema_formats

(
    cd "$relocated"
    mapfile -d '' -t files < <(find oros choices include macro-install standalone-* -type f \
        ! -path '*/target/*' -print0 | sort -z)
    files+=(installed-c {smoke,macro,deriving}/{cjpm.toml,src/main.cj,target/release/bin/main}
        standalone-*/consumer/target/release/bin/main)
    sha256sum "${files[@]}"
) > "$work/relocated.sha256"

# Check explicit compile-time rejection; the successful installed macro caller
# also exercises the independent runtime V1 success and wrong-version routes.
for input in missing_protocol removed_json_value; do
    cp -- "$root/json/json_qualification/installed_native/$input.cj" "$relocated/"
    if (cd "$relocated"; cjc --output-type=staticlib --import-path=oros --import-path=macro-install/oros_json_macros \
        "$input.cj" -o "$input.a") > "$work/$input.log" 2>&1; then
        printf 'Expected compile rejection for %s\n' "$input" >&2
        exit 1
    fi
done
for source in "$root/json/json_qualification/macro_rejections/"*.cj; do
    name=${source##*/}
    cp -- "$source" "$relocated/$name"
    log=$work/${name%.cj}.log
    if (cd "$relocated"; cjc --import-path=oros --import-path=macro-install/oros_json_macros \
        --output-type=staticlib "$name" -o "$work/unexpected-${name%.cj}.a") > "$log" 2>&1; then
        printf 'Expected rejection of %s\n' "$name" >&2
        exit 1
    fi
    while IFS= read -r diagnostic; do grep -Fq -- "$diagnostic" "$log"; done \
        < <(sed -n 's|^// expect-diagnostic: ||p' "$source")
done
grep -E 'undeclared type name.*GeneratedCodecTokenV2' "$work/missing_protocol.log" >/dev/null
grep -E 'undeclared type name.*JsonValue' "$work/removed_json_value.log" >/dev/null
LD_LIBRARY_PATH="$relocated/oros${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    python3 -B "$root/json/json_qualification/run_macro_docs.py" "$work/macro-docs" \
    "$relocated/oros" "$relocated/macro-install/oros_json_macros"
printf 'PASS json-installed-protocol-negative\n'
