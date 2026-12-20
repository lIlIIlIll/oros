package oros.hash

import oros.binary.getU64LE
import oros.bytes.ByteView
import std.math.rotate
import std.overflow.*

private const Prime1: UInt64 = 0x9e3779b185ebca87
private const Prime2: UInt64 = 0xc2b2ae3d27d4eb4f
private const Prime3: UInt64 = 0x165667b19e3779f9
private const Prime4: UInt64 = 0x85ebca77c2b2ae63
private const Prime5: UInt64 = 0x27d4eb2f165667c5

/// Incremental non-cryptographic XXH64. Each value owns its partial stripe, including after a copy.
/// Updates are serialized by the caller. The algorithm's word arithmetic is modulo 2^64.
public struct XxHash64 {
    private let seed: UInt64
    private var lanes: VArray<UInt64, $4>
    private var tail: VArray<UInt64, $4> = [0, 0, 0, 0]
    private var length: UInt64 = 0

    public init(seed!: UInt64 = 0) {
        this.seed = seed
        lanes = initialLanes(seed)
    }

    /// Restore the constructor seed without retaining a logical prefix.
    public mut func reset(): Unit {
        lanes = initialLanes(seed)
        length = 0
    }

    /// Append one byte. Reject cumulative lengths beyond UInt64.Max before modification.
    public mut func update(byte: Byte): Unit {
        if (length == UInt64.Max) { throw IllegalArgumentException("XXH64 length overflow") }
        appendByte(byte)
    }

    /// Borrow only for this call. Complete stripes bypass the tail buffer.
    public mut func update(bytes: ByteView): Unit {
        if (UInt64(bytes.size) > UInt64.Max - length) { throw IllegalArgumentException("XXH64 length overflow") }
        var offset: Int64 = 0
        while (offset < bytes.size && (length & 31) != 0) {
            appendByte(bytes[offset])
            offset++
        }
        while (bytes.size - offset >= 32) {
            for (i in 0..4) { lanes[i] = round(lanes[i], getU64LE(bytes, offset + i * 8)) }
            length += 32
            offset += 32
        }
        while (offset < bytes.size) {
            appendByte(bytes[offset])
            offset++
        }
    }

    private mut func appendByte(byte: Byte): Unit {
        let lane = Int64((length & 31) >> 3)
        let shift = (length & 7) * 8
        if (shift == 0) { tail[lane] = 0 }
        tail[lane] |= UInt64(byte) << shift
        length++
        if ((length & 31) == 0) {
            for (i in 0..4) { lanes[i] = round(lanes[i], tail[i]) }
        }
    }

    private func initialDigest(): UInt64 {
        if (length < 32) { return seed.wrappingAdd(Prime5) }
        var digest = rotate(lanes[0], 1).wrappingAdd(rotate(lanes[1], 7))
            .wrappingAdd(rotate(lanes[2], 12)).wrappingAdd(rotate(lanes[3], 18))
        for (i in 0..4) {
            digest = (digest ^ round(0, lanes[i])).wrappingMul(Prime1).wrappingAdd(Prime4)
        }
        digest
    }

    /// Return the current digest without changing any state.
    public prop value: UInt64 {
        get() {
            var digest = initialDigest().wrappingAdd(length)
            let complete = Int64((length & 31) >> 3)
            for (i in 0..complete) {
                digest ^= round(0, tail[i])
                digest = rotate(digest, 27).wrappingMul(Prime1).wrappingAdd(Prime4)
            }
            var word = tail[complete]
            if ((length & 4) != 0) {
                digest ^= (word & 0xffffffffu64).wrappingMul(Prime1)
                digest = rotate(digest, 23).wrappingMul(Prime2).wrappingAdd(Prime3)
                word = word >> 32
            }
            for (_ in 0..Int64(length & 3)) {
                digest ^= (word & 255).wrappingMul(Prime5)
                digest = rotate(digest, 11).wrappingMul(Prime1)
                word = word >> 8
            }
            digest = (digest ^ (digest >> 33)).wrappingMul(Prime2)
            digest = (digest ^ (digest >> 29)).wrappingMul(Prime3)
            digest ^ (digest >> 32)
        }
    }
}

private func initialLanes(seed: UInt64): VArray<UInt64, $4> {
    [seed.wrappingAdd(Prime1).wrappingAdd(Prime2), seed.wrappingAdd(Prime2), seed, seed.wrappingSub(Prime1)]
}

private func round(accumulator: UInt64, lane: UInt64): UInt64 {
    rotate(accumulator.wrappingAdd(lane.wrappingMul(Prime2)), 31).wrappingMul(Prime1)
}
