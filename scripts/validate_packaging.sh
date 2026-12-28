#!/usr/bin/env bash
set -euo pipefail
ulimit -c 0

if (($# != 1)); then
    printf 'Usage: bash %s <new-evidence-directory>\n' "$0" >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
mkdir -m 700 -- "$1"
work=$(cd -- "$1" && pwd)
mkdir -- "$work/tmp" "$work/empty"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp"
unset LIBRARY_PATH OROS_NATIVE_DIR

cjc -v > "$work/sdk.txt"
cjpm -v > "$work/cjpm.txt"
cc --version | sed -n '1p' > "$work/cc.txt"
uname -sm > "$work/platform.txt"
if ! grep -Eq '^Cangjie Compiler: 1\.3\.0(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)? \(cjnative\)$' "$work/sdk.txt" ||
    ! grep -Fxq 'Target: x86_64-unknown-linux-gnu' "$work/sdk.txt" ||
    [[ $(cat "$work/platform.txt") != 'Linux x86_64' ]]; then
    printf 'Packaging evidence requires a Linux x86_64 1.3.0 (cjnative) SDK\n' >&2
    exit 2
fi

# Snapshot the independent consumers and their source dependencies. cjpm's lock
# and target output stay inside the evidence directory, not in the checkout.
cd "$root"
# design.md §4: six library proposals, four synchronous and four Async/Direct
# pages. Keep the companion contracts separate from that fourteen-page count.
proposals=(docs/oros/{design,packages,platform,foundations,native-io,provider}.md
    docs/oros-io/{,async/}{design,interfaces,behavior,rationale}.md)
companions=(docs/oros/{fs,process,provider-resource-kinds,wirestack-migration,wirestack-interfaces,wirestack-intake,wirestack-matrix,wirestack-network,wirestack-http1,wirestack-http2,wirestack-tls,wirestack-tls-native,wirestack-content}.md)
specification=("${proposals[@]}" "${companions[@]}" docs/oros/wirestack-{sources,gates,assertions}.tsv LICENSE THIRD_PARTY_NOTICES.md third_party/rfc7541/LICENSE)
psl_inputs=(third_party/public_suffix/{LICENSE.MPL-2.0,source.json,generate.py,public_suffix_list.dat})
psl_source=("${psl_inputs[@]}" src/core/src/http/public_suffix_data.cj)
declared_sources=$(python3 -B scripts/release_inputs.py snapshot packaging)
mapfile -t files <<< "$declared_sources"
sha256sum "${files[@]}" > "$work/sources.sha256"
mkdir "$work/inputs"
cp --parents -- "${files[@]}" "$work/inputs"
(cd "$work/inputs" && sha256sum -c "$work/sources.sha256") > "$work/source-check.log"
# cjpm writes locks and the trimpath step rewrites manifests. Keep the original
# bytes available for an independent post-build source check.
cp -a --reflink=auto -- "$work/inputs" "$work/source"
cd "$work/source"
source ./scripts/release_gate.sh

# Archive only named regular source files. Normalize machine metadata without
# rewriting document bytes; verify both paths and contents of the actual tar.
for page in "${specification[@]}"; do [[ -f $page && ! -L $page ]]; done
tar --format=ustar --owner=0 --group=0 --numeric-owner --mode=0644 --mtime=@0 \
    -cf "$work/oros-specification.tar" -- "${specification[@]}"
printf '%s\n' "${specification[@]}" > "$work/specification.paths"
tar -tf "$work/oros-specification.tar" | cmp "$work/specification.paths" -
sha256sum "${specification[@]}" > "$work/specification.sha256"
mkdir "$work/specification"
tar -xf "$work/oros-specification.tar" -C "$work/specification"
(cd "$work/specification" && sha256sum -c "$work/specification.sha256") > "$work/specification-check.log"
printf 'PASS specification proposals=%s companions=%s\n' "${#proposals[@]}" "${#companions[@]}"

# Strip the machine path out of the binaries before building.
#
# cjc records the absolute source path of every declaration in .rodata, so two
# builds of identical sources under different directories differ, and each
# artifact names this machine. `--trimpath` removes that prefix; measured to
# make two builds byte-identical and to leave zero `/home` strings behind.
# It must name the snapshot root, so it cannot live in the checked-in
# cjpm.toml; the repository files stay clean and the digest above still
# describes exactly what was copied.
python3 scripts/release_inputs.py trimpath "$work/source" > "$work/trimpath.log" 2>&1
cat "$work/trimpath.log"

chmod 700 "$work/source/src/platforms/linux/process-cfg/cjc"

run_build() (
    cd -- "$work/source/examples/$1"
    if [[ $1 == process || $1 == process_tool ]]; then
        export OROS_PROCESS_CJC=$(command -v cjc)
        export PATH="$work/source/src/platforms/linux/process-cfg:$PATH"
    fi
    # Parallel dependency scans can strand cjc on a full 8 KiB output pipe.
    # Use the same serial build as the combined provider and bound the wait.
    timeout -k 10s 600s cjpm build -j1 --verbose --target-dir "$work/$2"
)
# Check definitions and dependencies. The file lane's original control ABI
# predates `ol_test_`; these symbols change execution, not just diagnostics.
probe_symbols='[[:space:]](ol_(test_|resolver_test_|probe_|p1_|m23_|m25_|qualification_|(engine_take|request_new|net_submit)_uninstrumented|engine_(gate_(arm|wait|release)|hold_wake|break_notify|fail_command_wake|pending_done)$|trace_(set|level)$|request_(synthesise|gate_(arm|wait|release)|inject_failure)$|file_fail_next_request$)|oros_matrix_)'
json_native_symbols='[[:space:]](ol_(json|yyjson|compact|schema|vendor)_|(unsafe_)?yyjson_)'
inspect_binary() {
    readelf -d "$1" > "$2.dynamic"
    nm "$1" > "$2.symbols"
    if grep -Eq 'Shared library: \[(libuv|liboros_linux_native|libssl|libcrypto|libz\.so|libidn2|liboros_json_|lib-macro_)' "$2.dynamic" ||
        grep -Eq "$probe_symbols|LinuxProbe|$json_native_symbols" "$2.symbols"; then
        printf 'Unexpected provider or fixture linkage: %s\n' "$2" >&2
        return 1
    fi
}
check_url() {
    local event
    for event in 'resolve rows=42' 'resolve edges=6' 'normalize rows=13' 'normalize-then-resolve=2' \
        'no-authority-path rows=6' 'authority-keeps-double-slash=2'; do
        grep -Fxq "[url] $event" "$1" || return 1
    done
}

check_collection_negatives() {
    local import_dir=$1 prefix=$2
    local surface_log="$work/${prefix}collection-surface-negative.log"
    local unselected_log="$work/${prefix}collection-unselected-negative.log"
    if ! expect_compile_rejection cjc --error-count-limit all --output-type=staticlib \
        --import-path="$import_dir" tests/consumer/negative/collection_surface.cj \
        -o "$work/${prefix}collection-surface-negative.a" > "$surface_log" 2>&1; then
        printf 'Expected a normal compiler rejection: %s\n' "$surface_log" >&2
        exit 1
    fi
    grep -Fq "expected 'Interface-Map<Struct-String, Int64>', found 'Class-LinkedHashMap<Struct-String, Int64>'" "$surface_log"
    grep -Fq "invalid binary operator '==' on type 'Class-LinkedHashMap<Struct-String, Int64>'" "$surface_log"
    for member in hashCode accessStateForTest orderCapacityForTest; do
        grep -Fq "'$member' is not a member of class 'LinkedHashMap<Struct-String, Int64>'" "$surface_log"
    done
    if ! grep -Fq "'stepIterator' is not a member of class 'LinkedHashMap<Struct-String, Int64>'" "$surface_log"; then
        grep -A1 -F "no matching function declaration for function call 'stepIterator'" "$surface_log" |
            grep -Fq "tests/consumer/negative/collection_surface.cj:20:"
    fi
    if ! expect_compile_rejection cjc --error-count-limit all --output-type=staticlib \
        --import-path="$import_dir" tests/consumer/negative/collection_unselected.cj \
        -o "$work/${prefix}collection-unselected-negative.a" > "$unselected_log" 2>&1; then
        printf 'Expected a normal compiler rejection: %s\n' "$unselected_log" >&2
        exit 1
    fi
    for symbol in nextOrderCapacity; do
        grep -Fq "'$symbol' is not accessible in package 'oros.collection'" "$unselected_log"
    done
    local d063_log="$work/${prefix}collection-d063-negative.log"
    if ! expect_compile_rejection cjc --error-count-limit all --output-type=staticlib \
        --import-path="$import_dir" tests/consumer/negative/collection_d063.cj \
        -o "$work/${prefix}collection-d063-negative.a" > "$d063_log" 2>&1; then
        printf 'Expected a normal compiler rejection: %s\n' "$d063_log" >&2
        exit 1
    fi
    for sym in bitTestWord bitSetFast bitClearFast bitNextSet mixInt64 int64FillDense; do
        grep -Fq "undeclared identifier '$sym'" "$d063_log"
    done
    for sym in growAndSet growPushFront growPushBack invalidateIterators; do
        grep -Fq "no matching function declaration for function call '$sym'" "$d063_log"
    done
    for member in limit words setCount hasIter ring head count accessState; do
        grep -Fq "can not access field '$member'" "$d063_log"
    done
    grep -Fq "expected 'Interface-List<Int64>', found 'Class-Int64Vector'" "$d063_log"
    grep -Fq "expected 'Interface-Map<Int64, Int64>', found 'Class-Int64LinkedHashMap'" "$d063_log"
    grep -Fq "expected 'Interface-Set<Int64>', found 'Class-Int64LinkedHashSet'" "$d063_log"
    for cls in Int64Vector Int64LinkedHashMap Int64LinkedHashSet Int64PriorityQueue \
        Int64MultiMap Int64MultiSet Int64BiMap; do
        grep -Fq "invalid binary operator '==' on type 'Class-${cls}' and 'Class-${cls}'" "$d063_log"
        grep -Fq "'hashCode' is not a member of class '${cls}'" "$d063_log"
    done
}

# Run before building the native archive and check both final link closures.
examples=(bytes time path concurrent text sync testing pure_io pipe tools fs url process_policy http_core encoding_stream json_stream collection)
for example in "${examples[@]}"; do
    label=${example/_/-}
    run_build "$example" "$label-target" > "$work/$label-build.log" 2>&1
    binary="$work/$label-target/release/bin/main"
    inspect_binary "$binary" "$work/$label"
    if grep -Eq '[[:space:]]ol_(engine|request|file|stream|proc|net|resolver)_' "$work/$label.symbols" ||
        grep -Eq 'liboros_linux_native|liboros_linux\.' "$work/$label-build.log"; then
        printf '%s linked the Linux provider\n' "$example" >&2
        exit 1
    fi
    if [[ $example == tools ]]; then
        OROS_QUALIFY_TOOLS_ENV=explicit-external-value \
            timeout 15s "$binary" qualify-environment > "$work/$label.log" 2>&1
        grep -Fxq 'PASS tools-explicit-current' "$work/$label.log"
    else
        timeout 15s "$binary" > "$work/$label.log" 2>&1
    fi
    grep -Fx "PASS $label" "$work/$label.log"
    if [[ $example == url ]]; then check_url "$work/$label.log"; fi
    if [[ $example == testing ]]; then
        for mode in control capped; do
            heap=128MB
            [[ $mode != capped ]] || heap=12MB
            log="$work/subscribe-$mode.log"
            (ulimit -v 1048576 && exec env cjHeapSize="$heap" timeout -k 2s 20s \
                "$binary" "subscribe-$mode") > "$log" 2>&1
            grep -Fx 'PASS testing' "$log"
        done
        grep -Fxq '[subscribe] control=all-accepted accepted=65536 recovery-calls=1' "$work/subscribe-control.log"
        grep -Eq '^\[subscribe\] refusal=OutOfMemoryError accepted=[1-9][0-9]* refused-calls=0 recovery-calls=1$' "$work/subscribe-capped.log"
    fi
    if [[ $example == sync ]]; then
        grep -Fxq '[sync] typed-errors cases=12 native=4 original-cause=retained' "$work/sync.log"
        grep -Fxq '[storage] peek containers=memorystream,bytequeue,bytesreader,bufferedreader,bytebuffer non-invalidating=queries,no-ops snapshot=independent' \
            "$work/sync.log"
        for container in bytebuffer memorystream; do
            case $container in
                bytebuffer) steps=('bytebuffer append' 'bytebuffer reserve');;
                memorystream) steps=('memorystream ensureCapacity' 'memorystream write growth');;
            esac
            for mode in control capped; do
                heap=128MB; result=ok
                if [[ $mode == capped ]]; then heap=8MB; result=OutOfMemoryError; fi
                log="$work/storage-$mode-$container.log"
                # Fail closed if the child cannot inherit the address-space bound.
                (ulimit -v 1048576 && exec env cjHeapSize="$heap" timeout -k 2s 30s \
                    "$binary" storage-growth "$mode" "$container") > "$log" 2>&1
                grep -Fx "[storage] growth container=$container expectation=$mode result=$result" "$log"
                if [[ $mode == capped ]]; then
                    for step in "${steps[@]}"; do
                        grep -Fxq "[storage] refusal step=$step error=OutOfMemoryError" "$log"
                    done
                elif grep -Fq '[storage] refusal step=' "$log"; then
                    printf 'Roomy storage control unexpectedly refused an allocation\n' >&2
                    exit 1
                fi
            done
        done
    fi
    if [[ $example == http_core ]] &&
        grep -Ei '(^|[[:space:]_])(SSL_connect|SSL_new|OPENSSL_init_ssl|ol_(tls|net|resolver)_)|wirestack_tls|oros\.tls\.' "$work/$label.symbols"; then
        printf 'Unselected network or TLS implementation linked into the HTTP core\n' >&2
        exit 1
    fi
    if [[ $example == collection ]]; then
        grep -Fxq '[collection] d063=ok' "$work/$label.log"
        for step in order index clear; do
            for mode in control capped; do
                heap=128MB; result=ok
                if [[ $mode == capped ]]; then heap=8MB; result=OutOfMemoryError; fi
                log="$work/collection-oom-$mode-$step.log"
                (ulimit -v 1048576 && exec env cjHeapSize="$heap" timeout -k 2s 30s \
                    "$binary" oom "$mode" "$step") > "$log" 2>&1
                grep -Fx "[collection] oom mode=$mode step=$step result=$result" "$log"
                grep -Fx "PASS collection-oom-$mode-$step" "$log"
                if [[ $mode == capped ]]; then
                    grep -Fxq "[collection] oom-refusal step=$step error=OutOfMemoryError" "$log"
                elif grep -Fq '[collection] oom-refusal' "$log"; then
                    printf 'Roomy collection control unexpectedly refused an allocation\n' >&2
                    exit 1
                fi
            done
        done
    fi
    if [[ $example == bytes ]]; then
        # Opt-in: crosses the compiler's 2 GiB copy chunk boundary once.
        cjHeapSize=8gb timeout 240s "$binary" large > "$work/bytes-large.log" 2>&1
        grep -Fx 'PASS bytes-large-overlap' "$work/bytes-large.log"
    fi
