package oros.http.sse

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.http.{Http1ConnectionOwnership, Http1ServerConnection, Http1ServerResponse, HttpDuplex}
@When[test]
import oros.io.{DirectBufferedReader, DirectBytesReader, DirectMemoryStream, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class WriterLatch {
    private let gate = Monitor()
    private var opened = false
    func open(): Unit { synchronized(gate) { opened = true; gate.notifyAll() } }
    func isOpen(): Bool { synchronized(gate) { opened } }
    func wait(): Unit {
        let real = SystemClock()
        let limit = real.now() + 4 * Duration.second
        synchronized(gate) {
            while (!opened) {
                let remaining = limit - real.now()
                if (remaining <= Duration.Zero) { throw IllegalStateException("SSE writer boundary not reached") }
                let _ = gate.wait(timeout: remaining)
            }
        }
    }
}

@When[test]
private class WriterClock <: Clock {
    let manual = ManualClock()
    let armed = WriterLatch()
    var beforeArm: () -> Unit = { => () }
    var observing: () -> Unit = { => () }
    public func now(): MonotonicInstant { observing(); manual.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        beforeArm()
        let alarm = manual.scheduleWake(at, onDue)
        armed.open()
        alarm
    }
}

@When[test]
private func writerWire(writer: SseWriter, readSize!: Int64 = 4): String {
    let out = ByteBuffer()
    let bytes = Array<Byte>(readSize, repeat: 0u8)
    while (true) {
        let count = writer.read(bytes)
        if (count == 0) { return String.fromUtf8(out.takeArray()) }
        out.append(ByteView(bytes).slice(0, count))
    }
    throw IllegalStateException("SSE read never reached EOF")
}

@When[test]
private class SseHeadWitness <: DirectWriter {
    let output = DirectMemoryStream()
    let beforeWrite: () -> Unit
    init(beforeWrite: () -> Unit) { this.beforeWrite = beforeWrite }
    public prop clock: Clock { get() { output.clock } }
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        beforeWrite()
        output.write(source, options: options)
    }
}

@Test
class SseWriterTest {
    @TestCase
    func tinyPipeBackpressuresAndDeliversExactWireBytes(): Unit {
        spawnScoped {
            let clock = WriterClock()
            let body = SseWriter(maximumBufferBytes: 3, clock: clock)
            let full = WriterLatch()
            clock.beforeArm = { => if (body.queuedBytes == 3) { full.open() } }
            let options = IOOptions(deadline: Some(clock.now() + Duration.hour))
            let task = spawnScoped {
                body.write(SseEvent("a\nb", eventType: "event", lastEventId: "9"), options: options,
                    retryMilliseconds: Some(12u64))
                body.comment("tick")
                body.complete()
            }
            try {
                full.wait()
                @Expect(body.queuedBytes, body.maximumBufferBytes)
                let bad = @AssertThrows[SseException](body.write(SseEvent("bad\rdata")))
                @Expect(bad.code == SseErrorCode.ConcurrentOperation)
                @Expect(writerWire(body, readSize: 2), "event: event\nid: 9\nretry: 12\ndata: a\ndata: b\n\n: tick\n\n")
                task.await()
                @Expect(body.queuedBytes, 0)
                body.flush()
                @Expect(body.read([0x58u8]), 0)
                body.complete()
                body.close()
                body.close()
                @Expect(clock.manual.pending, 0)
            } finally { body.close() }
        }.await()
    }

    @TestCase
    func completeIsIndependentOfConsumptionAndValidationDoesNotPoisonWriter(): Unit {
        for (capacity in [0, -1, 1048577]) {
            let _ = @AssertThrows[IllegalArgumentException](SseWriter(maximumBufferBytes: capacity))
        }
        let body = spawnScoped { SseWriter(maximumBufferBytes: 64) }.await()
        spawnScoped {
            try {
                let rejected = @AssertThrows[SseException](body.write(SseEvent("bad", lastEventId: "x\ny")))
                @Expect(rejected.code == SseErrorCode.InvalidMetadata)
                @Expect(body.queuedBytes, 0)
                body.write(SseEvent("valid"))
                body.complete()
                body.complete()
                @Expect(body.queuedBytes, "event: message\nid: \ndata: valid\n\n".size)
                let bytes = Array<Byte>(body.queuedBytes, repeat: 0)
                @Expect(body.read(bytes), bytes.size)
                @Expect(SseDecoder().decode(bytes).event.getOrThrow().data, "valid")
                @Expect(body.read(bytes), 0)
                body.flush()
                @Expect(!body.isClosed())
                let ended = @AssertThrows[IOException](body.comment("late"))
                @Expect(ended.kind, IOErrorKind.Closed)
            } finally { body.close() }
            @Expect(@AssertThrows[IOException](body.read([0u8])).kind, IOErrorKind.Closed)
        }.await()
    }

