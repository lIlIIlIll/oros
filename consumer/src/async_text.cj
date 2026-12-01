package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.time.Clock

/*
 * P1-04 text layer: strict decoding, real pipe boundaries, exact logical
 * progress and the Faulted policy for both models.
 */
func asyncText(): Unit {
    spawnScoped {
        textStrictDecode()
        textLimitsAndArguments()
        textLinesAcrossPipeBoundaries()
        textZeroProgressStopRetries()
        textConsumedThenStoppedFaults()
        textIteratorsStayEnded()
        textWriterLineAndShutdown()
        textWriterKeepsAcceptedPrefix()
        textZeroProgressWinningStopDoesNotFault()
    }.await()
}

/* One code point is rejected or preserved exactly; nothing is replaced. */
private func textStrictDecode(): Unit {
    let queue = AsyncByteQueue()
    queue.write(ByteView([0xf0, 0x9f, 0x98, 0x80, 0x00, 0xef, 0xbb, 0xbf, 0x61])).await()
    let reader = AsyncUtf8Reader<AsyncByteQueue>(queue)
    require(reader.readRune().await().getOrThrow() == Rune(0x1f600), "four-byte rune was not decoded")
    require(reader.readRune().await().getOrThrow() == Rune(0x00), "NUL was not preserved")
    require(reader.readRune().await().getOrThrow() == Rune(0xfeff), "BOM was not preserved")
    require(reader.readRune().await().getOrThrow() == Rune(0x61), "trailing ASCII was not decoded")
    require(reader.readRune().await().isNone(), "EOF did not end the rune stream")

    /* Overlong lead, surrogate, above U+10FFFF and a truncated tail. */
    strictDecodeFailure([0xc0, 0x80], 1, "overlong lead")
    strictDecodeFailure([0xed, 0xa0, 0x80], 2, "surrogate")
    strictDecodeFailure([0xf4, 0x90, 0x80, 0x80], 2, "above U+10FFFF")
    strictDecodeFailure([0xe2, 0x82], 2, "truncated sequence")

    let directQueue = DirectByteQueue()
    directQueue.write(ByteView([0x61, 0x0a]))
    let direct = DirectUtf8Reader<DirectByteQueue>(directQueue)
    require(direct.readRune().getOrThrow() == Rune(0x61), "Direct rune")
    require(direct.readRune().getOrThrow() == Rune(0x0a), "Direct LF rune")
    require(direct.readRune().isNone(), "Direct EOF")
}

private func strictDecodeFailure(bytes: Array<Byte>, transferred: Int64, name: String): Unit {
    let queue = AsyncByteQueue()
    queue.write(ByteView(bytes)).await()
    let reader = AsyncUtf8Reader<AsyncByteQueue>(queue)
    let original = try {
        reader.readRune().await()
        throw IllegalStateException("${name} was accepted")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.InvalidData && e.transferred == transferred,
            "${name}: unexpected ${e.message}")
        e
    }
    /* The first real failure faults the text layer for good. */
    var retained = false
    try { reader.readRune().await() } catch (error: IOException) {
        retained = error.kind == IOErrorKind.Faulted && error.transferred == 0 &&
            error.causes.size == 1 && refEq(error.causes[0], original)
    }
    require(retained, "Faulted dropped the original decoding failure")
}

private func textLimitsAndArguments(): Unit {
    let bytes = AsyncByteQueue()
    bytes.write(ByteView("abcd")).await()
    let reader = AsyncUtf8Reader<AsyncByteQueue>(bytes)
    var rejected = false
    try { reader.readLine(-1) } catch (_: IllegalArgumentException) { rejected = true }
    require(rejected, "negative line limit was not an argument error")
    rejected = false
    try { reader.readToEnd(Int64(UInt32.Max) + 1) } catch (_: IllegalArgumentException) { rejected = true }
    require(rejected, "text limit above the SDK String byte ceiling reached the source")
    expectIO(IOErrorKind.LimitExceeded, 4, { => reader.readToEnd(3).await(); () })

    let empty = AsyncUtf8Reader<AsyncByteQueue>(AsyncByteQueue())
    require(empty.readToEnd(0).await() == "", "zero limit on an empty source is not a failure")

    let lineQueue = AsyncByteQueue()
    lineQueue.write(ByteView("ab\n")).await()
    let limited = AsyncUtf8Reader<AsyncByteQueue>(lineQueue)
    /* The second byte is already consumed when the line crosses its limit. */
    expectIO(IOErrorKind.LimitExceeded, 2, { => limited.readLine(1).await(); () })

    /* A delimiter in front of the text is consumed even when it is not kept. */
    let untilQueue = AsyncByteQueue()
    untilQueue.write(ByteView(",x")).await()
    let until = AsyncUtf8Reader<AsyncByteQueue>(untilQueue)
    require(until.readUntil(Rune(0x2c), 0, includeDelimiter: false).await().getOrThrow() ==
        "", "excluded delimiter still counted against the limit")
    require(until.readRune().await().getOrThrow() == Rune(0x78), "delimiter was not consumed")

    let directQueue = DirectByteQueue()
    directQueue.write(ByteView("abcd"))
    let direct = DirectUtf8Reader<DirectByteQueue>(directQueue)
    expectIO(IOErrorKind.LimitExceeded, 4, { => direct.readToEnd(3); () })
}

