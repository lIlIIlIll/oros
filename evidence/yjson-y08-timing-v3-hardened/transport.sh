#!/usr/bin/env bash
# Y08 timing v3 transport / evidence recovery.
#
# usage:
#   transport.sh run     WORK HOST EXECUTABLE-MANIFEST WORKLOAD.tgz CONTROL.tgz APPROVAL.tsv
#   transport.sh recover WORK HOST EXECUTABLE-MANIFEST
#
# EXECUTABLE-MANIFEST is the frozen control-bundle SHA256SUMS file. Its SHA-256
# is the executable-manifest digest. It never authorizes anything on its own:
# the external APPROVAL.tsv must carry that exact digest, the frozen design
# digest and the approved clock/custody/authorization fields, byte for byte.
# The remote campaign directory is keyed by the frozen design digest only.
#
# An invocation never writes into the design registry while it uploads. Each
# one stages private copies; only the invocation that wins the design claim
# lock verifies and promotes them. Recovery never samples.
set -euo pipefail
umask 077

design=33231be77436b7a4799b9a120f4eb75402782c18756cd88e74f8799cff6dccee
workload=6a3f6bc7872ba27d7eac1fef908b9bcf650b2036f28a9160ee275c3bbe2aaaf8
image=5d7d4095befb7be2b30678f87d9717b0bacc5b21e0564dac8dbfc521df645aed
fail() { printf 'transport: %s\n' "$*" >&2; exit 1; }
digest() { sha256sum < "$1" | cut -d' ' -f1; }

# The external approval binds the executable manifest and the exact control
# archive bytes that will be promoted, so a substituted archive cannot reuse it.
expected_approval() {
    printf 'scope\tvalue\n'
    printf 'design-manifest\t%s\n' "$design"
    printf 'executable-manifest\t%s\n' "$1"
    printf 'control-archive\t%s\n' "$2"
    printf 'clock-correctness\tapproved\n'
    printf 'evidence-custody\tapproved\n'
    printf 'authorization\tpreflight-then-formal\n'
}

normalized_list() { # manifest: normalized paths, sorted
    awk '{ path = $2; sub(/^\.\//, "", path); print path }' "$1" | LC_ALL=C sort
}

