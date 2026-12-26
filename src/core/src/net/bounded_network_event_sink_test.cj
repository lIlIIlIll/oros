/* Behavior adapted from Wirestack src/observability/bounded_network_event_sink_test.cj
 * at d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0). */
package oros.net

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, RetirementRegistration, TaskScope, spawnScoped}
@When[test]
import oros.io.{IOOptions, pipeDirectOnClock}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{MonotonicInstant, SystemClock}
@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicInt64, Monitor}
@When[test]
import std.unittest.testmacro.*

@When[test]
private class ExportSignal {
    private let gate = Monitor()
    private var signalled = false

    func signal(): Unit { synchronized(gate) { signalled = true; gate.notifyAll() } }

    func await(): Unit {
        let until = SystemClock().now() + 3 * Duration.second
        synchronized(gate) {
            while (!signalled) {
                let remaining = until - SystemClock().now()
                if (remaining <= Duration.Zero) { throw IllegalStateException("missing network export witness") }
                gate.wait(timeout: remaining)
            }
        }
    }
}

@When[test]
private class ExportProbe <: NetworkEventExporter {
    private let gate = Monitor()
    private let delivered = ArrayList<NetworkEvent>()
    private let sizes = ArrayList<Int64>()
    private let action: (Array<NetworkEvent>, IOOptions) -> Unit

    init(action!: (Array<NetworkEvent>, IOOptions) -> Unit = { _, _ => () }) { this.action = action }

    public func export(events: Array<NetworkEvent>, options: IOOptions): Unit {
        synchronized(gate) {
            sizes.add(events.size)
            for (event in events) { delivered.add(event) }
        }
        action(events, options)
    }

    func events(): Array<NetworkEvent> { synchronized(gate) { delivered.toArray() } }
    func ids(): Array<Int64> { synchronized(gate) { Array<Int64>(delivered.size, { i => delivered[i].requestId ?? 0 }) } }
    func batches(): Array<Int64> { synchronized(gate) { sizes.toArray() } }
}

@When[test]
private class ExportWitness<T> {
    private let gate = Monitor()
    private var value: ?T = None

    func store(value: T): Unit { synchronized(gate) { this.value = Some(value) } }
    func load(): ?T { synchronized(gate) { value } }
}

@When[test]
private func exportEvent(id: Int64): NetworkEvent {
    NetworkEvent(NetworkEventKind.RequestStarted, NetworkEventOutcome.Started, requestId: Some(id))
}

@When[test]
private func soon(): ?MonotonicInstant { Some(SystemClock().now() + 35 * Duration.millisecond) }

@When[test]
private func testExporterError(): OutOfMemoryError {
    try { let _ = Array<Byte>(Int64.Max, repeat: 0) }
    catch (failure: OutOfMemoryError) { return failure }
    throw IllegalStateException("expected the invalid allocation to raise")
}

@When[test]
@Test
class BoundedNetworkEventSinkTests {
    @TestCase
    func samplingFallsBackToAttemptThenConnectionAndKeepsUncorrelatedEvents(): Unit {
        let exporter = ExportProbe()
        let sink = BoundedNetworkEventSink(exporter, config: NetworkEventSinkConfig(sampleEvery: 2))
        try {
            for (id in 1..3) {
                sink.emit(NetworkEvent(NetworkEventKind.AttemptStarted, NetworkEventOutcome.Started,
                    attemptId: Some(id), connectionId: Some(3 - id)))
                sink.emit(NetworkEvent(NetworkEventKind.ConnectionClosed, NetworkEventOutcome.Succeeded,
                    connectionId: Some(id)))
            }
            sink.emit(NetworkEvent(NetworkEventKind.DnsStarted, NetworkEventOutcome.Started))
            @Assert(sink.flush())
            let events = exporter.events()
            @Assert(events.size, 3)
            let correctKinds = match ((events[0].kind, events[1].kind, events[2].kind)) {
                case (NetworkEventKind.AttemptStarted, NetworkEventKind.ConnectionClosed, NetworkEventKind.DnsStarted) =>
                    true
                case _ => false
            }
            @Expect(correctKinds)
            @Expect(events[0].attemptId, Some(2))
            @Expect(events[0].connectionId, Some(1))
            @Expect(events[1].connectionId, Some(2))
            @Expect(sink.detailedSnapshot().sampledOutEvents, 2)
            @Expect(sink.detailedSnapshot().exportedEvents, 3)
            @Expect(sink.snapshot().droppedEvents, 0)
        } finally { @Assert(sink.close()) }
    }

