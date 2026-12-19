/* Adapted from Wirestack src/internal/transport/memory_transport_listener.cj
 * at d496a242 (Apache-2.0). Publication is manual, not a second scheduler. */
package oros.testing

import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, SystemClock}
import std.collection.ArrayList

private class PendingDuplex {
    let server: MemoryDuplex
    var ready: Bool
    init(server: MemoryDuplex, ready: Bool) { this.server = server; this.ready = ready }
}

/** A test-only FIFO of unclaimed endpoints. One accept may wait at a time.
 * Deferred entries count against both limits and cannot be overtaken. All
 * transfer and listener operations run inside spawnScoped. */
public class MemoryListener {
    public let clock: Clock
    private let backlog: Int64
    private let capacity: Int64
    private let maxChunk: Int64
    private let maxDeferred: Int64
    private let changes = FixtureWait()
    private let queue = ArrayList<PendingDuplex>()
    private var deferredCount = 0
    private var opening = 0
    private var openingDeferred = 0
    private var accepting = false
    private var closed = false

    /** Positive backlog, capacity per direction, chunk size and deferred bound. */
    public init(backlog!: Int64 = 16, capacity!: Int64 = 4096, maxChunk!: Int64 = Int64.Max,
        maxDeferred!: Int64 = 16, clock!: Clock = SystemClock()) {
        if (backlog <= 0 || capacity <= 0 || maxChunk <= 0 || maxDeferred <= 0) {
            throw IllegalArgumentException("Invalid memory listener bounds")
        }
        this.backlog = backlog
        this.capacity = capacity
        this.maxChunk = maxChunk
        this.maxDeferred = maxDeferred
        this.clock = clock
    }

    public prop queuedCount: Int64 { get() { synchronized(changes.gate) { queue.size } } }
    public prop pendingCount: Int64 { get() { synchronized(changes.gate) { deferredCount } } }
    public func isClosed(): Bool { synchronized(changes.gate) { closed } }

    /** Return the client endpoint. A full queue refuses before pipe allocation
     * with Busy(0). The server endpoint belongs to the listener until accept. */
    public func connect(deferred!: Bool = false): MemoryDuplex {
        requireFixtureScope()
        synchronized(changes.gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
            if (opening >= backlog - queue.size || (deferred && openingDeferred >= maxDeferred - deferredCount)) {
                throw IOException(IOErrorKind.Busy, 0)
            }
            opening++
            if (deferred) { openingDeferred++ }
        }
        var committed = false
        try {
            // Construction samples the selected clock outside the queue lock.
            let (client, server) = MemoryDuplex.pair(capacity: capacity, maxChunk: maxChunk, clock: clock)
            try {
                let entry = PendingDuplex(server, !deferred)
                synchronized(changes.gate) {
                    if (closed) { throw IOException(IOErrorKind.Closed, 0) }
                    queue.add(entry)
                    opening--
                    if (deferred) { openingDeferred--; deferredCount++ }
                    committed = true
                    changes.signalLocked()
                }
                client
            } finally {
                if (!committed) { try { server.abort() } finally { client.abort() } }
            }
        } finally {
            if (!committed) {
                synchronized(changes.gate) {
                    opening--
                    if (deferred) { openingDeferred-- }
                }
            }
        }
    }

    /** Publish the earliest deferred connection; false when none is queued. */
    public func publishNext(): Bool {
        synchronized(changes.gate) {
            if (closed) { return false }
            for (entry in queue) {
                if (!entry.ready) {
                    entry.ready = true
                    deferredCount--
                    changes.signalLocked()
                    return true
                }
            }
            false
        }
    }

    /** Ownership transfers only after stop notification cleanup succeeds.
     * A cancelled or expired wait leaves the head available to another call. */
    public func accept(options!: IOOptions = IOOptions()): MemoryDuplex {
        requireFixtureScope()
        options.checkClock(clock)
        synchronized(changes.gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
            if (accepting) { throw IOException(IOErrorKind.Busy, 0) }
            accepting = true
        }
        try {
            changes.until(clock, options, { => closed || (!queue.isEmpty() && queue[0].ready) })
            options.checkActive(clock)
            synchronized(changes.gate) {
                if (closed) { throw IOException(IOErrorKind.Closed, 0) }
                queue.remove(at: 0).server
            }
        } finally { synchronized(changes.gate) { accepting = false } }
    }

    /** Stop accepting and abort every still-owned server endpoint. */
    public func close(): Unit {
        requireFixtureScope()
        synchronized(changes.gate) {
            closed = true
            changes.signalLocked()
        }
        var failure: ?() -> Nothing = None
        while (true) {
            let entry = synchronized(changes.gate) {
                if (queue.isEmpty()) { break }
                let last = queue.remove(at: queue.size - 1)
                if (!last.ready) { deferredCount-- }
                last
            }
            try { entry.server.abort() }
            catch (error: Exception) { if (failure.isNone()) { failure = Some({ => throw error }) } }
            catch (error: Error) { if (failure.isNone()) { failure = Some({ => throw error }) } }
        }
        if (let Some(raise) <- failure) { raise() }
    }
}
