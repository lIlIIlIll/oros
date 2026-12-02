/*
 * Managed network cleanup ownership, through public entry points only.
 *
 * `unsubscribe` and `cancelWake` are public, caller-supplied callbacks, so a
 * clock or token that throws is a legal input. Three facts must hold then:
 *
 *   1. When the acquisition itself succeeded, the cleanup fault is the caller's
 *      error — but the adopted binding must not escape: it is aborted, and the
 *      peer of that real connection observes a real EOF.
 *   2. When an earlier acquisition failure already exists, that original error
 *      keeps precedence and the cleanup fault never replaces it.
 *   3. Either way the grant's lease is really retired: the same task scope can
 *      exit, and a successor acquisition still delivers a real descriptor.
 *
 * A fourth window is the re-entrant one: a cleanup callback that synchronously
 * closes its own UDP endpoint must return (so the endpoint pin cannot be held
 * across the callback) while an admission probe inside that same callback is
 * still refused `Busy` (so the credit and scope registration still are held).
 *
 * Deadline registration is the ordering witness in every window: the engine
 * calls `scheduleWake` only after the request was pinned, prepared, charged and
 * its stop sources installed. The wrapper cancels the real handle first, so no
 * alarm is ever left behind.
 */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.net.*
import oros.time.*
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxDatagramSocket, LinuxNetworkEngine}
import std.net.IPSocketAddress
import std.sync.Monitor

/* A cleanup callback the clock runs when its wake handle is cancelled. */
private class CleanupAction {
    private let body: () -> Unit

    init(body: () -> Unit) {
        this.body = body
    }

    func run(): Unit { body() }
}

/*
 * A clock whose wake handles keep the real registration.
 *
 * `scheduleWake` runs inside an acquisition after the request is live, so
 * `armed` is an ordering fact. `cancelWake` cancels the real handle **before**
 * running the caller-supplied action: a throwing action must not leave a
 * scheduled alarm that could wake the request later.
 */
private class CleanupClock <: Clock {
    private let inner = ManualClock()
    private let gate = Monitor()
    private let action: Option<CleanupAction>
    let armed = Latch()
    private var cancelled: Int64 = 0
    private var thrown: Int64 = 0
    private var observed: Int64 = 0

    init(action!: Option<CleanupAction> = None) {
        this.action = action
    }

    public func now(): MonotonicInstant { inner.now() }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let token = inner.scheduleWake(at, onDue)
        armed.open()
        CleanupWake(this, token)
    }

    func noteCancelled() {
        synchronized(gate) {
            cancelled++
            if (action.isSome()) { observed++ }
        }
    }

    func runAction(): Unit {
        synchronized(gate) { thrown++ }
        match (action) {
            case Some(caller) => caller.run()
            case None => ()
        }
    }

    func cancelledCount(): Int64 { synchronized(gate) { cancelled } }
    func observedCount(): Int64 { synchronized(gate) { observed } }
    func thrownCount(): Int64 { synchronized(gate) { thrown } }
}

private class CleanupWake <: WakeToken {
    private let clock: CleanupClock
    private let real: WakeToken

    init(clock: CleanupClock, real: WakeToken) {
        this.clock = clock
        this.real = real
    }

    public func cancelWake(): Unit {
        real.cancelWake()
        clock.noteCancelled()
        clock.runAction()
    }
}

private func cleanupClose(views: StreamViews): Unit {
    if (!views.direct.isClosed()) { spawnScoped { views.direct.close() }.await() }
}

/*
 * A successful acquisition whose cleanup callback faults.
 *
 * The client's connect really reaches the kernel, takes a descriptor and adopts
 * it; its deadline is then cancelled by a callback that throws. The caller sees
 * that fault, the adopted binding is aborted so the accepting peer reads a real
 * EOF, and a successor acquisition still delivers a working descriptor.
 */
private func cleanupAfterSuccess(loop: IPSocketAddress): Int64 {
    let failure = IllegalStateException("caller cancelWake refusal")
    let clock = CleanupClock(action: Some(CleanupAction({ => throw failure })))
    let streams = LinuxStreamEngine(clock: clock)
    var observations: Int64 = 0
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 4)
        try {
            let listener = net.listen(loop)
            try {
                let accepting = spawnScoped { listener.accept(options: IOOptions()) }
                var delivered = false
                var sawCleanup = false
                try {
                    net.connect(listener.localAddress,
                        options: IOOptions(deadline: Some(clock.now() + Duration.hour)))
                    delivered = true
                } catch (error: Exception) {
                    sawCleanup = refEq(error, failure)
                }
                let incoming = accepting.await()
                try {
                    require(!delivered, "a connection whose cleanup faulted was still published")
                    require(sawCleanup, "the cleanup fault did not reach the caller as its own error")
                    require(clock.thrownCount() == 1, "the cleanup callback did not run exactly once")
                    require(clock.cancelledCount() == 1 && clock.observedCount() == 1,
                        "the real wake handle was not cancelled exactly once")
                    let probe = Array<Byte>(1, repeat: 0x58)
                    require(incoming.views.direct.reader.getOrThrow().read(probe, options: IOOptions()) == 0,
                        "the adopted-but-unpublished descriptor was not closed")
                    observations = 1
                } finally {
                    cleanupClose(incoming.views)
                }
            } finally {
                listener.close()
            }
            /* No deadline on the successor: the throwing callback belongs to
             * the window under test, not to the recovery path. */
            let successor = net.listen(loop)
            let accepting = spawnScoped { successor.accept(options: IOOptions()) }
            let outgoing = net.connect(successor.localAddress, options: IOOptions())
            let incoming = accepting.await()
            try {
                let received = Array<Byte>(2, repeat: 0)
                require(outgoing.views.direct.writer.getOrThrow().write(ByteView("ok"), options: IOOptions()) == 2 &&
                    incoming.views.direct.reader.getOrThrow().read(received, options: IOOptions()) == 2 &&
                    received[0] == 0x6f && received[1] == 0x6b,
                    "the successor acquisition did not deliver a working descriptor")
                observations += 1
            } finally {
                cleanupClose(incoming.views)
                cleanupClose(outgoing.views)
                successor.close()
            }
        } finally {
            net.shutdown()
        }
    } finally {
        streams.shutdown()
    }
    observations
}