    @TestCase
    func flushJoinsConsumptionAndItsOwnCancellationDoesNotDiscard(): Unit {
        for (cancelled in [false, true]) {
            spawnScoped {
                let clock = WriterClock()
                let stop = CancellationSource()
                let body = SseWriter(maximumBufferBytes: 16, clock: clock)
                body.comment("ok")
                body.complete()
                let options = IOOptions(token: stop.token, deadline: Some(clock.now() + Duration.hour))
                let exited = WriterLatch()
                let flush = spawnScoped {
                    try {
                        if (cancelled) { Some(@AssertThrows[IOException](body.flush(options: options))) }
                        else { body.flush(options: options); None<IOException> }
                    } finally { exited.open() }
                }
                try {
                    clock.armed.wait()
                    @Expect(body.queuedBytes, 6)
                    @Expect(!exited.isOpen())
                    if (cancelled) {
                        stop.cancel()
                        let failure = flush.await().getOrThrow()
                        @Expect(failure.kind, IOErrorKind.Cancelled)
                        @Expect(failure.transferred, 0)
                        @Expect(!body.isClosed() && body.queuedBytes == 6)
                        @Expect(writerWire(body), ": ok\n\n")
                    } else {
                        let two = [0u8, 0u8]
                        @Expect(body.read(two), 2)
                        @Expect(String.fromUtf8(two), ": ")
                        @Expect(body.queuedBytes, 4)
                        @Expect(!exited.isOpen())
                        @Expect(writerWire(body), "ok\n\n")
                        @Expect(flush.await().isNone())
                    }
                    @Expect(clock.manual.pending, 0)
                } finally { body.close() }
            }.await()
        }
    }

    @TestCase
    func fixedAndCallStopsCoverAllProducerAndConsumerEntries(): Unit {
        for (action in ["read", "write", "comment", "flush", "complete"]) {
            for (origin in ["owner-token", "call-token", "same-token", "owner-earlier", "call-earlier", "equal"]) {
                spawnScoped {
                    let clock = ManualClock()
                    let owner = CancellationSource()
                    let caller = if (origin == "same-token") { owner } else { CancellationSource() }
                    let end = clock.now() + Duration.second
                    let ownerDeadline = if (origin == "owner-earlier" || origin == "equal") { end } else { end + Duration.second }
                    let callDeadline = if (origin == "call-earlier" || origin == "equal") { end } else { end + Duration.second }
                    let options = IOOptions(token: caller.token, deadline: Some(callDeadline))
                    let writer = SseWriter(clock: clock, lifetimeToken: Some(owner.token), lifetimeDeadline: Some(ownerDeadline))
                    let expected = if (origin.endsWith("token")) { IOErrorKind.Cancelled } else { IOErrorKind.TimedOut }
                    try {
                        if (origin == "owner-token") { owner.cancel() }
                        else if (origin == "call-token" || origin == "same-token") { caller.cancel() }
                        else { clock.advance(Duration.second) }
                        let cause = @AssertThrows[IOException](match (action) {
                            case "read" => writer.read([0x58u8], options: options); ()
                            case "write" => writer.write(SseEvent("x"), options: options)
                            case "comment" => writer.comment("x", options: options)
                            case "flush" => writer.flush(options: options)
                            case _ => writer.complete(options: options)
                        })
                        @Expect(cause.kind, expected)
                        @Expect(cause.transferred, 0)
                        @Expect(writer.queuedBytes, 0)
                        @Expect(clock.pending, 0)
                    } finally { writer.close() }
                }.await()
            }
        }
    }

