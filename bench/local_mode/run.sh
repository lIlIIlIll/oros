#!/usr/bin/env bash
# Loaded Daily SDK: bash bench/local_mode/run.sh NEW_DIRECTORY
# Heap runs print case, calls, checksum, unit and batch total. For timed runs on an
# isolated server, pin CPU and memory and invoke each VARIANT/match --time.
set -euo pipefail
umask 077
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
mkdir -- "${1:?expected a new output directory}"
cd -- "$1"
export TMPDIR="$PWD" TMP="$PWD" TEMP="$PWD"
compiler=(timeout -k 2s 45s cjc -O2)
cjc --version | tee sdk.txt
cp -R -- "$root/src/core/src/"{path,glob} .
cp -- "$root/bench/local_mode/"{glob.patch,glob_match.cj,run.sh} .
sha256sum path/*.cj glob/*.cj glob.patch glob_match.cj run.sh > inputs.sha256
mkdir oros
"${compiler[@]}" -p path --no-sub-pkg --output-type=staticlib --output-dir=oros -o liboros.path.a

# Only oros.glob varies. The driver, oros.path and link options stay ordinary.
for variant in default flags local; do
    mkdir "$variant"
    cp -R -- oros glob "$variant/"
    (
        cd "$variant"
        options=()
        if [[ $variant != default ]]; then options=(--experimental --enable-local-mode); fi
        if [[ $variant == local ]]; then patch --batch --forward --fuzz=0 -d glob -p1 < ../glob.patch; fi
        "${compiler[@]}" "${options[@]}" -p glob --no-sub-pkg --import-path=. \
            --output-type=staticlib --output-dir=oros -o liboros.glob.a
        "${compiler[@]}" ../glob_match.cj --import-path=. -L oros -loros.glob -loros.path --static-std -o match
        printf '%s\n' "$variant"
        timeout -k 2s 20s ./match | tee heap.tsv
    )
done
sha256sum {default,flags,local}/{glob/glob.cj,match,heap.tsv} > results.sha256
