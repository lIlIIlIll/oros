package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{DirectPipeReader, DirectPipeWriter, DirectResource, IOErrorKind, IOException, IOOptions,
    pipeDirectOnClock, readExactDirect}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
class WsH2Mask <: WebSocketCrypto {
    public func randomBytes(size: Int64): Array<Byte> {
        if (size != 4) { throw IllegalStateException("RFC 8441 requires no handshake nonce") }
        [1u8, 2u8, 3u8, 4u8]
    }
    public func sha1Base64(_: Array<Byte>): String { throw IllegalStateException("RFC 8441 requires no digest") }
}

@When[test]
private class WsH2Pipe <: DirectResource {
    private let reader: DirectPipeReader
    private let writer: DirectPipeWriter
    init(reader: DirectPipeReader, writer: DirectPipeWriter) { this.reader = reader; this.writer = writer }
    public prop clock: Clock { get() { reader.clock } }
    public func isClosed(): Bool { reader.isClosed() && writer.isClosed() }
    public func abort(): Unit { try { reader.abort() } finally { writer.abort() } }
    public func close(options!: IOOptions = IOOptions()): Unit { abort() }
}

@When[test]
private class WsH2Pair {
    let client: Http2Connection
    let server: Http2Connection
    init(enable!: Bool = true, receiveLimit!: UInt64 = 1048576u64) {
        let clock = SystemClock()
        let (atServer, fromClient) = pipeDirectOnClock(65536, clock)
        let (atClient, fromServer) = pipeDirectOnClock(65536, clock)
        client = Http2Connection.client(HttpDuplex(atClient, fromClient, WsH2Pipe(atClient, fromClient)),
            connectionLimits: Http2ConnectionLimits(maxRetainedDataBytes: receiveLimit))
        server = Http2Connection.server(HttpDuplex(atServer, fromServer, WsH2Pipe(atServer, fromServer)),
            configuration: Http2ServerConfiguration(allowExtendedConnect: enable))
    }
    func start(): Unit { server.start(); client.start(); client.awaitReady(); server.awaitReady() }
    func abort(): Unit { try { client.abort() } finally { server.abort() } }
    func sibling(path: String): Unit {
        let result = client.openRequest("GET", "http", "example.test", path, endStreamOnHeaders: true)
        let request = server.acceptRequest()
        @Expect(request.awaitRequest().path, path)
        server.sendResponseHead(request, 200, regular: [("content-length", "3")])
        @Expect(request.output().write(ByteView("net"), options: IOOptions()), 3)
        request.endLocalStream()
        request.close()
        @Expect(result.awaitResponse().status, 200)
        let bytes = Array<Byte>(3, repeat: 0)
        @Expect(result.reader().read(bytes, options: IOOptions()), 3)
        @Expect(bytes, "net".toArray())
        @Expect(result.reader().read(bytes, options: IOOptions()), 0)
        result.close()
    }
}

@When[test]
private func wsH2Request(): WebSocketHandshakeRequest {
    WebSocketHandshakeRequest(HttpOrigin.parse("http://example.test/ws"), protocols: ["chat", "binary"],
        headers: HttpHeaders.builder().add("Proxy-Authorization", "not-an-origin-credential").build())
}

@When[test]
private func wsH2Connected(result: Http2WebSocketResult): WebSocketSession {
    match (result) {
        case Http2WebSocketResult.Connected(session) => session
        case _ => throw IllegalStateException("WebSocket CONNECT was refused")
    }
}

@When[test]
@Test
class Http2WebSocketTest {
    @TestCase
    func settingsFenceDoesNotUseAnIdOrRetryHttp11(): Unit {
        spawnScoped {
            let pair = WsH2Pair(enable: false)
            try {
                pair.start()
                let _ = @AssertThrows[IllegalStateException](connectWebSocket(pair.client, wsH2Request(), WsH2Mask()))
                let sibling = pair.client.openRequest("GET", "http", "example.test", "/only", endStreamOnHeaders: true)
                @Expect(sibling.id.value, 1u32)
                let accepted = pair.server.acceptRequest()
                @Expect(accepted.awaitRequest().path, "/only")
                pair.server.sendResponseHead(accepted, 204, endStreamOnHeaders: true)
                @Expect(sibling.awaitResponse().status, 204)
                sibling.close(); accepted.close()
            } finally { pair.abort() }
        }.await()
    }

