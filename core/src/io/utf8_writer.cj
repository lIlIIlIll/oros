package oros.io

import oros.bytes.ByteView

/*
 * Writes text to any `Writer` as UTF-8. It keeps no byte buffer of its own: the
 * string's existing UTF-8 representation goes to `writeAll`, and a single Rune
 * uses at most four bytes of per-instance scratch space.
 *
 * I/O failures fault the instance; `flush` still runs so accepted bytes are not
 * abandoned. Closing is valid in every state.
 */
public class Utf8Writer <: Flusher & Resource {
    private let output: Writer
    private let lowerFlusher: Option<Flusher>
    private let lowerResource: Option<Resource>

    private let leaveOpen: Bool
    private let scratch = Array<Byte>(4, repeat: 0)
    private var closed = false
    private var faulted = false

    public init(output: Writer, leaveOpen!: Bool = true) {
        this.output = output
        /* `as` yields Option; `as?` would nest a second Option. */
        this.lowerFlusher = match (output as Flusher) {
            case Some(lower) => Some(lower)
            case None => None
        }
        this.lowerResource = match (output as Resource) {
            case Some(lower) => Some(lower)
            case None => None
        }
        this.leaveOpen = leaveOpen
    }

    public func isClosed(): Bool { closed }

    public func close(): Unit {
        if (closed) { return }
        var failure: Option<IOException> = None
        try { flush() } catch (e: IOException) { failure = Some(e) }
        closed = true
        var release: Option<IOException> = None
        if (!leaveOpen) {
            if (let Some(resource) <- lowerResource) {
                try { resource.close() } catch (e: IOException) { release = Some(e) }
            }
        }
        if (let Some(e) <- failure) {
            if (let Some(r) <- release) {
                throw IOException(e.kind, "Text close failed", transferred: e.transferred, causes: [e, r])
            }
            throw e
        }
        if (let Some(r) <- release) { throw r }
    }

    /* Valid while faulted: accepted bytes still belong to the lower layer. */
    public func flush(): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, "Text writer is closed") }
        if (let Some(lower) <- lowerFlusher) { lower.flush() }
    }

    public func write(text: String): Unit { writeBytes(ByteView(text)) }

    public func writeRune(value: Rune): Unit {
        /* One code point needs at most four bytes; encode into the scratch area. */
        let size = encode(value)
        writeBytes(ByteView(scratch).slice(0, size))
    }

    public func writeLine(text: String): Unit {
        write(text)
        writeBytes(ByteView("\n"))
    }

    private func encode(value: Rune): Int64 {
        let code = UInt32(value)
        if (code < 0x80) {
            scratch[0] = Byte(code)
            return 1
        }
        if (code < 0x800) {
            scratch[0] = Byte(0xc0 | (code >> 6))
            scratch[1] = Byte(0x80 | (code & 0x3f))
            return 2
        }
        if (code < 0x10000) {
            scratch[0] = Byte(0xe0 | (code >> 12))
            scratch[1] = Byte(0x80 | ((code >> 6) & 0x3f))
            scratch[2] = Byte(0x80 | (code & 0x3f))
            return 3
        }
        scratch[0] = Byte(0xf0 | (code >> 18))
        scratch[1] = Byte(0x80 | ((code >> 12) & 0x3f))
        scratch[2] = Byte(0x80 | ((code >> 6) & 0x3f))
        scratch[3] = Byte(0x80 | (code & 0x3f))
        4
    }

    /*
     * Whole-text write. On failure the error keeps the bytes this call already
     * accepted; the body-then-LF case in `writeLine` relies on the same counting.
     */
    private func writeBytes(bytes: ByteView): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, "Text writer is closed") }
        if (faulted) { throw IOException(IOErrorKind.Faulted, "Text writer already failed") }
        try {
            writeAll(bytes, to: output)
        } catch (e: IOException) {
            faulted = true
            throw e
        }
    }
}
