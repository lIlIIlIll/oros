package oros_sync_example

import oros.bytes.ByteView
import oros.io.*
import std.io.{InputStream, OutputStream}

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

func requireBytes(actual: Array<Byte>, expected: Array<Byte>, message: String): Unit {
    require(actual.size == expected.size, message)
    for (i in 0..actual.size) { require(actual[i] == expected[i], message) }
}

func expectIO(kind: IOErrorKind, transferred: Int64, body: () -> Unit): Unit {
    try { body() } catch (e: IOException) {
        require(e.kind == kind && e.transferred == transferred,
            "expected kind ${kind}/${transferred}, got ${e.kind}/${e.transferred}")
        return
    }
    throw IllegalStateException("Expected I/O failure ${kind}")
}

private func rejectNegativeExceptionProgress(): Unit {
    try {
        IOException(IOErrorKind.Other, -1, nativeStatus: 5)
        throw IllegalStateException("Native-status IOException accepted negative progress")
    } catch (_: IllegalArgumentException) {}
    try {
        IOException(IOErrorKind.Other, "sentinel", transferred: -1)
        throw IllegalStateException("Descriptive IOException accepted negative progress")
    } catch (_: IllegalArgumentException) {}
}

/* Reading and writing, cursor independence, and zero-fill holes. */
func memoryStream(): Unit {
    let stream = MemoryStream()
    require(stream.length == 0 && stream.position == 0, "new stream not empty")
    require(stream.read(Array<Byte>(4, repeat: 0)) == 0, "read on empty stream must be EOF")
    require(stream.write(ByteView("abc")) == 3, "short write")
    require(stream.length == 3 && stream.position == 3, "write did not advance")
    /* A live peek remains usable across non-mutating queries and snapshots. */
    stream.seek(SeekFrom.Begin(0))
    let view = stream.peek()
    require(view.size == 3, "peek readable length")
    let viewCopy = MemoryStream()
    require(viewCopy.write(view) == 3, "peek view copy count")
    requireBytes(viewCopy.toArray(), [0x61, 0x62, 0x63], "peek view content")
    requireBytes(stream.toArray(), [0x61, 0x62, 0x63], "stream snapshot")
    require(viewCopy.write(view) == 3, "toArray invalidated the peek view")
    requireBytes(viewCopy.toArray(), [0x61, 0x62, 0x63, 0x61, 0x62, 0x63],
        "peek view changed across a non-mutating snapshot")

    stream.seek(SeekFrom.Begin(0))
    let head = Array<Byte>(2, repeat: 0)
    require(stream.read(head) == 2 && head[0] == 0x61 && head[1] == 0x62, "read prefix")
    require(stream.position == 2, "read cursor")

    let snapshot = stream.readAt(1, Array<Byte>(2, repeat: 0))
    require(snapshot == 2, "readAt count")

    stream.seek(SeekFrom.Begin(5))
    require(stream.write(ByteView("z")) == 1, "write past end")
    require(stream.length == 6, "hole did not extend length")
    let hole = Array<Byte>(2, repeat: 0x58)
    require(stream.readAt(3, hole) == 2, "readAt over the hole")
    requireBytes(hole, [0x00, 0x00], "bytes before a far cursor must be zero")

    /* Beyond the logical end the readable interval is empty, not an error. */
    require(stream.peek().size == 0, "peek past the end must be empty")
    /* Also beyond the backing capacity, where a slice would not be valid. */
    stream.seek(SeekFrom.Begin(stream.capacity + 1))
    require(stream.peek().size == 0, "peek past capacity must be empty")
    stream.seek(SeekFrom.Begin(6))
    stream.consume(0)
    try {
        stream.consume(1)
        throw IllegalStateException("consume past the end must fail")
    } catch (_: IllegalArgumentException) {}
}

