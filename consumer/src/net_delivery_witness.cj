/*
 * Stop-order proof for the connect/accept hand-off, on real loopback sockets.
 *
 * A decided native record and its managed publication are two separate facts.
 * When a stop arrives after the reactor sealed the record, the descriptor it
 * already produced must not escape as a connection nobody asked for; when the
 * publication is already committed, no stop may cancel it. The engine keeps
 * three distinct steps (`deliveryStop`, adoption, `commitDelivery`), so each
 * window below pins a stop to one side of one step instead of racing it:
 *
 *   1. pre-adopt stop — nothing adopted yet, so the raw descriptor has exactly
 *      one closer, and the peer really observes FIN;
 *   2. adopted-before-commit stop — the stream lane owns the descriptor, so the
 *      binding is aborted and the raw fd is never closed a second time;
 *   3. post-commit stop — the connection is published, stays duplex in both
 *      directions, and reaches its peer as a real FIN on close.
 *
 * Every stage is exercised on both sides. Only the side under test is armed, so
 * the other side completes its own hand-off normally: a cancellation aimed at
 * one acquisition cannot disturb the one completing next to it. Each window is
 * driven through the qualification build's stage parks
 * (`consumer/qualification/network_qualification.cj`), and the "who released
 * what" answer comes from the engine's own release counters, not from a quiet
 * socket. Admission is checked by a real pair after the windows, so a lost slot
 * or a leaked descriptor would be refused.
 *
 * No assertion is based on elapsed time. `Monitor` wait timeouts turn a stall
 * into a named failure instead of a hang.
 */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.net.*
import oros.time.*
import oros_linux.LinuxStreamEngine
import oros_linux.net.*
import std.net.IPSocketAddress

private let WitnessConnectSide: Int32 = 0
private let WitnessAcceptSide: Int32 = 1

foreign {
    func socket(domain: Int32, kind: Int32, protocol: Int32): Int32
    func bind(fd: Int32, address: CPointer<Byte>, size: UInt32): Int32
    func getsockname(fd: Int32, address: CPointer<Byte>, size: CPointer<UInt32>): Int32
}

/* Releases a delivered connection without racing a second closer. */
private func witnessClose(views: StreamViews): Unit {
    if (!views.direct.isClosed()) { spawnScoped { views.direct.close() }.await() }
}

/*
 * One real duplex exchange.
 *
 * Both directions are asserted: a connection that only carried one direction
 * would still pass a single read, so a lost reverse half would go unnoticed.
 */
private func witnessDuplex(connection: TcpConnection, peer: TcpConnection): Unit {
    let out = connection.views.direct.writer.getOrThrow()
    let peerIn = peer.views.direct.reader.getOrThrow()
    let peerOut = peer.views.direct.writer.getOrThrow()
    let inBound = connection.views.direct.reader.getOrThrow()
    let forward = Array<Byte>(2, repeat: 0)
    let backward = Array<Byte>(2, repeat: 0)
    require(out.write(ByteView("ab"), options: IOOptions()) == 2 &&
        peerIn.read(forward, options: IOOptions()) == 2 &&
        forward[0] == 0x61 && forward[1] == 0x62,
        "the committed connection lost the client to server direction")
    require(peerOut.write(ByteView("ba"), options: IOOptions()) == 2 &&
        inBound.read(backward, options: IOOptions()) == 2 &&
        backward[0] == 0x62 && backward[1] == 0x61,
        "the committed connection lost the server to client direction")
}

/* The real FIN: the surviving peer's read returns 0 after the other side closed. */
private func witnessPeerEof(peer: TcpConnection, label: String): Unit {
    let tail = Array<Byte>(1, repeat: 0x58)
    require(peer.views.direct.reader.getOrThrow().read(tail, options: IOOptions()) == 0,
        "${label}: the peer did not observe a real close")
    require(tail[0] == 0x58, "${label}: the EOF read touched its destination")
}

/* The measured class, named in the marker for the run's own record. */
private func witnessKindName(kind: IOErrorKind): String {
    if (kind == IOErrorKind.Cancelled) { return "Cancelled" }
    if (kind == IOErrorKind.TimedOut) { return "TimedOut" }
    if (kind == IOErrorKind.Closed) { return "Closed" }
    "Measured(${kind})"
}

