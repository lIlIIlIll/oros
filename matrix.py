"""Map runtime logs to the reviewed matrix without promoting partial cases."""
import csv
import re
import sys
from pathlib import Path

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
    11: ('pass', 'three-observers', 'Three observers are Pending in the held await; all obtain the shared result, only B is cancelled at its next I/O.'),
    12: ('pass', 'smoke capabilities', 'Independent package binds actual files; a missing capability set is rejected before attach.'),
    13: ('pass', 'invalid-retired hm-m13-stale hm-call-context hm-suspendability', 'Host rejects a stale sequence and retired=false, then accepts the current truthful result without changing the old one.'),
    14: ('pass', 'budget-negative hm-m14-attach hm-m14-engine hm-attach-inflight hm-close-stop', 'Independent consumer cannot fabricate/admit before attach; duplicate attach is rejected and original host remains usable.'),
    15: ('pass', 'smoke', 'At write lands at offset 1 and preserves shared cursor.'),
    16: ('pass', 'smoke', 'Seek=5, length=7, close Unit; native counts zero.'),
    17: ('pass', 'invalid-count p2-write-progress', 'Host rejects count mismatches and zero-progress nonempty writes while accepting zero-progress read EOF and truthful failures.'),
    18: ('pass', 'm18', 'Conformance trajectory identifies a misdeclared At read via returned bytes and moved cursor, without a Busy fallback.'),
    19: ('pass', 'nm-m19-close-credit', 'A held business result and B close are concurrently observable with separate credit.'),
    20: ('pass', 'shutdown-full hm-m20-dispatch', 'A request parked in producer invoke (dispatched, not yet published) is settled by its original binding before close/detach. The admitted-but-not-dispatched window is pinned separately; see the gap note when only one window is reported.'),
    21: ('pass', 'budget-negative', 'Independent compiler rejects altering nativeBytes, provider-side admit, and forging an AdmittedRequest.'),
    22: ('pass', 'credit-before-copy', 'A held result prevents a second binding from dispatching; B succeeds after release.'),
    23: ('pass', 'nm-m23-alloc-fail p1-authority', 'Both facades publish the original native allocation failure once with fresh managed completion storage refused; no native activity and the sole credit is reusable.'),
    24: ('pass', 'nm-m24-wake-failure', 'Failed command wake after enqueue leaves the queue responsible; exactly one Cancelled(2) retains the wake diagnostic and real write.'),
    25: ('pass', 'escaped-invoke escaped-invoke-withheld', 'A late trusted record settles once. A permanently withheld record stops admission and retains ownership without completion or teardown until the external watchdog.'),
    26: ('pass', 'm26', 'The public buffered wrapper releases once and rethrows the original program exception after drain I/O; drain program error also releases.'),
    27: ('pass', 'smoke', 'Nonzero write slice has one two-byte copy and peer file shows expected prefix.'),
    28: ('pass', 'stop-order nm-m28-stale-record', 'Cancelled valid prefix is copied once; stale and replayed native records do not touch the new destination.'),
    29: ('pass', 'shared-slot', 'B completes while A is held and global credit is available; Direct competing with Async on A gets Busy without dispatch. Close and bind rollback each release once.'),
    30: ('pass', 'credit-before-copy', 'B rejected by shared bytes with two completion slots until ack and retirement.'),
    31: ('pass', 'nm-m31-zero-syscall timer-quiet p2-async-refusal', 'Pre-stopped Async requests return completed operations without dispatch. Queued stops prevent syscalls and their registrations quiet before publication.'),
    32: ('pass', 'initial-position', 'Import cursor 7, read 2 and fail with 1; At keeps position 10 and neither query emits seek or flush.'),
    33: ('pass', 'm33 p1-close-eio', 'Both facades preserve close/abort results. Normal, pre-cancelled and expired close preserve release EIO in cause order; each resource is released once.'),
    34: ('pass', 'scope-exit observer-isolation', 'CJThread identity and scope survive recorded TID changes; both exit paths wait for the valid read prefix; B-only cancellation leaves A alone.'),
    35: ('pass', 'late-success', 'Late cancellation after native success does not change values; copy/syscall count verified.'),
    36: ('pass', 'nm-m36-byte-peak', 'The after-ack and after-publish windows hold the authority bytes; both token/deadline paths preserve the budget and result.'),
}
assert set(cases) == set(range(1, 37))


