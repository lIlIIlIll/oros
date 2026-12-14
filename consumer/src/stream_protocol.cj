package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.time.Clock
import oros_linux.{LinuxStreamEngine, breakStreamWakeForQualification, waitStreamDestroyDoneForQualification,
    waitStreamFaultForQualification, waitStreamNotifyForQualification, waitStreamQueueForQualification,
    waitStreamTeardownCallerForQualification}

foreign {
    func ol_test_stream_hide_read_count(fd: Int32): Int32
    func ol_test_stream_fail_after_prefix(fd: Int32): Int32
}

/* The child process is allowed to exit only through the qualification watchdog. */
func streamUnknownProgress(clock: Clock): Unit {
    let bad = TcpStreamPair()
    let good = TcpStreamPair()
    let caller = TcpStreamPair()
    let engine = LinuxStreamEngine(limits: EngineLimits(8192, 2, 3), clock: clock)
    let first = engine.adopt(bad.local, streamCapabilities(true))
    let other = engine.adopt(good.local, streamCapabilities(true))
    let firstReader = first.async.reader.getOrThrow()
    let otherReader = other.async.reader.getOrThrow()
    unsafe { ol_stream_trace_set(3) }
    require(unsafe { ol_test_stream_hide_read_count(bad.local) } == 0, "Could not withhold the first count")
    let exposed = Latch()
    let operation = Array<Option<Operation<Int64>>>(1, repeat: None)
    let dst = Array<Byte>(3, repeat: 0x58)
    let _ = spawnScoped {
        let read = firstReader.read(dst, options: IOOptions())
        operation[0] = Some(read)
        exposed.open()
        read.await()
    }
    exposed.wait()
    require(waitStreamLiveRead(bad.local) == 1, "Unknown read did not submit")
    let otherDst = Array<Byte>(1, repeat: 0x59)
    let trusted = spawnScoped {
        expectIO(IOErrorKind.Closed, 0, { => otherReader.read(otherDst, options: IOOptions()).await(); () })
        other.direct.close()
    }
    require(waitStreamLiveRead(good.local) == 1, "Trusted read did not submit")
    let payload: Array<Byte> = [0x61, 0x62]
    require(bad.peerWrite(payload) == 2, "Could not feed bad record")
    require(waitStreamFaultForQualification() == 1, "Progress fault did not stop admission")
    spawnScoped {
        expectIO(IOErrorKind.Closed, 0, { => firstReader.read(Array<Byte>(), options: IOOptions()).await(); () })
    }.await()
    trusted.await()
    let (attachedBefore, invokedBefore) = hostCallsForQualification()
    expectIO(IOErrorKind.Closed, 0, { => engine.adopt(caller.local, streamCapabilities(true)); () })
    let (attachedAfter, invokedAfter) = hostCallsForQualification()
    require(attachedBefore == attachedAfter && invokedBefore == invokedAfter,
        "Refused bind reached the stream driver")
    require(other.direct.isClosed() && unsafe { ol_test_fd_is_open(good.local) } == 0 && otherDst[0] == 0x59,
        "A different binding's trusted record did not retire")
    let verifyHeld = { =>
        let (credits, bytes) = hostLedgerForQualification()
        require(credits == 1 && bytes == 4096 && !operation[0].getOrThrow().isCompleted &&
            dst[0] == 0x58 && dst[1] == 0x58 && dst[2] == 0x58 && unsafe { ol_test_fd_is_open(bad.local) } == 1,
            "Wrong progress was published or released the original request")
    }
    verifyHeld()
    eprintln("[stream] unknown retained=1,4096 original=pending,XXX trusted=Closed(0) bind=Closed(0) fd=${bad.local}")
    let shutdownCaller = spawn {
        try { engine.shutdown() }
        finally { eprintln("[stream] unknown shutdown=unexpected-exit") }
    }
    require(waitStreamTeardownCallerForQualification(), "The caller did not enter shutdown")
    require(!waitStreamDestroyDoneForQualification(250), "Shutdown destroyed untrusted progress")
    verifyHeld()
    eprintln("[stream] unknown shutdown=waiting retained=1,4096 original=pending,XXX")
    shutdownCaller.get()
    throw IllegalStateException("Shutdown returned without trusted progress")
}

