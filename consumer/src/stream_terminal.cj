package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.time.*
import oros_linux.{LinuxStreamEngine, failStreamCommandForQualification, waitStreamDestroyDoneForQualification}

foreign {
    func ol_test_stream_fail_release(fd: Int32): Int32
    func ol_test_stream_wait_half_stop(timeoutMs: Int32): Int32
}

private const ReleaseEio: Int32 = 5

private func checkCloseFailure(kind: IOErrorKind, body: () -> Unit): IOException {
    try { body() } catch (e: IOException) {
        let stopped = kind != IOErrorKind.Other
        require(e.kind == kind && e.transferred == 0 && e.nativeStatus == (if (stopped) { 0 } else { ReleaseEio }),
            "Full close did not preserve its primary result")
        let causes = e.causes
        require(causes.size == (if (stopped) { 2 } else { 1 }), "Full close lost a failure cause")
        if (stopped) {
            let stop = (causes[0] as IOException).getOrThrow()
            require(stop.kind == kind && stop.nativeStatus == 0 && stop.transferred == 0,
                "The earlier stop is not the first cause")
        }
        let cause = (causes[causes.size - 1] as IOException).getOrThrow()
        require(cause.kind == IOErrorKind.Other && cause.nativeStatus == ReleaseEio &&
            cause.transferred == 0 && cause.causes.isEmpty(),
            "Release EIO is not the final cause")
        return e
    }
    throw IllegalStateException("Full close hid release EIO")
}

func streamCloseErrors(clock: Clock): Unit {
    let cancelled = CancellationSource()
    cancelled.cancel()
    for ((name, kind, options) in [("healthy", IOErrorKind.Other, IOOptions()),
        ("pre-cancel", IOErrorKind.Cancelled, IOOptions(token: cancelled.token)),
        ("pre-expired", IOErrorKind.TimedOut, IOOptions(deadline: Some(clock.now() - Duration.second))),
        ("terminal-wake", IOErrorKind.Cancelled, IOOptions(token: cancelled.token))]) {
        let pair = TcpStreamPair()
        let engine = LinuxStreamEngine(clock: clock)
        var adopted = false
        var reused = false
        unsafe { ol_stream_trace_set(3) }
        try {
            let views = engine.adopt(pair.local, streamCapabilities(true))
            adopted = true
            let before = unsafe { ol_test_stream_shutdown_write_calls() }
            require(unsafe { ol_test_stream_fail_release(pair.local) } == 0, "Could not arm close release failure")
            if (name == "terminal-wake") {
                require(failStreamCommandForQualification(), "Could not fail the live command sender on terminal submit")
            }
            qualificationLogLine("[stream] close-error begin case=${name} fd=${pair.local}")
            let (first, original) = spawnScoped {
                let closeOp = views.async.close(options: options)
                (closeOp, checkCloseFailure(kind, { => closeOp.await() }))
            }.await()
            require(views.direct.isClosed() && unsafe { ol_test_fd_is_open(pair.local) } == 0,
                "Release error left the resource or fd open")
            reused = unsafe { dup2(pair.peer, pair.local) } == pair.local
            require(reused, "Could not reuse released fd")
            let (attaches, invokes) = hostCallsForQualification()
            spawnScoped {
                views.direct.close()
                views.async.close().await()
                let reader = views.direct.reader.getOrThrow()
                expectIO(IOErrorKind.Closed, 0, { => reader.read(Array<Byte>(1, repeat: 0), options: IOOptions()); () })
            }.await()
            let (sameAttaches, sameInvokes) = hostCallsForQualification()
            let half = unsafe { ol_test_stream_shutdown_write_calls() } - before
            require(attaches == sameAttaches && invokes == sameInvokes && half == 0 &&
                unsafe { ol_test_fd_is_open(pair.local) } == 1, "Full close repeated release, flushed or half-closed")
            require(refEq(original, checkCloseFailure(kind, { => first.await() })),
                "one physical close materialized two failure objects")
            qualificationLogLine("[stream] close-error end case=${name} top=${kind.statusCode} progress=0 release=5 half-close=${half} repeats=0 reused=open")
            if (name == "terminal-wake") {
                require(waitStreamDestroyDoneForQualification(5000), "Terminal failure prevented automatic destruction")
            }
        } finally {
            engine.shutdown()
            if (!adopted || reused) { unsafe { close(pair.local); () } }
            pair.closePeer()
        }
    }
}

