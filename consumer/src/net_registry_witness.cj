/*
 * Native submission versus the managed `jobs` registry.
 *
 * The dispatcher takes a decided native record and looks its grant up in
 * `jobs`. A record that becomes ready before its caller returned must therefore
 * already find its grant there; otherwise the dispatcher witnesses a record with
 * no grant, acks and frees the handle the caller still owns, fences admission,
 * and reports a hard fault at shutdown.
 *
 * The window below is not a delay and not a poll. The qualification overlay
 * parks the submitting caller after `ol_net_submit` really returned and before
 * `acquire` hands the grant to its caller, outside the engine gate and outside
 * the observation monitor. A datagram already queued in the receiver's kernel
 * buffer makes that completion immediate, so the reactor decides it while the
 * caller is provably still inside `acquire`.
 *
 * Every count below is a delta against a baseline taken before the window is
 * armed, because the scenario's own send also produces a decided record. Both
 * counters are incremented under one lock only after the registry lookup really
 * happened, so a record observed before its association was published shows up
 * as observed without registered.
 *
 *   1. `netRegistryVisibility` — one parked receive whose record the dispatcher
 *      takes in that window: registered grows by exactly one, so it was found;
 *      the admission charge is still held by the parked caller (another endpoint
 *      is `Busy`), and only after the release does the caller receive the real
 *      byte, the charge come back, and a successor byte arrive on the same
 *      socket.
 *   2. `netRegistryStagingRefusal` — the parent's staged-close window reused: a
 *      native submission refused after its endpoint was close-requested must
 *      leave no `jobs` entry. No record ever reached the reactor (the counts do
 *      not move at all), the two-slot quota is fully reusable, and a bounded
 *      shutdown returns instead of waiting for a job no record can decide.
 *
 * A submit-then-register order changes only scenario one: the parked caller is
 * then before publication, the dispatcher's lookup misses, `registered` stays at
 * its baseline while `observed` advances, and the delta assertion fails at once
 * instead of waiting. Scenario two covers the opposite mistake, a staging
 * refusal that keeps its registration.
 */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.*
import oros.net.*
import oros.time.*
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, armSubmittedReturnParkForQualification,
    awaitNetworkRecordsObservedForQualification, awaitSubmittedReturnParkForQualification,
    onNextEndpointFenceForQualification, refusalRegistryForQualification,
    registryCountsForQualification, releaseSubmittedReturnParkForQualification}
import std.net.IPSocketAddress

/* The registry counters as one comparable string. */
private func registryCensus(beforeObserved: Int64, beforeRegistered: Int64): String {
    let (observed, registered) = registryCountsForQualification()
    "observed-delta=${observed - beforeObserved} registered-delta=${registered - beforeRegistered}"
}

/*
 * A decided datagram, reduced to what the caller can actually observe: the real
 * byte, its exact length and the kernel's reported source.
 */
private func registryByteIsExact(received: Datagram, source: IPSocketAddress, expected: Byte,
    buffer: Array<Byte>): Bool {
    if (received.transferred != 1 || received.datagramBytes != 1) { return false }
    if ((received.source == source) == false) { return false }
    buffer[0] == expected
}

/*
 * One immediately ready datagram receive, decided by the dispatcher while the
 * submitting caller has not returned yet.
 */
