#!/usr/bin/env bash
# Loaded Daily SDK: bash bench/local_mode/regex.sh NEW_DIRECTORY
# Output: case, calls, charged steps, unit, batch total. On an isolated CPU and NUMA
# node run VARIANT/match CASE --time for timing instead of collection-free heap growth.
set -euo pipefail
umask 077
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
mkdir -- "${1:?expected a new output directory}"
cd -- "$1"
export TMPDIR="$PWD" TMP="$PWD" TEMP="$PWD"
cjc --version | tee sdk.txt
mkdir core src
cp -R "$root/src/core/"{cjpm.toml,src} core/
cp "$root/src/json/json_algorithms/src/"{linear_regex,linear_regex_match,schema_regex_table,work_limits}.cj src/
cp "$root/bench/local_mode/regex_match.cj" src/
cp "$root/bench/local_mode/"{linear_regex.patch,linear_regex_hybrid.patch,regex.sh} .
find core src linear_regex*.patch regex.sh -type f -print0 | sort -z | xargs -0 sha256sum > inputs.sha256
(cd core && timeout -k 5s 240s cjpm build -j8) > core.log 2>&1 || { tail -40 core.log >&2; exit 1; }
# Static archives are resolved left to right, starting with the JsonException dependency.
link=(--import-path="$PWD/core/target/release" -L "$PWD/core/target/release/oros"
    -loros.json -loros.serialization -loros.serialization.number_lexing
    -loros.io -loros.binary -loros.bytes -loros.concurrent -loros.time)

# Measure both sides of the 256-state threshold as well as the original geometric sweep.
scenarios=(literal branch wide early-miss long table)
for states in 8 16 32 64 128 255 256 257 512 1024 2048 4096 8192; do
    scenarios+=("hit-$states" "miss-$states")
done
for variant in default flags local hybrid; do
    mkdir "$variant"
    cp -R src "$variant/"
    (
        cd "$variant"
        options=()
        if [[ $variant != default ]]; then options=(--experimental --enable-local-mode); fi
        if [[ $variant == local || $variant == hybrid ]]; then
            patch --batch --forward --fuzz=0 -d src -p1 < ../linear_regex.patch
        fi
        if [[ $variant == hybrid ]]; then
            # Generate both receiver modes from one matcher; keep the original hot loop unchanged.
            mv src/linear_regex_match.cj src/linear_regex_local_match.cj
            cp ../src/linear_regex_match.cj src/
            patch --batch --forward --fuzz=0 -d src -p1 < ../linear_regex_hybrid.patch
        fi
        timeout -k 2s 60s cjc -O2 -p src "${options[@]}" "${link[@]}" --static-std -o match
        echo "$variant"
        timeout -k 2s 30s ./match state-limit
        # One process per case: previous batches must not consume the next case's GC headroom.
        for scenario in "${scenarios[@]}"; do
            timeout -k 2s 30s ./match "$scenario" | tee -a heap.tsv
        done
        [[ $(wc -l < heap.tsv) == $((${#scenarios[@]} * 7)) ]]
        cut -f1-4 heap.tsv > charges.tsv
        if [[ $variant != default ]]; then cmp ../default/charges.tsv charges.tsv; fi
    )
done
sha256sum {default,flags,local,hybrid}/{src/*.cj,match,heap.tsv} > results.sha256
