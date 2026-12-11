#!/usr/bin/env bash
# Y08 timing v3 worker: one-shot campaign supervisor, then sealing.
#
# usage: worker.sh launch|seal APPROVED-MANIFEST-DIGEST
#
# There is no caller-invokable `execute`: the launch that owns the execution
# lock runs Podman itself, keeps that lock held through Podman and process
# retirement, and only then records closure and seals. A second process can
# never enter the execution path, so no bypass can race the supervisor.
#
# The campaign directory is keyed by the frozen design digest; this worker is
# invoked from within it and refuses to run from anywhere else.
set -euo pipefail
umask 077

mode=${1-} approved=${2-} declared_control=${3-}
[[ $mode == launch || $mode == seal ]] || exit 64
[[ $approved =~ ^[a-f0-9]{64}$ ]] || exit 64
[[ -z $declared_control || $declared_control =~ ^[a-f0-9]{64}$ ]] || exit 64
design=a2666bb08eeeb9748c005037542f0d7c02611891f3961deefe54650566ec88af
workload=6a3f6bc7872ba27d7eac1fef908b9bcf650b2036f28a9160ee275c3bbe2aaaf8
image=5d7d4095befb7be2b30678f87d9717b0bacc5b21e0564dac8dbfc521df645aed
root=$HOME/.cache/oros-y08-timing-campaigns/$design
[[ -d $root && ! -L $root ]] || { printf 'worker: campaign directory missing\n' >&2; exit 64; }
self=$(readlink -f -- "$0") || exit 64
[[ $self == "$(readlink -f -- "$root")/control/worker.sh" ]] ||
    { printf 'worker: unexpected location\n' >&2; exit 64; }
cd "$root"

digest() { sha256sum < "$1" | cut -d' ' -f1; }
fail() { printf 'worker: %s\n' "$*" >&2; exit 1; }
# The approved control-archive digest comes from the promoted archive itself,
# and any digest handed in by the caller must agree with it.
control_digest() {
    [[ -f control.tgz && ! -L control.tgz ]] || fail "control archive missing"
    digest control.tgz
}
expected_approval() {
    printf 'scope\tvalue\n'
    printf 'design-manifest\t%s\n' "$design"
    printf 'executable-manifest\t%s\n' "$1"
    printf 'control-archive\t%s\n' "$2"
    printf 'clock-correctness\tapproved\n'
    printf 'evidence-custody\tapproved\n'
    printf 'authorization\tpreflight-then-formal\n'
}
normalized_list() { awk '{ p = $2; sub(/^\.\//, "", p); print p }' "$1" | LC_ALL=C sort; }

# The manifest is the executor pin: this very worker must be listed and must
# match, so a swapped or re-frozen worker cannot touch the campaign at all.
require_pin() {
    local pinned
    [[ -f control/SHA256SUMS && ! -L control/SHA256SUMS ]] || fail "control manifest missing"
    [[ $(digest control/SHA256SUMS) == "$approved" ]] || fail "control manifest digest mismatch"
    pinned=$(awk '$2 == "worker.sh" || $2 == "./worker.sh" { print $1 }' control/SHA256SUMS)
    [[ $pinned =~ ^[a-f0-9]{64}$ && $(digest "$self") == "$pinned" ]] ||
        fail "running worker is not the pinned one"
}

# Only the reviewed exact inventory runs: the manifest names every ordinary
# file, and nothing else may sit in the tree.
require_inventory() {
    local listed present expected duplicates
    duplicates=$(normalized_list control/SHA256SUMS | uniq -d)
    [[ -z $duplicates ]] || fail "duplicate manifest entry: $duplicates"
    if find control -mindepth 1 ! -type f ! -type d -print -quit | grep -q .; then
        fail "control tree has a non-file entry"
    fi
    listed=$(normalized_list control/SHA256SUMS | grep -vx 'SHA256SUMS' || true)
    present=$(cd control && find . -type f -printf '%P\n' | LC_ALL=C sort)
    present=$(printf '%s\n' "$present" | grep -vx 'SHA256SUMS' || true)
    [[ $present == "$listed" ]] || fail "control inventory does not match the manifest"
}