func streamHalfFailure(clock: Clock): Unit {
    let pipe = PipeStreamPair()
    let engine = LinuxStreamEngine(clock: clock)
    var adopted = false
    unsafe { ol_stream_trace_set(3) }
    try {
        let views = engine.adopt(pipe.peer, CapabilitySet(CapabilitySet.StreamWriteOperations, 2048, 4096))
        adopted = true
        let asyncWriter = views.async.writer.getOrThrow()
        let directWriter = views.direct.writer.getOrThrow()
        require(unsafe { ol_test_stream_fail_release(pipe.peer) } == 0, "Could not arm pipe release failure")
        spawnScoped {
            try {
                directWriter.shutdownWrite(options: IOOptions())
                throw IllegalStateException("Pipe half-close hid release EIO")
            } catch (e: IOException) {
                require(e.kind == IOErrorKind.Other && e.transferred == 0 && e.nativeStatus == ReleaseEio,
                    "Pipe half-close reported the wrong release error")
            }
            require(!views.direct.isClosed() && unsafe { ol_test_fd_is_open(pipe.peer) } == 0 &&
                unsafe { ol_test_fd_is_open(pipe.local) } == 1, "Half-close released the wrong descriptor")
            let (attached, invoked) = hostCallsForQualification()
            expectIO(IOErrorKind.Closed, 0, { => asyncWriter.write(ByteView("a"), options: IOOptions()).await(); () })
            expectIO(IOErrorKind.Closed, 0, { => directWriter.write(ByteView.empty, options: IOOptions()); () })
            asyncWriter.shutdownWrite(options: IOOptions()).await()
            directWriter.shutdownWrite(options: IOOptions())
            let (afterAttach, afterInvoke) = hostCallsForQualification()
            require(attached == afterAttach && invoked == afterInvoke && !views.direct.isClosed(),
                "Finished direction repeated shutdown or dispatched a later write")
            eprintln("[stream] half failure=EIO(0) resource=open write=Closed(0) empty=Closed(0) repeats=0 peer=open")
            views.direct.close()
            require(views.direct.isClosed() && unsafe { ol_test_fd_is_open(pipe.local) } == 1,
                "Full close did not settle the already released writer")
            eprintln("[stream] half after-error full-close=closed peer=open")
        }.await()
    } finally {
        engine.shutdown()
        if (!adopted) { pipe.closePeer() }
        unsafe { close(pipe.local); () }
    }
}

private const HalfBeforeClaim: Int32 = 4

