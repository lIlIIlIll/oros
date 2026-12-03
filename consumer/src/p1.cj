package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.*
import oros.io.*
import oros_linux.*

foreign {
    func ol_p1_arm(fault: Int32): Unit
    func ol_p1_entered(): Int32
    func ol_p1_release(): Unit
    func ol_p1_close_attempts(): Int32
    func ol_p1_eio(): Int32
    func ol_p1_preparation_destroyed(key: Int64): Int32
}

func p1InterruptedIO(file: FileViews, engine: LinuxEngine): Unit {
    let writeBytes: Array<Byte> = [0x61, 0x62]
    for (writing in [false, true]) {
        for (stop in [true, false]) {
            spawnScoped { file.direct.seek(SeekFrom.Begin(0)) }.await()
            let dst = Array<Byte>(2, repeat: 0x58)
            let before = engine.counter(LinuxEngineEvent.Syscalls)
            unsafe { ol_p1_arm(if (writing) { 2 } else { 1 }) }
            spawnScoped {
                let op = if (writing) { file.async.write(ByteView(writeBytes)) } else { file.async.read(dst) }
                try {
                    nmSettle("P1-EINTR", "first syscall attempt", { => unsafe { ol_p1_entered() } == 1 })
                    if (stop) { op.requestCancel() }
                } finally { unsafe { ol_p1_release() } }
                if (stop) { expectIO(IOErrorKind.Cancelled, 0, { => op.await(); () }) }
                else { require(op.await() == 2, "EINTR without stop did not retry the transfer") }
            }.await()

            let attempts = engine.counter(LinuxEngineEvent.Syscalls) - before
            require(attempts == (if (stop) { 1 } else { 2 }), "unexpected number of EINTR syscall attempts")
            let position = spawnScoped { file.direct.position() }.await()
            require(position == (if (stop) { 0 } else { 2 }), "incorrect cursor after EINTR")
            if (writing) {
                require(spawnScoped { file.direct.readAt(0, dst) }.await() == 2, "could not verify file contents")
                let expected = if (stop) { (0x41u8, 0x41u8) } else { (0x61u8, 0x62u8) }
                require((dst[0], dst[1]) == expected, "incorrect data after interrupted write")
            } else {
                let expected: Byte = if (stop) { 0x58 } else { 0x41 }
                require(dst[0] == expected && dst[1] == expected, "incorrect destination after interrupted read")
            }
            let dataOp = if (writing) { "write" } else { "read" }
            println("[p1] eintr op=${dataOp} stop=${stop} attempts=${attempts} position=${position}")
        }
    }
}

private func p1ExpectRelease(kind: IOErrorKind, body: () -> Unit): Unit {
    let eio = unsafe { ol_p1_eio() }
    let stopped = kind != IOErrorKind.Other
    try { body() } catch (e: IOException) {
        require(e.kind == kind && e.transferred == 0, "close lost its first cause or reported progress")
        require(e.nativeStatus == (if (stopped) { 0 } else { eio }), "incorrect top-level close errno")
        let causes = e.causes
        require(causes.size == (if (stopped) { 2 } else { 1 }), "close lost a cause")
        if (stopped) {
            let first = (causes[0] as IOException).getOrThrow()
            require(first.kind == kind && first.transferred == 0, "prior stop was not the first cause")
        }
        let release = (causes[causes.size - 1] as IOException).getOrThrow()
        require(release.kind == IOErrorKind.Other && release.transferred == 0 && release.nativeStatus == eio,
            "close did not preserve its release EIO")
        return
    }
    throw IllegalStateException("close succeeded despite EIO")
}

