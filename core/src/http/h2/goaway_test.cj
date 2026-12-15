/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/goaway_test.cj, under Apache-2.0. Modified for Oros: final
 * package `oros.http.h2`. The write scheduler is absent, so frame delivery is
 * asserted through the returned outbound arrays instead of ticket states.
 * Missing and fabricated GOAWAY evidence are distinct cases.
 */
internal package oros.http.h2

@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class Http2GoAwayManagerTest {
    @TestCase
    func peerBoundaryRetiresOnlyDefinitelyUnprocessedStreams(): Unit {
        let fixture = GoAwayFixture()
        let firstListener = RecordingGoAwayListener()
        let secondListener = RecordingGoAwayListener()
        let thirdListener = RecordingGoAwayListener()
        let first = fixture.manager.openLocal(firstListener).stream.id
        let second = fixture.manager.openLocal(secondListener).stream.id
        let third = fixture.manager.openLocal(thirdListener).stream.id
        let secondPermit = fixture.flow.tryReserveSend(second, 1).getOrThrow()
        let thirdPermit = fixture.flow.tryReserveSend(third, 1).getOrThrow()

        let result = fixture.machine.receive(goAwayFrameForTest(second.value, Http2ErrorCode.NoError))
        let acceptance = fixture.manager.acceptPeer(result)
        @Expect(acceptance.notified, 1)
        // The excluded stream buffered no inbound DATA, so no connection
        // WINDOW_UPDATE is owed; its reserved send permit is cancelled instead.
        @Expect(acceptance.outbound.isEmpty())
        @Expect(!fixture.manager.acceptingNewStreams)
        @Expect(fixture.registry.stream(first).isSome())
        @Expect(fixture.registry.stream(second).isSome())
        @Expect(fixture.registry.stream(third).isNone())
        @Expect(isGoAwayPermitReserved(secondPermit.state))
        @Expect(isGoAwayPermitCancelled(thirdPermit.state))
        @Expect(firstListener.count, 0)
        @Expect(secondListener.count, 0)
        @Expect(thirdListener.count, 1)
        @Expect(thirdListener.last.getOrThrow().definitelyNotProcessed)
        @Expect(!fixture.manager.evidenceFor(second).getOrThrow().definitelyNotProcessed)
        @Expect(fixture.manager.evidenceFor(third).getOrThrow().definitelyNotProcessed)
        expectGoAwayAdmissionClosed({ => let _ = fixture.manager.openLocal(RecordingGoAwayListener()) })
    }

    @TestCase
    func narrowingBoundaryWakesEachNewlyExcludedOwnerExactlyOnce(): Unit {
        let fixture = GoAwayFixture()
        let listeners = ArrayList<RecordingGoAwayListener>()
        for (_ in 0..4) {
            let listener = RecordingGoAwayListener()
            listeners.add(listener)
            let _ = fixture.manager.openLocal(listener)
        }
        @Expect(fixture.manager.acceptPeer(
            fixture.machine.receive(goAwayFrameForTest(5u32, Http2ErrorCode.EnhanceYourCalm))
        ).notified, 1)
        @Expect(listeners[3].count, 1)
        @Expect(fixture.manager.acceptPeer(
            fixture.machine.receive(goAwayFrameForTest(3u32, Http2ErrorCode.NoError))
        ).notified, 1)
        @Expect(listeners[2].count, 1)
        @Expect(listeners[0].count, 0)
        @Expect(listeners[1].count, 0)
        @Expect(fixture.manager.activeListenerCount, 2)
    }

    @TestCase
    func localDrainReturnsGoAwayAndStopsAdmission(): Unit {
        let fixture = GoAwayFixture()
        let _ = fixture.manager.openLocal(RecordingGoAwayListener())
        let frame = fixture.manager.beginLocalDrain()
        let decoded = decodeHttp2GoAway(frame)
        // A client's drain boundary is the last peer-initiated stream it
        // processed; none were accepted here, so it stays at zero.
        @Expect(decoded.lastStreamId.value, 0u32)
        @Expect(!fixture.manager.acceptingNewStreams)
        expectGoAwayAdmissionClosed({ => let _ = fixture.manager.openLocal(RecordingGoAwayListener()) })
    }

    @TestCase
    func fabricatedReceiveResultCannotDrainAnOpenCoordinator(): Unit {
        let fixture = GoAwayFixture()
        let fabricated = Http2ConnectionReceiveResult(
            [], peerGoAway: Some(Http2GoAway(Http2StreamId(0u32), Http2ErrorCode.NoError, []))
        )
        let _ = @AssertThrows[IllegalStateException](fixture.manager.acceptPeer(fabricated))
        @Expect(fixture.manager.acceptingNewStreams)
        @Expect(fixture.manager.remoteGoAway.isNone())
        @Expect(fixture.manager.openLocal(RecordingGoAwayListener()).stream.id.value, 1u32)
    }

    @TestCase
    func resultWithoutPeerGoAwayDoesNotDrain(): Unit {
        let fixture = GoAwayFixture()
        let acceptance = fixture.manager.acceptPeer(Http2ConnectionReceiveResult([]))
        @Expect(acceptance.notified, 0)
        @Expect(acceptance.outbound.isEmpty())
        @Expect(fixture.manager.acceptingNewStreams)
        let _ = fixture.manager.openLocal(RecordingGoAwayListener())
    }

    @TestCase
    func racingAdmissionAndGoAwayNeverLeavesAnExcludedStreamActive(): Unit {
        for (_ in 0..64) {
            let fixture = GoAwayFixture()
            let listener = RecordingGoAwayListener()
            let admitted = AtomicInt64(0)
            let opener = spawn {
                try {
                    let _ = fixture.manager.openLocal(listener)
                    let _ = admitted.fetchAdd(1)
                } catch (_: IllegalStateException) {}
            }
            let drainer = spawn {
                let result = fixture.machine.receive(goAwayFrameForTest(0u32, Http2ErrorCode.NoError))
                let _ = fixture.manager.acceptPeer(result)
            }
            opener.get(Duration.second)
            drainer.get(Duration.second)
            @Expect(fixture.registry.activeCount, 0)
            @Expect(fixture.flow.activeStreamCount, 0)
            @Expect(fixture.manager.activeListenerCount, 0)
            @Expect(listener.count, admitted.load())
            expectGoAwayAdmissionClosed({ => let _ = fixture.manager.openLocal(RecordingGoAwayListener()) })
        }
    }
}

