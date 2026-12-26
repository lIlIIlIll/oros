/*
 * Provider-neutral TLS state machine boundary and negotiated-handshake facts.
 *
 * Adapted from the engine interface, step vocabulary and error taxonomy of
 * Wirestack `src/internal/tls_engine/engine.cj` and `src/tls_contract.cj` at
 * commit d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.tls`; no `foreign` declaration, no
 * provider handle and no native archive appear here, so this contract compiles
 * and links without any TLS provider. Wirestack's `NetworkException` base is
 * replaced by `oros.io.IOException`, which is what every Oros caller already
 * observes, and the TLS error code is carried in a separate field so the
 * underlying I/O kind and progress are never replaced. The step vocabulary,
 * the "no progress is a failure" rule and the byte-oriented external-I/O
 * machine are the upstream ones.
 *
 * Nothing here does I/O: an engine is stepped by its owner, and every step is
 * a pure function of the bytes already fed.
 */

package oros.tls

import oros.bytes.ByteView
import oros.io.{IOErrorKind, IOException, IOFailureReason, IOOptions}
import oros.time.Clock
import std.deriving.Derive

/*
 * How a handshake step ended. `WantRead`/`WantWrite` mean the engine produced
 * or needs transport bytes; `Complete` means the handshake finished.
 *
 * The three `Need*` steps are not transport waits: the engine is paused on a
 * caller-owned key operation or on SNI context selection, and the owner must
 * service it through the matching facet before stepping again.
 */
public enum TlsHandshakeStep {
    | Complete
    | WantRead
    | WantWrite
    /* A delegated signature is required from `TlsExternalSigner`. */
    | NeedSignature
    /* An external raw-RSA private operation is required. */
    | NeedDecryption
    /* The server must choose a context for the requested server name. */
    | NeedServerSelection
}

/* How one plaintext read ended. */
public enum TlsPlaintextRead {
    /* The engine wrote this many plaintext bytes into the destination. */
    | Data(Int64)
    /* The engine needs transport ciphertext before it can continue. */
    | WantRead
    /* The engine has ciphertext to flush before it can continue. */
    | WantWrite
    /* The peer sent close_notify: the stream ended cleanly. */
    | PeerClosed
}

/* How one plaintext write ended. */
public enum TlsPlaintextWrite {
    /* The engine consumed this prefix of the caller's source. */
    | Consumed(Int64)
    | WantRead
    | WantWrite
    /* The peer's close_notify arrived before the write could complete. */
    | PeerClosed
}

/* How one shutdown step ended. */
public enum TlsShutdownStep {
    /* close_notify was sent and the peer's close_notify was received. */
    | Complete
    /* close_notify was queued; ciphertext still has to be flushed. */
    | Sent
    | WantRead
    | WantWrite
}

/* Why a TLS operation failed; stable and independent of provider numbering. */
@Derive[Equatable, ToString]
public enum TlsErrorCode {
    | ProtocolViolation
    | UnsupportedVersion
    | NoSharedCipher
    | NoSharedAlpn
    | CertificateUntrusted
    | IdentityMismatch
    | CertificateExpired
    | CertificateRevoked
    | ClientCertificateRequired
    | HandshakeTimeout
    | HandshakeCancelled
    | PeerAlert
    | PeerClosedWithoutCloseNotify
    | InvalidRecord
    | BadMac
    | SessionFailure
    | ProviderFailure
    | ProviderMismatch
    | UnsupportedCapability
    | Closed
    | NoProgress
    | UnexpectedTransportEof
    | PrivateKeyFailure
}

/*
 * A TLS failure. The underlying `oros.io.IOException` retains the exact
 * transferred count, native status and causes of the failing layer; this type
 * adds only the TLS classification.
 */
public class TlsException <: IOException {
    public let tlsCode: TlsErrorCode
    public let verificationCode: ?Int64
    public let peerAlert: ?Int32

