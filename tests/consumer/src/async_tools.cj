package oros_consumer

import oros.bytes.{ByteBuffer, ByteView}
import std.collection.ArrayList
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.time.*

/*
 * §4 whole-transfer tools and §6.6 chain/limited readers.
 *
 * The scripted Direct fixtures exercise exact-count and representation paths
 * that no real endpoint can produce (a writer that accepts nothing, a reader
 * that over-reports). The async paths stay on real endpoints — memory readers
 * and fixed-capacity pipes — so their stop and progress evidence comes from
 * actual child requests rather than from a test double.
 */

private class CountingAsyncReader <: AsyncReader {
    private let inner: AsyncReader
    private let afterRead: (Operation<Int64>) -> Unit
    private let fixtureClock: Clock
    var calls: Int64 = 0
    var lastRequest: Int64 = -1
    var requestedTotal: Int64 = 0

    init(inner: AsyncReader, afterRead!: (Operation<Int64>) -> Unit = { _ => () },
        clockOverride!: Option<Clock> = None) {
        this.inner = inner
        this.afterRead = afterRead
        this.fixtureClock = clockOverride.getOrDefault({ => inner.clock })
    }

    public prop clock: Clock { get() { fixtureClock } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        calls++
        lastRequest = destination.size
        requestedTotal += destination.size
        let child = inner.read(destination, options: options)
        afterRead(child)
        child
    }
}

private class CountingDirectReader <: DirectReader {
    private let inner: DirectReader
    var calls: Int64 = 0
    var lastRequest: Int64 = -1
    var requestedTotal: Int64 = 0

    init(inner: DirectReader) { this.inner = inner }

    public prop clock: Clock { get() { inner.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        calls++
        lastRequest = destination.size
        requestedTotal += destination.size
        return inner.read(destination, options: options)
    }
}

/* Signals only after the delegated child request is genuinely in flight. */
private class BlockedAsyncReader <: AsyncReader {
    private let inner: AsyncReader
    private let stopAt: Int64
    private var calls: Int64 = 0
    let reached = Latch()

    init(inner: AsyncReader, stopAt: Int64) {
        this.inner = inner
        this.stopAt = stopAt
    }

    public prop clock: Clock { get() { inner.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        calls++
        let op = inner.read(destination, options: options)
        if (calls == stopAt) {
            require(!op.isCompleted, "child read was not blocked at the stop barrier")
            reached.open()
        }
        return op
    }
}

private class BlockedAsyncWriter <: AsyncWriter {
    private let inner: AsyncWriter
    private let stopAt: Int64
    var calls: Int64 = 0
    let reached = Latch()

    init(inner: AsyncWriter, stopAt: Int64) {
        this.inner = inner
        this.stopAt = stopAt
    }

    public prop clock: Clock { get() { inner.clock } }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        calls++
        let op = inner.write(source, options: options)
        if (calls == stopAt) {
            require(!op.isCompleted, "child write was not blocked at the stop barrier")
            reached.open()
        }
        return op
    }
}

/* Direct call blocks inline, so the signal precedes the delegated child call. */
private class BlockedDirectReader <: DirectReader {
    private let inner: DirectReader
    private let stopAt: Int64
    private var calls: Int64 = 0
    let reached = Latch()

    init(inner: DirectReader, stopAt: Int64) {
        this.inner = inner
        this.stopAt = stopAt
    }

    public prop clock: Clock { get() { inner.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        calls++
        if (calls == stopAt) { reached.open() }
        return inner.read(destination, options: options)
    }
}

private class BlockedDirectWriter <: DirectWriter {
    private let inner: DirectWriter
    private let stopAt: Int64
    private var calls: Int64 = 0
    let reached = Latch()

    init(inner: DirectWriter, stopAt: Int64) {
        this.inner = inner
        this.stopAt = stopAt
    }

    public prop clock: Clock { get() { inner.clock } }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        calls++
        if (calls == stopAt) { reached.open() }
        return inner.write(source, options: options)
    }
}

private class ToolReadStep {
    let deliver: Int64
    let kind: ?IOErrorKind

    init(deliver: Int64, kind!: ?IOErrorKind = None) {
        this.deliver = deliver
        this.kind = kind
    }
}

private class ToolWriteStep {
    let accept: Int64
    let kind: ?IOErrorKind

    init(accept: Int64, kind!: ?IOErrorKind = None) {
        this.accept = accept
        this.kind = kind
    }
}

private class ScriptedDirectReader <: DirectReader {
    private let data: Array<Byte>
    private let steps: Array<ToolReadStep>
    private let clockValue: Clock
    private var cursor: Int64 = 0
    private var index: Int64 = 0
    var calls: Int64 = 0
    let requests = ArrayList<Int64>()

    init(data: Array<Byte>, steps: Array<ToolReadStep>, clock: Clock) {
        this.data = data
        this.steps = steps
        this.clockValue = clock
    }

