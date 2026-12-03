package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.*
import oros.io.*
import oros_linux.*
import std.sync.Monitor

foreign {
    func ol_m23_arm(): Unit
    func ol_m23_reset(): Unit
}

/*
 * Native matrix: the Linux leaf provider's own extension rows of
 * docs/oros/native-io.md §12.4 and docs/oros/provider.md §13.
 *
 * Every case drives the real provider over a real file. Where a claim needs an
 * interleaving that no single request owns, the native instrumentation parks the
 * thread that reaches it and the scenario drives the other side; nothing is
 * asserted from a sleep, and no case is reported as passing on a successful exit
 * alone. Each case prints its observed events with an `[nm]` prefix, so the run
 * log carries the evidence the matrix row is judged on.
 */

/* Reports a per-case observation with the case identity in the log. */
func nmEvent(id: String, message: String): Unit {
    println("[nm] ${id} ${message}")
}

/* Waits for a state the scenario itself has already caused. */
func nmSettle(id: String, what: String, predicate: () -> Bool): Unit {
    for (_ in 0..3000) {
        if (predicate()) { return }
        sleep(Duration.millisecond)
    }
    throw IllegalStateException("${id}: ${what} did not happen")
}

/* Counts how often a facade converted a native progress into a settlement. */
class NmCount {
    private let gate = Monitor()
    private var value: Int64 = 0

    func bump(): Unit { synchronized(gate) { value++ } }

    func read(): Int64 { synchronized(gate) { value } }
}

/* ------------------------------------------------------------------------- */
/* M1 (PR01/PR02): stop already won vs permit already won, both facades       */
/* ------------------------------------------------------------------------- */

/*
 * The native gate parks the worker before its claim, so the stop reaches the
 * request authority while the command is queued and unclaimed. Releasing it
 * afterwards must show a refused claim with no data system call. The second
 * direction parks the worker after its claim, so the stop arrives past the
 * commit point: the request must wait for real retirement and keep the progress
 * the kernel actually made, settling exactly once.
 */
func nmStopOrder(a: FileViews, engine: LinuxEngine, p: LinuxProbe): Unit {
    let id = "M1"
    let syscallsBefore = engine.counter(LinuxEngineEvent.Syscalls)
    let stopBeforeBefore = engine.counter(LinuxEngineEvent.StopBeforeClaim)

    for (usingAsync in [true, false]) {
        let facade = if (usingAsync) { "async" } else { "direct" }
        let strike = CancellationSource()
        let bytes = Array<Byte>(2, repeat: 0x58)
        let claims = engine.counter(LinuxEngineEvent.StopBeforeClaim)
        let acknowledgments = engine.metric(LinuxEngineMetric.Acknowledged)
        p.armMixed(LinuxProbe.BeforeClaim, [LinuxProbe.BeforeStopNotification])
        let task = spawnScoped {
            let options = IOOptions(token: strike.token)
            expectIO(IOErrorKind.Cancelled, 0, { =>
                if (usingAsync) { a.async.read(bytes, options: options).await() }
                else { a.direct.read(bytes, options: options) }
                ()
            })
        }
        p.waitHit()
        let signal = spawn { strike.cancel() }
        try {
            require(p.waitHitAt(LinuxProbe.BeforeStopNotification), "stop never reached downstream delivery")
            p.releaseNative()
            nmSettle(id, "claim refused without downstream wake", { =>
                engine.counter(LinuxEngineEvent.StopBeforeClaim) == claims + 1
            })
            nmSettle(id, "native acknowledgment before downstream wake", { =>
                engine.metric(LinuxEngineMetric.Acknowledged) == acknowledgments + 1
            })
            require(bytes[0] == 0x58 && bytes[1] == 0x58 &&
                engine.metric(LinuxEngineMetric.RetainedBytes) == engine.metric(LinuxEngineMetric.BlockBytes),
                "native retirement did not retain the running callback's control state")
            nmEvent(id, "facade=${facade} refused-while-stop-notification-held")
        } finally { p.release() }
        signal.get()
        task.await()
        require(bytes[0] == 0x58 && bytes[1] == 0x58, "${id}/${facade}: a refused claim copied data")
        nmEvent(id, "facade=${facade} direction=stop-before-claim settlement=Cancelled(0) dst-untouched")
    }
    require(engine.counter(LinuxEngineEvent.Syscalls) == syscallsBefore,
        "${id}: a refused claim reached a data system call")
    require(engine.counter(LinuxEngineEvent.StopBeforeClaim) - stopBeforeBefore >= 2,
        "${id}: native did not record the refused claims")
    nmEvent(id, "refused-claims=${engine.counter(LinuxEngineEvent.StopBeforeClaim) - stopBeforeBefore} syscalls-delta=0")

    let syscallsMid = engine.counter(LinuxEngineEvent.Syscalls)
    for (usingAsync in [true, false]) {
        let facade = if (usingAsync) { "async" } else { "direct" }
        let strike = CancellationSource()
        let bytes = Array<Byte>(2, repeat: 0x58)
        let settlements = NmCount()
        p.arm(LinuxProbe.AfterClaim)
        let task = spawnScoped {
            let options = IOOptions(token: strike.token)
            expectIO(IOErrorKind.Cancelled, 2, { =>
                if (usingAsync) { a.async.read(bytes, options: options).await() }
                else { a.direct.read(bytes, options: options) }
                ()
            })
            settlements.bump()
        }
        p.waitHit()
        strike.cancel()
        p.release()
        task.await()
        require(settlements.read() == 1, "${id}/${facade}: permit-first request settled ${settlements.read()} times")
        /*
         * The request had passed its claim when the stop arrived, so the kernel
         * made the transfer; a stopped-after-claim read reports progress, and
         * the destination was written only for the prefix that arrived.
         */
        require(bytes[0] != 0x58, "${id}/${facade}: permit-first request lost its real progress")
        nmEvent(id, "facade=${facade} direction=permit-before-stop settlement=Cancelled(2) settled-once progress-preserved")
    }
    require(engine.counter(LinuxEngineEvent.Syscalls) > syscallsMid,
        "${id}: the permit-first direction made no data system call")
    nmEvent(id, "syscalls-permit-first=${engine.counter(LinuxEngineEvent.Syscalls) - syscallsMid}")
}

/* ------------------------------------------------------------------------- */
/* M2 (PR03/NE03/NE15) and M19 (PR21): control path under total data credit    */
/* ------------------------------------------------------------------------- */

/*
 * Completion capacity is 1. One business record is completed by the worker and
 * left in the native done queue (the dispatcher is parked before it takes it),
 * so the single business slot is occupied. In that instant:
 *   - a new data request on the second binding is refused with Busy(0),
 *   - a Close on the first binding is admitted anyway and settles as Unit,
 *   - the already existing business completion keeps its original result.
 * The Close therefore used a control path that is not the business credit.
 */