    /*
     * The provider's numeric status is kept beside the shared kind rather than
     * written into `IOException.nativeStatus`: the descriptive `IOException`
     * constructor is the only one that retains a caller-supplied message, and
     * a lower-layer status must stay in that layer's own cause instead.
     */
    public let providerStatus: Int32

    public init(code: TlsErrorCode, message: String, transferred!: Int64 = 0,
        providerStatus!: Int32 = 0, verificationCode!: ?Int64 = None,
        peerAlert!: ?Int32 = None, causes!: Array<Exception> = []) {
        super(tlsKind(code), message, transferred: transferred, causes: causes)
        this.tlsCode = code
        this.providerStatus = providerStatus
        this.verificationCode = verificationCode
        this.peerAlert = peerAlert
    }

    // An owned close can retire the application read without changing the TLS error identity.
    internal init(reason: IOFailureReason) {
        super(IOErrorKind.Closed, 0, reason)
        tlsCode = TlsErrorCode.Closed
        providerStatus = 0
        verificationCode = None
        peerAlert = None
    }

    protected override func getClassName(): String { "TlsException" }
}

/* TLS classification mapped onto the shared I/O kind; never the reverse. */
func tlsKind(code: TlsErrorCode): IOErrorKind {
    match (code) {
        case TlsErrorCode.HandshakeCancelled => IOErrorKind.Cancelled
        case TlsErrorCode.HandshakeTimeout => IOErrorKind.TimedOut
        case TlsErrorCode.Closed => IOErrorKind.Closed
        case TlsErrorCode.PeerClosedWithoutCloseNotify => IOErrorKind.UnexpectedEof
        case TlsErrorCode.UnexpectedTransportEof => IOErrorKind.UnexpectedEof
        case TlsErrorCode.ProtocolViolation => IOErrorKind.InvalidData
        case TlsErrorCode.InvalidRecord => IOErrorKind.InvalidData
        case TlsErrorCode.BadMac => IOErrorKind.InvalidData
        case TlsErrorCode.CertificateUntrusted => IOErrorKind.InvalidData
        case TlsErrorCode.IdentityMismatch => IOErrorKind.InvalidData
        case TlsErrorCode.CertificateExpired => IOErrorKind.InvalidData
        case TlsErrorCode.CertificateRevoked => IOErrorKind.InvalidData
        case TlsErrorCode.ClientCertificateRequired => IOErrorKind.InvalidData
        case TlsErrorCode.NoSharedAlpn => IOErrorKind.InvalidData
        case TlsErrorCode.NoSharedCipher => IOErrorKind.InvalidData
        case TlsErrorCode.UnsupportedVersion => IOErrorKind.InvalidData
        case TlsErrorCode.UnsupportedCapability => IOErrorKind.Other
        case TlsErrorCode.ProviderMismatch => IOErrorKind.Other
        case TlsErrorCode.NoProgress => IOErrorKind.Faulted
        case TlsErrorCode.ProviderFailure => IOErrorKind.Faulted
        case TlsErrorCode.PrivateKeyFailure => IOErrorKind.Faulted
        case TlsErrorCode.SessionFailure => IOErrorKind.InvalidData
        case TlsErrorCode.PeerAlert => IOErrorKind.Other
    }
}

/*
 * Immutable negotiated facts, retained after the engine is released.
 *
 * `verifiedReferenceIdentity` is the reference the provider actually enforced
 * against the peer certificate — the text of `TlsReferenceIdentity` for a
 * client, or the peer's canonical DNS name for a server. It is evidence, not a
 * second opinion: the pure SAN matcher in `identity.cj` is used by callers who
 * already hold a certificate, and is not consulted to override the provider.
 */
public class TlsHandshakeInfo {
    public let version: TlsVersion
    public let cipherSuite: String
    public let negotiatedAlpn: ?String
    public let resumed: Bool
    public let provider: TlsProviderManifest
    public let requestedServerName: ?String
    public let verifiedReferenceIdentity: ?String

