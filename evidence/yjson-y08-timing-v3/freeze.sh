#!/usr/bin/env bash
set -euo pipefail
umask 077

# Build only the controls. The original qualification ELFs are never invoked or rebuilt.
[[ $# == 2 ]]
workload=$(realpath -- "$1")
out=$(realpath -m -- "$2")
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
previous=$here/../yjson-y08-preregistered-timing
reference=$here/../yjson-y08-normal-gc-timing
design=a2666bb08eeeb9748c005037542f0d7c02611891f3961deefe54650566ec88af
old_manifest=1a21ceda9b756b4b84d5326b6a1a0b684aa405665243dfcb2f926dce8f5114d4
workload_sha=6a3f6bc7872ba27d7eac1fef908b9bcf650b2036f28a9160ee275c3bbe2aaaf8
digest() { sha256sum < "$1" | cut -d' ' -f1; }
[[ $(digest "$workload") == "$workload_sha" && $(digest "$here/design.sha256") == "$design" ]]
[[ $(digest "$previous/preregistration.sha256") == "$old_manifest" ]]
(cd "$here"; sha256sum --quiet --strict -c design.sha256)
mkdir -m700 -- "$out" "$out/control" "$out/control/reference" "$out/control/fixtures" "$out/tmp"
export TMPDIR="$out/tmp" TMP="$out/tmp" TEMP="$out/tmp" LC_ALL=C
stage=$out/control
cp -- "$here"/{protocol.md,inputs.tsv,design.sha256,slot.h,warm.c,clock.c,observer.c,clock-sites.tsv,runner.py,test_target.c,test_executor.py,transport.sh,worker.sh,verify.py,freeze.sh} "$stage/"
cp -- "$previous/run_timing.py" "$stage/gate.py"
cp -- "$reference/"{value-samples.tsv,typed-dom-samples.tsv,native-samples.tsv,exact-samples.tsv,allocation.tsv} "$stage/reference/"
cd "$stage"
grep '^.*  reference/' "$previous/preregistration.sha256" | sha256sum --quiet --strict -c -
[[ $(awk '$2=="run_timing.py"{print $1}' "$previous/preregistration.sha256") == "$(digest gate.py)" ]]
/usr/bin/tar -xOf "$workload" ./measure_value.py > "$out/tmp/measure_value.py"
python3 -I -B - "$out/tmp/measure_value.py" <<'PY'
import csv
from hashlib import sha256
import json
from pathlib import Path
import runpy
import sys

source = runpy.run_path(sys.argv[1])
fixtures = {name: json.dumps(items, separators=(',', ':')) for name, items in source['SAMPLES'].items()}
fixtures['exact'] = '[' + ','.join(source['EXACT_TOKENS']*512) + ']'
digests = {name: sha256(fixture.encode()).hexdigest() for name, fixture in fixtures.items()}
for path in Path('reference').glob('*-samples.tsv'):
    with path.open() as f:
        for row in csv.DictReader(f, delimiter='\t'):
            if digests[row['case']] != row['input_sha256']:
                raise ValueError(f'{path.name}: frozen fixture differs')
for name, fixture in fixtures.items():
    Path('fixtures', f'{name}.json').write_bytes(fixture.encode())
PY
cc=$(realpath -- "$(command -v cc)")
flags=(-std=c17 -O2 -Wall -Wextra -Werror)
"$cc" "${flags[@]}" -DY08_SYNTHETIC_DELAY -fPIE -pie warm.c -o warm-delayed
"$cc" "${flags[@]}" -fPIE -pie warm.c -o warm
"$cc" "${flags[@]}" -fPIE -pie observer.c -o observer
"$cc" "${flags[@]}" -fPIE -pie test_target.c -o test-target
"$cc" "${flags[@]}" -fPIC -shared clock.c -ldl -o clock.so
nm test-target | awk '$3=="first_return"{a=$1} $3=="second_return"{b=$1} END{if(!a||!b)exit 1;printf "%s\t%s\n",a,b}' > synthetic-sites.tsv
printf 'scope\tvalue\ncompiler-sha256\t%s\ncompiler-version\t%s\ncompiler-target\t%s\nflags\t%s\n' \
    "$(digest "$cc")" "$("$cc" -dumpfullversion)" "$("$cc" -dumpmachine)" "${flags[*]}" > build.tsv
bash -n transport.sh
bash -n worker.sh
python3 -I -B test_executor.py
find . -type f -printf '%P\0' | sort -z | xargs -0 sha256sum > "$out/execution.sha256"
cp -- "$out/execution.sha256" SHA256SUMS
sha256sum --quiet --strict -c SHA256SUMS
/usr/bin/tar --sort=name --mtime=@0 --numeric-owner --owner=0 --group=0 --format=ustar -cf - . | gzip -n > "$out/control.tgz"
digest "$out/execution.sha256" | tee "$out/manifest-id"
digest "$out/control.tgz" > "$out/control-tar.sha256"