/* Hole bytes must be zero, truncation must not revive dropped bytes. */
func holes(): Unit {
    let stream = MemoryStream.fromBytes(ByteView([0x61, 0x62, 0x63, 0x64]))
    stream.seek(SeekFrom.Begin(6))
    stream.write(ByteView("Z"))
    let all = Array<Byte>(7, repeat: 0xff)
    require(stream.readAt(0, all) == 7, "readAt after hole")
    requireBytes(all, [0x61, 0x62, 0x63, 0x64, 0x00, 0x00, 0x5a], "hole must be zero-filled")

    stream.setLength(2)
    require(stream.length == 2, "truncate did not shorten")
    /* Truncation must not move the logical cursor. */
    require(stream.position == 7, "truncate moved the cursor")
    stream.setLength(4)
    let after = Array<Byte>(4, repeat: 0xff)
    require(stream.readAt(0, after) == 4, "readAt after regrow")
    requireBytes(after, [0x61, 0x62, 0x00, 0x00], "truncated bytes must not reappear")
}

/* A source that stops early, and a target that accepts nothing. */
class ShortReader <: Reader {
    private var remaining: Int64
    private let chunk: Array<Byte>

    init(limit: Int64) {
        remaining = limit
        chunk = [0x41, 0x42, 0x43]
    }

    public func read(destination: Array<Byte>): Int64 {
        if (remaining <= 0) { return 0 }
        let count = if (destination.size < remaining) { destination.size } else { remaining }
        for (i in 0..count) { destination[i] = chunk[i % 3] }
        remaining -= count
        count
    }
}

/* Produces a valid prefix, then fails the same call. */
class PrefixFailReader <: Reader {
    let size: Int64
    init(size: Int64) { this.size = size }
    public func read(destination: Array<Byte>): Int64 {
        for (i in 0..size) { destination[i] = Byte(0x41 + i) }
        throw IOException(IOErrorKind.Other, "injected", transferred: size)
    }
}

class StuckWriter <: Writer {
    public func write(source: ByteView): Int64 { 0 }
}

class PrefixFailWriter <: Writer {
    private let accept: Int64
    private let sink = MemoryStream()
    init(accept: Int64) { this.accept = accept }
    public func write(source: ByteView): Int64 {
        if (source.size <= accept) { return sink.write(source) }
        let actual = sink.write(source.slice(0, accept))
        throw IOException(IOErrorKind.Other, "injected", transferred: actual)
    }
    func contents(): Array<Byte> { sink.toArray() }
}
class OneByteWriter <: Writer {
    private let stream = MemoryStream()
    var writes: Int64 = 0

    public func write(source: ByteView): Int64 {
        writes++
        let count = if (source.size > 0) { 1 } else { 0 }
        stream.write(source.slice(0, count))
    }

    prop accepted: Int64 { get() { stream.length } }
    func contents(): Array<Byte> { stream.toArray() }
}

/* Reading the next block, including the EOF probe, requires the sink to
 * have accepted all previous bytes. Check the order, not just the total. */
class DrainCheckedReader <: Reader {
    private let input: BytesReader
    private let sink: OneByteWriter

    init(input: ByteView, sink: OneByteWriter) {
        this.input = BytesReader(input)
        this.sink = sink
    }

    public func read(destination: Array<Byte>): Int64 {
        require(input.position == sink.accepted, "copy read ahead of the blocked writer")
        input.read(destination)
    }
}

