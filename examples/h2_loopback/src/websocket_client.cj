package oros_h2_loopback

import oros.http.{Http2Connection, Http2WebSocketResult, WebSocketCrypto, WebSocketHandshakeRequest, WebSocketUrl,
    connectWebSocket}
import oros.io.{IOOptions, readExactDirect}

private class RefusedWebSocketCrypto <: WebSocketCrypto {
    public func randomBytes(_: Int64): Array<Byte> { throw IllegalStateException("a refusal cannot send a masked frame") }
    public func sha1Base64(_: Array<Byte>): String { throw IllegalStateException("H2 does not use a WebSocket digest") }
}

func checkWebSocketAuthority(h2: Http2Connection, options: IOOptions): Unit {
    let url = WebSocketUrl.parse("ws://[2001:0DB8:0:0::0001]:00080/path?")
    let outcome = connectWebSocket(h2, WebSocketHandshakeRequest(url), RefusedWebSocketCrypto(), options: options)
    match (outcome) {
        case Http2WebSocketResult.Rejected(response) =>
            try {
                let reader = response.reader()
                let received = Array<Byte>(6, repeat: 0)
                readExactDirect(reader, received, options: options)
                if (response.awaitResponse().status != 403 || received != "denied".toArray() ||
                    reader.read([0u8], options: options) != 0) {
                    throw IllegalStateException("incorrect rejected WebSocket response body")
                }
            } finally { response.close(options: options) }
        case Http2WebSocketResult.Connected(session) =>
            session.abort()
            throw IllegalStateException("unexpected successful WebSocket upgrade")
    }
}
