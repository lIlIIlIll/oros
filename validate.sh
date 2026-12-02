#!/usr/bin/env bash
set -euo pipefail
ulimit -c 0

root=$(cd -- "$(dirname -- "$0")" && pwd)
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
if ! grep -Fxq 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' "$work/sdk.txt" ||
    ! grep -Fxq 'Target: x86_64-unknown-linux-gnu' "$work/sdk.txt" ||
    ! grep -Fxq 'Linux x86_64' "$work/platform.txt"; then
    printf 'Daily evidence requires the pinned Linux x86_64 SDK\n' >&2
    exit 2
fi
cc --version | sed -n '1p' > "$work/cc.txt"

mkdir -- "$work/source"
(
    cd "$root"
    mapfile -d '' -t files < <(find core linux consumer examples/pipe -type f ! -path '*/target/*' \
        \( -name '*.cj' -o -name '*.c' -o -name '*.h' -o -name cjpm.toml \) -print0 | sort -z)
    files=(validate.sh matrix.py release_inputs.py verify_delivery.py linux/src/cfg.toml "${files[@]}")
    sha256sum "${files[@]}" > "$work/sources.sha256"
    cp --parents -- "${files[@]}" "$work/source"
    cd "$work/source"
    sha256sum -c "$work/sources.sha256"
) > "$work/source-check.log"
root="$work/source"
(
    cd "$root/core"
    cjpm test --target-dir "$work/core-test-target" --timeout-each=15s --no-progress
) > "$work/core-tests.log" 2>&1 || { grep -E -A7 '^error:|^Error:|\[ FAILED \]' "$work/core-tests.log" >&2; exit 1; }

# Syscall and completion-delivery faults are injected only in the consumer archive.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -fdebug-prefix-map="$root"=. -DOL_TEST_PROBES \
    -Dpread=ol_probe_pread -Dpwrite=ol_probe_pwrite -Dclose=ol_probe_close \
    -Dol_engine_take=ol_engine_take_uninstrumented -Dol_request_new=ol_request_new_uninstrumented \
    -c "$root/linux/native/ol_native.c" -o "$work/native/ol_native.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -c "$root/consumer/native/scope_probe.c" -o "$work/native/scope_probe.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -c "$root/consumer/native/p1_probe.c" -o "$work/native/p1_probe.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES \
    -c "$root/consumer/native/matrix_probe.c" -o "$work/native/matrix_probe.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES \
    -c "$root/consumer/native/ne12_probe.c" -o "$work/native/ne12_probe.o"
# Instrumented: the TCP fixture helpers exist only in this archive.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -fdebug-prefix-map="$root"=. \
    -c "$root/linux/native/ol_stream.c" -o "$work/native/ol_stream.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -fdebug-prefix-map="$root"=. \
    -Dwaitpid=ol_test_gate_waitpid -Dwaitid=ol_test_gate_waitid -c "$root/linux/native/ol_process.c" -o "$work/native/ol_process.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -fdebug-prefix-map="$root"=. \
    -c "$root/consumer/native/process_wait_gate.c" -o "$work/native/process_wait_gate.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -fdebug-prefix-map="$root"=. \
    -Drecvmsg=ol_test_net_recvmsg -c "$root/linux/native/ol_network.c" -o "$work/native/ol_network.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread \
    -c "$root/consumer/native/net_receive_error.c" -o "$work/native/net_receive_error.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -fdebug-prefix-map="$root"=. \
    -c "$root/linux/native/ol_resolver.c" -o "$work/native/ol_resolver.o"
ar rcs "$work/native/liboros_linux_native.a" "$work/native/ol_stream.o" "$work/native/ol_native.o" "$work/native/ol_process.o" \
    "$work/native/ol_network.o" "$work/native/ol_resolver.o" "$work/native/process_wait_gate.o" \
    "$work/native/scope_probe.o" "$work/native/p1_probe.o" "$work/native/matrix_probe.o" \
    "$work/native/ne12_probe.o" "$work/native/net_receive_error.o"

# Only the qualification build swaps the host's no-op probe policy. Keep the
# verified source snapshot intact so both sides of the overlay are reviewable.
mkdir -- "$work/qualification"
cp -a -- "$root/core" "$root/linux" "$root/consumer" "$work/qualification/"
python3 "$root/release_inputs.py" overlays > "$work/qualification-overlays.tsv"
while IFS=: read -r source target; do
    cp -- "$root/$source" "$work/qualification/$target"
