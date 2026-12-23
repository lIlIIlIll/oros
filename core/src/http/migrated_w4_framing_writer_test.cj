/*
 * Pure-library W4 HTTP/1 framing, defensive copy, request/response writer,
 * response reader, server connection, and single-byte mutation canonical
 * reparse regressions.
 *
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0):
 * src/http/facade_test.cj and src/internal/http1/{serializer,smuggling_corpus,
 * request_writer,response_reader,server_connection,server_writer}_test.cj.
 */
package oros.http

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{DirectBytesReader, DirectReader, IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros.net.{NetworkEventBuffer, NetworkEventKind, NetworkObserver, NetworkStage, NetworkTimeoutPolicy}
import oros.testing.{ManualClock, MemoryDuplex}
import oros.time.Clock
import std.sync.AtomicInt64
import std.unittest.*
import std.unittest.testmacro.*

private class CountingBodyReader <: DirectReader {
    private let delegate: DirectBytesReader
    let reads = AtomicInt64(0)
    var closed = false

    init(payload: String) { delegate = DirectBytesReader(ByteView(payload)) }

    public prop clock: Clock { get() { delegate.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        reads.fetchAdd(1)
        delegate.read(destination, options: options)
    }
}

private class SingleUseW4Route <: HttpConnectionAssembly {
    SingleUseW4Route(private let wire: MemoryDuplex) {}
    public prop clock: Clock { get() { wire.clock } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        HttpDuplex(wire, wire, wire)
    }
}

@Test
func parsedRemainingAndInterimSnapshotsAreDefensiveCopies(): Unit {
    let raw = "GET /copy HTTP/1.1\r\nHost: example.com\r\nX-Tag: alpha\r\n\r\ntail".toArray()
    let parsedReq = Http1RequestHeadParser().feed(raw).getOrThrow()
    let reqTail = parsedReq.remaining
    reqTail[0] = b'X'
    @Expect(parsedReq.remaining, "tail".toArray())
    let values = parsedReq.head.headers.getAll("x-tag")
    values[0] = "mutated"
    @Expect(parsedReq.head.headers.getFirst("x-tag"), Some("alpha"))
    let respBytes = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nbody".toArray()
    let parsedResp = Http1ResponseHeadParser(HttpMethod("GET")).feed(respBytes).getOrThrow()
    let respTail = parsedResp.remaining
    respTail[0] = b'Z'
    @Expect(parsedResp.remaining, "body".toArray())
    spawnScoped {
        let (wire, peer) = MemoryDuplex.pair(capacity: 1024)
        let client = HttpClientConnection(HttpOrigin.parse("http://example.com/"), HttpDuplex(wire, wire, wire))
        try {
            writeAllDirect(peer, ByteView("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"))
            let response = client.sendRequest(Http1ClientRequest(HttpMethod("GET")))
            let firstInterim = response.interim
            @Assert(firstInterim.size, 1)
            @Expect(response.interim.size, 1)
            @Expect(response.release() == Http1Release.Reusable)
        } finally { try { client.close() } finally { peer.abort() } }
    }.await()
}

private func reserializeAcceptedHead(head: Http1RequestHead): Array<Byte> {
    let out = StringBuilder()
    out.append(head.method.value)
    out.append(" ")
    out.append(head.target)
    out.append(" HTTP/1.1\r\n")
    for (entry in head.headers.entries) {
        out.append(entry.name)
        out.append(": ")
        out.append(entry.value)
        out.append("\r\n")
    }
    out.append("\r\n")
    out.toString().toArray()
}

private func verifyCanonicalReparse(parsed: Http1ParsedRequestHead): Unit {
    let canonical = reserializeAcceptedHead(parsed.head)
    let reparsed = Http1RequestHeadParser().feed(canonical).getOrThrow()
    @Expect(reparsed.head.method.value, parsed.head.method.value)
    @Expect(reparsed.head.target, parsed.head.target)
    @Expect(reparsed.head.framing, parsed.head.framing)
    @Expect(reparsed.head.headers.entries, parsed.head.headers.entries)
    @Expect(reparsed.remaining.size, 0)
}

@Test
func everyAcceptedSingleByteMutationHasACanonicalReparse(): Unit {
    let seed = "POST /upload?q=1 HTTP/1.1\r\nHost: example.com\r\nContent-Length: 5\r\nX-Test: value\r\n\r\nhello".toArray()
    let replacements: Array<Byte> = [0u8, 9u8, 10u8, 13u8, 32u8, 44u8, 58u8, 65u8, 127u8, 255u8]
    var accepted: Int64 = 0
    for (index in 0..seed.size) {
        for (replacement in replacements) {
            let mutated = seed.clone()
            mutated[index] = replacement
            try {
                if (let Some(parsed) <- Http1RequestHeadParser().feed(mutated)) {
                    verifyCanonicalReparse(parsed)
                    accepted++
                }
            } catch (_: Http1ParseException) { () }
              catch (_: Http1FramingException) { () }
        }
    }
    @Expect(accepted > 0)
}

private func verifyRequestWriterPreCommitGuards(): Unit {
    let (wireA, peerA) = MemoryDuplex.pair(capacity: 1024)
    let connA = HttpClientConnection(HttpOrigin.parse("http://example.com/"), HttpDuplex(wireA, wireA, wireA))
    let unopened = CountingBodyReader("data")
    try {
        let badHeaders = HttpHeaders.builder().add("Content-Length", "3").build()
        let mismatch = Http1ClientRequest(HttpMethod("POST"), headers: badHeaders,
            body: Some(Http1MessageBody(Some(2), { => unopened })))
        let reserved = @AssertThrows[HttpAssemblyException](connA.sendRequest(mismatch))
        @Expect(reserved.code == HttpAssemblyErrorCode.ReservedHeader && unopened.reads.load() == 0)
    } finally { try { connA.close() } finally { peerA.abort() } }
    let (wireB, peerB) = MemoryDuplex.pair(capacity: 1024)
    let connB = HttpClientConnection(HttpOrigin.parse("http://example.com/upload"), HttpDuplex(wireB, wireB, wireB),
        limits: HttpLimits(maxBodyBytes: 3))
    let oversized = CountingBodyReader("data")
    try {
        let overReq = Http1ClientRequest(HttpMethod("POST"),
            body: Some(Http1MessageBody(Some(4), { => oversized })))
        let _ = @AssertThrows[IllegalArgumentException](connB.sendRequest(overReq))
        @Expect(oversized.reads.load() == 0 && !oversized.closed)
        wireB.shutdownWrite()
        @Expect(peerB.read([0u8]), 0)
    } finally { try { connB.close() } finally { peerB.abort() } }
}

private func verifyZeroLengthFixedVersusBoundedProbe(): Unit {
    let (wireA, peerA) = MemoryDuplex.pair(capacity: 1024)
    let connA = HttpClientConnection(HttpOrigin.parse("http://example.com/"), HttpDuplex(wireA, wireA, wireA))
    let fixedZero = CountingBodyReader("x")
    try {
        writeAllDirect(peerA, ByteView("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"))
        let resp = connA.sendRequest(Http1ClientRequest(HttpMethod("POST"),
            body: Some(Http1MessageBody(Some(0), { => fixedZero }))))
        @Expect(fixedZero.reads.load(), 0)
        @Expect(resp.release() == Http1Release.Reusable)
    } finally { try { connA.close() } finally { peerA.abort() } }
    let (wireB, peerB) = MemoryDuplex.pair(capacity: 1024)
    let connB = HttpClientConnection(HttpOrigin.parse("http://example.com/"), HttpDuplex(wireB, wireB, wireB))
    let unexpected = CountingBodyReader("x")
    try {
        let err = @AssertThrows[IOException](connB.sendRequest(Http1ClientRequest(HttpMethod("POST"),
            body: Some(Http1MessageBody.bounded(0, { => unexpected })))))
        @Expect(err.kind == IOErrorKind.LimitExceeded && err.transferred == 0)
        @Expect(unexpected.reads.load(), 1)
    } finally { try { connB.close() } finally { peerB.abort() } }
}

@Test
func expectContinueAndDeclaredMismatchProtectUnopenedUpload(): Unit {
    spawnScoped {
        verifyRequestWriterPreCommitGuards()
        verifyZeroLengthFixedVersusBoundedProbe()
        let (wire, peer) = MemoryDuplex.pair(capacity: 1024)
        let conn = HttpClientConnection(HttpOrigin.parse("http://example.com/"), HttpDuplex(wire, wire, wire))
        let staged = CountingBodyReader("ok")
        try {
            writeAllDirect(peer, ByteView("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n"))
            let headers = HttpHeaders.builder().add("Expect", "100-continue").build()
            let req = Http1ClientRequest(HttpMethod("POST"), Duration.second, headers: headers,
                body: Some(Http1MessageBody(Some(2), { => staged })))
            let resp = conn.sendRequest(req)
            @Expect(resp.head.status == 401u16 && staged.reads.load() == 0)
            resp.close()
        } finally { try { conn.close() } finally { peer.abort() } }
    }.await()
}

@Test
func serverWriterStreamsChunkedTrailerClosesUnboundedAndValidatesFixedLength(): Unit {
    spawnScoped {
        let (srvWire, cliWire) = MemoryDuplex.pair(capacity: 2048, maxChunk: 3)
        let server = Http1ServerConnection(HttpDuplex(srvWire, srvWire, srvWire))
        try {
            writeAllDirect(cliWire, ByteView("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n"))
            let _ = server.nextRequest().getOrThrow()
            let badHeaders = HttpHeaders.builder().add("Content-Length", "3").build()
            let mismatch = Http1ServerResponse(200, reason: "OK", headers: badHeaders,
                body: Some(Http1MessageBody(Some(2), { => DirectBytesReader(ByteView("no")) })))
            let reserved = @AssertThrows[HttpAssemblyException](server.sendResponse(mismatch))
            @Expect(reserved.code == HttpAssemblyErrorCode.ReservedHeader)
            let streamBody = Http1MessageBody(None, { => DirectBytesReader(ByteView("body")) })
            @Expect(server.sendResponse(Http1ServerResponse(200, reason: "OK", body: Some(streamBody))) == Http1Release.Reusable)
            srvWire.shutdownWrite()
            let expected = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nbody\r\n0\r\n\r\n"
            let got = Array<Byte>(expected.size, repeat: 0)
            readExactDirect(cliWire, got)
            @Expect(got, expected.toArray())
        } finally { try { server.close() } finally { srvWire.abort(); cliWire.abort() } }
        let trailer = HttpTrailer(headers: HttpHeaders.builder().add("Digest", "done").build())
        let rawChunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".toArray()
        let (cWire, sWire) = MemoryDuplex.pair(capacity: 2048, maxChunk: 3)
        let client = HttpClientConnection(HttpOrigin.parse("http://example.com/"), HttpDuplex(cWire, cWire, cWire))
        try {
            writeAllDirect(sWire, ByteView(rawChunked))
            writeAllDirect(sWire, ByteView(encodeHttp1Chunk(ByteView("body"))))
            writeAllDirect(sWire, ByteView(encodeHttp1FinalChunk(trailer: trailer)))
            let resp = client.sendRequest(Http1ClientRequest(HttpMethod("GET")))
            let body = Array<Byte>(4, repeat: 0)
            readExactDirect(resp, body)
            @Expect(body == "body".toArray() && resp.read([0u8]) == 0)
            @Expect(resp.body.trailer.getOrThrow().headers.getFirst("digest"), Some("done"))
            @Expect(resp.release() == Http1Release.Reusable)
        } finally { try { client.close() } finally { sWire.abort() } }
    }.await()
}

private func verifyChunkedCompletionWithLiveCancellationToken(): Unit {
    let (wire, peer) = MemoryDuplex.pair(capacity: 1024)
    let client = HttpClientConnection(HttpOrigin.parse("http://example.com/"), HttpDuplex(wire, wire, wire))
    let stop = CancellationSource()
    let opts = IOOptions(token: stop.token)
    try {
        writeAllDirect(peer, ByteView("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n"))
        let resp = client.sendRequest(Http1ClientRequest(HttpMethod("GET")), options: opts)
        let buf = Array<Byte>(3, repeat: 0)
        @Expect(resp.read(buf, options: opts), 3)
        @Expect(buf == "abc".toArray() && !resp.body.isComplete)
        writeAllDirect(peer, ByteView("0\r\n\r\n"))
        @Expect(resp.read(buf, options: opts), 0)
        @Expect(resp.body.isComplete && resp.isReusable)
        @Expect(resp.release(options: opts) == Http1Release.Reusable)
    } finally { try { client.close() } finally { peer.abort() } }
}

private func verifyCallerInitiatedReadIdleAndTerminationOutcomes(): Unit {
    for (mode in 0..4) {
        let clock = ManualClock()
        let (wire, peer) = MemoryDuplex.pair(capacity: 1024, clock: clock)
        let events = NetworkEventBuffer()
        let policy = HttpRequestPolicy(observer: Some(NetworkObserver(events)))
        let client = HttpClient(HttpRoute(SingleUseW4Route(wire)), poolPolicy: Some(Http1PoolPolicy(policy)))
        try {
            writeAllDirect(peer, ByteView("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n"))
            if (mode == 2) { peer.shutdownWrite() }
            let resp = client.request("http://example.test/", Http1ClientRequest(HttpMethod("GET")))
            clock.advance(Duration.second)
            if (mode == 0) {
                let waiting = spawnScoped {
                    @AssertThrows[IOException](resp.read([0u8], options: IOOptions().withTimeout(5 * Duration.millisecond, clock))).kind
                }
                while (clock.pending == 0) { let _ = spawnScoped { () }.await() }
                clock.advance(5 * Duration.millisecond)
                @Expect(waiting.await(), IOErrorKind.TimedOut)
            } else if (mode == 2) {
                @Expect(@AssertThrows[IOException](resp.read([0u8])).kind, IOErrorKind.UnexpectedEof)
            } else if (mode == 3) {
                let stop = CancellationSource()
                stop.cancel()
                @Expect(@AssertThrows[IOException](resp.read([0u8], options: IOOptions(token: stop.token))).kind, IOErrorKind.Cancelled)
            }
            resp.close()
            resp.close()
            let done = events.drain()
            var bodyEnds = 0
            for (ev in done) { if (let NetworkEventKind.BodyCompleted <- ev.kind) { bodyEnds++ } }
            @Expect(bodyEnds, 1)
        } finally { try { client.close() } finally { peer.abort() } }
    }
}

@Test
func responseBodyIdleTimeoutCancellationEofAndImplicitTransferRefusal(): Unit {
    spawnScoped {
        verifyChunkedCompletionWithLiveCancellationToken()
        verifyCallerInitiatedReadIdleAndTerminationOutcomes()
        let (wire, peer) = MemoryDuplex.pair(capacity: 1024)
        let client = HttpClientConnection(HttpOrigin.parse("http://example.com/"), HttpDuplex(wire, wire, wire))
        try {
            writeAllDirect(peer, ByteView("HTTP/1.1 101 Switching Protocols\r\nUpgrade: ws\r\nConnection: Upgrade\r\n\r\n"))
            let unexpectedSwitch = @AssertThrows[HttpAssemblyException](
                client.sendRequest(Http1ClientRequest(HttpMethod("GET"))))
            @Expect(unexpectedSwitch.code == HttpAssemblyErrorCode.UnsupportedUpgrade)
        } finally { try { client.close() } finally { peer.abort() } }
        let clock = ManualClock()
        let (cWire, sWire) = MemoryDuplex.pair(capacity: 1024, clock: clock)
        try {
            writeAllDirect(sWire, ByteView("HTTP/1.1 403 Forbidden\r\nContent-Length: 6\r\n\r\ndenied"))
            match (connectHttp1(HttpDuplex(cWire, cWire, cWire), HttpOrigin.parse("https://target.test:443/"))) {
                case Http1ConnectResult.Refused(refused) =>
                    let buf = Array<Byte>(6, repeat: 0)
                    readExactDirect(refused, buf)
                    @Expect(refused.head.status == 403u16 && buf == "denied".toArray() && !refused.isReusable)
                    refused.close()
                    @Expect(cWire.isClosed())
                case _ => @Fail("403 CONNECT must not transfer a tunnel")
            }
        } finally { cWire.abort(); sWire.abort() }
    }.await()
}

private func verifyTwoSerializedKeepAliveServerExchanges(): Unit {
    let (cli, srv) = MemoryDuplex.pair(capacity: 4096, maxChunk: 3)
    let server = Http1ServerConnection(HttpDuplex(srv, srv, srv))
    let client = HttpClientConnection(HttpOrigin.parse("http://example.com/"), HttpDuplex(cli, cli, cli))
    try {
        let serving = spawnScoped {
            for (index in 0..2) {
                let req = server.nextRequest().getOrThrow()
                let data = Array<Byte>(3, repeat: 0)
                readExactDirect(req.body, data)
                @Expect(req.body.read([0u8]), 0)
                let rel = server.sendResponse(Http1ServerResponse(200, reason: "OK",
                    body: Some(Http1MessageBody.bytes(ByteView(data)))))
                @Expect(rel == if (index == 0) { Http1Release.Reusable } else { Http1Release.Discarded })
            }
        }
        let first = client.sendRequest(Http1ClientRequest(HttpMethod("POST"),
            body: Some(Http1MessageBody.bytes(ByteView("one")))))
        let b1 = Array<Byte>(3, repeat: 0)
        readExactDirect(first, b1)
        @Expect(b1 == "one".toArray() && first.release() == Http1Release.Reusable)
        let closeHdr = HttpHeaders.builder().add("Connection", "close").build()
        let second = client.sendRequest(Http1ClientRequest(HttpMethod("POST"), headers: closeHdr,
            body: Some(Http1MessageBody.bytes(ByteView("two")))))
        let b2 = Array<Byte>(3, repeat: 0)
        readExactDirect(second, b2)
        @Expect(b2 == "two".toArray() && second.release() == Http1Release.Discarded)
        serving.await()
    } finally { try { client.close(); server.close() } finally { cli.abort(); srv.abort() } }
}

@Test
func serverConnectionSerializesKeepAliveAndUpgradeHandoff(): Unit {
    spawnScoped {
        verifyTwoSerializedKeepAliveServerExchanges()
        let clock = ManualClock()
        let (cli, srv) = MemoryDuplex.pair(capacity: 4096, clock: clock)
        try {
            let serving = spawnScoped {
                let s = Http1ServerConnection(HttpDuplex(srv, srv, srv))
                let req = s.nextRequest().getOrThrow()
                @Expect(req.body.read([0u8]), 0)
                match (s.negotiateUpgrade(req.head,
                    { => Http1HandshakeDecision.Switch("other/1", "") }, options: IOOptions())) {
                    case Http1HandshakeResult.Switched(switched) =>
                        try { writeAllDirect(switched.writer, ByteView("session")) } finally { switched.close() }
                    case _ => @Fail("Expected server negotiated upgrade")
                }
            }
            let hdr = HttpHeaders.builder().add("Connection", "Upgrade")
                .add("Upgrade", "other/1, WebSocket").add("Upgrade", "fallback").build()
            let res = upgradeHttp1(HttpDuplex(cli, cli, cli), HttpOrigin.parse("http://example.com/"),
                request: Http1ClientRequest(HttpMethod("GET"), headers: hdr))
            match (res) {
                case Http1UpgradeResult.Upgraded(_, proto, duplex, _) =>
                    @Expect(proto.toAsciiLower(), "other/1")
                    let idleReader = duplex.readerWithStreamReadIdle(
                        policy: NetworkTimeoutPolicy(streamReadIdle: Some(5 * Duration.millisecond)))
                    let got = Array<Byte>(7, repeat: 0)
                    readExactDirect(idleReader, got)
                    @Expect(got, "session".toArray())
                    duplex.close()
                case _ => @Fail("Expected 101 upgrade transfer")
            }
            serving.await()
        } finally { cli.abort(); srv.abort() }
    }.await()
}
