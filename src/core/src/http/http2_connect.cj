/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/client_mapping.cj and client_connection.cj, Apache-2.0.
 * Oros keeps the existing stream, scheduler and IOOptions through handoff. */
package oros.http

import oros.http.h2.HpackFieldEncoding
import oros.io.IOOptions

/** CONNECT destination (`host:port`) or RFC 8441 service URL and protocol token. */
public enum Http2ConnectTarget {
    | Authority(String)
    | Extended(String, String)
}

/** The stream owns only this exchange. Both outcomes must be closed. A
 * rejection has a readable HTTP response; a success is a duplex tunnel. */
public enum Http2ConnectResult {
    | Connected(Http2Stream)
    | Rejected(Http2Stream)
}

struct Http2OutgoingRequest {
    let method: String
    let fields: Array<HpackFieldEncoding>
    let ends: Bool
    let usesExtendedConnect: Bool
    let confirmHead: Bool
    let writeTimeout: ?Duration

    init(method: String, fields: Array<HpackFieldEncoding>, ends: Bool, usesExtendedConnect!: Bool = false,
        confirmHead!: Bool = false, writeTimeout!: ?Duration = None) {
        this.method = method
        this.fields = fields
        this.ends = ends
        this.usesExtendedConnect = usesExtendedConnect
        this.confirmHead = confirmHead
        this.writeTimeout = writeTimeout
    }
}

func http2ConnectRequest(target: Http2ConnectTarget, regular: Array<(String, String)>, route!: ?HttpOrigin = None):
    Http2OutgoingRequest {
    match (target) {
        case Http2ConnectTarget.Authority(value) =>
            Http2OutgoingRequest("CONNECT", encodeHttp2RequestFields("CONNECT", "", value, "", regular), false)
        case Http2ConnectTarget.Extended(url, protocol) =>
            let origin = HttpOrigin.parse(url)
            if (let Some(selected) <- route && !selected.sameOrigin(origin)) {
                throw IllegalArgumentException("extended CONNECT must use the selected HTTP/2 origin")
            }
            http2ExtendedConnectRequest(origin, protocol, regular)
    }
}

func http2ExtendedConnectRequest(origin: HttpOrigin, protocol: String, regular: Array<(String, String)>,
    authority!: ?String = None): Http2OutgoingRequest {
    let scheme = if (origin.isSecure) { "https" } else { "http" }
    let host = if (let Some(written) <- authority) { written } else { origin.authority }
    let fields = encodeHttp2RequestFields("CONNECT", scheme, host, origin.requestTarget, regular,
        protocol: Some(protocol))
    Http2OutgoingRequest("CONNECT", fields, false, usesExtendedConnect: true)
}

func awaitHttp2Connect(stream: Http2Stream, options: IOOptions): Http2ConnectResult {
    handoffHttp2Connect<Http2ConnectResult>(stream, options, { _ =>
        options.checkActive(stream.clock)
        stream.transferConnect()
        Http2ConnectResult.Connected(stream)
    }, { => Http2ConnectResult.Rejected(stream) })
}

// A protocol adopter validates and takes the connected tunnel without
// publishing its stream in acceptedStreams(). A refusal is always visible.
func handoffHttp2Connect<T>(stream: Http2Stream, options: IOOptions, connected: (Http2ResponseHead) -> T,
    rejected: () -> T): T {
    try {
        let result = stream.awaitResponse(options: options)
        if (result.status >= 200 && result.status < 300) { return connected(result) }
        stream.finishRejectedConnect(options)
        options.checkActive(stream.clock)
        stream.transferConnect()
        rejected()
    } catch (failure: Exception) { discardHttp2Connect(stream); throw failure }
      catch (failure: Error) { discardHttp2Connect(stream); throw failure }
}

func discardHttp2Connect(stream: Http2Stream, adopted!: Bool = false): Unit {
    try { stream.closeView(IOOptions(), adopted: adopted) } catch (_: Exception) {} catch (_: Error) {}
}