func tools(): Unit {
    let exact = Array<Byte>(8, repeat: 0)
    readExact(exact, from: ShortReader(8))
    requireBytes(exact, [0x41, 0x42, 0x43, 0x41, 0x42, 0x43, 0x41, 0x42], "readExact content")
    expectIO(IOErrorKind.UnexpectedEof, 2, { => readExact(Array<Byte>(4, repeat: 0), from: ShortReader(2)); () })

    let sink = MemoryStream()
    writeAll(ByteView("hello"), to: sink)
    let written = Array<Byte>(5, repeat: 0)
    require(sink.readAt(0, written) == 5, "writeAll length")
    requireBytes(written, [0x68, 0x65, 0x6c, 0x6c, 0x6f], "writeAll content")
    expectIO(IOErrorKind.WriteZero, 0, { => writeAll(ByteView("ab"), to: StuckWriter()); () })

    require(readToEnd(maxBytes: 5, from: ShortReader(5)).size == 5, "readToEnd exact limit")
    /* The probe byte is consumed, so progress includes it. */
    expectIO(IOErrorKind.LimitExceeded, 6, { => readToEnd(maxBytes: 5, from: ShortReader(9)); () })
    expectIO(IOErrorKind.LimitExceeded, 1, { => readToEnd(maxBytes: 0, from: ShortReader(1)); () })
    /* A reader that returns a whole buffer at once still reports the whole read. */
    expectIO(IOErrorKind.LimitExceeded, 8192, { => readToEnd(maxBytes: 8191, from: ShortReader(8192)); () })

    let target = MemoryStream()
    require(copy(buffer: Array<Byte>(2, repeat: 0), from: ShortReader(5), to: target) == 5, "copy count")
    require(target.length == 5, "copy content length")
    let backpressured = OneByteWriter()
    require(copy(buffer: Array<Byte>(2, repeat: 0), from: DrainCheckedReader(ByteView("abcde"), backpressured),
        to: backpressured) == 5,
        "copy did not continue across source blocks and short target writes")
    require(backpressured.writes == 5, "copy did not drain each short target write before refilling")
    requireBytes(backpressured.contents(), [0x61, 0x62, 0x63, 0x64, 0x65],
        "multi-block short writes changed the copied sequence")

    let scratch = Array<Byte>(4, repeat: 0x58)
    let accepting = PrefixFailWriter(1)
    try {
        copy(buffer: scratch, from: BytesReader(ByteView("abcd")), to: accepting)
        throw IllegalStateException("copy should fail after the accepted prefix")
    } catch (e: CopyException) {
        require(e.readBytes == 4 && e.writtenBytes == 1 && e.transferred == 1, "copy write-failure progress")
        requireBytes(accepting.contents(), [0x61], "the sink receives only the accepted prefix")
        for (i in 0..scratch.size) { scratch[i] = 0x58 }
        requireBytes(e.pending.toArray(), [0x62, 0x63, 0x64], "pending is an independent snapshot of bcd")
    }

    let neverWritten = MemoryStream()
    try {
        copy(buffer: scratch, from: PrefixFailReader(3), to: neverWritten)
        throw IllegalStateException("copy should fail after the source prefix")
    } catch (e: CopyException) {
        require(e.readBytes == 3 && e.writtenBytes == 0 && e.transferred == 0 && neverWritten.length == 0,
            "the failed read must not write its prefix")
        for (i in 0..scratch.size) { scratch[i] = 0x58 }
        requireBytes(e.pending.toArray(), [0x41, 0x42, 0x43], "pending preserves the exact source prefix")
    }
}

/* BytesReader shares storage, keeps its own cursor, and may pass the end. */
func bytesReader(): Unit {
    let backing: Array<Byte> = [0x61, 0x62, 0x63]
    let reader = BytesReader(ByteView(backing))
    require(reader.length == 3 && reader.position == 0, "bytes reader initial state")
    backing[0] = 0x7a
    let first = Array<Byte>(1, repeat: 0)
    require(reader.read(first) == 1 && first[0] == 0x7a, "bytes reader must alias its source")
    require(reader.peek().size == 2, "peek after one byte")
    reader.consume(1)
    require(reader.readByte() == Some(0x63), "readByte")
    require(reader.readByte() == None, "readByte at end")
    require(reader.seek(SeekFrom.End(1)) == 4, "seek past end")
    require(reader.peek().size == 0 && reader.read(Array<Byte>(1, repeat: 0)) == 0, "past end is EOF")
    try { reader.consume(1); throw IllegalStateException("consume past end must fail") } catch (_: IllegalArgumentException) {}
    require(reader.readAt(0, Array<Byte>(1, repeat: 0)) == 1, "readAt does not move the cursor")
    require(reader.position == 4, "readAt changed the cursor")
}

/* ByteQueue is a FIFO whose peek stops at the array end. */
func byteQueue(): Unit {
    let queue = ByteQueue(capacity: 4)
    require(queue.size == 0 && queue.peek().size == 0, "queue starts empty")
    queue.write(ByteView("abcd"))
    require(queue.size == 4, "queue accepted bytes")
    require(queue.peek().size == 4, "contiguous peek")
    let first = Array<Byte>(2, repeat: 0)
    require(queue.read(first) == 2, "queue read")
    requireBytes(first, [0x61, 0x62], "queue FIFO order")
    /* Wrap: two bytes back at the tail. */
    queue.write(ByteView("ef"))
    require(queue.size == 4, "queue wrapped")
    require(queue.peek().size == 2, "peek must stop at the array end")
    queue.consume(2)
    require(queue.peek().size == 2, "second contiguous run")
    requireBytes(queue.toArray(), [0x65, 0x66], "remaining FIFO content")
    queue.clear()
    require(queue.size == 0 && queue.peek().size == 0, "clear")
}

