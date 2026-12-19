/* Adapted from Wirestack d496a242 src/internal/http2/{client_connection,server_mapping}_test.cj
 * (Apache-2.0). Both endpoints run the real parser and writer. */
package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.http.h2.Http2ErrorCode
@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
@When[test]
import oros.testing.MemoryDuplex
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func withParityConnections(admission: HttpServerAdmission, run: (Http2Connection, Http2Connection) -> Unit): Unit {
    spawnScoped {
        let (local, remote) = MemoryDuplex.pair(capacity: 65536, maxChunk: 13)
        let client = Http2Connection.client(HttpDuplex(local, local, local))
        let server = Http2Connection.server(HttpDuplex(remote, remote, remote), generation: Some(admission.current()))
        try {
            server.start()
            client.start()
            client.awaitReady()
            server.awaitReady()
            run(client, server)
        } finally {
            try { client.abort() } finally { server.abort() }
        }
    }.await()
}

@When[test]
@Test
func peerResetLeavesConcurrentResponseAndNewRequestsUsable(): Unit {
    withParityConnections(HttpServerAdmission(), { client, server =>
        let failed = client.openRequest("GET", "http", "example.test", "/reset", endStreamOnHeaders: true)
        let sibling = client.openRequest("GET", "http", "example.test", "/ok", endStreamOnHeaders: true)
        let first = server.acceptRequest()
        let second = server.acceptRequest()
        @Expect(first.id.value == failed.id.value && second.id.value == sibling.id.value)
        server.resetStream(first, code: Http2ErrorCode.Cancel)
        let error = @AssertThrows[IOException](failed.awaitResponse())
        @Expect(error.kind == IOErrorKind.BrokenPipe && error.transferred == 0)
        @Expect(match (failed.endpoint) { case Some(Http2StreamEnding.Reset(Cancel)) => true; case _ => false })
        server.sendResponseHead(second, 200)
        writeAllDirect(second.output(), ByteView("ok"))
        second.endLocalStream()
        @Expect(sibling.awaitResponse().status, 200)
        let reader = sibling.reader()
        let bytes = [0u8, 0u8]
        readExactDirect(reader, bytes)
        @Expect(bytes == "ok".toArray() && reader.read(bytes, options: IOOptions()) == 0)
        failed.close()
        sibling.close()
        @Expect(sibling.flow.activeStreamCount, 0)
        let next = client.openRequest("GET", "http", "example.test", "/next", endStreamOnHeaders: true)
        let third = server.acceptRequest()
        @Expect(third.id.value == 5u32 && next.id.value == third.id.value)
        server.sendResponseHead(third, 204, endStreamOnHeaders: true)
        @Expect(next.awaitResponse().status, 204)
        next.close()
    })
}

@When[test]
@Test
func partialServerReadRetainsWholeDataChargeUntilLastByte(): Unit {
    let limits = Http2ManagedDataLimits(receiveBytes: 4u64)
    let admission = HttpServerAdmission(outboundLimits: Http2OutboundLimits(managedData: Some(limits)))
    withParityConnections(admission, { client, server =>
        let upload = client.openRequest("POST", "http", "example.test", "/upload")
        let incoming = server.acceptRequest()
        writeAllDirect(upload.output(), ByteView([1u8, 2u8, 3u8, 4u8]))
        // A later HEADERS is an ordered reader fence after the DATA frame.
        let fence = client.openRequest("GET", "http", "example.test", "/fence", endStreamOnHeaders: true)
        let received = server.acceptRequest()
        @Expect(received.id.value, fence.id.value)
        let other = Http2OutboundOwner("other.test", 80, false)
        @Expect(incoming.bufferedBytes == 4 && admission.outbound.tryReceive(other, 1u64).isNone())
        let buffer = [0u8, 0u8]
        let reader = incoming.reader()
        @Expect(reader.read(buffer, options: IOOptions()) == 2 && buffer == [1u8, 2u8])
        @Expect(incoming.bufferedBytes == 2 && admission.outbound.tryReceive(other, 1u64).isNone())
        @Expect(reader.read(buffer, options: IOOptions()) == 2 && buffer == [3u8, 4u8])
        let recovered = admission.outbound.tryReceive(other, 4u64).getOrThrow()
        try {
            incoming.close()
            @Expect(admission.outbound.tryReceive(other, 1u64).isNone())
        } finally { recovered.release() }
        received.close()
        upload.close()
        fence.close()
    })
}
