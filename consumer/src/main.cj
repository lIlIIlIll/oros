package oros_consumer

import oros.bytes.ByteView
import oros.time.*
import oros.concurrent.*
import oros.io.*
import oros_linux.*
import std.sync.Monitor
import std.collection.ArrayList
import std.time.MonoTime

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

func expectIO(kind: IOErrorKind, count: Int64, body: () -> Unit): Unit {
    try { body() } catch (e: IOException) {
        require(e.kind == kind && e.transferred == count, "Unexpected ${e.message}")
        return
    }
    throw IllegalStateException("Expected I/O status ${kind}")
}

class Latch {
    private let gate = Monitor()
    private var ready = false

    func open(): Unit { synchronized(gate) { ready = true; gate.notifyAll() } }

    func wait(): Unit {
        synchronized(gate) {
            while (!ready) {
                if (!gate.wait(timeout: Duration.second * 5)) { throw IllegalStateException("Latch timed out") }
            }
        }
    }

    func isOpen(): Bool { synchronized(gate) { ready } }
}

class HeldAlarm {
    let claimed = Latch()
    let resume = Latch()
    let cancelling = Latch()
    let quiet = Latch()
}

class TestAlarm <: WakeToken {
    private let gate = Monitor()
    private let id: Int64
    private let hold: Option<HeldAlarm>
    private var callback: Option<() -> Unit>
    private var running = false
    private var cancelled = false

    init(id: Int64, callback: () -> Unit, hold: Option<HeldAlarm>) {
        this.id = id
        this.hold = hold
        this.callback = Some(callback)
    }

    func fire(): Unit {
        let action = synchronized(gate) {
            let f = callback
            callback = None
            if (f.isSome()) { running = true }
            f
        }
        if (let Some(f) <- action) {
            println("[clock] due id=${id}")
            try {
                if (let Some(control) <- hold) {
                    control.claimed.open()
                    control.resume.wait()
                }
                f()
            } finally { synchronized(gate) { running = false; gate.notifyAll() } }
        }
    }

    public func cancelWake(): Unit {
        if (let Some(control) <- hold) { control.cancelling.open() }
        synchronized(gate) {
            callback = None
            while (running) { gate.wait() }
            if (!cancelled) {
                cancelled = true
                println("[clock] quiet id=${id}")
            }
        }
        if (let Some(control) <- hold) { control.quiet.open() }
    }
}

class ManualClock <: Clock {
    let domain = ClockDomain()
    let origin = MonotonicInstant(MonoTime.now(), domain: domain)
    private let gate = Monitor()
    private var current = origin
    private var nextId: Int64 = 0
    private var nextHold: Option<HeldAlarm> = None
    private var nextScheduleFailure: Option<Exception> = None
    private var nextScheduleError: Option<Error> = None
    private let alarms = ArrayList<(MonotonicInstant, TestAlarm)>()

    public func now(): MonotonicInstant { synchronized(gate) { current } }

    func holdNextAlarm(): HeldAlarm {
        synchronized(gate) {
            require(nextHold.isNone(), "previous alarm hold was not used")
            let hold = HeldAlarm()
            nextHold = Some(hold)
            hold
        }
    }

    func failNextSchedule(error: Exception): Unit {
        synchronized(gate) {
            require(nextScheduleFailure.isNone() && nextScheduleError.isNone(),
                "previous schedule failure was not used")
            nextScheduleFailure = Some(error)
        }
    }

    func failNextScheduleError(error: Error): Unit {
        synchronized(gate) {
            require(nextScheduleFailure.isNone() && nextScheduleError.isNone(),
                "previous schedule failure was not used")
            nextScheduleError = Some(error)
        }
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let (injectedException, injectedError) = synchronized(gate) {
            let exception = nextScheduleFailure
            let error = nextScheduleError
            nextScheduleFailure = None
            nextScheduleError = None
            (exception, error)
        }
        if (let Some(error) <- injectedException) { throw error }
        if (let Some(error) <- injectedError) { throw error }
        let (created, due) = synchronized(gate) {
            nextId++
            let alarm = TestAlarm(nextId, onDue, nextHold)
            nextHold = None
            println("[clock] scheduled id=${nextId}")
            let due = at - current <= Duration.Zero
            if (!due) { alarms.add((at, alarm)) }
            (alarm, due)
        }
        if (due) { created.fire() }
        created
    }

    func advance(): Unit {
        let ready = ArrayList<TestAlarm>()
        synchronized(gate) {
            current = current + Duration.second * 3
            var index: Int64 = 0
            while (index < alarms.size) {
                let (at, alarm) = alarms[index]
                if (at - current <= Duration.Zero) {
                    ready.add(alarm)
                    alarms.remove(at: index)
                } else {
                    index++
                }
            }
        }
        for (alarm in ready) { alarm.fire() }
    }
}

func smoke(a: FileViews, b: FileViews): Unit {
    let input: Array<Byte> = [0x58, 0x61, 0x62, 0x63, 0x64, 0x59]
    let sent = spawnScoped { a.async.writeAt(1, ByteView(input).slice(1, 4)).await() }.await()
    require(sent == 2, "bounded async positioned write")
    let destination = Array<Byte>(3, repeat: 0x58)
    let n = spawnScoped { a.direct.readAt(1, destination) }.await()
    require(n == 2 && destination[0] == 0x61 && destination[1] == 0x62 && destination[2] == 0x58, "read prefix")
    require(spawnScoped { a.direct.position() }.await() == 0, "At changed position")
    require(spawnScoped { a.async.seek(SeekFrom.Begin(5)).await() }.await() == 5, "seek")
    require(spawnScoped { a.direct.position() }.await() == 5, "shared cursor")
    require(spawnScoped { a.async.length().await() }.await() == 7, "file length")
    spawnScoped { a.direct.close(); a.async.close().await() }.await()
    let other = Array<Byte>(1, repeat: 0)
    require(spawnScoped { b.direct.readAt(0, other) }.await() == 1 && other[0] == 0x42, "other file remains open")
    println("real transfer: Async writeAt=2, Direct readAt=2, seek/position=5, other file=B")
}

