"""Map runtime logs to the reviewed matrix without promoting partial cases."""
import csv
import re
import sys
from pathlib import Path

ANSI_ESCAPE = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')

root = Path(sys.argv[1])
with (root / 'scenarios.tsv').open() as source:
    runs = {row['scenario']: row for row in csv.DictReader(source, delimiter='\t')}

cases = {
    1: ('pass', 'nm-m1-stop-order p1-eintr', 'Both facades preserve claim/stop ordering. An interrupted read or write retries only when stop has not won.'),
    2: ('pass', 'nm-m2-credit-control', 'Cancel, close and engine stop compete with the sole ordinary completion held.'),
    3: ('pass', 'late-success', 'Delayed managed drain preserves destination; one verified prefix copy.'),
    4: ('pass', 'failure-progress', 'One real pwrite followed by injected terminal EIO with transferred=2.'),
    5: ('pass', 'nm-m5-wake-merge', 'Two completion records merge; a producer runs on both sides of the disarm fence.'),
    6: ('pass', 'nm-m6-notify hm-m6-admission bad-auth disconnect ne12-init', 'Deferred wake, faulted native and managed admission, admitted completion, and failed startup authentication.'),
    7: ('pass', 'shutdown-full nm-m7-final-join', 'Late I/O gates retirement, then host binding cleanup is visible before final native join consumption.'),
    8: ('pass', 'nm-m8-seek delegated-seek p2-seek-range', 'Both facades exercise seek arbitration and preserve the cursor on range errors; an external wrapper retains and commits the lower result.'),
    9: ('pass', 'unsubscribe timer-quiet nm-m1-stop-order nm-m28-stale-record', 'Unclaimed delivery is suppressed, entered callbacks hold result and credit until quiet, and old-generation records do not affect the current request.'),
    10: ('pass', 'unscoped foreign-unscoped p2-await-context', 'Plain spawn and real pthread callbacks are rejected at file entry and pending await; completed results remain observable without a scope.'),
    11: ('pass', 'm11-seal', 'One file read: three pre-seal observers including cancelled B, a fourth inside the seal window, all four resume after authority return; only B sees cancellation at its next I/O.'),
    12: ('pass', 'smoke capabilities', 'Independent package binds actual files; a missing capability set is rejected before attach.'),
    13: ('pass', 'invalid-retired hm-m13-stale hm-call-context hm-suspendability', 'Host rejects a stale sequence and retired=false, then accepts the current truthful result without changing the old one.'),
    14: ('pass', 'budget-negative hm-m14-attach hm-m14-engine hm-attach-inflight hm-close-stop', 'Independent consumer cannot fabricate/admit before attach; duplicate attach is rejected and original host remains usable.'),
    15: ('pass', 'smoke', 'At write lands at offset 1 and preserves shared cursor.'),
    16: ('pass', 'smoke', 'Seek=5, length=7, close Unit; native counts zero.'),
    17: ('pass', 'invalid-count p2-write-progress', 'Host rejects count mismatches and zero-progress nonempty writes while accepting zero-progress read EOF and truthful failures.'),
    18: ('pass', 'm18', 'Conformance trajectory identifies a misdeclared At read via returned bytes and moved cursor, without a Busy fallback.'),
    19: ('pass', 'nm-m19-close-credit', 'A held business result and B close are concurrently observable with separate credit.'),
    20: ('pass', 'shutdown-full hm-m20-dispatch core-lifecycle-tests', 'File M20: the dispatched worker and the admitted-before-invoke request settle through the original file binding before close/detach.'),
    21: ('pass', 'budget-negative', 'Independent compiler rejects altering nativeBytes, provider-side admit, and forging an AdmittedRequest.'),
    22: ('pass', 'credit-before-copy', 'A held result prevents a second binding from dispatching; B succeeds after release.'),
    23: ('pass', 'nm-m23-alloc-fail p1-authority core-lifecycle-tests', 'Each native ENOMEM arms result-reservation refusal before that same request publishes. A new empty read is refused while both facades observe the original allocation failure through the reserved result.'),
    24: ('pass', 'nm-m24-wake-failure', 'Failed command wake after enqueue leaves the queue responsible; exactly one Cancelled(2) retains the wake diagnostic and real write.'),
    25: ('pass', 'escaped-invoke escaped-invoke-withheld', 'A taken record is settled once after release. With delivery withheld, the owner scope, host/native quota and shutdown stay pending through the observed watchdog window.'),
    26: ('pass', 'm26', 'The public buffered wrapper releases once and rethrows the original program exception after drain I/O; drain program error also releases.'),
    27: ('pass', 'smoke', 'Nonzero write slice has one two-byte copy and peer file shows expected prefix.'),
    28: ('pass', 'stop-order nm-m28-stale-record', 'Cancelled valid prefix is copied once; stale and replayed native records do not touch the new destination.'),
    29: ('pass', 'shared-slot', 'The host records same-slot refusal with spare credit and bytes; the provider sees no competing request. Descriptor identities distinguish both bound releases from the unbound rollback release.'),
    30: ('pass', 'credit-before-copy', 'B rejected by shared bytes with two completion slots until ack and retirement.'),
    31: ('pass', 'nm-m31-zero-syscall timer-quiet p2-async-refusal', 'Pre-stopped Async requests return completed operations without dispatch. Queued stops prevent syscalls and their registrations quiet before publication.'),
    32: ('pass', 'initial-position', 'Import cursor 7, read 2 and fail with 1; At keeps position 10 and neither query emits seek or flush.'),
    33: ('pass', 'm33 p1-close-eio', 'Both facades preserve close/abort results. Normal, pre-cancelled and expired close preserve release EIO in cause order; each resource is released once.'),
    34: ('pass', 'scope-exit observer-isolation', 'CJThread identity and scope survive recorded TID changes; both exit paths wait for the valid read prefix; B-only cancellation leaves A alone.'),
    35: ('pass', 'late-success', 'Late cancellation after native success does not change values; copy/syscall count verified.'),
    36: ('pass', 'nm-m36-byte-peak m36-reissue', 'The original await is still pending at ack and seal with the bytes held. Both facades immediately reuse one credit for consecutive short file reads and writes.'),
}
assert set(cases) == set(range(1, 37))


def count(run, pattern):
    text = ANSI_ESCAPE.sub('', (root / runs[run]['log']).read_text())
    return len(re.findall(pattern, text, re.MULTILINE))


def p1_authority_ok():
    """Each facade destroys its own unsubmitted preparation before observing it."""
    text = ANSI_ESCAPE.sub('', (root / runs['p1-authority']['log']).read_text())
    cursor = 0
    for pattern in (r'^\[ol\] unsubmitted request destroyed key=1 bytes=1$',
                    r'^\[p1\] authority observed-original facade=async key=1$',
                    r'^\[ol\] unsubmitted request destroyed key=2 bytes=1$',
                    r'^\[p1\] authority observed-original facade=direct key=2$'):
        matches = list(re.finditer(pattern, text, re.MULTILINE))
        if len(matches) != 1 or matches[0].start() < cursor:
            return False
        cursor = matches[0].end()
    return True


def exact_order(run, patterns):
    return exact_event_order((root / runs[run]['log']).read_text(), patterns)


def exact_event_order(text, patterns):
    text = ANSI_ESCAPE.sub('', text)
    cursor = 0
    for pattern in patterns:
        matches = list(re.finditer(pattern, text, re.MULTILINE))
        if len(matches) != 1 or matches[0].start() < cursor:
            return False
        cursor = matches[0].end()
    return True


def stream_clock_trace_ok(run):
    return (exact_order(run, [
        r'^\[clock\] scheduled id=1$',
        r'^\[clock\] due id=1$',
        r'^\[clock\] quiet id=1$',
        r'^\[clock\] scheduled id=2$',
        r'^\[clock\] quiet id=2$',
        r'^\[stream\] clock '
    ]) and count(run, r'^\[clock\] due id=2$') == 0)


MIXED_KINDS = (('tcp', 2), ('pipe', 1))
MIXED_HOLDERS = (('file', 8192, 4096, 'ol', 'olstream'), ('stream', 4096, 8192, 'olstream', 'ol'))
NATIVE_SUBMIT = r'^\[(?:ol|olstream)\] submit .*$'
MIXED_READ = r'^\[(ol)\] submit key=\d+ op=2 control=0$|^\[(olstream)\] submit key=\d+ op=1$'


def mixed_binding_trace_ok(run):
    text = (root / runs[run]['log']).read_text()
    cursor = 0
    for resource, _ in MIXED_KINDS:
        start = text.find(f'\n[stream] mixed-bind-round begin {resource}\n', cursor)
        end = text.find(f'\n[stream] mixed-bind-round end {resource}\n', cursor)
        if not cursor <= start < end:
            return False
        round_log = text[start:end]
        marker = re.search(rf'^\[stream\] mixed-bind-refusal begin {resource} fd=(\d+)$', round_log, re.MULTILINE)
        file = re.search(r'^\[ol\] file open fd=(\d+) pos=0$', round_log, re.MULTILINE)
        if not marker or not file:
            return False
        fd, file_fd = marker[1], file[1]
        refusal_end = round_log.find(f'\n[stream] mixed-bind-refusal end {resource} fd={fd}\n', marker.end())
        result = round_log.find(f'\n[stream] mixed-bind {resource} fd={fd} ', refusal_end)
        if not 0 <= refusal_end < result or fd == file_fd:
            return False
        native = (r'^(\[ol\] (?:file open |bound file released |submit ).*'
                  r'|\[olstream\] (?:endpoint |submit |read fd=).*)$')
        if re.findall(native, round_log[:marker.start()], re.MULTILINE) != [f'[ol] file open fd={file_fd} pos=0']:
            return False
        if re.search(native, round_log[marker.end():refusal_end], re.MULTILINE):
            return False
        events = re.findall(native, round_log[refusal_end:result], re.MULTILINE)
        if events != ['[ol] submit key=1 op=11 control=1',
                      f'[ol] bound file released fd={file_fd}',
                      f'[olstream] endpoint prepared fd={fd}',
                      '[olstream] submit key=2 op=1', f'[olstream] read fd={fd} key=2 bytes=1',
                      '[olstream] submit key=3 op=4', f'[olstream] endpoint close fd={fd} status=0']:
            return False
        if re.search(native, round_log[result:], re.MULTILINE):
            return False
        cursor = end + 1
    return True


def mixed_budget_trace_ok(run):
    text = (root / runs[run]['log']).read_text()
    def reads(segment):
        return [a or b for a, b in re.findall(MIXED_READ, segment, re.MULTILINE)]
    if len(reads(text)) != 8:
        return False
    byte_gate = run == 'stream-mixed-bytes'
    limit, free_credits, reason = (8192, 1, 'bytes') if byte_gate else (16384, 0, 'credit')
    cursor = 0
    for resource, _ in MIXED_KINDS:
        for first, held, needed, holder, peer in MIXED_HOLDERS:
            tag = f'{resource} first={first}'
            expected = f'{reason} free-credits={free_credits} free-bytes={limit - held} needed={needed}'
            for phase, wanted in (('live', [holder]), ('sealed', [])):
                begin = text.find(f'\n[stream] mixed-refusal begin {tag} phase={phase}\n', cursor)
                end = text.find(f'\n[stream] mixed-refusal end {tag} phase={phase} ', cursor)
                if not cursor <= begin < end or reads(text[cursor:begin]) != wanted:
                    return False
                window = text[begin:end]
                if (re.search(NATIVE_SUBMIT, window, re.MULTILINE)
                        or re.findall(r'^\[qualification\] host refusal=(.*)$', window, re.MULTILINE) != [expected]):
                    return False
                cursor = end + 1
            result = text.find(f'\n[stream] mixed-ledger {tag} ', cursor)
            if result < cursor or reads(text[cursor:result]) != [peer]:
                return False
            cursor = result + 1
    return True


FILE_ENGINE_NEW = r'^\[ol\] engine new capacity=\d+ quota=\d+ port=\d+$'
FILE_ENGINE_STOP = r'^\[ol\] engine stop$'
FILE_ENGINE_FREED = r'^\[ol\] engine freed$'
STREAM_ENGINE_JOINED = r'^\[olstream\] engine joined$'
STREAM_ENGINE_DESTROYED = r'^\[olstream\] engine destroyed$'
STREAM_EXIT_CONFIRMATION = (
    STREAM_ENGINE_JOINED,
    r'^\[olstream\] exit confirmation acknowledged$',
    r'^\[olstream\] exit control retired$',
)


def file_exit_confirmation(cause):
    return (
        r'^\[ol\] file engine quiescent$',
        rf'^\[ol\] file engine joined cause={cause}$',
        r'^\[ol\] file exit acknowledged$',
        r'^\[ol\] file exit control retired$',
    )


def mixed_exit_trace_ok(run):
    text = (root / runs[run]['log']).read_text()
    cursor = 0
    for resource, kernel in MIXED_KINDS:
        start = text.find(f'\n[stream] mixed-exit {resource} kernel={kernel} live=2,12288\n', cursor)
        end = text.find(f'\n[stream] mixed-exit {resource} combined-stopped=true returned=2\n', cursor)
        if not cursor <= start < end:
            return False
        window = text[start:end]
        host_stopped = (rf'^\[stream\] mixed-exit {resource} '
                        r'host-stopped=true entered=2 returned=0 reads=Closed\(0\),Closed\(0\)$')
        if not exact_event_order(window, [
                host_stopped, *file_exit_confirmation(0),
                rf'^\[stream\] mixed-exit {resource} file-joined=true returned=0$',
                FILE_ENGINE_FREED, *STREAM_EXIT_CONFIRMATION,
                rf'^\[stream\] mixed-exit {resource} stream-stage=3 returned=0$',
                STREAM_ENGINE_DESTROYED,
        ]) or not exact_event_order(window, [host_stopped, FILE_ENGINE_STOP, FILE_ENGINE_FREED]):
            return False
        for caller in ('first', 'second'):
            if not exact_event_order(window, [STREAM_ENGINE_DESTROYED,
                    rf'^\[stream\] mixed-exit {resource} returned={caller}$']):
                return False

        # A separate real pair exercised failure after file join. Do not let
        # the earlier successful pair or the next resource supply its events.
        fault_end = text.find(f'\n[stream] mixed-exit-error {resource} kernel={kernel} '
                              'returned=2 original=same file-freed=1 stream-destroyed=1\n', end)
        if fault_end <= end or not exact_event_order(text[end:fault_end], [
                *file_exit_confirmation(0), FILE_ENGINE_FREED,
                *STREAM_EXIT_CONFIRMATION, STREAM_ENGINE_DESTROYED,
        ]):
            return False
        cursor = fault_end + 1
    return True


def mixed_startup_trace_ok(run):
    text = (root / runs[run]['log']).read_text()
    begin = text.find('[stream] mixed-init rollback begin\n')
    end = text.find('[stream] mixed-init rollback end original=true\n')
    if not 0 <= begin < end:
        return False
    interval = text[begin:end]
    wake = re.findall(r'^\[olstream\] engine poll started wake-read=(\d+) wake-write=(\d+)$', interval, re.MULTILINE)
    retired = re.findall(r'^\[olstream\] wake retired read=(\d+) open=0 write=(\d+) open=0$', interval, re.MULTILINE)
    if len(wake) != 1 or retired != wake or wake[0][0] == wake[0][1]:
        return False
    if not exact_event_order(interval, [
            FILE_ENGINE_NEW, r'^\[qualification\] file driver authenticated$',
            r'^\[olstream\] engine poll started wake-read=\d+ wake-write=\d+$',
            *STREAM_EXIT_CONFIRMATION, r'^\[olstream\] wake retired read=\d+ open=0 write=\d+ open=0$',
            STREAM_ENGINE_DESTROYED, *file_exit_confirmation(0), FILE_ENGINE_FREED,
    ]) or not exact_event_order(interval, [STREAM_ENGINE_DESTROYED, FILE_ENGINE_STOP, FILE_ENGINE_FREED]):
        return False

    begin = text.find('[stream] mixed-init file rollback begin\n', end)
    end = text.find('[stream] mixed-init file rollback end original=true\n', begin)
    if not 0 <= begin < end:
        return False
    interval = text[begin:end]
    return (exact_event_order(interval, [FILE_ENGINE_NEW, *file_exit_confirmation(0), FILE_ENGINE_FREED])
            and exact_event_order(interval, [FILE_ENGINE_NEW, FILE_ENGINE_STOP, FILE_ENGINE_FREED])
            and not re.search(r'^\[olstream\] ', interval, re.MULTILINE))


