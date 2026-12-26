/*
 * Public network guarantees exercised through `oros.net` and `oros_linux.net`.
 * Qualification observations only establish the live-operation boundaries.
 *
 * Two acquisition windows plus the delivery window, each on real loopback
 * endpoints:
 *
 *   1. `linuxNetworkClockBudget` — one budget domain. Only the stream engine
 *      chooses the clock; the network engine, its endpoints and every delivered
 *      connection must read that same domain. A deadline from an unrelated
 *      domain is an argument error that registers no wake at all, an admitted
 *      receive registers exactly the caller's absolute instant, and it expires
 *      only when that clock advances, leaving the destination and the successor
 *      datagram alone.
 *   2. `linuxNetworkCloseContended` — two concurrent `close` callers while an
 *      original `accept` is provably live. Liveness is not a delay and not a
 *      poll: the accept's own deadline registration runs inside the acquisition
 *      after the request was pinned, prepared and charged, so when the witness
 *      is armed the request is live and the engine is full. Both charges must
 *      come back. This public scenario does not determine the scheduling of
 *      the close calls; `linuxNetworkStagedClose` proves their overlap.
 *   3. `linuxNetworkShutdownDelivery` — connections delivered to the stream lane
 *      before `shutdown` stay usable in both directions afterwards, report the
 *      peer's EOF, and fail as `Closed(0)` after their own close.
 *
 * No assertion is based on elapsed wall time. The only bounded wait is `Latch`,
 * which turns a stall into a named failure instead of a hang.
 */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.*
import oros.io.*
import oros.net.*
import oros.time.*
import oros_linux.LinuxStreamEngine
import oros_linux.net.*
import std.net.IPSocketAddress
import std.sync.Monitor

/*
 * A `Clock` that observes the instant the engine really registers.
 *
 * `scheduleWake` is called from inside an acquisition, after the request has
 * been pinned, prepared and charged and its stop sources are installed. Opening
 * the latch there is therefore an ordering witness, not a sample: when it is
 * open, the deadline belongs to a live request and the admission budget is
 * already spent. The recorded instant is the one the engine passed in, so a
 * later comparison is against the engine's own value rather than a restatement
 * of the caller's `IOOptions`.
 */
class NetWakeWitness <: Clock {
    private let inner: ManualClock
    private let resume: Option<Latch>
    private let gate = Monitor()
    let armed = Latch()
    private var registered: Option<MonotonicInstant> = None

    init(inner: ManualClock, resume!: Option<Latch> = None) {
        this.inner = inner
        this.resume = resume
    }

    public func now(): MonotonicInstant { inner.now() }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        /* The alarm exists before the latch opens, so a test that advances the
         * clock after observing `armed` cannot outrun its own registration. */
        let token = inner.scheduleWake(at, onDue)
        synchronized(gate) { registered = Some(at) }
        armed.open()
        if (let Some(latch) <- resume) { latch.wait() }
        token
    }

    func registeredInstant(): Option<MonotonicInstant> { synchronized(gate) { registered } }
}

/*
 * Sharing a domain, not sharing a pointer.
 *
 * `Clock` is an interface, so the only meaningful identity is the domain token
 * carried by the instants it produces. `ManualClock` advances nothing else, so a
 * layer that quietly used `SystemClock` cannot answer with this domain.
 */
private func sameDomain(left: Clock, right: Clock): Bool { refEq(left.now().domain, right.now().domain) }

private func requireSharedDomain(clock: ManualClock, other: Clock, label: String): Unit {
    require(sameDomain(clock, other), "${label}: a foreign clock domain replaced the stream engine's")
}

/* The measured stop kind, named for the log line rather than the assertion. */
private func stopKindName(kind: Int64): String {
    if (kind == Int64(IOErrorKind.Closed.statusCode)) { return "Closed" }
    if (kind == Int64(IOErrorKind.Cancelled.statusCode)) { return "Cancelled" }
    if (kind == Int64(IOErrorKind.TimedOut.statusCode)) { return "TimedOut" }
    if (kind == 2) { return "Delivered" }
    "Measured(${kind})"
}

/* Two same-domain subtractions that are both non-positive mean equality. */
private func sameInstant(left: MonotonicInstant, right: MonotonicInstant): Bool {
    refEq(left.domain, right.domain) && left - right <= Duration.Zero && right - left <= Duration.Zero
}

/*
 * One clock for admission and for the streams it delivers.
 *
 * The network engine is built from the stream engine alone, which is the
 * guarantee under test: the stream engine's clock is the one budget domain.
 * Everything below then fails if any layer keeps a private time source.
 */
