package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.net.{TcpStreamOptionName, tcpReadShutdown, tcpStreamOptions}
import oros.time.{Clock, MonotonicInstant, WakeToken}
import oros_linux.{LinuxCombined, LinuxStreamEngine}
import oros_linux.net.LinuxNetworkEngine
import std.net.IPSocketAddress

foreign {
    func ol_test_stream_shutdown_read_calls(): Int32
    func ol_test_stream_fail_next_shutdown_read(fd: Int32, err: Int32): Int32
}

private const ShutdownBeforeClaim: Int32 = 5
private const ShutdownAfterClaim: Int32 = 6
private const ShutdownAfterSyscall: Int32 = 7

private func shutdownCalls(): Int32 { unsafe { ol_test_stream_shutdown_read_calls() } }

private func checkReadClosed(views: StreamViews): Unit {
    let sentinel = [0x58u8]
    let direct = views.direct.reader.getOrThrow()
    let reader = views.async.reader.getOrThrow()
    expectIO(IOErrorKind.Closed, 0, { => direct.read([], options: IOOptions()); () })
    expectIO(IOErrorKind.Closed, 0, { => reader.read([], options: IOOptions()).await(); () })
    expectIO(IOErrorKind.Closed, 0, { => direct.read(sentinel, options: IOOptions()); () })
    expectIO(IOErrorKind.Closed, 0, { => reader.read(sentinel, options: IOOptions()).await(); () })
    require(sentinel[0] == 0x58 && !views.direct.isClosed(), "read shutdown touched storage or closed the stream")
}

private func readShutdownLoopback(): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
            try {
                let options = IOOptions().withTimeout(5 * Duration.second, net.clock)
                let client = net.connect(listener.localAddress, options: options)
                try {
                    let server = listener.accept(options: options)
                    try {
                        let copy = client
                        let alias = tcpReadShutdown(copy.views).getOrThrow()
                        let before = shutdownCalls()
                        let pending = client.views.async.reader.getOrThrow().read([0u8], options: options)
                        try {
                            require(!pending.isCompleted, "unseeded TCP read was not pending")
                            expectIO(IOErrorKind.Busy, 0, { => alias.shutdownRead() })
                        } finally { pending.requestCancel() }
                        expectIO(IOErrorKind.Cancelled, 0, { => pending.await(); () })
                        client.readShutdown.getOrThrow().shutdownRead(options: options)
                        alias.shutdownRead()
                        require(shutdownCalls() == before + 1, "copied connection lost the shared read state")
                        checkReadClosed(copy.views)
                        let tx = client.views.direct.writer.getOrThrow()
                        let rx = server.views.direct.reader.getOrThrow()
                        require(tx.write(ByteView("c"), options: options) == 1, "write failed after read shutdown")
                        let dst = [0u8]
                        require(rx.read(dst, options: options) == 1 && dst[0] == b'c', "peer lost the final byte")
                        require(tx.write(ByteView("p"), options: options) == 1, "missing composition prefix")
                        tx.shutdownWrite(options: options)
                        checkShutdownPrefix(copy.views, server.views, options)
                        require(rx.read(dst, options: options) == 0 && rx.read(dst, options: options) == 0,
                            "peer EOF was confused with local read shutdown")
                        require(!client.views.direct.isClosed() && client.socketOptions.getOrThrow().get(
                            TcpStreamOptionName.ReceiveBuffer) > 0, "two half-closes retired the binding")
                        server.readShutdown.getOrThrow().shutdownRead()
                        checkReadClosed(server.views)
                        require(shutdownCalls() == before + 2, "natural EOF suppressed accepted-side shutdown")
                        client.views.direct.close()
                        expectIO(IOErrorKind.Closed, 0, { => alias.shutdownRead() })
                    } finally { server.views.direct.abort() }
                } finally { client.views.direct.abort() }
            } finally { listener.close() }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("[read-shutdown] dial=Some accept=Some alias=once pending=Busy(0) async=Closed(0) direct=Closed(0) empty=Closed(0) peer=c EOF=0 both=open prefix=Closed(1)")
}