    public prop clock: Clock { get() { clockValue } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        calls++
        requests.add(destination.size)
        if (destination.size == 0 || index >= steps.size) { return 0 }
        let step = steps[index]
        index++
        var count = if (step.deliver < destination.size) { step.deliver } else { destination.size }
        let left = data.size - cursor
        if (count > left) { count = left }
        for (offset in 0..count) { destination[offset] = data[cursor + offset] }
        cursor += count
        if (let Some(failure) <- step.kind) { throw IOException(failure, "scripted read failure", transferred: count) }
        return count
    }
}

private class ScriptedDirectSink <: DirectWriter {
    private let steps: Array<ToolWriteStep>
    private let clockValue: Clock
    private var index: Int64 = 0
    var calls: Int64 = 0
    let stored = ByteBuffer()

    init(steps: Array<ToolWriteStep>, clock: Clock) {
        this.steps = steps
        this.clockValue = clock
    }

    public prop clock: Clock { get() { clockValue } }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        calls++
        var accept = source.size
        var kind: ?IOErrorKind = None
        if (index < steps.size) {
            accept = steps[index].accept
            kind = steps[index].kind
            index++
        }
        let count = if (accept < source.size) { accept } else { source.size }
        stored.append(source.slice(0, count))
        if (let Some(failure) <- kind) { throw IOException(failure, "scripted write failure", transferred: count) }
        return count
    }
}

private class OverreportingDirectReader <: DirectReader {
    private let clockValue: Clock
    init(clock: Clock) { clockValue = clock }
    public prop clock: Clock { get() { clockValue } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        return destination.size + 1
    }
}

private class OverreportingDirectWriter <: DirectWriter {
    private let clockValue: Clock
    init(clock: Clock) { clockValue = clock }
    public prop clock: Clock { get() { clockValue } }
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 { return source.size + 1 }
}

private func pendingText(view: ByteView): String { String.fromUtf8(view.toArray()) }

private func expectCopy(kind: IOErrorKind, readBytes: Int64, writtenBytes: Int64, pending: String,
    body: () -> Unit): Unit {
    try {
        body()
    } catch (error: CopyException) {
        require(error.kind == kind, "copy latched ${error.kind} instead of ${kind}")
        require(error.readBytes == readBytes, "copy read ${error.readBytes} instead of ${readBytes}")
        require(error.writtenBytes == writtenBytes,
            "copy wrote ${error.writtenBytes} instead of ${writtenBytes}")
        require(error.transferred == writtenBytes, "copy transferred did not equal writtenBytes")
        require(pendingText(error.pending) == pending,
            "copy pending was '${pendingText(error.pending)}' instead of '${pending}'")
        return
    }
    throw IllegalStateException("Expected CopyException of kind ${kind}")
}

/* Ordinary success paths in both models, on the same inputs. */
private func toolParity(): Unit {
    let asyncSource = AsyncBytesReader(ByteView("abc"))
    let asyncTarget = AsyncMemoryStream()
    let directSource = DirectBytesReader(ByteView("abc"))
    let directTarget = DirectMemoryStream()
    require(copyAsync(asyncSource, asyncTarget).await() == 3 && copyDirect(directSource, directTarget) == 3,
        "copy did not report the transferred length")
    require(String.fromUtf8(asyncTarget.toArray()) == "abc" &&
        String.fromUtf8(directTarget.toArray()) == "abc", "copy lost bytes")

    let asyncExact = Array<Byte>(3, repeat: 0)
    let directExact = Array<Byte>(3, repeat: 0)
    readExactAsync(AsyncBytesReader(ByteView("xyz")), asyncExact).await()
    readExactDirect(DirectBytesReader(ByteView("xyz")), directExact)
    require(String.fromUtf8(asyncExact) == "xyz" && String.fromUtf8(directExact) == "xyz",
        "readExact parity")

    let asyncAll = AsyncMemoryStream()
    let directAll = DirectMemoryStream()
    writeAllAsync(asyncAll, ByteView("12345")).await()
    writeAllDirect(directAll, ByteView("12345"))
    require(String.fromUtf8(asyncAll.toArray()) == "12345" &&
        String.fromUtf8(directAll.toArray()) == "12345", "writeAll parity")

    require(String.fromUtf8(readToEndAsync(AsyncBytesReader(ByteView("abcdef")), 10).await()) == "abcdef" &&
        String.fromUtf8(readToEndDirect(DirectBytesReader(ByteView("abcdef")), 10)) == "abcdef",
        "readToEnd parity")
    eprintln("[tools] parity copy/exact/all/end ok")
}

/* Copy leaves both ends open and does not flush on its own. */
private func toolCopyKeepsEnds(): Unit {
    let (reader, writer) = pipeAsync(8)
    try {
        require(copyAsync(AsyncBytesReader(ByteView("abcd")), writer).await() == 4, "pipe copy count")
        require(!writer.isClosed(), "copy closed the target")
        writer.write(ByteView("e")).await()
        let destination = Array<Byte>(5, repeat: 0)
        require(reader.read(destination).await() == 5 && String.fromUtf8(destination) == "abcde",
            "copy did not fully commit each batch before the target was reused")
    } finally {
        reader.abort().await()
        writer.abort().await()
    }
}

