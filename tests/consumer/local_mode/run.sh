#!/usr/bin/env bash
# Opt-in: bash tests/consumer/local_mode/run.sh in a Cangjie SDK shell with local mode support.
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/../../.." && pwd)
source "$root/scripts/release_gate.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export TMPDIR="$work" TMP="$work" TEMP="$work" LC_ALL=C

# Both consumers link the same ordinary library; only the probes opt into local mode.
compiler=(timeout -k 2s 30s cjc)
"${compiler[@]}" --version
mkdir "$work/oros"
"${compiler[@]}" -p "$root/src/core/src/bytes" --no-sub-pkg --output-dir="$work/oros" \
    --output-type=staticlib -o liboros.bytes.a

run_consumer() {
    local name=$1
    shift
    "${compiler[@]}" "$@" --import-path="$work" -L "$work/oros" -loros.bytes -o "$work/$name"
    timeout -k 2s 10s "$work/$name" | tee "$work/$name.log"
    require_scenario_pass "$name" "$work/$name.log"
}

reject() {
    local fixture=$1 expected=$2 log="$work/$1.log"
    if ! expect_compile_rejection "${compiler[@]}" "${local_mode[@]}" --import-path="$work" \
        --output-type=staticlib "$root/tests/consumer/negative/$fixture.cj" -o "$work/$fixture.a" > "$log" 2>&1 ||
        [[ $(grep -c '^error:' "$log") != 1 ]] || ! grep -Fq -- "$expected" "$log"; then
        cat "$log" >&2
        printf 'Expected %s to fail with: %s\n' "$fixture" "$expected" >&2
        exit 1
    fi
    printf 'PASS %s: %s\n' "$fixture" "$expected"
}

local_mode=(--experimental --enable-local-mode --diagnostic-format=noColor)
run_consumer bytes -p "$root/examples/bytes/src"
run_consumer local-mode "${local_mode[@]}" "$root/tests/consumer/local_mode/positive.cj"
reject local_mode_return 'error: cannot return expression of internal @local! mode'
reject local_mode_view "expected 'Struct-Array<UInt8>', found 'Struct-Array<UInt8> @local!'"