@When[test]
private class GoAwayFixture {
    let machine = Http2ConnectionStateMachine(Http2ConnectionRole.Client)
    let registry = Http2StreamRegistry(Http2ConnectionRole.Client)
    let flow = Http2FlowController()
    let manager: Http2GoAwayManager

    init() {
        manager = Http2GoAwayManager(machine, registry, flow)
        let _ = machine.start()
        let _ = machine.receive(encodeHttp2Settings([]))
    }
}

@When[test]
private class RecordingGoAwayListener <: Http2GoAwayListener {
    private let gate = Monitor()
    private var notifications: Int64 = 0
    private var retained: ?Http2GoAwayRetryEvidence = None<Http2GoAwayRetryEvidence>
    prop count: Int64 { get() { synchronized(gate) { notifications } } }
    prop last: ?Http2GoAwayRetryEvidence { get() { synchronized(gate) { retained } } }
    public func connectionGoAway(evidence: Http2GoAwayRetryEvidence): Unit {
        synchronized(gate) { notifications += 1; retained = Some(evidence) }
    }
}

@When[test]
private func goAwayFrameForTest(last: UInt32, code: Http2ErrorCode): Http2Frame {
    encodeHttp2GoAway(Http2GoAway(Http2StreamId(last), code, []))
}

@When[test]
private func expectGoAwayAdmissionClosed(action: () -> Unit): Unit {
    var matched = false
    try { action() } catch (_: IllegalStateException) { matched = true }
    @Expect(matched)
}

@When[test]
private func isGoAwayPermitReserved(value: Http2SendPermitState): Bool {
    match (value) { case Http2SendPermitState.Reserved => true; case _ => false }
}

@When[test]
private func isGoAwayPermitCancelled(value: Http2SendPermitState): Bool {
    match (value) { case Http2SendPermitState.Cancelled => true; case _ => false }
}
