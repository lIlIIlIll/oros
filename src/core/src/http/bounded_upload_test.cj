/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/http2/client_mapping_test.cj. Send real HTTP/1 chunks and
 * HTTP/2 DATA; a failed size probe cannot complete either message. */
package oros.http

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.h2.{Http2ErrorCode, decodeHttp2RstStream, http2ErrorCodeToWire, http2FrameTypeCode}
import oros.io.{DirectBytesReader, DirectMemoryStream, DirectReader, IOErrorKind, IOException, IOOptions,
    pipeDirect, writeAllDirect}
import oros.testing.ManualClock
import oros.time.Clock
import std.sync.SyncCounter
import std.unittest.*
import std.unittest.testmacro.*

private class ProbeSource <: DirectReader {
    private let time = ManualClock()
    let entered = SyncCounter(1)
    let proceed = SyncCounter(1)
    let failure = IOException(IOErrorKind.Other, 1, nativeStatus: 5)
    var calls = 0
    public prop clock: Clock { get() { time } }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        calls++
        if (destination.size != 1) { throw IllegalStateException("Oversized probe") }
        entered.dec()
        proceed.waitUntilZero(timeout: 5 * Duration.second)
        options.checkActive(clock)
        destination[0] = 7
        throw failure
    }
}

@Test
func failedUploadProbeNeverPublishesItsByteOrConsumesAnother(): Unit {
    for (cancel in [false, true]) {
        let source = ProbeSource()
        let reader = Http1MessageBody.bounded(0, { => source }).open()
        let stop = CancellationSource()
        let options = IOOptions(token: stop.token)
        let output = [33u8, 44u8]
        let pending = spawnScoped { @AssertThrows[IOException](reader.read(output, options: options)) }
        try {
            source.entered.waitUntilZero(timeout: 5 * Duration.second)
            let cancelled = CancellationSource()
            cancelled.cancel()
            let expired = IOOptions(deadline: Some(source.clock.now()))
            for (other in [options, IOOptions(token: cancelled.token), expired]) {
                let conflict = @AssertThrows[IOException](reader.read(output, options: other))
                @Expect(conflict.kind == IOErrorKind.Busy && conflict.transferred == 0)
                @Expect(reader.read([], options: other), 0)
            }
            let wrong = IOOptions(deadline: Some(ManualClock().now()))
            @AssertThrows[IllegalArgumentException](reader.read(output, options: wrong))
            if (cancel) { stop.cancel() }
        } finally { source.proceed.dec() }
        let error = pending.await()
        @Expect(error.kind, if (cancel) { IOErrorKind.Cancelled } else { IOErrorKind.Other })
        @Expect(error.transferred, 0)
        if (!cancel) { @Expect(error.nativeStatus == 5 && refEq(error.causes[0], source.failure)) }
        let again = @AssertThrows[IOException](reader.read(output, options: IOOptions()))
        @Expect(refEq(error, again) && source.calls == 1)
        @Expect(output, [33u8, 44u8])
    }
}

@Test
func boundedUploadDistinguishesEmptyReadEofAndExcessAcrossOpens(): Unit {
    let options = IOOptions()
    for (limit in [-1, Int64.Max]) {
        @AssertThrows[IllegalArgumentException](Http1MessageBody.bounded(limit, { => DirectBytesReader(ByteView.empty) }))
    }
    let empty = Http1MessageBody.bounded(0, { => DirectBytesReader(ByteView.empty) })
    let zero = empty.open()
    for (_ in 0..2) { @Expect(zero.read([0u8], options: options), 0) }
    @Expect(@AssertThrows[HttpAssemblyException](empty.open()).code == HttpAssemblyErrorCode.OneShotBodyReused)
    let descriptor = Http1MessageBody.bounded(2, { => DirectBytesReader(ByteView("abc")) },
        ownership: HttpBodyOwnership.Replayable)
    @Expect(descriptor.length.isNone())
    for (_ in 0..2) {
        let reader = descriptor.open()
        let byte = [0u8]
        for (value in "ab".toArray()) {
            @Expect(reader.read(byte, options: options), 1)
            @Expect(byte[0], value)
        }
        @Expect(reader.read([], options: options), 0)
        for (_ in 0..2) {
            let error = @AssertThrows[IOException](reader.read(byte, options: options))
            @Expect(error.kind == IOErrorKind.LimitExceeded && error.transferred == 0 && byte[0] == b'b')
        }
    }
}