func nmControlCredit(id: String, a: FileViews, b: FileViews, engine: LinuxEngine, p: LinuxProbe): Unit {
    p.arm(LinuxProbe.BeforeTake)
    let heldBytes = Array<Byte>(2, repeat: 0x58)
    let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    let reading = spawnScoped {
        let op = a.async.readAt(0, heldBytes)
        exposed[0] = Some(op)
        op.await()
    }
    p.waitHit()
    require(engine.metric(LinuxEngineMetric.PendingDone) == 1,
        "${id}: the business completion was not queued before the control request")
    nmEvent(id, "business-record queued-and-held pending-done=1")

    /* Close is admitted although the only business completion slot is occupied. */
    let admitted = Latch()
    let settled = Latch()
    let closing = spawnScoped {
        let op = a.async.close()
        admitted.open()
        op.await()
        settled.open()
    }
    admitted.wait()
    nmEvent(id, "control-close admitted while business-credit=exhausted")

    /*
     * A data request that would need the occupied credit is refused as Busy(0).
     * The outcome is returned from the scope, so no captured state is mutated.
     */
    let (refusedKind, refusedCount) = spawnScoped {
        try {
            b.direct.readAt(0, Array<Byte>(1, repeat: 0))
            (None<IOErrorKind>, Int64(0))
        } catch (e: IOException) {
            (Some(e.kind), e.transferred)
        }
    }.await()
    require(refusedKind == Some(IOErrorKind.Busy) && refusedCount == 0,
        "${id}: a second binding was admitted while the only business completion slot was held")
    require(!settled.isOpen(), "${id}: Close settled before the held business record retired")
    /*
     * Cancel arrives in the same window: the request has already been decided
     * natively, so the stop is offered to its authority and refused, and the
     * existing business completion must keep its result.
     */
    exposed[0].getOrThrow().requestCancel()
    require(engine.metric(LinuxEngineMetric.PendingDone) == 1,
        "${id}: the cancel published or dropped the held business completion")
    nmEvent(id, "same-window data=Busy(0) cancel-offered close-pending")

    let shutdownWaiter = Array<Option<Thread>>(1, repeat: None)
    let stoppingStarted = Latch()
    let stopping = spawn {
        shutdownWaiter[0] = Some(Thread.currentThread)
        stoppingStarted.open()
        engine.shutdown()
    }
    try {
        stoppingStarted.wait()
        waitUntilObserving(shutdownWaiter)
        require(!exposed[0].getOrThrow().isCompleted, "${id}: shutdown published the held result")
    } finally { p.release() }
    require(reading.await() == 2, "${id}: the held business completion was overwritten")
    require(heldBytes[0] == 0x41 && heldBytes[1] == 0x41, "${id}: the held business completion lost its payload")
    settled.wait()
    closing.await()
    require(a.direct.isClosed(), "${id}: Close did not close the resource")
    nmEvent(id, "business-completion preserved close=Unit resource-closed")

    stopping.get()
    require(b.direct.isClosed(), "${id}: shared engine stop did not close the second binding")
    nmEvent(id, "engine-stop waited-for-held-completion")
}

/* ------------------------------------------------------------------------- */
/* M19 (PR21): the control lane enters while business credit is exhausted     */
/* ------------------------------------------------------------------------- */

/*
 * The business admission quota is 1. One data request on A occupies it and its
 * worker is parked before the claim, so it is neither completed nor published.
 * In that state a Close on B must still be admitted and must reach the native
 * engine on its own lane: the engine reports a control request in flight while
 * the business quota is fully occupied, and a further data request is refused.
 * This is the independent reservation, observed as separate accounting rather
 * than inferred from one record overwriting another.
 */
func nmCloseLane(a: FileViews, b: FileViews, engine: LinuxEngine, p: LinuxProbe): Unit {
    let id = "M19"
    p.arm(LinuxProbe.BeforeClaim)
    let strike = CancellationSource()
    let business = spawnScoped {
        expectIO(IOErrorKind.Cancelled, 0, { =>
            a.async.read(Array<Byte>(2, repeat: 0), options: IOOptions(token: strike.token)).await(); ()
        })
    }
    p.waitHit()
    require(engine.metric(LinuxEngineMetric.Outstanding) == 1,
        "${id}: the business quota was not occupied before the control request")
    nmEvent(id, "business-quota=occupied outstanding=1")

    /*
     * Close on the other binding. This engine has one worker, which is parked on
     * the business request, so the control command must be accepted and counted
     * as in flight without waiting for that worker: entry is what is proven here.
     */
    let closing = spawnScoped { b.async.close().await() }
    nmSettle(id, "control request admitted on its own lane", { =>
        engine.metric(LinuxEngineMetric.OutstandingControl) >= 1
    })
    nmEvent(id, "control-admitted outstanding-control=${engine.metric(LinuxEngineMetric.OutstandingControl)}")

    /* A further data request is still refused: the refusal is the business quota. */
    let (kind, count) = spawnScoped {
        try { a.direct.read(Array<Byte>(1, repeat: 0)); (None<IOErrorKind>, Int64(0)) }
        catch (e: IOException) { (Some(e.kind), e.transferred) }
    }.await()
    require(kind == Some(IOErrorKind.Busy) && count == 0,
        "${id}: a data request was admitted while the business quota was occupied")

    strike.cancel()
    p.release()
    business.await()
    closing.await()
    require(b.direct.isClosed(), "${id}: the control close did not finish")
    nmEvent(id, "control-settled independent-of-business-credit")
}

/* ------------------------------------------------------------------------- */
/* M5 (NE01/NE02): merged wake, then the disarm window                        */
/* ------------------------------------------------------------------------- */

/*
 * Two independent records are completed before the dispatcher may take either,
 * so both share one wake; one wake round is made unavailable first, so the
 * deferral and the retry are observed rather than assumed. Then the empty
 * check/disarm window is gated: a submission that lands after the queue was
 * drained to empty must still arm and wake again.
 */
