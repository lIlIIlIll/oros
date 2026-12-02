package oros_sync_example

import oros.bytes.ByteView
import oros.io.*

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

func requireBytes(actual: Array<Byte>, expected: Array<Byte>, message: String): Unit {
    require(actual.size == expected.size, message)
    for (i in 0..actual.size) { require(actual[i] == expected[i], message) }
}

func expectIO(kind: Int32, transferred: Int64, body: () -> Unit): Unit {
    try { body() } catch (e: IOException) {
        require(e.kind == kind && e.transferred == transferred,
            "expected kind ${kind}/${transferred}, got ${e.kind}/${e.transferred}")
        return
    }
    throw IllegalStateException("Expected I/O failure ${kind}")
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
        for (i in 0..size) { destination[i] = 0x41 }
        throw IOException(IOErrorKind.Other, "injected", transferred: size)
    }
}

class StuckWriter <: Writer {
    public func write(source: ByteView): Int64 { 0 }
}

class PrefixFailWriter <: Writer {
    let accept: Int64
    init(accept: Int64) { this.accept = accept }
    public func write(source: ByteView): Int64 {
        if (source.size <= accept) { return source.size }
        throw IOException(IOErrorKind.Other, "injected", transferred: accept)
    }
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


    try {
        copy(buffer: Array<Byte>(4, repeat: 0), from: ShortReader(4), to: PrefixFailWriter(1))
        throw IllegalStateException("copy should fail")
    } catch (e: CopyException) {
        require(e.readBytes == 4 && e.writtenBytes == 1 && e.pending.size == 3,
            "copy must report unaccepted suffix: read=${e.readBytes} written=${e.writtenBytes} pending=${e.pending.size}")
    }

    /* A failing source that already produced a prefix keeps it in `pending`. */
    try {
        copy(buffer: Array<Byte>(4, repeat: 0), from: PrefixFailReader(3), to: MemoryStream())
        throw IllegalStateException("copy should fail")
    } catch (e: CopyException) {
        require(e.readBytes == 3 && e.writtenBytes == 0 && e.pending.size == 3,
            "source prefix must be preserved: read=${e.readBytes} written=${e.writtenBytes} pending=${e.pending.size}")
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
}

main(args: Array<String>): Int64 {
    if (args.size == 3 && args[0] == "storage-growth") {
        return storageGrowth(args[1], args[2])
    }
    if (args.size > 0) {
        println("usage: main [storage-growth control|capped bytebuffer|memorystream]")
        return 2
    }

    storagePeekLifetime()
    memoryStream()
    holes()
    bytesReader()
    byteQueue()
    streamExtras()
    tools()
    textLayer()
    textWriter()
    println("PASS sync")
    0
}