@Test
func chunkedUploadOnlyTerminatesAfterConfirmedEof(): Unit {
    spawnScoped {
        for (excess in [true, false]) {
            let source = DirectBytesReader(ByteView(if (excess) { "abcX" } else { "ab" }))
            let body = Http1MessageBody.bounded(2, { => source })
            let (input, writer) = pipeDirect(128)
            try { writeAllDirect(writer, ByteView("HTTP/1.1 204 No Content\r\n\r\n")) } finally { writer.close() }
            let output = DirectMemoryStream()
            let client = HttpClientConnection(HttpOrigin.parse("http://example.test/"), HttpDuplex(input, output, input))
            try {
                let request = Http1ClientRequest(HttpMethod("POST"), body: Some(body))
                if (excess) {
                    let failure = @AssertThrows[IOException](client.sendRequest(request))
                    @Expect(failure.kind == IOErrorKind.LimitExceeded && failure.transferred == 2)
                    @Expect(!client.isReusable && source.readByte() == Some(b'X'))
                } else { @Expect(client.sendRequest(request).release() == Http1Release.Reusable) }
                let head = "POST / HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\n\r\n"
                let tail = if (excess) { "" } else { "0\r\n\r\n" }
                @Expect(output.toArray(), (head + "2\r\nab\r\n" + tail).toArray())
            } finally { client.close() }
        }
    }.await()
}

private func checkUploadLimit(peer: ConnectionFixture, excess: Bool): Unit {
    let source = DirectBytesReader(ByteView(if (excess) { "abcX" } else { "ab" }))
    let body = Http1MessageBody.bounded(2, { => source })
    let request = Http1ClientRequest(HttpMethod("POST"), body: Some(body))
    let outgoing = adaptiveH2Request(HttpOrigin.parse("https://example.test/"), request)
    let upload = peer.connection.tryOpenPooledRequest(outgoing, IOOptions()).getOrThrow()
    let sending = spawnScoped { finishAdaptiveH2Exchange(upload, Some(body), IOOptions(), { => () }) }
    let data = peer.nextFrame(0u8)
    @Assert(data.header.streamId.value == upload.id.value && data.payload == "ab".toArray())
    @Expect(!data.header.flags.isEndStream())
    let terminal = peer.inScope({ => peer.transport.nextFrame() })
    @Assert(terminal.header.streamId.value, upload.id.value)
    if (excess) {
        let failure = @AssertThrows[IOException](sending.await())
        @Expect(failure.kind == IOErrorKind.LimitExceeded && failure.transferred == 2)
        @Expect(source.readByte(), Some(b'X'))
        @Assert(http2FrameTypeCode(terminal.header.frameType), 3u8)
        @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(terminal)), http2ErrorCodeToWire(Http2ErrorCode.Cancel))
    } else {
        @Assert(http2FrameTypeCode(terminal.header.frameType), 0u8)
        @Expect(terminal.header.flags.isEndStream() && terminal.payload.isEmpty())
        peer.respondScoped(upload.id, 204, [])
        @Expect(sending.await().metadata().getOrThrow().head.status, 204u16)
        upload.close()
    }
}

@Test
func excessiveUnknownUploadResetsOnlyItsHttp2Stream(): Unit {
    let peer = ConnectionFixture(true)
    try {
        peer.start()
        peer.handshake()
        let sibling = peer.connection.openRequest("GET", "https", "example.test", "/other", endStreamOnHeaders: true)
        checkUploadLimit(peer, true)
        peer.respondScoped(sibling.id, 204, [])
        @Expect(sibling.awaitResponse().status, 204)
        sibling.close()
        checkUploadLimit(peer, false)
    } finally { peer.close() }
}