/* A stopped acquisition is measured by its own class, never by a guess. */
private func witnessStopKind(action: () -> TcpConnection, tracked!: ?IOOptions = None): IOErrorKind {
    try {
        let escaped = action()
        witnessClose(escaped.views)
        throw IllegalStateException("a stopped hand-off published a connection")
    } catch (failure: IOException) {
        require(failure.transferred == 0, "a stopped hand-off reported transferred bytes")
        if (let Some(options) <- tracked) {
            require(options.deadlineCaused(failure), "hand-off lost the actual timeout identity")
        }
        failure.kind
    }
}

/*
 * One stop pinned to one stage of one side.
 *
 * The armed side is parked inside its own `prepareConnection`; the other side
 * runs with plain options and must complete for real. Once the stop has been
 * latched (synchronously, by the token callback or the clock's own wake), the
 * park is released, so the stopped caller continues into its ordinary
 * arbitration with no timing assumption. The returned counters are the engine's
 * own per-window release counts: raw descriptor closes and binding aborts.
 */
private func witnessHandOffStop(net: LinuxNetworkEngine, loop: IPSocketAddress,
    side: Int32, stage: Int32, byDeadline: Bool, clock: ManualClock): (IOErrorKind, Int64, Int64) {
    let listener = net.listen(loop)
    let (beforeRaw, beforeBinding) = handOffAbandonsForQualification()
    let plain = IOOptions()
    try {
        if (side == WitnessConnectSide) { armConnectHandOffForQualification(stage) }
        else { armAcceptHandOffForQualification(stage) }
        let source = CancellationSource()
        let stopped = if (byDeadline) {
            IOOptions(deadline: Some(clock.now() + Duration.millisecond * 500))
                .trackingDeadline()
        } else {
            IOOptions(token: source.token)
        }
        let tracked = if (byDeadline) { Some(stopped) } else { None<IOOptions> }
        /* The un-armed side always uses plain options, so a token aimed at the
         * armed side can never reach it. */
        let (kind, peer) = if (side == WitnessConnectSide) {
            let dialing = spawnScoped {
                witnessStopKind({ => net.connect(listener.localAddress, options: stopped) }, tracked: tracked)
            }
            let accepting = spawnScoped { listener.accept(options: plain) }
            awaitConnectHandOffForQualification(stage)
            /* Both stop sources are synchronous: the latch is set when this returns. */
            if (byDeadline) { clock.advance() } else { source.cancel() }
            releaseConnectHandOffForQualification(stage)
            (dialing.await(), accepting.await())
        } else {
            let dialing = spawnScoped { net.connect(listener.localAddress, options: plain) }
            let accepting = spawnScoped {
                witnessStopKind({ => listener.accept(options: stopped) }, tracked: tracked)
            }
            awaitAcceptHandOffForQualification(stage)
            if (byDeadline) { clock.advance() } else { source.cancel() }
            releaseAcceptHandOffForQualification(stage)
            (accepting.await(), dialing.await())
        }
        let (afterRaw, afterBinding) = handOffAbandonsForQualification()
        let expected = if (byDeadline) { IOErrorKind.TimedOut } else { IOErrorKind.Cancelled }
        try {
            /* The un-armed side really completed, and its peer observed the
             * stopped side's single owner release the descriptor. */
            witnessPeerEof(peer, "hand-off stop")
            require(kind == expected, "the stopped hand-off reported ${witnessKindName(kind)}")
        } finally { witnessClose(peer.views) }
        (kind, afterRaw - beforeRaw, afterBinding - beforeBinding)
    } finally { listener.close() }
}

/*
 * A stop after publication cannot cancel the connection.
 *
 * The side under test is parked after `commitDelivery` returned 0, and only then
 * is its token cancelled. The connection must still be delivered, carry both
 * directions, and reach its peer as a real FIN on close.
 */