private func checkShutdownPrefix(closed: StreamViews, peer: StreamViews, options: IOOptions): Unit {
    let chain = DirectChainReader<DirectReader>([peer.direct.reader.getOrThrow(), closed.direct.reader.getOrThrow()])
    let dst = [0x58u8, 0x58u8]
    expectIO(IOErrorKind.Closed, 1, { => readExactDirect(chain, dst, options: options) })
    require(dst[0] == b'p' && dst[1] == 0x58, "composed read lost its prefix or touched the unfilled suffix")
}

private func withShutdownTcp(adopt: (Int32, CapabilitySet) -> StreamViews,
    run: (TcpStreamPair, StreamViews) -> Unit): Unit {
    let pair = TcpStreamPair()
    var adopted = false
    try {
        let views = adopt(pair.local, streamCapabilities(true))
        adopted = true
        try { run(pair, views) } finally { views.direct.close() }
    } finally {
        if (!adopted) { unsafe { close(pair.local); () } }
        pair.closePeer()
    }
}

private func readShutdownSurface(streams: LinuxStreamEngine): Unit {
    withShutdownTcp(streams.adopt, { pair, views =>
        require(tcpReadShutdown(views).isNone(), "ordinary TCP adopt exposed read shutdown")
        checkReadRecovered(pair, views)
    })
    let pipe = PipeStreamPair()
    var adopted = false
    try {
        let views = streams.adopt(pipe.local, streamCapabilities(false))
        adopted = true
        try { require(tcpReadShutdown(views).isNone(), "pipe exposed TCP read shutdown") }
        finally { views.direct.close() }
    } finally {
        if (!adopted) { unsafe { close(pipe.local); () } }
        pipe.closePeer()
    }
    let combined = LinuxCombined(EngineLimits(16384, 1, 2), 2048, 8192)
    try {
        withShutdownTcp(combined.adoptTcp, { _, first =>
            withShutdownTcp(combined.adoptTcp, { _, second =>
                let control = tcpReadShutdown(second).getOrThrow()
                let pending = first.async.reader.getOrThrow().read([0u8], options: IOOptions())
                try { expectIO(IOErrorKind.Busy, 0, { => control.shutdownRead() }) }
                finally { pending.requestCancel() }
                expectIO(IOErrorKind.Cancelled, 0, { => pending.await(); () })
                second.direct.writer.getOrThrow().shutdownWrite(options: IOOptions())
                control.shutdownRead()
                checkReadClosed(second)
            })
        })
    } finally { combined.shutdown() }
    println("[read-shutdown] adopt=None pipe=None combined=Some credit=Busy(0) recovered=ok reverse=ok")
}

private func checkWriteClosed(pair: TcpStreamPair, views: StreamViews): Unit {
    let writer = views.direct.writer.getOrThrow()
    let asyncWriter = views.async.writer.getOrThrow()
    for (payload in [ByteView.empty, ByteView("x")]) {
        expectIO(IOErrorKind.Closed, 0, { => writer.write(payload, options: IOOptions()); () })
        expectIO(IOErrorKind.Closed, 0, { => asyncWriter.write(payload, options: IOOptions()).await(); () })
    }
    expectIO(IOErrorKind.Closed, 0, { => writeAllDirect(writer, ByteView("abc")) })
    expectIO(IOErrorKind.Closed, 0, { => writeAllAsync(asyncWriter, ByteView("abc")).await() })
    writeAllDirect(writer, ByteView.empty)
    writeAllAsync(asyncWriter, ByteView.empty).await()
    let data = [0xA5u8, 0x5Au8, 0xA5u8]
    let buffer = Array<Byte>(3, repeat: 0)
    require(pair.peerWrite(data) == 3, "peer could not send after FIN")
    readExactDirect(views.direct.reader.getOrThrow(), buffer)
    require(buffer == data && !views.direct.isClosed(), "write rejection lost reverse data")
}