    @TestCase
    func blockingCancellationCallbackRetainsDispatcherUntilReleased(): Unit {
        let entered = ExportSignal()
        let release = ExportSignal()
        let calls = AtomicInt64(0)
        let failure = testExporterError()
        let exporter = ExportProbe(action: { _, options =>
            let _ = options.token.subscribe({ => throw failure })
            let _ = options.token.subscribe({ => calls.fetchAdd(1); entered.signal(); release.await() })
        })
        let sink = BoundedNetworkEventSink(exporter)
        try {
            sink.emit(exportEvent(1))
            @Assert(sink.flush())
            let first = spawn { sink.close(deadline: soon()) }
            entered.await()
            @Expect(!first.get())
            let second = spawn { sink.close(deadline: soon()) }
            @Expect(!sink.close(deadline: soon()) && !second.get())
            sink.awaitWorkerForTest()
            let held = sink.detailedSnapshot()
            @Expect(held.dispatcherRunning && !held.cancellationCompleted)
            @Expect(!held.workerRunning && held.inFlightEvents == 0)
        } finally { release.signal(); @Assert(sink.close()) }
        @Expect(calls.load(), 1)
        @Expect(!sink.detailedSnapshot().dispatcherRunning && sink.detailedSnapshot().cancellationCompleted)
    }

    @TestCase
    func fullQueueDropsNewestAndPreservesFifoBatches(): Unit {
        let first = ExportSignal()
        let release = ExportSignal()
        let exporter = ExportProbe(action: { batch, _ =>
            if (batch[0].requestId == Some(1)) { first.signal(); release.await() }
        })
        let sink = BoundedNetworkEventSink(exporter, config: NetworkEventSinkConfig(capacity: 3, batchSize: 2))
        try {
            sink.emit(exportEvent(1))
            first.await()
            for (id in 2..6) { sink.emit(exportEvent(id)) }
            let sample = sink.detailedSnapshot()
            @Expect(sample.queuedEvents, 3)
            @Expect(sample.inFlightEvents, 1)
            @Expect(sample.queueFullDroppedEvents, 1)
            release.signal()
            @Assert(sink.flush())
            @Expect(exporter.ids(), [1, 2, 3, 4])
            @Expect(exporter.batches(), [1, 2, 1])
            @Expect(sink.detailedSnapshot().exportedEvents, 4)
        } finally { release.signal(); @Assert(sink.close()) }
    }

    @TestCase
    func blockingCallbackCloseExpiresWithoutFakingWorkerReclamation(): Unit {
        let entered = ExportSignal()
        let release = ExportSignal()
        let exporter = ExportProbe(action: { _, _ => entered.signal(); release.await() })
        let sink = BoundedNetworkEventSink(exporter, config: NetworkEventSinkConfig(capacity: 2, batchSize: 1,
            shutdownCap: 50 * Duration.millisecond))
        try {
            sink.emit(exportEvent(1))
            entered.await()
            sink.emit(exportEvent(2))
            let ended = ExportSignal()
            let closing = spawn {
                let result = sink.close(deadline: Some(SystemClock().now() + 5 * Duration.second))
                ended.signal()
                result
            }
            ended.await()
            @Expect(!closing.get())
            let blocked = sink.detailedSnapshot()
            @Expect(blocked.closed && blocked.workerRunning)
            @Expect(blocked.inFlightEvents, 1)
            @Expect(blocked.queuedEvents, 0)
            @Expect(blocked.shutdownDroppedEvents, 1)
            sink.emit(exportEvent(3))
            @Expect(sink.detailedSnapshot().closedDroppedEvents, 1)
        } finally { release.signal(); @Assert(sink.close()) }
        @Expect(!sink.detailedSnapshot().workerRunning)
        @Expect(sink.detailedSnapshot().inFlightEvents, 0)
        @Expect(sink.snapshot().droppedEvents, 2)
        @Expect(exporter.ids(), [1])
    }

