/* Adapted from Wirestack src/observability/bounded_network_event_sink.cj
 * at d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0).
 * Uses the Oros FIFO, absolute budgets, cancellation, and task scope. */
package oros.net

import oros.concurrent.{CancellationSource, CancellationToken, ScopeTask, spawnScoped}
import oros.io.IOOptions
import oros.time.{MonotonicInstant, SystemClock}
import std.deriving.Derive
import std.sync.Monitor

/** Exports structured FIFO observations on the sink's scoped worker.
 * The options bound cooperative I/O and carry the sink's shutdown token.
 * A thrown failure drops the batch once, without retry or disclosure. */
public interface NetworkEventExporter {
    func export(events: Array<NetworkEvent>, options: IOOptions): Unit
}

/** Hard queue, batch and wait limits. Capacity excludes the active batch. */
public struct NetworkEventSinkConfig {
    public let capacity: Int64
    public let batchSize: Int64
    public let sampleEvery: Int64
    public let shutdownCap: Duration

    /** Capacity 1…4096, batch 1…capacity, sampling 1…65536,
     * and a positive wait/operation cap no greater than five seconds. */
    public init(capacity!: Int64 = 256, batchSize!: Int64 = 64,
        sampleEvery!: Int64 = 1, shutdownCap!: Duration = Duration.second) {
        requireNetworkEventCapacity(capacity)
        if (batchSize < 1 || batchSize > capacity || sampleEvery < 1 || sampleEvery > 65536 ||
            shutdownCap <= Duration.Zero || shutdownCap > 5 * Duration.second) {
            throw IllegalArgumentException("invalid bounded event sink limits")
        }
        this.capacity = capacity
        this.batchSize = batchSize
        this.sampleEvery = sampleEvery
        this.shutdownCap = shutdownCap
    }
}

/** One adapter-local sample. Cumulative counters saturate at Int64.Max.
 * Task status is observed from its Future, not from the end of a callback. */
public struct NetworkEventSinkSnapshot {
    public let capacity: Int64
    public let queuedEvents: Int64
    public let inFlightEvents: Int64
    public let workerRunning: Bool
    public let dispatcherRunning: Bool
    public let cancellationCompleted: Bool
    public let closed: Bool
    public let sampledOutEvents: Int64
    public let queueFullDroppedEvents: Int64
    public let closedDroppedEvents: Int64
    public let shutdownDroppedEvents: Int64
    public let exportFaultDroppedEvents: Int64
    public let exportFaults: Int64
    public let exportedEvents: Int64

    init(ring: NetworkEventRing, counts: NetworkExportCounters, inFlight: Int64, workerRunning: Bool,
        dispatch: NetworkDispatchState, closed: Bool) {
        capacity = ring.capacity
        queuedEvents = ring.queued
        inFlightEvents = inFlight
        this.workerRunning = workerRunning
        dispatcherRunning = dispatch == NetworkDispatchState.Running
        cancellationCompleted = dispatch == NetworkDispatchState.Returned
        this.closed = closed
        sampledOutEvents = counts.sampled
        queueFullDroppedEvents = ring.dropped
        closedDroppedEvents = counts.afterClose
        shutdownDroppedEvents = counts.shutdown
        exportFaultDroppedEvents = counts.faultDrops
        exportFaults = counts.faults
        exportedEvents = counts.exported
    }
}

class NetworkExportCounters {
    var sampled: Int64 = 0
    var afterClose: Int64 = 0
    var shutdown: Int64 = 0
    var faultDrops: Int64 = 0
    var faults: Int64 = 0
    var exported: Int64 = 0
}

@Derive[Equatable]
enum NetworkDispatchState { | Unstarted | Running | Returned }

private enum NetworkExportFailure {
    | Failed(Exception)
    | Panicked(Error)

    func raise(): Nothing {
        match (this) {
            case Failed(problem) => throw problem
            case Panicked(problem) => throw problem
        }
    }
}

/** Opt-in exporter with one worker. Emits never wait for exporter code and
 * drop newest on saturation. The owner must explicitly close it; close does
 * not own or forcibly terminate any exporter transport. */
