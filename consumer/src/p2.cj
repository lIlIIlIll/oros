package oros_consumer

import oros.bytes.ByteView
import oros.time.*
import oros.concurrent.*
import oros.io.*
import oros_linux.*

foreign {
    func ol_probe_zero_next_write(): Unit
}

private func expectArgumentError(body: () -> Unit): Unit {
    try { body() } catch (_: IllegalArgumentException) { return }
    throw IllegalStateException("expected IllegalArgumentException")
}

private func expectNoIOScope(body: () -> Unit): Unit {
    try { body() } catch (e: IllegalStateException) {
        require(e.message == "No registered Oros task scope", "unexpected context error: ${e.message}")
        return
    }
    throw IllegalStateException("I/O did not reject an unregistered task")
}

private func p2ExpectRefusal(op: Operation<Int64>, kind: IOErrorKind): Unit {
    require(op.isCompleted, "business rejection did not return a completed Operation")
    expectIO(kind, 0, { => op.await(); () })
    expectIO(kind, 0, { => op.await(); () })
}

func p2AsyncRefusals(file: FileViews, engine: LinuxEngine, p: LinuxProbe, clock: ManualClock): Unit {
    let dst = Array<Byte>(1, repeat: 0x58)
    let strike = CancellationSource()
    strike.cancel()
    let past = Some(clock.now() - Duration.second)
    let stopped = IOOptions(token: strike.token, deadline: past)

    spawn {
        expectArgumentError({ => file.async.readAt(-1, dst); () })
        expectNoIOScope({ => file.async.read(dst); () })
    }.get()

    p.arm(LinuxProbe.BeforeDrain)
    let owner = spawnScoped { file.direct.read(Array<Byte>(1, repeat: 0)) }
    try {
        p.waitHit()
        let submitted = engine.metric(LinuxEngineMetric.Submitted)
        spawnScoped {
            p2ExpectRefusal(file.async.read(dst, options: stopped), IOErrorKind.Busy)
            expectIO(IOErrorKind.Busy, 0, { => file.direct.read(dst, options: stopped); () })
            let empty = file.async.read([], options: stopped)
            require(empty.isCompleted && empty.await() == 0, "empty read consulted the active slot or stop")
        }.await()
        require(engine.metric(LinuxEngineMetric.Submitted) == submitted, "busy or empty read reached the provider")
    } finally { p.release() }
    require(owner.await() == 1, "refusal changed the held request")

    let beforeStopped = engine.metric(LinuxEngineMetric.Submitted)
    let expired = IOOptions(deadline: past)
    spawnScoped {
        p2ExpectRefusal(file.async.read(dst, options: stopped), IOErrorKind.Cancelled)
        p2ExpectRefusal(file.async.read(dst, options: expired), IOErrorKind.TimedOut)
        expectIO(IOErrorKind.Cancelled, 0, { => file.direct.read(dst, options: stopped); () })
        expectIO(IOErrorKind.TimedOut, 0, { => file.direct.read(dst, options: expired); () })
    }.await()
    require(engine.metric(LinuxEngineMetric.Submitted) == beforeStopped, "pre-stopped read reached the provider")

    spawnScoped { file.direct.close() }.await()
    let afterClose = engine.metric(LinuxEngineMetric.Submitted)
    spawnScoped {
        p2ExpectRefusal(file.async.read(dst, options: stopped), IOErrorKind.Closed)
        p2ExpectRefusal(file.async.read([], options: stopped), IOErrorKind.Closed)
        expectIO(IOErrorKind.Closed, 0, { => file.direct.read(dst, options: stopped); () })
    }.await()
    require(dst[0] == 0x58 && engine.metric(LinuxEngineMetric.Submitted) == afterClose,
        "closed operation reached the provider or touched the destination")
    println("[p2] refusal kinds=Busy,Cancelled,TimedOut,Closed async=returned direct=threw submit-delta=0")
}

private let pendingForForeign = Array<Option<Operation<Int64>>>(1, repeat: None)

@C
func p2ForeignAwait(): Int32 {
    try {
        pendingForForeign[0].getOrThrow().await()
        0
    } catch (e: IllegalStateException) {
        if (e.message == "No registered Oros task scope") { 1 } else { 2 }
    } catch (_: Exception) { 3 }
}