    @TestCase
    func explicitCloseWakesAnActiveReaderWithClosedNotEof(): Unit {
        spawnScoped {
            let clock = WriterClock()
            let body = SseWriter(maximumBufferBytes: 8, clock: clock)
            let read = spawnScoped {
                @AssertThrows[IOException](body.read([0x58u8], options: IOOptions(deadline: Some(clock.now() + Duration.hour))))
            }
            try {
                clock.armed.wait()
                let overlap = @AssertThrows[SseException](body.read([0x58u8]))
                @Expect(overlap.code == SseErrorCode.ConcurrentOperation)
                body.close()
                let stopped = read.await()
                @Expect(stopped.kind, IOErrorKind.Closed)
                @Expect(stopped.transferred, 0)
                @Expect(clock.manual.pending, 0)
            } finally { body.close() }
        }.await()
    }

    @TestCase
    func composedBorrowedReaderKeepsTheInheritedClosedReasonWithAnIndependentLifetime(): Unit {
        spawnScoped {
            let clock = WriterClock()
            let owner = CancellationSource()
            let body = SseWriter(clock: clock, lifetimeToken: Some(owner.token))
            let outer = DirectBufferedReader(body, capacity: 4)
            let enteredChild = WriterLatch()
            let registrations = Array<Int64>(1, repeat: 0)
            clock.beforeArm = { =>
                registrations[0]++
                if (registrations[0] == 2) { enteredChild.open() }
            }
            let read = spawnScoped {
                let options = IOOptions(deadline: Some(clock.now() + Duration.minute))
                @AssertThrows[IOException](outer.readByte(options: options))
            }
            try {
                enteredChild.wait()
                outer.abort()
                let failure = read.await()
                @Expect(failure.kind, IOErrorKind.Closed)
                @Expect(failure.transferred, 0)
                @Expect(!body.isClosed() && !owner.token.isCancellationRequested)
                body.comment("still open")
                body.complete()
                @Expect(writerWire(body), ": still open\n\n")
                @Expect(clock.manual.pending, 0)
            } finally { outer.abort(); body.close() }
        }.await()
    }

    @TestCase
    func observingClockAndProgramFailureNeverGuessAnAcceptedPrefix(): Unit {
        spawnScoped {
            let clock = WriterClock()
            let due = clock.now() + Duration.minute
            let body = SseWriter(clock: clock, lifetimeDeadline: Some(due))
            let sampled = Array<Int64>(1, repeat: 0)
            clock.observing = { => sampled[0]++; let _ = body.queuedBytes }
            try {
                body.write(SseEvent("clock"))
                let bytes = Array<Byte>(body.queuedBytes, repeat: 0)
                @Expect(body.read(bytes), bytes.size)
                @Expect(SseDecoder().decode(bytes).event.getOrThrow().data, "clock")
                body.flush()
                body.complete()
                @Expect(body.read(bytes), 0)
                @Expect(sampled[0] > 0 && clock.manual.pending == 0)
            } finally { body.close() }
        }.await()
        for (partial in [false, true]) {
            spawnScoped {
                let clock = WriterClock()
                let body = SseWriter(maximumBufferBytes: 8, clock: clock)
                let original = IllegalStateException("writer program failure")
                let expected = if (partial) { ": exec f" } else { "" }
                let actual = Array<String>(1, repeat: "")
                clock.observing = { => let _ = body.queuedBytes }
                clock.beforeArm = { =>
                    if (partial && body.queuedBytes != 0) {
                        let prefix = Array<Byte>(8, repeat: 0)
                        @Expect(body.read(prefix), 8)
                        actual[0] = String.fromUtf8(prefix)
                        throw original
                    } else if (!partial) { throw original }
                }
                try {
                    let options = IOOptions(deadline: Some(clock.now() + Duration.minute))
                    let failure = @AssertThrows[IllegalStateException](body.comment("exec failure", options: options))
                    @Expect(refEq(failure, original))
                    @Expect(actual[0], expected)
                    @Expect(body.isClosed(), partial)
                    @Expect(body.queuedBytes, 0)
                    if (!partial) {
                        body.comment("ok")
                        body.complete()
                        @Expect(writerWire(body), ": ok\n\n")
                    }
                    @Expect(clock.manual.pending, 0)
                } finally { body.close() }
            }.await()
        }
    }