    @TestCase
    func maskedFramesAndGracefulCloseKeepTheConnectionUsable(): Unit {
        spawnScoped {
            let pair = WsH2Pair()
            try {
                pair.start()
                let pending = spawnScoped { connectWebSocket(pair.client, wsH2Request(), WsH2Mask()) }
                let incoming = pair.server.acceptRequest()
                let head = incoming.awaitRequest()
                @Expect(head.path, "/ws")
                @Expect(head.protocol, Some("websocket"))
                @Expect(head.fields.first("sec-websocket-version"), Some("13"))
                @Expect(head.fields.first("sec-websocket-key").isNone())
                @Expect(head.fields.first("proxy-authorization").isNone())
                let borrowedReader = incoming.reader()
                let borrowedWriter = incoming.output()
                let server = acceptWebSocket(pair.server, incoming, subProtocol: Some("chat"))
                let client = wsH2Connected(pending.await())
                @Expect(client.subProtocol, Some("chat"))
                @Expect(pair.client.acceptedStreams().isEmpty())
                @Expect(pair.server.acceptedStreams().isEmpty())
                for (action in [{ => let _ = borrowedReader.read(Array<Byte>(1, repeat: 0), options: IOOptions()) },
                    { => let _ = borrowedWriter.write(ByteView("must-not-send"), options: IOOptions()) },
                    { => incoming.endLocalStream() }, { => incoming.close() }, { => pair.server.resetStream(incoming) }]) {
                    let stale = @AssertThrows[IOException](action())
                    @Expect(stale.kind == IOErrorKind.Closed)
                }
                client.send(WebSocketFrame(WebSocketOpcode.Binary, payload: [0xa5u8, 0x5au8]))
                @Expect(server.receive().payload, [0xa5u8, 0x5au8])
                server.send(WebSocketFrame(WebSocketOpcode.Text, payload: "hello".toArray()))
                @Expect(client.receive().payload, "hello".toArray())
                pair.sibling("/while-websocket-open")
                let closing = spawnScoped { client.closeHandshake() }
                @Expect(server.receive().opcode, WebSocketOpcode.Close)
                closing.await()
                @Expect(client.isClosed() && server.isClosed())
                @Expect(incoming.isPeerEnded && incoming.isLocallyEnded)
                @Expect(incoming.endpoint.isNone())
                pair.sibling("/after-websocket-close")
            } finally { pair.abort() }
        }.await()
    }

    @TestCase
    func refusalPreservesBodyAndBadSuccessNeverExposesARawOwner(): Unit {
        spawnScoped {
            let pair = WsH2Pair()
            try {
                pair.start()
                let refused = spawnScoped { connectWebSocket(pair.client, wsH2Request(), WsH2Mask()) }
                let first = pair.server.acceptRequest()
                pair.server.sendResponseHead(first, 403, regular: [("content-length", "3")])
                @Expect(first.output().write(ByteView("den"), options: IOOptions()), 3)
                first.endLocalStream()
                let response = match (refused.await()) {
                    case Http2WebSocketResult.Rejected(value) => value
                    case _ => throw IllegalStateException("403 was adopted as WebSocket")
                }
                let body = Array<Byte>(3, repeat: 0)
                @Expect(response.awaitResponse().status, 403)
                @Expect(response.reader().read(body, options: IOOptions()), 3)
                @Expect(body, "den".toArray())
                @Expect(response.reader().read(body, options: IOOptions()), 0)
                response.close(); first.close()
                let malformed = spawnScoped { connectWebSocket(pair.client, wsH2Request(), WsH2Mask()) }
                let second = pair.server.acceptRequest()
                pair.server.sendResponseHead(second, 200, regular: [("sec-websocket-extensions", "permessage-deflate")])
                let bad = @AssertThrows[WebSocketException](malformed.await())
                @Expect(bad.code, WebSocketErrorCode.HandshakeFailed)
                @Expect(pair.client.acceptedStreams().isEmpty())
                let _ = @AssertThrows[IOException](second.reader().read(body, options: IOOptions()))
                second.close()
                pair.sibling("/after-bad-200")
            } finally { pair.abort() }
        }.await()
    }