func stopBeforeAndAfter(a: FileViews, p: LinuxProbe): Unit {
    for (usingAsync in [true, false]) {
        for (point in [LinuxProbe.BeforeClaim, LinuxProbe.AfterClaim]) {
            let bytes = Array<Byte>(2, repeat: 0x58)
            let source = CancellationSource()
            p.arm(point)
            let task = spawnScoped {
                let opts = IOOptions(token: source.token)
                expectIO(IOErrorKind.Cancelled, if (point == LinuxProbe.BeforeClaim) { 0 } else { 2 }, { =>
                    if (usingAsync) { a.async.read(bytes, options: opts).await() }
                    else { a.direct.read(bytes, options: opts) }
                    ()
                })
            }
            p.waitHit()
            source.cancel()
            p.release()
            task.await()
            let prefix: Byte = if (point == LinuxProbe.BeforeClaim) { 0x58 } else { 0x41 }
            require(bytes[0] == prefix, "wrong prefix for stopped read")
        }
    }
    require(spawnScoped { a.direct.position() }.await() == 4, "permit winner progress")
}

func lateSuccess(a: FileViews, p: LinuxProbe): Unit {
    for (writing in [false, true]) {
        let source = CancellationSource()
        let bytes = Array<Byte>(3, repeat: 0x58)
        p.arm(LinuxProbe.BeforeDrain)
        let task = spawnScoped {
            let options = IOOptions(token: source.token)
            if (writing) { a.async.writeAt(0, ByteView(bytes), options: options).await() }
            else { a.async.readAt(0, bytes, options: options).await() }
        }
        p.waitHit()
        require(bytes[0] == 0x58, "copy before release")
        source.cancel()
        p.release()
        require(task.await() == 2, "late stop overwrote success")
        if (!writing) { require(bytes[0] == 0x41 && bytes[2] == 0x58, "read prefix or suffix") }
    }
}

func upstream(a: FileViews, p: LinuxProbe, clock: ManualClock): Unit {
    let pre = CancellationSource()
    pre.cancel()
    spawnScoped {
        expectIO(IOErrorKind.Cancelled, 0, { => a.direct.read(Array<Byte>(1, repeat: 0), options: IOOptions(token: pre.token)); () })
    }.await()
    for (timeout in [false, true]) {
        let source = CancellationSource()
        let bytes = Array<Byte>(2, repeat: 0x58)
        p.arm(LinuxProbe.BeforeClaim)
        let task = spawnScoped {
            let opts = IOOptions(token: source.token,
                deadline: if (timeout) { Some(clock.origin + Duration.second * 2) } else { None })
            expectIO(if (timeout) { IOErrorKind.TimedOut } else { IOErrorKind.Cancelled }, 0,
                { => a.async.read(bytes, options: opts).await(); () })
        }
        p.waitHit()
        if (timeout) { clock.advance() } else { source.cancel() }
        p.release()
        task.await()
        require(bytes[0] == 0x58, "stopped request copied data")
    }
    require(spawnScoped { a.direct.position() }.await() == 0, "stopped request did I/O")
}

/*
 * First stop class wins (§ Provider 3.5).
 *
 * `upstream` cannot detect a priority-based arbiter: each of its rounds arms a
 * token *or* a deadline, never both, so "prefer TimedOut whenever a deadline
 * exists" passes it. Here a cancellation token and a deadline are both live on
 * one request, and cancellation is delivered first; an arbiter that ranks
 * classes instead of latching the first one reports TimedOut here.
 */
func stopKindOrder(a: FileViews, p: LinuxProbe, clock: ManualClock): Unit {
    let source = CancellationSource()
    let bytes = Array<Byte>(2, repeat: 0x58)
    p.arm(LinuxProbe.BeforeClaim)
    let task = spawnScoped {
        let opts = IOOptions(token: source.token, deadline: Some(clock.origin + Duration.second * 2))
        expectIO(IOErrorKind.Cancelled, 0, { => a.async.read(bytes, options: opts).await(); () })
    }
    p.waitHit()
    /* Cancel wins, then the deadline becomes due on the same request. */
    source.cancel()
    clock.advance()
    p.release()
    task.await()
    require(bytes[0] == 0x58 && bytes[1] == 0x58, "stopped request copied data")
    println("[stop-kind] first=cancelled deadline-also-present latched=cancelled")

    /*
     * The same arbitration on a request that never reaches the provider: a
     * token already cancelled and an already-expired deadline. Both classes
     * are offered while the request is still being admitted, so this pins the
     * engine's own latch rather than the provider's.
     */
    clock.advance()
    let spent = CancellationSource()
    spent.cancel()
    let early = Array<Byte>(2, repeat: 0x58)
    let latched = spawnScoped {
        try {
            a.async.read(early, options: IOOptions(token: spent.token, deadline: Some(clock.origin))).await()
            None<IOErrorKind>
        } catch (e: IOException) { Some(e.kind) }
    }.await()
    require(latched == Some(IOErrorKind.Cancelled), "an expired deadline outranked the first stop class")
    require(early[0] == 0x58 && early[1] == 0x58, "pre-stopped request copied data")
    println("[stop-kind] admitted-only token-then-deadline latched=cancelled")
    require(spawnScoped { a.direct.position() }.await() == 0, "stopped request did I/O")
}

func credits(a: FileViews, b: FileViews, p: LinuxProbe, point: Int32): Unit {
    let source = CancellationSource()
    p.arm(point)
    let first = spawnScoped { a.async.read(Array<Byte>(2, repeat: 0), options: IOOptions(token: source.token)).await() }
    p.waitHit()
    source.cancel()
    try {
        spawnScoped {
            expectIO(IOErrorKind.Busy, 0, { => b.direct.read(Array<Byte>(1, repeat: 0)); () })
        }.await()
    } finally { p.release() }
    require(first.await() == 2, "original success changed")
    require(spawnScoped { b.direct.readAt(0, Array<Byte>(1, repeat: 0)) }.await() == 1, "credit not returned")
}

