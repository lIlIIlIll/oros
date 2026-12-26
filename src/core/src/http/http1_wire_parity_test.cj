/* Adapted from Wirestack d496a242 src/internal/http1/{serializer,client_connection,response_reader}_test.cj
 * (Apache-2.0). The assembly owns Host and framing. EOF alone never returns an Oros lease. */
package oros.http

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{IOOptions, readExactDirect, writeAllDirect}
import oros.testing.MemoryDuplex
import std.unittest.*
import std.unittest.testmacro.*

private func withMessageWire(run: (MemoryDuplex, MemoryDuplex) -> Unit): Unit {
    spawnScoped {
        let (wire, peer) = MemoryDuplex.pair(capacity: 2048, maxChunk: 2)
        try { run(wire, peer) } finally { try { wire.abort() } finally { peer.abort() } }
    }.await()
}

private func checkMessageEnd(wire: MemoryDuplex, peer: MemoryDuplex, text: String): Unit {
    wire.shutdownWrite()
    let actual = Array<Byte>(text.size, repeat: 0)
    readExactDirect(peer, actual)
    @Expect(actual, text.toArray())
    @Expect(peer.read([0u8]), 0)
}

private func readMessageText(response: Http1Response, expected: String): Unit {
    let bytes = Array<Byte>(expected.size, repeat: 0)
    readExactDirect(response, bytes)
    @Expect(bytes, expected.toArray())
    @Expect(response.read([0u8]), 0)
    @Expect(response.body.bodyBytesRead, expected.size)
}

@Test
class Http1WireParityTest {
    @TestCase
    func originAndAbsoluteTargetsKeepTheOriginalAuthorityOnShortWrites(): Unit {
        for (forward in [false, true]) {
            withMessageWire { wire, peer =>
                let origin = HttpOrigin.parse(if (forward) { "http://Example.com:8080/path?q=1" }
                    else { "https://Example.com:8443/path?q=1" })
                let client = HttpClientConnection(origin, HttpDuplex(wire, wire, wire),
                    ownership: Http1ConnectionOwnership.Borrowed)
                let headers = if (forward) { HttpHeaders() } else {
                    HttpHeaders(entries: [HttpHeader("Accept", "text/plain")])
                }
                let request = Http1ClientRequest(HttpMethod("GET"), headers: headers)
                writeAllDirect(peer, ByteView("HTTP/1.1 204 No Content\r\n\r\n"))
                let response = if (forward) {
                    client.exchange(origin, request, IOOptions(), forwarding: Some(Http1ProxyRequest(true, None)))
                } else { client.sendRequest(request) }
                @Expect(response.head.status, 204)
                @Expect(response.release() == Http1Release.Reusable)
                let expected = if (forward) {
                    "GET http://Example.com:8080/path?q=1 HTTP/1.1\r\nHost: Example.com:8080\r\n\r\n"
                } else { "GET /path?q=1 HTTP/1.1\r\nHost: Example.com:8443\r\nAccept: text/plain\r\n\r\n" }
                checkMessageEnd(wire, peer, expected)
                client.close()
            }
        }
    }

    @TestCase
    func reservedHostRefusalsPrecedeTheOnlyOrderedRequest(): Unit {
        withMessageWire { wire, peer =>
            let origin = HttpOrigin.parse("http://example.com/")
            let client = HttpClientConnection(origin, HttpDuplex(wire, wire, wire),
                ownership: Http1ConnectionOwnership.Borrowed)
            let host = HttpHeader("Host", "example.com")
            for (entries in [[host, host], [HttpHeader("hOsT", "other.test")]]) {
                let invalid = Http1ClientRequest(HttpMethod("GET"), headers: HttpHeaders(entries: entries))
                let failure = @AssertThrows[HttpAssemblyException](client.sendRequest(invalid))
                @Expect(failure.code == HttpAssemblyErrorCode.ReservedHeader && client.isReusable)
            }
            let ordered = HttpHeaders(entries: [HttpHeader("X-Value", "one"), HttpHeader("X-Value", "two")])
            let body = Http1MessageBody.bytes(ByteView("abc"))
            writeAllDirect(peer, ByteView("HTTP/1.1 204 No Content\r\n\r\n"))
            let response = client.sendRequest(Http1ClientRequest(HttpMethod("POST"), headers: ordered, body: Some(body)))
            @Expect(response.release() == Http1Release.Reusable)
            checkMessageEnd(wire, peer,
                "POST / HTTP/1.1\r\nHost: example.com\r\nX-Value: one\r\nX-Value: two\r\nContent-Length: 3\r\n\r\nabc")
            client.close()
        }
    }

