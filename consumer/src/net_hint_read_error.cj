package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, armNetworkFinalHintFaultForQualification,
    armSubmittedReturnParkForQualification, awaitSubmittedReturnParkForQualification,
    breakNextCommandChannelForQualification, networkFinalHintPeerReadForQualification,
    refuseNetworkStorageForQualification, releaseSubmittedReturnParkForQualification, wrapNextNetworkHintReadForQualification}
import std.net.IPSocketAddress

foreign { func ol_test_net_completed_destroys(): Int64 }

/* Construct a real SDK Error without exhausting the heap. */
private func hintProbeError(): OutOfMemoryError {
    try {
        let bytes = Array<Byte>(Int64.Max, repeat: 0).size
        throw IllegalStateException("SDK unexpectedly allocated ${bytes} bytes")
    } catch (error: OutOfMemoryError) { return error }
}

private func observeHintShutdown(net: LinuxNetworkEngine): (?Exception, ?Error) {
    try {
        net.shutdown()
        (None<Exception>, None<Error>)
    } catch (failure: Exception) {
        (Some(failure), None<Error>)
    } catch (failure: Error) {
        (None<Exception>, Some(failure))
    }
}

/* Each injection wraps an actual read on a fresh dispatcher. Two shutdown
 * callers overlap the read's completion, while a submitted UDP receive still
 * needs its exact record. The TCP listener gives us a reclaimable OS port. */
private func hintReadFailureRound(label: String, raise: () -> Int64,
    verify: ((?Exception, ?Error), (?Exception, ?Error)) -> Unit, nativeFirst!: Bool = false,
    reportRefusal!: ?Error = None): Unit {
    let loop = IPSocketAddress("127.0.0.1", 0)
    let atRead = Latch()
    let readReturned = Latch()
    let throwNow = Latch()
    let followerEntered = Latch()
    let count = Array<Int64>(1, repeat: -1)
    let streams = LinuxStreamEngine()
    try {
        wrapNextNetworkHintReadForQualification({ read =>
            atRead.open()
            count[0] = read()
            readReturned.open()
            throwNow.wait()
            raise()
        }, { => followerEntered.open() })
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 4)
        let destroyed = unsafe { ol_test_net_completed_destroys() }
        try {
            atRead.wait()
            let receiver = net.bindDatagram(loop)
            let listener = net.listen(loop)
            let address = listener.localAddress
            let bytes: Array<Byte> = [0x58, 0x59]
            armSubmittedReturnParkForQualification()
            let original = spawnScoped {
                expectIO(IOErrorKind.Closed, 0, { => receiver.receiveFrom(bytes, options: IOOptions()); () })
            }
            try { awaitSubmittedReturnParkForQualification() }
            finally { releaseSubmittedReturnParkForQualification() }
            if (let Some(error) <- reportRefusal) { refuseNetworkStorageForQualification("report", error) }
            if (nativeFirst) { breakNextCommandChannelForQualification() }
            let first = spawnScoped { observeHintShutdown(net) }
            let second = try {
                readReturned.wait()
                require(count[0] == (if (nativeFirst) { 0 } else { 1 }),
                    "${label}: real hint read did not return the expected EOF or byte")
                let observer = spawnScoped { observeHintShutdown(net) }
                followerEntered.wait()
                observer
            } finally { throwNow.open() }
            verify(first.await(), second.await())
            original.await()
            require(unsafe { ol_test_net_completed_destroys() } == destroyed + 1,
                "${label}: observers completed without exactly one real network engine destruction")
            require(bytes[0] == 0x58 && bytes[1] == 0x59, "${label}: retired receive changed the destination")
            expectIO(IOErrorKind.Closed, 0, { => net.listen(loop); () })
            let independent = LinuxNetworkEngine(streams: streams)
            try {
                require(independent.listen(address).localAddress == address,
                    "${label}: independent engine could not listen on the retired kernel port")
            } finally { independent.shutdown() }
            let read = if (nativeFirst) { "EOF" } else { "byte" }
            println("[net] hint-read-error ${label} read=${read} observers=2 receive=Closed(0) sentinel=5859 rebind=ok")
        } finally {
            throwNow.open()
            observeHintShutdown(net)
        }
    } finally { streams.shutdown() }
}

private func expectStorageError(original: Error, action: () -> Unit): Unit {
    try { action() } catch (error: Error) {
        require(refEq(error, original), "network acquisition replaced the original storage failure")
        return
    }
    throw IllegalStateException("network acquisition did not report its storage failure")
}

