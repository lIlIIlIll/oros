/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/http/{body,message}_test.cj and src/internal/http2/client_mapping_test.cj.
 * Exercise the borrowed reader on both protocols, not a compatibility stream. */
package oros.http

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.h2.HpackDecoder
import oros.io.{DirectMemoryStream, IOErrorKind, IOException, IOOptions,
    pipeDirect, readExactDirect, writeAllDirect}
import std.unittest.*
import std.unittest.testmacro.*

private func withBorrowedUpload(text: String, run: (Http1MessageBody) -> Unit): Unit {
    spawnScoped {
        let (reader, writer) = pipeDirect(32)
        try {
            writeAllDirect(writer, ByteView(text))
            writer.close()
            let descriptor = Http1MessageBody(Some(4), { => reader })
            run(descriptor)
            @Expect(!reader.isClosed())
            if (text.size > 4) {
                let tail = Array<Byte>(text.size - 4, repeat: 0)
                readExactDirect(reader, tail)
                @Expect(tail, text[4..text.size].toArray())
            }
            @Expect(reader.read([0u8]), 0)
            reader.close()
            let error = @AssertThrows[IOException](reader.read([0u8]))
            @Expect(error.kind == IOErrorKind.Closed && error.transferred == 0)
        } finally { try { reader.abort() } finally { writer.abort() } }
    }.await()
}

@Test
func openingABorrowedReaderDoesNotTransferItsCloseAuthority(): Unit {
    spawnScoped {
        let (owner, writer) = pipeDirect(4)
        try {
            writeAllDirect(writer, ByteView("x"))
            let borrowed = Http1MessageBody(Some(1), { => owner }).open()
            owner.close()
            let failure = @AssertThrows[IOException](borrowed.read([0u8], options: IOOptions()))
            @Expect(failure.kind == IOErrorKind.Closed && failure.transferred == 0)
        } finally { try { owner.abort() } finally { writer.abort() } }
    }.await()
}

private func uploadConnection(output: DirectMemoryStream): HttpClientConnection {
    let (input, writer) = pipeDirect(128)
    try { writeAllDirect(writer, ByteView("HTTP/1.1 204 No Content\r\n\r\n")) } finally { writer.close() }
    HttpClientConnection(HttpOrigin.parse("https://Example.com/upload"), HttpDuplex(input, output, input))
}

@Test
func fixedHttp1UploadBorrowsOnlyItsDeclaredRangeAndFailsOnShortInput(): Unit {
    for (text in ["bad", "dataNEXT"]) {
        withBorrowedUpload(text) { body =>
            let output = DirectMemoryStream()
            let connection = uploadConnection(output)
            try {
                let request = Http1ClientRequest(HttpMethod("POST"), body: Some(body))
                if (text.size < 4) {
                    let error = @AssertThrows[IOException](connection.sendRequest(request))
                    @Expect(error.kind == IOErrorKind.UnexpectedEof && error.transferred == 3)
                    @Expect(!connection.isReusable)
                } else {
                    @Expect(connection.sendRequest(request).release() == Http1Release.Reusable)
                }
                let prefix = if (text.size < 4) { "bad" } else { "data" }
                let wire = "POST /upload HTTP/1.1\r\nHost: Example.com\r\nContent-Length: 4\r\n\r\n${prefix}"
                @Expect(output.toArray(), wire.toArray())
            } finally { connection.close() }
        }
    }
}

private func openMappedUpload(peer: ConnectionFixture, request: Http1ClientRequest): Http2Stream {
    let origin = HttpOrigin.parse("https://Example.com/upload")
    let outgoing = adaptiveH2Request(origin, request)
    peer.connection.tryOpenPooledRequest(outgoing, IOOptions()).getOrThrow()
}

