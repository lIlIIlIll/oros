package oros.crypto

/// Explicit cryptographic entropy. A successful request returns a fresh array of exactly
/// `size` bytes. A provider may reject unsupported sizes; failures never select a fallback.
public interface SecureRandom {
    func randomBytes(size: Int64): Array<Byte>
}

/// SHA-256 of the exact input, including empty input. The result owns 32 bytes.
/// Do not mutate the borrowed input until the operation returns.
public interface Sha256Digest {
    func sha256(input: Array<Byte>): Array<Byte>
}

/// The legacy SHA-1/Base64 transformation required by RFC 6455, not an authentication
/// or signature primitive. The provider may restrict input length to handshake sizes.
public interface Sha1Base64Digest {
    func sha1Base64(input: Array<Byte>): String
}