/* MemoryStream extras: capacity, ensureCapacity, takeBytes, clone. */
func streamExtras(): Unit {
    let stream = MemoryStream.fromBytes(ByteView("abc"))
    require(stream.length == 3 && stream.capacity >= 3, "fromBytes length")
    stream.seek(SeekFrom.Begin(2))
    let copy = stream.clone()
    require(copy.length == 3 && copy.position == 2, "clone keeps length and position")
    stream.write(ByteView("ZZZ"))
    require(copy.toArray()[2] == 0x63, "clone must not alias")

    /* Cursor was 2; writing three bytes gives length 5, not 6. */
    require(stream.length == 5, "unexpected length after overwrite")
    stream.ensureCapacity(64)
    require(stream.capacity >= 64 && stream.length == 5, "ensureCapacity changed length")

    let taken = stream.takeBytes()
    require(taken.size == 5 && stream.length == 0 && stream.position == 0, "takeBytes resets the stream")
}

private class OneByteTextSource <: Reader {
    private let source: BytesReader
    var reads: Int64 = 0

    init(bytes: ByteView) { source = BytesReader(bytes) }

    public func read(destination: Array<Byte>): Int64 {
        if (destination.size == 0) { return 0 }
        reads++
        source.read(destination.slice(0, 1))
    }
}

private func textBoundaries(): Unit {
    let oneByte = OneByteTextSource(ByteView([0xf0, 0x9f, 0x98, 0x80, 0x61, 0x00, 0x62]))
    let split = Utf8Reader(BufferedReader(oneByte, capacity: 4))
    require(split.readRune() == Some(Rune(0x1f600)) && oneByte.reads == 4,
        "A four-byte rune did not survive four short source reads")
    require(split.readRune() == Some(Rune(0x61)) && split.readRune() == Some(Rune(0x00)) &&
        split.readRune() == Some(Rune(0x62)) && split.readRune() == None,
        "An embedded NUL was not preserved as a rune between a and b")

    for (limit in [Int64(0), Int64(1)]) {
        let source = BytesReader(ByteView(",x"))
        let reader = Utf8Reader(source)
        require(reader.readUntil(Rune(0x2c), maxBytes: limit, includeDelimiter: false) == Some("") &&
            source.position == 1 && reader.readRune() == Some(Rune(0x78)),
            "An excluded leading delimiter must be consumed without using the result limit")
    }
    let keptSource = BytesReader(ByteView(",x"))
    let kept = Utf8Reader(keptSource)
    require(kept.readUntil(Rune(0x2c), maxBytes: 1) == Some(",") && keptSource.position == 1,
        "An included leading delimiter must count toward the result limit")
    let overSource = BytesReader(ByteView(",x"))
    let over = Utf8Reader(overSource)
    expectIO(IOErrorKind.LimitExceeded, 1, { => over.readUntil(Rune(0x2c), maxBytes: 0); () })
    require(overSource.position == 1, "The zero-limit failure must consume only the included delimiter")

    let empty = Utf8Reader(BytesReader(ByteView.empty))
    require(empty.readUntil(Rune(0x2c), maxBytes: 0) == None && empty.readToEnd(maxBytes: 0) == "",
        "Immediate EOF must not invent a delimiter result or raise a zero-limit failure")
    let newline = Utf8Reader(BufferedReader(OneByteTextSource(ByteView("\r\n")), capacity: 4))
    require(newline.readLine(maxBytes: 0) == Some("") && newline.readLine(maxBytes: 0) == None,
        "Split CRLF at zero limit must yield one empty line rather than EOF or two lines")

    let oneRune = Utf8Reader(BytesReader(ByteView([0xf0, 0x9f, 0x98, 0x80])))
    expectIO(IOErrorKind.LimitExceeded, 4, { => oneRune.readToEnd(maxBytes: 0); () })
    let partial = ByteQueue()
    partial.write(ByteView([0xe4, 0xbd]))
    let truncated = Utf8Reader(partial)
    expectIO(IOErrorKind.InvalidData, 2, { => truncated.readToEnd(maxBytes: 0); () })
}

