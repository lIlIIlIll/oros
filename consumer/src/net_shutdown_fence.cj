/*
 * Network shutdown fences: what an acquisition and a delivered connection owe
 * when the engine stops while they are in flight.
 *
 * Both windows are driven through observation points that exist only in the
 * qualification build (`network_qualification.cj`). They park the engine's own
 * caller at a point it already reached; they never change what the engine does,
 * and no ordering fact below is inferred from elapsed time.
 *
 *   1. `linuxNetworkStagedShutdown` — a real receive is inside its own stop
 *      registration, already pinned, prepared and charged, and its caller's
 *      absolute deadline has been handed to the public clock. `shutdown` fences
 *      admission but cannot return until the unsubmitted acquisition withdraws.
 *      The caller gets `Closed`; a fresh engine can then bind the released port.
 *   2. `linuxNetworkCompletionFault` — the internal command channel is retired
 *      so the next control wake fails for real, which makes the production fault
 *      latch shut the engine-owned completion write end. The dispatcher's parked
 *      read then returns EOF without this scenario touching the reader, the live
 *      receive is decided `Closed`, and `shutdown` reports `Faulted`.
 */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.net.*
import oros.time.*
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, armStagedShutdownForQualification, awaitManagedWaitForQualification,
    awaitNetworkHintEofForQualification, awaitNetworkIdleParkForQualification,
    awaitNetworkLiveParkForQualification, awaitShutdownFencedForQualification,
    awaitStagedShutdownForQualification, breakNextCommandChannelForQualification,
    networkHintReadsForQualification, releaseStagedShutdownForQualification}
import std.net.IPSocketAddress
import std.sync.Monitor

foreign {
    func ol_test_net_udp_witness(): Int32
    func ol_test_net_bind_loopback_udp(fd: Int32, port: Int32): Int32
}

/*
 * A `Clock` that records the instant the engine really registers, so the
 * scenario can state that a deadline reached the engine before the fence
 * without restating the caller's own `IOOptions`.
 */
class FenceWakeWitness <: Clock {
    private let inner: ManualClock
    private let gate = Monitor()
    let armed = Latch()
    private var registered: Option<MonotonicInstant> = None

    init(inner: ManualClock) { this.inner = inner }

    public func now(): MonotonicInstant { inner.now() }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let token = inner.scheduleWake(at, onDue)
        synchronized(gate) { registered = Some(at) }
        armed.open()
        token
    }

    func registeredInstant(): Option<MonotonicInstant> { synchronized(gate) { registered } }
}

private func fenceSameInstant(left: MonotonicInstant, right: MonotonicInstant): Bool {
    refEq(left.domain, right.domain) && left - right <= Duration.Zero && right - left <= Duration.Zero
}

/*
 * A charged but unsubmitted acquisition must still withdraw under a fence.
 *
 * The window the qualification build opens sits after the stop sources are
 * installed, so the engine holds a real admission charge, a real endpoint pin
 * and a live deadline registration while the native reactor has no submission.
 * Shutdown must wait for withdrawal even after it has sent the last native wake.
 */