func streamNotifyDisconnect(clock: Clock): Unit {
    let tcp = TcpStreamPair()
    let pipe = PipeStreamPair()
    let candidate = PipeStreamPair()
    let engine = LinuxStreamEngine(limits: EngineLimits(16384, 3, 3), clock: clock)
    var tcpAdopted = false
    var pipeAdopted = false
    var gated = false
    unsafe { ol_stream_trace_set(3) }
    try {
        let tcpViews = engine.adopt(tcp.local, streamCapabilities(true))
        tcpAdopted = true
        let pipeViews = engine.adopt(pipe.local, streamCapabilities(false))
        pipeAdopted = true
        let tcpReader = tcpViews.async.reader.getOrThrow()
        let tcpWriter = tcpViews.async.writer.getOrThrow()
        let pipeReader = pipeViews.direct.reader.getOrThrow()
        let delivered = Array<Byte>(3, repeat: 0x58)
        let stopped = Array<Byte>(1, repeat: 0x58)
        require(unsafe { ol_test_stream_ack_barrier_arm() } == 0, "Could not hold TCP before publication")
        gated = true
        let pending = spawnScoped {
            tcpReader.read(delivered, options: IOOptions()).await()
        }
        require(waitStreamLiveRead(tcp.local) == 1, "TCP read did not submit")
        let payload: Array<Byte> = [0x61, 0x62]
        require(tcp.peerWrite(payload) == 2, "Could not seed confirmed TCP result")
        require(waitStreamAckBarrier() == 1, "TCP did not reach native ack")
        let other = spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { => pipeReader.read(stopped, options: IOOptions()); () })
        }
        require(waitStreamLiveRead(pipe.local) == 1, "Pipe read did not submit")
        require(delivered[0] == 0x61 && delivered[1] == 0x62 && delivered[2] == 0x58,
            "Native ack preceded validated prefix delivery")
        qualificationLogLine("[stream] notify tcp=${tcp.local} pipe=${pipe.local} confirmed=tcp:2 pending=pipe")
        require(breakStreamWakeForQualification() == 0, "Could not disconnect the native wake channel")
        require(waitStreamQueueForQualification(0, true), "Kernel wake EOF was not latched while dispatch was held")
        let queued = spawnScoped { tcpWriter.write(ByteView("q"), options: IOOptions()).await() }
        require(waitStreamQueueForQualification(1, true), "The native fault or queued record was lost")
        qualificationLogLine("[stream] notify fault-latched queued=1")
        require(unsafe { ol_test_stream_ack_barrier_resume() } == 0, "Could not release the TCP ack")
        gated = false
        require(waitStreamNotifyForQualification(), "Native notification fault did not stop admission")
        spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { => pipeReader.read(Array<Byte>(), options: IOOptions()); () })
        }.await()
        expectIO(IOErrorKind.Closed, 0, { => engine.adopt(candidate.local, streamCapabilities(false)); () })
        require(unsafe { ol_test_fd_is_open(candidate.local) } == 1, "Refused bind transferred the caller descriptor")
        let count = pending.await()
        other.await()
        let sent = queued.await()
        let observed = Array<Byte>(1, repeat: 0x58)
        require(sent == 1 && tcp.peerReadExact(observed) == 0 && observed[0] == 0x71,
            "The queued TCP write did not reach the peer")
        require(count == 2 && delivered[0] == 0x61 && delivered[1] == 0x62 && delivered[2] == 0x58 &&
            stopped[0] == 0x58, "Notification loss changed payload or became a business EOF")
        qualificationLogLine("[stream] notify transferred=${count} dst=abX queued-write=${sent} pipe=Closed(0) empty=Closed(0) bind=Closed(0)")
        require(waitStreamDestroyDoneForQualification(5000), "The engine did not tear down on its own")
        require(unsafe { ol_test_fd_is_open(tcp.local) == 0 && ol_test_fd_is_open(pipe.local) == 0 &&
            ol_test_fd_is_open(tcp.peer) == 1 && ol_test_fd_is_open(pipe.peer) == 1 },
            "Shutdown did not release only the owned endpoints")
        qualificationLogLine("[stream] notify automatic=destroyed local=closed,closed peer=open,open")
    } finally {
        if (gated) { unsafe { ol_test_stream_ack_barrier_resume(); () } }
        engine.shutdown()
        if (!tcpAdopted) { unsafe { close(tcp.local); () } }
        if (!pipeAdopted) { unsafe { close(pipe.local); () } }
        unsafe { close(candidate.local); () }
        tcp.closePeer()
        pipe.closePeer()
        candidate.closePeer()
    }
}

