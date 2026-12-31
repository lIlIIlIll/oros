/*
 * SSE event-reader regression tests.
 *
 * The subject is the migrated pull loop, not a session: there is no HTTP
 * request, no `Accept` negotiation, no status/content-type check and no
 * reconnection. Fixtures are real `oros.io` endpoints — a managed direct pipe
 * for pacing, a `DirectBytesReader` for deterministic input, and a transferred
 * resource for the ownership case. Each case asserts the delivered events, the
 * cursor and what happened to the source, so a reader that invented a session,
 * dropped a trailing event or closed a borrowed source cannot pass.
 */

package oros.http.sse

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{DirectBytesReader, DirectPipeWriter, DirectReader, DirectResource, IOErrorKind, IOException,
    IOOptions, pipeDirect}
import oros.time.Clock
import std.collection.ArrayList
import std.sync.Monitor
import std.unittest.*
import std.unittest.testmacro.*

/* A source that counts reads and can be made unreadable after a limit. */
@When[test]
private class CountingSource <: DirectReader {
    private let bytes: Array<Byte>
    private let chunk: Int64
    private var offset: Int64 = 0
    var reads: Int64 = 0

    init(text: String, chunk!: Int64 = Int64.Max) {
        this.bytes = text.toArray()
        this.chunk = chunk
    }

    public prop clock: Clock { get() { DirectBytesReader(ByteView.empty).clock } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        reads++
        let count = min(min(destination.size, chunk), bytes.size - offset)
        for (index in 0..count) { destination[index] = bytes[offset + index] }
        offset += count
        count
    }
}

/* A transferred source that records its single close. */
@When[test]
private class OwnedSource <: DirectReader & DirectResource {
    private let inner: DirectBytesReader
    private var closedValue = false
    var closes: Int64 = 0

    init(text: String) { inner = DirectBytesReader(ByteView(text)) }

    public prop clock: Clock { get() { inner.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        inner.read(destination, options: options)
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        if (!closedValue) { closes++ }
        closedValue = true
    }

    public func abort(): Unit { close() }

    public func isClosed(): Bool { closedValue }
}

/* Signal only when the real read is subscribed. Close must wake this read
 * without releasing the borrowed source. */
@When[test]
private class BlockedSource <: DirectReader {
    private let gate = Monitor()
    private var reading = false
    public prop clock: Clock { get() { DirectBytesReader(ByteView.empty).clock } }
    public func waitRead(): Unit { synchronized(gate) { while (!reading) { gate.wait() } } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        let wake = { => synchronized(gate) { gate.notifyAll() } }
        let domain = clock
        options.withStopNotifications(domain, wake, { =>
            synchronized(gate) {
                reading = true
                gate.notifyAll()
                while (!options.token.isCancellationRequested) { gate.wait() }
            }
            options.checkActive(domain)
            0
        })
    }
}

@Test
class SseEventReaderTest {
    @TestCase
    func dispatchesEveryCompleteEventAndDropsTheTrailingPartialOne(): Unit {
        let source = CountingSource("data: one\n\ndata: two\n\nid: kept\ndata: partial\n", chunk: 3)
        let reader = SseEventReader(source, readBufferBytes: 7)
        @Expect(reader.nextEvent().getOrThrow().data, "one")
        @Expect(reader.nextEvent().getOrThrow().data, "two")
        @Expect(reader.nextEvent().isNone())
        @Expect(reader.lastEventId, "")
        @Expect(reader.eventCount, 2)
        @Expect(reader.isAtEof)
        @Expect(reader.isClosed)
        @Expect(reader.nextEvent().isNone())
    }

    @TestCase
    func everyBytePrefixCommitsOnlyAtBlockBoundaries(): Unit {
        let limits = SseLimits(maximumLineBytes: 32, maximumEventBytes: 128)
        for (ending in ["\n", "\r", "\r\n"]) {
            let advance = "id: first${ending}id: next${ending}id: bad\u{0000}${ending}"
            let message = "${advance}${ending}data: B${ending}"
            let clear = "${message}${ending}id:${ending}"
            let wire = "${clear}${ending}".toArray()
            // CR alone ends a line, even when the optional LF is in the next read.
            for (cut in 0..=wire.size) {
                let source = DirectBytesReader(ByteView(wire.slice(0, cut)))
                let reader = SseEventReader(source, limits: limits, lastEventId: "old", readBufferBytes: 1)
                let first = reader.nextEvent()
                if (cut > message.size) {
                    let event = first.getOrThrow()
                    @Expect(event.data, "B")
                    @Expect(event.lastEventId, "next")
                    @Expect(reader.lastEventId, "next")
                    @Expect(reader.nextEvent().isNone())
                } else {
                    @Expect(first.isNone())
                }
                let expected = if (cut <= advance.size) { "old" } else if (cut <= clear.size) { "next" } else { "" }
                @Expect(reader.lastEventId, expected)
                @Expect(reader.isAtEof)
                reader.close()
            }
        }
    }