# The external approval receipt is promoted read-only and is immutable.
require_approval() {
    local archive
    [[ -f approval.tsv && ! -L approval.tsv ]] || fail "external approval missing"
    [[ ! -w approval.tsv ]] || fail "external approval is writable"
    archive=$(control_digest)
    [[ -z $declared_control || $declared_control == "$archive" ]] ||
        fail "declared control archive digest mismatch"
    cmp -s <(expected_approval "$approved" "$archive") approval.tsv || fail "approval receipt mismatch"
}

require_control() {
    require_pin
    require_approval
    ( cd control && sha256sum --quiet --strict -c SHA256SUMS ) || fail "control verification failed"
    require_inventory
    [[ $(digest control/design.sha256) == "$design" ]] || fail "design manifest digest mismatch"
    ( cd control && sha256sum --quiet --strict -c design.sha256 ) || fail "design verification failed"
    awk -F'\t' -v k='workload-tar-sha256' -v v="$workload" '$1 == k && $2 == v { found = 1 } END { exit !found }' \
        control/inputs.tsv || fail "design does not bind the frozen workload archive"
    awk -F'\t' -v k='container-image-id' -v v="sha256:$image" '$1 == k && $2 == v { found = 1 } END { exit !found }' \
        control/inputs.tsv || fail "design does not bind the frozen image"
    for member in runner.py warm observer clock.so design.sha256 inputs.tsv; do
        [[ -f control/$member && ! -L control/$member ]] || fail "control artifact missing: $member"
    done
    [[ -f control/clock-sites.tsv || -f control/table.tsv || -f control/table ]] ||
        fail "control clock-site table missing"
    [[ -d control/reference ]] || fail "control reference tree missing"
}

make_receipts() {
    local target=$1
    printf 'scope\tvalue\nworkload-tar\t%s\ncontrol-manifest\t%s\ncontainer-image\tsha256:%s\ndesign-manifest\t%s\n' \
        "$workload" "$approved" "$image" "$design" > "$target"
}