func nmWakeMerge(a: FileViews, b: FileViews, engine: LinuxEngine, p: LinuxProbe): Unit {
    let id = "M5"
    let wakes = engine.metric(LinuxEngineMetric.Wakes)
    let acknowledgments = engine.metric(LinuxEngineMetric.Acknowledged)
    engine.deferWakeForProbe(2)
    p.arm(LinuxProbe.BeforeTake)
    let first = spawnScoped { a.async.readAt(0, Array<Byte>(1, repeat: 0)).await() }
    p.waitHit()
    let second = spawnScoped { b.async.readAt(0, Array<Byte>(1, repeat: 0)).await() }
    try {
        engine.waitQueuedForProbe(2)
        require(engine.counter(LinuxEngineEvent.WakeDeferred) == 2, "wake did not defer twice")
    } finally { p.release() }
    require(first.await() == 1 && second.await() == 1, "merged wake lost a completion")
    require(engine.metric(LinuxEngineMetric.Wakes) == wakes + 1 &&
        engine.metric(LinuxEngineMetric.Acknowledged) == acknowledgments + 2, "two records did not share one wake")
    nmEvent(id, "merge wakes=1 records=2")

    engine.armEngineGate(LinuxGate.BeforeTake)
    let before = spawnScoped { a.direct.readAt(0, Array<Byte>(1, repeat: 0)) }
    let other = spawnScoped { b.direct.readAt(0, Array<Byte>(1, repeat: 0)) }
    try {
        require(engine.awaitEngineGate(), "missing pre-disarm gate")
        engine.waitQueuedForProbe(2)
    } finally { engine.releaseEngineGate() }
    require(before.await() == 1 && other.await() == 1, "enqueue before the empty check lost a record")
    nmEvent(id, "before-disarm records=2")

    engine.armEngineGate(LinuxGate.AfterTake)
    let opener = spawnScoped { a.direct.readAt(0, Array<Byte>(1, repeat: 0)) }
    var submitted: Option<ScopeTask<Int64>> = None
    try {
        require(engine.awaitEngineGate(), "missing post-disarm gate")
        let after = engine.metric(LinuxEngineMetric.Wakes)
        submitted = Some(spawnScoped { b.direct.readAt(0, Array<Byte>(1, repeat: 0)) })
        engine.waitQueuedForProbe(1)
        nmSettle(id, "fresh wake after disarm", { => engine.metric(LinuxEngineMetric.Wakes) > after })
    } finally { engine.releaseEngineGate() }
    require(opener.await() == 1 && submitted.getOrThrow().await() == 1, "post-disarm request was stranded")
    require(engine.metric(LinuxEngineMetric.PendingDone) == 0 &&
        engine.metric(LinuxEngineMetric.Acknowledged) == acknowledgments + 6, "queue left a record or replayed one")
    nmEvent(id, "after-disarm published-once pending=0")
}

/* ------------------------------------------------------------------------- */
/* M6 (NE06/NE12): deferred wake, hard disconnect, startup authentication    */
/* ------------------------------------------------------------------------- */

/*
 * A temporarily unavailable wake must not drop a record. A hard notification
 * break refuses new native data commands without replacing the original result.
 * Startup authentication failure (NE12) is the
 * separate `bad-auth` scenario, which asserts no engine is published.
 */
func nmNotify(a: FileViews, b: FileViews, engine: LinuxEngine, p: LinuxProbe, path: String): Unit {
    let id = "M6"

    /* 1. Not writable: the record is deferred, then still delivered. */
    engine.deferWakeForProbe(2)
    let deferredRead = spawnScoped { a.async.readAt(0, Array<Byte>(2, repeat: 0)).await() }
    require(deferredRead.await() == 2, "${id}: an unavailable wake lost the record")
    let deferred = engine.counter(LinuxEngineEvent.WakeDeferred)
    nmEvent(id, "wake-unavailable deferred=${deferred} record-delivered")

    /*
     * Arm the native empty-check gate while the dispatcher is held after the
     * next publication. This makes the following null take deterministic.
     */
    let ackedBefore = engine.metric(LinuxEngineMetric.Acknowledged)
    p.armManaged(LinuxProbe.AfterPublish)
    let previous = spawnScoped { b.async.readAt(0, Array<Byte>(1, repeat: 0)).await() }
    try {
        p.waitHit()
        engine.armEngineGate(LinuxGate.AfterTake)
    } finally {
        p.release()
    }

    let original = Array<Byte>(3, repeat: 0x58)
    let victim = try {
        require(engine.awaitEngineGate(), "${id}: missing post-drain gate")
        require(previous.await() == 1 && engine.metric(LinuxEngineMetric.Acknowledged) == ackedBefore + 1 &&
            engine.metric(LinuxEngineMetric.PendingDone) == 0, "${id}: earlier record was not drained exactly once")
        let errorsBefore = engine.metric(LinuxEngineMetric.NotifyErrors)
        let ackBeforeBreak = engine.metric(LinuxEngineMetric.Acknowledged)
        engine.deferWakeForProbe(1)
        engine.breakNotificationForProbe()
        let pending = spawnScoped { a.async.readAt(0, original).await() }
        nmSettle(id, "native hard notification error", { => engine.metric(LinuxEngineMetric.Fatal) == 1 })
        require(engine.metric(LinuxEngineMetric.Stopping) == 0 &&
            engine.metric(LinuxEngineMetric.NotifyErrors) > errorsBefore, "${id}: hard break was not isolated")
        // The dispatcher is still in the preceding null take; neither EOF
        // handling nor the original completion can have been observed.
        require(engine.metric(LinuxEngineMetric.PendingDone) == 1 &&
            engine.metric(LinuxEngineMetric.Acknowledged) == ackBeforeBreak && original[0] == 0x58,
            "${id}: original read was lost or published before drain")
        nmEvent(id, "hard-break fatal=1 host-shutdown=not-scheduled original=pending")

        let submitted = engine.metric(LinuxEngineMetric.Submitted)
        let completed = engine.metric(LinuxEngineMetric.Completed)
        let syscalls = engine.counter(LinuxEngineEvent.Syscalls)
        let destination = Array<Byte>(1, repeat: 0x58)
        p.arm(LinuxProbe.BeforeClaim)
        spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { => b.direct.readAt(0, destination); () })
        }.await()
        try {
            let targetRetired = try {
                p.injectFailure(5)
                false
            } catch (failure: IllegalStateException) {
                failure.message == "Failure injection did not win on a live request"
            }
            require(targetRetired, "Refused native submission left a stale probe target")
        } finally { p.release() }
        require(destination[0] == 0x58 && engine.metric(LinuxEngineMetric.Submitted) == submitted &&
            engine.metric(LinuxEngineMetric.Completed) == completed &&
            engine.metric(LinuxEngineMetric.Acknowledged) == ackBeforeBreak &&
            engine.counter(LinuxEngineEvent.Syscalls) == syscalls, "${id}: refusal was not side-effect free")
        nmEvent(id, "admission-stopped refused-as=Closed(0) submitted=0 completed=0 acked=0 syscalls=0")
        pending
    } finally {
        engine.releaseEngineGate()
    }
    require(victim.await() == 2 && original[0] == 0x41 && original[1] == 0x41 && original[2] == 0x58,
        "${id}: notification EOF replaced the original result")

    // Once the held dispatcher resumes, managed admission must stop before its
    // asynchronous shutdown can wait for the completion that just retired.
    let empty = Array<Byte>()
    var stopped = false
    for (_ in 0..3000) {
        stopped = spawnScoped {
            try {
                b.direct.read(empty)
                false
            } catch (e: IOException) { e.kind == IOErrorKind.Closed }
        }.await()
        if (stopped) { break }
        sleep(Duration.millisecond)
    }
    require(stopped, "${id}: managed admission did not stop")
    spawnScoped {
        expectIO(IOErrorKind.Closed, 0, { => b.direct.read(empty); () })
        expectIO(IOErrorKind.Closed, 0, { => b.direct.write(ByteView(empty)); () })
        expectIO(IOErrorKind.Closed, 0, { => b.direct.position(); () })
        expectIO(IOErrorKind.Closed, 0, { => b.direct.length(); () })
        expectIO(IOErrorKind.Closed, 0, { => b.direct.seek(SeekFrom.Begin(0)); () })
        expectIO(IOErrorKind.Closed, 0, { => b.direct.flush(); () })
        b.direct.close()
        expectIO(IOErrorKind.Closed, 0, { => engine.openExisting(path); () })
    }.await()
    nmEvent(id, "host-admission-stopped empty=Closed metadata=Closed close-and-not-new-binding")
    nmEvent(id, "fault-path-retired not-a-business-eof")
    require(p.waitFileNativeFreed(), "Native hard notification failure did not automatically free the standalone engine")
    require(engine.exitCauseForProbe() == 32, "Native hard notification failure did not confirm EPIPE")
    nmEvent(id, "standalone-hard-notify automatic=freed explicit-shutdown=0")
}