def mixed_wake_exit_trace_ok(run):
    text = (root / runs[run]['log']).read_text()
    lane = 'file' if run == 'stream-mixed-file-wake' else 'stream'
    cursor = 0
    for resource, kernel in MIXED_KINDS:
        start = text.find(f'\n[stream] mixed-{lane}-wake {resource} kernel={kernel} pending=file,stream\n', cursor)
        end = text.find(f'\n[stream] mixed-{lane}-wake {resource} no-public-shutdown=1 stopped=1 '
                        'reads=Closed(0),Closed(0)\n', cursor)
        if not cursor <= start < end or not exact_event_order(text[start:end], [
                *file_exit_confirmation(r'[1-9]\d*' if lane == 'file' else 0), FILE_ENGINE_FREED,
                *STREAM_EXIT_CONFIRMATION, STREAM_ENGINE_DESTROYED,
        ]):
            return False
        cursor = end + 1
    return True


def native_budget_trace_ok(run):
    text = (root / runs[run]['log']).read_text()
    prepared = r'^\[olstream\] request prepared key=(\d+) op=(\d+) handle=(\d+) payload=(\d+)$'
    cursor = 0
    for resource, kernel in MIXED_KINDS:
        result = re.search(rf'^\[stream\] native-budget {resource} kernel={kernel} overhead=(\d+) '
                           r'one-byte-short=refused attach-delta=0 total=(\d+) read-charge=(\d+) write-charge=(\d+) ',
                           text[cursor:], re.MULTILINE)
        if not result:
            return False
        overhead, total, read_charge, write_charge = map(int, result.groups())
        allocations = [tuple(map(int, row)) for row in
                       re.findall(prepared, text[cursor:cursor + result.start()], re.MULTILINE)]
        expected = [(1, 1, read_charge - 2, 2)]
        if kernel == 2:
            expected.append((2, 2, write_charge - 3, 2))
        if (allocations != expected or overhead + 2 != read_charge
                or write_charge != (read_charge + 1 if kernel == 2 else 0)
                or total != read_charge + write_charge):
            return False
        cursor += result.end()
    return not re.search(prepared, text[cursor:], re.MULTILINE)


def standalone_exit_trace_ok(run):
    return exact_order(run, [
        r'^\[stream\] standalone-exit tcp active-read=1$',
        r'^\[olstream\] endpoint close fd=\d+ status=0$',
        r'^\[stream\] standalone-exit native-quiescent=1 join=pending managed=responsive$',
        *STREAM_EXIT_CONFIRMATION, STREAM_ENGINE_DESTROYED,
        r'^\[stream\] standalone-exit tcp result=Closed\(0\) local-open=0 peer-open=1$',
    ])

def stream_allocation_trace_ok(run):
    return (exact_order(run, [
        r'^\[olstream\] request allocation refused key=1 op=1 errno=12$',
        r'^\[stream\] alloc native=1 original-observations=2$',
        r'^\[olstream\] request prepared key=2 op=1 handle=[1-9]\d* payload=2$',
        r'^\[olstream\] unsubmitted request destroyed key=2 op=1$',
        r'^\[stream\] alloc preparation=2 direct-original=true ledger=0,0$',
        r'^\[olstream\] submit key=3 op=1$',
        r'^\[olstream\] ack key=3 op=1$',
        r'^\[stream\] alloc retry=3 transferred=1 result=aX$',
    ]) and count(run, r'^\[olstream\] (?:submit|ack) key=[12] ') == 0)

def stream_unknown_trace_ok(run):
    text = (root / runs[run]['log']).read_text()
    result = re.search(r'^\[stream\] unknown retained=1,4096 original=pending,XXX trusted=Closed\(0\) '
                       r'bind=Closed\(0\) fd=(\d+)$', text, re.MULTILINE)
    if not result:
        return False
    fd = result[1]
    return (exact_order(run, [
        r'^\[olstream\] submit key=1 op=1$',
        r'^\[olstream\] submit key=2 op=1$',
        rf'^\[olstream\] read fd={fd} key=1 bytes=2$',
        r'^\[olstream\] untrusted read count key=1$',
        r'^\[qualification\] stream protocol fault key=1 admission=stopped$',
        r'^\[olstream\] ack key=2 op=1$',
        r'^\[stream\] unknown retained=1,4096 .*',
        r'^\[qualification\] stream shutdown caller waiting$',
        r'^\[stream\] unknown shutdown=waiting retained=1,4096 original=pending,XXX$',
        r'^\[runner\] stream-progress watchdog exit=124$',
    ]) and not re.search(
        rf'^(?:\[olstream\] (?:ack key=1 |endpoint close fd={fd} |engine (?:joined|destroyed))'
        r'|\[stream\] unknown shutdown=unexpected-exit)', text, re.MULTILINE))


def stream_notify_trace_ok(run):
    return (exact_order(run, [
        r'^\[olstream\] submit key=1 op=1$',
        r'^\[olstream\] ack key=1 op=1$',
        r'^\[olstream\] submit key=2 op=1$',
        r'^\[stream\] notify tcp=\d+ pipe=\d+ confirmed=tcp:2 pending=pipe$',
        r'^\[olstream\] notification broken errno=32$',
        r'^\[olstream\] submit key=3 op=2$',
        r'^\[olstream\] command wake failed key=3 errno=9$',
        r'^\[stream\] notify fault-latched queued=1$',
        r'^\[qualification\] stream notification fault admission=stopped$',
        r'^\[olstream\] ack key=3 op=2$',
        r'^\[olstream\] ack key=2 op=1$',
        r'^\[olstream\] engine joined$',
        r'^\[olstream\] engine destroyed$',
        r'^\[stream\] notify automatic=destroyed local=closed,closed peer=open,open$',
    ]) and count(run, r'^\[stream\] notify transferred=2 dst=abX queued-write=1 '
                      r'pipe=Closed\(0\) empty=Closed\(0\) bind=Closed\(0\)$') == 1)


def stream_close_failure_trace_ok(run):
    text = (root / runs[run]['log']).read_text()
    rounds = re.findall(r'^\[stream\] close-error begin case=(\S+) fd=(\d+)\n'
                        r'(.*?)^\[stream\] close-error end case=\1 ', text, re.MULTILINE | re.DOTALL)
    names = [name for name, _, _ in rounds]
    return names == ['healthy', 'pre-cancel', 'pre-expired', 'terminal-wake'] and all(
        re.findall(r'^\[olstream\] endpoint close fd=(\d+) status=(\d+)$', events, re.MULTILINE) == [(fd, '5')]
        and bool(re.search(r'^\[olstream\] terminal wake failed key=\d+ errno=105$', events, re.MULTILINE))
            == (name == 'terminal-wake')
        for name, fd, events in rounds)


def stream_linger_trace_ok(run):
    text = (root / runs[run]['log']).read_text()
    rounds = re.split(r'^ok   (positive|negative-setting) linger refused before fd ownership or flag mutation$\n',
                      text, flags=re.MULTILINE)
    return rounds[1::2] == ['positive', 'negative-setting'] and all(
        len(re.findall(rf'^ok   {event}$', events, re.MULTILINE)) == 1
        for events in rounds[2::2]
        for event in ('caller retained a working TCP descriptor after linger refusal',
                      'the readopted TCP send queue reached real backpressure',
                      'closed backpressured TCP without reading from the peer status=0 count=0',
                      'close released only the readopted TCP descriptor'))


def stream_half_race_trace_ok(run):
    text = (root / runs[run]['log']).read_text()
    rounds = re.findall(r'^\[stream\] half-race begin mode=(\w+) fd=(\d+)\n(.*?)'
                        r'^\[stream\] half-race end mode=\1 half-calls=0 ledger=0,0 peer=eof$',
                        text, re.MULTILINE | re.DOTALL)
    return [mode for mode, _, _ in rounds] == ['cancel', 'upgrade'] and all(
        re.findall(r'^\[olstream\] endpoint close fd=(\d+) status=(\d+)$', events, re.MULTILINE)
        == [(fd, '5' if mode == 'upgrade' else '0')]
        for mode, fd, events in rounds)


def stream_dropped_scope_trace_ok(run):
    kind = run.removeprefix('stream-dropped-')
    text = (root / runs[run]['log']).read_text()
    events = re.findall(rf'^\[stream\] dropped {kind} (.+)$', text, re.MULTILINE)
    charge = 4096 if kind == 'tcp' else 8192
    return events == [
        f'path={path} {event}' for path in ('normal', 'exception') for event in (
            f'native=2 ledger=1,{charge} dst=XXX returned=false',
            f'sealed=1 ledger=1,{charge} dst=abX returned=false',
            'returned=original ledger=0,0')
    ]


def stream_permit_trace_ok(run, retry):
    kernel = 1 if run.endswith('-pipe') else 2
    text = (root / runs[run]['log']).read_text()
    endpoint = re.search(rf'^\[stream\] permit kernel={kernel} fd=(\d+)$', text, re.MULTILINE)
    if not endpoint:
        return False
    fd = endpoint[1]
    if retry:
        return exact_order(run, [
            r'^\[olstream\] read attempt key=3 number=1$',
            rf'^\[olstream\] read would block fd={fd} key=3$',
            r'^\[stream\] permit phase=2 native=-11 host-cancel=sent$',
            r'^\[olstream\] read denied key=3 attempts=1 stop=-1$',
            r'^\[olstream\] ack key=3 op=1$',
            rf'^\[olstream\] read fd={fd} key=4 bytes=1$',
            r'^\[stream\] permit phase=2 result=Cancelled\(0\) prefix=121$',
            r'^\[olstream\] read attempt key=5 number=1$',
            rf'^\[olstream\] read would block fd={fd} key=5$',
            r'^\[stream\] permit phase=3 native=1 host-cancel=sent$',
            r'^\[olstream\] read attempt key=5 number=2$',
            rf'^\[olstream\] read fd={fd} key=5 bytes=1$',
            r'^\[olstream\] ack key=5 op=1$',
            r'^\[stream\] permit phase=3 result=Cancelled\(1\) prefix=122$',
        ]) and count(run, r'^\[olstream\] read attempt key=3 ') == 1 and count(run, r'^\[olstream\] read attempt key=5 ') == 2
    return exact_order(run, [
        r'^\[stream\] permit phase=1 native=0 host-cancel=sent$',
        r'^\[olstream\] read denied key=1 attempts=0 stop=-1$',
        r'^\[olstream\] ack key=1 op=1$',
        rf'^\[olstream\] read fd={fd} key=2 bytes=1$',
        r'^\[stream\] permit phase=1 result=Cancelled\(0\) prefix=120$',
        rf'^\[olstream\] read fd={fd} key=6 bytes=1$',
        r'^\[olstream\] ack key=6 op=1$',
        r'^\[stream\] permit late=after-ack host-cancel=sent$',
        r'^\[stream\] permit late=success transferred=1 prefix=mX$',
    ]) and count(run, r'^\[olstream\] read attempt key=1 ') == 0


def stream_eof_trace_ok(run):
    kernel = 1 if run.endswith('-pipe') else 2
    text = (root / runs[run]['log']).read_text()
    pending = re.search(rf'^\[stream\] read-eof kernel={kernel} fd=(\d+) empty=pending destination=XXX$',
                        text, re.MULTILINE)
    if not pending:
        return False
    fd = pending[1]
    return exact_order(run, [
        r'^\[olstream\] submit key=1 op=1$',
        rf'^\[olstream\] read would block fd={fd} key=1$',
        rf'^\[stream\] read-eof kernel={kernel} fd={fd} empty=pending destination=XXX$',
        rf'^\[olstream\] read fd={fd} key=1 bytes=2$',
        r'^\[olstream\] ack key=1 op=1$',
        r'^\[olstream\] submit key=2 op=1$',
        r'^\[olstream\] ack key=2 op=1$',
        rf'^\[stream\] read-eof kernel={kernel} fd={fd} prefix=2 result=abX eof=0$',
    ])



def mixed_budget_row(run, byte_limit, credit_limit, detail):
    expected = []
    for resource, kernel in MIXED_KINDS:
        for first, held, _, _, _ in MIXED_HOLDERS:
            tag = f'{resource} first={first}'
            expected.append((run, rf'^\[stream\] mixed-ledger {tag} kernel={kernel} byte-limit={byte_limit} '
                                  rf'credit-limit={credit_limit} held=1,{held} public=1 returned=0,0 peer-count=1$'))
            expected.append(('stream-mixed-slack', rf'^\[stream\] mixed-slack {tag} kernel={kernel} '
                             rf'bytes=16384 credits=2 held=1,{held} peer-before-retire=1$'))
            for phase in ('live', 'sealed'):
                expected.extend([
                    (run, rf'^\[stream\] mixed-refusal begin {tag} phase={phase}$'),
                    (run, rf'^\[stream\] mixed-refusal end {tag} phase={phase} invoke-delta=0 held=1,{held}$')
                ])
    return ([run, 'stream-mixed-slack'], expected, detail)


def m29_file_releases():
    text = (root / runs['shared-slot']['log']).read_text()
    events = re.findall(r'^\[ol\] (file open|bound file released|unbound file released) fd=(\d+)\b', text, re.MULTILINE)
    if len(events) != 8:
        return False
    a, b, live, candidate = (events[i][1] for i in (0, 1, 4, 5))
    return (a != b and live != candidate
            and events[:6] == [('file open', a), ('file open', b), ('bound file released', a),
                               ('bound file released', b), ('file open', live), ('file open', candidate)]
            and set(events[6:]) == {('bound file released', live), ('unbound file released', candidate)})


def m36_reissue_ok():
    run = 'm36-reissue'
    events = []
    for facade, offset, prefixes in (('async', 0, 'abX,cdX'), ('direct', 4, 'efX,ghX')):
        events.extend(rf'^\[ol\] syscall key=\d+ op={op} offset={at} bytes=2$'
                      for op in ('pread', 'pwrite') for at in (offset, offset + 2))
        events.append(rf'^\[scope\] m36 reissue facade={facade} reads=2,2 prefixes={prefixes} writes=2,2$')
    events.extend([r'^PASS m36-reissue$', r'^\[runner\] M36 file=ABCDEFGHij$'])
    return (exact_order(run, events)
            and count(run, r'^\[ol\] syscall key=\d+ op=(pread|pwrite) ') == 8)


