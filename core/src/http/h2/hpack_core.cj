/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/hpack_core.cj, under Apache-2.0, with the RFC 7541
 * Appendix A static table verified entry-by-entry against
 * https://www.rfc-editor.org/rfc/rfc7541.txt and reproduced under the IETF
 * Trust Revised BSD License; see THIRD_PARTY_NOTICES.md. Modified for Oros:
 * final package `oros.http.h2` and the shared exception lives here instead of
 * a separate file.
 */
internal package oros.http.h2

import std.collection.ArrayList

public class HpackException <: Exception {
    public init(message: String) { super(message) }
    protected override func getClassName(): String { "HpackException" }
}

/** One owned HPACK header field. RFC table accounting adds 32 octets. */
public class HpackHeaderField {
    public let name: String
    public let value: String
    public let sensitive: Bool

    public prop tableSize: UInt64 {
        get() { UInt64(name.toArray().size) + UInt64(value.toArray().size) + 32u64 }
    }

    public init(name: String, value: String, sensitive!: Bool = false) {
        this.name = name
        this.value = value
        this.sensitive = sensitive
    }
}

public struct HpackIntegerResult {
    public let value: UInt64
    public let nextOffset: Int64
    public init(value: UInt64, nextOffset: Int64) { this.value = value; this.nextOffset = nextOffset }
}

public class HpackStringResult {
    private let ownedBytes: Array<Byte>
    public let nextOffset: Int64

    public prop bytes: Array<Byte> { get() { ownedBytes.clone() } }

    public init(bytes: Array<Byte>, nextOffset: Int64) {
        ownedBytes = bytes.clone()
        this.nextOffset = nextOffset
    }
}

/** Encodes an HPACK prefixed integer while retaining caller-supplied high bits. */
public func encodeHpackInteger(value: UInt64, prefixBits: UInt8, prefix!: Byte = 0u8): Array<Byte> {
    let prefixMaximum = hpackPrefixMaximum(prefixBits)
    let lowMask = UInt8(prefixMaximum)
    if ((prefix & lowMask) != 0u8) {
        throw IllegalArgumentException("HPACK integer prefix already uses value bits")
    }
    let output = ArrayList<Byte>()
    if (value < prefixMaximum) {
        output.add(prefix | UInt8(value))
        return output.toArray()
    }
    output.add(prefix | lowMask)
    var remaining = value - prefixMaximum
    while (remaining >= 128u64) {
        output.add(UInt8(remaining & 0x7fu64) | 0x80u8)
        remaining = remaining / 128u64
    }
    output.add(UInt8(remaining))
    output.toArray()
}

/** Decodes an HPACK prefixed integer with truncation and UInt64 overflow checks. */
public func decodeHpackInteger(input: Array<Byte>, offset: Int64, prefixBits: UInt8): HpackIntegerResult {
    if (offset < 0 || offset >= input.size) {
        throw HpackException("HPACK integer is truncated")
    }
    let prefixMaximum = hpackPrefixMaximum(prefixBits)
    var value = UInt64(input[offset] & UInt8(prefixMaximum))
    if (value < prefixMaximum) { return HpackIntegerResult(value, offset + 1) }

    var cursor = offset + 1
    var multiplier = 1u64
    var continuationCount: Int64 = 0
    while (cursor < input.size && continuationCount < 10) {
        let octet = input[cursor]
        let digit = UInt64(octet & 0x7fu8)
        if (digit > (UInt64.Max - value) / multiplier) {
            throw HpackException("HPACK integer overflows UInt64")
        }
        value += digit * multiplier
        cursor += 1
        continuationCount += 1
        if ((octet & 0x80u8) == 0u8) { return HpackIntegerResult(value, cursor) }
        if (multiplier > UInt64.Max / 128u64) {
            throw HpackException("HPACK integer continuation is too long")
        }
        multiplier *= 128u64
    }
    if (cursor >= input.size) {
        throw HpackException("HPACK integer continuation is truncated")
    }
    throw HpackException("HPACK integer continuation is too long")
}

