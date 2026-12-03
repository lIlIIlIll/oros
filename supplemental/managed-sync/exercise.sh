#!/usr/bin/env bash
# Internal common exercise; run.sh supplies authenticated qualification inputs.
set -euo pipefail
umask 077; ulimit -c 0
[[ $# == 4 ]]; here=$(dirname "$(realpath "$0")"); src=$(realpath "$1"); lib=$(realpath "$2"); so=$(realpath "$3")
mkdir -m700 -- "$4"; cd "$4"; w=$PWD; mkdir tmp
export TMPDIR=$w/tmp TMP=$w/tmp TEMP=$w/tmp LC_ALL=C cjHeapSize=128MB; unset LD_PRELOAD
ln -s "$here" cases
units=(-loros.io -loros.concurrent -loros.time -loros.bytes)
cli() { local l=$1; shift; cjc --diagnostic-format=noColor --import-path="$l" -L "$l/oros" "$@"; }
run() { timeout -k 2s 30s "$@"; }
compile_consumer() { cli "$1" "${units[@]}" -p cases/public -o "$2"; }
compile_readers() { cli "$1" -loros.testing "${units[@]}" cases/readers.cj -o "$2"; }
ring() { (cd "$1/core"; cjpm test src/io --filter '*wrappedReserveKeepsBackingUntilGrowth*' --target-dir "$w/$1-test"); }
negative_ctor() { cjc --diagnostic-format=noColor --output-type=staticlib --import-path="$1" cases/copy_constructor.cj -o "$2"; }
cli "$so" -loros -p cases/public -o combined-consumer > combined-build.log 2>&1
LD_LIBRARY_PATH="$so/oros${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" run ./combined-consumer sync-contracts > sync-contracts.log
grep -Fxq 'PASS sync-contracts' sync-contracts.log
compile_consumer "$lib" pure-consumer > pure-build.log 2>&1
run ./pure-consumer read-byte-heap > read-byte-heap.log
grep -Fq 'calls=131072 allocated-heap-delta=0 collections=0' read-byte-heap.log
run gdb -q -nx -batch -x cases/byte_allocation.gdb ./pure-consumer > typed-arrays.log 2>&1
grep -Fxq 'PASS typed-byte-allocation' typed-arrays.log
cli "$lib" "${units[@]}" cases/byte-at.cj -o byte-at > byte-at-build.log 2>&1
run ./byte-at > byte-at.log; grep -Fq 'PASS byteAt bounds=' byte-at.log
cli "$lib" -loros.bytes cases/byte_view_index.cj -o index > index-build.log 2>&1
run ./index pressure > index-pressure.log; for i in {1..4}; do run ./index; done > index-samples.log
compile_readers "$lib" readers > readers-build.log 2>&1
status=0; negative_ctor "$lib" rejected.a >copy-constructor.log 2>&1 || status=$?
[[ $status == 1 && $(grep -c '^error:' copy-constructor.log) == 1 && ! -e rejected.a ]]; grep -Fxq "error: no matching constructor for call 'CopyException'" copy-constructor.log
for name in whitebox controls boxed; do mkdir "$name"; cp -a -- "$src" "$name/core"; done
[[ ! -f whitebox/core/src/io/sync_reserve_test.cj ]]; cp cases/ring_test.cj whitebox/core/src/io/sync_reserve_test.cj
ring whitebox > ring.raw 2>&1; sed -E $'s/\033\\[[0-9;]*m//g' ring.raw > ring.log
grep -Fq '[ PASSED ] CASE: wrappedReserveKeepsBackingUntilGrowth' ring.log
for f in array-controls ring-clone public-constructor; do patch --batch --forward --fuzz=0 -s -d controls -p1 < "cases/$f.patch"; done
# Build product/control consumer separately: test-only ring access is not linked into consumer archives.
(cd controls/core; cjpm build --target-dir "$w/controls-target") > controls-build.log 2>&1
c=$w/controls-target/release
negative_ctor "$c" public.a > public-constructor.log 2>&1; [[ -s public.a ]]; printf 'PASS identical call accepted with public constructor\n' >> public-constructor.log
compile_consumer "$c" control-consumer > control-consumer-build.log 2>&1
run ./control-consumer sync-contracts > control-semantics.log; grep -Fxq 'PASS sync-contracts' control-semantics.log
status=0; run gdb -q -nx -batch -x cases/byte_allocation.gdb ./control-consumer > arrays-negative.log 2>&1 || status=$?
[[ $status == 1 ]]; grep -Fxq 'PASS byte-allocation' arrays-negative.log
grep -Fq 'phase=measuredReadBytes calls=64 array-allocator-calls=64' arrays-negative.log; grep -Eq 'phase=measuredWriteBytes calls=64 .*raw-descriptors=64' arrays-negative.log
cp cases/ring_test.cj controls/core/src/io/sync_reserve_test.cj
status=0; ring controls > ring-negative.raw 2>&1 || status=$?
sed -E $'s/\033\\[[0-9;]*m//g' ring-negative.raw > ring-negative.log
[[ $status == 1 ]]; grep -Fq 'sufficient reserve replaced ring backing' ring-negative.log; grep -Eq '\[ ERROR +\] CASE: wrappedReserveKeepsBackingUntilGrowth' ring-negative.log
patch --batch --forward --fuzz=0 -s -d boxed -p1 < cases/boxed-controls.patch
(cd boxed/core; cjpm build --target-dir "$w/boxed-target") > boxed-build.log 2>&1
compile_readers "$w/boxed-target/release" boxed-readers > boxed-readers-build.log 2>&1
for round in 1 2; do for bin in boxed-readers readers readers boxed-readers; do for model in bytes memory queue buffered scripted; do
    if [[ $bin == readers ]]; then mode=check; else mode=measure; fi
    printf '%s\t%s\t' "$round" "$bin"; run "./$bin" "$model" "$mode"
done; done; done > hit-samples.tsv
python3 - <<'PY' > hit-verdict.log
from collections import Counter
from pathlib import Path
import re
rows=Counter()
for line in Path('hit-samples.tsv').read_text().splitlines():
    m=re.fullmatch(r'([12])\t(readers|boxed-readers)\t\[hit\] model=(bytes|memory|queue|buffered|scripted) reads=64256 ns=([1-9]\d*) checksum=8032000 allocated=(\d+) gc=0',line)
    if not m or (m[2]=='readers')!=(int(m[5])==0): raise SystemExit('incorrect hit/control witness: '+line)
    rows[m[1],m[2],m[3]]+=1
if len(rows)!=20 or set(rows.values())!={2}: raise SystemExit('incomplete counterbalanced samples')
for model in ('bytes','memory','queue','buffered','scripted'):
    print(f'PASS model={model} samples=4 reads=64256 checksum=8032000 allocated=0 gc=0; boxed-controls=4 allocated>0 gc=0')
PY
( cd cases; find . -type f -print0 | sort -z | xargs -0 sha256sum ) > fixtures.sha256
sha256sum combined-consumer pure-consumer byte-at index readers boxed-readers control-consumer public.a *.log hit-samples.tsv > evidence.sha256
printf 'PASS managed sync supplemental: public semantics, five allocation-free hot readers, ring retention, constructor rejection and differential controls\n'