    @TestCase
    func exporterExceptionsAreCountedWithoutRetryOrRetainedText(): Unit {
        let panic = testExporterError()
        let exporter = ExportProbe(action: { batch, _ =>
            match (batch[0].requestId ?? 0) {
                case 1 => throw IllegalStateException("TEST-EXPORTER-TEXT-NOT-RETAINED")
                case 2 => throw panic
                case _ => ()
            }
        })
        let sink = BoundedNetworkEventSink(exporter, config: NetworkEventSinkConfig(capacity: 3, batchSize: 1))
        try {
            for (id in 1..4) { sink.emit(exportEvent(id)); @Assert(sink.flush()) }
            let sample = sink.detailedSnapshot()
            @Expect(sample.exportFaults, 2)
            @Expect(sample.exportFaultDroppedEvents, 2)
            @Expect(sample.exportedEvents, 1)
            @Expect(sample.inFlightEvents, 0)
            @Expect(exporter.ids(), [1, 2, 3])
            @Expect(sink.snapshot().droppedEvents, 2)
        } finally { @Assert(sink.close()) }
    }

    @TestCase
    func reentrantExporterDoesNotJoinItselfOrHoldOwnerLock(): Unit {
        let target = ExportWitness<BoundedNetworkEventSink>()
        let exported = ExportSignal()
        let dispatched = ExportSignal()
        let release = ExportSignal()
        let observed = AtomicInt64(0)
        let waitCalls = AtomicInt64(0)
        let exporter = ExportProbe(action: { _, options =>
            let sink = target.load().getOrThrow()
            let _ = options.token.subscribe({ =>
                if (sink.detailedSnapshot().closed && !sink.flush() && !sink.close()) { observed.fetchAdd(1) }
                sink.emit(exportEvent(3))
                dispatched.signal()
                release.await()
            })
            let active = sink.detailedSnapshot().inFlightEvents
            sink.emit(exportEvent(2))
            if (active == 1 && !sink.flush() && !sink.close()) { observed.fetchAdd(1) }
            exported.signal()
        })
        let sink = BoundedNetworkEventSink(exporter)
        target.store(sink)
        sink.beforeWaitForTest = Some({ => waitCalls.fetchAdd(1); () })
        try {
            sink.emit(exportEvent(1))
            exported.await()
            dispatched.await()
            @Expect(waitCalls.load(), 0)
            @Expect(!sink.close(deadline: soon()))
            @Expect(observed.load(), 2)
            @Expect(sink.detailedSnapshot().shutdownDroppedEvents, 1)
            @Expect(sink.detailedSnapshot().closedDroppedEvents, 1)
        } finally { release.signal(); @Assert(sink.close()) }
    }

    @TestCase
    func samplingIsStableAcrossSpansWithoutRetainingUniqueIds(): Unit {
        let first = ExportSignal()
        let release = ExportSignal()
        let exporter = ExportProbe(action: { _, _ => first.signal(); release.await() })
        let sink = BoundedNetworkEventSink(exporter,
            config: NetworkEventSinkConfig(capacity: 4, batchSize: 2, sampleEvery: 2))
        try {
            sink.emit(exportEvent(2))
            first.await()
            for (id in 1..10001) {
                sink.emit(NetworkEvent(NetworkEventKind.AttemptStarted, NetworkEventOutcome.Started,
                    requestId: Some(id), attemptId: Some(id + 1), connectionId: Some(id + 2)))
                sink.emit(NetworkEvent(NetworkEventKind.BodyCompleted, NetworkEventOutcome.Succeeded,
                    requestId: Some(id), attemptId: Some(id + 30001)))
            }
            let sample = sink.detailedSnapshot()
            @Expect(sample.sampledOutEvents, 10000)
            @Expect(sample.queuedEvents, 4)
            @Expect(sample.queueFullDroppedEvents, 9996)
            release.signal()
            @Assert(sink.flush())
            @Expect(exporter.ids(), [2, 2, 2, 4, 4])
            @Expect(sink.detailedSnapshot().sampledOutEvents, 10000)
        } finally { release.signal(); @Assert(sink.close()) }
    }

