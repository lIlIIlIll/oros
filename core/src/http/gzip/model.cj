/*
 * Optional gzip (RFC 1952) response-content decoding contract.
 *
 * Adapted from Wirestack `src/gzip/model.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-content.md).
 *
 * Changed for Oros: the package is `oros.http.gzip`; Wirestack's
 * `NetworkPhase`/`Retryability` annotations are gone because this slice has no
 * network error taxonomy. The decoder is a bounded pure-format core plus a
 * `DirectReader` adapter over `oros.io`, never an HTTP body stream. No zlib and
 * no native provider is linked: the DEFLATE tables and the bit reader are the
 * upstream Apache-2.0 implementation.
 *
 * The counting contract, fixed here before the adapter exists, keeps three
 * quantities apart on purpose:
 *   - `encodedBytesRead` — compressed bytes the reader actually pulled from the
 *     source, including bounded read-ahead that no DEFLATE symbol consumed yet;
 *   - `decodedBytes` — cumulative plaintext the codec produced, including bytes
 *     a later integrity failure invalidates as a statement about the message;
 *   - `deliveredBytes` — plaintext accepted into the caller's destination
 *     buffers. Only this number describes a caller-visible prefix, and it is
 *     what a failed `read` reports as `IOException.transferred`.
 * A failure never reports the source's compressed `transferred` as the outer
 * count; the underlying `IOException` is kept as a cause with `nativeStatus`.
 *
 * Ratio policy: absolute input/output limits always apply and a ratio never
 * replaces them. When `maximumExpansionRatio` is set, it is checked once per
 * member at that member's DEFLATE end using the member's own consumed
 * compressed bytes and produced plaintext — never the read-ahead that already
 * holds the next member or trailing garbage. The comparison multiplies
 * bounded values: `decoded <= 1 GiB` and `denominator <= 1_000_000` give a
 * product below 2^50, and `encoded <= 1 GiB` with `numerator <= 1_000_000`
 * below 2^50, so no checked multiplication can overflow.
 */

package oros.http.gzip

import oros.io.{IOErrorKind, IOException}

/* Stable gzip decoding failure categories. */
public enum GzipErrorCode <: Equatable<GzipErrorCode> {
    /* Compressed bytes exceed the absolute input bound. */
    | InputLimit
    /* Decoded bytes exceed the absolute output bound. */
    | OutputLimit
    /* A gzip header exceeds its scan bound. */
    | HeaderLimit
    /* Concatenated members exceed the configured count. */
    | MemberLimit
    /* DEFLATE blocks exceed the configured count. */
    | BlockLimit
    /* Per-member expansion exceeds the configured ratio. */
    | RatioLimit
    /* The gzip identifier, method or reserved flags are invalid. */
    | InvalidHeader
    /* An invalid block, Huffman table or history reference was found. */
    | InvalidDeflate
    /* Header or payload CRC does not match. */
    | ChecksumMismatch
    /* Member ISIZE does not match decoded bytes. */
    | SizeMismatch
    /* Gzip framing or DEFLATE ends prematurely. */
    | UnexpectedEof
    /* Non-member bytes follow a completed gzip member. */
    | TrailingData
    /* The response coding is unknown or layered. */
    | UnsupportedCoding
    /* The decoded body was closed locally. */
    | Closed
    /* A single-owner read or close overlapped another call. */
    | ConcurrentOperation

    public operator func ==(other: GzipErrorCode): Bool {
        match ((this, other)) {
            case (GzipErrorCode.InputLimit, GzipErrorCode.InputLimit) => true
            case (GzipErrorCode.OutputLimit, GzipErrorCode.OutputLimit) => true
            case (GzipErrorCode.HeaderLimit, GzipErrorCode.HeaderLimit) => true
            case (GzipErrorCode.MemberLimit, GzipErrorCode.MemberLimit) => true
            case (GzipErrorCode.BlockLimit, GzipErrorCode.BlockLimit) => true
            case (GzipErrorCode.RatioLimit, GzipErrorCode.RatioLimit) => true
            case (GzipErrorCode.InvalidHeader, GzipErrorCode.InvalidHeader) => true
            case (GzipErrorCode.InvalidDeflate, GzipErrorCode.InvalidDeflate) => true
            case (GzipErrorCode.ChecksumMismatch, GzipErrorCode.ChecksumMismatch) => true
            case (GzipErrorCode.SizeMismatch, GzipErrorCode.SizeMismatch) => true
            case (GzipErrorCode.UnexpectedEof, GzipErrorCode.UnexpectedEof) => true
            case (GzipErrorCode.TrailingData, GzipErrorCode.TrailingData) => true
            case (GzipErrorCode.UnsupportedCoding, GzipErrorCode.UnsupportedCoding) => true
            case (GzipErrorCode.Closed, GzipErrorCode.Closed) => true
            case (GzipErrorCode.ConcurrentOperation, GzipErrorCode.ConcurrentOperation) => true
            case _ => false
        }
    }

