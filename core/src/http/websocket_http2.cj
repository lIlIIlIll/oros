/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/http/server.cj and src/http/client.cj, Apache-2.0. The existing H2
 * CONNECT state machine owns admission and refusal; WebSocket owns framing. */
package oros.http

import oros.io.{DirectResource, IOOptions}
import oros.time.Clock
import std.collection.ArrayList

private const WebSocketProtocol = "websocket"

/** A validated WebSocket session or the readable refusal of its CONNECT.
 * The caller closes the returned owner in either case. */
public enum Http2WebSocketResult {
    | Connected(WebSocketSession)
    | Rejected(Http2Stream)
}

/** Opens RFC 8441 on an already selected HTTP/2 connection. The caller must
 * have selected that connection for the request origin. There is no fallback. */
public func connectWebSocket(connection: Http2Connection, request: WebSocketHandshakeRequest, crypto: WebSocketCrypto,
    limits!: WebSocketLimits = WebSocketLimits(), options!: IOOptions = IOOptions()): Http2WebSocketResult {
    options.checkActive(connection.clock)
    let stream = connection.openPreparedConnect(webSocketConnectHead(request), options)
    awaitWebSocket(stream, request, crypto, limits, options)
}

/** Opens RFC 8441 using the existing HTTP/2 origin pool; a successful session
 * holds one logical lease until close. The crypto provider is for masks only. */
public func connectWebSocket(client: Http2Client, request: WebSocketHandshakeRequest, crypto: WebSocketCrypto,
    limits!: WebSocketLimits = WebSocketLimits(), options!: IOOptions = IOOptions()): Http2WebSocketResult {
    options.checkActive(client.clock)
    let stream = client.openPrepared(request.origin, webSocketConnectHead(request), options)
    awaitWebSocket(stream, request, crypto, limits, options)
}

/** Adopts a stream already claimed with `acceptRequest`. Validate before the
 * 200 is queued; on local refusal the caller may still send an HTTP response.
 * The caller checks origin/authentication policy before invoking this method.
 * No extension is negotiated. After commitment a failed handoff resets the
 * stream rather than attempting a second response. */
public func acceptWebSocket(connection: Http2Connection, stream: Http2Stream, subProtocol!: ?String = None,
    limits!: WebSocketLimits = WebSocketLimits(), options!: IOOptions = IOOptions()): WebSocketSession {
    options.checkActive(connection.clock)
    let request = stream.request.getOrThrow({ => IllegalArgumentException("WebSocket requires an inbound request") })
    validateWebSocketConnect(request, subProtocol)
    let fields: Array<(String, String)> =
        if (let Some(name) <- subProtocol) { [("sec-websocket-protocol", name)] } else { [] }
    let session = WebSocketSession(webSocketTunnel(stream), WebSocketRole.Server, None,
        subProtocol: subProtocol, limits: limits)
    connection.commitProtocolHead(stream, fields, options)
    try {
        let _ = stream.awaitFinalHead(options)
        stream.checkAdoptedHandoff(options)
        session
    } catch (failure: Exception) { discardHttp2Connect(stream, adopted: true); throw failure }
      catch (failure: Error) { discardHttp2Connect(stream, adopted: true); throw failure }
}

private func webSocketConnectHead(request: WebSocketHandshakeRequest): Http2OutgoingRequest {
    let fields = ArrayList<(String, String)>()
    fields.add(("sec-websocket-version", "13"))
    if (!request.offeredProtocols.isEmpty()) {
        fields.add(("sec-websocket-protocol", webSocketProtocolOffer(request.offeredProtocols)))
    }
    for (field in request.headers.entries) {
        if (!http1ProxyOwnedHeader(field.name)) { fields.add((field.name, field.value)) }
    }
    http2ExtendedConnectRequest(request.origin, WebSocketProtocol, fields.toArray(), authority: Some(request.authority))
}

private func awaitWebSocket(stream: Http2Stream, request: WebSocketHandshakeRequest, crypto: WebSocketCrypto,
    limits: WebSocketLimits, options: IOOptions): Http2WebSocketResult {
    handoffHttp2Connect<Http2WebSocketResult>(stream, options, { head =>
        if (head.fields.first("sec-websocket-extensions").isSome() ||
            head.fields.first("sec-websocket-accept").isSome() || head.fields.first("sec-websocket-key").isSome()) {
            throw WebSocketException(WebSocketErrorCode.HandshakeFailed, "unexpected RFC 8441 response field")
        }
        let selected = selectedWebSocketProtocol(request.offeredProtocols, head.fields.all("sec-websocket-protocol"))
        let session = WebSocketSession(webSocketTunnel(stream), WebSocketRole.Client, Some(crypto),
            subProtocol: selected, limits: limits)
        let outcome = Http2WebSocketResult.Connected(session)
        stream.claimProtocol(options)
        outcome
    }, { => Http2WebSocketResult.Rejected(stream) })
}