private func witnessCommitted(net: LinuxNetworkEngine, loop: IPSocketAddress,
    side: Int32): Unit {
    let listener = net.listen(loop)
    let plain = IOOptions()
    try {
        if (side == WitnessConnectSide) { armConnectHandOffForQualification(handOffCommittedForQualification()) }
        else { armAcceptHandOffForQualification(handOffCommittedForQualification()) }
        let source = CancellationSource()
        let committed = IOOptions(token: source.token)
        let accepting = spawnScoped {
            listener.accept(options: if (side == WitnessAcceptSide) { committed } else { plain })
        }
        let dialing = spawnScoped {
            net.connect(listener.localAddress, options: if (side == WitnessConnectSide) { committed } else { plain })
        }
        if (side == WitnessConnectSide) { awaitConnectHandOffForQualification(handOffCommittedForQualification()) }
        else { awaitAcceptHandOffForQualification(handOffCommittedForQualification()) }
        /* Publication is sealed; this stop must be ignored, not latched. */
        source.cancel()
        if (side == WitnessConnectSide) { releaseConnectHandOffForQualification(handOffCommittedForQualification()) }
        else { releaseAcceptHandOffForQualification(handOffCommittedForQualification()) }
        let outgoing = dialing.await()
        let incoming = accepting.await()
        let label = if (side == WitnessConnectSide) { "connect" } else { "accept" }
        try {
            witnessDuplex(outgoing, incoming)
            if (side == WitnessConnectSide) {
                witnessClose(outgoing.views)
                witnessPeerEof(incoming, "committed connect close")
            } else {
                witnessClose(incoming.views)
                witnessPeerEof(outgoing, "committed accept close")
            }
            println("[net] handoff committed side=${label} stop=ignored duplex=ab/ba fin=1")
        } finally {
            witnessClose(outgoing.views)
            witnessClose(incoming.views)
        }
    } finally { listener.close() }
}

/*
 * The same quota is usable again after every stopped hand-off.
 *
 * A real connect/accept pair after the windows is admitted and moves bytes,
 * which a lost admission slot or a leaked descriptor would refuse.
 */
private func witnessReuse(net: LinuxNetworkEngine, loop: IPSocketAddress): Unit {
    let listener = net.listen(loop)
    try {
        let accepting = spawnScoped { listener.accept(options: IOOptions()) }
        let outgoing = net.connect(listener.localAddress, options: IOOptions())
        let incoming = accepting.await()
        try {
            witnessDuplex(outgoing, incoming)
            witnessClose(outgoing.views)
            witnessPeerEof(incoming, "reuse close")
        } finally { witnessClose(incoming.views) }
    } finally { listener.close() }
}

func netDeliveryWitness(): Unit {
    /* Every stream direction needs the caller's own registered task scope; the
     * scenario body is that one owner, exactly like an application task. */
    spawnScoped { => witnessRun() }.await()
    spawnScoped { => witnessSealedDelivery() }.await()
    spawnScoped { => witnessListenerCloseWinsOnlyBeforeDelivery() }.await()
}

private func witnessListenerCloseWinsOnlyBeforeDelivery(): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let loop = IPSocketAddress("127.0.0.1", 0)
            witnessListenerClose(net, loop, committed: false)
            witnessListenerClose(net, loop, committed: true)
            witnessReuse(net, loop)
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func witnessListenerClose(net: LinuxNetworkEngine, loop: IPSocketAddress, committed!: Bool): Unit {
    let stage = if (committed) { handOffCommittedForQualification() } else { handOffAdoptedBeforeCommitForQualification() }
    let listener = net.listen(loop, TcpListenOptions(accepted: Some(TcpSocketOptions())))
    armAcceptHandOffForQualification(stage)
    try {
        let accepting = spawnScoped({ => listener.accept(options: IOOptions()) })
        let peer = net.connect(listener.localAddress, options: IOOptions())
        try {
            awaitAcceptHandOffForQualification(stage)
            let fenced = Latch()
            onNextEndpointFenceForQualification({ => fenced.open() })
            let closing = spawnScoped({ => listener.close() })
            try { fenced.wait() } finally { releaseAcceptHandOffForQualification(stage) }
            let received = try { Some(accepting.await()) }
                catch (failure: IOException) {
                    require(!committed && failure.kind == IOErrorKind.Closed && failure.transferred == 0,
                        "wrong disposition after listener close")
                    None<TcpConnection>
                }
            closing.await()
            if (let Some(incoming) <- received) {
                try {
                    require(committed, "uncommitted accept escaped after listener close")
                    witnessDuplex(peer, incoming)
                } finally { witnessClose(incoming.views) }
            } else {
                require(!committed, "listener close revoked a committed socket")
                witnessPeerEof(peer, "uncommitted accepted socket retired")
            }
            println("[net] configured-listener-close committed=${committed} displaced=${received.isNone()}")
        } finally { witnessClose(peer.views) }
    } finally {
        disarmHandOffStagesForQualification()
        listener.close()
    }
}

