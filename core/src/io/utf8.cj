package oros.io

import oros.bytes.{ByteBuffer, ByteView}

/* Anything that can be read by a text layer. */
public interface ByteSource <: BufferedRead {}

/* Narrow views used by the iterators so they need no reified type argument. */
public interface RuneTaker {
    func readRune(): Option<Rune>
}

public interface LineTaker {
    func line(maxBytes: Int64): Option<String>
}

/*
 * Strict UTF-8 decoding over a `ByteSource`. It adds no second buffer: the
 * source provides `peek`/`consume`, and at most four bytes of one code point are
 * held here while decoding. `BytesReader`, `MemoryStream` and `ByteQueue`
 * satisfy the source interface, so they can be wrapped directly.
 *
 * Malformed or truncated input is InvalidData, never U+FFFD. NUL is an ordinary
 * character, and a BOM is preserved as U+FEFF.
 */
public class Utf8Reader <: Resource & RuneTaker & LineTaker {
    private let input: ByteSource
    private let leaveOpen: Bool
    private var closed = false
    private var faulted = false
    private var pending: Option<Array<Byte>> = None

    public init(input: ByteSource, leaveOpen!: Bool = true) {
        this.input = input
        this.leaveOpen = leaveOpen
    }

    public func isClosed(): Bool { closed }

    /* Close is valid in every state; it does not reset Faulted. */
    public func close(): Unit {
        if (closed) { return }
        closed = true
        if (!leaveOpen) {
            /* `as` yields Option here; `as?` would nest a second one. */
            match (input as Resource) {
                case Some(resource) => resource.close()
                case None => ()
            }
        }
    }

    /* One code point and the exact bytes it came from; None only at EOF. */
    private func readUnit(): Option<(Rune, Array<Byte>)> {
        if (closed) { throw IOException(IOErrorKind.Closed, "Text reader is closed") }
        if (faulted) { throw IOException(IOErrorKind.Faulted, "Text reader already failed") }
        let first = match (take()) {
            case Some(byte) => byte
            case None => return None
        }
        let bytes = ByteBuffer()
        bytes.append(first)
        let width = if (first < 0x80) { 1 } else if (first >= 0xc2 && first <= 0xdf) { 2 } else
            if (first >= 0xe0 && first <= 0xef) { 3 } else if (first >= 0xf0 && first <= 0xf4) { 4 } else { 0 }
        if (width == 0) {
            faulted = true
            throw IOException(IOErrorKind.InvalidData, "Invalid UTF-8 lead byte", transferred: 1)
        }
        var second: Byte = 0
        for (index in 1..width) {
            let next = match (take()) {
                case Some(byte) => byte
                case None =>
                    faulted = true
                    throw IOException(IOErrorKind.InvalidData, "Truncated UTF-8 sequence", transferred: index)
            }
            if (!validContinuation(first, index, next)) {
                faulted = true
                throw IOException(IOErrorKind.InvalidData, "Invalid UTF-8 continuation", transferred: index + 1)
            }
            if (index == 1) { second = next }
            bytes.append(next)
        }
        let code: UInt32 = match (width) {
            case 1 => UInt32(first)
            case 2 => (UInt32(first & 0x1f) << 6) | UInt32(second & 0x3f)
            case 3 =>
                let b = bytes.view()
                (UInt32(first & 0x0f) << 12) | (UInt32(b[1] & 0x3f) << 6) | UInt32(b[2] & 0x3f)
            case _ =>
                let b = bytes.view()
                (UInt32(first & 0x07) << 18) | (UInt32(b[1] & 0x3f) << 12) | (UInt32(b[2] & 0x3f) << 6) |
                    UInt32(b[3] & 0x3f)
        }
        Some((Rune(code), bytes.toArray()))
    }

    /* Strict continuation ranges also exclude overlongs, surrogates and >U+10FFFF. */
    private func validContinuation(lead: Byte, index: Int64, byte: Byte): Bool {
        if (index == 1) {
            if (lead == 0xe0) { return byte >= 0xa0 && byte <= 0xbf }
            if (lead == 0xed) { return byte >= 0x80 && byte <= 0x9f }
            if (lead == 0xf0) { return byte >= 0x90 && byte <= 0xbf }
            if (lead == 0xf4) { return byte >= 0x80 && byte <= 0x8f }
        }
        byte >= 0x80 && byte <= 0xbf
    }

    /* Consumes one byte, honouring a unit held back by the line reader. */
    private func take(): Option<Byte> {
        if (let Some(held) <- pending) {
            let remaining = if (held.size > 1) { held[1..] } else { Array<Byte>() }
            pending = if (remaining.size > 0) { Some(remaining) } else { None }
            return Some(held[0])
        }
        input.readByte()
    }