func streamHalfCompete(clock: Clock): Unit {
    for (withClose in [false, true]) {
        let pair = TcpStreamPair()
        let engine = LinuxStreamEngine(clock: clock)
        var adopted = false
        var held = false
        unsafe { ol_stream_trace_set(3) }
        try {
            let views = engine.adopt(pair.local, streamCapabilities(true))
            adopted = true
            let source = CancellationSource()
            let asyncWriter = views.async.writer.getOrThrow()
            let writer = views.direct.writer.getOrThrow()
            let before = unsafe { ol_test_stream_shutdown_write_calls() }
            let mode = if (withClose) { "upgrade" } else { "cancel" }
            eprintln("[stream] half-race begin mode=${mode} fd=${pair.local}")
            require(unsafe { ol_test_stream_read_barrier_arm_point(HalfBeforeClaim) } == 0,
                "Could not hold half-close before permit")
            held = true
            let submitted = Latch()
            let stopped = spawnScoped {
                let op = try { asyncWriter.shutdownWrite(options: IOOptions(token: source.token)) }
                    finally { submitted.open() }
                let why = if (withClose) { IOErrorKind.Closed } else { IOErrorKind.Cancelled }
                expectIO(why, 0, { => op.await() })
            }
            // Yield to the managed owner before a blocking native probe wait.
            // A returned hot-start handle does not imply the worker claimed it.
            submitted.wait()
            require(unsafe { ol_test_stream_read_barrier_wait(5000) } == 1,
                "Half-close was not admitted and handed to the native worker")
            if (withClose) {
                require(unsafe { ol_test_stream_fail_release(pair.local) } == 0, "Could not arm terminal release failure")
                spawnScoped {
                    let closing = views.async.close()
                    require(unsafe { ol_test_stream_wait_half_stop(5000) } == 1,
                        "Full close did not stop the admitted half-close")
                    let aborting = views.async.abort()
                    let follower = views.async.close()
                    require(!closing.isCompleted && !aborting.isCompleted && !follower.isCompleted &&
                        !views.direct.isClosed() && unsafe { ol_test_fd_is_open(pair.local) } == 1,
                        "Close or abort outran the half-close authority")
                    let (credits, bytes) = hostLedgerForQualification()
                    require(credits == 1 && bytes == 4096, "Terminal competition released or consumed ordinary quota")
                    eprintln("[stream] half-race mode=upgrade stopped=Closed pending=3 ledger=${credits},${bytes} fd=open")
                    require(unsafe { ol_test_stream_read_barrier_resume() } == 0, "Could not retire the stopped half-close")
                    stopped.await()
                    checkCloseFailure(IOErrorKind.Cancelled, { => closing.await() })
                    let abortFailure = checkCloseFailure(IOErrorKind.Other, { => aborting.await() })
                    let followerFailure = checkCloseFailure(IOErrorKind.Other, { => follower.await() })
                    require(refEq(abortFailure, followerFailure), "two observers duplicated one release error")
                    eprintln("[stream] shared-abort release=5 observers=2 same-object=true")
                    views.direct.abort()
                    views.direct.close()
                    eprintln("[stream] half-race upgrade results=Cancelled+EIO,EIO,EIO repeats=noop")
                }.await()
                held = false
            } else {
                source.cancel()
                require(unsafe { ol_test_stream_wait_half_stop(5000) } == 1 &&
                    unsafe { ol_test_stream_read_barrier_resume() } == 0, "Stop did not win the half-close permit")
                held = false
                stopped.await()
                let marker: Array<Byte> = [0x63]
                let received = Array<Byte>(1, repeat: 0)
                require(!views.direct.isClosed() && unsafe { ol_test_fd_is_open(pair.local) } == 1 &&
                    pair.peerWrite(marker) == 1, "Half-close stop took the descriptor or reverse direction")
                spawnScoped {
                    let (attached, invoked) = hostCallsForQualification()
                    expectIO(IOErrorKind.Closed, 0, { => writer.write(ByteView("x"), options: IOOptions()); () })
                    writer.shutdownWrite(options: IOOptions())
                    let (sameAttach, sameInvoke) = hostCallsForQualification()
                    require(sameAttach == attached && sameInvoke == invoked, "Logical half-close did not finish on stop")
                    require(views.direct.reader.getOrThrow().read(received, options: IOOptions()) == 1 &&
                        received[0] == 0x63, "Stopped half-close changed the reverse direction")
                    views.direct.close()
                }.await()
                eprintln("[stream] half-race mode=cancel stopped=Cancelled write=Closed repeat=no-dispatch reverse=c")
            }
            let half = unsafe { ol_test_stream_shutdown_write_calls() } - before
            let (credits, bytes) = hostLedgerForQualification()
            require(half == 0 && credits == 0 && bytes == 0 && views.direct.isClosed() &&
                unsafe { ol_test_fd_is_open(pair.local) } == 0 && pair.peerExpectEof() == 1,
                "Termination did not release the stopped half-close exactly once")
            eprintln("[stream] half-race end mode=${mode} half-calls=${half} ledger=${credits},${bytes} peer=eof")
        } finally {
            if (held) { unsafe { ol_test_stream_read_barrier_resume(); () } }
            engine.shutdown()
            if (!adopted) { unsafe { close(pair.local); () } }
            pair.closePeer()
        }
    }
}
