/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros.json

import oros.bytes.ByteView
import oros.io.{Reader, Writer}
import std.collection.*

class MemoryOutputStream <: Writer {
    private let buffer = ArrayList<Byte>()

    public func write(bytes: ByteView): Int64 {
        for (i in 0..bytes.size) { buffer.add(bytes[i]) }
        bytes.size
    }

    public func toByteArray(): Array<Byte> {
        buffer.toArray()
    }

    public func toUtf8String(): String {
        String.fromUtf8(toByteArray())
    }
}

class ByteArrayInputStream <: Reader {
    private let bytes: Array<Byte>
    private var start: Int64
    private var remain: Int64

    public init(bytes: Array<Byte>) {
        this.bytes = bytes
        this.start = 0
        this.remain = bytes.size
    }

    public init(text: String) {
        this(unsafe { text.rawData() })
    }

    public func read(buf: Array<Byte>): Int64 {
        if (remain == 0) {
            return 0
        }
        let size = if (buf.size <= remain) {
            buf.size
        } else {
            remain
        }
        bytes.copyTo(buf, start, 0, size)
        start += size
        remain -= size
        size
    }

}

class FixedChunkInputStream <: Reader {
    private let bytes: Array<Byte>
    private let chunkSize: Int64
    private var start: Int64 = 0

    public init(text: String, chunkSize: Int64) {
        unsafe {
            this.bytes = text.rawData()
        }
        this.chunkSize = chunkSize
    }

    public func read(buf: Array<Byte>): Int64 {
        if (start >= bytes.size) {
            return 0
        }
        let remaining = bytes.size - start
        var readSize = chunkSize
        if (readSize > buf.size) {
            readSize = buf.size
        }
        if (readSize > remaining) {
            readSize = remaining
        }
        bytes.copyTo(buf, start, 0, readSize)
        start += readSize
        readSize
    }
}

/// Emits exactly one caller-selected prefix before exposing the remainder.
/// This catches tokens whose semantic state must survive every possible chunk
/// boundary without turning a zero-length read into a false end-of-input.
class SplitPointInputStream <: Reader {
    private let bytes: Array<Byte>
    private let splitPoint: Int64
    private var start: Int64 = 0

    public init(text: String, splitPoint: Int64) {
        unsafe { this.bytes = text.rawData() }
        this.splitPoint = splitPoint
    }

    public init(bytes: Array<Byte>, splitPoint: Int64) {
        this.bytes = bytes
        this.splitPoint = splitPoint
    }

    public func read(buf: Array<Byte>): Int64 {
        if (start >= bytes.size) { return 0 }
        let boundary = if (start < splitPoint) { splitPoint } else { bytes.size }
        var readSize = boundary - start
        if (readSize > buf.size) { readSize = buf.size }
        bytes.copyTo(buf, start, 0, readSize)
        start += readSize
        readSize
    }
}