# Every entry is well formed. Duplicate entries and aliases (`a` vs `./a`) are
# rejected outright.
require_manifest() {
    local file=$1 line hash sep path
    local d=0 p=0 i=0 r=0 w=0 o=0 c=0 t=0 f=0 k=0
    declare -A seen=()
    [[ -f $file && ! -L $file && -s $file ]] || fail "executable manifest is not a regular non-empty file"
    [[ $(wc -c < "$file") == $(tr -d '\000' < "$file" | wc -c) ]] || fail "executable manifest contains NUL bytes"
    if LC_ALL=C grep -q $'\r' "$file"; then fail "executable manifest contains CR"; fi
    while IFS= read -r line || [[ -n $line ]]; do
        [[ ${#line} -ge 67 ]] || fail "malformed executable manifest line"
        hash=${line:0:64}
        sep=${line:64:2}
        path=${line:66}
        [[ $hash =~ ^[a-f0-9]{64}$ ]] || fail "malformed executable manifest digest"
        [[ $sep == '  ' ]] || fail "malformed executable manifest separator"
        [[ -n $path && $path != /* ]] || fail "unsafe executable manifest path"
        case /$path/ in */../*) fail "unsafe executable manifest path" ;; esac
        case $path in ./*) path=${path#./} ;; esac
        # Reject every non-canonical spelling of a member: relative segments,
        # repeated or leading/trailing slashes, or anything outside the
        # allowed character set. Without this one file could appear twice
        # under two names and slip past the duplicate check.
        [[ $path =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] ||
            fail "non-canonical executable manifest path: $path"
        case /$path/ in */./*|*/../*) fail "non-canonical executable manifest path: $path" ;; esac
        [[ -z ${seen[$path]+x} ]] || fail "duplicate executable manifest entry: $path"
        seen[$path]=1
        case $path in
            design.sha256) d=1 ;;
            protocol.md) p=1 ;;
            inputs.tsv) i=1 ;;
            runner.py) r=1 ;;
            warm) w=1 ;;
            observer) o=1 ;;
            clock.so) c=1 ;;
            clock-sites.tsv|table.tsv|table) t=1 ;;
            worker.sh) k=1 ;;
            reference/*) f=1 ;;
        esac
    done < "$file"
    (( d && p && i && r && w && o && c && t && f && k )) ||
        fail "executable manifest omits a required artifact"
}

# The external approval receipt is accepted only byte for byte.
require_approval() {
    local file=$1 exec_sha=$2 control_sha=$3
    [[ -f $file && ! -L $file ]] || fail "approval receipt is not a regular file"
    [[ $control_sha =~ ^[a-f0-9]{64}$ ]] || fail "malformed control archive digest"
    cmp -s <(expected_approval "$exec_sha" "$control_sha") "$file" ||
        fail "approval receipt does not match the authorized content"
}

check_tar_paths() {
    tar -tf "$1" |
        awk 'BEGIN { bad = 0 } /^\// { bad = 1 } /(^|\/)\.\.($|\/)/ { bad = 1 } END { exit bad }' ||
        fail "archive has an unsafe member path"
}

check_tar_types() {
    tar -tvf "$1" |
        awk 'BEGIN { bad = 0 } { kind = substr($1, 1, 1); if (kind != "-" && kind != "d") bad = 1 } END { exit bad }' ||
        fail "archive has a non-file member"
}

# The archive may carry the manifest itself and nothing else that is not in it.
check_archive_inventory() {
    local archive=$1 members expected duplicates
    duplicates=$(tar -tf "$archive" | grep -v '/$' | sed 's|^\./||' | LC_ALL=C sort | uniq -d)
    [[ -z $duplicates ]] || fail "control archive has duplicate member: $duplicates"
    members=$(tar -tf "$archive" | grep -v '/$' | sed 's|^\./||' | LC_ALL=C sort)
    [[ -n $members ]] || fail "control archive has no regular files"
    cmp -s <(printf '%s\n' "$members" | grep -vx 'SHA256SUMS' || true) \
        <(normalized_list "$2" | grep -vx 'SHA256SUMS' || true) ||
        fail "control archive inventory does not match the manifest"
}

# An extracted control tree may hold exactly the manifest inventory plus the
# manifest itself. Anything else, including an unlisted ordinary file, fails.
check_tree_inventory() {
    local dir=$1 manifest=$2 present expected listed duplicates
    duplicates=$(normalized_list "$manifest" | uniq -d)
    [[ -z $duplicates ]] || fail "duplicate manifest entry: $duplicates"
    if find "$dir" -mindepth 1 ! -type f ! -type d -print -quit | grep -q .; then
        fail "control tree has a non-file entry"
    fi
    present=$(cd "$dir" && find . -type f -printf '%P\n' | LC_ALL=C sort)
    cmp -s <(printf '%s\n' "$present" | grep -vx 'SHA256SUMS' || true) \
        <(normalized_list "$manifest" | grep -vx 'SHA256SUMS' || true) ||
        fail "control tree inventory does not match the manifest"
}

check_coupling() {
    local dir=$1
    [[ -f $dir/design.sha256 && ! -L $dir/design.sha256 ]] || fail "control bundle lacks design.sha256"
    [[ -f $dir/inputs.tsv && ! -L $dir/inputs.tsv ]] || fail "control bundle lacks inputs.tsv"
    [[ $(digest "$dir/design.sha256") == "$design" ]] || fail "design manifest digest mismatch"
    ( cd "$dir" && sha256sum --quiet --strict -c design.sha256 ) || fail "design manifest verification failed"
    awk -F'\t' -v k='workload-tar-sha256' -v v="$workload" '$1 == k && $2 == v { found = 1 } END { exit !found }' "$dir/inputs.tsv" ||
        fail "design does not bind the frozen workload archive"
    awk -F'\t' -v k='container-image-id' -v v="sha256:$image" '$1 == k && $2 == v { found = 1 } END { exit !found }' "$dir/inputs.tsv" ||
        fail "design does not bind the frozen image"
}

verify_control_archive() {
    local archive=$1 manifest=$2 tree=$3
    check_tar_paths "$archive"
    check_tar_types "$archive"
    check_archive_inventory "$archive" "$manifest"
    rm -rf -- "$tree"
    mkdir -m700 "$tree"
    tar -xf "$archive" --no-same-owner -C "$tree"
    [[ -f $tree/SHA256SUMS && ! -L $tree/SHA256SUMS ]] || fail "control archive lacks SHA256SUMS"
    [[ $(digest "$tree/SHA256SUMS") == "$(digest "$manifest")" ]] ||
        fail "control archive manifest differs from the supplied manifest"
    ( cd "$tree" && sha256sum --quiet --strict -c SHA256SUMS ) || fail "control archive verification failed"
    check_tree_inventory "$tree" "$tree/SHA256SUMS"
    for member in worker.sh runner.py warm observer clock.so design.sha256 inputs.tsv; do
        [[ -f $tree/$member ]] || fail "control bundle lacks $member"
    done
    [[ -f $tree/clock-sites.tsv || -f $tree/table.tsv || -f $tree/table ]] ||
        fail "control bundle lacks the clock-site table"
    check_coupling "$tree"
}

mode=${1-} work=${2-} host=${3-} executable=${4-}
case $mode in
    run) [[ $# == 7 ]] || fail "usage: $0 run WORK HOST EXECUTABLE-MANIFEST WORKLOAD.tgz CONTROL.tgz APPROVAL.tsv" ;;
    recover) [[ $# == 4 ]] || fail "usage: $0 recover WORK HOST EXECUTABLE-MANIFEST" ;;
    *) fail "usage: $0 run|recover ..." ;;
esac
[[ -n $work && -n $host ]] || fail "empty WORK or HOST"
[[ $host != -* && $host =~ ^[A-Za-z0-9_.:@-]+$ ]] || fail "unsafe HOST"
require_manifest "$executable"
approval=$(digest "$executable")
if [[ $mode == run ]]; then
    workload_tgz=$5 control_tgz=$6 approval_tsv=$7
    [[ -f $workload_tgz && ! -L $workload_tgz ]] || fail "workload archive is not a regular file"
    [[ -f $control_tgz && ! -L $control_tgz ]] || fail "control archive is not a regular file"
    control_sha=$(digest "$control_tgz")
    require_approval "$approval_tsv" "$approval" "$control_sha"
fi
mkdir -p -m700 -- "$work/campaign"
[[ ! -L $work/campaign ]] || fail "campaign path is a symlink"
if [[ $mode == run ]]; then
    [[ ! -e $work/campaign/result.tar ]] || fail "campaign already holds a result"
fi

ssh_cmd=(ssh -o BatchMode=yes -o ConnectTimeout=8 "$host")

if [[ $mode == run ]]; then
    [[ $(digest "$workload_tgz") == "$workload" ]] || fail "workload archive digest mismatch"
    check_tar_paths "$workload_tgz"
    inspect=$work/campaign/.inspect
    rm -rf -- "$inspect"
    trap 'rm -rf -- "$inspect"' EXIT
    verify_control_archive "$control_tgz" "$executable" "$inspect"
    rm -rf -- "$inspect"
    trap - EXIT

    # Per-invocation staging, outside the design registry. A failed or
    # interrupted upload leaves the campaign untouched and never appears under
    # a registry name.
    nonce=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
    [[ $nonce =~ ^[a-f0-9]{32}$ ]] || fail "cannot mint a staging nonce"
    "${ssh_cmd[@]}" bash -s -- "$design" "$nonce" <<'REMOTE'
set -euo pipefail
umask 077
[[ $1 =~ ^[a-f0-9]{64}$ && $2 =~ ^[a-f0-9]{32}$ ]] || exit 64
cache=$HOME/.cache/oros-y08-timing-hardened-campaigns
mkdir -p -m700 "$cache/.staging" "$cache/.locks"
mkdir -m700 "$cache/.staging/$1.$2"
REMOTE
    upload() {
        local name=$1 file=$2 checksum
        checksum=$(digest "$file")
        "${ssh_cmd[@]}" "bash -ec 'umask 077; cd \"\$HOME/.cache/oros-y08-timing-hardened-campaigns/.staging/$design.$nonce\"; cat > $name.part; printf \"%s  %s\\n\" $checksum $name.part | sha256sum --quiet --strict -c; mv -T -- $name.part $name'" < "$file"
    }
    upload bundle "$workload_tgz"
    upload control "$control_tgz"
    upload approval "$approval_tsv"

    # The design claim lock serializes promotion and launch. A winner verifies
    # the staged bytes, promotes them atomically, re-verifies the registry and
    # only then starts the worker. Everyone else finds `started` and stops.
    "${ssh_cmd[@]}" bash -s -- "$design" "$approval" "$workload" "$image" "$control_sha" "$nonce" <<'REMOTE'
set -euo pipefail
umask 077
design=$1 approval=$2 workload=$3 image=$4 control_sha=$5 nonce=$6
cache=$HOME/.cache/oros-y08-timing-hardened-campaigns
root=$cache/$design
stage=$cache/.staging/$design.$nonce
digest() { sha256sum < "$1" | cut -d' ' -f1; }
fail() { printf 'remote: %s\n' "$*" >&2; exit 1; }
cleanup() { rm -rf -- "$stage"; }
trap cleanup EXIT
# The external approval binds the executable manifest and the exact control
# archive bytes that will be promoted, so a substituted archive cannot reuse it.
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

mkdir -p -m700 "$cache/.staging" "$cache/.locks"
[[ -d $stage && ! -L $stage ]] || fail "staging directory missing"
exec 7>"$cache/.locks/$design"
flock -x -w 60 7 || fail "campaign claim is busy"
if [[ -e $root/started || -e $root/terminal || -e $root/execution-complete ]]; then
    fail "campaign already started"
fi
[[ ! -L $root ]] || fail "campaign path is a symlink"
mkdir -p -m700 "$root"
[[ -d $root ]] || fail "campaign path is not a directory"
[[ $(digest "$stage/bundle") == "$workload" ]] || fail "staged bundle digest mismatch"
[[ $(digest "$stage/control") == "$control_sha" ]] || fail "staged control digest mismatch"

# Verify the staged control archive exactly as it will be used.
tree=$stage/control.tree
tar -tf "$stage/control" |
    awk 'BEGIN { bad = 0 } /^\// { bad = 1 } /(^|\/)\.\.($|\/)/ { bad = 1 } END { exit bad }' ||
    fail "unsafe archive member path"
tar -tvf "$stage/control" |
    awk 'BEGIN { bad = 0 } { kind = substr($1, 1, 1); if (kind != "-" && kind != "d") bad = 1 } END { exit bad }' ||
    fail "unsafe archive member type"
duplicates=$(tar -tf "$stage/control" | grep -v '/$' | sed 's|^\./||' | LC_ALL=C sort | uniq -d)
[[ -z $duplicates ]] || fail "control archive has duplicate member: $duplicates"
mkdir -m700 "$tree"
tar -xf "$stage/control" --no-same-owner -C "$tree"
[[ -f $tree/SHA256SUMS && ! -L $tree/SHA256SUMS ]] || fail "control manifest missing"
[[ $(digest "$tree/SHA256SUMS") == "$approval" ]] || fail "control manifest digest mismatch"
members=$(tar -tf "$stage/control" | grep -v '/$' | sed 's|^\./||' | LC_ALL=C sort)
listed=$(normalized_list "$tree/SHA256SUMS" | grep -vx 'SHA256SUMS' || true)
[[ $(printf '%s\n' "$members" | grep -vx 'SHA256SUMS' || true) == "$listed" ]] ||
    fail "control archive inventory does not match the manifest"
( cd "$tree" && sha256sum --quiet --strict -c SHA256SUMS ) || fail "control verification failed"
if find "$tree" -mindepth 1 ! -type f ! -type d -print -quit | grep -q .; then
    fail "control tree has a non-file entry"
fi
present=$(cd "$tree" && find . -type f -printf '%P\n' | LC_ALL=C sort)
[[ $(printf '%s\n' "$present" | grep -vx 'SHA256SUMS' || true) == "$listed" ]] ||
    fail "control tree inventory does not match the manifest"
[[ -f $tree/design.sha256 && ! -L $tree/design.sha256 ]] || fail "design manifest missing"
[[ $(digest "$tree/design.sha256") == "$design" ]] || fail "design manifest digest mismatch"
( cd "$tree" && sha256sum --quiet --strict -c design.sha256 ) || fail "design verification failed"
awk -F'\t' -v k='workload-tar-sha256' -v v="$workload" '$1 == k && $2 == v { found = 1 } END { exit !found }' \
    "$tree/inputs.tsv" || fail "design does not bind the frozen workload archive"
awk -F'\t' -v k='container-image-id' -v v="sha256:$image" '$1 == k && $2 == v { found = 1 } END { exit !found }' \
    "$tree/inputs.tsv" || fail "design does not bind the frozen image"
[[ -f $tree/worker.sh && ! -L $tree/worker.sh ]] || fail "control worker missing"

# The external approval receipt must match its authorized bytes exactly, and an
# already-promoted one is immutable.
expected_approval "$approval" "$control_sha" > "$stage/approval.expected"
cmp -s "$stage/approval.expected" "$stage/approval" || fail "approval receipt mismatch"
rm -f -- "$stage/approval.expected"
if [[ -e $root/approval.tsv ]]; then
    [[ -f $root/approval.tsv && ! -L $root/approval.tsv ]] || fail "promoted approval is not a regular file"
    cmp -s "$root/approval.tsv" "$stage/approval" || fail "promoted approval differs"
else
    chmod 0444 "$stage/approval"
    mv -T -- "$stage/approval" "$root/approval.tsv"
fi

# Atomic promotion under the claim lock; both names end up exactly as staged.
mv -T -- "$stage/bundle" "$root/bundle.tgz"
mv -T -- "$stage/control" "$root/control.tgz"
[[ $(digest "$root/bundle.tgz") == "$workload" ]] || fail "promoted bundle digest mismatch"
[[ $(digest "$root/control.tgz") == "$control_sha" ]] || fail "promoted control digest mismatch"

# Extract under the same lock so no observer sees a partial tree.
rm -rf -- "$root/bundle" "$root/control"
mkdir -m700 "$root/bundle" "$root/control"
tar -xf "$root/bundle.tgz" --no-same-owner -C "$root/bundle"
tar -xf "$root/control.tgz" --no-same-owner -C "$root/control"
[[ $(digest "$root/control/SHA256SUMS") == "$approval" ]] || fail "registry control manifest mismatch"
( cd "$root/control" && sha256sum --quiet --strict -c SHA256SUMS ) || fail "registry control verification failed"
present=$(cd "$root/control" && find . -type f -printf '%P\n' | LC_ALL=C sort)
[[ $(printf '%s\n' "$present" | grep -vx 'SHA256SUMS' || true) == "$listed" ]] ||
    fail "registry control inventory does not match the manifest"
[[ -f $root/bundle/lib/ld-linux-x86-64.so.2 ]] || fail "registry bundle loader missing"

# A repeated attempt with the same approval may finish an interrupted start.
if [[ -e $root/approval ]]; then
    [[ -f $root/approval && ! -L $root/approval ]] || fail "approval pin is not a regular file"
    [[ $(<"$root/approval") == "$approval" ]] || fail "approval pin mismatch"
else
    ( set -o noclobber; printf '%s\n' "$approval" > "$root/approval" )
fi
# The detached supervisor inherits the claim lock and releases it only after
# mkdir started; this parent keeps holding it until it exits (nohup keeps the
# FD, so the parent's flock is not released by its own exit racing the child).
nohup bash "$root/control/worker.sh" launch "$approval" "$control_sha" </dev/null \
    > "$root/worker.log" 2>&1 &
child=$!
for ((n = 0; n < 50; n++)); do
    [[ -e $root/started ]] && break
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
done
[[ -e $root/started ]] || fail "worker did not claim the campaign"
# Parent stops holding only after the campaign is durably claimed.
flock -u 7
REMOTE
fi

# This section never launches a worker. Recovery returns the original terminal
# record, seals a run the worker already closed, and refuses an unstarted one.
terminal=$("${ssh_cmd[@]}" bash -s -- "$design" "$approval" <<'REMOTE'
set -euo pipefail
umask 077
root=$HOME/.cache/oros-y08-timing-hardened-campaigns/$1
approval=$2
digest() { sha256sum < "$1" | cut -d' ' -f1; }
fail() { printf 'remote: %s\n' "$*" >&2; exit 1; }
[[ -d $root && ! -L $root ]] || { printf 'remote: campaign directory missing\n' >&2; exit 2; }
[[ -f $root/approval && ! -L $root/approval ]] || { printf 'remote: approval pin missing\n' >&2; exit 2; }
[[ $(<"$root/approval") == "$approval" ]] || fail "approval pin mismatch"
[[ -f $root/approval.tsv && ! -L $root/approval.tsv ]] || { printf 'remote: external approval missing\n' >&2; exit 2; }
# The retained approval pins the exact control archive; nothing is promoted or
# sealed under a different archive digest.
pinned_control=$(awk -F'\t' '$1 == "control-archive" { print $2 }' "$root/approval.tsv")
[[ $pinned_control =~ ^[a-f0-9]{64}$ ]] || fail "approval does not pin a control archive"
[[ -f $root/control.tgz && ! -L $root/control.tgz ]] || fail "control archive missing"
[[ $(digest "$root/control.tgz") == "$pinned_control" ]] || fail "control archive digest mismatch"
[[ -f $root/control/SHA256SUMS && ! -L $root/control/SHA256SUMS ]] || fail "control manifest missing"
[[ $(digest "$root/control/SHA256SUMS") == "$approval" ]] || fail "control manifest digest mismatch"
( cd "$root/control" && sha256sum --quiet --strict -c SHA256SUMS ) || fail "control verification failed"
if [[ ! -e $root/started && ! -e $root/terminal ]]; then
    printf '%s\n' 'recovery refused: campaign never started; run it first' >&2
    exit 3
fi
# A supervisor that is alive still holds the execution lock from before `started`
# through closure, so a free lock beside `started` without closure proves it died.
supervisor_retired() {
    ( exec 8>>"$root/exec.lock"; flock -n -x 8 ) 2>/dev/null
}
for ((n = 0; n < 300; n++)); do
    if [[ -e $root/terminal ]]; then cat "$root/terminal"; exit 0; fi
    if [[ -e $root/execution-complete ]]; then
        bash "$root/control/worker.sh" seal "$approval" || fail "sealing failed"
        exec cat "$root/terminal"
    fi
    if [[ -e $root/started ]] && supervisor_retired; then
        # Seal the retained prefix as a failure. `recover` re-proves the container
        # and lock retirement itself; this loop never restarts a workload.
        bash "$root/control/worker.sh" recover "$approval" || fail "recovery sealing failed"
        exec cat "$root/terminal"
    fi
    sleep 3
done
printf '%s\n' 'No sealed remote result yet; retry evidence recovery only.' >&2
exit 75
REMOTE
)
terminal_format=$'^([0-9]{1,3})\t([a-f0-9]{64})$'
[[ $terminal =~ $terminal_format ]] || fail "malformed terminal record"
rc=${BASH_REMATCH[1]}
hash=${BASH_REMATCH[2]}
(( 10#$rc <= 255 )) || fail "malformed terminal status"

archive=$work/campaign/result.tar
result_part=$work/campaign/result.tar.part
# Stale extraction parts are removed before any new extraction; publication below
# renames exactly the parts this invocation created.
rm -f -- "$work/campaign/runner.log.part" "$work/campaign/design-manifest.part" \
    "$work/campaign/execution-approval.tsv.part" "$work/campaign/input-admitted.tsv.part" \
    "$work/campaign/input-verified.tsv.part" "$work/campaign/container.json.part" \
    "$work/campaign/container-started.part" "$work/campaign/recovery.json.part"
if [[ -e $archive ]]; then
    [[ -f $archive && ! -L $archive ]] || fail "existing result is not a regular file"
    [[ $(digest "$archive") == "$hash" ]] || fail "existing result does not match the sealed digest"
else
    rm -f -- "$result_part"
    "${ssh_cmd[@]}" "cat \"\$HOME/.cache/oros-y08-timing-hardened-campaigns/$design/result.tar\"" > "$result_part"
    [[ $(digest "$result_part") == "$hash" ]] || fail "sealed archive digest mismatch"
    archive=$result_part
fi
check_tar_types "$archive"
check_tar_paths "$archive"
# Only a recovered prefix may omit files the dead supervisor never wrote; a
# normal run must carry its host records. Recovery is detected by its own record.
recovered=0
tar -tf "$archive" --no-wildcards ./recovery.json > /dev/null 2>&1 && recovered=1
if [[ $recovered == 1 ]]; then
    [[ $rc == 70 ]] || fail "recovered archive carries a non-recovery terminal status"
fi
tar -xOf "$archive" --no-wildcards ./design-manifest > "$work/campaign/design-manifest.part" ||
    fail "sealed archive lacks design-manifest"
[[ $(digest "$work/campaign/design-manifest.part") == "$design" ]] ||
    fail "returned design-manifest digest mismatch"
if [[ $recovered == 1 ]]; then
    tar -xOf "$archive" --no-wildcards ./recovery.json > "$work/campaign/recovery.json.part" ||
        fail "sealed archive lacks its recovery record"
    mv -T -- "$work/campaign/recovery.json.part" "$work/campaign/recovery.json"
else
    tar -tf "$archive" --no-wildcards ./runner.log > /dev/null 2>&1 || fail "sealed archive lacks runner.log"
    tar -tf "$archive" --no-wildcards ./execution-approval.tsv > /dev/null 2>&1 ||
        fail "sealed archive lacks the approval receipt"
    tar -xOf "$archive" --no-wildcards ./runner.log > "$work/campaign/runner.log.part" ||
        fail "sealed archive lacks runner.log"
    tar -xOf "$archive" --no-wildcards ./execution-approval.tsv > "$work/campaign/execution-approval.tsv.part" ||
        fail "sealed archive lacks the approval receipt"
    pinned_control=$(awk -F'\t' '$1 == "control-archive" { print $2 }' \
        < <(tar -xOf "$archive" --no-wildcards ./execution-approval.tsv))
    [[ $pinned_control =~ ^[a-f0-9]{64}$ ]] || fail "returned receipt does not pin a control archive"
    cmp -s <(expected_approval "$approval" "$pinned_control") \
        "$work/campaign/execution-approval.tsv.part" ||
        fail "returned approval receipt mismatch"
    # Host admission is prepared before Podman; it never stands in for the
    # container's own receipt.
    tar -xOf "$archive" --no-wildcards ./input-admitted.tsv > "$work/campaign/input-admitted.tsv.part" ||
        fail "sealed archive lacks the host admission receipt"
    container=ol-y08-h-${design:0:24}
    printf 'scope\tvalue\ndesign-manifest\t%s\nexecutable-manifest\t%s\ncontrol-archive\t%s\ncontainer-image\tsha256:%s\nworkload-tar\t%s\ncontainer-name\t%s\n' \
        "$design" "$approval" "$pinned_control" "$image" "$workload" "$container" \
        > "$work/campaign/input-admitted.expected"
    cmp -s "$work/campaign/input-admitted.expected" "$work/campaign/input-admitted.tsv.part" ||
        fail "returned host admission receipt mismatch"
    rm -f -- "$work/campaign/input-admitted.expected"
fi

# A successful run must carry the receipt the container wrote itself, bound to
# the container facts. A recovered prefix may lack it, which is itself evidence.
if (( 10#$rc == 0 )); then
    tar -xOf "$archive" --no-wildcards ./container.json > "$work/campaign/container.json.part" ||
        fail "successful run lacks container facts"
    tar -xOf "$archive" --no-wildcards ./container-started > "$work/campaign/container-started.part" ||
        fail "successful run lacks the container admission marker"
    tar -xOf "$archive" --no-wildcards ./input-verified.tsv > "$work/campaign/input-verified.tsv.part" ||
        fail "successful run lacks the container receipt"
    verified=$(sha256sum < "$work/campaign/container.json.part" | cut -d' ' -f1)
    grep -qx "container-context	$verified" "$work/campaign/input-verified.tsv.part" ||
        fail "container receipt is not bound to the container facts"
    grep -qx "workload-tar	$workload" "$work/campaign/input-verified.tsv.part" ||
        fail "container receipt workload mismatch"
    grep -qx "control-manifest	$approval" "$work/campaign/input-verified.tsv.part" ||
        fail "container receipt manifest mismatch"
    grep -qx "container-image	sha256:$image" "$work/campaign/input-verified.tsv.part" ||
        fail "container receipt image mismatch"
fi

if [[ $archive == "$result_part" ]]; then mv -T -- "$result_part" "$work/campaign/result.tar"; fi
mv -T -- "$work/campaign/design-manifest.part" "$work/campaign/design-manifest"
if [[ $recovered == 0 ]]; then
    mv -T -- "$work/campaign/runner.log.part" "$work/campaign/runner.log"
    mv -T -- "$work/campaign/execution-approval.tsv.part" "$work/campaign/execution-approval.tsv"
    mv -T -- "$work/campaign/input-admitted.tsv.part" "$work/campaign/input-admitted.tsv"
fi
if (( 10#$rc == 0 )); then
    mv -T -- "$work/campaign/input-verified.tsv.part" "$work/campaign/input-verified.tsv"
    mv -T -- "$work/campaign/container.json.part" "$work/campaign/container.json"
    mv -T -- "$work/campaign/container-started.part" "$work/campaign/container-started"
fi
printf '%s\n' "$terminal" > "$work/campaign/terminal.tsv"
[[ -f $work/campaign/runner.log ]] && grep '^COHORT ' "$work/campaign/runner.log" || true
exit "$((10#$rc))"