/* Exact-count rules that real endpoints cannot produce, via scripted Direct. */
private func toolExactCounts(): Unit {
    let clock = SystemClock()
    let shortSource = ScriptedDirectReader([0x61, 0x62, 0x63],
        [ToolReadStep(3), ToolReadStep(0)], clock)
    let destination = Array<Byte>(5, repeat: 0x58)
    expectIO(IOErrorKind.UnexpectedEof, 3, { => readExactDirect(shortSource, destination); () })
    require(String.fromUtf8(destination.slice(0, 3)) == "abc" && destination[3] == 0x58,
        "readExact lost the real prefix before its EOF")

    let failingSource = ScriptedDirectReader([0x61, 0x62, 0x63],
        [ToolReadStep(2), ToolReadStep(1, kind: IOErrorKind.Other)], clock)
    let prefix = Array<Byte>(3, repeat: 0x58)
    expectIO(IOErrorKind.Other, 3, { => readExactDirect(failingSource, prefix); () })
    require(String.fromUtf8(prefix) == "abc", "readExact did not add the failing read's prefix exactly once")

    let zeroSink = ScriptedDirectSink([ToolWriteStep(2), ToolWriteStep(0)], clock)
    expectIO(IOErrorKind.WriteZero, 2, { => writeAllDirect(zeroSink, ByteView("abcde")); () })
    require(String.fromUtf8(zeroSink.stored.toArray()) == "ab", "writeAll lost the accepted prefix")

    let busyReader = ScriptedDirectReader(Array<Byte>(), [ToolReadStep(0, kind: IOErrorKind.Busy)], clock)
    expectIO(IOErrorKind.Busy, 0, { => readToEndDirect(busyReader, 4); () })

    let busySink = ScriptedDirectSink([ToolWriteStep(0, kind: IOErrorKind.Busy)], clock)
    expectIO(IOErrorKind.Busy, 0, { => writeAllDirect(busySink, ByteView("a")); () })

    var rejected = false
    try { readExactDirect(OverreportingDirectReader(clock), Array<Byte>(1, repeat: 0)) }
    catch (_: IllegalStateException) { rejected = true }
    require(rejected, "an over-reporting reader count was accepted")
    rejected = false
    try { writeAllDirect(OverreportingDirectWriter(clock), ByteView([0x61])) }
    catch (_: IllegalStateException) { rejected = true }
    require(rejected, "an over-reporting writer count was accepted")
    eprintln("[tools] exact counts: eof=3 other=3 writezero=2 busy=0 misreport=rejected")
}

/* readToEnd limit and probe rules on a real memory source. */
private func toolReadToEndLimits(): Unit {
    let source = AsyncBytesReader(ByteView("abcde"))
    var rejected = false
    try { readToEndAsync(source, -1) } catch (_: IllegalArgumentException) { rejected = true }
    require(rejected, "negative readToEnd limit was accepted")

    let direct = DirectBytesReader(ByteView("abcde"))
    expectIO(IOErrorKind.LimitExceeded, 4, { => readToEndDirect(direct, 3); () })
    require(direct.readByte().getOrThrow() == 0x65,
        "the probe byte was not consumed exactly once past the limit")

    expectIO(IOErrorKind.LimitExceeded, 1, { => readToEndDirect(DirectBytesReader(ByteView("a")), 0); () })
    require(readToEndDirect(DirectBytesReader(ByteView.empty), 0).size == 0,
        "a zero limit failed on an empty source instead of probing once")

    let consumed = AsyncBytesReader(ByteView("abcde"))
    expectIO(IOErrorKind.LimitExceeded, 4, { => readToEndAsync(consumed, 3).await(); () })
    require(consumed.readByte().await().getOrThrow() == 0x65,
        "the async probe byte was not consumed exactly once")
    eprintln("[tools] readToEnd: limit=4 probe-consumed empty=ok zero=ok")
}

/* remaining is two metadata queries, never a seek round trip. */
private func toolRemaining(): Unit {
    let async = AsyncBytesReader(ByteView("abcd"))
    async.read(Array<Byte>(2, repeat: 0)).await()
    require(remainingAsync(async).await() == 2 && async.position().await() == 2,
        "async remaining sought or used the wrong base")
    let direct = DirectMemoryStream.fromBytes(ByteView("abcd"))
    direct.seek(SeekFrom.Begin(9))
    require(remainingDirect(direct) == 0 && direct.position() == 9,
        "remaining did not clamp a position past the length without seeking")
    let directReader = DirectBytesReader(ByteView("abcd"))
    directReader.read(Array<Byte>(1, repeat: 0))
    require(remainingDirect(directReader) == 3 && directReader.position() == 1,
        "direct remaining did not subtract position from length")
    eprintln("[tools] remaining: async=2 direct=3 clamped=0")
}