public class BoundedNetworkEventSink <: NetworkEventSink & NetworkEventStatistics {
    private let config: NetworkEventSinkConfig
    private let exporter: NetworkEventExporter
    private let gate = Monitor()
    private let ring: NetworkEventRing
    private let counts = NetworkExportCounters()
    private let cancellation = CancellationSource()
    private let clock = SystemClock()
    private var worker: ?ScopeTask<Unit> = None
    private var dispatcher: ?Future<Unit> = None
    private var workerThread: ?Thread = None
    private var dispatcherThread: ?Thread = None
    private var workerBodyReturned = false
    @When[test]
    var beforeWaitForTest: ?() -> Unit = None

    @When[test]
    private func observeWait(): Unit {
        if (let Some(notify) <- beforeWaitForTest) { notify() }
    }

    @When[!test]
    private func observeWait(): Unit { () }
    private var dispatcherBodyReturned = false
    private var inFlight: Int64 = 0
    private var closed = false
    private var internalFailure: ?NetworkExportFailure = None

    public init(exporter: NetworkEventExporter, config!: NetworkEventSinkConfig = NetworkEventSinkConfig()) {
        this.exporter = exporter
        this.config = config
        ring = NetworkEventRing(config.capacity)
        synchronized(gate) { worker = Some(spawnScoped { work() }) }
    }

    @When[test]
    func awaitWorkerForTest(): Unit {
        let handle = synchronized(gate) { worker.getOrThrow() }
        handle.await()
    }

    @When[test]
    func awaitDispatcherForTest(): Unit {
        let handle = synchronized(gate) { dispatcher.getOrThrow() }
        handle.get()
    }

    public func emit(event: NetworkEvent): Unit {
        synchronized(gate) {
            if (closed) { counts.afterClose = addNetworkEventCount(counts.afterClose, 1); return }
            if (config.sampleEvery > 1) {
                let id = event.requestId ?? (event.attemptId ?? (event.connectionId ?? 0))
                if (id % config.sampleEvery != 0) { counts.sampled = addNetworkEventCount(counts.sampled, 1); return }
            }
            if (ring.offer(event) && ring.queued == 1) { gate.notifyAll() }
        }
    }

    public func snapshot(): NetworkEventBufferSnapshot {
        synchronized(gate) {
            let dropped = addNetworkEventCount(addNetworkEventCount(ring.dropped, counts.afterClose),
                addNetworkEventCount(counts.shutdown, counts.faultDrops))
            NetworkEventBufferSnapshot(ring.capacity, ring.queued, dropped)
        }
    }

    public func detailedSnapshot(): NetworkEventSinkSnapshot {
        synchronized(gate) {
            NetworkEventSinkSnapshot(ring, counts, inFlight, workerRunningLocked(), dispatchLocked(), closed)
        }
    }

    /** Waits for a live observation of an empty queue and no active export.
     * Does not prove delivery or observe worker-scope teardown. Deadlines use the system clock. */
    public func flush(token!: CancellationToken = CancellationToken.none, deadline!: ?MonotonicInstant = None): Bool {
        awaitIdle(token, waitLimit(deadline), join: false)
    }

    /** Seals admission and discards queued events even for a stopped caller.
     * Returns true only after the worker (with its scope) and the shutdown
     * dispatcher finish. Expiry or reentry returns false without forced exit. */
    public func close(token!: CancellationToken = CancellationToken.none, deadline!: ?MonotonicInstant = None): Bool {
        let limit = waitLimit(deadline)
        synchronized(gate) {
            sealLocked()
            if (dispatcher.isNone()) { dispatcher = Some(spawn { dispatchCancellation() }) }
        }
        awaitIdle(token, limit, join: true)
    }

    private func waitLimit(requested: ?MonotonicInstant): MonotonicInstant {
        let cap = clock.now() + config.shutdownCap
        if (let Some(value) <- requested && value - cap < Duration.Zero) { return value }
        cap
    }