func scopeExit(a: FileViews, p: LinuxProbe): Unit {
    for (raising in [false, true]) {
        let leaving = Latch()
        let mayExit = Latch()
        let stopObserved = Latch()
        let probeRetired = Latch()
        let returned = Latch()
        let error = IllegalArgumentException("scope body sentinel")
        let dst = Array<Byte>(3, repeat: 0x58)
        p.arm(LinuxProbe.AfterClaim)
        let owner = spawnScoped {
            sampleScopeMigration()
            a.async.readAt(0, dst)
            let registration = TaskScope.current().getOrThrow().registerRetirement({ => stopObserved.open() })
            spawn {
                stopObserved.wait()
                registration.retired()
                probeRetired.open()
            }
            leaving.open()
            mayExit.wait()
            if (raising) { throw error }
            7
        }
        let observer = spawn {
            try {
                require(owner.await() == 7, "wrong body return")
                require(!raising, "exception lost")
            } catch (e: IllegalArgumentException) {
                require(raising && refEq(e, error), "original exception lost")
            } finally { returned.open() }
        }
        leaving.wait()
        p.waitHit()
        mayExit.open()
        probeRetired.wait()
        require(!returned.isOpen(), "scope escaped before request retired")
        require(dst[0] == 0x58 && dst[1] == 0x58 && dst[2] == 0x58, "destination changed before retirement")
        p.release()
        observer.get()
        require(dst[0] == 0x41 && dst[1] == 0x41 && dst[2] == 0x58, "scope lost the cancelled read prefix")
    }
}

func scopeReject(a: FileViews): Unit {
    let result = spawnScoped {
        spawn {
            try { a.direct.read(Array<Byte>(1, repeat: 0)); false }
            catch (_: IllegalStateException) { true }
        }.get()
    }.await()
    require(result, "plain spawn inherited the owner")
}

func failureProgress(a: FileViews, p: LinuxProbe): Unit {
    let bytes: Array<Byte> = [0x61, 0x62, 0x63]
    p.arm(LinuxProbe.AfterIO)
    let task = spawnScoped {
        expectIO(IOErrorKind.Other, 2, { => a.async.write(ByteView(bytes)).await(); () })
    }
    p.waitHit()
    try { p.injectFailure(5) } finally { p.release() }
    task.await()
    require(spawnScoped { a.direct.position() }.await() == 2, "failure lost transferred cursor progress")
    let dst = Array<Byte>(3, repeat: 0x58)
    require(spawnScoped { a.direct.readAt(0, dst) }.await() == 2 && dst[0] == 0x61 && dst[1] == 0x62 &&
        dst[2] == 0x58, "injected failure did not follow actual two-byte write")
}

func initialPosition(a: FileViews, p: LinuxProbe): Unit {
    spawnScoped {
        require(a.async.position().await() == 7, "descriptor position was not imported")
        let dst = Array<Byte>(3, repeat: 0x58)
        require(a.direct.read(dst) == 2 && dst[0] == 0x61 && dst[1] == 0x62 && dst[2] == 0x58,
            "short read from imported position")
    }.await()
    let dst = Array<Byte>(1, repeat: 0x58)
    p.arm(LinuxProbe.AfterIO)
    let task = spawnScoped {
        expectIO(IOErrorKind.Other, 1, { => a.async.read(dst).await(); () })
    }
    p.waitHit()
    try { p.injectFailure(5) } finally { p.release() }
    task.await()
    require(dst[0] == 0x63, "failed read lost its valid byte")
    spawnScoped {
        require(a.direct.readAt(0, dst) == 1 && dst[0] == 0x30, "positional read used the shared cursor")
        require(a.direct.position() == 10 && a.async.position().await() == 10, "shared position was not 10")
    }.await()
}

func stopSeek(a: FileViews, p: LinuxProbe): Unit {
    for (point in [LinuxProbe.BeforeClaim, LinuxProbe.AfterClaim, LinuxProbe.BeforeDrain]) {
        let source = CancellationSource()
        p.arm(point)
        let task = spawnScoped {
            let opts = IOOptions(token: source.token)
            if (point == LinuxProbe.BeforeClaim) {
                expectIO(IOErrorKind.Cancelled, 0, { => a.async.seek(SeekFrom.Begin(5), options: opts).await(); () })
            } else {
                require(a.direct.seek(SeekFrom.Begin(5), options: opts) == 5, "seek success overwritten")
            }
        }
        p.waitHit()
        source.cancel()
        p.release()
        task.await()
        let wanted: Int64 = if (point == LinuxProbe.BeforeClaim) { 0 } else { 5 }
        require(spawnScoped { a.direct.position() }.await() == wanted, "seek moved at the wrong point")
    }
}

func closeResults(a: FileViews, b: FileViews): Unit {
    let source = CancellationSource()
    source.cancel()
    spawnScoped {
        let old = a.async.close(options: IOOptions(token: source.token))
        expectIO(IOErrorKind.Cancelled, 0, { => old.await() })
        a.direct.close()
        expectIO(IOErrorKind.Cancelled, 0, { => old.await() })
        b.direct.abort()
        b.async.abort().await()
    }.await()
}