// A pending write owns the write slot even after the kernel accepted its byte.
private func writeFirstShutdown(pair: TcpStreamPair, views: StreamViews): Unit {
    let writer = views.direct.writer.getOrThrow()
    let asyncWriter = views.async.writer.getOrThrow()
    require(unsafe { ol_test_write_barrier_arm() } == 0, "cannot pause the first write")
    let first = try {
        let active = asyncWriter.write(ByteView("x"), options: IOOptions())
        require(waitStreamWriteBarrier() == 1, "write did not reach its commit barrier")
        expectIO(IOErrorKind.Busy, 0, { => writer.shutdownWrite(options: IOOptions()) })
        active
    } finally { require(unsafe { ol_test_write_barrier_resume() } == 0, "cannot release write") }
    let dst = [0u8]
    require(first.await() == 1 && pair.peerReadExact(dst) == 0 && dst[0] == b'x', "lost the original write")
    writer.shutdownWrite(options: IOOptions())
    require(pair.peerExpectEof() == 1, "peer missed FIN")
    checkWriteClosed(pair, views)
    let control = tcpReadShutdown(views).getOrThrow()
    let reader = views.async.reader.getOrThrow()
    let pending = reader.read(dst, options: IOOptions())
    try {
        expectIO(IOErrorKind.Busy, 0, { => control.shutdownRead() })
    } finally { pending.requestCancel() }
    expectIO(IOErrorKind.Cancelled, 0, { => pending.await(); () })
    control.shutdownRead()
    checkReadClosed(views)
    readExactAsync(reader, []).await()
    readExactDirect(views.direct.reader.getOrThrow(), [])
    views.direct.close()
    require(views.direct.isClosed(), "explicit final close did not retire the stream")
    println("[read-shutdown] write=Busy(0),x,FIN reverse=a55aa5 pending=Busy(0),Cancelled(0) empty=Closed(0) tools=ok explicit=closed")
}

private func checkReadHeld(views: StreamViews): Unit {
    let dst = [0x58u8]
    let reader = views.direct.reader.getOrThrow()
    require(reader.read([], options: IOOptions()) == 0, "pending shutdown closed the empty read too early")
    expectIO(IOErrorKind.Busy, 0, { => reader.read(dst, options: IOOptions()); () })
    expectIO(IOErrorKind.Busy, 0, { => tcpReadShutdown(views).getOrThrow().shutdownRead() })
    expectIO(IOErrorKind.Busy, 0, { => tcpStreamOptions(views).getOrThrow().get(TcpStreamOptionName.NoDelay); () })
    let (credits, bytes) = hostLedgerForQualification()
    require(dst[0] == 0x58 && credits == 1 && bytes == 4096, "read authority lost its destination or reservation")
}

private func checkReadRecovered(pair: TcpStreamPair, views: StreamViews): Unit {
    let dst = [0u8]
    require(pair.peerWrite([b'e']) == 1 && views.direct.reader.getOrThrow().read(dst, options: IOOptions()) == 1 &&
        dst[0] == b'e', "failed or unclaimed shutdown lost the read direction")
}

private func readShutdownRace(pair: TcpStreamPair, views: StreamViews, point: Int32): Unit {
    let source = CancellationSource()
    let control = tcpReadShutdown(views).getOrThrow()
    let before = shutdownCalls()
    require(unsafe { ol_test_stream_read_barrier_arm_point(point) } == 0, "cannot arm shutdown barrier")
    let worker = spawnScoped {
        expectIO(IOErrorKind.Cancelled, 0, { => control.shutdownRead(options: IOOptions(token: source.token)) })
    }
    let writing = try {
        require(waitStreamProbe({ => unsafe { ol_test_stream_read_barrier_wait(0) } }) == 1,
            "shutdown did not reach barrier ${point}")
        checkReadHeld(views)
        let op = views.async.writer.getOrThrow().write(ByteView("w"), options: IOOptions())
        source.cancel()
        require(unsafe { ol_test_stream_wait_half_stop(5000) } == 1, "stop lost before native decision")
        op
    } finally { require(unsafe { ol_test_stream_read_barrier_resume() } == 0, "cannot resume shutdown") }
    worker.await()
    let dst = [0u8]
    require(writing.await() == 1 && pair.peerReadExact(dst) == 0 && dst[0] == b'w', "concurrent write lost")
    if (point == ShutdownBeforeClaim) {
        require(shutdownCalls() == before, "pre-claim stop executed SHUT_RD")
        checkReadRecovered(pair, views)
    } else { checkReadClosed(views) }
    control.shutdownRead()
    require(shutdownCalls() == before + 1, "shutdown fact lost after stop")
    let (credits, bytes) = hostLedgerForQualification()
    require(credits == 0 && bytes == 0, "shutdown did not retire both directional charges")
}

