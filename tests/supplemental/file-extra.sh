#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ $# == 2 ]] || { echo 'usage: file-extra.sh VERIFIED_DAILY NEW_WORKDIR' >&2; exit 2; }
here=$(dirname -- "$(realpath -e -- "$0")")
base=$(realpath -e -- "$1"); diff="$here/file-extra.patch"; checker="$here/file-extra-check.py"; w=$(realpath -m -- "$2")
mkdir -m 700 -- "$w"
mkdir -- "$w/tmp" "$w/fixtures" "$w/daily"
export TMPDIR="$w/tmp" TMP="$w/tmp" TEMP="$w/tmp"
(cd -- "$base/source"; sha256sum -c "$base/sources.sha256" --quiet) > "$w/daily/file-extra-source-check.log" 2>&1
cp -a -- "$base/qualification/." "$w/qualification"
cp -a -- "$base/native" "$w/native"
while IFS=: read -r source destination; do
    cmp -- "$base/source/$source" "$w/qualification/$destination"
done < "$base/qualification-overlays.tsv"
patch --batch --forward --fuzz=0 -s -d "$w/qualification" -p1 < "$diff"
export LIBRARY_PATH="$w/native${LIBRARY_PATH:+:$LIBRARY_PATH}"
strict=(--strict-pr05)
(cd -- "$w/qualification/consumer"; cjc -v; cjpm -v; cjpm build --target-dir "$w/target") > "$w/daily/file-extra-build.log" 2>&1
printf '%s\n' 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' 'Target: x86_64-unknown-linux-gnu' | diff -u - <(head -n 2 "$w/daily/file-extra-build.log")
{
    (cd -- "$base"; sha256sum sources.sha256 qualification-overlays.tsv)
    (cd -- "$w"; sha256sum native/liboros_linux_native.a target/release/bin/main)
    printf '%s  qualification-input.patch\n' "$(sha256sum < "$diff" | cut -d ' ' -f 1)"
} > "$w/daily/file-extra-sources.sha256"
failed=0
for n in pr01 pr04 pr05 pr15 pr24 ne10; do
    printf '%s' AAAAAAA > "$w/fixtures/a"
    printf '%s' BBBBBBB > "$w/fixtures/b"
    scenario=file-extra-$n
    [[ $n != pr04 ]] || scenario=nm-m6-notify
    code=0
    runner=(env)
    if [[ $n == pr05 && ${#strict[@]} == 1 ]]; then runner+=(cjProcessorNum=1); fi
    "${runner[@]}" timeout -k 1s 12s \
        "$w/target/release/bin/main" "$scenario" "$w/fixtures/a" "$w/fixtures/b" \
        > "$w/daily/file-extra-$n.log" 2>&1 || code=$?
    printf '[runner] outcome=%d\n' "$code" >> "$w/daily/file-extra-$n.log"
    ((code == 0)) || failed=1
done
python3 "$checker" "$w/daily" "${strict[@]}" | tee "$w/daily/file-extra-verdict.log" || failed=1
exit "$failed"