func sharedSlot(a: FileViews, b: FileViews, engine: LinuxEngine, p: LinuxProbe): Unit {
    let started = Latch()
    let held = Array<Option<Operation<Int64>>>(1, repeat: None)
    let dstA = Array<Byte>(1, repeat: 0x58)
    let dstB = Array<Byte>(1, repeat: 0x58)
    let competing = Array<Byte>(1, repeat: 0x58)
    p.arm(LinuxProbe.BeforeClaim)
    let task = spawnScoped {
        let read = a.async.readAt(0, dstA)
        held[0] = Some(read)
        started.open()
        read.await()
    }
    try {
        started.wait()
        p.waitHit()
        require(spawnScoped { b.direct.readAt(0, dstB) }.await() == 1 && dstB[0] == 0x42,
            "peer binding could not use the spare ordinary slot and bytes")
        let before = engine.counter(LinuxEngineEvent.SubmittedData)
        spawnScoped {
            expectIO(IOErrorKind.Busy, 0, { => a.direct.readAt(0, competing); () })
        }.await()
        require(!held[0].getOrThrow().isCompleted && dstA[0] == 0x58,
            "peer succeeded only after A completed")
        require(competing[0] == 0x58 && engine.counter(LinuxEngineEvent.SubmittedData) == before,
            "same-slot refusal reached the provider")
        println("[host-matrix] M29 peer-read=1 A-pending=true same-slot=Busy(0) native-submit-delta=0")
    } finally { p.release() }
    require(task.await() == 1 && dstA[0] == 0x41, "held operation lost")
    let closes = engine.counter(LinuxEngineEvent.SubmittedClose)
    spawnScoped { a.async.close().await(); a.direct.close() }.await()
    require(engine.counter(LinuxEngineEvent.SubmittedClose) == closes + 1, "repeated close redispatched release")
    let other = Array<Byte>(1, repeat: 0)
    spawnScoped {
        expectIO(IOErrorKind.Closed, 0, { => a.direct.read(other); () })
        require(b.direct.read(other) == 1 && other[0] == 0x42, "other binding closed too")
    }.await()
}

func bindRollback(livePath: String, candidatePath: String, p: LinuxProbe, clock: Clock): Unit {
    let engine = linuxEngineWithProbe(EngineLimits(2048, 2, 2), 2, 2048, probe: Some(p), clock: clock)
    let b = engine.openExisting(livePath)
    p.arm(LinuxProbe.BeforeBindCommit)
    let binding = spawn { expectIO(IOErrorKind.Closed, 0, { => engine.openExisting(candidatePath); () }) }
    p.waitHit()
    let finished = Latch()
    let stopping = spawn { engine.shutdown(); finished.open() }
    try {
        let observed = spawnScoped {
            for (_ in 0..2000) {
                try { b.direct.position() }
                catch (e: IOException) { if (e.kind == IOErrorKind.Closed) { return true }; throw e }
                sleep(Duration.millisecond)
            }
            false
        }.await()
        require(observed && !finished.isOpen(), "shutdown did not wait for uncommitted attach")
    } finally { p.release() }
    binding.get()
    stopping.get()
}

func escapedInvoke(a: FileViews, b: FileViews, engine: LinuxEngine, p: LinuxProbe, withhold!: Bool = false): Unit {
    let bodyReturning = Latch()
    let drainEntered = Latch()
    let witnessRetired = Latch()
    let scopeReturned = Latch()
    let checked = Latch()
    let dst = Array<Byte>(1, repeat: 0x58)
    let pending = Array<Option<Operation<Int64>>>(1, repeat: None)
    if (withhold) {
        unsafe { ol_m25_arm(1) }
        // Even a broken early shutdown must not free handles the fixture is measuring.
        p.armMixed(LinuxProbe.BeforeClaim, [LinuxProbe.BeforeNativeFree])
    } else {
        p.armMixed(LinuxProbe.BeforeClaim, [LinuxProbe.BeforeDrain])
    }
    let owner = spawnScoped {
        let op = a.async.read(dst)
        require(!op.isCompleted, "escaped invoke fabricated completion")
        pending[0] = Some(op)
        let witness = TaskScope.current().getOrThrow().registerRetirement({ => drainEntered.open() })
        spawn {
            drainEntered.wait()
            witness.retired()
            witnessRetired.open()
        }
        // Return without observing the operation; only scope drain can hold the task now.
        bodyReturning.open()
        7
    }
    let ownerJoin = spawn {
        try { owner.await() } finally { scopeReturned.open() }
    }
    try {
        bodyReturning.wait()
        p.waitHit()
        witnessRetired.wait()
        spawnScoped { expectIO(IOErrorKind.Closed, 0, { => b.direct.position(); () }) }.await()
        require(engine.counter(LinuxEngineEvent.SubmittedData) == 1 &&
            engine.counter(LinuxEngineEvent.SubmittedPosition) == 0, "faulted engine dispatched another business request")
        let finished = Latch()
        let shutdownWaiter = Array<Option<Thread>>(1, repeat: None)
        let stopping = spawn {
            shutdownWaiter[0] = Some(Thread.currentThread)
            checked.open()
            try { engine.shutdown() } finally { finished.open() }
        }
        checked.wait()
        waitUntilObserving(shutdownWaiter)
        let op = pending[0].getOrThrow()
        require(!op.isCompleted && !scopeReturned.isOpen() && !finished.isOpen() && dst[0] == 0x58,
            "The original request escaped its scope or was treated as quiescent")
        let (credits, bytes) = hostLedgerForQualification()
        require(credits == 1 && bytes == 2048, "stopped request returned host resources before trusted retirement")
        qualificationLogLine("[host-matrix] M25 scope-draining witness-retired=true operation=pending shutdown=waiting " +
            "host-credits=${credits} host-bytes=${bytes}")
        p.releaseNative()
        if (withhold) {
            monitorWithheldRecord(a, b, engine, op, dst, scopeReturned, finished)
            return
        }

        // BeforeDrain is after native take, before the dispatcher can claim, ack or copy.
        require(p.waitHitAt(LinuxProbe.BeforeDrain), "The completed native record did not reach the delivery fence")
        let (heldCredits, heldBytes) = hostLedgerForQualification()
        require(engine.metric(LinuxEngineMetric.Completed) >= 1 &&
            engine.metric(LinuxEngineMetric.Acknowledged) == 0 && !op.isCompleted &&
            !scopeReturned.isOpen() && !finished.isOpen() && !hostStoppedForQualification() &&
            dst[0] == 0x58 && heldCredits == 1 && heldBytes == 2048,
            "A generated record settled before its delivery fence was released")
        qualificationLogLine("[host-matrix] M25 record-taken native-ack=0 operation=pending scope=waiting shutdown=waiting")
        p.releaseStep(LinuxProbe.BeforeDrain)

        require(ownerJoin.get() == 7, "Scope did not return the original body result")
        require(op.isCompleted, "Scope returned before the operation completed")
        expectIO(IOErrorKind.Closed, 0, { => op.await(); () })
        expectIO(IOErrorKind.Closed, 0, { => op.await(); () })
        stopping.get()
        require(finished.isOpen() && dst[0] == 0x58, "Trusted retirement changed the zero-progress result")
        let (finalCredits, finalBytes) = hostLedgerForQualification()
        require(finalCredits == 0 && finalBytes == 0, "trusted retirement did not return host resources exactly once")
        qualificationLogLine("[host-matrix] M25 trusted-record completion=closed:0 scope-return=7 shutdown=returned " +
            "host-credits=${finalCredits} host-bytes=${finalBytes}")
    } finally { p.release() }
}

