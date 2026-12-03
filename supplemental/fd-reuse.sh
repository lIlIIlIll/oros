#!/usr/bin/env bash
set -euo pipefail
if (($# != 3)); then echo 'usage: fd-reuse.sh DAILY-DIR SDK-DIR PRIVATE-OUTPUT-DIR' >&2; exit 2; fi
src=$(cd -- "$(dirname -- "$0")" && pwd -P)
daily=$(cd -- "$1" && pwd -P)
sdk=$(cd -- "$2" && pwd -P)
mkdir -m 700 -- "$3"
work=$(cd -- "$3" && pwd -P)
elf="$daily/target/release/bin/main"
expected=6b08dbfab6d8e110d44e58dff36f1d6a7494beac761eefa3e1c60828a7d0cd2c
(cd "$daily"; grep -Fx "$expected  target/release/bin/main" daily-pass.sha256 | sha256sum -c -)
export TMPDIR="$work" TMP="$work" TEMP="$work"
export LD_LIBRARY_PATH="$sdk/runtime/lib/linux_x86_64_cjnative:$sdk/tools/lib"
cc -std=c11 -O2 -fPIC -shared -Wall -Wextra -Werror -pthread "$src/fd-reuse.c" -ldl -o "$work/fd-reuse.so"
ulimit -c 0
run() {
    local name=$1 scenario=$2; shift 2
    local a="$work/$name.a" b="$work/$name.b"
    printf '%4096s' 'A' > "$a"
    printf '%4096s' 'B' > "$b"
    timeout -k 1s 7s env -u OROS_FD_EXTRA_CLOSE "$@" OROS_FD_A="$a" OROS_FD_B="$b" OROS_FD_SCENARIO="$scenario" \
        LD_PRELOAD="$work/fd-reuse.so" "$elf" "$scenario" "$a" "$b" > "$work/$name.log" 2>&1
    grep -Fx "PASS $scenario" "$work/$name.log"
}
for spec in p1-close-eio:3 m33:8 shutdown-final:5; do
    scenario=${spec%:*}; count=${spec#*:}
    run "$scenario" "$scenario"
    grep -Fx "PASS fd-reuse expected=$count physical=$count failures=0" "$work/$scenario.log"
done
[[ $(grep -c '^\[ol\] bound file released ' "$work/p1-close-eio.log") == 3 ]]
for outcome in 'healthy kind=-5' 'pre-cancel kind=-1' 'pre-timeout kind=-2'; do
    grep -Fxq "[p1] close case=$outcome release-eio=preserved attempts=1" "$work/p1-close-eio.log"
done
[[ $(grep -c '^\[public\] m33 .*closed=true newclose=unit newabort=unit ' "$work/m33.log") == 8 ]]
[[ $(grep -c '^\[ol\] bound file released ' "$work/shutdown-final.log") == 4 ]]
[[ $(grep -c '^\[ol\] unbound file released ' "$work/shutdown-final.log") == 1 ]]
grep -Fxq '[file] shutdown late-synthetic host-close=fallback accepted=2 retired=2 done=0 freed=1' "$work/shutdown-final.log"
run double-close p1-close-eio OROS_FD_EXTRA_CLOSE=1
grep -Fx '[fd-reuse] negative-control closed original sentinel=1' "$work/double-close.log"
grep -Ex '\[fd-reuse\] final=1 original-sentinel-inode=0 original-sentinel-data=0 repeated-close=[0-9]+' "$work/double-close.log"
grep -Ex 'FAIL fd-reuse expected=3 physical=3 failures=[1-9][0-9]*' "$work/double-close.log"