    @TestCase
    func cursorAndRetryFollowTheDecoderNotTheApplication(): Unit {
        let source = CountingSource("retry: 900\nid: a\ndata: one\n\nid: b\ndata: two\n\n")
        let reader = SseEventReader(source, lastEventId: "seed")
        let first = reader.nextEvent().getOrThrow()
        @Expect(first.lastEventId, "a")
        @Expect(reader.retryMilliseconds, Some(900u64))
        let second = reader.nextEvent().getOrThrow()
        @Expect(second.lastEventId, "b")
        @Expect(reader.lastEventId, "b")
        @Expect(reader.nextEvent().isNone())
    }

    @TestCase
    func borrowedSourceSurvivesCloseAndTransferredOneIsReleasedOnce(): Unit {
        let borrowed = CountingSource("data: x\n\n")
        let reader = SseEventReader(borrowed)
        @Expect(reader.nextEvent().getOrThrow().data, "x")
        reader.close()
        reader.close()
        @Expect(reader.isClosed)
        @Expect(borrowed.reads > 0)

        let owned = OwnedSource("data: y\n\n")
        let owning = SseEventReader(owned, leaveOpen: false)
        @Expect(owning.nextEvent().getOrThrow().data, "y")
        @Expect(owning.nextEvent().isNone())
        @Expect(owned.closes, 1)
        owning.close()
        @Expect(owned.closes, 1)
    }

    @TestCase
    func codecLimitTerminatesTheReaderAndReleasesTheDecoder(): Unit {
        let source = CountingSource("data: far too long for this bound\n\n")
        let reader = SseEventReader(source, limits: SseLimits(maximumLineBytes: 8))
        let error = @AssertThrows[SseException](reader.nextEvent())
        @Expect(error.code, SseErrorCode.LineLimit)
        @Expect(reader.isClosed)
        @Expect(refEq(reader.lastFailure.getOrThrow(), error))
        @Expect(refEq(@AssertThrows[SseException](reader.nextEvent()), error))
    }

    @TestCase
    func cancellationStopsBeforeReadingAndLeavesABorrowedSourceAlone(): Unit {
        let source = CountingSource("data: x\n\n")
        let reader = SseEventReader(source)
        let cancelled = CancellationSource()
        cancelled.cancel()
        let error = @AssertThrows[IOException](reader.nextEvent(options: IOOptions(token: cancelled.token)))
        @Expect(error.kind, IOErrorKind.Cancelled)
        @Expect(source.reads, 0)
        reader.close()
    }

    @TestCase
    func closeInterruptsBorrowedReadAndJoinsItsRetirement(): Unit {
        let source = BlockedSource()
        let reader = SseEventReader(source)
        let result = spawnScoped { @AssertThrows[IOException](reader.nextEvent()) }
        source.waitRead()
        @Expect(@AssertThrows[SseException](reader.nextEvent()).code, SseErrorCode.ConcurrentOperation)
        reader.close()
        let failure = result.await()
        @Expect(failure.kind, IOErrorKind.Closed)
        @Expect(refEq(reader.lastFailure.getOrThrow(), failure))
    }

    @TestCase
    func pipePacedSourceDeliversTheSameEventStream(): Unit {
        spawnScoped { exercisePacedPipe() }.await()
    }

    private func exercisePacedPipe(): Unit {
        /* A writer produces one event after another; the reader must return
         * each one as soon as it is complete, without waiting for EOF. */
        let (inbound, outbound) = pipeDirect(64)
        let text = "data: alpha\n\ndata: beta\n\nevent: tick\ndata: gamma\n\n"
        let writerDone = spawnScoped {
            let bytes = text.toArray()
            var offset: Int64 = 0
            while (offset < bytes.size) {
                offset += outbound.write(ByteView(bytes.slice(offset, bytes.size - offset)))
            }
            outbound.shutdownWrite()
            true
        }
        let reader = SseEventReader(inbound)
        let events = ArrayList<String>()
        while (true) {
            match (reader.nextEvent()) {
                case Some(event) => events.add("${event.eventType}:${event.data}")
                case None => break
            }
        }
        @Expect(writerDone.await(), true)
        @Expect(events.size, 3)
        @Expect(events[0], "message:alpha")
        @Expect(events[1], "message:beta")
        @Expect(events[2], "tick:gamma")
        @Expect(reader.isAtEof)
        /* Borrowed pipe: closing the reader does not close the writer's peer. */
        reader.close()
        @Expect(!outbound.isClosed())
        outbound.close()
        inbound.close()
    }
}