private func witnessRun(): Unit {
    let clock = ManualClock()
    let streams = LinuxStreamEngine(clock: clock)
    let loop = IPSocketAddress("127.0.0.1", 0)
    try {
        /* Listener plus the two hand-offs of one window fit the quota. */
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 4)
        try {
            let preAdopt = handOffBeforeAdoptForQualification()
            let adopted = handOffAdoptedBeforeCommitForQualification()
            let (baseRaw, baseBinding) = handOffAbandonsForQualification()
            var stops: Int64 = 0

            /*
             * 1a. A token stop before adoption: nothing was adopted, so the raw
             * descriptor has exactly one closer. The accept beside it is never
             * armed and must complete for real.
             */
            let (connectPreKind, connectPreRaw, connectPreBinding) =
                witnessHandOffStop(net, loop, WitnessConnectSide, preAdopt, false, clock)
            disarmHandOffStagesForQualification()
            require(connectPreRaw == 1 && connectPreBinding == 0,
                "the token pre-adopt stop did not close the raw descriptor exactly once")
            stops++
            println("[net] handoff pre-adopt side=connect stop=${witnessKindName(connectPreKind)} " +
                "raw=${connectPreRaw} binding=${connectPreBinding} peer-eof=1")

            /*
             * 1b. The same stage under a deadline instead of a token: the owner
             * is chosen by the stage, not by the stop class.
             */
            let (connectPreDueKind, connectPreDueRaw, connectPreDueBinding) =
                witnessHandOffStop(net, loop, WitnessConnectSide, preAdopt, true, clock)
            disarmHandOffStagesForQualification()
            require(connectPreDueKind == IOErrorKind.TimedOut && connectPreDueRaw == 1 &&
                connectPreDueBinding == 0,
                "the deadline pre-adopt stop did not close the raw descriptor exactly once")
            stops++
            println("[net] handoff pre-adopt side=connect stop=${witnessKindName(connectPreDueKind)} " +
                "raw=${connectPreDueRaw} binding=${connectPreDueBinding} peer-eof=1")

            /*
             * 2a. A deadline stop after adoption but before commit: the stream
             * lane owns the descriptor, so the binding is aborted and the raw fd
             * is never closed a second time.
             */
            let (connectAdoptedKind, connectAdoptedRaw, connectAdoptedBinding) =
                witnessHandOffStop(net, loop, WitnessConnectSide, adopted, true, clock)
            disarmHandOffStagesForQualification()
            require(connectAdoptedRaw == 0 && connectAdoptedBinding == 1,
                "the connect adopted-before-commit stop did not abort exactly one binding")
            stops++
            println("[net] handoff adopted-before-commit side=connect " +
                "stop=${witnessKindName(connectAdoptedKind)} raw=${connectAdoptedRaw} " +
                "binding=${connectAdoptedBinding} peer-eof=1")

            /* 3a. The accept side owns the same pre-adopt arbitration. */
            let (acceptPreKind, acceptPreRaw, acceptPreBinding) =
                witnessHandOffStop(net, loop, WitnessAcceptSide, preAdopt, false, clock)
            disarmHandOffStagesForQualification()
            require(acceptPreRaw == 1 && acceptPreBinding == 0,
                "the accept pre-adopt stop did not close the raw descriptor exactly once")
            stops++
            println("[net] handoff pre-adopt side=accept stop=${witnessKindName(acceptPreKind)} " +
                "raw=${acceptPreRaw} binding=${acceptPreBinding} peer-eof=1")

            /* 3b. And the same adopted-before-commit arbitration, under a deadline. */
            let (acceptAdoptedKind, acceptAdoptedRaw, acceptAdoptedBinding) =
                witnessHandOffStop(net, loop, WitnessAcceptSide, adopted, true, clock)
            disarmHandOffStagesForQualification()
            require(acceptAdoptedRaw == 0 && acceptAdoptedBinding == 1,
                "the accept adopted-before-commit deadline did not abort exactly one binding")
            stops++
            println("[net] handoff adopted-before-commit side=accept " +
                "stop=${witnessKindName(acceptAdoptedKind)} raw=${acceptAdoptedRaw} " +
                "binding=${acceptAdoptedBinding} peer-eof=1")

            /* 3c. The accept binding under a token: same owner, other class. */
            let (acceptTokenKind, acceptTokenRaw, acceptTokenBinding) =
                witnessHandOffStop(net, loop, WitnessAcceptSide, adopted, false, clock)
            disarmHandOffStagesForQualification()
            require(acceptTokenKind == IOErrorKind.Cancelled && acceptTokenRaw == 0 &&
                acceptTokenBinding == 1,
                "the accept adopted-before-commit token did not abort exactly one binding")
            stops++
            println("[net] handoff adopted-before-commit side=accept " +
                "stop=${witnessKindName(acceptTokenKind)} raw=${acceptTokenRaw} " +
                "binding=${acceptTokenBinding} peer-eof=1")

            /* 4. A committed publication is not cancellable and stays duplex. */
            witnessCommitted(net, loop, WitnessConnectSide)
            disarmHandOffStagesForQualification()
            witnessCommitted(net, loop, WitnessAcceptSide)
            disarmHandOffStagesForQualification()

            /* 5. Every stopped hand-off returned its slot and its descriptor. */
            witnessReuse(net, loop)
            let (totalRaw, totalBinding) = handOffAbandonsForQualification()
            let rawClosed = totalRaw - baseRaw
            let bindingsAborted = totalBinding - baseBinding
            require(rawClosed == 3 && bindingsAborted == 3,
                "the hand-off owners released ${rawClosed} raw and ${bindingsAborted} adopted " +
                "descriptors, not three of each")
            println("[net] delivery-witness stops=${stops} raw=${rawClosed} binding=${bindingsAborted} " +
                "committed=2 reuse=admitted peer-eof=${stops}")
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

/* The reactor has decided, but the managed dispatcher is parked before
 * completing the acquisition. The peer uses a separate dispatcher. */
private func witnessSealedStop(subject: LinuxNetworkEngine, peerNet: LinuxNetworkEngine,
    listener: TcpListener, connectSide: Bool, stage: Int32, clock: ManualClock): Unit {
    let source = CancellationSource()
    let byDeadline = stage == handOffDetachedBeforeDecisionForQualification()
    let window = if (byDeadline) { "detached-before-decision" } else { "sealed-before-detach" }
    let side = if (connectSide) { "connect" } else { "accept" }
    let options = if (byDeadline) {
        IOOptions(deadline: Some(clock.now() + Duration.millisecond * 500))
    } else {
        IOOptions(token: source.token)
    }
    let (raw, binding) = handOffAbandonsForQualification()
    if (connectSide) { armConnectHandOffForQualification(stage) }
    else { armAcceptHandOffForQualification(stage) }
    try {
        let stopped = spawnScoped {
            witnessStopKind({ =>
                if (connectSide) { subject.connect(listener.localAddress, options: options) }
                else { listener.accept(options: options) }
            })
        }
        let peer = if (connectSide) { listener.accept(options: IOOptions()) }
            else { peerNet.connect(listener.localAddress, options: IOOptions()) }
        try {
            if (connectSide) { awaitConnectHandOffForQualification(stage) }
            else { awaitAcceptHandOffForQualification(stage) }
            if (byDeadline) { clock.advance() } else { source.cancel() }
            if (connectSide) { releaseConnectHandOffForQualification(stage) }
            else { releaseAcceptHandOffForQualification(stage) }
            let kind = stopped.await()
            let expected = if (byDeadline) { IOErrorKind.TimedOut } else { IOErrorKind.Cancelled }
            require(kind == expected, "${window} ${side}: expected ${witnessKindName(expected)}, got ${witnessKindName(kind)}")
            let (afterRaw, afterBinding) = handOffAbandonsForQualification()
            require(afterRaw - raw == 1 && afterBinding == binding,
                "${window} ${side}: the original descriptor was not closed exactly once before adoption")
            witnessPeerEof(peer, "${window} ${side}")
            println("[net] handoff ${window} side=${side} stop=${witnessKindName(kind)} raw=1 binding=0 peer-eof=1")
        } finally { witnessClose(peer.views) }
    } finally { disarmHandOffStagesForQualification() }
}

/* Reserve a port without listen(), so the kernel refuses real connect attempts
 * while the fixture still owns the port. sockaddr_in here is Linux x86_64:
 * native AF_INET at bytes 0..1, network-order port and IPv4 address next. */
private func withRefusingPort(exercise: (IPSocketAddress) -> Unit): Unit {
    let afInet: Int32 = 2
    let streamCloexec: Int32 = 0x80001
    let fd = unsafe { socket(afInet, streamCloexec, 0) }
    require(fd >= 0, "cannot open the non-listening TCP control")
    try {
        let address = Array<Byte>(16, repeat: 0)
        address[0] = UInt8(afInet)
        address[4] = 127
        address[7] = 1
        var size: UInt32 = 16
        unsafe {
            let pinned = acquireArrayRawData(address)
            try {
                require(bind(fd, pinned.pointer, size) == 0, "cannot bind the non-listening TCP control")
                require(getsockname(fd, pinned.pointer, inout size) == 0 && size == 16,
                    "cannot read the non-listening TCP control address")
            } finally { releaseArrayRawData(pinned) }
        }
        let port = (UInt16(address[2]) << 8) | UInt16(address[3])
        require(port != 0, "the non-listening control did not bind a real TCP port")
        exercise(IPSocketAddress("127.0.0.1", port))
    } finally { unsafe { close(fd); () } }
}

private func witnessSealedFailure(net: LinuxNetworkEngine, address: IPSocketAddress, stage: Int32): Unit {
    let source = CancellationSource()
    let (raw, binding) = handOffAbandonsForQualification()
    armConnectHandOffForQualification(stage)
    try {
        let dialing = spawnScoped {
            try {
                let escaped = net.connect(address, options: IOOptions(token: source.token))
                witnessClose(escaped.views)
                throw IllegalStateException("a bound but non-listening socket accepted a TCP connection")
            } catch (error: IOException) {
                error
            }
        }
        awaitConnectHandOffForQualification(stage)
        source.cancel()
        releaseConnectHandOffForQualification(stage)
        let error = dialing.await()
        require(error.kind == IOErrorKind.Other && error.nativeStatus == 111 && error.transferred == 0,
            "stop replaced the sealed ECONNREFUSED: ${error.message}")
        let (afterRaw, afterBinding) = handOffAbandonsForQualification()
        require(afterRaw == raw && afterBinding == binding, "sealed failure invented a descriptor to abandon")
        let window = if (stage == handOffSealedBeforeDetachForQualification()) { "sealed-before-detach" }
            else { "detached-before-decision" }
        println("[net] handoff ${window} side=connect stop=ignored failure=Other(0) native=111 raw=0 binding=0")
    } finally { disarmHandOffStagesForQualification() }
}

private func witnessSealedDelivery(): Unit {
    let clock = ManualClock()
    let streams = LinuxStreamEngine(clock: clock)
    let loop = IPSocketAddress("127.0.0.1", 0)
    try {
        let outgoing = LinuxNetworkEngine(streams: streams, requestCapacity: 1)
        try {
            // One slot for the listener and one for its sole admissible acquisition.
            let incoming = LinuxNetworkEngine(streams: streams, requestCapacity: 2)
            try {
                let listener = incoming.listen(loop)
                try {
                    let sealed = handOffSealedBeforeDetachForQualification()
                    let detached = handOffDetachedBeforeDecisionForQualification()
                    for (stage in [sealed, detached]) {
                        witnessSealedStop(outgoing, incoming, listener, true, stage, clock)
                        witnessSealedStop(incoming, outgoing, listener, false, stage, clock)
                    }
                    withRefusingPort { address =>
                        witnessSealedFailure(outgoing, address, sealed)
                        witnessSealedFailure(outgoing, address, detached)
                    }
                    let pending = spawnScoped { listener.accept(options: IOOptions()) }
                    let connected = outgoing.connect(listener.localAddress, options: IOOptions())
                    try {
                        let accepted = pending.await()
                        try {
                            witnessDuplex(connected, accepted)
                            witnessClose(connected.views)
                            witnessPeerEof(accepted, "sealed-window reuse")
                        } finally { witnessClose(accepted.views) }
                    } finally { witnessClose(connected.views) }
                    println("[net] handoff seal-gap reuse=both duplex=ab/ba fin=1")
                } finally { listener.close() }
            } finally { incoming.shutdown() }
        } finally { outgoing.shutdown() }
    } finally { streams.shutdown() }
}
