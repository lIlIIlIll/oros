package oros_consumer

import oros.bytes.ByteView
import oros.io.*

class BufferedReaderCountingSource <: Reader & Seekable & Resource {
    private let stream: MemoryStream
    private let closeFails: Bool
    private var closed = false
    var reads: Int64 = 0
    var seeks: Int64 = 0
    var closes: Int64 = 0
    var lastDestination: Option<Array<Byte>> = None

    init(source: Array<Byte>, closeFails!: Bool = false) {
        this.stream = MemoryStream.fromBytes(ByteView(source))
        this.closeFails = closeFails
    }

    public func read(destination: Array<Byte>): Int64 {
        reads++
        lastDestination = Some(destination)
        stream.read(destination)
    }

    public prop position: Int64 { get() { stream.position } }

    public func seek(from: SeekFrom): Int64 {
        seeks++
        stream.seek(from)
    }

    public func isClosed(): Bool { closed }

    public func close(): Unit {
        closes++
        closed = true
        if (closeFails) { throw IOException(IOErrorKind.Other, "close failure") }
    }
}

class BufferedReaderPrefixFaultSource <: Reader & Seekable & Sized {
    private var cursor: Int64 = 0
    private var first = true
    public let failure = IOException(IOErrorKind.Other, "prefix fault", transferred: 2)

    public func read(destination: Array<Byte>): Int64 {
        if (first) {
            first = false
            destination[0] = 0x61
            destination[1] = 0x62
            cursor = 2
            throw failure
        }
        0
    }

    public prop position: Int64 { get() { cursor } }
    public prop length: Int64 { get() { 2 } }

    public func seek(from: SeekFrom): Int64 {
        let target = match (from) {
            case Begin(offset) => offset
            case Current(offset) => cursor + offset
            case End(offset) => 2 + offset
        }
        if (target < 0) { throw IllegalArgumentException("Seek before start") }
        cursor = target
        target
    }
}
class BufferedReaderZeroFaultSource <: Reader {
    var reads: Int64 = 0
    public let failure = IOException(IOErrorKind.Other, "zero progress", transferred: 0)

    public func read(destination: Array<Byte>): Int64 {
        reads++
        if (reads == 1) { throw failure }
        0
    }
}