    @TestCase
    func cancellationDeadlineAndConcurrentFlushCloseRemainBounded(): Unit {
        let entered = ExportSignal()
        let release = ExportSignal()
        let exporter = ExportProbe(action: { _, _ => entered.signal(); release.await() })
        let sink = BoundedNetworkEventSink(exporter, config: NetworkEventSinkConfig(capacity: 1, batchSize: 1,
            shutdownCap: 5 * Duration.second))
        try {
            sink.emit(exportEvent(1))
            entered.await()
            let stop = CancellationSource()
            stop.cancel()
            @Expect(!sink.flush(token: stop.token))
            @Expect(!sink.flush(deadline: Some(SystemClock().now())))
            @AssertThrows[IllegalArgumentException](sink.close(deadline: Some(ManualClock().now())))
            @Expect(!sink.detailedSnapshot().closed)
            let waiting = ExportSignal()
            let later = CancellationSource()
            let finished = ExportSignal()
            sink.beforeWaitForTest = Some(waiting.signal)
            let joined = spawn {
                let result = sink.flush(token: later.token)
                finished.signal()
                result
            }
            waiting.await()
            later.cancel()
            finished.await()
            @Expect(!joined.get())
            let flushing = spawn { sink.flush(deadline: soon()) }
            let closing = spawn { sink.close(deadline: soon()) }
            @Expect(!closing.get() && !flushing.get())
            @Expect(sink.detailedSnapshot().workerRunning)
        } finally { release.signal(); @Assert(sink.close()) }
        @Expect(sink.flush())
        let stopped = CancellationSource()
        stopped.cancel()
        @Expect(!sink.flush(token: stopped.token) && !sink.close(token: stopped.token))
    }

    @TestCase
    func configurationBoundsRejectUnboundedWork(): Unit {
        @AssertThrows[IllegalArgumentException](NetworkEventSinkConfig(capacity: 0))
        @AssertThrows[IllegalArgumentException](NetworkEventSinkConfig(capacity: 4097))
        @AssertThrows[IllegalArgumentException](NetworkEventSinkConfig(capacity: 1, batchSize: 2))
        @AssertThrows[IllegalArgumentException](NetworkEventSinkConfig(batchSize: 0))
        @AssertThrows[IllegalArgumentException](NetworkEventSinkConfig(sampleEvery: 0))
        @AssertThrows[IllegalArgumentException](NetworkEventSinkConfig(sampleEvery: 65537))
        @AssertThrows[IllegalArgumentException](NetworkEventSinkConfig(shutdownCap: Duration.Zero))
        @AssertThrows[IllegalArgumentException](NetworkEventSinkConfig(shutdownCap: Duration.Zero - Duration.second))
        @AssertThrows[IllegalArgumentException](NetworkEventSinkConfig(shutdownCap: 6 * Duration.second))
        let accepted = BoundedNetworkEventSink(ExportProbe(), config: NetworkEventSinkConfig(capacity: 4096,
            batchSize: 4096, sampleEvery: 65536, shutdownCap: 5 * Duration.second))
        @Expect(accepted.snapshot().capacity, 4096)
        @Assert(accepted.close())
    }

    @TestCase
    func closeWaitsForWorkerScopeAfterTheExporterAndDispatcherReturn(): Unit {
        let (reader, writer) = pipeDirectOnClock(4, SystemClock())
        let scopeDraining = ExportSignal()
        let registration = ExportWitness<RetirementRegistration>()
        let throwing = ExportWitness<RetirementRegistration>()
        let failure = testExporterError()
        let exporter = ExportProbe(action: { _, options =>
            let owner = TaskScope.current().getOrThrow()
            throwing.store(owner.registerRetirement({ => throw failure }))
            registration.store(owner.registerRetirement(scopeDraining.signal))
            let _ = writer.write(ByteView("data"), options: options)
        })
        let sink = BoundedNetworkEventSink(exporter)
        try {
            sink.emit(exportEvent(1))
            @Assert(sink.flush())
            let stopped = CancellationSource()
            stopped.cancel()
            @Expect(!sink.close(token: stopped.token))
            scopeDraining.await()
            sink.awaitDispatcherForTest()
            @Expect(!sink.close(deadline: soon()))
            let pending = sink.detailedSnapshot()
            @Expect(pending.workerRunning && pending.cancellationCompleted && pending.inFlightEvents == 0)
            let bytes = Array<Byte>(4, repeat: 0)
            let read = spawnScoped { reader.read(bytes, options: IOOptions()) }
            @Expect(read.await(), 4)
            @Expect(String.fromUtf8(bytes), "data")
        } finally {
            if (let Some(entry) <- registration.load()) { entry.retired() }
            if (let Some(entry) <- throwing.load()) { entry.retired() }
            try {
                sink.awaitWorkerForTest()
                @Assert(false)
            } catch (observed: OutOfMemoryError) { @Expect(refEq(observed, failure)) }
            @Expect(sink.flush())
            @Expect(!sink.detailedSnapshot().workerRunning)
            @Expect(sink.flush())
            try {
                let _ = sink.close()
                @Assert(false)
            } catch (observed: OutOfMemoryError) { @Expect(refEq(observed, failure)) }
            spawnScoped { writer.abort() }.await()
        }
    }
}
