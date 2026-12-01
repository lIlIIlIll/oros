package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.time.{Clock, SystemClock}
import std.collection.ArrayList

/*
 * P1-04 buffered wrappers, consumer side: the two-model cache state machine,
 * the deadline that must be decided before a cache hit, deferred ordinary
 * prefetch errors versus a stop that won the prefetch, positional metadata, and
 * a nested close that must not re-enable drain at the inner layer.
 */
func asyncBuffers(): Unit {
    spawnScoped {
        asyncBufferCacheHitUnderManualClock()
        asyncBufferWriterMetadata()
        directBufferDeferredError()
        directBufferedSeekKeepsCommittedChildResult()
        directBufferStopWinningPrefetch()
        directBufferDirectPathKeepsPrefix()
        directBufferWriterShutdown()
        directCloseRetriesFailedSeekFlush()
        nestedWriterCloseKeepsNoDrain()
        nestedWriterHealthyClose()
    }.await()
}

/*
 * A lower reader whose first fill copies `prefix` and then fails; every later
 * fill reports EOF, which is what lets a test tell a deferred failure that was
 * reported once from one that keeps re-failing.
 */
class FakeDirectSource <: DirectReader {
    private let prefix: Array<Byte>
    private let kind: Int32
    private let transferred: Int64
    private var calls: Int64 = 0

    init(prefix: Array<Byte>, kind!: Int32 = 0, transferred!: Int64 = 0) {
        this.prefix = prefix
        this.kind = kind
        this.transferred = transferred
    }

    public prop clock: Clock { get() { SystemClock() } }
    prop readCalls: Int64 { get() { calls } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        calls++
        if (calls > 1 || destination.size == 0) { return 0 }
        let count = if (destination.size < prefix.size) { destination.size } else { prefix.size }
        ByteView(prefix).slice(0, count).copyTo(destination)
        if (kind != 0) { throw IOException(kind, transferred) }
        count
    }
}

/* Records accepted bytes and explicit flushes; owns no resource of its own. */
class RecordingSink <: DirectWriter & DirectFlusher {
    private let accepted = ArrayList<Byte>()
    var flushes: Int64 = 0

    public prop clock: Clock { get() { SystemClock() } }

    public prop text: String {
        get() { String.fromUtf8(accepted.toArray()) }
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        for (index in 0..source.size) { accepted.add(source[index]) }
        source.size
    }

    public func flush(options!: IOOptions = IOOptions()): Unit { flushes++ }
}

private class FailingSeekFlusher <: DirectWriter & DirectFlusher & DirectSeekable {
    let raw = DirectMemoryStream()
    private let staged: DirectBufferedWriter<DirectMemoryStream>
    var flushes: Int64 = 0
    var seeks: Int64 = 0

    init() { staged = DirectBufferedWriter(raw, capacity: 8) }

    public prop clock: Clock { get() { raw.clock } }
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        staged.write(source, options: options)
    }
    public func flush(options!: IOOptions = IOOptions()): Unit {
        flushes++
        if (flushes == 1) { throw IOException(IOErrorKind.Other, 0) }
        staged.flush(options: options)
    }
    public func position(options!: IOOptions = IOOptions()): Int64 { staged.position(options: options) }
    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Int64 {
        seeks++
        staged.seek(from, options: options)
    }
}

private func directCloseRetriesFailedSeekFlush(): Unit {
    let lower = FailingSeekFlusher()
    let writer = DirectBufferedWriter(lower, capacity: 4)
    try {
        require(writer.write(ByteView("x")) == 1, "writer did not accept the test byte")
        expectIO(IOErrorKind.Other, 0, { => writer.seek(SeekFrom.Begin(6)); () })
        require(writer.bufferedBytes == 0 && lower.raw.length() == 0 && lower.seeks == 0 && lower.flushes == 1,
            "failed seek did not leave its submitted prefix at the borrowed layer")
        writer.close()
        require(String.fromUtf8(lower.raw.toArray()) == "x" && lower.flushes == 2,
            "close did not retry the borrowed layer's failed flush")
    } finally { writer.abort() }
}