func closeUpgrade(a: FileViews, b: FileViews, p: LinuxProbe, clock: ManualClock): Unit {
    for (hasCause in [false, true]) {
        let file = if (hasCause) { b } else { a }
        let started = Latch()
        let upgraded = Latch()
        let opts = if (hasCause) { IOOptions(deadline: Some(clock.now() - Duration.second)) } else { IOOptions() }
        p.arm(LinuxProbe.BeforeClaim)
        let closer = spawnScoped {
            let old = file.async.close(options: opts)
            started.open()
            expectIO(if (hasCause) { IOErrorKind.TimedOut } else { IOErrorKind.Cancelled }, 0, { => old.await() })
            expectIO(if (hasCause) { IOErrorKind.TimedOut } else { IOErrorKind.Cancelled }, 0, { => old.await() })
            file.direct.close()
        }
        started.wait()
        p.waitHit()
        let aborter = spawnScoped {
            let abort = file.async.abort()
            upgraded.open()
            abort.await()
            file.direct.abort()
        }
        upgraded.wait()
        p.release()
        closer.await()
        aborter.await()
        require(file.direct.isClosed(), "upgraded close did not close resource")
    }
}

func shutdownFull(a: FileViews, engine: LinuxEngine, p: LinuxProbe): Unit {
    let source = CancellationSource()
    p.arm(LinuxProbe.AfterClaim)
    let reading = spawnScoped {
        expectIO(IOErrorKind.Cancelled, 2, { =>
            a.async.read(Array<Byte>(2, repeat: 0), options: IOOptions(token: source.token)).await(); ()
        })
    }
    p.waitHit()
    source.cancel()
    let started = Latch()
    let closed = Latch()
    let closing = spawnScoped {
        let op = a.async.close()
        started.open()
        op.await()
        closed.open()
    }
    started.wait()
    let stopping = spawn { engine.shutdown() }
    require(!closed.isOpen(), "close completed with outstanding file borrow")
    p.release()
    reading.await()
    closing.await()
    stopping.get()
    require(a.async.isClosed(), "shutdown left binding open")
}

func rejectedCompletion(a: FileViews, p: LinuxProbe, mode: Int32): Unit {
    let bytes = Array<Byte>(3, repeat: 0x58)
    p.rejectNextCompletion(mode)
    require(spawnScoped { a.async.readAt(0, bytes).await() }.await() == 2, "truthful result was lost")
    require(bytes[0] == 0x41 && bytes[2] == 0x58, "out-of-range write after rejected completion")
}

func unsubscribeRaces(): Unit {
    let source = CancellationSource()
    let entered = Latch()
    let release = Latch()
    let called = Latch()
    let first = source.token.subscribe({ => entered.open(); release.wait() })
    let queued = source.token.subscribe({ => called.open() })
    let cancellation = spawn { source.cancel() }
    entered.wait()
    queued.unsubscribe()
    let unsubscribing = Latch()
    let retired = Latch()
    let removal = spawn {
        unsubscribing.open()
        first.unsubscribe()
        require(release.isOpen(), "unsubscribe returned before running callback exited")
        retired.open()
    }
    unsubscribing.wait()
    require(!retired.isOpen(), "running callback did not hold registration")
    release.open()
    cancellation.get()
    removal.get()
    require(!called.isOpen(), "detached unclaimed callback was not suppressed")
    let later = CancellationSource()
    let delivered = Latch()
    let current = later.token.subscribe({ => delivered.open() })
    first.unsubscribe()
    queued.unsubscribe()
    later.cancel()
    current.unsubscribe()
    require(delivered.isOpen(), "old registration suppressed a new source")
    println("[scope] old-registration-inert")
}

func observerIsolation(a: FileViews, p: LinuxProbe): Unit {
    let ownerStarted = Latch()
    let seen = Latch()
    let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    p.arm(LinuxProbe.AfterClaim)
    let owner = spawnScoped {
        let op = a.async.readAt(0, Array<Byte>(2, repeat: 0))
        exposed[0] = Some(op)
        ownerStarted.open()
        op.await()
    }
    ownerStarted.wait()
    p.waitHit()
    let op = exposed[0].getOrThrow()
    let observer = spawnScoped { seen.open(); op.await() }
    seen.wait()
    observer.requestCancel()
    p.release()
    require(owner.await() == 2 && observer.await() == 2, "observer cancellation altered shared result")
}