    @TestCase
    func cleanupReentryAndTwoFailuresStillRetireBothEndpointsOnce(): Unit {
        spawnScoped {
            let body = SseWriter(maximumBufferBytes: 8)
            let first = IllegalStateException("first abort fault")
            let second = IllegalStateException("second abort fault")
            let retired = Array<Int64>(1, repeat: 0)
            body.comment("ok")
            body.readAbortBoundary = { =>
                retired[0]++
                let reentry = @AssertThrows[SseException](body.close())
                @Expect(reentry.code == SseErrorCode.ConcurrentOperation)
                throw first
            }
            body.writeAbortBoundary = { => retired[0]++; throw second }
            @Expect(refEq(@AssertThrows[IllegalStateException](body.close()), first))
            @Expect(refEq(@AssertThrows[IllegalStateException](body.close()), first))
            @Expect(retired[0], 2)
            @Expect(body.queuedBytes, 0)
        }.await()
    }

    @TestCase
    func closePublishesBothAbortFatesBeforeJoiningTheFailedPartialWriter(): Unit {
        spawnScoped {
            let clock = WriterClock()
            let full = WriterLatch()
            let primaryChosen = WriterLatch()
            let enterRelease = WriterLatch()
            let beforePublish = WriterLatch()
            let publish = WriterLatch()
            let endpointJoin = WriterLatch()
            let beforeLeave = WriterLatch()
            let leave = WriterLatch()
            let closeExited = WriterLatch()
            let owner = CancellationSource()
            let notices = Array<Int64>(1, repeat: 0)
            let cleanup = IllegalStateException("reader cleanup failed after retiring its endpoint")
            let body = SseWriter(maximumBufferBytes: 3, clock: clock, lifetimeToken: Some(owner.token))
            clock.beforeArm = { => if (body.queuedBytes == 3) { full.open() } }
            body.writeFailureBoundary = { => primaryChosen.open(); enterRelease.wait() }
            body.readAbortBoundary = { => notices[0]++; throw cleanup }
            body.writeAbortBoundary = { => notices[0]++ }
            body.endpointPublishBoundary = { => beforePublish.open(); publish.wait() }
            body.endpointJoinBoundary = { => endpointJoin.open() }
            body.producerLeaveBoundary = { => beforeLeave.open(); leave.wait() }
            let writing = spawnScoped {
                @AssertThrows[IOException](body.comment("accept part of this comment",
                    options: IOOptions(deadline: Some(clock.now() + Duration.hour))))
            }
            try {
                full.wait()
                @Expect(body.queuedBytes, 3)
                owner.cancel()
                primaryChosen.wait()
                let closing = spawnScoped {
                    try { @AssertThrows[IllegalStateException](body.close()) } finally { closeExited.open() }
                }
                beforePublish.wait()
                @Expect(body.isClosed() && body.queuedBytes == 0)
                enterRelease.open()
                endpointJoin.wait()
                @Expect(!closeExited.isOpen())
                publish.open()
                beforeLeave.wait()
                @Expect(!closeExited.isOpen())
                leave.open()
                let cause = writing.await()
                @Expect(cause.kind, IOErrorKind.Cancelled)
                @Expect(cause.transferred, 3)
                let source = (cause.causes[0] as IOException).getOrThrow()
                @Expect(source.kind, IOErrorKind.Cancelled)
                @Expect(source.transferred, 0)
                @Expect(refEq(closing.await(), cleanup))
                @Expect(@AssertThrows[IOException](body.read([0x58u8])).kind, IOErrorKind.Closed)
                let late = @AssertThrows[IOException](body.comment("no replay"))
                @Expect(late.kind == IOErrorKind.Cancelled && late.transferred == 0)
                @Expect(body.queuedBytes, 0)
                @Expect(refEq(@AssertThrows[IllegalStateException](body.close()), cleanup))
                @Expect(notices[0], 2)
                @Expect(clock.manual.pending, 0)
            } finally {
                enterRelease.open()
                publish.open()
                leave.open()
                try { body.close() } catch (_: IllegalStateException) {}
            }
        }.await()
    }

