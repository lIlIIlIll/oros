#!/usr/bin/env bash
# Run inside the pinned SDK shell on a verifier-authenticated packaging ELF.
set -euo pipefail
umask 077
ulimit -c 0
if (( $# != 3 )); then echo 'usage: scope-drain.sh PACKAGING_ELF VERIFIED_ELF_SHA256 NEW_WORKDIR' >&2; exit 2; fi
here=$(dirname -- "$(realpath -e -- "$0")")
elf=$(realpath -e -- "$1"); digest=$2
[[ $digest =~ ^[a-f0-9]{64}$ && $(sha256sum < "$elf" | cut -d' ' -f1) == "$digest" ]]
root=$(realpath -m -- "$3"); mkdir -m700 -- "$root"; cd "$root"; mkdir tmp
export TMPDIR="$PWD/tmp" TMP="$PWD/tmp" TEMP="$PWD/tmp"; unset LD_PRELOAD
cjc -v > sdk.txt
grep -Fxq 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' sdk.txt
grep -Fxq 'Target: x86_64-unknown-linux-gnu' sdk.txt; [[ $(uname -sm) == 'Linux x86_64' ]]
timeout -k 1s 15s gdb -q -nx -batch -x "$here/scope-drain.gdb" --args "$elf" managed-lifetimes > scope-drain.raw 2>&1
grep -Fxq 'PASS testing' scope-drain.raw
grep -Fxq 'PASS nested scope drain same-registration=true same-child-task=true physical-drain-park=true remaining-zero-before-wake=true child-before-parent-return=true' scope-drain.raw
grep -E '^\[scope-drain\]|^PASS ' scope-drain.raw > scope-drain.log
printf '%s  packaging-a/testing-target/release/bin/main\n' "$digest"
(cd "$here"; sha256sum scope-drain.gdb scope-drain.sh)
cat scope-drain.log
