#!/usr/bin/env bash
set -euo pipefail
umask 077

mode=$1 approved=$2
[[ $approved =~ ^[a-f0-9]{64}$ ]]
root=$HOME/.cache/oros-y08-timing-campaigns/$approved
[[ $0 == "$root/control/worker.sh" ]]
cd "$root"
image=5d7d4095befb7be2b30678f87d9717b0bacc5b21e0564dac8dbfc521df645aed
workload=6a3f6bc7872ba27d7eac1fef908b9bcf650b2036f28a9160ee275c3bbe2aaaf8

digest() { sha256sum < "$1" | cut -d' ' -f1; }

if [[ $mode == execute ]]; then
    [[ -d started ]]
    mkdir -m700 executing
    [[ $(digest bundle.tgz) == "$workload" ]]
    [[ $(digest control/SHA256SUMS) == "$approved" ]]
    (cd control; sha256sum --quiet --strict -c SHA256SUMS)
    actual=$(podman image inspect --format '{{.Id}}' "$image")
    [[ ${actual#sha256:} == "$image" ]]
    printf 'scope\tvalue\nworkload-tar\t%s\ncontrol-manifest\t%s\ncontainer-image\tsha256:%s\n' \
        "$workload" "$approved" "$image" > out/input-verified.tsv
    exec podman run --pull=never --rm --network none --read-only --cap-drop=ALL \
        --security-opt=no-new-privileges --hostname y08-timing \
        -v "$root/out:/bench/out:rw" -v "$root/control:/bench/control:ro" -v "$root/bundle:/bench/bundle:ro" \
        -v "$root/bundle/lib/ld-linux-x86-64.so.2:/usr/lib/ld-linux-x86-64.so.2:ro" \
        "$image" /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C LD_LIBRARY_PATH=/bench/bundle/lib \
        TMPDIR=/bench/out/tmp TMP=/bench/out/tmp TEMP=/bench/out/tmp \
        /usr/bin/python3 -I -B /bench/control/run_timing.py
fi

if [[ $mode == seal ]]; then
    [[ -f execution-complete ]]
    exec 9>seal.lock
    flock -x 9
    [[ ! -f terminal ]] || exit 0
    rc=$(<execution-complete)
    [[ $rc == "$(<out/runner-exit)" ]]
    tar --numeric-owner --owner=0 --group=0 --mtime=@0 --format=ustar -cf result.tar.part -C out .
    checksum=$(digest result.tar.part)
    mv -T -- result.tar.part result.tar
    printf '%d\t%s\n' "$rc" "$checksum" > terminal.part
    mv -T -- terminal.part terminal
    exit 0
fi

[[ $mode == launch ]]
# Even a repeated worker invocation must not touch an existing campaign.
mkdir -m700 started
mkdir -m700 out out/tmp
printf 'scope\tvalue\nworkload-tar\t%s\ncontrol-manifest\t%s\ncontainer-image\tsha256:%s\n' \
    "$workload" "$approved" "$image" > out/input-expected.tsv
rc=0
bash "$0" execute "$approved" > out/runner.log 2>&1 || rc=$?
printf '%d\n' "$rc" > out/runner-exit
# The podman process above has exited and every runner output is closed.
printf '%d\n' "$rc" > execution-complete.part
mv -T -- execution-complete.part execution-complete
exec bash "$0" seal "$approved"
