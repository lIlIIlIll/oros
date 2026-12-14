package oros.net

import oros.io.{IOErrorKind, IOException}
import std.net.IPSocketAddress

/** A named or observed Internet or Unix socket address. */
public enum SocketEndpoint {
    | Internet(IPSocketAddress)
    | Unix(UnixEndpoint)
}

/** Exact coordinates of one decided operation; inputs and kernel observations
 * are independent. `None` means the fact was not acquired. */
public struct SocketEndpointEvidence {
    public let attemptedLocal: ?SocketEndpoint
    public let attemptedRemote: ?SocketEndpoint
    public let observedLocal: ?SocketEndpoint
    public let observedRemote: ?SocketEndpoint

    public init(attemptedLocal!: ?SocketEndpoint = None, attemptedRemote!: ?SocketEndpoint = None,
        observedLocal!: ?SocketEndpoint = None, observedRemote!: ?SocketEndpoint = None) {
        this.attemptedLocal = attemptedLocal
        this.attemptedRemote = attemptedRemote
        this.observedLocal = observedLocal
        this.observedRemote = observedRemote
    }
}

/** A transport failure whose producer knows its network phase and reason.
 * The I/O kind, exact prefix, and native status remain independently usable.
 * A reason classifies one decision; it does not authorize replay. */
public class NetworkIOException <: IOException {
    public let phase: NetworkPhase
    public let code: NetworkErrorCode
    public let endpoints: ?SocketEndpointEvidence

    public init(phase: NetworkPhase, code: NetworkErrorCode, kind: IOErrorKind, transferred: Int64,
        nativeStatus!: Int32 = 0, causes!: Array<Exception> = []) {
        this((phase, code), kind, transferred, None, nativeStatus: nativeStatus, causes: causes)
    }

    public init(classification: (NetworkPhase, NetworkErrorCode), kind: IOErrorKind, transferred: Int64,
        endpoints: ?SocketEndpointEvidence, nativeStatus!: Int32 = 0, causes!: Array<Exception> = []) {
        super(kind, transferred, nativeStatus: nativeStatus, causes: causes)
        let (phase, code) = classification
        this.phase = phase
        this.code = code
        this.endpoints = endpoints
    }

    protected override func getClassName(): String { "NetworkIOException" }
}