@Test
func shortHttp2UploadReportsOnlySentDataAndRetiresOnlyItsStream(): Unit {
    withBorrowedUpload("bad") { descriptor =>
        let peer = ConnectionFixture(true)
        try {
            peer.start()
            peer.handshake()
            let upload = openMappedUpload(peer, Http1ClientRequest(HttpMethod("POST"), body: Some(descriptor)))
            let failure = @AssertThrows[IOException](finishAdaptiveH2Exchange(upload, Some(descriptor), IOOptions(), { => () }))
            @Expect(failure.kind == IOErrorKind.UnexpectedEof && failure.transferred == 3)
            let data = peer.nextFrame(0u8)
            @Expect(data.header.streamId.value == upload.id.value && !data.header.flags.isEndStream())
            @Expect(data.payload, "bad".toArray())
            @Expect(peer.nextFrame(3u8).header.streamId.value, upload.id.value)
            let next = peer.connection.openRequest("GET", "https", "Example.com", "/next", endStreamOnHeaders: true)
            peer.respondScoped(next.id, 204, [])
            @Expect(next.awaitResponse().status, 204)
            next.close()
        } finally { peer.close() }
    }
}

private func sendMappedUpload(peer: ConnectionFixture, request: Http1ClientRequest, expected: String): Unit {
    let upload = openMappedUpload(peer, request)
    let attempt = spawnScoped { finishAdaptiveH2Exchange(upload, request.body, IOOptions(), { => () }) }
    let headers = peer.nextFrame(1u8)
    let head = validateHttp2RequestHead(HpackDecoder().decode(headers.payload), headers.header.streamId)
    @Expect(head.method == "POST" && head.scheme == "https" && head.authority == "Example.com")
    @Expect(head.path, "/upload")
    @Expect(head.fields.first("content-length"), Some(expected.size.toString()))
    @Expect(head.fields.first("content-type"), request.headers.getFirst("content-type"))
    let data = peer.nextFrame(0u8)
    @Expect(data.header.streamId.value == upload.id.value && !data.header.flags.isEndStream())
    @Expect(data.payload, expected.toArray())
    let fin = peer.nextFrame(0u8)
    @Expect(fin.header.streamId.value == upload.id.value && fin.header.flags.isEndStream() && fin.payload.isEmpty())
    peer.respondScoped(upload.id, 204, [])
    @Expect(attempt.await().metadata().getOrThrow().head.status, 204u16)
    upload.close()
}

@Test
func fixedHttp2UploadLeavesTheBorrowedSuffixUnread(): Unit {
    withBorrowedUpload("dataNEXT") { descriptor =>
        let peer = ConnectionFixture(true)
        try {
            peer.start()
            peer.handshake()
            sendMappedUpload(peer, Http1ClientRequest(HttpMethod("POST"), body: Some(descriptor)), "data")
        } finally { peer.close() }
    }
}

@Test
func oneRequestSnapshotKeepsItsHeadersAndBytesAcrossProtocols(): Unit {
    let fields = [HttpHeader("Content-Type", "text/plain")]
    let bytes = "payload".toArray()
    let request = Http1ClientRequest(HttpMethod("POST"), headers: HttpHeaders(entries: fields),
        body: Some(Http1MessageBody.snapshot(ByteView(bytes))))
    fields[0] = HttpHeader("Changed", "changed")
    bytes[0] = b'X'
    @Expect(request.method, HttpMethod("POST"))
    @Expect(request.body.getOrThrow().length, Some(7))
    @Expect(request.headers.getFirst("content-type"), Some("text/plain"))
    spawnScoped {
        let output = DirectMemoryStream()
        let connection = uploadConnection(output)
        try {
            @Expect(connection.sendRequest(request).release() == Http1Release.Reusable)
            let wire = "POST /upload HTTP/1.1\r\nHost: Example.com\r\nContent-Type: text/plain\r\nContent-Length: 7\r\n\r\npayload"
            @Expect(output.toArray(), wire.toArray())
        } finally { connection.close() }
    }.await()
    let peer = ConnectionFixture(true)
    try {
        peer.start()
        peer.handshake()
        sendMappedUpload(peer, request, "payload")
    } finally { peer.close() }
}
