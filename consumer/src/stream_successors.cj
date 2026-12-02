package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.time.Clock
import oros_linux.{LinuxCombined, LinuxStreamEngine, armLinuxExitForQualification,
    waitCombinedFollowerForQualification, releaseStreamDestroyForQualification}

foreign {
    func ol_test_pipe_buf(): Int32
    func ol_test_pipe_one_block(fd: Int32): Int32
    func ol_test_write_poll_barrier_arm(): Int32
}

private func successorReads(clock: Clock, direct: Bool, facade: String): Unit {
    let tcp = TcpStreamPair()
    let engine = LinuxStreamEngine(limits: EngineLimits(4096, 1, 1), clock: clock)
    var adopted = false
    try {
        let views = engine.adopt(tcp.local, streamCapabilities(true))
        adopted = true
        let asyncReader = views.async.reader.getOrThrow()
        let directReader = views.direct.reader.getOrThrow()
        let cancel = CancellationSource()
        let phaseReady = Latch()
        let result = spawnScoped {
            let read = { buffer: Array<Byte>, options: IOOptions =>
                if (direct) { directReader.read(buffer, options: options) }
                else { asyncReader.read(buffer, options: options).await() }
            }
            let dst = Array<Byte>(3, repeat: 0x58)
            for (byte in [0x61u8, 0x62u8]) {
                let bytes: Array<Byte> = [byte]
                require(tcp.peerWrite(bytes) == 1, "Could not seed successor read")
                let n = read(dst, IOOptions())
                require(n == 1 && dst[0] == byte && dst[1] == 0x58 && dst[2] == 0x58,
                    "A consecutive short read did not return its own byte")
            }
            require(unsafe { ol_test_stream_read_barrier_arm() } == 0, "Could not hold partial read")
            phaseReady.open()
            expectIO(IOErrorKind.Cancelled, 2, { => read(dst, IOOptions(token: cancel.token)); () })
            require(dst[0] == 0x63 && dst[1] == 0x64 && dst[2] == 0x58, "Partial failure lost the read prefix")
            let marker: Array<Byte> = [0x65]
            require(tcp.peerWrite(marker) == 1, "Could not feed the post-failure read")
            let n = read(dst, IOOptions())
            require(n == 1 && dst[0] == 0x65 && dst[1] == 0x64 && dst[2] == 0x58,
                "Read after partial failure did not reuse the same slot")
            eprintln("[stream] successors tcp ${facade} counts=1,1,Cancelled(2),${n} last=edX")
        }
        phaseReady.wait()
        try {
            let data: Array<Byte> = [0x63, 0x64]
            require(tcp.peerWrite(data) == 2, "Could not seed partial read")
            require(unsafe { ol_test_stream_read_barrier_wait(5000) } == 1 &&
                unsafe { ol_test_stream_read_barrier_bytes() } == 2, "Native did not consume two bytes")
            cancel.cancel()
        } finally {
            unsafe { ol_test_stream_read_barrier_resume(); () }
        }
        result.await()
        spawnScoped { views.direct.close() }.await()
    } finally {
        if (!adopted) { unsafe { close(tcp.local); () } }
        tcp.closePeer()
        engine.shutdown()
    }
}

private func verifyPipePrefix(fd: Int32, block: Int64, marker: Byte): Unit {
    let dst = Array<Byte>(block + 1, repeat: 0x58)
    let size = unsafe {
        let pinned = acquireArrayRawData(dst)
        let got = read(fd, CPointer<UInt8>(pinned.pointer), dst.size)
        releaseArrayRawData(pinned)
        got
    }
    require(size == block && dst[block] == 0x58, "Peer got more or less than the write prefix")
    for (index in 0..block) { require(dst[index] == marker, "Wrong pipe prefix") }
}