    public operator func !=(other: GzipErrorCode): Bool { !(this == other) }
}

/*
 * A format, integrity or configured-limit failure.
 *
 * It is an `oros.io.IOException` so a `DirectReader` caller sees the same
 * progress contract as every other Oros reader: `transferred` is the plaintext
 * this failing call wrote into the caller's buffer, never the compressed
 * `transferred` of an inner source read. That inner failure, when there is one,
 * is retained verbatim in `causes`, which keeps its own `nativeStatus` and
 * progress. Message text is diagnostic and never a control-flow contract.
 */
public class GzipException <: IOException {
    public let code: GzipErrorCode

    public init(code: GzipErrorCode, message: String, cause!: ?Exception = None<Exception>,
        delivered!: Int64 = 0) {
        super(gzipErrorKind(code), message, transferred: delivered, causes: gzipCauses(cause))
        this.code = code
    }

    /* The first retained inner failure, if any. */
    public prop cause: ?Exception {
        get() {
            let retained = causes
            if (retained.isEmpty()) { None<Exception> } else { Some(retained[0]) }
        }
    }

    protected override func getClassName(): String { "GzipException" }
}

/* The retained inner failure list for one decode verdict. */
func gzipCauses(cause: ?Exception): Array<Exception> {
    match (cause) {
        case Some(error) => [error]
        case None => []
    }
}

/* Maps a format category onto the shared I/O kind; the code stays authoritative. */
func gzipErrorKind(code: GzipErrorCode): IOErrorKind {
    match (code) {
        case GzipErrorCode.InputLimit | GzipErrorCode.OutputLimit | GzipErrorCode.HeaderLimit |
            GzipErrorCode.MemberLimit | GzipErrorCode.BlockLimit | GzipErrorCode.RatioLimit =>
            IOErrorKind.LimitExceeded
        case GzipErrorCode.InvalidHeader | GzipErrorCode.InvalidDeflate |
            GzipErrorCode.ChecksumMismatch | GzipErrorCode.SizeMismatch |
            GzipErrorCode.TrailingData | GzipErrorCode.UnsupportedCoding =>
            IOErrorKind.InvalidData
        case GzipErrorCode.UnexpectedEof => IOErrorKind.UnexpectedEof
        case GzipErrorCode.Closed | GzipErrorCode.ConcurrentOperation => IOErrorKind.Closed
    }
}

/*
 * Per-member expansion policy. A compressed member may expand by at most
 * `numerator / denominator` times; both are plain bounds, not measurements.
 * The check point is the member's DEFLATE end, before its trailer is read.
 */
public class GzipRatioPolicy <: Equatable<GzipRatioPolicy> & ToString {
    public let numerator: UInt64
    public let denominator: UInt64

    public init(numerator!: UInt64 = 200u64, denominator!: UInt64 = 1u64) {
        if (numerator < 1u64 || numerator > 1000000u64) {
            throw IllegalArgumentException("gzip ratio numerator must be from 1 through 1000000")
        }
        if (denominator < 1u64 || denominator > 1000000u64) {
            throw IllegalArgumentException("gzip ratio denominator must be from 1 through 1000000")
        }
        this.numerator = numerator
        this.denominator = denominator
    }

    /* Value equality for configuration comparisons. */
    public operator func ==(other: GzipRatioPolicy): Bool {
        numerator == other.numerator && denominator == other.denominator
    }

    public operator func !=(other: GzipRatioPolicy): Bool { !(this == other) }

    public func toString(): String { "${numerator}/${denominator}" }

    /*
     * Overflow-safe membership test under the fixed ceilings documented above.
     * `decoded * denominator <= encoded * numerator`.
     */
    func allows(encoded: Int64, decoded: Int64): Bool {
        if (encoded <= 0) { return decoded == 0 }
        UInt64(decoded) * denominator <= UInt64(encoded) * numerator
    }
}

