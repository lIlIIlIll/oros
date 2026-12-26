/*
 * `ws:`/`wss:` URL admission for WebSocket clients.
 *
 * Adapted from Wirestack `src/http/websocket_url.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Uses the shared HTTP origin validator on the original URL. The handshake
 * keeps an explicit port and canonical host independently of dial and TLS
 * routing. Parsing neither performs I/O nor changes ordinary HTTP admission.
 */

package oros.http

/* An absolute `ws` or `wss` URL reduced to the HTTP origin that will carry it. */
public class WebSocketUrl <: ToString {
    /* Canonical lowercase `ws` or `wss`. */
    public let scheme: String
    /* The origin used for the handshake: `http` for `ws`, `https` for `wss`. */
    public let origin: HttpOrigin

    private let canonicalHost: String
    private let wireAuthority: String

    /* Lowercase host without IPv6 brackets; never percent-decoded. */
    public prop host: String { get() { canonicalHost } }
    /* Host/`:authority`, including IPv6 brackets and any explicit port. */
    public prop authority: String { get() { wireAuthority } }

    private init(origin: HttpOrigin) {
        this.origin = origin
        scheme = if (origin.isSecure) { "wss" } else { "ws" }
        canonicalHost = origin.endpointHost.toAsciiLower()
        wireAuthority = if (origin.host.startsWith("[")) {
            if (origin.explicitPort) { "[${canonicalHost}]:${origin.port}" } else { "[${canonicalHost}]" }
        } else if (origin.explicitPort) { "${canonicalHost}:${origin.port}" } else { canonicalHost }
    }

    /* Explicit port or the scheme default: 80 for `ws`, 443 for `wss`. */
    public prop port: Int64 {
        get() { origin.port }
    }

    /* Whether the URL supplied a port, including an explicit default port. */
    public prop explicitPort: Bool {
        get() { origin.explicitPort }
    }

    /* Origin-form path and optional query; an absent path becomes `/`. */
    public prop requestTarget: String {
        get() { origin.requestTarget }
    }

    /*
     * Parses one bounded absolute WebSocket URL.
     *
     * Bounded to 1..8192 ASCII bytes. Userinfo, fragments, backslashes,
     * malformed escapes and non-ASCII input are rejected by the shared
     * validator. An explicit port must use one to five decimal digits.
     */
    public static func parse(value: String): WebSocketUrl {
        WebSocketUrl(HttpOrigin.parseWebSocket(value))
    }

    /* The origin to hand to the connection assembly or `HttpClient`. */
    public func toOrigin(): HttpOrigin { origin }

    /*
     * The route this URL must take, decided without resolving or dialing.
     *
     * `wss` needs a secure assembly; without one the refusal happens here, at
     * the same point `HttpRoute.selection` makes it, so a numeric or named
     * `wss` host never reaches the resolver or the dialer. `ws` is cleartext.
     */
    public func select(route: HttpRoute): HttpRouteSelection {
        let decided = route.selection(origin)
        match (decided) {
            case HttpRouteSelection.Refused =>
                throw HttpAssemblyException(HttpAssemblyErrorCode.SecureRouteUnavailable,
                    "wss requires an explicitly configured secure assembly")
            case _ => decided
        }
    }

    /* Returns the canonical `ws`/`wss` URL; it can contain application query data. */
    public func toString(): String { "${scheme}://${authority}${requestTarget}" }
}
