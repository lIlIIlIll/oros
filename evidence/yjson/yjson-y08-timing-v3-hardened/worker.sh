#!/usr/bin/env bash
# Y08 timing hardened successor worker: one-shot supervisor, recovery and sealing.
#
# usage: worker.sh launch|seal|recover APPROVED-MANIFEST-DIGEST
#
# This is a new, unapproved design. It shares the reviewed v3 control sources only
# as exact build inputs; it never reuses a v3 campaign directory or approval.
#
# There is no caller-invokable `execute`. `launch` owns the execution lock, runs
# Podman under a name derived from the design digest, and records closure itself.
# If that supervisor dies after admission, `recover` may seal the retained prefix
# as a failure only after it proves the named container is absent and the
# supervisor's lock is free. It never restarts the workload.
set -euo pipefail
umask 077

mode=${1-} approved=${2-} declared_control=${3-}
[[ $mode == launch || $mode == seal || $mode == recover ]] || exit 64
[[ $approved =~ ^[a-f0-9]{64}$ ]] || exit 64
[[ -z $declared_control || $declared_control =~ ^[a-f0-9]{64}$ ]] || exit 64
design=33231be77436b7a4799b9a120f4eb75402782c18756cd88e74f8799cff6dccee
workload=6a3f6bc7872ba27d7eac1fef908b9bcf650b2036f28a9160ee275c3bbe2aaaf8
image=5d7d4095befb7be2b30678f87d9717b0bacc5b21e0564dac8dbfc521df645aed
container=ol-y08-h-${design:0:24}
root=$HOME/.cache/oros-y08-timing-hardened-campaigns/$design
[[ -d $root && ! -L $root ]] || { printf 'worker: campaign directory missing\n' >&2; exit 64; }
self=$(readlink -f -- "$0") || exit 64
[[ $self == "$(readlink -f -- "$root")/control/worker.sh" ]] ||
    { printf 'worker: unexpected location\n' >&2; exit 64; }
cd "$root"

digest() { sha256sum < "$1" | cut -d' ' -f1; }
fail() { printf 'worker: %s\n' "$*" >&2; exit 1; }
# shellcheck source=probe.sh
. ./control/probe.sh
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
host_admission() {
    printf 'scope\tvalue\n'
    printf 'design-manifest\t%s\n' "$design"
    printf 'executable-manifest\t%s\n' "$approved"
    printf 'control-archive\t%s\n' "$1"
    printf 'container-image\tsha256:%s\n' "$image"
    printf 'workload-tar\t%s\n' "$workload"
    printf 'container-name\t%s\n' "$container"
}
# The container writes `out/input-verified.tsv`; its last row hashes its own
# `out/container.json`. The host only checks the receipt it can reconstruct up to
# the context digest, and never authors the file.
expected_receipt_prefix() {
    printf 'scope\tvalue\n'
    printf 'workload-tar\t%s\n' "$workload"
    printf 'control-manifest\t%s\n' "$approved"
    printf 'container-image\tsha256:%s\n' "$image"
    printf 'design-manifest\t%s\n' "$design"
}
normalized_list() { awk '{ p = $2; sub(/^\.\//, "", p); print p }' "$1" | LC_ALL=C sort; }

require_pin() {
    local pinned
    [[ -f control/SHA256SUMS && ! -L control/SHA256SUMS ]] || fail "control manifest missing"
    [[ $(digest control/SHA256SUMS) == "$approved" ]] || fail "control manifest digest mismatch"
    pinned=$(awk '$2 == "worker.sh" || $2 == "./worker.sh" { print $1 }' control/SHA256SUMS)
    [[ $pinned =~ ^[a-f0-9]{64}$ && $(digest "$self") == "$pinned" ]] ||
        fail "running worker is not the pinned one"
}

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
    for member in runner.py warm observer clock.so design.sha256 inputs.tsv sources.tsv recovery.py probe.sh; do
        [[ -f control/$member && ! -L control/$member ]] || fail "control artifact missing: $member"
    done
    [[ -f control/clock-sites.tsv || -f control/table.tsv || -f control/table ]] ||
        fail "control clock-site table missing"
    [[ -d control/reference ]] || fail "control reference tree missing"
}

canonical_json() { python3 -I -B -c 'import json,sys;print(json.dumps(json.load(sys.stdin),sort_keys=True,separators=(",",":")))'; }

host_launch_record() {
    # Sample immediately when the foreground client returns. If it was
    # killed, the original container may still publish the marker before
    # retirement; the verifier distinguishes this snapshot from the seal.
    local rc=$1 started=false
    [[ -f out/container-started && ! -L out/container-started ]] && started=true
    printf '{"schema":"oros-y08-timing-hardened-host-launch-v1","podman-exit":%d,"container-name":"%s","container-started":%s}\n' \
        "$((10#$rc))" "$container" "$started" | canonical_json > out/host-launch.json.part
    mv -T -- out/host-launch.json.part out/host-launch.json
}