/* ------------------------------------------------------------------------- */
/* M7 (NE08/I7): late completion, then the final join confirmation            */
/* ------------------------------------------------------------------------- */

/*
 * A worker is parked after its claim, so it completes only when released. The
 * shutdown runs concurrently: it must not return while the record is still
 * live, the dispatcher must not exit before it publishes, and the final native
 * join confirmation is separately gated, so "host bindings settled" is
 * distinguishable from "native engine may be destroyed".
 */
func nmFinalJoin(a: FileViews, b: FileViews, engine: LinuxEngine, p: LinuxProbe): Unit {
    let id = "M7"
    p.armMixed(LinuxProbe.AfterClaim,
        [LinuxProbe.BeforeStopNotification, LinuxProbe.BeforeNativeStop, LinuxProbe.BeforeNativeFree])
    let lateBytes = Array<Byte>(2, repeat: 0x58)
    let late = spawnScoped {
        expectIO(IOErrorKind.Closed, 2, { => a.async.read(lateBytes).await(); () })
    }
    /* AfterClaim is a worker-side point: it is awaited with waitHit(). */
    p.waitHit()
    p.recordFileTrace("[nm] ${id} worker-parked-after-claim record-pending")

    let returned = Latch()
    let stopping = spawn { engine.shutdown(); returned.open() }
    try {
        require(p.waitHitAt(LinuxProbe.BeforeStopNotification), "shutdown did not reach the live authority")
        require(!returned.isOpen() && engine.metric(LinuxEngineMetric.PendingDone) == 0,
            "shutdown settled a worker that was still held")
        p.releaseStep(LinuxProbe.BeforeStopNotification)
        p.releaseNative()
        late.await()
        require(lateBytes[0] == 0x41 && lateBytes[1] == 0x41, "the late record lost its progress")
        require(p.waitHitAt(LinuxProbe.BeforeNativeStop), "host bindings did not retire")
        require(a.async.isClosed() && b.direct.isClosed() && !returned.isOpen() &&
            engine.metric(LinuxEngineMetric.Joined) == 0, "host binding retirement was confused with native join")
        p.recordFileTrace("[nm] ${id} bindings-settled joined=0 not-destroyable")
        p.releaseStep(LinuxProbe.BeforeNativeStop)
        require(p.waitHitAt(LinuxProbe.BeforeNativeFree), "native join did not finish")
        require(!returned.isOpen() && engine.metric(LinuxEngineMetric.Joined) == 1,
            "consumer returned before observing native join")
        p.recordFileTrace("[nm] ${id} join-ready still-not-destroyed")
    } finally { p.release() }
    stopping.get()
    require(returned.isOpen(), "${id}: shutdown never returned after the final confirmation")
    p.recordFileTrace("[nm] ${id} final-confirmation-consumed joined=1 destroyable")
}

/* ------------------------------------------------------------------------- */
/* M8 (NE09): atomic seek arbitration, both facades                           */
/* ------------------------------------------------------------------------- */

/*
 * Three interleavings per facade: a stop that wins before the permit leaves the
 * cursor untouched; a cancel that arrives after the atomic phase started cannot
 * rewrite the committed position; and a decided seek that waits for the
 * dispatcher keeps its result. The seek results carry the new position, so no
 * extra position query may be issued by the seek path.
 */
func nmSeek(a: FileViews, engine: LinuxEngine, p: LinuxProbe): Unit {
    let id = "M8"
    let seeksBefore = engine.counter(LinuxEngineEvent.SubmittedSeek)
    let queriesBefore = engine.counter(LinuxEngineEvent.SubmittedPosition)

    for (usingAsync in [true, false]) {
        let facade = if (usingAsync) { "async" } else { "direct" }

        /* (a) stop wins before the claim: the cursor must not move at all. */
        let before = nmCursor(a)
        let strike = CancellationSource()
        p.arm(LinuxProbe.BeforeClaim)
        let refused = spawnScoped {
            let options = IOOptions(token: strike.token)
            if (usingAsync) {
                expectIO(IOErrorKind.Cancelled, 0, { => a.async.seek(SeekFrom.Begin(5), options: options).await(); () })
            } else {
                expectIO(IOErrorKind.Cancelled, 0, { => a.direct.seek(SeekFrom.Begin(5), options: options); () })
            }
        }
        p.waitHit()
        strike.cancel()
        p.release()
        refused.await()
        require(nmCursor(a) == before, "${id}/${facade}: a stopped seek moved the cursor")
        nmEvent(id, "facade=${facade} stop-before-claim cursor-unchanged=${before}")

        /*
         * (b) cancel after the atomic phase started: the commit stands. A fresh
         * source is used because the previous sub-case already cancelled its own,
         * and a pre-cancelled request would be settled before it could reach the
         * native gate at all.
         */
        let atomic = CancellationSource()
        let target = before + 3
        p.arm(LinuxProbe.AfterClaim)
        let committed = spawnScoped {
            let options = IOOptions(token: atomic.token)
            if (usingAsync) { a.async.seek(SeekFrom.Begin(target), options: options).await() }
            else { a.direct.seek(SeekFrom.Begin(target), options: options) }
        }
        p.waitHit()
        atomic.cancel()
        p.release()
        require(committed.await() == target, "${id}/${facade}: a later stop rewrote the committed seek result")
        require(nmCursor(a) == target, "${id}/${facade}: the committed cursor was rolled back")
        nmEvent(id, "facade=${facade} cancel-after-atomic-phase committed=${target} cursor-committed")

        /* (c) decided but not yet drained: the result must not be rewritten. */
        let later = target + 2
        let lateStop = CancellationSource()
        p.arm(LinuxProbe.BeforeDrain)
        let delayed = spawnScoped {
            let options = IOOptions(token: lateStop.token)
            if (usingAsync) { a.async.seek(SeekFrom.Begin(later), options: options).await() }
            else { a.direct.seek(SeekFrom.Begin(later), options: options) }
        }
        p.waitHit()
        /* The seek is already decided; this stop must not rewrite it. */
        lateStop.cancel()
        p.release()
        require(delayed.await() == later, "${id}/${facade}: the delayed drain lost the decided seek")
        require(nmCursor(a) == later, "${id}/${facade}: the delayed drain did not commit the cursor")
        nmEvent(id, "facade=${facade} delayed-drain committed=${later}")
    }

    let queries = engine.counter(LinuxEngineEvent.SubmittedPosition) - queriesBefore
    require(queries == 8, "${id}: seek issued ${queries - 8} unrequested position queries")
    let seeks = engine.counter(LinuxEngineEvent.SubmittedSeek) - seeksBefore
    require(seeks == 6, "${id}: expected exactly six positioning requests, saw ${seeks}")
    nmEvent(id, "seek-path-position-queries=0 seeks=${seeks}")
}

