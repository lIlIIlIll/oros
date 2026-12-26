package oros.hash

import oros.bytes.ByteView

/*
 * Castagnoli CRC-32C: reflected polynomial 0x82F63B78, distinct from the IEEE
 * Crc32 used by ZIP and gzip. Like Crc32 it is an incremental value type: copy
 * an instance to snapshot progress, and call reset to begin another message.
 * The shared table is built once and is not reachable from consumers.
 */
private let crc32cTable: Array<UInt32> = buildReflectedCrcTable(0x82f63b78u32)

/// Incremental Castagnoli CRC-32C, not a substitute for Crc32.
public struct Crc32c {
    private var register: UInt32

    public init() {
        register = 0xffffffffu32
    }

    /// Return to the empty-input state so value is then zero.
    public mut func reset(): Unit {
        register = 0xffffffffu32
    }

    /// Fold one octet into the running checksum.
    public mut func update(byte: Byte): Unit {
        register = (register >> UInt64(8)) ^ crc32cTable[Int64((register ^ UInt32(byte)) & 255u32)]
    }

    /// Fold a borrowed block without copying it.
    public mut func update(bytes: ByteView): Unit {
        for (index in 0..bytes.size) {
            update(bytes[index])
        }
    }

    /// Checksum of every byte fed since construction or the last reset; non-terminal.
    public prop value: UInt32 {
        get() { register ^ 0xffffffffu32 }
    }
}