private class CancelAfterSeekReader <: DirectReader & DirectSeekable {
    private let raw = DirectBytesReader(ByteView("abcdef"))
    let stop = CancellationSource()
    public prop clock: Clock { get() { raw.clock } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        raw.read(destination, options: options)
    }
    public func position(options!: IOOptions = IOOptions()): Int64 { raw.position(options: options) }
    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Int64 {
        let result = raw.seek(from, options: options)
        stop.cancel()
        result
    }
}

private func directBufferedSeekKeepsCommittedChildResult(): Unit {
    let lower = CancelAfterSeekReader()
    let reader = DirectBufferedReader(lower, capacity: 2)
    try {
        require(String.fromUtf8(reader.peek().toArray()) == "ab" && reader.position() == 0,
            "fixture did not prefetch without advancing the logical cursor")
        let position = reader.seek(SeekFrom.Begin(4), options: IOOptions(token: lower.stop.token))
        require(position == 4 && lower.stop.token.isCancellationRequested,
            "a late stop replaced the delegated seek's committed result")
        require(reader.readByte().getOrThrow() == 0x65 && reader.position() == 5,
            "a successful delegated seek did not invalidate the old prefetch")
    } finally { reader.abort() }
}

/*
 * Async: the clock moves past the deadline after the cache filled, so the stop
 * is decided while cached bytes are available. §5.1 puts the slot and the stop
 * check before any cache access, so the call reports TimedOut(0) and the cache
 * keeps its bytes; a late stop cannot then undo the committed delivery.
 */
private func asyncBufferCacheHitUnderManualClock(): Unit {
    let clock = ManualClock()
    let (reader, writer) = pipeAsync(8, clock: clock)
    let buffered = AsyncBufferedReader(reader, capacity: 4)
    try {
        writer.write(ByteView([0x61, 0x62, 0x63, 0x64, 0x65, 0x66])).await()
        let view = buffered.peek().await()
        require(String.fromUtf8(view.toArray()) == "abcd" && buffered.bufferedBytes == 4,
            "peek did not fill exactly one batch")

        clock.advance()
        let expired = IOOptions(deadline: Some(clock.now() - Duration.second))
        expectIO(IOErrorKind.TimedOut, 0, { =>
            buffered.read(Array<Byte>(4, repeat: 0), options: expired).await()
            ()
        })
        require(buffered.bufferedBytes == 4, "a stop decided before the cache hit consumed cached bytes")

        let destination = Array<Byte>(4, repeat: 0)
        let hit = buffered.read(destination)
        require(hit.await() == 4 && String.fromUtf8(destination) == "abcd",
            "the cache hit did not deliver exactly the buffered prefix")
        hit.requestCancel()
        require(hit.await() == 4 && hit.await() == 4,
            "a late stop changed an already committed cache delivery")
        require(buffered.bufferedBytes == 0, "cache delivery did not retire the consumed prefix")

        let tail = Array<Byte>(4, repeat: 0)
        let suffix = buffered.read(tail).await()
        require(suffix == 2, "the large read did not deliver the remaining source suffix")
        require(tail[0] == 0x65 && tail[1] == 0x66 && buffered.bufferedBytes == 0,
            "the large read delivered the wrong prefix or populated the cache")
        println("[buffers] async clock cache-hit expired=TimedOut(0) kept=4 delivered=abcd+ef")
    } finally {
        buffered.close().await()
        reader.close().await()
        writer.close().await()
    }
}

/* Writer metadata: position is the lower cursor plus pending; length never flushes. */
private func asyncBufferWriterMetadata(): Unit {
    let stream = AsyncMemoryStream(capacity: 16)
    let writer = AsyncBufferedWriter(stream, capacity: 4)
    try {
        require(writer.write(ByteView([0x61, 0x62, 0x63])).await() == 3, "the short write did not buffer")
        require(writer.bufferedBytes == 3 && writer.position().await() == 3,
            "position did not add pending to the lower cursor")
        require(writer.length().await() == 3, "length with pending did not report the logical end")
        require(stream.position().await() == 0, "a metadata query flushed pending bytes")
        require(writer.seek(SeekFrom.Begin(10)).await() == 10 && writer.bufferedBytes == 0,
            "seek did not submit pending before positioning")
        require(writer.length().await() == 3 && stream.position().await() == 10,
            "seek beyond the end invented a length or lost the cursor")
        require(writer.write(ByteView("z")).await() == 1 && writer.bufferedBytes == 1,
            "the first small write after seek could not reuse the buffer")
        writer.flush().await()
        require(stream.toArray()[10] == 0x7a, "write after seek did not reach the new position")
        println("[buffers] async writer pending=3 position=3 seek=10 length=3")
    } finally {
        writer.close().await()
    }
}

