/*
 * Linux DNS transaction identifiers for `oros.net.DnsClient`.
 *
 * `oros.net` has no platform entropy of its own: a pure consumer cannot query
 * DNS until it selects a provider. This class is that selection for Linux and
 * is the only place the client's identifier source touches the operating
 * system. It reads two bytes from `/dev/urandom` per identifier and fails the
 * query when the device cannot supply them, so a predictable fallback never
 * exists. Importing this package starts no thread and opens no descriptor.
 */
package oros_linux.net

import oros.binary.getU16BE
import oros.bytes.ByteView
import oros.crypto.SecureRandom
import oros.net.DnsTransactionIds
import std.fs.{File, OpenMode}

/*
 * One `open`/`read`/`close` cycle per identifier. `/dev/urandom` never blocks
 * after the Linux kernel initialises its pool, so this is not a second I/O
 * host: there is no thread, queue, or poll set here.
 */
public class LinuxDnsTransactionIds <: DnsTransactionIds {
    /* The device path; absolute and NUL-free, checked at construction. */
    public let path: String
    private let entropy: SecureRandom

    public init(path!: String = "/dev/urandom") {
        if (path.isEmpty() || path.size > 4096 || !path.startsWith("/") || path.contains("\u{0}")) {
            throw IllegalArgumentException("DNS entropy path must be absolute and bounded")
        }
        this.path = path
        entropy = LinuxSecureRandom(path)
    }

    public func next(): UInt16 {
        getU16BE(ByteView(entropy.randomBytes(2)), 0)
    }
}

/// Linux kernel entropy for small secrets. No file stays open between requests.
/// A short device read is a failure; the caller never receives a partial secret.
public class LinuxSecureRandom <: SecureRandom {
    private let path: String

    public init() { this("/dev/urandom") }

    // Only the existing DNS device selection may substitute a path.
    internal init(path: String) { this.path = path }

    public func randomBytes(size: Int64): Array<Byte> {
        if (size < 0 || size > 256) { throw IllegalArgumentException("entropy request must be 0..256 bytes") }
        let bytes = Array<Byte>(size, repeat: 0u8)
        if (size == 0) { return bytes }
        let source = File(path, OpenMode.Read)
        try {
            if (source.read(bytes) != size) {
                throw IllegalStateException("entropy source returned an incomplete value")
            }
            bytes
        } finally {
            source.close()
        }
    }
}
