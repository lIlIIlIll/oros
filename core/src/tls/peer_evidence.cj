package oros.tls

/** Evidence from this handshake only. Resumption does not prove a fresh
 * certificate exchange. A server may have accepted an anonymous client. */
public enum TlsPeerEvidence {
    | Resumed
    | NoPeerCertificate
    | Verified(TlsVerifiedPeer)
}

/** Provider-reported peer certificates in received order, not a constructed
 * trust path. The snapshot remains readable after engine and session close. */
public class TlsVerifiedPeer {
    private let received: Array<TlsCertificate>
    /** The checked DNS name or IP, not SNI. Absent for a client certificate. */
    public let verifiedReferenceIdentity: ?String
    /** Zero-based index in the configured pin list, not a chain position. */
    public let matchedPinIndex: ?Int64

    /** Provider construction. Preserve duplicates; refuse an empty sequence,
     * empty reference name or negative pin index. The provider owns validation. */
    public init(certificates: Array<TlsCertificate>, reference!: ?String = None, matchedPinIndex!: ?Int64 = None) {
        if (certificates.isEmpty() || reference == Some("")) {
            throw IllegalArgumentException("Invalid verified peer evidence")
        }
        if (let Some(index) <- matchedPinIndex && index < 0) {
            throw IllegalArgumentException("Negative matched TLS pin index")
        }
        received = certificates.clone()
        verifiedReferenceIdentity = reference
        this.matchedPinIndex = matchedPinIndex
    }

    public prop size: Int64 { get() { received.size } }
    /** Leaf at index zero. Out-of-range indices throw IndexOutOfBoundsException. */
    public operator func [](index: Int64): TlsCertificate { received[index] }
}

/** Optional engine facet. Query after a successful handshake and before close.
 * Do not advance the engine, invoke application services or perform I/O. */
public interface TlsPeerEvidenceReporting {
    func peerEvidence(): TlsPeerEvidence
}
