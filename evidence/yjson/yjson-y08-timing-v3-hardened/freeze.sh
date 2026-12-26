#!/usr/bin/env bash
# Build the hardened successor control bundle from pinned source bytes only.
#
# usage: freeze.sh WORKLOAD.tgz OUT-DIR
#
# Inputs from the reviewed v3 tree are imported by exact SHA-256 through
# sources.tsv and never edited; only this directory's own worker/runner/verifier/
# recovery/transport files and design documents are new. No workload process is
# started here.
set -euo pipefail
umask 077

[[ $# == 2 ]] || { printf 'usage: freeze.sh WORKLOAD.tgz OUT-DIR\n' >&2; exit 64; }
workload=$(realpath -- "$1")
out=$(realpath -m -- "$2")
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
design=33231be77436b7a4799b9a120f4eb75402782c18756cd88e74f8799cff6dccee
workload_sha=6a3f6bc7872ba27d7eac1fef908b9bcf650b2036f28a9160ee275c3bbe2aaaf8
(( ${#design} == 64 )) || { printf 'freeze: design placeholder unresolved\n' >&2; exit 64; }
digest() { sha256sum < "$1" | cut -d' ' -f1; }
[[ $(digest "$workload") == "$workload_sha" ]] || { printf 'freeze: workload digest mismatch\n' >&2; exit 1; }
[[ $(digest "$here/design.sha256") == "$design" ]] || { printf 'freeze: design manifest mismatch\n' >&2; exit 1; }
(cd "$here" && sha256sum --quiet --strict -c design.sha256)

mkdir -m700 -- "$out" "$out/control" "$out/control/reference" "$out/control/fixtures" "$out/tmp"
export TMPDIR="$out/tmp" TMP="$out/tmp" TEMP="$out/tmp" LC_ALL=C
stage=$out/control

# Every imported byte is checked against its pinned digest before it is copied
# unchanged. A helper or reference that drifted stops the freeze.
import() {
    local source=$1 expected=$2 destination=$3
    [[ -f $source && ! -L $source ]] || { printf 'freeze: missing import %s\n' "$source" >&2; exit 1; }
    [[ $(digest "$source") == "$expected" ]] || { printf 'freeze: import changed %s\n' "$source" >&2; exit 1; }
    cp -- "$source" "$stage/$destination"
}
base_for() {
    case $1 in
        evidence/yjson-y08-timing-v3) printf '%s\n' "$here/../yjson-y08-timing-v3" ;;
        evidence/yjson-y08-preregistered-timing) printf '%s\n' "$here/../yjson-y08-preregistered-timing" ;;
        evidence/yjson-y08-normal-gc-timing) printf '%s\n' "$here/../yjson-y08-normal-gc-timing" ;;
        *) printf 'freeze: unknown source origin %s\n' "$1" >&2; return 1 ;;
    esac
}
while IFS=$'\t' read -r role origin path checksum destination note; do
    [[ $role == role ]] && continue
    if [[ $role == owned ]]; then
        continue
    fi
    [[ $role == helper || $role == reference ]] ||
        { printf 'freeze: unknown source role %s\n' "$role" >&2; exit 1; }
    base=$(base_for "$origin") || exit 1
    import "$base/$path" "$checksum" "${destination#control/}"
done < "$here/sources.tsv"

cp -- "$here"/{protocol.md,inputs.tsv,design.sha256,sources.tsv,worker.sh,runner.py,verify.py,recovery.py,transport.sh,probe.sh,test_synthetic.py} "$stage/"

cd "$stage"
while IFS=$'\t' read -r role origin path checksum destination note; do
    [[ $role == helper || $role == reference ]] || continue
    [[ $(digest "${destination#control/}") == "$checksum" ]] ||
        { printf 'freeze: staged import changed %s\n' "$destination" >&2; exit 1; }
done < "$here/sources.tsv"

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
python3 -I -B "$here/test_hardened.py"
python3 -I -B "$here/test_cli.py"
python3 -I -B "$here/test_recovery_mock.py"
python3 -I -B -c "import runpy; m = runpy.run_path('test_synthetic.py'); assert callable(m['actual_bound_tests']), 'synthetic self-check missing'"
find . -type f -printf '%P\0' | sort -z | xargs -0 sha256sum > "$out/execution.sha256"
cp -- "$out/execution.sha256" SHA256SUMS
sha256sum --quiet --strict -c SHA256SUMS
/usr/bin/tar --sort=name --mtime=@0 --numeric-owner --owner=0 --group=0 --format=ustar -cf - . | gzip -n > "$out/control.tgz"
digest "$out/execution.sha256" | tee "$out/manifest-id"
digest "$out/control.tgz" > "$out/control-tar.sha256"