def count(run, pattern):
    return len(re.findall(pattern, (root / runs[run]['log']).read_text(), re.MULTILINE))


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
        return (count('nm-m6-notify', r'^\[nm\] M6 wake-unavailable deferred=(?:[2-9]|[1-9]\d+) record-delivered$') == 1
                and count('nm-m6-notify', r'^\[nm\] M6 hard-break fatal=1 host-shutdown=not-scheduled original=pending$') == 1
                and count('nm-m6-notify', r'^\[nm\] M6 admission-stopped refused-as=Closed\(0\) submitted=0 completed=0 acked=0 syscalls=0$') == 1
                and count('hm-m6-admission', r'^\[host-matrix\] host-stop-admission empty=Closed metadata=Closed binding=Closed admitted-preserved$') == 1
                and count('nm-m6-notify', r'^\[nm\] M6 host-admission-stopped empty=Closed metadata=Closed close-and-not-new-binding$') == 1
                and count('nm-m6-notify', r'^\[ol\] ack key=3 status=0 count=2$') == 1
                and count('nm-m6-notify', r'^\[host\] publish key=3$') == 1
                and count('disconnect', r'^\[nm\] M6 phase=wake-unavailable deferred=(?:[2-9]|[1-9]\d+) completions=2 settled-once$') == 1
                and count('disconnect', r'^\[nm\] M6 phase=peer-disconnect admission-stopped bindings-retired joined=1$') == 1
                and count('ne12-init', r'^\[ne12\] handshake-pending consumed=(?:[1-9]|1[0-5]) joined=0$') == 1
                and count('ne12-init', r'^\[ne12\] retirement-ms=([0-9]|[1-9][0-9]{1,2})$') == 1
                and count('ne12-init', r'^\[nm\] M6 NE12 stopped-mid-handshake joined=1 '
                                          r'candidate-retired listener-retired native-freed$') == 1)
    if n == 7:
        return (count('nm-m7-final-join', r'^\[nm\] M7 bindings-settled joined=0 not-destroyable$') == 1
                and count('nm-m7-final-join', r'^\[nm\] M7 join-ready still-not-destroyed$') == 1
                and count('nm-m7-final-join', r'^\[nm\] M7 final-confirmation-consumed joined=1 destroyable$') == 1)
    if n == 23:
        return (all(count('nm-m23-alloc-fail', rf'^\[ol\] injected request allocation failure op=2 key={key}$') == 1
                    and count('nm-m23-alloc-fail', rf'^\[host\] pre-delegation publish key={key}$') == 1
                    for key in (1, 2))
                and count('nm-m23-alloc-fail', r'^\[nm\] M23 facade=async fresh-completion-allocation=refused original-observations=2$') == 1
                and count('nm-m23-alloc-fail', r'^\[nm\] M23 facade=direct fresh-completion-allocation=refused$') == 1
                and count('nm-m23-alloc-fail', r'^\[nm\] M23 preserved-original-exception native-submit=0 ack=0 syscalls=0$') == 1
                and count('nm-m23-alloc-fail', r'^\[nm\] M23 slot-and-credit-reusable$') == 1
                and count('nm-m23-alloc-fail', r'^\[ol\] (submit|ack) key=[12] ') == 0
                and count('p1-authority', r'^\[p1\] authority original-error submit=0 complete=0 ack=0 '
                                         r'syscalls=0 slot-and-credit-reused shutdown=done$') == 1)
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
        return (count('nm-m36-byte-peak', r'^\[nm\] M36 window=after-(ack|publish) retained=[1-9]\d* ') == 2
                and count('nm-m36-byte-peak', r'^\[nm\] M36 peak=[1-9]\d* per-request=buffer\+[1-9]\d*-byte-block returned-to-baseline=0$') == 1
                and count('nm-m36-byte-peak', r'^\[ol\] stop offer key=1 status=-1 won=0$') == 1
                and count('nm-m36-byte-peak', r'^\[clock\] scheduled id=1$') == 1
                and count('nm-m36-byte-peak', r'^\[clock\] quiet id=1$') == 1
                and count('nm-m36-byte-peak', r'^\[clock\] due id=1$') == 0
                and count('nm-m36-byte-peak', r'^\[nm\] M36 window=after-publish old-deadline-crossed$') == 1
                and count('nm-m36-byte-peak', r'^\[nm\] M36 second-binding-recovered ') == 1)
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
        return (count('shared-slot', r'^\[ol\] bound file released ') == 3
                and count('shared-slot', r'^\[ol\] unbound file released ') == 1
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
        return count('hm-m20-dispatch',
            r'^\[host-matrix\] windows=(dispatched-only|both) invoked-once=1 detach-after-invoke=1$') == 1
    if n == 25:
        return (count('escaped-invoke', r'^\[host-matrix\] withheld trusted-record operation=not-completed shutdown=waiting$') == 1
                and count('escaped-invoke', r'^\[host-matrix\] trusted-record completion=closed:0 close-finished=1$') == 1
                and count('escaped-invoke', r'^\[host\] authority-retired key=1$') == 1
                and count('escaped-invoke-withheld', r'^\[fault\] M25 original record withheld at native-to-managed boundary$') == 1
                and count('escaped-invoke-withheld', r'^\[host-matrix\] M25 watchdog-ready peer-closed=true '
                                                     r'operation=pending shutdown=waiting native-acks=1 '
                                                     r'retained-native-bytes=[1-9]\d* not-destroyable$') == 1
                and count('escaped-invoke-withheld', r'^\[host-matrix\] M25 remained-pending-after-ready$') == 1
                and count('escaped-invoke-withheld', r'^\[runner\] M25 watchdog exit=124$') == 1
                and count('escaped-invoke-withheld', r'^\[(host|ol)\] (ack|publish|authority-retired) key=1(?: |$)') == 0)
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
        return (count('three-observers', r'^\[scope\] pending-observers=3 cancelled-observers=1$') == 1
                and count('three-observers', r'^\[scope\] observer-own-checkpoint cancelled=1$') == 1)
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
    '1:ack:bytes=2:iterations=0', '1:read-copy:bytes=2:iterations=2',
    '1:sealed:bytes=2:iterations=0', '1:authority-enter:bytes=2:iterations=0',
    '1:authority-return:bytes=2:iterations=0', '1:public-complete:bytes=2:iterations=0',
    '2:enqueue:bytes=3:iterations=0', '2:record:bytes=2:iterations=0',
    '2:ack:bytes=2:iterations=0', '2:read-copy:bytes=2:iterations=2',
    '2:sealed:bytes=2:iterations=0', '2:authority-enter:bytes=2:iterations=0',
    '2:authority-return:bytes=2:iterations=0', '2:public-complete:bytes=2:iterations=0',
    '3:enqueue:bytes=3:iterations=0', '3:record:bytes=2:iterations=0',
    '3:ack:bytes=2:iterations=0', '3:read-copy:bytes=2:iterations=2',
    '3:sealed:bytes=2:iterations=0', '3:authority-enter:bytes=2:iterations=0',
    '3:authority-return:bytes=2:iterations=0', '3:public-complete:bytes=2:iterations=0',
    '4:write-copy:bytes=3:iterations=3', '4:enqueue:bytes=3:iterations=0',
    '4:record:bytes=3:iterations=0', '4:ack:bytes=3:iterations=0',
    '4:sealed:bytes=3:iterations=0', '4:authority-enter:bytes=3:iterations=0',
    '4:authority-return:bytes=3:iterations=0', '4:public-complete:bytes=3:iterations=0',
))

