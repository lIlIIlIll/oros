/* Adapted from Wirestack d496a242 src/internal/http1/request_writer_test.cj
 * (Apache-2.0). Observe the actual transport, not an internal commit flag. */
package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.io.{DirectBytesReader, IOErrorKind, IOException, readExactDirect, writeAllDirect}
@When[test]
import oros.testing.MemoryDuplex
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func checkUploadBytes(wire: MemoryDuplex, peer: MemoryDuplex, expected: String): Unit {
    wire.shutdownWrite()
    let bytes = Array<Byte>(expected.size, repeat: 0)
    readExactDirect(peer, bytes)
    @Expect(bytes, expected.toArray())
    @Expect(peer.read([0u8]), 0)
}

@When[test]
private func withUploadWire(chunk: Int64, run: (HttpClientConnection, MemoryDuplex, MemoryDuplex) -> Unit): Unit {
    spawnScoped {
        let (wire, peer) = MemoryDuplex.pair(capacity: 1024, maxChunk: chunk)
        try {
            // Borrow the wire so even the failed exchange's exact prefix can be drained.
            let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/upload"),
                HttpDuplex(wire, wire, wire), ownership: Http1ConnectionOwnership.Borrowed)
            try { run(connection, wire, peer) } finally { connection.close() }
        } finally {
            try { wire.abort() } finally { peer.abort() }
        }
    }.await()
}

@When[test]
@Test
class Http1UploadParityTest {
    @TestCase
    func fixedUploadSurvivesTwoByteWrites(): Unit {
        withUploadWire(2, { connection, wire, peer =>
            writeAllDirect(peer, ByteView("HTTP/1.1 204 No Content\r\n\r\n"))
            let body = Http1MessageBody.bytes(ByteView("data"))
            let response = connection.sendRequest(Http1ClientRequest(HttpMethod("POST"), body: Some(body)))
            @Expect(response.head.status, 204)
            @Expect(response.release() == Http1Release.Reusable)
            checkUploadBytes(wire, peer, "POST /upload HTTP/1.1\r\nHost: example.test\r\nContent-Length: 4\r\n\r\ndata")
        })
    }

    @TestCase
    func unknownUploadWritesOneCanonicalTerminatorAcrossShortWrites(): Unit {
        withUploadWire(3, { connection, wire, peer =>
            writeAllDirect(peer, ByteView("HTTP/1.1 204 No Content\r\n\r\n"))
            let body = Http1MessageBody(None, { => DirectBytesReader(ByteView("chunk")) })
            let response = connection.sendRequest(Http1ClientRequest(HttpMethod("POST"), body: Some(body)))
            @Expect(response.head.status, 204)
            @Expect(response.release() == Http1Release.Reusable)
            checkUploadBytes(wire, peer,
                "POST /upload HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nchunk\r\n0\r\n\r\n")
        })
    }

    @TestCase
    func prematureUploadEofKeepsOnlyCommittedPayloadProgress(): Unit {
        withUploadWire(2, { connection, wire, peer =>
            let body = Http1MessageBody(Some(3), { => DirectBytesReader(ByteView("no")) })
            let request = Http1ClientRequest(HttpMethod("POST"), body: Some(body))
            let failure = @AssertThrows[IOException](connection.sendRequest(request))
            @Expect(failure.kind == IOErrorKind.UnexpectedEof && failure.transferred == 2)
            @Expect(!connection.isReusable)
            checkUploadBytes(wire, peer, "POST /upload HTTP/1.1\r\nHost: example.test\r\nContent-Length: 3\r\n\r\nno")
        })
    }
}
