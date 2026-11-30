package oros_consumer

import oros.bytes.ByteView
import oros.io.*

class BufferedWriterCountingSink <: Writer & Flusher & Resource {
    private let bytes = MemoryStream()
    private var closed = false
    var writes: Int64 = 0
    var flushes: Int64 = 0
    var closes: Int64 = 0

    public func write(source: ByteView): Int64 {
        writes++
        bytes.write(source)
    }

    public func flush(): Unit { flushes++ }
    public func isClosed(): Bool { closed }

    public func close(): Unit {
        closes++
        closed = true
    }

    func contents(): Array<Byte> { bytes.toArray() }
}

class BufferedWriterPrefixFailureSink <: Writer {
    private let bytes = MemoryStream()
    var writes: Int64 = 0

    public func write(source: ByteView): Int64 {
        writes++
        if (writes == 1) {
            bytes.write(source.slice(0, 1))
            return 1
        }
        if (writes == 2) {
            bytes.write(source.slice(0, 1))
            throw IOException(IOErrorKind.Other, "partial lower write", transferred: 1)
        }
        bytes.write(source)
    }

    func contents(): Array<Byte> { bytes.toArray() }
}

class BufferedWriterShortSink <: Writer {
    private let bytes = MemoryStream()

    public func write(source: ByteView): Int64 {
        let count = if (source.size < 2) { source.size } else { 2 }
        bytes.write(source.slice(0, count))
    }

    func contents(): Array<Byte> { bytes.toArray() }
}

class BufferedWriterCloseFailureSink <: Writer & Flusher & Resource {
    private var closed = false
    var writes: Int64 = 0
    var closes: Int64 = 0

    public func write(source: ByteView): Int64 {
        writes++
        source.size
    }

    public func flush(): Unit {
        throw IOException(IOErrorKind.Other, "flush failure")
    }

    public func isClosed(): Bool { closed }

    public func close(): Unit {
        closes++
        closed = true
        throw IOException(IOErrorKind.BrokenPipe, "close failure")
    }
}
class BufferedWriterReleaseFailureSink <: Writer & Resource {
    private var closed = false
    var closes: Int64 = 0

    public func write(source: ByteView): Int64 { source.size }
    public func isClosed(): Bool { closed }

    public func close(): Unit {
        closes++
        closed = true
        throw IOException(IOErrorKind.BrokenPipe, "release failure", transferred: 2)
    }
}