    public init(version: TlsVersion, cipherSuite: String, negotiatedAlpn: ?String,
        resumed: Bool, provider: TlsProviderManifest, requestedServerName!: ?String = None,
        verifiedReferenceIdentity!: ?String = None) {
        if (cipherSuite.isEmpty()) {
            throw IllegalArgumentException("a negotiated TLS cipher suite must not be empty")
        }
        this.version = version
        this.cipherSuite = cipherSuite
        this.negotiatedAlpn = negotiatedAlpn
        this.resumed = resumed
        this.provider = provider
        this.requestedServerName = requestedServerName
        this.verifiedReferenceIdentity = verifiedReferenceIdentity
    }
}

/* Optional engine facet: engines that can report negotiated facts. */
public interface TlsHandshakeReporting {
    func handshakeInfo(): TlsHandshakeInfo
}

/*
 * Optional engine facet for a delegated signature. The engine exposes the
 * bounded signing input and accepts either the signature or a refusal; an
 * exception raised by the caller's signer must never cross the native boundary,
 * so the caller converts it to `fail` and reports it separately.
 */
public interface TlsExternalSigningEngine {
    /* The algorithm the peer selected for this signature. */
    func pendingSignatureAlgorithm(): TlsSignatureAlgorithm
    /* An owned copy of the exact bytes to sign. */
    func pendingSignatureInput(): Array<Byte>
    /* Supplies the signature. A throwing call must leave the request unaccepted
     * for `failSignature` to refuse. */
    func completeSignature(signature: Array<Byte>): Unit
    func failSignature(): Unit
}

/* Optional engine facet for one external raw-RSA private operation. */
public interface TlsExternalDecryptingEngine {
    /* An owned copy of the ciphertext, 1..1024 bytes. */
    func pendingDecryptionCiphertext(): Array<Byte>
    /* Consume or copy the modulus-sized block before returning; the caller
     * clears it immediately afterward. A throwing call must leave the request
     * unaccepted for `failDecryption` to refuse. */
    func completeDecryption(block: Array<Byte>): Unit
    func failDecryption(): Unit
}

/** Optional provider facet for a credential installed by this engine, including
 * a credential selected during SNI. Only queried while a key request is pending. */
public interface TlsBoundExternalKeyEngine {
    func pendingExternalKey(): ?TlsExternalKey
}

/* Optional engine facet for server-name context selection. */
public interface TlsServerNameSelectingEngine {
    /* Resolves the current native ClientHello against the table used at creation.
     * No caller-supplied name or fallback context can be substituted. */
    func selectServerContext(): Unit
}

/*
 * The provider-neutral engine. Every method is synchronous, non-blocking and
 * deterministic given the bytes fed so far; the owner decides when to feed or
 * drain. Counts are always byte counts of the named layer.
 */
public interface TlsEngine <: Resource {
    /* Advances the handshake by one step. */
    func handshakeStep(): TlsHandshakeStep
    /* Ciphertext bytes the engine has produced and not yet handed out. */
    func pendingCiphertext(): Int64
    /* Copies up to the destination's capacity out; returns that count. */
    func drainCiphertext(destination: Array<Byte>): Int64
    /* Accepts transport bytes; returns the accepted prefix. */
    func feedCiphertext(source: ByteView): Int64
    /* One plaintext read step into the destination. */
    func readPlaintext(destination: Array<Byte>): TlsPlaintextRead
    /* One plaintext write step from the source. */
    func writePlaintext(source: ByteView): TlsPlaintextWrite
    /* One shutdown step. */
    func shutdownStep(): TlsShutdownStep
    func close(): Unit
}

/* ---- shared step helpers ---- */

/* Every engine step must make progress; a stall is a fault, not a retry hint. */
func tlsNoProgress(what: String): TlsException {
    TlsException(TlsErrorCode.NoProgress, "TLS engine reported no progress during ${what}")
}

/* A caller stop is reported before any new provider or transport call. */
func checkTlsOptions(options: IOOptions, clock: Clock): Unit {
    options.checkActive(clock)
}
