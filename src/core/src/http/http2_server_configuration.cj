package oros.http

/** Server receive limits and optional wire capabilities, shared by cleartext
 * and the TLS server assembly. Extended CONNECT is not advertised by default. */
public struct Http2ServerConfiguration {
    public let connectionLimits: Http2ConnectionLimits
    public let healthPolicy: ?Http2HealthPolicy
    public let allowExtendedConnect: Bool
    public let allowPush: Bool
    public let outboundLimits: Http2OutboundLimits

    public init(connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits(), healthPolicy!: ?Http2HealthPolicy = None,
        allowExtendedConnect!: Bool = false, allowPush!: Bool = false,
        outboundLimits!: Http2OutboundLimits = Http2OutboundLimits.serverDefault()) {
        if (allowPush && connectionLimits.maxPushesPerRequest == 0u32) {
            throw IllegalArgumentException("HTTP/2 Push requires positive configured limits")
        }
        this.connectionLimits = connectionLimits
        this.healthPolicy = healthPolicy
        this.allowExtendedConnect = allowExtendedConnect
        this.allowPush = allowPush
        this.outboundLimits = outboundLimits
    }
}

enum Http2ConnectionFeatures {
    | Client(?Http2HealthPolicy, ?Http2PushReception, ?(Http2OutboundLedger, Http2OutboundOwner))
    | Server(Http2ServerConfiguration, ?HttpServerGeneration)
}