    @TestCase
    func invalidOffersDoNotCommitA200AndOtherRequestsStillWork(): Unit {
        spawnScoped {
            let pair = WsH2Pair()
            try {
                pair.start()
                let url = "http://example.test/ws"
                for (bad in [[("sec-websocket-version", "12")], [("sec-websocket-version", "13"),
                    ("sec-websocket-key", "old")], [("sec-websocket-version", "13"),
                    ("sec-websocket-extensions", "example; param=\"invalid token\"")]]) {
                    let pending = spawnScoped {
                        pair.client.connect(Http2ConnectTarget.Extended(url, "websocket"), regular: bad)
                    }
                    let incoming = pair.server.acceptRequest()
                    let _ = @AssertThrows[IllegalArgumentException](acceptWebSocket(pair.server, incoming))
                    pair.server.sendResponseHead(incoming, 400, endStreamOnHeaders: true)
                    match (pending.await()) {
                        case Http2ConnectResult.Rejected(response) =>
                            @Expect(response.awaitResponse().status, 400); response.close()
                        case _ => throw IllegalStateException("invalid WebSocket request was accepted")
                    }
                    incoming.close()
                }
                pair.sibling("/after-bad-offers")
            } finally { pair.abort() }
        }.await()
    }

    @TestCase
    func stoppedCloseWhileAwaitingPeerEndCancelsOnlyTheWebSocketStream(): Unit {
        spawnScoped {
            let pair = WsH2Pair()
            try {
                pair.start()
                let pending = spawnScoped { connectWebSocket(pair.client, wsH2Request(), WsH2Mask()) }
                let incoming = pair.server.acceptRequest()
                pair.server.sendResponseHead(incoming, 200)
                let ws = wsH2Connected(pending.await())
                let stop = CancellationSource()
                let closing = spawnScoped { ws.closeHandshake(options: IOOptions(token: stop.token)) }
                let closeFrame = ByteView([0x88u8, 0x02u8, 0x03u8, 0xe8u8])
                @Expect(incoming.output().write(closeFrame, options: IOOptions()), 4)
                let encoded = Array<Byte>(8, repeat: 0)
                readExactDirect(incoming.reader(), encoded)
                @Expect(encoded, [0x88u8, 0x82u8, 1u8, 2u8, 3u8, 4u8, 0x02u8, 0xeau8])
                @Expect(incoming.reader().read(Array<Byte>(1, repeat: 0), options: IOOptions()), 0)
                stop.cancel()
                let stopped = @AssertThrows[WebSocketException](closing.await())
                @Expect((stopped.cause.getOrThrow() as IOException).getOrThrow().kind == IOErrorKind.Cancelled)
                incoming.close()
                pair.sibling("/after-cancelled-close")
            } finally { pair.abort() }
        }.await()
    }
}

@When[test]
@Test
func excessTunnelBufferOnlyResetsThatStreamAndReturnsConnectionCredit(): Unit {
    spawnScoped {
        let pair = WsH2Pair(receiveLimit: 8u64)
        try {
            pair.start()
            let pending = spawnScoped { connectWebSocket(pair.client, wsH2Request(), WsH2Mask()) }
            let claimed = pair.server.acceptRequest()
            pair.server.sendResponseHead(claimed, 200)
            let ws = wsH2Connected(pending.await())
            let frame = ByteView([0x82u8, 7u8, 1u8, 2u8, 3u8, 4u8, 5u8, 6u8, 7u8])
            @Expect(claimed.output().write(frame, options: IOOptions()), 9)
            let failed = @AssertThrows[WebSocketException](ws.receive())
            let cause = (failed.cause.getOrThrow() as IOException).getOrThrow()
            @Expect(cause.kind == IOErrorKind.BrokenPipe && cause.transferred == 0)
            pair.sibling("/after-buffer-limit")
        } finally { pair.abort() }
    }.await()
}
