/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/stream_reset_test.cj, under Apache-2.0. Modified for Oros:
 * final package `oros.http.h2`. The write scheduler, the server exchange and
 * the aggregate buffer budget are absent from this slice, so the cases that
 * asserted queued-ticket states or a server body wake are rewritten to assert
 * the RST_STREAM and credit frames the manager returns, and permit/registry
 * state. The local and peer reset, duplicate-reset and race assertions are
 * preserved.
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
class Http2StreamResetManagerTest {
    @TestCase
    func rstCodecPreservesKnownAndExtensionCodes(): Unit {
        let id = Http2StreamId(3u32)
        for (code in [Http2ErrorCode.Cancel, Http2ErrorCode.Unknown(0xfeedu32)]) {
            let frame = encodeHttp2RstStream(id, code)
            @Expect(frame.header.streamId.value, 3u32)
            @Expect(http2FrameTypeCode(frame.header.frameType), 3u8)
            @Expect(frame.payload.size, 4)
            @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(frame)), http2ErrorCodeToWire(code))
        }
        expectResetConnectionProtocol({ =>
            let _ = decodeHttp2RstStream(encodeHttp2WindowUpdate(Http2StreamId(0u32), 1u32))
        })
    }

    @TestCase
    func localCancelReturnsResetAndReleasesOnlyItsStream(): Unit {
        let fixture = ResetFixture()
        let first = fixture.openLocal()
        let second = fixture.openLocal()
        fixture.flow.receiveData(first, 3)
        let firstPermit = fixture.flow.tryReserveSend(first, 1).getOrThrow()
        let secondPermit = fixture.flow.tryReserveSend(second, 1).getOrThrow()
        let listener = RecordingResetListener()
        let _ = fixture.manager.register(first, listener)

        let outcome = fixture.manager.cancelLocal(first).getOrThrow()
        @Expect(http2FrameTypeCode(outcome.outbound[0].header.frameType), 3u8)
        @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(outcome.outbound[0])),
            http2ErrorCodeToWire(Http2ErrorCode.Cancel))
        @Expect(decodeHttp2WindowUpdate(outcome.outbound[1]), 3u32)
        @Expect(outcome.outbound[1].header.streamId.isConnection())
        @Expect(fixture.registry.activeCount, 1)
        @Expect(fixture.registry.stream(second).isSome())
        @Expect(fixture.flow.activeStreamCount, 1)
        @Expect(fixture.flow.bufferedReceiveBytes, 0)
        @Expect(isResetCancelledPermit(firstPermit.state))
        @Expect(isResetReservedPermit(secondPermit.state))
        @Expect(listener.count, 1)
        @Expect(!listener.last.getOrThrow().peerInitiated)
        @Expect(fixture.manager.activeListenerCount, 0)
        @Expect(fixture.manager.cancelLocal(first).isNone())
    }

    @TestCase
    func peerResetCancelsPermitsAndWakesOwnerOnce(): Unit {
        let fixture = ResetFixture()
        let first = fixture.openLocal()
        let second = fixture.openLocal()
        let permit = fixture.flow.tryReserveSend(first, 5).getOrThrow()
        let otherPermit = fixture.flow.tryReserveSend(second, 5).getOrThrow()
        let listener = RecordingResetListener()
        let _ = fixture.manager.register(first, listener)
        let frame = encodeHttp2RstStream(first, Http2ErrorCode.RefusedStream)

        @Expect(fixture.manager.acceptPeer(frame).isSome())
        @Expect(fixture.manager.acceptPeer(frame).isNone())
        @Expect(isResetCancelledPermit(permit.state))
        @Expect(isResetReservedPermit(otherPermit.state))
        @Expect(fixture.registry.activeCount, 1)
        @Expect(fixture.flow.activeStreamCount, 1)
        @Expect(listener.count, 1)
        @Expect(listener.last.getOrThrow().peerInitiated)
        @Expect(http2ErrorCodeToWire(listener.last.getOrThrow().code), 7u32)

        expectResetConnectionProtocol({ =>
            let _ = fixture.manager.acceptPeer(
                encodeHttp2RstStream(Http2StreamId(99u32), Http2ErrorCode.Cancel)
            )
        })
    }

    @TestCase
    func racingLocalAndPeerResetCompletesEveryStreamExactlyOnce(): Unit {
        let limits = Http2Limits(maxConcurrentStreams: 64u32)
        let fixture = ResetFixture(limits: limits)
        let listeners = ArrayList<RecordingResetListener>()
        let tasks = ArrayList<Future<Unit>>()
        for (_ in 0..64) {
            let id = fixture.openLocal()
            let listener = RecordingResetListener()
            listeners.add(listener)
            let _ = fixture.manager.register(id, listener)
            tasks.add(spawn { let _ = fixture.manager.cancelLocal(id) })
            tasks.add(spawn {
                let _ = fixture.manager.acceptPeer(encodeHttp2RstStream(id, Http2ErrorCode.Cancel))
            })
        }
        for (task in tasks) { task.get(Duration.second) }
        @Expect(fixture.registry.activeCount, 0)
        @Expect(fixture.flow.activeStreamCount, 0)
        @Expect(fixture.manager.activeListenerCount, 0)
        var notifications: Int64 = 0
        for (listener in listeners) { notifications += listener.count }
        @Expect(notifications, 64)
    }

    @TestCase
    func resetRequiresAnActiveStreamAndBoundsItsReason(): Unit {
        let fixture = ResetFixture()
        @Expect(fixture.manager.cancelLocal(Http2StreamId(1u32)).isNone())
        let id = fixture.openLocal()
        var bounded = false
        try {
            let _ = fixture.manager.cancelLocal(id, reason: boundedReason(257))
        } catch (_: IllegalArgumentException) { bounded = true }
        @Expect(bounded)
        @Expect(fixture.registry.stream(id).isSome())
        @Expect(fixture.manager.cancelLocal(id, reason: boundedReason(256)).isSome())
    }
}

