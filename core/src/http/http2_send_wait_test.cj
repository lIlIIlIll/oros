package oros.http

@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicBool, Monitor}
@When[test]
import oros.concurrent.{CancellationSource, ScopeTask, spawnScoped}
@When[test]
import oros.http.h2.{Http2FlowController, Http2Limits, Http2SendAdmission, Http2SendPermit, Http2SendPoll,
    Http2SettingsSnapshot, Http2SettingsUpdate, Http2StreamId, encodeHttp2WindowUpdate, http2SettingsAck}
@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, WakeToken}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class Http2SendWaitTest {
    @TestCase
    func oldestStreamGrantWinsNewConnectionCreditRegardlessOfArrivalOrder(): Unit {
        spawnScoped {
            let flow = Http2FlowController(); let clock = ManualClock()
            let a = Http2StreamId(1u32); let b = Http2StreamId(3u32); let c = Http2StreamId(5u32)
            let eater = Http2StreamId(7u32); let zero = Http2StreamId(0u32)
            for (id in [a, b, c, eater]) { flow.openStream(id) }
            // c has never received a grant; b's grant precedes a's. Exhaust
            // connection credit without exhausting these streams' own windows.
            for (id in [b, a]) { @Assert(flow.tryReserveSend(id, 1).getOrThrow().beginSend()) }
            while (flow.sendConnectionAvailable > 0) {
                @Assert(flow.tryReserveSend(eater, 65535).getOrThrow().beginSend())
            }
            try {
                let wa = spawnScoped { reserveHttp2Send(flow, a, 1, IOOptions(), clock).getOrThrow() }
                awaitHttp2SendWaiters(flow, 1)
                let wb = spawnScoped { reserveHttp2Send(flow, b, 1, IOOptions(), clock).getOrThrow() }
                awaitHttp2SendWaiters(flow, 2)
                let wc = spawnScoped { reserveHttp2Send(flow, c, 1, IOOptions(), clock).getOrThrow() }
                awaitHttp2SendWaiters(flow, 3)
                for (winner in [wc, wb, wa]) {
                    flow.receiveWindowUpdate(encodeHttp2WindowUpdate(zero, 1u32))
                    @Assert(winner.await().beginSend())
                }
                @Expect(flow.pendingPermitCount, 0); @Expect(flow.sendConnectionAvailable, 0)
            } finally { flow.close() }
        }.await()
    }

    @TestCase
    func oneConnectionUpdateGrantsCreditToOneHundredSiblingsWhilePreviousOwnerWaits(): Unit {
        spawnScoped {
            let flow = Http2FlowController(limits: Http2Limits(maxConcurrentStreams: 128u32))
            let clock = ManualClock()
            let previous = Http2StreamId(1u32)
            flow.openStream(previous)
            for (length in [16384, 16384, 16384, 16383]) {
                @Expect(flow.tryReserveSend(previous, length).getOrThrow().beginSend())
            }
            @Expect(flow.sendConnectionAvailable, 0)
            let stop = CancellationSource()
            try {
                let old = spawnScoped {
                    @AssertThrows[IOException](reserveHttp2Send(flow, previous, 4096, IOOptions(token: stop.token), clock))
                }
                awaitHttp2SendWaiters(flow, 1)
                let siblings = ArrayList<ScopeTask<Http2SendPermit>>()
                for (index in 0..100) {
                    let id = Http2StreamId(UInt32(2 * index + 3))
                    flow.openStream(id)
                    siblings.add(spawnScoped { reserveHttp2Send(flow, id, 2, IOOptions(), clock).getOrThrow() })
                }
                awaitHttp2SendWaiters(flow, 101)
                flow.receiveWindowUpdate(encodeHttp2WindowUpdate(Http2StreamId(0u32), 4096u32))
                let permits = ArrayList<Http2SendPermit>()
                for (index in 0..siblings.size) {
                    let permit = siblings[index].await()
                    @Expect(permit.streamId.value, UInt32(2 * index + 3))
                    @Expect(permit.amount, 2)
                    permits.add(permit)
                }
                @Expect(flow.flowControlStalls, 101)
                expectUnrelatedReservation(flow, 203u32)
                stop.cancel()
                let failure = old.await()
                @Expect(failure.kind, IOErrorKind.Cancelled)
                @Expect(failure.transferred, 0)
                for (permit in permits) { @Expect(permit.cancel()) }
                expectUnrelatedReservation(flow, 205u32)
                @Expect(flow.pendingPermitCount, 0)
                @Expect(flow.sendConnectionAvailable, 4096)
            } finally { flow.close() }
        }.await()
    }

    @TestCase
    func cancellationDeadlineStreamRetirementAndConnectionStopReturnNoPermit(): Unit {
        spawnScoped {
            let flow = Http2FlowController(); let clock = ManualClock(); let id = Http2StreamId(1u32)
            flow.openStream(id)
            flow.applyPeerSettings(Http2SettingsUpdate(Http2SettingsSnapshot(4096u32, true, 100u32, 0u32,
                16384u32, 65536u32), 0, http2SettingsAck()))
            let stop = CancellationSource()
            try {
                let cancelled = spawnScoped {
                    @AssertThrows[IOException](reserveHttp2Send(flow, id, 1, IOOptions(token: stop.token), clock))
                }
                awaitHttp2SendWaiters(flow, 1); stop.cancel()
                let e = cancelled.await(); @Expect(e.kind, IOErrorKind.Cancelled); @Expect(e.transferred, 0)
                let opt = IOOptions(deadline: Some(clock.now() + Duration.second))
                let expired = spawnScoped { @AssertThrows[IOException](reserveHttp2Send(flow, id, 1, opt, clock)) }
                awaitHttp2SendWaiters(flow, 1); clock.advance(Duration.second)
                let t = expired.await(); @Expect(t.kind, IOErrorKind.TimedOut); @Expect(t.transferred, 0)
                let removed = spawnScoped { reserveHttp2Send(flow, id, 1, IOOptions(), clock) }
                awaitHttp2SendWaiters(flow, 1); let _ = flow.closeStream(id)
                @Expect(removed.await().isNone())
                let next = Http2StreamId(3u32); flow.openStream(next); flow.receiveData(next, 2)
                let terminated = spawnScoped { reserveHttp2Send(flow, next, 1, IOOptions(), clock) }
                awaitHttp2SendWaiters(flow, 1); flow.stopSending(); @Expect(terminated.await().isNone())
                @Expect(flow.snapshot(next).bufferedReceiveBytes, 2)
                @Expect(flow.pendingPermitCount, 0); @Expect(flow.sendConnectionAvailable, 65535)
            } finally { flow.close() }
        }.await()
    }

    @TestCase
    func immediateReservationCannotStealNewCreditFromAnEligibleEnrollment(): Unit {
        let flow = Http2FlowController()
        let waiting = Http2StreamId(1u32); let newcomer = Http2StreamId(3u32); let eater = Http2StreamId(5u32)
        for (id in [waiting, newcomer, eater]) { flow.openStream(id) }
        while (flow.sendConnectionAvailable > 0) {
            @Assert(flow.tryReserveSend(eater, 65535).getOrThrow().beginSend())
        }
        let enrollment = match (flow.tryReserveOrEnroll(waiting, 2)) {
            case Http2SendAdmission.Enrolled(value) => value
            case _ => throw IllegalStateException("exhausted connection unexpectedly granted credit")
        }
        try {
            flow.receiveWindowUpdate(encodeHttp2WindowUpdate(Http2StreamId(0u32), 2u32))
            @Expect(flow.tryReserveSend(newcomer, 1).isNone())
            let permit = synchronized(enrollment.monitor) {
                match (enrollment.pollLocked()) {
                    case Http2SendPoll.Granted(value) => value
                    case _ => throw IllegalStateException("eligible enrollment did not receive its credit")
                }
            }
            @Expect(permit.streamId.value, waiting.value)
            @Expect(permit.amount, 2)
            @Expect(permit.cancel())
        } finally { enrollment.withdraw() }
        @Expect(flow.tryReserveSend(newcomer, 2).getOrThrow().cancel())
        @Expect(flow.sendConnectionAvailable, 2)
    }

    @TestCase
    func notificationDetachFailureReturnsAProvisionalGrantBeforeThrowing(): Unit {
        spawnScoped {
            let flow = Http2FlowController(); let clock = SendWaitFaultClock()
            let id = Http2StreamId(1u32)
            flow.applyPeerSettings(Http2SettingsUpdate(Http2SettingsSnapshot(4096u32, true, 100u32, 0u32,
                16384u32, 65536u32), 0, http2SettingsAck()))
            flow.openStream(id)
            let options = IOOptions(deadline: Some(clock.now() + Duration.second))
            try {
                let result = spawnScoped {
                    @AssertThrows[IllegalStateException](reserveHttp2Send(flow, id, 3, options, clock))
                }
                awaitHttp2SendWaiters(flow, 1)
                flow.receiveWindowUpdate(encodeHttp2WindowUpdate(id, 3u32))
                @Expect(refEq(result.await(), clock.failure))
                @Expect(flow.pendingPermitCount, 0)
                @Expect(flow.sendConnectionAvailable, 65535)
                let replacement = flow.tryReserveSend(id, 3).getOrThrow()
                @Expect(replacement.amount, 3)
                @Expect(replacement.beginSend())
                @Expect(flow.snapshot(id).sendWindow, 0)
            } finally { flow.close() }
        }.await()
    }

    @TestCase
    func publishedDeadlineWinsAWindowUpdateBeforeItsWakeCanArrive(): Unit {
        observeDelayedSendDeadline(true)
    }

    @TestCase
    func publishedDeadlineWinsStreamRetirementBeforeItsWakeCanArrive(): Unit {
        observeDelayedSendDeadline(false)
    }
}