func linuxNetworkClockBudget(): Unit {
    let manual = ManualClock()
    let witness = NetWakeWitness(manual)
    let streams = LinuxStreamEngine(clock: witness)
    try {
        /* Two endpoints plus the in-flight receive exactly fill the engine. */
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 3)
        try {
            let loop = IPSocketAddress("127.0.0.1", 0)
            requireSharedDomain(manual, streams.clock, "stream engine")
            requireSharedDomain(manual, net.clock, "network engine")
            spawnScoped {
                let receiver = net.bindDatagram(loop)
                let peer = net.bindDatagram(loop)
                try {
                    requireSharedDomain(manual, receiver.clock, "datagram endpoint")
                    requireSharedDomain(manual, peer.clock, "second datagram endpoint")
                    require(receiver.localAddress != IPSocketAddress("127.0.0.1", 0) &&
                        peer.localAddress != IPSocketAddress("127.0.0.1", 0),
                        "a datagram endpoint did not report its kernel-assigned port")

                    /*
                     * A foreign domain is an argument error, and it must not
                     * stage anything: an acquisition that had been admitted
                     * would have registered a wake before it could be stopped.
                     */
                    let alien = ManualClock()
                    let alienOptions = IOOptions(deadline: Some(alien.now() + Duration.second))
                    expectIllegalArgument({ =>
                        receiver.receiveFrom(Array<Byte>(2, repeat: 0x58), options: alienOptions)
                        ()
                    }, "foreign clock deadline")
                    require(witness.registeredInstant().isNone(),
                        "a rejected foreign deadline still registered a wake")

                    /* An admitted receive, stopped by the one shared clock. */
                    let due = manual.now() + Duration.second * 6
                    let options = IOOptions(deadline: Some(due))
                    let destination = Array<Byte>(2, repeat: 0x58)
                    let decided = Latch()
                    armSubmittedReturnParkForQualification()
                    let waiting = spawnScoped {
                        try {
                            expectIO(IOErrorKind.TimedOut, 0, { =>
                                receiver.receiveFrom(destination, options: options)
                                ()
                            })
                        } finally { decided.open() }
                        ()
                    }
                    try {
                        /* This acquisition is live in the native queue, not
                         * just staged at its clock registration. */
                        awaitSubmittedReturnParkForQualification()
                    } finally { releaseSubmittedReturnParkForQualification() }
                    expectIO(IOErrorKind.Busy, 0, { => net.bindDatagram(loop); () })
                    let registered = witness.registeredInstant().getOrThrow()
                    require(sameInstant(registered, due),
                        "the engine registered a different absolute instant than the caller's deadline")
                    require(!decided.isOpen(), "the deadline was decided before its clock advanced")
                    manual.advance()
                    require(!decided.isOpen(), "the deadline was decided at the halfway instant")
                    manual.advance()
                    decided.wait()
                    waiting.await()
                    require(destination[0] == 0x58 && destination[1] == 0x58,
                        "the timed-out receive touched its destination")

                    /*
                     * The stop consumed no datagram: the successor arrives with
                     * its own length and its own source.
                     */
                    peer.sendTo(receiver.localAddress, ByteView("kl"), options: IOOptions())
                    let next = receiver.receiveFrom(destination, options: IOOptions())
                    require(next.transferred == 2 && next.datagramBytes == 2 && !next.truncated &&
                        next.source == peer.localAddress && destination[0] == 0x6b && destination[1] == 0x6c,
                        "the successor datagram was consumed, merged or mislabelled")
                    println("[net] clock shared=streams foreign=refused registered=exact expired=TimedOut(0) " +
                        "sentinel=5858 next=kl/2 source=exact")
                } finally { peer.close() }
                receiver.close()
            }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

/*
 * Two `close` callers racing one live original `accept`.
 *
 * The accept carries a deadline that is never advanced, so its only reachable
 * stop source is the close itself. The deadline's registration is the liveness
 * witness: it happens inside the acquisition after pin, preparation and charge,
 * so arming it proves the request is in flight and the two-slot engine is full.
 * One `Busy` probe then states the same fact through the public admission path.
 *
 * That the accept may only end as `Closed` is the contract: no cancellation
 * token is installed, and an unadvanced deadline cannot expire.
 */
func linuxNetworkCloseContended(): Unit {
    let clock = ManualClock()
    let witness = NetWakeWitness(clock)
    let streams = LinuxStreamEngine(clock: witness)
    try {
        /*
         * One listener plus one in-flight accept exactly fill the engine. The
         * engine takes its deadline domain from the stream engine, so the
         * accept's registration below is the only clock this window needs.
         */
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 2)
        try {
            let loop = IPSocketAddress("127.0.0.1", 0)
            spawnScoped {
                let listener = net.listen(loop)
                /* Never advanced: the close decides, nothing else. */
                let due = clock.now() + Duration.second * 60
                let options = IOOptions(deadline: Some(due))
                let decided = Latch()
                /* The measured stop class; 2 would be an impossible delivery. */
                let outcome = Array<Int64>(1, repeat: -1)
                let accepting = spawnScoped {
                    try {
                        listener.accept(options: options)
                        outcome[0] = 2
                    } catch (failure: IOException) {
                        require(failure.transferred == 0, "a stopped accept reported transferred bytes")
                        outcome[0] = Int64(failure.kind.statusCode)
                    } finally { decided.open() }
                    ()
                }
                witness.armed.wait()
                expectIO(IOErrorKind.Busy, 0, { => net.listen(loop); () })
                let registered = witness.registeredInstant().getOrThrow()
                require(sameInstant(registered, due),
                    "the accept registered a different absolute instant than the caller's deadline")
                require(!decided.isOpen(), "the accept returned before any closer ran")

                /* Two independent closers, joined through latches so a stall is
                 * a named failure instead of a hang. */
                let firstClosed = Latch()
                let secondClosed = Latch()
                let first = spawnScoped { try { listener.close() } finally { firstClosed.open() } }
                let second = spawnScoped { try { listener.close() } finally { secondClosed.open() } }
                firstClosed.wait()
                secondClosed.wait()
                first.await()
                second.await()
                decided.wait()
                accepting.await()
                require(outcome[0] == Int64(IOErrorKind.Closed.statusCode),
                    "the accept was not decided as Closed (measured kind ${outcome[0]})")
                /* Close remains idempotent after both callers have returned. */
                listener.close()
                expectIO(IOErrorKind.Closed, 0, { => listener.accept(options: IOOptions()); () })

                /*
                 * Both charges are back. No guard endpoint is kept and nothing
                 * is closed first: two real successors are admitted into the
                 * two slots the listener and its accept had held, and the third
                 * is refused, so the quota was returned exactly once each.
                 */
                let tcp = net.listen(loop)
                let udp = net.bindDatagram(loop)
                expectIO(IOErrorKind.Busy, 0, { => net.listen(loop); () })
                tcp.close()
                udp.close()
                println("[net] close-contended closers=2 live=Busy stop=${stopKindName(outcome[0])} " +
                    "transferred=0 third=returned quota=2,2+1=Busy delivery=none")
            }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

// Hold the original accept between native preparation and submit, then observe
// the native fence and a second close entering the same live-grant wait.
func linuxNetworkStagedClose(): Unit {
    let resume = Latch()
    let clock = NetWakeWitness(ManualClock(), resume: Some(resume))
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 2)
        try {
            spawnScoped {
                let address = IPSocketAddress("127.0.0.1", 0)
                let listener = net.listen(address)
                let due = clock.now() + Duration.second
                let pending = spawnScoped {
                    try {
                        listener.accept(options: IOOptions(deadline: Some(due)))
                    } catch (e: IOException) {
                        require(e.kind == IOErrorKind.Closed && e.transferred == 0 && e.nativeStatus == 125,
                            "closing the staged endpoint did not preserve Closed(0) and ECANCELED")
                        return e.nativeStatus
                    }
                    throw IllegalStateException("staged accept delivered a connection after close")
                }
                let firstReturned = Latch()
                let secondReturned = Latch()
                let (closer, follower) = try {
                    clock.armed.wait()
                    expectIO(IOErrorKind.Busy, 0, { => net.listen(address); () })
                    let fenced = Latch()
                    onNextEndpointFenceForQualification({ => fenced.open() })
                    let first = spawnScoped { try { listener.close() } finally { firstReturned.open() } }
                    fenced.wait()
                    let joined = Latch()
                    let observed = Latch()
                    onNextEndpointCloseFollowerForQualification({ => joined.open(); observed.open() })
                    let second = spawnScoped {
                        try { listener.close() } finally { secondReturned.open(); observed.open() }
                    }
                    observed.wait()
                    require(joined.isOpen() && !firstReturned.isOpen() && !secondReturned.isOpen(),
                        "a close returned while the staged accept still pinned its endpoint")
                    (first, second)
                } finally { resume.open() }
                let errno = pending.await()
                closer.await()
                follower.await()
                let tcp = net.listen(address)
                let udp = net.bindDatagram(address)
                try { expectIO(IOErrorKind.Busy, 0, { => net.listen(address); () }) }
                finally { udp.close(); tcp.close() }
                println("[net] staged-accept fenced=Closed close-pending=true submit=Closed(0) errno=${errno} reused=2")
                println("[net] close-followers live=Busy closers=2 follower=waiting both-pending=true original=Closed(0)")
            }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

/*
 * Connections delivered before `shutdown` belong to the stream lane.
 *
 * The engine shutdown fences acquisition and retires its own endpoints; the two
 * duplex connections must still move real bytes in both directions afterwards,
 * report EOF when their peer closes, and fail with `Closed(0)` once their owner
 * closes them.
 */
func linuxNetworkShutdownDelivery(): Unit {
    let clock = ManualClock()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 4)
        let loop = IPSocketAddress("127.0.0.1", 0)
        spawnScoped {
            let listener = net.listen(loop)
            let accepting = spawnScoped { listener.accept(options: IOOptions()) }
            let outgoing = net.connect(listener.localAddress, options: IOOptions())
            let incoming = accepting.await()
            var outgoingClosed = false
            var incomingClosed = false
            try {
                require(outgoing.remoteAddress == listener.localAddress &&
                    incoming.localAddress == listener.localAddress &&
                    outgoing.localAddress == incoming.remoteAddress,
                    "delivered TCP endpoints are not reciprocal kernel addresses")
                requireSharedDomain(clock, listener.clock, "listener before shutdown")
                requireSharedDomain(clock, outgoing.views.direct.clock, "connected stream before shutdown")
                requireSharedDomain(clock, incoming.views.direct.clock, "accepted stream before shutdown")
                net.shutdown()
                requireSharedDomain(clock, net.clock, "network engine after shutdown")
                requireSharedDomain(clock, outgoing.views.direct.clock, "connected stream after shutdown")
                requireSharedDomain(clock, incoming.views.direct.clock, "accepted stream after shutdown")

                /* Only acquisition is fenced by the shutdown. */
                expectIO(IOErrorKind.Closed, 0, { => net.bindDatagram(loop); () })
                expectIO(IOErrorKind.Closed, 0, { => net.listen(loop); () })
                expectIO(IOErrorKind.Closed, 0, { => net.connect(listener.localAddress, options: IOOptions()); () })

                let clientTx = outgoing.views.direct.writer.getOrThrow()
                let serverRx = incoming.views.direct.reader.getOrThrow()
                let serverTx = incoming.views.direct.writer.getOrThrow()
                let clientRx = outgoing.views.direct.reader.getOrThrow()
                let received = Array<Byte>(2, repeat: 0x58)
                writeAllDirect(clientTx, ByteView("ab"))
                readExactDirect(serverRx, received)
                require(received[0] == 0x61 && received[1] == 0x62,
                    "client to server bytes did not survive the network shutdown")
                writeAllDirect(serverTx, ByteView("cd"))
                readExactDirect(clientRx, received)
                require(received[0] == 0x63 && received[1] == 0x64,
                    "server to client bytes did not survive the network shutdown")
                spawnScoped { outgoing.views.direct.close() }.await()
                outgoingClosed = true
                require(serverRx.read(received, options: IOOptions()) == 0,
                    "the peer close was not a real EOF on the surviving connection")
                spawnScoped { incoming.views.direct.close() }.await()
                incomingClosed = true
                expectIO(IOErrorKind.Closed, 0, { => clientRx.read(received, options: IOOptions()); () })
                expectIO(IOErrorKind.Closed, 0, { => clientTx.write(ByteView("z"), options: IOOptions()); () })
                expectIO(IOErrorKind.Closed, 0, { => serverRx.read(received, options: IOOptions()); () })
                expectIO(IOErrorKind.Closed, 0, { => serverTx.write(ByteView("z"), options: IOOptions()); () })
                println("[net] shutdown-delivery admission=Closed delivered=ab/cd peer-eof=0 own-close=Closed")
                println("[net] shutdown-delivery clock=shared-before,shared-after")
            } finally {
                if (!outgoingClosed && !outgoing.views.direct.isClosed()) {
                    spawnScoped { outgoing.views.direct.abort() }.await()
                }
                if (!incomingClosed && !incoming.views.direct.isClosed()) {
                    spawnScoped { incoming.views.direct.abort() }.await()
                }
            }
        }.await()
    } finally { streams.shutdown() }
}