/*
 * An earlier acquisition failure plus a cleanup fault.
 *
 * The accept carries an explicit deadline, so its wake registration is real and
 * its cancellation runs the throwing callback. Closing the listener is the
 * original failure; the caller must still see exactly `Closed(0)`, and the
 * cleanup must have run and thrown without replacing it.
 */
private func cleanupAfterFailure(loop: IPSocketAddress): Int64 {
    let failure = IllegalStateException("release cancelWake refusal")
    let clock = CleanupClock(action: Some(CleanupAction({ => throw failure })))
    let streams = LinuxStreamEngine(clock: clock)
    var observations: Int64 = 0
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 4)
        try {
            let listener = net.listen(loop)
            let outcome = Array<Int64>(1, repeat: 0)
            let accepting = spawnScoped { =>
                try {
                    let connection = listener.accept(
                        options: IOOptions(deadline: Some(clock.now() + Duration.hour)))
                    cleanupClose(connection.views)
                    outcome[0] = 3
                } catch (error: IOException) {
                    outcome[0] = if (error.kind == IOErrorKind.Closed && error.transferred == 0) { 1 } else { 0 }
                } catch (_: Exception) {
                    /* The cleanup's own error must not arrive here. */
                    outcome[0] = 0
                }
            }
            clock.armed.wait()
            listener.close()
            accepting.await()
            require(outcome[0] == 1, "a cleanup fault replaced the original Closed(0) acquisition failure")
            require(clock.thrownCount() == 1, "the cleanup callback did not run exactly once")
            require(clock.cancelledCount() == 1 && clock.observedCount() == 1,
                "the real wake handle was not cancelled exactly once")
            observations = 1
            let successor = net.listen(loop)
            let again = spawnScoped { successor.accept(options: IOOptions()) }
            let outgoing = net.connect(successor.localAddress, options: IOOptions())
            let incoming = again.await()
            try {
                let tm = Array<Byte>(1, repeat: 0)
                require(outgoing.views.direct.writer.getOrThrow().write(ByteView("z"), options: IOOptions()) == 1 &&
                    incoming.views.direct.reader.getOrThrow().read(tm, options: IOOptions()) == 1 && tm[0] == 0x7a,
                    "capacity was lost after a cleanup fault on a failed acquisition")
                observations += 1
            } finally {
                cleanupClose(incoming.views)
                cleanupClose(outgoing.views)
                successor.close()
            }
        } finally {
            net.shutdown()
        }
    } finally {
        streams.shutdown()
    }
    observations
}

/*
 * The re-entrant window: a cleanup callback that closes its own UDP endpoint.
 *
 * `pending` is staged with a registered deadline and `other` is registered too,
 * so the endpoint lane is full and the receive owns the last admission slot.
 * The callback then closes `pending` synchronously and, while still inside that
 * callback, probes one more `bindDatagram` on the same engine.
 */
private class ReentrantClose {
    private let net: LinuxNetworkEngine
    private let pending: LinuxDatagramSocket
    private let loop: IPSocketAddress
    /*
     * 0 = the pre-close bind was refused,
     * 1 = `pending.close()` returned from inside the callback,
     * 2 = the replacement bind after that close was admitted,
     * 3 = the following bind was refused again (capacity really is three).
     */
    let witness = Array<Int64>(4, repeat: 0)
    var replacement: Option<LinuxDatagramSocket> = None

    init(net: LinuxNetworkEngine, pending: LinuxDatagramSocket, loop: IPSocketAddress) {
        this.net = net
        this.pending = pending
        this.loop = loop
    }

