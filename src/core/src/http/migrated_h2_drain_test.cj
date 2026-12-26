/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/http2/{health_close,server_mapping}_test.cj. RFC 9113 §§6.8 and 8.3.1. */
package oros.http

import oros.concurrent.spawnScoped
import oros.http.h2.{HpackHeaderField, Http2StreamId, decodeHttp2GoAway, http2ErrorCodeToWire}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.testing.ManualClock
import oros.time.{Clock, MonotonicInstant, WakeToken}
import std.sync.SyncCounter
import std.unittest.*
import std.unittest.testmacro.*

@Test
func authorityControlsRoutingWithoutRewritingTheReceivedHost(): Unit {
    let method = HpackHeaderField(":method", "GET")
    let scheme = HpackHeaderField(":scheme", "https")
    let path = HpackHeaderField(":path", "/")
    let authority = HpackHeaderField(":authority", "Example.COM:443")
    let host = HpackHeaderField("host", "example.com")
    let id = Http2StreamId(1u32)
    let both = validateHttp2RequestHead([method, scheme, authority, path, host], id)
    @Expect(both.authority, "Example.COM:443")
    @Expect(both.fields.first("host"), Some("example.com"))
    let translated = validateHttp2RequestHead([method, scheme, path, host], id)
    @Expect(translated.authority.isEmpty())
    @Expect(translated.fields.first("host"), Some("example.com"))
}

private class DrainClock <: Clock {
    let time = ManualClock()
    let registered = SyncCounter(1)
    public func now(): MonotonicInstant { time.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let wake = time.scheduleWake(at, onDue)
        if (at == time.now() + Duration.second) { registered.dec() }
        wake
    }
}

private func requireExpiredDrain(peer: ConnectionFixture): Unit {
    let expired = IOOptions(deadline: peer.connection.clock.now())
    let failure = @AssertThrows[IOException](peer.inScope({ => peer.connection.finish(options: expired) }))
    @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
    @Expect(!peer.connection.hasTransportDisposalReceipt() && !peer.connection.retirementConfirmed())
    @Expect(peer.transport.terminal.closeCalls == 0 && peer.transport.terminal.abortCalls.load() == 0)
}

@Test
func expiredDrainNeedsExplicitAbortAndJoinToRetireActiveStreams(): Unit {
    let peer = ConnectionFixture(true)
    try {
        peer.start()
        peer.handshake()
        peer.pauseWriter()
        let stream = peer.connection.openRequest("POST", "https", "example.test", "/pending")
        peer.awaitWriter()
        requireExpiredDrain(peer)
        @Expect(stream.flow.activeStreamCount, 1)
        peer.inScope({ => peer.connection.abort() })
        peer.resumeWriter()
        peer.inScope({ => peer.connection.finish() })
        @Expect(stream.endpoint.isSome() && stream.flow.activeStreamCount == 0)
        @Expect(peer.connection.streamRegistryCountForTest(), 0)
        @Expect(peer.connection.hasTransportDisposalReceipt() && peer.connection.retirementConfirmed())
        @Expect(peer.transport.terminal.closeCalls == 0 && peer.transport.terminal.abortCalls.load() == 1)
    } finally {
        peer.resumeWriter()
        peer.close()
    }
}

@Test
func shorterDrainDeadlineCannotAbortAnotherCallersGoAway(): Unit {
    let clock = DrainClock()
    let peer = ConnectionFixture(true, clock: clock)
    try {
        peer.start()
        peer.handshake()
        peer.pauseWriter()
        peer.connection.shutdown()
        peer.awaitWriter()
        let longer = IOOptions(deadline: clock.now() + Duration.second)
        let finishing = spawnScoped { peer.connection.finish(options: longer) }
        clock.registered.waitUntilZero(timeout: 5 * Duration.second)
        requireExpiredDrain(peer)
        @Expect(finishing.tryAwait().isNone())
        peer.resumeWriter()
        finishing.await()
        let frame = decodeHttp2GoAway(peer.nextFrame(7u8))
        @Expect(frame.lastStreamId.value == 0u32 && http2ErrorCodeToWire(frame.errorCode) == 0u32)
        @Expect(peer.transport.terminal.closeCalls == 1 && peer.transport.terminal.abortCalls.load() == 0)
        @Expect(peer.connection.hasTransportDisposalReceipt() && clock.time.pending == 0)
    } finally {
        peer.resumeWriter()
        peer.close()
    }
}