func mergedWake(a: FileViews, b: FileViews, engine: LinuxEngine, probe: LinuxProbe): Unit {
    probe.arm(LinuxProbe.BeforeTake)
    let first = spawnScoped { a.async.readAt(0, Array<Byte>(1, repeat: 0)).await() }
    probe.waitHit()
    let second = spawnScoped { b.async.readAt(0, Array<Byte>(1, repeat: 0)).await() }
    try { engine.waitQueuedForProbe(2) } finally { probe.release() }
    require(first.await() == 1 && second.await() == 1, "merged wake lost a completion")
    require(spawnScoped { a.direct.length() }.await() == 7, "post-drain producer lost wake")
}

/*
 * NE06 on one bridge, in the order the track names:
 *
 *   1. two independent completions are queued while the wake channel is
 *      momentarily unwritable, so both must still be delivered exactly once;
 *   2. the peer then actually closes, which the kernel reports as EPIPE.
 *
 * Both phases run on the same engine, so this is one trajectory rather than
 * two independent branches.
 */
func disconnect(a: FileViews, b: FileViews, engine: LinuxEngine, probe: LinuxProbe): Unit {
    /*
     * The wake is made unwritable for two rounds before either request is
     * issued. Both completions therefore land in the queue while the channel
     * is deferred, which is the state this track names; no gate is needed, and
     * parking the drain would make the two observations mutually exclusive.
     */
    engine.deferWakeForProbe(2)
    let first = spawnScoped { a.async.readAt(0, Array<Byte>(1, repeat: 0)).await() }
    let second = spawnScoped { b.async.readAt(0, Array<Byte>(1, repeat: 0)).await() }
    require(first.await() == 1 && second.await() == 1,
        "a completion queued under a deferred wake was lost or settled twice")
    let deferred = engine.counter(LinuxEngineEvent.WakeDeferred)
    println("[nm] M6 phase=wake-unavailable deferred=${deferred} completions=2 settled-once")

    probe.arm(LinuxProbe.AfterClaim)
    let bytes = Array<Byte>(3, repeat: 0x58)
    let reading = spawnScoped {
        expectIO(IOErrorKind.Closed, 2, { => a.async.read(bytes).await(); () })
    }
    probe.waitHit()
    try {
        engine.disconnectForProbe()
        expectIO(IOErrorKind.Closed, 0, { => spawnScoped { b.direct.length() }.await(); () })
    } finally { probe.release() }
    reading.await()
    require(bytes[0] == 0x41 && bytes[2] == 0x58, "disconnect lost effective prefix")

    /* EOF must drive the already started owner, with no public shutdown call. */
    require(probe.waitFileNativeFreed(), "Standalone notification loss did not retire the native engine")
    require(engine.exitCauseForProbe() == 32, "Unsolicited file notification disconnect did not retain EPIPE")
    require(a.async.isClosed() && b.direct.isClosed(), "peer disconnect left a live binding")
    require(engine.metric(LinuxEngineMetric.Joined) == 1, "peer disconnect did not join the native side")
    println("[nm] M6 phase=peer-disconnect admission-stopped bindings-retired joined=1")
    println("[file] standalone notification fault automatic=freed explicit-shutdown=0")
}

func badAuthentication(): Unit {
    let p = LinuxProbe(invalidAuthentication: true)
    p.trace(3)
    try {
        let engine = linuxEngineWithProbe(EngineLimits(2048, 1, 1), 2, 2048, probe: Some(p))
        engine.shutdown()
    } catch (e: IllegalStateException) {
        require(e.message == "Notification authentication failed", "unrelated initialization failure")
        return
    }
    throw IllegalStateException("Engine accepted incorrect bridge authentication")
}

class IncompleteBinding <: ProviderBinding {
    public func attach(host: ProviderHost): AttachedProvider {
        throw IllegalStateException("Host attached an incomplete capability set")
    }
}

func verifyCapabilities(clock: Clock): Unit {
    let host = ProviderEngine(EngineLimits(2048, 1, 1), clock)
    try {
        host.bindFile(IncompleteBinding(), CapabilitySet(0, 2, 2048))
    } catch (_: IllegalArgumentException) {
        host.shutdown()
        return
    }
    throw IllegalStateException("Incomplete capability set was published")
}

func shutdownFinal(a: FileViews, b: FileViews, engine: LinuxEngine, probe: LinuxProbe): Unit {
    let returned = Latch()
    probe.arm(LinuxProbe.BeforeNativeStop)
    let stopping = spawn { engine.shutdown(); returned.open() }
    probe.waitHit()
    try {
        require(a.async.isClosed() && b.direct.isClosed(), "host shutdown returned with live bindings")
        require(!returned.isOpen(), "whole engine was reported stopped before native join")
    } finally { probe.release() }
    stopping.get()
    require(returned.isOpen(), "engine shutdown did not finish")
}

func shutdownFailure(path: String, clock: Clock, point: Int32): Unit {
    let probe = LinuxProbe()
    let engine = linuxEngineWithProbe(EngineLimits(2048, 1, 1), 2, 2048, probe: Some(probe), clock: clock)
    let file = engine.openExisting(path)
    let original = IllegalStateException("file stop failure at qualification point ${point}")
    probe.armManaged(point)
    probe.failFileShutdown(original, point)
    let observe = { =>
        try {
            engine.shutdown()
            false
        } catch (failure: Exception) { refEq(failure, original) }
    }
    let first = spawn { observe() }
    let second = try {
        require(probe.waitHitAt(point) && file.direct.isClosed() && !probe.wasFileNativeFreed(),
            "File stop gate did not hold after host retirement and before native free")
        let follower = spawn { observe() }
        require(probe.waitFileShutdownFollower(), "Independent follower did not join the original shutdown")
        follower
    } finally { probe.release() }
    require(first.get() && second.get() && observe(), "File shutdown did not share the original failure")
    require(probe.wasFileNativeFreed() && engine.metric(LinuxEngineMetric.Joined) == 1 &&
        engine.metric(LinuxEngineMetric.RetainedBytes) == 0,
        "File shutdown error left native ownership outstanding")
    let rejected = try {
        engine.breakNotificationForProbe()
        false
    } catch (failure: IllegalStateException) {
        failure.message == "No live Linux file probe"
    }
    require(rejected, "A qualification command reached the retired native engine")
    println("[file] shutdown failure phase=${point} shared=2 repeat=same joined=1 freed=1 retired-probe=rejected")
}