private func expectWriteCauses(run: () -> Unit, transferred: Int64, finalErrno: Int32): Unit {
    try { run() } catch (e: IOException) {
        let expected = if (finalErrno == 0) { [9i32] } else { [9i32, finalErrno] }
        require(e.kind == IOErrorKind.Cancelled && e.transferred == transferred && e.nativeStatus == 0 &&
            e.failureReason.isNone() && e.causes.size == expected.size,
            "Stream did not retain the stopped write's exact first cause")
        for (i in 0..expected.size) {
            let child = (e.causes[i] as IOException).getOrThrow()
            require(child.kind == IOErrorKind.Other && child.nativeStatus == expected[i] && child.transferred == 0 &&
                child.failureReason.isNone(), "Stream late cause changed status, amount or order")
        }
        return
    }
    throw IllegalStateException("Stopped stream write did not fail")
}

func streamLateCause(clock: Clock, positive: Bool, breakAfterSubmit!: Bool = false): Unit {
    let tcp = TcpStreamPair()
    let pipe = PipeStreamPair()
    let limit = STREAM_STOP_PARTIAL_BYTES
    let reservation = limit + 4096
    let engine = LinuxStreamEngine(limits: EngineLimits(reservation + 8192, 2, 2), clock: clock)
    var tcpAdopted = false
    let checkAmounts = Latch()
    var pipeAdopted = false
    var ackHeld = false
    var resultHeld = false
    unsafe { ol_stream_trace_set(3) }
    try {
        let caps = CapabilitySet(CapabilitySet.StreamDuplexOperations, limit, reservation * 2)
        let writer = engine.adopt(tcp.local, caps)
        tcpAdopted = true
        let reader = engine.adopt(pipe.local, streamCapabilities(false)).async.reader.getOrThrow()
        pipeAdopted = true
        let hold = Array<Byte>(1, repeat: 0)
        require(unsafe { ol_test_stream_ack_barrier_arm() } == 0, "Could not hold stream dispatcher")
        ackHeld = true
        let first = spawnScoped { reader.read(hold, options: IOOptions()).await() }
        require(waitStreamLiveRead(pipe.local) == 1, "Pipe read did not reach native")
        let marker: Array<Byte> = [0x68]
        require(pipe.peerWrite(marker) == 1 && waitStreamAckBarrier() == 1,
            "Dispatcher did not enter the prior record's ack barrier")
        if (!breakAfterSubmit) {
            require(breakStreamWakeForQualification() == 0 && waitStreamQueueForQualification(0, true),
                "Command wake disconnect was not observed")
        }
        if (!positive) {
            require(tcp.abortPeer() == 0 && unsafe { ol_test_tcp_wait_reset(tcp.local, 5000) } == 1,
                "The real loopback reset did not reach the sending socket")
        }
        require(unsafe { ol_test_write_barrier_arm() } == 0, "Could not hold actual TCP write result")
        resultHeld = true
        let bytes = if (positive) { limit } else { 1 }
        let backing = Array<Byte>(bytes + 2, repeat: 0x61)
        backing[0] = 0x53
        backing[bytes + 1] = 0x45
        let view = ByteView(backing).slice(1, bytes)
        let cancellation = CancellationSource()
        let result = Array<Int64>(1, repeat: 0)
        let stopped = spawnScoped {
            if (positive) {
                let pending = writer.async.writer.getOrThrow().write(view, options: IOOptions(token: cancellation.token))
                checkAmounts.wait()
                expectWriteCauses({ => pending.await(); () }, result[0], 0)
                expectWriteCauses({ => pending.await(); () }, result[0], 0)
            } else {
                expectWriteCauses({ =>
                    writer.direct.writer.getOrThrow().write(view, options: IOOptions(token: cancellation.token))
                    ()
                }, 0, 104)
            }
        }
        require(waitStreamWriteBarrier() == 1, "TCP did not reach its actual write result")
        result[0] = unsafe { ol_test_write_barrier_bytes() }
        if (positive) {
            require(result[0] > 0 && result[0] < bytes, "TCP did not accept a positive short prefix")
        } else {
            require(result[0] == -104, "Peer reset did not cause ECONNRESET in the original write")
        }
        if (breakAfterSubmit) {
            require(breakStreamWakeForQualification() == 0, "Could not break the command channel after submit")
            eprintln("[stream] late-cause command-broken-after-send=1")
        }
        cancellation.cancel()
        if (breakAfterSubmit) {
            require(waitStreamQueueForQualification(0, true), "Winning stop did not latch the command wake failure")
        }
        require(unsafe { ol_test_write_barrier_resume() } == 0, "Could not settle the stopped write")
        resultHeld = false
        checkAmounts.open()
        require(waitStreamQueueForQualification(1, true) && unsafe { ol_test_stream_ack_barrier_resume() } == 0,
            "Stopped write did not post after wake failure")
        ackHeld = false
        stopped.await()
        require(first.await() == 1 && hold[0] == 0x68, "A wake failure changed the preceding pipe result")
        require(waitStreamDestroyDoneForQualification(5000), "Stream fault did not shut down")
        if (positive) {
            let prefix = Array<Byte>(result[0], repeat: 0)
            require(tcp.peerReadExact(prefix) == 0 && tcp.peerExpectEof() == 1, "Peer received fewer or extra bytes")
            for (byte in prefix) { require(byte == 0x61, "Peer prefix crossed its source view") }
            require(backing[0] == 0x53 && backing[bytes + 1] == 0x45, "Write mutated its view's backing array")
            eprintln("[stream] late-cause TCP async native=${result[0]} Cancelled(${result[0]}) native-first=0 causes=9:0 awaits=2 peer=exact")
        } else {
            eprintln("[stream] late-cause TCP direct native=${result[0]} Cancelled(0) native-first=0 causes=9:0,104:0")
        }
    } finally {
        checkAmounts.open()
        if (resultHeld) { unsafe { ol_test_write_barrier_resume(); () } }
        if (ackHeld) { unsafe { ol_test_stream_ack_barrier_resume(); () } }
        engine.shutdown()
        if (!tcpAdopted) { unsafe { close(tcp.local); () } }
        if (!pipeAdopted) { unsafe { close(pipe.local); () } }
        tcp.closePeer()
        pipe.closePeer()
    }
}