/* Canonical copy failures, including the caller-owned pending copy. */
private func toolCopyFailures(): Unit {
    let clock = SystemClock()
    let sourceData: Array<Byte> = [0x61, 0x62, 0x63, 0x64, 0x65]
    let targetSink = ScriptedDirectSink([ToolWriteStep(2), ToolWriteStep(0, kind: IOErrorKind.Cancelled)],
        clock)
    let work = Array<Byte>(8, repeat: 0)
    expectCopy(IOErrorKind.Cancelled, 5, 2, "cde", { =>
        copyDirect(ScriptedDirectReader(sourceData, [ToolReadStep(5), ToolReadStep(0)], clock), targetSink,
            buffer: work)
        ()
    })
    work[2] = 0x21
    work[3] = 0x21
    require(targetSink.calls == 2 && String.fromUtf8(targetSink.stored.toArray()) == "ab",
        "copy retried or rewrote bytes the target already accepted")

    /* A failing source read keeps its prefix as pending and writes nothing. */
    let untouchedSink = ScriptedDirectSink([], clock)
    expectCopy(IOErrorKind.Other, 3, 0, "abc", { =>
        copyDirect(ScriptedDirectReader(sourceData, [ToolReadStep(3, kind: IOErrorKind.Other)], clock),
            untouchedSink)
        ()
    })
    require(untouchedSink.calls == 0, "copy wrote a source failure's salvageable prefix")

    /* Busy(0) from the target keeps the whole unaccepted suffix. */
    let busySink = ScriptedDirectSink([ToolWriteStep(2), ToolWriteStep(0, kind: IOErrorKind.Busy)], clock)
    expectCopy(IOErrorKind.Busy, 5, 2, "cde", { =>
        copyDirect(ScriptedDirectReader(sourceData, [ToolReadStep(5), ToolReadStep(0)], clock), busySink)
        ()
    })

    /* Caller-buffer ownership: the failure holds an independent suffix copy. */
    let ownedWork = Array<Byte>(8, repeat: 0)
    var captured: Option<CopyException> = None
    try {
        copyDirect(ScriptedDirectReader(sourceData, [ToolReadStep(5), ToolReadStep(0)], clock),
            ScriptedDirectSink([ToolWriteStep(2), ToolWriteStep(0, kind: IOErrorKind.Cancelled)], clock),
            buffer: ownedWork)
    } catch (error: CopyException) { captured = Some(error) }
    let failure = captured.getOrThrow()
    ownedWork[2] = 0xff
    require(pendingText(failure.pending) == "cde", "caller buffer reuse changed the pending suffix")

    /* Default workspace: the exception holds the tool's own array directly. */
    let defaultFailure = try {
        copyDirect(ScriptedDirectReader(sourceData, [ToolReadStep(5), ToolReadStep(0)], clock),
            ScriptedDirectSink([ToolWriteStep(2), ToolWriteStep(0, kind: IOErrorKind.Other)], clock))
        Option<CopyException>.None
    } catch (error: CopyException) { Some(error) }
    require(pendingText(defaultFailure.getOrThrow().pending) == "cde",
        "default workspace pending lost its suffix")

    var rejected = false
    try {
        copyDirect(DirectBytesReader(ByteView("a")), DirectMemoryStream(), buffer: Array<Byte>())
    } catch (_: IllegalArgumentException) { rejected = true }
    require(rejected, "empty copy buffer was accepted")
    eprintln("[tools] copy failures: cancelled=5/2/3 other=3/0/3 busy=5/2/3 buffer=copied")
}

/* The same copy failure through a real pipe, with default and owned buffers. */
private func toolCopyStopsAsync(): Unit {
    let (reader, writer) = pipeAsync(2)
    let observed = BlockedAsyncWriter(writer, 2)
    let source = AsyncBytesReader(ByteView("abcde"))
    let op = copyAsync(source, observed)
    observed.reached.wait()
    op.requestCancel()
    expectCopy(IOErrorKind.Cancelled, 5, 2, "cde", { => op.await(); () })
    let drained = Array<Byte>(2, repeat: 0)
    require(reader.read(drained).await() == 2 && String.fromUtf8(drained) == "ab",
        "cancel lost the bytes the target already accepted")
    reader.abort().await()
    writer.abort().await()
    eprintln("[tools] copy stop: kind=cancelled read=5 written=2 pending=cde")

    let (ownedReader, ownedWriter) = pipeAsync(2)
    let ownedObserved = BlockedAsyncWriter(ownedWriter, 2)
    let work = Array<Byte>(8, repeat: 0)
    let ownedOp = copyAsync(AsyncBytesReader(ByteView("abcde")), ownedObserved, buffer: work)
    ownedObserved.reached.wait()
    ownedOp.requestCancel()
    var captured: Option<CopyException> = None
    try { ownedOp.await() } catch (error: CopyException) { captured = Some(error) }
    work[2] = 0xff
    require(pendingText(captured.getOrThrow().pending) == "cde",
        "async caller buffer reuse changed the pending suffix")
    ownedReader.abort().await()
    ownedWriter.abort().await()
    eprintln("[tools] copy stop: caller-buffer pending independent=1")
}

private func toolCopyStopsBeforeStartingWriter(): Unit {
    let entered = Latch()
    let proceed = Latch()
    let input = CountingAsyncReader(AsyncBytesReader(ByteView("ab")), afterRead: { child =>
        child.await()
        entered.open()
        proceed.wait()
    })
    let output = BlockedAsyncWriter(AsyncMemoryStream(), 0)
    let copy = copyAsync(input, output)
    try {
        entered.wait()
        copy.requestCancel()
    } finally { proceed.open() }
    expectCopy(IOErrorKind.Cancelled, 2, 0, "ab", { => copy.await(); () })
    require(output.calls == 0, "copy invoked the writer after its own stop won")
}