/** Encodes one bounded HPACK string literal, optionally using RFC Huffman. */
public func encodeHpackString(
    value: Array<Byte>,
    huffman!: Bool = false,
    maxEncodedBytes!: UInt64 = 65536u64
): Array<Byte> {
    let encoded = if (huffman) {
        encodeHpackHuffman(value, maxOutputBytes: maxEncodedBytes)
    } else {
        if (UInt64(value.size) > maxEncodedBytes) {
            throw HpackException("HPACK string exceeds the configured encoded limit")
        }
        value.clone()
    }
    let prefix = encodeHpackInteger(UInt64(encoded.size), 7u8, prefix: if (huffman) { 0x80u8 } else { 0u8 })
    let output = ArrayList<Byte>()
    for (octet in prefix) { output.add(octet) }
    for (octet in encoded) { output.add(octet) }
    output.toArray()
}

/** Decodes one HPACK string with separate encoded and decoded hard limits. */
public func decodeHpackString(
    input: Array<Byte>,
    offset: Int64,
    maxBytes: UInt64,
    maxEncodedBytes!: UInt64 = 65536u64
): HpackStringResult {
    if (offset < 0 || offset >= input.size) {
        throw HpackException("HPACK string is truncated")
    }
    let huffman = (input[offset] & 0x80u8) != 0u8
    let length = decodeHpackInteger(input, offset, 7u8)
    if (length.value > maxEncodedBytes || length.value > UInt64(Int64.Max)) {
        throw HpackException("HPACK string exceeds the configured encoded limit")
    }
    let count = Int64(length.value)
    if (length.nextOffset > input.size || count > input.size - length.nextOffset) {
        throw HpackException("HPACK string payload is truncated")
    }
    let encoded = Array<Byte>(count, repeat: 0u8)
    for (index in 0..count) { encoded[index] = input[length.nextOffset + index] }
    let output = if (huffman) {
        decodeHpackHuffman(encoded, maxOutputBytes: maxBytes)
    } else {
        if (length.value > maxBytes) {
            throw HpackException("HPACK string exceeds the configured decoded limit")
        }
        encoded
    }
    HpackStringResult(output, length.nextOffset + count)
}

public func hpackStaticTableSize(): UInt64 { 61u64 }

/*
 * RFC 7541 Appendix A static table, transcribed and verified against the RFC
 * text. Static table: IETF RFC 7541; see THIRD_PARTY_NOTICES.md.
 */
private let HpackStaticNames: Array<String> = [
    ":authority", ":method", ":method", ":path", ":path", ":scheme",
    ":scheme", ":status", ":status", ":status", ":status", ":status",
    ":status", ":status", "accept-charset", "accept-encoding", "accept-language", "accept-ranges",
    "accept", "access-control-allow-origin", "age", "allow", "authorization", "cache-control",
    "content-disposition", "content-encoding", "content-language", "content-length", "content-location", "content-range",
    "content-type", "cookie", "date", "etag", "expect", "expires",
    "from", "host", "if-match", "if-modified-since", "if-none-match", "if-range",
    "if-unmodified-since", "last-modified", "link", "location", "max-forwards", "proxy-authenticate",
    "proxy-authorization", "range", "referer", "refresh", "retry-after", "server",
    "set-cookie", "strict-transport-security", "transfer-encoding", "user-agent", "vary", "via",
    "www-authenticate"
]

private let HpackStaticValues: Array<String> = [
    "", "GET", "POST", "/", "/index.html", "http", "https", "200", "204", "206", "304", "400",
    "404", "500", "", "gzip, deflate", "", "", "", "", "", "", "", "",
    "", "", "", "", "", "", "", "", "", "", "", "",
    "", "", "", "", "", "", "", "", "", "", "", "",
    "", "", "", "", "", "", "", "", "", "", "", "",
    ""
]

/** Returns RFC 7541 Appendix A's one-based static-table entry. */
public func hpackStaticTableEntry(index: UInt64): HpackHeaderField {
    if (index < 1u64 || index > hpackStaticTableSize()) {
        throw HpackException("HPACK static-table index is outside [1, 61]")
    }
    HpackHeaderField(HpackStaticNames[Int64(index - 1u64)], HpackStaticValues[Int64(index - 1u64)])
}

private func hpackPrefixMaximum(prefixBits: UInt8): UInt64 {
    if (prefixBits == 0u8 || prefixBits > 8u8) {
        throw IllegalArgumentException("HPACK integer prefix width must be in [1, 8]")
    }
    if (prefixBits == 8u8) { 255u64 } else { (1u64 << UInt64(prefixBits)) - 1u64 }
}