@When[test]
private func expectUnrelatedReservation(flow: Http2FlowController, streamId: UInt32): Unit {
    let id = Http2StreamId(streamId)
    flow.openStream(id)
    @Expect(flow.tryReserveSend(id, 1).getOrThrow().cancel())
}

@When[test]
private class SendWaitFaultClock <: Clock {
    private let clock = ManualClock()
    let failure = IllegalStateException("send-capacity notification failed to detach")

    public func now(): MonotonicInstant { clock.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        SendWaitFaultWake(clock.scheduleWake(at, onDue), failure)
    }
}

@When[test]
private class SendWaitFaultWake <: WakeToken {
    SendWaitFaultWake(let alarm: WakeToken, let failure: IllegalStateException) {}
    public func cancelWake(): Unit { alarm.cancelWake(); throw failure }
}

@When[test]
private func observeDelayedSendDeadline(creditArrives: Bool): Unit {
    spawnScoped {
        let flow = Http2FlowController()
        let stream = Http2StreamId(1u32)
        flow.applyPeerSettings(Http2SettingsUpdate(Http2SettingsSnapshot(4096u32, true, 100u32, 0u32,
            16384u32, 65536u32), 0, http2SettingsAck()))
        flow.openStream(stream)
        let clock = SendWaitDelayedClock()
        let due = clock.now() + Duration.second
        let options = IOOptions(deadline: Some(due)).trackingDeadline()
        let earlier = clock.manual.scheduleWake(due, clock.delayDelivery.enter)
        let wait = spawnScoped { @AssertThrows[IOException](reserveHttp2Send(flow, stream, 1, options, clock)) }
        try {
            clock.sampleTaken.awaitEntry()
            let advance = spawnScoped { clock.manual.advance(Duration.second) }
            try {
                clock.delayDelivery.awaitEntry()
                if (creditArrives) { flow.receiveWindowUpdate(encodeHttp2WindowUpdate(stream, 1u32)) }
                else { let _ = flow.closeStream(stream) }
                clock.sampleTaken.release()
                let failure = wait.await()
                @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
                @Expect(options.deadlineCaused(failure))
                @Expect(flow.pendingPermitCount, 0)
                @Expect(flow.sendConnectionAvailable, 65535)
                if (creditArrives) { @Expect(flow.tryReserveSend(stream, 1).getOrThrow().cancel()) }
            } finally {
                clock.delayDelivery.release()
                advance.await()
            }
        } finally {
            clock.sampleTaken.release()
            earlier.cancelWake()
            flow.close()
        }
    }.await()
}

@When[test]
private class SendWaitDelayedClock <: Clock {
    let manual = ManualClock()
    let sampleTaken = SendWaitStep()
    let delayDelivery = SendWaitStep()
    private let armed = AtomicBool(false)

    public func now(): MonotonicInstant {
        let sampled = manual.now()
        if (armed.swap(false)) { sampleTaken.enter() }
        sampled
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let alarm = manual.scheduleWake(at, onDue)
        armed.store(true)
        alarm
    }
}

@When[test]
private class SendWaitStep {
    private let gate = Monitor()
    private var arrived = false
    private var released = false

    func enter(): Unit {
        synchronized(gate) {
            arrived = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
    }

    func awaitEntry(): Unit { synchronized(gate) { while (!arrived) { gate.wait() } } }
    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}