done < "$work/qualification-overlays.tsv"
(
    cd "$work/qualification/consumer"
    cjpm build --target-dir "$work/target"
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
        "$root/consumer/negative/$fixture.cj" -o "$work/$fixture.a" \
        >> "$work/network-qualification-positive.log" 2>&1
done
printf 'PASS network qualification calls\n' >> "$work/network-qualification-positive.log"

cc -std=c17 -O2 -g -Wall -Wextra -Werror -fdebug-prefix-map="$root"=. \
    "$root/consumer/native/process_child.c" -o "$work/process-child"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -fdebug-prefix-map="$root"=. \
    "$root/consumer/native/process_observer_child.c" -o "$work/process-observer-child"

printf 'scenario\tstatus\tlog\n' > "$work/scenarios.tsv"
printf 'core-lifecycle-tests\tpass\tcore-tests.log\n' >> "$work/scenarios.tsv"
failed=0
for name in async-memory async-composition async-buffers async-tools async-text \
    net-loopback net-public-clock net-public-close net-public-delivery net-close-staged net-settlement net-retiring-credit net-cleanup \
    net-shutdown-fence net-completion-fault net-decided-errno net-delivery-witness \
    net-registry-witness net-registry-staging-refusal net-hint-read-error net-final-hint \
    process-argument-boundaries process-capture-progress process-six-lanes process-single-session \
    process-literal process-backpressure process-late-eof process-admission process-attach-rollback process-capture-fault \
    process-commit-stop process-capture-budget process-close-ownership process-inherited-shutdown process-stream-fault \
    process-fault-sigpipe process-observers process-exit-windows process-wait-fence \
    resolver-notify-fault \
    smoke stop-order unscoped credit-before-copy upstream scope-exit late-success failure-progress \
    foreign-unscoped three-observers delegated-seek timer-quiet \
    stop-seek close-results close-upgrade shared-slot shutdown-full credit-after-ack invalid-retired invalid-count \
    unsubscribe observer-isolation merged-wake disconnect bad-auth capabilities shutdown-final initial-position \
    escaped-invoke escaped-invoke-withheld \
    hm-m13-stale hm-m14-attach hm-m14-engine hm-attach-inflight hm-close-stop hm-call-context hm-suspendability hm-m20-dispatch hm-m6-admission ne12-init m18 m26 m33 \
    nm-m1-stop-order nm-m2-credit-control nm-m5-wake-merge nm-m6-notify nm-m7-final-join nm-m8-seek \
    nm-m19-close-credit nm-m23-alloc-fail nm-m24-wake-failure nm-m28-stale-record nm-m31-zero-syscall nm-m36-byte-peak \
    p1-eintr p1-close-eio p1-authority stop-kind-order m11-seal m36-reissue \
    stream-bind stream-mixed-bytes stream-mixed-credit stream-mixed-slack stream-mixed-bind stream-mixed-exit \
    stream-native-budget stream-mixed-isolation stream-mixed-init stream-exit-standalone stream-mixed-file-wake \
    stream-mixed-stream-wake stream-mixed-bind-rollback \
    stream-admission stream-allocation stream-unknown-progress stream-notify-disconnect \
    stream-cause-partial stream-cause-reset stream-cause-stop-wake \
    stream-permit-tcp stream-permit-pipe stream-read-interrupt stream-write-retries \
    stream-exhausted-shutdown \
    stream-read-eof stream-read-eof-pipe stream-read-stop stream-copy-records stream-write-progress stream-write-stop-partial \
    stream-clock-tcp stream-clock-pipe \
    stream-write-zero stream-write-backpressure-error stream-half-close stream-half-stop stream-close-join \
    stream-close-errors stream-half-failure stream-half-compete \
    stream-close-reserve stream-pipe-reserved-close stream-terminal-registration-failure stream-terminal-worker-rollback \
    stream-terminal-scope-registration-failure stream-re-admit stream-successors \
    stream-dropped-tcp stream-dropped-pipe stream-observers stream-independent-reads \
    fs-open fs-share fs-progress fs-close p2-async-refusal p2-await-context p2-seek-range p2-write-progress \
    sync-buffered-reader sync-buffered-writer sync-reader-combinators sync-memory-zero-capacity; do
    printf 'AAAAAAA' > "$work/fixtures/a"
    printf 'BBBBBBB' > "$work/fixtures/b"
    if [[ "$name" == initial-position ]]; then printf '0123456abcD' > "$work/fixtures/a"; fi
    if [[ "$name" == delegated-seek ]]; then printf '0123456' > "$work/fixtures/a"; fi
    if [[ "$name" == nm-m28-stale-record ]]; then printf 'abcdZZZ' > "$work/fixtures/a"; fi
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
    elif timeout 15s "$consumer" "$name" "$work/fixtures/a" "$work/fixtures/b" > "$work/$name.log" 2>&1; then
        :
    else
        status="fail:$?"
    fi
    [[ $status == pass ]] || failed=1
    printf '%s\t%s\t%s.log\n' "$name" "$status" "$name" >> "$work/scenarios.tsv"
done

# Production omits the legacy file controls; their qualification build must
# still exercise real requests, transfer counts, notifications and retirement.
cc -std=c17 -O2 -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES \
    "$root/consumer/native/file_probe_surface.c" -L "$work/native" -loros_linux_native -o "$work/file-probe-surface"
printf 'AAAAAAA' > "$work/fixtures/file-probe-surface"
status=pass
timeout -k 2s 15s "$work/file-probe-surface" "$work/fixtures/file-probe-surface" \
    > "$work/file-probe-surface.log" 2>&1 || status="fail:$?"
for event in 'request gate: real bytes were read' 'inject: the real transferred count is preserved' \
    'synthesise: the phantom record reaches the dispatcher' 'alloc: the following request allocates normally' \
    'command wake: the record is still delivered' 'engine gate: the empty-check window was hit' \
    'wake: the break is fatal' 'engine is released'; do
    grep -Fxq "ok   $event" "$work/file-probe-surface.log" || status=fail
done
[[ $status == pass ]] || failed=1
printf 'file-probe-surface\t%s\tfile-probe-surface.log\n' "$status" >> "$work/scenarios.tsv"

# Hold the downstream spawn at the real upstream full-pipe observation.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/linux/native" -fdebug-prefix-map="$root"=. \
    "$root/consumer/native/process_probe.c" -L "$work/native" -loros_linux_native \
    -Wl,--wrap=posix_spawn -Wl,--wrap=waitpid -Wl,--wrap=free -o "$work/process-probe"
status=pass
timeout -k 2s 15s "$work/process-probe" "$work/process-child" "$work/fixtures/process-marker" \
    > "$work/process-native.log" 2>&1 || status="fail:$?"
if [[ $status == pass ]] && ! grep -Fxq 'PROCESS PROBE PASS' "$work/process-native.log"; then status=fail; fi
[[ $status == pass ]] || failed=1
printf 'process-native\t%s\tprocess-native.log\n' "$status" >> "$work/scenarios.tsv"

cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/linux/native" -fdebug-prefix-map="$root"=. \
    "$root/consumer/native/process_wait_probe.c" -L "$work/native" -loros_linux_native -o "$work/process-wait-probe"
status=pass
timeout -k 2s 15s "$work/process-wait-probe" "$work/process-child" > "$work/process-wait.log" 2>&1 || status="fail:$?"
grep -Fxq 'PROCESS WAIT PROBE PASS' "$work/process-wait.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'process-wait\t%s\tprocess-wait.log\n' "$status" >> "$work/scenarios.tsv"

wraps=(pthread_mutex_init pthread_mutex_destroy pthread_cond_init pthread_cond_destroy pthread_create pthread_join
    pthread_cond_wait pthread_cond_broadcast pthread_sigmask posix_spawn_file_actions_init)
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/linux/native" \
    "$root/consumer/native/process_retirement_probe.c" -L "$work/native" -loros_linux_native \
    "${wraps[@]/#/-Wl,--wrap=}" -o "$work/process-retirement-probe"
status=pass
for mode in slot-mutex slot-cond slot-thread final-plan stop-first error-first mask-error; do
    timeout -k 2s 8s "$work/process-retirement-probe" "$mode" >> "$work/process-retirement.log" 2>&1 || status="fail:$?"
done
[[ $status == pass ]] || failed=1
printf 'process-retirement\t%s\tprocess-retirement.log\n' "$status" >> "$work/scenarios.tsv"

cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -I"$root/linux/native" -fdebug-prefix-map="$root"=. \
    "$root/consumer/native/process_inheritance.c" -L "$work/native" -loros_linux_native -o "$work/process-inheritance"
status=pass
timeout -k 2s 20s "$work/process-inheritance" > "$work/process-inheritance.log" 2>&1 || status="fail:$?"
for mode in open closed; do
    grep -Fxq "inherit-supervisor mode=$mode scenario=ok exit=0" "$work/process-inheritance.log" || status=fail
done
[[ $status == pass ]] || failed=1
printf 'process-inheritance\t%s\tprocess-inheritance.log\n' "$status" >> "$work/scenarios.tsv"

cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/linux/native" -fdebug-prefix-map="$root"=. \
    "$root/consumer/native/network_probe.c" -L "$work/native" -loros_linux_native -o "$work/network-probe"
status=pass
timeout -k 2s 35s "$work/network-probe" > "$work/network-kernel.log" 2>&1 || status="fail:$?"
if [[ $status == pass ]] && ! grep -Eq '^NETWORK PROBE PASS checks=[1-9][0-9]* failures=0$' "$work/network-kernel.log"; then status=fail; fi
[[ $status == pass ]] || failed=1
printf 'network-kernel\t%s\tnetwork-kernel.log\n' "$status" >> "$work/scenarios.tsv"

cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/linux/native" -fdebug-prefix-map="$root"=. \
    "$root/consumer/native/resolver_probe.c" -L "$work/native" -loros_linux_native -o "$work/resolver-probe"
status=pass
timeout -k 2s 15s "$work/resolver-probe" > "$work/resolver-kernel.log" 2>&1 || status="fail:$?"
grep -Eq '^RESOLVER PROBE PASS checks=[1-9][0-9]* failures=0$' "$work/resolver-kernel.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'resolver-kernel\t%s\tresolver-kernel.log\n' "$status" >> "$work/scenarios.tsv"

# Exercise the managed pipe as an independent consumer without the native archive.
(
    unset LIBRARY_PATH OROS_NATIVE_DIR
    cd "$root/examples/pipe"
    cjpm build --target-dir "$work/managed-pipe-target"
) > "$work/managed-pipe-build.log" 2>&1 || { cat "$work/managed-pipe-build.log" >&2; exit 1; }
status=pass
timeout 15s "$work/managed-pipe-target/release/bin/main" > "$work/managed-pipe.log" 2>&1 || status="fail:$?"
if [[ $status == pass ]] && ! grep -Fxq 'PASS pipe' "$work/managed-pipe.log"; then status=fail; fi
[[ $status == pass ]] || failed=1
printf 'managed-pipe\t%s\tmanaged-pipe.log\n' "$status" >> "$work/scenarios.tsv"

# Stream lane: the exported read/write/half-close/close paths under a real
# socketpair, driven directly so the poll thread is observable.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/linux/native" \
    "$root/consumer/native/stream_probe.c" -L "$work/native" -loros_linux_native -lpthread \
    -o "$work/stream-probe" > "$work/stream-probe-build.log" 2>&1 || { cat "$work/stream-probe-build.log" >&2; exit 1; }
status=pass
timeout 60s "$work/stream-probe" > "$work/stream-lane.log" 2>&1 || status="fail:$?"
grep -qx 'PROBE PASS' "$work/stream-lane.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'stream-lane\t%s\tstream-lane.log\n' "$status" >> "$work/scenarios.tsv"

# Real TCP on loopback: the paths that exist only on a connected socket
# (half-close over the wire, EPIPE instead of SIGPIPE, reset handling).
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/linux/native" \
    "$root/consumer/native/tcp_probe.c" -L "$work/native" -loros_linux_native -lpthread \
    -o "$work/tcp-probe" > "$work/tcp-probe-build.log" 2>&1 || { cat "$work/tcp-probe-build.log" >&2; exit 1; }
status=pass
timeout 60s "$work/tcp-probe" > "$work/tcp-lane.log" 2>&1 || status="fail:$?"
grep -qx 'TCP PROBE PASS' "$work/tcp-lane.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'tcp-lane\t%s\ttcp-lane.log\n' "$status" >> "$work/scenarios.tsv"

# OS pipe: the two one-way stream profiles, a partial write larger than
# PIPE_BUF, and EOF only after the last write end closes.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/linux/native" \
    "$root/consumer/native/pipe_probe.c" -L "$work/native" -loros_linux_native -lpthread \
    -o "$work/pipe-probe" > "$work/pipe-probe-build.log" 2>&1 || { cat "$work/pipe-probe-build.log" >&2; exit 1; }
status=pass
timeout 60s "$work/pipe-probe" > "$work/pipe-lane.log" 2>&1 || status="fail:$?"
grep -qx 'PIPE PROBE PASS' "$work/pipe-lane.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'pipe-lane\t%s\tpipe-lane.log\n' "$status" >> "$work/scenarios.tsv"

# Notification failure: a broken wake channel must cost one round, not a record,
# and must not terminate the process (the wake runs on the caller's thread).
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/linux/native" \
    "$root/consumer/native/notify_probe.c" -L "$work/native" -loros_linux_native -lpthread \
    -o "$work/notify-probe" > "$work/notify-probe-build.log" 2>&1 || { cat "$work/notify-probe-build.log" >&2; exit 1; }
status=pass
timeout 60s "$work/notify-probe" > "$work/notify-lane.log" 2>&1 || status="fail:$?"
grep -qx 'NOTIFY PROBE PASS' "$work/notify-lane.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'notify-lane\t%s\tnotify-lane.log\n' "$status" >> "$work/scenarios.tsv"

# Exit handshake: quiescent < joined < destroyable, each observed separately.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -DOL_TEST_PROBES -I"$root/linux/native" \
    "$root/consumer/native/exit_probe.c" -L "$work/native" -loros_linux_native -lpthread \
    -o "$work/exit-probe" > "$work/exit-probe-build.log" 2>&1 || { cat "$work/exit-probe-build.log" >&2; exit 1; }
status=pass
timeout 60s "$work/exit-probe" > "$work/exit-lane.log" 2>&1 || status="fail:$?"
grep -qx 'EXIT PROBE PASS checks=30 failures=0 quiescent=1 joined=1 destroyable=1' "$work/exit-lane.log" || status=fail
[[ $status == pass ]] || failed=1
printf 'exit-lane\t%s\texit-lane.log\n' "$status" >> "$work/scenarios.tsv"

if grep -q $'^foreign-unscoped\tfail:139\t' "$work/scenarios.tsv"; then
    cjc "$root/consumer/native/foreign_min.cj" -L "$work/native" -loros_linux_native -lpthread \
        -o "$work/foreign-min" > "$work/foreign-min-build.log" 2>&1
    foreign_status=0
    timeout 15s "$work/foreign-min" > "$work/foreign-min.log" 2>&1 || foreign_status=$?
    printf '%s\n' "$foreign_status" > "$work/foreign-min.status"
fi
modules="$work/target/release"
if cjc --error-count-limit all --output-type=staticlib --import-path="$modules" \
    "$root/consumer/negative/pipe_factory_clock.cj" -o "$work/pipe-factory-clock.a" \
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

if cjc --output-type=staticlib --import-path="$modules" \
    "$root/consumer/negative/budget.cj" -o "$work/budget-negative.a" > "$work/budget-negative.log" 2>&1; then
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
if cjc --error-count-limit all --output-type=staticlib --import-path="$modules" \
    "$root/consumer/negative/stream_surface.cj" -o "$work/stream-surface-negative.a" \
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
# The public API exposes neither probe hooks nor result-storage injection;
# refusal behavior is exercised through a core-only test constructor.
if cjc --output-type=staticlib --import-path="$modules" \
    "$root/consumer/negative/probe_surface.cj" -o "$work/probe-surface.a" > "$work/probe-surface.log" 2>&1; then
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
python3 "$root/matrix.py" "$work" || matrix_status=$?
if ((failed)); then
    exit "$failed"
fi
if ((matrix_status == 0)); then
    (
        cd "$work"
        python3 "$root/release_inputs.py" log-manifest daily "$work"
        sha256sum sources.sha256 scenarios.tsv matrix.tsv events.sha256 sdk.txt platform.txt cjpm.txt cc.txt > daily-pass.sha256
    )
fi
exit "$matrix_status"
