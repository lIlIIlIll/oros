package oros_consumer

import oros.concurrent.{CancellationSource, TaskScope, spawnScoped}
import oros.io.*
import oros.time.*
import oros_linux.{LinuxCombined, LinuxProbe, linuxCombinedWithProbe}
import std.sync.Monitor

private class ScopeOutcome {
    private let gate = Monitor()
    private var done = false

    func markReturned(): Unit { synchronized(gate) { done = true; gate.notifyAll() } }

    /* A bounded negative observation while the native or seal barrier is held. */
    func returnedDuring(window: Duration): Bool {
        let clock = SystemClock()
        let deadline = clock.now() + window
        synchronized(gate) {
            while (!done) {
                let remaining = deadline - clock.now()
                if (remaining <= Duration.Zero) { return false }
                gate.wait(timeout: remaining)
            }
            true
        }
    }
}

private func droppedStreamRead(views: StreamViews, probe: LinuxProbe, kind: String,
    raises: Bool, send: (Array<Byte>) -> Int64): Unit {
    let reader = views.async.reader.getOrThrow()
    let charge = if (kind == "tcp") { 4096 } else { 8192 }
    // The 8192-byte binding budget is split only for duplex endpoints.
    let bodyReady = Latch()
    let allowExit = Latch()
    let draining = Latch()
    let extraRetired = Latch()
    let returned = ScopeOutcome()
    let original = IllegalArgumentException("sentinel from the stream owner")
    let dst = Array<Byte>(3, repeat: 0x58)
    let payload: Array<Byte> = [0x61, 0x62]
    let path = if (raises) { "exception" } else { "normal" }
    probe.armManaged(LinuxProbe.AfterPublish)
    var readHeld = false
    try {
        require(unsafe { ol_test_stream_read_barrier_arm() } == 0, "Could not hold active stream read")
        readHeld = true
        let task = spawnScoped {
            // Do not retain or await the operation; only its owner can drain it.
            reader.read(dst, options: IOOptions())
            let witness = TaskScope.current().getOrThrow().registerRetirement({ => draining.open() })
            let _ = spawn {
                draining.wait()
                witness.retired()
                extraRetired.open()
            }
            bodyReady.open()
            allowExit.wait()
            if (raises) { throw original }
            7
        }
        let observer = spawn {
            try {
                require(task.await() == 7 && !raises, "Wrong result for the scope body")
            } catch (e: IllegalArgumentException) {
                require(raises && refEq(e, original), "A lost operation replaced the original scope error")
            } finally { returned.markReturned() }
        }
        bodyReady.wait()
        require(send(payload) == 2, "Could not feed the owned read")
        require(unsafe { ol_test_stream_read_barrier_wait(5000) } == 1 &&
            unsafe { ol_test_stream_read_barrier_bytes() } == 2, "Native did not consume the scoped prefix")
        allowExit.open()
        extraRetired.wait()
        let (beforeCredit, beforeBytes) = hostLedgerForQualification()
        require(!returned.returnedDuring(Duration.millisecond * 100) && beforeCredit == 1 && beforeBytes == charge &&
            dst[0] == 0x58 && dst[1] == 0x58 && dst[2] == 0x58,
            "Scope exited before the dropped native request retired")
        eprintln("[stream] dropped ${kind} path=${path} native=2 ledger=${beforeCredit},${beforeBytes} dst=XXX returned=false")
        require(unsafe { ol_test_stream_read_barrier_resume() } == 0, "Could not release native read")
        readHeld = false
        require(probe.waitHitAt(LinuxProbe.AfterPublish), "Dropped operation did not reach host seal")
        let (sealedCredit, sealedBytes) = hostLedgerForQualification()
        require(!returned.returnedDuring(Duration.millisecond * 100) && sealedCredit == 1 && sealedBytes == charge &&
            dst[0] == 0x61 && dst[1] == 0x62 && dst[2] == 0x58,
            "Sealing released the scope or ordinary quota before authority returned")
        eprintln("[stream] dropped ${kind} path=${path} sealed=1 ledger=${sealedCredit},${sealedBytes} dst=abX returned=false")
        probe.releaseStep(LinuxProbe.AfterPublish)
        observer.get()
        let (afterCredit, afterBytes) = hostLedgerForQualification()
        require(afterCredit == 0 && afterBytes == 0, "Scope return left native budget held")
        eprintln("[stream] dropped ${kind} path=${path} returned=original ledger=${afterCredit},${afterBytes}")
    } finally {
        allowExit.open()
        if (readHeld) { unsafe { ol_test_stream_read_barrier_resume(); () } }
        probe.release()
    }
}