func nmCursor(a: FileViews): Int64 {
    spawnScoped { a.direct.position() }.await()
}

/* ------------------------------------------------------------------------- */
/* M24 (PR26): queued command, unavailable wake, latched cancel, real progress*/
/* ------------------------------------------------------------------------- */

/*
 * The command is queued and its wake round is made unavailable, then the cancel
 * is latched while the real write is still accepted by the kernel. Exactly one
 * settlement may appear, it must carry the real transferred count, and the
 * dispatch side must not add a zero-progress completion of its own.
 */
func nmWakeFailure(a: FileViews, engine: LinuxEngine, p: LinuxProbe): Unit {
    let id = "M24"
    let payload: Array<Byte> = [0x61, 0x62]
    let settlements = NmCount()
    let strike = CancellationSource()
    engine.failCommandWakeForProbe()

    p.arm(LinuxProbe.AfterClaim)
    let first = spawnScoped {
        let options = IOOptions(token: strike.token)
        try {
            a.async.writeAt(0, ByteView(payload), options: options).await()
            throw IllegalStateException("command wake failure lost the winning cancellation")
        } catch (e: IOException) {
            /*
             * File lane: PR26 keeps the wake diagnostic in `nativeStatus`, and
             * §6 promises its observation shape does not change. The §5.1
             * first-cause/`causes` model belongs to stream requests.
             */
            require(e.kind == IOErrorKind.Cancelled && e.transferred == 2 && e.nativeStatus == 5,
                "expected Cancelled(2) with retained wake failure")
            require(e.causes.size == 0, "the file lane must not attach later causes")
        }
        settlements.bump()
    }
    p.waitHit()
    strike.cancel()
    p.release()
    first.await()
    require(settlements.read() == 1, "${id}: the queued command settled ${settlements.read()} times")
    let acked = engine.metric(LinuxEngineMetric.Acknowledged)
    nmEvent(id, "single-settlement Cancelled(2) acked=${acked}")

    /* The reported progress is the real accepted write, not a fabricated count. */
    let readBack = Array<Byte>(2, repeat: 0x58)
    require(spawnScoped { a.direct.readAt(0, readBack) }.await() == 2 &&
        readBack[0] == 0x61 && readBack[1] == 0x62,
        "${id}: the reported progress was not the real accepted write")
    nmEvent(id, "real-progress=2 file-holds-ab")

    /*
     * No zero-progress substitute was published: the second command with an
     * unavailable wake still reports its own real write, at a different offset,
     * and the record count matches the number of commands.
     */
    let ackedBefore = engine.metric(LinuxEngineMetric.Acknowledged)
    engine.deferWakeForProbe(1)
    let second = spawnScoped {
        let options = IOOptions(token: CancellationSource().token)
        a.async.writeAt(2, ByteView(payload), options: options).await()
    }
    require(second.await() == 2, "${id}: a command with an unavailable wake lost its result")
    require(engine.metric(LinuxEngineMetric.Acknowledged) == ackedBefore + 1,
        "${id}: an extra completion record was published for one command")
    let secondBack = Array<Byte>(2, repeat: 0x58)
    require(spawnScoped { a.direct.readAt(2, secondBack) }.await() == 2 &&
        secondBack[0] == 0x61 && secondBack[1] == 0x62,
        "${id}: the second command did not write its own bytes")
    nmEvent(id, "no-zero-progress-substitute acked-delta=1 second-write=2")
}

/* ------------------------------------------------------------------------- */
/* M31 (PR33/PR09): zero-syscall stops and upstream source retirement         */
/* ------------------------------------------------------------------------- */

/*
 * A pre-cancelled request never dispatches. For the queued case the command is
 * in the native queue with no permit yet, so the stop reaches the authority and
 * wins before the claim: the data system call count must not move, and the
 * settlement must be exactly one Cancelled(0) or TimedOut(0). The user token and
 * the injected clock each drive one of those, and both must be retired
 * afterwards: neither may fire again, and the engine must keep settling.
 */