def trace_ok(n):
    if n == 1:
        return (count('nm-m1-stop-order', r'^\[nm\] M1 facade=(async|direct) refused-while-stop-notification-held$') == 2
                and count('nm-m1-stop-order', r'^\[nm\] M1 refused-claims=2 syscalls-delta=0$') == 1
                and count('nm-m1-stop-order', r'^\[nm\] M1 facade=(async|direct) .*settlement=Cancelled\(2\)') == 2
                and all(count('p1-eintr', rf'^\[p1\] eintr op={op} stop={stop} attempts={attempts} position={pos}$') == 1
                        for op in ('read', 'write') for stop, attempts, pos in (('true', 1, 0), ('false', 2, 2))))
    if n == 2:
        return (count('nm-m2-credit-control', r'^\[nm\] M2 same-window data=Busy\(0\) cancel-offered close-pending$') == 1
                and count('nm-m2-credit-control', r'^\[nm\] M2 engine-stop waited-for-held-completion$') == 1)
    if n == 5:
        return (count('nm-m5-wake-merge', r'^\[nm\] M5 merge wakes=1 records=2$') == 1
                and count('nm-m5-wake-merge', r'^\[nm\] M5 before-disarm records=2$') == 1
                and count('nm-m5-wake-merge', r'^\[nm\] M5 after-disarm published-once pending=0$') == 1)
    if n == 6:
        # This counter is diagnostic in nm-m6-notify: the dispatcher may drain before a wake is needed.
        # The controlled two-record deferred-wake threshold belongs to disconnect below.
        return (count('nm-m6-notify', r'^\[nm\] M6 wake-unavailable deferred=\d+ record-delivered$') == 1
                and count('nm-m6-notify', r'^\[ol\] ack key=1 status=0 count=2$') == 1
                and count('nm-m6-notify', r'^\[host\] publish key=1$') == 1
                and count('nm-m6-notify', r'^\[nm\] M6 hard-break fatal=1 host-shutdown=not-scheduled original=pending$') == 1
                and count('nm-m6-notify', r'^\[nm\] M6 admission-stopped refused-as=Closed\(0\) submitted=0 completed=0 acked=0 syscalls=0$') == 1
                and count('hm-m6-admission', r'^\[host-matrix\] host-stop-admission empty=Closed metadata=Closed binding=Closed admitted-preserved$') == 1
                and count('nm-m6-notify', r'^\[nm\] M6 host-admission-stopped empty=Closed metadata=Closed close-and-not-new-binding$') == 1
                and count('nm-m6-notify', r'^\[ol\] ack key=3 status=0 count=2$') == 1
                and count('nm-m6-notify', r'^\[host\] publish key=3$') == 1
                and count('disconnect', r'^\[nm\] M6 phase=wake-unavailable deferred=(?:[2-9]|[1-9]\d+) completions=2 settled-once$') == 1
                and count('disconnect', r'^\[nm\] M6 phase=peer-disconnect admission-stopped bindings-retired joined=1$') == 1
                and exact_order('nm-m6-notify', [
                    *file_exit_confirmation(32), FILE_ENGINE_FREED,
                    r'^\[nm\] M6 standalone-hard-notify automatic=freed explicit-shutdown=0$',
                ])
                and exact_order('disconnect', [
                    *file_exit_confirmation(32), FILE_ENGINE_FREED,
                    r'^\[file\] standalone notification fault automatic=freed explicit-shutdown=0$',
                ])
                and exact_order('bad-auth', [
                    FILE_ENGINE_NEW, r'^\[ol\] auth failed rc=-13$',
                    *file_exit_confirmation(13), FILE_ENGINE_FREED, r'^PASS bad-auth$',
                ])
                and count('ne12-init', r'^\[ne12\] handshake-pending consumed=(?:[1-9]|1[0-5]) joined=0$') == 1
                and count('ne12-init', r'^\[ne12\] retirement-ms=([0-9]|[1-9][0-9]{1,2})$') == 1
                and count('ne12-init', r'^\[nm\] M6 NE12 stopped-mid-handshake joined=1 '
                                          r'candidate-retired listener-retired native-freed$') == 1)
    if n == 7:
        return exact_order('nm-m7-final-join', [
            r'^\[nm\] M7 bindings-settled joined=0 not-destroyable$',
            *file_exit_confirmation(0), r'^\[nm\] M7 join-ready still-not-destroyed$',
            FILE_ENGINE_FREED, r'^\[nm\] M7 final-confirmation-consumed joined=1 destroyable$',
        ])
    if n == 23:
        return (exact_order('nm-m23-alloc-fail', [
                    pattern
                    for key, facade in ((1, 'async'), (2, 'direct'))
                    for pattern in (
                        rf'^\[ol\] injected request allocation failure op=2 key={key}$',
                        rf'^\[fault\] M23 result reservations blocked key={key}$',
                        rf'^\[host\] pre-delegation publish key={key}$',
                        rf'^\[nm\] M23 facade={facade} empty-result-reservation-refused=true$',
                    )
                ])
                and count('nm-m23-alloc-fail', r'^\[nm\] M23 facade=async pre-reserved-completion original-observations=2$') == 1
                and count('nm-m23-alloc-fail', r'^\[nm\] M23 facade=direct pre-reserved-completion=stable$') == 1
                and count('nm-m23-alloc-fail', r'^\[nm\] M23 preserved-original-exception native-submit=0 ack=0 syscalls=0$') == 1
                and count('nm-m23-alloc-fail', r'^\[nm\] M23 slot-and-credit-reusable$') == 1
                and count('nm-m23-alloc-fail', r'^\[ol\] (submit|ack) key=[12] ') == 0
                and p1_authority_ok()
                and count('p1-authority', r'^\[p1\] authority original-error submit=0 complete=0 ack=0 '
                                         r'syscalls=0 slot-and-credit-reused shutdown=done$') == 1
                and count('core-lifecycle-tests',
                          r'^\s+\[ PASSED \] CASE: reservedOperationSurvivesFutureReservationRefusal \(') == 1)
    if n == 24:
        return (count('nm-m24-wake-failure', r'^\[ol\] command wake failed key=1 status=5 ownership=queue$') == 1
                and count('nm-m24-wake-failure', r'^\[ol\] ack key=1 status=-1 count=2$') == 1
                and count('nm-m24-wake-failure', r'^\[host\] publish key=1$') == 1)
    if n == 28:
        return (count('nm-m28-stale-record', r'^\[host\] rejected-record key=1 reason=identity-mismatch$') == 2
                and count('nm-m28-stale-record', r'^\[adapter\] read-copy .* bytes=2$') == 2
                and count('nm-m28-stale-record', r'^\[ol\] ack key=1 status=-1 count=2$') == 3)
    if n == 31:
        return (count('nm-m31-zero-syscall', r'^\[nm\] M31 data-syscalls=0 for every stopped request$') == 1
                and count('nm-m31-zero-syscall', r'^\[clock\] due id=') == 1
                and count('nm-m31-zero-syscall', r'^\[clock\] quiet id=') == 2
                and count('nm-m31-zero-syscall', r'^\[adapter\] stop-quiet key=') == 4
                and count('p2-async-refusal', r'^\[p2\] refusal kinds=Busy,Cancelled,TimedOut,Closed '
                                             r'async=returned direct=threw submit-delta=0$') == 1)
    if n == 36:
        run = 'nm-m36-byte-peak'
        return (exact_order(run, [
                    r'^\[ol\] syscall key=1 op=pread offset=0 bytes=2$',
                    r'^\[ol\] worker-retired key=1$',
                    r'^\[nm\] M36 before-copy destination=XXX$',
                    r'^\[adapter\] read-copy key=1 bytes=2$',
                    r'^\[ol\] ack key=1 status=0 count=2$',
                    r'^\[nm\] M36 after-copy destination=AAX$',
                    r'^\[nm\] M36 window=after-ack retained=[1-9]\d* buffer-released block-retained$',
                    r'^\[nm\] M36 observed window=after-ack completed=false await-exited=false ledger=1,2048$',
                    r'^\[host\] publish key=1$',
                    r'^\[nm\] M36 window=after-publish retained=[1-9]\d* authority-not-yet-retired$',
                    r'^\[nm\] M36 window=after-publish old-deadline-crossed$',
                    r'^\[nm\] M36 observed window=after-publish completed=false await-exited=false ledger=1,2048$',
                    r'^\[adapter\] authority-returned key=1$',
                    r'^\[nm\] M36 public completed=true await-exited=true transferred=2 ledger=0,0$',
                    r'^\[nm\] M36 second-binding-recovered independent-of-old-notification$',
                    r'^PASS nm-m36-byte-peak$',
                ])
                and count(run, r'^\[adapter\] read-copy key=1 bytes=') == 1
                and count(run, r'^\[ol\] ack key=1 ') == 1
                and count(run, r'^\[qualification\] host refusal=bytes free-credits=1 free-bytes=0 needed=2048$') == 2
                and count(run, r'^\[nm\] M36 peak=[1-9]\d* per-request=buffer\+[1-9]\d*-byte-block returned-to-baseline=0$') == 1
                and count(run, r'^\[ol\] stop offer key=1 status=-1 won=0$') == 1
                and count(run, r'^\[clock\] scheduled id=1$') == 1
                and count(run, r'^\[clock\] quiet id=1$') == 1
                and count(run, r'^\[clock\] due id=1$') == 0
                and m36_reissue_ok())
    if n in (3, 35):
        return (count('late-success', r'^\[adapter\] read-copy .* bytes=2$') == 1
                and count('late-success', r'^\[ol\] syscall .* op=pwrite ') == 1)
    if n == 4:
        return (count('failure-progress', r'^\[ol\] syscall .* op=pwrite .* bytes=2$') == 1
                and count('failure-progress', r'^\[ol\] ack .* status=5 count=2$') == 1)
    if n == 16:
        return count('smoke', r'^\[ol\] ack .* status=0 count=0$') >= 3
    if n == 27:
        return count('smoke', r'^\[adapter\] write-copy .* bytes=2$') == 1
    if n == 17:
        return (count('invalid-count', r'^\[host\] rejected-completion .* mode=2$') == 1
                and all(count('p2-write-progress', rf'^\[p2\] host positioned={positioned} '
                                                  r'zero-write=rejected read-eof=0$') == 1
                        for positioned in ('false', 'true'))
                and count('p2-write-progress', r'^\[p2\] native zero-write=io-error progress=0 cursor=0$') == 1)
    if n == 29:
        return (m29_file_releases()
                and count('shared-slot', r'^\[qualification\] host refusal=slot key=1 free-credits=1 free-bytes=2048$') == 1
                and count('shared-slot', r'^\[ol\] submit .* op=11 ') == 3
                and count('shared-slot', r'^\[host-matrix\] M29 peer-read=1 A-pending=true same-slot=Busy\(0\) native-submit-delta=0$') == 1)
    if n == 32:
        return (count('initial-position', r'^\[ol\] file open .* pos=7$') == 2
                and count('initial-position', r'^\[ol\] submit .* op=8 ') == 3
                and count('initial-position', r'^\[ol\] submit .* op=(5|6|7|10) ') == 0)
    if n == 8:
        return (count('delegated-seek', r'^\[scope\] delegated-seek-cache committed=4$') == 1
                and count('delegated-seek', r'^\[ol\] submit .* op=5 ') == 1
                and count('delegated-seek', r'^\[ol\] submit .* op=8 ') == 0
                and all(count('p2-seek-range', rf'^\[p2\] seek case={case} facade={facade} '
                                              rf'range-error=IllegalArgumentException cursor={cursor}$') == 1
                        for case, cursor in (('current-negative', 0), ('current-overflow', 1), ('end-negative', 3))
                        for facade in ('async', 'direct'))
                and all(count('p2-seek-range', rf'^\[p2\] seek native-errno={err} kind=Other$') == 1
                        for err in (22, 75)))
    if n == 9:
        return (count('timer-quiet', r'^\[clock\] timer-quiet suppressed=1 waited=1$') == 1
                and count('timer-quiet', r'^\[clock\] due id=') == 1
                and count('timer-quiet', r'^\[clock\] quiet id=') == 2)
    if n == 13:
        return (count('hm-m13-stale', r'^\[host-matrix\] rejected old=\d+ current=\d+ retired=false$') == 1
                and count('hm-call-context',
                    r'^\[host-matrix\] call-context owner=set stop=open slot=resource-slot suspendable=true close=Close-drainable$') == 1
                and count('hm-suspendability',
                    r'^\[host-matrix\] non-suspendable refused-before-invoke invoked=0$') == 1)
    if n == 14:
        return (count('hm-m14-attach', r'^\[host-matrix\] duplicate-attach rejected original=9$') == 1
                and count('hm-m14-engine', r'^\[host-matrix\] binding-assembled-once attachments=1$') == 1
                and count('hm-attach-inflight', r'^\[host-matrix\] attach-in-flight refused attachments=1$') == 1
                and count('hm-close-stop', r'^\[host-matrix\] close-stop notified=1 kind=set drain=forbidden$') == 1)
    if n == 20:
        return (count('hm-m20-dispatch',
            r'^\[host-matrix\] windows=dispatched-only invoked-once=1 detach-after-invoke=1$') == 1
            and count('core-lifecycle-tests',
                r'^\s+\[ PASSED \] CASE: admittedFileRequestStoppedBeforeProviderInvokeSettlesBeforeClose \(') == 1)
    if n == 25:
        scope_draining = (r'^\[host-matrix\] M25 scope-draining witness-retired=true operation=pending shutdown=waiting '
                          r'host-credits=1 host-bytes=2048$')
        delayed = 'escaped-invoke'
        withheld = 'escaped-invoke-withheld'
        return (exact_order(delayed, [
                    scope_draining,
                    r'^\[host-matrix\] M25 record-taken native-ack=0 operation=pending scope=waiting shutdown=waiting$',
                    r'^\[ol\] ack key=1 status=-3 count=0$',
                    r'^\[host\] publish key=1$',
                    r'^\[adapter\] authority-returned key=1$',
                    FILE_ENGINE_FREED,
                    r'^\[host-matrix\] M25 trusted-record completion=closed:0 scope-return=7 shutdown=returned '
                    r'host-credits=0 host-bytes=0$',
                ])
                and count(delayed, r'^\[ol\] ack key=1(?: |$)') == 1
                and count(delayed, r'^\[host\] authority-retired key=1$') == 1
                and exact_order(withheld, [
                    scope_draining,
                    r'^\[fault\] M25 original record withheld at native-to-managed boundary$',
                    r'^\[ol\] ack key=[23] status=0 count=0$',
                    r'^\[host-matrix\] M25 watchdog-ready peer-closed=true operation=pending scope=waiting shutdown=waiting '
                    r'native-acks=1 retained-native-bytes=[1-9]\d* host-credits=1 host-bytes=2048 not-destroyable$',
                    r'^\[host-matrix\] M25 remained-pending-after-ready$',
                    r'^\[runner\] M25 watchdog exit=124$',
                ])
                and count(withheld, r'^\[(adapter|host|ol)\] '
                          r'(ack|read-copy|publish|authority-returned|authority-retired) key=1(?: |$)') == 0
                and count(withheld, r'^\[ol\] (engine (stop|freed)|file engine quiescent|'
                          r'file engine joined cause=\d+|file exit (acknowledged|control retired))$') == 0)
    if n == 18:
        return (count('m18', r'^\[public\] m18 case=incompatible .*executed=sequential cursor=0->2 .*'
                             r'defect=declared-positioned-read-executed-sequentially .*maskedByBusy=false admissions=2$') == 1
                and count('m18', r'^\[public\] m18 case=compliant cursor=0->0 defect=none$') == 1
                and count('m18', r'^\[public\] m18 case=linux-leaf cursor=0->0 transferred=1 defect=none$') == 1)
    if n == 26:
        return (count('m26', r'^\[public\] m26 case=double-fault .*released=1 drain-attempts=1 '
                             r'raised=original-identity closed=true$') == 1
                and count('m26', r'^\[public\] m26 case=drain-program-error released=1 raised=original-identity closed=true$') == 1)
    if n == 33:
        outcomes = {'pre-cancel': 'cancelled:0', 'healthy-abort': 'success:0',
                    'close-upgrade': 'cancelled:0', 'close-upgrade-cause': 'timedout:0'}
        return (all(count('m33', rf'^\[public\] m33 case={case} facade={facade} published={outcome} '
                                 r'old=\S+ closed=true newclose=unit newabort=unit release=native-bound-file-release$') == 1
                    for case, outcome in outcomes.items() for facade in ('async', 'direct'))
                and count('m33', r'^\[ol\] bound file released ') == 8
                and count('p1-close-eio', r'^\[ol\] bound file released ') == 3
                and all(count('p1-close-eio', rf'^\[p1\] close case={case} kind={kind} release-eio=preserved attempts=1$') == 1
                        for case, kind in (('healthy', -5), ('pre-cancel', -1), ('pre-timeout', -2))))
    if n == 10:
        return (count('foreign-unscoped', r'^\[scope\] foreign-unscoped-rejected$') == 1
                and all(count(run, r'^\[ol\] submit .* control=0$') == 0
                        for run in ('unscoped', 'foreign-unscoped'))
                and count('p2-await-context', r'^\[p2\] await pending plain=rejected pthread=rejected$') == 1
                and count('p2-await-context', r'^\[p2\] await completed owner=2 plain=2 repeated=2$') == 1)
    if n == 11:
        run = 'm11-seal'
        held = [
            r'^\[scope\] m11 before-seal waiting=3 cancelled-observer=2$',
            r'^\[host\] publish key=1$',
            r'^\[scope\] m11 sealed-not-observable early=3 late=1$',
            r'^\[adapter\] authority-returned key=1$',
        ]
        complete = r'^\[scope\] m11 all-observers-same-result early=3 late=1$'
        observed = r'^\[scope\] m11 observed={ordinal} completed=true count=2$'
        checkpoint = r'^\[scope\] m11 own-checkpoint observer=2 result=Cancelled\(0\)$'
        return (all(exact_order(run, [*held, observed.format(ordinal=ordinal), complete])
                    for ordinal in range(1, 5))
                and exact_order(run, [observed.format(ordinal=2), checkpoint, complete]))
    if n == 34:
        return count('scope-exit', r'^\[ol\] ack .* status=-1 count=2$') == 2
    return True


# Stream obligations are a separate profile from the file matrix: M1-M36 are
# the file qualification set and must not absorb stream evidence. Each entry is
# (scenarios, required log lines, description). A row passes only when every
# named scenario ran and every named line appears exactly once, so a reverted
# implementation, a skipped scenario or a dropped assertion turns the row red.
#
# A row's claim must not exceed what its scenarios assert. Where an obligation
# needs evidence that no scenario produces yet, the description says so and the
# row is left out rather than satisfied by a string the code never prints.