/*
 * Capacity one forces a separate peek block per byte, so a rune and a CRLF pair
 * really do cross pipe boundaries instead of arriving in one contiguous view.
 */
private func textLinesAcrossPipeBoundaries(): Unit {
    let (pipeReader, pipeWriter) = pipeAsync(1)
    let reader = AsyncUtf8Reader<AsyncPipeReader>(pipeReader)
    let script: Array<Byte> = [0x61, 0x0d, 0x0a, 0x62, 0x0a, 0x63, 0x0d]
    let feeder = spawnScoped {
        for (byte in script) { pipeWriter.write(ByteView([byte])).await() }
        pipeWriter.shutdownWrite().await()
    }
    require(reader.readLine(8).await().getOrThrow() == "a", "CRLF line")
    require(reader.readLine(8).await().getOrThrow() == "b", "LF line")
    /* The trailing bare CR terminates a line rather than pending an empty one. */
    require(reader.readLine(8).await().getOrThrow() == "c", "bare CR line")
    require(reader.readLine(8).await().isNone(), "end of a terminated pipe")
    feeder.await()

    let (runeReader, runeWriter) = pipeAsync(1)
    let runes = AsyncUtf8Reader<AsyncPipeReader>(runeReader)
    let runeBytes: Array<Byte> = [0xf0, 0x9f, 0x98, 0x80]
    let runeFeeder = spawnScoped {
        for (byte in runeBytes) { runeWriter.write(ByteView([byte])).await() }
        runeWriter.shutdownWrite().await()
    }
    require(runes.readRune().await().getOrThrow() == Rune(0x1f600), "rune split across pipe blocks")
    runeFeeder.await()

    /* A pipe that truly ends mid-rune is corruption, not a shorter character. */
    let (tailReader, tailWriter) = pipeAsync(4)
    let tail = AsyncUtf8Reader<AsyncPipeReader>(tailReader)
    tailWriter.write(ByteView([0xe2, 0x82])).await()
    tailWriter.shutdownWrite().await()
    expectIO(IOErrorKind.InvalidData, 2, { => tail.readRune().await(); () })
    require(!tail.isClosed(), "a text fault closed the resource")
    tail.close().await()
}

/* A stop that consumed nothing is retryable and does not fault the reader. */
private func textZeroProgressStopRetries(): Unit {
    let queue = AsyncByteQueue()
    queue.write(ByteView("ab")).await()
    let reader = AsyncUtf8Reader<AsyncByteQueue>(queue)
    let source = CancellationSource()
    source.cancel()
    expectIO(IOErrorKind.Cancelled, 0, { =>
        reader.readLine(8, options: IOOptions(token: source.token)).await()
        ()
    })
    require(reader.readLine(8).await().getOrThrow() == "ab", "zero-progress stop consumed or faulted")

    let directQueue = DirectByteQueue()
    directQueue.write(ByteView("ab"))
    let direct = DirectUtf8Reader<DirectByteQueue>(directQueue)
    expectIO(IOErrorKind.Cancelled, 0, { => direct.readLine(8, options: IOOptions(token: source.token)); () })
    require(direct.readLine(8).getOrThrow() == "ab", "Direct zero-progress stop consumed input")
}

/*
 * One consumed byte makes the same stop final and faults the text layer.
 * The token is registered before the hot-start continuation can reach its latch.
 */
private func textConsumedThenStoppedFaults(): Unit {
    let (pipeReader, pipeWriter) = pipeAsync(4)
    pipeWriter.write(ByteView([0x61])).await()
    let gate = TextConsumeGate<AsyncPipeReader>(pipeReader)
    let reader = AsyncUtf8Reader<TextConsumeGate<AsyncPipeReader>>(gate)
    let source = CancellationSource()
    let read = reader.readLine(8, options: IOOptions(token: source.token))
    try {
        gate.entered.wait()
        source.cancel()
    } finally { gate.proceed.open() }
    expectIO(IOErrorKind.Cancelled, 1, { => read.await(); () })
    expectIO(IOErrorKind.Faulted, 0, { => reader.readLine(8).await(); () })
    pipeWriter.close().await()
    reader.close().await()
}