    func run(): Unit {
        /* Two endpoints plus this grant's still-charged admission credit fill
         * the engine, so a fourth charge is refused right here. */
        try {
            net.bindDatagram(loop).close()
            witness[0] = 3
        } catch (error: IOException) {
            witness[0] = if (error.kind == IOErrorKind.Busy) { 1 } else { 0 }
        }
        /* A synchronous owner close from inside the callback: it can only
         * return if the retired record's endpoint pin is already back, and the
         * credit above stayed charged, so the two counters are independent. */
        pending.close()
        witness[1] = 1
        /* One endpoint went away, so exactly one replacement is admitted and
         * held; the next one is refused again. */
        try {
            let next = net.bindDatagram(loop)
            replacement = Some(next)
            witness[2] = 1
        } catch (_: IOException) {
            witness[2] = 0
        }
        try {
            net.bindDatagram(loop).close()
            witness[3] = 3
        } catch (error: IOException) {
            witness[3] = if (error.kind == IOErrorKind.Busy) { 1 } else { 0 }
        }
    }

    func closeReplacement(): Unit {
        match (replacement) {
            case Some(socket) => socket.close()
            case None => ()
        }
        replacement = None
    }
}

private func cleanupReentrantClose(loop: IPSocketAddress): Int64 {
    let gate = Monitor()
    let target = Array<Option<ReentrantClose>>(1, repeat: None)
    let clock = CleanupClock(action: Some(CleanupAction({ => synchronized(gate) {
        if (let Some(owner) <- target[0]) { owner.run() }
    } })))
    let streams = LinuxStreamEngine(clock: clock)
    var observations: Int64 = 0
    try {
        /*
         * Exactly enough for the two endpoints plus one admitted receive, so
         * the in-callback trace is arithmetically forced: while this grant's
         * credit is charged a fourth bind is `Busy`; once `pending` closes one
         * replacement is admitted and held; the next bind is `Busy` again; and
         * after the callback returns the credit comes back and one more bind
         * succeeds. A larger engine would make the first refusal unfounded.
         */
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 3)
        try {
            let pending = net.bindDatagram(loop)
            let other = net.bindDatagram(loop)
            let stop = CancellationSource()
            let destination = Array<Byte>(4, repeat: 0x58)
            let owner = ReentrantClose(net, pending, loop)
            synchronized(gate) { target[0] = Some(owner) }
            let outcome = Array<Int64>(1, repeat: 0)
            let receiving = spawnScoped { =>
                try {
                    pending.receiveFrom(destination,
                        options: IOOptions(token: stop.token, deadline: Some(clock.now() + Duration.hour)))
                } catch (error: IOException) {
                    outcome[0] = if (error.kind == IOErrorKind.Cancelled && error.transferred == 0) { 1 } else { 0 }
                }
                ()
            }
            clock.armed.wait()
            /* The staged receive owns the last slot now; only then stop it. */
            stop.cancel()
            receiving.await()
            require(outcome[0] == 1, "the stopped receive did not report its own stop class")
            require(owner.witness[0] == 1,
                "the in-callback bind was admitted while the admission credit was still charged")
            require(owner.witness[1] == 1, "the re-entrant close never returned from the cleanup callback")
            require(owner.witness[2] == 1,
                "the endpoint freed by the re-entrant close was not reusable inside the callback")
            require(owner.witness[3] == 1,
                "the capacity after that replacement was larger or smaller than the configured three")
            require(clock.thrownCount() == 1 && clock.cancelledCount() == 1,
                "the re-entrant cleanup ran more or less than once")
            observations = 1

            /* After the callback the credit is back: one more bind is admitted,
             * and it moves real bytes against the surviving endpoint. The
             * in-callback replacement is released first, because this engine is
             * sized for exactly the two original endpoints plus one request. */
            owner.closeReplacement()
            let payload: Array<Byte> = [0x72]
            let received = Array<Byte>(1, repeat: 0x58)
            let successor = net.bindDatagram(loop)
            try {
                require(successor.localAddress != IPSocketAddress("127.0.0.1", 0),
                    "the admission credit was not returned after the cleanup callback")
                successor.sendTo(successor.localAddress, ByteView(payload), options: IOOptions())
                let first = successor.receiveFrom(received, options: IOOptions())
                require(first.transferred == 1 && received[0] == 0x72,
                    "the successor endpoint did not move real bytes")
                other.sendTo(successor.localAddress, ByteView(payload), options: IOOptions())
                require(successor.receiveFrom(received, options: IOOptions()).transferred == 1,
                    "the surviving endpoint could not move bytes after the re-entrant close")
            } finally {
                successor.close()
            }
            other.close()
            observations += 1
        } finally {
            net.shutdown()
        }
    } finally {
        streams.shutdown()
    }
    observations
}

func netCleanup(): Unit {
    spawnScoped { => cleanupRun() }.await()
}

private func cleanupRun(): Unit {
    let loop = IPSocketAddress("127.0.0.1", 0)
    let afterSuccess = cleanupAfterSuccess(loop)
    let afterFailure = cleanupAfterFailure(loop)
    let reentrant = cleanupReentrantClose(loop)
    require(afterSuccess == 2 && afterFailure == 2 && reentrant == 2,
        "a cleanup window did not observe both facts it exists to prove")
    println("[net] cleanup success-fault=not-delivered peer-eof=0 failure-fault=Closed(0)-kept " +
        "reentrant-close=returned lease=held-in-callback successor=delivered scope=exited")
}