func netRegistryVisibility(): Unit {
    let streams = LinuxStreamEngine()
    try {
        /*
         * Two endpoints and one in-flight request fill this engine exactly, so
         * another endpoint is a real managed refusal for as long as the parked
         * caller holds its charge.
         */
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 3)
        try {
            /* Acquisition needs a registered task scope, exactly as an
             * application must provide one. */
            spawnScoped {
                let loop = IPSocketAddress("127.0.0.1", 0)
                let receiver = net.bindDatagram(loop)
                let sender = net.bindDatagram(loop)
                try {
                    /* Queued before the receive exists, so the completion is
                     * immediate and needs no timing. This send awaits its own
                     * decision, so its record is already counted when the
                     * baseline below is taken. */
                    sender.sendTo(receiver.localAddress, ByteView("a"), options: IOOptions())
                    let (observedBefore, registeredBefore) = registryCountsForQualification()

                    let buffer = Array<Byte>(1, repeat: 0x58)
                    /* 1 = the caller observed the real byte, its length and source. */
                    let consumed = Array<Int64>(1, repeat: 0)
                    let returned = Latch()
                    armSubmittedReturnParkForQualification()
                    let consumer = spawnScoped {
                        try {
                            let received = receiver.receiveFrom(buffer, options: IOOptions())
                            if (registryByteIsExact(received, sender.localAddress, 0x61, buffer)) {
                                consumed[0] = 1
                            }
                        } finally { returned.open() }
                    }
                    /*
                     * The submission really reached the reactor and this caller
                     * has not returned: the window under test. Exactly one record
                     * may be looked up in it — the receive's own — so the delta
                     * is measured against the baseline, never assumed.
                     */
                    awaitSubmittedReturnParkForQualification()
                    require(!returned.isOpen(),
                        "the submitting caller returned before the dispatcher observed its record")
                    var inWindow: Option<(Int64, Int64)> = None
                    var stalled: Option<Exception> = None
                    try {
                        inWindow = Some(awaitNetworkRecordsObservedForQualification(observedBefore + 1))
                    } catch (failure: Exception) {
                        stalled = Some(failure)
                    }
                    /* The census below is taken while the caller is still
                     * parked, so it states the window itself. */
                    if (stalled.isSome()) {
                        let census = registryCensus(observedBefore, registeredBefore)
                        releaseSubmittedReturnParkForQualification()
                        var late = "none"
                        try {
                            let settled = awaitNetworkRecordsObservedForQualification(observedBefore + 1)
                            let (lateObserved, lateRegistered) = settled
                            late = "observed-delta=${lateObserved - observedBefore} " +
                                "registered-delta=${lateRegistered - registeredBefore}"
                        } catch (_: Exception) {
                            late = "still-none"
                        }
                        throw IllegalStateException(
                            "the dispatcher did not take the decided record while the caller was " +
                            "inside acquire: the association is published after the submission " +
                            "(in-window ${census}; after-release ${late})")
                    }
                    let (observed, registered) = inWindow.getOrThrow()
                    let observedDelta = observed - observedBefore
                    let registeredDelta = registered - registeredBefore
                    /*
                     * Still parked: the admission charge is held by the caller
                     * that has not returned, so another endpoint is refused.
                     */
                    var heldCharge = false
                    try {
                        expectIO(IOErrorKind.Busy, 0, { => net.bindDatagram(loop); () })
                        heldCharge = true
                    } finally {
                        releaseSubmittedReturnParkForQualification()
                    }
                    require(heldCharge, "the parked caller did not hold its admission charge")
                    require(observedDelta == 1,
                        "the window was not one decided record (observed-delta=${observedDelta})")
                    require(registeredDelta == 1,
                        "the dispatcher's lookup did not find this record's grant: the " +
                        "association was published after the submission " +
                        "(observed-delta=${observedDelta} registered-delta=${registeredDelta})")

                    consumer.await()
                    returned.wait()
                    require(consumed[0] == 1,
                        "the in-window receive did not return exactly the one delivered byte")

                    /* The same socket owes a real successor byte. */
                    sender.sendTo(receiver.localAddress, ByteView("b"), options: IOOptions())
                    let successor = Array<Byte>(1, repeat: 0x58)
                    let next = receiver.receiveFrom(successor, options: IOOptions())
                    require(registryByteIsExact(next, sender.localAddress, 0x62, successor),
                        "the successor receive did not return exactly the one delivered byte")

                    /* The charge came back: the third slot is admitted now. */
                    let spare = net.bindDatagram(loop)
                    try {
                        expectIO(IOErrorKind.Busy, 0, { => net.bindDatagram(loop); () })
                        println("[net] registry-witness parked=1 observed-delta=${observedDelta} " +
                            "registered-delta=${registeredDelta} quota=Busy-while-parked,admitted-after " +
                            "first=a/1 successor=b/1")
                    } finally { spare.close() }
                } finally {
                    try { sender.close() } catch (_: Exception) {}
                    try { receiver.close() } catch (_: Exception) {}
                }
            }.await()
        } finally {
            /* A hard fault fenced admission above and would be reported here. */
            net.shutdown()
        }
    } finally { streams.shutdown() }
}