func syncBufferedWriter(): Unit {
    let sink = BufferedWriterCountingSink()
    let writer = BufferedWriter(sink, capacity: 4)
    require(sink.writes == 0 && sink.flushes == 0,
        "construction touched the lower writer")
    require(writer.write(ByteView.empty) == 0 && sink.writes == 0,
        "empty write reached the lower writer")
    require(writer.write(ByteView("abc")) == 3 && writer.bufferedBytes == 3 && sink.writes == 0,
        "small write was not accepted into pending storage")
    writer.writeByte(0x64)
    require(writer.bufferedBytes == 4 && sink.writes == 0,
        "writeByte did not share pending storage")
    require(writer.write(ByteView("e")) == 1 && writer.bufferedBytes == 1 &&
        sink.writes == 1 && sink.flushes == 0,
        "making room did not drain only this layer's pending bytes")
    writer.flush()
    require(writer.bufferedBytes == 0 && sink.flushes == 1,
        "explicit flush did not drain then propagate once")
    requireBytes(sink.contents(), ByteView("abcde"), "buffered writes changed order")

    let directSink = BufferedWriterCountingSink()
    let directWriter = BufferedWriter(directSink, capacity: 4)
    require(directWriter.write(ByteView("xy")) == 2, "direct-path setup was not buffered")
    require(directWriter.write(ByteView("1234")) == 4 && directWriter.bufferedBytes == 0 &&
        directSink.writes == 2,
        "capacity-sized write did not drain old pending then bypass the buffer")
    requireBytes(directSink.contents(), ByteView("xy1234"), "direct write reordered pending bytes")

    let shortSink = BufferedWriterShortSink()
    let shortWriter = BufferedWriter(shortSink, capacity: 4)
    require(shortWriter.write(ByteView("wxyz")) == 2 && shortWriter.bufferedBytes == 0,
        "direct path did not return the lower short-write count")
    requireBytes(shortSink.contents(), ByteView("wx"), "direct short write accepted the wrong prefix")

    let prefixSink = BufferedWriterPrefixFailureSink()
    let prefixWriter = BufferedWriter(prefixSink, capacity: 4)
    require(prefixWriter.write(ByteView("abc")) == 3, "prefix-failure setup was not accepted")
    try {
        prefixWriter.write(ByteView("WXYZ"))
        throw IllegalStateException("old pending failure was hidden by the next write")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.Other && e.transferred == 0,
            "old pending progress was counted as new input")
        let causes = e.causes
        require(causes.size == 1, "old pending failure was not retained as a cause")
        match (causes[0] as IOException) {
            case Some(cause) => require(cause.transferred == 2,
                "partial old-pending progress was not preserved")
            case None => throw IllegalStateException("pending cause is not an IOException")
        }
    }
    require(prefixWriter.bufferedBytes == 1, "failed drain discarded the uncommitted suffix")
    require(prefixWriter.write(ByteView("WXYZ")) == 4, "retry did not accept the new direct write")
    requireBytes(prefixSink.contents(), ByteView("abcWXYZ"), "retry replayed a committed prefix")

    let nestedSink = BufferedWriterPrefixFailureSink()
    let nestedInner = BufferedWriter(nestedSink, capacity: 4)
    let nestedOuter = BufferedWriter(nestedInner, capacity: 4)
    require(nestedOuter.write(ByteView("abc")) == 3, "nested writer setup was not buffered")
    try {
        nestedOuter.flush()
        throw IllegalStateException("nested lower flush failure was hidden")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.Other && e.transferred == 3,
            "outer flush lost its own pending progress")
        let causes = e.causes
        require(causes.size == 1, "outer flush did not retain the lower flush failure")
        match (causes[0] as IOException) {
            case Some(inner) =>
                require(inner.transferred == 2 && inner.causes.size == 1,
                    "lower pending progress was not kept at its layer")
            case None => throw IllegalStateException("nested flush cause is not an IOException")
        }
    }
    require(nestedOuter.bufferedBytes == 0 && nestedInner.bufferedBytes == 1,
        "nested failure retained the wrong pending suffix")
    nestedOuter.flush()
    require(nestedInner.bufferedBytes == 0, "nested retry did not drain the lower suffix")
    requireBytes(nestedSink.contents(), ByteView("abc"), "nested retry replayed a committed prefix")


    let seekTarget = MemoryStream.fromBytes(ByteView("abcdef"))
    let seekWriter = BufferedWriter(seekTarget, capacity: 4)
    seekTarget.seek(SeekFrom.Begin(1))
    require(seekWriter.write(ByteView("XY")) == 2 && seekWriter.position == 3 && seekWriter.length == 6,
        "pending bytes were not reflected in logical position and length")
    require(seekWriter.seek(SeekFrom.Current(2)) == 5 && seekWriter.position == 5,
        "Current seek did not use the pre-flush logical position")
    require(seekWriter.write(ByteView("z")) == 1 && seekWriter.length == 6,
        "pending overwrite grew logical length")
    require(seekWriter.seek(SeekFrom.End(-1)) == 5 && seekWriter.bufferedBytes == 0,
        "End seek did not flush before using the lower endpoint")
    requireBytes(seekTarget.toArray(), ByteView("aXYdez"), "seek writes changed unrelated bytes")
    try {
        seekWriter.seek(SeekFrom.Current(Int64.Min))
        throw IllegalStateException("minimum relative seek was accepted")
    } catch (_: IllegalArgumentException) {}
    require(seekWriter.position == 5, "rejected relative seek changed the logical position")
    seekWriter.close()
    expectIO(IOErrorKind.Closed, 0, { => seekWriter.position; () })


    let seekPastEndTarget = MemoryStream.fromBytes(ByteView("abc"))
    let seekPastEndWriter = BufferedWriter(seekPastEndTarget, capacity: 4)
    require(seekPastEndWriter.seek(SeekFrom.Begin(10)) == 10 &&
        seekPastEndWriter.position == 10 && seekPastEndWriter.length == 3,
        "empty pending bytes changed the lower length after a seek past end")

    let rangeTarget = MemoryStream.fromBytes(ByteView("abc"))
    let rangeWriter = BufferedWriter(rangeTarget, capacity: 4)
    rangeWriter.seek(SeekFrom.Begin(Int64.Max - 2))
    require(rangeWriter.write(ByteView("xy")) == 2 &&
        rangeWriter.position == Int64.Max && rangeWriter.length == Int64.Max,
        "seekable writes did not account for the remaining logical position range")
    expectIO(IOErrorKind.LimitExceeded, 0, { => rangeWriter.writeByte(0x7a); () })
    expectIO(IOErrorKind.LimitExceeded, 0, { => rangeWriter.write(ByteView("z")); () })
    require(rangeWriter.bufferedBytes == 2 && rangeWriter.position == Int64.Max &&
        rangeTarget.position == Int64.Max - 2 && rangeTarget.length == 3,
        "overflowing writes changed pending bytes or the lower endpoint")


    let borrowed = BufferedWriterCountingSink()
    let borrowedWriter = BufferedWriter(borrowed, capacity: 2)
    borrowedWriter.write(ByteView("a"))
    borrowedWriter.close()
    borrowedWriter.close()
    require(borrowed.closes == 0 && borrowed.flushes == 1 && borrowedWriter.isClosed() &&
        borrowedWriter.bufferedBytes == 0,
        "default close did not flush and preserve the lower resource")
    expectIO(IOErrorKind.Closed, 0, { => borrowedWriter.write(ByteView("b")); () })
    expectIO(IOErrorKind.Closed, 0, { => borrowedWriter.flush() })

    let owned = BufferedWriterCountingSink()
    let ownedWriter = BufferedWriter(owned, capacity: 2, leaveOpen: false)
    ownedWriter.write(ByteView("c"))
    ownedWriter.close()
    ownedWriter.close()
    require(owned.closes == 1 && owned.flushes == 1 && owned.isClosed(),
        "owned lower resource was not flushed and closed exactly once")

    let failedClose = BufferedWriterCloseFailureSink()
    let failedCloseWriter = BufferedWriter(failedClose, capacity: 2, leaveOpen: false)
    failedCloseWriter.write(ByteView("q"))
    try {
        failedCloseWriter.close()
        throw IllegalStateException("two I/O close failures were hidden")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.Other && e.transferred == 0,
            "close aggregation changed its first failure or top-level progress")
        let causes = e.causes
        require(causes.size == 2, "close aggregation did not retain both I/O failures")
        match (causes[0] as IOException) {
            case Some(first) => require(first.transferred == 1 && first.causes.size == 1,
                "flush progress or its cause was lost")
            case None => throw IllegalStateException("flush cause is not an IOException")
        }
        match (causes[1] as IOException) {
            case Some(second) => require(second.kind == IOErrorKind.BrokenPipe, "close cause order changed")
            case None => throw IllegalStateException("close cause is not an IOException")
        }
    }
    require(failedCloseWriter.isClosed() && failedCloseWriter.bufferedBytes == 0 &&
        failedClose.closes == 1,
        "failed close did not retire pending state and the owned resource")

    let singleFlushFailure = BufferedWriterCloseFailureSink()
    let singleFlushWriter = BufferedWriter(singleFlushFailure, capacity: 2)
    singleFlushWriter.write(ByteView("x"))
    try {
        singleFlushWriter.close()
        throw IllegalStateException("single flush failure was hidden")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.Other && e.transferred == 0 && e.causes.size == 1,
            "single flush failure was not normalized to a close result")
        match (e.causes[0] as IOException) {
            case Some(cause) => require(cause.transferred == 1 && cause.causes.size == 1,
                "single flush failure lost wrapper progress or lower cause")
            case None => throw IllegalStateException("single flush cause is not an IOException")
        }
    }
    require(singleFlushWriter.isClosed() && singleFlushFailure.closes == 0,
        "borrowed target was closed after a flush failure")

    let releaseOnly = BufferedWriterReleaseFailureSink()
    let releaseOnlyWriter = BufferedWriter(releaseOnly, capacity: 3, leaveOpen: false)
    releaseOnlyWriter.write(ByteView("ab"))
    try {
        releaseOnlyWriter.close()
        throw IllegalStateException("single lower-close failure was hidden")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.BrokenPipe && e.transferred == 0 && e.causes.size == 1,
            "single lower-close failure was not normalized to a close result")
        match (e.causes[0] as IOException) {
            case Some(cause) => require(cause.kind == IOErrorKind.BrokenPipe && cause.transferred == 2,
                "lower-close cause progress was lost")
            case None => throw IllegalStateException("lower-close cause is not an IOException")
        }
    }
    require(releaseOnlyWriter.isClosed() && releaseOnlyWriter.bufferedBytes == 0 &&
        releaseOnly.closes == 1,
        "lower-close failure did not release the wrapper and target")

    let invalidSink = BufferedWriterCountingSink()
    try {
        BufferedWriter(invalidSink, capacity: 0)
        throw IllegalStateException("zero capacity was accepted")
    } catch (_: IllegalArgumentException) {}
    require(invalidSink.writes == 0, "invalid construction touched the lower writer")
}

func requireBytes(actual: Array<Byte>, expected: ByteView, message: String): Unit {
    require(actual.size == expected.size, message)
    for (i in 0..expected.size) { require(actual[i] == expected[i], message) }
}
