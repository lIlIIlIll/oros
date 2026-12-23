/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/http/message_test.cj and src/internal/http1/{response_reader,server_reader,server_writer}_test.cj.
 * Use the same published metadata as the HTTP/2 consumer. */
package oros.http

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{DirectBytesReader, IOOptions, readExactDirect, writeAllDirect}
import oros.net.{NetworkEventBuffer, NetworkObserver}
import oros.testing.MemoryDuplex
import oros.time.Clock
import std.unittest.*
import std.unittest.testmacro.*

private class ObservedResponseRoute <: HttpConnectionAssembly {
    ObservedResponseRoute(private let wire: MemoryDuplex) {}
    public prop clock: Clock { get() { wire.clock } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        HttpDuplex(wire, wire, wire)
    }
}

@Test
func informationalSnapshotDoesNotCompleteOrAbandonTheFixedBody(): Unit {
    spawnScoped {
        let (wire, peer) = MemoryDuplex.pair(capacity: 2048, maxChunk: 5)
        let events = NetworkEventBuffer()
        let policy = HttpRequestPolicy(observer: Some(NetworkObserver(events)))
        let client = HttpClient(HttpRoute(ObservedResponseRoute(wire)), poolPolicy: Some(Http1PoolPolicy(policy)))
        try {
            writeAllDirect(peer, ByteView("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-Test: yes\r\n\r\n"))
            let response = client.request("http://example.test/", Http1ClientRequest(HttpMethod("POST")))
            let view = HttpAdaptiveResponse.Http1(response).metadata().getOrThrow()
            @Assert(view.informationalCount, 1)
            @Expect(view.interim.getOrThrow()[0].status, 100u16)
            @Expect(view.head.status == 200 && view.head.declaredContentLength == Some(5))
            @Expect(view.head.headers.getFirst("x-test"), Some("yes"))
            @Expect(response.body.bodyBytesRead, 0)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 1)
            writeAllDirect(peer, ByteView("hello"))
            let text = Array<Byte>(5, repeat: 0)
            readExactDirect(response, text)
            @Expect(text, "hello".toArray())
            @Expect(response.read([0u8]), 0)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 1)
            for (event in events.drain()) {
                if (let BodyCompleted <- event.kind) { @Fail("EOF alone retired the request") }
            }
            @Expect(response.release() == Http1Release.Reusable)
            response.close()
            var completions = 0
            for (event in events.drain()) {
                if (let BodyCompleted <- event.kind) {
                    @Expect(match (event.outcome) { case Succeeded => true; case _ => false })
                    completions++
                }
            }
            @Expect(completions, 1)
            @Expect(client.requestSnapshot().getOrThrow().activeRequests, 0)
        } finally { try { client.close() } finally { peer.abort() } }
    }.await()
}

@Test
func requestTrailerFollowsItsChunkAndDoesNotConsumeTheNextHead(): Unit {
    spawnScoped {
        let (wire, peer) = MemoryDuplex.pair(capacity: 2048, maxChunk: 4)
        let server = Http1ServerConnection(HttpDuplex(wire, wire, wire))
        try {
            writeAllDirect(peer, ByteView("POST /upload HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\n"))
            writeAllDirect(peer, ByteView(encodeHttp1Chunk(ByteView("body"))))
            let trailer = HttpTrailer(headers: HttpHeaders.builder().add("Digest", "done").build())
            writeAllDirect(peer, ByteView(encodeHttp1FinalChunk(trailer: trailer)))
            writeAllDirect(peer, ByteView("GET /next HTTP/1.1\r\nHost: example.com\r\n\r\n"))
            let request = server.nextRequest().getOrThrow()
            @Expect(request.body.trailer.isNone() && !request.head.headers.contains("digest"))
            let payload = Array<Byte>(4, repeat: 0)
            readExactDirect(request.body, payload)
            @Expect(payload, "body".toArray())
            @Expect(request.body.read([0u8], options: IOOptions()), 0)
            @Expect(request.body.trailer.getOrThrow().headers.getFirst("digest"), Some("done"))
            @Assert(server.sendResponse(Http1ServerResponse(204)) == Http1Release.Reusable)
            @Expect(server.nextRequest().getOrThrow().head.target, "/next")
        } finally { try { server.close() } finally { wire.abort(); peer.abort() } }
    }.await()
}

private func checkPartialResponse(body: Http1MessageBody, limits: HttpLimits, expected: String): Unit {
    let (wire, peer) = MemoryDuplex.pair(capacity: 2048, maxChunk: 2)
    let server = Http1ServerConnection(HttpDuplex(wire, wire, wire), limits: limits, readSize: 2)
    try {
        writeAllDirect(peer, ByteView("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n"))
        let _ = server.nextRequest().getOrThrow()
        let result = server.sendResponse(Http1ServerResponse(200, reason: "OK", body: Some(body)))
        @Expect(result == Http1Release.Reusable && server.isReusable)
        wire.shutdownWrite()
        let bytes = Array<Byte>(expected.size, repeat: 0)
        readExactDirect(peer, bytes)
        @Expect(bytes, expected.toArray())
        @Expect(peer.read([0u8]), 0)
    } finally { try { server.close() } finally { wire.abort(); peer.abort() } }
}

@Test
func fixedResponseOnTwoByteWritesHasExactlyOneDeclaredPayload(): Unit {
    spawnScoped {
        checkPartialResponse(Http1MessageBody.bytes(ByteView("data")), HttpLimits(),
            "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\ndata")
    }.await()
}

@Test
func unknownResponseCanExceedThePerChunkBoundWithoutExceedingEitherChunk(): Unit {
    spawnScoped {
        let source = Http1MessageBody(None, { => DirectBytesReader(ByteView("abcd")) })
        checkPartialResponse(source, HttpLimits(maxBodyBytes: 2),
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nab\r\n2\r\ncd\r\n0\r\n\r\n")
    }.await()
}