func p1CloseErrors(path: String, p: LinuxProbe, clock: ManualClock): Unit {
    let cancelled = CancellationSource()
    cancelled.cancel()
    for ((name, kind, options) in [("healthy", IOErrorKind.Other, IOOptions()),
        ("pre-cancel", IOErrorKind.Cancelled, IOOptions(token: cancelled.token)),
        ("pre-timeout", IOErrorKind.TimedOut, IOOptions(deadline: Some(clock.now() - Duration.second)))]) {
        let engine = linuxEngineWithProbe(EngineLimits(2048, 1, 1), 1, 2048, probe: Some(p), clock: clock)
        try {
            let file = engine.openExisting(path)
            unsafe { ol_p1_arm(3) }
            let old = spawnScoped {
                let op = file.async.close(options: options)
                p1ExpectRelease(kind, { => op.await() })
                expectClosed(file)
                file.direct.close()
                file.async.close().await()
                expectIO(IOErrorKind.Closed, 0, { => file.direct.read(Array<Byte>(1, repeat: 0)); () })
                op
            }.await()
            p1ExpectRelease(kind, { => old.await() })
        } finally { engine.shutdown() }
        require(unsafe { ol_p1_close_attempts() } == 1, "failing descriptor release was not called exactly once")
        qualificationLogLine("[p1] close case=${name} kind=${kind.statusCode} release-eio=preserved attempts=1")
    }
}

private func p1ExpectAuthorityFailure(original: Error, body: () -> Unit): Unit {
    try { body() } catch (e: Error) {
        require(refEq(e, original), "authority preparation failure lost its original identity")
        return
    }
    throw IllegalStateException("authority preparation reported success")
}

private func p1AllocationError(): OutOfMemoryError {
    // Generate a real SDK Error without exhausting the process heap.
    try {
        let bytes = Array<Byte>(Int64.Max, repeat: 0).size
        throw IllegalStateException("SDK unexpectedly allocated ${bytes} bytes")
    } catch (e: OutOfMemoryError) {
        return e
    }
}

func p1AuthorityFailure(file: FileViews, engine: LinuxEngine, p: LinuxProbe): Unit {
    let submitted = engine.metric(LinuxEngineMetric.Submitted)
    let completed = engine.metric(LinuxEngineMetric.Completed)
    let acked = engine.metric(LinuxEngineMetric.Acknowledged)
    let syscalls = engine.counter(LinuxEngineEvent.Syscalls)
    let dst = Array<Byte>(1, repeat: 0x58)
    let fault = p1AllocationError()
    p.failNextAuthority(fault)
    let old = spawnScoped {
        let op = file.async.read(dst)
        require(op.isCompleted, "pre-delegation failure did not settle in the invoking task")
        p1ExpectAuthorityFailure(fault, { => op.await(); () })
        require(unsafe { ol_p1_preparation_destroyed(1) } == 1,
            "p1-authority unsubmitted preparation facade=async key=1 was not destroyed exactly once")
        eprintln("[p1] authority observed-original facade=async key=1")
        op
    }.await()
    p1ExpectAuthorityFailure(fault, { => old.await(); () })
    p.failNextAuthority(fault)
    spawnScoped {
        p1ExpectAuthorityFailure(fault, { => file.direct.read(dst); () })
        require(unsafe { ol_p1_preparation_destroyed(2) } == 1,
            "p1-authority unsubmitted preparation facade=direct key=2 was not destroyed exactly once")
        eprintln("[p1] authority observed-original facade=direct key=2")
    }.await()
    require(engine.metric(LinuxEngineMetric.Submitted) == submitted &&
        engine.metric(LinuxEngineMetric.Completed) == completed &&
        engine.metric(LinuxEngineMetric.Acknowledged) == acked &&
        engine.counter(LinuxEngineEvent.Syscalls) == syscalls && dst[0] == 0x58,
        "pre-delegation failure reached the native queue or touched the destination")
    require(spawnScoped { file.direct.read(dst) }.await() == 1 && dst[0] == 0x41,
        "failed preparation stranded the slot, credit or slice")
    spawnScoped { file.direct.close() }.await()
    expectClosed(file)
    engine.shutdown()
    require(unsafe { ol_p1_preparation_destroyed(1) } == 1 && unsafe { ol_p1_preparation_destroyed(2) } == 1,
        "p1-authority reused slot or close changed unsubmitted destruction counts facade=async key=1 facade=direct key=2")
    println("[p1] authority original-error submit=0 complete=0 ack=0 syscalls=0 slot-and-credit-reused shutdown=done")
}
