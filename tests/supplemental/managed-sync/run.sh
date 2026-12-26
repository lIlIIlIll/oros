#!/usr/bin/env bash
# Run inside the pinned SDK environment: bash run.sh QUALIFICATION TRUSTED_ANCHOR_SHA NEW_DIRECTORY
set -euo pipefail
umask 077; ulimit -c 0
[[ $# == 3 && $2 =~ ^[0-9a-f]{64}$ ]]
here=$(dirname "$(realpath "$0")"); q=$(realpath "$1"); trusted=$2
mkdir -m700 -- "$3"; cd "$3"; w=$PWD; p=$q/packaging-a
mkdir tmp; export TMPDIR=$w/tmp TMP=$w/tmp TEMP=$w/tmp LC_ALL=C
(cd "$q"; printf '%s  release-anchor.json\n' "$trusted" | sha256sum -c -; sha256sum release-anchor.json) > anchor.log
python3 - "$q" <<'PY'
from pathlib import Path
from hashlib import sha256
import json,sys
q=Path(sys.argv[1]); gates={g['gate']:g for g in json.loads((q/'release-anchor.json').read_bytes())['gates']}
for name,receipt in [('daily','daily-pass.sha256'),('packaging-a','packaging-pass.sha256'),('packaging-b','packaging-pass.sha256')]:
    g=gates[name]
    if g['exit_code'] or g['destination']!=name or g['receipt']!=receipt or sha256((q/name/receipt).read_bytes()).hexdigest()!=g['receipt_sha256']: raise SystemExit('unbound '+name)
PY
(cd "$p"; sha256sum --quiet -c packaging-pass.sha256)
grep -E '  source/combined-delivery/oros/(liboros\.so|oros\.(io|bytes|concurrent|time)\.cjo)$' "$p/artifacts.sha256" > combined.sha256
[[ $(wc -l <combined.sha256) == 5 ]]; (cd "$p"; sha256sum --quiet -c "$w/combined.sha256")
grep '  src/core/' "$p/sources.sha256" > core-inputs.sha256; grep -Fq '  src/core/cjpm.toml' core-inputs.sha256
(cd "$p/inputs"; sha256sum --quiet -c "$w/core-inputs.sha256"; cut -c67- "$w/core-inputs.sha256" | while read -r path; do cp --parents -- "$path" "$w"; done)
cjc -v > sdk.txt; cmp sdk.txt "$p/sdk.txt"; cmp sdk.txt "$q/daily/sdk.txt"; grep -Fxq 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' sdk.txt
[[ $(uname -sm) == 'Linux x86_64' ]]
# The static archives are packaging intermediates; record their actual bytes. The combined delivery above is receipt-bound.
(cd "$p"; for unit in testing io bytes concurrent time; do sha256sum sync-target/release/oros/{liboros."$unit".a,oros."$unit".cjo}; done) > static-inputs.sha256
bash "$here/exercise.sh" "$w/src/core" "$p/sync-target/release" "$p/source/combined-delivery" "$w/replay"
