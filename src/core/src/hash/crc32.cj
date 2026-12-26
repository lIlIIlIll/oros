package oros.hash

import oros.bytes.ByteView

/*
 * One table shared by every instance, so a stream codec no longer builds 256
 * entries for each decoder. It is written only during construction and is not
 * part of the package's public surface. Declared before `Crc32` because a
 * top-level `let` must precede its use site.
 */
internal func buildReflectedCrcTable(polynomial: UInt32): Array<UInt32> {
    let table = Array<UInt32>(256, repeat: 0u32)
    for (index in 0..256) {
        var value = UInt32(index)
        for (_ in 0..8) {
            value = if ((value & 1u32) != 0u32) {
                (value >> UInt64(1)) ^ polynomial
            } else {
                value >> UInt64(1)
            }
        }
        table[index] = value
    }
    table
}

private let crc32Table: Array<UInt32> = buildReflectedCrcTable(0xedb88320u32)

/*
 * Incremental IEEE 802.3 CRC-32: the reflected polynomial 0xEDB88320 that gzip,
 * zlib and PNG use.
 *
 * The register starts at 0xFFFFFFFF and `value` applies the final one's
 * complement, so one stream may be fed in arbitrary chunks and read once at its
 * end. It is a value type: copy the struct to snapshot progress, and call
 * `reset` to start the next member on the same variable. The 256-entry table is
 * a file-private `let`, built once on first use and never reachable from a
 * consumer, so a consumer pays no per-instance table build and no per-byte
 * allocation.
 *
 * One instance is not thread-safe by itself; its owner serializes updates.
 */
public struct Crc32 {
    private var register: UInt32

    public init() {
        register = 0xffffffffu32
    }

    /* Returns the register to its initial value; `value` is then 0 for no input. */
    public mut func reset(): Unit {
        register = 0xffffffffu32
    }

    /* Folds one octet into the running checksum. */
    public mut func update(byte: Byte): Unit {
        register = (register >> UInt64(8)) ^ crc32Table[Int64((register ^ UInt32(byte)) & 255u32)]
    }

    /* Folds a borrowed block into the running checksum without copying it. */
    public mut func update(bytes: ByteView): Unit {
        for (index in 0..bytes.size) {
            update(bytes[index])
        }
    }

    /* Checksum of every byte fed since construction or the last `reset`. */
    public prop value: UInt32 {
        get() { register ^ 0xffffffffu32 }
    }
}