func syncBufferedReader(): Unit {
    let source = BufferedReaderCountingSource([0x61, 0x62, 0x63])
    let reader = BufferedReader(source, capacity: 4)
    require(source.reads == 0, "construction read from the source")
    require(reader.bufferedBytes == 0, "new reader has buffered bytes")
    require(reader.read(Array<Byte>(0, repeat: 0)) == 0 && source.reads == 0,
        "empty read triggered a fill")

    let first = reader.peek()
    require(first.size == 3 && first[0] == 0x61 && first[2] == 0x63,
        "peek did not expose the source prefix")
    require(source.reads == 1 && reader.bufferedBytes == 3, "peek did not fill once")
    require(reader.peek().size == 3 && source.reads == 1, "repeated peek refilled")

    try {
        reader.consume(4)
        throw IllegalStateException("consume past peek interval succeeded")
    } catch (_: IllegalArgumentException) {}
    reader.consume(1)
    require(reader.readByte() == Some(0x62), "readByte did not share the buffered cursor")
    let tail = Array<Byte>(2, repeat: 0)
    require(reader.read(tail) == 1 && tail[0] == 0x63, "read did not return the remaining cached prefix")
    require(reader.bufferedBytes == 0, "consumed cache was not retired")

    let directSource = BufferedReaderCountingSource([0x78, 0x79, 0x7a, 0x21])
    let directReader = BufferedReader(directSource, capacity: 4)
    let directTarget = Array<Byte>(4, repeat: 0)
    require(directReader.read(directTarget) == 4, "large read did not complete")
    directTarget[0] = 0x79
    if (let Some(destination) <- directSource.lastDestination) {
        require(destination[0] == 0x79, "large read did not bypass the cache")
    } else {
        throw IllegalStateException("source did not observe the direct destination")
    }
    require(directReader.bufferedBytes == 0, "direct read populated the cache")

    let failingSource = BufferedReaderPrefixFaultSource()
    let failingReader = BufferedReader(failingSource, capacity: 4)
    require(failingReader.peek().size == 2, "peek discarded a valid prefix before failure")
    require(failingReader.position == 0 && failingReader.length == 2,
        "position or length query changed the logical cursor")
    require(failingSource.position == 2 && failingReader.bufferedBytes == 2,
        "prefetch did not preserve the source position and logical prefix")
    require(failingReader.read(Array<Byte>(0, repeat: 0)) == 0,
        "empty read reported a deferred error")
    failingReader.consume(0)
    let prefix = Array<Byte>(1, repeat: 0)
    require(failingReader.read(prefix) == 1 && prefix[0] == 0x61,
        "first buffered byte was not delivered")
    require(failingReader.readByte() == Some(0x62), "second buffered byte was not delivered")
    try {
        failingReader.readByte()
        throw IllegalStateException("deferred source error was not reported")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.Other && e.transferred == 0,
            "deferred error reported the prefetch count")
        let causes = e.causes
        require(causes.size == 1 && causes[0].message == failingSource.failure.message,
            "deferred error did not retain its original cause")
        match (causes[0] as IOException) {
            case Some(cause) =>
                require(cause.transferred == 2 && cause.kind == IOErrorKind.Other,
                    "deferred error changed the original I/O progress")
            case None => throw IllegalStateException("deferred cause is not an IOException")
        }
    }
    require(failingReader.readByte() == Option<Byte>.None, "deferred error was reported more than once")

    let failedSeekSource = BufferedReaderPrefixFaultSource()
    let failedSeekReader = BufferedReader(failedSeekSource, capacity: 4)
    require(failedSeekReader.peek().size == 2, "failed-seek setup did not prefetch")
    try {
        failedSeekReader.seek(SeekFrom.Begin(-1))
        throw IllegalStateException("invalid seek succeeded")
    } catch (_: IllegalArgumentException) {}
    require(failedSeekReader.readByte() == Some(0x61), "failed seek discarded cached data")
    require(failedSeekReader.readByte() == Some(0x62), "failed seek changed the cache cursor")
    expectIO(IOErrorKind.Other, 0, { => failedSeekReader.readByte(); () })

    let successfulSeekSource = BufferedReaderPrefixFaultSource()
    let successfulSeekReader = BufferedReader(successfulSeekSource, capacity: 4)
    require(successfulSeekReader.peek().size == 2, "successful-seek setup did not prefetch")
    require(successfulSeekReader.seek(SeekFrom.Begin(1)) == 1,
        "seek within buffered data returned the wrong position")
    require(successfulSeekReader.bufferedBytes == 1 && successfulSeekReader.readByte() == Some(0x62),
        "seek within cache did not update the shared cursor")
    require(successfulSeekReader.readByte() == Option<Byte>.None, "successful seek retained the deferred error")
    let directFaultSource = BufferedReaderPrefixFaultSource()
    let directFaultReader = BufferedReader(directFaultSource, capacity: 2)
    let directFaultTarget = Array<Byte>(2, repeat: 0)
    expectIO(IOErrorKind.Other, 2, { => directFaultReader.read(directFaultTarget); () })
    require(directFaultTarget[0] == 0x61 && directFaultTarget[1] == 0x62 &&
        directFaultReader.bufferedBytes == 0,
        "direct read did not preserve its destination prefix and progress")

    let zeroFaultSource = BufferedReaderZeroFaultSource()
    let zeroFaultReader = BufferedReader(zeroFaultSource, capacity: 2)
    try {
        zeroFaultReader.readByte()
        throw IllegalStateException("zero-progress fill failure was deferred")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.Other && e.transferred == 0,
            "zero-progress failure changed its result")
    }
    require(zeroFaultSource.reads == 1 &&
        zeroFaultReader.readByte() == Option<Byte>.None && zeroFaultSource.reads == 2,
        "zero-progress failure left a deferred error")

    let relativeSource = BufferedReaderCountingSource([0x61, 0x62, 0x63, 0x64, 0x65, 0x66])
    let relativeReader = BufferedReader(relativeSource, capacity: 4)
    require(relativeReader.peek().size == 4 && relativeSource.position == 4 && relativeSource.reads == 1,
        "relative-seek setup did not fill the cache exactly once")
    require(relativeReader.seek(SeekFrom.Current(2)) == 2 && relativeReader.position == 2 &&
        relativeReader.bufferedBytes == 2 && relativeSource.seeks == 0 && relativeSource.position == 4,
        "relative seek inside the cache touched the underlying seek or used the physical position")
    require(relativeReader.readByte() == Some(0x63) && relativeReader.position == 3 &&
        relativeSource.reads == 1 && relativeSource.seeks == 0,
        "relative seek did not return the target byte directly from the cache")
    require(relativeReader.seek(SeekFrom.Current(3)) == 6 && relativeReader.bufferedBytes == 0 &&
        relativeSource.seeks == 1 && relativeSource.position == 6,
        "relative seek outside the cache did not delegate exactly once and invalidate the cache")
    require(relativeReader.seek(SeekFrom.End(-1)) == 5 && relativeSource.seeks == 2 &&
        relativeReader.readByte() == Some(0x66),
        "end-relative seek did not delegate to the source")

    let borrowed = BufferedReaderCountingSource([0x41])
    let borrowedReader = BufferedReader(borrowed, capacity: 1)
    borrowedReader.close()
    borrowedReader.close()
    require(borrowed.closes == 0 && borrowedReader.isClosed() && borrowedReader.bufferedBytes == 0,
        "default close did not preserve the lower resource")
    expectIO(IOErrorKind.Closed, 0, { => borrowedReader.read(Array<Byte>(0, repeat: 0)); () })

    let owned = BufferedReaderCountingSource([0x42])
    let ownedReader = BufferedReader(owned, capacity: 1, leaveOpen: false)
    ownedReader.close()
    ownedReader.close()
    require(owned.closes == 1 && owned.isClosed(), "owned lower resource was not released exactly once")

    let closeFault = BufferedReaderCountingSource([0x43], closeFails: true)
    let closeFaultReader = BufferedReader(closeFault, capacity: 1, leaveOpen: false)
    require(closeFaultReader.peek().size == 1, "close-failure setup did not fill the cache")
    expectIO(IOErrorKind.Other, 0, { => closeFaultReader.close(); () })
    require(closeFault.closes == 1 && closeFaultReader.isClosed() && closeFaultReader.bufferedBytes == 0,
        "lower close failure retained the wrapper's logical cache state")
    expectIO(IOErrorKind.Closed, 0, { => closeFaultReader.readByte(); () })
    closeFaultReader.close()
    require(closeFault.closes == 1, "close failure allowed a second lower close")

    let invalidCapacitySource = BufferedReaderCountingSource([])
    try {
        BufferedReader(invalidCapacitySource, capacity: 0)
        throw IllegalStateException("zero capacity was accepted")
    } catch (_: IllegalArgumentException) {}
    require(invalidCapacitySource.reads == 0, "invalid construction read from the source")
    try {
        BufferedReader(invalidCapacitySource, capacity: -1)
        throw IllegalStateException("negative capacity was accepted")
    } catch (_: IllegalArgumentException) {}
    require(invalidCapacitySource.reads == 0, "negative capacity construction read from the source")
}