func p2AwaitContext(file: FileViews, p: LinuxProbe): Unit {
    let started = Latch()
    let dst = Array<Byte>(2, repeat: 0x58)
    p.arm(LinuxProbe.BeforeDrain)
    let owner = spawnScoped {
        let op = file.async.read(dst)
        pendingForForeign[0] = Some(op)
        started.open()
        op.await()
    }
    try {
        started.wait()
        p.waitHit()
        let op = pendingForForeign[0].getOrThrow()
        require(!op.isCompleted, "await did not enter a pending observation window")
        spawn { expectNoIOScope({ => op.await(); () }) }.get()
        let foreignResult = unsafe { oros_matrix_call_foreign(p2ForeignAwait) }
        require(foreignResult == 1 && !op.isCompleted && dst[0] == 0x58 && dst[1] == 0x58,
            "foreign observation was not rejected before pending I/O completed: ${foreignResult}")
        println("[p2] await pending plain=rejected pthread=rejected")
    } finally { p.release() }
    let op = pendingForForeign[0].getOrThrow()
    pendingForForeign[0] = None
    require(owner.await() == 2 && dst[0] == 0x41 && dst[1] == 0x41, "rejection changed owner result or destination")
    require(spawn { op.await() }.get() == 2 && op.await() == 2, "completed result required a waiting context")
    println("[p2] await completed owner=2 plain=2 repeated=2")
}

func p2SeekRange(file: FileViews, p: LinuxProbe): Unit {
    expectArgumentError({ => file.async.seek(SeekFrom.Begin(-1)); () })
    for (usingAsync in [true, false]) {
        for ((name, position, from) in [("current-negative", 0, SeekFrom.Current(-1)),
            ("current-overflow", 1, SeekFrom.Current(Int64.Max)), ("end-negative", 3, SeekFrom.End(-8))]) {
            spawnScoped { file.direct.seek(SeekFrom.Begin(position)) }.await()
            if (usingAsync) {
                let op = spawnScoped {
                    let started = file.async.seek(from)
                    expectArgumentError({ => started.await(); () })
                    started
                }.await()
                expectArgumentError({ => op.await(); () })
            } else {
                spawnScoped { expectArgumentError({ => file.direct.seek(from); () }) }.await()
            }
            require(spawnScoped { file.direct.position() }.await() == position, "invalid seek changed the cursor")
            let facade = if (usingAsync) { "async" } else { "direct" }
            println("[p2] seek case=${name} facade=${facade} range-error=IllegalArgumentException cursor=${position}")
        }
    }
    // Positive Linux EINVAL and EOVERFLOW remain I/O failures even on a seek.
    for (errno in [22i32, 75i32]) {
        p.arm(LinuxProbe.AfterClaim)
        let task = spawnScoped {
            let op = file.async.seek(SeekFrom.Current(0))
            try { op.await() } catch (e: IOException) {
                return e.kind == IOErrorKind.Other && e.transferred == 0 && e.nativeStatus == errno
            }
            false
        }
        try {
            p.waitHit()
            p.injectFailure(errno)
        } finally { p.release() }
        require(task.await(), "ordinary native seek error was classified as a dynamic range error")
        println("[p2] seek native-errno=${errno} kind=Other")
    }
}

func p2WriteProgress(file: FileViews, clock: Clock): Unit {
    let src = ByteView(Array<Byte>(1, repeat: 0x61))
    for (positioned in [false, true]) {
        let host = ProviderEngine(EngineLimits(2048, 1, 1), clock)
        let binding = HostTraceBinding(Latch(), { port, request =>
            match (request.request) {
                case ReadSeq(_, _) | ReadAt(_, _, _) => port.publish(request.admission, Completion(0), true)
                case WriteSeq(_) | WriteAt(_, _) =>
                    expectProtocolFailure({ => port.publish(request.admission, Completion(0), true) })
                    port.publish(request.admission, Completion(5), true)
                case Close => port.publish(request.admission, Completion(0), true)
                case _ => throw IllegalStateException("unexpected completion-shape request")
            }
        })
        try {
            let view = host.bindFile(binding, CapabilitySet(CapabilitySet.FileOperations, 2, 0))
            let dst = Array<Byte>(1, repeat: 0x58)
            let read = spawnScoped { if (positioned) { view.direct.readAt(0, dst) } else { view.direct.read(dst) } }.await()
            require(read == 0 && dst[0] == 0x58, "nonempty read EOF was rejected or changed its destination")
            spawnScoped {
                let op = if (positioned) { view.async.writeAt(0, src) } else { view.async.write(src) }
                expectIO(IOErrorKind.Other, 0, { => op.await(); () })
            }.await()
            println("[p2] host positioned=${positioned} zero-write=rejected read-eof=0")
        } finally { host.shutdown() }
    }

    unsafe { ol_probe_zero_next_write() }
    spawnScoped { expectIO(IOErrorKind.Other, 0, { => file.direct.write(src); () }) }.await()
    require(spawnScoped { file.direct.position() }.await() == 0, "native no-progress write advanced the cursor")
    let dst = Array<Byte>(1, repeat: 0)
    require(spawnScoped { file.direct.read(dst) }.await() == 1 && dst[0] == 0x41,
        "native no-progress write changed the file or faulted the host")
    println("[p2] native zero-write=io-error progress=0 cursor=0")
}