func streamLateCauseRead(clock: Clock): Unit {
    let pair = TcpStreamPair()
    let engine = LinuxStreamEngine(clock: clock)
    var adopted = false
    var held = false
    try {
        let views = engine.adopt(pair.local, streamCapabilities(true))
        adopted = true
        let reader = views.async.reader.getOrThrow()
        let source = CancellationSource()
        let dst = Array<Byte>(3, repeat: 0x58)
        require(unsafe { ol_test_stream_read_barrier_arm() } == 0, "Could not hold the positive read")
        held = true
        require(unsafe { ol_test_stream_fail_after_prefix(pair.local) } == 0, "Could not arm the delivery EIO")
        let result = spawnScoped {
            let op = reader.read(dst, options: IOOptions(token: source.token))
            for (_ in 0..2) {
                try {
                    op.await()
                    throw IllegalStateException("Stopped read did not fail")
                } catch (e: IOException) {
                    let causes = e.causes
                    require(e.kind == IOErrorKind.Cancelled && e.transferred == 2 && e.nativeStatus == 0 &&
                        e.failureReason.isNone() && causes.size == 1, "Stopped read lost its winning cause or exact progress")
                    let late = (causes[0] as IOException).getOrThrow()
                    require(late.kind == IOErrorKind.Other && late.nativeStatus == 5 && late.transferred == 2 &&
                        late.failureReason.isNone(),
                        "The original I/O error lost its confirmed prefix")
                }
            }
        }
        let payload: Array<Byte> = [0x61, 0x62]
        require(pair.peerWrite(payload) == 2 && unsafe { ol_test_stream_read_barrier_wait(5000) } == 1 &&
            unsafe { ol_test_stream_read_barrier_bytes() } == 2, "The read did not consume ab before settlement")
        source.cancel()
        require(unsafe { ol_test_stream_read_barrier_resume() } == 0, "Could not retire the stopped read")
        held = false
        result.await()
        require(dst[0] == 0x61 && dst[1] == 0x62 && dst[2] == 0x58, "The stopped read copied the wrong prefix")
        spawnScoped { views.direct.close() }.await()
        eprintln("[stream] late-cause TCP read Cancelled(2) native-first=0 causes=5:2 result=abX awaits=2")
    } finally {
        if (held) { unsafe { ol_test_stream_read_barrier_resume(); () } }
        engine.shutdown()
        if (!adopted) { unsafe { close(pair.local); () } }
        pair.closePeer()
    }
}