/* Absolute per-body bounds; a compression ratio never replaces these limits. */
public class GzipLimits {
    /* Compressed bytes actually read, including header, trailer and read-ahead. */
    public let maximumEncodedBytes: Int64
    /* Cumulative decoded bytes across all accepted members. */
    public let maximumDecodedBytes: Int64
    /* Bytes scanned per gzip header, including optional fields. */
    public let maximumHeaderBytes: Int64
    /* Accepted gzip members; the default rejects concatenation. */
    public let maximumMembers: Int64
    /* Cumulative DEFLATE blocks, including empty blocks. */
    public let maximumBlocks: Int64
    /* Maximum retained unread compressed input. */
    public let inputBufferBytes: Int64
    /* Maximum decoded bytes one `read` call may produce. */
    public let maximumReadBytes: Int64
    /* Optional per-member expansion policy checked at DEFLATE end. */
    public let ratio: ?GzipRatioPolicy

    /*
     * Conservative codec storage: the fixed 32 KiB history window, bounded
     * canonical tables and the retained compressed input buffer. Caller
     * destinations and returned ByteViews are excluded.
     */
    public prop maximumRetainedBytes: UInt64 { get() { UInt64(128 * 1024 + inputBufferBytes) } }

    /*
     * Checks positive policy values against fixed hard ceilings.
     * @param maximumEncodedBytes Input cap, at most 1 GiB.
     * @param maximumDecodedBytes Output cap, at most 1 GiB.
     * @param maximumHeaderBytes Header scan cap, at most 64 KiB.
     * @param maximumMembers Member count, at most 128.
     * @param maximumBlocks Block count, at most 65536.
     * @param inputBufferBytes Input buffer, at most 64 KiB.
     * @param maximumReadBytes Per-read output, at most 64 KiB.
     * @param ratio Optional expansion policy; absolute limits still apply.
     */
    public init(maximumEncodedBytes!: Int64 = 64 * 1024 * 1024,
        maximumDecodedBytes!: Int64 = 64 * 1024 * 1024, maximumHeaderBytes!: Int64 = 4096,
        maximumMembers!: Int64 = 1, maximumBlocks!: Int64 = 4096,
        inputBufferBytes!: Int64 = 4096, maximumReadBytes!: Int64 = 16 * 1024,
        ratio!: ?GzipRatioPolicy = None<GzipRatioPolicy>) {
        if (maximumEncodedBytes < 1 || maximumEncodedBytes > 1073741824) {
            throw IllegalArgumentException("gzip maximumEncodedBytes is outside its hard bound")
        }
        if (maximumDecodedBytes < 1 || maximumDecodedBytes > 1073741824) {
            throw IllegalArgumentException("gzip maximumDecodedBytes is outside its hard bound")
        }
        if (maximumHeaderBytes < 1 || maximumHeaderBytes > 65536) {
            throw IllegalArgumentException("gzip maximumHeaderBytes is outside its hard bound")
        }
        if (maximumMembers < 1 || maximumMembers > 128) {
            throw IllegalArgumentException("gzip maximumMembers is outside its hard bound")
        }
        if (maximumBlocks < 1 || maximumBlocks > 65536) {
            throw IllegalArgumentException("gzip maximumBlocks is outside its hard bound")
        }
        if (inputBufferBytes < 1 || inputBufferBytes > 65536) {
            throw IllegalArgumentException("gzip inputBufferBytes is outside its hard bound")
        }
        if (maximumReadBytes < 1 || maximumReadBytes > 65536) {
            throw IllegalArgumentException("gzip maximumReadBytes is outside its hard bound")
        }
        this.maximumEncodedBytes = maximumEncodedBytes
        this.maximumDecodedBytes = maximumDecodedBytes
        this.maximumHeaderBytes = maximumHeaderBytes
        this.maximumMembers = maximumMembers
        this.maximumBlocks = maximumBlocks
        this.inputBufferBytes = inputBufferBytes
        this.maximumReadBytes = maximumReadBytes
        this.ratio = ratio
    }
}

/*
 * One member's own accounting. `encoded` counts only compressed bytes this
 * member's DEFLATE consumed, so a read-ahead that already holds the next member
 * or trailing garbage cannot dilute the ratio. `decoded` counts produced
 * plaintext for the same member.
 */
struct GzipMemberAccounting {
    let encoded: Int64
    let decoded: Int64

    init(encoded: Int64, decoded: Int64) {
        this.encoded = encoded
        this.decoded = decoded
    }
}