func nmZeroSyscall(a: FileViews, engine: LinuxEngine, p: LinuxProbe, clock: ManualClock): Unit {
    let id = "M31"
    let syscallsBefore = engine.counter(LinuxEngineEvent.Syscalls)

    /* Pre-cancel: never dispatched, destination untouched. */
    for (usingAsync in [true, false]) {
        let facade = if (usingAsync) { "async" } else { "direct" }
        let strike = CancellationSource()
        strike.cancel()
        let dispatchedBefore = engine.counter(LinuxEngineEvent.SubmittedData)
        let dst = Array<Byte>(1, repeat: 0x58)
        spawnScoped {
            let options = IOOptions(token: strike.token)
            expectIO(IOErrorKind.Cancelled, 0, { =>
                if (usingAsync) { a.async.read(dst, options: options).await() }
                else { a.direct.read(dst, options: options) }
                ()
            })
        }.await()
        require(engine.counter(LinuxEngineEvent.SubmittedData) == dispatchedBefore,
            "${id}/${facade}: a pre-cancelled request was dispatched")
        require(dst[0] == 0x58, "${id}/${facade}: a pre-cancelled request touched its destination")
        nmEvent(id, "facade=${facade} pre-cancel dispatched=0 Cancelled(0)")
    }

    /* Queued, no permit yet, then the user token. */
    let tokenStop = CancellationSource()
    let tokenSettlements = NmCount()
    p.arm(LinuxProbe.BeforeClaim)
    let byToken = spawnScoped {
        let options = IOOptions(token: tokenStop.token)
        expectIO(IOErrorKind.Cancelled, 0, { => a.async.read(Array<Byte>(2, repeat: 0x58), options: options).await(); () })
        tokenSettlements.bump()
    }
    p.waitHit()
    tokenStop.cancel()
    p.release()
    byToken.await()
    require(tokenSettlements.read() == 1, "${id}: the token stop settled ${tokenSettlements.read()} times")
    nmEvent(id, "queued token-stop Cancelled(0) settled-once")

    /* Queued, no permit yet, then the injected clock's deadline. */
    let deadlineSettlements = NmCount()
    p.arm(LinuxProbe.BeforeClaim)
    let byClock = spawnScoped {
        expectIO(IOErrorKind.TimedOut, 0, { =>
            a.async.read(Array<Byte>(2, repeat: 0x58), options: IOOptions(deadline: Some(clock.now() + Duration.second))).await()
            ()
        })
        deadlineSettlements.bump()
    }
    p.waitHit()
    clock.advance()
    p.release()
    byClock.await()
    require(deadlineSettlements.read() == 1, "${id}: the clock stop settled ${deadlineSettlements.read()} times")
    nmEvent(id, "queued deadline-stop TimedOut(0) settled-once")

    let delta = engine.counter(LinuxEngineEvent.Syscalls) - syscallsBefore
    require(delta == 0, "${id}: ${delta} data system calls were made by requests that were stopped before the claim")
    nmEvent(id, "data-syscalls=0 for every stopped request")

    /*
     * Source retirement. A request carries both a token registration and a
     * scheduled wake; after it retires, advancing the clock must deliver
     * nothing. The injected clock logs each schedule, due and quiet event with
     * its alarm id, and this step asserts the engine-visible side: no new
     * settlement, no dispatch, and the retained bytes are back to baseline.
     */
    let retainedBefore = engine.metric(LinuxEngineMetric.RetainedBytes)
    let retiredSettlements = NmCount()
    let retireToken = CancellationSource()
    p.arm(LinuxProbe.BeforeClaim)
    let retired = spawnScoped {
        expectIO(IOErrorKind.Cancelled, 0, { =>
            a.async.read(Array<Byte>(1, repeat: 0), options: IOOptions(token: retireToken.token,
                deadline: Some(clock.now() + Duration.second))).await(); ()
        })
        retiredSettlements.bump()
    }
    p.waitHit()
    retireToken.cancel()
    p.release()
    retired.await()
    nmSettle(id, "retired request released its retained bytes", { =>
        engine.metric(LinuxEngineMetric.RetainedBytes) == retainedBefore
    })
    /*
     * The baseline is taken after this request settled, so the comparison covers
     * exactly one cause: what advancing the retired clock source does.
     */
    let dispatchedAtRetirement = engine.counter(LinuxEngineEvent.SubmittedData)
    let ackedAtRetirement = engine.metric(LinuxEngineMetric.Acknowledged)
    clock.advance()
    require(retiredSettlements.read() == 1, "${id}: the retired request settled again after its sources were advanced")
    require(engine.metric(LinuxEngineMetric.PendingDone) == 0,
        "${id}: advancing a retired clock source delivered a record")
    require(engine.counter(LinuxEngineEvent.SubmittedData) == dispatchedAtRetirement,
        "${id}: advancing a retired clock source dispatched a request")
    require(engine.metric(LinuxEngineMetric.Acknowledged) == ackedAtRetirement,
        "${id}: advancing a retired clock source settled a request")
    nmEvent(id, "notification-retired settlements=1 pending-done=0 retained-bytes=${retainedBefore}")

    /* The engine still settles normally, so nothing was left latched. */
    let healthy = Array<Byte>(1, repeat: 0)
    require(spawnScoped { a.direct.readAt(0, healthy) }.await() == 1,
        "${id}: the engine stopped settling after the source retirement")
    nmEvent(id, "post-retirement request settled normally")
}

/* ------------------------------------------------------------------------- */
/* M36 (PR38): measured retained-byte peaks across two publish windows        */
/* ------------------------------------------------------------------------- */

/*
 * The shared byte budget admits exactly one request of the capability bound,
 * and the completion capacity is 2, so a refusal is attributable to bytes. Two
 * windows are separated by dispatcher gates:
 *   - after the native ack, before publication: the record is consumed, the
 *     authority block of the request is still retained, and a second binding is
 *     refused for bytes while a completion slot is free;
 *   - after publication, before authorityRetired: the notification no longer
 *     reaches the request, and the second binding is still refused; once the
 *     authority is retired the bytes return and the second binding is admitted.
 * The measured peak counts only per-request retained bytes (byte buffer plus
 * arbitration block), sampled simultaneously, excluding engine fixed facilities
 * and per-file objects.
 */
