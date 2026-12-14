package oros.http

import std.deriving.Derive
import std.sync.Mutex

/** One listener's protocol admission authority. The serving assembly owns
 * publication; protocol connections only receive an immutable generation. */
public class HttpServerAdmission {
    let outbound: Http2OutboundLedger
    let secure: Bool
    private let gate = Mutex()
    private var active: UInt64 = 1
    private var securityCutoff: UInt64 = 0
    private var stopped = false

    public init(outboundLimits!: Http2OutboundLimits = Http2OutboundLimits.serverDefault(), secure!: Bool = false) {
        outbound = Http2OutboundLedger(outboundLimits, listener: true)
        this.secure = secure
    }

    public func current(): HttpServerGeneration {
        synchronized(gate) { HttpServerGeneration(this, active) }
    }

    /** Both the new admission epoch and any security cutoff commit together.
     * No protocol or application callbacks run on this lock. */
    public func publish(expected: UInt64, security!: Bool): HttpServerGeneration {
        synchronized(gate) {
            if (stopped || active != expected || active == UInt64.Max) {
                throw IllegalStateException("HTTP server generation cannot be published")
            }
            active++
            if (security) { securityCutoff = active }
            HttpServerGeneration(this, active)
        }
    }

    public func revoke(): Unit { synchronized(gate) { stopped = true } }

    func stateOf(id: UInt64): HttpServerGenerationState {
        synchronized(gate) {
            if (stopped || id < securityCutoff) { HttpServerGenerationState.Revoked }
            else if (id == active) { HttpServerGenerationState.Accepting }
            else { HttpServerGenerationState.Draining }
        }
    }
}

/** Identity pinned at server TCP admission. A graceful publication stops
 * new exchanges; a security publication also revokes already held views. */
public struct HttpServerGeneration {
    private let admission: HttpServerAdmission
    public let id: UInt64

    init(admission: HttpServerAdmission, id: UInt64) {
        this.admission = admission
        this.id = id
    }

    public func state(): HttpServerGenerationState { admission.stateOf(id) }

    func outboundLedger(): Http2OutboundLedger { admission.outbound }
    func outboundIsSecure(): Bool { admission.secure }
}

@Derive[Equatable]
public enum HttpServerGenerationState {
    | Accepting | Draining | Revoked
}