/* Blocked stops in both models, with exact prefix accounting. */
private func toolBlockedStops(): Unit {
    spawnScoped {
        let (input, output) = pipeAsync(1)
        try {
            output.write(ByteView("a")).await()
            let observed = BlockedAsyncReader(input, 2)
            let destination = Array<Byte>(2, repeat: 0x58)
            let op = readExactAsync(observed, destination)
            observed.reached.wait()
            op.requestCancel()
            expectIO(IOErrorKind.Cancelled, 1, { => op.await(); () })
            require(destination[0] == 0x61 && destination[1] == 0x58,
                "readExact stop changed the delivered prefix or its suffix")
            output.write(ByteView("b")).await()
            require(input.readByte().await().getOrThrow() == 0x62,
                "a stopped readExact left the child read slot held")
        } finally {
            input.abort().await()
            output.abort().await()
        }
    }.await()

    spawnScoped {
        let (reader, writer) = pipeAsync(2)
        let observed = BlockedAsyncWriter(writer, 2)
        try {
            let op = writeAllAsync(observed, ByteView("abcde"))
            observed.reached.wait()
            op.requestCancel()
            expectIO(IOErrorKind.Cancelled, 2, { => op.await(); () })
            require(reader.read(Array<Byte>(2, repeat: 0)).await() == 2,
                "a stopped writeAll lost the committed prefix")
        } finally {
            reader.abort().await()
            writer.abort().await()
        }
    }.await()

    spawnScoped {
        let (input, output) = pipeDirect(1)
        try {
            output.write(ByteView("a"))
            let observed = BlockedDirectReader(input, 2)
            let destination = Array<Byte>(2, repeat: 0x58)
            let task = spawnScoped { readExactDirect(observed, destination) }
            observed.reached.wait()
            task.requestCancel()
            expectIO(IOErrorKind.Cancelled, 1, { => task.await(); () })
            require(destination[0] == 0x61 && destination[1] == 0x58,
                "direct readExact stop changed the delivered prefix")
            output.write(ByteView("b"))
            require(input.readByte().getOrThrow() == 0x62,
                "a stopped direct readExact left the child read slot held")
        } finally {
            input.abort()
            output.abort()
        }
    }.await()

    spawnScoped {
        let (reader, writer) = pipeDirect(2)
        try {
            let observed = BlockedDirectWriter(writer, 2)
            let task = spawnScoped { writeAllDirect(observed, ByteView("abcde")) }
            observed.reached.wait()
            task.requestCancel()
            expectIO(IOErrorKind.Cancelled, 2, { => task.await(); () })
            require(reader.read(Array<Byte>(2, repeat: 0)) == 2,
                "a stopped direct writeAll lost the committed prefix")
        } finally {
            reader.abort()
            writer.abort()
        }
    }.await()
    eprintln("[tools] blocked stops: async/direct read=1 write=2 kind=cancelled")
}

/* Attachment, entry order and clock-domain checks on both wrappers. */
private func toolCombinatorEntry(): Unit {
    let clock = ManualClock()
    let deadline = IOOptions(deadline: Some(clock.now() + Duration.second))

    let chainSource = CountingDirectReader(DirectBytesReader(ByteView("ab")))
    let chainMembers: Array<DirectReader> = [chainSource]
    let chain = DirectChainReader<DirectReader>(chainMembers)
    var chainRejected = false
    try { chain.read(Array<Byte>(1, repeat: 0), options: deadline) }
    catch (_: IllegalArgumentException) { chainRejected = true }
    require(chainRejected && chainSource.calls == 0, "a foreign deadline reached a chain member")

    let limitedSource = CountingDirectReader(DirectBytesReader(ByteView("ab")))
    let limited = DirectLimitedReader<DirectReader>(limitedSource, 2)
    var limitedRejected = false
    try { limited.read(Array<Byte>(1, repeat: 0), options: deadline) }
    catch (_: IllegalArgumentException) { limitedRejected = true }
    require(limitedRejected && limitedSource.calls == 0 && limited.remainingLimit == 2,
        "a foreign deadline changed the limited reader")

    let cancelSource = CancellationSource()
    cancelSource.cancel()
    let cancelled = IOOptions(token: cancelSource.token)
    let zeroSource = CountingDirectReader(DirectBytesReader(ByteView("ab")))
    let zeroLimit = DirectLimitedReader<DirectReader>(zeroSource, 0)
    expectIO(IOErrorKind.Cancelled, 0, { => zeroLimit.read(Array<Byte>(1, repeat: 0), options: cancelled); () })
    require(zeroSource.calls == 0, "a pre-cancelled zero limit probed the source")
    require(zeroLimit.read(Array<Byte>(1, repeat: 0)) == 0 && zeroSource.calls == 0,
        "an exhausted limit read the source")
    /* A healthy exhausted limit is current EOF; an empty request bypasses it. */
    require(zeroLimit.read(Array<Byte>(), options: cancelled) == 0 && zeroSource.calls == 0,
        "an empty request at zero limit observed a stop or touched the source")

    let emptyChain = DirectChainReader<DirectReader>(Array<DirectReader>())
    require(emptyChain.read(Array<Byte>(1, repeat: 0)) == 0, "empty chain did not report EOF")
    let emptyMembers: Array<DirectReader> = [CountingDirectReader(DirectBytesReader(ByteView("ab")))]
    let chainEmpty = DirectChainReader<DirectReader>(emptyMembers)
    require(chainEmpty.read(Array<Byte>()) == 0, "empty request touched a chain member")
    eprintln("[tools] entry: foreign-deadline=0 cancelled-zero=0 empty-chain=0")
}