stream_copy_trace = ','.join((
    '1:enqueue:bytes=3:iterations=0', '1:record:bytes=2:iterations=0',
    '1:read-copy:bytes=2:iterations=2', '1:ack:bytes=2:iterations=0',
    '1:sealed:bytes=2:iterations=0', '1:authority-enter:bytes=2:iterations=0',
    '1:authority-return:bytes=2:iterations=0', '1:public-complete:bytes=2:iterations=0',
    '2:enqueue:bytes=3:iterations=0', '2:record:bytes=2:iterations=0',
    '2:read-copy:bytes=2:iterations=2', '2:ack:bytes=2:iterations=0',
    '2:sealed:bytes=2:iterations=0', '2:authority-enter:bytes=2:iterations=0',
    '2:authority-return:bytes=2:iterations=0', '2:public-complete:bytes=2:iterations=0',
    '3:enqueue:bytes=3:iterations=0', '3:record:bytes=2:iterations=0',
    '3:read-copy:bytes=2:iterations=2', '3:ack:bytes=2:iterations=0',
    '3:sealed:bytes=2:iterations=0', '3:authority-enter:bytes=2:iterations=0',
    '3:authority-return:bytes=2:iterations=0', '3:public-complete:bytes=2:iterations=0',
    '4:write-copy:bytes=3:iterations=3', '4:enqueue:bytes=3:iterations=0',
    '4:record:bytes=3:iterations=0', '4:ack:bytes=3:iterations=0',
    '4:sealed:bytes=3:iterations=0', '4:authority-enter:bytes=3:iterations=0',
    '4:authority-return:bytes=3:iterations=0', '4:public-complete:bytes=3:iterations=0',
))


def wire_copy_events():
    """One three-byte admission bound, including both offset subranges."""
    events = []
    for key, size in enumerate((3, 3, 2, 3, 3), start=1):
        stages = ['enqueue', 'record', 'ack', 'sealed', 'authority-enter', 'authority-return', 'public-complete']
        if key == 5:
            stages.insert(2, 'read-copy')
        else:
            stages.insert(0, 'write-copy')
        for stage in stages:
            iterations = size if stage.endswith('-copy') else 0
            events.append(f'{key}:{stage}:bytes={size}:iterations={iterations}')
    return ','.join(events)


