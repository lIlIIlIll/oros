package oros.compress

import oros.io.{Reader, Writer}

/// Exactly one RFC 1951 stream, RFC 1950 envelope, or RFC 1952 member.
public enum CompressionFormat {
    | RawDeflate | Zlib | Gzip
}

/// Inclusive byte limits for one transfer, not an allocation request.
public struct CompressionLimits {
    public let maxInputBytes: Int64
    public let maxOutputBytes: Int64

    public init(maxInputBytes: Int64, maxOutputBytes: Int64) {
        if (maxInputBytes < 0 || maxOutputBytes < 0) {
            throw IllegalArgumentException("Negative compression limit")
        }
        this.maxInputBytes = maxInputBytes
        this.maxOutputBytes = maxOutputBytes
    }
}

/**
 * Explicit synchronous provider. Borrow distinct streams through return; never close or flush them.
 * Read through EOF (at most one byte past the input limit) and return accepted output bytes.
 * IOException.transferred counts output even for input failures. Output may be partial or unverified
 * on failure. LimitExceeded never writes past the limit. No format detection or dictionary fallback.
 */
public interface DeflateCodec {
    /// Encode one stream, including a valid stream for empty input.
    func compress(format: CompressionFormat, source: Reader, target: Writer, limits: CompressionLimits): Int64

    /// Reject invalid checksums and trailing data (InvalidData) and truncated input (UnexpectedEof).
    func decompress(format: CompressionFormat, source: Reader, target: Writer, limits: CompressionLimits): Int64
}
