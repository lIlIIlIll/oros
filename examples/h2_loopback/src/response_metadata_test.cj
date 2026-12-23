package oros_h2_loopback

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, Http2Connection, Http2ConnectionLimits, Http2ResponsePolicy,
    HttpAdaptiveResponse, HttpClientConnection, HttpDuplex, HttpMethod, HttpOrigin, HttpResponseMetadata}
import oros.io.{DirectMemoryStream, IOOptions, pipeDirect, readExactDirect, writeAllDirect}
import oros.testing.MemoryDuplex
import std.unittest.*
import std.unittest.testmacro.*

private func checkHeads(snapshot: HttpResponseMetadata): Unit {
    @Expect(snapshot.head.status, 200u16)
    @Expect(snapshot.head.headers.getFirst("x-result"), Some("ok"))
    @Expect(snapshot.head.headers.getFirst("link").isNone())
    @Expect(snapshot.head.headers.getFirst("digest").isNone())
    @Expect(snapshot.informationalCount, 2)
    let interim = snapshot.interim.getOrThrow()
    @Assert(interim.size, 2)
    @Expect(interim[0].status, 100u16)
    @Expect(interim[1].status, 103u16)
    @Expect(interim[1].headers.getFirst("link"), Some("</style.css>"))
    interim[0] = snapshot.head
}

private func checkTrailer(response: HttpAdaptiveResponse, before: HttpResponseMetadata): Unit {
    @Expect(before.trailer.isNone())
    let after = response.metadata().getOrThrow()
    checkHeads(after)
    @Expect(after.trailer.getOrThrow().headers.getFirst("digest"), Some("done"))
}

@Test
func chunkedMetadataNeverConsumesTheHttp1Body(): Unit {
    spawnScoped {
        let (incoming, peer) = pipeDirect(2048)
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/"),
            HttpDuplex(incoming, DirectMemoryStream(), incoming))
        try {
            writeAllDirect(peer, ByteView("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: </style.css>\r\n\r\n" +
                "HTTP/1.1 200 OK\r\nX-Result: ok\r\nTransfer-Encoding: chunked\r\nTrailer: digest\r\n\r\n" +
                "3\r\nabc\r\n0\r\ndigest: done\r\n\r\n"))
            let wire = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
            let response = HttpAdaptiveResponse.Http1(wire)
            let before = response.metadata().getOrThrow()
            checkHeads(before)
            @Expect(before.head.reason, Some("OK"))
            @Expect(before.head.declaredContentLength.isNone())
            @Expect(wire.body.bodyBytesRead, 0)
            let body = [0u8, 0u8, 0u8]
            readExactDirect(wire, body)
            @Expect(body, "abc".toArray())
            @Expect(wire.read([0u8]), 0)
            checkTrailer(response, before)
            wire.close()
        } finally { try { connection.close() } finally { peer.abort() } }
    }.await()
}

@Test
func http2MetadataSeparatesPseudoFieldsAndTrailerFromTheFinalHead(): Unit {
    spawnScoped {
        let (local, remote) = MemoryDuplex.pair(capacity: 65536, maxChunk: 13)
        let policy = Http2ResponsePolicy(retainInformational: true, maxDeclaredResponseBytes: Some(3))
        let limits = Http2ConnectionLimits(policy, base: Http2ConnectionLimits(maxConcurrentStreams: 2u32))
        let connection = Http2Connection.client(HttpDuplex(local, local, local), connectionLimits: limits)
        let server = Http2Connection.server(HttpDuplex(remote, remote, remote))
        try {
            server.start()
            connection.start()
            connection.awaitReady()
            server.awaitReady()
            let stream = connection.openRequest("GET", "https", "example.test", "/", endStreamOnHeaders: true)
            let response = HttpAdaptiveResponse.Http2(stream)
            let request = server.acceptRequest()
            server.sendInformational(request, 100)
            server.sendInformational(request, 103, regular: [("link", "</style.css>")])
            @Expect(response.metadata().isNone())
            server.sendResponseHead(request, 200, regular: [("content-length", "3"), ("x-result", "ok")])
            @Assert(stream.awaitResponse().status, 200)
            let before = response.metadata().getOrThrow()
            checkHeads(before)
            @Expect(before.head.reason.isNone() && before.head.declaredContentLength == Some(3))
            @Expect(before.head.headers.size, 2)
            for (part in ["a", "bc"]) { writeAllDirect(request.output(), ByteView(part)) }
            request.endLocalStream()
            let bytes = [0u8, 0u8, 0u8]
            readExactDirect(stream.reader(), bytes)
            @Expect(bytes, "abc".toArray())
            @Expect(stream.reader().read([0u8], options: IOOptions()), 0)
            let after = response.metadata().getOrThrow()
            checkHeads(after)
            @Expect(after.trailer.isNone())
            stream.close()
        } finally { try { connection.abort() } finally { server.abort() } }
    }.await()
}