    @TestCase
    func callerReadStopPreservesQueuedBytesWhileLifetimeStopDiscardsThem(): Unit {
        for (deadline in [false, true]) {
            for (lifetime in [false, true]) {
                spawnScoped {
                    let clock = ManualClock()
                    let owner = CancellationSource()
                    let caller = CancellationSource()
                    let one = clock.now() + Duration.second
                    let two = one + Duration.second
                    let body = SseWriter(maximumBufferBytes: 16, clock: clock, lifetimeToken: Some(owner.token),
                        lifetimeDeadline: Some(if (lifetime) { one } else { two }))
                    let options = IOOptions(token: caller.token, deadline: Some(if (lifetime) { two } else { one }))
                    let buffer = [0x58u8]
                    try {
                        body.comment("kept")
                        if (deadline) { clock.advance(Duration.second) }
                        else if (lifetime) { owner.cancel() }
                        else { caller.cancel() }
                        let stopped = @AssertThrows[IOException](body.read(buffer, options: options))
                        @Expect(stopped.kind, if (deadline) { IOErrorKind.TimedOut } else { IOErrorKind.Cancelled })
                        @Expect(stopped.transferred, 0)
                        @Expect(buffer[0], 0x58u8)
                        @Expect(body.isClosed(), lifetime)
                        if (lifetime) {
                            @Expect(body.queuedBytes, 0)
                            @Expect(@AssertThrows[IOException](body.comment("background")).kind, stopped.kind)
                        }
                        else {
                            @Expect(body.queuedBytes, 8)
                            body.complete()
                            @Expect(writerWire(body), ": kept\n\n")
                        }
                    } finally { body.close() }
                }.await()
            }
        }
    }

    @TestCase
    func deadlineWhileFullReportsOnlyThisEventsPrefixAndAborts(): Unit {
        spawnScoped {
            let clock = WriterClock()
            let body = SseWriter(maximumBufferBytes: 3, clock: clock)
            let full = WriterLatch()
            clock.beforeArm = { => if (body.queuedBytes == 3) { full.open() } }
            let options = IOOptions(deadline: Some(clock.now() + Duration.second))
            let sending = spawnScoped {
                @AssertThrows[IOException](body.comment("too large", options: options))
            }
            try {
                full.wait()
                clock.manual.advance(Duration.second)
                let failure = sending.await()
                @Expect(failure.kind, IOErrorKind.TimedOut)
                @Expect(failure.transferred, 3)
                let cause = (failure.causes[0] as IOException).getOrThrow()
                @Expect(cause.kind == IOErrorKind.TimedOut && cause.transferred == 0)
                @Expect(body.isClosed() && body.queuedBytes == 0)
                @Expect(clock.manual.pending, 0)
            } finally { body.close() }
        }.await()
    }

    @TestCase
    func flushDeadlineKeepsTheQueueAndCompleteWakesAnEmptyReader(): Unit {
        spawnScoped {
            let clock = WriterClock()
            let body = SseWriter(clock: clock)
            try {
                body.comment("ok")
                let options = IOOptions(deadline: Some(clock.now() + Duration.second))
                let flushing = spawnScoped { @AssertThrows[IOException](body.flush(options: options)) }
                clock.armed.wait()
                clock.manual.advance(Duration.second)
                let failure = flushing.await()
                @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
                @Expect(!body.isClosed() && body.queuedBytes == 6)
                let bytes = Array<Byte>(6, repeat: 0)
                @Expect(body.read(bytes), 6)
                @Expect(String.fromUtf8(bytes), ": ok\n\n")
                let waiting = WriterLatch()
                clock.beforeArm = { => waiting.open() }
                let option = IOOptions(deadline: Some(clock.now() + Duration.second))
                let buffer = [0x58u8]
                let reading = spawnScoped { body.read(buffer, options: option) }
                waiting.wait()
                body.complete()
                @Expect(reading.await(), 0)
                @Expect(buffer[0], 0x58u8)
                @Expect(!body.isClosed() && clock.manual.pending == 0)
            } finally { body.close() }
        }.await()
    }