/* Chain ordering, permanent advance and never revisiting a member. */
private func toolChainBehavior(): Unit {
    let firstStream = DirectMemoryStream.fromBytes(ByteView.empty)
    let first = CountingDirectReader(firstStream)
    let second = CountingDirectReader(DirectBytesReader(ByteView("ok")))
    let tail = CountingDirectReader(DirectBytesReader(ByteView("!")))
    let members: Array<DirectReader> = [first, second, tail]
    let chain = DirectChainReader<DirectReader>(members)
    let destination = Array<Byte>(3, repeat: 0)
    require(chain.read(destination) == 2 && String.fromUtf8(destination.slice(0, 2)) == "ok",
        "chain did not read the first non-empty member")
    require(first.calls == 1 && second.calls == 1 && tail.calls == 0, "chain touched the wrong members")
    firstStream.write(ByteView("late"))
    require(chain.read(destination) == 1 && destination[0] == 0x21,
        "chain revisited a member after its first EOF")
    require(first.calls == 1 && second.calls == 2 && tail.calls == 1,
        "chain did not advance permanently in order")
    require(chain.read(destination) == 0, "exhausted chain did not report EOF")

    let failing = CountingDirectReader(ScriptedDirectReader([0x61],
        [ToolReadStep(1), ToolReadStep(0, kind: IOErrorKind.Other)], SystemClock()))
    let follower = CountingDirectReader(DirectBytesReader(ByteView("z")))
    let failureMembers: Array<DirectReader> = [failing, follower]
    let failureChain = DirectChainReader<DirectReader>(failureMembers)
    let firstByte = Array<Byte>(1, repeat: 0)
    require(failureChain.read(firstByte) == 1 && firstByte[0] == 0x61, "chain prefix")
    expectIO(IOErrorKind.Other, 0, { => failureChain.read(firstByte); () })
    require(follower.calls == 0, "a member failure skipped to the next source")
    eprintln("[tools] chain: order/permanent-advance/no-skip ok")
}

private func toolLimitedBehavior(): Unit {
    let data: Array<Byte> = [0x61, 0x62, 0x63, 0x64]
    let source = CountingDirectReader(ScriptedDirectReader(data,
        [ToolReadStep(2), ToolReadStep(1), ToolReadStep(0)], SystemClock()))
    let limited = DirectLimitedReader<DirectReader>(source, 3)
    let first = Array<Byte>(2, repeat: 0x5a)
    require(limited.read(first) == 2 && source.lastRequest == 2 && limited.remainingLimit == 1,
        "limited reader did not account for the direct prefix")
    let last = Array<Byte>(3, repeat: 0x5a)
    require(limited.read(last) == 1 && source.lastRequest == 1 && last[0] == 0x63 &&
        last[1] == 0x5a && limited.remainingLimit == 0,
        "limited reader passed an oversized request or lost its boundary")
    require(limited.read(last) == 0 && source.calls == 2, "an exhausted limit probed the source")

    let failing = CountingDirectReader(ScriptedDirectReader(data,
        [ToolReadStep(2), ToolReadStep(1, kind: IOErrorKind.Other)], SystemClock()))
    let bounded = DirectLimitedReader<DirectReader>(failing, 3)
    let destination = Array<Byte>(3, repeat: 0x5a)
    require(bounded.read(destination) == 2 && failing.lastRequest == 3, "limited prefix")
    expectIO(IOErrorKind.Other, 1, { => bounded.read(destination); () })
    require(destination[0] == 0x63 && destination[1] == 0x62 && destination[2] == 0x5a &&
        bounded.remainingLimit == 0,
        "a partial failure did not consume exactly the delivered allowance")
    require(bounded.read(destination) == 0 && failing.calls == 2,
        "a failure below the limit left the allowance probe-able")

    /*
     * Short reads: request sizes may sum past the limit, but only actually
     * delivered bytes reduce it.
     */
    let short = CountingDirectReader(ScriptedDirectReader(data,
        [ToolReadStep(1), ToolReadStep(1), ToolReadStep(1), ToolReadStep(1), ToolReadStep(0)], SystemClock()))
    let shortLimit = DirectLimitedReader<DirectReader>(short, 4)
    let wide = Array<Byte>(3, repeat: 0)
    var delivered: Int64 = 0
    while (true) {
        let count = shortLimit.read(wide)
        if (count == 0) { break }
        delivered += count
        require(count <= short.lastRequest, "a short read returned more than it requested")
    }
    /* Four delivered reads; the fifth request is the zero-remaining EOF. */
    require(delivered == 4 && short.requestedTotal > 4 && shortLimit.remainingLimit == 0 &&
        short.calls == 4, "short reads deducted by request length instead of delivery")
    eprintln("[tools] limited: cap/boundary/failure/short-read accounting ok")
}