private func successorWrites(clock: Clock, direct: Bool, facade: String): Unit {
    let block = Int64(unsafe { ol_test_pipe_buf() })
    let payloadBytes = 2 * block
    let nativeBytes = payloadBytes + unsafe { ol_stream_request_overhead() }
    let pipe = PipeStreamPair()
    let engine = LinuxStreamEngine(limits: EngineLimits(nativeBytes, 1, 1), clock: clock)
    var adopted = false
    try {
        require(unsafe { ol_test_pipe_one_block(pipe.peer) } == Int32(block), "Could not size a one-block OS pipe")
        let views = engine.adopt(pipe.peer, CapabilitySet(CapabilitySet.StreamWriteOperations, payloadBytes, nativeBytes))
        adopted = true
        let asyncWriter = views.async.writer.getOrThrow()
        let directWriter = views.direct.writer.getOrThrow()
        let cancel = CancellationSource()
        let phaseReady = Latch()
        let result = spawnScoped {
            let write = { data: ByteView, options: IOOptions =>
                if (direct) { directWriter.write(data, options: options) }
                else { asyncWriter.write(data, options: options).await() }
            }
            for (byte in [0x61u8, 0x62u8]) {
                let n = write(ByteView(Array<Byte>(payloadBytes, repeat: byte)), IOOptions())
                require(n == block, "The consecutive write was not actually short")
                verifyPipePrefix(pipe.local, n, byte)
            }
            require(unsafe { ol_test_write_barrier_arm() } == 0, "Could not hold the next short write")
            phaseReady.open()
            expectIO(IOErrorKind.Cancelled, block, { =>
                write(ByteView(Array<Byte>(payloadBytes, repeat: 0x63)), IOOptions(token: cancel.token)); ()
            })
            verifyPipePrefix(pipe.local, block, 0x63)
            let n = write(ByteView(Array<Byte>(payloadBytes, repeat: 0x64)), IOOptions())
            require(n == block, "Write after partial failure did not reuse the same slot")
            verifyPipePrefix(pipe.local, n, 0x64)
            eprintln("[stream] successors pipe ${facade} block=${block} requested=${payloadBytes} counts=${block},${block},Cancelled(${block}),${n} bytes=abcd")
        }
        phaseReady.wait()
        try {
            require(unsafe { ol_test_write_barrier_wait(5000) } == 1 &&
                unsafe { ol_test_write_barrier_bytes() } == block, "The kernel did not accept one block")
            cancel.cancel()
        } finally {
            unsafe { ol_test_write_barrier_resume(); () }
        }
        result.await()
        spawnScoped { views.direct.close() }.await()
    } finally {
        if (!adopted) { pipe.closePeer() }
        unsafe { close(pipe.local); () }
        engine.shutdown()
    }
}

func streamSuccessors(clock: Clock): Unit {
    successorReads(clock, false, "async")
    successorReads(clock, true, "direct")
    successorWrites(clock, false, "async")
    successorWrites(clock, true, "direct")
}

func streamWriteRetries(clock: Clock): Unit {
    let pipe = PipeStreamPair()
    let block = Int64(unsafe { ol_test_pipe_buf() })
    let reservation = block + unsafe { ol_stream_request_overhead() }
    let engine = LinuxStreamEngine(limits: EngineLimits(reservation, 1, 1), clock: clock)
    let full = Array<Byte>(block, repeat: 0x66)
    var adopted = false
    var held = false
    unsafe { ol_stream_trace_set(3) }
    try {
        require(unsafe { ol_test_pipe_one_block(pipe.peer) } == Int32(block), "Could not size one pipe block")
        let views = engine.adopt(pipe.peer, CapabilitySet(CapabilitySet.StreamWriteOperations, block, reservation))
        adopted = true
        let writer = views.async.writer.getOrThrow()
        for (retry in [false, true]) {
            require(spawnScoped { views.direct.writer.getOrThrow().write(ByteView(full), options: IOOptions()) }.await() == block,
                "Could not fill the real pipe")
            let token = CancellationSource()
            let marker = ByteView(if (retry) { "b" } else { "a" })
            let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
            let ready = Latch()
            require(unsafe { ol_test_write_barrier_arm() } == 0, "Could not hold EAGAIN")
            held = true
            let task = spawnScoped {
                let op = writer.write(marker, options: IOOptions(token: token.token))
                exposed[0] = Some(op)
                ready.open()
                let expected: Int64 = if (retry) { 1 } else { 0 }
                expectIO(IOErrorKind.Cancelled, expected, { => op.await(); () })
            }
            ready.wait()
            require(unsafe { ol_test_write_barrier_wait(5000) } == 1 &&
                unsafe { ol_test_write_barrier_bytes() } == -LinuxEagain &&
                !exposed[0].getOrThrow().isCompleted, "Full pipe write did not remain pending at real EAGAIN")
            if (!retry) { token.cancel() }
            require(unsafe { ol_test_write_barrier_resume() } == 0, "Could not release EAGAIN")
            held = false
            if (retry) {
                require(unsafe { ol_test_write_barrier_arm() } == 0, "Could not hold successful retry")
                held = true
                verifyPipePrefix(pipe.local, block, 0x66)
                require(unsafe { ol_test_write_barrier_wait(5000) } == 1 &&
                    unsafe { ol_test_write_barrier_bytes() } == 1, "Reclaimed permit did not accept the real byte")
                token.cancel()
                require(unsafe { ol_test_write_barrier_resume() } == 0, "Could not release successful retry")
                held = false
            }
            task.await()
            if (retry) {
                verifyPipePrefix(pipe.local, 1, 0x62)
                eprintln("[stream] retry write EAGAIN then=Cancelled(1) peer=b")
            } else {
                verifyPipePrefix(pipe.local, block, 0x66)
                eprintln("[stream] retry write EAGAIN then=Cancelled(0) peer=seed")
            }
        }
        require(unsafe { ol_test_stream_interrupt_next(pipe.peer, 2) } == 0, "Could not arm write EINTR")
        let count = spawnScoped { views.direct.writer.getOrThrow().write(ByteView("c"), options: IOOptions()) }.await()
        require(count == 1, "EINTR was mistaken for a write result")
        verifyPipePrefix(pipe.local, 1, 0x63)
        eprintln("[stream] interrupted write result=1 peer=c")
        spawnScoped { views.direct.close() }.await()
    } finally {
        if (held) { unsafe { ol_test_write_barrier_resume(); () } }
        engine.shutdown()
        if (!adopted) { pipe.closePeer() }
        unsafe { close(pipe.local); () }
    }
}

