#!/usr/bin/env bash
# Targeted qualification on the candidate's freshly anchored gates.
set -euo pipefail
umask 077
ulimit -c 0
[[ $# == 2 ]] || { echo 'usage: stream-proc-supplement.sh VERIFIED_QUALIFICATION VERIFIED_ARCHIVE' >&2; exit 2; }
q=$(realpath -- "$1")
fixture_patch=$(dirname -- "$(realpath -e -- "$0")")/stream-proc.patch
archive=$(realpath -e -- "$2")
tmp_root="$HOME/.cache/agent-tmp"
[[ $(stat -f -c %T "$tmp_root") != tmpfs ]] || { echo 'requires a disk-backed task directory' >&2; exit 2; }
work=$(mktemp -d "$tmp_root/oros-stream-proc-replay.XXXXXXXX")
mkdir "$work/tmp" "$work/src" "$work/supplement"
printf 'evidence=$HOME/.cache/agent-tmp/%s/supplement\n' "${work##*/}"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp" DISABLE_ZOXIDE=1
export LIBRARY_PATH="$q/daily/native${LIBRARY_PATH:+:$LIBRARY_PATH}"
run_in() { (cd -- "$1"; shift; "$@"); }
cjc -v > "$work/supplement/sdk.log"
grep -Fxq 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' "$work/supplement/sdk.log"
grep -Fxq 'Target: x86_64-unknown-linux-gnu' "$work/supplement/sdk.log"
[[ $(uname -sm) == 'Linux x86_64' ]]
mkdir -p -- "$work/src/src/platforms" "$work/src/tests"
cp -a -- "$q/daily/qualification/src/core" "$work/src/src/"
cp -a -- "$q/daily/qualification/src/platforms/linux" "$work/src/src/platforms/"
cp -a -- "$q/daily/qualification/tests/consumer" "$work/src/tests/"
mkdir -p "$work/src/tests/consumer/interop"
cp -- "$q/packaging-a/source/tests/consumer/interop/process_tool_interop.py" "$work/src/tests/consumer/interop/"
cp -- "$q/packaging-a/source/tests/consumer/native/process_tool_child.c" "$work/src/tests/consumer/native/"
(cd "$work/src" && patch --batch --forward --fuzz=0 -p1 < "$fixture_patch") > "$work/supplement/patch.log"
app=process-tool-target/release/bin/main
(
    cd "$q"
    sha256sum release-anchor.json daily/{daily-pass.sha256,sources.sha256,native/liboros_linux_native.a,process-child} \
        packaging-{a,b}/{packaging-pass.sha256,artifacts.sha256,sources.sha256,"$app"}
) > "$work/supplement/base.sha256"
for gate in packaging-a packaging-b; do
    (cd "$q/$gate" && awk -v name="$app" '$2 == name' artifacts.sha256 | sha256sum --strict -c -)
done
cmp -- "$q/packaging-a/$app" "$q/packaging-b/$app"
tar -xOf "$archive" bin/oros-process-tool | cmp -- - "$q/packaging-a/$app"
printf 'production ELF identical to archived bin/oros-process-tool and both candidate packaging ELFs\n' > "$work/supplement/archive-identity.log"
(cd "$work/src" && sha256sum src/platforms/linux/src/{stream,process_qualification}.cj tests/consumer/native/{stream_probe,process_wait_probe,process_child,process_tool_preexit}.c tests/consumer/src/{process_matrix,process_supplement}.cj tests/consumer/interop/process_tool_preexit.py) > "$work/supplement/supplement-sources.sha256"
cc_flags=(-std=c17 -O2 -Wall -Wextra -Werror)
for probe in stream_probe process_wait_probe; do
    cc "${cc_flags[@]}" -pthread -DOL_TEST_PROBES -I"$q/daily/source/src/platforms/linux/native" "$work/src/tests/consumer/native/$probe.c" "$q/daily/native/liboros_linux_native.a" -o "$work/$probe"
done
timeout -k 1s 8s "$work/stream_probe" --prefetch-only > "$work/supplement/stream-real-no-prefetch.log" 2>&1
timeout -k 1s 8s "$work/process_wait_probe" "$q/daily/process-child" > "$work/supplement/process-unowned-reap.log" 2>&1
run_in "$work" timeout -k 1s 14s python3 -B "$work/src/tests/consumer/interop/process_tool_preexit.py" "$q/packaging-a/$app" "$work/app-preexit" > "$work/supplement/process-tool-preexit.log" 2>&1
cc "${cc_flags[@]}" "$work/src/tests/consumer/native/process_child.c" -o "$work/process-child"
run_in "$work/src/tests/consumer" cjpm build --target-dir "$work/target" > "$work/supplement/managed-build.log" 2>&1
for slot in postattach abandon; do
    printf '?' > "$work/$slot.gate"
    name="process-$slot-supplement"
    run_in "$work" timeout -k 1s 12s "$work/target/release/bin/main" "$name" "$work/process-child" "$work/$slot.gate" > "$work/supplement/$name.log" 2>&1
    grep -Fxq "PASS $name" "$work/supplement/$name.log"
done
python3 - "$work/supplement/process-postattach-supplement.log" > "$work/supplement/process-postattach-owners.log" <<'PY'
import re
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
for kind in ('false', 'true'):
    rounds = re.findall(rf'(?m)^\[postattach\] begin force-error={kind}\n(.*?)^\[postattach\] end force-error={kind} flags-restored=true all-fds-closed=true no-handle=true child-eof=true reaps=1$', text, re.S | re.M)
    if len(rounds) != 1:
        raise SystemExit(f'incomplete rollback round force-error={kind}')
    round = rounds[0]
    first, second = re.findall(r'(?m)^\[postattach\] prepared first=(\d+) second=(\d+)$', round).pop()
    count = lambda pattern: len(re.findall(pattern, round, re.M))
    if not (count(rf'^\[olstream\] endpoint detach caller-fd={second} status=0$') == 1
            and count(rf'^\[process\] raw-close fd={second} status=0$') == 1
            and count(rf'^\[olstream\] endpoint close fd={first} status=0$') == 1
            and count(rf'^\[olstream\] endpoint close fd={second}\b') == 0
            and count(rf'^\[process\] raw-close fd={first}\b') == 0):
        raise SystemExit(f'rollback owner/physical close mismatch force-error={kind}')
    print(f'postattach owners force-error={kind} assembler-close=1 provider-close=1 rollback-detach=1')
PY
(
    cd "$work/supplement"
    sha256sum sdk.log stream-real-no-prefetch.log process-unowned-reap.log process-tool-preexit.log \
        process-postattach-{supplement,owners}.log process-abandon-supplement.log archive-identity.log \
        base.sha256 supplement-sources.sha256
) > "$work/supplement/events.sha256"
