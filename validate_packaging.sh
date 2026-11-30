#!/usr/bin/env bash
set -euo pipefail
ulimit -c 0

if (($# != 1)); then
    printf 'Usage: bash %s <new-evidence-directory>\n' "$0" >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "$0")" && pwd)
mkdir -m 700 -- "$1"
work=$(cd -- "$1" && pwd)
mkdir -- "$work/tmp" "$work/empty"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp"
unset LIBRARY_PATH OROS_NATIVE_DIR

cjc -v > "$work/sdk.txt"
cjpm -v > "$work/cjpm.txt"
cc --version > "$work/cc.txt"
uname -sm > "$work/platform.txt"
if ! grep -Fxq 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' "$work/sdk.txt" ||
    ! grep -Fxq 'Target: x86_64-unknown-linux-gnu' "$work/sdk.txt" ||
    [[ $(cat "$work/platform.txt") != 'Linux x86_64' ]]; then
    printf 'Packaging evidence requires the pinned Linux x86_64 Daily SDK\n' >&2
    exit 2
fi

# Snapshot the independent consumers and their source dependencies. cjpm's lock
# and target output stay inside the evidence directory, not in the checkout.
cd "$root"
files=(validate_packaging.sh linux/build_native.sh)
mapfile -d '' -t sources < <(find core linux examples/bytes examples/testing examples/sync examples/text examples/concurrent examples/time examples/path examples/pure_io examples/linux_file examples/pipe examples/tools examples/fs examples/url -type f \
    \( -name '*.cj' -o -name '*.c' -o -name '*.h' -o -name cjpm.toml \) \
    ! -path '*/target/*' -print0 | sort -z)
files+=("${sources[@]}")
sha256sum "${files[@]}" > "$work/sources.sha256"
mkdir "$work/source"
cp --parents -- "${files[@]}" "$work/source"
cd "$work/source"
sha256sum -c "$work/sources.sha256" > "$work/source-check.log"

# Strip the machine path out of the binaries before building.
#
# cjc records the absolute source path of every declaration in .rodata, so two
# builds of identical sources under different directories differ, and each
# artifact names this machine. `--trimpath` removes that prefix; measured to
# make two builds byte-identical and to leave zero `/home` strings behind.
# It must name the snapshot root, so it cannot live in the checked-in
# cjpm.toml; the repository files stay clean and the digest above still
# describes exactly what was copied.
python3 - "$work/source" > "$work/trimpath.log" 2>&1 <<'TRIMPATH'
import sys
from pathlib import Path

root = sys.argv[1]
option = "--trimpath=" + root
patched = 0
for toml in sorted(Path(root).rglob("cjpm.toml")):
    text = toml.read_text()
    if 'compile-option = ""' in text:
        text = text.replace('compile-option = ""', 'compile-option = "' + option + '"', 1)
    elif "compile-option" not in text:
        text = text.replace("[package]", '[package]\n  compile-option = "' + option + '"', 1)
    else:
        continue
    toml.write_text(text)
    patched += 1
print("patched", patched, "manifests with", option)
TRIMPATH
cat "$work/trimpath.log"

run_build() (
    cd -- "$work/source/examples/$1"
    cjpm build --verbose --target-dir "$work/$2"
)
inspect_binary() {
    readelf -d "$1" > "$2.dynamic"
    nm --defined-only "$1" > "$2.symbols"
    if grep -Eq 'Shared library: \[(libuv|liboros_linux_native|libssl|libcrypto|libz\.so)' "$2.dynamic" ||
        grep -Eq '[[:space:]](ol_probe_|ol_p1_|ol_m25_|oros_matrix_|ol_engine_take_uninstrumented)' "$2.symbols"; then
        printf 'Unexpected provider or fixture linkage: %s\n' "$2" >&2
        return 1
    fi
}

# Run before building the native archive and check both final link closures.
examples=(bytes time path concurrent text sync testing pure_io pipe tools fs url)
for example in "${examples[@]}"; do
    label=${example/_/-}
    run_build "$example" "$label-target" > "$work/$label-build.log" 2>&1
    binary="$work/$label-target/release/bin/main"
    inspect_binary "$binary" "$work/$label"
    if grep -Eq '[[:space:]]ol_(engine|request|file)_' "$work/$label.symbols" ||
        grep -Eq 'liboros_linux_native|liboros_linux\.' "$work/$label-build.log"; then
        printf '%s linked the Linux provider\n' "$example" >&2
        exit 1
    fi
    timeout 15s "$binary" > "$work/$label.log" 2>&1
    grep -Fx "PASS $label" "$work/$label.log"
    if [[ $example == bytes ]]; then
        # Opt-in: crosses the compiler's 2 GiB copy chunk boundary once.
        cjHeapSize=8gb timeout 240s "$binary" large > "$work/bytes-large.log" 2>&1
        grep -Fx 'PASS bytes-large-overlap' "$work/bytes-large.log"
    fi
done
if grep -Eq 'liboros_(io|concurrent)\.' "$work/bytes-build.log"; then
    printf 'ByteView-only consumer linked the I/O or concurrent prototype\n' >&2
    exit 1
fi

if OROS_NATIVE_DIR="$work/empty" run_build linux_file missing-target > "$work/missing-native.log" 2>&1; then
    printf 'Linux consumer built without its explicit native archive\n' >&2
    exit 1
fi
if ! grep -Fq "can not find the library 'oros_linux_native' which is listed in 'ffi.c' field" \
    "$work/missing-native.log"; then
    printf 'Missing-archive build failed for an unexpected reason; see missing-native.log\n' >&2
    exit 1
fi

bash -x linux/build_native.sh "$work/native" > "$work/native-build.log" 2>&1
archive="$work/native/liboros_linux_native.a"
ar t "$archive" > "$work/archive.members"
# The release archive holds exactly the production objects: the file lane and
# the stream lane. Anything else means a probe or fixture leaked in.
if [[ $(sort "$work/archive.members" | tr '\n' ' ') != "ol_native.o ol_stream.o " ]]; then
    printf 'Unexpected archive members:\n' >&2
    cat "$work/archive.members" >&2
    exit 1
fi
nm --defined-only "$archive" > "$work/archive.symbols"
nm -u "$archive" > "$work/archive.undefined"
grep -Eq '[[:space:]]T ol_engine_take$' "$work/archive.symbols"
# The stream lane ships too; assert its entry points are present and no probe leaked.
grep -Eq '[[:space:]]T ol_stream_engine_new$' "$work/archive.symbols"
grep -Eq '[[:space:]]T ol_stream_submit$' "$work/archive.symbols"
if grep -Eq '[[:space:]](ol_probe_|ol_p1_|ol_m25_|oros_matrix_|ol_engine_take_uninstrumented)' \
    "$work/archive.symbols" "$work/archive.undefined"; then
    printf 'Normal archive includes test-only interposition\n' >&2
    exit 1
fi
for symbol in pread pwrite close; do
    grep -Eq "[[:space:]]U $symbol\$" "$work/archive.undefined"
done

OROS_NATIVE_DIR="$work/native" run_build linux_file linux-target > "$work/linux-build.log" 2>&1
linux="$work/linux-target/release/bin/main"
inspect_binary "$linux" "$work/linux"
grep -Eq '[[:space:]][Tt] ol_engine_take$' "$work/linux.symbols"
printf 'AAAAAAA' > "$work/file"
timeout 15s "$linux" "$work/file" > "$work/linux.log" 2>&1
grep -Fx 'PASS linux-file' "$work/linux.log"
[[ $(cat "$work/file") == AabAAAA ]]

cd "$work"
# Derived from the consumer list so a new consumer cannot silently drop out of
# the artifact digest (it did once, when `fs` and `url` were added).
artifacts=(native/liboros_linux_native.a)
for example in "${examples[@]}"; do
    artifacts+=("${example//_/-}-target/release/bin/main")
done
artifacts+=("linux-target/release/bin/main")
# No artifact may carry this machine's paths after trimming.
leaked=0
for artifact in "${artifacts[@]}"; do
    if strings -a "$artifact" | grep -q "$work/source"; then
        printf 'Artifact carries the build path: %s\n' "$artifact" >&2
        leaked=1
    fi
done
[[ $leaked == 0 ]]
sha256sum "${artifacts[@]}" > artifacts.sha256
locks=()
for example in "${examples[@]}"; do
    locks+=("source/examples/$example/cjpm.lock")
done
locks+=("source/examples/linux_file/cjpm.lock")
sha256sum "${locks[@]}" >> artifacts.sha256
