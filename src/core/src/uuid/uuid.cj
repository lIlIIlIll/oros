package oros.uuid

import oros.binary.{getU64BE, putU64BE}
import oros.bytes.ByteView
import oros.crypto.SecureRandom
import oros.text.asciiHexValue

/// An immutable RFC 9562 value. Parsing preserves all 128 bits, independent of version.
public struct Uuid <: Equatable<Uuid> & Hashable & ToString {
    private let high: UInt64
    private let low: UInt64

    private init(high: UInt64, low: UInt64) {
        this.high = high
        this.low = low
    }

    // Derive expands outside the type on the target Daily and cannot access private words.
    public operator func ==(other: Uuid): Bool { high == other.high && low == other.low }

    public func hashCode(): Int64 {
        var hasher = DefaultHasher()
        hasher.write(high)
        hasher.write(low)
        hasher.finish()
    }

    /// Require hyphenated 8-4-4-4-12 hexadecimal, either case. Invalid text throws IllegalArgumentException.
    public static func parse(text: String): Uuid {
        if (text.size != 36) { throw IllegalArgumentException("Expected 36 UUID bytes") }
        var high: UInt64 = 0
        var low: UInt64 = 0
        for (i in 0..36) {
            if (separator(i)) {
                if (text[i] != b'-') { throw IllegalArgumentException("Expected UUID separator") }
                continue
            }
            let digit = asciiHexValue(text[i]) ?? throw IllegalArgumentException("Invalid UUID digit")
            if (i < 18) {
                high = (high << 4) | UInt64(digit)
            } else {
                low = (low << 4) | UInt64(digit)
            }
        }
        Uuid(high, low)
    }

    /// Snapshot exactly 16 network-order bytes, rejecting other lengths with IllegalArgumentException.
    public static func fromBytes(input: ByteView): Uuid {
        if (input.size != 16) { throw IllegalArgumentException("UUID requires exactly 16 bytes") }
        Uuid(getU64BE(input, 0), getU64BE(input, 8))
    }

    /// Request 16 bytes synchronously. No fallback on failure; a wrong count is an IllegalStateException.
    public static func v4(source: SecureRandom): Uuid {
        let bytes = source.randomBytes(16)
        if (bytes.size != 16) { throw IllegalStateException("Invalid entropy length") }
        bytes[6] = (bytes[6] & 0x0fu8) | 0x40u8
        bytes[8] = (bytes[8] & 0x3fu8) | 0x80u8
        fromBytes(ByteView(bytes))
    }

    /// Return a fresh network-order snapshot.
    public func toBytes(): Array<Byte> {
        let bytes = Array<Byte>(16, repeat: 0)
        putU64BE(bytes, 0, high)
        putU64BE(bytes, 8, low)
        bytes
    }

    /// Canonical lowercase ASCII.
    public func toString(): String {
        let result = Array<Byte>(36, repeat: b'-')
        var digit: Int64 = 0
        for (i in 0..36) {
            if (separator(i)) { continue }
            let word = if (digit < 16) { high } else { low }
            let shift = UInt64((15 - digit % 16) * 4)
            result[i] = "0123456789abcdef"[Int64((word >> shift) & 15)]
            digit++
        }
        String.fromUtf8(result)
    }
}

private func separator(i: Int64): Bool { i == 8 || i == 13 || i == 18 || i == 23 }