func nmBytePeak(a: FileViews, b: FileViews, engine: LinuxEngine, p: LinuxProbe, clock: ManualClock): Unit {
    let id = "M36"
    let baseRetained = engine.metric(LinuxEngineMetric.RetainedBytes)
    let basePeak = engine.metric(LinuxEngineMetric.RetainedBytesPeak)
    /*
     * The ordinary byte budget is a host-side reservation limit, so it is not
     * readable from the engine. What this case proves about it is behavioural:
     * while one request is retained a second request is refused, and after the
     * retained bytes return the same request is admitted. Each step is asserted
     * below rather than derived from a configured number.
     */
    qualificationLogLine("[nm] ${id} baseline retained=${baseRetained} peak=${basePeak}")

    /*
     * Two retained amounts are involved: the request's byte buffer, released by
     * the native ack, and its arbitration block, released only when the request
     * object is destroyed. The block size is reported by the engine, so the
     * expected values below are exact rather than "greater than".
     */
    let jobBytes = Int64(2)
    let destination = Array<Byte>(3, repeat: 0x58)
    let blockBytes = engine.metric(LinuxEngineMetric.BlockBytes)
    require(blockBytes > 0, "${id}: the engine reported no request block size")
    let afterAckExpected = baseRetained + blockBytes
    let peakExpected = baseRetained + jobBytes + blockBytes
    p.armMixed(LinuxProbe.BeforeClaim, [LinuxProbe.BeforeDrain, LinuxProbe.AfterAck, LinuxProbe.AfterPublish])
    let token = CancellationSource()
    let deadline = clock.now() + Duration.second * 2
    let issued = Latch()
    let awaitExited = Latch()
    let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    let observer = Array<Option<Thread>>(1, repeat: None)
    let holding = spawnScoped {
        let options = IOOptions(token: token.token, deadline: Some(deadline))
        let op = a.async.readAt(0, destination, options: options)
        exposed[0] = Some(op)
        observer[0] = Some(Thread.currentThread)
        issued.open()
        try { op.await() } finally { awaitExited.open() }
    }

    try {
        issued.wait()
        let op = exposed[0].getOrThrow()
        p.waitHit()
        // The owner is already in the public await before the first syscall can run.
        waitUntilObserving(observer)
        p.releaseNative()

        require(p.waitHitAt(LinuxProbe.BeforeDrain), "${id}: missing original record before the copy")
        // Qualification-only inspection with the sole dispatcher parked before touching the payload.
        let beforeCopy = String.fromUtf8(destination)
        require(beforeCopy == "XXX" && !op.isCompleted && !awaitExited.isOpen(),
            "${id}: destination or public result changed before copy")
        qualificationLogLine("[nm] M36 before-copy destination=${beforeCopy}")
        p.releaseStep(LinuxProbe.BeforeDrain)

        require(p.waitHitAt(LinuxProbe.AfterAck), "${id}: the after-ack window was never entered")
        let afterCopy = String.fromUtf8(destination)
        require(afterCopy == "AAX", "${id}: copy must deliver exactly the file prefix and retain the sentinel")
        qualificationLogLine("[nm] M36 after-copy destination=${afterCopy}")
        let afterAckRetained = engine.metric(LinuxEngineMetric.RetainedBytes)
        require(afterAckRetained == afterAckExpected,
            "${id}: ack released more or less than the native buffer")
        qualificationLogLine("[nm] ${id} window=after-ack retained=${afterAckRetained} buffer-released block-retained")
        token.cancel()
        qualificationLogLine("[nm] ${id} window=after-ack old-token-cancelled")
        require(nmRefusal(id, b, engine, clock, "after-ack"),
            "${id}: a second binding was admitted inside the shared byte budget (after ack)")
        nmRequireUnpublished(op, awaitExited, "after-ack")

        p.releaseStep(LinuxProbe.AfterAck)
        require(p.waitHitAt(LinuxProbe.AfterPublish), "${id}: the after-publish window was never entered")
        let afterPublishRetained = engine.metric(LinuxEngineMetric.RetainedBytes)
        require(afterPublishRetained == afterAckExpected,
            "${id}: the native arbitration block was not held until retirement")
        qualificationLogLine("[nm] ${id} window=after-publish retained=${afterPublishRetained} authority-not-yet-retired")
        clock.advance()
        qualificationLogLine("[nm] ${id} window=after-publish old-deadline-crossed")
        require(nmRefusal(id, b, engine, clock, "after-publish"),
            "${id}: the shared byte budget was not enforced after publication")
        nmRequireUnpublished(op, awaitExited, "after-publish")
    } finally { p.release() }

    let transferred = holding.await()
    let original = exposed[0].getOrThrow()
    let completed = original.isCompleted
    let returned = awaitExited.isOpen()
    let (credits, bytes) = hostLedgerForQualification()
    require(transferred == jobBytes && completed && returned && credits == 0 && bytes == 0 &&
        original.await() == transferred && String.fromUtf8(destination) == "AAX",
        "${id}: original public result or its retired charge was lost")
    qualificationLogLine("[nm] ${id} public completed=${completed} await-exited=${returned} transferred=${transferred} ledger=${credits},${bytes}")
    nmSettle(id, "authority retired", { => engine.metric(LinuxEngineMetric.RetainedBytes) == baseRetained })

    let peak = engine.metric(LinuxEngineMetric.RetainedBytesPeak)
    require(peak == peakExpected,
        "${id}: the retained-byte peak was ${peak}, expected exactly ${peakExpected} " +
        "(one in-flight request: ${jobBytes} bytes plus its ${blockBytes}-byte block)")
    qualificationLogLine("[nm] ${id} peak=${peak} per-request=buffer+${blockBytes}-byte-block returned-to-baseline=" +
        "${engine.metric(LinuxEngineMetric.RetainedBytes)}")

    /* The second binding recovers, and is unaffected by the earlier notification. */
    let after = Array<Byte>(1, repeat: 0)
    require(spawnScoped { b.direct.readAt(0, after) }.await() == 1,
        "${id}: the second binding did not recover after the authority retired")
    qualificationLogLine("[nm] ${id} second-binding-recovered independent-of-old-notification")
}

private func nmRequireUnpublished(op: Operation<Int64>, awaitExited: Latch, phase: String): Unit {
    let completed = op.isCompleted
    let returned = awaitExited.isOpen()
    let (credits, bytes) = hostLedgerForQualification()
    require(!completed && !returned && credits == 1 && bytes == 2048,
        "M36/${phase}: sealed or acknowledged work became observable or released host quota")
    qualificationLogLine("[nm] M36 observed window=${phase} completed=${completed} await-exited=${returned} ledger=${credits},${bytes}")
}

/*
 * One refusal probe: Busy(0), and no native data submission. The dispatcher is
 * parked in this window and the scenario is single-threaded here, so a change
 * in the engine-wide submission counter could only come from this call.
 */
func nmRefusal(id: String, b: FileViews, engine: LinuxEngine, clock: ManualClock, window: String): Bool {
    let dispatchedBefore = engine.counter(LinuxEngineEvent.SubmittedData)
    let sentinel = Array<Byte>(2, repeat: 0x58)
    let options = IOOptions(deadline: Some(clock.now() + Duration.second))
    let refused = spawnScoped {
        try {
            b.direct.readAt(0, sentinel, options: options)
            false
        } catch (e: IOException) {
            e.kind == IOErrorKind.Busy && e.transferred == 0
        }
    }.await()
    if (!refused) { return false }
    require(sentinel[0] == 0x58 && sentinel[1] == 0x58, "${id}/${window}: the refused request wrote its destination")
    require(engine.counter(LinuxEngineEvent.SubmittedData) == dispatchedBefore,
        "${id}/${window}: the refused request was dispatched to the native engine")
    true
}

/* ------------------------------------------------------------------------- */
/* M23 (PR25): native allocation failure after admission, before delegation   */
/* ------------------------------------------------------------------------- */

/*
 * A real native request allocation failure must be published through the
 * Operation already reserved by the managed host. Once both request-allocation
 * failures are consumed, the binding's ordinary slot and byte reservation are reusable.
 */