func streamIndependentReads(clock: Clock): Unit {
    let tcp = TcpStreamPair()
    let pipe = PipeStreamPair()
    let engine = LinuxStreamEngine(limits: EngineLimits(16384, 2, 2), clock: clock)
    var tcpAdopted = false
    var pipeAdopted = false
    try {
        let tcpViews = engine.adopt(tcp.local, streamCapabilities(true))
        tcpAdopted = true
        let pipeViews = engine.adopt(pipe.local, streamCapabilities(false))
        pipeAdopted = true
        let held = Array<Option<Operation<Int64>>>(1, repeat: None)
        let started = Latch()
        let tcpBytes = Array<Byte>(2, repeat: 0x58)
        let pipeBytes = Array<Byte>(2, repeat: 0x58)
        let first = spawnScoped {
            let read = tcpViews.async.reader.getOrThrow().read(tcpBytes, options: IOOptions())
            held[0] = Some(read)
            started.open()
            read.await()
        }
        started.wait()
        require(waitStreamLiveRead(tcp.local) == 1, "Idle TCP read did not submit")
        let retired = Latch()
        let second = spawnScoped {
            try { pipeViews.direct.reader.getOrThrow().read(pipeBytes, options: IOOptions()) }
            finally { retired.open() }
        }
        require(waitStreamLiveRead(pipe.local) == 1, "Pipe read did not submit second")
        let b: Array<Byte> = [0x62]
        require(pipe.peerWrite(b) == 1, "Could not make the second read ready")
        retired.wait()
        require(second.await() == 1 && pipeBytes[0] == 0x62 && pipeBytes[1] == 0x58 &&
            !held[0].getOrThrow().isCompleted && tcpBytes[0] == 0x58 && tcpBytes[1] == 0x58,
            "Ready pipe could not retire ahead of the idle TCP request")
        spawnScoped { pipeViews.direct.close() }.await()
        require(!held[0].getOrThrow().isCompleted && !tcpViews.direct.isClosed(),
            "Closing the ready binding affected the pending read")
        eprintln("[stream] independent tcp=pending,XX pipe=1,bX,closed")
        let a: Array<Byte> = [0x61]
        require(tcp.peerWrite(a) == 1 && first.await() == 1 && tcpBytes[0] == 0x61 && tcpBytes[1] == 0x58,
            "First generation lost its own prefix")
        spawnScoped { tcpViews.direct.close() }.await()
        eprintln("[stream] independent tcp=1,aX")
    } finally {
        engine.shutdown()
        if (!tcpAdopted) { unsafe { close(tcp.local); () } }
        if (!pipeAdopted) { unsafe { close(pipe.local); () } }
        tcp.closePeer()
        pipe.closePeer()
    }
}