stream_cases = {
    'SR-BIND': (
        ['stream-bind'],
        [('stream-bind', r'^\[stream\] bind profiles=3 refused=7 attach-on-refusal=0$')],
        'Stream profiles are matched exactly and illegal declarations are refused before attach.'),
    'SR-OWNER': (
        ['stream-bind'],
        [('stream-bind', r'^\[stream\] owner same-entry-refused=true cross-entry-refused=true attach-count=1$')],
        'The same binding is refused on repeated bindStream and cross-entry bindFile attempts before a second attach; rollback cleanup is not covered.'),
    'SR-EOF': (
        ['stream-read-eof'],
        [('stream-read-eof', r'^\[stream\] read-eof prefix=2 eof=0 empty-undecided$')],
        'The scoped operation remains publicly incomplete before peer data; a positive two-byte prefix completes it and normal peer close yields zero. readExact shortage and libuv-specific nread are outside this row.'),
    'SR-READ-RETIRE': (
        ['stream-read-stop'],
        [('stream-read-stop', r'^\[stream\] read-stop tcp empty-cancelled=true empty-transferred=0 consumed=2 read-pending=true read-held=XXX ack-pending=true ack-held=XXX cancelled=true transferred=2 result=abX next=c reverse=z fd-open=1$'),
         ('stream-read-stop', r'^\[stream\] read-stop pipe empty-cancelled=true empty-transferred=0 consumed=2 read-pending=true read-held=XXX ack-pending=true ack-held=XXX cancelled=true transferred=2 result=abX next=c marker=d endpoints-open=1,1$')],
        'A zero-consumption cancellation leaves the destination untouched. For real TCP and OS-pipe reads, two consumed bytes remain pending and the destination stays XXX both before and after native acknowledgement; stop then publishes Cancelled(2) with abX, the next byte remains readable, and each resource-specific continuation is exercised.'),
    'SR-COPY': (
        ['stream-copy-records'],
        [
            ('stream-copy-records', r'^\[stream\] copy-records first-count=2 first-prefix=true old-key-inject=0,0 same-key-inject=0 fake-pending=true fake-held=true fake-retired=1 fake-acks=3 fake-frees=3 fake-buffer-gets=0 next-count=2 next-prefix=true second-buffer-gets=1 replay-arm=0 barrier-arm=0 replay-reached=1 third-submitted=1 replay-before-pending=true replay-before-held=true replay-before-buffer-gets=0 replay-acks=1 replay-frees=1 replay-after-pending=true replay-after-held=true replay-after-buffer-gets=0 third-count=2 third-prefix=true read-buffer-gets=1 write-count=3 write-prefix=true sentinels-intact=true write-buffer-gets=1$'),
            ('stream-copy-records', r'^\[stream\] copy-events ordinary-completions=2 ordinary-bytes=16384 seal-reached=true sealed-pending=true busy-at-seal=true busy-rejected=true first-completed=true reissued=true public-completed=4 await-exact=true await-events=1:await:2,2:await:2,3:await:2,4:await:3$'),
            ('stream-copy-records', r'^\[stream\] copy-trace events=' + re.escape(stream_copy_trace) + r'$')
        ],
        'TCP gates old-key and foreign-pointer retirement, same-pointer replay isolation, exact read/write prefixes and sentinels. The probe serializes native submission with enqueue-event recording under its trace lock, so a matched record cannot overtake its enqueue event. The existing probe trace level emits the exact cumulative keyed queue/ack/copy/seal/authority/completion sequence; the consumer gates completion and await results. With two completion credits and ample byte budget, a same-direction request is Busy while the first result is sealed; later requests complete after authority retirement.'),
    'SR-NOPREFETCH': (
        ['stream-lane'],
        [('stream-lane', r'^\[stream\] no-prefetch idle-rounds=[1-9]\d*,[1-9]\d* no-request-polls=0 no-request-reads=0 read-1=100:2:2 poll-1=100:2:[1-9]\d* read-2=101:2:2 poll-2=101:2:[1-9]\d*$')],
        'After each peer prefix is available with no read request, an observed idle poll interval has no read registration or business syscall. Separate two-byte request generations then register and read exactly their own prefix.'),
    'SR-WRITE': (
        ['stream-write-progress', 'stream-write-stop-partial', 'stream-write-zero', 'stream-write-backpressure-error', 'pipe-lane'],
        [('stream-write-progress', r'^\[stream\] write-progress accepted=3 peer-prefix=xyz$'),
         ('stream-write-stop-partial', r'^\[stream\] write-stop-partial tcp=true accepted=[1-9]\d* transferred=[1-9]\d* cancelled=true subview=xyz tail=none$'),
         ('stream-write-zero', r'^\[stream\] write-zero injected=true kind=write-zero transferred=0 native=0 recovered=true peer=z$'),
         ('stream-write-backpressure-error', r'^\[stream\] write-backpressure buffered=[1-9]\d* eagain=true pending=true reset=true error=true transferred=0 native=(32|104)$'),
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
        ['stream-half-stop'],
        [('stream-half-stop', r'^\[stream\] half-stop pre-cancel=async,direct busy=async,direct shutdown-calls=1 write=complete peer-eof=1 fd-open=1$')],
        'Pre-cancelled Async and Direct calls return Cancelled(0) without SHUT_WR; while a positive TCP write is unsettled, both calls return Busy(0) without a native shutdown. The same write then completes exactly, and one later successful half-close yields peer EOF without releasing the descriptor.'),
    'SR-CLOSE': (
        ['stream-close-join'],
        [('stream-close-join', r'^\[stream\] close repeat=noop released-once=true later=Closed$')],
        'The first close frees its descriptor; the test reuses that fd number and proves a repeated close leaves it open, while later I/O reports Closed.'),
    'SR-CLOSE-RESERVE': (
        ['stream-close-reserve', 'stream-close-reserve-prepare', 'stream-terminal-registration-failure',
         'stream-terminal-worker-rollback', 'stream-terminal-scope-registration-failure',
         'stream-terminal-mixed-shutdown', 'stream-mixed-shutdown-storage-refusal'],
        [('stream-close-reserve', r'^\[stream\] close-reserve wake-failure=original-identity closed=true released-once=true repeat-safe=true$'),
         ('stream-close-reserve-prepare', r'^\[stream\] close-reserve-prepare fail-at=2,3 same-identity=true,true prepare-count=2,3 attach-count=0,0 caller-release=true,true peer-open=true,true prepared-on-bind=3 terminal-prepare-delta=0 close-count=1 adapter-shutdown=1$'),
         ('stream-terminal-registration-failure', r'^\[stream\] terminal-registration-failure exception-identity=true error-identity=true forbid-drain=true,true$'),
         ('stream-terminal-worker-rollback', r'^\[stream\] terminal-worker-rollback attach-identity=true attached=1 adapter-shutdown=0$'),
         ('stream-terminal-scope-registration-failure', r'^\[stream\] terminal-scope-registration-failure exception=true forbid-drain=true closed=true close-count=1 adapter-shutdown=1$'),
         ('stream-terminal-mixed-shutdown', r'^\[stream\] terminal-mixed-shutdown file-closed=true stream-closed=true prepared=5 prepare-delta=0 file-close=1 stream-close=1 adapter-shutdown=1,1$'),
         ('stream-mixed-shutdown-storage-refusal', r'^\[stream\] mixed-shutdown-storage-refusal refusal=true prepare-before=[0-9]+ prepare-after-refusal=[0-9]+ prepare-after-shutdown=[0-9]+ file-closed=true stream-closed=true stopped=true$')],
        'Clock registration failure after commit preserves the original error and releases once; terminal-result storage refusal at either binding-time preparation point preserves caller ownership before attach. Successful shutdown uses the pre-reserved result with zero additional prepare calls. Both Exception and Error timer-registration failures preserve identity and expose forbidsDrain=true before dispatch. A real TaskScope.registerRetirement refusal while its owner is draining is reported as the expected IllegalStateException, forbids drain, and still closes and retires the binding. Each binding prestarts its terminal worker; attach rollback wakes and joins it. Shutdown walks intrusive binding/stop chains, and stop delivery captures linked-list boundaries instead of copying arrays. Per-binding terminal sequence capacity is reserved at assembly and returned on bind rollback; near-exhaustion is not injected. The shared ProviderEngine fixture verifies the host control path. A real LinuxCombined with actual File and Stream resources verifies future ProbeStorage refusal on a fresh request, then shuts down both bindings and native drivers without another preparation. Still partial: near-exhaustion and TaskScope Error injection are not covered.'),
    'SR-EXIT': (
        ['exit-lane'],
        [('exit-lane', r'^EXIT PROBE PASS checks=30 failures=0 quiescent=1 joined=1 destroyable=1$')],
        'The test-only barrier holds stop after QUIESCENT and before JOINED; the row requires exact stage counts and all 30 checks.'),
}

stream_partial = {
    'SR-COPY': ('Per-generation copy and completion/await events are gated, but the authority resource-return and public-commit boundary inside ProviderEngine.authorityRetired is observed only after the call; I2 ordering is not independently pinned.'),
    'SR-CLOSE-RESERVE': ('Near-exhaustion terminal-sequence injection and TaskScope registration Error injection are not covered.'),
}

rows = []
with (root / 'matrix.tsv').open('w') as destination:
    out = csv.writer(destination, delimiter='\t', lineterminator='\n')
    out.writerow(('id', 'status', 'runtime_logs', 'evidence_or_gap'))
    for number, (status, scenarios, detail) in cases.items():
        names = scenarios.split()
        if any(runs[name]['status'] != 'pass' for name in names) or not trace_ok(number):
            status = 'fail'
            if (number == 10 and runs['foreign-unscoped']['status'] == 'fail:139'
                    and trace_ok(number) and count('foreign-unscoped', r'\bCJ_SchmonPreemptRunning\b') > 0):
                detail = 'Host rejected both callers before I/O; STS runtime then crashed during foreign-thread process teardown.'
        elif number == 34 and count('scope-exit', r'^\[scope\] migrated ') != 2:
            status = 'partial'
            detail = 'Both scope exit paths and B-only cancellation observed; migration was not witnessed on both exit paths.'
        elif number == 20 and count('hm-m20-dispatch', r'^\[host-matrix\] windows=dispatched-only '):
            # Spec M20 needs both windows pinned. The fixture reports which it
            # covers; with only the post-dispatch window this stays partial.
            status = 'partial'
            detail = ('Dispatched-not-yet-published window pinned and settled by the original binding; '
                      'the admitted-but-not-dispatched window is not pinned, because pinning it needs '
                      'a test hook on the public engine API.')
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
        status = 'partial' if name in stream_partial else 'pass'
        detail = description
        if name in stream_partial:
            detail = f'{detail} Remaining scope: {stream_partial[name]}'
        out.writerow((name, status, ','.join(runs[s]['log'] for s in scenarios), detail))
        rows.append(status)
for status in ('pass', 'partial', 'unexecuted', 'fail'):
    print(f'Matrix {status}: {rows.count(status)}')
sys.exit(1 if 'fail' in rows else 3 if any(s != 'pass' for s in rows) else 0)
