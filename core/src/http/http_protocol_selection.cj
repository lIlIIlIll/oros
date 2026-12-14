/*
 * Adaptive protocol adoption seam: one authenticated connection, one closed
 * protocol choice.
 *
 * Adapted in shape from Wirestack's "negotiate once, then dispatch" split at
 * commit d496a242fec98cc3271f8f71b5a79a3aba60feea
 * (`src/internal/http1/{tls_client_pipeline,http2_connection_pool}.cj`), where a
 * handshake yields one transport plus one selected protocol an existing pool
 * then adopts.
 *
 * Changed for Oros: the choice is a value, not an exception-driven pool switch,
 * and this file owns no pool, no dialer, no TLS import and no second transport
 * SPI. `oros.http` supplies an already guarded raw or CONNECT duplex and a
 * native-retirement registration; a secure assembly outside this package
 * authenticates it exactly once and returns one of two variants. The caller
 * then transfers the carried duplex to the existing `HttpClientConnection` or
 * `Http2Connection` owner for that variant.
 *
 * The two-variant enum is the whole surface: an associated value per variant
 * means an "adopted but no protocol" or "protocol without a duplex" state is
 * not representable. Nothing here may dial again, so a refused or mismatched
 * selection fails instead of retrying the other protocol.
 */

package oros.http

import oros.io.IOOptions

/* Which protocol the one authenticated duplex carries, and that duplex.
 * Exactly one variant exists per handshake, so a caller's `match` is the whole
 * dispatch and no second comparison with an encoded ALPN name can disagree. */
public enum HttpAuthenticatedSelection {
    | Http1(HttpDuplex)
    | Http2(HttpDuplex)

    /* The carried duplex; both variants own the same shape. */
    public prop duplex: HttpDuplex {
        get() {
            match (this) {
                case Http1(value) => value
                case Http2(value) => value
            }
        }
    }
}

/**
 * Authenticates an already acquired, guarded duplex exactly once.
 *
 * This is deliberately not an `HttpConnectionAssembly`: core owns the single
 * raw/CONNECT dial and hands over the result, so this contract cannot acquire a
 * second one. `registerRetirementCheck` runs before any security engine exists
 * and must not escape the call. A trust, identity or ALPN failure is the
 * outcome, never a reason to try the other protocol or to return cleartext.
 */
public interface HttpAdaptiveSecuringAssembly {
    func authenticateAdaptive(origin: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpAuthenticatedSelection
}

/**
 * Protocol acquisition failed and retirement could not be confirmed.
 * The original acquisition error and independent cleanup failures remain
 * observable; neither cleanup result authorizes a retry or second dial.
 */
public class HttpProtocolAcquisitionFailure <: Exception {
    public let primary: Exception
    private let rawFailure: ?() -> Nothing
    private let securityFailure: ?() -> Nothing

    init(primary: Exception, rawFailure: ?() -> Nothing, securityFailure: ?() -> Nothing) {
        super("HTTP protocol acquisition failed and its retirement could not be confirmed")
        this.primary = primary
        this.rawFailure = rawFailure
        this.securityFailure = securityFailure
    }

    public func checkTransportRetirement(): Unit { if (let Some(raise) <- rawFailure) { raise() } }
    public func checkSecurityRetirement(): Unit { if (let Some(raise) <- securityFailure) { raise() } }
}