/* An ordinary prefetch failure keeps its data and is reported exactly once. */
private func directBufferDeferredError() {
    let source = FakeDirectSource([0x61, 0x62], kind: IOErrorKind.Other, transferred: 2)
    let reader = DirectBufferedReader(source, capacity: 4)
    try {
        let view = reader.peek()
        let exposed = String.fromUtf8(view.toArray())
        require(view.size == 2 && exposed == "ab",
            "an ordinary prefetch failure discarded the bytes it obtained")
        require(reader.read(Array<Byte>(0, repeat: 0)) == 0 && reader.bufferedBytes == 2,
            "an empty read reported or cleared the deferred failure")
        reader.consume(0)
        let first = reader.readByte().getOrThrow()
        let second = reader.readByte().getOrThrow()
        require(first == 0x61 && second == 0x62 && reader.bufferedBytes == 0,
            "the deferred failure prevented delivering the cached prefix")
        let stopped = CancellationSource()
        stopped.cancel()
        expectIO(IOErrorKind.Cancelled, 0, { => reader.readByte(options: IOOptions(token: stopped.token)); () })
        require(source.readCalls == 1, "a winning stop probed the source before reporting")
        try {
            reader.read(Array<Byte>(1, repeat: 0))
            throw IllegalStateException("the deferred failure was never reported")
        } catch (error: IOException) {
            require(error.kind == IOErrorKind.Other && error.transferred == 0,
                "the deferred failure reported the prefetch count as its own progress")
            let causes = error.causes
            require(causes.size == 1, "the deferred failure lost its original cause")
            match (causes[0] as IOException) {
                case Some(cause) => require(cause.transferred == 2 && cause.kind == IOErrorKind.Other,
                    "the deferred cause changed its original progress")
                case None => throw IllegalStateException("the deferred cause is not an IOException")
            }
        }
        require(reader.readByte().isNone(), "the deferred failure was reported more than once")
        println("[buffers] direct deferred delivered=ab reported=Other(0) once")
    } finally {
        reader.close()
    }
}

/* A stop that wins the fill reports now, sets no failure, and keeps the bytes. */
private func directBufferStopWinningPrefetch() {
    let source = FakeDirectSource([0x61, 0x62], kind: IOErrorKind.Cancelled, transferred: 2)
    let reader = DirectBufferedReader(source, capacity: 4)
    try {
        expectIO(IOErrorKind.Cancelled, 0, { => reader.peek(); () })
        require(reader.bufferedBytes == 2, "a stop winning the fill discarded the bytes it obtained")
        let destination = Array<Byte>(2, repeat: 0)
        let delivered = reader.read(destination)
        require(delivered == 2 && destination[0] == 0x61 && destination[1] == 0x62,
            "a later healthy call did not deliver the prefix a stop left cached")
        require(reader.readByte().isNone(), "the stop left a deferred failure behind")
        println("[buffers] direct stop-prefetch reported=Cancelled(0) cached=2 next=ab")
    } finally {
        reader.close()
    }
}

/*
 * Cache empty, no deferred failure, destination >= capacity: the lower result
 * stands as this call's own progress, and nothing enters the cache.
 */
private func directBufferDirectPathKeepsPrefix() {
    let source = FakeDirectSource([0x61, 0x62], kind: IOErrorKind.Other, transferred: 2)
    let reader = DirectBufferedReader(source, capacity: 2)
    try {
        let destination = Array<Byte>(2, repeat: 0)
        expectIO(IOErrorKind.Other, 2, { => reader.read(destination); () })
        require(destination[0] == 0x61 && destination[1] == 0x62 && reader.bufferedBytes == 0,
            "the large read did not keep the prefix the lower layer reported")
        println("[buffers] direct path prefix=ab transferred=2 cached=0")
    } finally {
        reader.close()
    }
}

