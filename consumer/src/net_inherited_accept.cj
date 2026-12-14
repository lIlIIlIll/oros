package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{DirectReader, IOErrorKind, IOException, IOOptions, readExactDirect}
import oros.net.TcpConnection
import oros.time.Clock
import oros_linux.net.{LinuxNetworkEngine, LinuxTcpListener, armSubmittedReturnParkForQualification,
    awaitSubmittedReturnParkForQualification, releaseSubmittedReturnParkForQualification}

private class InheritedAcceptReader <: DirectReader {
    private let listener: LinuxTcpListener
    let ordinaryEntered = Latch()
    let ordinaryMayReturn = Latch()
    private let nativeFinished = Latch()
    let callerTokenMayReturn = Latch()
    private var nativeFailure: ?IOException = None
    private var acceptedAfterStop = false

    init(listener: LinuxTcpListener) { this.listener = listener }
    public prop clock: Clock { get() { listener.clock } }

    public func read(_: Array<Byte>, options!: IOOptions): Int64 {
        // The composition subscribed first. Hold its first ordinary notice
        // and separately keep the later direct token callbacks from waking
        // the leaf until its original outcome has been observed.
        let direct = options.token.subscribe({ => callerTokenMayReturn.wait() })
        try {
            options.withStopNotifications(clock, { =>
                ordinaryEntered.open()
                ordinaryMayReturn.wait()
            }, { => acceptUntilStopped(options) })
        } finally { direct.unsubscribe() }
    }

    private func acceptUntilStopped(options: IOOptions): Int64 {
        try {
            let accepted = listener.accept(options: options)
            acceptedAfterStop = true
            accepted.views.direct.abort()
            throw IllegalStateException("an inherited stop lost to an accept after parent arbitration")
        } catch (failure: IOException) {
            nativeFailure = Some(failure)
            throw failure
        } finally { nativeFinished.open() }
    }

    func verifyNativeStop(): Unit {
        nativeFinished.wait()
        require(!acceptedAfterStop, "native accept took the queued peer before inherited stop reached its authority")
        let failure = nativeFailure.getOrThrow()
        require(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0 && failure.nativeStatus == 0,
            "the Linux acquisition did not preserve the inherited stop")
    }
}

private func verifyInheritedAcceptSuccessor(listener: LinuxTcpListener, sender: TcpConnection): Unit {
    let receiver = listener.accept(options: IOOptions())
    try {
        let bytes = Array<Byte>(1, repeat: 0)
        require(receiver.remoteAddress == sender.localAddress &&
            sender.views.direct.writer.getOrThrow().write(ByteView("i"), options: IOOptions()) == 1 &&
            receiver.views.direct.reader.getOrThrow().read(bytes, options: IOOptions()) == 1 && bytes[0] == b'i',
            "the stopped accept consumed or misrouted the queued successor")
    } finally { receiver.views.direct.abort() }
}

private func inheritedAcceptRound(network: LinuxNetworkEngine, listener: LinuxTcpListener, peerReady: Bool): Unit {
    let user = CancellationSource()
    let reader = InheritedAcceptReader(listener)
    let destination = Array<Byte>(1, repeat: b'X')
    armSubmittedReturnParkForQualification()
    let operation = spawnScoped {
        expectIO(IOErrorKind.Cancelled, 0, {
            => readExactDirect(reader, destination, options: IOOptions(token: user.token))
        })
    }
    try { awaitSubmittedReturnParkForQualification() }
    finally { releaseSubmittedReturnParkForQualification() }
    let notification = spawn { user.cancel() }
    try {
        reader.ordinaryEntered.wait()
        if (peerReady) {
            let sender = network.connect(listener.localAddress, options: IOOptions())
            try {
                reader.verifyNativeStop()
                verifyInheritedAcceptSuccessor(listener, sender)
            } finally { sender.views.direct.abort() }
        } else {
            reader.ordinaryMayReturn.open()
            reader.verifyNativeStop()
        }
    } finally {
        reader.ordinaryMayReturn.open()
        reader.callerTokenMayReturn.open()
        notification.get()
    }
    operation.await()
    require(destination[0] == b'X', "the stopped native accept changed the caller's destination")
}

func verifyInheritedNetworkAccept(network: LinuxNetworkEngine, listener: LinuxTcpListener): Unit {
    inheritedAcceptRound(network, listener, true)
    inheritedAcceptRound(network, listener, false)
    println("[net] inherited accept early=Cancelled(0) queued-successor=i idle-notification=retired")
}
