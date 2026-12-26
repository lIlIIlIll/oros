package oros.http

import oros.http.h2.{Http2ConnectionRole, Http2ErrorCode, Http2Frame}

func isHttp2ClientRole(role: Http2ConnectionRole): Bool {
    match (role) { case Http2ConnectionRole.Client => true; case _ => false }
}

/** One connection-level failure with the protocol code that caused it. */
public class Http2ConnectionException <: Exception {
    public let code: Http2ErrorCode
    public let scope: String

    public init(code: Http2ErrorCode, scope: String, message: String) {
        super(message)
        this.code = code
        this.scope = scope
    }

    protected override func getClassName(): String { "Http2ConnectionException" }
}

enum Http2LocalDrain {
    | Accepting
    | BeforeStart
    | Pending(Http2Frame)
    | Queued

    func sealed(): Bool { if (let Accepting <- this) { false } else { true } }
}

enum Http2ResponseOwnership { | Keep | TakeTunnel | SendBody }
