/* Adapted from Wirestack d496a242, src/internal/http2/client_connection_test.cj
 * (Apache-2.0). The peer must return stream credit to finish the POST. */
package oros.http

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.h2.Http2Limits
import oros.io.{IOOptions, readExactDirect, writeAllDirect}
import oros.testing.MemoryDuplex
import oros.time.Clock
import std.unittest.*
import std.unittest.testmacro.*

private class UploadRoute <: HttpConnectionAssembly {
    private let local: MemoryDuplex
    init(local: MemoryDuplex) { this.local = local }
    public prop clock: Clock { get() { local.clock } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        HttpDuplex(local, local, local)
    }
}

private func echoFlowControlledUpload(server: Http2Connection): Array<Byte> {
    let stream = server.acceptRequest()
    try {
        let reader = stream.reader()
        let bytes = Array<Byte>(16, repeat: 0)
        let prefix = reader.read(bytes, options: IOOptions())
        @Assert(prefix > 0 && prefix <= 3)
        readExactDirect(reader, bytes.slice(prefix, bytes.size - prefix))
        @Expect(reader.read([0u8], options: IOOptions()), 0)
        @Expect(stream.isPeerEnded && stream.bufferedBytes == 0)
        server.sendResponseHead(stream, 200, regular: [("content-length", "16")])
        writeAllDirect(stream.output(), ByteView(bytes))
        stream.endLocalStream()
        bytes
    } finally { stream.close() }
}

@Test
func completeHttp2UploadNeedsPeerCreditAndClosesTheStream(): Unit {
    spawnScoped {
        let (local, peer) = MemoryDuplex.pair(capacity: 65536, maxChunk: 11)
        let server = Http2Connection.server(HttpDuplex(peer, peer, peer), limits: Http2Limits(initialWindowSize: 3u32))
        let client = Http2Client(HttpRoute(UploadRoute(local)))
        try {
            server.start()
            let echoed = spawnScoped { echoFlowControlledUpload(server) }
            let body = Http1MessageBody.bytes(ByteView("streamed-request"))
            let response = client.request("http://example.test/echo", Http1ClientRequest(HttpMethod("POST"), body: Some(body)))
            try {
                @Expect(response.awaitResponse().status == 200 && response.isLocallyEnded)
                let bytes = Array<Byte>(16, repeat: 0)
                let reader = response.reader()
                readExactDirect(reader, bytes)
                @Expect(reader.read([0u8], options: IOOptions()), 0)
                @Expect(bytes, "streamed-request".toArray())
                @Expect(echoed.await(), bytes)
            } finally { response.close() }
            @Expect(response.flow.activeStreamCount, 0)
            @Expect(client.observationSnapshot().streamLeases, 0)
        } finally {
            try { client.close() } finally { server.abort() }
        }
    }.await()
}