func streamExhaustedShutdown(clock: Clock): Unit {
    let pipe = PipeStreamPair()
    let block = Int64(unsafe { ol_test_pipe_buf() })
    let combined = LinuxCombined(EngineLimits(8192, 1, 1), 4096, 8192, clock: clock)
    let full = Array<Byte>(block, repeat: 0x66)
    var adopted = false
    var held = false
    unsafe { ol_stream_trace_set(3) }
    try {
        require(unsafe { ol_test_pipe_one_block(pipe.peer) } == Int32(block) && pipe.peerWrite(full) == block,
            "Could not fill a one-block pipe")
        let views = combined.adoptStream(pipe.peer, CapabilitySet(CapabilitySet.StreamWriteOperations, block, 8192))
        adopted = true
        let writer = views.async.writer.getOrThrow()
        let stop = CancellationSource()
        require(unsafe { ol_test_write_poll_barrier_arm() } == 0, "Could not gate the idle write poll")
        held = true
        let waiting = spawnScoped {
            let op = writer.write(ByteView("x"), options: IOOptions(token: stop.token))
            expectIO(IOErrorKind.Cancelled, 0, { => op.await(); () })
        }
        require(unsafe { ol_test_write_barrier_wait(5000) == 1 && ol_test_write_barrier_bytes() == 1 },
            "Did not reach the second poll with one backpressured write")
        stop.cancel()
        require(unsafe { ol_test_write_barrier_resume() } == 0, "Could not start the parked poll")
        held = false
        waiting.await()
        eprintln("[stream] exhausted stop poll=parked result=Cancelled(0) peer-activity=0")

        let token = CancellationSource()
        let writeReady = Latch()
        let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
        require(unsafe { ol_test_write_barrier_arm() } == 0, "Could not hold actual EAGAIN")
        held = true
        let pending = spawnScoped {
            let op = writer.write(ByteView("y"), options: IOOptions(token: token.token))
            exposed[0] = Some(op)
            writeReady.open()
            expectIO(IOErrorKind.Cancelled, 0, { => op.await(); () })
        }
        writeReady.wait()
        require(unsafe { ol_test_write_barrier_wait(5000) } == 1 && unsafe { ol_test_write_barrier_bytes() } == -LinuxEagain,
            "The only ordinary credit did not encounter kernel EAGAIN")
        token.cancel()
        let closeReady = Latch()
        let closeResult = Array<Option<Operation<Unit>>>(1, repeat: None)
        let closing = spawnScoped {
            let op = views.async.close()
            closeResult[0] = Some(op)
            closeReady.open()
            op.await()
        }
        closeReady.wait()
        armLinuxExitForQualification()
        let stopping = spawn { combined.shutdown() }
        let follower = spawn { combined.shutdown() }
        require(waitCombinedFollowerForQualification() && !combined.isStopped, "Both shutdown callers did not wait")
        let (credits, bytes) = hostLedgerForQualification()
        require(credits == 1 && bytes == 8192 && !exposed[0].getOrThrow().isCompleted &&
            !closeResult[0].getOrThrow().isCompleted && unsafe { ol_test_fd_is_open(pipe.peer) } == 1,
            "A terminal call bypassed the pending original record or its credit")
        eprintln("[stream] exhausted pipe fd=${pipe.peer} held=${credits},${bytes} write=pending close=pending shutdown=waiting")
        releaseStreamDestroyForQualification()
        require(unsafe { ol_test_write_barrier_resume() } == 0, "Could not release the backpressured write")
        held = false
        pending.await()
        closing.await()
        stopping.get()
        follower.get()
        require(combined.isStopped && views.direct.isClosed() && unsafe { ol_test_fd_is_open(pipe.peer) } == 0,
            "The reserved close did not release the pipe and join both drivers")
        verifyPipePrefix(pipe.local, block, 0x66)
        let one = Array<Byte>(1, repeat: 0x58)
        require(unsafe {
            let pin = acquireArrayRawData(one)
            let size = read(pipe.local, CPointer<UInt8>(pin.pointer), 1)
            releaseArrayRawData(pin)
            size == 0
        } && one[0] == 0x58, "A cancelled payload reached the full pipe")
        let (retiredCredits, retiredBytes) = hostLedgerForQualification()
        require(retiredCredits == 0 && retiredBytes == 0, "The stopped engine retained the only credit")
        eprintln("[stream] exhausted pipe retired=${retiredCredits},${retiredBytes} write=Cancelled(0) close=success joined=2 peer=seed,eof")
    } finally {
        releaseStreamDestroyForQualification()
        if (held) { unsafe { ol_test_write_barrier_resume(); () } }
        combined.shutdown()
        if (!adopted) { pipe.closePeer() }
        unsafe { close(pipe.local); () }
    }
}