/*
 * A refused native submission must not leave its grant behind.
 *
 * The parent's staged-close window is reused: the accept is parked inside its
 * own deadline registration, the endpoint is close-requested (its fence is
 * observed while the closer is still waiting for this pin), and the accept then
 * reaches submission against a closing endpoint, which the native side refuses.
 */
func netRegistryStagingRefusal(): Unit {
    let manual = ManualClock()
    let resume = Latch()
    let clock = NetWakeWitness(manual, resume: Some(resume))
    let streams = LinuxStreamEngine(clock: clock)
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 2)
        let loop = IPSocketAddress("127.0.0.1", 0)
        /* No record of this engine was decided before the window. */
        let (observedBefore, registeredBefore) = registryCountsForQualification()
        let fenced = Latch()
        spawnScoped {
            let listener = net.listen(loop)
            /* 0 = kind, 1 = transferred, 2 = native errno. */
            let outcome = Array<Int64>(3, repeat: -1)
            let decided = Latch()
            onNextEndpointFenceForQualification({ => fenced.open() })
            let pending = spawnScoped {
                try {
                    listener.accept(options: IOOptions(deadline: Some(clock.now() + Duration.second)))
                    outcome[0] = 2
                } catch (failure: IOException) {
                    outcome[0] = Int64(failure.kind.statusCode)
                    outcome[1] = failure.transferred
                    outcome[2] = Int64(failure.nativeStatus)
                } finally { decided.open() }
                ()
            }
            /* Pinned, prepared, charged and inside the stop registration. */
            clock.armed.wait()
            let closed = Latch()
            let closer = spawnScoped { try { listener.close() } finally { closed.open() } }
            try {
                fenced.wait()
                require(!closed.isOpen(),
                    "the endpoint close returned while the staged request still pinned it")
            } finally { resume.open() }
            decided.wait()
            pending.await()
            closer.await()
            require(outcome[0] == Int64(IOErrorKind.Closed.statusCode) && outcome[1] == 0 &&
                outcome[2] == 125,
                "the refused staged submit was not Closed(0)/ECANCELED " +
                "(kind=${outcome[0]} transferred=${outcome[1]} errno=${outcome[2]})")

            /*
             * Nothing that was never submitted may have reached the dispatcher:
             * a refused request produces no record at all.
             */
            let (observed, registered) = registryCountsForQualification()
            let observedDelta = observed - observedBefore
            let registeredDelta = registered - registeredBefore
            require(observedDelta == 0 && registeredDelta == 0,
                "a refused submission reached the dispatcher " +
                "(observed-delta=${observedDelta} registered-delta=${registeredDelta})")

            /* Both charges are back and can be reused. */
            let tcp = net.listen(loop)
            let udp = net.bindDatagram(loop)
            try {
                expectIO(IOErrorKind.Busy, 0, { => net.listen(loop); () })
            } finally {
                udp.close()
                tcp.close()
            }
        }.await()

        let (refusals, stillRegistered, liveAtRefusal) = refusalRegistryForQualification()
        net.shutdown()
        require(refusals == 1 && stillRegistered == 0 && liveAtRefusal == 0,
            "a refused submission left its association registered before withdraw " +
            "(refusals=${refusals} registered=${stillRegistered} live=${liveAtRefusal})")
        println("[net] registry-staging-refusal fence=Closed submit=Closed(0) errno=125 " +
            "observed-delta=0 registered-delta=0 quota=reused-2 registry-live=${liveAtRefusal} shutdown=ok")
    } finally { streams.shutdown() }
}