/* Strict UTF-8 decoding, line endings, limits, fault state and iterators. */
func textLayer(): Unit {
    let bytes = BytesReader(ByteView("héllo\n你好\r\nlast"))
    let reader = Utf8Reader(bytes)
    require(reader.readRune() == Some(Rune(0x68)), "first rune")
    require(reader.readRune() == Some(Rune(0xe9)), "non-ASCII rune")
    require(reader.readLine(maxBytes: 64) == Some("llo"), "LF line")
    require(reader.readLine(maxBytes: 64) == Some("你好"), "CRLF line")
    require(reader.readLine(maxBytes: 64) == Some("last"), "final unterminated line")
    require(reader.readLine(maxBytes: 64) == None, "EOF must be None, not an empty line")

    /* A lone CR ends a line and does not consume the next character. */
    let lone = Utf8Reader(BytesReader(ByteView("a\rb")))
    require(lone.readLine(maxBytes: 8) == Some("a"), "lone CR line")
    require(lone.readRune() == Some(Rune(0x62)), "character after lone CR")

    let brokenAfterCr = BytesReader(ByteView([0x61, 0x0d, 0xff]))
    let split = Utf8Reader(brokenAfterCr)
    require(split.readLine(maxBytes: 8) == Some("a") && brokenAfterCr.position == 2,
        "bare CR consumed or decoded a non-LF byte")
    expectIO(IOErrorKind.InvalidData, 1, { => split.readRune(); () })

    let damaged = Utf8Reader(BytesReader(ByteView([0x61, 0xff])))
    var first: Option<IOException> = None
    try { damaged.readLine(maxBytes: 8); () } catch (error: IOException) {
        require(error.kind == IOErrorKind.InvalidData && error.transferred == 2, "text loss hid prior progress")
        first = Some(error)
    }
    require(first.isSome(), "invalid UTF-8 was accepted")
    try { damaged.readRune(); throw IllegalStateException("Faulted text reader resumed") }
    catch (error: IOException) {
        require(error.kind == IOErrorKind.Faulted && error.transferred == 0 && error.causes.size == 1 &&
            refEq(error.causes[0], first.getOrThrow()), "Faulted discarded the first cause")
    }

    let limitedSource = BytesReader(ByteView("a"))
    let boundedText = Utf8Reader(BufferedReader(limitedSource))
    try { boundedText.readToEnd(maxBytes: Int64(UInt32.Max) + 1); throw IllegalStateException("oversized text limit accepted") }
    catch (_: IllegalArgumentException) {}
    require(limitedSource.position == 0 && boundedText.readRune() == Some(Rune(0x61)),
        "string limit failure consumed input or faulted the reader")

    let delimited = Utf8Reader(BytesReader(ByteView("k=v;rest")))
    require(delimited.readUntil(Rune(0x3b), maxBytes: 8) == Some("k=v;"), "delimiter kept")
    let without = Utf8Reader(BytesReader(ByteView("k=v;rest")))
    require(without.readUntil(Rune(0x3b), maxBytes: 8, includeDelimiter: false) == Some("k=v"), "delimiter dropped")

    let whole = Utf8Reader(BytesReader(ByteView("全部")))
    require(whole.readToEnd(maxBytes: 6) == "全部", "readToEnd content")

    /* Limit counts whole runes, not bytes of a partial character. */
    let limited = Utf8Reader(BytesReader(ByteView("abc你")))
    expectIO(IOErrorKind.LimitExceeded, 6, { => limited.readToEnd(maxBytes: 3); () })

    /* Malformed input is InvalidData, and the reader then stays Faulted. */
    let bad = Utf8Reader(BytesReader(ByteView([0xff, 0x61])))
    expectIO(IOErrorKind.InvalidData, 1, { => bad.readRune(); () })
    expectIO(IOErrorKind.Faulted, 0, { => bad.readRune(); () })

    /* A negative limit is an argument error and does not fault the reader. */
    let fresh = Utf8Reader(BytesReader(ByteView("ok")))
    try { fresh.readLine(maxBytes: -1); throw IllegalStateException("negative limit accepted") }
    catch (_: IllegalArgumentException) {}
    require(fresh.readRune() == Some(Rune(0x6f)), "argument error must not fault")

    let iterated = Utf8Reader(BytesReader(ByteView("ab\ncd\n")))
    var count: Int64 = 0
    for (_ in iterated.lines(maxBytes: 8)) { count++ }
    require(count == 2, "lines iterator must not invent a trailing empty line")
}