    private func awaitIdle(token: CancellationToken, limit: MonotonicInstant, join!: Bool): Bool {
        synchronized(gate) {
            let current = Thread.currentThread.id
            if (workerThread.map { owner => owner.id == current } ?? false) { return false }
            if (dispatcherThread.map { owner => owner.id == current } ?? false) { return false }
        }
        let registration = token.subscribe({ => synchronized(gate) { gate.notifyAll() } })
        try {
            synchronized(gate) {
                while (true) {
                    let remaining = limit - clock.now()
                    if (token.isCancellationRequested || remaining <= Duration.Zero) { return false }
                    let workerLive = join && workerRunningLocked()
                    let dispatcherLive = join && dispatchLocked() != NetworkDispatchState.Returned
                    if (!workerLive && !dispatcherLive && ring.queued == 0 && inFlight == 0) {
                        if (join) {
                            let _ = worker.getOrThrow().tryAwait()
                            if (let Some(problem) <- internalFailure) { problem.raise() }
                        }
                        return !token.isCancellationRequested && limit - clock.now() > Duration.Zero
                    }
                    let publishing = (workerLive && workerBodyReturned) || (dispatcherLive && dispatcherBodyReturned)
                    // Probe the Future only while its body has already issued
                    // the last notification. Return from that body isn't exit.
                    observeWait()
                    gate.wait(timeout: if (publishing) { min(remaining, Duration.millisecond) } else { remaining })
                }
            }
            false
        } finally { registration.unsubscribe() }
    }

    private func sealLocked(): Unit {
        if (!closed) {
            closed = true
            counts.shutdown = addNetworkEventCount(counts.shutdown, ring.discard())
            gate.notifyAll()
        }
    }

    private func workerRunningLocked(): Bool {
        try { worker.getOrThrow().tryAwait().isNone() }
        catch (_: Exception) { false }
        catch (_: Error) { false }
    }

    private func dispatchLocked(): NetworkDispatchState {
        if (let Some(task) <- dispatcher) {
            if (task.tryGet().isSome()) { return NetworkDispatchState.Returned }
            return NetworkDispatchState.Running
        }
        NetworkDispatchState.Unstarted
    }

    private func dispatchCancellation(): Unit {
        synchronized(gate) { dispatcherThread = Some(Thread.currentThread) }
        try { cancellation.cancel() }
        catch (_: Exception) { () }
        catch (_: Error) { () }
        finally { synchronized(gate) { dispatcherBodyReturned = true; gate.notifyAll() } }
    }

    private func work(): Unit {
        synchronized(gate) { workerThread = Some(Thread.currentThread) }
        try {
            while (true) {
                let batch = synchronized(gate) {
                    while (ring.queued == 0 && !closed) { gate.wait() }
                    if (closed) { return }
                    let selected = ring.take(config.batchSize)
                    inFlight = selected.size
                    selected
                }
                let options = IOOptions(token: cancellation.token, deadline: Some(clock.now() + config.shutdownCap))
                settleBatch(exportBatch(batch, options))
            }
        } catch (problem: Exception) { stopAfterInternalFailure(NetworkExportFailure.Failed(problem)) }
          catch (problem: Error) { stopAfterInternalFailure(NetworkExportFailure.Panicked(problem)) }
        finally { synchronized(gate) { workerBodyReturned = true; gate.notifyAll() } }
    }

    private func exportBatch(batch: Array<NetworkEvent>, options: IOOptions): Bool {
        try { exporter.export(batch, options); true }
        catch (_: Exception) { false }
        catch (_: Error) { false }
    }

    private func settleBatch(exported: Bool): Unit {
        synchronized(gate) {
            if (exported) { counts.exported = addNetworkEventCount(counts.exported, inFlight) }
            else {
                counts.faults = addNetworkEventCount(counts.faults, 1)
                counts.faultDrops = addNetworkEventCount(counts.faultDrops, inFlight)
            }
            inFlight = 0
            gate.notifyAll()
        }
    }

    private func stopAfterInternalFailure(problem: NetworkExportFailure): Unit {
        synchronized(gate) {
            internalFailure = Some(problem)
            counts.shutdown = addNetworkEventCount(counts.shutdown, inFlight)
            inFlight = 0
            sealLocked()
        }
    }
}