    @TestCase
    func closeBeforeHttpAuthorizationLeavesTheSameHeadRequestAnswerable(): Unit {
        spawnScoped {
            let input = DirectBufferedReader(DirectBytesReader(ByteView("HEAD / HTTP/1.1\r\nHost: example.test\r\n\r\n")))
            let output = DirectMemoryStream()
            let connection = Http1ServerConnection(HttpDuplex(input, output, input),
                ownership: Http1ConnectionOwnership.Borrowed)
            let body = SseWriter()
            let entered = WriterLatch()
            let allow = WriterLatch()
            body.http1SendBoundary = { => entered.open(); allow.wait() }
            try {
                @Expect(connection.nextRequest().getOrThrow().head.method.value, "HEAD")
                body.comment("never on wire")
                let sending = spawnScoped { @AssertThrows[IOException](body.sendHttp1Response(connection)) }
                entered.wait()
                body.close()
                allow.open()
                let failure = sending.await()
                @Expect(failure.kind == IOErrorKind.Closed && failure.transferred == 0)
                @Expect(output.length(), 0)
                connection.sendResponse(Http1ServerResponse(204, reason: "No Content"))
                @Expect(String.fromUtf8(output.toArray()), "HTTP/1.1 204 No Content\r\n\r\n")
            } finally { allow.open(); body.close(); connection.abort(); input.abort() }
        }.await()
    }

    @TestCase
    func authorizedHttpHeadDoesNotGrantItsCallbackTheReaderOrMakeCloseJoinTheSocket(): Unit {
        spawnScoped {
            let body = SseWriter()
            let entered = WriterLatch()
            let allow = WriterLatch()
            let output = SseHeadWitness({ =>
                let refused = @AssertThrows[SseException](body.read([0x58u8]))
                @Expect(refused.code == SseErrorCode.ConcurrentOperation)
                @Expect(body.queuedBytes, 6)
                entered.open()
                allow.wait()
            })
            let input = DirectBufferedReader(DirectBytesReader(ByteView("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")))
            let connection = Http1ServerConnection(HttpDuplex(input, output, input),
                ownership: Http1ConnectionOwnership.Borrowed)
            try {
                @Expect(connection.nextRequest().isSome())
                body.comment("ok")
                let sending = spawnScoped { @AssertThrows[IOException](body.sendHttp1Response(connection)) }
                entered.wait()
                body.close()
                @Expect(body.isClosed() && body.queuedBytes == 0 && output.output.length() == 0)
                allow.open()
                let failure = sending.await()
                @Expect(failure.kind == IOErrorKind.Closed && failure.transferred == 0)
                @Expect(String.fromUtf8(output.output.toArray()),
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
            } finally { allow.open(); body.close(); connection.abort(); input.abort() }
        }.await()
    }

    @TestCase
    func brokenPipeFromClockIsNotTheManagedPeersAbandonment(): Unit {
        spawnScoped {
            let clock = WriterClock()
            let body = SseWriter(maximumBufferBytes: 3, clock: clock)
            let original = IOException(IOErrorKind.BrokenPipe, "injected clock failure")
            clock.beforeArm = { => if (body.queuedBytes == 3) { throw original } }
            try {
                let options = IOOptions(deadline: Some(clock.now() + Duration.minute))
                let failure = @AssertThrows[IOException](body.comment("blocked", options: options))
                @Expect(failure.kind == IOErrorKind.BrokenPipe && failure.transferred == 3)
                @Expect(failure.failureReason.isNone() && refEq(failure.causes[0], original))
                @Expect(body.isClosed() && body.queuedBytes == 0 && clock.manual.pending == 0)
            } finally { body.close() }
        }.await()
    }

    @TestCase
    func explicitCloseStopsAFullProducerAndPreservesItsAcceptedPrefix(): Unit {
        spawnScoped {
            let clock = WriterClock()
            let body = SseWriter(maximumBufferBytes: 3, clock: clock)
            let full = WriterLatch()
            clock.beforeArm = { => if (body.queuedBytes == 3) { full.open() } }
            let sending = spawnScoped {
                let options = IOOptions(deadline: Some(clock.now() + Duration.minute))
                @AssertThrows[IOException](body.comment("close without EOF", options: options))
            }
            try {
                full.wait()
                body.close()
                let failure = sending.await()
                @Expect(failure.kind == IOErrorKind.Closed && failure.transferred == 3)
                @Expect(body.isClosed() && body.queuedBytes == 0 && clock.manual.pending == 0)
            } finally { body.close() }
        }.await()
    }
}
