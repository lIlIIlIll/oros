#!/usr/bin/env bash
set -euo pipefail
ulimit -c 0

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
if (($# != 1)); then
    printf 'Usage: bash %s <new-evidence-dir>\n' "$0" >&2
    exit 2
fi
mkdir -m 700 -- "$1"
work=$(cd -- "$1" && pwd)
mkdir -- "$work/native" "$work/tmp" "$work/fixtures"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp"
export LIBRARY_PATH="$work/native${LIBRARY_PATH:+:$LIBRARY_PATH}"

cjc -v > "$work/sdk.txt"
cjpm -v > "$work/cjpm.txt"
uname -sm > "$work/platform.txt"
if ! grep -Eq '^Cangjie Compiler: 1\.3\.0(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)? \(cjnative\)$' "$work/sdk.txt" ||
    ! grep -Fxq 'Target: x86_64-unknown-linux-gnu' "$work/sdk.txt" ||
    ! grep -Fxq 'Linux x86_64' "$work/platform.txt"; then
    printf 'Daily evidence requires a Linux x86_64 1.3.0 (cjnative) SDK\n' >&2
    exit 2
fi
cc --version | sed -n '1p' > "$work/cc.txt"

mkdir -- "$work/source"
(
    cd "$root"
    mapfile -d '' -t files < <(find src/core src/platforms/linux tests/consumer examples/pipe -type f ! -path '*/target/*' \
        \( -name '*.cj' -o -name '*.c' -o -name '*.h' -o -name cjpm.toml \) -print0 | sort -z)
    files=(scripts/validate.sh scripts/release_gate.sh scripts/daily_scenarios.tsv scripts/matrix.py scripts/release_inputs.py scripts/verify_delivery.py
        src/platforms/linux/src/cfg.toml src/platforms/linux/process-cfg/cjc "${files[@]}")
    sha256sum "${files[@]}" > "$work/sources.sha256"
    cp --parents -- "${files[@]}" "$work/source"
    cd "$work/source"
    sha256sum -c "$work/sources.sha256"
) > "$work/source-check.log"
root="$work/source"
source "$root/scripts/release_gate.sh"
(
    cd "$root/src/core"
    cjpm test -j1 --target-dir "$work/core-test-target" --timeout-each=15s --no-progress --no-color
) > "$work/core-tests.log" 2>&1 || {
    grep -E -A7 '^error:|^Error:|LLVM ERROR:|\[ FAILED \]' "$work/core-tests.log" >&2
    exit 1
}
if ! grep -Eq '\[ PASSED \] CASE: scriptedAdapterFailureDoesNotCommitAnAttachment([[:space:]]|$)' "$work/core-tests.log"; then
    printf 'Missing passing scripted retirement adapter rollback test\n' >&2
    exit 1
fi
# Only core-tests.log is an input to the Daily receipt. Reclaim the private
# test compiler target before creating the separate consumer target.
rm -rf -- "$work/core-test-target"

# Syscall and completion-delivery faults are injected only in the consumer archive.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -fdebug-prefix-map="$root"=. -DOL_TEST_PROBES \
    -Dpread=ol_probe_pread -Dpwrite=ol_probe_pwrite -Drenameat=ol_probe_renameat \
    -Dol_engine_take=ol_engine_take_uninstrumented -Dol_request_new=ol_request_new_uninstrumented \
    -c "$root/tests/consumer/native/file_publish_probe.c" -o "$work/native/ol_native.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -c "$root/tests/consumer/native/scope_probe.c" -o "$work/native/scope_probe.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -c "$root/tests/consumer/native/p1_probe.c" -o "$work/native/p1_probe.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES \
    -c "$root/tests/consumer/native/matrix_probe.c" -o "$work/native/matrix_probe.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES \
    -c "$root/tests/consumer/native/ne12_probe.c" -o "$work/native/ne12_probe.o"
# Instrumented: the TCP fixture helpers exist only in this archive.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -fdebug-prefix-map="$root"=. \
    -c "$root/src/platforms/linux/native/ol_stream.c" -o "$work/native/ol_stream.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -fdebug-prefix-map="$root"=. \
    -I"$root/src/platforms/linux/native" -c "$root/tests/consumer/native/stream_tcp_fixture.c" -o "$work/native/stream_tcp_fixture.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -fdebug-prefix-map="$root"=. \
    -Dwaitpid=ol_test_gate_waitpid -Dwaitid=ol_test_gate_waitid -c "$root/src/platforms/linux/native/ol_process.c" -o "$work/native/ol_process.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -fdebug-prefix-map="$root"=. \
    -c "$root/tests/consumer/native/process_wait_gate.c" -o "$work/native/process_wait_gate.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -fdebug-prefix-map="$root"=. \
    -Drecvmsg=ol_test_net_recvmsg -Dol_net_submit=ol_net_submit_uninstrumented \
    -c "$root/src/platforms/linux/native/ol_network.c" -o "$work/native/ol_network.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread \
    -c "$root/tests/consumer/native/net_receive_error.c" -o "$work/native/net_receive_error.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -fdebug-prefix-map="$root"=. \
    -r -nostdlib "$root/src/platforms/linux/native/ol_resolver.c" "$root/src/platforms/linux/native/ol_resolver_request.c" \
    -o "$work/native/ol_resolver.o"
ar rcs "$work/native/liboros_linux_native.a" "$work/native/ol_stream.o" "$work/native/ol_native.o" "$work/native/ol_process.o" \
    "$work/native/ol_network.o" "$work/native/ol_resolver.o" "$work/native/process_wait_gate.o" \
    "$work/native/scope_probe.o" "$work/native/p1_probe.o" "$work/native/matrix_probe.o" \
    "$work/native/ne12_probe.o" "$work/native/net_receive_error.o" "$work/native/stream_tcp_fixture.o"

# Only the qualification build swaps the host's no-op probe policy. Keep the
# verified source snapshot intact so both sides of the overlay are reviewable.
mkdir -- "$work/qualification"
(cd "$root" && cp -a --parents -- src/core src/platforms/linux tests/consumer "$work/qualification/")
python3 "$root/scripts/release_inputs.py" overlays > "$work/qualification-overlays.tsv"
while IFS=: read -r source target; do
    cp -- "$root/$source" "$work/qualification/$target"
done < "$work/qualification-overlays.tsv"
(
    cd "$work/qualification/tests/consumer"
    # The process-enabled consumer needs the same flags during dependency scans.
    export OROS_PROCESS_CJC
    OROS_PROCESS_CJC=$(type -P cjc)
    chmod 700 "$root/src/platforms/linux/process-cfg/cjc"
    export PATH="$root/src/platforms/linux/process-cfg:$PATH"
    [[ $(type -P cjc) == "$root/src/platforms/linux/process-cfg/cjc" ]]
    timeout -k 10s 600s cjpm build -j1 --target-dir "$work/target"
) > "$work/build.log" 2>&1 || { cat "$work/build.log" >&2; exit 1; }
consumer="$work/target/release/bin/main"
if [[ ! -x "$consumer" ]]; then
    printf 'Missing consumer executable\n' >&2
    exit 1
fi

# These same calls must type-check with the qualification CJO. An invalid
# fixture cannot establish that only the normal build hides its controls.
for fixture in network_qualification_surface network_registry_surface; do
    cjc --output-type=staticlib --import-path="$work/target/release" \
        "$root/tests/consumer/negative/$fixture.cj" -o "$work/$fixture.a" \
        >> "$work/network-qualification-positive.log" 2>&1
done
printf 'PASS network qualification calls\n' >> "$work/network-qualification-positive.log"
cjc --output-type=staticlib --import-path="$work/target/release" \
    "$root/tests/consumer/negative/resolver_qualification_surface.cj" -o "$work/resolver_qualification_surface.a" \
    > "$work/resolver-qualification-positive.log" 2>&1
printf 'PASS resolver qualification calls\n' >> "$work/resolver-qualification-positive.log"

cc -std=c17 -O2 -g -Wall -Wextra -Werror -fdebug-prefix-map="$root"=. \
    "$root/tests/consumer/native/process_child.c" -o "$work/process-child"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -fdebug-prefix-map="$root"=. \
    "$root/tests/consumer/native/process_observer_child.c" -o "$work/process-observer-child"
cc -std=c17 -O2 -Wall -Wextra -Werror -fPIC -shared \
    "$root/tests/consumer/native/resolver_status_fixture.c" -ldl -o "$work/resolver-status-fixture.so"

printf 'scenario\tstatus\tlog\n' > "$work/scenarios.tsv"
printf 'core-lifecycle-tests\tpass\tcore-tests.log\n' >> "$work/scenarios.tsv"
failed=0
planned=$(python3 "$root/scripts/release_inputs.py" consumer-scenarios "$root/scripts/daily_scenarios.tsv")
mapfile -t scenarios <<< "$planned"
for name in "${scenarios[@]}"; do
    printf 'AAAAAAA' > "$work/fixtures/a"
    printf 'BBBBBBB' > "$work/fixtures/b"
    if [[ "$name" == initial-position ]]; then printf '0123456abcD' > "$work/fixtures/a"; fi
    if [[ "$name" == delegated-seek ]]; then printf '0123456' > "$work/fixtures/a"; fi
    if [[ "$name" == nm-m28-stale-record ]]; then printf 'abcdZZZ' > "$work/fixtures/a"; fi
    if [[ "$name" == m36-reissue ]]; then printf 'abcdefghij' > "$work/fixtures/a"; fi
    status=pass
    if [[ "$name" == escaped-invoke-withheld ]]; then
        code=0
        timeout -k 2s 5s "$consumer" "$name" "$work/fixtures/a" "$work/fixtures/b" > "$work/$name.log" 2>&1 || code=$?
        printf '[runner] M25 watchdog exit=%d\n' "$code" >> "$work/$name.log"
        if ((code != 124)) || ! grep -q '^\[host-matrix\] M25 watchdog-ready ' "$work/$name.log" ||
            ! grep -qx '\[host-matrix\] M25 remained-pending-after-ready' "$work/$name.log"; then
            status="fail:watchdog:$code"
        fi
    elif [[ "$name" == stream-unknown-progress ]]; then
        code=0
        timeout -k 2s 8s "$consumer" "$name" "$work/fixtures/a" "$work/fixtures/b" > "$work/$name.log" 2>&1 || code=$?
        printf '[runner] stream-progress watchdog exit=%d\n' "$code" >> "$work/$name.log"
        if ((code != 124)) || ! grep -q '^\[stream\] unknown shutdown=waiting retained=' "$work/$name.log"; then
            status="fail:watchdog:$code"
        fi
    elif [[ "$name" == process-* ]]; then
        helper="$work/process-child"
        case "$name" in process-observers|process-exit-windows|process-wait-fence) helper="$work/process-observer-child";; esac
        fixture="$work/fixtures/b"
        if [[ $name == process-capture-progress || $name == process-single-session ]]; then
            fixture="$work/fixtures/$name.fifo"; mkfifo "$fixture"
        fi
        timeout -k 2s 15s "$consumer" "$name" "$helper" "$fixture" \
            > "$work/$name.log" 2>&1 || status="fail:$?"
    elif [[ "$name" == stream-rooted-file-tcp ]]; then
        timeout -k 2s 15s "$consumer" "$name" "$work/fixtures" "$work/fixtures/b" \
            > "$work/$name.log" 2>&1 || status="fail:$?"
    elif [[ "$name" == resolver-result-status ]]; then
        timeout -k 2s 15s env LD_PRELOAD="$work/resolver-status-fixture.so" \
            "$consumer" "$name" "$work/fixtures/a" "$work/fixtures/b" > "$work/$name.log" 2>&1 || status="fail:$?"
        if [[ $status == pass ]] &&
            ! { [[ $(grep -Ec '^\[resolver-fixture\] .*native=.*system=' "$work/$name.log") == 6 ]] &&
                diff -u <(sed -n 's/^\[resolver-fixture\] \(.*native=.*system=.*\)$/\1/p' "$work/$name.log") \
                        <(sed -n 's/^\[resolver-status\] //p' "$work/$name.log") &&
                [[ $(grep -Fxc '[resolver-fixture] no-data list freed' "$work/$name.log") == 1 ]] &&
                [[ $(grep -Fxc '[resolver-fixture] candidates list freed' "$work/$name.log") == 7 ]] &&
                diff -u <(printf '%s\n' 'ordered requested=any candidates=3' 'ordered requested=any candidates=3' \
                        'ordered requested=any candidates=3' 'ordered requested=any candidates=3' \
                        'ordered requested=ipv4 candidates=3' 'ordered requested=ipv6 candidates=3' \
                        'scopes requested=any candidates=3') \
                    <(sed -n 's/^\[resolver-fixture\] \(\(ordered\|scopes\) requested=.*\)$/\1/p' "$work/$name.log"); }; then
            status=fail:fixture
        fi
    elif timeout 15s "$consumer" "$name" "$work/fixtures/a" "$work/fixtures/b" > "$work/$name.log" 2>&1; then
        :
    else
        status="fail:$?"
    fi
    if [[ $status == pass && $name != escaped-invoke-withheld && $name != stream-unknown-progress ]] &&
        ! require_scenario_pass "$name" "$work/$name.log"; then
        status=fail:terminal-pass
    fi
    if [[ $name == m36-reissue && $status == pass ]]; then
        # Independent of the file provider's read path; preserve the untouched tail.
        if cmp -s -- "$work/fixtures/a" <(printf '%s' ABCDEFGHij); then
            printf '[runner] M36 file=ABCDEFGHij\n' >> "$work/$name.log"
        else
            printf '[runner] M36 on-disk payload mismatch\n' >> "$work/$name.log"
            status=fail:fixture
        fi
    fi
    [[ $status == pass ]] || failed=1
    printf '%s\t%s\t%s.log\n' "$name" "$status" "$name" >> "$work/scenarios.tsv"
done

# Production omits the legacy file controls; their qualification build must
# still exercise real requests, transfer counts, notifications and retirement.
cc -std=c17 -O2 -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES \
    "$root/tests/consumer/native/file_probe_surface.c" -L "$work/native" -loros_linux_native -o "$work/file-probe-surface"
printf 'AAAAAAA' > "$work/fixtures/file-probe-surface"
mkdir "$work/fixtures/rooted-file"
printf 'abc' > "$work/fixtures/rooted-file/content"
status=pass
timeout -k 2s 15s "$work/file-probe-surface" "$work/fixtures/file-probe-surface" \
    "$work/fixtures/rooted-file" > "$work/file-probe-surface.log" 2>&1 || status="fail:$?"
for event in 'request gate: real bytes were read' 'inject: the real transferred count is preserved' \
    'synthesise: the phantom record reaches the dispatcher' 'alloc: the following request allocates normally' \
    'command wake: the record is still delivered' 'engine gate: the empty-check window was hit' \
    'wake: the break is fatal' 'file exit: queued result precedes quiescence' \
    'file exit: a taken but unacked record prevents quiescence' \
    'file exit: ack does not yet retire request authority' \
    'file exit: native quiescence observed independently' \
    'file exit: join alone cannot free the engine' 'file exit: confirmed native transport errno' \
    'file exit: manager retires acknowledged confirmation' 'file exit: engine storage is released' \
    'rooted: prefetched bytes cannot exceed the captured length after growth' \
    'rooted: closing seals new leases, charges control and stays off the runnable queue' \
    'rooted: root lease ended before candidate adoption' \
    'rooted: root and losing candidate physically close before opening ack' \
    'rooted: queued stop runs zero VFS calls; late stop ran only lookup and fstat' \
    'rooted: protected reservation does not expand ordinary control credit' \
    'rooted: no work remains except the leased root, which prevents worker quiescence' \
    'rooted: last lease requeues the same node under stop, closes fd before ack'; do
    grep -Fxq "ok   $event" "$work/file-probe-surface.log" || status=fail
done
[[ $status == pass ]] || failed=1
printf 'file-probe-surface\t%s\tfile-probe-surface.log\n' "$status" >> "$work/scenarios.tsv"

# Hold the downstream spawn at the real upstream full-pipe observation.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/src/platforms/linux/native" -fdebug-prefix-map="$root"=. \
    "$root/tests/consumer/native/process_probe.c" -L "$work/native" -loros_linux_native \
    -Wl,--wrap=posix_spawn -Wl,--wrap=waitpid -Wl,--wrap=free -o "$work/process-probe"
status=pass
timeout -k 2s 15s "$work/process-probe" "$work/process-child" "$work/fixtures/process-marker" \
    > "$work/process-native.log" 2>&1 || status="fail:$?"
if [[ $status == pass ]] && ! grep -Fxq 'PROCESS PROBE PASS' "$work/process-native.log"; then status=fail; fi
[[ $status == pass ]] || failed=1
printf 'process-native\t%s\tprocess-native.log\n' "$status" >> "$work/scenarios.tsv"

cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/src/platforms/linux/native" -fdebug-prefix-map="$root"=. \
    "$root/tests/consumer/native/process_wait_probe.c" -L "$work/native" -loros_linux_native -o "$work/process-wait-probe"
status=pass
timeout -k 2s 15s "$work/process-wait-probe" "$work/process-child" > "$work/process-wait.log" 2>&1 || status="fail:$?"
grep -Fxq 'PROCESS WAIT PROBE PASS' "$work/process-wait.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'process-wait\t%s\tprocess-wait.log\n' "$status" >> "$work/scenarios.tsv"

wraps=(pthread_mutex_init pthread_mutex_destroy pthread_cond_init pthread_cond_destroy pthread_create pthread_join
    pthread_cond_wait pthread_cond_broadcast pthread_sigmask posix_spawn_file_actions_init)
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/src/platforms/linux/native" \
    "$root/tests/consumer/native/process_retirement_probe.c" -L "$work/native" -loros_linux_native \
    "${wraps[@]/#/-Wl,--wrap=}" -o "$work/process-retirement-probe"
status=pass
for mode in slot-mutex slot-cond slot-thread final-plan stop-first error-first mask-error; do
    timeout -k 2s 8s "$work/process-retirement-probe" "$mode" >> "$work/process-retirement.log" 2>&1 || status="fail:$?"
done
[[ $status == pass ]] || failed=1
printf 'process-retirement\t%s\tprocess-retirement.log\n' "$status" >> "$work/scenarios.tsv"

cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -I"$root/src/platforms/linux/native" -fdebug-prefix-map="$root"=. \
    "$root/tests/consumer/native/process_inheritance.c" -L "$work/native" -loros_linux_native -o "$work/process-inheritance"
status=pass
timeout -k 2s 20s "$work/process-inheritance" > "$work/process-inheritance.log" 2>&1 || status="fail:$?"
for mode in open closed; do
    grep -Fxq "inherit-supervisor mode=$mode scenario=ok exit=0" "$work/process-inheritance.log" || status=fail
done
[[ $status == pass ]] || failed=1
printf 'process-inheritance\t%s\tprocess-inheritance.log\n' "$status" >> "$work/scenarios.tsv"

cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/src/platforms/linux/native" -fdebug-prefix-map="$root"=. \
    "$root/tests/consumer/native/network_probe.c" -L "$work/native" -loros_linux_native \
    -Wl,--wrap=malloc,--wrap=recv,--wrap=fcntl,--wrap=socket,--wrap=connect,--wrap=getpeername,--wrap=getsockopt \
    -o "$work/network-probe"
status=pass
timeout -k 2s 35s "$work/network-probe" > "$work/network-kernel.log" 2>&1 || status="fail:$?"
if [[ $status == pass ]] && ! grep -Eq '^NETWORK PROBE PASS checks=[1-9][0-9]* failures=0$' "$work/network-kernel.log"; then status=fail; fi
[[ $status == pass ]] || failed=1
printf 'network-kernel\t%s\tnetwork-kernel.log\n' "$status" >> "$work/scenarios.tsv"

cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/src/platforms/linux/native" \
    -fdebug-prefix-map="$root"=. "$root/tests/consumer/native/unix_stream_probe.c" \
    -L "$work/native" -loros_linux_native -o "$work/unix-stream-probe"
status=pass
timeout -k 2s 60s "$work/unix-stream-probe" > "$work/unix-kernel.log" 2>&1 || status="fail:$?"
if [[ $status == pass ]] &&
    ! { grep -Eq '^UNIX STREAM PROBE PASS checks=[1-9][0-9]* failures=0$' "$work/unix-kernel.log" &&
        grep -Fxq 'ok offer-preclaim: the preclaim stop created no node' "$work/unix-kernel.log" &&
        grep -Fxq 'ok offer-late: the released descriptor was reclaimed, not published' "$work/unix-kernel.log" &&
        grep -Fxq 'ok tcp-sweep: the latched class is the published one (-2)' "$work/unix-kernel.log" &&
        grep -Fxq 'ok dial-seal: peer EOF precedes visible stopped record' "$work/unix-kernel.log" &&
        grep -Fxq 'ok listen-errno: timeout winner preserved actual EADDRINUSE' "$work/unix-kernel.log" &&
        grep -Fxq 'ok listen-errno: a later timeout did not rewrite sealed EADDRINUSE' "$work/unix-kernel.log"; }; then
    status=fail
fi
[[ $status == pass ]] || failed=1
printf 'unix-kernel\t%s\tunix-kernel.log\n' "$status" >> "$work/scenarios.tsv"

cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/src/platforms/linux/native" \
    -fdebug-prefix-map="$root"=. "$root/tests/consumer/native/unix_datagram_probe.c" \
    -L "$work/native" -loros_linux_native -o "$work/unix-datagram-probe"
status=pass
timeout -k 2s 30s "$work/unix-datagram-probe" > "$work/unix-datagram-kernel.log" 2>&1 || status="fail:$?"
if [[ $status == pass ]] &&
    ! { grep -Eq '^UNIX DATAGRAM PROBE PASS checks=[1-9][0-9]* failures=0$' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok connected send reached the ORIGINAL kernel peer' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok explicit sendTo reached only the REPLACEMENT pathname' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok preclaim: the stop created no node at all' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok late: the late descriptor was not published' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok send window: the actual sent count is retained (count=4 value=4)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok peer stop: pre-claim stop published with no peer tag (status=-1 value=0)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok peer stop: a real mutation keeps the peer tag under a stop (status=-2 value=1)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok long peer: the unrepresentable peer fails with the real errno (status=36)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok long source: the real copied prefix is retained (count=3 value=3)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok retry gate: 40 unrelated wakes bought no attempt while the clock was held (1 -> 1)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok retry gate: the busy bind harvested before the clock advanced' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok long source: a failed receive reports no name and no Unnamed identity (kind=0 len=0)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok order-close-first: the first class won (-3)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok order-close-first: the real sent count survived (2/2)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok order-stop-first: the first class won (-2)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok order-stop-first: the real sent count survived (2/2)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok permit-close-first: no recvmsg was issued at all (0 calls)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok permit-close-first: no packet was consumed' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok permit-claim-first: the real prefix survived Closed (2/2)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok pending-close.sock: the first class won (-3)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok pending-stop.sock: the first class won (-2)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok join receipt: exit acknowledgement refuses without a worker join receipt' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok join receipt: a failed worker join is published once as the terminal outcome (-22)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok join receipt: a failed worker join never reports a joined stage (1)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok detached-default: the worker really joined despite the detached default (1)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok post-ack: the endpoint was freed while the request handle lives' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok post-ack: a late request stop on a decided record returns 0' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok fault-recv: the engine fence granted no permit and issued no recvmsg' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok fault-recv: no packet was consumed' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok fault-send: the engine fence won the class (-3)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok fault-send: the real sent count survived (2)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok join receipt: destroy refuses without a successful worker join' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok ready class: the offered class survives READY -> retired (-1)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok ready class: an ordinary retirement reports Closed, not the late offer (-3)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok destroy-send: destroy refuses the live engine' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok destroy-send: a started stop is not a join' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok destroy-send: the actual sent count survived the stop (count=3 value=3)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok destroy-peer: the real readback errno survived the stop (native=36)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok destroy-peer: the reactor really joined (outcome=1)' "$work/unix-datagram-kernel.log" &&
        grep -Fxq 'ok saturation: the unrelated receive settled on its own stop' "$work/unix-datagram-kernel.log"; }; then
    status=fail
fi
[[ $status == pass ]] || failed=1
printf 'unix-datagram-kernel\t%s\tunix-datagram-kernel.log\n' "$status" >> "$work/scenarios.tsv"

cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/src/platforms/linux/native" -fdebug-prefix-map="$root"=. \
    "$root/tests/consumer/native/resolver_probe.c" -L "$work/native" -loros_linux_native -o "$work/resolver-probe"
status=pass
timeout -k 2s 15s "$work/resolver-probe" > "$work/resolver-kernel.log" 2>&1 || status="fail:$?"
grep -Eq '^RESOLVER PROBE PASS checks=[1-9][0-9]* failures=0$' "$work/resolver-kernel.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'resolver-kernel\t%s\tresolver-kernel.log\n' "$status" >> "$work/scenarios.tsv"

for variant in temporary candidates; do
    name="resolver-late-$variant"
    status=pass
    timeout -k 2s 15s env LD_PRELOAD="$work/resolver-status-fixture.so" "$work/resolver-probe" "late-$variant" \
        > "$work/$name.log" 2>&1 || status="fail:$?"
    [[ $(grep -Fxc "RESOLVER LATE ${variant^^} PASS" "$work/$name.log") == 1 ]] || status=fail
    [[ $status == pass ]] || failed=1
    printf '%s\t%s\t%s.log\n' "$name" "$status" "$name" >> "$work/scenarios.tsv"
done

# Exercise the managed pipe as an independent consumer without the native archive.
(
    unset LIBRARY_PATH OROS_NATIVE_DIR
    cd "$root/examples/pipe"
    # The pure consumer also scans core, without the process configuration.
    timeout -k 10s 600s cjpm build -j1 --target-dir "$work/managed-pipe-target"
) > "$work/managed-pipe-build.log" 2>&1 || { cat "$work/managed-pipe-build.log" >&2; exit 1; }
status=pass
timeout 15s "$work/managed-pipe-target/release/bin/main" > "$work/managed-pipe.log" 2>&1 || status="fail:$?"
if [[ $status == pass ]] && ! grep -Fxq 'PASS pipe' "$work/managed-pipe.log"; then status=fail; fi
[[ $status == pass ]] || failed=1
printf 'managed-pipe\t%s\tmanaged-pipe.log\n' "$status" >> "$work/scenarios.tsv"

# Stream lane: the exported read/write/half-close/close paths under a real
# socketpair, driven directly so the poll thread is observable.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/src/platforms/linux/native" \
    "$root/tests/consumer/native/stream_probe.c" -L "$work/native" -loros_linux_native -lpthread \
    -o "$work/stream-probe" > "$work/stream-probe-build.log" 2>&1 || { cat "$work/stream-probe-build.log" >&2; exit 1; }
status=pass
timeout 60s "$work/stream-probe" > "$work/stream-lane.log" 2>&1 || status="fail:$?"
grep -qx 'PROBE PASS' "$work/stream-lane.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'stream-lane\t%s\tstream-lane.log\n' "$status" >> "$work/scenarios.tsv"

# Real TCP on loopback: the paths that exist only on a connected socket
# (half-close over the wire, EPIPE instead of SIGPIPE, reset handling).
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/src/platforms/linux/native" \
    "$root/tests/consumer/native/tcp_probe.c" -L "$work/native" -loros_linux_native -lpthread \
    -o "$work/tcp-probe" > "$work/tcp-probe-build.log" 2>&1 || { cat "$work/tcp-probe-build.log" >&2; exit 1; }
status=pass
timeout 60s "$work/tcp-probe" > "$work/tcp-lane.log" 2>&1 || status="fail:$?"
grep -qx 'TCP PROBE PASS' "$work/tcp-lane.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'tcp-lane\t%s\ttcp-lane.log\n' "$status" >> "$work/scenarios.tsv"

# Connected-TCP lifetime options: the real kernel value after each set, the
# protocol refusals, and the applied-prefix/stop rules, on a real connection.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/src/platforms/linux/native" \
    "$root/tests/consumer/native/tcp_options_probe.c" -L "$work/native" -loros_linux_native -lpthread \
    -Wl,--wrap=setsockopt \
    -o "$work/tcp-options-probe" > "$work/tcp-options-probe-build.log" 2>&1 || { cat "$work/tcp-options-probe-build.log" >&2; exit 1; }
status=pass
timeout 60s "$work/tcp-options-probe" > "$work/tcp-options-lane.log" 2>&1 || status="fail:$?"
if [[ $status == pass ]] &&
    ! { grep -Fxq 'TCP-OPTIONS PROBE PASS' "$work/tcp-options-lane.log" &&
        grep -Fxq 'ok   the first real setsockopt succeeded before the stop was offered' "$work/tcp-options-lane.log" &&
        grep -Fxq 'ok   the batch reports the stop class, not the applied prefix'\''s success' "$work/tcp-options-lane.log" &&
        grep -Fxq 'ok   a host-side stop carries no invented native errno' "$work/tcp-options-lane.log" &&
        grep -Fxq 'ok   the winning mid-batch stop prevented the second syscall' "$work/tcp-options-lane.log" &&
        grep -Fxq 'ok   the applied prefix reached the kernel (NoDelay 1 -> 0)' "$work/tcp-options-lane.log" &&
        grep -Fxq 'ok   the second setting'\''s suffix never reached the kernel' "$work/tcp-options-lane.log" &&
        grep -Fxq 'ok   the suffix'\''s keepalive tuning sub-steps never ran' "$work/tcp-options-lane.log"; }; then
    status=fail
fi
[[ $status == pass ]] || failed=1
printf 'tcp-options-lane\t%s\ttcp-options-lane.log\n' "$status" >> "$work/scenarios.tsv"

cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -I"$root/src/platforms/linux/native" \
    "$root/tests/consumer/native/tcp_listener_options_probe.c" -L "$work/native" -loros_linux_native \
    -o "$work/tcp-listener-options-probe"
status=pass
timeout -k 2s 30s "$work/tcp-listener-options-probe" > "$work/tcp-listener-options-lane.log" 2>&1 || status="fail:$?"
if [[ $status == pass ]] &&
    ! { grep -Eq '^TCP LISTENER OPTIONS PROBE PASS checks=[1-9][0-9]* failures=0$' "$work/tcp-listener-options-lane.log" &&
        grep -Fxq 'ok   a query while an accept record is staged is EBUSY (status=-16)' "$work/tcp-listener-options-lane.log" &&
        grep -Fxq 'ok   a completed but unacknowledged accept still arbitrates the query (status=-16)' "$work/tcp-listener-options-lane.log" &&
        grep -Fxq 'ok   after the real fd transfer the same endpoint queries again (status=0 value=1)' "$work/tcp-listener-options-lane.log" &&
        grep -Fxq 'ok   Ipv6Only on an IPv4 listener is EAFNOSUPPORT and writes nothing (status=-97 value=0x5A5A)' "$work/tcp-listener-options-lane.log"; }; then
    status=fail
fi
[[ $status == pass ]] || failed=1
printf 'tcp-listener-options-lane\t%s\ttcp-listener-options-lane.log\n' "$status" >> "$work/scenarios.tsv"

# OS pipe: the two one-way stream profiles, a partial write larger than
# PIPE_BUF, and EOF only after the last write end closes.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/src/platforms/linux/native" \
    "$root/tests/consumer/native/pipe_probe.c" -L "$work/native" -loros_linux_native -lpthread \
    -o "$work/pipe-probe" > "$work/pipe-probe-build.log" 2>&1 || { cat "$work/pipe-probe-build.log" >&2; exit 1; }
status=pass
timeout 60s "$work/pipe-probe" > "$work/pipe-lane.log" 2>&1 || status="fail:$?"
grep -qx 'PIPE PROBE PASS' "$work/pipe-lane.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'pipe-lane\t%s\tpipe-lane.log\n' "$status" >> "$work/scenarios.tsv"

# Notification failure: a broken wake channel must cost one round, not a record,
# and must not terminate the process (the wake runs on the caller's thread).
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/src/platforms/linux/native" \
    "$root/tests/consumer/native/notify_probe.c" -L "$work/native" -loros_linux_native -lpthread \
    -Wl,--wrap=send,--wrap=poll \
    -o "$work/notify-probe" > "$work/notify-probe-build.log" 2>&1 || { cat "$work/notify-probe-build.log" >&2; exit 1; }
status=pass
timeout 60s "$work/notify-probe" > "$work/notify-lane.log" 2>&1 || status="fail:$?"
grep -qx 'NOTIFY PROBE PASS' "$work/notify-lane.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'notify-lane\t%s\tnotify-lane.log\n' "$status" >> "$work/scenarios.tsv"

# Exit handshake: quiescent < joined < destroyable, each observed separately.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/src/platforms/linux/native" \
    "$root/tests/consumer/native/exit_probe.c" -L "$work/native" -loros_linux_native -lpthread \
    -o "$work/exit-probe" > "$work/exit-probe-build.log" 2>&1 || { cat "$work/exit-probe-build.log" >&2; exit 1; }
status=pass
timeout 60s "$work/exit-probe" > "$work/exit-lane.log" 2>&1 || status="fail:$?"
grep -qx 'EXIT PROBE PASS checks=30 failures=0 quiescent=1 joined=1 destroyable=1' "$work/exit-lane.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'exit-lane\t%s\texit-lane.log\n' "$status" >> "$work/scenarios.tsv"

if grep -q $'^foreign-unscoped\tfail:139\t' "$work/scenarios.tsv"; then
    cjc "$root/tests/consumer/native/foreign_min.cj" -L "$work/native" -loros_linux_native -lpthread \
        -o "$work/foreign-min" > "$work/foreign-min-build.log" 2>&1
    foreign_status=0
    timeout 15s "$work/foreign-min" > "$work/foreign-min.log" 2>&1 || foreign_status=$?
    printf '%s\n' "$foreign_status" > "$work/foreign-min.status"
fi
modules="$work/target/release"
if ! expect_compile_rejection cjc --error-count-limit all --output-type=staticlib --import-path="$modules" \
    "$root/tests/consumer/negative/pipe_factory_clock.cj" -o "$work/pipe-factory-clock.a" \
    > "$work/pipe-factory-clock.log" 2>&1; then
    status=fail
elif [[ $(grep -Ec "unknown named argument prefix 'clock:'|extra argument given for parameter list" \
    "$work/pipe-factory-clock.log") == 2 ]] &&
    grep -Fq 'pipeAsync(1, clock: SystemClock())' "$work/pipe-factory-clock.log" &&
    grep -Fq 'pipeDirect(1, clock: SystemClock())' "$work/pipe-factory-clock.log"; then
    status=pass
else
    status=fail
fi
[[ $status == pass ]] || failed=1
printf 'pipe-factory-clock-negative\t%s\tpipe-factory-clock.log\n' "$status" >> "$work/scenarios.tsv"

if ! expect_compile_rejection cjc --output-type=staticlib --import-path="$modules" \
    "$root/tests/consumer/negative/budget.cj" -o "$work/budget-negative.a" > "$work/budget-negative.log" 2>&1; then
    status=fail
elif grep -q 'cannot assign to immutable value' "$work/budget-negative.log" &&
    grep -q "'admit' is not a member of interface 'ProviderHost'" "$work/budget-negative.log" &&
    grep -q "no matching constructor for call 'AdmittedRequest'" "$work/budget-negative.log" &&
    [[ $(grep -c "no matching constructor for call 'CallContext'" "$work/budget-negative.log") == 1 ]]; then
    status=pass
else
    status=fail
fi
[[ $status == pass ]] || failed=1
printf 'budget-negative\t%s\tbudget-negative.log\n' "$status" >> "$work/scenarios.tsv"
if ! expect_compile_rejection cjc --error-count-limit all --output-type=staticlib --import-path="$modules" \
    "$root/tests/consumer/negative/stream_surface.cj" -o "$work/stream-surface-negative.a" \
    > "$work/stream-surface-negative.log" 2>&1; then
    status=fail
else
    status=pass
    for facade in AsyncStream DirectStream; do
        for member in seek length readAt writeAt flush; do
            [[ $(grep -Fc "'$member' is not a member of class '$facade'" \
                "$work/stream-surface-negative.log") == 1 ]] || status=fail
        done
    done
fi
[[ $status == pass ]] || failed=1
printf 'stream-surface-negative\t%s\tstream-surface-negative.log\n' "$status" >> "$work/scenarios.tsv"
if ! expect_compile_rejection cjc --error-count-limit all --output-type=staticlib --import-path="$modules" \
    "$root/tests/consumer/negative/rooted_file_surface.cj" -o "$work/rooted-file-surface.a" \
    > "$work/rooted-file-surface-negative.log" 2>&1; then
    status=fail
else
    status=pass
    for member in write seek; do
        [[ $(grep -Fc "'$member' is not a member of class 'ProviderReadOnlyFile'" \
            "$work/rooted-file-surface-negative.log") == 1 ]] || status=fail
    done
    [[ $(grep -Fc "'OpenBeneath' is not a member of enum 'OperationRequest'" \
        "$work/rooted-file-surface-negative.log") == 1 ]] || status=fail
fi
[[ $status == pass ]] || failed=1
printf 'rooted-file-surface-negative\t%s\trooted-file-surface-negative.log\n' "$status" >> "$work/scenarios.tsv"
# The public API exposes neither probe hooks nor result-storage injection;
# refusal behavior is exercised through a core-only test constructor.
if ! expect_compile_rejection cjc --output-type=staticlib --import-path="$modules" \
    "$root/tests/consumer/negative/probe_surface.cj" -o "$work/probe-surface.a" > "$work/probe-surface.log" 2>&1; then
    status=fail
elif [[ $(grep -c "undeclared type name 'EngineProbes'" "$work/probe-surface.log") == 1 ]] &&
    [[ $(grep -c "undeclared type name 'CompletionStorage'" "$work/probe-surface.log") == 1 ]] &&
    [[ $(grep -c "extra argument given for parameter list" "$work/probe-surface.log") == 4 ]]; then
    status=pass
else
    status=fail
fi
[[ $status == pass ]] || failed=1
printf 'probe-surface\t%s\tprobe-surface.log\n' "$status" >> "$work/scenarios.tsv"
cat "$work/scenarios.tsv"
matrix_status=0
python3 "$root/scripts/matrix.py" "$work" || matrix_status=$?
if ((failed)); then
    exit "$failed"
fi
if ((matrix_status == 0)); then
    (
        cd "$work"
        python3 "$root/scripts/release_inputs.py" log-manifest daily "$work"
        python3 "$root/scripts/release_inputs.py" replay-inputs daily > replay-inputs.paths
        mapfile -t replay_inputs < replay-inputs.paths
        sha256sum sources.sha256 scenarios.tsv matrix.tsv events.sha256 sdk.txt platform.txt cjpm.txt cc.txt \
            "${replay_inputs[@]}" > daily-pass.sha256
    )
fi
exit "$matrix_status"