@When[test]
private class ResetFixture {
    let registry: Http2StreamRegistry
    let flow: Http2FlowController
    let manager: Http2StreamResetManager

    init(limits!: Http2Limits = Http2Limits()) {
        registry = Http2StreamRegistry(Http2ConnectionRole.Client, limits: limits)
        flow = Http2FlowController(limits: limits)
        manager = Http2StreamResetManager(registry, flow, limits: limits)
    }

    func openLocal(): Http2StreamId {
        let id = registry.openLocal().id
        flow.openStream(id)
        id
    }
}

@When[test]
private class RecordingResetListener <: Http2StreamResetListener {
    private let gate = Monitor()
    private var notifications: Int64 = 0
    private var retained: ?Http2StreamResetEvent = None<Http2StreamResetEvent>
    prop count: Int64 { get() { synchronized(gate) { notifications } } }
    prop last: ?Http2StreamResetEvent { get() { synchronized(gate) { retained } } }
    public func streamReset(event: Http2StreamResetEvent): Unit {
        synchronized(gate) { notifications += 1; retained = Some(event) }
    }
}

@When[test]
private func expectResetConnectionProtocol(action: () -> Unit): Unit {
    var matched = false
    try { action() } catch (error: Http2ProtocolException) {
        match (error.scope) { case Http2ErrorScope.Connection => matched = true; case _ => () }
    }
    @Expect(matched)
}

@When[test]
private func boundedReason(length: Int64): String {
    let bytes = Array<Byte>(length, repeat: 0x78u8)
    String.fromUtf8(bytes)
}

@When[test]
private func isResetReservedPermit(value: Http2SendPermitState): Bool {
    match (value) { case Http2SendPermitState.Reserved => true; case _ => false }
}

@When[test]
private func isResetCancelledPermit(value: Http2SendPermitState): Bool {
    match (value) { case Http2SendPermitState.Cancelled => true; case _ => false }
}
