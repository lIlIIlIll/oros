package oros_consumer

import oros.concurrent.spawnScoped
import oros.io.*
import oros_linux.LinuxStreamEngine

private func streamClockRound(clock: ManualClock, resource: String, fd: Int32, capabilities: CapabilitySet,
    send: (Array<Byte>) -> Int64): Unit {
    let engine = LinuxStreamEngine(clock: clock)
    var adopted = false
    try {
        let views = engine.adopt(fd, capabilities)
        adopted = true
        let reader = views.async.reader.getOrThrow()
        let direct = views.direct.reader.getOrThrow()
        let otherClock = ManualClock()
        let foreignDeadline = IOOptions(deadline: Some(otherClock.now() + Duration.second))
        let destination = Array<Byte>(3, repeat: 0x58)
        let (_, beforeInvoke) = hostCallsForQualification()
        spawnScoped {
            expectIllegalArgument({ => reader.read(destination, options: foreignDeadline); () }, "async foreign clock")
            expectIllegalArgument({ => direct.read(destination, options: foreignDeadline); () }, "direct foreign clock")
        }.await()
        let (_, afterInvoke) = hostCallsForQualification()
        require(afterInvoke == beforeInvoke, "Foreign clock deadline reached stream adapter")

        let ready = Latch()
        let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
        let prefix: Array<Byte> = [0x61, 0x62]
        require(unsafe { ol_test_stream_read_barrier_arm() } == 0, "Read barrier already armed")
        let owner = spawnScoped {
            let options = IOOptions(deadline: Some(clock.now() + Duration.second))
            let op = reader.read(destination, options: options)
            exposed[0] = Some(op)
            ready.open()
            expectIO(IOErrorKind.TimedOut, 2, { => op.await(); () })
        }
        let consumed = try {
            ready.wait()
            require(send(prefix) == 2, "Could not feed real stream")
            require(unsafe { ol_test_stream_read_barrier_wait(5000) } == 1, "No positive native read")
            let n = unsafe { ol_test_stream_read_barrier_bytes() }
            require(n == 2, "Native read did not consume ab")
            clock.advance()
            require(!exposed[0].getOrThrow().isCompleted && destination[0] == 0x58 && destination[1] == 0x58,
                "Deadline committed before positive read retired")
            n
        } finally {
            unsafe { ol_test_stream_read_barrier_resume(); () }
        }
        owner.await()
        require(destination[0] == 0x61 && destination[1] == 0x62 && destination[2] == 0x58,
            "TimedOut(2) did not deliver just the consumed prefix")

        let one = Array<Byte>(1, repeat: 0x58)
        let oldPrefix: Array<Byte> = [0x63]
        require(send(oldPrefix) == 1, "Could not feed early-success read")
        let early = spawnScoped {
            direct.read(one, options: IOOptions(deadline: Some(clock.now() + Duration.second)))
        }.await()
        require(early == 1 && one[0] == 0x63, "Earlier deadline read did not complete successfully")
        let nextReady = Latch()
        let next = Array<Option<Operation<Int64>>>(1, repeat: None)
        let nextOwner = spawnScoped {
            let op = reader.read(one, options: IOOptions())
            next[0] = Some(op)
            nextReady.open()
            op.await()
        }
        nextReady.wait()
        require(unsafe { ol_test_stream_wait_live_read(fd, 5000) } == 1, "New generation was not submitted")
        clock.advance()
        require(!next[0].getOrThrow().isCompleted && one[0] == 0x63,
            "Crossing retired deadline changed new generation")
        let nextPrefix: Array<Byte> = [0x64]
        require(send(nextPrefix) == 1 && nextOwner.await() == 1 && one[0] == 0x64,
            "New generation did not receive its own byte")
        spawnScoped { views.direct.close() }.await()
        println("[stream] clock ${resource} alien-invoke=${afterInvoke - beforeInvoke} consumed=${consumed} final=TimedOut(2) prefix=abX retired-early=${early} next=d")
    } finally {
        engine.shutdown()
        if (!adopted) { unsafe { close(fd); () } }
    }
}

func streamClockTcp(clock: ManualClock): Unit {
    let pair = TcpStreamPair()
    try { streamClockRound(clock, "tcp", pair.local, streamCapabilities(true), { bytes => pair.peerWrite(bytes) }) }
    finally { pair.closePeer() }
}

func streamClockPipe(clock: ManualClock): Unit {
    let pair = PipeStreamPair()
    try { streamClockRound(clock, "pipe", pair.local, streamCapabilities(false), { bytes => pair.peerWrite(bytes) }) }
    finally { pair.closePeer() }
}