/* Async chain and limited parity plus the wrapper slot taken before spawning. */
private func toolAsyncCombinators(): Unit {
    spawnScoped {
        let (blocked, blockedWriter) = pipeAsync(1)
        let members: Array<AsyncReader> = [blocked, AsyncBytesReader(ByteView("z"))]
        let chain = AsyncChainReader<AsyncReader>(members)
        let first = chain.read(Array<Byte>(1, repeat: 0))
        require(!first.isCompleted, "chain read did not start a real child request")
        let second = chain.read(Array<Byte>(1, repeat: 0))
        require(second.isCompleted, "the chain slot was not taken at public invocation")
        expectIO(IOErrorKind.Busy, 0, { => second.await(); () })
        first.requestCancel()
        expectIO(IOErrorKind.Cancelled, 0, { => first.await(); () })
        blockedWriter.write(ByteView("q")).await()
        let one = Array<Byte>(1, repeat: 0)
        require(chain.read(one).await() == 1 && one[0] == 0x71,
            "a stopped chain read advanced or held its slot")
        blocked.abort().await()
        blockedWriter.abort().await()
    }.await()

    spawnScoped {
        let (blocked, blockedWriter) = pipeAsync(1)
        let limited = AsyncLimitedReader<AsyncReader>(blocked, 2)
        let first = limited.read(Array<Byte>(1, repeat: 0))
        require(!first.isCompleted, "limited read did not start a real child request")
        let second = limited.read(Array<Byte>(1, repeat: 0))
        require(second.isCompleted, "the limited slot was not taken at public invocation")
        expectIO(IOErrorKind.Busy, 0, { => second.await(); () })
        first.requestCancel()
        expectIO(IOErrorKind.Cancelled, 0, { => first.await(); () })
        require(limited.remainingLimit == 2, "a zero-progress stop consumed allowance")
        blockedWriter.write(ByteView("r")).await()
        let one = Array<Byte>(1, repeat: 0)
        require(limited.read(one).await() == 1 && one[0] == 0x72 && limited.remainingLimit == 1,
            "limited reader did not resume after the stop")
        blocked.abort().await()
        blockedWriter.abort().await()
    }.await()

    spawnScoped {
        let (done, doneWriter) = pipeAsync(1)
        doneWriter.shutdownWrite().await()
        let members: Array<AsyncReader> = [done, AsyncBytesReader(ByteView("z"))]
        let chain = AsyncChainReader<AsyncReader>(members)
        let destination = Array<Byte>(1, repeat: 0)
        require(chain.read(destination).await() == 1 && destination[0] == 0x7a,
            "async chain did not advance after a normal EOF")
        require(chain.read(destination).await() == 0, "async chain did not end")
        done.abort().await()
        doneWriter.abort().await()

        let stream = AsyncMemoryStream.fromBytes(ByteView("ab"))
        let limited = AsyncLimitedReader<AsyncReader>(stream, 1)
        let one = Array<Byte>(2, repeat: 0x5a)
        require(limited.read(one).await() == 1 && one[0] == 0x61 && one[1] == 0x5a &&
            limited.remainingLimit == 0, "async limited reader broke its boundary")
        require(limited.read(one).await() == 0 && stream.position().await() == 1,
            "async exhausted limit probed the source")
    }.await()
    eprintln("[tools] async combinators: slot-before-spawn=1 bus=busy:0 resume=ok")
}

/* Deadline domain identity is decided before any composition state changes. */
private func toolClockDomains(): Unit {
    let source = DirectBytesReader(ByteView("abc"))
    let sink = DirectMemoryStream()
    let clock = ManualClock()
    var rejected = false
    try {
        copyDirect(source, sink, options: IOOptions(deadline: Some(clock.now() + Duration.second)))
    } catch (_: IllegalArgumentException) { rejected = true }
    require(rejected && source.position() == 0 && sink.length() == 0,
        "a foreign copy deadline changed endpoint state")

    let asyncSource = CountingAsyncReader(AsyncBytesReader(ByteView("abc")), clockOverride: Some(clock))
    let (pipeReader, pipeWriter) = pipeAsync(2)
    try {
        rejected = false
        try {
            copyAsync(asyncSource, pipeWriter, options: IOOptions(deadline: Some(clock.now() + Duration.second)))
        } catch (_: IllegalArgumentException) { rejected = true }
        require(rejected && asyncSource.calls == 0,
            "a cross-domain async copy touched the source")
        require(pipeWriter.write(ByteView("k")).await() == 1,
            "a rejected cross-domain copy left the target slot held")
        let first = CountingAsyncReader(AsyncBytesReader(ByteView("a")))
        let nestedFirst = CountingAsyncReader(AsyncBytesReader(ByteView("b")))
        let foreignMember = CountingAsyncReader(pipeReader, clockOverride: Some(clock))
        let nested = AsyncChainReader<AsyncReader>([nestedFirst, foreignMember])
        let limited = AsyncLimitedReader<AsyncReader>(nested, 2)
        let chain = AsyncChainReader<AsyncReader>([first, limited])
        let target = AsyncMemoryStream()
        rejected = false
        try {
            copyAsync(chain, target, options: IOOptions(deadline: Some(first.clock.now() + Duration.second)))
        } catch (_: IllegalArgumentException) { rejected = true }
        require(rejected && first.calls == 0 && nestedFirst.calls == 0 && foreignMember.calls == 0 &&
            target.length().await() == 0,
            "nested cross-domain copy performed a transfer before synchronous rejection")
    } finally {
        pipeReader.abort().await()
        pipeWriter.abort().await()
    }

    let left = ScriptedDirectReader([0x61], [ToolReadStep(1)], ManualClock())
    let rightSink = ScriptedDirectSink([], SystemClock())
    rejected = false
    try {
        copyDirect(left, rightSink, options: IOOptions(deadline: Some(left.clock.now() + Duration.second)))
    } catch (_: IllegalArgumentException) { rejected = true }
    require(rejected && left.calls == 0 && rightSink.calls == 0,
        "a mismatched endpoint pair performed I/O before the domain check")
    eprintln("[tools] domains: foreign-single=0 cross-endpoint=rejected no-io=1")
}