private class TextFailureSink <: Writer & Flusher & Resource {
    let newlineFailure = IOException(IOErrorKind.Other, 0)
    let flushFailure = IOException(IOErrorKind.Other, 5)
    let programFailure = IllegalStateException("flush sentinel")
    var failFlush = false
    var failProgram = false
    var closes: Int64 = 0

    public func write(source: ByteView): Int64 {
        if (source.size == 1 && source[0] == 0x0a) { throw newlineFailure }
        source.size
    }
    public func flush(): Unit {
        if (failProgram) { throw programFailure }
        if (failFlush) { throw flushFailure }
    }
    public func isClosed(): Bool { closes != 0 }
    public func close(): Unit { closes++ }
}


class ScriptedInput <: InputStream {
    private let script: Array<Int64>
    private let backing: Array<Byte>
    private let failure: ?IOException
    private var turn: Int64 = 0
    private var position: Int64 = 0
    var calls: Int64 = 0

    init(script: Array<Int64>, backing: Array<Byte>, failure!: ?IOException = None) {
        this.script = script
        this.backing = backing
        this.failure = failure
    }

    public func read(destination: Array<Byte>): Int64 {
        calls++
        if (turn < script.size) {
            let scripted = script[turn]
            turn++
            if (scripted < 0) {
                if (let Some(error) <- failure) { throw error }
                return scripted
            }
            if (scripted > destination.size) { return scripted }
            let count = min(scripted, backing.size - position)
            for (i in 0..count) { destination[i] = backing[position + i] }
            position += count
            return count
        }
        let count = min(destination.size, backing.size - position)
        for (i in 0..count) { destination[i] = backing[position + i] }
        position += count
        count
    }
}

/* The probe consumes exactly one extra byte, not the following suffix. */
func standardInput(): Unit {
    let exact = ScriptedInput([], [0x61, 0x62, 0x63])
    requireBytes(readStreamToEnd(exact, maxBytes: 3), [0x61, 0x62, 0x63], "readStreamToEnd exact bytes")
    let source = ScriptedInput([], [0x61, 0x62, 0x63, 0x64, 0x5a])
    expectIO(IOErrorKind.LimitExceeded, 4, { => readStreamToEnd(source, maxBytes: 3); () })
    let tail = Array<Byte>(1, repeat: 0)
    require(source.read(tail) == 1 && tail[0] == 0x5a, "readStreamToEnd must stop after one probe byte")
    require(readStreamToEnd(ScriptedInput([], []), maxBytes: 0).size == 0, "zero limit empty stream")
    expectIO(IOErrorKind.LimitExceeded, 1, { => readStreamToEnd(ScriptedInput([], [0x61]), maxBytes: 0); () })
    let short = ScriptedInput([1, 1, 0], [0x78, 0x78])
    requireBytes(readStreamToEnd(short, maxBytes: 3), [0x78, 0x78], "short reads continue")
    let original = IOException(IOErrorKind.Other, "original")
    let failed = ScriptedInput([-1], [], failure: original)
    try {
        readStreamToEnd(failed, maxBytes: 5)
        throw IllegalStateException("stream failure lost")
    } catch (e: IOException) {
        require(refEq(e, original) && e.kind == IOErrorKind.Other && e.transferred == 0,
            "stream failure identity, kind or progress changed")
    }
    let negative = ScriptedInput([], [], failure: original)
    try { readStreamToEnd(negative, maxBytes: -1); throw IllegalStateException("negative limit accepted") }
    catch (_: IllegalArgumentException) {}
    require(negative.calls == 0, "negative limit reached stream")
    for (count in [-1, 7]) {
        let illegal = ScriptedInput([count], [0x78])
        let rejected = try { readStreamToEnd(illegal, maxBytes: 5); false } catch (_: IllegalStateException) { true }
        require(rejected, "invalid stream count accepted")
    }
}