private func textIteratorsStayEnded(): Unit {
    let queue = AsyncByteQueue()
    queue.write(ByteView("a\nb")).await()
    let reader = AsyncUtf8Reader<AsyncByteQueue>(queue)
    let lines = reader.lines(8)
    require(lines.next().await().getOrThrow() == "a", "first iterated line")
    require(lines.next().await().getOrThrow() == "b", "second iterated line")
    require(lines.next().await().isNone(), "iteration did not end")
    queue.write(ByteView("c\n")).await()
    /* A finished iterator never revives, even though the source grew. */
    require(lines.next().await().isNone(), "ended line iterator revived")
    require(reader.lines(8).next().await().getOrThrow() == "c", "new traversal did not see new text")

    var rejected = false
    try { reader.lines(-2) } catch (_: IllegalArgumentException) { rejected = true }
    require(rejected, "negative iterator limit was not an argument error")

    let directQueue = DirectByteQueue()
    directQueue.write(ByteView("a\nb"))
    let direct = DirectUtf8Reader<DirectByteQueue>(directQueue)
    let directLines = direct.lines(8)
    require(directLines.next().getOrThrow() == "a" && directLines.next().getOrThrow() == "b", "Direct lines")
    require(directLines.next().isNone() && directLines.next().isNone(), "Direct iterator stayed ended")
}

/* Body then LF, a conditional half-close, and no byte cache of our own. */
private func textWriterLineAndShutdown(): Unit {
    let (pipeReader, pipeWriter) = pipeAsync(16)
    let writer = AsyncUtf8Writer<AsyncPipeWriter>(pipeWriter)
    writer.writeLine("ab").await()
    writer.writeRune(Rune(0x1f600)).await()
    writer.flush().await()
    writer.shutdownWrite().await()
    require(!writer.isClosed(), "half-close closed the text writer")
    expectIO(IOErrorKind.Closed, 0, { => writer.write("z").await(); () })
    let text = AsyncUtf8Reader<AsyncPipeReader>(pipeReader)
    let expected: Array<Byte> = [0x61, 0x62, 0x0a, 0xf0, 0x9f, 0x98, 0x80]
    require(text.readToEnd(32).await() == String.fromUtf8(expected),
        "written text was not delivered in order")
    writer.close().await()
    require(writer.isClosed(), "close did not close the text writer")

    let (directReader, directWriter) = pipeDirect(16)
    let direct = DirectUtf8Writer<DirectPipeWriter>(directWriter)
    direct.writeLine("cd")
    direct.writeRune(Rune(0x2713))
    direct.shutdownWrite()
    require(direct.isClosed() == false, "Direct half-close closed the text writer")
    expectIO(IOErrorKind.Closed, 0, { => direct.write("z"); () })
    let directText = DirectUtf8Reader<DirectPipeReader>(directReader)
    let expectedDirect: Array<Byte> = [0x63, 0x64, 0x0a, 0xe2, 0x9c, 0x93]
    require(directText.readToEnd(32) == String.fromUtf8(expectedDirect),
        "Direct text output")
    direct.close()
}

/*
 * The lower layer accepted bytes, then this call's stop latched before the
 * outcome was sealed: the result keeps the accepted prefix instead of
 * pretending nothing was written, and the layer is faulted.
 */
private func textWriterKeepsAcceptedPrefix(): Unit {
    let (pipeReader, pipeWriter) = pipeAsync(2)
    let source = CancellationSource()
    let output = StopAfterAccept<AsyncPipeWriter>(pipeWriter, source)
    let writer = AsyncUtf8Writer<StopAfterAccept<AsyncPipeWriter>>(output)
    expectIO(IOErrorKind.Cancelled, 2, { =>
        writer.write("ab", options: IOOptions(token: source.token)).await()
        ()
    })
    expectIO(IOErrorKind.Faulted, 0, { => writer.write("c").await(); () })
    pipeWriter.close().await()
    let reader = AsyncUtf8Reader<AsyncPipeReader>(pipeReader)
    require(reader.readToEnd(4).await() == "ab", "accepted prefix was lost or replayed")

    /* The LF of a line is its own submission, so its stop stops at the body. */
    let (lineReader, lineWriter) = pipeAsync(8)
    let lineSource = CancellationSource()
    let lineOutput = StopAfterAccept<AsyncPipeWriter>(lineWriter, lineSource)
    let lineTextWriter = AsyncUtf8Writer<StopAfterAccept<AsyncPipeWriter>>(lineOutput)
    expectIO(IOErrorKind.Cancelled, 2, { =>
        lineTextWriter.writeLine("ab", options: IOOptions(token: lineSource.token)).await()
        ()
    })
    expectIO(IOErrorKind.Faulted, 0, { => lineTextWriter.writeLine("cd").await(); () })
    lineWriter.close().await()
    let lineText = AsyncUtf8Reader<AsyncPipeReader>(lineReader)
    require(lineText.readToEnd(8).await() == "ab", "line body was not exactly the accepted prefix")

    let directQueue = DirectByteQueue()
    let directSource = CancellationSource()
    let directWriter = DirectUtf8Writer<StopAfterAcceptDirect<DirectByteQueue>>(
        StopAfterAcceptDirect<DirectByteQueue>(directQueue, directSource))
    expectIO(IOErrorKind.Cancelled, 2, { =>
        directWriter.write("ab", options: IOOptions(token: directSource.token))
    })
    expectIO(IOErrorKind.Faulted, 0, { => directWriter.write("c"); () })
    let kept = directQueue.toArray()
    require(kept.size == 2 && kept[0] == 0x61 && kept[1] == 0x62, "Direct accepted prefix was lost")

    let lineQueue = DirectByteQueue()
    let stoppingLine = CancellationSource()
    let line = DirectUtf8Writer<StopAfterAcceptDirect<DirectByteQueue>>(
        StopAfterAcceptDirect<DirectByteQueue>(lineQueue, stoppingLine, stopAt: 2))
    expectIO(IOErrorKind.Cancelled, 3, { =>
        line.writeLine("ab", options: IOOptions(token: stoppingLine.token))
    })
    require(String.fromUtf8(lineQueue.toArray()) == "ab\n", "Direct cancellation lost the already accepted LF")
    expectIO(IOErrorKind.Faulted, 0, { => line.write("c") })
}

