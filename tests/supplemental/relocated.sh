#!/usr/bin/env bash
# Run in the pinned Linux x86_64 Daily shell, on a trusted release_export.py archive.
set -euo pipefail
umask 077
current=false
if [[ ${1:-} == --current ]]; then current=true; shift; fi
if (( $# != 3 )); then echo 'usage: relocated.sh [--current] ARCHIVE EXPECTED_SHA256 NEW_DISK_DIRECTORY' >&2; exit 2; fi
archive=$(realpath -e -- "$1"); digest=$2; work=$(realpath -m -- "$3")
[[ $digest =~ ^[a-f0-9]{64}$ && $(sha256sum < "$archive" | cut -d' ' -f1) == "$digest" ]]
mkdir -m700 -- "$work"; cd "$work"; mkdir tmp install projects target
export TMPDIR="$PWD/tmp" TMP="$PWD/tmp" TEMP="$PWD/tmp"
unset LD_PRELOAD
cjc -v > sdk.txt
if ! "$current"; then
    grep -Fxq 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' sdk.txt
fi
grep -Fxq 'Target: x86_64-unknown-linux-gnu' sdk.txt; [[ $(uname -sm) == 'Linux x86_64' ]]
python3 - "$archive" "$current" <<'PY'
import re
import sys, tarfile
from pathlib import Path
with tarfile.open(sys.argv[1], 'r:') as archive:
    names = set()
    for item in archive:
        path = Path(item.name)
        if (item.name in names or not item.isreg() or path.is_absolute() or '..' in path.parts
                or path.as_posix() != item.name or item.uid or item.gid or item.mtime or item.pax_headers):
            raise ValueError('invalid release member')
        names.add(item.name)
    if sys.argv[2] == 'true':
        sdk = re.fullmatch(rb'Cangjie Compiler: (1\.3\.0(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?) \(cjnative\)\n'
                           rb'Target: x86_64-unknown-linux-gnu\n', Path('sdk.txt').read_bytes())
        if not sdk or archive.extractfile('README.txt').readline() != (
                b'Oros for the pinned Linux x86_64 Cangjie Daily ' + sdk[1] + b'\n'):
            raise ValueError('archive SDK differs from compiler')
    archive.extractall('install', filter='data')
PY
(cd install; sha256sum --quiet -c SHA256SUMS)
root=$PWD/install
# The distributed static project selects the supplied native member, not a qualification archive.
(
    cd "$root/examples/process"
    OROS_PROCESS_CJC=$(command -v cjc)
    export OROS_PROCESS_CJC PATH="$root/linux/process-cfg:$PATH"
    OROS_NATIVE_DIR="$root/native" timeout -k 10s 600s cjpm build -j1 --target-dir "$work/target/process"
) > process-build.log 2>&1
timeout 30 "$work/target/process/release/bin/main" > process.log 2>&1
grep -Fx 'PASS linux-process' process.log
# For additional combined consumers, reuse the actual archived source and only change dependency selection.
for name in http_core json_stream encoding_stream tools; do
    project=$root/combined/$name
    if [[ $name != http_core ]]; then
        project=$work/projects/$name; mkdir -- "$project"
        cp -a -- "$root/examples/$name/src" "$project/src"
        python3 - "$root/examples/$name/cjpm.toml" "$project/cjpm.toml" <<'PY'
from pathlib import Path
import sys
before, sep, after = Path(sys.argv[1]).read_text().partition('[dependencies]\n')
if not sep or after.strip() != 'oros = { path = "../../core" }':
    raise ValueError('unexpected archived source dependency')
Path(sys.argv[2]).write_text(before + '[target.x86_64-unknown-linux-gnu.bin-dependencies]\n  path-option = ["../../install/combined/oros"]\n')
PY
    fi
    (cd "$project"; timeout -k 10s 600s cjpm build -j1 --target-dir "$work/target/$name") > "$name-build.log" 2>&1
    exe="$work/target/$name/release/bin/main"
    readelf -d "$exe" > "$name.dynamic"; grep -Fq 'Shared library: [liboros.so]' "$name.dynamic"
    libs="$root/combined/oros${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    LD_TRACE_LOADED_OBJECTS=1 LD_LIBRARY_PATH="$libs" "$exe" > "$name.loaded"
    python3 - "$name.loaded" "$root/combined/oros/liboros.so" <<'PY'
from pathlib import Path
import sys
matches = [line.strip().rsplit(' (', 1)[0] for line in Path(sys.argv[1]).read_text().splitlines()
           if line.lstrip().startswith('liboros.so => ')]
if matches != ['liboros.so => ' + sys.argv[2]]:
    raise ValueError('not using the supplied combined library')
PY
    if [[ $name == tools ]]; then
        OROS_QUALIFY_TOOLS_ENV=explicit-external-value LD_LIBRARY_PATH="$libs" timeout 30 "$exe" qualify-environment > "$name.log" 2>&1
        grep -Fx 'PASS tools-explicit-current' "$name.log"
    else
        LD_LIBRARY_PATH="$libs" timeout 30 "$exe" > "$name.log" 2>&1
    fi
    grep -Fx "PASS ${name/_/-}" "$name.log"
    printf 'loaded %s=combined/oros/liboros.so\n' "$name"
done
printf 'PASS relocation sha256=%s\n' "$digest"