private func validateWebSocketConnect(request: Http2RequestHead, selection: ?String): Unit {
    let fields = request.fields
    if (request.method != "CONNECT" || request.protocol != Some(WebSocketProtocol)) {
        throw IllegalArgumentException("WebSocket requires RFC 8441 extended CONNECT")
    }
    let versions = fields.all("sec-websocket-version")
    if (versions.size != 1 || versions[0] != "13") {
        throw IllegalArgumentException("WebSocket version 13 is required")
    }
    if (fields.first("sec-websocket-key").isSome() || fields.first("sec-websocket-accept").isSome()) {
        throw IllegalArgumentException("RFC 8441 does not use a WebSocket key or accept digest")
    }
    let protocols = offeredWebSocketTokens(fields.all("sec-websocket-protocol"))
    if (let Some(value) <- selection) {
        validateWebSocketSubProtocol(value)
        if (!protocols.contains(value)) { throw IllegalArgumentException("WebSocket subprotocol was not offered") }
    }
    for (value in fields.all("sec-websocket-extensions")) { WebSocketExtensionOffer(value).validate() }
}

private func offeredWebSocketTokens(fields: Array<String>): ArrayList<String> {
    let values = ArrayList<String>()
    for (field in fields) {
        for (token in field.split(",")) {
            let value = token.trimAscii()
            validateWebSocketSubProtocol(value)
            if (values.size == 32 || values.contains(value)) {
                throw IllegalArgumentException("invalid WebSocket subprotocol offer")
            }
            values.add(value)
        }
    }
    values
}

// RFC 6455 §9.1: ignore supported grammar, not malformed negotiation fields.
// Quoted parameter values are legal only if the unescaped value is a token.
private class WebSocketExtensionOffer {
    private let bytes: Array<Byte>
    private var cursor = 0

    init(value: String) { bytes = value.toArray() }

    func validate(): Unit {
        token()
        while (cursor < bytes.size) {
            let delimiter = bytes[cursor]
            cursor++
            token()
            if (delimiter == b';') {
                if (cursor < bytes.size && bytes[cursor] == b'=') { cursor++; parameter() }
            } else if (delimiter != b',') { malformed() }
        }
    }

    private func spaces(): Unit {
        while (cursor < bytes.size && (bytes[cursor] == b' ' || bytes[cursor] == 9u8)) { cursor++ }
    }

    private func token(): Unit {
        spaces()
        let start = cursor
        while (cursor < bytes.size && isHttpTokenByte(bytes[cursor])) { cursor++ }
        if (start == cursor) { malformed() }
        spaces()
    }

    private func parameter(): Unit {
        spaces()
        if (cursor == bytes.size || bytes[cursor] != b'"') { token(); return }
        cursor++
        let start = cursor
        while (cursor < bytes.size && bytes[cursor] != b'"') {
            if (bytes[cursor] == b'\\') { cursor++ }
            if (cursor == bytes.size || !isHttpTokenByte(bytes[cursor])) { malformed() }
            cursor++
        }
        if (cursor == start || cursor == bytes.size) { malformed() }
        cursor++
        spaces()
    }

    private func malformed(): Nothing { throw IllegalArgumentException("malformed WebSocket extension offer") }
}

private func webSocketTunnel(stream: Http2Stream): HttpDuplex {
    HttpDuplex(stream.adoptedReader(), stream.adoptedWriter(), WebSocketH2Terminal(stream))
}

private class WebSocketH2Terminal <: DirectResource {
    private let stream: Http2Stream
    init(stream: Http2Stream) { this.stream = stream }
    public prop clock: Clock { get() { stream.clock } }
    public func isClosed(): Bool { stream.isClosed() }
    public func abort(): Unit { stream.closeView(IOOptions(), adopted: true) }

    public func close(options!: IOOptions = IOOptions()): Unit {
        stream.endOutput(options, adopted: true)
        if (!stream.awaitPeerEndWithoutData(options)) {
            throw WebSocketException(WebSocketErrorCode.ProtocolViolation, "WebSocket DATA followed Close")
        }
        stream.closeView(options, adopted: true)
    }
}