/* Delegates one real child write, then latches this call's stop. */
class StopAfterAccept<W> <: AsyncWriter & AsyncResource where W <: AsyncWriter & AsyncResource {
    private let inner: W
    private let stopSource: CancellationSource
    private var armed = true

    init(inner: W, source: CancellationSource) {
        this.inner = inner
        this.stopSource = source
    }

    public prop clock: Clock {
        get() { inner.clock }
    }

    public func isClosed(): Bool { inner.isClosed() }

    public func close(options!: IOOptions = IOOptions()): Operation<Unit> { inner.close(options: options) }

    public func abort(): Operation<Unit> { inner.abort() }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        let op = inner.write(source, options: options)
        if (armed) {
            armed = false
            /* Real acceptance first, then latch the stop before the text layer
             * seals its own result. */
            op.await()
            stopSource.cancel()
        }
        op
    }
}

class StopAfterAcceptDirect<W> <: DirectWriter where W <: DirectWriter {
    private let inner: W
    private let stopSource: CancellationSource
    private let stopAt: Int64
    private var calls: Int64 = 0

    init(inner: W, source: CancellationSource, stopAt!: Int64 = 1) {
        this.inner = inner
        this.stopSource = source
        this.stopAt = stopAt
    }

    public prop clock: Clock {
        get() { inner.clock }
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        let accepted = inner.write(source, options: options)
        calls++
        if (calls == stopAt) {
            stopSource.cancel()
        }
        accepted
    }
}

/*
 * Holds the task in the peek that follows one real consume, so a stop can latch
 * with exactly one byte logically consumed. The stop itself needs no lock the
 * text call holds: consume already returned.
 */
class TextConsumeGate<R> <: AsyncBufferedRead where R <: AsyncBufferedRead {
    private let inner: R
    let entered = Latch()
    let proceed = Latch()
    private var consumed = false
    private var held = false

    init(inner: R) { this.inner = inner }

    public prop clock: Clock {
        get() { inner.clock }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        inner.read(destination, options: options)
    }

    public func peek(options!: IOOptions = IOOptions()): Operation<ByteView> {
        /* Hold before the next peek, so the stop latches with one byte consumed
         * and nothing else in flight. */
        if (consumed && !held) {
            held = true
            entered.open()
            proceed.wait()
        }
        inner.peek(options: options)
    }

    public func readByte(options!: IOOptions = IOOptions()): Operation<Option<Byte>> {
        inner.readByte(options: options)
    }

    public func consume(count: Int64): Unit {
        inner.consume(count)
        consumed = true
    }
}

/* A child observes its own I/O error after the owner has already stopped. */
private class CancelThenFailWriter <: DirectWriter {
    let bytes = DirectByteQueue()
    let stop = CancellationSource()
    private var first = true

    public prop clock: Clock { get() { bytes.clock } }
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        if (first) {
            first = false
            stop.cancel()
            throw IOException(IOErrorKind.Other, 0)
        }
        bytes.write(source, options: options)
    }
}

private func textZeroProgressWinningStopDoesNotFault(): Unit {
    let lower = CancelThenFailWriter()
    let text = DirectUtf8Writer(lower)
    try {
        expectIO(IOErrorKind.Cancelled, 0, { => text.write("x", options: IOOptions(token: lower.stop.token)) })
        text.write("y")
        require(String.fromUtf8(lower.bytes.toArray()) == "y",
            "a later lower failure faulted a zero-progress canceled text write")
    } finally { text.abort() }
}
