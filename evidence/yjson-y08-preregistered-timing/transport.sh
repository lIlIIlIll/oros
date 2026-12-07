#!/usr/bin/env bash
set -euo pipefail
umask 077

mode=$1 work=$2 host=$3 approved=$4
[[ $approved =~ ^[a-f0-9]{64}$ ]]
ssh_cmd=(ssh -o BatchMode=yes -o ConnectTimeout=8 "$host")
registry=$HOME/.cache/oros-y08-timing-campaigns
expected_bundle=6a3f6bc7872ba27d7eac1fef908b9bcf650b2036f28a9160ee275c3bbe2aaaf8
digest() { sha256sum < "$1" | cut -d' ' -f1; }

if [[ $mode == run ]]; then
    workload=$5 control=$6
    [[ $(digest "$workload") == "$expected_bundle" ]]
    [[ $(tar -xOf "$control" ./SHA256SUMS | sha256sum | cut -d' ' -f1) == "$approved" ]]
    mkdir -p -m700 "$registry"
    mkdir -m700 "$registry/$approved"
    # The designated runner owns the durable claim; caller output paths cannot reset it.
    "${ssh_cmd[@]}" bash -s -- "$approved" <<'REMOTE'
set -euo pipefail
umask 077
registry=$HOME/.cache/oros-y08-timing-campaigns
mkdir -p -m700 "$registry"
mkdir -m700 "$registry/$1"
REMOTE
    for name in bundle control; do
        input=$workload
        [[ $name != control ]] || input=$control
        checksum=$(digest "$input")
        "${ssh_cmd[@]}" "bash -ec 'umask 077; cd \"\$HOME/.cache/oros-y08-timing-campaigns/$approved\"; set -o noclobber; cat > $name.tgz; printf \"%s  %s\\n\" $checksum $name.tgz | sha256sum --quiet --strict -c; mkdir -m700 $name; tar -xzf $name.tgz --no-same-owner -C $name; cd $name; sha256sum --quiet --strict -c SHA256SUMS'" < "$input"
    done
    "${ssh_cmd[@]}" bash -s -- "$approved" <<'REMOTE'
set -euo pipefail
umask 077
root=$HOME/.cache/oros-y08-timing-campaigns/$1
cd "$root"
[[ $(sha256sum < control/SHA256SUMS | cut -d' ' -f1) == "$1" ]]
(cd control; sha256sum --quiet --strict -c SHA256SUMS)
nohup bash "$root/control/worker.sh" launch "$1" </dev/null > worker.log 2>&1 &
REMOTE
else
    [[ $mode == recover && $# == 4 ]]
fi

# This section never launches a worker. A disconnected caller can repeat only recovery.
mkdir -p -m700 "$work/campaign"
[[ ! -e $work/campaign/result.tar ]]
terminal=$("${ssh_cmd[@]}" bash -s -- "$approved" <<'REMOTE'
set -euo pipefail
cd "$HOME/.cache/oros-y08-timing-campaigns/$1"
for ((n=0; n<300; n++)); do
    if [[ -f terminal ]]; then cat terminal; exit; fi
    if [[ -f execution-complete ]]; then
        [[ $(sha256sum < control/SHA256SUMS | cut -d' ' -f1) == "$1" ]]
        (cd control; sha256sum --quiet --strict -c SHA256SUMS)
        bash "$PWD/control/worker.sh" seal "$1"
        cat terminal
        exit
    fi
    sleep 3
done
printf '%s\n' 'No sealed remote result yet; retry evidence recovery only.' >&2
exit 75
REMOTE
)
IFS=$'\t' read -r rc hash extra <<< "$terminal"
[[ $rc =~ ^[0-9]{1,3}$ && $rc -le 255 && $hash =~ ^[a-f0-9]{64}$ && -z $extra ]]
"${ssh_cmd[@]}" "cat \"\$HOME/.cache/oros-y08-timing-campaigns/$approved/result.tar\"" > "$work/campaign/result.tar.part"
[[ $(digest "$work/campaign/result.tar.part") == "$hash" ]]
mv -T -- "$work/campaign/result.tar.part" "$work/campaign/result.tar"
printf '%s\n' "$terminal" > "$work/campaign/terminal.tsv"
tar -xOf "$work/campaign/result.tar" ./runner.log > "$work/campaign/runner.log"
grep '^COHORT ' "$work/campaign/runner.log" || :
exit "$rc"