private func storageFailureRound(original: Error): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 2)
        let before = unsafe { ol_test_net_completed_destroys() }
        try {
            spawnScoped {
                let loop = IPSocketAddress("127.0.0.1", 0)
                refuseNetworkStorageForQualification("endpoint", original)
                expectStorageError(original, { => net.listen(loop); () })
                let first = net.bindDatagram(loop)
                refuseNetworkStorageForQualification("stage", original)
                expectStorageError(original, { => first.sendTo(first.localAddress, ByteView("x"), options: IOOptions()) })
                first.close() // A leaked pre-staging pin would never let this return.
                let socket = net.bindDatagram(loop)
                try {
                    refuseNetworkStorageForQualification("settle", original)
                    expectStorageError(original, { => socket.sendTo(socket.localAddress, ByteView("a"), options: IOOptions()) })
                    socket.sendTo(socket.localAddress, ByteView("b"), options: IOOptions())
                    let body = Array<Byte>(1, repeat: 0)
                    for (expected in [0x61u8, 0x62u8]) {
                        let record = socket.receiveFrom(body, options: IOOptions())
                        require(record.source == socket.localAddress && record.transferred == 1 && body[0] == expected,
                            "a real send was lost, duplicated or stranded behind a managed settlement error")
                    }
                } finally { socket.close() }
            }.await()
            expectStorageError(original, { => net.shutdown() })
            expectStorageError(original, { => net.shutdown() })
            require(unsafe { ol_test_net_completed_destroys() } == before + 1,
                "failed settlement did not physically destroy its engine exactly once")
            println("[net] storage-fault pin=retired sealed=original datagrams=ab destroy=1 replay=same")
        } finally { observeHintShutdown(net); () }
    } finally { streams.shutdown() }
}

func linuxNetworkHintReadError(): Unit {
    let cause = IllegalStateException("hint read cause")
    let io = IOException(IOErrorKind.InvalidData, 7, nativeStatus: 74, causes: [cause])
    hintReadFailureRound("IOException=original,-8,74,7,cause", { => throw io }, { first, second =>
        let (firstError, firstFatal) = first
        let (secondError, secondFatal) = second
        let reported = (firstError.getOrThrow() as IOException).getOrThrow()
        require(firstFatal.isNone() && secondFatal.isNone() && refEq(reported, io) &&
            refEq(secondError.getOrThrow(), io), "IOException: shutdown observers lost the original object")
        require(reported.kind == IOErrorKind.InvalidData && reported.nativeStatus == 74 &&
            reported.transferred == 7 && reported.causes.size == 1 && refEq(reported.causes[0], cause),
            "IOException: shutdown changed the original kind, errno, progress or cause")
    })

    let ex = IllegalStateException("original non-I/O hint failure")
    hintReadFailureRound("Exception=original", { => throw ex }, { first, second =>
        let (firstError, firstFatal) = first
        let (secondError, secondFatal) = second
        require(firstFatal.isNone() && secondFatal.isNone() && refEq(firstError.getOrThrow(), ex) &&
            refEq(secondError.getOrThrow(), ex), "Exception: shutdown observers lost the original object")
    })

    let fatal = hintProbeError()
    storageFailureRound(fatal)
    hintReadFailureRound("Error=original", { => throw fatal }, { first, second =>
        let (firstError, firstFatal) = first
        let (secondError, secondFatal) = second
        require(firstError.isNone() && secondError.isNone() && refEq(firstFatal.getOrThrow(), fatal) &&
            refEq(secondFatal.getOrThrow(), fatal), "Error: shutdown observers lost the original object")
    })

    hintReadFailureRound("native-first=Faulted,32,0", { => throw io }, { first, second =>
        let (firstError, firstFatal) = first
        let (secondError, secondFatal) = second
        let reported = (firstError.getOrThrow() as IOException).getOrThrow()
        require(firstFatal.isNone() && secondFatal.isNone() && refEq(secondError.getOrThrow(), reported) &&
            reported.kind == IOErrorKind.Faulted && reported.nativeStatus == 32 && reported.transferred == 0,
            "native-first: a late read exception replaced the latched EPIPE or was replayed differently")
    }, nativeFirst: true)
    hintReadFailureRound("native-first-report=Error", { => throw io }, { first, second =>
        let (firstError, firstFatal) = first
        let (secondError, secondFatal) = second
        require(firstError.isNone() && secondError.isNone() && refEq(firstFatal.getOrThrow(), fatal) &&
            refEq(secondFatal.getOrThrow(), fatal), "early EPIPE report lost its storage Error or the follower")
    }, nativeFirst: true, reportRefusal: Some(fatal))
}