    @TestCase
    func invalidResponsesDoNotCommitOrConsumeThePendingRequest(): Unit {
        withMessageWire { wire, peer =>
            let server = Http1ServerConnection(HttpDuplex(wire, wire, wire), ownership: Http1ConnectionOwnership.Borrowed)
            writeAllDirect(peer, ByteView("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n"))
            let request = server.nextRequest().getOrThrow()
            @Expect(request.body.read([0u8], options: IOOptions()), 0)
            for (status in [99u16, 1000u16]) {
                let _ = @AssertThrows[IllegalArgumentException](server.sendResponse(Http1ServerResponse(status)))
            }
            let injected = Http1ServerResponse(200, reason: "OK\r\nInjected")
            let _ = @AssertThrows[IllegalArgumentException](server.sendResponse(injected))
            let reserved = HttpHeaders(entries: [HttpHeader("Content-Length", "1")])
            let invalid = Http1ServerResponse(204, reason: "No Content", headers: reserved)
            let failed = @AssertThrows[HttpAssemblyException](server.sendResponse(invalid))
            @Expect(failed.code == HttpAssemblyErrorCode.ReservedHeader)
            let headers = HttpHeaders(entries: [HttpHeader("X-Test", "yes")])
            let body = Http1MessageBody.bytes(ByteView("ok"))
            let response = Http1ServerResponse(200, reason: "OK", headers: headers, body: Some(body))
            @Expect(server.sendResponse(response) == Http1Release.Reusable)
            checkMessageEnd(wire, peer, "HTTP/1.1 200 OK\r\nX-Test: yes\r\nContent-Length: 2\r\n\r\nok")
            server.close()
        }
    }

    @TestCase
    func bodyEofStillNeedsReleaseBeforeTheNextTarget(): Unit {
        withMessageWire { wire, peer =>
            let first = HttpOrigin.parse("http://example.com/one")
            let next = HttpOrigin.parse("http://example.com/two")
            let client = HttpClientConnection(first, HttpDuplex(wire, wire, wire),
                ownership: Http1ConnectionOwnership.Borrowed)
            let get = Http1ClientRequest(HttpMethod("GET"))
            writeAllDirect(peer, ByteView("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nokHTTP/1.1 204 No Content\r\n\r\n"))
            let response = client.sendRequest(get)
            for (atEof in [false, true]) {
                if (atEof) { readMessageText(response, "ok") }
                let failure = @AssertThrows[HttpAssemblyException](client.exchange(next, get, IOOptions()))
                @Expect(failure.code == HttpAssemblyErrorCode.MessageFailed && !client.isReusable)
            }
            @Expect(response.release() == Http1Release.Reusable && client.isReusable)
            let second = client.exchange(next, get, IOOptions())
            @Expect(second.head.status == 204 && second.release() == Http1Release.Reusable)
            checkMessageEnd(wire, peer, "GET /one HTTP/1.1\r\nHost: example.com\r\n\r\n" +
                "GET /two HTTP/1.1\r\nHost: example.com\r\n\r\n")
            client.close()
        }
    }

    @TestCase
    func earlyBodyCloseAndPeerCloseBothRetireTheOwnedWire(): Unit {
        for (early in [true, false]) {
            withMessageWire { wire, peer =>
                let client = HttpClientConnection(HttpOrigin.parse("http://example.test/"), HttpDuplex(wire, wire, wire))
                let head = if (early) { "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\ndata" }
                    else { "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok" }
                writeAllDirect(peer, ByteView(head))
                let response = client.sendRequest(Http1ClientRequest(HttpMethod("GET")))
                if (early) {
                    @Expect(response.body.bodyBytesRead, 0)
                    response.close()
                } else {
                    readMessageText(response, "ok")
                    @Expect(response.release() == Http1Release.Discarded)
                }
                @Expect(wire.isClosed() && response.isClosed() && !client.isReusable)
                let failed = @AssertThrows[HttpAssemblyException](client.sendRequest(Http1ClientRequest(HttpMethod("GET"))))
                @Expect(failed.code == HttpAssemblyErrorCode.MessageFailed)
                client.close()
            }
        }
    }

    @TestCase
    func streamingResponseBoundsEachChunkNotTheWholeMessage(): Unit {
        withMessageWire { wire, peer =>
            let client = HttpClientConnection(HttpOrigin.parse("http://example.test/"), HttpDuplex(wire, wire, wire),
                limits: HttpLimits(maxBodyBytes: 2))
            writeAllDirect(peer, ByteView("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nab\r\n2\r\ncd\r\n0\r\n\r\n"))
            let response = client.sendRequest(Http1ClientRequest(HttpMethod("GET")))
            readMessageText(response, "abcd")
            @Expect(response.release() == Http1Release.Reusable)
            client.close()
        }
    }
}
