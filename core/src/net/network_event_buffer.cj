package oros.net

import std.sync.Mutex

/* Adapted for Oros from Wirestack src/network_event_buffer.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0).
 * Moved to oros.net; unchanged drop-newest FIFO and atomic counters. */

func addNetworkEventCount(previous: Int64, count: Int64): Int64 {
    if (previous > Int64.Max - count) { Int64.Max } else { previous + count }
}

func requireNetworkEventCapacity(capacity: Int64): Unit {
    if (capacity < 1 || capacity > 4096) {
        throw IllegalArgumentException("network event capacity must be from one through 4096")
    }
}

// One caller-locked queue for the passive FIFO and the optional exporter.
class NetworkEventRing {
    let capacity: Int64
    private let slots: Array<?NetworkEvent>
    private var head: Int64 = 0
    private var count: Int64 = 0
    private var fullDrops: Int64 = 0

    init(capacity: Int64) {
        requireNetworkEventCapacity(capacity)
        this.capacity = capacity
        slots = Array<?NetworkEvent>(capacity, repeat: None)
    }

    prop queued: Int64 { get() { count } }
    prop dropped: Int64 { get() { fullDrops } }

    func offer(event: NetworkEvent): Bool {
        if (count == capacity) { fullDrops = addNetworkEventCount(fullDrops, 1); return false }
        slots[(head + count) % capacity] = Some(event)
        count++
        true
    }

    func take(maximum: Int64): Array<NetworkEvent> {
        let size = min(maximum, count)
        let batch = Array<NetworkEvent>(size, { index => slots[(head + index) % capacity].getOrThrow() })
        removePrefix(size)
        batch
    }

    func discard(): Int64 {
        let removed = count
        removePrefix(removed)
        removed
    }

    private func removePrefix(size: Int64): Unit {
        for (index in 0..size) { slots[(head + index) % capacity] = None }
        head = (head + size) % capacity
        count -= size
    }
}

/** Atomic counters for one bounded event queue; no high-cardinality label map. */
public struct NetworkEventBufferSnapshot {
    /** Maximum retained event count. */
    public let capacity: Int64
    /** Events waiting for drain or export, excluding an active export batch. */
    public let queuedEvents: Int64
    /** Saturating count of dropped observations. */
    public let droppedEvents: Int64
    /** Creates validated queue counters.
     * @param capacity Maximum retained event count, from one through 4096.
     * @param queuedEvents Current retained event count.
     * @param droppedEvents Cumulative dropped event count.
     */
    public init(capacity: Int64, queuedEvents: Int64, droppedEvents: Int64) {
        requireNetworkEventCapacity(capacity)
        if (queuedEvents < 0 || queuedEvents > capacity || droppedEvents < 0) {
            throw IllegalArgumentException("network event queue counters exceed their bounds")
        }
        this.capacity = capacity; this.queuedEvents = queuedEvents; this.droppedEvents = droppedEvents
    }
}

/** Optional queue statistics seam implemented by bounded observation adapters. */
public interface NetworkEventStatistics {
    /** Returns one atomic adapter-local sample, not a cross-module atomic view. */
    func snapshot(): NetworkEventBufferSnapshot
}

/** Fixed-capacity FIFO diagnostic sink. Full queues drop newest; no fallback
 * queue or user callback runs. Retained memory is allocated once at construction.
 */
public class NetworkEventBuffer <: NetworkEventSink & NetworkEventStatistics {
    private let mutex = Mutex()
    private let ring: NetworkEventRing
    /** Creates a bounded diagnostic FIFO.
     * @param capacity Maximum retained events, from one through 4096.
     */
    public init(capacity!: Int64 = 256) { ring = NetworkEventRing(capacity) }
    /** Records without callbacks or additional queue allocation.
     * @param event Structured observation to retain, or drop when full.
     */
    public func emit(event: NetworkEvent): Unit {
        synchronized(mutex) { let _ = ring.offer(event) }
    }
    /** Returns retained events oldest-first and clears references atomically. */
    public func drain(): Array<NetworkEvent> {
        synchronized(mutex) { ring.take(ring.queued) }
    }
    /** Returns queue-local capacity, live occupancy and cumulative drops. */
    public func snapshot(): NetworkEventBufferSnapshot {
        synchronized(mutex) { NetworkEventBufferSnapshot(ring.capacity, ring.queued, ring.dropped) }
    }
}
