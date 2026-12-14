package oros.http

/* ---- assembly errors ---- */

/* Why an HTTP exchange could not be assembled or kept alive. */
public enum HttpAssemblyErrorCode {
    /* The request URL is not a usable http (s) origin: scheme, userinfo, host, port, fragment or target. */
    | InvalidOrigin
    /* `https` was requested but no secure assembly was configured. Raised before any DNS or dial. */
    | SecureRouteUnavailable
    /* The dialed duplex does not carry both directions. */
    | DuplexUnavailable
    /* A one-shot body was already handed to a connection. */
    | OneShotBodyReused
    /* A caller tried to set a field the assembly writes itself. */
    | ReservedHeader
    /* A 1xx upgrade or a CONNECT tunnel is outside the HTTP/1.1 core. */
    | TunnelNotSupported
    | UnsupportedUpgrade
    /* A response shape cannot carry the body it was given. */
    | BodyNotAllowed
    /* The connection already failed or was closed. */
    | MessageFailed

    /* Value equality so a caller can branch on the code without matching twice. */
    public operator func ==(other: HttpAssemblyErrorCode): Bool {
        match ((this, other)) {
            case (HttpAssemblyErrorCode.InvalidOrigin, HttpAssemblyErrorCode.InvalidOrigin) => true
            case (HttpAssemblyErrorCode.SecureRouteUnavailable, HttpAssemblyErrorCode.SecureRouteUnavailable) => true
            case (HttpAssemblyErrorCode.DuplexUnavailable, HttpAssemblyErrorCode.DuplexUnavailable) => true
            case (HttpAssemblyErrorCode.OneShotBodyReused, HttpAssemblyErrorCode.OneShotBodyReused) => true
            case (HttpAssemblyErrorCode.ReservedHeader, HttpAssemblyErrorCode.ReservedHeader) => true
            case (HttpAssemblyErrorCode.TunnelNotSupported, HttpAssemblyErrorCode.TunnelNotSupported) => true
            case (HttpAssemblyErrorCode.UnsupportedUpgrade, HttpAssemblyErrorCode.UnsupportedUpgrade) => true
            case (HttpAssemblyErrorCode.BodyNotAllowed, HttpAssemblyErrorCode.BodyNotAllowed) => true
            case (HttpAssemblyErrorCode.MessageFailed, HttpAssemblyErrorCode.MessageFailed) => true
            case _ => false
        }
    }
}

/* Raised for the errors above; the payload names which rule was broken. */
public class HttpAssemblyException <: Exception {
    public let code: HttpAssemblyErrorCode

    public init(code: HttpAssemblyErrorCode, message: String) {
        super(message)
        this.code = code
    }
}