/* Conditional WriteShutdown: submit pending, end the direction, refuse writes. */
private func directBufferWriterShutdown() {
    let (reader, writer) = pipeDirect(8)
    let buffered = DirectBufferedWriter(writer, capacity: 4)
    try {
        require(buffered.write(ByteView([0x61, 0x62])) == 2 && buffered.bufferedBytes == 2,
            "the pipe write did not buffer")
        buffered.shutdownWrite()
        require(buffered.bufferedBytes == 0, "shutdownWrite kept pending bytes")
        require(!buffered.isClosed(), "ending the write direction closed the resource")
        expectIO(IOErrorKind.Closed, 0, { => buffered.write(ByteView([0x63])); () })
        expectIO(IOErrorKind.Closed, 0, { => buffered.write(ByteView.empty); () })
        buffered.shutdownWrite()
        buffered.flush()
        let destination = Array<Byte>(4, repeat: 0)
        let delivered = reader.read(destination)
        require(delivered == 2 && destination[0] == 0x61 && destination[1] == 0x62,
            "the reader did not observe the submitted prefix")
        require(reader.read(destination) == 0, "the half-closed pipe did not report EOF to the reader")
        println("[buffers] direct half-close pending=0 eof=true write=Closed(0)")
    } finally {
        buffered.close()
        reader.close()
        writer.close()
    }
}

/* A stop on the outer close must not re-enable drain at the owned inner layer. */
private func nestedWriterCloseKeepsNoDrain() {
    let sink = RecordingSink()
    let inner = DirectBufferedWriter(sink, capacity: 8)
    require(inner.write(ByteView("q")) == 1 && inner.bufferedBytes == 1,
        "fixture did not leave an independent pending byte in the child")
    let outer = DirectBufferedWriter(inner, capacity: 8, leaveOpen: false)
    var blocked = false
    try {
        require(outer.write(ByteView([0x61, 0x62, 0x63])) == 3 && outer.bufferedBytes == 3,
            "the outer layer did not buffer the small write")
        require(inner.bufferedBytes == 1 && sink.text.isEmpty(),
            "a buffered small write reached a lower layer")

        let source = CancellationSource()
        source.cancel()
        expectIO(IOErrorKind.Cancelled, 0, { => outer.close(options: IOOptions(token: source.token)); () })
        require(outer.isClosed() && inner.isClosed(), "a stopped close left a layer open")
        require(outer.bufferedBytes == 0 && inner.bufferedBytes == 0, "a stopped close kept pending bytes")
        require(sink.text.isEmpty() && sink.flushes == 0,
            "a stopped close re-enabled drain or flush at the inner owned layer")
        blocked = true
    } finally {
        if (!outer.isClosed()) { outer.close() }
        if (!inner.isClosed()) { inner.close() }
    }
    require(blocked, "the nested no-drain case did not finish")
    println("[buffers] nested no-drain bytes=0 flushes=0 closed=2")
}

/* The same nesting submits once per layer when the close may drain. */
private func nestedWriterHealthyClose() {
    let sink = RecordingSink()
    let inner = DirectBufferedWriter(sink, capacity: 8)
    let outer = DirectBufferedWriter(inner, capacity: 8, leaveOpen: false)
    require(outer.write(ByteView([0x64, 0x65])) == 2, "the outer layer did not buffer the write")
    outer.close()
    require(sink.text == "de", "a healthy nested close did not submit the pending bytes exactly once")
    require(outer.isClosed() && inner.isClosed() && outer.bufferedBytes == 0 && inner.bufferedBytes == 0,
        "a healthy nested close left a layer open or with pending bytes")
    require(sink.flushes == 1, "each draining layer propagated an extra lower flush")
    println("[buffers] nested drain sink=de flushes=${sink.flushes} closed=2")

    let passThrough = RecordingSink()
    let borrowed = DirectBufferedWriter(passThrough, capacity: 8)
    let direct = DirectBufferedWriter(borrowed, capacity: 1)
    try {
        require(direct.write(ByteView("n")) == 1 && direct.bufferedBytes == 0 && borrowed.bufferedBytes == 1,
            "outer large write did not leave accepted bytes only in the borrowed child")
        direct.close()
        require(!borrowed.isClosed() && passThrough.text == "n" && passThrough.flushes == 1,
            "own close did not drain delegated data or wrongly closed a borrowed writer")
    } finally { direct.abort(); borrowed.abort() }
}
