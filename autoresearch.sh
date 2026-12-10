#!/usr/bin/env bash
set -euo pipefail

# Y08-PERF development benchmark, not a formal sign-off run.
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
reference=512f5e5bc22a9a001724573f6906253e1a4773f2
export CC=${CC:-clang}

umask 077
mkdir -p -- "$HOME/.cache/agent-tmp"
work=$(mktemp -d "$HOME/.cache/agent-tmp/oros-native-small.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
export TMPDIR=$work TMP=$work TEMP=$work
mkdir "$work/reference-source"
git -C "$root" archive "$reference" build_json_native.sh json_qualification/native_bench.c \
    json_qualification/measure_value.py json_native/native json_native_primitives/native \
    json_yyjson/native third_party/yyjson | tar -xf - -C "$work/reference-source"

build() {
    local source=$1 variant=$2 archives="$work/$2-archives"
    bash "$source/build_json_native.sh" "$archives" custom yyjson
    "$CC" -std=c17 -O2 -Wall -Wextra -Werror -DOROS_NATIVE_BENCH \
        -I"$source/json_native_primitives/native" -I"$source/json_yyjson/native" \
        "$work/reference-source/json_qualification/native_bench.c" \
        "$archives/libol_json_custom.a" "$archives/libol_json_yyjson.a" \
        "$archives/libol_json_primitives.a" -lm -o "$work/$variant"
}
build "$work/reference-source" reference
build "$root" candidate

python3 -IB - "$work" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys

work = Path(sys.argv[1])
sys.path.insert(0, str(work / "reference-source/json_qualification"))
from measure_value import SAMPLES

mode = "custom-parse"
repetitions = 8 * 48  # Preserve the per-document workload while smoothing short-window jitter.
payload = json.dumps(SAMPLES["small"], separators=(",", ":")).encode()
if hashlib.sha256(payload).hexdigest() != "066d93f1ad1eb0fb2a00e06cffd9b3a615dbb034bce5f0effdeaff9605af9a07":
    raise SystemExit("unexpected Y08 small fixture digest")
fixture = work / "small.json"
fixture.write_bytes(payload)
os.sched_setaffinity(0, {min(os.sched_getaffinity(0))})


def measure(arm, count):
    line = subprocess.check_output([work / arm, mode, fixture, str(count)], text=True, timeout=15)
    observed_mode, observed_count, elapsed, guard, checksum = line.strip().split("\t")
    expected_guard = 11776251035153390370
    expected_checksum = (expected_guard * count) % (1 << 64)
    if (observed_mode != mode or int(observed_count) != count or int(elapsed) <= 0
            or int(guard) != expected_guard or int(checksum) != expected_checksum):
        raise SystemExit(f"{arm}: unexpected timing or work checksum")
    return int(elapsed) / count


arms = ("reference", "candidate")
for arm in arms:
    measure(arm, 256)  # Untimed cohort-level CPU conditioning; the C caller also warms each window.
samples = {arm: [] for arm in arms}
for pair in range(11):
    for arm in (arms if pair % 2 == 0 else reversed(arms)):
        samples[arm].append(measure(arm, repetitions))

pair_ratios = [candidate / reference
               for reference, candidate in zip(samples["reference"], samples["candidate"])]
ratio = statistics.median(pair_ratios)
pair_mad = 100 * statistics.median(abs(value / ratio - 1) for value in pair_ratios)
reference, candidate = (statistics.median(samples[arm]) for arm in arms)
print(f"METRIC native_small_custom_ratio={ratio:.9f}")
print(f"METRIC native_small_pair_mad_pct={pair_mad:.6f}")
print(f"METRIC native_small_candidate_ns_per_doc={candidate:.3f}")
print(f"METRIC native_small_reference_ns_per_doc={reference:.3f}")
for arm, times in samples.items():
    cv = 100 * statistics.stdev(times) / statistics.mean(times)
    print(f"METRIC native_small_{arm}_cv_pct={cv:.6f}")
PY
