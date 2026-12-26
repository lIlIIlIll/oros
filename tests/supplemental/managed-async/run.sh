#!/usr/bin/env bash
# Trusted qualifier output + its independently verified release-anchor.json digest + fresh disk directory.
set -euo pipefail
umask 077; ulimit -c 0
[[ $# == 3 && $2 =~ ^[a-f0-9]{64}$ ]]
here=$(dirname "$(realpath "$0")"); q=$(realpath "$1"); trusted=$2
mkdir -m700 -- "$3"; cd "$3"; work=$PWD
mkdir tmp; export TMPDIR=$work/tmp TMP=$work/tmp TEMP=$work/tmp LC_ALL=C
unset LD_PRELOAD
ln -s "$here" cases
(cd "$q"; printf '%s  release-anchor.json\n' "$trusted" | sha256sum -c -; sha256sum release-anchor.json) > anchor.log
python3 - "$q" <<'PY'
from pathlib import Path
from hashlib import sha256
import json, sys
q=Path(sys.argv[1]); a=json.loads((q/'release-anchor.json').read_text()); gates={g['gate']:g for g in a['gates']}
for name,receipt in [('daily','daily-pass.sha256'),('packaging-a','packaging-pass.sha256')]:
    g=gates[name]; assert g['exit_code']==0 and g['destination']==name and g['receipt']==receipt
    assert sha256((q/name/receipt).read_bytes()).hexdigest()==g['receipt_sha256']
PY
d=$q/daily; p=$q/packaging-a; r=$d/target/release; pure=$p/fs-target/release
(cd "$d"; sha256sum --quiet -c daily-pass.sha256)
(cd "$p"; sha256sum --quiet -c packaging-pass.sha256)
cjc -v > sdk.txt; cmp sdk.txt "$d/sdk.txt"; cmp sdk.txt "$p/sdk.txt"
grep -Fxq 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' sdk.txt
[[ $(uname -sm) == 'Linux x86_64' ]]
# Bind the actual link inputs, not merely an old PASS line. Relative names only.
(cd "$q"; sha256sum daily/qualification-overlays.tsv daily/native/liboros_linux_native.a 
 for base in daily/target/release packaging-a/fs-target/release; do
   for unit in fs path io concurrent time bytes; do sha256sum "$base/oros/"{liboros."$unit".a,oros."$unit".cjo}; done
 done
 for unit in net process env iter; do sha256sum daily/target/release/oros/{liboros."$unit".a,oros."$unit".cjo}; done
 sha256sum daily/target/release/oros_linux/{liboros_linux.a,oros_linux.cjo} daily/sources.sha256 packaging-a/sources.sha256) > linked-inputs.sha256
while IFS=: read -r src target; do cmp "$d/source/$src" "$d/qualification/$target"; done < "$d/qualification-overlays.tsv"
for name in fs-import tools wrapped peek empty; do
    cjc --import-path="$pure" "cases/$name.cj" -L "$pure/oros" -loros.fs -loros.path -loros.io -loros.concurrent -loros.time -loros.bytes -o "$name" > "$name.build" 2>&1
done
cjc cases/baseline.cj -o baseline > baseline.build 2>&1
cjc --import-path="$r" cases/fs.cj -L "$r/oros" -L "$r/oros_linux" -L "$d/native" -loros_linux -loros.net -loros.process -loros.fs -loros.env -loros.path -loros.io -loros.concurrent -loros.time -loros.bytes -loros.iter -loros_linux_native -lpthread -o fs > fs.build 2>&1
sha256sum cases/*.cj cases/*.gdb cases/run.sh fs fs-import tools wrapped peek empty baseline > witnesses.sha256
timeout -k 2 10 ./empty > empty.log
for api in readExactAsync readExactDirect writeAllAsync writeAllDirect; do
    grep -Fxq "PASS $api: open+closed x healthy/cancel/expired/cancel+expired/foreign/cancel+foreign empty=Unit clock/lifecycle/read/write delta=0/0/0/0; nonempty sentinel=1 foreign>cancel>expired" empty.log
done
timeout -k 2 20 ./wrapped > wrapped.log
# Two independent compiled expressions. A crash, missing import or wrong signature is not the expected rejection.
status=0; cjc --diagnostic-format=noColor --error-count-limit all --output-type=staticlib --import-path="$pure" cases/fs-absence.cj -o negative.a > fs-absence.log 2>&1 || status=$?
[[ $status == 1 && $(grep -c '^error:' fs-absence.log) == 2 ]]
grep -Fq "'close' is not a member of struct 'FileResource'" fs-absence.log
grep -Fq "expected 'Enum-OpenMode' in 'oros.fs', found 'Enum-OpenMode' in 'std.fs'" fs-absence.log
nm -g --defined-only "$pure/oros/liboros.fs.a" > fs.archive-symbols
nm fs-import > fs-import.symbols; nm baseline > baseline.symbols
readelf -d fs-import > fs-import.dynamic
grep -Fq '_CGP7oros.fsifHv' fs-import.symbols
if grep -Fq '_CGP7oros.fsifHv' baseline.symbols || grep -Eq '(^|[[:space:]])ol_[[:alnum:]_]|oros_linux' fs-import.symbols; then exit 1; fi
python3 - "$p" <<'PY' > fs-api.log
from pathlib import Path
from hashlib import sha256
import re,sys
p=Path(sys.argv[1]); rel='src/core/src/fs/fs.cj'; src=p/'source'/rel
assert {x.name for x in src.parent.glob('*.cj')}=={'fs.cj'}
assert (sha256(src.read_bytes()).hexdigest()+'  '+rel) in (p/'sources.sha256').read_text().splitlines()
text=re.sub(r'/\*.*?\*/','',src.read_text(),flags=re.S)
assert re.findall(r'^public (?:enum|struct|interface|func) (\w+)',text,re.M)==['OpenMode','FileResource','FileBackend','openWith']
syms=Path('fs.archive-symbols').read_text()
assert set(re.findall(r' D oros\.fs:(\w+)\.ti$',syms,re.M))=={'OpenMode','FileResource','FileBackend'}
assert set(re.findall(r' T (_CN7oros\.fs\S+)',syms))=={'_CN7oros.fs12FileResource6<init>HRN7oros.io9FileViewsERN9oros.path4PathE','_CN7oros.fs8openWithHNNat6OptionICNY_11FileBackendEERN9oros.path4PathENNY_8OpenModeE'}
print('PASS packaged fs public types OpenMode/FileResource/FileBackend; openWith + FileResource.init; no std.fs wrappers')
PY
for exe in baseline fs-import; do
    CJ_PROCESSOR_NUM=2 timeout -k 2 15 strace -f -qq -e trace=clone,clone3 -e status=successful -o "$exe.trace" "./$exe" > "$exe.log"
    grep -Fxq 'pure program returned' "$exe.log"
done
base=$(grep -c 'CLONE_THREAD' baseline.trace); got=$(grep -c 'CLONE_THREAD' fs-import.trace)
[[ $base -gt 0 && $base == "$got" ]]
printf 'PASS fs-import successful CLONE_THREAD SDK baseline=%s fs-only=%s extra=0\n' "$base" "$got" > fs-threads.log
# Do not wait in a GDB Python callback: the debugger event loop must service
# unrelated OS threads while the chosen worker is withheld. No inferior writes.
debug_gate() (
    name=$1; signal=$2; shift 2; mkdir "$name-window"; cd "$name-window"
    if [[ $name == fs ]]; then printf AAAAAAA > file; fi
    { until [[ -e $signal ]]; do sleep .02; done; printf '%s\n' 'echo RELEASE observed external gate\n' 'continue -a' 'quit $_exitcode'; } |
      CJ_PROCESSOR_NUM=4 timeout -k 2 20 gdb -q -nx -x "../cases/$name.gdb" --args "../$name" "$@" > "../$name.gdb.log" 2>&1
)
# Bound the entire producer/consumer pipeline, including the marker waiter.
export -f debug_gate
timeout -k 2 24 bash -c 'set -euo pipefail; debug_gate tools pop-stopped'
grep -Fq 'HOLD BufferedReadCache.deferredError immediately after CompositeCall.commit returned' tools.gdb.log
grep -E '^PASS ' tools.gdb.log > tools.log
grep -Fq 'before deferredError returned' tools.log
timeout -k 2 24 bash -c 'set -euo pipefail; debug_gate peek aborted'
grep -Fq 'OBSERVE peek Operation.await registered on runtime wait queue' peek.gdb.log
grep -Fq 'HOLD same logical observer before SDK context restore' peek.gdb.log
grep -Fxq 'PASS peek waiter saw ABCD after peer abort; consume(1)=BrokenPipe(0)' peek.gdb.log
timeout -k 2 24 bash -c 'set -euo pipefail; debug_gate fs detach-checked file'
grep -Fq 'HOLD real LinuxFile.shutdown inside ProviderEngine.finishTerminal, before detach' fs.gdb.log
grep -Fxq 'PASS managed-fs' fs.gdb.log
cat empty.log tools.log wrapped.log fs-api.log fs-threads.log
grep -E '^(OBSERVE|HOLD|PASS|\[fs-witness\])' peek.gdb.log fs.gdb.log
printf 'PASS managed async + fs witnesses\n'