case $mode in
    launch)
        [[ ! -e started && ! -L started ]] || fail "campaign already started"
        require_control
        [[ -f bundle.tgz && ! -L bundle.tgz ]] || fail "sealed workload missing"
        [[ $(digest bundle.tgz) == "$workload" ]] || fail "bundle digest mismatch"
        [[ -f bundle/lib/ld-linux-x86-64.so.2 && ! -L bundle/lib/ld-linux-x86-64.so.2 ]] ||
            fail "bundle loader missing"
        # Everything that can fail without running the campaign happens before
        # any durable admission marker. A missing or wrong image leaves no
        # `started`, no out/ and no executing/, so the same approved
        # invocation can still start this campaign instead of consuming it.
        # The single supervisor owns this lock from admission through Podman
        # exit, process retirement and closure recording.
        exec 8>exec.lock
        flock -x 8 || fail "execution lock unavailable"
        actual=$(podman image inspect --format '{{.Id}}' "$image") ||
            fail "image inspection failed"
        [[ ${actual#sha256:} == "$image" ]] || fail "image identity mismatch"
        # Ready: admit the campaign and allocate the run tree exactly once.
        mkdir -m700 started
        # The registry claim now outlives the launch shell. Only the execution
        # lock is needed from here through Podman retirement.
        exec 7>&-
        mkdir -m700 out out/tmp
        mkdir -m700 executing
        cp -- control/design.sha256 out/design-manifest
        cp -- approval.tsv out/execution-approval.tsv
        make_receipts out/input-expected.tsv
        make_receipts out/input-verified.tsv
        rc=0
        podman run --pull=never --rm --network none --read-only --cap-drop=ALL \
            --security-opt=no-new-privileges --hostname y08-timing \
            -v "$root/out:/bench/out:rw" -v "$root/control:/bench/control:ro" \
            -v "$root/bundle:/bench/bundle:ro" -v "$root/approval.tsv:/bench/approval.tsv:ro" \
            -v "$root/bundle/lib/ld-linux-x86-64.so.2:/usr/lib/ld-linux-x86-64.so.2:ro" \
            "$image" /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C \
            LD_LIBRARY_PATH=/bench/bundle/lib \
            TMPDIR=/bench/out/tmp TMP=/bench/out/tmp TEMP=/bench/out/tmp \
            /usr/bin/python3 -I -B /bench/control/runner.py campaign "$approved" "$(control_digest)" \
            > out/runner.log 2>&1 || rc=$?
        # Podman has exited and every runner output descriptor is closed; only
        # this supervisor can record closure, still holding the lock.
        printf '%d\n' "$rc" > out/runner-exit
        printf '%d\n' "$rc" > execution-complete.part
        mv -T -- execution-complete.part execution-complete
        exec 8>&-
        bash "$0" seal "$approved"
        exit 0
        ;;

    seal)
        [[ -f execution-complete && ! -L execution-complete ]] || fail "execution not complete"
        [[ -d executing && ! -L executing ]] || fail "worker was never admitted"
        # Sealing re-verifies the exact pinned inventory, not just the pin.
        require_control
        exec 9>seal.lock
        flock -x 9
        [[ ! -f terminal ]] || exit 0
        exec 8>exec.lock
        # Only a retired supervisor releases this lock; never wait for a live
        # one, and never seal on its behalf.
        flock -n -x 8 || fail "worker still running"
        [[ -f out/design-manifest && ! -L out/design-manifest ]] || fail "design-manifest missing"
        [[ $(digest out/design-manifest) == "$design" ]] || fail "design-manifest mismatch"
        [[ -f out/execution-approval.tsv && ! -L out/execution-approval.tsv ]] ||
            fail "execution approval missing"
        cmp -s <(expected_approval "$approved" "$(control_digest)") out/execution-approval.tsv ||
            fail "execution approval receipt mismatch"
        [[ $(<execution-complete) =~ ^[0-9]{1,3}$ ]] || fail "malformed exit record"
        sealed_rc=$(<execution-complete)
        (( 10#$sealed_rc <= 255 )) || fail "malformed exit record"
        [[ -f out/runner-exit && ! -L out/runner-exit ]] || fail "runner exit missing"
        [[ $(<out/runner-exit) == "$sealed_rc" ]] || fail "runner exit disagrees"
        if (( 10#$sealed_rc == 0 )); then
            [[ -f out/input-verified.tsv && ! -L out/input-verified.tsv ]] || fail "input receipts missing"
        fi
        if [[ -e out/input-verified.tsv ]]; then
            cmp -s out/input-expected.tsv out/input-verified.tsv || fail "input receipts differ from expected"
        fi
        tar --numeric-owner --owner=0 --group=0 --mtime=@0 --format=ustar -cf result.tar.part -C out .
        # Owners, link targets and member paths are normalized: no symlinks,
        # no extended members, no absolute or traversing paths.
        tar -tvf result.tar.part |
            awk 'BEGIN { bad = 0 } { kind = substr($1, 1, 1); if (kind != "-" && kind != "d") bad = 1 } END { exit bad }' ||
            fail "archive has a non-file member"
        tar -tf result.tar.part |
            awk 'BEGIN { bad = 0 } /^\// { bad = 1 } /(^|\/)\.\.($|\/)/ { bad = 1 } END { exit bad }' ||
            fail "archive has an unsafe member path"
        checksum=$(digest result.tar.part)
        [[ $(digest result.tar.part) == "$checksum" ]] || fail "archive re-read mismatch"
        mv -T -- result.tar.part result.tar
        [[ $(digest result.tar) == "$checksum" ]] || fail "sealed archive changed"
        printf '%d\t%s\n' "$((10#$sealed_rc))" "$checksum" > terminal.part
        mv -T -- terminal.part terminal
        exit 0
        ;;
esac