/* A copy whose entry is already stopped reports CopyException, not a bare kind. */
private func toolCopyEntryStops(): Unit {
    let cancelSource = CancellationSource()
    cancelSource.cancel()
    let stopped = IOOptions(token: cancelSource.token)
    expectCopy(IOErrorKind.Cancelled, 0, 0, "", { =>
        copyDirect(DirectBytesReader(ByteView("abc")), DirectMemoryStream(), options: stopped)
        ()
    })
    expectCopy(IOErrorKind.Cancelled, 0, 0, "", { =>
        copyDirect(DirectBytesReader(ByteView("abc")), DirectMemoryStream(), buffer: Array<Byte>(4, repeat: 0),
            options: stopped)
        ()
    })

    let directSource = CountingDirectReader(DirectBytesReader(ByteView("abc")))
    let directSink = ScriptedDirectSink([], directSource.clock)
    let directDue = IOOptions(deadline: Some(directSource.clock.now()))
    expectCopy(IOErrorKind.TimedOut, 0, 0, "", { => copyDirect(directSource, directSink, options: directDue); () })
    require(directSource.calls == 0 && directSink.calls == 0, "expired Direct copy entered an endpoint")

    spawnScoped {
        let (reader, writer) = pipeAsync(4)
        try {
            let op = copyAsync(AsyncBytesReader(ByteView("abc")), writer, options: stopped)
            expectCopy(IOErrorKind.Cancelled, 0, 0, "", { => op.await(); () })
            let source = CountingAsyncReader(AsyncBytesReader(ByteView("abc")))
            let sink = BlockedAsyncWriter(writer, 0)
            let due = IOOptions(deadline: Some(source.clock.now()))
            expectCopy(IOErrorKind.TimedOut, 0, 0, "", { => copyAsync(source, sink, options: due).await(); () })
            require(source.calls == 0 && sink.calls == 0, "expired Async copy entered an endpoint")
            require(writer.write(ByteView("q")).await() == 1,
                "a copy refused at entry left the target slot held")
        } finally {
            reader.abort().await()
            writer.abort().await()
        }
    }.await()
    eprintln("[tools] copy entry stop: async/direct copyexception pending-empty")
}

/* Empty exact/all never query a clock domain, lifecycle or token. */
private func toolEmptyUnconditional(): Unit {
    let otherClock = ManualClock()
    let overseas = IOOptions(deadline: Some(otherClock.now() + Duration.second))

    readExactDirect(DirectBytesReader(ByteView("abc")), Array<Byte>(), options: overseas)
    readExactAsync(AsyncBytesReader(ByteView("abc")), Array<Byte>(), options: overseas).await()
    writeAllDirect(DirectMemoryStream(), ByteView.empty, options: overseas)
    writeAllAsync(AsyncMemoryStream(), ByteView.empty, options: overseas).await()

    let cancelSource = CancellationSource()
    cancelSource.cancel()
    let preCancelled = IOOptions(token: cancelSource.token)
    readExactDirect(DirectBytesReader(ByteView("abc")), Array<Byte>(), options: preCancelled)
    readExactAsync(AsyncBytesReader(ByteView("abc")), Array<Byte>(), options: preCancelled).await()
    writeAllDirect(DirectMemoryStream(), ByteView.empty, options: preCancelled)
    writeAllAsync(AsyncMemoryStream(), ByteView.empty, options: preCancelled).await()

    /* A closed endpoint still reports success for the empty global tools. */
    let (reader, writer) = pipeAsync(2)
    reader.abort().await()
    writer.abort().await()
    readExactAsync(reader, Array<Byte>(), options: overseas).await()
    let (directReader, directWriter) = pipeDirect(2)
    directReader.abort()
    directWriter.abort()
    writeAllDirect(directWriter, ByteView.empty, options: overseas)
    eprintln("[tools] empty exact/all: foreign-deadline/pre-cancelled/closed all no-work success")
}

func asyncTools(): Unit {
    spawnScoped {
        toolParity()
        toolCopyKeepsEnds()
        toolExactCounts()
        toolReadToEndLimits()
        toolRemaining()
        toolCopyFailures()
        toolCopyStopsAsync()
        toolCopyStopsBeforeStartingWriter()
        toolBlockedStops()
        toolCombinatorEntry()
        toolChainBehavior()
        toolLimitedBehavior()
        toolAsyncCombinators()
        toolClockDomains()
        toolCopyEntryStops()
        toolEmptyUnconditional()
    }.await()
    println("[tools] async-tools and reader combinators complete")
}