private class ShortOutput <: Writer & Flusher {
    private let sink = MemoryStream()
    private let accept: Int64
    var writes: Int64 = 0
    var flushes: Int64 = 0

    init(accept: Int64) { this.accept = accept }

    public func write(source: ByteView): Int64 {
        writes++
        let count = if (source.size < accept) { source.size } else { accept }
        if (count > 0) { sink.write(source.slice(0, count)) }
        count
    }

    public func flush(): Unit { flushes++ }
    func contents(): Array<Byte> { sink.toArray() }
}

/* Standard output adapts through whole writes and explicit flushes only. */
func standardOutput(): Unit {
    let sink = ShortOutput(2)
    let output: OutputStream = asOutputStream(sink)
    output.write([0x61, 0x62, 0x63, 0x64, 0x65])
    requireBytes(sink.contents(), [0x61, 0x62, 0x63, 0x64, 0x65], "short writes must complete")
    require(sink.flushes == 0, "write must not flush")
    output.flush()
    require(sink.flushes == 1, "explicit flush forwarding")

    let zero = ShortOutput(0)
    let blocked: OutputStream = asOutputStream(zero)
    expectIO(IOErrorKind.WriteZero, 0, { => blocked.write([0x61]); () })
    let memory = MemoryStream()
    let owned: OutputStream = asOutputStream(memory)
    owned.write([0x61, 0x62])
    owned.flush()
    requireBytes(memory.toArray(), [0x61, 0x62], "adapter bytes")
    require(memory.length == 2, "adapter write changed the source length")
}

/* UTF-8 writing keeps no buffer and reports progress. */
func textWriter(): Unit {
    let sink = MemoryStream()
    let writer = Utf8Writer(sink)
    writer.write("hé")
    writer.writeRune(Rune(0x4f60))
    writer.writeLine("!")
    writer.flush()
    let length = sink.length
    let all = Array<Byte>(length, repeat: 0)
    sink.readAt(0, all)
    requireBytes(all, [0x68, 0xc3, 0xa9, 0xe4, 0xbd, 0xa0, 0x21, 0x0a], "UTF-8 writer bytes")
    writer.close()

    let sinkWithFailure = TextFailureSink()
    let lineWriter = Utf8Writer(sinkWithFailure)
    expectIO(IOErrorKind.Other, 2, { => lineWriter.writeLine("é") })
    expectIO(IOErrorKind.Faulted, 0, { => lineWriter.write("x") })

    sinkWithFailure.failFlush = true
    let flushWriter = Utf8Writer(sinkWithFailure)
    try { flushWriter.flush(); throw IllegalStateException("flush sentinel was lost") }
    catch (error: IOException) {
        require(error.kind == IOErrorKind.Other && error.transferred == 0 && error.causes.size == 1 &&
            refEq(error.causes[0], sinkWithFailure.flushFailure), "flush confused layer progress")
    }
    expectIO(IOErrorKind.Faulted, 0, { => flushWriter.write("x") })

    sinkWithFailure.failProgram = true
    let ownedWriter = Utf8Writer(sinkWithFailure, leaveOpen: false)
    try { ownedWriter.close(); throw IllegalArgumentException("close sentinel was lost") }
    catch (error: IllegalStateException) {
        require(refEq(error, sinkWithFailure.programFailure), "close rewrote its first program error")
    }
    ownedWriter.close()
    require(ownedWriter.isClosed() && sinkWithFailure.closes == 1, "throwing flush skipped or repeated release")
}

main(args: Array<String>): Int64 {
    if (args.size == 3 && args[0] == "storage-growth") {
        return storageGrowth(args[1], args[2])
    }
    if (args.size == 1 && args[0] == "net-export") { return verifyNetworkExport() }
    if (args.size > 0) {
        println("usage: main [net-export | storage-growth control|capped bytebuffer|memorystream]")
        return 2
    }

    checkTypedErrors()
    rejectNegativeExceptionProgress()
    storagePeekLifetime()
    memoryStream()
    holes()
    bytesReader()
    byteQueue()
    streamExtras()
    standardInput()
    standardOutput()
    tools()
    textLayer()
    textBoundaries()
    textWriter()
    println("PASS sync")
    0
}
