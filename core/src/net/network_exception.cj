package oros.net

import oros.io.{IOErrorKind, IOException}
import std.deriving.Derive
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

/** Lifecycle context of a failed socket operation, not mutable connection state. */
@Derive[Equatable, ToString]
public enum SocketFailureStage {
    | Creation
    | Configuration
    | Binding
    | Listening
    | Connecting
    | Accepting
    | Active
    | Closing
}

/** What failed, separately from the enclosing lifecycle stage. */
@Derive[Equatable, ToString]
public enum SocketOperation {
    | Create
    | Bind
    | Listen
    | Connect
    | Accept
    | GetOption
    | SetOption
    | GetLocalAddress
    | GetPeerAddress
    | Receive
    | Send
    | Shutdown
    | Close
}

/** Immutable diagnostic. The cause is the original exception, not a reconstruction
 * from errno. An absent coordinate is never filled in from another attempt. */
public struct SocketFailure {
    public let stage: SocketFailureStage
    public let operation: SocketOperation
    public let cause: IOException
    public let endpoints: ?SocketEndpointEvidence

    /** Rejects an operation outside the indicated lifecycle stage. */
    public init(stage: SocketFailureStage, operation: SocketOperation, cause: IOException,
        endpoints!: ?SocketEndpointEvidence = None) {
        if (!validSocketOperation(stage, operation)) {
            throw IllegalArgumentException("Socket operation is not valid at this stage")
        }
        this.stage = stage
        this.operation = operation
        this.cause = cause
        this.endpoints = endpoints
    }
}

private func validSocketOperation(stage: SocketFailureStage, operation: SocketOperation): Bool {
    match (stage) {
        case Creation => operation == SocketOperation.Create
        case Configuration => operation == SocketOperation.SetOption
        // Linux can disconnect a provisional UDP port during bind.
        case Binding => match (operation) {
            case Bind | Connect | GetLocalAddress => true
            case _ => false
        }
        case Listening => operation == SocketOperation.Listen || operation == SocketOperation.GetLocalAddress
        case Connecting => match (operation) {
            case Connect | GetOption | GetLocalAddress | GetPeerAddress => true
            case _ => false
        }
        case Accepting => match (operation) {
            case Accept | SetOption | GetLocalAddress => true
            case _ => false
        }
        case Active => match (operation) {
            // A delivered UDP socket can change and verify its default peer.
            case Connect | GetPeerAddress | GetLocalAddress | GetOption | SetOption | Receive | Send | Shutdown => true
            case _ => false
        }
        case Closing => operation == SocketOperation.Close
    }
}

/** A transport failure whose producer knows its network phase and reason.
 * The I/O kind, exact prefix, and native status remain independently usable.
 * A reason classifies one decision; it does not authorize replay. */
public class NetworkIOException <: IOException {
    public let phase: NetworkPhase
    public let code: NetworkErrorCode
    public let endpoints: ?SocketEndpointEvidence
    /** None when no specific socket operation is known to have failed. */
    public let socketFailure: ?SocketFailure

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
        socketFailure = None
    }

    /** Retain a provider-confirmed failure and its original I/O progress.
     * Only include endpoint coordinates established at the failed operation. */
    public init(classification: (NetworkPhase, NetworkErrorCode), failure: SocketFailure) {
        super(failure.cause.kind, failure.cause.transferred, nativeStatus: failure.cause.nativeStatus,
            causes: [failure.cause])
        let (phase, code) = classification
        this.phase = phase
        this.code = code
        endpoints = failure.endpoints
        socketFailure = Some(failure)
    }

    internal init(primary: NetworkIOException, causes: Array<Exception>) {
        super(primary.kind, primary.transferred, nativeStatus: primary.nativeStatus, causes: causes)
        phase = primary.phase
        code = primary.code
        endpoints = primary.endpoints
        socketFailure = primary.socketFailure
    }

    protected override func getClassName(): String { "NetworkIOException" }
}