private func finalHintFailureRound(reportRefusal: ?Error): Unit {
    let atRead = Latch()
    let firstRead = Latch()
    let releaseRead = Latch()
    let followerEntered = Latch()
    let readCount = Array<Int64>(1, repeat: -1)
    let streams = LinuxStreamEngine()
    try {
        armNetworkFinalHintFaultForQualification()
        wrapNextNetworkHintReadForQualification({ read =>
            atRead.open()
            let count = read()
            readCount[0] = count
            firstRead.open()
            releaseRead.wait()
            count
        }, { => followerEntered.open() })
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 5)
        let destroyed = unsafe { ol_test_net_completed_destroys() }
        try {
            // Otherwise the dispatcher's initial queue drain can retire the
            // original request without ever entering the wrapped hint read.
            atRead.wait()
            let loop = IPSocketAddress("127.0.0.1", 0)
            let receiver = net.bindDatagram(loop)
            let firstPort = net.listen(loop).localAddress
            let middle = net.listen(loop)
            let moved = net.listen(loop)
            let ports = [firstPort, middle.localAddress, moved.localAddress]
            middle.close()
            moved.close() // The previous non-tail removal moved this live endpoint's slot.
            net.listen(ports[1])
            net.listen(ports[2])
            for (address in ports) {
                try {
                    net.listen(address)
                    throw IllegalStateException("two live TCP listeners acquired the same address")
                } catch (error: IOException) {
                    require(error.nativeStatus == 98, "active listener did not reject a genuine duplicate bind")
                }
            }
            let bytes: Array<Byte> = [0x58, 0x59]
            armSubmittedReturnParkForQualification()
            let original = spawnScoped {
                expectIO(IOErrorKind.Closed, 0, { => receiver.receiveFrom(bytes, options: IOOptions()); () })
            }
            try { awaitSubmittedReturnParkForQualification() }
            finally { releaseSubmittedReturnParkForQualification() }
            if (let Some(error) <- reportRefusal) { refuseNetworkStorageForQualification("report", error) }
            let first = spawnScoped { observeHintShutdown(net) }
            let second = try {
                /* The byte belongs to the original decision. The final byte
                 * is held natively until after this dispatcher retires. */
                firstRead.wait()
                let observer = spawnScoped { observeHintShutdown(net) }
                followerEntered.wait()
                observer
            } finally { releaseRead.open() }
            let (firstError, firstFatal) = first.await()
            let (secondError, secondFatal) = second.await()
            original.await()
            require(readCount[0] == 1, "the original completion did not deliver its own real hint byte")
            require(networkFinalHintPeerReadForQualification() == 0,
                "final completion send did not fail with EPIPE and leave its real peer at EOF")
            if (let Some(originalError) <- reportRefusal) {
                require(firstError.isNone() && secondError.isNone() && refEq(firstFatal.getOrThrow(), originalError) &&
                    refEq(secondFatal.getOrThrow(), originalError), "late EPIPE report lost its storage Error or the follower")
            } else {
                require(firstFatal.isNone() && secondFatal.isNone() && firstError.isSome() && secondError.isSome(),
                    "the native fault after managed drain was not replayed by both observers")
                let io = (firstError.getOrThrow() as IOException).getOrThrow()
                require(refEq(io, secondError.getOrThrow()) &&
                    io.kind == IOErrorKind.Faulted && io.transferred == 0 && io.nativeStatus == 32,
                    "post-join fault was replaced, recast or not replayed unchanged")
            }
            require(unsafe { ol_test_net_completed_destroys() } == destroyed + 1,
                "post-join observers returned without exactly one real network engine destruction")
            require(bytes[0] == 0x58 && bytes[1] == 0x59, "final hint fault overwrote the original receive")
            let successor = LinuxNetworkEngine(streams: streams)
            try {
                for (address in ports) {
                    require(successor.listen(address).localAddress == address, "final hint fault leaked a live listener")
                }
            } finally { successor.shutdown() }
            if (reportRefusal.isSome()) {
                println("[net] final-hint-report peer-EOF=0 shutdown=Error observers=2 same=true destroy=1 rebind=3")
            } else {
                println("[net] final-hint peer-EOF=0 shutdown=Faulted(0) errno=32 observers=2 same=true " +
                    "original=Closed(0) sentinel=5859 rebind=ok")
            }
        } finally {
            releaseRead.open()
            observeHintShutdown(net)
        }
    } finally { streams.shutdown() }
}

func linuxNetworkFinalHintFault(): Unit {
    finalHintFailureRound(None)
    finalHintFailureRound(Some(hintProbeError()))
}