case $mode in
    launch)
        [[ ! -e started && ! -L started ]] || fail "campaign already started"
        [[ ! -e recovery.json && ! -e terminal ]] || fail "campaign already closed"
        require_control
        exec 8>exec.lock
        flock -x 8 || fail "execution lock unavailable"
        # A second documented launch can reach this point while the first still
        # owns the campaign. Recheck admission under the lock before creating or
        # truncating anything in `out/`, so a duplicate launch never damages the
        # first run's evidence.
        [[ ! -e started && ! -L started ]] || fail "campaign already started"
        [[ ! -e recovery.json && ! -e terminal ]] || fail "campaign already closed"
        [[ ! -e execution-complete && ! -L execution-complete ]] ||
            fail "campaign already completed"
        # Latch and check under the execution lock: a leftover named container
        # means the original supervisor did not retire its writers, and the probe
        # result is read while no other admission can race it.
        state=$(container_state)
        [[ $state == absent ]] || fail "named campaign container state is not absent ($state)"
        [[ -f bundle.tgz && ! -L bundle.tgz ]] || fail "sealed workload missing"
        [[ $(digest bundle.tgz) == "$workload" ]] || fail "bundle digest mismatch"
        [[ -f bundle/lib/ld-linux-x86-64.so.2 && ! -L bundle/lib/ld-linux-x86-64.so.2 ]] ||
            fail "bundle loader missing"
        actual=$(podman image inspect --format '{{.Id}}' "$image") ||
            fail "image inspection failed"
        [[ ${actual#sha256:} == "$image" ]] || fail "image identity mismatch"
        # One durable admission boundary: the host prefix is complete before
        # `started` commits the campaign, so every admitted prefix a dead
        # supervisor can leave is recoverable and self-describing.
        mkdir -p -m700 out out/tmp
        mkdir -p -m700 executing
        cp -- control/design.sha256 out/design-manifest
        cp -- approval.tsv out/execution-approval.tsv
        host_admission "$(control_digest)" > out/input-admitted.tsv
        mkdir -m700 started
        # The inherited claim lock is held through the committed admission so a
        # waiting transport cannot re-promote the inputs this supervisor is about
        # to use. It is released only after `started` is durable.
        exec 7>&-
        rc=0
        podman run --pull=never --rm --network none --read-only --cap-drop=ALL \
            --security-opt=no-new-privileges --hostname y08-timing --name "$container" \
            -v "$root/out:/bench/out:rw" -v "$root/control:/bench/control:ro" \
            -v "$root/bundle:/bench/bundle:ro" -v "$root/approval.tsv:/bench/approval.tsv:ro" \
            -v "$root/bundle/lib/ld-linux-x86-64.so.2:/usr/lib/ld-linux-x86-64.so.2:ro" \
            "$image" /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C \
            LD_LIBRARY_PATH=/bench/bundle/lib \
            TMPDIR=/bench/out/tmp TMP=/bench/out/tmp TEMP=/bench/out/tmp \
            /usr/bin/python3 -I -B /bench/control/runner.py campaign "$approved" "$(control_digest)" \
            > out/runner.log 2>&1 || rc=$?
        host_launch_record "$rc"
        # Publish the exit atomically: an interrupted write leaves a staging file,
        # never an empty committed status that recovery would reject.
        printf '%d\n' "$rc" > out/runner-exit.part
        mv -T -- out/runner-exit.part out/runner-exit
        if (( 10#$rc != 0 )); then
            require_absent
        fi
        printf '%d\n' "$rc" > execution-complete.part
        mv -T -- execution-complete.part execution-complete
        exec 8>&-
        bash "$0" seal "$approved"
        exit 0
        ;;

    recover)
        # `started` is the single durable admission boundary; `executing` and the
        # output tree may legitimately be missing after an early death.
        [[ -d started && ! -L started ]] || fail "worker was never admitted"
        require_control
        exec 9>seal.lock
        flock -x 9
        # `seal` takes the same lock, so release ours before delegating.
        finish() { exec 9>&-; bash "$0" seal "$approved"; }
        [[ ! -f terminal ]] || exit 0
        exec 8>exec.lock
        # A live supervisor still owns the campaign. Recovery must never seal on
        # its behalf, and never start a second run.
        flock -n -x 8 || fail "supervisor still running"
        # Decide closure only after holding the execution lock, so a supervisor
        # that published closure while recovery was waiting is observed, not
        # overwritten with a second record.
        if [[ -f execution-complete && ! -L execution-complete ]]; then
            exec 8>&-
            finish
            exit 0
        fi
        [[ ! -e terminal ]] || exit 0
        [[ ! -f recovery.json ]] || { exec 8>&-; finish; exit 0; }
        # The original named container and every writer it owned must be gone;
        # only a positive `absent` is proof, never an indeterminate probe.
        require_absent
        # Sealing always leaves the recovery record in `out/`, so the sealed tree
        # is present even when the dead supervisor had not created any output yet.
        mkdir -p -m700 out
        tree=present
        exit_value=absent
        if [[ -f out/runner-exit && ! -L out/runner-exit ]]; then
            exit_value=$(<out/runner-exit)
        fi
        # Host artifacts the dead supervisor did or did not leave are recorded as
        # their own observed state, never inferred from the container's receipt.
        admission=absent-at-recovery
        [[ -f out/input-admitted.tsv && ! -L out/input-admitted.tsv ]] && admission=present
        launch=absent-at-recovery
        [[ -f out/host-launch.json && ! -L out/host-launch.json ]] && launch=present
        python3 -I -B control/recovery.py write "$design" "$tree" "$exit_value" \
            "$admission" "$launch" > recovery.json.part
        mv -T -- recovery.json.part recovery.json
        python3 -I -B - "$design" "$PWD/recovery.json" <<'PY'
import sys
sys.path.insert(0,'control')
import recovery
recovery.parse(open(sys.argv[2]).read(),sys.argv[1])
PY
        exec 8>&-
        finish
        exit 0
        ;;

    seal)
        [[ -d started && ! -L started ]] || fail "worker was never admitted"
        require_control
        exec 9>seal.lock
        flock -x 9
        [[ ! -f terminal ]] || exit 0
        exec 8>exec.lock
        flock -n -x 8 || fail "worker still running"
        recovered=false
        if [[ -f execution-complete && ! -L execution-complete ]]; then
            [[ ! -e recovery.json ]] || fail "both a normal closure and a recovery record coexist"
            require_absent
            [[ $(<execution-complete) =~ ^[0-9]{1,3}$ ]] || fail "malformed exit record"
            sealed_rc=$(<execution-complete)
            (( 10#$sealed_rc <= 255 )) || fail "malformed exit record"
            [[ -f out/runner-exit && ! -L out/runner-exit ]] || fail "runner exit missing"
            [[ $(<out/runner-exit) == "$sealed_rc" ]] || fail "runner exit disagrees"
        elif [[ -f recovery.json && ! -L recovery.json ]]; then
            [[ ! -e execution-complete ]] || fail "recovery and normal closure both exist"
            python3 -I -B - "$design" "$PWD/recovery.json" <<'PY' || fail "recovery attestation invalid"
import sys
sys.path.insert(0,'control')
import recovery
recovery.parse(open(sys.argv[2]).read(),sys.argv[1])
PY
            # The retained prefix may be empty; the sealed tree then holds only the
            # recovery record, never invented host files.
            mkdir -p -m700 out
            cp -- recovery.json out/recovery.json
            if [[ -f out/design-manifest && ! -L out/design-manifest ]]; then
                [[ $(digest out/design-manifest) == "$design" ]] || fail "design-manifest mismatch"
            fi
            sealed_rc=70
            recovered=true
        else
            fail "execution not complete"
        fi
        if ! $recovered; then
            [[ -f out/design-manifest && ! -L out/design-manifest ]] || fail "design-manifest missing"
            [[ $(digest out/design-manifest) == "$design" ]] || fail "design-manifest mismatch"
            [[ -f out/execution-approval.tsv && ! -L out/execution-approval.tsv ]] ||
                fail "execution approval missing"
            cmp -s <(expected_approval "$approved" "$(control_digest)") out/execution-approval.tsv ||
                fail "execution approval receipt mismatch"
            # A normal run has both host artifacts; a recovery records which were
            # actually present and never fabricates the missing ones.
            [[ -f out/input-admitted.tsv && ! -L out/input-admitted.tsv ]] || fail "host admission missing"
            cmp -s <(host_admission "$(control_digest)") out/input-admitted.tsv ||
                fail "host admission differs from host facts"
            [[ -f out/host-launch.json && ! -L out/host-launch.json ]] || fail "host launch record missing"
            if (( 10#$sealed_rc == 0 )); then
                [[ -f out/container-started && ! -L out/container-started ]] ||
                    fail "container never admitted the campaign"
                [[ -f out/recovery.json ]] && fail "recovery record beside a successful run"
                [[ -f out/container.json && ! -L out/container.json ]] || fail "container facts missing"
                [[ -f out/input-verified.tsv && ! -L out/input-verified.tsv ]] ||
                    fail "container verification receipt missing"
                [[ -f out/runner.log && ! -L out/runner.log ]] || fail "runner log missing"
            fi
            # `.part` files are inert staging evidence; a canonical receipt exists
            # only when the container published it atomically.
            if [[ -e out/input-verified.tsv ]]; then
                [[ -f out/input-verified.tsv && ! -L out/input-verified.tsv ]] ||
                    fail "container receipt is not a regular file"
                expected_receipt_prefix > expected-receipt.head
                head -n 5 out/input-verified.tsv | cmp -s expected-receipt.head - ||
                    fail "container receipt rows differ from the frozen facts"
                rm -f -- expected-receipt.head
                [[ $(awk -F'\t' 'END { print $1 }' out/input-verified.tsv) == 'container-context' ]] ||
                    fail "container receipt is not bound to container facts"
                [[ $(awk -F'\t' 'END { print $2 }' out/input-verified.tsv) == "$(digest out/container.json)" ]] ||
                    fail "container receipt context does not match container.json"
            fi
        fi
        tar --numeric-owner --owner=0 --group=0 --mtime=@0 --format=ustar -cf result.tar.part -C out .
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