private func readShutdownRetry(pair: TcpStreamPair, views: StreamViews): Unit {
    let control = tcpReadShutdown(views).getOrThrow()
    let before = shutdownCalls()
    let stopped = CancellationSource()
    stopped.cancel()
    expectIO(IOErrorKind.Cancelled, 0, { => control.shutdownRead(options: IOOptions(token: stopped.token)) })
    let foreignDeadline = IOOptions(deadline: Some(ManualClock().now()))
    let rejected = try { control.shutdownRead(options: foreignDeadline); false }
        catch (_: IllegalArgumentException) { true }
    require(rejected && shutdownCalls() == before, "invalid context reached SHUT_RD")
    require(unsafe { ol_test_stream_fail_next_shutdown_read(pair.local, 5) } == 0, "cannot inject EIO")
    let failed = try { control.shutdownRead(); false } catch (e: IOException) {
        e.kind == IOErrorKind.Other && e.nativeStatus == 5 && e.transferred == 0
    }
    require(failed && shutdownCalls() == before, "shutdown EIO was lost or retried")
    checkReadRecovered(pair, views)
    let attempts = shutdownCalls()
    control.shutdownRead()
    control.shutdownRead()
    require(shutdownCalls() == attempts + 1, "valid retry did not execute exactly once")
    checkReadClosed(views)
    println("[read-shutdown] stopped=Cancelled(0) clock=refused injected=EIO(5) preserved=read retry=once")
}

// The deadline handle blocks cleanup after native success, then throws the original failure.
private class ReadShutdownClock <: Clock & WakeToken {
    private let inner = ManualClock()
    let cleaning = Latch()
    let release = Latch()
    let failure = IllegalStateException("shutdown deadline cleanup")
    public func now(): MonotonicInstant { inner.now() }
    public func scheduleWake(_: MonotonicInstant, _: () -> Unit): WakeToken { this }
    public func cancelWake(): Unit {
        cleaning.open()
        release.wait()
        throw failure
    }
}

private func readShutdownCleanup(): Unit {
    let clock = ReadShutdownClock()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        withShutdownTcp(streams.adoptTcp, { _, views =>
            let control = tcpReadShutdown(views).getOrThrow()
            let before = shutdownCalls()
            let options = IOOptions(deadline: Some(clock.now() + Duration.second))
            require(unsafe { ol_test_stream_ack_barrier_arm() } == 0, "cannot arm shutdown ack")
            let worker = spawnScoped {
                try { control.shutdownRead(options: options); false }
                catch (e: IllegalStateException) { refEq(e, clock.failure) }
            }
            try {
                try {
                    require(waitStreamAckBarrier() == 1 && !clock.cleaning.isOpen(), "ack did not precede cleanup")
                    checkReadHeld(views)
                } finally { require(unsafe { ol_test_stream_ack_barrier_resume() } == 0, "cannot resume ack") }
                clock.cleaning.wait()
                checkReadHeld(views)
            } finally { clock.release.open() }
            require(worker.await(), "unregister failure lost its identity")
            checkReadClosed(views)
            control.shutdownRead(options: options)
            require(shutdownCalls() == before + 1, "cleanup failure reopened read direction")
        })
    } finally { streams.shutdown() }
    println("[read-shutdown] ack=held cleanup=original empty-before=0 nonempty-before=Busy(0) retired=Closed(0) repeat=no-call")
}