func shutdownLateSynthetic(path: String, clock: Clock): Unit {
    let probe = LinuxProbe()
    let engine = linuxEngineWithProbe(EngineLimits(2048, 1, 1), 2, 2048, probe: Some(probe), clock: clock)
    let file = engine.openExisting(path)
    probe.armManaged(LinuxProbe.AfterEmptyDrain)
    try {
        // Either wakes the idle dispatcher or arrives after its first empty
        // take; in both schedules the second record arrives at the same fence.
        engine.synthesiseRecordForProbe(file, -1, 0, 1)
        require(probe.waitHitAt(LinuxProbe.AfterEmptyDrain), "Dispatcher did not finish an empty drain")
        let priorRetired = engine.counter(LinuxEngineEvent.RejectedTestRecords)
        let priorDone = engine.metric(LinuxEngineMetric.PendingDone)
        require(priorRetired + priorDone == 1, "Setup lost the first synthetic record")
        engine.synthesiseRecordForProbe(file, -2, 0, 1)
        require(engine.metric(LinuxEngineMetric.PendingDone) == priorDone + 1,
            "Late synthetic record did not enqueue after the empty take")
        engine.failRequestAllocationForProbe(file, 1)
        let stopping = spawn { engine.shutdown() }
        require(probe.waitFileNativeStopRequested() && file.direct.isClosed() &&
            engine.counter(LinuxEngineEvent.SubmittedClose) == 0 && !probe.wasFileNativeFreed(),
            "Native stop did not follow fallback host close while the records were still queued")
        probe.releaseStep(LinuxProbe.AfterEmptyDrain)
        stopping.get()
        require(probe.wasFileNativeFreed() && engine.metric(LinuxEngineMetric.PendingDone) == 0 &&
            engine.counter(LinuxEngineEvent.RejectedTestRecords) == 2,
            "Dispatcher lost late untracked records or left the native engine unfreed")
        println("[file] shutdown late-synthetic host-close=fallback accepted=2 retired=2 done=0 freed=1")
    } finally { probe.release(); engine.shutdown() }
}

