package oros.io

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.time.{Clock, ClockDomain, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

// One deadline per fixture. The first clock read after registration is made
// under the pipe lock, so a competing request cannot overtake slot admission.
@When[test]
private class PipeTestClock <: Clock & WakeToken {
    private let gate = Monitor()
    private var instant = SystemClock().now()
    private var due: Option<MonotonicInstant> = None
    private var callback: Option<() -> Unit> = None
    private var enteringSlot = false
    private var running = false

    public func now(): MonotonicInstant {
        synchronized(gate) {
            if (due.isSome()) { enteringSlot = true; gate.notifyAll() }
            instant
        }
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        synchronized(gate) {
            if (due.isSome()) { throw IllegalStateException("Expected one wake registration") }
            due = Some(at)
            callback = Some(onDue)
        }
        this
    }

    func awaitEntry(): Unit {
        synchronized(gate) { while (!enteringSlot) { gate.wait() } }
    }

    func expire(): Unit {
        let action = synchronized(gate) {
            instant = due.getOrThrow()
            let action = callback.getOrThrow()
            callback = None
            running = true
            action
        }
        try { action() } finally {
            synchronized(gate) { running = false; gate.notifyAll() }
        }
    }

    public func cancelWake(): Unit {
        synchronized(gate) {
            callback = None
            while (running) { gate.wait() }
        }
    }
}

@When[test]
private func expectPipeFailure(kind: IOErrorKind, action: () -> Unit): Unit {
    try { action() } catch (error: IOException) {
        if (error.kind == kind && error.transferred == 0) { return }
        throw error
    }
    throw IllegalStateException("Expected pipe failure ${kind}(0)")
}

@When[test]
@Test
func pendingAsyncPipeReadTimesOut(): Unit {
    spawnScoped {
        let clock = PipeTestClock()
        let state = PipeState(1, clock)
        let reader = AsyncPipeReader(state)
        let writer = AsyncPipeWriter(state)
        let bytes = Array<Byte>(1, repeat: 0x58)
        try {
            let due = clock.now() + Duration.second
            let pending = reader.read(bytes, options: IOOptions(deadline: Some(due)))
            if (pending.isCompleted) { throw IllegalStateException("An open empty pipe read did not wait") }
            expectPipeFailure(IOErrorKind.Busy, { => reader.peek().await(); () })
            clock.expire()
            expectPipeFailure(IOErrorKind.TimedOut, { => pending.await(); () })
            if (bytes[0] != 0x58 || writer.write(ByteView("m")).await() != 1 ||
                reader.read(bytes).await() != 1 || bytes[0] != 0x6d) {
                throw IllegalStateException("Timeout changed the destination or held the read slot")
            }
        } finally {
            reader.abort().await()
            writer.abort().await()
        }
    }.await()
}

@When[test]
@Test
func pendingDirectPipeReadTimesOut(): Unit {
    spawnScoped {
        let clock = PipeTestClock()
        let state = PipeState(1, clock)
        let reader = DirectPipeReader(state)
        let writer = DirectPipeWriter(state)
        let bytes = Array<Byte>(1, repeat: 0x58)
        try {
            let due = clock.now() + Duration.second
            let pending = spawnScoped {
                expectPipeFailure(IOErrorKind.TimedOut, { =>
                    reader.read(bytes, options: IOOptions(deadline: Some(due)))
                    ()
                })
            }
            clock.awaitEntry()
            expectPipeFailure(IOErrorKind.Busy, { => reader.peek(); () })
            clock.expire()
            pending.await()
            if (bytes[0] != 0x58 || writer.write(ByteView("m")) != 1 || reader.read(bytes) != 1 || bytes[0] != 0x6d) {
                throw IllegalStateException("Direct timeout changed the destination or held the read slot")
            }
        } finally {
            reader.abort()
            writer.abort()
        }
    }.await()
}

@When[test]
@Test
func directPipeBackpressurePreservesPrefixThroughHalfClose(): Unit {
    spawnScoped {
        let clock = PipeTestClock()
        let state = PipeState(4, clock)
        let reader = DirectPipeReader(state)
        let writer = DirectPipeWriter(state)
        try {
            if (writer.write(ByteView("abcd")) != 4) { throw IllegalStateException("Pipe did not accept capacity") }
            let due = clock.now() + Duration.second
            let pending = spawnScoped { writer.write(ByteView("efg"), options: IOOptions(deadline: Some(due))) }
            clock.awaitEntry()
            expectPipeFailure(IOErrorKind.Busy, { => writer.flush() })
            expectPipeFailure(IOErrorKind.Busy, { => writer.shutdownWrite() })
            let prefix = Array<Byte>(2, repeat: 0)
            if (reader.read(prefix) != 2 || String.fromUtf8(prefix) != "ab" || pending.await() != 2) {
                throw IllegalStateException("Direct pipe did not preserve the prefix or limited write room")
            }
            writer.shutdownWrite()
            let rest = Array<Byte>(4, repeat: 0)
            if (writer.isClosed() || reader.read(rest) != 4 || String.fromUtf8(rest) != "cdef" ||
                reader.read(rest) != 0) {
                throw IllegalStateException("Half-close did not retain exactly cdef before EOF")
            }
        } finally {
            writer.abort()
            reader.abort()
        }
    }.await()
}

@When[test]
@Test
func directPipeCloseStopsBorrowedWriteBeforeNormalEnd(): Unit {
    spawnScoped {
        let clock = PipeTestClock()
        let state = PipeState(1, clock)
        let reader = DirectPipeReader(state)
        let writer = DirectPipeWriter(state)
        let source: Array<Byte> = [0x62]
        try {
            if (writer.write(ByteView("a")) != 1) { throw IllegalStateException("Pipe was not filled") }
            let due = clock.now() + Duration.second
            let pending = spawnScoped {
                expectPipeFailure(IOErrorKind.Closed, { =>
                    writer.write(ByteView(source), options: IOOptions(deadline: Some(due)))
                    ()
                })
            }
            clock.awaitEntry()
            expectPipeFailure(IOErrorKind.Busy, { => writer.flush() })
            writer.close()
            pending.await()
            source[0] = 0x63
            if (!writer.isClosed() || reader.readByte().getOrThrow() != 0x61 || reader.readByte().isSome()) {
                throw IllegalStateException("Close transferred stopped bytes or discarded committed data")
            }
        } finally {
            writer.abort()
            reader.abort()
        }
    }.await()
}

@When[test]
private class DelayedBufferedHalfCloseSink <: AsyncWriter & AsyncWriteShutdown {
    private let entered = Monitor()
    private var committed = false
    private let outcome = Operation<Unit>.reserveCarried(None, None, None, None)
    private let clockValue: Clock
    init(clock!: Clock = SystemClock()) { this.clockValue = clock }
    public prop clock: Clock { get() { clockValue } }
    public func write(source: ByteView, options!: IOOptions): Operation<Int64> { Operation<Int64>.completed(source.size) }
    public func shutdownWrite(options!: IOOptions): Operation<Unit> {
        synchronized(entered) { committed = true; entered.notifyAll() }
        outcome
    }
    func awaitCommit(): Unit { synchronized(entered) { while (!committed) { entered.wait() } } }
    func retire(): Unit { if (!outcome.isCompleted) { outcome.finishValue(()) } }
}

@When[test]
@Test
func acceptedBufferedHalfCloseDoesNotOverwriteLatchedStop(): Unit {
    spawnScoped {
        let child = DelayedBufferedHalfCloseSink()
        let writer = AsyncBufferedWriter(child)
        let stop = writer.shutdownWrite()
        try {
            child.awaitCommit()
            stop.requestCancel()
            if (stop.isCompleted) { throw IllegalStateException("Half-close bypassed child retirement") }
            child.retire()
            expectPipeFailure(IOErrorKind.Cancelled, { => stop.await() })
            expectPipeFailure(IOErrorKind.Closed, { => writer.write(ByteView("x")).await(); () })
            if (writer.isClosed() || writer.bufferedBytes != 0) {
                throw IllegalStateException("Stopped half-close did not keep Finished separate from Closed")
            }
        } finally {
            if (!stop.isCompleted) { child.retire() }
            writer.abort().await()
        }
    }.await()
}

@When[test]
private class HalfCloseRetirementClock <: Clock & WakeToken {
    private let gate = Monitor()
    private let instant = SystemClock().now()
    private var detaching = false
    private var released = false
    public func now(): MonotonicInstant { instant }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken { this }
    public func cancelWake(): Unit {
        synchronized(gate) {
            detaching = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
    }
    func awaitDetach(): Unit { synchronized(gate) { while (!detaching) { gate.wait() } } }
    func finishDetach(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}

@When[test]
@Test
func pipeHalfCloseKeepsWriteSlotUntilNotificationRetires(): Unit {
    for (ending in ["none", "close", "abort"]) {
        spawnScoped {
            let clock = HalfCloseRetirementClock()
            let state = PipeState(1, clock)
            let reader = AsyncPipeReader(state)
            let writer = AsyncPipeWriter(state)
            let direct = DirectPipeWriter(state)
            @Assert(writer.write(ByteView("a")).await(), 1)
            let half = spawnScoped { direct.shutdownWrite(options: IOOptions(deadline: Some(clock.now() + Duration.second))) }
            try {
                clock.awaitDetach()
                expectPipeFailure(IOErrorKind.Busy, { => writer.flush().await() })
                expectPipeFailure(IOErrorKind.Busy, { => direct.shutdownWrite() })
                expectPipeFailure(IOErrorKind.Busy, { => direct.write(ByteView("b")); () })
                @Assert(writer.write(ByteView.empty).await(), 0)
                @Assert(!writer.isClosed())
                @Assert(reader.readByte().await(), Some(0x61u8))
                @Assert(reader.readByte().await().isNone())
                if (ending != "none") {
                    let close = if (ending == "close") { writer.close() } else { writer.abort() }
                    @Assert(!writer.isClosed() && !close.isCompleted)
                    @Assert(reader.readByte().await().isNone())
                    clock.finishDetach()
                    half.await()
                    close.await()
                    @Assert(writer.isClosed())
                } else {
                    clock.finishDetach()
                    half.await()
                    expectPipeFailure(IOErrorKind.Closed, { => writer.write(ByteView.empty).await(); () })
                    writer.flush().await()
                    writer.shutdownWrite().await()
                    @Assert(!writer.isClosed())
                }
            } finally {
                clock.finishDetach()
                try { half.await() } finally {
                    writer.close().await()
                    reader.close().await()
                }
            }
        }.await()
    }
}

@When[test]
@Test
func bufferedHalfCloseFinishedWinsBeforeWriteSlotRetires(): Unit {
    spawnScoped {
        let clock = HalfCloseRetirementClock()
        let child = DelayedBufferedHalfCloseSink(clock: clock)
        let writer = AsyncBufferedWriter(child)
        writer.write(ByteView("a")).await()
        let half = writer.shutdownWrite(options: IOOptions(deadline: Some(clock.now() + Duration.second)))
        try {
            child.awaitCommit()
            expectPipeFailure(IOErrorKind.Busy, { => writer.write(ByteView("x")).await(); () })
            if (writer.write(ByteView.empty).await() != 0) {
                throw IllegalStateException("Finishing rejected an empty write before committing Finished")
            }
            child.retire()
            clock.awaitDetach()
            if (half.isCompleted || writer.isClosed() || writer.bufferedBytes != 0) {
                throw IllegalStateException("Finished, slot retirement and Closed were not separate")
            }
            expectPipeFailure(IOErrorKind.Closed, { => writer.write(ByteView.empty).await(); () })
            expectPipeFailure(IOErrorKind.Closed, { => writer.write(ByteView("x")).await(); () })
        } finally {
            child.retire()
            clock.finishDetach()
            try { half.await() } finally { writer.abort().await() }
        }
    }.await()
}

@When[test]
private class DirectHalfCloseSink <: DirectWriter & DirectWriteShutdown {
    let entered = CompositionTestLatch()
    let release = CompositionTestLatch()
    let valueClock: Clock
    var writes: Int64 = 0
    var shutdowns: Int64 = 0
    init(clock: Clock) { valueClock = clock }
    public prop clock: Clock { get() { valueClock } }
    public func write(source: ByteView, options!: IOOptions): Int64 {
        if (source.size != 1 || source[0] != 0x61) { throw IllegalStateException("Unexpected forwarded bytes") }
        writes++
        source.size
    }
    public func shutdownWrite(options!: IOOptions): Unit {
        shutdowns++
        entered.open()
        release.awaitOpen()
    }
}

@When[test]
@Test
func directBufferedHalfCloseFinishedWinsBeforeWriteSlotRetires(): Unit {
    spawnScoped {
        let clock = HalfCloseRetirementClock()
        let sink = DirectHalfCloseSink(clock)
        let writer = DirectBufferedWriter(sink)
        @Assert(writer.write(ByteView("a")), 1)
        let half = spawnScoped { writer.shutdownWrite(options: IOOptions(deadline: Some(clock.now() + Duration.second))) }
        try {
            sink.entered.awaitOpen()
            expectPipeFailure(IOErrorKind.Busy, { => writer.write(ByteView("x")); () })
            @Assert(writer.write(ByteView.empty), 0)
            sink.release.open()
            clock.awaitDetach()
            @Assert(!writer.isClosed() && writer.bufferedBytes == 0)
            expectPipeFailure(IOErrorKind.Closed, { => writer.write(ByteView.empty); () })
            expectPipeFailure(IOErrorKind.Closed, { => writer.write(ByteView("x")); () })
        } finally {
            sink.release.open()
            clock.finishDetach()
            try { half.await() } finally { writer.abort() }
        }
        @Assert(writer.isClosed() && sink.writes == 1 && sink.shutdowns == 1)
    }.await()
}

@When[test]
@Test
func abortUpgradesClosingPipeBeforeNormalEndCommits(): Unit {
    spawnScoped {
        let state = PipeState(1, SystemClock())
        let reader = AsyncPipeReader(state)
        let writer = AsyncPipeWriter(state)
        let barrier = CompositionTestLatch()
        state.beforeCoordinateForTest = Some({ => barrier.awaitOpen() })
        if (writer.write(ByteView("a")).await() != 1) { throw IllegalStateException("Pipe was not filled") }
        let close = writer.close()
        let abort = try {
            if (close.isCompleted || writer.isClosed()) {
                throw IllegalStateException("The close must still be in Closing")
            }
            expectPipeFailure(IOErrorKind.Closed, { => writer.write(ByteView.empty).await(); () })
            writer.abort()
        } finally { barrier.open() }
        expectPipeFailure(IOErrorKind.Cancelled, { => close.await() })
        abort.await()
        if (!writer.isClosed()) { throw IllegalStateException("Abort did not complete the release") }
        expectPipeFailure(IOErrorKind.BrokenPipe, { => reader.read(Array<Byte>(1, repeat: 0)).await(); () })
        reader.close().await()
    }.await()
}

@When[test]
private class PipeTerminalClock <: Clock & WakeToken {
    let instant = SystemClock().now()
    var read: () -> Unit = { => () }
    var arm: () -> Unit = { => () }
    var quiet: () -> Unit = { => () }
    private var due: Option<() -> Unit> = None

    public func now(): MonotonicInstant { read(); instant }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        arm()
        due = Some(onDue)
        this
    }
    public func cancelWake(): Unit {
        let callback = due.getOrThrow()
        due = None
        /* Mimic an already-claimed wake re-entering while cancellation waits. */
        callback()
        quiet()
    }
}

@When[test]
private func pipeTerminalOutOfMemory(): OutOfMemoryError {
    try {
        let bytes = blackBox(Array<Byte>(Int64.Max, repeat: 0)).size
        throw IllegalStateException("Expected an allocation Error; allocated ${bytes} bytes")
    } catch (error: OutOfMemoryError) { error }
}

@When[test]
@Test
func pipeCloseClockFaultsPreserveOriginalAfterRetirement(): Unit {
    for (phase in ["now", "schedule", "cancelWake"]) {
        spawnScoped {
            let clock = PipeTerminalClock()
            let state = PipeState(1, clock)
            let reader = AsyncPipeReader(state)
            let writer = AsyncPipeWriter(state)
            let direct = DirectPipeWriter(state)
            @Assert(writer.write(ByteView("a")).await(), 1)
            let parked = writer.write(ByteView("b"))
            expectPipeFailure(IOErrorKind.Busy, { => writer.write(ByteView("x")).await(); () })
            let original = IllegalStateException("pipe clock ${phase}")
            let allocation = pipeTerminalOutOfMemory()
            let injectFault = { =>
                /* A separate task must enter the pipe before this callback returns. */
                spawnScoped {
                    @Assert(!writer.isClosed())
                    expectPipeFailure(IOErrorKind.Closed, { => writer.write(ByteView.empty).await(); () })
                }.await()
                if (phase == "schedule") { throw allocation }
                throw original
            }
            if (phase == "now") { clock.read = injectFault }
            if (phase == "schedule") { clock.arm = injectFault }
            if (phase == "cancelWake") { clock.quiet = injectFault }
            let due = clock.instant + Duration.second
            let foreignDue = MonotonicInstant(due.toMonoTime(), domain: ClockDomain())
            @AssertThrows[IllegalArgumentException](writer.close(options: IOOptions(deadline: Some(foreignDue))))
            @Assert(!writer.isClosed() && !parked.isCompleted)
            let options = IOOptions(deadline: Some(due))
            if (phase == "schedule") {
                let error = @AssertThrows[Error](direct.close(options: options))
                @Assert(refEq(error, allocation))
            } else {
                let op = writer.close(options: options)
                for (_ in 0..2) {
                    let error = @AssertThrows[Exception](op.await())
                    @Assert(refEq(error, original))
                }
            }
            @Assert(writer.isClosed() && parked.isCompleted)
            expectPipeFailure(IOErrorKind.Closed, { => parked.await(); () })
            @Assert(reader.readByte().await(), Some(0x61u8))
            @Assert(reader.readByte().await().isNone())
            /* A new terminal call is a no-op, even with the same failing clock. */
            writer.close(options: options).await()
            reader.close().await()
        }.await()
    }
}

@When[test]
@Test
func pipeCloseScopeRegistrationFaultStillReleasesReader(): Unit {
    let allocation = pipeTerminalOutOfMemory()
    let (reader, writer) = pipeAsync(1)
    spawnScoped {
        requireIOScope().failNextRetirementRegistrationForTest(allocation)
        let op = reader.close()
        @Assert(op.isCompleted && reader.isClosed())
        let error = @AssertThrows[Error](op.await())
        @Assert(refEq(error, allocation))
        expectPipeFailure(IOErrorKind.BrokenPipe, { => writer.write(ByteView("x")).await(); () })
        reader.close().await()
        writer.close().await()
    }.await()
}

@When[test]
@Test
func pipeCloseWaitsForSettledReadNotificationsToRetire(): Unit {
    spawnScoped {
        let clock = HalfCloseRetirementClock()
        let state = PipeState(1, clock)
        let reader = AsyncPipeReader(state)
        let writer = AsyncPipeWriter(state)
        let destination = Array<Byte>(1, repeat: 0x58)
        let read = reader.read(destination, options: IOOptions(deadline: Some(clock.now() + Duration.second)))
        try {
            @Assert(writer.write(ByteView("a")).await(), 1)
            clock.awaitDetach()
            @Assert(read.isCompleted && destination[0] == 0x61)
            let close = reader.close()
            // The coordinator attempts the reader terminal before the writer.
            // Returning the writer proves the reader was visited, not merely unscheduled.
            writer.close().await()
            @Assert(!close.isCompleted && !reader.isClosed())
            expectPipeFailure(IOErrorKind.Closed, { => reader.read(Array<Byte>(0, repeat: 0)).await(); () })
            clock.finishDetach()
            close.await()
            @Assert(reader.isClosed())
            @Assert(read.await(), 1)
        } finally {
            clock.finishDetach()
            reader.close().await()
            writer.close().await()
        }
    }.await()
}

@When[test]
@Test
func pipeClosePreservesFirstCategoryAndOrderedCleanupCauses(): Unit {
    for (failure in ["io", "exception", "error"]) {
        spawnScoped {
            let clock = PipeTerminalClock()
            let state = PipeState(1, clock)
            let reader = AsyncPipeReader(state)
            let writer = AsyncPipeWriter(state)
            let source = CancellationSource()
            let io = IOException(IOErrorKind.Other, 7, nativeStatus: 5)
            let exception = IllegalStateException("alarm retirement fault")
            let allocation = pipeTerminalOutOfMemory()
            clock.arm = { => source.cancel() }
            clock.quiet = { =>
                if (failure == "io") { throw io }
                if (failure == "error") { throw allocation }
                throw exception
            }
            let options = IOOptions(token: source.token, deadline: Some(clock.instant + Duration.second))
            let close = writer.close(options: options)
            if (failure == "io") {
                let outcome = @AssertThrows[IOException](close.await())
                @Assert(outcome.kind == IOErrorKind.Cancelled && outcome.transferred == 0 && outcome.nativeStatus == 0)
                let causes = outcome.causes
                @Assert(causes.size, 2)
                let stop = (causes[0] as IOException).getOrThrow()
                @Assert(stop.kind == IOErrorKind.Cancelled && stop.transferred == 0)
                @Assert(refEq(causes[1], io))
                let observedAgain = @AssertThrows[IOException](close.await())
                @Assert(refEq(outcome, observedAgain))
            } else if (failure == "error") {
                let outcome = @AssertThrows[Error](close.await())
                @Assert(refEq(allocation, outcome))
            } else {
                let outcome = @AssertThrows[Exception](close.await())
                @Assert(refEq(exception, outcome))
            }
            @Assert(writer.isClosed() && reader.readByte().await().isNone())
            writer.abort().await()
            reader.close().await()
        }.await()
    }
}

@When[test]
@Test
func pipeCloseNormalizesIOBeforeALaterStop(): Unit {
    for (stopped in [false, true]) {
        spawnScoped {
            let clock = PipeTerminalClock()
            let state = PipeState(1, clock)
            let reader = AsyncPipeReader(state)
            let writer = AsyncPipeWriter(state)
            let fault = IOException(IOErrorKind.Other, 7, nativeStatus: 5)
            let proceed = CompositionTestLatch()
            state.beforeCoordinateForTest = Some({ => proceed.awaitOpen() })
            clock.arm = { => throw fault }
            let close = writer.close(options: IOOptions(deadline: Some(clock.instant + Duration.second)))
            try { if (stopped) { close.requestCancel() } } finally { proceed.open() }
            let error = @AssertThrows[IOException](close.await())
            @Assert(error.transferred == 0 && error.kind == IOErrorKind.Other && error.nativeStatus == 5)
            let causes = error.causes
            @Assert(causes.size, if (stopped) { 2 } else { 1 })
            @Assert(refEq(causes[0], fault))
            if (stopped) {
                let stop = (causes[1] as IOException).getOrThrow()
                @Assert(stop.kind == IOErrorKind.Cancelled && stop.transferred == 0)
            }
            @Assert(writer.isClosed())
            reader.close().await()
        }.await()
    }
}

@When[test]
@Test
func pipeTerminalClockCannotAwaitItsOwnClose(): Unit {
    for (phase in ["now", "schedule"]) {
        spawnScoped {
            let clock = PipeTerminalClock()
            let state = PipeState(1, clock)
            let writer = AsyncPipeWriter(state)
            let direct = DirectPipeWriter(state)
            let reader = AsyncPipeReader(state)
            let (otherReader, otherWriter) = pipeDirect(1)
            let retained = Array<Option<Operation<Unit>>>(1, repeat: None)
            let callback = { =>
                @AssertThrows[IllegalStateException](direct.close())
                let joined = writer.close()
                retained[0] = Some(joined)
                @Assert(!joined.isCompleted)
                @AssertThrows[IllegalStateException](joined.await())
                // Another independent resource remains usable on this chain.
                @Assert(otherWriter.write(ByteView("x")), 1)
                @Assert(otherReader.readByte(), Some(0x78u8))
            }
            if (phase == "now") { clock.read = callback } else { clock.arm = callback }
            writer.close(options: IOOptions(deadline: Some(clock.instant + Duration.second))).await()
            retained[0].getOrThrow().await()
            @Assert(writer.isClosed() && reader.readByte().await().isNone())
            reader.close().await()
            otherWriter.close()
            otherReader.close()
        }.await()
    }
}

@When[test]
@Test
func pipeClockRetirementCannotAwaitOriginalPendingOperation(): Unit {
    spawnScoped {
        let clock = PipeTerminalClock()
        let state = PipeState(1, clock)
        let writer = AsyncPipeWriter(state)
        let reader = AsyncPipeReader(state)
        let exposed = Array<Option<Operation<Unit>>>(1, repeat: None)
        let issued = CompositionTestLatch()
        clock.quiet = { =>
            issued.awaitOpen()
            let original = exposed[0].getOrThrow()
            @Assert(!original.isCompleted)
            let err = @AssertThrows[IllegalStateException](original.await())
            @Assert(err.message, "A callback cannot wait for its own retirement")
        }
        let original = writer.close(options: IOOptions(deadline: Some(clock.instant + Duration.second)))
        exposed[0] = Some(original)
        issued.open()
        original.await()
        @Assert(writer.isClosed() && reader.readByte().await().isNone())
        reader.close().await()
    }.await()
}

@When[test]
@Test
func pipeDataWakeRetirementCannotAwaitAJoinedClose(): Unit {
    spawnScoped {
        let clock = PipeTerminalClock()
        let state = PipeState(1, clock)
        let writer = AsyncPipeWriter(state)
        let reader = AsyncPipeReader(state)
        let direct = DirectPipeReader(state)
        let retained = Array<Option<Operation<Unit>>>(1, repeat: None)
        clock.quiet = { =>
            @AssertThrows[IllegalStateException](direct.close())
            @Assert(!reader.isClosed())
            let close = reader.close()
            retained[0] = Some(close)
            @Assert(!close.isCompleted)
            @AssertThrows[IllegalStateException](close.await())
        }
        @Assert(writer.write(ByteView("a")).await(), 1)
        let bytes = Array<Byte>(1, repeat: 0x58)
        @Assert(reader.read(bytes, options: IOOptions(deadline: Some(clock.instant + Duration.second))).await(), 1)
        @Assert(bytes[0], 0x61u8)
        retained[0].getOrThrow().await()
        @Assert(reader.isClosed())
        expectPipeFailure(IOErrorKind.BrokenPipe, { => writer.write(ByteView("b")).await(); () })
        writer.close().await()
    }.await()
}

@When[test]
@Test
func directPipeConsumptionIsNotVisibilityAndSurvivesNormalShutdown(): Unit {
    spawnScoped {
        let (reader, writer) = pipeDirect(2)
        try {
            @Assert(writer.write(ByteView("ab")), 2)
            writer.flush()
            @Assert(writer.queuedBytes, 2)
            @Assert(reader.peek().size, 2)
            @Assert(writer.queuedBytes, 2)
            reader.consume(1)
            @Assert(writer.queuedBytes, 1)
            writer.shutdownWrite()
            expectPipeFailure(IOErrorKind.Closed, { => writer.write(ByteView("c")); () })
            let read = spawnScoped {
                let last = reader.readByte().getOrThrow()
                @Assert(last, 0x62u8)
                @Assert(reader.readByte().isNone())
            }
            writer.awaitConsumed()
            read.await()
            @Assert(writer.queuedBytes, 0)
            writer.awaitConsumed()
        } finally {
            reader.abort()
            writer.abort()
        }
    }.await()
}

@When[test]
@Test
func pipeZeroQueueAfterConsumptionOrDiscardDoesNotPublishBeforeRetirement(): Unit {
    for (discarded in [false, true]) {
        spawnScoped {
            let clock = HalfCloseRetirementClock()
            let state = PipeState(2, clock)
            let reader = AsyncPipeReader(state)
            let direct = DirectPipeWriter(state)
            let writer = AsyncPipeWriter(state)
            let stop = CancellationSource()
            @Assert(direct.write(ByteView("ab")), 2)
            let drain = state.submitConsumption(IOOptions(token: stop.token, deadline: Some(clock.now() + Duration.second)))
            try {
                @Assert(!drain.isCompleted)
                @Assert(reader.peek().await().size, 2)
                @Assert(reader.readByte().await(), Some(0x61u8))
                @Assert(direct.queuedBytes, 1)
                @Assert(!drain.isCompleted)
                let peer = if (discarded) { Some(reader.abort()) } else {
                    let last = Array<Byte>(1, repeat: 0)
                    @Assert(reader.read(last).await(), 1)
                    @Assert(last[0], 0x62u8)
                    None<Operation<Unit>>
                }
                clock.awaitDetach()
                @Assert(direct.queuedBytes, 0)
                @Assert(!drain.isCompleted)
                expectPipeFailure(IOErrorKind.Busy, { => writer.flush().await() })
                stop.cancel()
                let ending = if (discarded) { None<Operation<Unit>> } else { Some(writer.close()) }
                if (let Some(close) <- ending) { @Assert(!close.isCompleted) }
                clock.finishDetach()
                if (discarded) {
                    expectPipeFailure(IOErrorKind.BrokenPipe, { => drain.await() })
                    peer.getOrThrow().await()
                    expectPipeFailure(IOErrorKind.BrokenPipe, { => direct.awaitConsumed() })
                } else {
                    drain.await()
                    ending.getOrThrow().await()
                    @Assert(writer.isClosed() && reader.readByte().await().isNone())
                }
            } finally {
                clock.finishDetach()
                reader.abort().await()
                writer.abort().await()
            }
        }.await()
    }
}

@When[test]
@Test
func pipeCancellationLeavesUnconsumedBytesAndCannotBecomeSuccessfulAtFinalConsume(): Unit {
    for (consumeBeforeRetirement in [false, true]) {
        spawnScoped {
            let state = PipeState(2, SystemClock())
            let reader = AsyncPipeReader(state)
            let writer = DirectPipeWriter(state)
            let release = CompositionTestLatch()
            @Assert(writer.write(ByteView("ab")), 2)
            state.beforeCoordinateForTest = Some({ => release.awaitOpen() })
            let drain = state.submitConsumption(IOOptions())
            try {
                drain.requestCancel()
                @Assert(reader.peek().await().size, 2)
                @Assert(writer.queuedBytes, 2)
                if (consumeBeforeRetirement) { reader.consume(2) }
                release.open()
                expectPipeFailure(IOErrorKind.Cancelled, { => drain.await() })
                if (!consumeBeforeRetirement) {
                    @Assert(writer.queuedBytes, 2)
                    let second = state.submitConsumption(IOOptions())
                    @Assert(!second.isCompleted)
                    reader.consume(2)
                    second.await()
                }
                writer.awaitConsumed()
                @Assert(writer.queuedBytes, 0)
            } finally {
                release.open()
                reader.abort().await()
                writer.abort()
            }
        }.await()
    }
}

@When[test]
@Test
func consumptionRetirementCannotJoinSiblingOnCallerOrCoordinatorPath(): Unit {
    for (pending in [false, true]) {
        spawnScoped {
            let clock = PipeTerminalClock()
            let state = PipeState(1, clock)
            let reader = AsyncPipeReader(state)
            let writer = DirectPipeWriter(state)
            let terminal = Array<?Operation<Unit>>(1, repeat: None)
            let detaching = CompositionTestLatch()
            let available = CompositionTestLatch()
            let release = CompositionTestLatch()
            try {
                if (pending) { @Assert(writer.write(ByteView("a")), 1) }
                if (!pending) { state.beforeCoordinateForTest = Some({ => release.awaitOpen() }) }
                clock.quiet = { =>
                    detaching.open()
                    available.awaitOpen()
                    @AssertThrows[IllegalStateException](terminal[0].getOrThrow().await())
                }
                let options = IOOptions(deadline: Some(clock.instant + Duration.second))
                let drain = if (pending) {
                    let admitted = state.submitConsumption(options)
                    @Assert(reader.readByte().await(), Some(0x61u8))
                    spawnScoped { admitted.await() }
                } else {
                    spawnScoped { writer.awaitConsumed(options: options) }
                }
                detaching.awaitOpen()
                let close = reader.abort()
                @Assert(!close.isCompleted)
                terminal[0] = Some(close)
                available.open()
                drain.await()
                release.open()
                close.await()
                @Assert(reader.isClosed() && writer.queuedBytes == 0)
            } finally {
                available.open()
                release.open()
                reader.abort().await()
                writer.abort()
            }
        }.await()
    }
}

@When[test]
private class BoundPipeTestClock <: Clock & WakeToken {
    private let gate = Monitor()
    private var current = MonotonicInstant(SystemClock().now().toMonoTime(), domain: ClockDomain())
    private var wake: ?() -> Unit = None
    var observeNow: () -> Unit = { => () }
    var observeSchedule: () -> Unit = { => () }
    var observeDetach: () -> Unit = { => () }

    public func now(): MonotonicInstant {
        let sample = synchronized(gate) { current }
        observeNow()
        sample
    }

    public func scheduleWake(_: MonotonicInstant, onDue: () -> Unit): WakeToken {
        observeSchedule()
        synchronized(gate) {
            if (wake.isSome()) { throw IllegalStateException("A single pipe deadline was expected") }
            wake = Some(onDue)
        }
        this
    }

    public func cancelWake(): Unit {
        synchronized(gate) { wake = None }
        observeDetach()
    }

    func reach(at: MonotonicInstant, notify!: Bool = true): Unit {
        let due = synchronized(gate) { current = at; if (notify) { wake } else { None<() -> Unit> } }
        if (let Some(action) <- due) { action() }
    }

    func armed(): Bool { synchronized(gate) { wake.isSome() } }
}

@When[test]
@Test
func boundPipeClockCanObserveQueuedBytesAtAdmissionAndTerminal(): Unit {
    spawnScoped {
        let clock = BoundPipeTestClock()
        let (reader, writer) = pipeDirectOnClock(2, clock)
        let options = IOOptions(deadline: Some(clock.now() + Duration.hour))
        let observed = Array<Int64>(1, repeat: 0)
        clock.observeNow = { => observed[0] = writer.queuedBytes }
        try {
            @Assert(refEq((reader.clock as BoundPipeTestClock).getOrThrow(), clock))
            @Assert(refEq((writer.clock as BoundPipeTestClock).getOrThrow(), clock))
            @Assert(writer.write(ByteView("ab"), options: options), 2)
            @Assert(observed[0], 0)
            @Assert(reader.readByte(options: options), Some(0x61u8))
            @Assert(observed[0], 2)
            writer.shutdownWrite(options: options)
            @Assert(observed[0], 1)
            @Assert(reader.readByte(), Some(0x62u8))
            writer.awaitConsumed(options: options)
            @Assert(observed[0], 0)
            writer.close(options: options)
            @Assert(writer.isClosed() && !clock.armed())
            @Assert(reader.readByte().isNone())
        } finally {
            reader.abort()
            writer.abort()
        }
    }.await()
}

@When[test]
@Test
func boundPipeRejectsStaleAdmissionSampleEvenBeforeDeadlineWake(): Unit {
    spawnScoped {
        let clock = BoundPipeTestClock()
        let (reader, writer) = pipeDirectOnClock(1, clock)
        let due = clock.now() + Duration.second
        let sampled = CompositionTestLatch()
        let allow = CompositionTestLatch()
        let bytes = [0x58u8]
        clock.observeNow = { => sampled.open(); allow.awaitOpen() }
        let found = spawnScoped {
            @AssertThrows[IOException](reader.read(bytes, options: IOOptions(deadline: Some(due))))
        }
        try {
            sampled.awaitOpen()
            /* The read slot goes free -> acquired -> free at the same
             * endpoint before the sleeping sample can be used. */
            @Assert(writer.write(ByteView("a")), 1)
            @Assert(reader.readByte(), Some(0x61u8))
            @Assert(writer.write(ByteView("b")), 1)
            clock.reach(due, notify: false)
            allow.open()
            let cause = found.await()
            @Assert(cause.kind == IOErrorKind.TimedOut && cause.transferred == 0)
            @Assert(bytes[0], 0x58u8)
            @Assert(reader.readByte(), Some(0x62u8))
            @Assert(!clock.armed())
        } finally {
            allow.open()
            reader.abort()
            writer.abort()
        }
    }.await()
}

@When[test]
@Test
func boundPipeWaitingDeadlineUsesOneClockWakeAndDoesNotConsume(): Unit {
    for (action in ["read", "write", "consume"]) {
        spawnScoped {
            let clock = BoundPipeTestClock()
            let state = PipeState(1, clock, bindClock: true)
            let reader = DirectPipeReader(state)
            let writer = DirectPipeWriter(state)
            try {
                if (action != "read") { @Assert(writer.write(ByteView("a")), 1) }
                let due = clock.now() + Duration.second
                let options = IOOptions(deadline: Some(due))
                let bytes = [0x58u8]
                let await: () -> Unit = match (action) {
                    case "read" =>
                        let waiting = state.submitRead(bytes, options)
                        { => waiting.await(); () }
                    case "write" =>
                        let waiting = state.submitWrite(ByteView("b"), options)
                        { => waiting.await(); () }
                    case _ => let waiting = state.submitConsumption(options); { => waiting.await() }
                }
                @Assert(clock.armed())
                clock.reach(due)
                expectPipeFailure(IOErrorKind.TimedOut, await)
                @Assert(bytes[0], 0x58u8)
                if (action != "read") { @Assert(reader.readByte(), Some(0x61u8)) }
                reader.abort()
                writer.abort()
                @Assert(!clock.armed())
            } finally {
                reader.abort()
                writer.abort()
            }
        }.await()
    }
}

@When[test]
@Test
func boundPipeClockFaultsBeforeClaimLeaveNoSlotOrRegistration(): Unit {
    for (sampling in [true, false]) {
        spawnScoped {
            let clock = BoundPipeTestClock()
            let (reader, writer) = pipeDirectOnClock(1, clock)
            let fault = IllegalStateException("bound pipe clock failure")
            try {
                let options = IOOptions(deadline: Some(clock.now() + Duration.hour))
                let retired = Array<Int64>(1, repeat: 0)
                clock.observeDetach = { => retired[0]++ }
                if (sampling) { clock.observeNow = { => throw fault } }
                else { clock.observeSchedule = { => throw fault } }
                @Assert(refEq(@AssertThrows[IllegalStateException](writer.write(ByteView("a"), options: options)), fault))
                @Assert(!clock.armed() && writer.queuedBytes == 0)
                @Assert(retired[0], if (sampling) { 1 } else { 0 })
                @Assert(writer.write(ByteView("b")), 1)
                @Assert(reader.readByte(), Some(0x62u8))
            } finally {
                reader.abort()
                writer.abort()
            }
        }.await()
    }
}

@When[test]
@Test
func boundPipeClaimedCloseFinishesOnCoordinatorOrInlineBeforeReportingClockFault(): Unit {
    for (inline in [false, true]) {
        spawnScoped {
            let clock = BoundPipeTestClock()
            let state = PipeState(1, clock, bindClock: true)
            let reader = DirectPipeReader(state)
            let writer = DirectPipeWriter(state)
            let fault = IllegalStateException("terminal clock failure")
            let options = IOOptions(deadline: Some(clock.now() + Duration.hour))
            try {
                @Assert(writer.write(ByteView("a")), 1)
                if (inline) { state.failCoordinatorLaunchForTest = Some(IllegalStateException("forced inline")) }
                clock.observeSchedule = { =>
                    @Assert(writer.queuedBytes, 1)
                    throw fault
                }
                @Assert(refEq(@AssertThrows[IllegalStateException](writer.close(options: options)), fault))
                @Assert(writer.isClosed() && !clock.armed())
                @Assert(reader.readByte(), Some(0x61u8))
                @Assert(reader.readByte().isNone())
                writer.close()
            } finally {
                reader.abort()
                writer.abort()
            }
        }.await()
    }
}

@When[test]
@Test
func boundPipeRechecksInheritedStopBeforeProgressEvenWhenNotificationIsHeld(): Unit {
    for (action in ["read", "write", "consume"]) {
        spawnScoped {
            let clock = BoundPipeTestClock()
            let state = PipeState(1, clock, bindClock: true)
            let parent = CompositeCall(clock, IOOptions())
            let entered = CompositionTestLatch()
            let allow = CompositionTestLatch()
            let earlier = parent.register({ => entered.open(); allow.awaitOpen() })
            let reader = DirectPipeReader(state)
            let writer = DirectPipeWriter(state)
            let bytes = [0x58u8]
            if (action != "read") { @Assert(writer.write(ByteView("a")), 1) }
            let finish: () -> Unit = match (action) {
                case "read" =>
                    let waiting = state.submitRead(bytes, parent.options)
                    { => waiting.await(); () }
                case "write" =>
                    let waiting = state.submitWrite(ByteView("b"), parent.options)
                    { => waiting.await(); () }
                case _ => let waiting = state.submitConsumption(parent.options); { => waiting.await() }
            }
            let stopping = spawn { parent.stop(IOErrorKind.Cancelled.statusCode) }
            try {
                entered.awaitOpen()
                if (action == "read") { @Assert(writer.write(ByteView("a")), 1) }
                else { @Assert(reader.readByte(), Some(0x61u8)) }
                allow.open()
                expectPipeFailure(IOErrorKind.Cancelled, finish)
                @Assert(bytes[0], 0x58u8)
                if (action == "read") { @Assert(reader.readByte(), Some(0x61u8)) }
                else { @Assert(writer.queuedBytes, 0) }
            } finally {
                allow.open()
                stopping.get()
                parent.unregister(earlier)
                reader.abort()
                writer.abort()
            }
        }.await()
    }
}

@When[test]
@Test
func boundPipeRechecksDeadlineAtReadyActionWithoutWaitingForItsWake(): Unit {
    for (action in ["read", "write", "consume", "drain-read"]) {
        for (advanceAfterSample in [false, true]) {
            spawnScoped {
                let clock = BoundPipeTestClock()
                let state = PipeState(1, clock, bindClock: true)
                let reader = DirectPipeReader(state)
                let writer = DirectPipeWriter(state)
                let destination = [0x58u8]
                let sampled = CompositionTestLatch()
                let proceed = CompositionTestLatch()
                let coordinated = CompositionTestLatch()
                if (action != "read") { @Assert(writer.write(ByteView("a")), 1) }
                if (advanceAfterSample && action != "consume") {
                    /* The peer's request retirement also bumps generation.
                     * Begin sampling only after that independent change. */
                    state.beforeCoordinateForTest = Some({ => coordinated.awaitOpen() })
                }
                let due = clock.now() + Duration.second
                let options = IOOptions(deadline: Some(due))
                let finish: () -> Unit = match (action) {
                    case "read" =>
                        let read = state.submitRead(destination, options)
                        { => read.await(); () }
                    case "write" =>
                        let write = state.submitWrite(ByteView("b"), options)
                        { => write.await(); () }
                    case _ =>
                        let drain = state.submitConsumption(options)
                        { => drain.await() }
                }
                try {
                    if (advanceAfterSample) { clock.observeNow = { => sampled.open(); proceed.awaitOpen() } }
                    else { clock.reach(due, notify: false) }
                    let peer = spawnScoped {
                        match (action) {
                            case "read" => @Assert(writer.write(ByteView("a")), 1)
                            case "consume" => reader.consume(1)
                            case _ => @Assert(reader.readByte(), Some(0x61u8))
                        }
                    }
                    if (advanceAfterSample) {
                        if (action == "read" || action == "write") { peer.await() }
                        coordinated.open()
                        sampled.awaitOpen()
                        clock.reach(due, notify: false)
                        proceed.open()
                        finish()
                    } else {
                        expectPipeFailure(IOErrorKind.TimedOut, finish)
                    }
                    if (!advanceAfterSample || action == "consume" || action == "drain-read") { peer.await() }
                    if (action == "read") {
                        @Assert(destination[0], if (advanceAfterSample) { 0x61u8 } else { 0x58u8 })
                        if (!advanceAfterSample) { @Assert(reader.readByte(), Some(0x61u8)) }
                    } else if (action == "write" && advanceAfterSample) {
                        @Assert(reader.readByte(), Some(0x62u8))
                    }
                    @Assert(writer.queuedBytes, 0)
                    reader.abort()
                    writer.abort()
                    @Assert(!clock.armed())
                } finally {
                    coordinated.open()
                    proceed.open()
                    reader.abort()
                    writer.abort()
                }
            }.await()
        }
    }
}

@When[test]
@Test
func boundPipeClockFaultAffectsOnlyTheTimedReadyActionAndReturnsAfterDetach(): Unit {
    for (timedRead in [true, false]) {
        spawnScoped {
            let clock = BoundPipeTestClock()
            let state = PipeState(1, clock, bindClock: true)
            let reader = DirectPipeReader(state)
            let writer = DirectPipeWriter(state)
            let options = IOOptions(deadline: Some(clock.now() + Duration.second))
            let fault = IllegalStateException("clock fault at in-flight claim")
            let bytes = [0x58u8]
            if (!timedRead) { @Assert(writer.write(ByteView("a")), 1) }
            let finish: () -> Unit = if (timedRead) {
                let read = state.submitRead(bytes, options)
                { => read.await(); () }
            } else {
                let drain = state.submitConsumption(options)
                { => drain.await() }
            }
            try {
                clock.observeNow = { => throw fault }
                if (timedRead) { @Assert(writer.write(ByteView("a")), 1) }
                else { @Assert(reader.read(bytes), 1) }
                let observed = @AssertThrows[IllegalStateException](finish())
                @Assert(refEq(observed, fault) && !clock.armed())
                @Assert(bytes[0], if (timedRead) { 0x58u8 } else { 0x61u8 })
                if (timedRead) { @Assert(reader.readByte(), Some(0x61u8)) }
                @Assert(writer.queuedBytes, 0)
            } finally {
                reader.abort()
                writer.abort()
            }
        }.await()
    }
}

@When[test]
@Test
func boundPipeWorkerResamplesWhenAnotherByteArrivesDuringItsReadySample(): Unit {
    spawnScoped {
        let clock = BoundPipeTestClock()
        let state = PipeState(2, clock, bindClock: true)
        let reader = DirectPipeReader(state)
        let writer = DirectPipeWriter(state)
        let bytes = [0x58u8, 0x58u8]
        let due = clock.now() + Duration.second
        let waiting = state.submitRead(bytes, IOOptions(deadline: Some(due)))
        let sampled = CompositionTestLatch()
        let release = CompositionTestLatch()
        let samples = Array<Int64>(1, repeat: 0)
        clock.observeNow = { => samples[0]++; sampled.open(); release.awaitOpen() }
        try {
            @Assert(writer.write(ByteView("a")), 1)
            sampled.awaitOpen()
            clock.reach(due, notify: false)
            @Assert(writer.write(ByteView("b")), 1)
            release.open()
            expectPipeFailure(IOErrorKind.TimedOut, { => waiting.await(); () })
            @Assert(samples[0] >= 2)
            @Assert(bytes[0] == 0x58u8 && bytes[1] == 0x58u8)
            @Assert(reader.readByte(), Some(0x61u8))
            @Assert(reader.readByte(), Some(0x62u8))
        } finally {
            release.open()
            reader.abort()
            writer.abort()
        }
    }.await()
}

@When[test]
@Test
func pipeReleasesBackingOnlyAfterTerminalDrainOrDiscardAndKeepsPublishedPeek(): Unit {
    for (path in ["empty", "drain", "abort-reader", "abort-writer"]) {
        spawnScoped {
            let state = PipeState(8, SystemClock())
            let reader = DirectPipeReader(state)
            let writer = DirectPipeWriter(state)
            try {
                @Assert(writer.write(ByteView("x")), 1)
                @Assert(reader.readByte(), Some(0x78u8))
                writer.flush()
                @Assert(state.retainedCapacityForTest(), 8)
                if (path == "empty") {
                    writer.shutdownWrite()
                    @Assert(state.retainedCapacityForTest(), 0)
                    @Assert(reader.readByte().isNone())
                } else {
                    @Assert(writer.write(ByteView("ab")), 2)
                    let view = reader.peek()
                    match (path) {
                        case "drain" =>
                            writer.shutdownWrite()
                            @Assert(state.retainedCapacityForTest(), 8)
                            @Assert(view[1], 0x62u8)
                            reader.consume(2)
                            @Assert(reader.readByte().isNone())
                        case "abort-reader" =>
                            reader.abort()
                            expectPipeFailure(IOErrorKind.Closed, { => reader.readByte(); () })
                            expectPipeFailure(IOErrorKind.BrokenPipe, { => writer.write(ByteView("c")); () })
                        case _ =>
                            writer.abort()
                            @Assert(view[0], 0x61u8)
                            @Assert(view[1], 0x62u8)
                            expectPipeFailure(IOErrorKind.BrokenPipe, { => reader.readByte(); () })
                    }
                    @Assert(state.retainedCapacityForTest(), 0)
                }
            } finally {
                reader.abort()
                writer.abort()
            }
        }.await()
    }
}