func streamDroppedScope(clock: Clock, fd: Int32, kind: String, capabilities: CapabilitySet,
    send: (Array<Byte>) -> Int64, closePeer: () -> Unit): Unit {
    let probe = LinuxProbe()
    let engine = linuxCombinedWithProbe(EngineLimits(8192, 1, 1), 4096, 8192, clock: clock, probe: Some(probe))
    var adopted = false
    try {
        let views = engine.adoptStream(fd, capabilities)
        adopted = true
        droppedStreamRead(views, probe, kind, false, send)
        droppedStreamRead(views, probe, kind, true, send)
        spawnScoped { views.direct.close() }.await()
    } finally {
        if (!adopted) { unsafe { close(fd); () } }
        closePeer()
        engine.shutdown()
    }
}

func streamObservers(clock: Clock): Unit {
    let pair = TcpStreamPair()
    let probe = LinuxProbe()
    let engine = linuxCombinedWithProbe(EngineLimits(8192, 1, 1), 4096, 8192, clock: clock, probe: Some(probe))
    var adopted = false
    unsafe { ol_stream_trace_set(3) }
    try {
        let views = engine.adoptStream(pair.local, streamCapabilities(true))
        adopted = true
        let reader = views.async.reader.getOrThrow()
        let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
        let early = Array<Option<Thread>>(3, repeat: None)
        let returned = Array<Bool>(4, repeat: false)
        let observed = Monitor()
        let source = CancellationSource()
        let dst = Array<Byte>(3, repeat: 0x58)
        let onReturn = { op: Operation<Int64>, id: Int64 =>
            let n = op.await()
            synchronized(observed) { returned[id] = true }
            n
        }
        let verifyWaiting = { =>
            require(synchronized(observed) { !returned[0] && !returned[1] && !returned[2] && !returned[3] },
                "An observer returned before authority retirement")
        }
        probe.armManaged(LinuxProbe.AfterPublish)
        let ownerReady = Latch()
        let owner = spawnScoped {
            let op = reader.read(dst, options: IOOptions(token: source.token))
            exposed[0] = Some(op)
            early[0] = Some(Thread.currentThread)
            ownerReady.open()
            onReturn(op, 0)
        }
        ownerReady.wait()
        let op = exposed[0].getOrThrow()
        let secondReady = Latch()
        let second = spawnScoped {
            early[1] = Some(Thread.currentThread)
            secondReady.open()
            let n = onReturn(op, 1)
            expectIO(IOErrorKind.Cancelled, 0, { =>
                reader.read(Array<Byte>(1, repeat: 0x58), options: IOOptions()).await()
                ()
            })
            n
        }
        let thirdReady = Latch()
        let third = spawnScoped {
            early[2] = Some(Thread.currentThread)
            thirdReady.open()
            onReturn(op, 2)
        }
        secondReady.wait()
        thirdReady.wait()
        waitUntilObserving(early)
        second.requestCancel()
        waitUntilObserving(early)
        verifyWaiting()
        require(!op.isCompleted && dst[0] == 0x58 && dst[1] == 0x58 && dst[2] == 0x58,
            "Observer cancellation decided the shared read")
        eprintln("[stream] observers early=pending:3 own-cancel=1 dst=XXX")
        let payload: Array<Byte> = [0x61, 0x62]
        require(pair.peerWrite(payload) == 2 && probe.waitHitAt(LinuxProbe.AfterPublish), "Read did not seal")
        let late = Array<Option<Thread>>(1, repeat: None)
        let lateReady = Latch()
        let fourth = spawnScoped {
            late[0] = Some(Thread.currentThread)
            lateReady.open()
            onReturn(op, 3)
        }
        lateReady.wait()
        waitUntilObserving(late)
        source.cancel()
        op.requestCancel()
        require(!op.isCompleted && dst[0] == 0x61 && dst[1] == 0x62 && dst[2] == 0x58,
            "Seal changed prefix or exposed the result")
        let (credits, bytes) = hostLedgerForQualification()
        require(credits == 1 && bytes == 4096, "Seal returned the original quota")
        verifyWaiting()
        eprintln("[stream] observers sealed pending=4 dst=abX ledger=${credits},${bytes} late-stop=2")
        probe.releaseStep(LinuxProbe.AfterPublish)
        require(owner.await() == 2 && second.await() == 2 && third.await() == 2 && fourth.await() == 2,
            "Observers did not get one stable result")
        let next: Array<Byte> = [0x64]
        let after = Array<Byte>(1, repeat: 0x58)
        require(pair.peerWrite(next) == 1 &&
            spawnScoped { reader.read(after, options: IOOptions()).await() }.await() == 1 && after[0] == 0x64,
            "Observer's own cancelled read affected the successor")
        let (afterCredits, afterBytes) = hostLedgerForQualification()
        require(op.isCompleted && afterCredits == 0 && afterBytes == 0, "Public result still owns quota")
        eprintln("[stream] observers returns=2,2,2,2 own-checkpoint=Cancelled(0) next=d ledger=${afterCredits},${afterBytes}")
    } finally {
        probe.release()
        engine.shutdown()
        if (!adopted) { unsafe { close(pair.local); () } }
        pair.closePeer()
    }
}