main(args: Array<String>): Int64 {
    if (args.size != 3) { println("usage: main <scenario> <file-a> <file-b>"); return 2 }
    let scenario = args[0]
    if (scenario == "resolver-notify-fault") {
        resolverNotifyFault()
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "resolver-result-status") {
        verifyResolverResultStatus()
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "sync-buffered-reader") {
        syncBufferedReader()
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "sync-buffered-writer") {
        syncBufferedWriter()
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "sync-reader-combinators") {
        syncReaderCombinators()
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "sync-memory-zero-capacity") {
        syncMemoryZeroCapacity()
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "async-memory") {
        asyncMemory()
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "async-composition") {
        asyncComposition(args[1])
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "async-text") {
        asyncText()
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "async-buffers") {
        asyncBuffers()
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "async-tools") {
        asyncTools()
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "ne12-init") {
        ne12InitStop()
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "bad-auth") {
        badAuthentication()
        println("PASS ${scenario}")
        return 0
    }
    let probe = LinuxProbe(initialPosition: if (scenario == "initial-position") { 7 } else { 0 },
        escapeInvoke: scenario == "escaped-invoke" || scenario == "escaped-invoke-withheld",
        workers: if (scenario == "shared-slot" || scenario == "disconnect") { 2 } else { 1 })
    probe.trace(3)
    let clock = ManualClock()
    if (scenario.startsWith("net-")) {
        match (scenario) {
            case "net-loopback" => linuxNetworkLoopback()
            case "net-stream-parity" => linuxStreamParity()
            case "net-sse-deadline" => linuxSseDeadline()
            case "net-udp-groups" => linuxUdpMulticast(args[1])
            case "net-public-clock" => linuxNetworkClockBudget()
            case "net-public-close" => linuxNetworkCloseContended()
            case "net-public-delivery" => linuxNetworkShutdownDelivery()
            case "net-delivery-witness" => netDeliveryWitness()
            case "net-close-staged" => linuxNetworkStagedClose()
            case "net-settlement" => netSettlement()
            case "net-retiring-credit" => netRetiringCredit()
            case "net-cleanup" => netCleanup()
            case "net-scope-admission" => linuxNetworkScopeAdmission()
            case "net-shutdown-fence" => linuxNetworkStagedShutdown()
            case "net-completion-fault" => linuxNetworkCompletionFault()
            case "net-decided-errno" => netDecidedErrno()
            case "net-hint-read-error" => linuxNetworkHintReadError()
            case "net-final-hint" => linuxNetworkFinalHintFault()
            case "net-registry-witness" => netRegistryVisibility()
            case "net-registry-staging-refusal" => netRegistryStagingRefusal()
            case _ => throw IllegalArgumentException("Unknown network scenario: ${scenario}")
        }
        println("PASS ${scenario}")
        return 0
    }
    if (scenario.startsWith("process-")) {
        unsafe { ol_stream_trace_set(3) }
        match (scenario) {
            case "process-tool-run" => processToolRun(args[1], args[2])
            case "process-argument-boundaries" => processArgumentBoundaries(args[1])
            case "process-capture-progress" => processCaptureProgress(args[1], args[2])
            case "process-six-lanes" => processSixLanes(args[1])
            case "process-fault-sigpipe" => processFaultSignal(args[1])
            case "process-observers" => processObservers(args[1], args[2])
            case "process-exit-windows" => processExitWindows(args[1], args[2])
            case "process-wait-fence" => processWaitFence(args[1], args[2])
            case _ => runProcessScenario(scenario, args[1], args[2], clock)
        }
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "p1-close-eio") {
        p1CloseErrors(args[1], probe, clock)
        println("PASS ${scenario}")
        return 0
    }
    if (scenario == "m36-reissue") {
        let engine = linuxEngineWithProbe(EngineLimits(2048, 1, 1), 2, 2048, probe: Some(probe), clock: clock)
        try { m36ImmediateReissue(engine.openExisting(args[1])) } finally { engine.shutdown() }
        println("PASS ${scenario}")
        return 0
    }
    /*
     * The `oros.fs` end-to-end cases need their own engine because they open
     * through the `oros.fs` selection surface rather than `openExisting`.
     */
    if (scenario == "fs-publish") {
        let engine = linuxEngineWithProbe(EngineLimits(2048, 2, 4), 2, 2048, probe: Some(probe), clock: clock)
        try { fsPublish(engine, probe, args[1]) } finally { engine.shutdown() }
        println("PASS ${scenario}")
        return 0
    }
    if (scenario.startsWith("fs-")) {
        let fsEngine = linuxEngineWithProbe(EngineLimits(2048, 2, 2), 2, 2048, probe: Some(probe), clock: clock)
        try {
            require(runFsScenarios(scenario, fsEngine, probe, args[1], args[2]), "unknown fs scenario")
        } finally { fsEngine.shutdown() }
        println("PASS ${scenario}")
        return 0
    }
    if (runMixedScenarios(scenario, args[1], clock)) {
        println("PASS ${scenario}")
        return 0
    }
    if (runStreamScenarios(scenario, clock)) {
        println("PASS ${scenario}")
        return 0
    }
    if (runStreamMatrix(scenario, clock)) {
        println("PASS ${scenario}")
        return 0
    }
    if (runHostMatrix(scenario, clock) || runPublicMatrix(scenario, args[1], args[2], probe, clock)) {
        println("PASS ${scenario}")
        return 0
    }
    let completions: Int64 = match (scenario) {
        case "shutdown-full" | "three-observers" | "nm-m2-credit-control" | "nm-m19-close-credit" |
            "nm-m23-alloc-fail" => 1
        case _ => 2
    }
    let budget: Int64 = match (scenario) {
        /* Two concurrent requests need two bindings' worth of native bytes. */
        case "merged-wake" | "nm-m5-wake-merge" | "nm-m6-notify" | "shared-slot" | "escaped-invoke-withheld" |
            "disconnect" => 4096
        case _ => 2048
    }
    let engine = linuxEngineWithProbe(EngineLimits(budget, completions, 2), 2, 2048, probe: Some(probe), clock: clock)
    if (scenario == "escaped-invoke-withheld") {
        // An assertion failure must exit, not get stuck in the intentionally blocked shutdown.
        escapedInvoke(engine.openExisting(args[1]), engine.openExisting(args[2]), engine, probe, withhold: true)
        throw IllegalStateException("withheld-record child returned before the watchdog")
    }
    try {
        let a = engine.openExisting(args[1])
        let b = engine.openExisting(args[2])
        match (scenario) {
            case "smoke" => smoke(a, b)
            case "stop-order" => stopBeforeAndAfter(a, probe)
            case "unscoped" => scopeReject(a)
            case "foreign-unscoped" => foreignScopeReject(a)
            case "three-observers" => threeObservers(a, b, probe)
            case "m11-seal" => m11SealObservers(a, b, probe)
            case "credit-before-copy" => credits(a, b, probe, LinuxProbe.BeforeDrain)
            case "upstream" => upstream(a, probe, clock)
            case "timer-quiet" => timerQuiet(a, b, probe, clock)
            case "scope-exit" => scopeExit(a, probe)
            case "late-success" => lateSuccess(a, probe)
            case "failure-progress" => failureProgress(a, probe)
            case "p1-eintr" => p1InterruptedIO(a, engine)
            case "p1-authority" => p1AuthorityFailure(a, engine, probe)
            case "p2-async-refusal" => p2AsyncRefusals(a, engine, probe, clock)
            case "p2-await-context" => p2AwaitContext(a, probe)
            case "p2-seek-range" => p2SeekRange(a, probe)
            case "p2-write-progress" => p2WriteProgress(a, clock)
            case "initial-position" => initialPosition(a, probe)
            case "stop-seek" => stopSeek(a, probe)
            case "delegated-seek" => delegatedSeek(a, probe)
            case "close-results" => closeResults(a, b)
            case "shared-slot" =>
                sharedSlot(a, b, engine, probe)
                engine.shutdown()
                bindRollback(args[2], args[1], probe, clock)
            case "close-upgrade" => closeUpgrade(a, b, probe, clock)
            case "shutdown-full" => shutdownFull(a, engine, probe)
            case "invalid-retired" => rejectedCompletion(a, probe, 1)
            case "invalid-count" => rejectedCompletion(a, probe, 2)
            case "unsubscribe" => unsubscribeRaces()
            case "escaped-invoke" => escapedInvoke(a, b, engine, probe)
            case "observer-isolation" => observerIsolation(a, probe)
            case "merged-wake" => mergedWake(a, b, engine, probe)
            case "disconnect" => disconnect(a, b, engine, probe)
            case "stop-kind-order" => stopKindOrder(a, probe, clock)
            case "capabilities" => verifyCapabilities(clock)
            case "shutdown-final" =>
                shutdownFinal(a, b, engine, probe)
                shutdownFailure(args[1], clock, LinuxProbe.BeforeNativeStop)
                shutdownFailure(args[1], clock, LinuxProbe.BeforeNativeFree)
                shutdownLateSynthetic(args[1], clock)
            case "credit-after-ack" =>
                credits(a, b, probe, LinuxProbe.AfterAck)
                credits(a, b, probe, LinuxProbe.AfterPublish)
            case _ =>
                if (!runNativeMatrix(scenario, a, b, engine, probe, clock, args[1])) {
                    throw IllegalArgumentException("Unknown scenario ${scenario}")
                }
        }
    } finally { engine.shutdown() }
    println("PASS ${scenario}")
    0
}