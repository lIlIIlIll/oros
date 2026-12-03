#!/usr/bin/env bash
# Run in the pinned SDK shell. The expected ELF digest must come from independent gate verification.
set -euo pipefail
umask 077
if (( $# != 3 )); then echo 'usage: file-observers.sh DAILY_ELF VERIFIED_ELF_SHA256 NEW_WORKDIR' >&2; exit 2; fi
here=$(dirname -- "$(realpath -e -- "$0")"); bin=$(realpath -e -- "$1"); digest=$2
[[ $digest =~ ^[a-f0-9]{64}$ && $(sha256sum < "$bin" | cut -d' ' -f1) == "$digest" ]]
work=$(realpath -m -- "$3"); mkdir -m700 -- "$work"; cd "$work"; mkdir tmp
export TMPDIR="$PWD/tmp" TMP="$PWD/tmp" TEMP="$PWD/tmp"; unset LD_PRELOAD
cjc -v > sdk.txt; grep -Fxq 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' sdk.txt
grep -Fxq 'Target: x86_64-unknown-linux-gnu' sdk.txt; [[ $(uname -sm) == 'Linux x86_64' ]]
printf '%s  daily/target/release/bin/main\n' "$digest"
(cd "$here"; sha256sum i1-identity.gdb m11-monitor.gdb file-observers.sh)
for mode in p1-authority nm-m23-alloc-fail escaped-invoke m11-seal; do
    case "$mode" in
        p1-authority) script=i1-identity; verdict='PASS I1 per-Admission normal-return 1:pre-async=1 2:pre-direct=1 3:submitted=1 4:close=1,abort=1 5:close=1,abort=1 first-write=true' ;;
        nm-m23-alloc-fail) script=i1-identity; verdict='PASS M23 native allocation refused keys=1,2 actual-stores=1,1 first-write=true' ;;
        escaped-invoke) script=i1-identity; verdict='PASS I1 escaped-invoke key=1 first-write=1 normal-return=1' ;;
        m11-seal) script=m11-monitor; verdict='PASS M11 key=1 native-runtime-queue registered-before-seal=1,2,3 registered-in-seal=4 ready-after-authority=1,2,3,4 no-earlier-handoff=true' ;;
    esac
    printf AAAAAAA > a; printf BBBBBBB > b
    timeout -k 2 45 gdb -q -nx -batch -x "$here/$script.gdb" --args "$bin" "$mode" a b > "$mode.raw" 2>&1
    grep -Fxq -- "PASS $mode" "$mode.raw"; grep -Fxq -- "$verdict" "$mode.raw"
    grep -E '^(\[i1\]|\[m11-monitor\]|PASS )' "$mode.raw" > "$mode.log"; cat "$mode.log"
done