func nmAllocFailure(a: FileViews, engine: LinuxEngine): Unit {
    let id = "M23"
    let submittedBefore = engine.metric(LinuxEngineMetric.Submitted)
    let ackedBefore = engine.metric(LinuxEngineMetric.Acknowledged)
    let completedBefore = engine.metric(LinuxEngineMetric.Completed)
    let syscallsBefore = engine.counter(LinuxEngineEvent.Syscalls)

    engine.failRequestAllocationForProbe(a, 2)
    let dst = Array<Byte>(2, repeat: 0x58)
    let original = spawnScoped {
        unsafe { ol_m23_arm() }
        try {
            let op = a.async.readAt(0, dst)
            require(op.isCompleted, "native failure did not use the pre-reserved completion")
            let first = nmReadAllocError(op)
            require(refEq(nmReadAllocError(op), first), "original completed failure was not stable")
            nmEvent(id, "facade=async pre-reserved-completion original-observations=2")
            requireM23ReservationRefused(a, "async")
            first
        } finally { unsafe { ol_m23_reset() } }
    }.await()
    let same = spawnScoped {
        unsafe { ol_m23_arm() }
        try {
            let matching = try {
                a.direct.readAt(0, dst)
                false
            } catch (e: IllegalStateException) {
                refEq(e, original)
            }
            requireM23ReservationRefused(a, "direct")
            matching
        } finally { unsafe { ol_m23_reset() } }
    }.await()
    require(same && original.message == "Native request allocation failed", "allocation failure was reconstructed")
    nmEvent(id, "facade=direct pre-reserved-completion=stable")
    require(engine.metric(LinuxEngineMetric.Submitted) == submittedBefore,
        "${id}: an unallocated request was counted as natively admitted")
    require(engine.metric(LinuxEngineMetric.Completed) == completedBefore && dst[0] == 0x58 && dst[1] == 0x58,
        "${id}: allocation failure fabricated a native result or touched the destination")
    require(engine.metric(LinuxEngineMetric.Acknowledged) == ackedBefore,
        "${id}: a request with no native storage reported an ack")
    require(engine.counter(LinuxEngineEvent.Syscalls) == syscallsBefore,
        "${id}: the failed request made a system call")
    nmEvent(id, "preserved-original-exception native-submit=0 ack=0 syscalls=0")

    let healthy = Array<Byte>(2, repeat: 0x58)
    require(spawnScoped { a.direct.readAt(0, healthy) }.await() == 2 && healthy[0] == 0x41 && healthy[1] == 0x41,
        "${id}: the sole slot and byte reservation were not reusable")
    nmEvent(id, "slot-and-credit-reusable")
}

private func requireM23ReservationRefused(a: FileViews, facade: String): Unit {
    let refused = try {
        a.async.readAt(0, [])
        false
    } catch (e: IllegalStateException) {
        e.message == "M23 result reservation refused"
    }
    require(refused, "M23: empty read could allocate a new result while the fault was active")
    eprintln("[nm] M23 facade=${facade} empty-result-reservation-refused=${refused}")
}

private func nmReadAllocError(op: Operation<Int64>): IllegalStateException {
    try { op.await() } catch (e: IllegalStateException) { return e }
    throw IllegalArgumentException("expected raw allocation failure")
}

/* ------------------------------------------------------------------------- */
/* M28 (PR30/NE07): stale and duplicate records must not touch a live request */
/* ------------------------------------------------------------------------- */

/*
 * A real read is held in the dispatcher before any copy. While it is held, a
 * record for an identity that is not live is queued; the dispatcher must reject
 * it by identity, without reading its count, copying into any destination or
 * releasing the live request's buffer. The live record then delivers its prefix
 * exactly once, and a later request is unaffected.
 */
func nmStaleRecord(a: FileViews, engine: LinuxEngine, p: LinuxProbe): Unit {
    let id = "M28"
    let dst = Array<Byte>(3, repeat: 0x58)
    let oldStop = CancellationSource()
    let acknowledgments = engine.metric(LinuxEngineMetric.Acknowledged)
    p.armMixed(LinuxProbe.AfterIO, [LinuxProbe.BeforeDrain])
    let first = spawnScoped {
        expectIO(IOErrorKind.Cancelled, 2,
            { => a.async.readAt(0, dst, options: IOOptions(token: oldStop.token)).await(); () })
    }
    p.waitHit()
    oldStop.cancel()
    p.releaseNative()
    try {
        require(p.waitHitAt(LinuxProbe.BeforeDrain), "cancelled read did not retire")
        require(dst[0] == 0x58 && dst[1] == 0x58 && dst[2] == 0x58, "cancelled read copied before retirement")
    } finally { p.release() }
    first.await()
    require(dst[0] == 0x61 && dst[1] == 0x62 && dst[2] == 0x58, "cancelled read lost its valid prefix")
    nmEvent(id, "cancelled-prefix=abX")

    let later = Array<Byte>(3, repeat: 0x58)
    let rejected = engine.counter(LinuxEngineEvent.RejectedTestRecords)
    p.arm(LinuxProbe.BeforeClaim)
    let second = spawnScoped { a.async.readAt(2, later).await() }
    p.waitHit()
    try {
        engine.synthesiseRecordForProbe(a, 1, IOErrorKind.Cancelled.statusCode, 2)
        engine.synthesiseRecordForProbe(a, 1, IOErrorKind.Cancelled.statusCode, 2)
        nmSettle(id, "old record and replay rejected", { =>
            engine.counter(LinuxEngineEvent.RejectedTestRecords) == rejected + 2
        })
        require(later[0] == 0x58 && later[1] == 0x58 && later[2] == 0x58 &&
            engine.metric(LinuxEngineMetric.Acknowledged) == acknowledgments + 1 &&
            engine.metric(LinuxEngineMetric.Outstanding) == 1, "replayed record touched the new request")
    } finally { p.release() }
    require(second.await() == 2 && later[0] == 0x63 && later[1] == 0x64 && later[2] == 0x58,
        "new request was not the unique owner of its buffer")
    require(engine.metric(LinuxEngineMetric.Acknowledged) == acknowledgments + 2, "unexpected real acknowledgment count")
    nmEvent(id, "old-generation-rejections=2 real-acknowledgments=2")
}

/* ------------------------------------------------------------------------- */
/* Entry point                                                                */
/* ------------------------------------------------------------------------- */

/*
 * Dispatches one native matrix scenario. Returns false for an unknown identity
 * so the caller can report it as unknown rather than as a failed assertion.
 * A recognised case returns true only after all of its assertions passed.
 */
func runNativeMatrix(scenario: String, a: FileViews, b: FileViews, engine: LinuxEngine, p: LinuxProbe,
    clock: ManualClock, path: String): Bool {
    match (scenario) {
        case "nm-m1-stop-order" => nmStopOrder(a, engine, p)
        case "nm-m2-credit-control" => nmControlCredit("M2", a, b, engine, p)
        case "nm-m5-wake-merge" => nmWakeMerge(a, b, engine, p)
        case "nm-m6-notify" => nmNotify(a, b, engine, p, path)
        case "nm-m7-final-join" => nmFinalJoin(a, b, engine, p)
        case "nm-m8-seek" => nmSeek(a, engine, p)
        case "nm-m19-close-credit" => nmCloseLane(a, b, engine, p)
        case "nm-m23-alloc-fail" => nmAllocFailure(a, engine)
        case "nm-m24-wake-failure" => nmWakeFailure(a, engine, p)
        case "nm-m28-stale-record" => nmStaleRecord(a, engine, p)
        case "nm-m31-zero-syscall" => nmZeroSyscall(a, engine, p, clock)
        case "nm-m36-byte-peak" => nmBytePeak(a, b, engine, p, clock)
        case _ => return false
    }
    true
}
