#!/usr/bin/env bash
# In the pinned SDK shell: bash run.sh QUALIFICATION TRUSTED_ANCHOR_SHA256 NEW_DISK_WORK
# This is a source-bound supplemental witness, not another packaging or Daily receipt.
set -eu -o pipefail
umask 077; ulimit -c 0
[[ $# == 3 && $2 =~ ^[a-f0-9]{64}$ ]]
here=$(dirname "$(realpath -e -- "$0")"); q=$(realpath -e -- "$1"); trusted=$2
mkdir -m 700 -- "$3"; cd "$3"; root=$PWD
mkdir tmp raw positive; export TMPDIR="$root/tmp" TMP="$root/tmp" TEMP="$root/tmp" LC_ALL=C
unset LD_PRELOAD
cp -- "$q/release-anchor.json" anchor.json
printf '%s  anchor.json\n' "$trusted" | sha256sum -c - > raw/anchor.log
cjc -v > raw/sdk.txt
grep -Fxq 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' raw/sdk.txt
grep -Fxq 'Target: x86_64-unknown-linux-gnu' raw/sdk.txt; [[ $(uname -sm) == 'Linux x86_64' ]]
cp -r -- "$q/daily/source/src/core/src/concurrent" positive/concurrent
python3 - <<'PY' > raw/positive-source.sha256
import hashlib, json, pathlib
common = json.loads(pathlib.Path('anchor.json').read_text())['inventories']['common']
prefix = 'src/core/src/concurrent/'
expected = {p[len(prefix):]: h for p, h in common.items() if p.startswith(prefix)}
files = sorted(pathlib.Path('positive/concurrent').rglob('*'))
actual = {p.relative_to('positive/concurrent').as_posix(): hashlib.sha256(p.read_bytes()).hexdigest() for p in files if p.is_file()}
if 'scope.cj' not in actual or expected != actual:
    raise SystemExit('concurrent source differs from frozen inventory')
for p, h in sorted(actual.items()): print(f'{h}  {prefix}{p}')
PY
cp "$here"/{quiet.cj,returns.gdb,early.patch,tail.patch,run.sh} .
sha256sum quiet.cj returns.gdb early.patch tail.patch run.sh > raw/fixtures.sha256
for model in early tail; do
    mkdir "$model"; cp -r positive/concurrent "$model/"
    patch --fuzz=0 --batch -d "$model/concurrent" -p1 < "$model.patch" > "raw/$model-patch.log"
done
for model in positive early tail; do
    mkdir -p "$model/mod/oros"
    cjc -p "$model/concurrent" --no-sub-pkg --output-dir="$model/mod/oros" --output-type=staticlib -o=liboros.concurrent.a > "raw/$model-build.log" 2>&1
    cjc quiet.cj --import-path="$model/mod" -L "$model/mod/oros" -loros.concurrent -o="$model/main" >> "raw/$model-build.log" 2>&1
    sha256sum "$model"/mod/oros/{liboros.concurrent.a,oros.concurrent.cjo} "$model/main" >> raw/binaries.sha256
    rc=0; timeout -k 2s 20s "$model/main" > "raw/$model.log" 2>&1 || rc=$?
    printf '%s %s\n' "$model" "$rc" >> raw/status
    case $model in
        positive) [[ $rc == 0 ]]; grep -Fxq 'PASS quiet first=Pending second=Pending callback-tail-at-each-return=true deliveries=1' "raw/$model.log";;
        early) [[ $rc == 11 ]]; grep -Fxq 'FAIL quiet first-unsubscribe-returned-before-Pending tail-at-return=false' "raw/$model.log";;
        tail) [[ $rc == 12 ]]; grep -Eq '^FAIL quiet first-Pending=true tail-entered=true second-Pending=false .*second-tail-at-return=false$' "raw/$model.log";;
    esac
    QUIET_MODEL="$model" timeout -k 2s 30s gdb -q -nx -batch -x returns.gdb --args "$model/main" > "raw/$model-native.log" 2>&1
    grep -E '^\[trace\]' "raw/$model-native.log"
done
printf 'PASS supplemental quiet: source, Pending and normal-return order, two independent mutations\n'