done
if ! expect_compile_rejection cjc --output-type=staticlib --import-path="$work/pure-io-target/release" \
    tests/consumer/negative/qualification_surface.cj -o "$work/qualification-surface.a" \
    > "$work/qualification-surface.log" 2>&1; then
    printf 'Expected a normal compiler rejection: qualification-surface.log\n' >&2
    exit 1
fi
grep -Fq "undeclared identifier 'hostLedgerForQualification'" "$work/qualification-surface.log"
grep -Fq "undeclared identifier 'hostCallsForQualification'" "$work/qualification-surface.log"
printf 'PASS qualification-surface\n'
if ! expect_compile_rejection cjc --error-count-limit all --output-type=staticlib \
    --import-path="$work/pure-io-target/release" tests/consumer/negative/io_error_kind.cj -o "$work/io-error-kind-negative.a" \
    > "$work/io-error-kind-negative.log" 2>&1; then
    printf 'Expected a normal compiler rejection: io-error-kind-negative.log\n' >&2
    exit 1
fi
negative="$work/io-error-kind-negative.log"
grep -Fq 'IOException(raw, 3, nativeStatus: 5)' "$negative"
grep -Fq 'IOException(raw, "unclassified", transferred: 3)' "$negative"
[[ $(grep -Fc "expected 'Enum-IOErrorKind', found 'Int32'" "$negative") == 2 ]]
grep -Fq "expected 'Int32', found 'Enum-IOErrorKind'" "$negative"
grep -Fq "invalid binary operator '==' on type 'Enum-IOErrorKind' and 'Int32'" "$negative"
printf 'PASS io-error-kind-negative\n'
check_collection_negatives "$work/collection-target/release" ""
printf 'PASS collection-negative\n'
if grep -Eq 'liboros_(io|concurrent)\.' "$work/bytes-build.log"; then
    printf 'ByteView-only consumer linked the I/O or concurrent prototype\n' >&2
    exit 1