func linuxNetworkStagedShutdown(): Unit {
    let manual = ManualClock()
    let witness = FenceWakeWitness(manual)
    let streams = LinuxStreamEngine(clock: witness)
    let witnessFd = unsafe { ol_test_net_udp_witness() }
    try {
        require(witnessFd >= 0, "could not create independent UDP bind witness")
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 3)
        let loop = IPSocketAddress("127.0.0.1", 0)
        var reclaimed: Option<IPSocketAddress> = None
        try {
            let receiver = net.bindDatagram(loop)
            let peer = net.bindDatagram(loop)
            reclaimed = Some(receiver.localAddress)
            try {
                require(unsafe { ol_test_net_bind_loopback_udp(witnessFd, Int32(receiver.localAddress.port)) } == -98,
                    "a live UDP endpoint did not produce EADDRINUSE on an independent non-reuse socket")
                let due = manual.now() + Duration.second * 30
                let options = IOOptions(deadline: Some(due))
                let destination = Array<Byte>(2, repeat: 0x58)
                /* 0 = the fence was observed, 1 = the receive wrongly proceeded. */
                let outcome = Array<Int64>(1, repeat: -1)
                let entered = Latch()
                let done = Latch()

                awaitNetworkIdleParkForQualification()
                require(networkHintReadsForQualification() == 0, "unexpected completion hint before staging")
                armStagedShutdownForQualification()
                let staged = spawnScoped {
                    entered.open()
                    try {
                        receiver.receiveFrom(destination, options: options)
                        outcome[0] = 1
                    } catch (failure: IOException) {
                        outcome[0] = Int64(failure.kind.statusCode)
                    } finally { done.open() }
                    ()
                }
                /* Pinned, prepared, charged, deadline registered, not submitted. */
                entered.wait()
                witness.armed.wait()
                require(fenceSameInstant(witness.registeredInstant().getOrThrow(), due),
                    "the staged request did not register the caller's absolute deadline")
                awaitStagedShutdownForQualification()

                expectIO(IOErrorKind.Busy, 0, { => net.bindDatagram(loop); () })
                let returned = Latch()
                let stopped = spawnScoped {
                    try {
                        net.shutdown()
                    } finally { returned.open() }
                    ()
                }
                awaitShutdownFencedForQualification()
                /*
                 * The fence alone proves only that `ol_net_stop` returned. The
                 * claim under test is that the dispatcher parked on the engine's
                 * own monitor, with admission fenced, no undecided record and the
                 * staging debt still outstanding — so the wait cannot be an
                 * accident of a later reactor hint.
                 */
                let (fenced, undecided, staging, managedOnly) = awaitManagedWaitForQualification()
                require(fenced,
                    "the dispatcher parked on the managed monitor before the fence latched")
                require(undecided == 0,
                    "the dispatcher parked on the managed monitor with undecided records (${undecided})")
                require(staging > 0,
                    "the dispatcher parked on the managed monitor without the staging debt (${staging})")
                require(managedOnly,
                    "the dispatcher's wait was not the managed-only window")
                /*
                 * Everything native has already been published and drained: the
                 * lane produced no further bytes up to this point, and none will
                 * arrive while the dispatcher is on the monitor.
                 */
                let readsBefore = networkHintReadsForQualification()
                require(readsBefore == 1, "the reactor's final hint did not release the idle dispatcher")
                require(!returned.isOpen(),
                    "shutdown returned while an admitted request was still unsubmitted")
                releaseStagedShutdownForQualification()
                done.wait()
                /*
                 * The withdrawal notified the managed monitor and nothing else.
                 * If the dispatcher had been waiting on the completion lane, a
                 * native hint would have been needed; no byte was consumed.
                 */
                staged.await()
                returned.wait()
                stopped.await()
                require(networkHintReadsForQualification() == readsBefore,
                    "shutdown consumed another native hint after the staged grant withdrew")
                require(returned.isOpen(), "the shutdown observer did not observe its own completion")

                require(outcome[0] == Int64(IOErrorKind.Closed.statusCode),
                    "the staged request was not fenced as Closed (measured kind ${outcome[0]})")
                require(destination[0] == 0x58 && destination[1] == 0x58,
                    "the withdrawn receive touched its destination")
                /* After the fence, further acquisition is exactly Closed(0). */
                expectIO(IOErrorKind.Closed, 0, { => net.bindDatagram(loop); () })
                expectIO(IOErrorKind.Closed, 0, { => net.listen(loop); () })
                println("[net] staged-shutdown held=Busy fence=Closed withdrawn=1 destination=5858 " +
                    "next=Closed,Closed managed-wait=fenced,undecided=0,staging>0 " +
                    "hint-reads=${readsBefore}->${networkHintReadsForQualification()} wake=managed-monitor")
            } finally {
                try { peer.close() } catch (_: Exception) {}
                try { receiver.close() } catch (_: Exception) {}
            }
        } finally {
            try { net.shutdown() } catch (_: Exception) {}
        }
        require(unsafe { ol_test_net_bind_loopback_udp(witnessFd, Int32(reclaimed.getOrThrow().port)) } == 0,
            "shutdown did not release the exact UDP port that the kernel had refused on this socket")
    } finally {
        if (witnessFd >= 0) { unsafe { close(witnessFd); () } }
        streams.shutdown()
    }
    stagedStopOrder(cancelFirst: true)
    stagedStopOrder(cancelFirst: false)
    stagedClockSampleAfterShutdown()
}

