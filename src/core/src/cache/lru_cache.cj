package oros.cache

import oros.time.{Clock, MonotonicInstant, SystemClock}
import std.collection.{HashMap, LinkedList, LinkedListNode}
import std.sync.Mutex

// Recency moves on every hit. The separate write queue moves only on put, so expiry
// never has to scan live entries and a hot key cannot accumulate stale timer records.
private class Entry<K, V> {
    let key: K
    let value: V
    var older: ?Entry<K, V> = None
    var newer: ?Entry<K, V> = None
    var expiry: ?LinkedListNode<(MonotonicInstant, K)> = None

    init(key: K, value: V) {
        this.key = key
        this.value = value
    }
}

/**
 * Thread-safe entry-count LRU. Values are shared, not cloned or closed. Key equality
 * and hashing run under the cache mutex and must be stable, nonblocking, nonthrowing
 * and non-reentrant. Optional positive TTL is measured from each write, not access.
 * Expected amortized O(1) per operation; one call can retire up to capacity entries.
 */
public class LruCache<K, V> where K <: Hashable & Equatable<K> {
    private let gate = Mutex()
    private let capacity: Int64
    private let ttl: ?Duration
    private let clock: Clock
    private let index = HashMap<K, Entry<K, V>>()
    private let writes = LinkedList<(MonotonicInstant, K)>()
    private var oldest: ?Entry<K, V> = None
    private var newest: ?Entry<K, V> = None
    private var latest: ?MonotonicInstant = None

    /// No timer is scheduled. Invalid capacity or TTL throws IllegalArgumentException.
    public init(capacity: Int64, ttl!: ?Duration = None, clock!: Clock = SystemClock()) {
        if (capacity <= 0) { throw IllegalArgumentException("Cache capacity must be positive") }
        if (let Some(limit) <- ttl && limit <= Duration.Zero) {
            throw IllegalArgumentException("Cache TTL must be positive")
        }
        this.capacity = capacity
        this.ttl = ttl
        this.clock = clock
    }

    /// A hit promotes the entry. A miss, including exact expiry, returns None.
    public func get(key: K): ?V {
        let sample = sampleTime()
        synchronized(gate) {
            expire(sample)
            if (let Some(entry) <- index.get(key)) {
                if (entry.newer.isSome()) {
                    unlink(entry)
                    promote(entry)
                }
                return Some(entry.value)
            }
            None
        }
    }

    /// Replace a live value and return it, or insert and return None. Expired entries
    /// are removed before evicting the least recently used live key.
    public func put(key: K, value: V): ?V {
        let sample = sampleTime()
        let entry = Entry<K, V>(key, value)
        synchronized(gate) {
            expire(sample)
            if (let Some(now) <- latest) { entry.expiry = Some(writes.addLast((now, key))) }
            let prior = try {
                index.add(key, entry)
            } catch (failure: Error) {
                removeWrite(entry)
                throw failure
            }
            if (let Some(old) <- prior) {
                detach(old)
            } else if (index.size > capacity) {
                if (let Some(victim) <- oldest) { erase(victim.key) }
            }
            promote(entry)
            prior.map { old => old.value }
        }
    }

    /// Remove one live entry without promoting any other key.
    public func remove(key: K): ?V {
        let sample = sampleTime()
        synchronized(gate) {
            expire(sample)
            erase(key)
        }
    }

    /// Reap expired entries and return the live count at the sampled time.
    public func size(): Int64 {
        let sample = sampleTime()
        synchronized(gate) {
            expire(sample)
            index.size
        }
    }

    /// Drop all references without invoking any value callback.
    public func clear(): Unit {
        synchronized(gate) {
            index.clear()
            writes.clear()
            oldest = None
            newest = None
        }
    }

    private func sampleTime(): ?MonotonicInstant {
        if (ttl.isSome()) { Some(clock.now()) } else { None }
    }

    private func expire(sample: ?MonotonicInstant): Unit {
        if (let Some(now) <- sample && let Some(limit) <- ttl) {
            // Clock calls are outside the mutex. A slower caller must not regress the write queue.
            if (let Some(previous) <- latest && now <= previous) { return }
            latest = Some(now)
            while (let Some((written, key)) <- writes.first) {
                if (now - written < limit) { break }
                erase(key)
            }
        }
    }

    private func erase(key: K): ?V {
        if (let Some(entry) <- index.remove(key)) {
            detach(entry)
            return Some(entry.value)
        }
        None
    }

    private func removeWrite(entry: Entry<K, V>): Unit {
        if (let Some(node) <- entry.expiry) { writes.remove(node) }
    }

    private func detach(entry: Entry<K, V>): Unit {
        removeWrite(entry)
        unlink(entry)
    }

    private func unlink(entry: Entry<K, V>): Unit {
        if (let Some(left) <- entry.older) { left.newer = entry.newer } else { oldest = entry.newer }
        if (let Some(right) <- entry.newer) { right.older = entry.older } else { newest = entry.older }
    }

    private func promote(entry: Entry<K, V>): Unit {
        entry.older = newest
        entry.newer = None
        if (let Some(last) <- newest) { last.newer = Some(entry) } else { oldest = Some(entry) }
        newest = Some(entry)
    }
}
