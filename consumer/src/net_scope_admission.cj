package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, LinuxTcpListener, armSubmittedReturnParkForQualification,
    awaitSubmittedReturnParkForQualification, refuseNetworkStorageForQualification,
    releaseSubmittedReturnParkForQualification}
import std.net.IPSocketAddress

foreign { func ol_test_net_stop_next_submission(code: Int32): Unit }

private func rejectCancelledNetworkScope(listener: LinuxTcpListener): Unit {
    let started = Latch()
    let mayCall = Latch()
    let original = try {
        let size = Array<Byte>(Int64.Max, repeat: 0).size
        throw IllegalStateException("SDK unexpectedly allocated ${size} bytes")
    } catch (error: OutOfMemoryError) { error }
    let owner = spawnScoped {
        started.open()
        mayCall.wait()
        expectIO(IOErrorKind.Cancelled, 0, { => listener.accept(options: IOOptions()).views.direct.abort() })
    }
    started.wait()
    refuseNetworkStorageForQualification("stage", original)
    try { owner.requestCancel() } finally { mayCall.open() }
    owner.await()
    let failure = try {
        listener.accept(options: IOOptions()).views.direct.abort()
        throw IllegalStateException("the canceled owner consumed the native staging witness")
    } catch (error: OutOfMemoryError) { error }
    require(refEq(failure, original), "a stopped scope touched native staging")
}

private func cancelSubmittedNetworkScope(listener: LinuxTcpListener): Unit {
    armSubmittedReturnParkForQualification()
    let owner = spawnScoped {
        expectIO(IOErrorKind.Cancelled, 0, { => listener.accept(options: IOOptions()).views.direct.abort() })
    }
    try {
        awaitSubmittedReturnParkForQualification()
        owner.requestCancel()
    } finally { releaseSubmittedReturnParkForQualification() }
    owner.await()
}

private func preserveNativeStopClass(listener: LinuxTcpListener): Unit {
    // The qualification wrapper carries only a stop code, with no borrowed memory.
    unsafe { ol_test_net_stop_next_submission(IOErrorKind.Busy.statusCode) }
    try { listener.accept(options: IOOptions()).views.direct.abort() }
    catch (error: IOException) {
        require(error.kind == IOErrorKind.Busy && error.transferred == 0 && error.nativeStatus == 0,
            "the native Busy stop was not carried through the original record")
        return
    }
    throw IllegalStateException("a stopped native accept published a descriptor")
}

func linuxNetworkScopeAdmission(): Unit {
    spawnScoped {
        let streams = LinuxStreamEngine()
        try {
            let network = LinuxNetworkEngine(streams: streams, requestCapacity: 3)
            try {
                let listener = network.listen(IPSocketAddress("127.0.0.1", 0))
                try {
                    rejectCancelledNetworkScope(listener)
                    cancelSubmittedNetworkScope(listener)
                    preserveNativeStopClass(listener)
                    verifyInheritedNetworkAccept(network, listener)
                    let accepting = spawnScoped { listener.accept(options: IOOptions()) }
                    let sender = network.connect(listener.localAddress, options: IOOptions()).views.direct
                    try {
                        let receiver = accepting.await().views.direct
                        try {
                            let bytes = Array<Byte>(1, repeat: 0)
                            require(sender.writer.getOrThrow().write(ByteView("s"), options: IOOptions()) == 1 &&
                                receiver.reader.getOrThrow().read(bytes, options: IOOptions()) == 1 && bytes[0] == b's',
                                "scope cancellation poisoned a later acquisition on the listener")
                        } finally { receiver.close(options: IOOptions()) }
                    } finally { sender.close(options: IOOptions()) }
                } finally { listener.close() }
            } finally { network.shutdown() }
        } finally { streams.shutdown() }
    }.await()
    println("[net] scope early=no-stage submitted=Cancelled(0) native=Busy(0,errno=0) successor=byte-s")
}
