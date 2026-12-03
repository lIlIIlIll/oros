#!/usr/bin/env bash
# Independent close-return (fd reuse) witness for one Daily gate directory.
#
#   fd-reuse.sh DAILY-DIR SDK-DIR PRIVATE-OUTPUT-DIR
#
# The instrumented close landmarks are measured from the ELF under test by
# fd-reuse-landmarks.py, not assumed from a previous build. The ELF identity
# comes from that gate's own verified daily-pass.sha256, so this works for the
# frozen original build and for any later candidate without editing constants.
set -euo pipefail
if (($# != 3)); then echo 'usage: fd-reuse.sh DAILY-DIR SDK-DIR PRIVATE-OUTPUT-DIR' >&2; exit 2; fi
src=$(cd -- "$(dirname -- "$0")" && pwd -P)
daily=$(cd -- "$1" && pwd -P)
sdk=$(cd -- "$2" && pwd -P)
mkdir -m 700 -- "$3"
work=$(cd -- "$3" && pwd -P)
elf="$daily/target/release/bin/main"
# The build under test must be on the independently verified list. Its own
# daily-pass.sha256 is deliberately not sufficient: an unrecognized build —
# tampered, rebuilt locally, or a different candidate — is refused outright.
digest=$(sha256sum < "$elf" | cut -d' ' -f1)
trusted="$src/fd-reuse-trusted.sha256"
if ! grep -Eq "^$digest[[:space:]]" "$trusted"; then
    printf 'refusing ELF %s: not an independently verified Daily build\n' "$digest" >&2
    exit 3
fi
grep -E "^$digest[[:space:]]" "$trusted" | sed 's/^/trusted /' > "$work/trusted-identity.txt"
# The receipt must still agree with the allowlist entry; it is corroboration,
# never the source of the identity.
(cd "$daily"; grep -Fx "$digest  target/release/bin/main" daily-pass.sha256 | sha256sum -c -) \
    >> "$work/trusted-identity.txt" 2>&1
export TMPDIR="$work" TMP="$work" TEMP="$work"
export LD_LIBRARY_PATH="$sdk/runtime/lib/linux_x86_64_cjnative:$sdk/tools/lib"

# Measured landmarks, with the instruction windows they were read from.
python3 -B "$src/fd-reuse-landmarks.py" "$elf" > "$work/landmarks.txt"
normal=$(awk '$1=="ORDINARY_RETURN"{print $2}' "$work/landmarks.txt")
fault=$(awk '$1=="FAULT_RETURN"{print $2}' "$work/landmarks.txt")
[[ $normal =~ ^0x[0-9a-f]+$ && $fault =~ ^0x[0-9a-f]+$ && $normal != "$fault" ]]
grep -Fxq 'ORDINARY_SUCCESSOR mov' "$work/landmarks.txt"
grep -Fxq 'FAULT_SUCCESSOR test' "$work/landmarks.txt"
printf 'verified-daily-elf-sha256 %s\nmeasured normal=%s fault=%s\n' "$digest" "$normal" "$fault" > "$work/landmark-provenance.txt"
cat "$work/landmarks.txt" >> "$work/landmark-provenance.txt"

cc -std=c11 -O2 -fPIC -shared -Wall -Wextra -Werror -pthread "$src/fd-reuse.c" -ldl -o "$work/fd-reuse.so"
(
    cd "$work"
    sha256sum fd-reuse.so > fd-reuse.sha256
    sha256sum "$src/fd-reuse.c" "$src/fd-reuse-landmarks.py" >> inputs.sha256
    printf '%s  target/release/bin/main\n' "$digest" >> inputs.sha256
)
ulimit -c 0
run() {
    local name=$1 scenario=$2; shift 2
    local a="$work/$name.a" b="$work/$name.b"
    printf '%4096s' 'A' > "$a"
    printf '%4096s' 'B' > "$b"
    timeout -k 1s 7s env -u OROS_FD_EXTRA_CLOSE "$@" \
        OROS_FD_A="$a" OROS_FD_B="$b" OROS_FD_SCENARIO="$scenario" \
        OROS_FD_NORMAL_RETURN="${normal#0x}" OROS_FD_FAULT_RETURN="${fault#0x}" \
        LD_PRELOAD="$work/fd-reuse.so" "$elf" "$scenario" "$a" "$b" > "$work/$name.log" 2>&1
    grep -Fx "PASS $scenario" "$work/$name.log"
}
for spec in p1-close-eio:3 m33:8 shutdown-final:5; do
    scenario=${spec%:*}; count=${spec#*:}
    run "$scenario" "$scenario"
    grep -Fx "PASS fd-reuse expected=$count physical=$count failures=0" "$work/$scenario.log"
    grep -Fx "[fd-reuse] landmark normal=+$normal fault=+$fault" "$work/$scenario.log"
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