    private func unread(bytes: Array<Byte>): Unit { pending = Some(bytes) }

    public func readRune(): Option<Rune> {
        match (readUnit()) {
            case Some((rune, _)) => Some(rune)
            case None => None
        }
    }

    /* LF, CRLF and a lone CR all end one line; the terminator is removed once. */
    public func readLine(maxBytes!: Int64): Option<String> { line(maxBytes) }

    public func line(maxBytes: Int64): Option<String> {
        checkLimit(maxBytes)
        let out = ByteBuffer()
        var any = false
        while (true) {
            let unit = match (readUnit()) {
                case Some(value) => value
                case None => return if (any) { Some(textOf(out)) } else { None }
            }
            let (rune, bytes) = unit
            any = true
            if (rune == Rune(0x0a)) { return Some(textOf(out)) }
            if (rune == Rune(0x0d)) {
                /* Only a following LF is consumed; anything else stays readable. */
                if (let Some(next) <- readUnit()) {
                    let (following, followingBytes) = next
                    if (UInt32(following) == 0x0a) {
                        return Some(textOf(out))
                    }
                    unread(followingBytes)
                }
                return Some(textOf(out))
            }
            if (out.length + bytes.size > maxBytes) {
                faulted = true
                throw IOException(IOErrorKind.LimitExceeded, "Line exceeds the requested limit",
                    transferred: out.length + bytes.size)
            }
            out.append(ByteView(bytes))
        }
        None
    }

    public func readUntil(delimiter: Rune, maxBytes!: Int64, includeDelimiter!: Bool = true): Option<String> {
        checkLimit(maxBytes)
        let out = ByteBuffer()
        var any = false
        while (true) {
            let unit = match (readUnit()) {
                case Some(value) => value
                case None => return if (any) { Some(textOf(out)) } else { None }
            }
            let (rune, bytes) = unit
            any = true
            if (rune == delimiter) {
                if (includeDelimiter && out.length + bytes.size > maxBytes) {
                    faulted = true
                    throw IOException(IOErrorKind.LimitExceeded, "Delimited text exceeds the requested limit",
                        transferred: out.length + bytes.size)
                }
                if (includeDelimiter) { out.append(ByteView(bytes)) }
                return Some(textOf(out))
            }
            if (out.length + bytes.size > maxBytes) {
                faulted = true
                throw IOException(IOErrorKind.LimitExceeded, "Delimited text exceeds the requested limit",
                    transferred: out.length + bytes.size)
            }
            out.append(ByteView(bytes))
        }
        None
    }

    /* Invalid data is reported before the limit, so corruption is not masked. */
    public func readToEnd(maxBytes!: Int64): String {
        checkLimit(maxBytes)
        let out = ByteBuffer()
        while (true) {
            let unit = match (readUnit()) {
                case Some(value) => value
                case None => break
            }
            let (_, bytes) = unit
            if (out.length + bytes.size > maxBytes) {
                faulted = true
                throw IOException(IOErrorKind.LimitExceeded, "Text exceeds the requested limit",
                    transferred: out.length + bytes.size)
            }
            out.append(ByteView(bytes))
        }
        textOf(out)
    }

        public func runes(): Iterator<Rune> { RuneIterator(this) }

    public func lines(maxBytes!: Int64): Iterator<String> { LineIterator(this, maxBytes) }
    /* Negative limits are argument errors and must not fault the reader. */
    private func checkLimit(maxBytes: Int64): Unit {
        if (maxBytes < 0) { throw IllegalArgumentException("Negative text limit") }
    }

    private func textOf(bytes: ByteBuffer): String { String.fromUtf8(bytes.toArray()) }
}

class RuneIterator <: Iterator<Rune> {
    private let reader: RuneTaker
    private var finished = false

    init(reader: RuneTaker) { this.reader = reader }

    public func next(): Option<Rune> {
        if (finished) { return None }
        match (reader.readRune()) {
            case Some(rune) => Some(rune)
            case None => finished = true; None
        }
    }
}

class LineIterator <: Iterator<String> {
    private let owner: LineTaker
    private let maxBytes: Int64
    private var finished = false

    init(owner: LineTaker, maxBytes: Int64) {
        this.owner = owner
        this.maxBytes = maxBytes
    }

    public func next(): Option<String> {
        if (finished) { return None }
        match (owner.line(maxBytes)) {
            case Some(text) => Some(text)
            case None => finished = true; None
        }
    }
}