private func readShutdownEngineFence(): Unit {
    let streams = LinuxStreamEngine()
    try {
        withShutdownTcp(streams.adoptTcp, { pair, views =>
            let control = tcpReadShutdown(views).getOrThrow()
            let before = shutdownCalls()
            require(unsafe { ol_test_stream_read_barrier_arm_point(ShutdownBeforeClaim) } == 0,
                "cannot arm engine shutdown barrier")
            let worker = spawnScoped { expectIO(IOErrorKind.Closed, 0, { => control.shutdownRead() }) }
            let stopping = try {
                require(waitStreamProbe({ => unsafe { ol_test_stream_read_barrier_wait(0) } }) == 1,
                    "engine shutdown did not find a pending request")
                let task = spawnScoped { streams.shutdown() }
                require(waitStreamProbe({ => unsafe { ol_test_stream_wait_half_stop(0) } }) == 1 &&
                    unsafe { ol_test_fd_is_open(pair.local) } == 1, "engine released a live descriptor")
                expectIO(IOErrorKind.Closed, 0, { => control.shutdownRead() })
                task
            } finally { require(unsafe { ol_test_stream_read_barrier_resume() } == 0, "cannot resume engine shutdown") }
            worker.await()
            stopping.await()
            require(shutdownCalls() == before && unsafe { ol_test_fd_is_open(pair.local) } == 0,
                "engine fence did not retire unclaimed shutdown")
        })
    } finally { streams.shutdown() }
}

private func readShutdownTerminal(streams: LinuxStreamEngine): Unit {
    withShutdownTcp(streams.adoptTcp, { pair, views =>
        let control = tcpReadShutdown(views).getOrThrow()
        let before = shutdownCalls()
        require(unsafe { ol_test_stream_ack_barrier_arm() } == 0, "cannot arm terminal ack")
        let worker = spawnScoped { control.shutdownRead() }
        let closing = try {
            require(waitStreamAckBarrier() == 1, "shutdown did not retire native record")
            let op = views.async.close()
            expectIO(IOErrorKind.Closed, 0, { => control.shutdownRead() })
            require(!op.isCompleted && unsafe { ol_test_fd_is_open(pair.local) } == 1,
                "terminal released fd before shutdown authority")
            op
        } finally { require(unsafe { ol_test_stream_ack_barrier_resume() } == 0, "cannot release terminal ack") }
        worker.await()
        closing.await()
        require(unsafe { ol_test_fd_is_open(pair.local) } == 0 && unsafe { dup2(pair.peer, pair.local) } == pair.local,
            "could not reuse retired descriptor")
        try {
            streams.shutdown()
            expectIO(IOErrorKind.Closed, 0, { => control.shutdownRead() })
            require(unsafe { ol_test_fd_is_open(pair.local) } == 1 && shutdownCalls() == before + 1,
                "stale capability acted on reused fd")
        } finally { unsafe { close(pair.local); () } }
    })
    println("[read-shutdown] close=waited engine=Closed(0) reused=open")
}

func linuxReadShutdown(): Unit {
    spawnScoped {
        readShutdownLoopback()
        readShutdownCleanup()
        readShutdownEngineFence()
        let streams = LinuxStreamEngine()
        try {
            // The qualification ledger observes the most recently constructed host.
            // Finish all accounting checks before readShutdownSurface creates another.
            withShutdownTcp(streams.adoptTcp, writeFirstShutdown)
            withShutdownTcp(streams.adoptTcp, readShutdownRetry)
            for (point in [ShutdownBeforeClaim, ShutdownAfterClaim, ShutdownAfterSyscall]) {
                withShutdownTcp(streams.adoptTcp, { pair, views => readShutdownRace(pair, views, point) })
            }
            println("[read-shutdown] before-claim=no-syscall after-claim=once after-syscall=once concurrent=Busy(0) option=Busy(0) write=w ledger=0,0")
            readShutdownSurface(streams)
            readShutdownTerminal(streams)
        } finally { streams.shutdown() }
    }.await()
    println("[read-shutdown] done")
}