stream_cases = {
    'SR-BIND': (
        ['stream-bind'],
        [('stream-bind', r'^\[stream\] bind profiles=3 refused=7 attach-on-refusal=0$')],
        'Stream profiles are matched exactly and illegal declarations are refused before attach.'),
    'SR-OWNER': (
        ['stream-bind', 'stream-mixed-bind-rollback'],
        [('stream-bind', r'^\[stream\] owner same-entry-refused=true cross-entry-refused=true attach-count=1$')] +
        [('stream-mixed-bind-rollback',
          rf'^\[stream\] rollback {kind} fd=(\d+) prepared=1 shutdown=waiting$\n'
          r'(?s:.*?)^\[olstream\] endpoint detach caller-fd=\1 status=0$\n'
          rf'(?s:.*?)^\[stream\] rollback {kind} restored=1 bind=Closed\(0\) readopt=1 payload=r$')
         for kind, _ in MIXED_KINDS],
        'The same binding cannot be used through either entry after commit. A real attached TCP or OS pipe loses the bind/shutdown race: rollback restores the caller-owned fd flags, and a new engine can adopt it and consume the unread caller byte.'),
    'SR-SURFACE': (
        ['stream-bind', 'stream-surface-negative', 'budget-negative'],
        [('stream-bind', r'^\[stream\] surface profiles=read,write,duplex facades=async,direct$'),
         ('budget-negative', r"no matching constructor for call 'AdmittedRequest'"),
         ('stream-surface-negative', r"^error: 'NoDelay' is not a member of enum 'TcpListenerOptionName'$")]
        + [('stream-surface-negative', rf"^error: '{member}' is not a member of class '{facade}'$")
           for facade in ('AsyncStream', 'DirectStream')
           for member in ('seek', 'length', 'readAt', 'writeAt', 'flush')],
        'Both facades project only the declared directions. An external consumer cannot call file-only members or fabricate an admission.'),
    'SR-CONTEXT': (
        ['stream-admission'],
        [('stream-admission', r'^\[stream\] admission context no-scope=4 invoke=0 empty-open=0,0 cancel-token=0,0$'),
         ('stream-admission', r'^\[stream\] admission context closed empty=Closed\(0\) bind=Closed\(0\) attach=0 invoke=0$')],
        'Unscoped streams reject before dispatch, healthy empty I/O does not dispatch even with a stopped token, and stopped admission refuses empty I/O and a valid new bind.'),
    'SR-SLOT': (
        ['stream-admission'],
        [('stream-admission', r'^\[stream\] admission slot read held=true peer-write=1 same-read=async,Direct:Busy\(0\) invoke-delta=0 read-invokes=1 peer-write-invokes=1$'),
         ('stream-admission', r'^\[stream\] admission slot write held=true half-close=async,Direct:Busy\(0\) same-write=Direct:Busy\(0\) invoke-delta=0 write-invokes=2 half-close-invokes=0$')],
        'A held read does not block a write. Conflicting reads, a conflicting write, and half-close while the write slot is held are refused without extra invokes.'),
    'SR-BUDGET': (
        ['stream-admission'],
        [('stream-admission', r'^\[qualification\] host refusal=bytes free-credits=1 free-bytes=1024 needed=2048$'),
         ('stream-admission', r'^\[stream\] admission budget bytes limit=3072 reserved=2048 credit-headroom=1 refusal=Busy\(0\) invoke=0$'),
         ('stream-admission', r'^\[stream\] admission budget bytes released-ledger=0,0 retried=0 second-invoke=1$'),
         ('stream-admission', r'^\[qualification\] host refusal=credit free-credits=0 free-bytes=14336 needed=2048$'),
         ('stream-admission', r'^\[stream\] admission budget credit limit=1 used=1 byte-headroom=14336 refusal=Busy\(0\) control-invoke=0$'),
         ('stream-admission', r'^\[stream\] admission budget credit control-close=settled control-retired=1 control-close-invokes=1 held-pending=true ledger-after-close=1,2048 released-ledger=0,0$')],
        'The host independently distinguishes bytes and credit across two stream bindings; another binding can close with the only ordinary credit held without changing the original result or quota. Native directional footprint is separately gated.'),
    'SR-ALLOC': (
        ['stream-allocation'],
        [],
        'TCP: native allocation failure and a separate pre-delegation Error preserve the original objects. The allocated but unsubmitted request is destroyed; neither failure submits or acknowledges a record. The same slot and sole credit accept a new read.'),
    'SR-UNKNOWN': (
        ['stream-unknown-progress'],
        [],
        'A real TCP read has an unreadable count for the current native record. The shared host closes admission and lets a different trusted record and binding retire. The first admission holds credit, bytes, destination and descriptor, without ack or fabricated completion; teardown remains pending in the watchdog window.'),
    'SR-STREAM-ISOLATION': (
        ['stream-independent-reads'],
        [('stream-independent-reads', r'^\[stream\] independent tcp=pending,XX pipe=1,bX,closed$'),
         ('stream-independent-reads', r'^\[stream\] independent tcp=1,aX$')],
        'A real OS pipe read completes and releases its binding while an earlier empty TCP read stays pending on the same stream driver. The TCP read later delivers its own byte without touching its sentinel.'),
    'SR-MIXED-NOTIFY-FILE': (
        ['stream-mixed-file-wake'],
        [('stream-mixed-file-wake',
          rf'^\[stream\] mixed-file-wake {kind} kernel={kernel} pending=file,stream$\n'
          r'(?s:.*?)^\[ol\] engine freed$\n(?s:.*?)^\[olstream\] engine destroyed$\n'
          rf'(?s:.*?)^\[stream\] mixed-file-wake {kind} no-public-shutdown=1 stopped=1 reads=Closed\(0\),Closed\(0\)$')
         for kind, kernel in MIXED_KINDS],
        'A file completion-wake disconnect stops one shared host with a real file and TCP or pipe read active. Both drivers destroy and both original requests retire Closed(0) without calling public combined shutdown.'),
    'SR-MIXED-NOTIFY-STREAM': (
        ['stream-mixed-stream-wake'],
        [('stream-mixed-stream-wake',
          rf'^\[stream\] mixed-stream-wake {kind} kernel={kernel} pending=file,stream$\n'
          r'(?s:.*?)^\[qualification\] stream notification fault admission=stopped$\n'
          r'(?s:.*?)^\[ol\] engine freed$\n(?s:.*?)^\[olstream\] engine destroyed$\n'
          rf'(?s:.*?)^\[stream\] mixed-stream-wake {kind} no-public-shutdown=1 stopped=1 reads=Closed\(0\),Closed\(0\)$')
         for kind, kernel in MIXED_KINDS],
        'The authenticated stream completion socket disconnects during real file and TCP or pipe reads. Admission stops before drain, both requests retire Closed(0), and the shared host destroys both drivers without a public shutdown call.'),
    'SR-COMPLETION-BRIDGE': (
        ['notify-lane', 'stream-mixed-stream-wake'],
        [('notify-lane', r'^completion bridge wrong-token=closed listener=closed wakes=1,1 generations=50,51,52 payload=abc empty=2$'),
         ('notify-lane', r'^completion startup accepted=stopped post-ack=closed joined=2 listeners=closed$'),
         ('notify-lane', r'^completion startup command-fault=ENOBUFS before-install=1 bridge=eof original=60,k$'),
         ('notify-lane', r'^completion teardown parked=1 send-injected=ENOBUFS joined=1 reused-fd=r$'),
         ('notify-lane', r'^\[olstream\] completion wake deferred errno=11 records=2$'),
         ('notify-lane', r'^\[olstream\] completion wake sent records=2$'),
         ('notify-lane', r'^\[olstream\] completion wake sent records=1$')],
        'The real loopback bridge refuses a wrong token and closes its listener. Shutdown during auth or just after the ack joins cleanly. Actual completion-socket EAGAIN preserves two records; after retry one hint drains both, and a later enqueue rearms after an empty take.'),
    'SR-NOTIFY': (
        ['stream-notify-disconnect', 'notify-lane'],
        [('notify-lane', r'^ok   write after broken wake status=0 count=2$'),
         ('notify-lane', r'^ok   the engine is destroyable with a broken channel$'),
         ('notify-lane', r'^coalesced hints=[1-9]\d* deferred=2 completed=40,41,42 fault=0 empty=1 peer=ab$'),
         ('notify-lane', r'^ok   drained duplicate hints did not create data, EOF, or a fault$')] +
        [('notify-lane', rf'^\[olstream\] submit key={key} op=2$\n\[olstream\] command wake deferred errno=11$')
         for key in (41, 42)],
        'A confirmed read posts after an empty dequeue; two real wake EAGAINs coalesce with queued hints without fault, duplicate completion or lost bytes. A separate disconnect stops host admission ahead of dequeue, still delivers confirmed TCP results and closes a pending pipe read without false EOF or a public shutdown call.'),
    'SR-LATE-CAUSE': (
        ['stream-cause-partial', 'stream-cause-reset', 'stream-cause-stop-wake', 'notify-lane'],
        [('stream-cause-partial', r'^\[stream\] late-cause TCP async native=([1-9]\d*) Cancelled\(\1\) native-first=0 causes=9:0 awaits=2 peer=exact$'),
         ('stream-cause-stop-wake',
          r'^\[olstream\] submit key=(\d+) op=2$\n'
          r'(?s:.*?)^\[stream\] late-cause command-broken-after-send=1$\n'
          r'(?s:.*?)^\[olstream\] command wake failed key=\1 errno=9$\n'
          r'(?s:.*?)^\[stream\] late-cause TCP async native=([1-9]\d*) Cancelled\(\2\) native-first=0 causes=9:0 awaits=2 peer=exact$'),
         ('stream-cause-reset', r'^\[stream\] typed-errors raw=-77 native=71 transferred=2 causes=-88:5:1,-7:0:0 awaits=2$'),
         ('stream-cause-reset', r'^\[stream\] typed-boundary rejected=zero:primary,later1,later2,later3;negative-progress raw=Int32.Min:Other native=72$'),
         ('stream-cause-reset', r'^\[stream\] late-cause TCP direct native=-104 Cancelled\(0\) native-first=0 causes=9:0,104:0$'),
         ('notify-lane', r'^ok   failed write status=32 first-native=32 later=1$'),
         ('notify-lane', r'^ok   later cause native=9 bytes=0$')] +
        [(scenario, pattern)
         for scenario in ('stream-cause-partial', 'stream-cause-reset')
         for pattern in (r'^\[olstream\] submit key=\d+ op=2$',
                         r'^\[olstream\] submit key=(\d+) op=2$\n(?s:.*?)^\[olstream\] command wake failed key=\1 errno=9$')],
        'The same generation retains a real command-channel EBADF alongside a stopped short TCP write and its exact peer prefix. Async reobserves twice without resubmission. A stopped Direct TCP write preserves both EBADF and the real reset errno in record order; a native no-stop write preserves real EPIPE as its first cause.'),
    'SR-RST': (
        ['tcp-lane'],
        [('tcp-lane', rf'^ok   RST-{kind}{suffix} read status=104 count=0$')
         for kind in ('without-data', 'with-data', 'after-write') for suffix in ('', ' later')] +
        [('tcp-lane', rf'^ok   RST-{kind}{suffix} read sealed against late stop reason=1 errno=104 count=0$')
         for kind in ('without-data', 'with-data', 'after-write') for suffix in ('', ' later')] +
        [('tcp-lane', rf'^ok   RST-{kind} send status=32 count=0$')
         for kind in ('without-data', 'with-data', 'after-write')] +
        [('tcp-lane', rf'^ok   RST-{kind} send sealed against late stop reason=2 errno=32 count=0$')
         for kind in ('without-data', 'with-data', 'after-write')] +
        [('tcp-lane', r'^ok   RST first reported by write status=104 count=0$'),
         ('tcp-lane', r'^ok   RST first reported by write sealed against late stop reason=1 errno=104 count=0$'),
         ('tcp-lane', r'^ok   RST-with-data queued prefix status=0 count=2$'),
         ('tcp-lane', r'^ok   RST-after-write queued prefix status=0 count=2$')],
        'A real TCP reset remains the sealed read error after any queued two-byte prefix, even if a write observed '
        'the reset first. Subsequent sends report EPIPE. Late stopping preserves the original reason, errno and count.'),
    'SR-TCP-LINGER': (
        ['tcp-lane'],
        [],
        'Both positive and negative-setting SO_LINGER are rejected before ownership or fd flags change. Each caller fd still transfers and can be readopted with linger disabled and closed under backpressure without peer reads.'),
    'SR-SIGPIPE': (
        ['pipe-lane'],
        [('pipe-lane', r'^ok   SIGPIPE has its default disposition and is initially unblocked$'),
         ('pipe-lane', r'^ok   closed pipe reader produces EPIPE status=32 count=0$'),
         ('pipe-lane', r'^ok   closing the broken-pipe writer succeeded status=0 count=0$'),
         ('pipe-lane', r'^ok   engine freed after the queue drained$')],
        'With default signal disposition the real OS pipe write reports EPIPE(0); resource close and the native worker join do not deliver the blocked signal or terminate the process.'),
    'SR-STOP': (
        ['stream-permit-tcp', 'stream-permit-pipe'],
        [],
        'Both real read lanes deny the first permit after cancellation without a syscall; the next request receives the untouched peer byte. A separate Direct read already settled at native ack returns success despite late cancellation.'),
    'SR-RETRY': (
        ['stream-permit-tcp', 'stream-permit-pipe', 'stream-read-interrupt', 'stream-write-retries'],
        [('stream-read-interrupt', r'^\[stream\] interrupted read first=Cancelled\(0\),XX second=1,aX$'),
         ('stream-read-interrupt', r'^\[olstream\] read denied key=1 attempts=1 stop=-1$'),
         ('stream-write-retries', r'^\[stream\] retry write EAGAIN then=Cancelled\(0\) peer=seed$'),
         ('stream-write-retries', r'^\[stream\] retry write EAGAIN then=Cancelled\(1\) peer=b$'),
         ('stream-write-retries', r'^\[olstream\] write denied key=2 attempts=1 stop=-1$'),
         ('stream-write-retries', r'^\[stream\] interrupted write result=1 peer=c$')] +
        [('stream-read-interrupt', rf'^\[olstream\] injected EINTR key={key} op=1$') for key in (1, 2)] +
        [('stream-write-retries', r'^\[olstream\] injected EINTR key=5 op=2$')],
        'Real TCP and pipe reads plus real pipe writes spend a permit at EAGAIN; stop-before-retry denies the second call, and retry-before-stop delivers the exact accepted prefix. Injected zero-progress EINTR precedes true transfers or a denied next read; it never appears as final progress or an I/O cause.'),
    'SR-EOF': (
        ['stream-read-eof', 'stream-read-eof-pipe'],
        [],
        'The original TCP and OS-pipe generations remain pending and leave the destination untouched after an actual EAGAIN. Each delivers exactly abX after peer data, then a successful zero only after the peer closes. readExact and libuv are outside this row.'),
    'SR-READ-RETIRE': (
        ['stream-read-stop'],
        [('stream-read-stop', r'^\[stream\] read-stop tcp empty-cancelled=true empty-transferred=0 consumed=2 read-pending=true read-held=XXX ack-pending=true ack-prefix=abX cancelled=true transferred=2 result=abX next=c reverse=z fd-open=1$'),
         ('stream-read-stop', r'^\[stream\] read-stop pipe empty-cancelled=true empty-transferred=0 consumed=2 read-pending=true read-held=XXX ack-pending=true ack-prefix=abX cancelled=true transferred=2 result=abX next=c marker=d endpoints-open=1,1$')],
        'A zero-consumption cancellation leaves the destination untouched. Real TCP and OS-pipe requests remain pending with XXX before native retirement, and still pending with abX at ack. Only authority retirement allows Cancelled(2) to become public; each successor sees its own byte.'),
    'SR-CLOCK': (
        ['stream-clock-tcp', 'stream-clock-pipe'],
        [(f'stream-clock-{resource}', rf'^\[stream\] clock {resource} alien-invoke=0 consumed=2 '
                                      r'final=TimedOut\(2\) prefix=abX retired-early=1 next=d$')
         for resource in ('tcp', 'pipe')],
        'TCP and OS pipe deliver a real positive prefix after a ManualClock deadline wins, reject a foreign clock before either facade dispatches, and quiet an earlier successful read’s unused deadline before it can affect a new generation.'),
    'SR-COPY': (
        ['stream-copy-records', 'stream-wire-parity', 'core-lifecycle-tests'],
        [
            ('stream-wire-parity', r'^\[stream\] copy-trace events=' + re.escape(wire_copy_events()) + r'$'),
            ('stream-wire-parity', r'^\[wire\] payload=3,3,2 subrange=3,3 guards=both late-abort=EOF$'),
            ('stream-wire-parity', r'^\[wire\] terminal=close,abort detached=1,1 read=Closed\(0\) write=Closed\(0\)$'),
            ('stream-wire-parity', r'^\[wire\] abort-first=1 late-close=closed peer=EOF$'),
            ('stream-copy-records', r'^\[stream\] copy-records first-count=2 first-prefix=true old-key-inject=0,0 same-key-inject=0 fake-pending=true fake-held=true fake-retired=1 fake-acks=3 fake-frees=3 fake-buffer-gets=0 next-count=2 next-prefix=true second-buffer-gets=1 replay-arm=0 barrier-arm=0 replay-reached=1 third-submitted=1 replay-before-pending=true replay-before-held=true replay-before-buffer-gets=0 replay-acks=1 replay-frees=1 replay-after-pending=true replay-after-held=true replay-after-buffer-gets=0 third-count=2 third-prefix=true read-buffer-gets=1 write-count=3 write-prefix=true sentinels-intact=true write-buffer-gets=1$'),
            ('stream-copy-records', r'^\[stream\] copy-events ordinary-completions=2 ordinary-bytes=16384 seal-reached=true sealed-pending=true busy-at-seal=true busy-rejected=true first-completed=true reissued=true public-completed=4 await-exact=true await-events=1:await:2,2:await:2,3:await:2,4:await:3$'),
            ('stream-copy-records', r'^\[stream\] copy-trace events=' + re.escape(stream_copy_trace) + r'$'),
            ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: authorityRetirementReturnsResourcesBeforePublicCompletion \(')
        ],
        'TCP gates old-key and foreign-pointer retirement, same-pointer replay isolation, exact read/write prefixes and sentinels. The trace fixes enqueue, validated copy, ack, seal, authority retirement and public completion order. A core test barrier proves a second same-direction request can complete after authority return even while the first public completion is held.'),
    'SR-AUTHORITY': (
        ['stream-dropped-tcp', 'stream-dropped-pipe'],
        [],
        'Normal or exceptional scope exit drains dropped real TCP and OS-pipe reads. After drain begins, held native work and held seal both prevent scope return and retain quota; only authority retirement allows the original body result or error to return.'),
    'SR-OBSERVERS': (
        ['stream-observers'],
        [],
        'Three tasks wait before seal and the fourth waits after seal on one genuine TCP read. Cancelling the second observer is isolated to its next checkpoint. Two late stops do not reach native authority; all four await the same committed two bytes and the successor receives its own byte.'),
    'SR-COMPLETE-ADMIT': (
        ['stream-successors'],
        [('stream-successors', rf'^\[stream\] successors tcp {facade} counts=1,1,Cancelled\(2\),1 last=edX$')
         for facade in ('async', 'direct')]
        + [('stream-successors', rf'^\[stream\] successors pipe {facade} block=4096 requested=8192 '
                                 r'counts=4096,4096,Cancelled\(4096\),4096 bytes=abcd$')
           for facade in ('async', 'direct')],
        'On a sole credit and directional byte budget, one scoped task per facade issues TCP short reads or real OS-pipe short writes consecutively. A short failure does not retain the slot; the immediate successor is accepted and transfers its own prefix without retry.'),
    'SR-MIXED-BYTES': mixed_budget_row(
        'stream-mixed-bytes', 8192, 2,
        'Real file plus kernel-verified TCP and OS pipe, in both holder orders. Bytes cause Busy(0) with a free credit in both the live and sealed windows, without invoke or native enqueue. Retry succeeds after public completion. With sufficient bytes the peer instead completes before the holder.'),
    'SR-MIXED-CREDIT': mixed_budget_row(
        'stream-mixed-credit', 16384, 1,
        'Real file plus kernel-verified TCP and OS pipe, in both holder orders. Credit causes Busy(0) with spare bytes even after seal; no invoke or enqueue. Retry succeeds after public completion. Two credits let the peer complete while the holder is still active.'),
    'SR-MIXED-BIND': (
        ['stream-mixed-bind', 'core-lifecycle-tests'],
        [('stream-mixed-bind', rf'^\[stream\] mixed-bind-refusal {stage} {resource} fd=\d+$')
         for resource in ('tcp', 'pipe') for stage in ('begin', 'end')]
        + [('stream-mixed-bind', rf'^\[stream\] mixed-bind {resource} fd=\d+ kernel={kernel} held=0,0 '
                                r'refused=Busy\(0\) attach-delta=0 invoke-delta=0 caller=z readopt=a fd-open=0$')
           for resource, kernel in MIXED_KINDS]
        + [('core-lifecycle-tests', rf'^\s+\[ PASSED \] CASE: {test} \(')
           for test in ('closeReturnsBindingSlotOnlyAfterAdapterRetirement',
                        'adapterTeardownExceptionDoesNotStrandCloseWaiters')],
        'With one binding and no ordinary work, adoption fails before attach or native preparation. The caller still reads on the same fd. File release precedes re-adoption; matching native trace proves one read and one release of the original stream fd.'),
    'SR-BUDGET-NATIVE': (
        ['stream-native-budget'],
        [('stream-native-budget', rf'^\[stream\] native-budget {resource} kernel={kernel} overhead=[1-9]\d* '
                                  r'one-byte-short=refused attach-delta=0 total=\d+ read-charge=\d+ write-charge=\d+ '
                                  r'exact-prefix=abX transferred=2$')
         for resource, kernel in MIXED_KINDS],
        'Linux checks the maximum payload plus the actual native request footprint against a directional reservation before attach. A single byte short is rejected; the exact reservation delivers the selected prefix and leaves the destination suffix alone.'),
    'SR-MIXED-EXIT': (
        ['stream-mixed-exit'],
        [('stream-mixed-exit', rf'^\[stream\] mixed-exit {resource} kernel={kernel} live=2,12288$')
         for resource, kernel in MIXED_KINDS],
        'A real file and TCP or OS pipe hold in-flight reads and retire Closed(0). Both shutdown callers stay pending until each lane separately confirms join, acknowledges and retires its control, and destroys its engine. A separate active-driver pair preserves the original file shutdown error after both sides are destroyed.'),
    'SR-MIXED-ISOLATION': (
        ['stream-mixed-isolation'],
        [('stream-mixed-isolation', rf'^\[stream\] mixed-isolation {resource} kernel={kernel} closed={side} '
                                    r'survivor=1 replacement=1 host-stopped=false$')
         for resource, kernel in MIXED_KINDS for side in ('file', 'stream')],
        'For each mixed resource pair, closing either binding leaves the other usable and permits a replacement I/O through the closed binding’s original driver; the host does not stop.'),
    'SR-MIXED-INIT': (
        ['stream-mixed-init'],
        [('stream-mixed-init', r'^\[stream\] mixed-init rollback begin$'),
         ('stream-mixed-init', r'^\[stream\] mixed-init rollback end original=true$'),
         ('stream-mixed-init', r'^\[stream\] mixed-init restart confirmed$')],
        'If stream construction fails, its native side joins and destroys before the file side starts its own confirmed retirement. If file construction fails first, it retires its own native state without starting a stream. Construction preserves the original error and a fresh engine can start.'),
    'SR-NOPREFETCH': (
        ['stream-lane'],
        [('stream-lane', r'^\[stream\] no-prefetch idle-rounds=[1-9]\d*,[1-9]\d* no-request-polls=0 no-request-reads=0 read-1=100:2:2 poll-1=100:2:[1-9]\d* read-2=101:2:2 poll-2=101:2:[1-9]\d*$')],
        'After each peer prefix is available with no read request, an observed idle poll interval has no read registration or business syscall. Separate two-byte request generations then register and read exactly their own prefix.'),
    'SR-WRITE': (
        ['stream-write-progress', 'stream-write-stop-partial', 'stream-write-zero', 'stream-write-backpressure-error', 'pipe-lane'],
        [('stream-write-progress', r'^\[stream\] write-progress accepted=3 peer-prefix=xyz$'),
         ('stream-write-stop-partial', r'^\[stream\] write-stop-partial tcp=true accepted=[1-9]\d* transferred=[1-9]\d* cancelled=true subview=xyz tail=none$'),
         ('stream-write-zero', r'^\[stream\] write-zero injected=true kind=write-zero transferred=0 native=0 recovered=true peer=z$'),
         ('stream-write-backpressure-error', r'^\[stream\] write-backpressure buffered=[1-9]\d* eagain=true published=true pending=true reset=true error=true transferred=0 native=(32|104)$'),
         ('pipe-lane', r'^ok   partial write 0 < \d+ < \d+ \(PIPE_BUF=\d+\)$')],
        'Full AF_UNIX write, real loopback TCP subview bounds, a barrier-ordered TCP short send yielding Cancelled(k) with exactly the peer prefix, instrumented non-empty zero-write mapping to WriteZero(0), a real full TCP send queue that stays pending at EAGAIN and reports reset errno with zero progress, and real Linux pipe short-write evidence.'),
    'SR-HALF': (
        ['stream-half-close', 'tcp-lane', 'pipe-lane'],
        [('stream-half-close', r'^\[stream\] half-close write-finished read-live peer-eof$'),
         ('tcp-lane', r'^ok   shutdown\(SHUT_WR\) succeeded status=0 count=0$'),
         ('tcp-lane', r'^ok   peer half-close is observed as EOF status=0 count=0$'),
         ('tcp-lane', r"^ok   write direction survived the peer's half-close status=0 count=2$"),
         ('pipe-lane', r'^ok   half-close released the owned write end status=0 count=0$'),
         ('pipe-lane', r'^ok   the peer reached EOF after the write end was released$'),
         ('pipe-lane', r'^ok   the half-close released the owned write descriptor$')],
        'Managed AF_UNIX plus native TCP and OS-pipe assertions cover half-close and EOF. '
        'Pre-cancel/Busy SR-HALF-STOP behavior is not claimed by this row.'),
    'SR-HALF-STOP': (
        ['stream-half-stop', 'stream-half-failure', 'stream-half-compete'],
        [('stream-half-stop', r'^\[stream\] half-stop pre-cancel=async,direct busy=async,direct shutdown-calls=1 write=complete peer-eof=1 fd-open=1$'),
         ('stream-half-failure', r'^\[olstream\] endpoint half close fd=\d+ status=5$'),
         ('stream-half-failure', r'^\[stream\] half failure=EIO\(0\) resource=open write=Closed\(0\) empty=Closed\(0\) repeats=0 peer=open$'),
         ('stream-half-failure', r'^\[stream\] half after-error full-close=closed peer=open$'),
         ('stream-half-compete', r'^\[stream\] half-race mode=upgrade stopped=Closed pending=3 ledger=1,4096 fd=open$'),
         ('stream-half-compete', r'^\[stream\] half-race upgrade results=Cancelled\+EIO,EIO,EIO repeats=noop$'),
         ('stream-half-compete', r'^\[stream\] half-race mode=cancel stopped=Cancelled write=Closed repeat=no-dispatch reverse=c$')],
        'Before admission, TCP pre-cancel and a busy write slot do not change direction state. After admission, stop before permit ends the logical direction without a syscall and leaves reading live. Companion cases verify that pipe release EIO still ends the direction, and that a close-to-abort upgrade waits for the competing TCP half-close and shares exactly one release.'),
    'SR-EXHAUSTED-SHUTDOWN': (
        ['stream-exhausted-shutdown'],
        [('stream-exhausted-shutdown',
          r'^\[olstream\] write denied key=1 attempts=1 stop=-1$\n'
          r'(?s:.*?)^\[stream\] exhausted stop poll=parked result=Cancelled\(0\) peer-activity=0$'),
         ('stream-exhausted-shutdown',
          r'^\[stream\] exhausted pipe fd=(\d+) held=1,8192 write=pending close=pending shutdown=waiting$\n'
          r'(?s:.*?)^\[olstream\] ack key=2 op=2$\n'
          r'(?s:.*?)^\[olstream\] endpoint close fd=\1 status=0$\n'
          r'(?s:.*?)^\[olstream\] engine destroyed$\n'
          r'(?s:.*?)^\[stream\] exhausted pipe retired=0,0 write=Cancelled\(0\) close=success joined=2 peer=seed,eof$')],
        'A parked native poll wakes on cancellation without peer activity. With one completion credit occupied at real pipe EAGAIN, cancellation, close and two shutdown callers wait for the original record. Reserved close then releases the pipe, both callers observe destruction, and the peer consumes only the seed and EOF.'),
    'SR-CLOSE': (
        ['stream-close-errors', 'stream-close-join'],
        [('stream-close-join', r'^\[stream\] close repeat=noop released-once=true later=Closed$')] +
        [('stream-close-errors', rf'^\[stream\] close-error end case={name} top={kind} progress=0 '
                                 r'release=5 half-close=0 repeats=0 reused=open$')
         for name, kind in [('healthy', -5), ('pre-cancel', -1), ('pre-expired', -2), ('terminal-wake', -1)]],
        'Normal, pre-cancelled and expired close each release the real TCP fd exactly once, preserve EIO and any earlier stop in order, do not issue SHUT_WR, and allow no-op repeats after fd reuse. A new read is Closed and repeated observation of the original result preserves its causes.'),
    'SR-CLOSE-RESERVE': (
        ['stream-close-reserve', 'stream-terminal-registration-failure',
         'stream-terminal-worker-rollback', 'stream-terminal-scope-registration-failure', 'core-lifecycle-tests',
         'pipe-lane', 'stream-pipe-reserved-close'],
        [('stream-close-reserve', r'^\[stream\] close-reserve wake-failure=original-identity closed=true released-once=true repeat-safe=true$'),
         ('stream-terminal-registration-failure', r'^\[stream\] terminal-registration-failure exception-identity=true error-identity=true forbid-drain=true,true$'),
         ('stream-terminal-worker-rollback', r'^\[stream\] terminal-worker-rollback attach-identity=true attached=1 adapter-shutdown=0$'),
         ('stream-terminal-scope-registration-failure', r'^\[stream\] terminal-scope-registration-failure exception=true forbid-drain=true closed=true close-count=1 adapter-shutdown=1$'),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: terminalResultReservationsFailBeforeAttach \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: mixedFileStreamShutdownUsesReservedResults \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: terminalSequenceReservationAtInt64Boundary \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: terminalCloseSettlesAfterScopeRegistrationError \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: terminalClockFailureRetiresBeforeObservation \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: fileViewRefusalLeavesBindingInCallerOwnership \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: nestedCloseObservesStopBeforeDeliveryReachesParent \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: terminalWakeFailureSealsOnlyAfterRealRelease \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: delegatedWakeFailureWaitsForAuthorityAndReturnsScope \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: registeredTerminalClockRejectsSelfWaitButAllowsIndependentJoin \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: terminalCancelWakeRejectsSavedWaitAndReportsProgramOverIO \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: terminalWakeIOKeepsStopReleaseAndChildProgressInOrder \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: terminalClockRejectsItsStopDependentReadButWaitsForSiblingRead \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: terminalClockMayWaitForSameFileAlreadySealedOnAnotherExecution \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: terminalClockRefusesUndecidedReadThatLaterSucceedsOnSameFile \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: closeContextReportsItsRequesterNotTheAssembly \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: preCancelledCloseStillCarriesItsLatchedStop \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: retirementRegistrationErrorUnregistersScope \('),
         ('core-lifecycle-tests', r'^cjpm test success$'),
         ('pipe-lane', r'^ok   write close after half-close completed status=0 count=0$'),
         ('pipe-lane', r'^ok   write close did not release the reused descriptor$'),
         ('pipe-lane', r'^ok   write close was consumed once$'),
         ('pipe-lane', r'^ok   the next ordinary request still saw the armed allocation failure$'),
         ('pipe-lane', r'^ok   native terminal reservation refused with ENOMEM before ownership$'),
         ('pipe-lane', r'^ok   reservation ENOMEM preserved caller fd and blocking flags$'),
         ('pipe-lane', r'^ok   the caller could still transfer through the same pipe after ENOMEM$'),
         ('pipe-lane', r'^ok   retry prepared that same descriptor$'),
         ('pipe-lane', r'^ok   provisional detach restored blocking flags without closing$'),
         ('stream-pipe-reserved-close', r'^\[olstream\] ack key=2 op=4$'),
         ('stream-pipe-reserved-close', r'^\[olstream\] request allocation refused key=3 op=1 errno=12$'),
         ('stream-pipe-reserved-close', r'^\[stream\] pipe-terminal fd=\d+ close=closed repeat=closed reused-fd=open refusal=original eof=0$')],
        'The host reserves terminal state and result storage before attach; timer, worker rollback, TaskScope failure, and sequence exhaustion have separate assertions. Native pipe close uses its one-shot reservation after half-close; an armed allocation failure survives until the next ordinary request, and the reused descriptor stays open.'),
    'SR-EXIT': (
        ['stream-exit-standalone', 'exit-lane'],
        [('exit-lane', r'^EXIT PROBE PASS checks=30 failures=0 quiescent=1 joined=1 destroyable=1$'),
         ('exit-lane', r'^queued exit pending=1 early-ack=busy record=80,q destroyable=1$'),
         ('stream-exit-standalone', r'^\[stream\] standalone-exit tcp result=Closed\(0\) local-open=0 peer-open=1$')],
        'The native exit barrier witnesses QUIESCENT before JOINED and DESTROYABLE with all 30 assertions. The standalone TCP driver also retires a live read and actually destroys the engine while the idle peer descriptor remains open.'),
    'P0-02': (
        ['probe-surface', 'core-lifecycle-tests'],
        [('probe-surface', r"undeclared type name 'CompletionStorage'"),
         ('probe-surface', r'ProviderEngine\(limits, clock, storage: None\)'),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: terminalResultReservationsFailBeforeAttach \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: mixedFileStreamShutdownUsesReservedResults \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: reservedOperationSurvivesFutureReservationRefusal \('),
         ('core-lifecycle-tests', r'^cjpm test success$')],
        'The production consumer cannot name or inject the core completion-reservation policy. Test-only refusal remains in core unit tests and covers pre-attach ownership plus mixed shutdown.'),
    'FS-PUBLISH': (
        ['fs-publish'],
        [('fs-publish', r'^\[publish\] early replace=false retries=14 foreign=2 chains=7$'),
         ('fs-publish', r'^\[publish\] early replace=true retries=14 foreign=2 chains=7$'),
         ('fs-publish', r'^\[publish\] callback aborts=6 attached=4$'),
         ('fs-publish', r'^\[publish\] partial=2 committed=0 original=kept temporary=0$'),
         ('fs-publish', r'^\[publish\] create-race=refused replace=1 rechecked=1$'),
         ('fs-publish', r'^PASS fs-publish$')],
        'Both modes preserve early errors, foreign entries and retries; partial writes and racing creation do not publish.'),
    'PROC-TOOL': (
        ['process-tool-run'],
        [('process-tool-run', r'^\[tool\] stdout=5 stderr=3 retained=3,0 overflow=1 end=Finished$'),
         ('process-tool-run', r'^\[tool\] term=1 kill=1 reaped=1 after-release=0$'),
         ('process-tool-run', r'^PASS process-tool-run$')],
        'Exact limits permit truncation; TERM then KILL precede release and one actual reap.'),
    'PROC-ARGS': (
        ['process-argument-boundaries', 'process-literal', 'process-admission'],
        [('process-argument-boundaries', rf'^\[process\] invalid={field} pipe2=0 spawn=0$')
         for field in ('manual-empty', 'capture-empty', 'relative', 'empty-argv0', 'nul-path', 'nul-argv0',
                       'nul-arg1', 'nul-arg2', 'nul-arg3', 'empty-env-name', 'equals-env-name',
                       'nul-env-name', 'nul-env-value')] +
        [('process-argument-boundaries', rf'^\[process\] literal-frames explicit={mode} argv=4 stage-snapshot=true exit=127$')
         for mode in ('true', 'false')] +
        [('process-argument-boundaries', r'^\[process\] missing-stage=0 errno=2$'),
         ('process-literal', r'^\[process\] literal argv=verified env=explicit exact=3 plus-one=4 zero-caps=verified empty=0 exit=37$'),
         ('process-admission', r'^\[process\] full-plan refusal=Busy partial-launch=stage1,ENOENT retained-child-exit=23$')],
        'Each invalid entry leaves both process pipe2 and spawn counters unchanged. Child length frames prove exact UTF-8 argv/environment, both snapshots, and actual exit 127 distinct from ENOENT.'),
    'PROC-ADMIT': (
        ['process-native', 'process-admission'],
        [('process-admission', r'^\[process\] full-plan refusal=Busy partial-launch=stage1,ENOENT retained-child-exit=23$'),
         ('process-native', r'^partial-launch=2 started=1 original-exit=23 reaps=1$'),
         ('process-native', r'^launch-bytes=16384 contended=EAGAIN oversize=E2BIG spawned=0$'),
         ('process-native', r'^free-witness clear-only-refused=1 physical=3/3$'),
         ('process-native', r'^launch-byte-reuse=1 in-flight=EAGAIN refunded-at-classification=1 freed=3/3 reaps=1$'),
         ('process-native', r'^partial-release blocks-before=3 blocks-after=0 freed=3/3$'),
         ('process-native', r'^partial-slot-reuse=1 held=1 successor=1 racing=EAGAIN$'),
         ('process-native', r'^partial-retire original-exit=23 reaps=2 unowned=0$'),
         ('process-native', r'^vector-split stages=2 shared=64 second=E2BIG spawns=0$'),
         ('process-native', r'^admission-priority saturated=E2BIG fitting=EAGAIN retired=E2BIG malformed=EINVAL$'),
         ('process-native', r'^record-credit pids-free=2 queued=10 refusal=EAGAIN pipe2=0 spawn=0 taken=1 successor=admitted exits=0,0/0,0/1 reaps=5$'),
         ('process-admission', r'^\[process\] individual close ended=3 reaped=1 slot-reused=1$')],
        'Whole-plan reservation refuses before any spawn. The downstream launch barrier consumes the measured upstream EAGAIN at full OS pipe capacity; relay proves full delivery and original reaps return the quota.'),
    'NET-TCP': (
        ['network-kernel', 'net-loopback', 'net-public-close', 'net-public-delivery', 'net-delivery-witness',
         'net-close-staged', 'net-settlement', 'net-cleanup', 'net-stream-parity', 'net-sse-deadline',
         'stream-wire-parity', 'net-read-shutdown', 'stream-lane'],
        [('net-read-shutdown', r'^\[read-shutdown\] dial=Some accept=Some alias=once pending=Busy\(0\) async=Closed\(0\) direct=Closed\(0\) empty=Closed\(0\) peer=c EOF=0 both=open prefix=Closed\(1\)$'),
         ('net-read-shutdown', r'^\[read-shutdown\] adopt=None pipe=None combined=Some credit=Busy\(0\) recovered=ok reverse=ok$'),
         ('net-read-shutdown', r'^\[read-shutdown\] write=Busy\(0\),x,FIN reverse=a55aa5 pending=Busy\(0\),Cancelled\(0\) empty=Closed\(0\) tools=ok explicit=closed$'),
         ('net-read-shutdown', r'^\[read-shutdown\] stopped=Cancelled\(0\) clock=refused injected=EIO\(5\) preserved=read retry=once$'),
         ('net-read-shutdown', r'^\[read-shutdown\] ack=held cleanup=original empty-before=0 nonempty-before=Busy\(0\) retired=Closed\(0\) repeat=no-call$'),
         ('net-read-shutdown', r'^\[read-shutdown\] before-claim=no-syscall after-claim=once after-syscall=once concurrent=Busy\(0\) option=Busy\(0\) write=w ledger=0,0$'),
         ('net-read-shutdown', r'^\[read-shutdown\] close=waited engine=Closed\(0\) reused=open$'),
         ('stream-lane', r'^PROBE PASS$'),
         ('stream-wire-parity', r'^\[wire\] hosts=old,new,stable expired=TimedOut\(0\) dns=2 attempts=2 transfer=3,2 endpoints=stable$'),
         ('network-kernel', r'^ok\s+tcp: the accepted descriptor delivered the real bytes$'),
         ('network-kernel', r'^ok\s+tcp: listening descriptor is nonblocking and close-on-exec$'),
         ('network-kernel', r'^ok\s+tcp: dialed descriptor is nonblocking and close-on-exec$'),
         ('network-kernel', r'^ok\s+tcp: accepted descriptor is nonblocking and close-on-exec$'),
         ('network-kernel', r'^ok\s+tcp options: second listener reports SO_REUSEPORT enabled$'),
         ('network-kernel', r'^ok\s+tcp: listener descriptor really closed$'),
         ('network-kernel', r'^ok\s+close-accept: the class is Closed, not a descriptor error \(status=-3\)$'),
         ('network-kernel', r'^ok\s+ownership: original listener closed after rollback$'),
         ('network-kernel', r'^ok\s+ownership: kernel still holds the original listening port before request rollback$'),
         ('network-kernel', r'^ok\s+ownership: kernel released the original port before freeing the endpoint handle$'),
         ('network-kernel', r'^ok\s+quiesce: the manager evaluated empty queues and waited for the taken record$'),
         ('network-kernel', r'^ok\s+quiesce: the outstanding record was acknowledged$'),
         ('network-kernel', r'^ok\s+quiesce: destroy is refused while an acknowledged handle is still allocated$'),
         ('net-loopback', r'^\[net\] tcp endpoints=reciprocal listener=Closed admitted=live fin=a,EOF reverse=b$'),
         ('net-stream-parity', r'^\[parity\] tcp-chunk=1,65536 invalid=4 duplex=ok quota=Busy\(0\) recovered=exact$'),
         ('net-stream-parity', r'^\[parity\] backlog=bounded bind=Cancelled,TimedOut,EADDRINUSE connect=Cancelled\(0\) recovered=u$'),
         ('net-stream-parity', r'^\[parity\] accept=Cancelled\(0\),TimedOut\(0\) recovered=r$'),
         ('net-stream-parity', r'^\[parity\] overlap=submitted:2 distinct=2 delivery=a,b$'),
         ('net-sse-deadline', r'^\[sse\] get=1 parent=100ms retry=1000ms reconnects=0 requests=0 buffers=0 alarms=0$'),
         ('net-sse-deadline', r'^\[sse\] post=1 event=x chunk=UnexpectedEof\(0\) reconnects=0 requests=0 buffers=0$'),
         ('net-stream-parity', r'^\[parity\] udp=clamped effective=8192,8192 ttl=255,0 ipv6-hops=255 prefix=1 stopped=no-effect$'),
         ('net-stream-parity', r'^\[parity\] accept-close=Closed\(0\) next=Closed\(0\)$'),
         ('net-stream-parity', r'^\[parity\] empty=0,0 exact=5,3 peer=EOF endpoints=reciprocal$'),
         ('net-stream-parity', r'^\[parity\] record=16384 first=partial echo=exact subrange=1\.\.4 guards=both$'),
         ('net-stream-parity', r'^\[parity\] observed=one-winner route=correlated payload=11,22 fin=1 endpoints=stable$'),
         ('net-stream-parity', r'^\[parity\] read=TimedOut\(0\),Cancelled\(0\) resumed=33 competitor=Busy\(0\) active=v$'),
         ('net-stream-parity', r'^\[parity\] half-close=a,FIN reverse=b$'),
         ('net-stream-parity', r'^\[parity\] abort-first=true pending=Closed\(0\) next=Closed\(0\)$'),
         ('net-stream-parity', r'^\[parity\] abort-first=false pending=Closed\(0\) next=Closed\(0\)$'),
         ('net-public-close', r'^\[net\] close-contended closers=2 live=Busy stop=Closed transferred=0 third=returned quota=2,2\+1=Busy delivery=none$'),
         ('net-close-staged', r'^\[net\] staged-accept fenced=Closed close-pending=true submit=Closed\(0\) errno=125 reused=2$'),
         ('net-close-staged', r'^\[net\] close-followers live=Busy closers=2 follower=waiting both-pending=true original=Closed\(0\)$'),
         ('net-settlement', r'^\[net\] settlement descriptor=bidirectional refusals=3 successor=admitted shutdown=fenced$'),
         ('net-cleanup', r'^\[net\] cleanup success-fault=not-delivered peer-eof=0 failure-fault=Closed\(0\)-kept reentrant-close=returned lease=held-in-callback successor=delivered scope=exited$'),
         ('net-public-delivery', r'^\[net\] shutdown-delivery admission=Closed delivered=ab/cd peer-eof=0 own-close=Closed$'),
         ('net-public-delivery', r'^\[net\] shutdown-delivery clock=shared-before,shared-after$'),
         ('net-delivery-witness', r'^\[net\] delivery-witness stops=6 raw=3 binding=3 committed=2 reuse=admitted peer-eof=6$')]
        + [('net-delivery-witness', r'^\[net\] handoff ' + re.escape(event) + '$') for event in (
            'pre-adopt side=connect stop=Cancelled raw=1 binding=0 peer-eof=1',
            'pre-adopt side=connect stop=TimedOut raw=1 binding=0 peer-eof=1',
            'pre-adopt side=accept stop=Cancelled raw=1 binding=0 peer-eof=1',
            'adopted-before-commit side=accept stop=Cancelled raw=0 binding=1 peer-eof=1',
            'adopted-before-commit side=accept stop=TimedOut raw=0 binding=1 peer-eof=1',
            'adopted-before-commit side=connect stop=TimedOut raw=0 binding=1 peer-eof=1',
            'sealed-before-detach side=connect stop=Cancelled raw=1 binding=0 peer-eof=1',
            'sealed-before-detach side=accept stop=Cancelled raw=1 binding=0 peer-eof=1',
            'detached-before-decision side=connect stop=TimedOut raw=1 binding=0 peer-eof=1',
            'detached-before-decision side=accept stop=TimedOut raw=1 binding=0 peer-eof=1',
            'sealed-before-detach side=connect stop=ignored failure=Other(0) native=111 raw=0 binding=0',
            'detached-before-decision side=connect stop=ignored failure=Other(0) native=111 raw=0 binding=0',
            'seal-gap reuse=both duplex=ab/ba fin=1',
            'committed side=connect stop=ignored duplex=ab/ba fin=1',
            'committed side=accept stop=ignored duplex=ab/ba fin=1')],
        'TCP acquisition, reciprocal endpoints, independent listener release and bidirectional data after half-close on real sockets.'),
    'NET-UDP': (
        ['network-kernel', 'net-loopback', 'net-public-clock', 'net-retiring-credit',
         'net-shutdown-fence', 'net-completion-fault', 'net-decided-errno',
         'net-registry-witness', 'net-registry-staging-refusal', 'net-hint-read-error', 'net-final-hint'],
        [('network-kernel', r'^ok\s+udp: MSG_TRUNC reported the copied prefix and the full length \(count=8 value=64\)$'),
         ('network-kernel', r'^ok\s+udp: a zero-byte datagram is a success with count 0 and length 0 \(count=0 value=0\)$'),
         ('network-kernel', r'^ok\s+udp: a zero-capacity receive copies nothing but reports length 5 \(count=0 value=5\)$'),
         ('network-kernel', r'^ok\s+udp: the sixteenth control read returned EINTR$'),
         ('net-hint-read-error', r'^\[net\] storage-fault pin=retired sealed=original datagrams=ab destroy=1 replay=same$'),
         ('net-final-hint', r'^\[net\] final-hint-report peer-EOF=0 shutdown=Error observers=2 same=true destroy=1 rebind=3$'),
         ('net-hint-read-error', r'^\[net\] hint-read-error native-first-report=Error read=EOF observers=2 receive=Closed\(0\) sentinel=5859 rebind=ok$'),
         ('network-kernel', r'^ok\s+cancel: the datagram body is intact after the cancelled generations$'),
         ('network-kernel', r'^ok\s+cap: permanent oversize is E2BIG even with no free slot \(handle=NULL error=-7\)$'),
         ('network-kernel', r"^ok\s+foreign: owner received exactly the peer's three bytes and source$"),
         ('network-kernel', r'^ok\s+foreign: only the receiving engine can return the reservation$'),
         ('net-loopback', r'^\[net\] udp stopped=unchanged trunc=2/6 empty=0/0 successor=z zero-capacity=0/2 source=exact$'),
         ('net-retiring-credit', r'^\[net\] retiring-credit cleanup=held contender=Busy\(0\) oversized=LimitExceeded\(0\) datagrams=ab source=exact$'),
         ('net-shutdown-fence', r'^\[net\] staged-shutdown held=Busy fence=Closed withdrawn=1 destination=5858 next=Closed,Closed managed-wait=fenced,undecided=0,staging>0 hint-reads=1->1 wake=managed-monitor$'),
         ('net-shutdown-fence', r'^\[net\] staged-stop-order cancel-then-fence=Cancelled\(0\) destination=5859 shutdown=joined$'),
         ('net-shutdown-fence', r'^\[net\] staged-stop-order fence-then-cancel=Closed\(0\) destination=5859 shutdown=joined$'),
         ('net-shutdown-fence', r'^\[net\] staged-stop-order fence-then-sampled-expiry=Closed\(0\) destination=5859 shutdown=joined$'),
         ('net-completion-fault', r'^\[net\] completion-fault reader-EOF=1 receive=Closed sentinel=5858 shutdown=Faulted native=32$'),
         ('net-decided-errno', r'^\[net\] recvmsg-injected=ECANCELED result=Other\(0\) native=125 sentinel=585858 next=xyX source=exact$'),
         ('net-registry-witness', r'^\[net\] registry-witness parked=1 observed-delta=1 registered-delta=1 quota=Busy-while-parked,admitted-after first=a/1 successor=b/1$'),
         ('net-registry-staging-refusal', r'^\[net\] registry-staging-refusal fence=Closed submit=Closed\(0\) errno=125 observed-delta=0 registered-delta=0 quota=reused-2 registry-live=0 shutdown=ok$'),
         ('net-final-hint', r'^\[net\] final-hint peer-EOF=0 shutdown=Faulted\(0\) errno=32 observers=2 same=true original=Closed\(0\) sentinel=5859 rebind=ok$'),
         ('net-public-clock', r'^\[net\] clock shared=streams foreign=refused registered=exact expired=TimedOut\(0\) sentinel=5858 next=kl/2 source=exact$')]
        + [('net-hint-read-error', r'^\[net\] hint-read-error ' + re.escape(event)
            + r' observers=2 receive=Closed\(0\) sentinel=5859 rebind=ok$') for event in (
            'IOException=original,-8,74,7,cause read=byte', 'Exception=original read=byte',
            'Error=original read=byte', 'native-first=Faulted,32,0 read=EOF')],
        'UDP keeps single datagrams, the exact kernel source, copied prefix, true original length, and unchanged destination suffix; a cancelled receive does not consume the successor.'),
    'NET-SYSTEM-RESOLVER': (
        ['resolver-kernel', 'resolver-notify-fault', 'resolver-result-status', 'resolver-late-temporary',
         'resolver-late-candidates'],
        [('resolver-kernel', r'^ok\s+' + re.escape(event) + '$') for event in (
            'two staged requests count as live only',
            'drain claim window counts one running request',
            'submit adds one queued request beside the running one',
            'engine stop does not end running or queued work',
            'drained and acked work clears the snapshot',
            'each concurrent record belongs to its own request',
            'an unresolvable name reports UNRESOLVED with its raw EAI code',
            'no getaddrinfo call was made for the stopped request',
            'the same engine and worker resolve after a stopped request',
            'only the reused lookup reached getaddrinfo',
            'the real lookup was made exactly once',
            'latched stop overrides the real result',
            'overridden result publishes no address',
            'engine stop performed no lookup', 'reuse: joined stage reached', 'reuse: engine destroyed',
            'send reports EPIPE exactly once', 'hard notification failure fences admission',
            'disconnected notification preserves original 127.0.0.1:754',
            'manager waits for the original acknowledgement before quiescence', 'disconnected: engine destroyed')]
        + [('resolver-notify-fault', r'^\[resolver\] hint=EPIPE original=127\.0\.0\.1:754 next=Closed repeated=same$'),
           ('resolver-notify-fault', r'^\[resolver\] storage-fault worker=1 lookup=original destroy=1 replay=same$'),
           ('resolver-notify-fault', r'^\[resolver\] hint-report lookup=127\.0\.0\.1:756 next=Closed shutdown=Error destroy=1 replay=same$'),
           ('resolver-notify-fault', r'^\[resolver\] staging-expiry=TimedOut\(0\) callback=held lookup=0 successor=86$')]
        + [('resolver-result-status', rf'^\[resolver-status\] {name} native=-?\d+ system={errno}$')
           for name, errno in (('name', '0'), ('no-data', '0'), ('temporary', '0'), ('family', '0'),
                               ('system', '[1-9][0-9]*'), ('unknown', '0'))]
        + [('resolver-result-status', r'^\[resolver-fixture\] no-data list freed$'),
           ('resolver-late-temporary', r'^ok\s+stopped lookup preserves raw status -\d+ without publishing a lookup failure class$')]
        + [('resolver-late-temporary', r'^ok\s+' + re.escape(event) + '$') for event in (
            'timeout latched after the call', 'overridden result publishes no address', 'record acknowledged',
            'record freed', 'case: joined stage reached', 'case: engine destroyed')]
        + [('resolver-late-candidates', '^' + re.escape(event) + '$') for event in (
            '[resolver-fixture] ordered requested=any candidates=3', '[resolver-fixture] candidates list freed',
            'ok   cancellation latched after the call', 'ok   overridden result publishes no address',
            'ok   overridden result publishes no duplicates', 'ok   record acknowledged', 'ok   record freed',
            'ok   case: joined stage reached', 'ok   case: engine destroyed')]
        + [('resolver-result-status', r'^\[resolver-detail\] ' + re.escape(event) + '$') for event in (
            'ordered=v6,v4 duplicate=1 prefix=1,2 scopes=7,9 snapshot=owned',
            'localhost=loopback queried-host=localhost expiration=absent',
            'distinct-owners localhost=idle shutdown=frozen',
            'bounds=invalid-app-and-engine shutdown=repeat closed=both')],
        'Separates native stop and quiescence, hint failures, and stable system DNS status with exact libc witnesses. Managed selection and link isolation use the packaging gate.'),
    'PROC-ADMIT-IO': (
        ['process-six-lanes', 'process-close-ownership', 'process-single-session'],
        [('process-six-lanes', rf'^\[process\] six-directions=6 bytes=49152 duplicate=Busy third=Busy zero-spawn=true control={control}$')
         for control in ('true', 'false')]
        + [('process-close-ownership', r'^\[process\] io-constructor rejected=4 chunk=4097 bytes-1=1 credit-1=1 bind-1=1$'),
           ('process-single-session', r'^\[process\] single-capacity stdin=8193/4096 stdout=4097 stderr=4097 full=EAGAIN,EAGAIN exit=34$')],
        'N=1 independently rejects a short byte, credit or binding reservation and oversized payload. N=2 exercises all six directions and independent terminal control.'),
    'PROC-CAPTURE-BUDGET': (
        ['process-capture-budget', 'process-close-ownership'],
        [('process-capture-budget', r'^\[process\] budget charge=8198 sessions=2 third=Busy reclaimed=reused input=LimitExceeded aggregate=LimitExceeded percall=LimitExceeded invalid=3 below-floor=refused floor=8192 wide-total=1048576 retained=3,2 zero-spawn=true$'),
         ('process-close-ownership', r'^\[process\] allocation refusal=injected original=true pipe2=0 spawn=0 charge=returned reused=1 slots=0$')],
        'A held coordinator keeps its charge after publication. Two exact charges fit despite a larger caller total; refusals start no children. Original allocation failure returns all reservations.'),
    'PROC-ATTACH': (
        ['process-attach-rollback', 'process-commit-stop', 'process-admission', 'process-inheritance', 'core-lifecycle-tests'],
        [('process-attach-rollback', r'^\[process\] attach rollback original=true stdin=\d+ stdout=\d+ stderr=\d+ closed=3 reaps=1$'),
         ('process-commit-stop', r'^\[process\] rollback-fds capture=true earlier=true reused=3 marker=EOF$'),
         ('process-admission', r'^\[process\] shutdown EOF-exit=23 originals-reaped=true handles=closed next=Closed$'),
         ('process-inheritance', r'^inherit-signals mode=open child=PIPE,CHLD:default,unblocked USR1=blocked host=unchanged$'),
         ('process-inheritance', r'^inherit-signals mode=closed child=PIPE,CHLD:default,unblocked USR1=blocked host=unchanged$'),
         ('process-inheritance', r'^inherit-ok mode=open leaked=\d+=EBADF stray=0 pipes=1 blocking=1 child-fds=0,1,2 parent=nonblocking unrelated=usable reaps=1 collision=0x0 low=\d+ exit=0$'),
         ('process-inheritance', r'^inherit-ok mode=closed leaked=\d+=EBADF stray=0 pipes=1 blocking=1 child-fds=0,1,2 parent=nonblocking unrelated=usable reaps=1 collision=0x[1-7] low=0 exit=0$'),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: streamViewRefusalLeavesBindingInCallerOwnership \(')],
        'Attach fails after the first adopted pipe. The initiating error has identical object identity; the adopted and untouched parent endpoints retire and the original child is reaped. Shutdown sends original stdin EOF.'),
    'PROC-ATTACH-STOP': (
        ['process-commit-stop', 'process-native'],
        [('process-commit-stop', rf'^\[process\] final-commit capture={capture} commit-first={won} earlier={earlier} child=EOF reaps=1$')
         for capture, won, earlier in [('false', 'false', 'false'), ('false', 'true', 'false'),
             ('true', 'false', 'false'), ('true', 'true', 'false'), ('true', 'false', 'true')]]
        + [('process-commit-stop', r'^\[process\] prestart-await=refused activated=1 stdout=K stderr=K exit=0 reaped=true$'),
           ('process-native', r'^stage-claim started=1 detail=-ECANCELED spawns=1 reaps=1$')],
        'Manual and capture final commit arbitrate against the same fence. Rollback releases all ends and reservations before child exit, keeps an earlier attachment failure, and never claims the next stage after a fenced spawn.'),
    'PROC-NATIVE-RETIRE': (
        ['process-retirement'],
        [('process-retirement', rf'^init-failure={site} errno=11 mutex-live=0 cond-live=0 created=1 joined=1$')
         for site in ('slot-mutex', 'slot-cond', 'slot-thread')]
        + [('process-retirement', r'^last-plan=held manager=parked ack=EBUSY freed=1 joined=1 destroyed=1$'),
           ('process-retirement', r'^stage=stop-first launch=-125 index=0 spawn=0$'),
           ('process-retirement', r'^stage=mask-error launch=11 index=0 spawn=0$'),
           ('process-retirement', r'^stage=error-first launch=12 index=0 spawn=0$')],
        'Partial construction unwinds only initialized locks and actual threads. The last plan wakes a waiting manager. An unclaimed stage reports the first stop or preparation failure.'),
    'PROC-EXIT': (
        ['process-late-eof', 'process-native', 'process-exit-windows'],
        [('process-late-eof', r'^\[process\] original-exit=17 originally-reaped=true$'),
         ('process-late-eof', r'^\[process\] inherited-writer prefix=pre,post eof=0$'),
         ('process-late-eof', r'^\[process\] original-signal=15$'),
         ('process-native', r'^early-reap=1 output-after-reap=3,2 eof=0$'),
         ('process-exit-windows', r'^\[process\] exit-window both-eof stdout=H stderr=H both-eof=1 stdin=R,Q exit=Exited\(7\) gate=held reaps=1$')]
        + [('process-exit-windows', rf'^\[process\] exit-window lane={lane} target=H other-eof=0 pending=1 exit=Exited\(5\) gate=held reaped-before=0 target-eof=0 extra=0 reaps=1$')
           for lane in ('stdout', 'stderr')]
        + [('process-exit-windows', rf'^\[process\] exit-window hold lane={lane} target=H other-eof=0 pending-before-R=1 alive-after-R=1 target-eof=0 extra=0 exit=Exited\(7\) gate=held reaps=1$')
           for lane in ('stdout', 'stderr')],
        'Each output independently reaches EOF before or after the real stage exit. Both outputs can reach EOF while the child still accepts stdin. Exit and waitpid consumption remain distinct.'),
    'PROC-STOP': (
        ['process-backpressure', 'process-admission', 'process-observers'],
        [('process-backpressure', r'^\[process\] held-child observations=Cancelled,TimedOut$'),
         ('process-backpressure', r'^\[process\] concurrent-pipes stdin=131072 stdout=131072 stderr=131072 exit=34,0$'),
         ('process-observers', r'^\[process\] observers exit,reap=Cancelled\(0\),TimedOut\(0\),survived stdin=open exited=23 pre-reap=1 parked-reaps=0 late=Exited\(23\) reaps=1$'),
         ('process-admission', r'^\[process\] full-plan refusal=Busy partial-launch=stage1,ENOENT retained-child-exit=23$')],
        'Cancellation and expiry affect only their observers. The held child is released after both retire; the original capture and manual wait still report real results.'),
    'PROC-REAP': (
        ['process-native', 'process-admission', 'process-wait'],
        [('process-native', r'^wait-policy=SIG_IGN submit=-1 pipe2=0 spawn=0$'),
         ('process-native', r'^wait-policy=SA_NOCLDWAIT submit=-1 pipe2=0 spawn=0$'),
         ('process-native', r'^exit-before-echild exited=23 wait-error=10 reaped=0$'),
         ('process-native', r'^notify-error=32 refused=1 original-exit=23 reaped=1$'),
         ('process-native', r'^pid-credit gated=2 released=1 one-slot=admitted two-slot=EAGAIN$'),
         ('process-native', r'^record-credit pids-free=2 queued=10 refusal=EAGAIN pipe2=0 spawn=0 taken=1 successor=admitted exits=0,0/0,0/1 reaps=5$'),
         ('process-wait', r'^waitid-gated exit=23 reaped-before=0 sibling-reaped=1 parked-credit=1 released-reaps=1 free=2$'),
         ('process-native', r'^consumed-echild exit=23 wait-error=10 reaped=0 sibling=joined$'),
         ('process-admission', r'^\[process\] shutdown EOF-exit=23 originals-reaped=true handles=closed next=Closed$')],
        'Per-PID kernel wait confirms the original reaping. SIGCHLD auto-reap is refused; unexpected ECHILD stays distinguishable from REAPED and the native manager still proves its own join.'),
    'PROC-REAP-FAULT': (
        ['process-wait', 'process-native', 'process-observers', 'process-wait-fence'],
        [('process-native', rf'^wait-policy={policy} submit=-1 pipe2=0 spawn=0$')
         for policy in ('SIG_IGN', 'SA_NOCLDWAIT')]
        + [('process-wait', r'^echild-stolen exit=none wait-error=10 retry=0 fenced=1$'),
           ('process-wait', r'^echild-consumed exit=23 wait-error=10 reaped=0 poisoned-credit=1 fenced=1$'),
           ('process-wait-fence', r'^\[process\] ownership-fence lost=ECHILD stolen=1 healthy=23 held-reaps=0 callers=2 returned=0 released-reaps=1 repeated=same$'),
           ('process-observers', r'^\[process\] observers fault-before exit=none reap-error=ECHILD same-object=true next=Closed\(0\)$'),
           ('process-observers', r'^\[process\] observers fault exit=23 reap-error=ECHILD reaped=false same-object=true next=Closed\(0\) consumed=1$')],
        'A stolen PID does not produce an exit; an already sealed exit survives ECHILD. Public waits and shutdown retain the original ownership error.'),
    'PROC-CAPTURE': (
        ['process-backpressure', 'process-literal', 'process-capture-progress', 'core-lifecycle-tests', 'process-observers'],
        [('process-literal', r'^\[process\] literal argv=verified env=explicit exact=3 plus-one=4 zero-caps=verified empty=0 exit=37$'),
         ('process-backpressure', r'^\[process\] concurrent-pipes stdin=131072 stdout=131072 stderr=131072 exit=34,0$'),
         ('process-capture-progress', r'^\[process\] merged-stderr=131074 middle=EAGAIN stdout=ok exits=31,42,0$'),
         ('process-observers', r'^\[process\] observers capture stages=1 exit=23 stops=Cancelled\(0\),TimedOut\(0\),survived published-pre-reap=1 ends=released parked-reaps=0 release-reaps=1 reaps=1$'),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: observedCountSaturatesOnlyWhenCrossingTheBound \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: saturatedDrainContinuesToOriginalFailure \('),
         ('core-lifecycle-tests', r'^\s+\[ PASSED \] CASE: writeZeroIsPerRequestWhileProgressIsAggregate \(')],
        'Independent caps, truthful three-stage exits, and exact bytes on merged stderr after the middle child met EAGAIN on the full kernel pipe.'),
    'PROC-SHUTDOWN': (
        ['process-inherited-shutdown', 'process-stream-fault', 'process-fault-sigpipe', 'process-wait-fence'],
        [('process-inherited-shutdown', r'^\[process\] inherited-shutdown direct-reaped=1 pre-shutdown=1 stdout=EngineStopped prefix=pre observed>=3 stderr=0 callers=2 joined-between=1 faults=0$'),
         ('process-inherited-shutdown', r'^\[process\] independent-captures first=held second=17,pre,EngineStopped parked-callers=2 reaps-before=1 first-exit=23 reaps-after=2$'),
         ('process-stream-fault', r'^\[process\] stream-fault kind=Faulted native=[1-9]\d* shared=1 stdout=EngineStopped gated-exit=23 healthy-exit=0 callers=2 reaps=3$'),
         ('process-wait-fence', r'^\[process\] ownership-fence lost=ECHILD stolen=1 healthy=23 held-reaps=0 callers=2 returned=0 released-reaps=1 repeated=same$'),
         ('process-fault-sigpipe', r'^\[process\] final-wake sample=empty peer=EPIPE shutdown=32 repeated=same$'),
         ('process-fault-sigpipe', r'^\[process\] fault-signal prefix=pre signal=13 waitpid-held=2 returned=0 own-reaps=2 external=tcp:z,process:ok$')],
        'A descendant holds stdout beyond the real reap and capture completion. Both shutdown callers wait across task/reference return. On a real sibling notification fault, kernel SIGPIPE is visible while waitpid remains held, and independent TCP/process owners still work.'),
    'PROC-CAPTURE-FAULT': (
        ['process-capture-progress', 'process-capture-fault', 'core-lifecycle-tests', 'stream-half-compete'],
        [('process-capture-progress', r'^\[process\] stdin-accepted=\d+ errno=32 failed-request=0 out=3 err=4 exit=37$'),
         ('stream-half-compete', r'^\[stream\] shared-abort release=5 observers=2 same-object=true$'),
         ('process-capture-fault', r'^\[process\] capture read-prefix=3 terminal=5,3 release=5,0 sibling=4 overflow=true exit=37$'),
         ('process-capture-fault', r'^\[process\] capture failure-fd=\d+ closed=true reaps=1$')]
        + [('core-lifecycle-tests', rf'^\s+\[ PASSED \] CASE: {case} \(')
           for case in ('releaseSupersessionIsNotAPhysicalFault', 'refusedFeedIsNotAZeroWrite',
                        'refusedRequestKeepsTrustedPrefixAndIdentity', 'refusedRequestPreservesProgramErrorIdentity',
                        'stopNeverRewritesARealEndIntoEofOrBack')],
        'One post-read delivery error carries the exact same request’s bytes; a real stdin pipe closure after partial acceptance retains EPIPE. Local release, sibling overflow and actual stage exits remain independent.'),
}

def process_native_trace_ok():
    text = (root / runs['process-native']['log']).read_text()
    pressure = re.findall(r'^upstream-eagain=(\d+) capacity=(\d+) downstream-spawn=1$', text, re.MULTILINE)
    relay = re.findall(r'^relay=(\d+) exact=1 eof=0 waits=2 reaps=2 reused=1$', text, re.MULTILINE)
    return (len(pressure) == len(relay) == 1 and int(pressure[0][0]) > 0
            and pressure[0][0] == pressure[0][1] and int(relay[0]) == int(pressure[0][0]) + 1)


def process_attach_trace_ok():
    text = (root / runs['process-attach-rollback']['log']).read_text()
    record = re.search(r'^\[process\] attach rollback original=true stdin=(\d+) stdout=(\d+) stderr=(\d+) closed=3 reaps=1$',
                       text, re.MULTILINE)
    if not record or len(set(record.groups())) != 3:
        return False
    stdin, stdout, stderr = record.groups()
    return (count('process-attach-rollback', rf'^\[olstream\] endpoint close fd={stdin} status=0$') == 1
            and count('process-attach-rollback', rf'^\[olstream\] endpoint close fd=({stdout}|{stderr}) ') == 0
            and count('process-attach-rollback', rf'^\[process\] raw-close fd={stdin} ') == 0
            and all(count('process-attach-rollback', rf'^\[process\] raw-close fd={fd} status=0$') == 1
                    for fd in (stdout, stderr)))


def process_stdin_trace_ok():
    text = (root / runs['process-capture-progress']['log']).read_text()
    split = re.split(r'^\[process\] stdin-accepted=(\d+) errno=32 failed-request=0 out=3 err=4 exit=37$',
                     text, flags=re.MULTILINE)
    if len(split) != 3:
        return False
    accepted = int(split[1])
    writes = re.findall(r'^\[olstream\] write fd=(\d+) key=(\d+) bytes=(\d+)$', split[0], re.MULTILINE)
    return (0 < accepted < 131072 and len({fd for fd, _, _ in writes}) == 1
            and len({key for _, key, _ in writes}) == len(writes)
            and sum(int(n) for _, _, n in writes) == accepted)


def process_capture_trace_ok():
    run = 'process-capture-fault'
    text = (root / runs[run]['log']).read_text()
    record = re.search(r'^\[process\] capture failure-fd=(\d+) closed=true reaps=1$', text, re.MULTILINE)
    if not record:
        return False
    fd = record[1]
    return exact_order(run, [
        rf'^\[olstream\] injected read delivery EIO fd={fd} key=\d+ bytes=3$',
        rf'^\[olstream\] endpoint close fd={fd} status=5$',
        r'^\[process\] capture read-prefix=3 terminal=5,3 release=5,0 sibling=4 overflow=true exit=37$',
    ])


rows = []
with (root / 'matrix.tsv').open('w') as destination:
    out = csv.writer(destination, delimiter='\t', lineterminator='\n')
    out.writerow(('id', 'status', 'runtime_logs', 'evidence_or_gap'))
    for number, (status, scenarios, detail) in cases.items():
        names = scenarios.split()
        missing = [name for name in names if name not in runs]
        if missing:
            out.writerow((f'M{number}', 'unexecuted', '', 'Missing scenario(s): ' + ', '.join(missing)))
            rows.append('unexecuted')
            continue
        if any(runs[name]['status'] != 'pass' for name in names) or not trace_ok(number):
            status = 'fail'
            if (number == 10 and runs['foreign-unscoped']['status'] == 'fail:139'
                    and trace_ok(number) and count('foreign-unscoped', r'\bCJ_SchmonPreemptRunning\b') > 0):
                detail = 'Host rejected both callers before I/O; STS runtime then crashed during foreign-thread process teardown.'
        elif number == 34 and count('scope-exit', r'^\[scope\] migrated ') != 2:
            status = 'partial'
            detail = 'Both scope exit paths and B-only cancellation observed; migration was not witnessed on both exit paths.'
        logs = ','.join(runs[name]['log'] for name in names)
        out.writerow((f'M{number}', status, logs, detail))
        rows.append(status)
    for name, (scenarios, expectations, description) in stream_cases.items():
        missing = [scenario for scenario in scenarios if scenario not in runs]
        if missing:
            out.writerow((name, 'unexecuted', '', 'Missing scenario(s): ' + ', '.join(missing)))
            rows.append('unexecuted')
            continue
        not_passing = [scenario for scenario in scenarios if runs[scenario]['status'] != 'pass']
        if not_passing:
            out.writerow((name, 'fail', ','.join(runs[s]['log'] for s in scenarios),
                          'Scenario(s) did not pass: ' + ', '.join(not_passing)))
            rows.append('fail')
            continue
        absent = [scenario for scenario, pattern in expectations if count(scenario, pattern) != 1]
        if absent:
            out.writerow((name, 'fail', ','.join(runs[s]['log'] for s in scenarios),
                          'Expected event missing or duplicated in: ' + ', '.join(absent)))
            rows.append('fail')
            continue
        if ((name in ('PROC-ADMIT', 'PROC-REAP') and not process_native_trace_ok())
                or (name == 'PROC-ADMIT-IO' and count('process-six-lanes',
                    r'^\[qualification\] host refusal=slot key=\d+ free-credits=0 free-bytes=0$') != 2)
                or (name == 'PROC-ATTACH' and not process_attach_trace_ok())
                or (name == 'PROC-CAPTURE-FAULT' and not (process_capture_trace_ok() and process_stdin_trace_ok()))):
            out.writerow((name, 'fail', ','.join(runs[s]['log'] for s in scenarios), 'Missing original process ownership events'))
            rows.append('fail')
            continue
        # Native stderr and managed stdout are independently buffered. Verify
        # each channel's sequence without imposing a cross-channel flush order.
        if name == 'PROC-TOOL' and not exact_order(scenarios[0], [
                rf'^\[tool-control\] event={event} count=1$' for event in range(1, 5)]):
            out.writerow((name, 'fail', runs[scenarios[0]]['log'], 'Missing or misordered group control events'))
            rows.append('fail')
            continue
        if name in ('PROC-EXIT', 'PROC-STOP', 'FS-PUBLISH', 'PROC-TOOL') and not exact_order(scenarios[0], [
                pattern for scenario, pattern in expectations if scenario == scenarios[0]]):
            out.writerow((name, 'fail', runs[scenarios[0]]['log'], 'Misordered observation events'))
            rows.append('fail')
            continue
        if name == 'PROC-STOP' and not exact_order('process-backpressure', [
            r'^\[clock\] scheduled id=1$',
            r'^\[clock\] quiet id=1$',
            r'^\[clock\] scheduled id=2$',
            r'^\[clock\] due id=2$',
            r'^\[clock\] quiet id=2$',
            r'^\[process\] held-child observations=Cancelled,TimedOut$',
        ]):
            out.writerow((name, 'fail', runs['process-backpressure']['log'], 'Missing live cancellation/deadline ordering'))
            rows.append('fail')
            continue
        mixed_check = {
            'SR-MIXED-NOTIFY-FILE': mixed_wake_exit_trace_ok,
            'SR-MIXED-NOTIFY-STREAM': mixed_wake_exit_trace_ok,
            'SR-MIXED-BYTES': mixed_budget_trace_ok,
            'SR-MIXED-CREDIT': mixed_budget_trace_ok,
            'SR-MIXED-BIND': mixed_binding_trace_ok,
            'SR-MIXED-EXIT': mixed_exit_trace_ok,
            'SR-MIXED-INIT': mixed_startup_trace_ok,
            'SR-BUDGET-NATIVE': native_budget_trace_ok,
            'SR-EXIT': standalone_exit_trace_ok,
            'SR-ALLOC': stream_allocation_trace_ok,
            'SR-UNKNOWN': stream_unknown_trace_ok,
            'SR-CLOSE': stream_close_failure_trace_ok,
            'SR-TCP-LINGER': stream_linger_trace_ok,
            'SR-NOTIFY': stream_notify_trace_ok,
        }.get(name)
        if mixed_check and not mixed_check(scenarios[0]):
            out.writerow((name, 'fail', runs[scenarios[0]]['log'], 'Missing or misordered lifecycle events'))
            rows.append('fail')
            continue
        if name == 'SR-CLOCK' and not all(stream_clock_trace_ok(scenario) for scenario in scenarios):
            out.writerow((name, 'fail', ','.join(runs[s]['log'] for s in scenarios), 'Missing or misordered clock registration, firing or quiet'))
            rows.append('fail')
            continue
        if name == 'SR-EOF' and not all(stream_eof_trace_ok(scenario) for scenario in scenarios):
            out.writerow((name, 'fail', ','.join(runs[s]['log'] for s in scenarios), 'Missing or misordered EAGAIN, prefix or EOF'))
            rows.append('fail')
            continue
        if name in ('SR-STOP', 'SR-RETRY') and not all(
                stream_permit_trace_ok(scenario, name == 'SR-RETRY')
                for scenario in scenarios if scenario.startswith('stream-permit-')):
            out.writerow((name, 'fail', ','.join(runs[s]['log'] for s in scenarios), 'Missing or misordered permit, syscall or stop'))
            rows.append('fail')
            continue
        if name == 'SR-RETRY' and (
                count('stream-read-interrupt', r'^\[olstream\] read attempt key=1 ') != 1
                or count('stream-read-interrupt', r'^\[olstream\] read attempt key=2 ') != 2
                or count('stream-write-retries', r'^\[olstream\] write attempt key=2 ') != 1
                or count('stream-write-retries', r'^\[olstream\] write attempt key=4 ') != 2
                or count('stream-write-retries', r'^\[olstream\] write attempt key=5 ') != 2):
            out.writerow((name, 'fail', ','.join(runs[s]['log'] for s in scenarios), 'Interrupted or deferred attempts did not reclaim the permitted syscall count'))
            rows.append('fail')
            continue
        if name == 'SR-AUTHORITY' and not all(stream_dropped_scope_trace_ok(scenario) for scenario in scenarios):
            out.writerow((name, 'fail', ','.join(runs[s]['log'] for s in scenarios), 'Missing or misordered scope-drain, native completion, seal or authority return'))
            rows.append('fail')
            continue
        if name == 'SR-HALF-STOP' and not stream_half_race_trace_ok('stream-half-compete'):
            out.writerow((name, 'fail', ','.join(runs[s]['log'] for s in scenarios), 'Half-close race did not retire its descriptor exactly once'))
            rows.append('fail')
            continue
        if name == 'SR-OBSERVERS' and (
                count('stream-observers', r'^\[olstream\] stop offer key=1 ') != 0
                or count('stream-observers', r'^\[olstream\] submit key=\d+ op=1$') != 2
                or not exact_order('stream-observers', [
                    r'^\[olstream\] submit key=1 op=1$',
                    r'^\[stream\] observers early=pending:3 own-cancel=1 dst=XXX$',
                    r'^\[stream\] observers sealed pending=4 dst=abX ledger=1,4096 late-stop=2$',
                    r'^\[olstream\] submit key=[2-9]\d* op=1$',
                    r'^\[stream\] observers returns=2,2,2,2 own-checkpoint=Cancelled\(0\) next=d ledger=0,0$'])):
            out.writerow((name, 'fail', runs['stream-observers']['log'], 'Observer phases, successor or native stop isolation do not match'))
            rows.append('fail')
            continue
        out.writerow((name, 'pass', ','.join(runs[s]['log'] for s in scenarios), description))
        rows.append('pass')
for status in ('pass', 'partial', 'unexecuted', 'fail'):
    print(f'Matrix {status}: {rows.count(status)}')
sys.exit(1 if 'fail' in rows else 3 if any(s != 'pass' for s in rows) else 0)
