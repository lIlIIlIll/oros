package oros.io

import oros.bytes.ByteView

/*
 * Writable, seekable memory storage. The instance owns its bytes: a shared
 * input array is copied on construction, so external writes cannot corrupt the
 * stream's state machine.
 *
 * Position and length move independently. Writing past `length` zero-fills the
 * hole, and truncating never re-exposes bytes that were dropped.
 */
public class MemoryStream <: Reader & Writer & ByteWriter & Seekable & Sized & Resizable & Flusher
    & ReaderAt & WriterAt & BufferedRead & ByteSource {
    private var bytes: Array<Byte>
    private var used: Int64 = 0
    private var cursor: Int64 = 0

    public init(capacity!: Int64 = 0) {
        if (capacity < 0) { throw IllegalArgumentException("Negative capacity") }
        bytes = Array<Byte>(if (capacity == 0) { 16 } else { capacity }, repeat: 0)
    }

    /* Copies once; the new stream shares nothing with the source view. */
    public static func fromBytes(source: ByteView): MemoryStream {
        let stream = MemoryStream(capacity: if (source.size == 0) { 16 } else { source.size })
        stream.used = source.size
        stream.copyInto(source)
        stream
    }

    public prop capacity: Int64 {
        get() { bytes.size }
    }

    /* Absolute lower bound on capacity; never changes length or position. */
    public func ensureCapacity(minimum: Int64): Unit {
        if (minimum < 0) { throw IllegalArgumentException("Negative minimum capacity") }
        if (minimum > bytes.size) { grow(minimum) }
    }

    /* Whole logical content, not the suffix from the cursor. */
    public func toArray(): Array<Byte> {
        let copy = Array<Byte>(used, repeat: 0)
        for (i in 0..used) { copy[i] = bytes[i] }
        copy
    }

    /* Transfers content and resets the stream, keeping no reference to it. */
    public func takeBytes(): Array<Byte> {
        let content = toArray()
        bytes = Array<Byte>(16, repeat: 0)
        used = 0
        cursor = 0
        content
    }

    public func clone(): MemoryStream {
        let copy = MemoryStream(capacity: if (used == 0) { 16 } else { used })
        copy.used = used
        for (i in 0..used) { copy.bytes[i] = bytes[i] }
        copy.cursor = cursor
        copy
    }

    private func copyInto(source: ByteView): Unit {
        for (i in 0..source.size) { bytes[i] = source[i] }
    }

    public prop position: Int64 {
        get() { cursor }
    }

    public prop length: Int64 {
        get() { used }
    }

    /*
     * Stored bytes from `position` to the end. The view shares this stream's
     * storage, so a later write may change what it reads.
     */
    /*
     * An empty view whenever nothing remains. Slicing at a cursor beyond the
     * backing array's capacity would fail, so the empty case is returned
     * directly instead of being derived from a zero length.
     */
    public func peek(): ByteView {
        if (cursor >= used) { return ByteView.empty }
        ByteView(bytes).slice(cursor, used - cursor)
    }

    public func consume(count: Int64): Unit {
        let available = if (cursor >= used) { 0 } else { used - cursor }
        if (count < 0 || count > available) {
            throw IllegalArgumentException("Consume past the stored length")
        }
        cursor += count
    }

    public func readByte(): Option<Byte> {
        if (cursor >= used) { return None }
        let value = bytes[cursor]
        cursor++
        Some(value)
    }

    public func read(destination: Array<Byte>): Int64 {
        if (destination.size == 0) { return 0 }
        let available = used - cursor
        if (available <= 0) { return 0 }
        let count = if (destination.size < available) { destination.size } else { available }
        for (i in 0..count) { destination[i] = bytes[cursor + i] }
        cursor += count
        count
    }

    public func readAt(offset: Int64, destination: Array<Byte>): Int64 {
        if (offset < 0) { throw IllegalArgumentException("Negative read offset") }
        if (destination.size == 0 || offset >= used) { return 0 }
        let available = used - offset
        let count = if (destination.size < available) { destination.size } else { available }
        for (i in 0..count) { destination[i] = bytes[offset + i] }
        count
    }

    /* Writes at the cursor, zero-filling any gap before it. */
    public func write(source: ByteView): Int64 {
        if (source.size == 0) { return 0 }
        writeAtCursor(source)
        cursor += source.size
        source.size
    }

    /* Writes at `offset` without disturbing the cursor. */
    public func writeAt(offset: Int64, source: ByteView): Int64 {
        if (offset < 0) { throw IllegalArgumentException("Negative write offset") }
        if (source.size == 0) { return 0 }
        if (source.size > Int64.Max - offset) {
            throw IOException(IOErrorKind.LimitExceeded, "Write endpoint beyond the representable range")
        }
        let saved = cursor
        cursor = offset
        try {
            writeAtCursor(source)
        } finally {
            cursor = saved
        }
        source.size
    }

    public func writeByte(value: Byte) {
        writeAtCursor(ByteView([value]))
        cursor++
    }

    /*
     * Validates relative offsets by subtraction so an extreme offset cannot
     * overflow before the range check. A failed seek leaves the cursor alone.
     */
    public func seek(from: SeekFrom): Int64 {
        let target = match (from) {
            case Begin(offset) => offset
            case Current(offset) =>
                if (offset > 0 && offset > Int64.Max - cursor) {
                    throw IllegalArgumentException("Seek target beyond the representable range")
                }
                if (offset < 0 && offset < -cursor) { throw IllegalArgumentException("Seek before the start") }
                cursor + offset
            case End(offset) =>
                if (offset > 0 && offset > Int64.Max - used) {
                    throw IllegalArgumentException("Seek target beyond the representable range")
                }
                if (offset < 0 && offset < -used) { throw IllegalArgumentException("Seek before the start") }
                used + offset
        }
        if (target < 0) { throw IllegalArgumentException("Seek before the start") }
        cursor = target
        target
    }

    /* Shortening drops the suffix; growing exposes a zero-filled hole. */
    public func setLength(length: Int64): Unit {
        if (length < 0) { throw IllegalArgumentException("Negative length") }
        if (length > bytes.size) { grow(length) }
        if (length > used) {
            for (i in used..length) { bytes[i] = 0 }
        }
        /* Truncation changes only the length; the logical cursor is untouched. */
        used = length
    }

    /* Memory has no downstream, so there is nothing to hand over. */
    public func flush(): Unit {}

    private func writeAtCursor(source: ByteView): Unit {
        if (source.size > Int64.Max - cursor) {
            throw IOException(IOErrorKind.LimitExceeded, "Write endpoint beyond the representable range")
        }
        let required = cursor + source.size
        if (required > bytes.size) { grow(required) }
        /* A hole between the stored end and the cursor becomes zeros. */
        for (i in used..cursor) { bytes[i] = 0 }
        for (i in 0..source.size) { bytes[cursor + i] = source[i] }
        if (required > used) { used = required }
    }

    private func grow(required: Int64): Unit {
        var next = bytes.size
        while (next < required) {
            if (next > Int64.Max / 2) { next = required; break }
            next *= 2
        }
        let grown = Array<Byte>(next, repeat: 0)
        for (i in 0..used) { grown[i] = bytes[i] }
        bytes = grown
    }
}