fi

# Combined deliberately excludes testing from the provider input, not just
# from imports. Consumers see only installed .cjo files and the shared library.
combined_build="$work/source/combined-build"
combined_delivery="$work/source/combined-delivery"
mkdir -p "$combined_build" "$combined_delivery/oros"
cp -- LICENSE THIRD_PARTY_NOTICES.md "$combined_delivery/"
cp --parents -- third_party/rfc7541/LICENSE third_party/yjson/{LICENSE,THIRD_PARTY_NOTICES.md} "$combined_delivery/"
mkdir "$combined_delivery/mpl-source"
cp --parents -- "${psl_source[@]}" "$combined_delivery/mpl-source/"
(cd "$combined_delivery/mpl-source" && python3 third_party/public_suffix/generate.py --check)
mapfile -d '' -t combined_sources < <(find src/core/src -type f -name '*.cj' ! -path 'src/core/src/testing/*' -print0)
cp --parents -- "${combined_sources[@]}" "$combined_build"
{
    cat src/core/cjpm.toml
    printf '\n[profile.build.combined]\n  oros = "dynamic"\n'
} > "$combined_build/src/core/cjpm.toml"
# CJC hashes the spelling of -p into file-private type IDs before applying
# --trimpath. Preserve the source tree and pass the same directory relatively.
mkdir "$work/combined-tools"
cat > "$work/combined-tools/cjc" <<'CJC'
#!/usr/bin/env bash
set -eu
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
    [[ ${args[i]} == -p ]] || continue
    i=$((i + 1))
    if [[ $PWD != "$OROS_COMBINED_ROOT" || ( ${args[i]} != "$PWD/src" && ${args[i]} != "$PWD/src/"* ) ]]; then
        printf 'Unexpected combined compiler package path\n' >&2
        exit 1
    fi
    args[i]=${args[i]#"$PWD/"}
    printf '%s\n' "${args[i]}" >> "$OROS_COMBINED_INPUTS"
done
exec "$OROS_REAL_CJC" "${args[@]}"
CJC
chmod 700 "$work/combined-tools/cjc"
(
    cd "$combined_build/src/core"
    OROS_REAL_CJC=$(type -P cjc)
    export OROS_REAL_CJC OROS_COMBINED_ROOT="$PWD" OROS_COMBINED_INPUTS="$work/combined-input-paths.log"
    # CJPM's final --whole-archive list follows package completion order.
    PATH="$work/combined-tools:$PATH" timeout -k 10s 600s cjpm build -j1 --verbose --target-dir "$work/combined-target"
) > "$work/combined-build.log" 2>&1
grep -Fxq 'src/io' "$work/combined-input-paths.log"
combined_library="$combined_delivery/oros/liboros.so"
cp "$work/combined-target/release/oros/liboros.so" "$work/combined-target/release/oros/"*.cjo \
    "$combined_delivery/oros/"
[[ ! -e "$combined_delivery/oros/oros.testing.cjo" ]]
[[ $(strings "$combined_delivery/oros/oros.algorithm.cjo" | grep -c Frozen || true) -eq 0 ]]
[[ $(strings "$combined_delivery/oros/oros.algorithm.cjo" | grep -c 'oros\.collection' || true) -eq 0 ]]
inspect_binary "$combined_library" "$work/combined-provider"
if grep -Eiq 'oros[.$_]testing|[[:space:]]ol_(stream|engine|proc|net|resolver|tls)_|wirestack_tls|[[:space:]](SSL_connect|SSL_new|OPENSSL_init_ssl)$' "$work/combined-provider.symbols"; then
    printf 'Unexpected testing/provider code in the combined artifact\n' >&2
    exit 1
fi
combined_examples=(bytes pure_io url http_core collection json_stream)
mkdir "$work/combined-compile-manifests"
for example in "${combined_examples[@]}"; do
    consumer="$combined_delivery/$example"
    mkdir -p "$consumer/src"
    cp "examples/$example/src/"*.cj "$consumer/src/"
    cat > "$consumer/cjpm.toml" <<MANIFEST
[package]
  name = "oros_${example}_example"
  version = "0.1.0"
  cjc-version = "1.3.0"
  output-type = "executable"
  compile-option = "-O2 --trimpath=$work/source"

[target.x86_64-unknown-linux-gnu.bin-dependencies]
  path-option = ["../oros"]
MANIFEST
    target="$work/combined-${example//_/-}-target"
    # Parallel CJO scans can fill both output pipes before CJPM starts draining.
    (cd "$consumer"; timeout -k 10s 600s cjpm build -j1 --verbose --target-dir "$target") > "$work/combined-$example-build.log" 2>&1
    binary="$target/release/bin/main"
    inspect_binary "$binary" "$work/combined-$example"
    grep -Fq 'Shared library: [liboros.so]' "$work/combined-$example.dynamic"
    LD_LIBRARY_PATH="$combined_delivery/oros${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        timeout 15s "$binary" > "$work/combined-$example.log" 2>&1
    grep -Fxq "PASS ${example//_/-}" "$work/combined-$example.log"
    if [[ $example == url ]]; then check_url "$work/combined-$example.log"; fi
    if [[ $example == collection ]]; then grep -Fxq '[collection] d063=ok' "$work/combined-$example.log"; fi
    # The build manifest is private evidence; deliver the portable bin-dependency.
    mv -- "$consumer/cjpm.toml" "$work/combined-compile-manifests/$example.toml"
    sed 's|^  compile-option = "-O2 --trimpath=[^"]*"$|  compile-option = "-O2"|' \
        "$work/combined-compile-manifests/$example.toml" > "$consumer/cjpm.toml"
    grep -Fxq '  compile-option = "-O2"' "$consumer/cjpm.toml"
    ! grep -Fq -- '--trimpath=' "$consumer/cjpm.toml"
    printf 'PASS combined-%s\n' "${example//_/-}"
done
check_collection_negatives "$combined_delivery/oros" "combined-"
printf 'PASS combined-collection-negative\n'

bash src/json/json_qualification/verify_packages.sh "$work/json-packaging" "$combined_delivery/oros" \
    "$work/source/json-delivery" > "$work/json-packaging.log" 2>&1
grep -Fxq 'PASS json-installed-protocol-negative' "$work/json-packaging.log"
printf 'PASS json-installed-choices\n'

for example in linux_file process; do
    log="$work/$example-missing-native.log"
    if OROS_NATIVE_DIR="$work/empty" run_build "$example" "$example-missing-target" > "$log" 2>&1; then
        printf '%s built without its explicit native archive\n' "$example" >&2
        exit 1
    fi
    if ! grep -Fq "can not find the library 'oros_linux_native' which is listed in 'ffi.c' field" "$log"; then
        printf '%s missing-archive build failed for an unexpected reason\n' "$example" >&2
        exit 1
    fi
done
printf 'PASS process-missing-native\n'

bash -x src/platforms/linux/build_native.sh "$work/native" > "$work/native-build.log" 2>&1
archive="$work/native/liboros_linux_native.a"
ar t "$archive" > "$work/archive.members"
# Keep native acquisition, data and process acquisition separate at final link.
if [[ $(sort "$work/archive.members" | tr '\n' ' ') != "ol_native.o ol_network.o ol_process.o ol_resolver.o ol_stream.o " ]]; then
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
grep -Eq '[[:space:]]T ol_proc_new$' "$work/archive.symbols"
grep -Eq '[[:space:]]T ol_proc_submit$' "$work/archive.symbols"
grep -Eq '[[:space:]]T ol_net_new$' "$work/archive.symbols"
grep -Eq '[[:space:]]T ol_resolver_submit$' "$work/archive.symbols"
if grep -Eq "$probe_symbols" "$work/archive.symbols" "$work/archive.undefined"; then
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
grep -Eq '[[:space:]][Tt] ol_stream_from_fd$' "$work/linux.symbols"
if grep -Eq '[[:space:]][Tt] ol_(proc|net|resolver)_' "$work/linux.symbols"; then
    printf 'File/stream consumer linked unselected acquisition code\n' >&2
    exit 1
fi
printf 'AAAAAAA' > "$work/file"
timeout 15s "$linux" "$work/file" > "$work/linux.log" 2>&1
grep -Fx 'PASS linux-file' "$work/linux.log"
[[ $(grep -Fxc 'PASS atomic-file' "$work/linux.log") == 1 ]]
grep -Fx 'PASS linux-mixed' "$work/linux.log"
[[ $(cat "$work/file") == AabAAAA ]]
if ! expect_compile_rejection cjc --output-type=staticlib --import-path="$work/linux-target/release" \
    tests/consumer/negative/process_not_selected.cj -o "$work/unselected-process.a" \
    > "$work/process-not-selected.log" 2>&1; then
    printf 'Expected a normal compiler rejection: process-not-selected.log\n' >&2
    exit 1
fi
grep -Fq "undeclared identifier 'LinuxProcessEngine'" "$work/process-not-selected.log"
printf 'PASS process-not-selected\n'

if ! expect_compile_rejection cjc --output-type=staticlib --import-path="$work/linux-target/release" \
    tests/consumer/negative/linux_probe_surface.cj -o "$work/linux-probe-surface.a" \
    > "$work/linux-probe-surface.log" 2>&1; then
    printf 'Expected a normal compiler rejection: linux-probe-surface.log\n' >&2
    exit 1
fi
for control in LinuxProbe LinuxGate linuxEngineWithProbe linuxCombinedWithProbe; do
    grep -Fq "undeclared identifier '$control'" "$work/linux-probe-surface.log"
done
grep -Fq "'armEngineGate' is not a member of class 'LinuxEngine'" "$work/linux-probe-surface.log"
# Both formerly valid constructors must reject their old named argument.
[[ $(grep -Fc "unknown named argument prefix 'probe:'" "$work/linux-probe-surface.log") == 2 ]]
printf 'PASS linux-probe-surface\n'
OROS_NATIVE_DIR="$work/native" run_build process linux-process-target > "$work/linux-process-build.log" 2>&1
process="$work/linux-process-target/release/bin/main"
inspect_binary "$process" "$work/linux-process"
grep -Eq '[[:space:]][Tt] ol_proc_new$' "$work/linux-process.symbols"
grep -Eq '[[:space:]][Tt] ol_stream_from_fd$' "$work/linux-process.symbols"
if grep -Eq '[[:space:]][Tt] ol_(net|resolver)_|oros(_linux)?\.net([[:digit:]:.]|$)' "$work/linux-process.symbols"; then
    printf 'Process-only consumer linked the network acquisition lane\n' >&2
    exit 1
fi
timeout -k 2s 15s "$process" > "$work/linux-process.log" 2>&1
cc -std=c17 -O2 -Wall -Wextra -Werror -pthread -Isrc/platforms/linux/native \
    tests/consumer/native/process_inheritance.c "$archive" -o "$work/production-inheritance"
timeout -k 2s 20s "$work/production-inheritance" > "$work/production-inheritance.log" 2>&1
for mode in open closed; do
    grep -Fxq "inherit-supervisor mode=$mode scenario=ok exit=0" "$work/production-inheritance.log"
    grep -Fxq "inherit-signals mode=$mode child=PIPE,CHLD:default,unblocked USR1=blocked host=unchanged" \
        "$work/production-inheritance.log"
done
printf 'PASS production-inheritance\n'
grep -Fx 'PASS linux-process' "$work/linux-process.log"
[[ $(grep -Fxc 'PASS supervised-tool' "$work/linux-process.log") == 1 ]]

OROS_NATIVE_DIR="$work/native" run_build process_tool process-tool-target > "$work/process-tool-build.log" 2>&1
tool="$work/process-tool-target/release/bin/main"
inspect_binary "$tool" "$work/process-tool"
# The old two-argument ABI must not bind to the status-returning entry.
if grep -Eq '[[:space:]]ol_file_open$' "$work/archive.symbols"; then
    echo "obsolete file-open ABI exported" >&2; exit 1
fi
for symbol in ol_file_open_status ol_stream_from_fd ol_proc_new; do
    grep -Eq "[[:space:]][Tt] $symbol\$" "$work/process-tool.symbols"
done
if grep -Eiq '[[:space:]](ol_(net|resolver|tls)_|SSL_connect$|SSL_new$)|wirestack_tls' "$work/process-tool.symbols"; then
    printf 'Tool application linked an unselected network or TLS provider\n' >&2
    exit 1
fi
timeout -k 2s 120s python3 -E tests/consumer/interop/process_tool_interop.py "$tool" "$work/process-tool-cases" \
    > "$work/process-tool-interop.log" 2>&1
tool_log="$work/process-tool-interop.log"
for item in file-exact:0 argv:2 file-missing:2 file-over:2 file-over-many:2 \
    json-depth:2 json-root:2 json-number-root:2 json-syntax:2 json-utf8:2 stdout-over:5 stderr-over:5 \
    overflow:5 nonzero:4 signal:4 io-priority:3 launch:3 cancel:4 fd-negative:4 reap-loss:3; do
    scenario=${item%:*}; status=${item#*:}
    grep -Fxq "case $scenario os exit=$status" "$tool_log"
    if [[ $status == 2 ]]; then grep -Fxq "case $scenario zero child starts" "$tool_log"; fi
done
grep -Fxq 'case cancel child released after observer cancelled=0' "$tool_log"
grep -Fxq 'case cancel result published before either original waitpid consumed' "$tool_log"
grep -Eq '^case io-priority kernel pipe-written=[1-9][0-9]* epipe=1 accepted-match=true$' "$tool_log"
grep -Fxq 'case reap-loss both original waits held after capture publication before release' "$tool_log"
grep -Fxq 'case reap-loss waitpid-loss stage=0 consumed-status=37 original-errno=10' "$tool_log"
grep -Fxq 'case reap-loss waitpid stage=1 raw=0 status=0' "$tool_log"
grep -Fxq 'case reap-loss app stage 0 exit=37' "$tool_log"
grep -Fxq 'case reap-loss app stage 1 exit=0' "$tool_log"
grep -Fxq 'case reap-loss shutdown error=ECHILD complete=false' "$tool_log"
for witness in \
    'cancel fd-check checkpoint=input objects=file closed=true' \
    'cancel original waitpid gates entered=2 before release' \
    'cancel fd-check checkpoint=shutdown objects=file,stdin,stdout,stderr closed=true' \
    'fd-negative fd-check checkpoint=input retained=file rejected=true' \
    'fd-negative fd-check checkpoint=shutdown retained=file rejected=true'; do
    grep -Fxq "case $witness" "$tool_log"
done
grep -Fx 'PASS process-tool-interop' "$work/process-tool-interop.log"

OROS_NATIVE_DIR="$work/native" run_build http_loopback http-loopback-target > "$work/http-loopback-build.log" 2>&1
http="$work/http-loopback-target/release/bin/main"
inspect_binary "$http" "$work/http-loopback"
grep -Eq '[[:space:]][Tt] ol_net_submit$' "$work/http-loopback.symbols"
grep -Eq '[[:space:]][Tt] ol_stream_from_fd$' "$work/http-loopback.symbols"
if grep -Eiq '[[:space:]](ol_(proc|resolver|tls)_|SSL_connect$|SSL_new$)|wirestack_tls' "$work/http-loopback.symbols"; then
    printf 'Numeric cleartext HTTP consumer linked an unselected implementation\n' >&2
    exit 1
fi
timeout -k 2s 30s "$http" > "$work/http-loopback.log" 2>&1
grep -Fx 'PASS http-loopback accepts=2 dials=2 requests=5 truncated=1' "$work/http-loopback.log"
timeout -k 2s 45s python3 -E tests/consumer/interop/http_interop.py "$http" > "$work/http-interop.log" 2>&1
grep -Fx 'PASS http-interop client=207/9 binary=exact server=fixed,chunked rejected=5 bad-payload=400 requests=3 accepts=6' "$work/http-interop.log"

OROS_NATIVE_DIR="$work/native" run_build config_http config-http-target > "$work/config-http-build.log" 2>&1
client="$work/config-http-target/release/bin/main"
inspect_binary "$client" "$work/config-http"
for symbol in ol_net_submit ol_stream_from_fd; do
    grep -Eq "[[:space:]][Tt] $symbol\$" "$work/config-http.symbols"
done
if grep -Eiq '[[:space:]](ol_(proc|resolver|tls|test)_|SSL_connect$|SSL_new$)|wirestack_tls' "$work/config-http.symbols" ||
    grep -Eiq 'NEEDED.*(libssl|libcrypto|wirestack_tls)' "$work/config-http.dynamic"; then
    printf 'Configuration client linked an unselected implementation\n' >&2
    exit 1
fi
timeout -k 2s 120s python3 -E tests/consumer/interop/config_http_interop.py "$client" "$work/config-http-cases" \
    > "$work/config-http-interop.log" 2>&1
config_log="$work/config-http-interop.log"
for item in a-first:0 b-first:0 split:0 invalid-config:2 invalid-target-grammar:2 https:2 \
    fixed-exact:0 chunked-exact:0 fixed-over:4 chunked-over:4 chunked-large-declaration:4 truncated:3 \
    fixed-over-close-fault:4 truncated-close-fault:3; do
    grep -Fxq "case ${item%:*} os exit=${item#*:}" "$config_log"
done
for scenario in invalid-config invalid-target-grammar https; do
    grep -Fxq "case $scenario no-route accepts=A:0,B:0 connect=A:0,B:0 dials=0" "$config_log"
done
for witness in \
    'a-first route origin=A target=A listener=A accepts=A:1,B:0 connect=A:1,B:0 host=exact target=exact' \
    'b-first route origin=B target=B listener=B accepts=A:0,B:1 connect=A:0,B:1 host=exact target=exact' \
    'split route origin=A target=B listener=A accepts=A:1,B:0 connect=A:1,B:0 host=exact target=exact' \
    'invalid-config error=invalid-config' 'invalid-target-grammar error=invalid-config' \
    'https error=secure-route-unavailable' \
    'chunked-over peer sent-complete-chunked-response bytes=65537' \
    'chunked-large-declaration peer sent-active-chunk declared=1073741825 bytes=65537 peer-write-open=true' \
    'truncated error=UnexpectedEof transferred=0' 'truncated peer sent-fin after streamed prefix'; do
    grep -Fxq "case $witness" "$config_log"
done
cleanup='cleanup=response,client,network,streams secrets=redacted'
for framing in fixed chunked; do
    grep -Fxq "case $framing-exact response status=207 delivered=65536 bodyBytesRead=65536 peer-fin=true $cleanup" "$config_log"
done
for form in fixed-over chunked-over chunked-large-declaration; do
    grep -Fxq "case $form error=body-limit" "$config_log"
done
grep -Fxq "case fixed-over response status=207 delivered=65536 bodyBytesRead=65537 peer-fin=true $cleanup" "$config_log"
grep -Fxq "case chunked-large-declaration response status=207 delivered=65536 bodyBytesRead=65537 peer-fin=true $cleanup" "$config_log"
grep -Eq "^case chunked-over response status=207 delivered=65536 bodyBytesRead=65537 peer-close=(fin|reset) $cleanup\$" "$config_log"
grep -Fxq "case truncated response status=207 delivered=8231 bodyBytesRead=8231 peer-fin=true $cleanup" "$config_log"
for fault in fixed-over-close-fault truncated-close-fault; do
    grep -Fxq "case $fault native close=1 real=success injected=EIO" "$config_log"
done
grep -Fxq 'case fixed-over-close-fault error=body-limit' "$config_log"
grep -Fxq 'case truncated-close-fault error=UnexpectedEof transferred=0' "$config_log"
grep -Fxq 'case truncated-close-fault peer sent-fin after streamed prefix' "$config_log"
grep -Fxq 'case fixed-over-close-fault response status=207 delivered=65536 bodyBytesRead=65537 peer-fin=true cleanup=response,client-EIO,network,streams secrets=redacted' "$config_log"
fault_cleanup='cleanup=response-EIO,client,network,streams secrets=redacted'
grep -Fxq "case truncated-close-fault response status=207 delivered=8231 bodyBytesRead=8231 peer-fin=true $fault_cleanup" "$config_log"
grep -Fx 'PASS config-http-interop' "$config_log"

# Only the consumer explicitly selecting system resolution pulls in that member.
OROS_NATIVE_DIR="$work/native" run_build resolver resolver-target > "$work/resolver-build.log" 2>&1
resolver="$work/resolver-target/release/bin/main"
inspect_binary "$resolver" "$work/resolver"
grep -Eq '[[:space:]][Tt] ol_resolver_submit$' "$work/resolver.symbols"
grep -Eq '[[:space:]][Tt] ol_resolver_prepare_query$' "$work/resolver.symbols"
if grep -Eq '[[:space:]][Tt] ol_(proc|net)_' "$work/resolver.symbols"; then
    printf 'Resolver-only consumer linked an unselected process or network acquisition member\n' >&2
    exit 1
fi
timeout -k 2s 15s "$resolver" > "$work/resolver.log" 2>&1
grep -Fx '[resolver] single-slot=Busy(0) host-256=LimitExceeded(0) original=81 successor=84' "$work/resolver.log"
grep -Fx '[resolver] clock-cleanup primary=original secondary=lookup-preserved scope=retired successor=83' "$work/resolver.log"
grep -Fx '[resolver] detailed family=ipv4 endpoint=127.0.0.1:8080 expiration=absent' "$work/resolver.log"
grep -Fx 'PASS resolver' "$work/resolver.log"
mkdir "$work/without-resolver"
cp "$archive" "$work/without-resolver/liboros_linux_native.a"
ar d "$work/without-resolver/liboros_linux_native.a" ol_resolver.o
if OROS_NATIVE_DIR="$work/without-resolver" run_build resolver resolver-symbol-negative \
    > "$work/resolver-symbol-negative.log" 2>&1; then
    printf 'System resolver linked without its native member\n' >&2
    exit 1
fi
grep -Eiq '(undefined (reference to|symbol:)|unresolved external symbol).*ol_resolver_prepare_query' \
    "$work/resolver-symbol-negative.log"
printf 'PASS resolver-symbol-negative\n'

# A numeric HTTP application must depend on network acquisition, not just
# compile because the file and stream members happen to be present.
mkdir "$work/without-network"
cp "$archive" "$work/without-network/liboros_linux_native.a"
ar d "$work/without-network/liboros_linux_native.a" ol_network.o
if OROS_NATIVE_DIR="$work/without-network" run_build http_loopback network-symbol-negative \
    > "$work/network-symbol-negative.log" 2>&1; then
    printf 'Numeric HTTP linked without its network acquisition member\n' >&2
    exit 1
fi
grep -Eiq '(undefined (reference to|symbol:)|unresolved external symbol).*ol_net_(new|submit|stage)' \
    "$work/network-symbol-negative.log"
printf 'PASS network-symbol-negative\n'

# An absent archive is a manifest error. A valid archive missing just process
# code must instead fail linking the process executable on a production symbol.
mkdir "$work/without-process"
cp "$archive" "$work/without-process/liboros_linux_native.a"
ar d "$work/without-process/liboros_linux_native.a" ol_process.o
if OROS_NATIVE_DIR="$work/without-process" run_build process process-symbol-negative > "$work/process-symbol-negative.log" 2>&1; then
    printf 'Process provider linked without its native member\n' >&2
    exit 1
fi
grep -Eiq '(undefined (reference to|symbol:)|unresolved external symbol).*ol_proc_(new|submit|plan_new)' \
    "$work/process-symbol-negative.log"
printf 'PASS process-symbol-negative\n'
ar d "$work/without-process/liboros_linux_native.a" ol_resolver.o
OROS_NATIVE_DIR="$work/without-process" run_build http_loopback numeric-minimal-target \
    > "$work/numeric-minimal-build.log" 2>&1
timeout -k 2s 30s "$work/numeric-minimal-target/release/bin/main" > "$work/numeric-minimal.log" 2>&1
grep -Fxq 'PASS http-loopback accepts=2 dials=2 requests=5 truncated=1' "$work/numeric-minimal.log"
printf 'PASS numeric-without-process-or-resolver\n'
if ! expect_compile_rejection cjc --output-type=staticlib --import-path="$work/linux-process-target/release" \
    tests/consumer/negative/process_qualification_surface.cj -o "$work/process-qualification-surface.a" \
    > "$work/process-qualification-surface.log" 2>&1; then
    printf 'Expected a normal compiler rejection: process-qualification-surface.log\n' >&2
    exit 1
fi
grep -Fq "undeclared identifier 'armProcessQualification'" "$work/process-qualification-surface.log"
grep -Fq "undeclared identifier 'beforeToolSubmission'" "$work/process-qualification-surface.log"
grep -Fq "undeclared identifier 'parkProcessWakeFailure'" "$work/process-qualification-surface.log"
printf 'PASS process-qualification-surface\n'
if ! expect_compile_rejection cjc --output-type=staticlib --import-path="$work/linux-process-target/release" \
    tests/consumer/negative/process_module_surface.cj -o "$work/process-module-surface.a" \
    > "$work/process-module-surface.log" 2>&1; then
    printf 'Expected a normal compiler rejection: process-module-surface.log\n' >&2
    exit 1
fi
for helper in StreamRelease connectLinuxWake; do
    grep -Fq "undeclared identifier '$helper'" "$work/process-module-surface.log"
done
printf 'PASS process-module-surface\n'
qualification_surface() {
    local label=$1 normal=$2 policy=$3 fixture helper
    local controls="$work/$label-qualification-controls" log="$work/$label-qualification-surface.log"
    shift 3
    sed -nE 's/^public func ([[:alnum:]_]+)\(.*/\1/p' "$policy" | LC_ALL=C sort -u > "$controls"
    sed -nE 's/^ +([[:alnum:]_]+ForQualification)\(.*/\1/p' "$@" | LC_ALL=C sort -u > "$controls.calls"
    [[ -s "$controls" ]]
    cmp "$controls" "$controls.calls"
    for fixture in "$@"; do
        if ! expect_compile_rejection cjc --error-count-limit all --output-type=staticlib \
            --import-path="$work/$normal/release" "$fixture" -o "$work/$label-qualification-surface.a" >> "$log" 2>&1; then
            printf 'Expected a normal compiler rejection for %s: %s-qualification-surface.log\n' "$fixture" "$label" >&2
            exit 1
        fi
    done
    while IFS= read -r helper; do grep -Fq "undeclared identifier '$helper'" "$log"; done < "$controls"
    printf 'PASS %s-qualification-surface\n' "$label"
}
qualification_surface network http-loopback-target tests/consumer/qualification/network_qualification.cj \
    tests/consumer/negative/network_{qualification,registry}_surface.cj
# This is the very same normal CJO whose external resolver above was built and ran;
# the numeric HTTP consumer alone cannot prove the selected resolver surface.
qualification_surface resolver resolver-target tests/consumer/qualification/resolver_qualification.cj \
    tests/consumer/negative/resolver_qualification_surface.cj

cd "$work"
# Derived from the consumer list so a new consumer cannot silently drop out of
# the artifact digest (it did once, when `fs` and `url` were added).
artifacts=(oros-specification.tar native/liboros_linux_native.a native/LICENSE source/combined-delivery/LICENSE
    source/combined-delivery/THIRD_PARTY_NOTICES.md)
artifacts+=(source/combined-delivery/third_party/rfc7541/LICENSE
    source/combined-delivery/third_party/yjson/{LICENSE,THIRD_PARTY_NOTICES.md})
declared_json_artifacts=$(python3 -B inputs/scripts/release_inputs.py json-artifacts)
mapfile -t json_artifacts <<< "$declared_json_artifacts"
artifacts+=("${json_artifacts[@]}")
for source in "${psl_source[@]}"; do artifacts+=("source/combined-delivery/mpl-source/$source"); done
for example in "${examples[@]}"; do
    artifacts+=("${example//_/-}-target/release/bin/main")
done
artifacts+=("linux-target/release/bin/main" "linux-process-target/release/bin/main" "process-tool-target/release/bin/main"
    "http-loopback-target/release/bin/main" "config-http-target/release/bin/main" "resolver-target/release/bin/main")
artifacts+=(source/combined-delivery/oros/liboros.so source/combined-delivery/oros/*.cjo)
for example in "${combined_examples[@]}"; do
    artifacts+=("combined-${example//_/-}-target/release/bin/main")
    artifacts+=("source/combined-delivery/$example/cjpm.toml" "source/combined-delivery/$example/src/"*.cj)
done
# No artifact may carry this machine's paths after trimming.
leaked=0
for artifact in "${artifacts[@]}"; do
    if grep -aFq -- "$work/source" "$artifact"; then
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
locks+=("source/examples/linux_file/cjpm.lock" "source/examples/process/cjpm.lock" "source/examples/process_tool/cjpm.lock"
    "source/examples/http_loopback/cjpm.lock" "source/examples/config_http/cjpm.lock" "source/examples/resolver/cjpm.lock")
locks+=("source/combined-build/src/core/cjpm.lock")
for example in "${combined_examples[@]}"; do
    locks+=("source/combined-delivery/$example/cjpm.lock")
done
sha256sum "${locks[@]}" >> artifacts.sha256
python3 "$work/inputs/scripts/release_inputs.py" log-manifest production "$work"
python3 "$work/inputs/scripts/release_inputs.py" production "$work" --require-log-manifest
python3 inputs/scripts/release_inputs.py replay-inputs packaging > replay-inputs.paths
mapfile -t replay_inputs < replay-inputs.paths
sha256sum sources.sha256 artifacts.sha256 sdk.txt platform.txt cjpm.txt cc.txt trimpath.log events.sha256 \
    "${replay_inputs[@]}" > packaging-pass.sha256