private func stagedStopOrder(cancelFirst!: Bool): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 2)
        try {
            let udp = net.bindDatagram(IPSocketAddress("127.0.0.1", 0))
            let source = CancellationSource()
            let destination: Array<Byte> = [0x58, 0x59]
            armStagedShutdownForQualification()
            let expected = if (cancelFirst) { IOErrorKind.Cancelled } else { IOErrorKind.Closed }
            let receive = spawnScoped {
                expectIO(expected, 0, { => udp.receiveFrom(destination, options: IOOptions(token: source.token)); () })
            }
            awaitStagedShutdownForQualification()
            let shutdown = try {
                if (cancelFirst) { source.cancel() }
                let pending = spawnScoped { net.shutdown() }
                awaitShutdownFencedForQualification()
                if (!cancelFirst) { source.cancel() }
                pending
            } finally { releaseStagedShutdownForQualification() }
            receive.await()
            shutdown.await()
            require(destination[0] == 0x58 && destination[1] == 0x59,
                "neither pre-submit winner can write the receive buffer")
            let prior = if (cancelFirst) { "cancel-then-fence=Cancelled" } else { "fence-then-cancel=Closed" }
            println("[net] staged-stop-order ${prior}(0) destination=5859 shutdown=joined")
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

/* The public clock can return an elapsed deadline before a delayed wake
 * runs. Only the staged acquisition's final sample is held here. */
private class DelayedFenceClock <: Clock {
    private let clock = ManualClock()
    private var owner: ?Thread = None
    private var late: ?MonotonicInstant = None
    private var published: ?MonotonicInstant = None
    private let gate = Monitor()
    let sampling = Latch()
    let proceed = Latch()

    func useFromAcquisition(): Unit { synchronized(gate) { owner = Some(Thread.currentThread) } }
    func delaySample(until: MonotonicInstant): Unit { synchronized(gate) { late = Some(until) } }

    public func now(): MonotonicInstant {
        let captured: ?MonotonicInstant = synchronized(gate) {
            if (let Some(reader) <- owner && reader.id == Thread.currentThread.id) {
                let delayed = late
                late = None
                delayed
            } else { None<MonotonicInstant> }
        }
        if (let Some(after) <- captured) {
            sampling.open()
            proceed.wait()
            synchronized(gate) { published = Some(after) }
            return after
        }
        synchronized(gate) { published ?? clock.now() }
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken { clock.scheduleWake(at, onDue) }
}

private func stagedClockSampleAfterShutdown(): Unit {
    let clock = DelayedFenceClock()
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 2)
        try {
            let udp = net.bindDatagram(IPSocketAddress("127.0.0.1", 0))
            let destination: Array<Byte> = [0x58, 0x59]
            let deadline = clock.now() + Duration.second
            armStagedShutdownForQualification()
            let receive = spawnScoped {
                clock.useFromAcquisition()
                expectIO(IOErrorKind.Closed, 0, { =>
                    udp.receiveFrom(destination, options: IOOptions(deadline: Some(deadline))); ()
                })
            }
            awaitStagedShutdownForQualification()
            clock.delaySample(deadline + Duration.second)
            releaseStagedShutdownForQualification()
            clock.sampling.wait()
            let shutdown = spawnScoped { net.shutdown() }
            try { awaitShutdownFencedForQualification() } finally { clock.proceed.open() }
            receive.await()
            shutdown.await()
            require(destination[0] == 0x58 && destination[1] == 0x59,
                "a deadline observed after shutdown cannot consume a real datagram")
            println("[net] staged-stop-order fence-then-sampled-expiry=Closed(0) destination=5859 shutdown=joined")
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

/*
 * A real completion-channel death must decide live work and be reported.
 *
 * The lane is retired through the internal command channel: its write direction
 * is gone, so the next control wake (`shutdown` itself) fails for real and the
 * production fault latch runs. That latch is what shuts the engine-owned
 * completion write end, so the dispatcher's parked read returns EOF without this
 * scenario touching the reader.
 */
func linuxNetworkCompletionFault(): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 4)
        try {
            let loop = IPSocketAddress("127.0.0.1", 0)
            let receiver = net.bindDatagram(loop)
            let destination = Array<Byte>(2, repeat: 0x58)
            /* -1 = never decided, 1 = proceeded, otherwise the measured kind. */
            let outcome = Array<Int64>(1, repeat: -1)
            let entered = Latch()
            let done = Latch()

            let live = spawnScoped {
                entered.open()
                try {
                    receiver.receiveFrom(destination, options: IOOptions())
                    outcome[0] = 1
                } catch (failure: IOException) {
                    outcome[0] = Int64(failure.kind.statusCode)
                } finally { done.open() }
                ()
            }
            entered.wait()
            /*
             * The dispatcher is parked on the borrowed completion lane with a
             * live receive the reactor has not decided. Retiring the internal
             * command lane makes the next control wake fail for real.
             */
            awaitNetworkLiveParkForQualification()
            breakNextCommandChannelForQualification()
            let stopped = spawnScoped {
                net.shutdown()
                ()
            }
            awaitNetworkHintEofForQualification()
            done.wait()
            live.await()
            var fault: ?Exception = None
            try {
                stopped.await()
            } catch (failure: Exception) {
                fault = Some(failure)
            }
            let io = match (fault) {
                case Some(failure: IOException) => failure
                case Some(_) =>
                    throw IllegalStateException("the channel fault was not reported as an IOException")
                case None =>
                    throw IllegalStateException("a broken completion channel was reported as a clean stop")
            }
            require(io.kind == IOErrorKind.Faulted && io.transferred == 0 && io.nativeStatus == LinuxEpipe,
                "completion channel fault changed: ${io.kind}/${io.transferred}/${io.nativeStatus}")
            require(outcome[0] == Int64(IOErrorKind.Closed.statusCode),
                "the live receive was not decided as Closed (measured kind ${outcome[0]})")
            require(destination[0] == 0x58 && destination[1] == 0x58,
                "the faulted receive touched its destination")
            println("[net] completion-fault reader-EOF=1 receive=Closed sentinel=5858 shutdown=Faulted " +
                "native=${io.nativeStatus}")
            receiver.close()
        } finally {
            try { net.shutdown() } catch (_: Exception) {}
        }
    } finally { streams.shutdown() }
}
